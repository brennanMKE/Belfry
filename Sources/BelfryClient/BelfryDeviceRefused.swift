// BelfryDeviceRefused.swift

#if canImport(Security)
import Foundation
import Synchronization

/// The server refused this device during the TLS handshake: its pinned key matched, this device
/// sent its certificate, and the connection then ended before any HTTP answer with
/// `URLError` -1005 (`networkConnectionLost`), -1200 (`secureConnectionFailed`) or -1205
/// (`clientCertificateRejected`). Most likely this device was unpaired on the server; a network
/// drop in the middle of the handshake can look the same, so retry once to confirm if that matters.
/// A failure before the certificate was sent (no route, the wrong server key, no certificate
/// asked for) stays the `URLError`.
///
/// Thrown by `BelfryClient` calls and `openDataConnection()`/`dataConnection()`, and the error
/// `BelfryStream.frames` finishes with. A type of its own rather than a `BelfryClientError` case,
/// so a client's exhaustive `switch` over `BelfryClientError` keeps compiling (issue 0225).
public struct BelfryDeviceRefused: Error, Sendable, Equatable, CustomStringConvertible {
    /// The `URLError` code the handshake ended with.
    public let code: URLError.Code

    public init(code: URLError.Code) {
        self.code = code
    }

    public var description: String {
        "the server refused this device's certificate, most likely because it was unpaired (URLError \(code.rawValue))"
    }
}

/// The one rule for a refusal at the handshake, shared by PIN pairing and every pinned connection.
enum HandshakeRefusal {
    static let codes: Set<URLError.Code> = [.secureConnectionFailed, .clientCertificateRejected, .networkConnectionLost]

    /// Only once this device has sent its certificate; a failure before that is this side's or
    /// the network's.
    static func matches(_ error: URLError, presentedCertificate: Bool) -> Bool {
        presentedCertificate && codes.contains(error.code)
    }
}

/// Records the task `URLSession.data(for:delegate:)` creates, so its handshake can be looked up.
final class CreatedTask: NSObject, URLSessionTaskDelegate, Sendable {
    private let created = Mutex<URLSessionTask?>(nil)

    var task: URLSessionTask? { created.withLock { $0 } }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        created.withLock { $0 = task }
    }
}
#endif
