// TerminalBatch.swift

import BelfryProtocol
import Foundation

/// A batch create (issue 0185), for `POST /v1/terminals/batch` on the device API and the local
/// tier, and for in-process callers such as a Project's start. Checked up front: a batch of the
/// wrong size or with any invalid item throws `invalidRequest` naming the item, and nothing is
/// created or spent. Then `TerminalLimiter.createBatch` creates each item in order for one token
/// of the create rate; per-item failures come back as results and nothing is rolled back.
public enum TerminalBatch {
    /// The largest batch body: 16 items with 4 KiB of input each, escaped, and their labels.
    public static let maxBodyBytes = 512 * 1024

    /// Each item without a `purpose` takes `defaultPurpose`: `interactive` on the device API,
    /// `agent` on the local tier, as a single create there would.
    public static func create(_ request: BatchCreateTerminalsRequest, defaultPurpose: TerminalPurpose,
                              for client: ClientIdentity, provider: any PTYProvider,
                              limiter: TerminalLimiter) async throws -> BatchCreateTerminalsResponse {
        if let problem = request.problem { throw PTYProviderError.invalidRequest(problem) }
        var items: [TerminalLimiter.BatchItem] = []
        for (index, item) in request.terminals.enumerated() {
            do {
                try BelfryServer.validate(item, for: provider)
            } catch {
                throw Self.itemError(error, index: index)
            }
            var create = item
            let purpose = item.purpose ?? defaultPurpose
            create.purpose = purpose
            let spawn = create
            items.append(TerminalLimiter.BatchItem(purpose: purpose) { try await provider.create(spawn, for: client) })
        }
        let (outcomes, usage) = try await limiter.createBatch(items, for: client, in: provider)
        let results = outcomes.enumerated().map { index, outcome in
            switch outcome {
            case .success(let created): BatchCreateResult(index: index, terminal: created)
            case .failure(let error): result(for: error, index: index)
            }
        }
        BelfryServer.logger.notice("batch create: \(results.count(where: { $0.terminal != nil }), privacy: .public) of \(results.count, privacy: .public) created")
        return BatchCreateTerminalsResponse(results: results, usage: usage)
    }

    /// The result a single create's failure would have answered.
    static func result(for error: any Error, index: Int) -> BatchCreateResult {
        if let refusal = error as? BelfryLimitRefusal { return BatchCreateResult(index: index, refusal: refusal) }
        guard let error = error as? PTYProviderError else {
            return BatchCreateResult(index: index, status: 500, error: ErrorBody(error: "\(error)", code: BelfryErrorCode.internal))
        }
        return BatchCreateResult(index: index, status: BelfryServer.status(for: error),
                                 error: ErrorBody(error: BelfryServer.message(for: error), code: BelfryServer.code(for: error)))
    }

    private static func itemError(_ error: PTYProviderError, index: Int) -> PTYProviderError {
        switch error {
        case .invalidRequest(let why): .invalidRequest("terminals[\(index)]: \(why)")
        case .conflict(let why): .conflict("terminals[\(index)]: \(why)")
        default: error
        }
    }
}
