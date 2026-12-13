// StatusRows.swift

#if os(macOS)
import BelfryProtocol
import Foundation

/// The Status window's contents: a headline and label/value rows.
public struct StatusRows: Sendable, Equatable {
    public struct Row: Sendable, Equatable {
        public let label: String
        public let value: String

        public init(_ label: String, _ value: String) {
            self.label = label
            self.value = value
        }
    }

    public let headline: String
    public let rows: [Row]

    /// `origin` is nil until launchd has been asked.
    public init(status: HostStatus, origin: ServerOrigin?, variant: BelfryVariant, now: Date = Date()) {
        switch status {
        case .unknown:
            headline = "Checking belfry-host…"
            rows = []
        case .notRunning:
            headline = "\(variant.hostExecutableName) isn't running"
            rows = [Row("Socket", "nothing answers")]
        case .failed(let why):
            headline = "Can't read \(variant.hostExecutableName)'s status"
            rows = [Row("Error", why)]
        case .running(let report):
            headline = "\(variant.hostExecutableName) is running"
            var rows = [
                Row("Started", origin.map { Self.started($0, report: report, now: now) } ?? "checking…"),
                Row("Process", "pid \(report.pid), version \(report.version)"),
                Row("Name", report.name),
                Row("Ports", Self.ports(report.ports)),
                Row("Paired devices", report.devices.map { Self.count($0.count, "device") } ?? "device API off"),
                Row("Terminals", Self.terminals(report.terminals)),
            ]
            rows += Self.data(report)
            if let pairing = report.pairing, pairing.open || pairing.waiting > 0 {
                rows.append(Row("Pairing", Self.pairing(pairing, now: now)))
            }
            self.rows = rows
        }
    }

    static func started(_ origin: ServerOrigin, report: BelfryStatusReport, now: Date) -> String {
        let at = report.startedAt.formatted(date: .abbreviated, time: .shortened)
        switch origin {
        case .unknown: return at
        default: return "\(origin.description), \(at)"
        }
    }

    static func ports(_ ports: BelfryStatusReport.Ports) -> String {
        var parts: [String] = []
        if let web = ports.web { parts.append("web 127.0.0.1:\(web)") }
        if let tailnet = ports.tailnet { parts.append("tailnet \(tailnet)") }
        parts.append(ports.api.map { "device API \($0)" } ?? "device API off")
        return parts.joined(separator: " · ")
    }

    static func terminals(_ terminals: BelfryStatusReport.Terminals) -> String {
        var text = "\(terminals.running) running"
        let purposes = terminals.runningByPurpose.filter { $0.value > 0 }.sorted { $0.key < $1.key }
        if purposes.count > 1 || (purposes.count == 1 && purposes[0].key != "user") {
            text += " (" + purposes.map { "\($0.value) \($0.key)" }.joined(separator: ", ") + ")"
        }
        if terminals.ended > 0 { text += ", \(terminals.ended) ended" }
        return text
    }

    /// A summary row of counts, then one row per device with open data connections listing each
    /// subscription's service, topic and state (never its parameters).
    static func data(_ report: BelfryStatusReport) -> [Row] {
        guard let counts = report.dataCounts else { return [] }
        let subscriptions = counts.live + counts.paused
        var summary = count(counts.connections, "connection")
        if subscriptions > 0 {
            summary += " · " + count(subscriptions, "subscription") + " (\(counts.live) live, \(counts.paused) paused)"
        }
        var rows = [Row("Data", summary)]
        for device in report.devices ?? [] {
            guard let connections = device.dataConnections, !connections.isEmpty else { continue }
            let lines = connections.flatMap(\.subscriptions).map { "\($0.capability) \($0.topic) · \($0.paused ? "paused" : "live")" }
            rows.append(Row(DisplayText.oneLine(device.name), lines.isEmpty ? "connected, no subscriptions" : lines.joined(separator: "\n")))
        }
        return rows
    }

    static func pairing(_ pairing: BelfryStatusReport.Pairing, now: Date) -> String {
        var parts: [String] = []
        if pairing.open {
            parts.append(pairing.expiresAt.map { "open, \(PairingDisplay.remaining(until: $0, now: now))" } ?? "open")
        }
        if pairing.waiting > 0 { parts.append(count(pairing.waiting, "device") + " pairing") }
        return parts.joined(separator: " · ")
    }

    static func count(_ count: Int, _ noun: String) -> String {
        count == 1 ? "1 \(noun)" : "\(count) \(noun)s"
    }
}
#endif
