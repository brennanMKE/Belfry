// PromptWatch.swift

import BelfryProtocol
import Foundation
#if canImport(os)
import os
#endif

/// Where the detector's event lines come from.
public protocol PromptEventSource: Sendable {
    var isInstalled: Bool { get }
    /// Runs the detector once, calling `onLine` for each line in order; returns when it ends or the
    /// task is cancelled.
    func run(onLine: @escaping @Sendable (Data) -> Void) async
}

/// `promptwatch` through the injected `CommandRunner`, at fixed places only, never through `PATH`.
public struct PromptwatchCommand: PromptEventSource {
    public static let paths = ["/opt/homebrew/bin/promptwatch", "/usr/local/bin/promptwatch"]
    /// Agreed with the Windows project; `--interval` keeps its default.
    static let arguments = ["watch", "--json"]

    private let runner: any CommandRunner
    private let paths: [String]

    public init(runner: any CommandRunner, paths: [String] = Self.paths) {
        self.runner = runner
        self.paths = paths
    }

    private var executable: String? { paths.first { FileManager.default.isExecutableFile(atPath: $0) } }

    public var isInstalled: Bool { executable != nil }

    public func run(onLine: @escaping @Sendable (Data) -> Void) async {
        guard let executable else { return }
        let command = CommandSpec(executable: executable, arguments: Self.arguments,
                                  environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"], timeout: nil,
                                  stdoutLimit: PromptEvent.maxLineBytes, stderrLimit: 4 << 10)
        _ = try? await runner.stream(command) { if !$0.truncated { onLine($0.bytes) } }
    }
}

/// Event lines from a file, for a test server (`--prompt-events`): those in it, then each one
/// appended. Replacing or truncating the file, or removing it, is the detector ending.
public struct PromptEventFile: PromptEventSource {
    private let path: String

    public init(path: String) { self.path = path }

    public var isInstalled: Bool { FileManager.default.fileExists(atPath: path) }

    public func run(onLine: @escaping @Sendable (Data) -> Void) async {
        guard let handle = FileHandle(forReadingAtPath: path) else { return }
        defer { try? handle.close() }
        let file = Self.number(path)
        var rest = Data()
        while !Task.isCancelled {
            guard let offset = try? handle.offset(), let size = try? handle.seekToEnd(), (try? handle.seek(toOffset: offset)) != nil,
                  size >= offset, Self.number(path) == file else { return }
            rest += (try? handle.readToEnd()) ?? Data()
            while let end = rest.firstIndex(of: UInt8(ascii: "\n")) {
                onLine(Data(rest[rest.startIndex..<end]))
                rest = Data(rest[rest.index(after: end)...])
            }
            guard (try? await Task.sleep(for: .milliseconds(100))) != nil else { return }
        }
    }

    private static func number(_ path: String) -> UInt64? {
        (try? FileManager.default.attributesOfItem(atPath: path)[.systemFileNumber] as? NSNumber)?.uint64Value
    }
}

