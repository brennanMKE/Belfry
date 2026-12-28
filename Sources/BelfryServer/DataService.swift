// DataService.swift

import BelfryIdentity
import BelfryProtocol
import Foundation

/// One data service on `/v1/connect` (`host/1`, `git/1`), registered with a `DataHub` by name and
/// major version. The hub owns the connection, the limits, pausing and sharing; a service only
/// checks what a device may use, turns an `open` into a subscription and answers requests.
/// Implementations are platform-specific behind this protocol; payloads are not.
public protocol DataService: Sendable {
    /// A `DataServiceName`.
    var name: String { get }
    var version: Int { get }
    /// The dialect this server speaks, for a service that has one (`logs/1+macos`).
    var dialect: String? { get }

    /// The permissions a device needs for the service; defaults to `controlOwn`. `logs/1` needs
    /// `[.controlOwn, .logs]`. Taking one away, or granting one that changes what `hello` would
    /// list, closes the device's data connections through `LiveStreams`
    /// (`BelfryServer.setPermissions`), and every later open and request is checked.
    var permissions: DevicePermissions { get }
    /// Whether `caller` is told about the service in `hello`. Defaults to having `permissions`.
    func isOffered(to caller: Caller) -> Bool
    /// Whether `caller` may open `topic` and send requests on it; checked on every open and
    /// every request. Defaults to `isOffered(to:)`.
    func isPermitted(_ caller: Caller, topic: String) -> Bool
    /// Checks `open` and describes the subscription. Throws `badParams`, `unknownRequest` (no
    /// such topic), `notFound` and the like as the refusal.
    func subscribe(_ open: DataOpen, for caller: Caller) async throws(DataError) -> DataSubscriptionPlan
    /// Answers a request on a subscription opened with `open`.
    func request(_ request: DataRequest, on open: DataOpen, for caller: Caller) async throws(DataError) -> JSONValue
    /// Ends whatever the service runs (child processes are killed and reaped) before a hand-off.
    func stop() async
    /// At most this many live subscriptions per device to the service, across its connections;
    /// past it an open is refused `limit`. Nil for no limit beyond the connection's.
    var maxSubscriptionsPerDevice: Int? { get }
    /// At most this many distinct sources (producers, such as `log` processes) at once on the
    /// server; an open that would start another is refused `limit`. Nil for no limit.
    var maxSources: Int? { get }
    /// The `ServerCapability` entries the service supports, listed after its own in
    /// `ServerInfo.capabilities` (not in `hello`). Defaults to none.
    var features: [String] { get }
}

extension DataService {
    public var dialect: String? { nil }
    public var maxSubscriptionsPerDevice: Int? { nil }
    public var maxSources: Int? { nil }
    public var features: [String] { [] }
    public var permissions: DevicePermissions { .controlOwn }
    public func isOffered(to caller: Caller) -> Bool { caller.permissions.isSuperset(of: permissions) }
    public func isPermitted(_ caller: Caller, topic: String) -> Bool { isOffered(to: caller) }
    public func request(_ request: DataRequest, on open: DataOpen, for caller: Caller) async throws(DataError) -> JSONValue {
        throw DataError(code: .unknownRequest)
    }
    public func stop() async {}

    public var capability: DataCapability { DataCapability(name: name, major: version, dialect: dialect) }
}

/// What a state subscription reads. Subscriptions with the same service and `source` share one
/// producer, which calls the first one's `sample` at the shortest interval any live subscriber
/// asked for; each subscriber is sent a snapshot no more often than its own `interval`.
///
/// A plan with `updates` (`git/1`) is pushed instead: the producer reads the first one's stream
/// and sends each subscriber the newest snapshot it hasn't had, no more often than its interval.
public struct DataSubscriptionPlan: Sendable {
    public var opened: DataOpened
    /// What is sampled (`"host"`, a repository's toplevel). Never logged.
    public var source: String
    /// How often this subscriber wants a snapshot; raised to the limits' minimum.
    public var interval: Duration
    /// One snapshot's JSON. Throwing `DataEnded` ends every subscriber with that reason; any other
    /// error ends them with `failed`.
    public var sample: @Sendable () async throws -> Data
    /// The subscription only carries requests (`files/1`): no producer runs and no snapshot is sent.
    public var requestsOnly = false
    /// Snapshots as the source changes, made once per producer and cancelled when it stops. The
    /// stream ending or throwing ends every subscriber, as `sample` throwing does.
    public var updates: (@Sendable () -> AsyncThrowingStream<Data, any Error>)?

