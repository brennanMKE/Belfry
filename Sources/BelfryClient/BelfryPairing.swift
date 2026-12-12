// BelfryPairing.swift

import BelfryIdentity
import BelfryProtocol
import Foundation
import Security
import Synchronization

public enum BelfryPairingError: Error, Sendable, Equatable {
    /// The key the server presented in the TLS handshake isn't the one it claims.
    case serverKeyMismatch
    /// The server presented no key: pairing needs HTTPS, except over cleartext loopback.
    case noServerKey
    case signingFailed
}

/// The client side of pairing with one server. `start` runs the exchange up to the code; show
/// `code` and `serverName`, and call `confirm` once the user has checked the server shows the
/// same code (or `cancel` if not). `confirm` returns the server as a `PairedDevice` (no
/// permissions) to keep in the store of servers this device trusts, and `serverPin` is what
/// `BelfryClient(baseURL:serverPin:identity:)` pins from then on.
///
/// Over HTTPS the server's key is taken from the TLS handshake, which is unverified until the
/// codes match; that is what the code is for. Cleartext `http` is accepted only on loopback,
/// for tests, and then the server's claimed key is used.
///
/// A server bound to its owner's account also needs the owner's token for every pairing
/// request: pass `token`, which is asked for `.signedIn`.
public final class BelfryPairing: Sendable {
    public let pairingID: String
    public let serverName: String
    public let serverPin: KeyPin
    public let code: String
    public let expiresAt: Date

    private let baseURL: URL
    private let session: URLSession
    private let token: BelfryTokenProvider?

