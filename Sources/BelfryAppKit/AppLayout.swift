// AppLayout.swift

#if os(macOS)
import BelfryCLIKit
import BelfryProtocol
import Foundation

/// Where Belfry.app's pieces are for one variant: its LaunchAgent, the data folder the agent's
/// belfry-host is told to use, and the local socket the app reads status from. Prod moves its
/// data from `…/Belfry` (scripts/install-agent.sh's folder, still `BelfryVariant.prod`'s default)
/// to `…/co.sstools.Belfry`, so the app's agent passes `--data` explicitly; beta already uses its
/// bundle-id folder.
public struct BelfryAppLayout: Sendable, Equatable {
    public let variant: BelfryVariant
    /// `~/Library/Application Support`.
    public let applicationSupport: URL
    /// `~/Library/LaunchAgents`.
    public let launchAgents: URL

    public init(variant: BelfryVariant, home: URL = URL(fileURLWithPath: NSHomeDirectory())) {
        self.variant = variant
        applicationSupport = home.appendingPathComponent("Library/Application Support")
        launchAgents = home.appendingPathComponent("Library/LaunchAgents")
    }

    public var dataFolder: URL { applicationSupport.appendingPathComponent(variant.bundleIdentifier) }

    /// The data folder for the plist, in launchd's terms: belfry-host expands the `~`.
    public var dataArgument: String { "~/Library/Application Support/" + variant.bundleIdentifier }

    public var socketPath: String { BelfryVariant.socketPath(in: dataFolder) }

    public var agentLabel: String { variant.launchAgentLabel }
    /// The plist's name in `Contents/Library/LaunchAgents`, for `SMAppService.agent(plistName:)`.
    public var agentPlistName: String { agentLabel + ".plist" }

    /// The folder install-agent.sh used, migrated once into `dataFolder` (prod only).
    public var legacyDataFolder: URL? {
        variant == .prod ? applicationSupport.appendingPathComponent("Belfry") : nil
    }

    /// install-agent.sh's agent, which serves the same ports as prod (prod only).
    public var legacyAgentLabel: String? { variant.legacyLaunchAgentLabel }

    public var legacyAgentPlist: URL? {
        legacyAgentLabel.map { launchAgents.appendingPathComponent($0 + ".plist") }
    }

    /// The legacy agent's socket, to count the terminals removing it would end.
    public var legacySocketPath: String? { legacyDataFolder.map { BelfryVariant.socketPath(in: $0) } }

    /// The agent's arguments after the program. Only prod needs any (see the type's note).
    public var hostArguments: [String] {
        variant == .prod ? ["--data", dataArgument] : []
    }

    /// The LaunchAgent the bundle carries; `App/Config/LaunchAgents/<label>.plist` must equal it.
    public var launchAgentPlist: [String: AnyHashable] {
        [
            "Label": agentLabel,
            "BundleProgram": "Contents/Helpers/" + variant.hostExecutableName,
            "ProgramArguments": [variant.hostExecutableName] + hostArguments,
            "AssociatedBundleIdentifiers": [variant.bundleIdentifier],
            "RunAtLoad": true,
            // Restarted after a crash only: `belfry server stop` (SIGTERM, exit 0) leaves it stopped.
            "KeepAlive": ["SuccessfulExit": false] as [String: AnyHashable],
            "ThrottleInterval": 10,
            "ProcessType": "Interactive",
            "Umask": 63,
        ]
    }

    /// `tailscale serve` for the browser UI; the app shows it rather than running it.
    public var tailscaleServeCommand: String {
        "tailscale serve --bg --https=\(variant.tailnetPort) http://127.0.0.1:\(variant.webPort)"
    }

    /// An admin client of the variant's socket: pairing, devices, status, hand-off.
    public func adminClient() -> UnixSocketLocalTierClient {
        UnixSocketLocalTierClient(socketPath: socketPath, client: BelfryLocalAdmin.client)
    }
}

extension BelfryVariant {
    /// The variant whose app has `bundleIdentifier`; nil for anything else.
    public init?(bundleIdentifier: String?) {
        guard let variant = Self.allCases.first(where: { $0.bundleIdentifier == bundleIdentifier }) else { return nil }
        self = variant
    }
}
#endif
