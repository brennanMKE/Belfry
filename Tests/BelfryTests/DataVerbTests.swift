// DataVerbTests.swift

@testable import BelfryCLIKit
import BelfryProtocol
import Foundation
import Synchronization
import Testing

/// Issue 0162: `belfry data`'s arguments and lines, without a server.
@Suite struct DataVerbTests {
    func request(_ arguments: [String]) throws -> DataVerbRequest {
        let parsed = try ArgumentParser.parse(arguments, flags: Verbs.named("data")!.flags + Verbs.globalFlags)
        return try DataVerbRequest(parsed, cli: "belfry")
    }

    func usage(_ arguments: [String]) -> String? {
        do {
            _ = try request(arguments)
            return nil
        } catch let error as UsageError {
            return error.message
        } catch {
            return "\(error)"
        }
    }

    @Test func aServiceDefaultsToVersion1AndItsTopic() throws {
        #expect(try request(["host"]).open == DataOpen(service: "host", version: 1, topic: "metrics"))
        #expect(try request(["processes"]).open == DataOpen(service: "processes", version: 1, topic: "list"))
        #expect(try request(["logs/1", "--params", #"{"query":{"macos":{"predicate":"process == \"sshd\""}}}"#]).open
                == DataOpen(service: "logs", version: 1, topic: "stream",
                            params: .object(["query": .object(["macos": .object(["predicate": .string("process == \"sshd\"")])])])))
        // A version this build doesn't know is passed through: the payload is written as sent.
        #expect(try request(["host/2", "metrics"]).open == DataOpen(service: "host", version: 2, topic: "metrics"))
        #expect(try request(["host"]).count == nil)
        #expect(try request(["host", "--once"]).count == 1)
        #expect(try request(["host", "--count", "3"]).count == 3)
    }

    @Test func flagsFillTheParams() throws {
        #expect(try request(["host", "--interval", "2"]).open.params == .object(["interval": .int(2)]))
        #expect(try request(["host", "--interval", "1.5"]).open.params == .object(["interval": .double(1.5)]))
        #expect(try request(["processes", "process", "--pid", "42", "--interval", "5"]).open.params
                == .object(["target": .object(["pid": .int(42)]), "interval": .int(5)]))
        #expect(try request(["processes", "process", "--name", "zsh"]).open.params == .object(["target": .object(["name": .string("zsh")])]))
        #expect(try request(["processes", "process", "--terminal", "t3"]).open.params
                == .object(["target": .object(["terminal": .object(["id": .string("t3")])])]))
        #expect(try request(["git", "--path", "~/src/app", "--params", #"{"touch":true}"#]).open
                == DataOpen(service: "git", version: 1, topic: "status", params: .object(["path": .string("~/src/app"), "touch": .bool(true)])))
    }

    @Test func terminalsStreamsTheList() throws {
        #expect(try request(["terminals", "--interval", "5"]).open
                == DataOpen(service: "terminals", version: 1, topic: "list", params: .object(["interval": .int(5)])))
    }

    @Test func badArgumentsAreUsageErrors() {
        #expect(usage([]) == "which service? host, volumes, prompts, processes, git, logs or terminals (`belfry help data`)")
        #expect(usage(["files"]) == "files/1 answers requests and sends no updates, so there is nothing to stream")
        #expect(usage(["weather"]) == "weather has no default topic; name one: `belfry data weather <topic>`")
        #expect(usage(["Host"]) == "not a service: Host")
        #expect(usage(["host/x"]) == "not a service: host/x (a name, or name/major such as host/1)")
        #expect(usage(["host", "metrics", "extra"]) == "unexpected extra")
        #expect(usage(["host", "--params", "[1]"]) == "--params needs a JSON object")
        #expect(usage(["host", "--interval", "0"]) == "--interval needs a positive number of seconds")
        #expect(usage(["processes", "process"]) == "processes process needs --pid, --name or --terminal")
        #expect(usage(["processes", "process", "--pid", "1", "--name", "x"]) == "give one of --pid, --name, --terminal")
        #expect(usage(["git"]) == "git status needs --path <folder>")
        #expect(usage(["host", "--once", "--count", "2"]) == "give --once or --count, not both")
        #expect(usage(["host", "--count", "0"]) == "--count needs a positive number")
    }

    @Test func aLineWrapsThePayloadAsSentWithSortedKeys() {
        let open = DataOpen(service: "host", version: 1, topic: "metrics")
        let line = DataLine.update(kind: "snapshot", open: open, host: "yoyo", epoch: "e1", seq: 7,
                                   json: Data(#"{"cpu":{"coreCount":2},"uptimeSeconds":5}"#.utf8))
        #expect(line == #"{"data":{"cpu":{"coreCount":2},"uptimeSeconds":5},"epoch":"e1","host":"yoyo","kind":"snapshot","seq":7,"service":"host","topic":"metrics","version":1}"# + "\n")
        // A payload spread over lines is put on one.
        let spread = DataLine.update(kind: "events", open: open, host: "yoyo", epoch: "e1", seq: 1,
                                     json: Data("{\n  \"dropped\" : 0,\n  \"records\" : []\n}".utf8))
        #expect(spread.hasPrefix(#"{"data":{"dropped":0,"records":[]},"epoch":"e1""#))
        #expect(spread.filter { $0 == "\n" }.count == 1)
        let ended = DataLine.ended(open: open, host: "yoyo", epoch: "e1", reason: "targetEnded", message: nil)
        #expect(ended == #"{"epoch":"e1","host":"yoyo","kind":"ended","reason":"targetEnded","service":"host","topic":"metrics","version":1}"# + "\n")
    }

    @Test func refusalsNameWhatTheServiceNeeds() throws {
        let processes = try request(["processes"])
        let denied = processes.refusal(DataError(code: .notPermitted, message: "this device may not use processes/1"), host: "yoyo",
                                       offered: ["host/1"], cli: "belfry")
        #expect(denied.code == .failed)
        #expect(denied.message == "yoyo refused processes/1 for this device (it needs controlOwn; change it on yoyo with `belfry devices permissions`)")
        let newer = try request(["host/3"]).refusal(DataError(code: .unsupportedVersion), host: "yoyo", offered: ["host/1", "host/2"],
                                                    cli: "belfry")
        #expect(newer.message == "yoyo doesn't serve host/3 to this device; it offers host/1, host/2")
        #expect(processes.refusal(DataError(code: .notFound), host: "yoyo", offered: [], cli: "belfry").code == .notFound)
    }

    @Test func theLocalServerNeedsItsAPIAndKey() throws {
        var report = StatusFixtures.report()
        #expect(throws: CLIFailure.self) { try LocalDataServer.from(report, cli: "belfry") }
        report.key = .init(pinPrefix: "ab", protection: "software", keyHash: String(repeating: "AB", count: 32))
        #expect(try LocalDataServer.from(report, cli: "belfry") == LocalDataServer(name: "mini", apiPort: 7622,
                                                                                   keyHash: String(repeating: "ab", count: 32)))
        report.ports.api = nil
        #expect(throws: CLIFailure.self) { try LocalDataServer.from(report, cli: "belfry") }
    }

    @Test func helpAndCapabilitiesListIt() async {
        let help = await BelfryCLI.run(["help", "data"], context: CLIContext(environment: [:]))
        #expect(help.exitCode == .ok)
        #expect(help.stdout.hasPrefix("usage: belfry data <service>[/<major>] [topic]"))
        #expect(help.stdout.contains("\"kind\": \"snapshot\"|\"events\""))
        let beta = await BelfryCLI.run(["help", "data"], context: CLIContext(environment: [:], variant: .beta))
        #expect(beta.stdout.contains("`belfry-beta hosts pair 127.0.0.1`"))
        let capabilities = await BelfryCLI.run(["capabilities"], context: CLIContext(environment: [:]))
        #expect(capabilities.stdout.contains("data          stream a data service"))
    }

    @Test func withoutTheRemoteClientItSaysItNeedsMacOS() async {
        let result = await BelfryCLI.run(["data", "host"], context: CLIContext(environment: [:]))
        #expect(result.exitCode == .failed)
        #expect(result.stderr.hasPrefix("belfry: `belfry data` needs macOS"))
    }
}