    private init(pairingID: String, serverName: String, serverPin: KeyPin, code: String, expiresAt: Date,
                 baseURL: URL, session: URLSession, token: BelfryTokenProvider?) {
        self.pairingID = pairingID
        self.serverName = serverName
        self.serverPin = serverPin
        self.code = code
        self.expiresAt = expiresAt
        self.baseURL = baseURL
        self.session = session
        self.token = token
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    /// Starts pairing with the server at `baseURL`, which must have pairing open. `identity` is
    /// this device's; its key is the one paired.
    public static func start(baseURL: URL, identity: DeviceIdentity, deviceName: String,
                             token: BelfryTokenProvider? = nil) async throws -> BelfryPairing {
        let isLoopbackCleartext = baseURL.scheme == "http" && ["127.0.0.1", "::1", "localhost"].contains(baseURL.host() ?? "")
        let delegate = PairingTrustDelegate(identity: identity.secIdentity)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        do {
            let clientNonce = PairingCode.makeNonce()
            let start = PairingStartRequest(deviceName: deviceName, publicKey: identity.publicKeyBytes,
                                            nonceCommitment: PairingCode.commitment(to: clientNonce))
            let started: PairingStartResponse = try await send(session, baseURL, "POST", BelfryPaths.pairing, body: start,
                                                                   token: token)

            let serverPin: KeyPin
            if let observed = delegate.observedPin {
                guard observed == KeyPin(hex: started.serverKeyHash) else { throw BelfryPairingError.serverKeyMismatch }
                serverPin = observed
            } else if isLoopbackCleartext {
                serverPin = KeyPin(hex: started.serverKeyHash)
            } else {
                throw BelfryPairingError.noServerKey
            }

            let message = PairingCode.proofMessage(serverPin: serverPin, clientPin: identity.pin,
                                                   serverNonce: started.serverNonce, clientNonce: clientNonce)
            guard let signature = PairingCode.sign(message, with: identity.privateKey) else {
                throw BelfryPairingError.signingFailed
            }
            let _: Empty = try await send(session, baseURL, "POST", BelfryPaths.pairingReveal(started.pairingID),
                                          body: PairingRevealRequest(nonce: clientNonce, signature: signature), token: token)
            let code = PairingCode.derive(serverPin: serverPin, clientPin: identity.pin,
                                          serverNonce: started.serverNonce, clientNonce: clientNonce)
            return BelfryPairing(pairingID: started.pairingID, serverName: started.serverName, serverPin: serverPin,
                                 code: code, expiresAt: started.expiresAt, baseURL: baseURL, session: session,
                                 token: token)
        } catch {
            session.invalidateAndCancel()
            throw error
        }
    }

    /// The user confirmed the code. Waits for the server's user to confirm too, until the
    /// server's pairing window closes; throws `BelfryClientError.http` if they reject it.
    public func confirm() async throws -> PairedDevice {
        let wait = max(expiresAt.timeIntervalSinceNow + 15, 15)
        let result: PairingResult = try await Self.send(session, baseURL, "POST", BelfryPaths.pairingConfirm(pairingID),
                                                        body: Optional<Empty>.none, token: token, timeout: wait)
        return PairedDevice(pin: serverPin, name: result.serverName, pairedAt: result.pairedAt, permissions: [])
    }

    /// The user rejected the code or gave up.
    public func cancel() async {
        let _: Empty? = try? await Self.send(session, baseURL, "DELETE", BelfryPaths.pairing(pairingID),
                                             body: Optional<Empty>.none, token: token)
    }

    private struct Empty: Codable {}

    private static func send<Body: Encodable, Response: Decodable>(
        _ session: URLSession, _ baseURL: URL, _ method: String, _ path: String, body: Body?,
        token: BelfryTokenProvider?, timeout: TimeInterval = 60
    ) async throws -> Response {
        var request = URLRequest(url: baseURL.appending(path: path), timeoutInterval: timeout)
        request.httpMethod = method
        if let token {
            request.setValue("Bearer \(try await token(.signedIn))", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try BelfryJSON.encoder().encode(body)
        }
        let (data, response) = try await session.data(for: request)
        try BelfryClient.check(data, response)
        if data.isEmpty, let empty = Empty() as? Response { return empty }
        return try BelfryJSON.decoder().decode(Response.self, from: data)
    }
}

/// Accepts whatever key the server presents and records it, for the code to confirm. Used only
/// by `BelfryPairing`; every other connection pins a known key (`PinningDelegate`).
final class PairingTrustDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, Sendable {
    nonisolated(unsafe) let identity: SecIdentity
    private let observed = Mutex<KeyPin?>(nil)
    private let observedBytes = Mutex<Data?>(nil)
    private let refusedChange = Mutex(false)

    init(identity: SecIdentity) {
        self.identity = identity
    }

    var observedPin: KeyPin? { observed.withLock { $0 } }
    /// The server's key from the first handshake, X9.63: what PIN pairing binds into the PAKE.
    var observedKey: Data? { observedBytes.withLock { $0 } }
    /// A later handshake presented a different key, and was cancelled.
    var sawKeyChange: Bool { refusedChange.withLock { $0 } }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        handle(challenge)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        handle(challenge)
    }

    private func handle(_ challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        switch challenge.protectionSpace.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            guard let trust = challenge.protectionSpace.serverTrust,
                  let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                  let leaf = chain.first, let key = SecCertificateCopyKey(leaf),
                  let bytes = SecKeyCopyExternalRepresentation(key, nil) as Data? else {
                return (.cancelAuthenticationChallenge, nil)
            }
            let pin = KeyPin(publicKeyBytes: bytes)
            // One server per pairing: a different key later in the exchange fails it.
            let accepted = observed.withLock { current in
                if let current { return current == pin }
                current = pin
                observedBytes.withLock { $0 = bytes }
                return true
            }
            guard accepted else {
                refusedChange.withLock { $0 = true }
                return (.cancelAuthenticationChallenge, nil)
            }
            return (.useCredential, URLCredential(trust: trust))
        case NSURLAuthenticationMethodClientCertificate:
            return (.useCredential, URLCredential(identity: identity, certificates: nil, persistence: .forSession))
        default:
            return (.performDefaultHandling, nil)
        }
    }
}
