// TestFixtures.swift

import BelfryCLIKit
import BelfryHost
import BelfryProtocol
@testable import BelfryServer
import BelfryShell
@testable import BelfryWeb
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation
import Synchronization

/// `SOCK_STREAM` as `socket(2)` takes it (an enum case on Glibc).
#if canImport(Glibc)
let streamSocketType = Int32(SOCK_STREAM.rawValue)
#else
let streamSocketType = SOCK_STREAM
#endif

enum StatusFixtures {
    static func report(variant: String = "prod", api: UInt16? = 7622, running: Int = 3, origin: String? = "https://mini.tail.ts.net:7620",
                       waiting: Int = 0) -> BelfryStatusReport {
        BelfryStatusReport(
            variant: variant, name: "mini", pid: 42, startedAt: Date(timeIntervalSince1970: 0), uptimeSeconds: 5,
            ports: .init(web: 7621, tailnet: 7620, api: api, socket: "/tmp/s"), key: nil,
            terminals: .init(running: running, ended: 1, runningByPurpose: ["user": running]),
            limits: .init(server: ServerUsage(active: running, limit: 128), activePerCreator: 32, agentPerCreator: 16,
                          createsPerMinute: 30, serverCreatesPerMinute: 120, observersPerTerminal: 8),
            devices: nil, pairing: .init(open: waiting > 0, waiting: waiting), account: .init(enabled: false), origin: origin)
    }
}

/// belfry-host's servers in-process: temporary data, loopback, ephemeral ports, a real shell.
struct RunningHost {
    let host: BelfryHost
    let ready: BelfryHost.Ready
    let folder: String
    private let stop: AsyncStream<Void>.Continuation
    private let task: Task<Void, any Error>

    static func makeFolder() throws -> String {
        let folder = NSTemporaryDirectory() + "bh-" + UUID().uuidString.prefix(8)
        guard mkdir(folder, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return folder
    }

    static func configuration(folder: String, limits: TerminalLimits = TerminalLimits()) -> HostConfiguration {
        HostConfiguration(
            variant: .prod, serverName: "mini", data: URL(fileURLWithPath: folder), webPort: 0,
            relyingParty: WebAuthnRelyingParty(id: "localhost", origin: "http://localhost"), owner: nil,
            api: .init(host: "127.0.0.1", port: 0, keyProtection: .software, advertise: false),
            limits: limits,
            shell: .init(shell: "/bin/sh", loginShell: false, environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
                         homeDirectory: NSTemporaryDirectory(), terminateGrace: .milliseconds(200)))
    }

    static func start(_ configuration: HostConfiguration, folder: String) async throws -> RunningHost {
        let host = try BelfryHost(configuration: configuration)
        let (events, ready) = AsyncStream<BelfryHost.Ready>.makeStream()
        let (stopped, stop) = AsyncStream<Void>.makeStream()
        let task = Task {
            defer { ready.finish() }
            try await host.run(onEvent: { event in
                if case .ready(let value) = event { ready.yield(value) }
            }, until: {
                for await _ in stopped { return }
            })
        }
        var iterator = events.makeAsyncIterator()
        guard let value = await iterator.next() else {
            try await task.value
            throw LoopbackError.notListening
        }
        return RunningHost(host: host, ready: value, folder: folder, stop: stop, task: task)
    }

    static func with(limits: TerminalLimits = TerminalLimits(), prepare: (String) throws -> Void = { _ in },
                     _ body: (RunningHost) async throws -> Void) async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try prepare(folder)
        let running = try await start(configuration(folder: folder, limits: limits), folder: folder)
        do {
            try await body(running)
            try await running.shutdown()
        } catch {
            try? await running.shutdown()
            throw error
        }
    }

    var apiURL: URL { URL(string: "https://127.0.0.1:\(ready.apiPort!)")! }

    /// Stops the servers, then (unless `endingTerminals` is false, for a test that restarts on
    /// the same folder) ends every terminal still running and waits for its exit: the provider
    /// outlives `run`, and an exit it records later would write `terminal-records.json` and
    /// `status.json` into the folder after the test removed it (issue 0224).
    func shutdown(endingTerminals: Bool = true) async throws {
        stop.yield()
        stop.finish()
        let result = await task.result
        if endingTerminals { await Self.endTerminals(host.provider) }
        try result.get()
    }

    static func endTerminals(_ provider: ShellProvider) async {
        for info in await provider.terminals() where info.state == .running {
            guard let attachment = try? await provider.attach(info.id, role: .observer, for: .local("test-shutdown")) else { continue }
            try? await provider.signal(info.id, SIGKILL, by: .local("test-shutdown"))
            for await frame in attachment.frames {
                if case .exited = frame { break }
            }
        }
        _ = await provider.terminals()
    }
}

enum LoopbackError: Error {
    case notListening
    case streamEnded
}

