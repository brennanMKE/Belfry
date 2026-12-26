// Format.swift

import BelfryProtocol
import Foundation

enum Format {
    static func creatorName(_ creator: TerminalCreator?) -> String? {
        switch creator {
        case .local(let client): oneLine(client)
        case .device(let name, _): oneLine(name)
        case .unknown(let type): oneLine(type)
        case nil: nil
        }
    }

    static func creator(_ creator: TerminalCreator?) -> String {
        switch creator {
        case .local(let client): "local:\(oneLine(client))"
        case .device(let name, _): "device:\(oneLine(name))"
        case .unknown(let type): "\(oneLine(type)):?"
        case nil: "-"
        }
    }

    static func state(_ state: TerminalState) -> String {
        switch state {
        case .running: "running"
        case .exited(let code): "exited \(code)"
        case .unknown(let name): oneLine(name)
        }
    }

    static func attention(_ attention: TerminalAttention) -> String {
        let level = oneLine(attention.level.rawValue)
        return attention.reason.map { "\(level): \(oneLine($0))" } ?? level
    }

    static func labels(_ labels: [String: String]) -> String {
        labels.isEmpty ? "-" : oneLine(labels.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ","))
    }

    static func tags(_ tags: [String]) -> String {
        tags.isEmpty ? "-" : oneLine(tags.joined(separator: ","))
    }

    /// Peer- or program-supplied text on one line with every control and format character
    /// replaced (issue 0120): names, titles, descriptions.
    static func oneLine(_ text: String) -> String {
        DisplayText.oneLine(text)
    }

    /// Text another process wrote, kept to its lines, each made inert as `oneLine`.
    static func lines(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { oneLine(String($0)) }.joined(separator: "\n")
    }

    static func row(_ terminal: TerminalInfo, now: Date) -> [String] {
        [terminal.id, state(terminal.state), oneLine(terminal.kind.rawValue), creator(terminal.creator), terminal.client.map(oneLine) ?? "-",
         oneLine(terminal.attention.level.rawValue), idle(terminal, now: now), oneLine(terminal.title),
         terminal.description.map(oneLine) ?? "-", labels(terminal.labels),
         tags(terminal.tags)]
    }

    /// Time since the last input or output (or the start, when neither) of a running process,
    /// rounded down to the largest unit: `42s`, `5m`, `3h`, `2d`. `-` once it has exited.
    static func idle(_ terminal: TerminalInfo, now: Date) -> String {
        guard terminal.state == .running else { return "-" }
        let last = [terminal.createdAt, terminal.lastOutputAt, terminal.lastInputAt].compactMap { $0 }.max() ?? terminal.createdAt
        let seconds = max(0, Int(now.timeIntervalSince(last)))
        switch seconds {
        case ..<60: return "\(seconds)s"
        case ..<3600: return "\(seconds / 60)m"
        case ..<86400: return "\(seconds / 3600)h"
        default: return "\(seconds / 86400)d"
        }
    }

    static func details(_ terminal: TerminalInfo) -> String {
        var lines = [
            "id: \(terminal.id)",
            "title: \(oneLine(terminal.title))",
            "description: \(terminal.description.map(oneLine) ?? "-")",
            "state: \(state(terminal.state))",
            "kind: \(oneLine(terminal.kind.rawValue))",
            "creator: \(creator(terminal.creator))",
            "client: \(terminal.client.map(oneLine) ?? "-")",
            "controller: \(terminal.controller.map(oneLine) ?? "-") (policy \(oneLine(terminal.controllerPolicy.rawValue)), \(terminal.observerCount) observers)",
            "attention: \(oneLine(attention(terminal.attention)))",
            "status: \(terminal.status.map { "\(oneLine($0.schema)) (\($0.body.utf8.count) bytes)" } ?? "-")",
            "labels: \(labels(terminal.labels))",
            "tags: \(tags(terminal.tags))",
            "grid: \(terminal.columns)x\(terminal.rows)",
        ]
        if let command = terminal.command { lines.append("command: \(oneLine(command))") }
        if let executable = terminal.executable { lines.append("executable: \(oneLine(executable))") }
        if let cwd = terminal.workingDirectory { lines.append("cwd: \(oneLine(cwd))") }
        if let pid = terminal.pid { lines.append("pid: \(pid)") }
        if let date = terminal.lastOutputAt { lines.append("last output: \(date.formatted(.iso8601))") }
        if let date = terminal.lastInputAt { lines.append("last input: \(date.formatted(.iso8601))") }
        if let date = terminal.lastAttentionAt { lines.append("attention changed: \(date.formatted(.iso8601))") }
        if let date = terminal.lastControlledAt { lines.append("last controlled: \(date.formatted(.iso8601))") }
        if let stream = terminal.controllerStream { lines.append("controller stream: \(oneLine(stream))") }
        if let by = terminal.lastControlledBy { lines.append("last controlled by: \(creator(by))") }
        if let stream = terminal.lastControllerStream { lines.append("last controller stream: \(oneLine(stream))") }
        if let parent = terminal.parent { lines.append("parent: \(oneLine(parent))") }
        if let skipped = terminal.inputNotTyped { lines.append("input not typed: \(oneLine(skipped.reason)), \(skipped.bytes) bytes") }
        return lines.joined(separator: "\n") + "\n"
    }

    /// `belfry info`'s client requests (issue 0214): who takes them and the last few, oldest first.
    static func clientRequests(_ state: ClientRequestState) -> String {
        let controller = state.controller
        var lines = [controller.controlled
            ? "client requests: \(controller.app.map(oneLine) ?? "a client without an app name") accepts "
                + (controller.accepts.isEmpty ? "nothing" : controller.accepts.map(oneLine).joined(separator: ", "))
            : "client requests: no client controls this terminal"]
        if state.requests.isEmpty { lines.append("recent requests: -") } else { lines.append("recent requests:") }
        for record in state.requests {
            var line = "  \(record.updatedAt.formatted(.iso8601)) \(oneLine(record.kind)) \(oneLine(record.stage.rawValue))"
            if let answer = record.answer { line += " \(oneLine(answer.rawValue))" }
            if let reason = record.reason { line += " (\(oneLine(reason)))" }
            if let app = record.app { line += " app \(oneLine(app))" }
            lines.append(line + " id \(oneLine(record.id))")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func uptime(_ seconds: Int) -> String {
        switch seconds {
        case ..<60: "\(seconds)s"
        case ..<3600: "\(seconds / 60)m \(seconds % 60)s"
        case ..<86400: "\(seconds / 3600)h \(seconds % 3600 / 60)m"
        default: "\(seconds / 86400)d \(seconds % 86400 / 3600)h"
        }
    }

    /// `belfry limits` (issue 0171).
    static func limits(_ limits: LocalTerminalLimits) -> String {
        let note = limits.activePerCreator == limits.activePerCreatorDefault ? "default" : "default \(limits.activePerCreatorDefault)"
        return "running terminals per device: \(limits.activePerCreator) (\(note); \(limits.activePerCreatorMin) to \(limits.activePerCreatorMax))\n"
            + "agent terminals per device: \(limits.agentPerCreator)\n"
            + "running terminals on the server: \(limits.activeServer)\n"
    }

    /// `belfry status` with no terminal: what the host serves, as aligned lines.
    static func report(_ report: BelfryStatusReport) -> String {
        let variant = BelfryVariant(rawValue: report.variant)
        var lines = [
            "\(variant?.displayName ?? "Belfry") \(report.version) on \(oneLine(report.name)) "
                + (report.instance.map { "(instance \(oneLine($0)), variant \(report.variant)), " } ?? "(variant \(report.variant)), ")
                + "pid \(report.pid), up \(uptime(report.uptimeSeconds))"
                + ((report.handoffs ?? 0) > 0 ? " since its last hand-off (\(report.handoffs ?? 0) so far)" : ""),
        ]
        func row(_ label: String, _ value: String) {
            lines.append("  " + label.padding(toLength: 10, withPad: " ", startingAt: 0) + " " + value)
        }
        if let platform = report.platform { row("platform", platform.summary) }
        let ports = report.ports
        row("web", ports.web.map { "127.0.0.1:\($0)" + (ports.tailnet.map { " (tailnet https \($0))" } ?? " (local only)") } ?? "off")
        row("api", ports.api.map { "port \($0), mutual TLS on every interface" } ?? "off")
        row("socket", ports.socket)
        if let key = report.key {
            row("key pin", "\(key.pinPrefix)… (\(key.protection == "secureEnclave" ? "Secure Enclave" : key.protection) key)")
        }
        let terminals = report.terminals
        let purposes = terminals.runningByPurpose.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }
        row("terminals", "\(terminals.running) running" + (purposes.isEmpty ? "" : " (\(purposes.joined(separator: ", ")))")
            + ", \(terminals.ended) ended")
        let limits = report.limits
        row("limits", "\(limits.server.active) of \(limits.server.limit) running server-wide; per creator \(limits.activePerCreator) "
            + "(\(limits.agentPerCreator) agents), \(limits.createsPerMinute) creates a minute; "
            + "\(limits.observersPerTerminal) observers a terminal")
        if let pairing = report.pairing {
            if pairing.open, let until = pairing.expiresAt {
                row("pairing", "open until \(until.formatted(date: .omitted, time: .standard)), \(pairing.waiting) pairing")
            } else {
                row("pairing", "closed")
            }
        }
        if let devices = report.devices {
            row("paired", devices.isEmpty ? "no devices" : "\(devices.count) device\(devices.count == 1 ? "" : "s")")
            for device in devices {
                lines.append("    \(oneLine(device.name))  \(device.pinPrefix)…  \(device.permissions.joined(separator: ","))")
                for connection in device.dataConnections ?? [] {
                    lines.append("      data since \(connection.connectedAt.formatted(date: .omitted, time: .standard)): "
                                 + subscriptions(connection.subscriptions.count, paused: connection.subscriptions.count(where: \.paused)))
                    for subscription in connection.subscriptions {
                        lines.append("        \(subscription.channel)  \(oneLine(subscription.capability)) \(oneLine(subscription.topic))  "
                                     + (subscription.paused ? "paused" : "live"))
                    }
                }
            }
        }
        if let data = report.dataCounts {
            row("data", "\(data.connections) connection\(data.connections == 1 ? "" : "s"), "
                + subscriptions(data.live + data.paused, paused: data.paused))
        }
        let account = report.account
        row("account", account.enabled
            ? "bound to \(account.issuer ?? "?"), " + (account.ownerBound ? "owner signed in" : "no owner yet")
            : "binding off")
        return lines.joined(separator: "\n") + "\n"
    }

    /// `3 subscriptions (2 live, 1 paused)`.
    static func subscriptions(_ count: Int, paused: Int) -> String {
        "\(count) subscription\(count == 1 ? "" : "s")" + (count == 0 ? "" : " (\(count - paused) live, \(paused) paused)")
    }

    static func seconds(_ duration: Duration) -> String {
        let (seconds, attoseconds) = duration.components
        let milliseconds = attoseconds / 1_000_000_000_000_000
        return milliseconds == 0 ? "\(seconds)s" : String(format: "%.3gs", Double(seconds) + Double(milliseconds) / 1000)
    }

    /// Digits drawn five rows tall in block characters, for a PIN read from across the room.
    /// Anything but an ASCII digit is a blank.
    static func bigDigits(_ text: String) -> [String] {
        let glyphs: [Character: [String]] = [
            "0": ["###", "# #", "# #", "# #", "###"], "1": [" # ", "## ", " # ", " # ", "###"],
            "2": ["###", "  #", "###", "#  ", "###"], "3": ["###", "  #", "###", "  #", "###"],
            "4": ["# #", "# #", "###", "  #", "  #"], "5": ["###", "#  ", "###", "  #", "###"],
            "6": ["###", "#  ", "###", "# #", "###"], "7": ["###", "  #", "  #", "  #", "  #"],
            "8": ["###", "# #", "###", "# #", "###"], "9": ["###", "# #", "###", "  #", "###"],
        ]
        let blank = Array(repeating: "   ", count: 5)
        return (0..<5).map { row in
            text.map { character in
                (glyphs[character] ?? blank)[row].map { $0 == "#" ? "\u{2588}\u{2588}" : "  " }.joined()
            }.joined(separator: "  ")
        }
    }
}

