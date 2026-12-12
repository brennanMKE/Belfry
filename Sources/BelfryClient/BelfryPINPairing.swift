// BelfryPINPairing.swift

#if canImport(Security)
import BelfryIdentity
import BelfryPAKE
import BelfryProtocol
import Foundation
import Security
import Synchronization

public enum BelfryPINPairingError: Error, Sendable, Equatable {
    /// The PIN was wrong; `triesLeft` tries remain on the PIN the server shows.
    case wrongPIN(triesLeft: Int)
    /// The PIN was wrong for the last time and the server now shows a new one: ask for it and
    /// `submit` again on the same pairing.
    case newPIN
    /// The pairing window closed: it expired, was closed on the server, or used all its PINs.
    case expired
    /// Pairing isn't open on the server (it refused the handshake, or said so).
    case notOpen
    /// Another device is pairing with the server.
    case busy
    /// The server doesn't offer PIN pairing (no `pairing.pin` capability, or no route).
    case notOffered
    /// A try is already in flight on this pairing.
    case rateLimited
    /// The server couldn't save the pairing.
    case storeFailed
    /// The server's confirmation didn't verify with the typed PIN and the server didn't say the PIN
    /// was wrong: a machine in the middle, or a broken server. Counted as a try; nothing is stored.
    case serverConfirmationFailed
    /// The server's claimed key isn't the one it presented in the TLS handshake.
    case serverKeyMismatch
    /// Any status no case above covers; `reason` is the refusal's reason or message.
    case http(status: Int, reason: String)
}

/// The client side of pairing by PIN (issue 0101; docs/design/pairing-pin.md). `start` asks the
/// server to pair and the server shows a 4-digit PIN; the user types it and `submit(pin:)` proves
/// both sides know it (SPAKE2+, bound to both TLS keys), returning the server as a `PairedDevice`
/// (no permissions) to keep in the store of servers this device trusts. `serverPin` is what
/// `BelfryClient(baseURL:serverPin:identity:)` pins from then on.
///
/// After `.wrongPIN` or `.newPIN`, `submit` again on the same instance: the pairing ID and
/// `expiresAt` stay; `triesLeft` follows the server. Needs HTTPS: the server's key comes from the
/// TLS handshake. No owner token: on an account-bound server the PIN routes are open (the PIN proves
/// presence), and the token guards everything after pairing.
///
/// Errors are `BelfryPINPairingError`, except network failures (`URLError`), which pass through.
public final class BelfryPINPairing: Sendable {
    public let pairingID: String
    public let serverName: String
    /// The server's key from the TLS handshake.
    public let serverPin: KeyPin
    /// When the server's window closes; a new PIN doesn't move it.
    public let expiresAt: Date

    /// Tries left on the PIN the server shows: 3, back to 3 after `.newPIN`.
    public var triesLeft: Int { state.withLock { $0.triesLeft } }
    /// PINs the server may still issue after the one showing; nil if it didn't say.
    public var pinsLeft: Int? { state.withLock { $0.pinsLeft } }

    private struct State {
        var triesLeft: Int
        var pinsLeft: Int?
        var submitting = false
    }

    private let state: Mutex<State>
    private let serverKey: Data
    private let identity: DeviceIdentity
    private let baseURL: URL
    private let session: URLSession
    private let delegate: PairingTrustDelegate

