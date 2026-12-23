// ErrorCodeTests.swift

#if os(macOS)
@testable import BelfryClient
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
@testable import BelfryWeb
import Foundation
import HTTPCore
import Testing

@Suite struct ErrorCodeTests {
    func body(_ response: HTTPResponse) throws -> ErrorBody {
        guard case .bytes(let buffer) = response.body else { throw LoopbackError.streamEnded }
        let data = buffer.withReadableSpan { span in Data((0..<span.count).map { span[$0] }) }
        return try BelfryJSON.decoder().decode(ErrorBody.self, from: data)
    }

    @Test func theCodesArePinned() {
        #expect(BelfryErrorCode.all == ["invalid_request", "unauthorized", "not_found", "not_permitted", "conflict", "controlled",
                                        "not_in_terminal", "refused", "too_large", "limit_reached", "rate_limited", "at_capacity", "unavailable",
                                        "spawn_failed", "internal"])
        #expect(Set(BelfryErrorCode.all).count == BelfryErrorCode.all.count)
    }

    @Test func providerErrorsGetTheirCode() throws {
        let cases: [(PTYProviderError, Int, String)] = [
            (.notFound("t1"), 404, BelfryErrorCode.notFound),
            (.notPermitted("no"), 409, BelfryErrorCode.notPermitted),
            (.conflict("running"), 409, BelfryErrorCode.conflict),
            (.controlled("taken"), 409, BelfryErrorCode.controlled),
            (.spawnFailed("exec"), 500, BelfryErrorCode.spawnFailed),
            (.invalidRequest("bad"), 400, BelfryErrorCode.invalidRequest),
            (.refused(StreamRefusal(reason: StreamRefusalReason.sincePastEnd, message: "past")), 400, BelfryErrorCode.refused),
        ]
        for (error, status, code) in cases {
            let response = try BelfryServer.failure(error)
            #expect(response.status.code == status)
            #expect(try body(response) == ErrorBody(error: BelfryServer.message(for: error), code: code))
        }
        struct Odd: Error {}
        #expect(try body(BelfryServer.failure(Odd())).code == BelfryErrorCode.internal)
    }

    @Test func limitAccountPairingLocalAndWebRefusalsCarryACode() async throws {
        let usage = TerminalUsage(active: 1, activeLimit: 1, agentActive: 0, agentLimit: 1, createsRemaining: 0, refillSeconds: 0,
                                  server: ServerUsage(active: 1, limit: 1))
        #expect(try body(BelfryServer.failure(BelfryLimitRefusal.terminalLimit(limit: 1, active: 1, scope: .device, usage: usage)))
            .code == BelfryErrorCode.limitReached)
        #expect(try body(BelfryServer.failure(BelfryLimitRefusal.rateLimited(retryAfterSeconds: 1, usage: usage))).code
            == BelfryErrorCode.rateLimited)
        #expect(try body(BelfryServer.failure(BelfryLimitRefusal.atCapacity)).code == BelfryErrorCode.atCapacity)

        #expect(try body(AccountGate.refusal(.missingToken)).code == BelfryErrorCode.unauthorized)
        #expect(try body(AccountGate.refusal(.noOwner)).code == BelfryErrorCode.notPermitted)
        #expect(try body(AccountGate.refusal(.issuerUnreachable)).code == BelfryErrorCode.unavailable)

        #expect(PINPairingFailure.unknownPairing.refusal.code == BelfryErrorCode.notFound)
        #expect(PINPairingFailure.busy.refusal.code == BelfryErrorCode.conflict)
        #expect(PINPairingFailure.rateLimited(retryAfterSeconds: 1).refusal.code == BelfryErrorCode.rateLimited)
        #expect(PINPairingFailure.invalidRequest("x").refusal.code == BelfryErrorCode.invalidRequest)
        #expect(PINPairingFailure.storeFailed("x").refusal.code == BelfryErrorCode.internal)

        let tooLarge = try await BelfryLocalServer.respond { throw HTTPRequestBodyError.tooLarge }
        #expect(tooLarge.status.code == 413)
        #expect(try body(tooLarge).code == BelfryErrorCode.tooLarge)

        #expect(try body(Web.badRequest()).code == BelfryErrorCode.invalidRequest)
        #expect(try body(Web.unauthorized()).code == BelfryErrorCode.unauthorized)
        #expect(try body(Web.authFailure(WebAuthenticator.Failure.notSignedIn, variant: .prod)).code == BelfryErrorCode.unauthorized)
    }

    @Test func theClientExposesTheCodeAndFallsBackToTheStatus() throws {
        func response(_ status: Int) -> HTTPURLResponse {
            HTTPURLResponse(url: URL(string: "https://mini")!, statusCode: status, httpVersion: nil, headerFields: nil)!
        }
        do {
            try BelfryClient.check(Data(#"{"error":"no terminal t1","code":"not_found"}"#.utf8), response(404))
            Issue.record("expected a refusal")
        } catch let error as BelfryClientError {
            #expect(error == .http(status: 404, message: "no terminal t1", code: BelfryErrorCode.notFound))
            #expect(error.code == BelfryErrorCode.notFound)
        }
        do {
            try BelfryClient.check(Data(#"{"error":"not permitted: no"}"#.utf8), response(409))
            Issue.record("expected a refusal")
        } catch let error as BelfryClientError {
            #expect(error == .http(status: 409, message: "not permitted: no"))
            #expect(error.code == BelfryErrorCode.conflict)
        }
        do {
            try BelfryClient.check(Data(#"{"error":"x","code":"quota_exceeded"}"#.utf8), response(429))
            Issue.record("expected a refusal")
        } catch let error as BelfryClientError {
            #expect(error.code == "quota_exceeded")
        }
        #expect(BelfryClientError.limit(.atCapacity).code == BelfryErrorCode.atCapacity)
        #expect(BelfryClientError.unauthorized(BelfryAuthChallenge()).code == BelfryErrorCode.unauthorized)
        #expect(BelfryClientError.invalidResponse.code == nil)
        #expect(BelfryErrorCode.code(in: Data("not json".utf8), status: 400) == BelfryErrorCode.invalidRequest)
        #expect(BelfryErrorCode.fallback(status: 418) == BelfryErrorCode.internal)
    }

    @Test func anOldClientDecodesTheNewBodies() throws {
        struct OldErrorBody: Decodable { var error: String }
        let data = try BelfryJSON.encoder().encode(ErrorBody(error: "no terminal t1", code: BelfryErrorCode.notFound))
        #expect(String(decoding: data, as: UTF8.self) == #"{"code":"not_found","error":"no terminal t1"}"#)
        #expect(try BelfryJSON.decoder().decode(OldErrorBody.self, from: data).error == "no terminal t1")
        #expect(try BelfryJSON.decoder().decode(ErrorBody.self, from: Data(#"{"error":"old"}"#.utf8)) == ErrorBody(error: "old"))
    }
}

@Suite(.timeLimit(.minutes(1))) struct ErrorCodeWireTests {
    @Test func eachRefusalOverTLSCarriesItsCode() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let air = try DeviceIdentity.ephemeral(name: "air")
        try await LoopbackServer.with(pairedClients: [book, air]) { server in
            let client = server.client(book)
            func code(_ body: () async throws -> Void) async -> String? {
                do { try await body() } catch let error as BelfryClientError { return error.code } catch { return "other" }
                return nil
            }
            #expect(await code { _ = try await client.create(CreateTerminalRequest(labels: ["Bad": "x"])) } == BelfryErrorCode.invalidRequest)
            #expect(await code { try await client.forget("missing") } == BelfryErrorCode.notFound)
            let id = try await client.create(CreateTerminalRequest()).id
            #expect(await code { try await client.forget(id) } == BelfryErrorCode.conflict)
            #expect(await code { try await server.client(air).terminate(id) } == BelfryErrorCode.notPermitted)
            #expect(await code { _ = try await client.terminalStatuses(Array(repeating: id, count: 257)) } == BelfryErrorCode.invalidRequest)
        }
    }
}
#endif
