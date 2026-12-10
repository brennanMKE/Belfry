// LogsService.swift

import Foundation

/// `logs/1`: the server's system log, live and recent, as `LogRecord`s.
///
/// The server advertises the one query dialect it speaks in its capability (`logs/1+macos`,
/// `capability(dialect:)`); a query in another dialect is refused `unsupportedDialect`.
///
/// - `stream`: open `{service: "logs", version: 1, topic: "stream", params: LogStreamParams}`. The
///   server sends `events` frames, each a `LogBatch`, at most every `batchIntervalMilliseconds` and
///   `maxBatchBytes`, and at most `maxRecordsPerSecond` records a second, dropping the oldest and
///   counting them in `dropped`. Records arrive oldest first. `opened` comes only once the
///   server's `log` has accepted the query, so a query `log` rejects is refused `badParams` with
///   its message. Identical queries (query and level) share one process. A paused channel gets
///   nothing; the records it missed are counted in the `dropped` of the first batch after
///   `resume`, which may have no records. Past `maxSubscriptionsPerDevice` (across the device's
///   connections) or `maxProcessesPerHost` distinct queries, an open is refused `limit`.
/// - `history`: open with no params; the channel sends nothing and only carries requests. It
///   doesn't count toward `maxSubscriptionsPerDevice` or `maxProcessesPerHost`.
/// - `show` with `LogShowParams`, on a `history` or a `stream` channel: answers a `LogBatch` of the
///   newest at most `limit` records at or after `since` and before `until` (now when absent),
///   oldest first, within `maxShowResponseBytes` of records; `dropped` counts the older matching
///   records left out (and any line too long to read). The server runs at most `maxShowsPerHost` at once (past it,
///   `limit`); one that reads more than `maxShowOutputBytes` from `log` is refused `limit`, and
///   one that takes longer than `showTimeoutSeconds` is refused `timedOut`. Either way no records
///   are answered, since the newest can't be known: ask again with a later `since` or a narrower
///   query. Closing the channel cancels it and kills its `log`. A server that honours `until`
///   lists `ServerCapability.logsShowUntil` in `ServerInfo.capabilities`; an older one ignores it
///   and reads up to now.
///
/// The query is never parsed or evaluated by the server: a macOS predicate is one argv element to
/// `/usr/bin/log`, which validates it in its own process; its refusal is relayed as `badParams`
/// with `log`'s message. `validationError(dialect:)` on the params checks what can be checked
/// without parsing. Predicates and records are never logged.
///
/// Offered only to devices with controlOwn and the `logs` permission. The log is system-wide for
/// an admin user; a server whose user can't read it leaves `logs/1` out of its capabilities.
public enum LogsService {
    public static let version = 1

    public enum Topic {
        /// Live records as `events`, with `LogStreamParams`.
        public static let stream = "stream"
        /// No events; carries `show` requests only.
        public static let history = "history"
    }

    public enum Request {
        /// `LogShowParams`; answers `LogBatch`.
        public static let show = "show"
    }

    /// The longest predicate, and the longest journald query in all, in UTF-8 bytes.
    public static let maxPredicateBytes = 2_048
    /// The longest message a record carries, in UTF-8 bytes; longer ones are cut and marked
    /// `messageTruncated`.
    public static let maxMessageBytes = 8_192
    /// The most records one `show` answers, and its default `limit`.
    public static let maxShowLimit = 2_000
    public static let showLimitRange: ClosedRange<Int> = 1...maxShowLimit
    /// The `stream` level when `LogStreamParams.level` is absent.
    public static let defaultStreamLevel = LogLevel.default
    /// The levels a `stream` or `show` may ask for: the least severe it includes.
    public static let queryLevels: [LogLevel] = [.default, .info, .debug]

    /// Server guards, fixed by the plan.
    public static let maxSubscriptionsPerDevice = 2
    public static let maxProcessesPerHost = 4
    public static let batchIntervalMilliseconds = 100
    public static let maxBatchBytes = 65_536
    public static let maxRecordsPerSecond = 200

