// PromptAlertSettings.swift

import BelfryProtocol
import Foundation
#if canImport(os)
import os
#endif

/// Whether permission prompts are reported to clients (issue 0278), kept in the data folder as
/// `prompts.json`; off when the file is missing or unreadable.
struct PromptAlertSettings: Codable, Sendable, Equatable {
    static let fileName = "prompts.json"

    var enabled: Bool

    static func isEnabled(in data: URL, logger: Logger) -> Bool {
        let url = data.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        do {
            return try JSONDecoder().decodeUntrusted(Self.self, from: Data(contentsOf: url)).enabled
        } catch {
            logger.error("Can't read \(fileName, privacy: .public): \(String(describing: error), privacy: .public); prompt alerts stay off")
            return false
        }
    }

    static func save(_ enabled: Bool, in data: URL) throws {
        let url = data.appendingPathComponent(fileName)
        try JSONEncoder().encode(Self(enabled: enabled)).write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
