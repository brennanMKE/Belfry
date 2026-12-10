// DataConnectionTests.swift

import BelfryProtocol
import Foundation
import Testing

@Suite struct DataFrameTests {
    struct Sample: Codable, Equatable {
        var name: String
        var at: Date
    }

    static let hello = DataHello(epoch: "6f1c", capabilities: ["host/1", "logs/1+macos"], limits: .standard)

    static let frames: [DataFrame] = [
        .hello(hello),
        .open(channel: 1, DataOpen(service: DataServiceName.host, version: 1, topic: "stream",
                                   params: .object(["interval": .int(2)]))),
        .open(channel: 2, DataOpen(service: DataServiceName.processes, version: 1, topic: "list")),
        .opened(channel: 1, DataOpened(service: "host", version: 1, groups: ["thermal", "memory.wired"])),
        .opened(channel: 3, DataOpened(service: "logs", version: 1, dialect: LogDialect.macOS)),
        .refused(channel: 4, DataError(code: .unsupportedDialect, message: "this server speaks macos")),
        .refused(channel: 5, DataError(code: .limit)),
        .refused(channel: 6, DataError(code: .limit, message: "at most 2 logs/1 subscriptions per device", reason: DataErrorReason.perDevice)),
        .pause(channel: 1),
        .resume(channel: 1),
        .close(channel: UInt32.max),
        .ended(channel: 2, DataEnded(reason: .targetEnded)),
        .request(channel: 7, requestID: 0xDEAD_BEEF, DataRequest(name: "diff", params: .object([
            "file": .string("README.md"), "staged": .bool(true)]))),
        .request(channel: 7, requestID: 1, DataRequest(name: "children")),
        .response(channel: 7, requestID: 0xDEAD_BEEF, .ok(.object(["text": .string("+a"), "truncated": .bool(false)]))),
        .response(channel: 7, requestID: 1, .error(DataError(code: .notFound, message: "gone"))),
        .response(channel: 7, requestID: 2, .error(DataError(code: .limit, reason: DataErrorReason.showBusy))),
        .snapshot(channel: 1, seq: 1, json: Data(#"{"a":1}"#.utf8)),
        .snapshot(channel: 1, seq: UInt64.max, json: Data(#"{}"#.utf8)),
        .events(channel: 3, seq: 9, json: Data(#"{"dropped":0,"records":[]}"#.utf8)),
    ]

    @Test(arguments: frames) func roundTrips(_ frame: DataFrame) throws {
        let data = try frame.encoded()
        #expect(try DataFrame(decoding: data) == frame)
    }

    @Test func theHeaderIsATypeByteThenABigEndianChannel() throws {
        let data = try DataFrame.pause(channel: 0x0102_0304).encoded()
        #expect(Array(data) == [5, 1, 2, 3, 4])
        #expect(Array(try DataFrame.resume(channel: 1).encoded()) == [6, 0, 0, 0, 1])
        #expect(Array(try DataFrame.close(channel: 1).encoded()) == [7, 0, 0, 0, 1])
    }

    @Test func typeNumbersMatchTheDesign() throws {
        let numbers = try Self.frames.map { try $0.encoded().first! }
        #expect(Set(numbers) == [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 16, 18])
        #expect(DataFrame.isReserved(17))
        #expect(DataFrame.isReserved(32))
        #expect(DataFrame.isReserved(255))
        #expect(!DataFrame.isReserved(18))
    }

    @Test func requestIDAndSeqFollowTheChannelBigEndian() throws {
        let request = try DataFrame.request(channel: 2, requestID: 0x0A0B_0C0D, DataRequest(name: "x")).encoded()
        #expect(Array(request.prefix(9)) == [9, 0, 0, 0, 2, 0x0A, 0x0B, 0x0C, 0x0D])
        let snapshot = try DataFrame.snapshot(channel: 2, seq: 0x0102_0304_0506_0708, json: Data("{}".utf8)).encoded()
        #expect(Array(snapshot) == [16, 0, 0, 0, 2, 1, 2, 3, 4, 5, 6, 7, 8, UInt8(ascii: "{"), UInt8(ascii: "}")])
    }

    @Test func decodesFromASliceThatDoesNotStartAtZero() throws {
        let whole = Data([0xFF, 0xFF]) + (try DataFrame.snapshot(channel: 9, seq: 3, json: Data("{}".utf8)).encoded())
        let slice = whole.dropFirst(2)
        #expect(slice.startIndex == 2)
        #expect(try DataFrame(decoding: slice) == .snapshot(channel: 9, seq: 3, json: Data("{}".utf8)))
    }

    @Test func framingEdgeCasesAreRefused() {
        #expect(throws: DataFrame.DecodeError.empty) { try DataFrame(decoding: Data()) }
        #expect(throws: DataFrame.DecodeError.truncated) { try DataFrame(decoding: Data([5, 0, 0, 1])) }
        #expect(throws: DataFrame.DecodeError.malformed(5)) { try DataFrame(decoding: Data([5, 0, 0, 0, 1, 0])) }
        #expect(throws: DataFrame.DecodeError.malformed(9)) { try DataFrame(decoding: Data([9, 0, 0, 0, 1, 0, 0])) }
        #expect(throws: DataFrame.DecodeError.malformed(16)) {
            try DataFrame(decoding: Data([16, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0]))
        }
        #expect(throws: DataFrame.DecodeError.malformed(2)) { try DataFrame(decoding: Data([2, 0, 0, 0, 1] + Array("{".utf8))) }
        #expect(throws: DataFrame.DecodeError.malformed(2)) { try DataFrame(decoding: Data([2, 0, 0, 0, 1])) }
    }

    @Test func helloOnlyOnChannelZero() throws {
        var data = try DataFrame.hello(Self.hello).encoded()
        data[4] = 1
        #expect(throws: DataFrame.DecodeError.malformed(1)) { try DataFrame(decoding: data) }
    }

    @Test func unknownAndReservedTypesAreReportedForSkipping() {
        #expect(throws: DataFrame.DecodeError.unknownType(17)) { try DataFrame(decoding: Data([17, 0, 0, 0, 1])) }
        #expect(throws: DataFrame.DecodeError.unknownType(32)) { try DataFrame(decoding: Data([32, 0, 0, 0, 1])) }
        #expect(throws: DataFrame.DecodeError.unknownType(0)) { try DataFrame(decoding: Data([0])) }
    }

    @Test func snapshotAndEventPayloadsDecodeAsTheirTypes() throws {
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let snapshot = try DataFrame.snapshot(channel: 1, seq: 4, state: Sample(name: "cameron", at: at))
        let json = try #require({ if case .snapshot(_, _, let json) = snapshot { json } else { nil } }())
        #expect(String(decoding: json, as: UTF8.self).contains("2027-01-15T08:00:00Z"))
        let decoded = try DataFrame(decoding: snapshot.encoded())
        #expect(try decoded.decodePayload(Sample.self) == Sample(name: "cameron", at: at))

        let batch = DataEventBatch(dropped: 12, records: [Sample(name: "a", at: at), Sample(name: "b", at: at)])
        let events = try DataFrame(decoding: DataFrame.events(channel: 3, seq: 2, batch: batch).encoded())
        #expect(events.channel == 3)
        #expect(try events.decodePayload(DataEventBatch<Sample>.self) == batch)
        #expect(try DataFrame.pause(channel: 1).decodePayload(Sample.self) == nil)
    }

    @Test func newerFieldsAreIgnored() throws {
        let open = #"{"service":"git","version":1,"topic":"status","params":{"path":"~/x"},"priority":3}"#
        let frame = try DataFrame(decoding: Data([2, 0, 0, 0, 6]) + Data(open.utf8))
        #expect(frame == .open(channel: 6, DataOpen(service: "git", version: 1, topic: "status",
                                                    params: .object(["path": .string("~/x")]))))

        let hello = #"""
        {"protocol":1,"epoch":"e","capabilities":["host/1"],"compression":"zstd",
         "limits":{"connectionsPerDevice":2,"subscriptionsPerConnection":32,"operationsPerMinute":60,
         "operationsBurst":20,"maxMessageBytes":2097152,"minimumSnapshotIntervalSeconds":1,"logSubscriptions":2}}
        """#
        let decoded = try DataFrame(decoding: Data([1, 0, 0, 0, 0]) + Data(hello.utf8))
        #expect(decoded == .hello(DataHello(epoch: "e", capabilities: ["host/1"], limits: .standard)))
    }

    @Test func unknownCodesAndReasonsDecodeAndRoundTrip() throws {
        let refused = try DataFrame(decoding: Data([4, 0, 0, 0, 1]) + Data(#"{"code":"quotaExceeded"}"#.utf8))
        #expect(refused == .refused(channel: 1, DataError(code: .other("quotaExceeded"))))
        #expect(try DataFrame(decoding: refused.encoded()) == refused)

        let ended = try DataFrame(decoding: Data([8, 0, 0, 0, 1]) + Data(#"{"reason":"handedOff","message":"m"}"#.utf8))
        #expect(ended == .ended(channel: 1, DataEnded(reason: .other("handedOff"), message: "m")))

        for code in ["unknownService", "unsupportedVersion", "unsupportedDialect", "unknownRequest", "notPermitted",
                     "notFound", "badParams", "limit", "badChannel", "failed"] {
            let value = DataErrorCode(rawValue: code)
            #expect(value.rawValue == code)
            if case .other = value { Issue.record("\(code) should be a known code") }
        }
        for reason in ["targetEnded", "permissionRemoved", "tooSlow", "failed"] {
            if case .other = DataEndReason(rawValue: reason) { Issue.record("\(reason) should be known") }
        }
    }

    @Test func errorReasonsArePinned() {
        #expect(DataErrorReason.perDevice == "perDevice")
        #expect(DataErrorReason.perHost == "perHost")
        #expect(DataErrorReason.showBusy == "showBusy")
        #expect(DataErrorReason.showTooLarge == "showTooLarge")
        #expect(DataErrorReason.operationBudget == "operationBudget")
        #expect(DataErrorReason.perConnectionSubscriptions == "perConnectionSubscriptions")
        #expect(DataErrorReason.perConnectionRequests == "perConnectionRequests")
        #expect(DataErrorReason.readsBusy == "readsBusy")
    }

    @Test func errorsWithoutAReasonDecodeAndUnknownReasonsAreKept() throws {
        let old = try DataFrame(decoding: Data([4, 0, 0, 0, 1]) + Data(#"{"code":"limit","message":"at most 2"}"#.utf8))
        #expect(old == .refused(channel: 1, DataError(code: .limit, message: "at most 2")))
        guard case .refused(_, let error) = old else { Issue.record("not a refusal"); return }
        #expect(error.reason == nil)
        let oldResponse = try BelfryJSON.decoder().decode(DataResponse.self, from: Data(#"{"error":{"code":"limit"}}"#.utf8))
        #expect(oldResponse == .error(DataError(code: .limit)))

        let newer = try DataFrame(decoding: Data([4, 0, 0, 0, 1]) + Data(#"{"code":"limit","reason":"perPlanet"}"#.utf8))
        #expect(newer == .refused(channel: 1, DataError(code: .limit, reason: "perPlanet")))
        #expect(try DataFrame(decoding: newer.encoded()) == newer)

        let encoded = try BelfryJSON.encoder().encode(DataError(code: .limit, message: "m", reason: DataErrorReason.readsBusy))
        let object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: String])
        #expect(object == ["code": "limit", "message": "m", "reason": "readsBusy"])
        let plain = try BelfryJSON.encoder().encode(DataError(code: .limit, message: "m"))
        #expect(try JSONSerialization.jsonObject(with: plain) as? [String: String] == ["code": "limit", "message": "m"])
    }

    @Test func responsesUseOkOrErrorKeys() throws {
        let ok = try BelfryJSON.encoder().encode(DataResponse.ok(.int(3)))
        #expect(String(decoding: ok, as: UTF8.self) == #"{"ok":3}"#)
        let error = try BelfryJSON.encoder().encode(DataResponse.error(DataError(code: .badParams)))
        #expect(String(decoding: error, as: UTF8.self) == #"{"error":{"code":"badParams"}}"#)
        #expect(try BelfryJSON.decoder().decode(DataResponse.self, from: Data("{}".utf8)) == .ok(.null))
    }

    @Test func standardLimitsMatchThePlan() {
        let limits = DataLimits.standard
        #expect(limits.connectionsPerDevice == 2)
        #expect(limits.subscriptionsPerConnection == 32)
        #expect(limits.operationsPerMinute == 60)
        #expect(limits.operationsBurst == 20)
        #expect(limits.maxMessageBytes == 2_097_152)
        #expect(limits.minimumSnapshotIntervalSeconds == 1)
        #expect(DataConnectionProtocol.path == "/v1/connect")
    }

    @Test func epochsAreRandom() {
        let a = DataHello.makeEpoch()
        #expect(!a.isEmpty)
        #expect(a != DataHello.makeEpoch())
    }
}

@Suite struct DataCapabilityTests {
    @Test func parsesNameMajorAndDialect() throws {
        #expect(DataCapability("host/1") == DataCapability(name: "host", major: 1))
        #expect(DataCapability("logs/1+macos") == DataCapability(name: "logs", major: 1, dialect: "macos"))
        #expect(DataCapability("logs/12+journald")?.major == 12)
        #expect(DataCapability("future-thing/3")?.name == "future-thing")
        for text in ["host/1", "logs/1+macos", "logs/1+journald", "run/1"] {
            #expect(DataCapability(text)?.description == text)
        }
    }

    @Test(arguments: ["", "host", "host/", "/1", "host/0", "host/-1", "host/1.0", "host/x", "Host/1", "host/1+",
                      "host/1+Mac", "host/1+a+b", "host/1/2", "ho st/1", "host/+1", "hést/1", "host/１"])
    func rejectsMalformedEntries(_ text: String) {
        #expect(DataCapability(text) == nil)
    }

    @Test func serverInfoSkipsEntriesItCantParse() {
        let info = ServerInfo(name: "cameron", serverVersion: "0.2.0", keyHash: "k",
                              capabilities: ["host/1", "nonsense", "logs/1+macos", "telemetry/2"])
        #expect(info.dataCapabilities.map(\.description) == ["host/1", "logs/1+macos", "telemetry/2"])
        #expect(info.dataCapabilities.capability(DataServiceName.logs, major: 1)?.dialect == LogDialect.macOS)
        #expect(info.dataCapabilities.capability(DataServiceName.git, major: 1) == nil)
        #expect(ServerInfo(name: "n", serverVersion: "v", keyHash: "k").dataCapabilities.isEmpty)
    }

    @Test func codesAsItsString() throws {
        let values = [DataCapability(name: "logs", major: 1, dialect: "macos"), DataCapability(name: "host", major: 1)]
        let json = try BelfryJSON.encoder().encode(values)
        #expect(String(decoding: json, as: UTF8.self) == #"["logs\/1+macos","host\/1"]"#
                || String(decoding: json, as: UTF8.self) == #"["logs/1+macos","host/1"]"#)
        #expect(try BelfryJSON.decoder().decode([DataCapability].self, from: json) == values)
        #expect(throws: DecodingError.self) {
            try BelfryJSON.decoder().decode(DataCapability.self, from: Data(#""host""#.utf8))
        }
    }

    @Test func serviceNamesMatchThePlan() {
        #expect([DataServiceName.host, DataServiceName.processes, DataServiceName.git, DataServiceName.files,
                 DataServiceName.logs, DataServiceName.terminals, DataServiceName.run]
                == ["host", "processes", "git", "files", "logs", "terminals", "run"])
        #expect(LogDialect.macOS == "macos")
        #expect(LogDialect.journald == "journald")
    }
}

@Suite struct JSONValueTests {
    struct Params: Codable, Equatable {
        var interval: Int
        var path: String?
        var since: Date?
    }

    @Test func keepsTypesApart() throws {
        let json = #"{"b":true,"f":false,"i":1,"z":0,"d":1.5,"s":"x","n":null,"a":[1,"y"],"o":{"k":2}}"#
        let value = try BelfryJSON.decoder().decode(JSONValue.self, from: Data(json.utf8))
        #expect(value == .object(["b": .bool(true), "f": .bool(false), "i": .int(1), "z": .int(0), "d": .double(1.5),
                                  "s": .string("x"), "n": .null, "a": .array([.int(1), .string("y")]),
                                  "o": .object(["k": .int(2)])]))
        let again = try BelfryJSON.decoder().decode(JSONValue.self, from: BelfryJSON.encoder().encode(value))
        #expect(again == value)
    }

    @Test func convertsToAndFromTypedParams() throws {
        let since = Date(timeIntervalSince1970: 1_800_000_000)
        let params = Params(interval: 5, path: "~/src", since: since)
        let value = try JSONValue(encoding: params)
        #expect(value == .object(["interval": .int(5), "path": .string("~/src"), "since": .string("2027-01-15T08:00:00Z")]))
        #expect(try value.decode(Params.self) == params)
        #expect(throws: DecodingError.self) { try JSONValue.string("x").decode(Params.self) }
    }

    @Test func largeIntegersKeepTheirValue() throws {
        let value = try BelfryJSON.decoder().decode(JSONValue.self, from: Data("9007199254740993".utf8))
        #expect(value == .int(9_007_199_254_740_993))
    }
}
