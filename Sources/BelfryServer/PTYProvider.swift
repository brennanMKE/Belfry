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

    /// What a provider records on terminals this client creates.
    public var owner: TerminalOwner? {
        keyHash.map { TerminalOwner(deviceName: deviceName, keyHash: $0) }
    }
}

public enum PTYProviderError: Error, Sendable, Equatable {
    case notFound(String)
    /// The calling device may not do this.
    case notPermitted(String)
    /// The terminal's state doesn't allow it (forgetting a running terminal, attaching to an
    /// exited one).
    case conflict(String)
    case spawnFailed(String)
}

/// The seam between Belfry and whatever owns the PTYs: Batty's BattyHost through a gateway, a
/// test provider, or a standalone one later. Belfry never spawns processes itself.
public protocol PTYProvider: Sendable {
    func terminals() async -> [TerminalInfo]
    func create(_ request: CreateTerminalRequest, for client: ClientIdentity) async throws -> TerminalInfo
    func terminate(_ id: String, by client: ClientIdentity) async throws
    /// Drops an exited terminal's record. Throws `conflict` while it is still running.
    func forget(_ id: String, by client: ClientIdentity) async throws
    /// Opens a stream and enforces one controller per terminal (a second controller demotes
    /// the first with `.role(.observer)`). The replay snapshot and the live subscription must be
    /// taken atomically, so no output is lost or repeated between them.
    func attach(_ id: String, role: TerminalRole, for client: ClientIdentity) async throws -> any TerminalAttachment
}

public protocol TerminalAttachment: Sendable {
    var role: TerminalRole { get async }
    /// Scrollback captured at attach. The server sends it as `.replay` frames, then
    /// `.replayEnd`, then `.geometry`, then `frames`.
    var replay: Data { get }
    /// The PTY's grid at attach.
    var grid: TerminalGrid { get }
    /// Live frames after attach: `.output`, `.geometry`, `.metadata`, `.role`, `.exited`, `.error`. Finishes
    /// when the terminal exits or the attachment ends. Replay frames here are dropped. Bound it
    /// (`FrameOutlet`), so a client that stops reading can't make the server hold output without limit.
    var frames: AsyncStream<StreamFrame> { get }
    /// A frame from the client, already checked by `StreamGate`.
    func receive(_ frame: StreamFrame) async
    func detach() async
}

/// Role enforcement on frames from the client, independent of the provider, so an observer is
/// refused here even if a provider forgets to check.
public enum StreamGate {
    /// Whether a provider's live frame may go to the client.
    public static func isLiveServerFrame(_ frame: StreamFrame) -> Bool {
        switch frame {
        case .output, .geometry, .metadata, .exited, .role, .error: true
        case .replay, .replayEnd, .input, .resize: false
        }
    }

    public enum Decision: Equatable, Sendable {
        case forward
        case refuse(StreamFrame)
    }

    /// The largest grid a client may ask for; a PTY far beyond any screen only makes programs
    /// allocate huge buffers.
    public static let maxGridCells: UInt16 = 4096

    public static func check(_ frame: StreamFrame, role: TerminalRole) -> Decision {
        if frame.requiresController && role != .controller {
            return .refuse(.error("observers can't send input or resize"))
        }
        switch frame {
        case .resize(let grid) where grid.columns == 0 || grid.rows == 0
            || grid.columns > maxGridCells || grid.rows > maxGridCells:
            return .refuse(.error("grid out of range"))
        case .input, .resize: return .forward
        default: return .refuse(.error("not a client frame"))
        }
    }
}