/// Turns terminal output into plain text: escape sequences removed, CRLF to LF, other control
/// characters dropped.
public enum ANSI {
    public static func strip(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        var scalars = text.unicodeScalars.makeIterator()
        var pending = scalars.next()
        while let scalar = pending {
            pending = scalars.next()
            switch scalar.value {
            case 0x1B:
                guard let kind = pending else { break }
                pending = scalars.next()
                switch kind {
                case "[":
                    // CSI: parameters and intermediates, then one final byte in 0x40...0x7E.
                    while let next = pending {
                        pending = scalars.next()
                        if (0x40...0x7E).contains(next.value) { break }
                    }
                case "]", "P", "_", "^", "X":
                    // OSC, DCS and friends: up to BEL or ESC \.
                    while let next = pending {
                        pending = scalars.next()
                        if next.value == 0x07 { break }
                        if next.value == 0x1B {
                            if pending == "\\" { pending = scalars.next() }
                            break
                        }
                    }
                case "(", ")", "*", "+", "#", "%":
                    pending = scalars.next()
                default:
                    break
                }
            case 0x0D:
                if pending == "\n" { continue }
            case 0x0A, 0x09:
                result.append(scalar)
            case 0x00..<0x20, 0x7F, 0x9B:
                break
            default:
                result.append(scalar)
            }
        }
        return String(result)
    }
}

/// `belfry info --json`: the terminal's own fields, plus `clientRequests` (issue 0214) when the
/// server has the route. TerminalInfo itself stays as every other route sends it.
struct TerminalDetails: Encodable {
    var terminal: TerminalInfo
    var clientRequests: ClientRequestState?

    private enum Key: String, CodingKey {
        case clientRequests
    }

    func encode(to encoder: any Encoder) throws {
        try terminal.encode(to: encoder)
        var container = encoder.container(keyedBy: Key.self)
        try container.encodeIfPresent(clientRequests, forKey: .clientRequests)
    }
}