    /// `show` guards (Belfry 0056).
    public static let maxShowsPerHost = 2
    public static let showTimeoutSeconds = 10
    /// The most `log` output one `show` reads.
    public static let maxShowOutputBytes = 32 << 20
    /// The most record JSON one `show` answers; older records past it are counted in `dropped`.
    public static let maxShowResponseBytes = 1 << 20

    /// `logs/1+<dialect>`.
    public static func capability(dialect: String) -> DataCapability {
        DataCapability(name: DataServiceName.logs, major: version, dialect: dialect)
    }
}

/// The JSON of a `logs/1` `events` frame and the answer to `show`.
public typealias LogBatch = DataEventBatch<LogRecord>

/// One log entry, the same on every platform. A field the platform doesn't have is absent.
public struct LogRecord: Codable, Sendable, Equatable {
    /// To the microsecond.
    public var time: LogTime
    public var level: LogLevel
    /// The subsystem on macOS; the systemd unit on Linux.
    public var subsystem: String?
    /// macOS only.
    public var category: String?
    /// The process's executable name, not its path.
    public var process: String
    public var pid: Int32
    /// At most `LogsService.maxMessageBytes` UTF-8 bytes.
    public var message: String
    /// `message` was cut to `LogsService.maxMessageBytes`. Absent otherwise.
    public var messageTruncated: Bool?

    public init(time: LogTime, level: LogLevel, subsystem: String? = nil, category: String? = nil,
                process: String, pid: Int32, message: String, messageTruncated: Bool? = nil) {
        self.time = time
        self.level = level
        self.subsystem = subsystem
        self.category = category
        self.process = process
        self.pid = pid
        self.message = message
        self.messageTruncated = messageTruncated
    }

    /// `message` cut at a character boundary to at most `maxBytes` UTF-8 bytes, and whether it was cut.
    public static func capped(_ message: String, maxBytes: Int = LogsService.maxMessageBytes) -> (message: String, truncated: Bool) {
        guard message.utf8.count > maxBytes else { return (message, false) }
        var bytes = 0
        var end = message.startIndex
        for index in message.indices {
            let next = message.index(after: index)
            let width = message.utf8.distance(from: index, to: next)
            guard bytes + width <= maxBytes else { break }
            bytes += width
            end = next
        }
        return (String(message[..<end]), true)
    }
}

/// How severe a record is, in macOS's words; journald's priorities map onto them
/// (`init(syslogPriority:)`). Unknown values from a newer server decode as themselves.
public struct LogLevel: RawRepresentable, Codable, Sendable, Hashable, CustomStringConvertible {
    public var rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public static let debug = LogLevel(rawValue: "debug")
    public static let info = LogLevel(rawValue: "info")
    /// macOS Default; journald notice.
    public static let `default` = LogLevel(rawValue: "default")
    /// journald only.
    public static let warning = LogLevel(rawValue: "warning")
    public static let error = LogLevel(rawValue: "error")
    /// macOS Fault; journald crit, alert and emerg.
    public static let fault = LogLevel(rawValue: "fault")

    /// A syslog priority (0 emerg to 7 debug), as journald's `PRIORITY`.
    public init?(syslogPriority: Int) {
        switch syslogPriority {
        case 0...2: self = .fault
        case 3: self = .error
        case 4: self = .warning
        case 5: self = .default
        case 6: self = .info
        case 7: self = .debug
        default: return nil
        }
    }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }
}

/// An instant to the microsecond. On the wire it is an ISO 8601 string in UTC with six fractional
/// digits (`2026-12-10T07:43:54.533807Z`), so it is still an ISO 8601 time, but it is not a
/// `Date` through `BelfryJSON`, whose strategy drops fractional seconds. It decodes any ISO 8601
/// time with a zone (`Z` or an offset), a `T` or a space between date and time, and up to nine
/// fractional digits (cut, not rounded, to microseconds), which also reads `log`'s
/// `2026-12-09 23:43:54.533807-0800`.
public struct LogTime: Sendable, Hashable, Comparable, Codable, CustomStringConvertible {
    public var microsecondsSince1970: Int64

