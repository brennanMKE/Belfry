// AppLink.swift

#if canImport(AppKit)
import AppKit
#endif
import BelfryProtocol
import Foundation

/// `<scheme>://open/<window>`: how `belfry app open` asks Belfry.app to show a window. The
/// scheme is the variant's (`belfry`, `belfry-beta`); the app accepts the schemes its own
/// Info.plist declares.
public struct AppLink: Sendable, Equatable {
    public enum Window: String, Sendable, CaseIterable {
        case status
        case pairing
        case devices
    }

    public let window: Window

    public init(window: Window) {
        self.window = window
    }

    /// Nil for anything but `open` with no path, `/` or one of the windows.
    public init?(url: URL, schemes: Set<String>) {
        guard let scheme = url.scheme?.lowercased(), schemes.contains(scheme), url.host?.lowercased() == "open" else { return nil }
        let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        guard let window = path.isEmpty ? .status : Window(rawValue: path) else { return nil }
        self.window = window
    }

    public func url(scheme: String) -> URL {
        URL(string: "\(scheme)://open/\(window.rawValue)")!
    }

    public func url(_ variant: BelfryVariant) -> URL { url(scheme: variant.urlScheme) }

    /// The URL schemes an Info.plist's `CFBundleURLTypes` declares, lowercased.
    public static func schemes(info: [String: Any]) -> Set<String> {
        let types = info["CFBundleURLTypes"] as? [[String: Any]] ?? []
        return Set(types.flatMap { ($0["CFBundleURLSchemes"] as? [String]) ?? [] }.map { $0.lowercased() })
    }
}

/// Opens a URL in the app with a bundle id; `belfry app open` uses it.
public protocol AppOpener: Sendable {
    /// Throws `AppOpenerError.notInstalled` when no app has `bundleIdentifier`.
    func open(_ url: URL, bundleIdentifier: String) async throws
}

public enum AppOpenerError: Error, Sendable, Equatable {
    case notInstalled
    case failed(String)
}

#if canImport(AppKit)
/// Launch Services, through NSWorkspace: no process is spawned. The URL goes to the app found
/// for the bundle id, so another app claiming the scheme never gets it.
public struct WorkspaceAppOpener: AppOpener {
    public init() {}

    public func open(_ url: URL, bundleIdentifier: String) async throws {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) else {
            throw AppOpenerError.notInstalled
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        do {
            _ = try await NSWorkspace.shared.open([url], withApplicationAt: app, configuration: configuration)
        } catch {
            throw AppOpenerError.failed(error.localizedDescription)
        }
    }
}
#endif

/// The default outside the executables: tests pass a fake.
public struct UnavailableAppOpener: AppOpener {
    public init() {}

    public func open(_ url: URL, bundleIdentifier: String) async throws {
        throw AppOpenerError.failed("this build can't open apps")
    }
}