    public init(opened: DataOpened, source: String, interval: Duration, sample: @escaping @Sendable () async throws -> Data) {
        self.opened = opened
        self.source = source
        self.interval = interval
        self.sample = sample
    }

    /// A pushed subscription: snapshots come from `updates`, not from sampling.
    public init(opened: DataOpened, source: String, interval: Duration,
                updates: @escaping @Sendable () -> AsyncThrowingStream<Data, any Error>) {
        self.init(opened: opened, source: source, interval: interval) { throw DataEnded(reason: .failed) }
        self.updates = updates
    }

    /// For a sampled plan (`volumes/1`): each element makes every live subscriber due within about
    /// a second, whatever its interval. Made once per producer and cancelled when it stops.
    public var nudges: (@Sendable () -> AsyncStream<Void>)?

    /// A subscription that reads its own snapshot when something changed and it is due, so nothing
    /// is read while it is paused. It shares its source with no other.
    public var changes: DataChangesPlan?

    public init(opened: DataOpened, interval: Duration, changes: DataChangesPlan) {
        self.init(opened: opened, source: UUID().uuidString, interval: interval) { throw DataEnded(reason: .failed) }
        self.changes = changes
    }

    /// A subscription that sends no snapshots and only carries requests.
    public static func requestsOnly(_ opened: DataOpened) -> DataSubscriptionPlan {
        var plan = DataSubscriptionPlan(opened: opened, source: "", interval: .zero) { throw DataEnded(reason: .failed) }
        plan.requestsOnly = true
        return plan
    }

    /// An events subscription (`logs/1 stream`): records from `events`, batched per subscriber.
    public var events: DataEventsPlan?

    public init(opened: DataOpened, source: String, events: DataEventsPlan) {
        self.init(opened: opened, source: source, interval: .zero) { throw DataEnded(reason: .failed) }
        self.events = events
    }
}

/// Why a `DataChangesPlan` is read.
public enum DataReadReason: Sendable, Equatable {
    /// The subscription started or resumed: `read` must return a snapshot.
    case fresh
    /// `changes` ticked since the last read.
    case changed
    /// `refreshInterval` has passed since the last snapshot or refresh.
    case refresh
}

/// What a subscription with its own reads needs (`terminals/1`).
public struct DataChangesPlan: Sendable {
    /// Ticks when `read` may have something new; ticks may coalesce. Ending ends the subscription.
    public var changes: @Sendable () async -> AsyncStream<Void>
    /// Also read this long after the last snapshot or refresh, for what `changes` leaves out.
    public var refreshInterval: Duration?
    /// One snapshot's JSON, or nil when there is nothing to send for that reason. Calls never
    /// overlap. Throwing ends the subscription, as `DataSubscriptionPlan.sample` does.
    public var read: @Sendable (DataReadReason) async throws -> Data?

    public init(changes: @escaping @Sendable () async -> AsyncStream<Void>, refreshInterval: Duration? = nil,
                read: @escaping @Sendable (DataReadReason) async throws -> Data?) {
        self.changes = changes
        self.refreshInterval = refreshInterval
        self.read = read
    }
}

/// What an events subscription reads, and how its records are paced. Subscriptions with the same
/// service and `source` share one source: `events` is called once, for the first, and cancelled
/// (its process killed) when the last leaves.
///
/// Each subscriber has its own queue of at most `maxQueuedRecords`; past it the oldest are
/// dropped and counted. A batch goes out at most every `batchInterval`, holding at most
/// `maxBatchBytes` of JSON and `maxRecordsPerSecond × batchInterval` records (at least one); the
/// rest wait for the next. Records that arrive while the subscriber is paused are dropped and
/// counted, as are those it had queued; the count goes out with the next batch after `resume`,
/// in an empty batch if nothing else is waiting.
public struct DataEventsPlan: Sendable {
    public var batchInterval: Duration
    public var maxBatchBytes: Int
    public var maxRecordsPerSecond: Int
    public var maxQueuedRecords: Int
    /// How long the open waits for the source's first element; past it the open is refused
    /// `timedOut`.
    public var readyTimeout: Duration
    /// The source. Its first element (records or not) says it started, and only then is the open
    /// answered `opened`. Throwing before that refuses the open: a `DataError` as itself, anything
    /// else `failed`. Ending or throwing later ends every subscriber, as `sample` throwing does.
    public var events: @Sendable () -> AsyncThrowingStream<DataEvents, any Error>

