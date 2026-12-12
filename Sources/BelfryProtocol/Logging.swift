// Logging.swift

import Foundation
#if canImport(os)
import os
#endif
import Synchronization

/// The `os.Logger` subsystem every Belfry library logs under. An executable calls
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

    #if canImport(os)
    public static func logger(_ category: String) -> Logger {
        Logger(subsystem: subsystem, category: category)
    }
    #endif
}

/// The text of Belfry's persisted log lines, apart from the logging so tests can read it. Takes
/// only what may be logged: names, ids, key-pin prefixes, purposes, reasons. Never a pairing code,
/// secret, token, key, argv, env or terminal input or output.
package enum LogText {
    /// The length of a key pin's hex prefix in logs and status (the Bonjour TXT prefix length).
    package static let pinPrefixLength = BelfryDiscovery.keyHashPrefixLength

    package static func pin(_ hex: String) -> String {
        "pin " + hex.prefix(pinPrefixLength) + "…"
    }

    /// A peer-supplied name on one line, at most 64 characters, quoted.
    package static func name(_ text: String) -> String {
        let clean = String(text.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : Character($0) }
            .prefix(64))
        return "\"" + clean.replacingOccurrences(of: "\"", with: "'") + "\""
    }

    package static func creator(_ creator: TerminalCreator?) -> String {
        switch creator {
        case .device(let device, let keyHash): "device \(name(device)) (\(pin(keyHash)))"
        case .local(let client): "local client \(name(client))"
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

    /// Both screens now show the code; the code itself is never logged.
    package static func pairingRequest(_ id: String, device: String, pinHex: String) -> String {
        "\(pairing(id)) request from \(name(device)) (\(pin(pinHex))): code shown, waiting for both users"
    }

    package static func pairingConfirmed(_ id: String, by side: String) -> String {
        "\(pairing(id)) confirmed by the \(side)"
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
    /// token or secret.
    package static func refused(_ status: Int, _ message: String) -> String {
        "refused \(status): \(message.prefix(200))"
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

    package static func limitHit(_ refusal: BelfryLimitRefusal, client: TerminalCreator?) -> String {
        "limit hit by \(creator(client)): \(refusal.description)"
    }
}
