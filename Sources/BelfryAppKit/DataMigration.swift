// DataMigration.swift

#if os(macOS)
import Foundation
import os

/// Moves prod's data once from install-agent.sh's `…/Belfry` to `…/co.sstools.Belfry`: passkeys,
/// the device key, paired devices and the account binding, so pairings and passkeys survive the
/// switch to Belfry.app. Run only with no belfry-host using either folder (after the legacy agent
/// is removed, before the app's agent is registered). The old `bin/` (install-agent.sh's
/// binaries) and `run/` (a stale socket) stay behind.
public struct DataMigration: Sendable {
    public enum State: Sendable, Equatable {
        /// Nothing to move: no legacy folder, or it holds nothing worth moving.
        case notNeeded
        case needed
        /// `destination` carries the marker.
        case done
        /// `destination` already has data of its own; moving could overwrite it, so nothing is.
        case conflict([String])
    }

    public enum Error: Swift.Error, Equatable, CustomStringConvertible {
        case conflict([String])
        case failed(String)

        public var description: String {
            switch self {
            case .conflict(let names): "the new data folder already holds \(names.joined(separator: ", "))"
            case .failed(let why): why
            }
        }
    }

    public static let marker = ".migrated-from-legacy"
    public static let leftBehind: Set<String> = ["bin", "run", ".DS_Store"]

    public let legacy: URL
    public let destination: URL

    public init(legacy: URL, destination: URL) {
        self.legacy = legacy
        self.destination = destination
    }

    /// Nil for beta, which has no legacy folder.
    public init?(layout: BelfryAppLayout) {
        guard let legacy = layout.legacyDataFolder else { return nil }
        self.init(legacy: legacy, destination: layout.dataFolder)
    }

    private static let logger = Logger(subsystem: "co.sstools.Belfry", category: "migration")

    public var state: State {
        let files = FileManager.default
        if files.fileExists(atPath: destination.appendingPathComponent(Self.marker).path) { return .done }
        guard !movable.isEmpty else { return .notNeeded }
        let existing = Self.entries(of: destination).filter { !Self.leftBehind.contains($0) }
        return existing.isEmpty ? .needed : .conflict(existing)
    }

    /// The legacy entries that would move.
    public var movable: [String] {
        Self.entries(of: legacy).filter { !Self.leftBehind.contains($0) }
    }

    /// Moves `movable` and writes the marker; returns what moved. Does nothing when not needed or
    /// done; throws on a conflict.
    @discardableResult
    public func run() throws(Error) -> [String] {
        switch state {
        case .notNeeded, .done: return []
        case .conflict(let names): throw .conflict(names)
        case .needed: break
        }
        let files = FileManager.default
        let names = movable
        do {
            try files.createDirectory(at: destination, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: destination.path)
            for name in names {
                try files.moveItem(at: legacy.appendingPathComponent(name), to: destination.appendingPathComponent(name))
            }
            let note = "Moved from \(legacy.path) by Belfry.app on \(ISO8601DateFormatter().string(from: Date()))\n"
            try Data(note.utf8).write(to: destination.appendingPathComponent(Self.marker))
        } catch {
            Self.logger.error("data migration failed: \(error.localizedDescription, privacy: .public)")
            throw .failed(error.localizedDescription)
        }
        Self.logger.info("moved \(names.count) items to the app's data folder")
        return names
    }

    static func entries(of folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }
}
#endif
