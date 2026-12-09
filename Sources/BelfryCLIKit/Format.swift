// Format.swift

import BelfryProtocol
import Foundation

enum Format {
    static func creatorName(_ creator: TerminalCreator?) -> String? {
        switch creator {
        case .local(let client): client
        case .device(let name, _): name
        case nil: nil
        }
    }

    static func creator(_ creator: TerminalCreator?) -> String {
        switch creator {
        case .local(let client): "local:\(client)"
        case .device(let name, _): "device:\(name)"
        case nil: "-"
        }
    }

    static func state(_ state: TerminalState) -> String {
        switch state {
        case .running: "running"
        case .exited(let code): "exited \(code)"
        }
    }

    static func attention(_ attention: TerminalAttention) -> String {
        attention.reason.map { "\(attention.level.rawValue): \($0)" } ?? attention.level.rawValue
    }

    static func labels(_ labels: [String: String]) -> String {
        labels.isEmpty ? "-" : labels.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
    }

    static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ").replacingOccurrences(of: "\t", with: " ")
    }

    static func row(_ terminal: TerminalInfo) -> [String] {
        [terminal.id, state(terminal.state), terminal.kind.rawValue, creator(terminal.creator),
         terminal.attention.level.rawValue, oneLine(terminal.title), labels(terminal.labels)]
    }

    static func details(_ terminal: TerminalInfo) -> String {
        var lines = [
            "id: \(terminal.id)",
            "title: \(oneLine(terminal.title))",
            "state: \(state(terminal.state))",
            "kind: \(terminal.kind.rawValue)",
            "creator: \(creator(terminal.creator))",
            "controller: \(terminal.controller ?? "-") (policy \(terminal.controllerPolicy.rawValue), \(terminal.observerCount) observers)",
            "attention: \(oneLine(attention(terminal.attention)))",
            "status: \(terminal.status.map { "\($0.schema) (\($0.body.utf8.count) bytes)" } ?? "-")",
            "labels: \(labels(terminal.labels))",
            "grid: \(terminal.columns)x\(terminal.rows)",
        ]
        if let command = terminal.command { lines.append("command: \(oneLine(command))") }
        if let cwd = terminal.workingDirectory { lines.append("cwd: \(cwd)") }
        if let pid = terminal.pid { lines.append("pid: \(pid)") }
        return lines.joined(separator: "\n") + "\n"
    }

    static func lastLines(_ text: String, _ count: Int) -> String {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.last == "" { lines.removeLast() }
        return lines.suffix(count).joined(separator: "\n")
    }

    static func seconds(_ duration: Duration) -> String {
        let (seconds, attoseconds) = duration.components
        let milliseconds = attoseconds / 1_000_000_000_000_000
        return milliseconds == 0 ? "\(seconds)s" : String(format: "%.3gs", Double(seconds) + Double(milliseconds) / 1000)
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
