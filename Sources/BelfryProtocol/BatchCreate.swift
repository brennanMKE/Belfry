// BatchCreate.swift

import Foundation

/// `POST /v1/terminals/batch` (issue 0185): up to `maxTerminals` creates that spend one token of
/// the create rate. Each item is a whole `CreateTerminalRequest`, checked as a single create is.
public struct BatchCreateTerminalsRequest: Codable, Sendable, Equatable {
    public var terminals: [CreateTerminalRequest]
    /// Makes the whole batch safe to repeat (issue 0226, `CreateRequestID`): a repeat from the same
    /// caller within 10 minutes answers the first batch's response and starts nothing. The items
    /// may not carry their own. Needs `ServerCapability.terminalsCreateOnce`.
    public var requestID: String?

    public static let maxTerminals = 16

    public init(terminals: [CreateTerminalRequest], requestID: String? = nil) {
        self.terminals = terminals
        self.requestID = requestID
    }

    /// Why the batch's size or request ids are invalid, or nil. Items are checked by the server.
    public var problem: String? {
        guard (1...Self.maxTerminals).contains(terminals.count) else { return "a batch has 1 to \(Self.maxTerminals) terminals" }
        if let index = terminals.firstIndex(where: { $0.requestID != nil }) {
            return "terminals[\(index)]: requestID goes on the batch, not its items"
        }
        return CreateRequestID.problem(with: requestID)
    }
}

/// One item's outcome, at its `index` in the request. `status` is what a single create of it
/// would have answered: 201 with `terminal`, or the error status with `error`.
public struct BatchCreateResult: Codable, Sendable, Equatable {
    public var index: Int
    public var status: Int
    /// Its `usage` is nil: the batch's is `BatchCreateTerminalsResponse.usage`.
    public var terminal: CreatedTerminal?
    public var error: ErrorBody?
    /// A limit refusal, decoded from the same `error` object, which then carries the refusal's
    /// fields (`limit`, `active`, `scope`, `usage`) as a single create's 429 body does.
    public var refusal: BelfryLimitRefusal?

    public init(index: Int, terminal: CreatedTerminal) {
        self.index = index
        self.status = 201
        self.terminal = terminal
    }

    public init(index: Int, status: Int, error: ErrorBody) {
        self.index = index
        self.status = status
        self.error = error
    }

    public init(index: Int, refusal: BelfryLimitRefusal) {
        self.index = index
        self.status = refusal.httpStatus
        self.error = ErrorBody(error: refusal.message, code: refusal.code)
        self.refusal = refusal
    }

    private enum CodingKeys: String, CodingKey { case index, status, terminal, error }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        index = try c.decode(Int.self, forKey: .index)
        terminal = try c.decodeIfPresent(CreatedTerminal.self, forKey: .terminal)
        error = try c.decodeIfPresent(ErrorBody.self, forKey: .error)
        refusal = try? c.decodeIfPresent(BelfryLimitRefusal.self, forKey: .error)
        status = try c.decodeIfPresent(Int.self, forKey: .status) ?? (terminal == nil ? 500 : 201)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(index, forKey: .index)
        try c.encode(status, forKey: .status)
        try c.encodeIfPresent(terminal, forKey: .terminal)
        if let refusal {
            try c.encode(refusal, forKey: .error)
        } else {
            try c.encodeIfPresent(error, forKey: .error)
        }
    }
}

/// `201` for any batch that was attempted, even when every item failed: `results` in request
/// order, and the creator's `usage` after the batch.
public struct BatchCreateTerminalsResponse: Codable, Sendable, Equatable {
    public var results: [BatchCreateResult]
    public var usage: TerminalUsage?

    public init(results: [BatchCreateResult], usage: TerminalUsage?) {
        self.results = results
        self.usage = usage
    }

    /// The terminals created, in request order.
    public var created: [CreatedTerminal] { results.compactMap(\.terminal) }
}
