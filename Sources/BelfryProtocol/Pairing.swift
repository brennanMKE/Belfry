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