/// A clock tests move by hand. `sleepers()` waits until something sleeps on it, so a test knows
/// a producer has finished a round and when it will next sample.
final class ManualDataClock: DataClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Duration = .zero
    private var sleepers: [UUID: (deadline: Duration, continuation: CheckedContinuation<Void, any Error>)] = [:]
    private var watchers: [(predicate: ([Duration]) -> Bool, continuation: CheckedContinuation<[Duration], Never>)] = []

    var now: Duration { lock.withLock { current } }

    func sleep(until deadline: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let outcome: Result<Void, any Error>? = lock.withLock {
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if deadline <= current { return .success(()) }
                    sleepers[id] = (deadline, continuation)
                    return nil
                }
                if let outcome { continuation.resume(with: outcome) } else { notify() }
            }
        } onCancel: {
            let sleeper = lock.withLock { sleepers.removeValue(forKey: id) }
            sleeper?.continuation.resume(throwing: CancellationError())
            notify()
        }
    }

    func advance(by duration: Duration) {
        let due = lock.withLock {
            current += duration
            let due = sleepers.filter { $0.value.deadline <= current }
            for id in due.keys { sleepers[id] = nil }
            return due.values.map(\.continuation)
        }
        for continuation in due { continuation.resume() }
        notify()
    }

    /// The sleepers' deadlines, sorted, once `predicate` holds for them.
    func sleepers(where predicate: @escaping ([Duration]) -> Bool = { !$0.isEmpty }) async -> [Duration] {
        await withCheckedContinuation { continuation in
            let ready: [Duration]? = lock.withLock {
                let deadlines = sleepers.values.map(\.deadline).sorted()
                if predicate(deadlines) { return deadlines }
                watchers.append((predicate, continuation))
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    private func notify() {
        let ready = lock.withLock { () -> [(CheckedContinuation<[Duration], Never>, [Duration])] in
            let deadlines = sleepers.values.map(\.deadline).sorted()
            var ready: [(CheckedContinuation<[Duration], Never>, [Duration])] = []
            watchers.removeAll { watcher in
                guard watcher.predicate(deadlines) else { return false }
                ready.append((watcher.continuation, deadlines))
                return true
            }
            return ready
        }
        for (continuation, deadlines) in ready { continuation.resume(returning: deadlines) }
    }
}

/// A software passkey: builds what a browser would send for one credential.
struct FakeAuthenticator {
    let key = P256.Signing.PrivateKey()
    var credentialID = Data((0..<16).map { UInt8($0) })
    let rpID: String
    let origin: String

    func clientData(_ type: String, challenge: String, origin: String? = nil) -> Data {
        Data(#"{"type":"\#(type)","challenge":"\#(challenge)","origin":"\#(origin ?? self.origin)","crossOrigin":false}"#.utf8)
    }

    func authenticatorData(flags: UInt8, count: UInt32 = 0, attested: Bool, rpID: String? = nil) -> Data {
        var data = Data(SHA256.hash(data: Data((rpID ?? self.rpID).utf8)))
        data.append(flags | (attested ? 0x40 : 0))
        data.append(contentsOf: withUnsafeBytes(of: count.bigEndian) { Array($0) })
        if attested {
            data.append(Data(count: 16))
            data.append(contentsOf: [UInt8(credentialID.count >> 8), UInt8(credentialID.count & 0xff)])
            data.append(credentialID)
            data.append(contentsOf: [0xa5, 0x01, 0x02])
        }
        return data
    }

    func registration(_ options: WebAuthenticator.RegistrationOptions) -> WebAuthenticator.Registration {
        WebAuthenticator.Registration(
            challengeId: options.challengeId, credentialId: Base64URL.encode(credentialID),
            clientDataJSON: Base64URL.encode(clientData("webauthn.create", challenge: options.challenge)),
            authenticatorData: Base64URL.encode(authenticatorData(flags: 0x05, attested: true)),
            publicKey: Base64URL.encode(key.publicKey.derRepresentation), algorithm: -7, name: "Test")
    }

    func assertion(_ options: WebAuthenticator.SignInOptions) throws -> WebAuthenticator.Assertion {
        let client = clientData("webauthn.get", challenge: options.challenge)
        let authData = authenticatorData(flags: 0x05, attested: false)
        let signature = try key.signature(for: authData + Data(SHA256.hash(data: client)))
        return WebAuthenticator.Assertion(
            challengeId: options.challengeId, credentialId: Base64URL.encode(credentialID),
            clientDataJSON: Base64URL.encode(client), authenticatorData: Base64URL.encode(authData),
            signature: Base64URL.encode(signature.derRepresentation))
    }
}

final class Transcript: Sendable {
    private let text = Mutex("")
    func append(_ more: String) { text.withLock { $0 += more } }
    var value: String { text.withLock { $0 } }
}

/// The CLI over a host's real socket, as a person at a terminal (or not).
struct AdminCLI {
    let socket: String
    var interactive = true
    var answers: [String] = []

    func run(_ arguments: [String], written: Transcript? = nil,
             onWrite: @escaping @Sendable (String) -> Void = { _ in }) async -> CLIOutput {
        let lines = Mutex(answers)
        let interactive = self.interactive
        let context = CLIContext(environment: ["BELFRY_SOCKET": socket], isInteractive: { interactive },
                                 write: { text in
                                     written?.append(text)
                                     onWrite(text)
                                 },
                                 readLine: { lines.withLock { $0.isEmpty ? nil : $0.removeFirst() } })
        return await BelfryCLI.run(arguments, context: context)
    }
}
