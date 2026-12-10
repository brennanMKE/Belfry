// LogsServiceTests.swift

import BelfryProtocol
import Foundation
import Testing

/// Lines shaped like `/usr/bin/log stream|show --style ndjson` output on macOS 27, with synthetic
/// values.
private enum NDJSON {
    static let header = #"Filtering the log data using "subsystem == \"com.example.app\"""#
    static let logEvent = #"""
    {"timezoneName":"","messageType":"Default","eventType":"logEvent","source":null,"launchPersonaName":"","formatString":"%{public}s","userID":501,"activityIdentifier":0,"subsystem":"com.example.app","category":"network","personaType":0,"threadID":1234567,"launchPersonaType":0,"senderImageUUID":"00000000-0000-0000-0000-000000000001","launchPersonaID":0,"backtrace":{"frames":[{"imageOffset":28376,"imageUUID":"00000000-0000-0000-0000-000000000001"}]},"bootUUID":"00000000-0000-0000-0000-000000000002","processImagePath":"\/Applications\/Example.app\/Contents\/MacOS\/Example","senderImagePath":"\/Applications\/Example.app\/Contents\/MacOS\/Example","personaID":0,"timestamp":"2026-12-09 23:43:54.533807-0800","machTimestamp":178342994774014,"personaName":"","eventMessage":"Connected to example.com in 12 ms","processImageUUID":"00000000-0000-0000-0000-000000000003","traceID":1182518485121761284,"processID":938,"senderProgramCounter":28376,"parentActivityIdentifier":0}
    """#
    static let faultWithoutSubsystem = #"""
    {"timezoneName":"","messageType":"Fault","eventType":"logEvent","source":null,"formatString":"%s","userID":0,"activityIdentifier":0,"subsystem":"","category":"","threadID":42,"bootUUID":"00000000-0000-0000-0000-000000000002","processImagePath":"\/usr\/libexec\/exampled","senderImagePath":"\/usr\/lib\/libexample.dylib","timestamp":"2026-12-09 23:43:55.000001+0000","machTimestamp":1,"eventMessage":"résumé failed","processImageUUID":"00000000-0000-0000-0000-000000000004","traceID":1,"processID":1,"senderProgramCounter":1,"parentActivityIdentifier":0}
    """#
    static let newLevel = #"""
    {"messageType":"Notice","eventType":"logEvent","subsystem":"com.example.app","processImagePath":"\/bin\/example","timestamp":"2026-12-09 23:43:56.100000-0800","eventMessage":"x","processID":7,"aFieldFromTheFuture":{"nested":[1,2]}}
    """#
    static let activity = #"""
    {"timezoneName":"","eventType":"activityCreateEvent","launchPersonaName":"","formatString":"","userID":501,"activityIdentifier":99,"subsystem":"","category":"","threadID":5,"processImagePath":"\/usr\/libexec\/exampled","timestamp":"2026-12-09 23:43:54.533900-0800","eventMessage":"example activity","processID":938,"parentActivityIdentifier":0}
    """#
    static let showSummary = #"{"count":2020,"finished":1}"#
}

@Suite(.timeLimit(.minutes(1))) struct LogTimeTests {
    @Test func encodesUTCToTheMicrosecond() throws {
        let time = try #require(LogTime("2026-12-09 23:43:54.533807-0800"))
        #expect(time.description == "2026-12-10T07:43:54.533807Z")
        #expect(time.microsecondsSince1970 == 1_796_888_634_533_807)
        let json = try BelfryJSON.encoder().encode(time)
        #expect(String(decoding: json, as: UTF8.self) == #""2026-12-10T07:43:54.533807Z""#)
        #expect(try BelfryJSON.decoder().decode(LogTime.self, from: json) == time)
    }

    @Test func parsesISO8601Forms() throws {
        let base = try #require(LogTime("2026-12-10T07:43:54Z"))
        #expect(LogTime("2026-12-10T07:43:54.5Z")?.microsecondsSince1970 == base.microsecondsSince1970 + 500_000)
        #expect(LogTime("2026-12-10T07:43:54.123456789Z")?.microsecondsSince1970 == base.microsecondsSince1970 + 123_456)
        #expect(LogTime("2026-12-10t07:43:54,25z")?.microsecondsSince1970 == base.microsecondsSince1970 + 250_000)
        #expect(LogTime("2026-12-10T09:43:54+02:00") == base)
        #expect(LogTime("2026-12-10T09:43:54+0200") == base)
        #expect(LogTime("2026-12-10T09:43:54+02") == base)
        #expect(LogTime("2026-12-09T23:13:54-08:30") == base)
        #expect(LogTime("1970-01-01T00:00:00Z")?.microsecondsSince1970 == 0)
        #expect(LogTime("2024-02-29T00:00:00Z") != nil)
        for bad in ["", "2026-12-10T07:43:54", "2026-12-10", "2026-12-10T07:43:54.Z", "2026-12-10T07:43:54.1234567890Z",
                    "2026-13-10T07:43:54Z", "2026-02-30T07:43:54Z", "2025-02-29T00:00:00Z", "2026-12-10T24:00:00Z",
                    "2026-12-10T07:60:00Z", "2026-12-10T07:43:54+24:00", "2026-12-10T07:43:54Zjunk", "26-12-10T07:43:54Z",
                    "2026-12-10X07:43:54Z"] {
            #expect(LogTime(bad) == nil, "\(bad)")
        }
    }

    @Test func keepsMicrosecondsThroughDateAndBeforeTheEpoch() throws {
        let time = LogTime(microsecondsSince1970: 1_796_888_634_533_807)
        #expect(LogTime(time.date) == time)
        let early = LogTime(microsecondsSince1970: -1)
        #expect(early.description == "1969-12-31T23:59:59.999999Z")
        #expect(LogTime(early.description) == early)
        #expect(LogTime(microsecondsSince1970: 1) > LogTime(microsecondsSince1970: 0))
    }

    @Test func doesNotChangeTheDateStrategyForOtherTypes() throws {
        struct Stamp: Codable { var at: Date }
        let json = try BelfryJSON.encoder().encode(Stamp(at: Date(timeIntervalSince1970: 1.5)))
        #expect(String(decoding: json, as: UTF8.self) == #"{"at":"1970-01-01T00:00:01Z"}"#)
    }
}

@Suite(.timeLimit(.minutes(1))) struct LogRecordTests {
    @Test func decodesALogEventLine() throws {
        let entry = try #require(MacOSLogEntry.decode(line: Data(NDJSON.logEvent.utf8)))
        let record = try #require(entry.record())
        #expect(record == LogRecord(time: LogTime(microsecondsSince1970: 1_796_888_634_533_807), level: .default,
                                    subsystem: "com.example.app", category: "network", process: "Example", pid: 938,
                                    message: "Connected to example.com in 12 ms"))
    }

    @Test func emptySubsystemAndCategoryAreAbsent() throws {
        let record = try #require(MacOSLogEntry.decode(line: Data(NDJSON.faultWithoutSubsystem.utf8))?.record())
        #expect(record.level == .fault)
        #expect(record.subsystem == nil && record.category == nil)
        #expect(record.process == "exampled" && record.pid == 1)
        #expect(record.message == "résumé failed")
        #expect(record.time.description == "2026-12-09T23:43:55.000001Z")
    }

    @Test func unknownLevelsAndFieldsDecode() throws {
        let record = try #require(MacOSLogEntry.decode(line: Data(NDJSON.newLevel.utf8))?.record())
        #expect(record.level == LogLevel(rawValue: "notice"))
        #expect(record.category == nil)
        #expect(MacOSLogEntry.level("Info") == .info && MacOSLogEntry.level("Debug") == .debug
                && MacOSLogEntry.level("Error") == .error && MacOSLogEntry.level(nil) == .default)
    }

    @Test func linesThatAreNotLogEventsGiveNoRecord() {
        #expect(MacOSLogEntry.decode(line: Data(NDJSON.header.utf8)) == nil)
        #expect(MacOSLogEntry.decode(line: Data("{\"eventType\":".utf8)) == nil)
        #expect(MacOSLogEntry.decode(line: Data(NDJSON.activity.utf8))?.record() == nil)
        #expect(MacOSLogEntry.decode(line: Data(NDJSON.showSummary.utf8))?.record() == nil)
        let noTime = NDJSON.logEvent.replacingOccurrences(of: "\"timestamp\":\"2026-12-09 23:43:54.533807-0800\",", with: "")
        #expect(MacOSLogEntry.decode(line: Data(noTime.utf8))?.record() == nil)
    }

    @Test func longMessagesAreCutAtACharacterBoundary() throws {
        let long = String(repeating: "a", count: LogsService.maxMessageBytes - 1) + "é" + "tail"
        let line = NDJSON.logEvent.replacingOccurrences(of: "Connected to example.com in 12 ms", with: long)
        let record = try #require(MacOSLogEntry.decode(line: Data(line.utf8))?.record())
        #expect(record.messageTruncated == true)
        #expect(record.message.utf8.count == LogsService.maxMessageBytes - 1)
        #expect(LogRecord.capped("ok") == ("ok", false))
        #expect(LogRecord.capped("éé", maxBytes: 3) == ("é", true))
        #expect(LogRecord.capped("👍🏽x", maxBytes: 8) == ("👍🏽", true))
        #expect(LogRecord.capped("👍🏽x", maxBytes: 7) == ("", true))
    }

    @Test func recordsRoundTripAndIgnoreUnknownFields() throws {
        let record = LogRecord(time: LogTime(microsecondsSince1970: 1_796_888_634_000_001), level: .error,
                               subsystem: "co.sstools.Belfry", category: "data", process: "belfry-host", pid: 70,
                               message: "line\nbreak", messageTruncated: true)
        let json = try BelfryJSON.encoder().encode(record)
        let text = String(decoding: json, as: UTF8.self)
        #expect(text.contains(#""time":"2026-12-10T07:43:54.000001Z""#))
        #expect(try BelfryJSON.decoder().decode(LogRecord.self, from: json) == record)

        let newer = #"{"time":"2026-12-10T07:43:54.000001Z","level":"critical","process":"p","pid":1,"message":"m","thread":5}"#
        let decoded = try BelfryJSON.decoder().decode(LogRecord.self, from: Data(newer.utf8))
        #expect(decoded.level.rawValue == "critical")
        #expect(decoded.subsystem == nil && decoded.messageTruncated == nil)
    }

    @Test func syslogPrioritiesMapOntoLevels() {
        #expect((0...7).compactMap { LogLevel(syslogPriority: $0) }
                == [.fault, .fault, .fault, .error, .warning, .default, .info, .debug])
        #expect(LogLevel(syslogPriority: 8) == nil)
    }
}

@Suite(.timeLimit(.minutes(1))) struct LogQueryTests {
    @Test func queriesAreKeyedByDialect() throws {
        let macOS = LogQuery.predicate(#"subsystem == "com.example.app""#)
        let json = String(decoding: try BelfryJSON.encoder().encode(macOS), as: UTF8.self)
        #expect(json == #"{"macos":{"predicate":"subsystem == \"com.example.app\""}}"#)
        #expect(macOS.dialect == LogDialect.macOS)

        let journald = LogQuery.journald(JournaldLogQuery(matches: ["_COMM=sshd"], unit: "ssh.service", priority: "err", grep: "fail"))
        for query in [macOS, journald] {
            #expect(try BelfryJSON.decoder().decode(LogQuery.self, from: BelfryJSON.encoder().encode(query)) == query)
        }
        #expect(journald.dialect == LogDialect.journald)
    }

    @Test func unknownDialectsDecodeAndAreRefusedAsUnsupported() throws {
        let json = #"{"etw":{"provider":"x"}}"#
        let query = try BelfryJSON.decoder().decode(LogQuery.self, from: Data(json.utf8))
        #expect(query == .other(dialect: "etw", .object(["provider": .string("x")])))
        #expect(String(decoding: try BelfryJSON.encoder().encode(query), as: UTF8.self) == json)
        #expect(query.validationError(dialect: LogDialect.macOS)?.code == .unsupportedDialect)
        #expect(LogQuery.journald(JournaldLogQuery(unit: "a")).validationError(dialect: LogDialect.macOS)?.code
                == .unsupportedDialect)
        #expect(LogQuery.predicate("process == \"x\"").validationError(dialect: LogDialect.journald)?.code
                == .unsupportedDialect)
        #expect(throws: DecodingError.self) { try BelfryJSON.decoder().decode(LogQuery.self, from: Data("{}".utf8)) }
        #expect(throws: DecodingError.self) {
            try BelfryJSON.decoder().decode(LogQuery.self, from: Data(#"{"macos":{"predicate":"a"},"journald":{"matches":[]}}"#.utf8))
        }
    }

    @Test func macOSPredicatesAreCheckedWithoutParsing() {
        func code(_ predicate: String) -> DataErrorCode? {
            LogQuery.predicate(predicate).validationError(dialect: LogDialect.macOS)?.code
        }
        #expect(code(#"subsystem == "com.example.app""#) == nil)
        #expect(code("FUNCTION(1, 'x')") == nil)
        #expect(code("") == .badParams)
        #expect(code(" \n\t") == .badParams)
        #expect(code("process == \"a\u{0}\"") == .badParams)
        #expect(code(String(repeating: "a", count: LogsService.maxPredicateBytes)) == nil)
        #expect(code(String(repeating: "a", count: LogsService.maxPredicateBytes + 1)) == .badParams)
        #expect(code(String(repeating: "é", count: LogsService.maxPredicateBytes / 2 + 1)) == .badParams)
    }

    @Test func theDebugGuardLooksForAProcessOrSubsystemOutsideQuotes() {
        #expect(MacOSLogQuery(predicate: #"subsystem == "a""#).namesProcessOrSubsystem)
        #expect(MacOSLogQuery(predicate: #"Process == "a""#).namesProcessOrSubsystem)
        #expect(MacOSLogQuery(predicate: "processIdentifier == 12").namesProcessOrSubsystem)
        #expect(MacOSLogQuery(predicate: #"eventMessage CONTAINS "x" AND processImagePath ENDSWITH "/y""#).namesProcessOrSubsystem)
        #expect(!MacOSLogQuery(predicate: #"eventMessage CONTAINS "subsystem""#).namesProcessOrSubsystem)
        #expect(!MacOSLogQuery(predicate: #"eventMessage CONTAINS 'a \' process'"#).namesProcessOrSubsystem)
        #expect(!MacOSLogQuery(predicate: "category == \"processes\"").namesProcessOrSubsystem)
        #expect(!MacOSLogQuery(predicate: "subsystems == 1").namesProcessOrSubsystem)

        #expect(JournaldLogQuery(unit: "ssh.service").namesProcessOrSubsystem)
        #expect(JournaldLogQuery(matches: ["_PID=4"]).namesProcessOrSubsystem)
        #expect(!JournaldLogQuery(matches: ["MESSAGE=_PID=4"]).namesProcessOrSubsystem)
    }

    @Test func journaldQueriesAreCheckedForShape() {
        func code(_ query: JournaldLogQuery) -> DataErrorCode? {
            LogQuery.journald(query).validationError(dialect: LogDialect.journald)?.code
        }
        #expect(code(JournaldLogQuery(matches: ["_SYSTEMD_UNIT=ssh.service", "PRIORITY=3"])) == nil)
        #expect(code(JournaldLogQuery(unit: "ssh.service", priority: "warning..err")) == nil)
        #expect(code(JournaldLogQuery(unit: "ssh.service", priority: "3")) == nil)
        #expect(code(JournaldLogQuery()) == .badParams)
        #expect(code(JournaldLogQuery(unit: "")) == .badParams)
        #expect(code(JournaldLogQuery(matches: ["--output=cat"])) == .badParams)
        #expect(code(JournaldLogQuery(matches: ["=x"])) == .badParams)
        #expect(code(JournaldLogQuery(matches: ["lower=x"])) == .badParams)
        #expect(code(JournaldLogQuery(unit: "a", priority: "loud")) == .badParams)
        #expect(code(JournaldLogQuery(unit: "a", priority: "err..")) == .badParams)
        #expect(code(JournaldLogQuery(unit: "a", grep: "x\u{0}")) == .badParams)
        #expect(code(JournaldLogQuery(unit: String(repeating: "u", count: LogsService.maxPredicateBytes + 1))) == .badParams)
    }
}

@Suite(.timeLimit(.minutes(1))) struct LogParamsTests {
    private let query = LogQuery.predicate(#"subsystem == "com.example.app""#)
    private let broad = LogQuery.predicate(#"eventMessage CONTAINS "x""#)

    @Test func streamParamsRoundTripAndCheckTheLevel() throws {
        let params = LogStreamParams(query: query, level: .info)
        #expect(try JSONValue(encoding: params).decode(LogStreamParams.self) == params)
        let json = String(decoding: try BelfryJSON.encoder().encode(params), as: UTF8.self)
        #expect(json == #"{"level":"info","query":{"macos":{"predicate":"subsystem == \"com.example.app\""}}}"#)

        #expect(LogStreamParams(query: query).validationError(dialect: LogDialect.macOS) == nil)
        #expect(LogStreamParams(query: broad).validationError(dialect: LogDialect.macOS) == nil)
        #expect(LogStreamParams(query: query, level: .debug).validationError(dialect: LogDialect.macOS) == nil)
        #expect(LogStreamParams(query: broad, level: .debug).validationError(dialect: LogDialect.macOS)?.code == .badParams)
        #expect(LogStreamParams(query: query, level: .error).validationError(dialect: LogDialect.macOS)?.code == .badParams)
        #expect(LogStreamParams(query: query, level: LogLevel(rawValue: "loud")).validationError(dialect: LogDialect.macOS)?.code
                == .badParams)
        #expect(LogStreamParams(query: .predicate("")).validationError(dialect: LogDialect.macOS)?.code == .badParams)

        let newer = #"{"query":{"macos":{"predicate":"process == \"a\"","flags":1}},"color":true}"#
        let decoded = try BelfryJSON.decoder().decode(LogStreamParams.self, from: Data(newer.utf8))
        #expect(decoded == LogStreamParams(query: .predicate(#"process == "a""#)))
    }

    @Test func showParamsCheckTheLimit() throws {
        let since = LogTime(microsecondsSince1970: 1_796_888_634_533_807)
        let params = LogShowParams(query: query, since: since, limit: 50)
        #expect(try JSONValue(encoding: params).decode(LogShowParams.self) == params)
        #expect(String(decoding: try BelfryJSON.encoder().encode(params), as: UTF8.self).contains(#""since":"2026-12-10T07:43:54.533807Z""#))
        #expect(params.validationError(dialect: LogDialect.macOS) == nil)
        #expect(LogShowParams(query: query, since: since).effectiveLimit == 2_000)
        for limit in [1, 2_000] {
            #expect(LogShowParams(query: query, since: since, limit: limit).validationError(dialect: LogDialect.macOS) == nil)
        }
        for limit in [0, -1, 2_001] {
            #expect(LogShowParams(query: query, since: since, limit: limit).validationError(dialect: LogDialect.macOS)?.code
                    == .badParams)
        }
        #expect(LogShowParams(query: broad, since: since, level: .debug).validationError(dialect: LogDialect.macOS)?.code
                == .badParams)
        #expect(LogShowParams(query: query, since: since).validationError(dialect: LogDialect.journald)?.code
                == .unsupportedDialect)
    }

    @Test func showParamsCarryAnOptionalUntilLaterThanSince() throws {
        let since = LogTime(microsecondsSince1970: 1_796_888_634_533_807)
        let until = LogTime(microsecondsSince1970: 1_796_889_534_000_000)
        let params = LogShowParams(query: query, since: since, until: until, limit: 50)
        #expect(try JSONValue(encoding: params).decode(LogShowParams.self) == params)
        let json = String(decoding: try BelfryJSON.encoder().encode(params), as: UTF8.self)
        #expect(json.contains(#""until":"2026-12-10T07:58:54.000000Z""#))
        #expect(params.validationError(dialect: LogDialect.macOS) == nil)

        // Absent when nil, and params without it (from older clients) decode with none.
        let open = LogShowParams(query: query, since: since)
        #expect(open.until == nil)
        #expect(!String(decoding: try BelfryJSON.encoder().encode(open), as: UTF8.self).contains("until"))
        let older = #"{"query":{"macos":{"predicate":"process == \"a\""}},"since":"2026-12-10T07:43:54.533807Z","limit":5}"#
        #expect(try BelfryJSON.decoder().decode(LogShowParams.self, from: Data(older.utf8))
                == LogShowParams(query: .predicate(#"process == "a""#), since: since, limit: 5))
        let offset = #"{"query":{"macos":{"predicate":"p"}},"since":"2026-12-10T07:43:54.533807Z","until":"2026-12-09 23:58:54-0800"}"#
        #expect(try BelfryJSON.decoder().decode(LogShowParams.self, from: Data(offset.utf8)).until == until)

        for later in [since, LogTime(microsecondsSince1970: since.microsecondsSince1970 - 1)] {
            #expect(LogShowParams(query: query, since: since, until: later).validationError(dialect: LogDialect.macOS)
                    == DataError(code: .badParams, message: "until must be later than since"))
        }
        let next = LogTime(microsecondsSince1970: since.microsecondsSince1970 + 1)
        #expect(LogShowParams(query: query, since: since, until: next).validationError(dialect: LogDialect.macOS) == nil)
    }

    @Test func showUntilIsAFeatureNotADataCapability() {
        #expect(ServerCapability.logsShowUntil == "logs.showUntil")
        #expect(DataCapability(ServerCapability.logsShowUntil) == nil)
        #expect(LogsService.capability(dialect: LogDialect.macOS).description == "logs/1+macos")
        var info = ServerInfo(name: "n", serverVersion: "1", keyHash: "k", capabilities: ["logs/1+macos", ServerCapability.logsShowUntil])
        #expect(info.offers(ServerCapability.logsShowUntil))
        #expect(info.dataCapabilities == [DataCapability(name: "logs", major: 1, dialect: "macos")])
        info.capabilities = ["logs/1+macos"]
        #expect(!info.offers(ServerCapability.logsShowUntil))
    }

    @Test func constantsMatchThePlan() {
        #expect(LogsService.capability(dialect: LogDialect.macOS).description == "logs/1+macos")
        #expect(LogsService.capability(dialect: LogDialect.journald).description == "logs/1+journald")
        #expect(DataCapability("logs/1+macos") == LogsService.capability(dialect: LogDialect.macOS))
        #expect(LogsService.Topic.stream == "stream" && LogsService.Topic.history == "history" && LogsService.Request.show == "show")
        #expect(LogsService.maxPredicateBytes == 2_048 && LogsService.maxMessageBytes == 8_192)
        #expect(LogsService.maxShowLimit == 2_000 && LogsService.showLimitRange == 1...2_000)
        #expect(LogsService.maxSubscriptionsPerDevice == 2 && LogsService.maxProcessesPerHost == 4)
        #expect(LogsService.batchIntervalMilliseconds == 100 && LogsService.maxBatchBytes == 65_536)
        #expect(LogsService.maxRecordsPerSecond == 200)
        #expect(LogsService.queryLevels == [.default, .info, .debug] && LogsService.defaultStreamLevel == .default)
    }
}

@Suite(.timeLimit(.minutes(1))) struct LogBatchTests {
    private func record(_ n: Int64) -> LogRecord {
        LogRecord(time: LogTime(microsecondsSince1970: n), level: .default, process: "p", pid: 1, message: "\(n)")
    }

    @Test func batchesTravelInAnEventsFrame() throws {
        let batch = LogBatch(dropped: 3, records: [record(1), record(2)])
        let frame = DataFrame.events(channel: 5, seq: 9, json: try BelfryJSON.encoder().encode(batch))
        let decoded = try DataFrame(decoding: frame.encoded())
        #expect(try decoded.decodePayload(LogBatch.self) == batch)
    }

    @Test func missingDroppedAndRecordsDecodeAsEmpty() throws {
        #expect(try BelfryJSON.decoder().decode(LogBatch.self, from: Data("{}".utf8)) == LogBatch(records: []))
        let newer = #"{"records":[],"dropped":2,"reason":"rate"}"#
        #expect(try BelfryJSON.decoder().decode(LogBatch.self, from: Data(newer.utf8)) == LogBatch(dropped: 2, records: []))
    }

    @Test func mergingAddsDroppedAndDropsTheOldestPastTheCap() {
        var batch = LogBatch(dropped: 1, records: [record(1), record(2)])
        batch.merge(LogBatch(dropped: 2, records: [record(3)]))
        #expect(batch == LogBatch(dropped: 3, records: [record(1), record(2), record(3)]))

        batch.merge(LogBatch(dropped: 0, records: [record(4), record(5)]), maxRecords: 3)
        #expect(batch == LogBatch(dropped: 5, records: [record(3), record(4), record(5)]))

        let sent = (0..<10).map { LogBatch(dropped: UInt64($0 % 2), records: (0..<7).map { record(Int64($0)) }) }
        let merged = LogBatch.merged(sent, maxRecords: 20)
        let total = sent.reduce(UInt64(0)) { $0 + $1.dropped + UInt64($1.records.count) }
        #expect(merged.records.count == 20)
        #expect(UInt64(merged.records.count) + merged.dropped == total)

        var huge = LogBatch(dropped: .max - 1, records: [])
        huge.merge(LogBatch(dropped: 5, records: []))
        #expect(huge.dropped == .max)
        #expect(LogBatch.merged([LogBatch(records: [record(1)])], maxRecords: 0) == LogBatch(dropped: 1, records: []))
    }
}
