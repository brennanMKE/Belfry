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

    /// The terminal and role a `/v1/stream` holds, so a permission change can keep the streams
    /// the device may still hold.
    public struct Target: Sendable {
        public var terminal: TerminalInfo
        public var role: TerminalRole

        public init(terminal: TerminalInfo, role: TerminalRole) {
            self.terminal = terminal
            self.role = role
        }
    }

    /// Whether a stream on a `Target` stays open through a drop.
    public typealias Keep = @Sendable (Target) -> Bool

    private struct Entry {
        var pin: KeyPin?
        var kind: Kind
        var target: Target?
        var drop: @Sendable (Drop) -> Void
    }

    /// Taken before the caller is checked, so a drop that lands between the check and
    /// `register` still reaches the stream (issue 0123).
    public struct Ticket: Sendable {
        let pin: KeyPin?
        let kind: Kind
        let generation: UInt64
        /// Set once the caller is checked for it; a stream without one is dropped by any drop
        /// of its device.
        public var target: Target?
    }

    public enum Admission: Sendable {
        case registered(Registration)
        /// A drop for this stream landed after its ticket was taken: close it with this.
        case dropped(Drop)
    }

    private struct DropKey: Hashable {
        var pin: KeyPin?
        var kind: Kind
    }

    private let lock = NSLock()
    nonisolated(unsafe) private var entries: [UUID: Entry] = [:]
    nonisolated(unsafe) private var generation: UInt64 = 0
    /// The latest drop per device and kind; a nil pin records every drop of that kind, since a
    /// stream of unknown device is dropped with any.
    nonisolated(unsafe) private var drops: [DropKey: (generation: UInt64, drop: Drop)] = [:]
    /// The latest drop per device and kind that kept the streams `keep` allows.
    nonisolated(unsafe) private var narrowDrops: [DropKey: (generation: UInt64, drop: Drop, keep: Keep)] = [:]
    nonisolated(unsafe) private var lastDropAll: (generation: UInt64, drop: Drop)?

    public init() {}

    public func ticket(_ pin: KeyPin?, kind: Kind) -> Ticket {
        lock.withLock { Ticket(pin: pin, kind: kind, generation: generation, target: nil) }
    }

    /// Registers the stream `ticket` was taken for, unless a drop that would have closed it
    /// came after the ticket.
    public func register(_ ticket: Ticket, drop: @escaping @Sendable (Drop) -> Void) -> Admission {
        lock.withLock {
            var candidates = [drops[DropKey(pin: ticket.pin, kind: ticket.kind)], lastDropAll].compactMap { $0 }
            if let narrow = narrowDrops[DropKey(pin: ticket.pin, kind: ticket.kind)],
               !(ticket.target.map(narrow.keep) ?? false) {
                candidates.append((narrow.generation, narrow.drop))
            }
            let missed = candidates.filter { $0.generation > ticket.generation }.max { $0.generation < $1.generation }
            if let missed { return .dropped(missed.drop) }
            let id = UUID()
            entries[id] = Entry(pin: ticket.pin, kind: ticket.kind, target: ticket.target, drop: drop)
            return .registered(Registration(id: id))
        }
    }

    /// `pin` is nil when the caller can't tell which device the stream belongs to (`BelfryServer`
    /// always knows). `drop` gets the close code and reason.
    public func register(_ pin: KeyPin?, kind: Kind, drop: @escaping @Sendable (Drop) -> Void) -> Registration {
        let id = UUID()
        lock.withLock { entries[id] = Entry(pin: pin, kind: kind, target: nil, drop: drop) }
        return Registration(id: id)
    }

    public func unregister(_ registration: Registration) {
        lock.withLock { _ = entries.removeValue(forKey: registration.id) }
    }

    public var count: Int { lock.withLock { entries.count } }

    public func count(_ kind: Kind) -> Int { lock.withLock { entries.values.count { $0.kind == kind } } }

    /// Drops the streams of `pin` of the given kinds, and every such stream whose device is
    /// unknown, since it may be `pin`'s. With `keep`, a stream of `pin` on a target `keep`
    /// allows stays open; one without a target is dropped. Returns how many were dropped.
    @discardableResult
    public func drop(_ pin: KeyPin, _ drop: Drop = .unpaired, kinds: Set<Kind> = [.terminal, .data],
                     keeping keep: Keep? = nil) -> Int {
        let dropped = lock.withLock {
            generation += 1
            for kind in kinds {
                if let keep {
                    narrowDrops[DropKey(pin: pin, kind: kind)] = (generation, drop, keep)
                } else {
                    drops[DropKey(pin: pin, kind: kind)] = (generation, drop)
                }
                drops[DropKey(pin: nil, kind: kind)] = (generation, drop)
            }
            let matching = entries.filter { entry in
                guard entry.value.pin == nil || entry.value.pin == pin, kinds.contains(entry.value.kind) else { return false }
                guard entry.value.pin != nil, let keep, let target = entry.value.target else { return true }
                return !keep(target)
            }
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
            generation += 1
            lastDropAll = (generation, Drop(code: BelfryCloseCode.policy, reason: reason))
            let all = Array(entries.values)
            entries.removeAll()
            return all
        }
        for entry in dropped { entry.drop(Drop(code: BelfryCloseCode.policy, reason: reason)) }
        return dropped.count
    }
}
