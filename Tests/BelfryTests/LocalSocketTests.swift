// LocalSocketTests.swift

@testable import BelfryCLIKit
import BelfryProtocol
@testable import BelfryServer
@testable import BelfryShell
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation
import HTTPClient
import HTTPCore
import Testing

/// A `BelfryLocalServer` on a Unix socket in a fresh 0700 folder, for one test. Stopped by
/// `stop()` or when released; the folder is removed once the server has stopped.
final class LocalSocketServer: Sendable {
    let folder: String
    let path: String
    private let stopSink: AsyncStream<Void>.Continuation
    private let task: Task<Void, any Error>

    private init(folder: String, path: String, stopSink: AsyncStream<Void>.Continuation, task: Task<Void, any Error>) {
        self.folder = folder
        self.path = path
        self.stopSink = stopSink
        self.task = task
    }

    deinit { stopSink.yield() }

    /// A new 0700 folder with a short path (a socket path must fit in 104 bytes).
    static func makeFolder() throws -> String {
        let folder = NSTemporaryDirectory() + "bl-" + UUID().uuidString.prefix(8)
        guard mkdir(folder, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return folder
    }

    /// Starts a server and returns once it listens; throws what `run` throws before that.
    static func start(provider: any PTYProvider, allowedUID: uid_t = getuid(), folder: String? = nil,
                      ownsFolder: Bool = true, limits: TerminalLimits = TerminalLimits(),
                      status: (@Sendable () async -> BelfryStatusReport)? = nil,
                      api: BelfryServer? = nil,
                      webSetupCode: (@Sendable (Bool) async -> LocalWebSetupCode)? = nil,
                      clientRequests: ClientRequests? = nil,
                      saveLimits: (@Sendable (TerminalLimits) throws -> Void)? = nil,
                      documents: DocumentStore? = nil, runs: RunStore? = nil) async throws -> LocalSocketServer {
        let folder = try folder ?? makeFolder()
        let path = folder + "/b.sock"
        let server = BelfryLocalServer(configuration: .init(socketPath: path, info: ServerInfo(name: "test", serverVersion: "0", keyHash: ""),
                                                            limits: limits, status: status, webSetupCode: webSetupCode,
                                                            saveLimits: saveLimits),
                                       provider: provider, allowedUID: allowedUID, api: api, clientRequests: clientRequests,
                                       documents: documents, runs: runs)
        let (listening, ready) = AsyncStream<Void>.makeStream()
        let (stopped, stopSink) = AsyncStream<Void>.makeStream()
        let task = Task {
            defer {
                ready.finish()
                if ownsFolder { try? FileManager.default.removeItem(atPath: folder) }
            }
            try await server.run(onListening: { _ in ready.yield() }, until: {
                for await _ in stopped { return }
            })
        }
        var iterator = listening.makeAsyncIterator()
        guard await iterator.next() != nil else {
            try await task.value
            throw LoopbackError.notListening
        }
        return LocalSocketServer(folder: folder, path: path, stopSink: stopSink, task: task)
    }

    func stop() async throws {
        stopSink.yield()
        try await task.value
    }
}

/// The real socket client, announcing each completed attach so a test can act once a waiter
/// is listening.
struct AnnouncingLocalTierClient: LocalTierClient {
    let base: UnixSocketLocalTierClient
    let attached: AsyncStream<String>.Continuation