#if canImport(BelfryRemoteCLI)
import BelfryHost
import BelfryIdentity
import BelfryRemoteCLI
@testable import BelfryServer

/// `belfry data` end to end: the CLI's own key and paired hosts, a real server over pinned
/// mutual TLS, scripted readers and a clock moved by hand.
@Suite(.timeLimit(.minutes(1))) struct DataVerbEndToEndTests {
    /// A client store with a software key, and what the CLI wrote, line by line.
    final class Client: Sendable {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("belfry-data-\(UUID().uuidString)")
        let identity: DeviceIdentity
        let lines: AsyncStream<String>
        private let continuation: AsyncStream<String>.Continuation

        init() throws {
            do {
                identity = try BelfryClientStore(folder: folder).identity(name: "Mac", protection: .software)
            } catch {
                try? FileManager.default.removeItem(at: folder)
                throw error
            }
            (lines, continuation) = AsyncStream<String>.makeStream()
        }

        func pair(_ name: String, _ server: LoopbackServer) throws {
            try BelfryClientStore(folder: folder).updateHosts {
                $0.upsert(PairedHost(name: name, url: server.url, keyHash: server.serverIdentity.pin.hex, pairedAt: Date()))
            }
        }

        func context(connect: (@Sendable (String, String) -> any LocalTierClient)? = nil, hasLocalServer: Bool = false,
                     socket: String = "/nonexistent/belfry.sock") -> CLIContext {
            let continuation = continuation
            return CLIContext(environment: ["BELFRY_CLIENT_HOME": folder.path], defaultSocket: socket,
                              connect: connect ?? { path, client in UnixSocketLocalTierClient(socketPath: path, client: client) },
                              write: { continuation.yield($0) }, localHostName: { "Mac" }, remote: RemoteRunner(),
                              hasLocalServer: { hasLocalServer })
        }

        func run(_ arguments: [String], _ context: CLIContext? = nil) async -> CLIOutput {
            let result = await BelfryCLI.run(arguments, context: context ?? self.context())
            return result
        }

        func finish() {
            continuation.finish()
            try? FileManager.default.removeItem(at: folder)
        }

        /// Everything written so far, after the run has returned.
        func written() async -> [String] {
            continuation.finish()
            var all: [String] = []
            for await line in lines { all.append(line) }
            return all
        }
    }

    let clock = ManualDataClock()
    let hostReader = FakeHostReader([
        FakeHostReader.reading([(100, 0, 100, 0), (100, 0, 100, 0)]),
        FakeHostReader.reading([(150, 0, 150, 0), (110, 0, 190, 0)]),
        FakeHostReader.reading([(250, 0, 150, 0), (110, 0, 290, 0)]),
    ])
    let processReader = FakeProcessReader([FakeProcessReader.table(at: 1, [(30, 1), (10, 1), (20, 2)])])

    func makeHub() -> DataHub {
        DataHub(services: [HostDataService(reader: hostReader, now: { HostServiceTests.now }),
                           ProcessesDataService(reader: processReader)],
                clock: clock, epoch: "epoch-1")
    }

    func object(_ line: String) throws -> [String: JSONValue] {
        guard case .object(let object) = try BelfryJSON.decoder().decode(JSONValue.self, from: Data(line.utf8)) else {
            throw LoopbackError.streamEnded
        }
        return object
    }

    @Test func oncePrintsTheFirstSnapshotFromAPairedHost() async throws {
        let client = try Client()
        defer { client.finish() }
        try await LoopbackServer.with(pairedClients: [client.identity], dataHub: makeHub()) { server in
            try client.pair("loop", server)
            let result = await client.run(["data", "host", "--host", "loop", "--once"])
            #expect(result.exitCode == .ok)
            #expect(result.stderr.isEmpty)
            #expect(result.stdout.isEmpty)
            let lines = await client.written()
            #expect(lines.count == 1)
            let line = try object(try #require(lines.first))
            #expect(line["kind"] == .string("snapshot"))
            #expect(line["service"] == .string("host"))
            #expect(line["version"] == .int(1))
            #expect(line["topic"] == .string("metrics"))
            #expect(line["host"] == .string("loop"))
            #expect(line["epoch"] == .string("epoch-1"))
            #expect(line["seq"] == .int(1))
            let snapshot = try #require(line["data"]).decode(HostSnapshot.self)
            #expect(snapshot.cpu.coreCount == 2)
            #expect(snapshot.load == .init(one: 1.5, five: 1.25, fifteen: 1))
        }
    }

    @Test func itStreamsALineForEachSnapshotUntilTheCount() async throws {
        let client = try Client()
        defer { client.finish() }
        try await LoopbackServer.with(pairedClients: [client.identity], dataHub: makeHub()) { server in
            try client.pair("loop", server)
            let context = client.context()
            let run = Task { await BelfryCLI.run(["data", "host", "--count", "3"], context: context) }
            var lines = client.lines.makeAsyncIterator()
            var seqs: [JSONValue?] = []
            do {
                for round in 1...3 {
                    let line = try object(try #require(await lines.next()))
                    seqs.append(line["seq"])
                    if round < 3 {
                        // The producer sleeps until its next round, `round` seconds from the start.
                        _ = await clock.sleepers(where: { $0 == [.seconds(Int64(round))] })
                        clock.advance(by: .seconds(1))
                    }
                    if seqs.count == 2 {
                        let snapshot = try #require(line["data"]).decode(HostSnapshot.self)
                        #expect(snapshot.cpu.aggregatePercent == 30)
                    }
                }
            } catch {
                // The run uses the client's folder; end it before `finish` removes the folder (issue 0224).
                run.cancel()
                _ = await run.value
                throw error
            }
            #expect(seqs == [.int(1), .int(2), .int(3)])
            let result = await run.value
            #expect(result.exitCode == .ok)
        }
    }

    @Test func theProcessListArrivesAsSent() async throws {
        let client = try Client()
        defer { client.finish() }
        try await LoopbackServer.with(pairedClients: [client.identity], dataHub: makeHub()) { server in
            try client.pair("loop", server)
            let result = await client.run(["data", "processes", "--once"])
            #expect(result.exitCode == .ok)
            let line = try object(try #require(await client.written().first))
            #expect(line["service"] == .string("processes"))
            #expect(line["topic"] == .string("list"))
            let snapshot = try #require(line["data"]).decode(ProcessListSnapshot.self)
            #expect(snapshot.processes.map(\.pid) == [10, 20, 30])
        }
    }

    @Test func aRefusedOpenExits1NamingThePermission() async throws {
        let client = try Client()
        defer { client.finish() }
        try await LoopbackServer.with(pairedClients: [client.identity], permissions: [.observeOthers], dataHub: makeHub()) { server in
            try client.pair("loop", server)
            let result = await client.run(["data", "processes", "--host", "loop", "--once"])
            #expect(result.exitCode == .failed)
            #expect(result.stderr == "belfry: loop refused processes/1 for this device (it needs controlOwn; change it on loop with `belfry devices permissions`)\n")
            #expect(await client.written().isEmpty)

            let newer = await client.run(["data", "host/2", "metrics", "--host", "loop", "--once"])
            #expect(newer.exitCode == .failed)
            #expect(newer.stderr == "belfry: loop doesn't serve host/2 to this device; it offers host/1\n")
        }
    }

    @Test func anUnpairedDeviceIsToldHowToPair() async throws {
        let client = try Client()
        defer { client.finish() }
        let other = try DeviceIdentity.ephemeral(name: "other")
        try await LoopbackServer.with(pairedClients: [other], dataHub: makeHub()) { server in
            try client.pair("loop", server)
            let result = await client.run(["data", "host", "--once"])
            #expect(result.exitCode == .failed)
            // The server turns an unpaired key away in the TLS handshake: `BelfryDeviceRefused` (0225).
            #expect(result.stderr == "belfry: loop at \(server.url.absoluteString) refused this device in the TLS handshake, "
                + "most likely because it doesn't know it; pair this device with it again (`belfry hosts pair`)\n")
        }
    }

    @Test func listingOnAHostThatForgotThisDeviceSaysToPairAgain() async throws {
        let client = try Client()
        defer { client.finish() }
        let other = try DeviceIdentity.ephemeral(name: "other")
        try await LoopbackServer.with(pairedClients: [other]) { server in
            try client.pair("loop", server)
            let result = await client.run(["list", "--host", "loop"])
            #expect(result.exitCode == .failed)
            #expect(result.stderr == "belfry: loop at \(server.url.absoluteString) refused this device in the TLS handshake, "
                + "most likely because it doesn't know it; pair this device with it again (`belfry hosts pair`)\n")
        }
    }

    @Test func aHostWithTheWrongKeyIsNeverRead() async throws {
        let client = try Client()
        defer { client.finish() }
        try await LoopbackServer.with(pairedClients: [client.identity], dataHub: makeHub()) { server in
            try BelfryClientStore(folder: client.folder).updateHosts {
                $0.upsert(PairedHost(name: "loop", url: server.url, keyHash: String(repeating: "0", count: 64), pairedAt: Date()))
            }
            let result = await client.run(["data", "host", "--once"])
            #expect(result.exitCode == .failed)
            #expect(result.stderr.hasPrefix("belfry: can't reach loop at https://127.0.0.1:"))
            #expect(await client.written().isEmpty)
        }
    }

    /// With a server here, `data` asks its socket for the API port and key, then reads it as this
    /// machine's device; a server that doesn't know the key says how to pair.
    @Test func theLocalServerIsReadThroughItsAPIWithTheKeyFromItsSocket() async throws {
        let client = try Client()
        defer { client.finish() }
        let stranger = try Client()
        defer { stranger.finish() }
        try await LoopbackServer.with(pairedClients: [client.identity], dataHub: makeHub()) { server in
            var report = StatusFixtures.report(api: server.port)
            report.key = .init(pinPrefix: "x", protection: "software", keyHash: server.serverIdentity.pin.hex)
            let socket = InstanceSocket(report: report)
            let connects = Connections()
            let connect: @Sendable (String, String) -> any LocalTierClient = { path, _ in
                connects.paths.withLock { $0.append(path) }
                return socket
            }
            let result = await client.run(["data", "host", "--once"], client.context(connect: connect, hasLocalServer: true))
            #expect(result.exitCode == .ok)
            #expect(connects.paths.withLock { $0 } == ["/nonexistent/belfry.sock"])
            let line = try object(try #require(await client.written().first))
            #expect(line["host"] == .string("mini"))
            #expect(line["kind"] == .string("snapshot"))

            let refused = await stranger.run(["data", "host", "--once"], stranger.context(connect: connect, hasLocalServer: true))
            #expect(refused.exitCode == .failed)
            #expect(refused.stderr == "belfry: the server here at https://127.0.0.1:\(server.port) refused this device in the TLS handshake, "
                + "most likely because it doesn't know it; pair this machine's client key with it once (`belfry pair`, then `belfry hosts pair 127.0.0.1`, in a terminal), or pass --host <name>\n")

            let down = await client.run(["data", "host"], client.context(connect: { _, _ in InstanceSocket() }, hasLocalServer: true))
            #expect(down.exitCode == .failed)
            #expect(down.stderr == "belfry: can't reach the server here: no socket; start it, or pass --host <name>\n")
        }
    }

    /// belfry-host in-process with its real data services: the CLI finds its API port and key on
    /// the Unix socket and reads this Mac's host and process table as a paired device.
    @Test func aRealHostServesTheLocalCLIThroughItsSocketAndAPI() async throws {
        let client = try Client()
        defer { client.finish() }
        try await RunningHost.with { running in
            try #require(running.host.devices).save(PairedDevice(pin: client.identity.pin, name: "Mac", pairedAt: Date(),
                                                                 permissions: .standard))
            let context = client.context(hasLocalServer: true, socket: running.ready.socketPath)
            let host = await client.run(["data", "host", "--once"], context)
            #expect(host.exitCode == .ok, "\(host.stderr)")
            let processes = await client.run(["data", "processes", "--once"], context)
            #expect(processes.exitCode == .ok, "\(processes.stderr)")
            let lines = try await client.written().map(object)
            #expect(lines.count == 2)
            let snapshot = try #require(lines.first?["data"]).decode(HostSnapshot.self)
            #expect(snapshot.cpu.coreCount > 0)
            #expect(snapshot.memory.totalBytes > 0)
            #expect(lines.first?["host"] == .string("mini"))
            let list = try #require(lines.last?["data"]).decode(ProcessListSnapshot.self)
            #expect(list.processes.contains { $0.pid == getpid() })
        }
    }

    /// No server here: the default paired host, as `list` does (issue 0157).
    @Test func withoutALocalServerItReadsTheDefaultHost() async throws {
        let client = try Client()
        defer { client.finish() }
        try await LoopbackServer.with(pairedClients: [client.identity], dataHub: makeHub()) { server in
            try client.pair("loop", server)
            let context = client.context(connect: { _, _ in
                Issue.record("no socket should be asked")
                return InstanceSocket()
            })
            let result = await client.run(["data", "host", "--once"], context)
            #expect(result.exitCode == .ok)
            #expect(try object(try #require(await client.written().first))["host"] == .string("loop"))
        }
        let none = try Client()
        defer { none.finish() }
        let result = await none.run(["data", "host"])
        #expect(result.stderr == "belfry: no paired hosts; pair one with `belfry hosts pair <address>`\n")
    }
}
#endif
