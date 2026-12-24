// PINPairingCoordinator.swift

import BelfryIdentity
import BelfryPAKE
import BelfryProtocol
import Foundation

/// Why a PIN pairing request was refused. `BelfryServer` answers each with a `PINPairingRefusal`.
public enum PINPairingFailure: Error, Sendable, Equatable {
    /// The server doesn't offer PIN pairing (404).
    case notOffered
    case notOpen
    /// Another device holds this window's PIN pairing.
    case busy
    case unknownPairing
    /// A try is in flight on this pairing.
    case rateLimited(retryAfterSeconds: Int)
    case wrongPIN(triesLeft: Int, pinsLeft: Int)
    /// The last try on a PIN failed; a new one is showing.
    case newPIN(triesLeft: Int, pinsLeft: Int)
    case windowClosed
    case invalidRequest(String)
    case storeFailed(String)

    public var reason: String {
        switch self {
        case .notOffered: PINPairingReason.notOffered
        case .notOpen: PINPairingReason.notOpen
        case .busy: PINPairingReason.busy
        case .unknownPairing: PINPairingReason.unknownPairing
        case .rateLimited: PINPairingReason.rateLimited
        case .wrongPIN: PINPairingReason.wrongPIN
        case .newPIN: PINPairingReason.newPIN
        case .windowClosed: PINPairingReason.windowClosed
        case .invalidRequest: PINPairingReason.invalidRequest
        case .storeFailed: PINPairingReason.storeFailed
        }
    }

    public var httpStatus: Int {
        switch self {
        case .notOffered, .unknownPairing: 404
        case .notOpen, .busy, .wrongPIN, .newPIN, .windowClosed: 409
        case .rateLimited: 429
        case .invalidRequest: 400
        case .storeFailed: 500
        }
    }

    /// For the reply and the log: never the PIN, a share or a key.
    public var message: String {
        switch self {
        case .notOffered: "this server doesn't offer PIN pairing"
        case .notOpen: "pairing is not open on this server"
        case .busy: "another device is pairing with this server"
        case .unknownPairing: "no such pairing"
        case .rateLimited: "a PIN try is already in flight"
        case .wrongPIN(let tries, _): "wrong PIN; \(tries) \(tries == 1 ? "try" : "tries") left"
        case .newPIN: "wrong PIN; the server shows a new PIN"
        case .windowClosed: "the pairing window closed"
        case .invalidRequest(let why): why
        case .storeFailed: "the server couldn't save the pairing"
        }
    }

    /// The body's `BelfryErrorCode`; `reason` says more.
    public var code: String {
        switch self {
        case .notOffered, .unknownPairing: BelfryErrorCode.notFound
        case .notOpen, .busy, .wrongPIN, .newPIN, .windowClosed: BelfryErrorCode.conflict
        case .rateLimited: BelfryErrorCode.rateLimited
        case .invalidRequest: BelfryErrorCode.invalidRequest
        case .storeFailed: BelfryErrorCode.internal
        }
    }

    public var refusal: PINPairingRefusal {
        switch self {
        case .wrongPIN(let tries, let pins), .newPIN(let tries, let pins):
            PINPairingRefusal(error: message, reason: reason, code: code, triesLeft: tries, pinsLeft: pins)
        default:
            PINPairingRefusal(error: message, reason: reason, code: code)
        }
    }
}

extension PairingCoordinator {
    /// Whether PIN pairing is served: the server's key is known.
    public nonisolated var offersPIN: Bool { serverPublicKey != nil }

    /// The PIN showing now, nil when no device is pairing by PIN. For tests and UIs.
    public var currentPIN: String? { pinState?.pin }

    /// The PIN pairing under way, for the server's UI.
    public var pinRequest: PINRequest? {
        guard let pinState else { return nil }
        return PINRequest(id: pinState.id, deviceName: pinState.deviceName, keyPin: pinState.keyPin, pin: pinState.pin,
                          triesLeft: pinState.triesLeft, pinsLeft: limits.pinsPerWindow - pinsIssued)
    }

