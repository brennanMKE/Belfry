// Logging.swift

import Foundation
#if canImport(os)
import os
#endif
import Synchronization

/// The logging subsystem every Belfry library logs under. An executable calls
/// `configure(subsystem:)` once at start, before any other Belfry API, so a prod and a beta
/// process (`co.sstools.Belfry`, `co.sstools.Belfry.beta`) log apart. An app that embeds the
/// libraries and doesn't configure logs under `Belfry`. Loggers are made on each use, so nothing
/// made before `configure` keeps the old subsystem.
public enum BelfryLogging {
    public static let defaultSubsystem = "Belfry"

    private static let configured = Mutex<String?>(nil)

    public static func configure(subsystem: String) {
        configured.withLock { $0 = subsystem.isEmpty ? nil : subsystem }
    }

    public static var subsystem: String {
        configured.withLock { $0 } ?? defaultSubsystem
    }

    /// An `os.Logger` on Apple platforms; elsewhere a `BelfryLogger` writing to stderr, with the
    /// same call shape (`logger.notice("\(value, privacy: .public)")`).
    public static func logger(_ category: String) -> Logger {
        Logger(subsystem: subsystem, category: category)
    }
}

#if !canImport(os)
public typealias Logger = BelfryLogger
#endif

/// A small logger with `os.Logger`'s call shape, for platforms without `os` (Linux). Each entry
/// is one line on stderr, which journald keeps. Interpolated values are redacted as `os` does:
/// numbers and booleans are shown unless marked `.private`; strings and other values only when
/// marked `.public`. Debug entries are dropped.
public struct BelfryLogger: Sendable {
    public let subsystem: String
    public let category: String
    private let sink: @Sendable (String) -> Void

    public init(subsystem: String, category: String) {
        self.init(subsystem: subsystem, category: category) { line in
            FileHandle.standardError.write(Data(line.utf8))
        }
    }

    /// `sink` receives each entry as one line, newline included.
    public init(subsystem: String, category: String, sink: @escaping @Sendable (String) -> Void) {
        self.subsystem = subsystem
        self.category = category
        self.sink = sink
    }

    public func debug(_ message: BelfryLogMessage) {}
    public func trace(_ message: BelfryLogMessage) {}
    public func info(_ message: BelfryLogMessage) { write("info", message) }
    public func notice(_ message: BelfryLogMessage) { write("notice", message) }
    public func log(_ message: BelfryLogMessage) { write("notice", message) }
    public func warning(_ message: BelfryLogMessage) { write("warning", message) }
    public func error(_ message: BelfryLogMessage) { write("error", message) }
    public func critical(_ message: BelfryLogMessage) { write("critical", message) }
    public func fault(_ message: BelfryLogMessage) { write("fault", message) }

    private func write(_ level: String, _ message: BelfryLogMessage) {
        let text = message.text.replacingOccurrences(of: "\n", with: " ")
        sink("[\(subsystem):\(category)] \(level): \(text)\n")
    }
}

public enum BelfryLogPrivacy: Sendable {
    /// Numbers and booleans shown, everything else redacted.
    case auto
    case `public`
    case `private`
    case sensitive
}

public struct BelfryLogMessage: ExpressibleByStringInterpolation, Sendable {
    public let text: String

    public init(stringLiteral value: String) {
        text = value
    }

    public init(stringInterpolation: StringInterpolation) {
        text = stringInterpolation.text
    }

    public struct StringInterpolation: StringInterpolationProtocol {
        var text = ""

        public init(literalCapacity: Int, interpolationCount: Int) {
            text.reserveCapacity(literalCapacity + interpolationCount * 8)
        }

        public mutating func appendLiteral(_ literal: String) {
            text += literal
        }

        public mutating func appendInterpolation(_ value: @autoclosure () -> String, privacy: BelfryLogPrivacy = .auto) {
            append(value(), shown: privacy == .public)
        }

        public mutating func appendInterpolation<T: CustomStringConvertible>(_ value: @autoclosure () -> T,
                                                                             privacy: BelfryLogPrivacy = .auto) {
            append(value().description, shown: privacy == .public)
        }

        public mutating func appendInterpolation<T: BinaryInteger>(_ value: @autoclosure () -> T,
                                                                   privacy: BelfryLogPrivacy = .auto) {
            append(String(value()), shown: privacy == .public || privacy == .auto)
        }

        public mutating func appendInterpolation(_ value: @autoclosure () -> Double, privacy: BelfryLogPrivacy = .auto) {
            append(String(value()), shown: privacy == .public || privacy == .auto)
        }

        public mutating func appendInterpolation(_ value: @autoclosure () -> Bool, privacy: BelfryLogPrivacy = .auto) {
            append(String(value()), shown: privacy == .public || privacy == .auto)
        }

        private mutating func append(_ value: String, shown: Bool) {
            text += shown ? value : "<private>"
        }
    }
}