/// The one detector all clients share: it runs while a client is subscribed and `idleTime` after
/// the last one left, so a short disconnect doesn't restart it.
public actor PromptWatch {
    static let idleTime = Duration.seconds(300)
    /// How long the first snapshot waits for the detector's first list.
    static let startTime = Duration.seconds(5)
    static let missingRetry = Duration.seconds(60)
    static let retries: [Duration] = [.seconds(1), .seconds(2), .seconds(5), .seconds(15), .seconds(60)]
    static let maxWaitingLines = 1_024

    private let source: any PromptEventSource
    private let resolver: PromptResolver
    private let clock: any DataClock
    private let now: @Sendable () -> Date

    private var enabled: Bool
    private var table = PromptTable()
    /// Nil until the detector's first list, its end, or `startTime`.
    private var state: PromptWatcherState?
    private var subscribers: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var loop: Task<Void, Never>?
    private var idle: Task<Void, Never>?

    public init(source: any PromptEventSource, terminals: any PTYProvider, enabled: Bool) {
        self.init(source: source, resolver: PromptResolver { await terminals.terminals() }, enabled: enabled)
    }

    init(source: any PromptEventSource, resolver: PromptResolver, enabled: Bool, clock: any DataClock = ContinuousDataClock(),
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.source = source
        self.resolver = resolver
        self.enabled = enabled
        self.clock = clock
        self.now = now
    }

    /// The switch and what the detector does now, for the server's user. `running` is also said
    /// while nobody is subscribed and it only waits.
    public var setting: LocalPromptAlerts {
        let watcher: PromptWatcherState = !enabled ? .off : !source.isInstalled ? .notInstalled : loop == nil ? .running : state ?? .running
        return LocalPromptAlerts(enabled: enabled, watcher: watcher)
    }

    var isRunning: Bool { loop != nil }

    public func setEnabled(_ value: Bool) async {
        guard enabled != value else { return }
        enabled = value
        if value {
            if !subscribers.isEmpty { start() }
        } else {
            await stop()
            table = PromptTable()
        }
        changed()
    }

    /// Ends the detector; the next subscription starts it again.
    public func stop() async {
        idle?.cancel()
        idle = nil
        let running = loop
        loop = nil
        running?.cancel()
        await running?.value
        settle()
    }

    /// Ticks when `snapshot` may differ. Watching it is what keeps the detector running.
    func changes() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        subscribers[id] = continuation
        continuation.onTermination = { _ in Task { await self.left(id) } }
        idle?.cancel()
        idle = nil
        if enabled { start() }
        return stream
    }

    /// Every prompt, the oldest first, once the detector's state is known.
    func current() async -> (prompts: [PermissionPrompt], watcher: PromptWatcherState, complete: Bool, reason: PromptWatchReason?) {
        if enabled, loop == nil { start() }
        if enabled, state == nil { await withCheckedContinuation { waiting.append($0) } }
        guard enabled else { return ([], .off, true, nil) }
        let prompts = table.prompts.values.sorted { ($0.firstSeenAt, $0.id) < ($1.firstSeenAt, $1.id) }.map { prompt in
            let facts = prompt.facts ?? PromptFacts(origin: .notKnown)
            return PermissionPrompt(id: prompt.id, kind: prompt.kind, permission: prompt.permission, firstSeenAt: prompt.firstSeenAt,
                                    origin: facts.origin, source: facts.source, terminalID: facts.terminalID,
                                    programName: facts.programName, appName: facts.appName, confidence: prompt.confidence)
        }
        return (prompts, state ?? .failed, table.watcher != .ready(complete: false), table.reason)
    }

    private func left(_ id: UUID) {
        subscribers[id] = nil
        guard subscribers.isEmpty, loop != nil, idle == nil else { return }
        let deadline = clock.now + Self.idleTime
        idle = Task {
            guard (try? await clock.sleep(until: deadline)) != nil, subscribers.isEmpty, !Task.isCancelled else { return }
            idle = nil
            await stop()
        }
    }

    private func start() {
        guard loop == nil else { return }
        state = nil
        loop = Task { await watch() }
        // `current()` without a subscriber must not keep it running for good.
        if subscribers.isEmpty { left(UUID()) }
    }

    private func watch() async {
        var failures = 0
        while !Task.isCancelled {
            guard source.isInstalled else {
                set(.notInstalled)
                guard (try? await clock.sleep(until: clock.now + Self.missingRetry)) != nil else { return }
                continue
            }
            let started = clock.now
            await runOnce()
            guard !Task.isCancelled else { return }
            table.end()
            set(.failed)
            failures = clock.now - started > Self.missingRetry ? 0 : failures + 1
            Self.logger.notice("the prompt detector ended; \(failures, privacy: .public) quick ends in a row")
            guard (try? await clock.sleep(until: clock.now + Self.retries[min(failures, Self.retries.count - 1)])) != nil else { return }
        }
    }

    private func runOnce() async {
        table.begin()
        let (lines, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(Self.maxWaitingLines))
        let source = self.source
        let run = Task {
            await source.run {
                // A lost line would leave the list wrong: end this run and start over.
                if case .dropped = continuation.yield($0) { continuation.finish() }
            }
            continuation.finish()
        }
        let deadline = clock.now + Self.startTime
        let late = Task {
            guard (try? await clock.sleep(until: deadline)) != nil, !Task.isCancelled, table.watcher == .starting else { return }
            set(.failed)
        }
        await withTaskCancellationHandler {
            for await line in lines { await take(line) }
        } onCancel: {
            run.cancel()
        }
        late.cancel()
        run.cancel()
        await run.value
    }

    private func take(_ line: Data) async {
        guard !Task.isCancelled, let event = PromptEvent(line: line) else { return }
        if let prompt = table.apply(event, now: now()) {
            var facts = await resolver.resolve(accessing: prompt.accessing, responsible: prompt.responsible)
            // A program that has exited since can't be checked again; what was found stays.
            if facts.origin == .notKnown, var known = prompt.facts, known.origin != .notKnown {
                known.programName = facts.programName ?? known.programName
                facts = known
            }
            table.setFacts(facts, of: prompt.id)
        }
        switch table.watcher {
        case .ready: set(.running)
        case .blind: set(.failed)
        case .starting: if state != nil { changed() }
        }
    }

    private func set(_ new: PromptWatcherState) {
        state = new
        settle()
        changed()
    }

    private func settle() {
        let ready = waiting
        waiting = []
        for continuation in ready { continuation.resume() }
    }

    private func changed() {
        for continuation in subscribers.values { continuation.yield() }
    }

    static var logger: Logger { BelfryLogging.logger("Prompts") }
}