    func terminals(labels: [String: String]) async throws -> [TerminalInfo] { try await base.terminals(labels: labels) }
    func terminals(_ filter: TerminalFilter) async throws -> [TerminalInfo] { try await base.terminals(filter) }
    func updateTags(_ id: String, _ request: TerminalTagsRequest, secret: String?) async throws -> [String] {
        try await base.updateTags(id, request, secret: secret)
    }
    func updateDescription(_ id: String, to description: String?, secret: String?) async throws -> String? {
        try await base.updateDescription(id, to: description, secret: secret)
    }
    func create(_ request: LocalCreateRequest) async throws -> CreatedTerminal { try await base.create(request) }
    func createAsParent(_ request: LocalCreateRequest, secret: String) async throws -> CreatedTerminal {
        try await base.createAsParent(request, secret: secret)
    }
    func serverInfo() async throws -> ServerInfo { try await base.serverInfo() }
    func terminate(_ id: String) async throws { try await base.terminate(id) }
    func forget(_ id: String) async throws { try await base.forget(id) }
    func serverStatus() async throws -> BelfryStatusReport { try await base.serverStatus() }
    func signal(_ id: String, _ signal: Int32, secret: String?) async throws { try await base.signal(id, signal, secret: secret) }
    func setAttention(_ id: String, _ attention: TerminalAttention, secret: String?) async throws {
        try await base.setAttention(id, attention, secret: secret)
    }
    func setStatus(_ id: String, _ status: TerminalStatus?, secret: String?) async throws {
        try await base.setStatus(id, status, secret: secret)
    }
    func openLink(_ id: String, url: String, secret: String?) async throws -> OpenLinkResponse {
        try await base.openLink(id, url: url, secret: secret)
    }
    func clientRequest(_ id: String, _ request: ClientKindRequest, secret: String?) async throws -> ClientKindResponse {
        try await base.clientRequest(id, request, secret: secret)
    }
    func clientRequestState(_ id: String) async throws -> ClientRequestState { try await base.clientRequestState(id) }
    func controller(_ id: String, secret: String?) async throws -> ClientControllerInfo {
        try await base.controller(id, secret: secret)
    }
    func updateLabels(_ id: String, _ request: LocalLabelsRequest, secret: String?) async throws -> [String: String] {
        try await base.updateLabels(id, request, secret: secret)
    }
    func output(_ id: String, _ request: TerminalOutputRequest) async throws -> TerminalOutputResult {
        try await base.output(id, request)
    }
    func documents(_ collection: String) async throws -> DocumentList { try await base.documents(collection) }
    func document(_ collection: String, _ id: String) async throws -> Document { try await base.document(collection, id) }
    func putDocument(_ collection: String, _ id: String, _ put: LocalDocumentPut) async throws -> DocumentWriteResult {
        try await base.putDocument(collection, id, put)
    }
    func runs() async throws -> RunList { try await base.runs() }
    func run(_ projectId: String) async throws -> RunStatus { try await base.run(projectId) }
    func startRun(_ projectId: String, _ request: RunStartRequest) async throws -> RunStartResponse {
        try await base.startRun(projectId, request)
    }
    func endRun(_ projectId: String, membersRevision: UInt64, run: String?) async throws -> RunEndResponse {
        try await base.endRun(projectId, membersRevision: membersRevision, run: run)
    }
    func deleteDocument(_ collection: String, _ id: String, ifRevision: UInt64, writeId: String) async throws -> DocumentWriteResult {
        try await base.deleteDocument(collection, id, ifRevision: ifRevision, writeId: writeId)
    }
    func attach(_ id: String, role: TerminalRole, secret: String?) async throws -> any LocalTierStream {
        let stream = try await base.attach(id, role: role, secret: secret)
        attached.yield(id)
        return stream
    }
    func attachIfUncontrolled(_ id: String, secret: String?) async throws -> any LocalTierStream {
        try await base.attachIfUncontrolled(id, secret: secret)
    }
}

/// One raw HTTP/1.1 exchange on the socket, for what the CLI doesn't send.
func rawRequest(_ path: String, _ method: HTTPMethod, _ target: String, client: String? = "batty", body: Data? = nil)
    async throws -> (code: Int, body: Data) {
    var headers = HTTPFields()
    if let client { headers.append(name: BelfryHeaders.client, value: client) }
    if body != nil { headers.append(.contentType, "application/json") }
    let http = HTTPClient(endpoint: .unix(path: path))
    let response = try await http.send(HTTPClientRequest(method: method, path: target, headers: headers,
                                                         body: body.map { .bytes(ByteBuffer(bytes: $0)) } ?? .empty))
    await http.close()
    return (response.status.code, response.body.withUnsafeReadableBytes { Data($0) })
}

@Suite(.timeLimit(.minutes(1))) struct LocalSocketTests {
    @Test func listNeverShowsSecretsAndCreateIsVerbatim() async throws {
        let fixture = try await CLIFixture.make(.socket)
        let created = await fixture.run(["create", "--display", "claude", "--env", "FOO=a b", "--export-secret", "control",
                                         "--secrets-file", "/s/t.json", "--json", "--", "/bin/sh", "-c", "echo \"$FOO\""],
                                        env: ["BELFRY_CLIENT": "kolo"])
        #expect(created.exitCode == .ok, "\(created.stderr)")
        let info = try BelfryJSON.decoder().decode(TerminalInfo.self, from: Data(created.stdout.utf8))
        let secrets = try #require(await fixture.provider.secrets(for: info.id))
        let request = try #require(await fixture.provider.localRequests.last)
        #expect(request.arguments == ["/bin/sh", "-c", "echo \"$FOO\""])
        #expect(request.environment == ["FOO": "a b"])
        #expect(info.creator == .local(client: "kolo"))

        for output in [created.stdout, await fixture.run(["list", "--json"]).stdout, await fixture.run(["list"]).stdout,
                       await fixture.run(["info", info.id, "--json"]).stdout] {
            #expect(output.contains(info.id))
            #expect(!output.contains(secrets.status.value))
            #expect(!output.contains(secrets.control.value))
        }
        let (code, body) = try await rawRequest(fixture.server!.path, .get, BelfryPaths.terminals)
        #expect(code == 200)
        #expect(!String(decoding: body, as: UTF8.self).contains(secrets.control.value))
    }

    @Test func localCreateBodyIsLimitedToOneMebibyte() async throws {
        let provider = EchoProvider()
        let server = try await LocalSocketServer.start(provider: provider)
        let client = UnixSocketLocalTierClient(socketPath: server.path, client: "kolo")
        let long = String(repeating: "x", count: 900 * 1024)
        let created = try await client.create(LocalCreateRequest(arguments: ["sandbox-exec", "-p", long]))
        #expect(await provider.localRequests.last?.arguments[2].count == long.count)

        let tooLong = String(repeating: "x", count: LocalCreateRequest.maxBodyBytes)
        let refused = await #expect(throws: LocalTierError.self) {
            _ = try await client.create(LocalCreateRequest(arguments: ["sh", tooLong]))
        }
        #expect(refused == .invalid("HTTP 413"))
        #expect(await provider.localRequests.count == 1)
        // Other bodies stay at 64 KiB.
        let labels = try BelfryJSON.encoder().encode(LocalLabelsRequest(set: ["a": String(repeating: "y", count: 70 * 1024)]))
        let (code, _) = try await rawRequest(server.path, .patch, BelfryLocalPaths.labels(created.id), body: labels)
        #expect(code == 413)
        try await server.stop()
    }

