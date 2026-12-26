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

    @Test func refusesAMissingWorkingDirectory() async throws {
        let provider = makeProvider()
        let missing = NSTemporaryDirectory() + "belfry-missing-\(UUID().uuidString)"
        await #expect(throws: PTYProviderError.invalidRequest("working directory not found")) {
            _ = try await provider.create(CreateTerminalRequest(workingDirectory: missing, command: "true"), for: client)
        }
        #expect(await provider.terminals().isEmpty)
    }

    @Test func refusesAWorkingDirectoryItCantEnter() async throws {
        let provider = makeProvider()
        let locked = NSTemporaryDirectory() + "belfry-locked-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: locked, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o000])
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked)
            try? FileManager.default.removeItem(atPath: locked)
        }
        await #expect(throws: PTYProviderError.invalidRequest("working directory can't be entered")) {
            _ = try await provider.create(CreateTerminalRequest(workingDirectory: locked, command: "pwd"), for: client)
        }
        #expect(await provider.terminals().isEmpty)
    }

    @Test func aLeadingTildeIsThisHostsHome() async throws {
        #expect(ShellProvider.workingDirectory("~/Developer/x", home: "/Users/a") == "/Users/a/Developer/x")
        #expect(ShellProvider.workingDirectory("~/Developer/x", home: "/Users/a/") == "/Users/a/Developer/x")
        #expect(ShellProvider.workingDirectory("~", home: "/Users/a") == "/Users/a")
        #expect(ShellProvider.workingDirectory(nil, home: "/Users/a") == "/Users/a")
        #expect(ShellProvider.workingDirectory("", home: "/Users/a") == "/Users/a")
        #expect(ShellProvider.workingDirectory("/tmp", home: "/Users/a") == "/tmp")
        #expect(ShellProvider.workingDirectory("~other/x", home: "/Users/a") == "~other/x")

        let home = FileManager.default.temporaryDirectory.appendingPathComponent("belfry-home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("project"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let provider = ShellProvider(configuration: .init(shell: "/bin/sh", loginShell: false, environment: ["PATH": "/usr/bin:/bin"],
                                                          homeDirectory: home.path, terminateGrace: .milliseconds(200)))
        let info = try await provider.create(CreateTerminalRequest(workingDirectory: "~/project", command: "pwd -P"), for: client)
        let attachment = try await provider.attach(info.id, role: .controller, for: client)
        let text = try await read(attachment) { _, text in text.contains("project") }
        #expect(text.contains(home.resolvingSymlinksInPath().appendingPathComponent("project").path))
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

    /// Issue 0253.
    @Test func aTerminalBeingEndedIsListedAsEndingUntilItExits() async throws {
        let provider = makeProvider()
        let info = try await provider.create(CreateTerminalRequest(command: "trap '' HUP TERM; echo trapped; read line"), for: client)
        let attachment = try await provider.attach(info.id, role: .controller, for: client)
        _ = try await read(attachment) { _, text in text.contains("trapped") }
        #expect(await provider.endingTerminals().isEmpty)
        try await provider.terminate(info.id, by: client)
        #expect(await provider.endingTerminals() == [info.id])
        _ = try await read(attachment) { frame, _ in if case .exited = frame { true } else { false } }
        #expect(await provider.endingTerminals().isEmpty)
    }

    @Test func backspaceErasesAWholeUTF8Character() async throws {
        let provider = makeProvider()
        let info = try await provider.create(CreateTerminalRequest(command: "stty -a; echo stty-done"), for: client)
        let attachment = try await provider.attach(info.id, role: .controller, for: client)
        let text = String(decoding: attachment.replay, as: UTF8.self)
            + (try await read(attachment) { _, text in text.contains("stty-done") })
        let flags = text.components(separatedBy: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ";")))
        #expect(flags.contains("iutf8"))
        #expect(!flags.contains("-iutf8"))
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

@Suite(.timeLimit(.minutes(1)))
struct ShellProviderAgentTests {
    let base = ShellProviderTests()

