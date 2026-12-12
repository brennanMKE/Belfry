// Pairing.swift

import Foundation

/// The pairing exchange, in order:
///
/// 1. `POST /v1/pairing` with `PairingStartRequest`: the client's name, public key and a
///    commitment to its nonce. The server answers `PairingStartResponse` with its own nonce.
/// 2. `POST /v1/pairing/{id}/reveal` with `PairingRevealRequest`: the client's nonce and its
///    signature over the transcript. Both sides now show the same 6-digit code.
/// 3. `POST /v1/pairing/{id}/confirm` once the client's user confirms the code. Returns
///    `PairingResult` when the server's user has confirmed too; waits for that until the window
///    closes.
/// 4. `DELETE /v1/pairing/{id}` when the client's user rejects the code or gives up.
///
/// The client commits to its nonce before it sees the server's, so a machine in the middle
/// can't try nonces until the two codes collide.
extension BelfryPaths {
    public static let pairing = "/v1/pairing"

    public static func pairing(_ id: String) -> String { "\(pairing)/\(id)" }
    public static func pairingReveal(_ id: String) -> String { "\(pairing)/\(id)/reveal" }
    public static func pairingConfirm(_ id: String) -> String { "\(pairing)/\(id)/confirm" }
}

public struct PairingStartRequest: Codable, Sendable, Equatable {
    public var deviceName: String
    /// The client's P-256 public key, X9.63 (65 bytes). Its SHA-256 is the client's `KeyPin`.
    public var publicKey: Data
    /// SHA-256 of the client's nonce, revealed in step 2.
    public var nonceCommitment: Data

    public init(deviceName: String, publicKey: Data, nonceCommitment: Data) {
        self.deviceName = deviceName
        self.publicKey = publicKey
        self.nonceCommitment = nonceCommitment
    }
}

public struct PairingStartResponse: Codable, Sendable, Equatable {
    public var pairingID: String
    public var serverName: String
    /// The server's `KeyPin`, hex. Over TLS the client uses the key it saw in the handshake
    /// and refuses to pair if this differs.
    public var serverKeyHash: String
    public var serverNonce: Data
    /// When the server's pairing window closes.
    public var expiresAt: Date

    public init(pairingID: String, serverName: String, serverKeyHash: String, serverNonce: Data, expiresAt: Date) {
        self.pairingID = pairingID
        self.serverName = serverName
        self.serverKeyHash = serverKeyHash
        self.serverNonce = serverNonce
        self.expiresAt = expiresAt
    }
}

public struct PairingRevealRequest: Codable, Sendable, Equatable {
    public var nonce: Data
    /// ECDSA P-256 SHA-256 (X9.62) signature by the client's key over the pairing transcript,
    /// proving it holds the key it asked to pair.
    public var signature: Data

    public init(nonce: Data, signature: Data) {
        self.nonce = nonce
        self.signature = signature
    }
}

public struct PairingResult: Codable, Sendable, Equatable {
    public var serverName: String
    public var serverKeyHash: String
    public var pairedAt: Date

    public init(serverName: String, serverKeyHash: String, pairedAt: Date) {
        self.serverName = serverName
        self.serverKeyHash = serverKeyHash
        self.pairedAt = pairedAt
    }
}

// MARK: - PIN pairing (issue 0101)

/// Pairing by a 4-digit PIN the server shows (capability `ServerCapability.pairingPIN`), run as
/// SPAKE2+ over the mutual-TLS pairing connection (docs/design/pairing-pin.md):
///
/// 1. `POST /v1/pairing/pin` with `PINPairingStartRequest` → `201 PINPairingStartResponse`. The
///    server shows a fresh PIN, bound to this connection's client key.
/// 2. `POST /v1/pairing/pin/{id}/share` with `PINPairingShareRequest` (shareP) →
///    `PINPairingShareResponse` (shareV, confirmV). Counts one try when the server answers.
/// 3. `POST /v1/pairing/pin/{id}/confirm` with `PINPairingConfirmRequest`: confirmP when confirmV
///    verified, nil when it didn't (the server then answers how many tries are left) →
///    `PairingResult`.
/// 4. `DELETE /v1/pairing/pin/{id}` to give up.
///
/// Refusals carry `PINPairingRefusal` with a `PINPairingReason`.
extension BelfryPaths {
    public static let pairingPIN = "/v1/pairing/pin"