    public init(microsecondsSince1970: Int64) {
        self.microsecondsSince1970 = microsecondsSince1970
    }

    /// `date` rounded to the nearest microsecond.
    public init(_ date: Date) {
        microsecondsSince1970 = Int64((date.timeIntervalSince1970 * 1_000_000).rounded())
    }

    public var date: Date { Date(timeIntervalSince1970: Double(microsecondsSince1970) / 1_000_000) }

    public static func < (lhs: LogTime, rhs: LogTime) -> Bool {
        lhs.microsecondsSince1970 < rhs.microsecondsSince1970
    }

    /// Nil unless `text` is an ISO 8601 date and time with a zone, as described on the type.
    public init?(_ text: String) {
        var scanner = TimeScanner(Array(text.utf8))
        guard let year = scanner.number(digits: 4), scanner.take(UInt8(ascii: "-")),
              let month = scanner.number(digits: 2), scanner.take(UInt8(ascii: "-")),
              let day = scanner.number(digits: 2),
              scanner.take(UInt8(ascii: "T")) || scanner.take(UInt8(ascii: "t")) || scanner.take(UInt8(ascii: " ")),
              let hour = scanner.number(digits: 2), scanner.take(UInt8(ascii: ":")),
              let minute = scanner.number(digits: 2), scanner.take(UInt8(ascii: ":")),
              let second = scanner.number(digits: 2) else { return nil }
        var micros: Int64 = 0
        if scanner.take(UInt8(ascii: ".")) || scanner.take(UInt8(ascii: ",")) {
            var count = 0
            while let digit = scanner.digit() {
                count += 1
                guard count <= 9 else { return nil }
                if count <= 6 { micros = micros * 10 + Int64(digit) }
            }
            guard count > 0 else { return nil }
            for _ in count..<max(count, 6) { micros *= 10 }
        }
        let offsetSeconds: Int64
        if scanner.take(UInt8(ascii: "Z")) || scanner.take(UInt8(ascii: "z")) {
            offsetSeconds = 0
        } else if let sign = scanner.sign(), let offsetHours = scanner.number(digits: 2) {
            _ = scanner.take(UInt8(ascii: ":"))
            let offsetMinutes = scanner.atEnd ? 0 : scanner.number(digits: 2)
            guard let offsetMinutes, offsetHours <= 23, offsetMinutes <= 59 else { return nil }
            offsetSeconds = sign * (offsetHours * 3_600 + offsetMinutes * 60)
        } else {
            return nil
        }
        guard scanner.atEnd, (1...12).contains(month), (1...Self.daysIn(month: month, year: year)).contains(day),
              hour <= 23, minute <= 59, second <= 60 else { return nil }
        let days = Self.daysFromCivil(year: year, month: month, day: day)
        let seconds = days * 86_400 + hour * 3_600 + minute * 60 + second - offsetSeconds
        microsecondsSince1970 = seconds * 1_000_000 + micros
    }

    /// `2026-12-10T07:43:54.533807Z`.
    public var description: String {
        let seconds = Self.floorDivide(microsecondsSince1970, 1_000_000)
        let micros = microsecondsSince1970 - seconds * 1_000_000
        let days = Self.floorDivide(seconds, 86_400)
        let secondOfDay = seconds - days * 86_400
        let (year, month, day) = Self.civilFromDays(days)
        func pad(_ value: Int64, _ width: Int) -> String {
            let text = String(value)
            return String(repeating: "0", count: max(0, width - text.count)) + text
        }
        return "\(pad(year, 4))-\(pad(month, 2))-\(pad(day, 2))T\(pad(secondOfDay / 3_600, 2)):"
            + "\(pad(secondOfDay / 60 % 60, 2)):\(pad(secondOfDay % 60, 2)).\(pad(micros, 6))Z"
    }

