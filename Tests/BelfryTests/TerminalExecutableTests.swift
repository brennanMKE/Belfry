// TerminalExecutableTests.swift

#if os(macOS)
import BelfryCLIKit
import BelfryProtocol
@testable import BelfryServer
@testable import BelfryShell
import Foundation
import Testing

/// Issue 0222: `TerminalInfo.executable` is the program the server exec'd, never the arguments.
@Suite struct TerminalExecutableWireTests {
    @Test func olderJSONDecodesWithoutItAndItRoundTrips() throws {
        let old = #"{"id":"t1","title":"sh","command":"sh","createdAt":"2027-01-15T08:00:00Z","columns":80,"rows":24,"state":{"running":{}}}"#
        let decoded = try BelfryJSON.decoder().decode(TerminalInfo.self, from: Data(old.utf8))
        #expect(decoded.executable == nil)
        #expect((try JSONSerialization.jsonObject(with: BelfryJSON.encoder().encode(decoded)) as? [String: Any])?["executable"] == nil)

        let info = TerminalInfo(id: "t2", title: "zsh", command: "zsh", createdAt: Date(timeIntervalSince1970: 1_800_000_000),
                                columns: 80, rows: 24, executable: "/opt/homebrew/bin/claude")
        let data = try BelfryJSON.encoder().encode(info)
        #expect((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["executable"] as? String == "/opt/homebrew/bin/claude")
        #expect(try BelfryJSON.decoder().decode(TerminalInfo.self, from: data) == info)
    }

    @Test func cleaningDropsControlCharactersAndCutsTo1024Bytes() {
        #expect(TerminalInfo.cleanExecutable("/bin/zsh") == "/bin/zsh")
        #expect(TerminalInfo.cleanExecutable("/tmp/a\u{1B}[31m\nb\u{7}\u{202E}c") == "/tmp/a[31mbc")
        #expect(TerminalInfo.cleanExecutable("\n\t") == nil)
        #expect(TerminalInfo.cleanExecutable(nil) == nil)
        let long = "/" + String(repeating: "é", count: 600)
        let cut = try? #require(TerminalInfo.cleanExecutable(long))
        #expect(cut?.utf8.count == 1023)
        #expect(cut.map { long.hasPrefix($0) } == true)
        #expect(TerminalInfo.maxExecutableBytes == 1024)
    }
}

@Suite(.timeLimit(.minutes(1))) struct TerminalExecutableShellTests {
    let book = ClientIdentity(deviceName: "book", keyHash: String(repeating: "a", count: 64))

    func makeProvider() -> ShellProvider {
        ShellProvider(configuration: .init(shell: "/bin/sh", loginShell: false,
                                           environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
                                           homeDirectory: NSTemporaryDirectory(), terminateGrace: .milliseconds(200)))
    }

    func end(_ provider: ShellProvider, _ id: String) async throws {
        let observer = try await provider.attach(id, role: .observer, for: book)
        try await provider.terminate(id, by: book)
        for await frame in observer.frames { if case .exited = frame { break } }
    }

    /// A display name changes `command`, never `executable`; a bare name is its path on `PATH`;
    /// arguments are nowhere in the terminal's JSON; a hand-off carries it.
    @Test func aLocalCreateNamesTheResolvedProgramNotItsDisplayOrArguments() async throws {
        let provider = makeProvider()
        let created = try await provider.createLocal(
            LocalCreateRequest(arguments: ["sh", "-c", "exec cat # hunter2-secret"], environment: ["PATH": "/bin"],
                               displayName: "zsh"),
            for: .local("dumont"))
        let id = created.terminal.id
        #expect(created.terminal.command == "zsh")
        #expect(created.terminal.executable == "/bin/sh")
        let listed = try #require(await provider.terminals().first { $0.id == id })
        #expect(listed.executable == "/bin/sh")
        let json = String(decoding: try BelfryJSON.encoder().encode(listed), as: UTF8.self)
        #expect(!json.contains("hunter2") && !json.contains("exec cat"))

        let absolute = try await provider.createLocal(LocalCreateRequest(arguments: ["/bin/cat"]), for: .local("dumont"))
        #expect(absolute.terminal.executable == "/bin/cat" && absolute.terminal.command == "cat")

        let state = await provider.prepareHandoff()
        let decoded = try PropertyListDecoder().decode(ShellProvider.HandoffState.self, from: try PropertyListEncoder().encode(state))
        #expect(decoded.terminals.first { $0.info.id == id }?.info.executable == "/bin/sh")
        await provider.cancelHandoff()

        try await end(provider, id)
        try await end(provider, absolute.terminal.id)
        #expect(await provider.terminals().first { $0.id == id }?.executable == "/bin/sh")
    }

    /// A device's create runs its `command` through the host's shell, so that shell is what ran.
    @Test func aDeviceCreateNamesTheShell() async throws {
        let provider = makeProvider()
        let created = try await provider.create(CreateTerminalRequest(command: "exec cat # hunter2-secret"), for: book)
        #expect(created.terminal.executable == "/bin/sh")
        let plain = try await provider.create(CreateTerminalRequest(), for: book)
        #expect(plain.terminal.executable == "/bin/sh")
        try await end(provider, created.terminal.id)
        try await end(provider, plain.terminal.id)
    }
}

@Suite(.timeLimit(.minutes(1))) struct TerminalExecutableVerbTests {
    @Test(arguments: CLITransport.allCases) func infoPrintsTheExecutable(_ transport: CLITransport) async throws {
        let fixture = try await CLIFixture.make(transport)
        let created = try await fixture.provider.create(CreateTerminalRequest(command: "zsh"), for: .local("kolo"))
        await fixture.provider.setExecutable(created.id, "/bin/zsh")
        let text = await fixture.run(["info", created.id])
        #expect(text.stdout.contains("executable: /bin/zsh\n"), "\(text.stderr)")
        let json = await fixture.run(["info", created.id, "--json"])
        let object = try JSONSerialization.jsonObject(with: Data(json.stdout.utf8)) as? [String: Any]
        #expect(object?["executable"] as? String == "/bin/zsh")

        let unknown = try await fixture.provider.create(CreateTerminalRequest(command: "zsh"), for: .local("kolo"))
        #expect(!(await fixture.run(["info", unknown.id])).stdout.contains("executable:"))
    }
}
#endif