    public static func pairingPIN(_ id: String) -> String { "\(pairingPIN)/\(id)" }
    public static func pairingPINShare(_ id: String) -> String { "\(pairingPIN)/\(id)/share" }
    public static func pairingPINConfirm(_ id: String) -> String { "\(pairingPIN)/\(id)/confirm" }
}

public struct PINPairingStartRequest: Codable, Sendable, Equatable {
    public var deviceName: String

    public init(deviceName: String) {
        self.deviceName = deviceName
    }
}

public struct PINPairingStartResponse: Codable, Sendable, Equatable {
    public var pairingID: String
    public var serverName: String
    /// The server's `KeyPin`, hex. The client refuses to pair if it isn't the handshake's key.
    public var serverKeyHash: String
    /// When the pairing window closes; a new PIN doesn't move it.
    public var expiresAt: Date
    /// Tries left on the PIN showing now (3 on a fresh PIN).
    public var triesLeft: Int
    /// PINs the window may still issue after this one. Nil from servers that don't say.
    public var pinsLeft: Int?

    public init(pairingID: String, serverName: String, serverKeyHash: String, expiresAt: Date, triesLeft: Int,
                pinsLeft: Int? = nil) {
        self.pairingID = pairingID
        self.serverName = serverName
        self.serverKeyHash = serverKeyHash
        self.expiresAt = expiresAt
        self.triesLeft = triesLeft
        self.pinsLeft = pinsLeft
    }
}

public struct PINPairingShareRequest: Codable, Sendable, Equatable {
    /// SPAKE2+ shareP, 65 bytes.
    public var share: Data

    public init(share: Data) {
        self.share = share
    }
}

public struct PINPairingShareResponse: Codable, Sendable, Equatable {
    /// SPAKE2+ shareV, 65 bytes.
    public var share: Data
    /// confirmV, 32 bytes.
    public var confirmation: Data

    public init(share: Data, confirmation: Data) {
        self.share = share
        self.confirmation = confirmation
    }
}

public struct PINPairingConfirmRequest: Codable, Sendable, Equatable {
    /// confirmP, 32 bytes. Nil when the server's confirmation didn't verify: the client never sends
    /// a confirmation then, and the server answers with what is left (`wrongPIN`, `newPIN` or
    /// `windowClosed`).
    public var confirmation: Data?

    public init(confirmation: Data?) {
        self.confirmation = confirmation
    }
}

/// Machine-readable reasons of `PINPairingRefusal`. Unknown values are kept as strings.
public enum PINPairingReason {
    /// 409. The PIN was wrong; `triesLeft` tries remain on it.
    public static let wrongPIN = "wrongPIN"
    /// 409. The PIN was wrong for the last time and the server now shows a new one (`triesLeft` 3).
    public static let newPIN = "newPIN"
    /// 409. The window closed: it expired, was closed on the server, or used all its PINs.
    public static let windowClosed = "windowClosed"
    /// 409. Pairing isn't open on the server.
    public static let notOpen = "notOpen"
    /// 409. Another device holds this window's PIN pairing.
    public static let busy = "busy"
    /// 429. A try is already in flight on this pairing.
    public static let rateLimited = "rateLimited"
    /// 404. The server doesn't offer PIN pairing.
    public static let notOffered = "notOffered"
    /// 404. No such pairing (it ended or never existed).
    public static let unknownPairing = "unknownPairing"
    /// 400. A malformed request.
    public static let invalidRequest = "invalidRequest"
    /// 500. The server couldn't save the device.
    public static let storeFailed = "storeFailed"
}

public struct PINPairingRefusal: Codable, Sendable, Equatable {
    /// Human-readable; don't match on it.
    public var error: String
    /// A `PINPairingReason`.
    public var reason: String
    public var triesLeft: Int?
    public var pinsLeft: Int?

    public init(error: String, reason: String, triesLeft: Int? = nil, pinsLeft: Int? = nil) {
        self.error = error
        self.reason = reason
        self.triesLeft = triesLeft
        self.pinsLeft = pinsLeft
    }
}
