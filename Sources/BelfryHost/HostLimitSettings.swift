// HostLimitSettings.swift

import BelfryProtocol
import BelfryServer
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

    public init(activePerCreator: Int? = nil) {
        self.activePerCreator = activePerCreator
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

    /// The configured limits with the data folder's settings; an unreadable file is logged and
    /// left as it is.
    static func effective(_ limits: TerminalLimits, data: URL, logger: Logger) -> TerminalLimits {
        do {
            return try load(from: url(in: data)).applied(to: limits, logger: logger)
        } catch {
            logger.error("Can't read \(fileName, privacy: .public): \(String(describing: error), privacy: .public); using the defaults")
            return limits
        }
    }
}
