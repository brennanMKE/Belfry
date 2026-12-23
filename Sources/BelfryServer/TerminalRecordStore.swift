// TerminalRecordStore.swift

import BelfryIdentity
import BelfryProtocol
import Foundation
#if canImport(os)
import os
#endif

/// A server's terminal records (issue 0097): one JSON file in its data folder, 0600 in a 0700
/// folder, replaced atomically on every change and loaded once. Records of terminals that ended
/// more than `keepEnded` ago are dropped, as are the oldest ended past `maxEnded`. Holds ids,
/// labels and creators, never output or secrets; never logs any of them, or the path. Titles are
/// never kept (issue 0126): programs set them from output, and shells put typed commands in them.
///
/// The file is `{"version": 1, "records": [TerminalRecord...]}`, oldest first.
public final class TerminalRecordStore: @unchecked Sendable {
    public enum Error: Swift.Error, Equatable {
        /// The file exists but can't be read or decoded, or is a newer format.
        case unreadable(String)
        case unwritable(String)
    }

    public static let fileName = "terminal-records.json"
    public static let formatVersion = 1
    /// Seven days.
    public static let defaultKeepEnded: TimeInterval = 7 * 24 * 60 * 60
    public static let defaultMaxEnded = 2_000

    /// Nil keeps the records in memory only.
    public let url: URL?
    public let keepEnded: TimeInterval
    public let maxEnded: Int
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var records: [String: TerminalRecord]

    private struct File: Codable {
        var version: Int
        var records: [TerminalRecord]
    }

    /// Loads `url`, or starts empty when there is no file (ENOENT). Throws `unreadable` for a file
    /// it can't read or decode, rather than starting empty and overwriting it on the next change.
    public init(url: URL, keepEnded: TimeInterval = defaultKeepEnded, maxEnded: Int = defaultMaxEnded,
                now: @escaping @Sendable () -> Date = { Date() }) throws(Error) {
        self.url = url
        self.keepEnded = keepEnded
        self.maxEnded = maxEnded
        self.now = now
        let contents: Data?
        do {
            contents = try PrivateFile.read(url)
        } catch {
            throw .unreadable("\(error)")
        }
        guard let contents else {
            records = [:]
            return
        }
        let file: File
        do {
            file = try Self.decoder.decodeUntrusted(File.self, from: contents)
        } catch {
            throw .unreadable("not a terminal records file")
        }
        guard file.version <= Self.formatVersion else { throw .unreadable("format \(file.version) is newer than this server's") }
        records = Dictionary(file.records.map { ($0.id, Self.untitled($0)) }, uniquingKeysWith: { _, new in new })
        records = Self.pruned(records, keepEnded: keepEnded, maxEnded: maxEnded, now: now()).kept
        if file.records.contains(where: { !$0.title.isEmpty }) { try? write(Self.sorted(records)) }
    }

    private static func untitled(_ record: TerminalRecord) -> TerminalRecord {
        var record = record
        record.title = ""
        return record
    }

    /// Records in memory only, for tests and providers without a data folder.
    public init(records: [TerminalRecord] = [], keepEnded: TimeInterval = defaultKeepEnded, maxEnded: Int = defaultMaxEnded,
                now: @escaping @Sendable () -> Date = { Date() }) {
        url = nil
        self.keepEnded = keepEnded
        self.maxEnded = maxEnded
        self.now = now
        self.records = Dictionary(records.map { ($0.id, Self.untitled($0)) }, uniquingKeysWith: { _, new in new })
    }

    /// Moves an unreadable records file aside, to `terminal-records.unreadable-<time>.json` in the
    /// same folder, so a new one can start without losing it. Returns the new name.
    public static func setAside(_ url: URL, at date: Date = Date()) throws -> String {
        let stamp = ISO8601DateFormatter().string(from: date).replacingOccurrences(of: ":", with: "")
        let name = "terminal-records.unreadable-\(stamp).json"
        try FileManager.default.moveItem(at: url, to: url.deletingLastPathComponent().appending(path: name))
        return name
    }