    public init(from decoder: any Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let value = LogTime(text) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "not an ISO 8601 time with a zone"))
        }
        self = value
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }

    private static func floorDivide(_ value: Int64, _ divisor: Int64) -> Int64 {
        let quotient = value / divisor
        return value % divisor < 0 ? quotient - 1 : quotient
    }

    private static func isLeap(_ year: Int64) -> Bool {
        year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
    }

    private static func daysIn(month: Int64, year: Int64) -> Int64 {
        switch month {
        case 2: isLeap(year) ? 29 : 28
        case 4, 6, 9, 11: 30
        default: 31
        }
    }

    // Howard Hinnant's days_from_civil and civil_from_days.
    private static func daysFromCivil(year: Int64, month: Int64, day: Int64) -> Int64 {
        let y = month <= 2 ? year - 1 : year
        let era = floorDivide(y, 400)
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }

    private static func civilFromDays(_ days: Int64) -> (Int64, Int64, Int64) {
        let z = days + 719_468
        let era = floorDivide(z, 146_097)
        let dayOfEra = z - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let mp = (5 * dayOfYear + 2) / 153
        let day = dayOfYear - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        return (yearOfEra + era * 400 + (month <= 2 ? 1 : 0), month, day)
    }
}

private struct TimeScanner {
    let bytes: [UInt8]
    var index = 0

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    var atEnd: Bool { index == bytes.count }

    mutating func take(_ byte: UInt8) -> Bool {
        guard index < bytes.count, bytes[index] == byte else { return false }
        index += 1
        return true
    }

    mutating func digit() -> Int? {
        guard index < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) else { return nil }
        defer { index += 1 }
        return Int(bytes[index] - UInt8(ascii: "0"))
    }

    mutating func number(digits: Int) -> Int64? {
        var value: Int64 = 0
        for _ in 0..<digits {
            guard let digit = digit() else { return nil }
            value = value * 10 + Int64(digit)
        }
        return value
    }

    mutating func sign() -> Int64? {
        if take(UInt8(ascii: "+")) { return 1 }
        if take(UInt8(ascii: "-")) { return -1 }
        return nil
    }
}

/// What to read, in the server's dialect. On the wire it is an object with exactly one key, the
/// dialect: `{"macos": {"predicate": "..."}}` or `{"journald": {"matches": [...]}}`. A dialect this
/// version doesn't know decodes as `other`, so the server can refuse it `unsupportedDialect`
/// rather than `badParams`.
public enum LogQuery: Codable, Sendable, Equatable {
    /// `LogDialect.macOS`.
    case macOS(MacOSLogQuery)
    /// `LogDialect.journald` (Linux, later).
    case journald(JournaldLogQuery)
    case other(dialect: String, JSONValue)

    /// The query's dialect, as in the capability.
    public var dialect: String {
        switch self {
        case .macOS: LogDialect.macOS
        case .journald: LogDialect.journald
        case .other(let dialect, _): dialect
        }
    }

    /// `.macOS` with `predicate`.
    public static func predicate(_ predicate: String) -> LogQuery { .macOS(MacOSLogQuery(predicate: predicate)) }

