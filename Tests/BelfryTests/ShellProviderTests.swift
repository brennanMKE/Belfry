// ShellProviderTests.swift

import BelfryProtocol
import BelfryServer
@testable import BelfryShell
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1)))
struct ShellProviderTests {
    let client = ClientIdentity(deviceName: "test")

    func makeProvider() -> ShellProvider {
        ShellProvider(configuration: .init(shell: "/bin/sh", loginShell: false,
                                           environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
                                           homeDirectory: NSTemporaryDirectory(), terminateGrace: .milliseconds(200)))
    }

    /// Reads frames until `done` says so, collecting output text on the way.
    func read(_ attachment: any TerminalAttachment, until done: (StreamFrame, String) -> Bool) async throws -> String {
        var text = ""
        for await frame in attachment.frames {
            if case .output(let bytes) = frame { text += String(decoding: bytes, as: UTF8.self) }
            if done(frame, text) { return text }
        }
        throw LoopbackError.streamEnded
    }

    @Test func runsAProcessOnAPTY() async throws {
        let provider = makeProvider()
        let info = try await provider.create(CreateTerminalRequest(command: "cat", columns: 90, rows: 20), for: client)
        #expect(info.pid != nil)
        let attachment = try await provider.attach(info.id, role: .controller, for: client)
        #expect(attachment.grid.columns == 90)

        await attachment.receive(.input(Data("hello pty\n".utf8)))
        let echoed = try await read(attachment) { _, text in text.components(separatedBy: "hello pty").count > 2 }
        #expect(echoed.contains("hello pty"))

        let grid = TerminalGrid(columns: 100, rows: 30)
        await attachment.receive(.resize(grid))
        _ = try await read(attachment) { frame, _ in frame == .geometry(grid) }
        #expect(await provider.terminals().first?.columns == 100)

        let observer = try await provider.attach(info.id, role: .observer, for: client)
        #expect(String(decoding: observer.replay, as: UTF8.self).contains("hello pty"))

        try await provider.terminate(info.id, by: client)
        _ = try await read(attachment) { frame, _ in if case .exited = frame { true } else { false } }
        #expect(await provider.terminals().first?.state != .running)
        try await provider.forget(info.id, by: client)
        #expect(await provider.terminals().isEmpty)
    }

    @Test func reportsTheExitCode() async throws {
        let provider = makeProvider()
        let info = try await provider.create(CreateTerminalRequest(command: "read line; exit 3"), for: client)
        let attachment = try await provider.attach(info.id, role: .controller, for: client)
        await attachment.receive(.input(Data("\n".utf8)))
        var code: Int32?
        _ = try await read(attachment) { frame, _ in
            if case .exited(let exit, _) = frame { code = exit }
            return code != nil
        }
        #expect(code == 3)
        await #expect(throws: PTYProviderError.conflict("terminal \(info.id) has exited")) {
            _ = try await provider.attach(info.id, role: .observer, for: client)
        }
    }

    @Test func observersCantType() async throws {
        let provider = makeProvider()
        let info = try await provider.create(CreateTerminalRequest(command: "cat"), for: client)
        let controller = try await provider.attach(info.id, role: .controller, for: client)
        let second = try await provider.attach(info.id, role: .controller, for: client)
        _ = try await read(controller) { frame, _ in frame == .role(.observer) }
        #expect(await controller.role == .observer)
        #expect(await second.role == .controller)
        try await provider.terminate(info.id, by: client)
    }

    @Test(arguments: [
        ("\u{1b}]0;hello\u{07}", "hello"),
        ("x\u{1b}]2;one\u{1b}\\y\u{1b}]0;two\u{07}", "two"),
        ("\u{1b}]0;unterminated", nil),
        ("plain", nil),
    ] as [(String, String?)])
    func findsWindowTitles(input: String, title: String?) {
        #expect(TitleScanner.lastTitle(in: Data(input.utf8)) == title)
    }
}