    @Test func requestsNeedAClientName() async throws {
        let server = try await LocalSocketServer.start(provider: EchoProvider())
        let body = try BelfryJSON.encoder().encode(LocalCreateRequest(arguments: ["sh"]))
        let (missing, error) = try await rawRequest(server.path, .post, BelfryLocalPaths.terminals, client: nil, body: body)
        #expect(missing == 400)
        #expect(String(decoding: error, as: UTF8.self).contains("Belfry-Client"))
        #expect(try await rawRequest(server.path, .post, BelfryLocalPaths.terminals, client: "not valid", body: body).code == 400)
        #expect(try await rawRequest(server.path, .post, BelfryLocalPaths.terminals, client: "kolo", body: Data("{".utf8)).code == 400)
        #expect(try await rawRequest(server.path, .get, BelfryPaths.info).code == 200)
        try await server.stop()
    }

    @Test func refusesAPeerOfAnotherUser() async throws {
        let provider = EchoProvider()
        let created = try await provider.createLocal(LocalCreateRequest(arguments: ["sh"]), for: .local("kolo"))
        // The kernel reports our own uid, so a server that admits only another uid stands in for
        // a peer of another user.
        let server = try await LocalSocketServer.start(provider: provider, allowedUID: getuid() + 1)
        let client = UnixSocketLocalTierClient(socketPath: server.path, client: "kolo")
        await #expect(throws: LocalTierError.refused("not permitted: only this Mac's user may use the local tier")) {
            _ = try await client.terminals(labels: [:])
        }
        await #expect(throws: LocalTierError.refused("not permitted")) {
            _ = try await client.attach(created.id, role: .observer, secret: nil)
        }
        #expect(try await rawRequest(server.path, .get, BelfryPaths.info).code == 409)
        try await server.stop()

        #expect(BelfryLocalServer.admits(PeerCredentials(uid: getuid(), gid: getgid()), allowedUID: getuid()))
        #expect(!BelfryLocalServer.admits(PeerCredentials(uid: 0, gid: 0), allowedUID: getuid()))
        #expect(!BelfryLocalServer.admits(nil, allowedUID: getuid()))
    }

    @Test func clientRefusesAServerOfAnotherUser() async throws {
        let provider = EchoProvider()
        let created = try await provider.createLocal(LocalCreateRequest(arguments: ["sh"]), for: .local("kolo"))
        let server = try await LocalSocketServer.start(provider: provider)
        let impostor = UnixSocketLocalTierClient(socketPath: server.path, client: "kolo", serverUID: getuid() + 1)
        await #expect(throws: LocalTierError.unavailable("\(server.path) is not served by this user")) {
            try await impostor.setAttention(created.id, TerminalAttention(level: .question), secret: created.secrets.status.value)
        }
        await #expect(throws: LocalTierError.unavailable("\(server.path) is not served by this user")) {
            _ = try await impostor.attach(created.id, role: .observer, secret: nil)
        }
        #expect(await provider.info(created.id)?.attention.level == AttentionLevel.none)

        chmod(server.folder, 0o777)
        let open = UnixSocketLocalTierClient(socketPath: server.path, client: "kolo")
        await #expect(throws: LocalTierError.unavailable("refusing \(server.path): its folder must be yours and writable only by you")) {
            _ = try await open.terminals(labels: [:])
        }
        chmod(server.folder, 0o700)
        #expect(try await open.terminals(labels: [:]).map(\.id) == [created.id])
        try await server.stop()
    }

    @Test func replacesAStaleSocketButNothingElse() async throws {
        let folder = try LocalSocketServer.makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let path = folder + "/b.sock"

        // A socket file nobody accepts on, as a crashed server leaves behind.
        let fd = socket(AF_UNIX, streamSocketType, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: Array(path.utf8) + [0])
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        #expect(bound == 0)
        close(fd)
        #expect(FileManager.default.fileExists(atPath: path))

        let server = try await LocalSocketServer.start(provider: EchoProvider(), folder: folder, ownsFolder: false)
        #expect(try await UnixSocketLocalTierClient(socketPath: path, client: "kolo").terminals(labels: [:]).isEmpty)

        // A live socket is someone else's server.
        await #expect(throws: BelfryLocalServerError.socketInUse(path)) {
            _ = try await LocalSocketServer.start(provider: EchoProvider(), folder: folder, ownsFolder: false)
        }
        try await server.stop()
        #expect(!FileManager.default.fileExists(atPath: path))

        // A regular file, or a link, is never replaced.
        _ = FileManager.default.createFile(atPath: path, contents: Data("keep".utf8))
        await #expect(throws: BelfryLocalServerError.socketInUse(path)) {
            _ = try await LocalSocketServer.start(provider: EchoProvider(), folder: folder, ownsFolder: false)
        }
        #expect(FileManager.default.contents(atPath: path) == Data("keep".utf8))
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: folder + "/target")
        await #expect(throws: BelfryLocalServerError.socketInUse(path)) {
            _ = try await LocalSocketServer.start(provider: EchoProvider(), folder: folder, ownsFolder: false)
        }
    }

    @Test func refusesAFolderOthersCanReach() async throws {
        let folder = try LocalSocketServer.makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        chmod(folder, 0o755)
        await #expect(throws: BelfryLocalServerError.unsafeFolder(folder, "mode is 755, not 700")) {
            _ = try await LocalSocketServer.start(provider: EchoProvider(), folder: folder, ownsFolder: false)
        }
        #if os(macOS)
        // /tmp is a link to /private/tmp, which root owns.
        #expect(throws: BelfryLocalServerError.unsafeFolder("/tmp", "not a folder")) {
            try BelfryLocalServer.prepareFolder("/tmp")
        }
        #expect(throws: BelfryLocalServerError.unsafeFolder("/private/tmp", "owned by another user")) {
            try BelfryLocalServer.prepareFolder("/private/tmp")
        }
        #else
        #expect(throws: BelfryLocalServerError.unsafeFolder("/tmp", "owned by another user")) {
            try BelfryLocalServer.prepareFolder("/tmp")
        }
        #endif
        let fresh = folder + "/run"
        chmod(folder, 0o700)
        try BelfryLocalServer.prepareFolder(fresh)
        var info = stat()
        #expect(stat(fresh, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o700)
    }

    @Test func restoreCompleteReapsOnlyTheCallersUnclaimedProcesses() async throws {
        let provider = EchoProvider()
        let server = try await LocalSocketServer.start(provider: provider)
        let claimed = try await provider.createLocal(LocalCreateRequest(arguments: ["sh"]), for: .local("batty"))
        let lost = try await provider.createLocal(LocalCreateRequest(arguments: ["sh"]), for: .local("batty"))
        let kolos = try await provider.createLocal(LocalCreateRequest(arguments: ["sh"]), for: .local("kolo"))
        let body = try BelfryJSON.encoder().encode(LocalRestoreCompleteRequest(claimed: [claimed.id]))
        let (code, data) = try await rawRequest(server.path, .post, BelfryLocalPaths.restoreComplete, client: "batty", body: body)
        #expect(code == 200)
        #expect(try BelfryJSON.decoder().decode(LocalRestoreCompleteResponse.self, from: data).reaped == [lost.id])
        #expect(await provider.info(claimed.id)?.state == .running)
        #expect(await provider.info(lost.id)?.state != .running)
        #expect(await provider.info(kolos.id)?.state == .running)
        try await server.stop()
    }

    @Test func metadataBelongsToTheCreator() async throws {
        let provider = EchoProvider()
        let server = try await LocalSocketServer.start(provider: provider)
        let created = try await provider.createLocal(LocalCreateRequest(arguments: ["sh"], clientMetadata: "v1"), for: .local("batty"))
        let path = BelfryLocalPaths.metadata(created.id)
        let read = try await rawRequest(server.path, .get, path, client: "batty")
        #expect(try BelfryJSON.decoder().decode(LocalMetadataRequest.self, from: read.body).metadata == "v1")
        let update = try BelfryJSON.encoder().encode(LocalMetadataRequest(metadata: "v2"))
        #expect(try await rawRequest(server.path, .put, path, client: "batty", body: update).code == 204)
        #expect(try await provider.clientMetadata(for: created.id) == "v2")
        #expect(try await rawRequest(server.path, .put, path, client: "kolo", body: update).code == 409)
        #expect(try await rawRequest(server.path, .get, path, client: "kolo").code == 409)
        #expect(try await rawRequest(server.path, .get, BelfryLocalPaths.metadata("nope"), client: "batty").code == 404)
        try await server.stop()
    }
}

