// HostLimitSettings.swift

import BelfryProtocol
import BelfryServer
import BelfryShell
import Foundation
#if canImport(os)
import os
#endif

/// The limits the server's user changed (issue 0171), kept in the data folder as `limits.json`
/// and read at every start, a hand-off's included. Only what was changed is stored; a missing
/// field is the build's default.
public struct HostLimitSettings: Codable, Sendable, Equatable {
    public static let fileName = "limits.json"

    public var activePerCreator: Int?
    /// The output kept per terminal for replay and `since`, in bytes (issue 0192); the default is
    /// `ShellProvider.defaultScrollbackLimit`. Read at start, a hand-off's included.
    public var outputKeptBytes: Int?

    /// What `outputKeptBytes` may be: 64 KiB to 16 MiB.
    public static let outputKeptRange = (64 << 10)...ShellProvider.scrollbackRange.upperBound

    public init(activePerCreator: Int? = nil, outputKeptBytes: Int? = nil) {
        self.activePerCreator = activePerCreator
        self.outputKeptBytes = outputKeptBytes
    }

    /// The default value is stored as none, so a later build's default applies to it.
    public init(_ limits: TerminalLimits) {
        self.activePerCreator = limits.activePerCreator == TerminalLimits.defaultActivePerCreator ? nil : limits.activePerCreator
    }

    public static func url(in data: URL) -> URL { data.appendingPathComponent(fileName) }

    /// The file's settings; none when it is missing. Throws when it can't be read or decoded.
    public static func load(from url: URL) throws -> HostLimitSettings {
        guard FileManager.default.fileExists(atPath: url.path) else { return HostLimitSettings() }
        return try JSONDecoder().decodeUntrusted(HostLimitSettings.self, from: Data(contentsOf: url))
    }

    public func save(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// `limits` with these settings; a value outside its bounds is left out and logged.
    public func applied(to limits: TerminalLimits, logger: Logger) -> TerminalLimits {
        var limits = limits
        if let value = activePerCreator {
            if limits.activePerCreatorRange.contains(value) {
                limits.activePerCreator = value
            } else {
                logger.error("\(Self.fileName, privacy: .public): activePerCreator \(value, privacy: .public) is outside \(limits.activePerCreatorRange.lowerBound, privacy: .public)...\(limits.activePerCreatorRange.upperBound, privacy: .public); using \(limits.activePerCreator, privacy: .public)")
            }
        }
        return limits
    }

    /// `bytes` (the configured output kept per terminal) with this setting; a value outside
    /// `outputKeptRange` is left out and logged.
    public func outputKept(_ bytes: Int, logger: Logger) -> Int {
        guard let value = outputKeptBytes else { return bytes }
        guard Self.outputKeptRange.contains(value) else {
            logger.error("\(Self.fileName, privacy: .public): outputKeptBytes \(value, privacy: .public) is outside \(Self.outputKeptRange.lowerBound, privacy: .public)...\(Self.outputKeptRange.upperBound, privacy: .public); using \(bytes, privacy: .public)")
            return bytes
        }
        return value
    }

    /// The data folder's settings; an unreadable file is logged and read as none, and left as it is.
    static func current(data: URL, logger: Logger) -> HostLimitSettings {
        do {
            return try load(from: url(in: data))
        } catch {
            logger.error("Can't read \(fileName, privacy: .public): \(String(describing: error), privacy: .public); using the defaults")
            return HostLimitSettings()
        }
    }

    /// The configured limits with the data folder's settings; an unreadable file is logged and
    /// left as it is.
    static func effective(_ limits: TerminalLimits, data: URL, logger: Logger) -> TerminalLimits {
        current(data: data, logger: logger).applied(to: limits, logger: logger)
    }

    /// Saves `limits`' `activePerCreator`, keeping the file's other settings. A file that can't
    /// be read is replaced.
    static func save(_ limits: TerminalLimits, to url: URL) throws {
        var settings = (try? load(from: url)) ?? HostLimitSettings()
        settings.activePerCreator = HostLimitSettings(limits).activePerCreator
        try settings.save(to: url)
    }
}
