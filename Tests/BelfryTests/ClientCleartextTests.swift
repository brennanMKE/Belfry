// ClientCleartextTests.swift

#if os(macOS)
@testable import BelfryClient
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import Foundation
import Synchronization
import Testing

/// Issue 0125: an http base URL never carries the pin or the token.
@Suite(.timeLimit(.minutes(1))) struct ClientCleartextTests {
    static func isRefusal(_ error: any Error) -> Bool {
        (error as? URLError)?.code == .appTransportSecurityRequiresSecureConnection
    }

    @Test func anHTTPBaseURLIsRefusedBeforeAnythingIsSent() async throws {
        let identity = try DeviceIdentity.ephemeral(name: "book")
        let asked = Mutex(0)
        let client = BelfryClient(baseURL: URL(string: "http://127.0.0.1:9")!, serverPin: identity.pin, identity: identity,
                                  token: { _ in asked.withLock { $0 += 1 }; return "secret" })
        await #expect { _ = try await client.info() } throws: { Self.isRefusal($0) }
        await #expect { _ = try await client.terminals() } throws: { Self.isRefusal($0) }
        await #expect { _ = try await client.openDataConnection() } throws: { Self.isRefusal($0) }
        var frames = client.stream("t1", role: .controller).frames.makeAsyncIterator()
        await #expect { _ = try await frames.next() } throws: { Self.isRefusal($0) }
        #expect(asked.withLock { $0 } == 0)
        let uppercase = BelfryClient(baseURL: URL(string: "HTTP://127.0.0.1:9")!, serverPin: nil, identity: nil as SecIdentity?)
        await #expect { _ = try await uppercase.info() } throws: { Self.isRefusal($0) }
    }

    @Test func testsMayOptInToCleartext() async throws {
        let server = BelfryServer(configuration: .init(info: ServerInfo(name: "mini", serverVersion: "test", keyHash: "00")),
                                  provider: EchoProvider(), devices: InMemoryPairedDeviceStore())
        let (listening, listened) = AsyncStream<[String]>.makeStream()
        let stop = OnceSignal()
        let run = Task { try await server.run(onListening: { listened.yield($0) }, until: { await stop.wait() }) }
        var iterator = listening.makeAsyncIterator()
        let address = try #require(await iterator.next()?.first)
        let url = try #require(URL(string: "http://\(address)"))

        await #expect { _ = try await BelfryClient(baseURL: url, serverPin: nil, identity: nil as SecIdentity?).info() } throws: {
            Self.isRefusal($0)
        }
        let cleartext = BelfryClient(baseURL: url, serverPin: nil, identity: nil, token: nil, allowsCleartextForTesting: true)
        #expect(try await cleartext.info().name == "mini")

        stop.fire()
        try await run.value
    }
}
#endif