    public func record(_ id: String) -> TerminalRecord? {
        lock.withLock { records[id] }
    }

    public func records(_ ids: some Sequence<String>) -> [String: TerminalRecord] {
        lock.withLock {
            var found: [String: TerminalRecord] = [:]
            for id in ids { found[id] = records[id] }
            return found
        }
    }

    /// Every record, oldest first.
    public func all() -> [TerminalRecord] {
        lock.withLock { Self.sorted(records) }
    }

    /// Adds or replaces `record`, prunes, and writes. Memory is updated even when the write fails
    /// (`unwritable`), so this server still answers from it.
    public func save(_ record: TerminalRecord) throws(Error) {
        try change { $0[record.id] = Self.untitled(record) }
    }

    /// Drops `id`'s record (a forget). Nothing is written when there was none.
    public func remove(_ id: String) throws(Error) {
        guard lock.withLock({ records[id] != nil }) else { return }
        try change { $0[id] = nil }
    }

    /// At startup: every `running` record whose id isn't in `running` becomes `lost`, ended at
    /// `date`. Returns their ids. Writes (and prunes) even when none changed.
    @discardableResult
    public func markLost(except running: Set<String>, at date: Date) throws(Error) -> [String] {
        var lost: [String] = []
        try change { records in
            for (id, record) in records where record.state == .running && !running.contains(id) {
                var record = record
                record.state = .lost
                record.endedAt = date
                records[id] = record
                lost.append(id)
            }
        }
        return lost.sorted()
    }

    /// Drops expired records and writes when any went. Returns their ids.
    @discardableResult
    public func prune() throws(Error) -> [String] {
        let dropped = lock.withLock { () -> [String] in
            let result = Self.pruned(records, keepEnded: keepEnded, maxEnded: maxEnded, now: now())
            records = result.kept
            return result.dropped
        }
        if !dropped.isEmpty { try change { _ in } }
        return dropped
    }

    /// Changes, prunes and writes under the lock, so writes land in the order of the changes.
    private func change(_ body: (inout [String: TerminalRecord]) -> Void) throws(Error) {
        lock.lock()
        defer { lock.unlock() }
        body(&records)
        records = Self.pruned(records, keepEnded: keepEnded, maxEnded: maxEnded, now: now()).kept
        try write(Self.sorted(records))
    }

    private static var logger: Logger { BelfryLogging.logger("TerminalRecords") }

    private func write(_ records: [TerminalRecord]) throws(Error) {
        guard let url else { return }
        do {
            let data = try Self.encoder.encode(File(version: Self.formatVersion, records: records))
            try PrivateFile.write(data, to: url)
        } catch {
            Self.logger.error("Couldn't save terminal records: \(String(describing: error), privacy: .private)")
            throw .unwritable("\(error)")
        }
    }

    private static func sorted(_ records: [String: TerminalRecord]) -> [TerminalRecord] {
        records.values.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    static func pruned(_ records: [String: TerminalRecord], keepEnded: TimeInterval, maxEnded: Int, now: Date)
        -> (kept: [String: TerminalRecord], dropped: [String]) {
        var kept = records
        var dropped: [String] = []
        let cutoff = now.addingTimeInterval(-keepEnded)
        var ended: [(id: String, at: Date)] = []
        for (id, record) in records where record.state != .running {
            let at = record.endedAt ?? record.createdAt
            if at < cutoff {
                kept[id] = nil
                dropped.append(id)
            } else {
                ended.append((id, at))
            }
        }
        if ended.count > maxEnded {
            for entry in ended.sorted(by: { ($0.at, $0.id) < ($1.at, $1.id) }).prefix(ended.count - maxEnded) {
                kept[entry.id] = nil
                dropped.append(entry.id)
            }
        }
        return (kept, dropped.sorted())
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