    /// Step 1. `connectionKey` is the X9.63 key of the connection's client certificate: the key
    /// paired, and the only key that may continue this pairing. The same key asking again gets
    /// the same pairing and PIN; another key gets `busy` until it ends.
    public func startPIN(_ request: PINPairingStartRequest, connectionKey: Data?) throws(PINPairingFailure)
        -> PINPairingStartResponse {
        guard offersPIN, let serverPublicKey else { throw .notOffered }
        expireIfNeeded()
        guard isOpen, let expiresAt = windowExpiresAt else { throw .notOpen }
        let name = request.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = DeviceName.problem(with: name) { throw .invalidRequest(problem) }
        guard let connectionKey else { throw .invalidRequest("PIN pairing needs a TLS client certificate") }
        guard PINPairing.isPublicKey(connectionKey) else { throw .invalidRequest("the device key isn't a P-256 key") }
        guard connectionKey != serverPublicKey else { throw .invalidRequest("a device can't pair with itself") }
        if let pinState {
            guard pinState.clientPublicKey == connectionKey else { throw .busy }
        } else {
            guard pinsIssued < limits.pinsPerWindow else { throw .windowClosed }
            let id = UUID().uuidString
            let keyPin = KeyPin(publicKeyBytes: connectionKey)
            pinState = PINState(id: id, deviceName: name, clientPublicKey: connectionKey, keyPin: keyPin, pin: "",
                                triesLeft: limits.triesPerPIN)
            Self.logger.notice("\(LogText.pairingStarted(id, device: name, pinHex: keyPin.hex) + " by PIN", privacy: .public)")
            issuePIN()
        }
        let state = pinState!
        return PINPairingStartResponse(pairingID: state.id, serverName: serverName, serverKeyHash: serverPin.hex,
                                       expiresAt: expiresAt, triesLeft: state.triesLeft,
                                       pinsLeft: limits.pinsPerWindow - pinsIssued)
    }

    /// Step 2: one try. Counts as soon as the server answers; a malformed share counts as a wrong
    /// PIN.
    public func sharePIN(_ id: String, _ request: PINPairingShareRequest, connectionKey: Data?) throws(PINPairingFailure)
        -> PINPairingShareResponse {
        var state = try pinPairing(id, connectionKey: connectionKey)
        if let answeredAt = state.answeredAt {
            let waited = now().timeIntervalSince(answeredAt)
            if waited < limits.pinTryTimeout.seconds {
                throw .rateLimited(retryAfterSeconds: max(1, Int((limits.pinTryTimeout.seconds - waited).rounded(.up))))
            }
            // The last try was abandoned after its answer; it was a try all the same.
            pinState?.server = nil
            pinState?.answeredAt = nil
            throw tryFailed()
        }
        let context: PINPairing.Context
        do {
            context = try PINPairing.Context(clientPublicKey: state.clientPublicKey, serverPublicKey: serverPublicKey!,
                                             serverName: serverName, pairingID: id)
        } catch {
            throw .invalidRequest("the device key isn't a P-256 key")
        }
        state.triesLeft -= 1
        pinState = state
        guard let server = try? PINPairing.Server(pin: state.pin, context: context, clientShare: request.share) else {
            Self.logger.notice("\(LogText.pairingFailed(id, "malformed PIN share"), privacy: .public)")
            throw tryFailed()
        }
        pinState?.server = server
        pinState?.answeredAt = now()
        return PINPairingShareResponse(share: server.share, confirmation: server.confirmation)
    }