    private init(started: PINPairingStartResponse, serverPin: KeyPin, serverKey: Data, identity: DeviceIdentity,
                 baseURL: URL, session: URLSession, delegate: PairingTrustDelegate) {
        pairingID = started.pairingID
        serverName = started.serverName
        self.serverPin = serverPin
        expiresAt = started.expiresAt
        state = Mutex(State(triesLeft: started.triesLeft, pinsLeft: started.pinsLeft))
        self.serverKey = serverKey
        self.identity = identity
        self.baseURL = baseURL
        self.session = session
        self.delegate = delegate
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    /// Asks the server at `baseURL` to pair by PIN; it must have pairing open, and then shows the
    /// PIN. Reads `GET /v1/info` first. Throws `.notOffered`, `.notOpen`, `.expired`, `.busy`,
    /// `.rateLimited` or `.serverKeyMismatch`.
    public static func start(baseURL: URL, identity: DeviceIdentity, deviceName: String) async throws -> BelfryPINPairing {
        let delegate = PairingTrustDelegate(identity: identity.secIdentity)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        do {
            let (infoData, infoResponse) = try await perform(session, delegate, baseURL, "GET", BelfryPaths.info,
                                                             body: Optional<PINPairingStartRequest>.none,
                                                             handshakeRefusal: .notOpen)
            guard let http = infoResponse as? HTTPURLResponse else { throw BelfryPINPairingError.http(status: 0, reason: "invalid response") }
            guard (200..<300).contains(http.statusCode) else { throw refusal(http, infoData, notFound: .notOffered) }
            guard let info = try? BelfryJSON.decoder().decode(ServerInfo.self, from: infoData),
                  info.offers(ServerCapability.pairingPIN) else { throw BelfryPINPairingError.notOffered }

            let (data, response) = try await perform(session, delegate, baseURL, "POST", BelfryPaths.pairingPIN,
                                                     body: PINPairingStartRequest(deviceName: deviceName),
                                                     handshakeRefusal: .notOpen)
            guard let started: PINPairingStartResponse = try decode(response, data, notFound: .notOffered) else {
                throw BelfryPINPairingError.http(status: 0, reason: "invalid response")
            }
            guard let serverKey = delegate.observedKey else { throw BelfryPINPairingError.serverKeyMismatch }
            let serverPin = KeyPin(publicKeyBytes: serverKey)
            guard serverPin == KeyPin(hex: started.serverKeyHash) else { throw BelfryPINPairingError.serverKeyMismatch }
            return BelfryPINPairing(started: started, serverPin: serverPin, serverKey: serverKey, identity: identity,
                                    baseURL: baseURL, session: session, delegate: delegate)
        } catch {
            session.invalidateAndCancel()
            throw error
        }
    }

    /// Runs one try with the PIN the user typed (exactly four ASCII digits). Returns the server
    /// once both sides have verified each other. Throws `.wrongPIN(triesLeft:)` or `.newPIN` (ask
    /// again, then `submit` again), `.expired`, `.serverConfirmationFailed`, `.serverKeyMismatch`,
    /// `.busy`, `.rateLimited`, `.storeFailed`, `.notOpen` or `.http`; `.http(400, "invalidPIN")`
    /// for a PIN that isn't four digits (nothing is sent).
    public func submit(pin: String) async throws -> PairedDevice {
        let began = state.withLock { state in
            guard !state.submitting else { return false }
            state.submitting = true
            return true
        }
        guard began else { throw BelfryPINPairingError.rateLimited }
        defer { state.withLock { $0.submitting = false } }

        let client: PINPairing.Client
        do {
            let context = try PINPairing.Context(clientPublicKey: identity.publicKeyBytes, serverPublicKey: serverKey,
                                                 serverName: serverName, pairingID: pairingID)
            client = try PINPairing.Client(pin: pin, context: context)
        } catch .invalidPIN {
            throw BelfryPINPairingError.http(status: 400, reason: "invalidPIN")
        } catch {
            throw BelfryPINPairingError.http(status: 400, reason: "invalidKey")
        }

        let answer: PINPairingShareResponse = try await send("POST", BelfryPaths.pairingPINShare(pairingID),
                                                             body: PINPairingShareRequest(share: client.share))
        let confirmation: Data
        do {
            confirmation = try client.finish(serverShare: answer.share, serverConfirmation: answer.confirmation).confirmation
        } catch {
            // Never send a confirmation the server didn't earn: report the failure, and let the
            // server say whether the PIN was wrong.
            throw await reportFailedTry()
        }
        let result: PairingResult = try await send("POST", BelfryPaths.pairingPINConfirm(pairingID),
                                                   body: PINPairingConfirmRequest(confirmation: confirmation))
        guard KeyPin(hex: result.serverKeyHash) == serverPin else { throw BelfryPINPairingError.serverKeyMismatch }
        return PairedDevice(pin: serverPin, name: result.serverName, pairedAt: result.pairedAt, permissions: [])
    }

    /// Gives up; the server stops showing the PIN.
    public func cancel() async {
        _ = try? await Self.perform(session, delegate, baseURL, "DELETE", BelfryPaths.pairingPIN(pairingID),
                                    body: Optional<PINPairingStartRequest>.none, handshakeRefusal: .expired)
    }

    // MARK: - Helpers

    /// The server's confirmation didn't verify. The server's answer to a nil confirmation says
    /// whether it counts the PIN as wrong; anything else is `.serverConfirmationFailed`.
    private func reportFailedTry() async -> BelfryPINPairingError {
        do {
            let _: PairingResult = try await send("POST", BelfryPaths.pairingPINConfirm(pairingID),
                                                  body: PINPairingConfirmRequest(confirmation: nil))
        } catch let error as BelfryPINPairingError {
            switch error {
            case .wrongPIN, .newPIN, .expired: return error
            default: break
            }
        } catch {}
        return .serverConfirmationFailed
    }

    private func send<Body: Encodable, Response: Decodable>(_ method: String, _ path: String, body: Body) async throws -> Response {
        let (data, response) = try await Self.perform(session, delegate, baseURL, method, path, body: body,
                                                      handshakeRefusal: .expired)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode),
           let refusal = try? BelfryJSON.decoder().decode(PINPairingRefusal.self, from: data) {
            state.withLock { state in
                if let tries = refusal.triesLeft { state.triesLeft = tries }
                if let pins = refusal.pinsLeft { state.pinsLeft = pins }
            }
        }
        guard let value: Response = try Self.decode(response, data, notFound: nil) else {
            throw BelfryPINPairingError.http(status: 0, reason: "invalid response")
        }
        return value
    }