    private struct DialectKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: DialectKey.self)
        guard container.allKeys.count == 1, let key = container.allKeys.first else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "a query has exactly one key, its dialect"))
        }
        switch key.stringValue {
        case LogDialect.macOS: self = .macOS(try container.decode(MacOSLogQuery.self, forKey: key))
        case LogDialect.journald: self = .journald(try container.decode(JournaldLogQuery.self, forKey: key))
        default: self = .other(dialect: key.stringValue, try container.decode(JSONValue.self, forKey: key))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: DialectKey.self)
        let key = DialectKey(stringValue: dialect)
        switch self {
        case .macOS(let query): try container.encode(query, forKey: key)
        case .journald(let query): try container.encode(query, forKey: key)
        case .other(_, let value): try container.encode(value, forKey: key)
        }
    }

    /// Why the server must refuse this query, or nil. Checks only what needs no parsing: the
    /// dialect (`unsupportedDialect`), size, NULs, emptiness and shape (`badParams`).
    public func validationError(dialect serverDialect: String) -> DataError? {
        guard dialect == serverDialect else {
            return DataError(code: .unsupportedDialect, message: "this server reads \(serverDialect) queries, not \(dialect)")
        }
        switch self {
        case .macOS(let query): return query.validationError()
        case .journald(let query): return query.validationError()
        case .other: return DataError(code: .unsupportedDialect, message: "unknown dialect \(dialect)")
        }
    }

    /// Whether the query names a process or a subsystem, which `debug` level needs.
    public var namesProcessOrSubsystem: Bool {
        switch self {
        case .macOS(let query): query.namesProcessOrSubsystem
        case .journald(let query): query.namesProcessOrSubsystem
        case .other: false
        }
    }
}

/// A macOS query: an NSPredicate string for `/usr/bin/log --predicate`, passed as one argv
/// element. The server never parses it.
public struct MacOSLogQuery: Codable, Sendable, Equatable {
    public var predicate: String

    public init(predicate: String) {
        self.predicate = predicate
    }

    /// The identifiers that name a process or subsystem in a `log` predicate.
    public static let processOrSubsystemKeys: Set<String> = [
        "subsystem", "process", "processimagepath", "processidentifier", "processid", "pid", "sender", "senderimagepath",
    ]

    /// `badParams` for an empty or blank predicate (an unfiltered stream is every message on the
    /// machine), one over `LogsService.maxPredicateBytes`, or one holding a NUL.
    public func validationError() -> DataError? {
        if predicate.allSatisfy(\.isWhitespace) {
            return DataError(code: .badParams, message: "the predicate is empty")
        }
        if predicate.utf8.count > LogsService.maxPredicateBytes {
            return DataError(code: .badParams, message: "the predicate is over \(LogsService.maxPredicateBytes) bytes")
        }
        if predicate.utf8.contains(0) {
            return DataError(code: .badParams, message: "the predicate holds a NUL")
        }
        return nil
    }

    /// Whether an identifier outside quotes is one of `processOrSubsystemKeys`, case-insensitively.
    /// A lexical check for the `debug` guard, not a parse: `log` still validates the predicate.
    public var namesProcessOrSubsystem: Bool {
        var identifier = ""
        var quote: Character?
        var escaped = false
        for character in predicate + " " {
            if let open = quote {
                if escaped { escaped = false } else if character == "\\" { escaped = true } else if character == open { quote = nil }
                continue
            }
            if character.isLetter || character.isNumber || character == "_" {
                identifier.append(character)
                continue
            }
            if !identifier.isEmpty {
                if Self.processOrSubsystemKeys.contains(identifier.lowercased()) { return true }
                identifier = ""
            }
            if character == "\"" || character == "'" { quote = character }
        }
        return false
    }
}

/// A journald query for `journalctl -o json` (Linux, later): field matches, a unit, a priority and
/// a pattern, each passed as its own argv element.
public struct JournaldLogQuery: Codable, Sendable, Equatable {
    /// `FIELD=value`, `FIELD` in uppercase letters, digits and `_`.
    public var matches: [String]
    /// `--unit`.
    public var unit: String?
    /// `--priority`: a name (`err`) or number (0 to 7), or a range `from..to`.
    public var priority: String?
    /// `--grep`.
    public var grep: String?

    public init(matches: [String] = [], unit: String? = nil, priority: String? = nil, grep: String? = nil) {
        self.matches = matches
        self.unit = unit
        self.priority = priority
        self.grep = grep
    }

    static let priorityNames: Set<String> = ["emerg", "alert", "crit", "err", "warning", "notice", "info", "debug",
                                            "0", "1", "2", "3", "4", "5", "6", "7"]

