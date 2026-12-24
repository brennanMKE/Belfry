// PairingCoordinator.swift

import BelfryIdentity
import BelfryPAKE
import BelfryProtocol
import Foundation
#if canImport(os)
import os
#endif
import Synchronization

/// Why a pairing ended without a device, in `PairingCoordinator.Event.failed`.
public enum PairingError: Error, Sendable, Equatable {
    case cancelled
    case expired
    /// The server couldn't save the device to its `PairedDeviceStore`; the pairing failed.
    case storeFailed(String)
}

/// The server side of pairing. The server's user opens a window (`open`); while it is open a
/// device can pair by the PIN the server shows (`startPIN`, see PINPairingCoordinator.swift), and
/// is saved to `devices` once its PIN checks out. One device per window: a completed pairing
/// closes it, unless the window still has preset PINs left (a test server's `--devices`).
public actor PairingCoordinator {
    public struct Limits: Sendable {
        public var window: Duration
        /// PIN pairing: wrong tries per PIN before a new one is shown.
        public var triesPerPIN: Int
        /// PIN pairing: PINs per window; when the last one runs out of tries the window closes.
        public var pinsPerWindow: Int
        /// PIN pairing: how long an answered share may wait for its confirm before another try
        /// is accepted (one try in flight per pairing).
        public var pinTryTimeout: Duration

        public init(window: Duration = .seconds(120), triesPerPIN: Int = 3, pinsPerWindow: Int = 3,
                    pinTryTimeout: Duration = .seconds(30)) {
            self.window = window
            self.triesPerPIN = triesPerPIN
            self.pinsPerWindow = pinsPerWindow
            self.pinTryTimeout = pinTryTimeout
        }
    }

    /// A device pairing by PIN: show `pin` (and who asks) until the pairing ends.
    public struct PINRequest: Sendable, Equatable, Identifiable {
        /// The pairing ID.
        public var id: String
        public var deviceName: String
        /// The device's key, from its TLS client certificate.
        public var keyPin: KeyPin
        /// Four digits. Shown to the person; never logged.
        public var pin: String
        public var triesLeft: Int
        /// PINs the window may still issue after this one.
        public var pinsLeft: Int

        public init(id: String, deviceName: String, keyPin: KeyPin, pin: String, triesLeft: Int, pinsLeft: Int) {
            self.id = id
            self.deviceName = deviceName
            self.keyPin = keyPin
            self.pin = pin
            self.triesLeft = triesLeft
            self.pinsLeft = pinsLeft
        }
    }

    public enum Event: Sendable, Equatable {
        case opened(expiresAt: Date)
        /// A PIN to show: a device asked to pair by PIN, or its PIN ran out of tries and this one
        /// replaces it (same `id`).
        case pinIssued(PINRequest)
        /// A wrong PIN try; `triesLeft` remain on the PIN showing.
        case pinTryFailed(id: String, triesLeft: Int)
        case paired(PairedDevice)
        case failed(id: String, PairingError)
        case closed
    }

    public nonisolated let serverName: String
    public nonisolated let serverPin: KeyPin
    public nonisolated let devices: any PairedDeviceStore
    public nonisolated let limits: Limits
    /// The server's device key, X9.63 (65 bytes): the key its TLS certificate carries. PIN pairing
    /// needs it; without it the server offers no pairing (`offersPIN` is false).
    public nonisolated let serverPublicKey: Data?
    nonisolated let now: @Sendable () -> Date
    private let schedulesExpiry: Bool

    private var expiresAt: Date? {
        didSet { deadline.withLock { $0 = expiresAt } }
    }
    /// `expiresAt`, readable outside the actor: the TLS layer asks synchronously.
    private nonisolated let deadline = Mutex<Date?>(nil)
    private var generation = 0
    private var subscribers: [UUID: AsyncStream<Event>.Continuation] = [:]
    private var expiryTask: Task<Void, Never>?

    /// The window's PIN pairing: one device per window.
    struct PINState {
        let id: String
        let deviceName: String
        let clientPublicKey: Data
        let keyPin: KeyPin
        var pin: String
        var triesLeft: Int
        /// The answered share waiting for its confirm.
        var server: PINPairing.Server?
        var answeredAt: Date?
        /// `pin` is the first of `presetPINs`.
        var usesPreset = false
    }
    var pinState: PINState?
    /// PINs issued in this window.
    var pinsIssued = 0
    /// The PINs shown instead of random ones, one pairing each, in order, until the first window
    /// ends or wrong tries on them use up `presetTriesLeft`.
    var presetPINs: [String]
    /// Wrong tries left on the preset PINs, all of them together: `limits.triesPerPIN`.
    var presetTriesLeft: Int
    /// What a newly paired device is given; a known key keeps its own.
    let newDevicePermissions: DevicePermissions

    static var logger: Logger { BelfryLogging.logger("Pairing") }

    /// `now` and `schedulesExpiry` are for tests: with `schedulesExpiry` false nothing closes the
    /// window on time, and the test calls `expireIfNeeded()` after moving `now` past it.
    ///
    /// `serverPublicKey` (the server's device key, X9.63) enables PIN pairing.
    ///
    /// `presetPIN` (four digits) is the PIN in place of a random one: a throwaway test server prints
    /// it at start, so no person reads it off a screen (issue 0215). `presetPINs` are more of them
    /// (issue 0219), after `presetPIN`: each pairs one device, in order (a pairing is shown the first
    /// one not used yet), and the window stays open until the last one paired. They hold until the
    /// first window ends or wrong tries on them reach `limits.triesPerPIN`, counted across all of
    /// them (as one PIN's tries); after that every PIN is random. A pairing cancelled keeps them.
    /// Anything but four digits, and a repeat, is ignored.
    ///
    /// `newDevicePermissions` is what a device pairing for the first time gets; only the test
    /// server sets anything but `.standard` (`--permissions`, issue 0217).
    public init(serverName: String, serverPin: KeyPin, devices: any PairedDeviceStore, limits: Limits = Limits(),
                serverPublicKey: Data? = nil, now: @escaping @Sendable () -> Date = Date.init, schedulesExpiry: Bool = true,
                presetPIN: String? = nil, presetPINs: [String] = [], newDevicePermissions: DevicePermissions = .standard) {
        var presets: [String] = []
        for pin in [presetPIN].compactMap({ $0 }) + presetPINs where PINPairing.isPIN(pin) && !presets.contains(pin) {
            presets.append(pin)
        }
        self.presetPINs = presets
        self.presetTriesLeft = limits.triesPerPIN
        self.newDevicePermissions = newDevicePermissions
        self.serverName = serverName
        self.serverPin = serverPin
        self.devices = devices
        self.limits = limits
        self.serverPublicKey = serverPublicKey
        self.now = now
        self.schedulesExpiry = schedulesExpiry
    }

    // MARK: - The server's user

    /// Opens a pairing window for `window` (default `limits.window`), or restarts the open one
    /// with a fresh PIN count.
    @discardableResult
    public func open(for window: Duration? = nil) -> Date {
        let window = window ?? limits.window
        endWindow(failing: .cancelled, announce: false)
        generation += 1
        let deadline = now().addingTimeInterval(window.seconds)
        expiresAt = deadline
        if schedulesExpiry {
            let current = generation
            expiryTask = Task { [weak self] in
                try? await Task.sleep(for: window)
                await self?.expire(generation: current)
            }
        }
        Self.logger.notice("\(LogText.pairingOpened(seconds: Int(window.seconds)), privacy: .public)")
        emit(.opened(expiresAt: deadline))
        return deadline
    }

    public func close() {
        endWindow(failing: .cancelled, announce: true, why: "closed on the server")
    }

    /// When the open window closes; nil while closed.
    public var windowExpiresAt: Date? { isOpen ? expiresAt : nil }

    public var isOpen: Bool {
        guard let expiresAt else { return false }
        return now() < expiresAt
    }

    /// Whether a device that isn't paired yet may connect, to pair: true while the window is
    /// open. Synchronous, for the TLS client-certificate check.
    public nonisolated var acceptsNewDevices: Bool {
        guard let deadline = deadline.withLock({ $0 }) else { return false }
        return now() < deadline
    }

    /// Fails the pairing under way and closes the window when its time is up.
    public func expireIfNeeded() {
        guard let expiresAt, now() >= expiresAt else { return }
        endWindow(failing: .expired, announce: true, why: "expired")
    }

    /// Pairing events for the host's UI. Each call is a new subscriber.
    public func events() -> AsyncStream<Event> {
        let (stream, continuation) = AsyncStream<Event>.makeStream(bufferingPolicy: .bufferingNewest(64))
        let id = UUID()
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.unsubscribe(id) }
        }
        return stream
    }

    // MARK: - Helpers

    func endWindow(failing error: PairingError, announce: Bool, why: String = "reopened") {
        let wasOpen = expiresAt != nil
        if wasOpen { presetPINs = [] }
        if let pinState { emit(.failed(id: pinState.id, error)) }
        pinState = nil
        pinsIssued = 0
        expiryTask?.cancel()
        expiryTask = nil
        expiresAt = nil
        if wasOpen && announce {
            Self.logger.notice("\(LogText.pairingClosed(why), privacy: .public)")
            emit(.closed)
        }
    }

    private func expire(generation expected: Int) {
        guard generation == expected, expiresAt != nil else { return }
        endWindow(failing: .expired, announce: true, why: "expired")
    }

    /// Why a pairing failed, for the log: never the PIN or a key.
    static func reason(_ error: PairingError) -> String {
        switch error {
        case .cancelled: "cancelled"
        case .expired: "the window closed"
        case .storeFailed: "the server couldn't save the device"
        }
    }

    func emit(_ event: Event) {
        for continuation in subscribers.values { continuation.yield(event) }
    }

    private func unsubscribe(_ id: UUID) {
        subscribers[id] = nil
    }
}

extension Duration {
    var seconds: TimeInterval {
        let parts = components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }
}