    public init(batchInterval: Duration, maxBatchBytes: Int, maxRecordsPerSecond: Int, maxQueuedRecords: Int,
                readyTimeout: Duration, events: @escaping @Sendable () -> AsyncThrowingStream<DataEvents, any Error>) {
        self.batchInterval = batchInterval
        self.maxBatchBytes = maxBatchBytes
        self.maxRecordsPerSecond = maxRecordsPerSecond
        self.maxQueuedRecords = maxQueuedRecords
        self.readyTimeout = readyTimeout
        self.events = events
    }

    /// The most records in one batch: a batch interval's worth of the rate, at least one.
    public var maxRecordsPerBatch: Int {
        max(1, Int((Double(maxRecordsPerSecond) * (batchInterval / .seconds(1))).rounded(.down)))
    }
}

/// Records for an `events` frame, each already JSON, oldest first, and how many were dropped
/// before them.
public struct DataEvents: Sendable, Equatable {
    public var records: [Data]
    public var dropped: UInt64

    public init(records: [Data] = [], dropped: UInt64 = 0) {
        self.records = records
        self.dropped = dropped
    }

    /// `{"dropped":`, at most 20 digits, `,"records":[` and `]}`.
    static let batchOverhead = 45

    /// The most `batchJSON` can take for `count` records of `bytes` in all.
    static func batchBytes(count: Int, bytes: Int) -> Int { batchOverhead + bytes + max(0, count - 1) }

    /// The `DataEventBatch` JSON of these records.
    public var batchJSON: Data {
        var json = Data("{\"dropped\":\(dropped),\"records\":[".utf8)
        for (index, record) in records.enumerated() {
            if index > 0 { json.append(UInt8(ascii: ",")) }
            json.append(record)
        }
        json.append(contentsOf: Array("]}".utf8))
        return json
    }

    /// `a + b`, saturating.
    static func sum(_ a: UInt64, _ b: UInt64) -> UInt64 {
        let (total, overflow) = a.addingReportingOverflow(b)
        return overflow ? .max : total
    }

    /// Appends `later` and adds its `dropped`; then removes the oldest records, counting them,
    /// until the batch fits in `maxBytes`.
    mutating func merge(_ later: DataEvents, maxBytes: Int) {
        dropped = Self.sum(dropped, later.dropped)
        records.append(contentsOf: later.records)
        var bytes = records.reduce(0) { $0 + $1.count }
        var excess = 0
        while excess < records.count, Self.batchBytes(count: records.count - excess, bytes: bytes) > maxBytes {
            bytes -= records[excess].count
            excess += 1
        }
        if excess > 0 {
            records.removeFirst(excess)
            dropped = Self.sum(dropped, UInt64(excess))
        }
    }

    /// Everything it stands for, sent or not: what a pause or a merge drops.
    var count: UInt64 { Self.sum(dropped, UInt64(records.count)) }
}

extension DataEnded: Error {}

/// The time data producers and limits run on: monotonic, from an arbitrary origin. Tests inject
/// one they advance by hand.
public protocol DataClock: Sendable {
    var now: Duration { get }
    /// Returns at `deadline`, at once if it has passed; throws when cancelled.
    func sleep(until deadline: Duration) async throws
}

public struct ContinuousDataClock: DataClock {
    private let origin = ContinuousClock.now

    public init() {}

    public var now: Duration { origin.duration(to: .now) }

    public func sleep(until deadline: Duration) async throws {
        try await ContinuousClock().sleep(until: origin.advanced(by: deadline), tolerance: nil)
    }
}