    /// Step 3. With confirmP that verifies, saves the device with `newDevicePermissions`
    /// (keeping a known key's permissions) and closes the window, unless preset PINs are left: then
    /// the window stays open for the next device, with a fresh PIN count. A nil or wrong
    /// confirmation is a wrong PIN.
    public func confirmPIN(_ id: String, _ request: PINPairingConfirmRequest, connectionKey: Data?) throws(PINPairingFailure)
        -> PairingResult {
        let state = try pinPairing(id, connectionKey: connectionKey)
        guard let server = state.server else { throw .invalidRequest("no PIN try to confirm; send a share first") }
        pinState?.server = nil
        pinState?.answeredAt = nil
        guard let confirmation = request.confirmation, (try? server.verify(clientConfirmation: confirmation)) != nil else {
            throw tryFailed()
        }
        let pairedAt = now()
        var device = PairedDevice(pin: state.keyPin, name: state.deviceName, pairedAt: pairedAt, permissions: newDevicePermissions)
        if let existing = devices.device(for: state.keyPin) {
            device.permissions = existing.permissions
            device.defaultsApplied = existing.defaultsApplied
            device.lastConnectedAt = existing.lastConnectedAt
        }
        do {
            try devices.save(device)
        } catch {
            // The pairing ends; the window stays open for another try.
            pinState = nil
            let failure = PairingError.storeFailed("\(error)")
            Self.logger.notice("\(LogText.pairingFailed(id, Self.reason(failure)), privacy: .public)")
            emit(.failed(id: id, failure))
            throw .storeFailed("\(error)")
        }
        pinState = nil
        Self.logger.notice("\(LogText.paired(state.deviceName, pinHex: state.keyPin.hex) + " by PIN", privacy: .public)")
        emit(.paired(device))
        if state.usesPreset {
            presetPINs.removeAll { $0 == state.pin }
        }
        if state.usesPreset && !presetPINs.isEmpty {
            pinsIssued = 0
        } else {
            endWindow(failing: .cancelled, announce: true, why: "a device paired")
        }
        return PairingResult(serverName: serverName, serverKeyHash: serverPin.hex, pairedAt: pairedAt)
    }

    /// Step 4: the device gave up. The window stays open; its PIN count doesn't reset.
    public func cancelPIN(_ id: String, connectionKey: Data?) {
        guard let pinState, pinState.id == id, connectionKey == pinState.clientPublicKey else { return }
        self.pinState = nil
        Self.logger.notice("\(LogText.pairingFailed(id, Self.reason(.cancelled)), privacy: .public)")
        emit(.failed(id: id, .cancelled))
    }

    // MARK: - Helpers

    private func pinPairing(_ id: String, connectionKey: Data?) throws(PINPairingFailure) -> PINState {
        guard offersPIN else { throw .notOffered }
        expireIfNeeded()
        guard isOpen else { throw .windowClosed }
        guard let pinState, pinState.id == id else { throw .unknownPairing }
        guard connectionKey == pinState.clientPublicKey else { throw .busy }
        return pinState
    }

    /// Shows a fresh PIN with full tries.
    private func issuePIN() {
        guard var state = pinState else { return }
        state.usesPreset = presetPINs.first != nil
        state.pin = presetPINs.first ?? PINPairing.makePIN()
        state.triesLeft = limits.triesPerPIN
        state.server = nil
        state.answeredAt = nil
        pinState = state
        pinsIssued += 1
        Self.logger.notice("\(LogText.pairing(state.id), privacy: .public) PIN \(self.pinsIssued, privacy: .public) of \(self.limits.pinsPerWindow, privacy: .public) shown")
        emit(.pinIssued(pinRequest!))
    }

    /// A try failed (its tries were already counted): what to tell the device. After the last try
    /// on a PIN, a new PIN is shown; after the last PIN, the window closes.
    private func tryFailed() -> PINPairingFailure {
        guard var state = pinState else { return .windowClosed }
        if state.usesPreset {
            // The preset PINs share one PIN's tries; once they are spent, this pairing's preset
            // PIN goes too, so no preset PIN ever gets more than `triesPerPIN` wrong tries.
            presetTriesLeft -= 1
            if presetTriesLeft <= 0 {
                presetPINs = []
                state.triesLeft = 0
                pinState = state
            }
        }
        let pinsLeft = limits.pinsPerWindow - pinsIssued
        if state.triesLeft > 0 {
            Self.logger.notice("\(LogText.pairingFailed(state.id, "wrong PIN, \(state.triesLeft) tries left"), privacy: .public)")
            emit(.pinTryFailed(id: state.id, triesLeft: state.triesLeft))
            return .wrongPIN(triesLeft: state.triesLeft, pinsLeft: pinsLeft)
        }
        if pinsLeft > 0 {
            Self.logger.notice("\(LogText.pairingFailed(state.id, "wrong PIN, no tries left: a new PIN"), privacy: .public)")
            emit(.pinTryFailed(id: state.id, triesLeft: 0))
            issuePIN()
            return .newPIN(triesLeft: limits.triesPerPIN, pinsLeft: pinsLeft - 1)
        }
        endWindow(failing: .expired, announce: true, why: "every PIN ran out of tries")
        return .windowClosed
    }
}
