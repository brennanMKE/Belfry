// CLIInstaller.swift

#if os(macOS)
import BelfryProtocol
import Foundation

/// Puts the app's own `belfry` (or `belfry-beta`) on the PATH as a symlink in `/usr/local/bin`
/// to the copy in `Contents/Helpers`, so the command follows the app's updates. Adapted from
/// Batty's CLIInstaller. Running the privileged command is the app's job; this type decides
/// what the state is and what to run.
public struct CLIInstaller: Sendable {
    public enum State: Equatable, Sendable {
        case notInstalled
        case installedHere
        /// A symlink to another copy (an older app location, a build folder, a deleted app).
        case installedElsewhere(String)
        /// A file that isn't a symlink: never replaced.
        case blockedByFile
    }

    public let installPath: String
    public let bundledPath: String
    private let bundlePath: String

    public init(variant: BelfryVariant, bundleURL: URL, installDirectory: String = "/usr/local/bin") {
        installPath = installDirectory + "/" + variant.cliExecutableName
        bundlePath = bundleURL.path(percentEncoded: false)
        bundledPath = bundleURL.appending(path: "Contents/Helpers/\(variant.cliExecutableName)",
                                          directoryHint: .notDirectory).path(percentEncoded: false)
    }

    public var commandName: String { (installPath as NSString).lastPathComponent }

    /// A link into a build folder breaks on the next clean build, and one into a translocated
    /// copy (an app run from Downloads without being moved) disappears at the next launch.
    public var isBundleDurable: Bool {
        !bundlePath.contains("/DerivedData/") && !bundlePath.contains("/Build/Products/")
            && !bundlePath.contains("/AppTranslocation/")
    }

    public var isBundleTranslocated: Bool { bundlePath.contains("/AppTranslocation/") }

    /// Doesn't follow the link at `installPath`, so a dangling link (its app deleted) reads as
    /// installed elsewhere, not as nothing installed.
    public func state(fileManager: FileManager = .default) -> State {
        guard let attributes = try? fileManager.attributesOfItem(atPath: installPath) else { return .notInstalled }
        guard attributes[.type] as? FileAttributeType == .typeSymbolicLink else { return .blockedByFile }
        guard let target = try? fileManager.destinationOfSymbolicLink(atPath: installPath) else { return .notInstalled }
        return target == bundledPath ? .installedHere : .installedElsewhere(target)
    }

    /// The shell command that installs the link, or why it can't be installed. `rm -f` only ever
    /// removes what `state` confirmed is a symlink.
    public func installCommand(fileManager: FileManager = .default) throws(CLIInstallerError) -> String {
        guard fileManager.isExecutableFile(atPath: bundledPath) else { throw .bundledBinaryNotFound }
        guard isBundleDurable else {
            throw isBundleTranslocated ? .bundleTranslocated(bundlePath) : .bundleNotDurable(bundlePath)
        }
        guard state(fileManager: fileManager) != .blockedByFile else { throw .blockedByFile(installPath) }
        let directory = (installPath as NSString).deletingLastPathComponent
        return "mkdir -p \(Self.quoted(directory)) && rm -f \(Self.quoted(installPath)) && ln -s \(Self.quoted(bundledPath)) \(Self.quoted(installPath))"
    }

    /// The shell command that removes the link, or nil when there is nothing to remove.
    public func uninstallCommand(fileManager: FileManager = .default) throws(CLIInstallerError) -> String? {
        switch state(fileManager: fileManager) {
        case .notInstalled: return nil
        case .blockedByFile: throw .blockedByFile(installPath)
        case .installedHere, .installedElsewhere: return "rm -f \(Self.quoted(installPath))"
        }
    }

    static func quoted(_ value: String) -> String {
        "'" + value.replacing("'", with: "'\\''") + "'"
    }
}

public enum CLIInstallerError: Error, LocalizedError, Equatable, Sendable {
    case bundledBinaryNotFound
    case bundleNotDurable(String)
    case bundleTranslocated(String)
    case blockedByFile(String)
    case cancelled
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .bundledBinaryNotFound:
            "The command wasn't found in the app."
        case .bundleNotDurable(let path):
            "This copy runs from a build folder (\(path)). Move the app to /Applications, then install again."
        case .bundleTranslocated(let path):
            "This copy runs from a temporary location (\(path)) because it wasn't moved to /Applications first. Move it to /Applications, open it from there, then install again."
        case .blockedByFile(let path):
            "\(path) already exists and isn't a link Belfry made. Remove it, then install again."
        case .cancelled:
            nil
        case .failed(let reason):
            reason.isEmpty ? "Installing the command failed." : reason
        }
    }
}
#endif
