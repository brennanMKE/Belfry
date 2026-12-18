// OutputRead.swift

import BelfryProtocol
import Foundation
import HTTPCore

/// `GET /v1/terminals/{id}/output` on every tier: a bounded read of the provider's replay
/// buffer that never attaches. Callers check visibility first (hidden is 404). Never logs output.
public enum TerminalOutputReader {
    /// The request in a query string; `invalidRequest` (400) for a malformed one.
    public static func request(fromQuery query: String) throws(PTYProviderError) -> TerminalOutputRequest {
        let items = BelfryServer.queryItems(query)
        func count(_ name: String) throws(PTYProviderError) -> Int? {
            guard let text = items[name] else { return nil }
            guard let value = Int(text) else { throw .invalidRequest("\(name) must be a number") }
            return value
        }
        var format = TerminalOutputFormat.text
        if let name = items["format"] {
            guard let known = TerminalOutputFormat(rawValue: name) else { throw .invalidRequest("format is text or raw") }
            format = known
        }
        let request = TerminalOutputRequest(lines: try count("lines"), bytes: try count("bytes"), format: format)
        if let problem = request.problem { throw .invalidRequest(problem) }
        return request
    }

    public static func read(_ id: String, _ request: TerminalOutputRequest, from provider: any PTYProvider) async throws
        -> TerminalOutputResult {
        if let problem = request.problem { throw PTYProviderError.invalidRequest(problem) }
        let tail = try await provider.outputTail(id, maxBytes: TerminalOutputRequest.maxBytes)
        let buffer = tail.bytes.suffix(TerminalOutputRequest.maxBytes)
        let cut = tail.truncated || tail.bytes.count > buffer.count
        var window: Data
        switch request.window {
        case .bytes(let count): window = buffer.suffix(count)
        case .lines(let count):
            window = TerminalText.lastLines(buffer, count)
            if request.format == .text, cut, window.count == buffer.count, let newline = window.firstIndex(of: 0x0A) {
                // The buffer starts mid-line, perhaps mid-sequence: the partial first line is dropped.
                window = window[(newline + 1)...]
            }
        }
        let truncated = cut || window.count < buffer.count
        switch request.format {
        case .text, .unknown:
            return .text(TerminalOutput(id: id, state: tail.state, lastOutputAt: tail.lastOutputAt, truncated: truncated,
                                        text: TerminalText.plain(window)))
        case .raw:
            return .raw(RawTerminalOutput(id: id, state: tail.state, columns: Int(tail.grid.columns), rows: Int(tail.grid.rows),
                                          lastOutputAt: tail.lastOutputAt, truncated: truncated, bytes: Data(window)))
        }
    }

    public static func response(_ result: TerminalOutputResult) throws -> HTTPResponse {
        switch result {
        case .text(let output):
            return try BelfryServer.json(output)
        case .raw(let output):
            var headers = HTTPFields()
            headers.append(.contentType, "application/octet-stream")
            for header in output.headers { headers.append(name: header.name, value: header.value) }
            return HTTPResponse(status: .ok, headers: headers, body: .bytes(ByteBuffer(bytes: output.bytes)))
        }
    }
}
