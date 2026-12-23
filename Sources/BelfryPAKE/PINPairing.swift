// PINPairing.swift

import Crypto
import Foundation

/// Pairing by a 4-digit PIN that the server shows and the user types on the client, run as
/// SPAKE2+ (RFC 9383, P-256) over the mutual-TLS pairing connection. The client is the prover and
/// the server the verifier. Both TLS public keys, the server's name and the pairing ID are bound
/// into the protocol, so a machine in the middle (which must present its own keys to each side)
/// makes both confirmations fail, and each run tests at most one PIN guess.
///
/// Flow: the client sends `Client.share`; the server answers `Server.share` and
/// `Server.confirmation`; the client checks it in `Client.finish` and sends the returned
/// confirmation; the server checks that in `Server.verify`. Only then is either side paired.
/// See docs/design/pairing-pin.md.
public enum PINPairing {
    public static let digits = 4
    public static let shareLength = SPAKE2Plus.pointLength
    public static let confirmationLength = 32
    /// Names the protocol and ciphersuite; it starts the SPAKE2+ Context.
    public static let label = "belfry-pin-pairing-v1 SPAKE2+-P256-SHA256-HKDF-SHA256-HMAC-SHA256"

    public enum Error: Swift.Error, Equatable, Sendable {
        /// Not exactly four ASCII digits.
        case invalidPIN
        /// Not a 65-byte X9.63 P-256 public key.
        case invalidPublicKey
        /// The peer's share isn't a valid P-256 point other than the identity.
        case invalidShare
        /// The peer's confirmation is wrong: a wrong PIN, or the two sides disagree on a key, the
        /// server name or the pairing ID.
        case confirmationFailed
        case cryptoFailure
    }

    /// A fresh, uniformly random PIN, "0000" to "9999".
    public static func makePIN() -> String {
        var generator = SystemRandomNumberGenerator()
        let value = Int.random(in: 0..<10_000, using: &generator)
        let text = String(value)
        return String(repeating: "0", count: digits - text.count) + text
    }

    /// Whether `text` is exactly four ASCII digits.
    public static func isPIN(_ text: String) -> Bool {
        text.utf8.count == digits && text.utf8.allSatisfy { (0x30...0x39).contains($0) }
    }

    /// Whether `key` is a 65-byte X9.63 P-256 public key, the only kind that can pair by PIN.
    public static func isPublicKey(_ key: Data) -> Bool {
        key.count == 65 && (try? P256.KeyAgreement.PublicKey(x963Representation: key)) != nil
    }

    /// What both sides must agree on, taken from the TLS connection rather than from messages.
    public struct Context: Sendable, Equatable {
        /// The client's device key, X9.63 (65 bytes), from its TLS client certificate.
        public let clientPublicKey: Data
        /// The server's device key, X9.63 (65 bytes), from its TLS server certificate.
        public let serverPublicKey: Data
        public let serverName: String
        public let pairingID: String

        public init(clientPublicKey: Data, serverPublicKey: Data, serverName: String, pairingID: String) throws(Error) {
            for key in [clientPublicKey, serverPublicKey] {
                guard PINPairing.isPublicKey(key) else { throw .invalidPublicKey }
            }
            self.clientPublicKey = clientPublicKey
            self.serverPublicKey = serverPublicKey
            self.serverName = serverName
            self.pairingID = pairingID
        }

        /// SPAKE2+'s Context: the label, then both key hashes, the server name and the pairing ID.
        var encoded: Data {
            var data = Data(PINPairing.label.utf8)
            data.appendLengthPrefixed(Data(SHA256.hash(data: clientPublicKey)))
            data.appendLengthPrefixed(Data(SHA256.hash(data: serverPublicKey)))
            data.appendLengthPrefixed(Data(serverName.utf8))
            data.appendLengthPrefixed(Data(pairingID.utf8))
            return data
        }
    }

    /// The client (SPAKE2+ prover): the side where the user types the PIN.
    public struct Client: Sendable {
        public let context: Context
        /// shareP, sent to the server first.
        public let share: Data
        private let x: Data
        private let w0: Data
        private let w1: Data

        public init(pin: String, context: Context) throws(Error) {
            try self.init(pin: pin, context: context, ephemeral: nil)
        }

        init(pin: String, context: Context, ephemeral: Data?) throws(Error) {
            let (w0, w1) = try PINPairing.secrets(pin: pin, context: context)
            let x = if let ephemeral { ephemeral } else { try mapped { () throws(SPAKE2Plus.Failure) in try SPAKE2Plus.randomScalar() } }
            self.share = try mapped { () throws(SPAKE2Plus.Failure) in try SPAKE2Plus.proverShare(x: x, w0: w0) }
            self.context = context
            self.x = x
            self.w0 = w0
            self.w1 = w1
        }

        public struct Finished: Sendable {
            /// confirmP, sent to the server last.
            public let confirmation: Data
            /// K_shared. Pairing doesn't need it (TLS protects the channel); it's there for binding
            /// later messages if that's ever wanted.
            public let sharedKey: SymmetricKey
        }

