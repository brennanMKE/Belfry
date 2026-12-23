// DocumentsVerb.swift

import BelfryProtocol
import Foundation

extension Command {
    /// `documents list|get|put|delete <collection> [id]` (issue 0182): the server's document store
    /// over the local tier. put reads the body on stdin.
    func documents() async throws -> String {
        guard let action = parsed.positionals.first else { throw UsageError("documents needs list, get, put or delete") }
        guard parsed.positionals.count > 1 else { throw UsageError("documents \(action) needs <collection>") }
        let collection = parsed.positionals[1]
        guard DocumentsService.isValidCollection(collection) else {
            throw UsageError("a collection is reverse-DNS: lowercase dot-separated segments of a-z, 0-9 and -, such as belfry.projects")
        }
        if action != "put" {
            for flag in ["summary", "if-absent"] where parsed.has(flag) { throw UsageError("--\(flag) is for put") }
        }
        if action == "list" || action == "get", parsed.has("if-revision") || parsed.has("write-id") {
            throw UsageError("--if-revision and --write-id are for put and delete")
        }
        do {
            switch action {
            case "list":
                try noExtraPositionals(2)
                return format(try await client.documents(collection))
            case "get":
                let id = try documentID()
                let document = try await client.document(collection, id)
                return json ? try BelfryCLI.encode(document) : document.body + "\n"
            case "put":
                return try format(try await client.putDocument(collection, try documentID(), try documentPut()), verb: "put")
            case "delete":
                let id = try documentID()
                guard let revision = try ifRevision() else { throw UsageError("delete needs --if-revision <N>") }
                return try format(try await client.deleteDocument(collection, id, ifRevision: revision, writeId: try writeID()), verb: "deleted")
            default:
                throw UsageError("documents needs list, get, put or delete")
            }
        } catch let refusal as DocumentRefusal {
            throw CLIFailure(code: refusal.code == BelfryErrorCode.notFound ? .notFound : .failed, message: Self.problem(refusal),
                             stdout: json ? try BelfryCLI.encode(refusal) : "")
        } catch LocalTierError.unsupported {
            throw CLIFailure(code: .failed, message: "this server keeps no documents (it lacks \(ServerCapability.documents)); update it")
        }
    }

    private func documentID() throws -> String {
        guard parsed.positionals.count > 2 else { throw UsageError("documents \(parsed.positionals[0]) needs <collection> <id>") }
        try noExtraPositionals(3)
        let id = parsed.positionals[2]
        guard DocumentsService.isValidID(id) else { throw UsageError("a document id is 1 to 64 of A-Z a-z 0-9 - _") }
        return id
    }

    private func ifRevision() throws -> UInt64? {
        try parsed.value("if-revision").map { text in
            guard let revision = UInt64(text) else { throw UsageError("--if-revision needs a revision number") }
            return revision
        }
    }

    private func writeID() throws -> String {
        guard let id = parsed.value("write-id") else { return UUID().uuidString.lowercased() }
        guard DocumentsService.isValidID(id) else { throw UsageError("--write-id is 1 to 64 of A-Z a-z 0-9 - _") }
        return id
    }

    private func documentPut() throws -> LocalDocumentPut {
        let revision = try ifRevision()
        let absent = parsed.has("if-absent")
        guard (revision != nil) != absent else { throw UsageError("put needs exactly one of --if-revision <N> and --if-absent") }
        let input = context.readStandardInput()
        guard !input.isEmpty else { throw UsageError("put reads the document on stdin, and stdin is empty") }
        guard let body = String(validating: input, as: UTF8.self) else { throw UsageError("the document isn't UTF-8") }
        if let problem = DocumentsService.jsonProblem(body) { throw UsageError("the document \(problem)") }
        let summary = parsed.value("summary")
        if let summary, let problem = DocumentsService.jsonProblem(summary) { throw UsageError("--summary \(problem)") }
        return LocalDocumentPut(body: body, summary: summary, ifRevision: revision, ifAbsent: absent ? true : nil, writeId: try writeID())
    }

    private func format(_ list: DocumentList) -> String {
        if json { return (try? BelfryCLI.encode(list)) ?? "" }
        var lines = ["\(list.collection) at revision \(list.collectionRevision), \(list.documents.count) documents"]
        guard !list.documents.isEmpty else { return lines[0] + "\n" }
        lines.append(["ID", "REVISION", "MODIFIED", "BY", "BYTES", "SUMMARY"].joined(separator: "\t"))
        let dates = ISO8601DateFormatter()
        for document in list.documents {
            lines.append([document.id, String(document.revision), dates.string(from: document.modifiedAt),
                          Format.oneLine(document.modifiedBy.name), String(document.bytes),
                          Format.oneLine(document.summary ?? "")].joined(separator: "\t"))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func format(_ result: DocumentWriteResult, verb: String) throws -> String {
        if json { return try BelfryCLI.encode(result) }
        return "\(verb) \(result.collection)/\(result.id): revision \(result.revision)\n"
    }

    static func problem(_ refusal: DocumentRefusal) -> String {
        switch refusal.code {
        case BelfryErrorCode.conflict:
            refusal.revision.map { "conflict: the document is at revision \($0); get it and try again" }
                ?? "conflict: the document doesn't exist"
        default:
            refusal.reason.map { "\(refusal.error) (\($0))" } ?? refusal.error
        }
    }
}
