// ClientOnlyTests.swift

@testable import BelfryCLIKit
import BelfryIdentity
import BelfryProtocol
import Foundation
import Synchronization
import Testing

/// A machine with no Belfry server, only paired hosts (issue 0157).
@Suite struct ClientOnlyTests {
    final class RecordingRemote: RemoteVerbRunner {
        let calls = Mutex<[String]>([])

        func run(_ verb: String, _ parsed: ParsedArguments, json: Bool, context: CLIContext) async throws -> Data {
            calls.withLock { $0.append("\(verb) \(parsed.value("host") ?? "-")\(parsed.has("detached") ? " detached" : "")") }
            return Data("listed\n".utf8)
        }
    }

    /// A temp home with an empty instance registry, no socket and its own client store.
    final class Machine: Sendable {
        let folder: URL
        let registry: BelfryInstanceRegistry
        let socket: String
        let clientHome: URL
        let remote = RecordingRemote()
        let connects = Mutex<[String]>([])

        init() {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("belfry-client-only-\(UUID().uuidString)")
            registry = BelfryInstanceRegistry(root: folder.appendingPathComponent("instances"),
                                              home: folder.appendingPathComponent("home"), layout: .macOS)
            socket = folder.appendingPathComponent("data/run/belfry.sock").path
            clientHome = folder.appendingPathComponent("client")
        }

        func pair(_ names: [String], defaultHost: String? = nil) throws {
            let when = Date(timeIntervalSince1970: 1_800_000_000)
            try BelfryClientStore(folder: clientHome).updateHosts { hosts in
                for (index, name) in names.enumerated() {
                    hosts.upsert(PairedHost(name: name, url: URL(string: "https://\(name):7622")!, keyHash: "a\(index)", pairedAt: when))
                }
                hosts.defaultHost = defaultHost
                return hosts
            }
        }

        func run(_ arguments: [String], env: [String: String] = [:], remote: Bool = true) async -> CLIOutput {
            let registry = registry
            let socket = socket
            var environment = env
            environment["BELFRY_CLIENT_HOME"] = clientHome.path
            let context = CLIContext(environment: environment, defaultSocket: socket,
                                     connect: { path, client in
                                         self.connects.withLock { $0.append(path) }
                                         return UnixSocketLocalTierClient(socketPath: path, client: client)
                                     },
                                     registry: registry, remote: remote ? self.remote : nil,
                                     hasLocalServer: { ClientOnly.localServerExists(registry: registry, defaultSocket: socket) })
            return await BelfryCLI.run(arguments, context: context)
        }

        func cleanUp() { try? FileManager.default.removeItem(at: folder) }
    }

    @Test func aServerIsThereWhenItsSocketOrDataFolderIs() throws {
        let machine = Machine()
        defer { machine.cleanUp() }
        #expect(!ClientOnly.localServerExists(registry: machine.registry, defaultSocket: machine.socket))

        let run = URL(fileURLWithPath: machine.socket).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: machine.socket, contents: nil)
        #expect(ClientOnly.localServerExists(registry: machine.registry, defaultSocket: machine.socket))
        try FileManager.default.removeItem(atPath: machine.socket)

