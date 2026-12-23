// Limits.swift

import BelfryProtocol
import Foundation
import Synchronization

/// What one server lets its callers create. Active limits count running terminals only; ended
/// ones don't count. A creator is a paired device (its key) on the TLS API, a `Belfry-Client`
/// name on the local tier, and the browser in the web UI. On a server bound to its owner's
/// account there is one owner, so the server-wide limit is the account's.
public struct TerminalLimits: Sendable, Equatable {
    /// A token bucket: `burst` creates at once, refilled at `perMinute`.
    public struct Rate: Sendable, Equatable {
        public var perMinute: Int
        public var burst: Int

        public init(perMinute: Int, burst: Int) {
            precondition(perMinute > 0 && burst > 0)
            self.perMinute = perMinute
            self.burst = burst
        }

        var interval: TimeInterval { 60 / Double(perMinute) }
    }

    /// Running terminals per creator; the server's user can change it (`activePerCreatorRange`).
    public var activePerCreator: Int
    /// Running `agent` terminals per creator, inside `activePerCreator`.
    public var agentPerCreator: Int
    /// Running terminals on the whole server, whoever created them.
    public var activeServer: Int
    public var createRate: Rate
    /// Shared by every creator of this server.
    public var serverCreateRate: Rate
    /// Observers attached to one terminal at once; the controller doesn't count.
    public var maxObservers: Int

    public static let defaultActivePerCreator = 64

    public init(activePerCreator: Int = defaultActivePerCreator, agentPerCreator: Int = 16, activeServer: Int = 128,
                createRate: Rate = Rate(perMinute: 6, burst: 3), serverCreateRate: Rate = Rate(perMinute: 30, burst: 10),
                maxObservers: Int = 8) {
        self.activePerCreator = activePerCreator
        self.agentPerCreator = agentPerCreator
        self.activeServer = activeServer
        self.createRate = createRate
        self.serverCreateRate = serverCreateRate
        self.maxObservers = maxObservers
    }

    /// What `activePerCreator` may be set to: 1 up to `activeServer`.
    public var activePerCreatorRange: ClosedRange<Int> { 1...max(1, activeServer) }
}

