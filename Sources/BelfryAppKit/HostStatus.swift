// HostStatus.swift

#if os(macOS)
import BelfryCLIKit
import BelfryProtocol
import Foundation

/// What the menu shows about the variant's belfry-host, from `GET /v1/local/status`.
public enum HostStatus: Sendable, Equatable {
    case unknown
    case running(BelfryStatusReport)
    /// Nothing answers on the socket: the agent isn't installed, is starting, or exited.
    case notRunning
    /// Something answered, but not as expected (a different variant, a refusal, bad JSON).
    case failed(String)

    public init(_ result: Result<BelfryStatusReport, any Error>, variant: BelfryVariant) {
        switch result {
        case .success(let report):
            let served = report.instance ?? report.variant
            self = served == variant.defaultInstance
                ? .running(report)
                : .failed("the socket is served by \(served), not \(variant.defaultInstance)")
        case .failure(let error as LocalTierError):
            if case .unavailable = error { self = .notRunning } else { self = .failed(error.message) }
        case .failure(let error):
            self = .failed("\(error)")
        }
    }

    public var report: BelfryStatusReport? {
        if case .running(let report) = self { report } else { nil }
    }

    /// One line: `Serving on mini:7622 · 3 terminals`.
    public var summary: String {
        switch self {
        case .unknown: "Checking…"
        case .notRunning: "Not running"
        case .failed(let why): "Can't read status: \(why)"
        case .running(let report):
            [Self.serving(report), Self.terminals(report.terminals.running)].joined(separator: " · ")
        }
    }

    static func serving(_ report: BelfryStatusReport) -> String {
        if let api = report.ports.api { return "Serving on \(report.name):\(api)" }
        if let web = report.ports.web { return "Serving \(report.name) on 127.0.0.1:\(web) (no device API)" }
        return "Running on \(report.name)"
    }

    static func terminals(_ count: Int) -> String {
        count == 1 ? "1 terminal" : "\(count) terminals"
    }

    /// The browser UI's address, from the origin the host reports (nil from hosts before 0026).
    public var webURL: URL? {
        guard let report else { return nil }
        if let origin = report.origin, let url = URL(string: origin), url.scheme != nil { return url }
        return nil
    }

    /// Devices pairing now (0 or 1), for a badge on the menu item.
    public var waitingPairings: Int { report?.pairing?.waiting ?? 0 }
}
#endif
