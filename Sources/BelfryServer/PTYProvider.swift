// PTYProvider.swift

import BelfryProtocol
import Foundation

/// Who is asking. Until PhotonHTTP exposes the peer certificate to handlers, the server can
/// only say "a paired device" (see docs/plan.md, PhotonHTTP requirements).
public struct ClientIdentity: Sendable, Hashable {
    public var deviceName: String
    public var keyHash: String?

    public init(deviceName: String, keyHash: String? = nil) {
        self.deviceName = deviceName
        self.keyHash = keyHash
    }
}

public enum PTYProviderError: Error, Sendable, Equatable {
    case notFound(String)
    case notPermitted(String)
    case spawnFailed(String)
}

/// The seam between Belfry and whatever owns the PTYs: Batty's BattyHost through a gateway, a
/// test provider, or a standalone one later. Belfry never spawns processes itself.
public protocol PTYProvider: Sendable {
    func terminals() async -> [TerminalInfo]
    func create(_ request: CreateTerminalRequest, for client: ClientIdentity) async throws -> TerminalInfo
    func terminate(_ id: String, by client: ClientIdentity) async throws
    /// Opens a stream. The provider sends the replay as the first `.output` frames, then
    /// `.geometry`, then live frames, and enforces one controller per terminal.
    func attach(_ id: String, role: TerminalRole, for client: ClientIdentity) async throws -> any TerminalAttachment
}

public protocol TerminalAttachment: Sendable {
    var role: TerminalRole { get async }
    /// Frames for the client. Finishes when the terminal exits or the attachment ends.
    var frames: AsyncStream<StreamFrame> { get }
    /// A frame from the client, already checked by `StreamGate`.
    func receive(_ frame: StreamFrame) async
    func detach() async
}

/// Role enforcement on frames from the client, independent of the provider, so an observer is
/// refused here even if a provider forgets to check.
public enum StreamGate {
    public enum Decision: Equatable, Sendable {
        case forward
        case refuse(StreamFrame)
    }

    public static func check(_ frame: StreamFrame, role: TerminalRole) -> Decision {
        if frame.requiresController && role != .controller {
            return .refuse(.error("observers can't send input or resize"))
        }
        switch frame {
        case .input, .resize: return .forward
        default: return .refuse(.error("not a client frame"))
        }
    }
}