    /// `badParams` when there are no matches and no unit, a match isn't `FIELD=value`, the
    /// priority isn't one journald knows, any part holds a NUL, or all together are over
    /// `LogsService.maxPredicateBytes`.
    public func validationError() -> DataError? {
        let unit = unit.flatMap { $0.isEmpty ? nil : $0 }
        guard !matches.isEmpty || unit != nil else {
            return DataError(code: .badParams, message: "the query has no matches and no unit")
        }
        let parts = matches + [unit, priority, grep].compactMap { $0 }
        if parts.reduce(0, { $0 + $1.utf8.count }) > LogsService.maxPredicateBytes {
            return DataError(code: .badParams, message: "the query is over \(LogsService.maxPredicateBytes) bytes")
        }
        if parts.contains(where: { $0.utf8.contains(0) }) {
            return DataError(code: .badParams, message: "the query holds a NUL")
        }
        for match in matches {
            guard let equals = match.firstIndex(of: "="), equals != match.startIndex,
                  match[..<equals].allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber || $0 == "_") }) else {
                return DataError(code: .badParams, message: "a match isn't FIELD=value")
            }
        }
        if let priority {
            let ends = priority.split(separator: ".", omittingEmptySubsequences: false)
            let valid = (ends.count == 1 || (ends.count == 3 && ends[1].isEmpty))
                && [ends.first, ends.last].allSatisfy { $0.map { Self.priorityNames.contains(String($0)) } ?? false }
            if !valid { return DataError(code: .badParams, message: "unknown priority") }
        }
        return nil
    }

    /// A unit, or a match on a unit, process or identifier field.
    public var namesProcessOrSubsystem: Bool {
        if let unit, !unit.isEmpty { return true }
        let fields: Set<Substring> = ["_SYSTEMD_UNIT", "_SYSTEMD_USER_UNIT", "_PID", "_COMM", "_EXE", "SYSLOG_IDENTIFIER", "UNIT"]
        return matches.contains { match in match.split(separator: "=", maxSplits: 1).first.map(fields.contains) ?? false }
    }
}

/// The params of a `stream` subscription.
public struct LogStreamParams: Codable, Sendable, Equatable {
    public var query: LogQuery
    /// The least severe level to include: one of `LogsService.queryLevels`;
    /// `LogsService.defaultStreamLevel` when absent. `debug` needs a query that names a process or
    /// subsystem.
    public var level: LogLevel?

    public init(query: LogQuery, level: LogLevel? = nil) {
        self.query = query
        self.level = level
    }

    /// Why the server must refuse these params, or nil.
    public func validationError(dialect: String) -> DataError? {
        if let error = query.validationError(dialect: dialect) { return error }
        return LogStreamParams.levelError(level, query: query)
    }

    static func levelError(_ level: LogLevel?, query: LogQuery) -> DataError? {
        let level = level ?? LogsService.defaultStreamLevel
        guard LogsService.queryLevels.contains(level) else {
            return DataError(code: .badParams, message: "level must be default, info or debug")
        }
        if level == .debug, !query.namesProcessOrSubsystem {
            return DataError(code: .badParams, message: "debug level needs a query that names a process or subsystem")
        }
        return nil
    }
}

/// The params of `show`.
public struct LogShowParams: Codable, Sendable, Equatable {
    public var query: LogQuery
    /// The earliest record to include.
    public var since: LogTime
    /// Records at or after this are left out, so `[since, until)` pages back through a busy log;
    /// now when absent. Later than `since`. Honoured only by a server listing
    /// `ServerCapability.logsShowUntil`.
    public var until: LogTime?
    /// At most this many records, the newest; 1 to `LogsService.maxShowLimit`, which is the
    /// default.
    public var limit: Int?
    /// As `LogStreamParams.level`.
    public var level: LogLevel?

    public init(query: LogQuery, since: LogTime, until: LogTime? = nil, limit: Int? = nil, level: LogLevel? = nil) {
        self.query = query
        self.since = since
        self.until = until
        self.limit = limit
        self.level = level
    }

