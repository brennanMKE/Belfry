// EchoProvider.swift

import BelfryProtocol
import BelfryServer
import Foundation

/// An in-process PTYProvider for tests: each terminal echoes controller input back as output to
/// every attached client and keeps it as scrollback. No processes.
actor EchoProvider: PTYProvider {
    private struct Terminal {
        var info: TerminalInfo
        var scrollback = Data()
        var attachments: [UUID: EchoAttachment] = [:]
        var controller: UUID?
    }

    private var terminals: [String: Terminal] = [:]
    private var nextID = 1

    func terminals() async -> [TerminalInfo] {
        terminals.values.map(\.info).sorted { $0.id < $1.id }
    }

    func create(_ request: CreateTerminalRequest, for client: ClientIdentity) async throws -> TerminalInfo {
        let id = "t\(nextID)"
        nextID += 1
        let info = TerminalInfo(id: id, title: request.command ?? "echo", workingDirectory: request.workingDirectory,
                                command: request.command, createdAt: Date(), columns: request.columns,
                                rows: request.rows, pixelWidth: request.pixelWidth, pixelHeight: request.pixelHeight,
                                owner: client.owner)
        terminals[id] = Terminal(info: info)
        return info
    }

    func terminate(_ id: String, by client: ClientIdentity) async throws {
        guard var terminal = terminals[id] else { throw PTYProviderError.notFound(id) }
        terminal.info.state = .exited(code: 0)
        let runtime = UInt64(max(0, Date().timeIntervalSince(terminal.info.createdAt)) * 1000)
        for attachment in terminal.attachments.values {
            attachment.continuation.yield(.exited(code: 0, runtimeMilliseconds: runtime))
            attachment.continuation.finish()
        }
        terminal.attachments = [:]
        terminals[id] = terminal
    }

    func forget(_ id: String, by client: ClientIdentity) async throws {
        guard let terminal = terminals[id] else { throw PTYProviderError.notFound(id) }
        guard terminal.info.state != .running else { throw PTYProviderError.conflict("terminal \(id) is running") }
        terminals[id] = nil
    }

    func attach(_ id: String, role: TerminalRole, for client: ClientIdentity) async throws -> any TerminalAttachment {
        guard var terminal = terminals[id] else { throw PTYProviderError.notFound(id) }
        guard terminal.info.state == .running else { throw PTYProviderError.conflict("terminal \(id) has exited") }
        let grid = TerminalGrid(columns: UInt16(terminal.info.columns), rows: UInt16(terminal.info.rows),
                                pixelWidth: UInt16(terminal.info.pixelWidth), pixelHeight: UInt16(terminal.info.pixelHeight))
        let attachment = EchoAttachment(provider: self, terminal: id, role: role, replay: terminal.scrollback, grid: grid)
        if role == .controller {
            if let previous = terminal.controller, let demoted = terminal.attachments[previous] {
                demoted.setRole(.observer)
                demoted.continuation.yield(.role(.observer))
            }
            terminal.controller = attachment.id
            terminal.info.controller = client.deviceName
        }
        terminal.attachments[attachment.id] = attachment
        terminal.info.observerCount = terminal.attachments.count - (terminal.controller == nil ? 0 : 1)
        terminals[id] = terminal
        return attachment
    }

    func receive(_ frame: StreamFrame, from attachment: UUID, terminal id: String) {
        guard var terminal = terminals[id], terminal.controller == attachment else { return }
        switch frame {
        case .input(let bytes) where bytes.starts(with: Data("title ".utf8)):
            let title = String(decoding: bytes.dropFirst(6), as: UTF8.self)
            terminal.info.title = title
            for other in terminal.attachments.values { other.continuation.yield(.metadata(TerminalMetadata(title: title))) }
        case .input(let bytes):
            terminal.scrollback.append(bytes)
            terminal.info.lastOutputAt = Date()
            for other in terminal.attachments.values { other.continuation.yield(.output(bytes)) }
        case .resize(let grid):
            terminal.info.columns = Int(grid.columns)
            terminal.info.rows = Int(grid.rows)
            terminal.info.pixelWidth = Int(grid.pixelWidth)
            terminal.info.pixelHeight = Int(grid.pixelHeight)
            for other in terminal.attachments.values { other.continuation.yield(.geometry(grid)) }
        default:
            return
        }
        terminals[id] = terminal
    }

    func detach(_ attachment: UUID, terminal id: String) {
        guard var terminal = terminals[id], let removed = terminal.attachments.removeValue(forKey: attachment) else { return }
        removed.continuation.finish()
        if terminal.controller == attachment {
            terminal.controller = nil
            terminal.info.controller = nil
        }
        terminal.info.observerCount = terminal.attachments.count - (terminal.controller == nil ? 0 : 1)
        terminals[id] = terminal
    }

    func info(_ id: String) -> TerminalInfo? { terminals[id]?.info }
}

final class EchoAttachment: TerminalAttachment, @unchecked Sendable {
    let id = UUID()
    let provider: EchoProvider
    let terminal: String
    let replay: Data
    let grid: TerminalGrid
    let frames: AsyncStream<StreamFrame>
    let continuation: AsyncStream<StreamFrame>.Continuation
    private let lock = NSLock()
    private var currentRole: TerminalRole

    init(provider: EchoProvider, terminal: String, role: TerminalRole, replay: Data, grid: TerminalGrid) {
        self.provider = provider
        self.terminal = terminal
        self.currentRole = role
        self.replay = replay
        self.grid = grid
        (frames, continuation) = AsyncStream.makeStream()
    }

    var role: TerminalRole { lock.withLock { currentRole } }

    func setRole(_ role: TerminalRole) { lock.withLock { currentRole = role } }

    func receive(_ frame: StreamFrame) async {
        await provider.receive(frame, from: id, terminal: terminal)
    }

    func detach() async {
        await provider.detach(id, terminal: terminal)
    }
}
