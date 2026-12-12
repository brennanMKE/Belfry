// PairingCoordinator.swift

import BelfryIdentity
import BelfryPAKE
import BelfryProtocol
import Foundation
#if canImport(os)
import os
#endif
import Synchronization

public enum PairingError: Error, Sendable, Equatable {
    /// The server's user hasn't opened pairing, or the window has closed.
    case notOpen
    /// This window has had its share of pairing attempts.
    case tooManyAttempts
    case unknownPairing
    case invalidRequest(String)
    /// The revealed nonce isn't the one the client committed to.
    case commitmentMismatch
    /// The client couldn't prove it holds the key it asked to pair.
    case badSignature
    /// The connection's client certificate isn't the key the client asked to pair.
    case keyMismatch
    case rejected
    case cancelled
    case expired
    /// The server couldn't save the device to its `PairedDeviceStore`; the pairing failed.
    case storeFailed(String)
}

/// The server side of pairing. The server's user opens a window (`open`); while it is open a
/// client can start a pairing, both screens show the same code, and the device is saved to
/// `devices` once the user on each side has confirmed it. One device per window: a completed
/// pairing closes it.
public actor PairingCoordinator {
    public struct Limits: Sendable {
        public var window: Duration
        /// Pairings a client may start in one window, finished or not.
        public var maxAttempts: Int

        /// PIN pairing: wrong tries per PIN before a new one is shown.
        public var triesPerPIN: Int
        /// PIN pairing: PINs per window; when the last one runs out of tries the window closes.
        public var pinsPerWindow: Int
        /// PIN pairing: how long an answered share may wait for its confirm before another try
        /// is accepted (one try in flight per pairing).
        public var pinTryTimeout: Duration

        public init(window: Duration = .seconds(120), maxAttempts: Int = 5, triesPerPIN: Int = 3, pinsPerWindow: Int = 3,
                    pinTryTimeout: Duration = .seconds(30)) {
            self.window = window
            self.maxAttempts = maxAttempts
            self.triesPerPIN = triesPerPIN
            self.pinsPerWindow = pinsPerWindow
            self.pinTryTimeout = pinTryTimeout
        }
    }

    /// A pairing waiting for the server's user: show `code` and the device's name, then call
    /// `confirm` or `reject`.
    public struct Request: Sendable, Equatable, Identifiable {
        public var id: String
        public var deviceName: String
        public var pin: KeyPin
        public var code: String

        public init(id: String, deviceName: String, pin: KeyPin, code: String) {
            self.id = id
            self.deviceName = deviceName
            self.pin = pin
            self.code = code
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
        case request(Request)
        /// A PIN to show: a device asked to pair by PIN, or its PIN ran out of tries and this one
        /// replaces it (same `id`).
        case pinIssued(PINRequest)
        /// A wrong PIN try; `triesLeft` remain on the PIN showing.
        case pinTryFailed(id: String, triesLeft: Int)
        /// The client's user confirmed the code; the pairing waits for the server's user.
        case clientConfirmed(id: String)
        case paired(PairedDevice)
        case failed(id: String, PairingError)
        case closed
    }

    public nonisolated let serverName: String
    public nonisolated let serverPin: KeyPin
    public nonisolated let devices: any PairedDeviceStore
    public nonisolated let limits: Limits
    /// The server's device key, X9.63 (65 bytes): the key its TLS certificate carries. PIN pairing
    /// needs it; without it the server offers code pairing only.
    public nonisolated let serverPublicKey: Data?
    /// The pairing methods configured; `offersPIN` is what is served.
    public nonisolated let methods: Set<PairingMethod>
    nonisolated let now: @Sendable () -> Date
    private let schedulesExpiry: Bool

    private struct Pending {
        var deviceName: String
        var publicKey: Data
        var pin: KeyPin
        var commitment: Data
        var serverNonce: Data
        var code: String?
        var serverConfirmed = false
        var clientConfirmed = false
        var waiters: [CheckedContinuation<Result<PairingResult, PairingError>, Never>] = []
    }

    private var expiresAt: Date? {
        didSet { deadline.withLock { $0 = expiresAt } }
    }
    /// `expiresAt`, readable outside the actor: the TLS layer asks synchronously.
    private nonisolated let deadline = Mutex<Date?>(nil)
    private var generation = 0
    private var attempts = 0
    private var pending: [String: Pending] = [:]
    /// Why each of this window's failed pairings failed, so a client asking later is told.
    private var outcomes: [String: PairingError] = [:]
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
    }
    var pinState: PINState?
    /// PINs issued in this window.
    var pinsIssued = 0

    static var logger: Logger { BelfryLogging.logger("Pairing") }

    /// `now` and `schedulesExpiry` are for tests: with `schedulesExpiry` false nothing closes the
    /// window on time, and the test calls `expireIfNeeded()` after moving `now` past it.
    ///
    /// `serverPublicKey` (the server's device key, X9.63) enables PIN pairing when `methods`
    /// includes `.pin`; `methods` `[.code]` serves a code-only server.
    public init(serverName: String, serverPin: KeyPin, devices: any PairedDeviceStore, limits: Limits = Limits(),
                serverPublicKey: Data? = nil, methods: Set<PairingMethod> = [.code, .pin],
                now: @escaping @Sendable () -> Date = Date.init, schedulesExpiry: Bool = true) {
        self.serverName = serverName
        self.serverPin = serverPin
        self.devices = devices
        self.limits = limits
        self.serverPublicKey = serverPublicKey
        self.methods = methods
        self.now = now
        self.schedulesExpiry = schedulesExpiry
    }

    // MARK: - The server's user

    /// Opens a pairing window for `window` (default `limits.window`), or restarts the open one
    /// with a fresh attempt count.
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

    /// Pairings whose code is showing and that the server's user hasn't answered.
    public var requests: [Request] {
        pending.compactMap { id, entry in
            guard let code = entry.code, !entry.serverConfirmed else { return nil }
            return Request(id: id, deviceName: entry.deviceName, pin: entry.pin, code: code)
        }
    }

    /// The server's user confirmed the code. Returns the device once the client's user has
    /// confirmed too, nil while that is outstanding.
    @discardableResult
    public func confirm(_ id: String) throws(PairingError) -> PairedDevice? {
        try checkOpen()
        guard var entry = pending[id], entry.code != nil else { throw .unknownPairing }
        entry.serverConfirmed = true
        pending[id] = entry
        Self.logger.notice("\(LogText.pairingConfirmed(id, by: "server's user"), privacy: .public)")
        return try completeIfConfirmed(id)
    }

    public func reject(_ id: String) {
        fail(id, .rejected)
    }

    /// Fails pending pairings and closes the window when its time is up.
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

    // MARK: - The client, over HTTP

    /// Step 1. `connectionPin` is the key of the connection's client certificate (nil only on a
    /// cleartext connection); when known it must be the key being paired.
    public func start(_ request: PairingStartRequest, connectionPin: KeyPin?) throws(PairingError) -> PairingStartResponse {
        expireIfNeeded()
        try checkOpen()
        guard attempts < limits.maxAttempts else { throw .tooManyAttempts }
        let name = request.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 64 else { throw .invalidRequest("device name must be 1 to 64 characters") }
        guard request.publicKey.count == 65, request.publicKey.first == 0x04 else {
            throw .invalidRequest("public key must be an uncompressed P-256 point")
        }
        guard request.nonceCommitment.count == 32 else { throw .invalidRequest("nonce commitment must be 32 bytes") }
        let pin = KeyPin(publicKeyBytes: request.publicKey)
        if let connectionPin, connectionPin != pin { throw .keyMismatch }
        guard pin != serverPin else { throw .invalidRequest("a device can't pair with itself") }
        attempts += 1
        let id = UUID().uuidString
        let serverNonce = PairingCode.makeNonce()
        pending[id] = Pending(deviceName: name, publicKey: request.publicKey, pin: pin,
                              commitment: request.nonceCommitment, serverNonce: serverNonce)
        Self.logger.notice("\(LogText.pairingStarted(id, device: name, pinHex: pin.hex), privacy: .public)")
        return PairingStartResponse(pairingID: id, serverName: serverName, serverKeyHash: serverPin.hex,
                                    serverNonce: serverNonce, expiresAt: expiresAt!)
    }

    /// Step 2. After this both screens show the code.
    public func reveal(_ id: String, _ request: PairingRevealRequest) throws(PairingError) {
        expireIfNeeded()
        try checkOpen()
        if let outcome = outcomes[id] { throw outcome }
        guard var entry = pending[id], entry.code == nil else { throw .unknownPairing }
        guard request.nonce.count == PairingCode.nonceLength, PairingCode.commitment(to: request.nonce) == entry.commitment else {
            fail(id, .commitmentMismatch)
            throw .commitmentMismatch
        }
        let message = PairingCode.proofMessage(serverPin: serverPin, clientPin: entry.pin,
                                               serverNonce: entry.serverNonce, clientNonce: request.nonce)
        guard PairingCode.verify(request.signature, of: message, publicKey: entry.publicKey) else {
            fail(id, .badSignature)
            throw .badSignature
        }
        let code = PairingCode.derive(serverPin: serverPin, clientPin: entry.pin,
                                      serverNonce: entry.serverNonce, clientNonce: request.nonce)
        entry.code = code
        pending[id] = entry
        Self.logger.notice("\(LogText.pairingRequest(id, device: entry.deviceName, pinHex: entry.pin.hex), privacy: .public)")
        emit(.request(Request(id: id, deviceName: entry.deviceName, pin: entry.pin, code: code)))
    }

    /// Step 3. The client's user confirmed the code; waits for the server's user, until the
    /// window closes.
    public func clientConfirm(_ id: String) async throws(PairingError) -> PairingResult {
        expireIfNeeded()
        try checkOpen()
        if let outcome = outcomes[id] { throw outcome }
        guard var entry = pending[id], entry.code != nil else { throw .unknownPairing }
        entry.clientConfirmed = true
        pending[id] = entry
        Self.logger.notice("\(LogText.pairingConfirmed(id, by: "client's user"), privacy: .public)")
        if let device = try completeIfConfirmed(id) {
            return PairingResult(serverName: serverName, serverKeyHash: serverPin.hex, pairedAt: device.pairedAt)
        }
        emit(.clientConfirmed(id: id))
        let result = await withCheckedContinuation { continuation in
            pending[id]?.waiters.append(continuation)
        }
        return try result.get()
    }

    /// Step 4: the client's user rejected the code or gave up.
    public func cancel(_ id: String) {
        fail(id, .cancelled)
    }

    // MARK: - Helpers

    func checkOpen() throws(PairingError) {
        guard isOpen else { throw .notOpen }
    }

    /// Saves the device once both users have confirmed. If the store can't save it, the pairing
    /// fails with `.storeFailed` (both sides are told) and the window stays open for another try.
    private func completeIfConfirmed(_ id: String) throws(PairingError) -> PairedDevice? {
        guard let entry = pending[id], entry.serverConfirmed, entry.clientConfirmed else { return nil }
        let pairedAt = now()
        var device = PairedDevice(pin: entry.pin, name: entry.deviceName, pairedAt: pairedAt)
        if let existing = devices.device(for: entry.pin) {
            device.permissions = existing.permissions
            device.defaultsApplied = existing.defaultsApplied
            device.lastConnectedAt = existing.lastConnectedAt
        }
        do {
            try devices.save(device)
        } catch {
            let failure = PairingError.storeFailed("\(error)")
            fail(id, failure)
            throw failure
        }
        pending[id] = nil
        Self.logger.notice("\(LogText.paired(entry.deviceName, pinHex: entry.pin.hex), privacy: .public)")
        let result = PairingResult(serverName: serverName, serverKeyHash: serverPin.hex, pairedAt: pairedAt)
        for waiter in entry.waiters { waiter.resume(returning: .success(result)) }
        emit(.paired(device))
        endWindow(failing: .cancelled, announce: true, why: "a device paired")
        return device
    }

    func fail(_ id: String, _ error: PairingError) {
        guard let entry = pending.removeValue(forKey: id) else { return }
        outcomes[id] = error
        Self.logger.notice("\(LogText.pairingFailed(id, Self.reason(error)), privacy: .public)")
        for waiter in entry.waiters { waiter.resume(returning: .failure(error)) }
        emit(.failed(id: id, error))
    }

    func endWindow(failing error: PairingError, announce: Bool, why: String = "reopened") {
        let wasOpen = expiresAt != nil
        for id in Array(pending.keys) { fail(id, error) }
        outcomes = [:]
        if let pinState { emit(.failed(id: pinState.id, error)) }
        pinState = nil
        pinsIssued = 0
        expiryTask?.cancel()
        expiryTask = nil
        expiresAt = nil
        attempts = 0
        if wasOpen && announce {
            Self.logger.notice("\(LogText.pairingClosed(why), privacy: .public)")
            emit(.closed)
        }
    }

    private func expire(generation expected: Int) {
        guard generation == expected, expiresAt != nil else { return }
        endWindow(failing: .expired, announce: true, why: "expired")
    }

    /// Why a pairing failed, for the log: never the code or a key.
    static func reason(_ error: PairingError) -> String {
        switch error {
        case .notOpen: "pairing is not open"
        case .tooManyAttempts: "too many attempts"
        case .unknownPairing: "unknown pairing"
        case .invalidRequest(let why): "invalid request: \(why)"
        case .commitmentMismatch: "nonce does not match its commitment"
        case .badSignature: "bad signature"
        case .keyMismatch: "client certificate is not the key being paired"
        case .rejected: "rejected on the server"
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