/// The text of Belfry's persisted log lines, apart from the logging so tests can read it. Takes
/// only what may be logged: names, ids, key-pin prefixes, purposes, reasons. Never a pairing PIN,
/// secret, token, key, argv, env or terminal input or output.
package enum LogText {
    /// The length of a key pin's hex prefix in logs and status (the Bonjour TXT prefix length).
    package static let pinPrefixLength = BelfryDiscovery.keyHashPrefixLength

    package static func pin(_ hex: String) -> String {
        "pin " + hex.prefix(pinPrefixLength) + "…"
    }

    /// A peer-supplied name on one line, at most 64 characters, quoted.
    package static func name(_ text: String) -> String {
        let clean = String(text.unicodeScalars.map { DisplayText.isUnsafe($0) ? " " : Character($0) }
            .prefix(64))
        return "\"" + clean.replacingOccurrences(of: "\"", with: "'") + "\""
    }

    package static func creator(_ creator: TerminalCreator?) -> String {
        switch creator {
        case .device(let device, let keyHash): "device \(name(device)) (\(pin(keyHash)))"
        case .local(let client): "local client \(name(client))"
        case .unknown(let type): "a creator of unknown type \(name(type))"
        case nil: "the server's user"
        }
    }

    /// A pairing id, shortened: enough to follow one pairing through the log.
    package static func pairing(_ id: String) -> String {
        "pairing " + id.prefix(8)
    }

    // MARK: Pairing

    package static func pairingOpened(seconds: Int) -> String {
        "pairing window opened for \(seconds) s"
    }

    package static func pairingClosed(_ why: String) -> String {
        "pairing window closed: \(why)"
    }

    package static func pairingStarted(_ id: String, device: String, pinHex: String) -> String {
        "\(pairing(id)) started by \(name(device)) (\(pin(pinHex)))"
    }

    package static func paired(_ device: String, pinHex: String) -> String {
        "paired \(name(device)) (\(pin(pinHex)))"
    }

    package static func pairingFailed(_ id: String, _ reason: String) -> String {
        "\(pairing(id)) failed: \(reason)"
    }

    package static func permissionsChanged(_ device: String, pinHex: String, to names: [String]) -> String {
        "permissions of \(name(device)) (\(pin(pinHex))) set to \(names.isEmpty ? "none" : names.joined(separator: ","))"
    }

    package static func unpaired(_ device: String, pinHex: String) -> String {
        "unpaired \(name(device)) (\(pin(pinHex)))"
    }

    // MARK: Connections

    package static func tlsClient(pinHex: String?, admitted: String?) -> String {
        let who = pinHex.map(pin) ?? "a client with no usable certificate"
        return admitted.map { "TLS client \(who) admitted: \($0)" } ?? "TLS client \(who) refused: not paired and pairing is closed"
    }

    package static func streamOpened(_ terminal: String, role: TerminalRole, client: TerminalCreator?) -> String {
        "stream opened: \(terminal) as \(role.rawValue) by \(creator(client))"
    }

    package static func streamClosed(_ terminal: String, role: TerminalRole, client: TerminalCreator?, seconds: Int) -> String {
        "stream closed: \(terminal) as \(role.rawValue) by \(creator(client)) after \(seconds) s"
    }

    /// A refused request: its status and the message the caller was sent, which never holds a
    /// token or secret. The message may quote the caller (a path's id, a body's value), so it
    /// is kept to one line.
    package static func refused(_ status: Int, _ message: String) -> String {
        "refused \(status): \(DisplayText.oneLine(String(message.prefix(200))))"
    }

    // MARK: Terminals and limits

    package static func terminalCreated(_ terminal: TerminalInfo) -> String {
        "terminal \(terminal.id) created: \(terminal.kind.rawValue), purpose \(terminal.purpose.rawValue), "
            + "by \(creator(terminal.creator))"
    }

    package static func terminalExited(_ id: String, code: Int32, seconds: Int) -> String {
        "terminal \(id) exited with \(code) after \(seconds) s"
    }

    package static func terminalForgotten(_ id: String, evicted: Bool) -> String {
        evicted ? "terminal \(id) evicted (ended records over the retention limit)" : "terminal \(id) forgotten"
    }

    package static func started(variant: String, instance: String? = nil, version: String, pinHex: String?, paired: Int?) -> String {
        "belfry-host \(version) started (variant \(variant)" + (instance.map { $0 == variant ? "" : ", instance \($0)" } ?? "") + ")" + (pinHex.map { ", key \(pin($0))" } ?? ", device API off")
            + (paired.map { ", \($0) paired" } ?? "")
    }

    /// A client request (issue 0168): its terminal, token, the target as `OpenLink.logSummary`
    /// gives it (scheme and host, never path or query) and the answer.
    package static func clientRequest(_ id: String, _ terminal: String, token: String, target: String, answer: String) -> String {
        "client request \(id.prefix(8)) (\(token)) from \(terminal) for \(target): \(answer)"
    }

    package static func limitHit(_ refusal: BelfryLimitRefusal, client: TerminalCreator?) -> String {
        "limit hit by \(creator(client)): \(refusal.description)"
    }
}
