// TerminalSession.swift

#if os(macOS)
import BelfryClient
import BelfryCLIKit
import BelfryIdentity
import BelfryProtocol
import Darwin
import Foundation

/// This terminal window, attached to a remote Belfry terminal (issue 0143): raw mode in, the
/// stream's output out, window size changes forwarded while it controls. Ends on `~.`, a
/// `belfry disconnect` on the host (4003), the terminal's exit, or another client taking
/// control. Never logs what passes through.
struct TerminalSession {
    let client: BelfryClient
    let host: PairedHost
    let terminal: TerminalInfo
    let role: TerminalRole
    let ifUncontrolled: Bool
    let cli: String

    enum Outcome: Sendable {
        case detachedHere
        case detachedThere
        case exited(Int32)
        case controlTaken
        case controlled
        case failed(String)
    }

    /// A new name for every controller attach (issue 0243): with it, another app of this device
    /// can't take control with `ifUncontrolled` while this window holds it. An older host ignores
    /// the query item.
    static func streamName(for role: TerminalRole) -> UUID? { role == .controller ? UUID() : nil }

    private var label: String { terminal.number.map { "\(host.name) #\($0)" } ?? "\(host.name) \(terminal.id)" }
    private var selector: String { terminal.number.map(String.init) ?? terminal.id }

    func run() async throws -> String {
        let stream = client.stream(terminal.id, role: role, ifUncontrolled: role == .controller && ifUncontrolled,
                                   stream: Self.streamName(for: role))
        let raw = try RawMode.enter()
        TerminalIO.write(Array("\u{1b}[H\u{1b}[2J".utf8))
        let outcome = await withTaskGroup(of: Outcome?.self) { group in
            group.addTask { await frames(stream) }
            group.addTask { await input(stream) }
            if role == .controller { group.addTask { await resizes(stream) } }
            var first: Outcome?
            for await result in group {
                if let result { first = result; break }
            }
            group.cancelAll()
            return first ?? .detachedHere
        }
        stream.close()
        raw.restore()
        let again = "`\(cli) control \(selector) --host \(host.name)`"
        switch outcome {
        case .detachedHere, .detachedThere:
            return "\n[\(cli): detached from \(label); it keeps running. \(again) to return]\n"
        case .exited(let code):
            return "\n[\(cli): \(label) exited with \(code)]\n"
        case .controlTaken:
            return "\n[\(cli): another client took control of \(label). \(again) --take to take it back]\n"
        case .controlled:
            let who = terminal.controller.map { " by \($0)" } ?? ""
            throw CLIFailure(code: .failed, message: "\(label) is controlled\(who): `\(cli) control \(selector) --take` takes it, `\(cli) observe \(selector)` watches")
        case .failed(let message):
            throw CLIFailure(code: .failed, message: "\(label): \(message)")
        }
    }

    private func frames(_ stream: BelfryStream) async -> Outcome? {
        var lastError: String?
        do {
            for try await frame in stream.frames {
                switch frame {
                case .replay(let bytes), .output(let bytes):
                    TerminalIO.write([UInt8](bytes))
                case .exited(let code, _):
                    return .exited(code)
                case .role(.observer) where role == .controller:
                    return .controlTaken
                case .error(BelfryCloseReason.detached):
                    return .detachedThere
                case .error(BelfryCloseReason.displaced):
                    return .controlTaken
                case .error(let message):
                    lastError = message
                default:
                    continue
                }
            }
            return .detachedThere
        } catch BelfryStreamEnd.controlled {
            return .controlled
        } catch BelfryStreamEnd.closed(BelfryCloseCode.detached, _) {
            return .detachedThere
        } catch BelfryStreamEnd.closed(BelfryCloseCode.displaced, _) {
            return .controlTaken
        } catch let end as BelfryStreamEnd {
            return .failed(lastError ?? "\(end)")
        } catch {
            return .failed(lastError ?? error.localizedDescription)
        }
    }

    /// Keystrokes to the terminal while controlling; `~.` at a line's start detaches either way.
    private func input(_ stream: BelfryStream) async -> Outcome? {
        var escape = DetachEscape()
        for await chunk in TerminalIO.standardInput() {
            switch escape.feed(chunk) {
            case .send(let bytes):
                guard role == .controller, !bytes.isEmpty else { continue }
                do { try await stream.send(.input(Data(bytes))) } catch { return .failed("can't send input") }
            case .detach(let bytes):
                if role == .controller, !bytes.isEmpty { try? await stream.send(.input(Data(bytes))) }
                return .detachedHere
            }
        }
        return Task.isCancelled ? nil : .detachedHere
    }

    private func resizes(_ stream: BelfryStream) async -> Outcome? {
        if let size = TerminalIO.windowSize() { try? await stream.send(.resize(size)) }
        for await size in TerminalIO.windowSizeChanges() {
            try? await stream.send(.resize(size))
        }
        return nil
    }
}

/// The controlling terminal in raw mode, restored by `restore()`.
final class RawMode: @unchecked Sendable {
    private var saved = termios()

    static func enter() throws -> RawMode {
        let mode = RawMode()
        guard tcgetattr(STDIN_FILENO, &mode.saved) == 0 else {
            throw CLIFailure(code: .failed, message: "stdin isn't a terminal")
        }
        var raw = mode.saved
        cfmakeraw(&raw)
        tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw)
        return mode
    }

    func restore() {
        tcsetattr(STDIN_FILENO, TCSAFLUSH, &saved)
    }
}

enum TerminalIO {
    static func write(_ bytes: [UInt8]) {
        var offset = 0
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes { Darwin.write(STDOUT_FILENO, $0.baseAddress, $0.count) }
            if written < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return
            }
            offset += written
        }
    }

    static func windowSize() -> TerminalGrid? {
        var size = winsize()
        guard ioctl(STDOUT_FILENO, TIOCGWINSZ, &size) == 0, size.ws_col > 0, size.ws_row > 0 else { return nil }
        return TerminalGrid(columns: size.ws_col, rows: size.ws_row, pixelWidth: size.ws_xpixel, pixelHeight: size.ws_ypixel)
    }

    /// Bytes typed on stdin, read on a thread of its own (a blocking read can't be cancelled).
    static func standardInput() -> AsyncStream<[UInt8]> {
        AsyncStream { continuation in
            let thread = Thread {
                var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    let count = buffer.withUnsafeMutableBytes { Darwin.read(STDIN_FILENO, $0.baseAddress, $0.count) }
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { break }
                    if case .terminated = continuation.yield(Array(buffer[0..<count])) { return }
                }
                continuation.finish()
            }
            thread.start()
        }
    }

    static func windowSizeChanges() -> AsyncStream<TerminalGrid> {
        AsyncStream { continuation in
            let source = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: .global())
            source.setEventHandler {
                if let size = windowSize() { continuation.yield(size) }
            }
            source.resume()
            let box = SourceBox(source)
            continuation.onTermination = { _ in box.source.cancel() }
        }
    }
}

private final class SourceBox: @unchecked Sendable {
    let source: any DispatchSourceSignal
    init(_ source: any DispatchSourceSignal) { self.source = source }
}
#endif