/// Applies `TerminalLimits` to creates. Creates through one limiter run one at a time, so the
/// counts it checks are the counts it acts on. Refusals throw `BelfryLimitRefusal`.
public actor TerminalLimiter {
    private let current: Mutex<TerminalLimits>
    public nonisolated var limits: TerminalLimits { current.withLock { $0 } }
    private let now: @Sendable () -> Date
    private var buckets: [String: TokenBucket] = [:]
    private var serverBucket: TokenBucket
    /// What this limiter created, so counts hold even for a provider that doesn't record
    /// `creator` or `purpose`. Dropped once the terminal isn't running.
    private var created: [String: (key: String, purpose: TerminalPurpose)] = [:]
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(limits: TerminalLimits = TerminalLimits(), now: @escaping @Sendable () -> Date = { Date() }) {
        self.current = Mutex(limits)
        self.now = now
        self.serverBucket = TokenBucket(rate: limits.serverCreateRate, at: now())
    }

    /// Changes `activePerCreator` for the creates that follow (issue 0171). Running terminals are
    /// never ended by a lower value; creates over it are refused. `save` gets the new limits
    /// before they apply, under the same lock, so concurrent changes save and apply in one order;
    /// when it throws nothing changes. Throws `PTYProviderError.invalidRequest` outside
    /// `TerminalLimits.activePerCreatorRange`.
    @discardableResult
    public nonisolated func setActivePerCreator(_ value: Int, save: (TerminalLimits) throws -> Void = { _ in }) throws
        -> TerminalLimits {
        try current.withLock { limits in
            let range = limits.activePerCreatorRange
            guard range.contains(value) else {
                throw PTYProviderError.invalidRequest("running terminals per device is \(range.lowerBound) to \(range.upperBound)")
            }
            var changed = limits
            changed.activePerCreator = value
            try save(changed)
            limits = changed
            return changed
        }
    }

    /// Checks `client`'s limits, then runs `create` (the provider's create) and returns its result
    /// with `purpose` and `usage` filled in. Rate tokens are spent once the limits pass, whether or
    /// not `create` succeeds.
    public func create(_ purpose: TerminalPurpose, for client: ClientIdentity, in provider: any PTYProvider,
                       _ create: @Sendable () async throws -> CreatedTerminal) async throws -> CreatedTerminal {
        await acquire()
        defer { release() }
        do {
            return try await checkedCreate(purpose, for: client, in: provider, create)
        } catch let refusal as BelfryLimitRefusal {
            BelfryServer.logger.notice("\(LogText.limitHit(refusal, client: client.creator), privacy: .public)")
            throw refusal
        }
    }

    private func checkedCreate(_ purpose: TerminalPurpose, for client: ClientIdentity, in provider: any PTYProvider,
                               _ create: @Sendable () async throws -> CreatedTerminal) async throws -> CreatedTerminal {
        let running = await provider.terminals().filter { $0.state == .running }
        let limits = self.limits
        let key = Self.key(client)
        let counts = count(running, for: client, key: key)
        let time = now()
        try checkActive(purpose, counts, limits, key: key, at: time)
        try checkRate(counts, key: key, at: time)
        spendToken(key: key, at: time)
        var result = try await create()
        created[result.terminal.id] = (key, purpose)
        result.terminal.purpose = purpose
        let after = Counts(mine: counts.mine + 1, agents: counts.agents + (purpose == .agent ? 1 : 0), server: counts.server + 1)
        result.usage = usage(after, key: key, at: now())
        return result
    }

    /// One item of `createBatch`: its purpose and the provider's create for it.
    public struct BatchItem: Sendable {
        public var purpose: TerminalPurpose
        public var create: @Sendable () async throws -> CreatedTerminal

        public init(purpose: TerminalPurpose, create: @escaping @Sendable () async throws -> CreatedTerminal) {
            self.purpose = purpose
            self.create = create
        }
    }

    /// Creates `items` in order as one create (issue 0185). The rate is checked first: with no
    /// token the whole batch throws `rateLimited` and nothing is created. Each item then passes
    /// the active limits on its own, counted after the items before it; one that doesn't gets its
    /// `terminalLimit` refusal as its result and the rest go on. One token of the creator's and
    /// the server's rate is spent, when the first item passes its limits; a batch whose every
    /// item is refused spends none. Nothing created is rolled back. Results have no `usage`; the
    /// creator's usage after the batch is returned beside them. No other create runs in between.
    public func createBatch(_ items: [BatchItem], for client: ClientIdentity, in provider: any PTYProvider) async throws
        -> (results: [Result<CreatedTerminal, any Error>], usage: TerminalUsage) {
        await acquire()
        defer { release() }
        let key = Self.key(client)
        let first = count(await provider.terminals().filter { $0.state == .running }, for: client, key: key)
        do {
            try checkRate(first, key: key, at: now())
        } catch let refusal as BelfryLimitRefusal {
            BelfryServer.logger.notice("\(LogText.limitHit(refusal, client: client.creator), privacy: .public)")
            throw refusal
        }
        var spent = false
        var results: [Result<CreatedTerminal, any Error>] = []
        for item in items {
            let counts = count(await provider.terminals().filter { $0.state == .running }, for: client, key: key)
            do {
                try checkActive(item.purpose, counts, limits, key: key, at: now())
            } catch let refusal as BelfryLimitRefusal {
                BelfryServer.logger.notice("\(LogText.limitHit(refusal, client: client.creator), privacy: .public)")
                results.append(.failure(refusal))
                continue
            }
            if !spent {
                spendToken(key: key, at: now())
                spent = true
            }
            do {
                var result = try await item.create()
                created[result.terminal.id] = (key, item.purpose)
                result.terminal.purpose = item.purpose
                result.usage = nil
                results.append(.success(result))
            } catch {
                results.append(.failure(error))
            }
        }
        let after = count(await provider.terminals().filter { $0.state == .running }, for: client, key: key)
        return (results, usage(after, key: key, at: now()))
    }

    /// `client`'s usage now.
    public func usage(for client: ClientIdentity, in provider: any PTYProvider) async -> TerminalUsage {
        let running = await provider.terminals().filter { $0.state == .running }
        let key = Self.key(client)
        return usage(count(running, for: client, key: key), key: key, at: now())
    }

    // MARK: - Internal

    struct Counts {
        var mine: Int
        var agents: Int
        var server: Int
    }

    private func checkActive(_ purpose: TerminalPurpose, _ counts: Counts, _ limits: TerminalLimits, key: String,
                             at time: Date) throws(BelfryLimitRefusal) {
        if counts.mine >= limits.activePerCreator {
            throw .terminalLimit(limit: limits.activePerCreator, active: counts.mine, scope: .device,
                                 usage: usage(counts, key: key, at: time))
        }
        if purpose == .agent, counts.agents >= limits.agentPerCreator {
            throw .terminalLimit(limit: limits.agentPerCreator, active: counts.agents, scope: .agent,
                                 usage: usage(counts, key: key, at: time))
        }
        if counts.server >= limits.activeServer {
            throw .terminalLimit(limit: limits.activeServer, active: counts.server, scope: .server,
                                 usage: usage(counts, key: key, at: time))
        }
    }

    private func checkRate(_ counts: Counts, key: String, at time: Date) throws(BelfryLimitRefusal) {
        let bucket = bucket(key, at: time)
        serverBucket.refill(at: time)
        guard bucket.tokens >= 1 - TokenBucket.epsilon, serverBucket.tokens >= 1 - TokenBucket.epsilon else {
            buckets[key] = bucket
            let wait = max(bucket.secondsUntil(1), serverBucket.secondsUntil(1))
            throw .rateLimited(retryAfterSeconds: max(1, TokenBucket.wholeSeconds(wait)), usage: usage(counts, key: key, at: time))
        }
    }

    private func spendToken(key: String, at time: Date) {
        var bucket = bucket(key, at: time)
        serverBucket.refill(at: time)
        bucket.tokens -= 1
        serverBucket.tokens -= 1
        buckets[key] = bucket
        pruneBuckets(keeping: key)
    }

    static func key(_ client: ClientIdentity) -> String {
        if let keyHash = client.keyHash { return "device:\(keyHash)" }
        return "local:\(client.localClient ?? client.deviceName)"
    }

    private func count(_ running: [TerminalInfo], for client: ClientIdentity, key: String) -> Counts {
        let ids = Set(running.map(\.id))
        created = created.filter { ids.contains($0.key) }
        var counts = Counts(mine: 0, agents: 0, server: running.count)
        for terminal in running {
            let record = created[terminal.id]
            guard record?.key == key || client.isCreator(of: terminal) else { continue }
            counts.mine += 1
            if (record?.purpose ?? terminal.purpose) == .agent { counts.agents += 1 }
        }
        return counts
    }

    private func bucket(_ key: String, at time: Date) -> TokenBucket {
        guard var bucket = buckets[key] else { return TokenBucket(rate: limits.createRate, at: time) }
        bucket.refill(at: time)
        return bucket
    }

    /// A full bucket is the same as no bucket; dropping them keeps self-declared local names from
    /// growing the table.
    private func pruneBuckets(keeping key: String) {
        guard buckets.count > 64 else { return }
        let time = now()
        buckets = buckets.filter { entry in
            var bucket = entry.value
            bucket.refill(at: time)
            return entry.key == key || !bucket.isFull
        }
    }

    private func usage(_ counts: Counts, key: String, at time: Date) -> TerminalUsage {
        let limits = self.limits
        let bucket = bucket(key, at: time)
        var server = serverBucket
        server.refill(at: time)
        let remaining = Int((min(bucket.tokens, server.tokens) + TokenBucket.epsilon).rounded(.down))
        let refill = bucket.isFull ? 0 : max(1, TokenBucket.wholeSeconds(bucket.secondsUntil((bucket.tokens + TokenBucket.epsilon).rounded(.down) + 1)))
        return TerminalUsage(active: counts.mine, activeLimit: limits.activePerCreator, agentActive: counts.agents,
                             agentLimit: limits.agentPerCreator, createsRemaining: max(0, remaining), refillSeconds: refill,
                             server: ServerUsage(active: counts.server, limit: limits.activeServer))
    }

    private func acquire() async {
        guard busy else {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

struct TokenBucket {
    static let epsilon = 1e-9

    let rate: TerminalLimits.Rate
    var tokens: Double
    var updated: Date

    init(rate: TerminalLimits.Rate, at time: Date) {
        self.rate = rate
        self.tokens = Double(rate.burst)
        self.updated = time
    }

    var isFull: Bool { tokens >= Double(rate.burst) - Self.epsilon }

    mutating func refill(at time: Date) {
        let elapsed = time.timeIntervalSince(updated)
        guard elapsed > 0 else { return }
        tokens = min(Double(rate.burst), tokens + elapsed / rate.interval)
        updated = time
    }

    func secondsUntil(_ amount: Double) -> TimeInterval {
        max(0, (amount - tokens) * rate.interval)
    }

    static func wholeSeconds(_ seconds: TimeInterval) -> Int {
        Int((seconds - epsilon).rounded(.up))
    }
}

/// How long a provider keeps ended terminals (issue 0241). An ended terminal keeps the output a
/// running one does. Past `maxRecords` ended records the oldest ended ones are evicted; past
/// `maxTotalBytes` of ended scrollback the oldest ended ones are first cut to their last
/// `scrollbackBytes`, and only when that is not enough evicted, oldest first. Evicting is the same
/// as forgetting (gone from the list, `404` after). Running terminals are never evicted.
public struct EndedTerminalRetention: Sendable, Equatable {
    public var scrollbackBytes: Int
    public var maxRecords: Int
    public var maxTotalBytes: Int

    public init(scrollbackBytes: Int = 64 * 1024, maxRecords: Int = 256, maxTotalBytes: Int = 256 << 20) {
        self.scrollbackBytes = scrollbackBytes
        self.maxRecords = maxRecords
        self.maxTotalBytes = maxTotalBytes
    }

    /// What to cut and evict to bring `ended` within these limits.
    public struct Cuts: Sendable, Equatable {
        /// Ended terminals to cut to their last `scrollbackBytes`, oldest first.
        public var trims: [String]
        /// Ended terminals to evict, oldest first.
        public var evictions: [String]

        public init(trims: [String] = [], evictions: [String] = []) {
            self.trims = trims
            self.evictions = evictions
        }
    }

    /// The cuts for `ended` (oldest first, with each one's scrollback size): the oldest past
    /// `maxRecords` are evicted; then, while the rest hold more than `maxTotalBytes`, the oldest
    /// are cut to `scrollbackBytes`, and if that is not enough, the oldest are evicted.
    public func cuts(_ ended: [(id: String, bytes: Int)]) -> Cuts {
        var cuts = Cuts()
        let excess = max(0, ended.count - maxRecords)
        cuts.evictions = ended.prefix(excess).map(\.id)
        var kept = Array(ended.dropFirst(excess))
        var total = kept.reduce(0) { $0 + $1.bytes }
        let floor = max(0, scrollbackBytes)
        for index in kept.indices where total > maxTotalBytes && kept[index].bytes > floor {
            total -= kept[index].bytes - floor
            kept[index].bytes = floor
            cuts.trims.append(kept[index].id)
        }
        for record in kept where total > maxTotalBytes {
            cuts.evictions.append(record.id)
            total -= record.bytes
        }
        let evicted = Set(cuts.evictions)
        cuts.trims.removeAll { evicted.contains($0) }
        return cuts
    }

    /// The ids to evict from `ended` (oldest first, with each one's scrollback size), without
    /// cutting any first; `cuts(_:)` cuts before it evicts.
    public func evictions(_ ended: [(id: String, bytes: Int)]) -> [String] {
        var count = ended.count
        var total = ended.reduce(0) { $0 + $1.bytes }
        var evicted: [String] = []
        for record in ended where count > maxRecords || total > maxTotalBytes {
            evicted.append(record.id)
            count -= 1
            total -= record.bytes
        }
        return evicted
    }
}