    func environmentLine(_ request: CreateTerminalRequest) async throws -> (CreatedTerminal, [String]) {
        let provider = base.makeProvider()
        let created = try await provider.create(request, for: .local("kolo"))
        let attachment = try await provider.attach(created.id, role: .controller, for: .local("kolo"))
        await attachment.receive(.input(Data("\n".utf8)))
        let text = try await base.read(attachment) { _, text in text.contains("<end>") }
        try await provider.terminate(created.id, by: .local("kolo"))
        let line = text.components(separatedBy: "<env>").last!.components(separatedBy: "<end>").first!
        return (created, line.components(separatedBy: "|"))
    }

    static let printEnvironment = #"read x; printf '<env>%s|%s|%s<end>\n' "$BELFRY_TERMINAL_ID" "${BELFRY_STATUS_SECRET:-none}" "${BELFRY_CONTROL_SECRET:-none}""#

    @Test func exportsTheStatusSecretByDefaultAndTheControlSecretOnlyWhenAsked() async throws {
        let (created, values) = try await environmentLine(CreateTerminalRequest(command: Self.printEnvironment))
        #expect(values == [created.id, created.secrets.status.value, "none"])
        #expect(created.creator == .local(client: "kolo"))

        let (both, bothValues) = try await environmentLine(CreateTerminalRequest(command: Self.printEnvironment,
                                                                                 exportSecrets: [.control, .status]))
        #expect(bothValues == [both.id, both.secrets.status.value, both.secrets.control.value])

        let (none, noneValues) = try await environmentLine(CreateTerminalRequest(command: Self.printEnvironment, exportSecrets: []))
        #expect(noneValues == [none.id, "none", "none"])
    }

    @Test func secretsStayOutOfTerminalInfo() async throws {
        let provider = base.makeProvider()
        let created = try await provider.create(CreateTerminalRequest(command: "cat", labels: ["runtime": "sh"]), for: .local("kolo"))
        let listed = String(decoding: try BelfryJSON.encoder().encode(await provider.terminals()), as: UTF8.self)
        #expect(!listed.contains(created.secrets.control.value) && !listed.contains(created.secrets.status.value))
        #expect(listed.contains("\"runtime\":\"sh\""))
        #expect(await provider.secrets(for: created.id) == created.secrets)
        try await provider.terminate(created.id, by: .local("kolo"))
    }

    @Test func acksSequencedInputOnceWritten() async throws {
        let provider = base.makeProvider()
        let created = try await provider.create(CreateTerminalRequest(command: "cat"), for: .local("kolo"))
        let attachment = try await provider.attach(created.id, role: .controller, for: .local("kolo"))
        await attachment.receive(.sequencedInput(seq: 1, Data("one\n".utf8)))
        await attachment.receive(.sequencedInput(seq: 2, Data("two\n".utf8)))
        var acks: [UInt64] = []
        _ = try await base.read(attachment) { frame, _ in
            if case .inputAck(let seq) = frame { acks.append(seq) }
            return acks.count == 2
        }
        #expect(acks == [1, 2])
        await attachment.receive(.closeInput)
        _ = try await base.read(attachment) { frame, _ in frame == .error("closeInput applies only to pipe processes") }
        try await provider.terminate(created.id, by: .local("kolo"))
    }

    @Test func refusesPipesAndAnnotatesStatus() async throws {
        let provider = base.makeProvider()
        await #expect(throws: PTYProviderError.conflict("this server can't host pipe processes")) {
            _ = try await provider.create(CreateTerminalRequest(kind: .pipe), for: .local("kolo"))
        }
        let created = try await provider.create(CreateTerminalRequest(command: "cat"), for: .local("kolo"))
        let attachment = try await provider.attach(created.id, role: .observer, for: .local("batty"))
        let ask = TerminalAttention(level: .review, reason: "diff ready")
        try await ProcessAccess(provider: provider).setAttention(created.id, ask, secret: created.secrets.status.value)
        _ = try await base.read(attachment) { frame, _ in frame == .status(TerminalStatusReport(attention: ask)) }
        #expect(await provider.terminals().first?.attention == ask)
        try await provider.terminate(created.id, by: .local("kolo"))
    }
}
