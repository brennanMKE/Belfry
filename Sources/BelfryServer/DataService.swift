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
    /// `[.controlOwn, .logs]`. Taking one away closes the device's data connections through
    /// `LiveStreams` (`BelfryServer.setPermissions`), and every later open and request is checked.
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
}

extension DataService {
    public var dialect: String? { nil }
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

    /// A subscription that sends no snapshots and only carries requests.
    public static func requestsOnly(_ opened: DataOpened) -> DataSubscriptionPlan {
        var plan = DataSubscriptionPlan(opened: opened, source: "", interval: .zero) { throw DataEnded(reason: .failed) }
        plan.requestsOnly = true
        return plan
    }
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
