// LiveStreams.swift

import BelfryIdentity
import BelfryProtocol
import Foundation

/// The terminal streams and data connections a server has open, by the client's key, so
/// unpairing a device or changing its permissions can drop them at once instead of when they
/// next end.
public final class LiveStreams: Sendable {
    public struct Registration: Hashable, Sendable {
        let id: UUID
    }

    /// What was registered: a granted permission reaches a data connection only through a new
    /// `hello`, so it closes data connections and leaves terminal streams open.
    public enum Kind: Hashable, Sendable {
        /// `/v1/stream`.
        case terminal
        /// `/v1/connect`.
        case data
    }

    /// How to close a dropped stream: a `BelfryCloseCode` and a reason.
    public struct Drop: Hashable, Sendable {
        public var code: Int
        public var reason: String

        public init(code: Int, reason: String) {
            self.code = code
            self.reason = reason
        }

        public static let unpaired = Drop(code: BelfryCloseCode.policy, reason: BelfryCloseReason.deviceUnpaired)
        public static let permissionsChanged = Drop(code: BelfryCloseCode.permissionsChanged,
                                                    reason: BelfryCloseReason.permissionsChanged)
    }

    private struct Entry {
        var pin: KeyPin?
        var kind: Kind
        var drop: @Sendable (Drop) -> Void
    }

    private let lock = NSLock()
    nonisolated(unsafe) private var entries: [UUID: Entry] = [:]

    public init() {}

    /// `pin` is nil when the caller can't tell which device the stream belongs to (`BelfryServer`
    /// always knows). `drop` gets the close code and reason.
    public func register(_ pin: KeyPin?, kind: Kind, drop: @escaping @Sendable (Drop) -> Void) -> Registration {
        let id = UUID()
        lock.withLock { entries[id] = Entry(pin: pin, kind: kind, drop: drop) }
        return Registration(id: id)
    }

    public func unregister(_ registration: Registration) {
        lock.withLock { _ = entries.removeValue(forKey: registration.id) }
    }

    public var count: Int { lock.withLock { entries.count } }

    public func count(_ kind: Kind) -> Int { lock.withLock { entries.values.count { $0.kind == kind } } }

    /// Drops the streams of `pin` of the given kinds, and every such stream whose device is
    /// unknown, since it may be `pin`'s. Returns how many were dropped.
    @discardableResult
    public func drop(_ pin: KeyPin, _ drop: Drop = .unpaired, kinds: Set<Kind> = [.terminal, .data]) -> Int {
        let dropped = lock.withLock {
            let matching = entries.filter { ($0.value.pin == nil || $0.value.pin == pin) && kinds.contains($0.value.kind) }
            for id in matching.keys { entries[id] = nil }
            return Array(matching.values)
        }
        for entry in dropped { entry.drop(drop) }
        return dropped.count
    }

    /// Drops every stream with `BelfryCloseCode.policy` and `reason`. Returns how many were dropped.
    @discardableResult
    public func dropAll(reason: String) -> Int {
        let dropped = lock.withLock {
            let all = Array(entries.values)
            entries.removeAll()
            return all
        }
        for entry in dropped { entry.drop(Drop(code: BelfryCloseCode.policy, reason: reason)) }
        return dropped.count
    }
}