        try FileManager.default.createDirectory(at: machine.registry.builtInDataFolder(BelfryInstance.prod),
                                                withIntermediateDirectories: true)
        #expect(ClientOnly.localServerExists(registry: machine.registry, defaultSocket: machine.socket))
    }

    @Test(arguments: [["pair"], ["pair", "open"], ["devices"], ["diagnostics"], ["handoff"], ["server", "start"],
                      ["server", "stop", "--yes"], ["web", "setup-code"], ["status"]])
    func serverVerbsSayThereIsNoServerAndConnectToNothing(_ arguments: [String]) async {
        let machine = Machine()
        defer { machine.cleanUp() }
        let result = await machine.run(arguments)
        #expect(result.exitCode == .failed)
        #expect(result.stdout.isEmpty)
        #expect(result.stderr == "belfry: There is no Belfry server on this Mac. `belfry \(arguments[0])` manages a server here; to reach other machines use `belfry hosts`, then `belfry list`, `belfry control <number>` or `belfry observe <number>`.\n")
        #expect(machine.connects.withLock { $0 }.isEmpty)
        #expect(machine.remote.calls.withLock { $0 }.isEmpty)
    }

    @Test(arguments: [["info", "t1"], ["create", "--", "ls"], ["output", "t1"], ["send", "t1", "hi"], ["wait", "t1", "--exit"],
                      ["status", "t1"], ["label", "t1", "a=b"], ["tag", "t1"], ["signal", "t1", "INT"], ["close", "t1"],
                      ["forget", "t1"], ["disconnect", "t1"]])
    func processVerbsSayThereIsNoServer(_ arguments: [String]) async {
        let machine = Machine()
        defer { machine.cleanUp() }
        let result = await machine.run(arguments)
        #expect(result.exitCode == .failed)
        #expect(result.stderr.hasPrefix("belfry: There is no Belfry server on this Mac. `belfry \(arguments[0])` works on the processes of a server here;"))
        #expect(machine.connects.withLock { $0 }.isEmpty)
    }

    @Test func withoutRemoteVerbsItSaysThisCLICantReachOtherMachines() async {
        let machine = Machine()
        defer { machine.cleanUp() }
        let result = await machine.run(["pair"], remote: false)
        #expect(result.stderr.contains("can't reach other machines (that needs macOS)"))
        let list = await machine.run(["list"], remote: false)
        #expect(list.exitCode == .failed)
        #expect(list.stderr.contains("`belfry list` works on the processes of a server here"))
    }

    @Test func aNamedServerIsStillAskedForEvenWithoutOneHere() async {
        let machine = Machine()
        defer { machine.cleanUp() }
        let elsewhere = machine.folder.appendingPathComponent("other/run/belfry.sock").path
        _ = await machine.run(["list", "--socket", elsewhere])
        _ = await machine.run(["diagnostics"], env: ["BELFRY_SOCKET": elsewhere])
        _ = await machine.run(["diagnostics", "--instance", "prod"])
        #expect(machine.connects.withLock { $0 }.count == 3)
        #expect(machine.remote.calls.withLock { $0 }.isEmpty)
    }

    @Test func listShowsTheDefaultHostsTerminals() async throws {
        let machine = Machine()
        defer { machine.cleanUp() }
        try machine.pair(["cameron", "yoyo"], defaultHost: "yoyo")
        let result = await machine.run(["list"])
        #expect(result.exitCode == .ok)
        #expect(result.stdout == "listed\n")
        let detached = await machine.run(["list", "--detached"])
        #expect(detached.exitCode == .ok)
        let named = await machine.run(["list", "--host", "cameron"])
        #expect(named.exitCode == .ok)
        #expect(machine.remote.calls.withLock { $0 } == ["list yoyo", "list yoyo detached", "list cameron"])
        #expect(machine.connects.withLock { $0 }.isEmpty)
    }

    @Test func listWithOnlyOneHostUsesIt() async throws {
        let machine = Machine()
        defer { machine.cleanUp() }
        try machine.pair(["yoyo"])
        #expect(await machine.run(["list"]).exitCode == .ok)
        #expect(machine.remote.calls.withLock { $0 } == ["list yoyo"])
    }

    @Test func listSaysHowToPickAHost() async throws {
        let machine = Machine()
        defer { machine.cleanUp() }
        let none = await machine.run(["list"])
        #expect(none.exitCode == .failed)
        #expect(none.stderr == "belfry: There is no Belfry server on this Mac and no paired host: run `belfry pair` on a host, then `belfry hosts pair <address>` here\n")

        try machine.pair(["cameron", "yoyo"])
        let two = await machine.run(["list"])
        #expect(two.exitCode == .usage)
        #expect(two.stderr == "belfry: There is no Belfry server on this Mac, so `belfry list` lists a paired host's terminals: pass --host <name>, or set one with `belfry hosts default <name>`\n")
        #expect(machine.remote.calls.withLock { $0 }.isEmpty)
    }

    @Test func helpLeadsWithTheClientVerbs() async {
        let machine = Machine()
        defer { machine.cleanUp() }
        for arguments in [[], ["--help"], ["capabilities"], ["help"]] {
            let result = await machine.run(arguments)
            #expect(result.exitCode == (arguments.isEmpty ? .usage : .ok))
            let lines = result.stdout.split(separator: "\n").map(String.init)
            #expect(lines[0].hasPrefix("belfry: there is no Belfry server on this Mac; reach your paired hosts' terminals."))
            #expect(lines[1].hasPrefix("paired hosts"))
            #expect(lines[2...6].map { String($0.prefix { $0 != " " }) } == ["hosts", "list", "attach", "control", "observe"])
            #expect(lines.contains { $0.hasPrefix("a Belfry server on this Mac (none here") })
            #expect(lines.contains { $0.hasPrefix("pair ") })
        }
    }

    @Test func helpOnAMachineWithAServerIsUnchanged() async throws {
        let machine = Machine()
        defer { machine.cleanUp() }
        try FileManager.default.createDirectory(at: machine.registry.builtInDataFolder(BelfryInstance.prod),
                                                withIntermediateDirectories: true)
        let result = await machine.run(["--help"])
        #expect(result.stdout == Verbs.capabilities(cli: "belfry", defaultSocket: machine.socket))
        #expect(result.stdout.hasPrefix("belfry: drive this Mac's Belfry processes."))
        let noVerb = await machine.run([])
        #expect(noVerb.exitCode == .usage)
        #expect(noVerb.stdout == result.stdout)
    }

    @Test func versionWorksAnywhere() async {
        let machine = Machine()
        defer { machine.cleanUp() }
        for flag in ["--version", "-v"] {
            let result = await machine.run([flag], remote: false)
            #expect(result.exitCode == .ok)
            #expect(result.stdout == "belfry \(BelfryVersion.string)\n")
        }
    }

    @Test func instancesAndURLsSayThereIsNoServer() async throws {
        let machine = Machine()
        defer { machine.cleanUp() }
        let expected = "no Belfry server on this Mac (no instances in \(machine.registry.root.path)); `belfry hosts` lists the paired hosts this one reaches\n"
        let instances = await machine.run(["instances"])
        #expect(instances.exitCode == .ok)
        #expect(instances.stdout == expected)
        let urls = await machine.run(["urls"])
        #expect(urls.exitCode == .ok)
        #expect(urls.stdout == expected)
        let json = await machine.run(["urls", "--json"])
        #expect((try JSONSerialization.jsonObject(with: json.stdoutData) as? [Any])?.isEmpty == true)
    }

    @Test func remoteVerbsStillGoToThePairedHosts() async {
        let machine = Machine()
        defer { machine.cleanUp() }
        #expect(await machine.run(["hosts"]).exitCode == .ok)
        #expect(await machine.run(["observe", "2", "--host", "yoyo"]).exitCode == .ok)
        #expect(machine.remote.calls.withLock { $0 } == ["hosts -", "observe yoyo"])
    }
}