        /// Checks the server's confirmation; throws `confirmationFailed` on a wrong PIN or a
        /// context mismatch, and then sends nothing more.
        public func finish(serverShare: Data, serverConfirmation: Data) throws(Error) -> Finished {
            let keys = try keys(serverShare: serverShare)
            guard HMAC<SHA256>.isValidAuthenticationCode(serverConfirmation, authenticating: share, using: keys.confirmV) else {
                throw .confirmationFailed
            }
            return Finished(confirmation: keys.proverConfirmation, sharedKey: keys.shared)
        }

        package func keys(serverShare: Data) throws(Error) -> SPAKE2Plus.Keys {
            try mapped { () throws(SPAKE2Plus.Failure) in
                let (z, v) = try SPAKE2Plus.proverSecrets(x: x, w0: w0, w1: w1, shareV: serverShare)
                let transcript = try SPAKE2Plus.transcript(
                    context: context.encoded, idProver: context.clientPublicKey, idVerifier: context.serverPublicKey,
                    shareP: share, shareV: serverShare, z: z, v: v, w0: w0)
                return SPAKE2Plus.keySchedule(transcript: transcript, shareP: share, shareV: serverShare)
            }
        }
    }

    /// The server (SPAKE2+ verifier): the side that made and shows the PIN. One `Server` per
    /// attempt; a new attempt needs a new client share.
    public struct Server: Sendable {
        public let context: Context
        /// shareV, sent with `confirmation` in answer to the client's share.
        public let share: Data
        /// confirmV.
        public let confirmation: Data
        private let keys: SPAKE2Plus.Keys

        public init(pin: String, context: Context, clientShare: Data) throws(Error) {
            try self.init(pin: pin, context: context, clientShare: clientShare, ephemeral: nil)
        }

        init(pin: String, context: Context, clientShare: Data, ephemeral: Data?) throws(Error) {
            let (w0, w1) = try PINPairing.secrets(pin: pin, context: context)
            self.context = context
            let (share, keys) = try mapped { () throws(SPAKE2Plus.Failure) in
                let y = if let ephemeral { ephemeral } else { try SPAKE2Plus.randomScalar() }
                let share = try SPAKE2Plus.verifierShare(y: y, w0: w0)
                let record = try SPAKE2Plus.registrationRecord(w1: w1)
                let (z, v) = try SPAKE2Plus.verifierSecrets(y: y, w0: w0, registrationRecord: record, shareP: clientShare)
                let transcript = try SPAKE2Plus.transcript(
                    context: context.encoded, idProver: context.clientPublicKey, idVerifier: context.serverPublicKey,
                    shareP: clientShare, shareV: share, z: z, v: v, w0: w0)
                return (share, SPAKE2Plus.keySchedule(transcript: transcript, shareP: clientShare, shareV: share))
            }
            self.share = share
            self.keys = keys
            self.confirmation = keys.verifierConfirmation
        }

        /// Checks the client's confirmation; only after this may the server store the client's key.
        /// Returns K_shared.
        public func verify(clientConfirmation: Data) throws(Error) -> SymmetricKey {
            guard HMAC<SHA256>.isValidAuthenticationCode(clientConfirmation, authenticating: share, using: keys.confirmP) else {
                throw .confirmationFailed
            }
            return keys.shared
        }
    }

    /// w0 and w1 from the PIN and both identities. RFC 9383 recommends a slow PBKDF, which guards a
    /// stored verifier against offline guessing; here nothing is stored and the PIN lives for one
    /// window, so HKDF is the derivation. 40 bytes per half keeps the mod-n bias under 2^-64.
    static func secrets(pin: String, context: Context) throws(Error) -> (w0: Data, w1: Data) {
        guard isPIN(pin) else { throw .invalidPIN }
        var input = Data()
        input.appendLengthPrefixed(Data(pin.utf8))
        input.appendLengthPrefixed(context.clientPublicKey)
        input.appendLengthPrefixed(context.serverPublicKey)
        let wide = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: input),
                                          salt: Data(SHA256.hash(data: context.encoded)),
                                          info: Data("\(label) w0w1".utf8),
                                          outputByteCount: 2 * SPAKE2Plus.wideScalarLength)
        let bytes = wide.withUnsafeBytes { Data($0) }
        return try mapped { () throws(SPAKE2Plus.Failure) in
            (try SPAKE2Plus.reduce(bytes.prefix(SPAKE2Plus.wideScalarLength)),
             try SPAKE2Plus.reduce(bytes.suffix(SPAKE2Plus.wideScalarLength)))
        }
    }
}

private func mapped<T>(_ body: () throws(SPAKE2Plus.Failure) -> T) throws(PINPairing.Error) -> T {
    do {
        return try body()
    } catch .invalidPoint {
        throw .invalidShare
    } catch {
        throw .cryptoFailure
    }
}