    /// `limit`, or its default.
    public var effectiveLimit: Int { limit ?? LogsService.maxShowLimit }

    /// Why the server must refuse these params, or nil.
    public func validationError(dialect: String) -> DataError? {
        if let error = query.validationError(dialect: dialect) { return error }
        if let until, until <= since {
            return DataError(code: .badParams, message: "until must be later than since")
        }
        if let limit, !LogsService.showLimitRange.contains(limit) {
            return DataError(code: .badParams, message: "limit must be 1 to \(LogsService.maxShowLimit)")
        }
        return LogStreamParams.levelError(level, query: query)
    }
}

/// One line of `/usr/bin/log stream --style ndjson` or `log show --style ndjson`, the fields
/// Belfry reads. Other fields are ignored.
public struct MacOSLogEntry: Decodable, Sendable, Equatable {
    /// `logEvent`, `activityCreateEvent`, `signpostEvent` and others.
    public var eventType: String?
    /// `Default`, `Info`, `Debug`, `Error`, `Fault`.
    public var messageType: String?
    /// `2026-12-09 23:43:54.533807-0800`.
    public var timestamp: String?
    public var subsystem: String?
    public var category: String?
    public var processImagePath: String?
    public var processID: Int64?
    public var eventMessage: String?

    /// The entry decoded from one line; nil for a line that isn't a JSON object (`log stream`
    /// starts with a `Filtering the log data` line).
    public static func decode(line: some DataProtocol) -> MacOSLogEntry? {
        try? JSONDecoder().decode(MacOSLogEntry.self, from: Data(line))
    }

    /// The record for a `logEvent` with a time and a pid; nil for other events. The message is
    /// capped at `maxMessageBytes`; an empty subsystem or category is absent.
    public func record(maxMessageBytes: Int = LogsService.maxMessageBytes) -> LogRecord? {
        guard eventType == "logEvent", let timestamp, let time = LogTime(timestamp),
              let processID, let pid = Int32(exactly: processID) else { return nil }
        let (message, truncated) = LogRecord.capped(eventMessage ?? "", maxBytes: maxMessageBytes)
        let process = processImagePath.map { $0.split(separator: "/").last.map(String.init) ?? "" } ?? ""
        return LogRecord(time: time, level: Self.level(messageType), subsystem: subsystem.flatMap { $0.isEmpty ? nil : $0 },
                         category: category.flatMap { $0.isEmpty ? nil : $0 }, process: process, pid: pid,
                         message: message, messageTruncated: truncated ? true : nil)
    }

    /// `messageType` as a level: lowercased, `default` when absent.
    public static func level(_ messageType: String?) -> LogLevel {
        guard let messageType, !messageType.isEmpty else { return .default }
        return LogLevel(rawValue: messageType.lowercased())
    }
}

extension DataEventBatch {
    /// The total of two counts, saturating rather than overflowing.
    private static func sum(_ a: UInt64, _ b: UInt64) -> UInt64 {
        let (total, overflow) = a.addingReportingOverflow(b)
        return overflow ? .max : total
    }

    /// Appends `later`'s records after this batch's and adds its `dropped`. With `maxRecords`, the
    /// oldest records past it are removed and counted in `dropped`.
    public mutating func merge(_ later: DataEventBatch<Record>, maxRecords: Int? = nil) {
        dropped = Self.sum(dropped, later.dropped)
        records.append(contentsOf: later.records)
        if let maxRecords, records.count > max(0, maxRecords) {
            let excess = records.count - max(0, maxRecords)
            records.removeFirst(excess)
            dropped = Self.sum(dropped, UInt64(excess))
        }
    }

    /// `batches` in order as one batch, as `merge(_:maxRecords:)`.
    public static func merged(_ batches: some Sequence<DataEventBatch<Record>>, maxRecords: Int? = nil) -> DataEventBatch<Record> {
        var result = DataEventBatch<Record>(records: [])
        for batch in batches { result.merge(batch, maxRecords: maxRecords) }
        return result
    }
}