    private static func perform<Body: Encodable>(
        _ session: URLSession, _ delegate: PairingTrustDelegate, _ baseURL: URL, _ method: String, _ path: String,
        body: Body?, handshakeRefusal: BelfryPINPairingError
    ) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: baseURL.appending(path: path), timeoutInterval: 30)
        request.httpMethod = method
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try BelfryJSON.encoder().encode(body)
        }
        do {
            return try await session.data(for: request)
        } catch let error as URLError {
            if delegate.sawKeyChange { throw BelfryPINPairingError.serverKeyMismatch }
            if isHandshakeRefusal(error, presentedCertificate: delegate.presentedCertificate) { throw handshakeRefusal }
            throw error
        }
    }

    /// The server refused this device's certificate: an unknown key while pairing is closed. Only
    /// once this device has sent its certificate; a failure before that (no route, the server's
    /// own certificate, no client certificate asked for) is this side's or the network's, and is
    /// thrown as the `URLError` so it isn't mistaken for "pairing isn't open".
    static func isHandshakeRefusal(_ error: URLError, presentedCertificate: Bool) -> Bool {
        guard presentedCertificate else { return false }
        return [.secureConnectionFailed, .clientCertificateRejected, .networkConnectionLost].contains(error.code)
    }

    /// The decoded body of a 2xx answer, or the refusal as an error. `notFound` replaces a 404 or
    /// 405 without a known reason.
    private static func decode<Response: Decodable>(_ response: URLResponse, _ data: Data,
                                                    notFound: BelfryPINPairingError?) throws -> Response? {
        guard let http = response as? HTTPURLResponse else { throw BelfryPINPairingError.http(status: 0, reason: "invalid response") }
        guard (200..<300).contains(http.statusCode) else { throw refusal(http, data, notFound: notFound) }
        return try? BelfryJSON.decoder().decode(Response.self, from: data)
    }

    static func refusal(_ http: HTTPURLResponse, _ data: Data, notFound: BelfryPINPairingError?) -> BelfryPINPairingError {
        let status = http.statusCode
        if let challenge = BelfryClient.challenge(http) {
            return .http(status: status, reason: challenge.error?.rawValue ?? "unauthorized")
        }
        let refusal = try? BelfryJSON.decoder().decode(PINPairingRefusal.self, from: data)
        switch refusal?.reason {
        case PINPairingReason.wrongPIN?: return .wrongPIN(triesLeft: refusal?.triesLeft ?? 0)
        case PINPairingReason.newPIN?: return .newPIN
        case PINPairingReason.windowClosed?, PINPairingReason.unknownPairing?: return .expired
        case PINPairingReason.notOpen?: return .notOpen
        case PINPairingReason.busy?: return .busy
        case PINPairingReason.rateLimited?: return .rateLimited
        case PINPairingReason.notOffered?: return .notOffered
        case PINPairingReason.storeFailed?: return .storeFailed
        default: break
        }
        if let notFound, status == 404 || status == 405 { return notFound }
        if status == 429 { return .rateLimited }
        let message = refusal?.reason ?? (try? BelfryJSON.decoder().decode(ErrorBody.self, from: data))?.error ?? ""
        return .http(status: status, reason: message)
    }
}

/// Accepts whatever key the server presents and records it, for the PIN exchange to bind and
/// confirm. Used only by `BelfryPINPairing`; every other connection pins a known key
/// (`PinningDelegate`).
final class PairingTrustDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, Sendable {
    nonisolated(unsafe) let identity: SecIdentity
    private let observed = Mutex<KeyPin?>(nil)
    private let observedBytes = Mutex<Data?>(nil)
    private let refusedChange = Mutex(false)
    private let presented = Mutex(false)

    init(identity: SecIdentity) {
        self.identity = identity
    }

    var observedPin: KeyPin? { observed.withLock { $0 } }
    /// The server's key from the first handshake, X9.63: what PIN pairing binds into the PAKE.
    var observedKey: Data? { observedBytes.withLock { $0 } }
    /// A later handshake presented a different key, and was cancelled.
    var sawKeyChange: Bool { refusedChange.withLock { $0 } }
    /// The server asked for this device's certificate and was given it.
    var presentedCertificate: Bool { presented.withLock { $0 } }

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
            presented.withLock { $0 = true }
            return (.useCredential, URLCredential(identity: identity, certificates: nil, persistence: .forSession))
        default:
            return (.performDefaultHandling, nil)
        }
    }
}
#endif
