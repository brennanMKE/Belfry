// NestingTests.swift

#if os(macOS)
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import Foundation
import Testing

/// Runs `body` on a thread with a 512 KB stack, the size of a Swift concurrency thread, so a
/// decode that recurses too deeply crashes here as it would in belfry-host.
func onSmallStack<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        let thread = Thread { continuation.resume(returning: body()) }
        thread.stackSize = 512 * 1024
        thread.start()
    }
}

func nested(_ levels: Int) -> String { String(repeating: "[", count: levels) + String(repeating: "]", count: levels) }

func requestFrame(params: String, channel: UInt8 = 1, id: UInt8 = 7) -> Data {
    Data([9, 0, 0, 0, channel, 0, 0, 0, id]) + Data(#"{"name":"echo","params":\#(params)}"#.utf8)
}

@Suite(.timeLimit(.minutes(1))) struct NestingTests {
    // Before 0188 a 400-level request (about 800 bytes) crashed the process with SIGBUS on a
    // 512 KB stack; 512 levels and more were refused by Foundation's parser.
    @Test(arguments: [100, 300, 400, 511, 10_000])
    func deepDataParamsAreRefusedOnASmallStack(levels: Int) async {
        let frame = requestFrame(params: nested(levels))
        let result = await onSmallStack { Result { () throws(DataFrame.DecodeError) in try DataFrame(decoding: frame) } }
        #expect(throws: DataFrame.DecodeError.paramsTooDeep(channel: 1, requestID: 7)) { try result.get() }
    }

    @Test(arguments: [100, 300, 400, 511])
    func jsonValueRefusesDeepNestingWhereverItIsDecoded(levels: Int) async {
        let bytes = Data(nested(levels).utf8)
        let decoded = await onSmallStack { (try? BelfryJSON.decoder().decode(JSONValue.self, from: bytes)) != nil }
        #expect(!decoded)
        #expect(throws: JSONNesting.TooDeep(limit: JSONNesting.maxDepth)) {
            try BelfryJSON.decoder().decodeUntrusted(JSONValue.self, from: bytes)
        }
    }

    @Test func paramsUpToTheLimitDecode() throws {
        let frame = try DataFrame(decoding: requestFrame(params: nested(DataFrame.maxParamsDepth)))
        guard case .request(1, 7, let request) = frame else { Issue.record("not a request"); return }
        #expect(request.params != nil)
        #expect(throws: DataFrame.DecodeError.paramsTooDeep(channel: 1, requestID: 7)) {
            try DataFrame(decoding: requestFrame(params: nested(DataFrame.maxParamsDepth + 1)))
        }
        var open = Data([2, 0, 0, 0, 3])
        open.append(Data(#"{"service":"fake","version":1,"topic":"state","params":\#(nested(400))}"#.utf8))
        #expect(throws: DataFrame.DecodeError.paramsTooDeep(channel: 3, requestID: nil)) { try DataFrame(decoding: open) }
        #expect(throws: JSONNesting.TooDeep(limit: JSONNesting.maxDepth)) {
            _ = try DataFrame.events(channel: 1, seq: 1, json: Data(nested(400).utf8)).decodePayload(JSONValue.self)
        }
    }

    @Test func closingBracketsFirstDoNotHideDepth() {
        #expect(JSONNesting.exceeds(Data(("]]]]" + nested(4)).utf8), depth: 3))
    }

    @Test func aDeepOpenOrRequestIsRefusedWithBadParamsAndTheConnectionStaysUp() async throws {
        let fixture = DataFixture()
        let (pipe, _) = try await fixture.connected()
        var open = Data([2, 0, 0, 0, 3])
        open.append(Data(#"{"service":"fake","version":1,"topic":"state","params":\#(nested(400))}"#.utf8))
        pipe.transport.inboundSink.yield(open)
        #expect(try await pipe.refusal(3) == .badParams)

        try pipe.open(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, DataOpened(service: "fake", version: 1)))
        pipe.transport.inboundSink.yield(requestFrame(params: nested(400)))
        guard case .response(1, 7, .error(let error)) = try await pipe.control(1) else { Issue.record("no response"); return }
        #expect(error.code == .badParams)
        try pipe.send(.request(channel: 1, requestID: 8, DataRequest(name: "echo", params: .string("hi"))))
        #expect(try await pipe.control(1) == .response(channel: 1, requestID: 8, .ok(.string("hi"))))
        await pipe.disconnect()
    }

    @Test func streamFramesCarryingJSONRefuseDeepNesting() {
        let deep = nested(400)
        for (kind, json) in [(10, #"{"title":"t","x":\#(deep)}"#), (14, #"{"x":\#(deep)}"#),
                             (15, #"{"x":\#(deep)}"#), (16, #"{"x":\#(deep)}"#)] as [(UInt8, String)] {
            #expect(throws: StreamFrame.DecodeError.malformed(kind)) { try StreamFrame(decoding: Data([kind]) + Data(json.utf8)) }
        }
    }

    @Test func aDeepLocalTierBodyIsA400() async throws {
        let server = try await LocalSocketServer.start(provider: EchoProvider())
        let body = Data(#"{"arguments":["sh"],"x":\#(nested(400))}"#.utf8)
        let (code, reply) = try await rawRequest(server.path, .post, BelfryLocalPaths.terminals, client: "kolo", body: body)
        #expect(code == 400)
        #expect(String(decoding: reply, as: UTF8.self).contains(BelfryErrorCode.invalidRequest))
        try await server.stop()
    }

    @Test func storedFilesNestedTooDeepAreUnreadable() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("nesting-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let deep = Data(#"{"version":1,"records":[],"x":\#(nested(400))}"#.utf8)

        let records = folder.appendingPathComponent(TerminalRecordStore.fileName)
        try deep.write(to: records)
        #expect(throws: TerminalRecordStore.Error.unreadable("not a terminal records file")) { try TerminalRecordStore(url: records) }

        let devices = folder.appendingPathComponent("devices.json")
        try Data("[\(nested(400))]".utf8).write(to: devices)
        #expect(throws: FilePairedDeviceStore.Error.self) { try FilePairedDeviceStore(url: devices) }

        let account = folder.appendingPathComponent("account.json")
        try deep.write(to: account)
        #expect(throws: FileAccountStore.Error.self) { try FileAccountStore(url: account) }
    }
}
#endif