@Suite(.timeLimit(.minutes(1))) struct ShellProviderLocalTests {
    let client = ClientIdentity.local("kolo")

    func makeProvider() -> ShellProvider {
        ShellProvider(configuration: .init(shell: "/bin/sh", loginShell: false,
                                           environment: ["PATH": "/usr/bin:/bin", "HOME": "/nowhere", "SECRET_HOST_VAR": "x"],
                                           homeDirectory: NSTemporaryDirectory(), terminateGrace: .milliseconds(200)))
    }

    func read(_ attachment: any TerminalAttachment, until done: (StreamFrame, String) -> Bool) async throws -> String {
        var text = ""
        for await frame in attachment.frames {
            if case .output(let bytes) = frame { text += String(decoding: bytes, as: UTF8.self) }
            if done(frame, text) { return text }
        }
        throw LoopbackError.streamEnded
    }

    @Test func runsArgvWithTheGivenEnvironmentOverTheBase() async throws {
        let provider = makeProvider()
        let request = LocalCreateRequest(
            arguments: ["sh", "-c", #"read line; echo "[$FOO|${HOME-unset}|${SECRET_HOST_VAR-unset}|$BELFRY_TERMINAL_ID|$PWD]""#],
            environment: ["PATH": "/usr/bin:/bin", "FOO": "a b", "HOME": "/elsewhere"], workingDirectory: "/usr",
            displayName: "agent", id: "agent-1", clientMetadata: "m")
        let created = try await provider.createLocal(request, for: client)
        #expect(created.id == "agent-1")
        #expect(created.terminal.command == "agent")
        #expect(created.terminal.creator == .local(client: "kolo"))
        #expect(try await provider.clientMetadata(for: "agent-1") == "m")
        let attachment = try await provider.attach(created.id, role: .controller, for: client)
        await attachment.receive(.input(Data("\n".utf8)))
        let text = try await read(attachment) { _, text in text.contains("]") }
        #expect(text.contains("[a b|/elsewhere|x|agent-1|/usr]"))

        await #expect(throws: PTYProviderError.conflict("terminal agent-1 exists")) {
            _ = try await provider.createLocal(request, for: client)
        }
        await #expect(throws: PTYProviderError.invalidRequest("program not found")) {
            _ = try await provider.createLocal(LocalCreateRequest(arguments: ["no-such-program-belfry"], environment: ["PATH": "/usr/bin"]),
                                               for: client)
        }
        await #expect(throws: PTYProviderError.invalidRequest("an id is 1-64 letters, digits, - or _")) {
            _ = try await provider.createLocal(LocalCreateRequest(arguments: ["sh"], id: "../x"), for: client)
        }
    }

    func makeBaseProvider(path: String = "/usr/bin:/bin") -> ShellProvider {
        ShellProvider(configuration: .init(shell: "/bin/sh", loginShell: false,
                                           environment: ["PATH": path, "HOME": "/base-home", "TERM": "xterm-256color",
                                                         "LANG": "en_US.UTF-8",
                                                         "BROWSER": "/base/belfry",
                                                         BelfryEnvironment.statusSecret: "base-status",
                                                         BelfryEnvironment.controlSecret: "base-control",
                                                         BelfryEnvironment.terminalID: "base-id"],
                                           homeDirectory: NSTemporaryDirectory(), terminateGrace: .milliseconds(200)))
    }

    func echo(_ provider: ShellProvider, _ script: String, environment: [String: String] = [:],
              exports: [SecretScope] = [.status]) async throws -> (CreatedTerminal, String) {
        let created = try await provider.createLocal(
            LocalCreateRequest(arguments: ["sh", "-c", "read line; echo \"[\(script)]\""], environment: environment,
                               exportSecrets: exports),
            for: client)
        let attachment = try await provider.attach(created.id, role: .controller, for: client)
        await attachment.receive(.input(Data("\n".utf8)))
        let text = try await read(attachment) { _, text in text.contains("]") }
        return (created, text)
    }

    @Test func aCreatedProcessGetsTheBaseEnvironment() async throws {
        let (created, text) = try await echo(makeBaseProvider(), "$HOME|$TERM|$LANG|$PATH|$BELFRY_TERMINAL_ID")
        #expect(text.contains("[/base-home|xterm-256color|en_US.UTF-8|/usr/bin:/bin|\(created.id)]"))
    }

    @Test func aRequestValueOverridesTheBase() async throws {
        let (_, text) = try await echo(makeBaseProvider(), "$HOME|$TERM|$LANG",
                                       environment: ["HOME": "/mine", "TERM": "dumb"])
        #expect(text.contains("[/mine|dumb|en_US.UTF-8]"))
    }

    @Test func belfryValuesWinAndBaseSecretsNeverLeak() async throws {
        let (created, text) = try await echo(makeBaseProvider(),
                                             "$BELFRY_TERMINAL_ID|$BELFRY_TERMINAL_NUMBER|${BELFRY_STATUS_SECRET-unset}|${BELFRY_CONTROL_SECRET-unset}",
                                             environment: [BelfryEnvironment.terminalID: "forged"])
        #expect(text.contains("[\(created.id)|\(created.terminal.number ?? -1)|\(created.secrets.status.value)|unset]"))
        #expect(!text.contains("base-"))
        #expect(!text.contains("forged"))
    }

    @Test func theBaseBrowserIsLeftOutButARequestedOneKept() async throws {
        let (_, text) = try await echo(makeBaseProvider(), "${BROWSER-unset}")
        #expect(text.contains("[unset]"))
        let (_, kept) = try await echo(makeBaseProvider(), "${BROWSER-unset}", environment: ["BROWSER": "/client/open"])
        #expect(kept.contains("[/client/open]"))
    }

    @Test func aBareProgramIsFoundOnTheBasePath() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("belfry-0207-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let tool = folder.appendingPathComponent("belfry-0207-tool")
        try Data("#!/bin/sh\nread line\necho base-path-tool-ran\n".utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        let provider = makeBaseProvider(path: folder.path + ":/usr/bin:/bin")
        let created = try await provider.createLocal(LocalCreateRequest(arguments: ["belfry-0207-tool"]), for: client)
        let attachment = try await provider.attach(created.id, role: .controller, for: client)
        await attachment.receive(.input(Data("\n".utf8)))
        _ = try await read(attachment) { _, text in text.contains("base-path-tool-ran") }
        await #expect(throws: PTYProviderError.invalidRequest("program not found")) {
            _ = try await provider.createLocal(LocalCreateRequest(arguments: ["belfry-0207-tool"],
                                                                  environment: ["PATH": "/usr/bin:/bin"]), for: client)
        }
    }

    @Test func signalsReachTheProcess() async throws {
        let provider = makeProvider()
        let created = try await provider.createLocal(
            LocalCreateRequest(arguments: ["/bin/sh", "-c", "trap 'echo got-usr1' USR1; echo ready; while :; do read line; done"]),
            for: client)
        let attachment = try await provider.attach(created.id, role: .observer, for: client)
        if !String(decoding: attachment.replay, as: UTF8.self).contains("ready") {
            _ = try await read(attachment) { _, text in text.contains("ready") }
        }
        try await provider.signal(created.id, SIGUSR1, by: client)
        // `read` is interrupted by the signal, the trap prints, and the loop reads again.
        _ = try await read(attachment) { _, text in text.contains("got-usr1") }
        try await provider.signal(created.id, SIGKILL, by: client)
        _ = try await read(attachment) { frame, _ in if case .exited = frame { true } else { false } }
        await #expect(throws: PTYProviderError.conflict("terminal \(created.id) has exited")) {
            try await provider.signal(created.id, SIGTERM, by: client)
        }
        await #expect(throws: PTYProviderError.notFound("nope")) { try await provider.signal("nope", SIGTERM, by: client) }
    }

    @Test func cliDrivesARealShellOverTheSocket() async throws {
        let provider = makeProvider()
        let server = try await LocalSocketServer.start(provider: provider)
        let context = CLIContext(environment: ["BELFRY_SOCKET": server.path, "BELFRY_CLIENT": "kolo"])
        let created = await BelfryCLI.run(["create", "--display", "cat", "--env", "PATH=/usr/bin:/bin", "--", "cat"], context: context)
        #expect(created.exitCode == .ok, "\(created.stderr)")
        let id = created.stdout.trimmingCharacters(in: .newlines)
        #expect(await BelfryCLI.run(["send", id, "hello socket", "--enter"], context: context).exitCode == .ok)
        let attachment = try await provider.attach(id, role: .observer, for: client)
        if !String(decoding: attachment.replay, as: UTF8.self).contains("hello socket\r\nhello socket") {
            _ = try await read(attachment) { _, text in text.contains("hello socket") }
        }
        await attachment.detach()
        #expect(await BelfryCLI.run(["output", id], context: context).stdout.contains("hello socket"))
        #expect(await BelfryCLI.run(["signal", id, "KILL"], context: context).exitCode == .ok)
        #expect(await BelfryCLI.run(["wait", id, "--exit", "--timeout", "30"], context: context).exitCode == .ok)
        #expect(await BelfryCLI.run(["forget", id], context: context).exitCode == .ok)
        #expect(await BelfryCLI.run(["list"], context: context).stdout == "")
        try await server.stop()
    }
}
