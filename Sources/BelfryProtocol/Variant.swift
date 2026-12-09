// Variant.swift

import Foundation

/// Which build of Belfry this is. Prod and beta run side by side on one Mac, so each has its own
/// ports, data folder, socket, labels and names, all defined here and nowhere else. The variant
/// is chosen by which executable runs (`belfry-host`, `belfry-host-beta`), never by a flag, so a
/// beta build can't be pointed at prod data. On the network it is a label only, never trust.
public enum BelfryVariant: String, Sendable, Hashable, CaseIterable, Codable {
    case prod
    case beta

    /// The browser UI's loopback port, which Tailscale Serve forwards to.
    public var webPort: UInt16 {
        switch self {
        case .prod: 7621
        case .beta: 7631
        }
    }

    /// The HTTPS port `tailscale serve` listens on for the browser UI.
    public var tailnetPort: UInt16 {
        switch self {
        case .prod: 7620
        case .beta: 7630
        }
    }

    /// The paired-device API (mutual TLS), on every interface.
    public var apiPort: UInt16 {
        switch self {
        case .prod: 7622
        case .beta: 7632
        }
    }

    public var bundleIdentifier: String {
        switch self {
        case .prod: "co.sstools.Belfry"
        case .beta: "co.sstools.Belfry.beta"
        }
    }

    /// `os.Logger` subsystem for the host's own log lines.
    public var logSubsystem: String { bundleIdentifier }

    public var launchAgentLabel: String { bundleIdentifier + ".host" }

    /// scripts/install-agent.sh's agent, which serves prod's ports (prod only).
    public var legacyLaunchAgentLabel: String? { self == .prod ? "co.sstools.belfry-host" : nil }

    public var displayName: String {
        switch self {
        case .prod: "Belfry"
        case .beta: "Belfry Beta"
        }
    }

    /// The app's URL scheme (`<scheme>://open/<window>`), declared in its Info.plist through
    /// `BELFRY_URL_SCHEME` in App/Config.
    public var urlScheme: String { cliExecutableName }

    public var hostExecutableName: String {
        switch self {
        case .prod: "belfry-host"
        case .beta: "belfry-host-beta"
        }
    }

    public var cliExecutableName: String {
        switch self {
        case .prod: "belfry"
        case .beta: "belfry-beta"
        }
    }

    /// Where the host keeps its keys, passkeys, paired devices and socket. Prod keeps the folder
    /// `scripts/install-agent.sh` has always used; moving it to `co.sstools.Belfry` is Belfry.app's
    /// job (issue 0026).
    public var dataFolder: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        switch self {
        case .prod: return support.appendingPathComponent("Belfry")
        case .beta: return support.appendingPathComponent(bundleIdentifier)
        }
    }

    /// The local tier's socket inside a data folder.
    public static func socketPath(in data: URL) -> String {
        data.appendingPathComponent("run/belfry.sock").path
    }

    public var socketPath: String { Self.socketPath(in: dataFolder) }
}
