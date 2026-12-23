// DocumentStore.swift

import BelfryProtocol
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation
#if canImport(os)
import os
#endif

/// Why the document store refused or failed a request (issue 0182), as a `DataError` on the
/// device API and a `DocumentRefusal` on the local tier.
public enum DocumentStoreError: Error, Sendable, Equatable {
    case invalid(String)
    case notFound(String)
    /// `reason` is `DataErrorReason.exists`, `changed`, `absent` or `duplicateId`; `revision` the document's now.
    case conflict(reason: String, revision: UInt64?)
    /// `cap` is `DataErrorReason.documentSize`, `documentCount`, `collectionSize` or `collectionCount`.
    case limit(cap: String, message: String)
    /// The collection's file couldn't be written; nothing changed.
    case failed(String)

    public var message: String {
        switch self {
        case .invalid(let why), .failed(let why), .limit(_, let why): why
        case .notFound(let what): "no document \(what)"
        case .conflict(let reason, let revision):
            switch reason {
            case DataErrorReason.exists: "the document already exists, at revision \(revision ?? 0)"
            case DataErrorReason.absent: "the document doesn't exist"
            case DataErrorReason.duplicateId:
                "a document whose id differs only in letter case already exists, at revision \(revision ?? 0); write to that one"
            default: "the document changed; it is at revision \(revision ?? 0)"
            }
        }
    }

    public var dataError: DataError {
        switch self {
        case .invalid: DataError(code: .badParams, message: message)
        case .notFound: DataError(code: .notFound, message: message)
        case .conflict(let reason, let revision): DataError(code: .conflict, message: message, reason: reason, revision: revision)
        case .limit(let cap, _): DataError(code: .limit, message: message, reason: cap)
        case .failed: DataError(code: .failed, message: message)
        }
    }

    /// The local tier's status and body.
    public var refusal: (status: Int, body: DocumentRefusal) {
        switch self {
        case .invalid: (400, DocumentRefusal(error: message, code: BelfryErrorCode.invalidRequest))
        case .notFound: (404, DocumentRefusal(error: message, code: BelfryErrorCode.notFound))
        case .conflict(let reason, let revision):
            (409, DocumentRefusal(error: message, code: BelfryErrorCode.conflict, reason: reason, revision: revision))
        case .limit(let cap, _):
            cap == DataErrorReason.documentSize
                ? (413, DocumentRefusal(error: message, code: BelfryErrorCode.tooLarge, reason: cap))
                : (429, DocumentRefusal(error: message, code: BelfryErrorCode.limitReached, reason: cap))
        case .failed: (500, DocumentRefusal(error: message, code: BelfryErrorCode.internal))
        }
    }
}

/// Checks a put to one collection beyond JSON and size (issue 0184: the core of `belfry.projects`):
/// nil to take it, else why not, which refuses it as `invalid`. It sees the body and summary, so
/// it must never log them.
public typealias DocumentCheck = @Sendable (DocumentPutParams) -> String?

/// The document store behind `documents/1` and the local tier's document routes (issue 0182):
/// one instance per server process, shared by both, so writes are ordered and every change reaches
/// the subscribers of either. Each collection is one JSON file in `folder` (0700), mode 0600,
/// replaced atomically after every write and read at start, so restarts and hand-offs keep it. A
/// file that can't be read is moved aside (`<name>.unreadable-<time>`) and logged.
///
/// Contents are never logged: a log line names the collection, id, revision, sizes and outcome.
///
/// Ids are found in any letter case (issue 0232): a read, update or delete reaches the document
/// under its stored spelling, which every answer and change event carries, and a create whose id
/// differs from a stored one only in case is refused (`duplicateId`).
public actor DocumentStore {
    public nonisolated let limits: DocumentLimits
    /// Nil keeps everything in memory (tests).
    public nonisolated let folder: URL?
    private var collections: [String: StoredCollection] = [:]
    private var observers: [String: [UUID: AsyncThrowingStream<Data, any Error>.Continuation]] = [:]
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void
    private let checks: [String: DocumentCheck]

    static let formatVersion = 1
    static let fileExtension = "json"

    /// The checks Belfry's own collections take: `belfry.projects` holds `BelfryProject`s (0184).
    public static let standardChecks: [String: DocumentCheck] = [BelfryProject.collection: { BelfryProject.check($0) }]

    /// `now` is kept to whole seconds, as it is sent and stored. `checks` are by collection.
    public init(folder: URL?, limits: DocumentLimits = .standard, now: @escaping @Sendable () -> Date = { Date() },
                log: (@Sendable (String) -> Void)? = nil, checks: [String: DocumentCheck] = [:]) throws {
        self.checks = checks
        let log = log ?? { line in Self.logger.notice("\(line, privacy: .public)") }
        self.folder = folder
        self.limits = limits
        self.now = { Date(timeIntervalSince1970: now().timeIntervalSince1970.rounded(.down)) }
        self.log = log
        if let folder { collections = try Self.load(folder, limits: limits, log: log) }
    }

    // MARK: - Reads

    public func list(_ collection: String) throws(DocumentStoreError) -> DocumentList {
        try Self.checkCollection(collection)
        let stored = collections[collection]
        let documents = (stored?.documents ?? [:]).sorted { $0.key < $1.key }.map { id, document in
            DocumentMetadata(id: id, revision: document.revision, modifiedAt: document.modifiedAt, modifiedBy: document.modifiedBy,
                             summary: document.summary, bytes: document.bytes)
        }
        return DocumentList(collection: collection, collectionRevision: stored?.revision ?? 0, documents: documents)
    }

    public func get(_ collection: String, _ id: String) throws(DocumentStoreError) -> Document {
        try Self.checkCollection(collection)
        try Self.checkID(id)
        guard let stored = collections[collection], let id = stored.documentID(id), let document = stored.documents[id] else {
            throw .notFound("\(collection)/\(id)")
        }
        return Document(collection: collection, id: id, revision: document.revision, collectionRevision: stored.revision,
                        modifiedAt: document.modifiedAt, modifiedBy: document.modifiedBy, summary: document.summary,
                        body: document.body)
    }

    /// Every document's revision and the kept deletions, by id.
    public func changes(_ collection: String) -> DocumentChanges {
        let stored = collections[collection]
        var changes = (stored?.documents ?? [:]).map { DocumentChange(id: $0.key, revision: $0.value.revision) }
        changes += (stored?.deleted ?? [:]).map { DocumentChange(id: $0.key, revision: $0.value.revision, deleted: true) }
        return DocumentChanges(collection: collection, collectionRevision: stored?.revision ?? 0,
                               changes: changes.sorted { $0.id < $1.id })
    }

    /// Collections held, empty ones included.
    public var collectionNames: [String] { collections.keys.sorted() }

    // MARK: - Writes

    public func put(_ params: DocumentPutParams, by writer: DocumentWriter) throws(DocumentStoreError) -> DocumentWriteResult {
        let collection = params.collection
        var id = params.id
        try Self.checkCollection(collection)
        try Self.checkID(id)
        try Self.checkWriteID(params.writeId)
        guard (params.ifAbsent == true) != (params.ifRevision != nil), params.ifAbsent != false else {
            throw .invalid("a put names exactly one of ifRevision and ifAbsent: true")
        }
        var stored = collections[collection] ?? StoredCollection(collection: collection)
        let storedID = stored.documentID(id)
        let existing = storedID.flatMap { stored.documents[$0] }
        if let existing, let storedID, existing.writeId == params.writeId {
            report("put", collection, storedID, "retried, revision \(existing.revision)")
            return result(collection, storedID, existing.revision, existing.modifiedAt, deleted: false)
        }
        let bytes = params.body.utf8.count + (params.summary?.utf8.count ?? 0)
        if let summary = params.summary {
            guard summary.utf8.count <= limits.summaryBytes else {
                throw refuse("put", collection, id, .invalid("a summary is at most \(limits.summaryBytes) bytes"))
            }
            if let problem = DocumentsService.jsonProblem(summary, depth: limits.depth) {
                throw refuse("put", collection, id, .invalid("the summary \(problem)"))
            }
        }
        guard bytes <= limits.documentBytes else {
            throw refuse("put", collection, id, .limit(cap: DataErrorReason.documentSize,
                                                       message: "a document's body and summary are at most \(limits.documentBytes) bytes; this one is \(bytes)"))
        }
        if let problem = DocumentsService.jsonProblem(params.body, depth: limits.depth) {
            throw refuse("put", collection, id, .invalid("the body \(problem)"))
        }
        if let check = checks[collection], let problem = check(params) {
            throw refuse("put", collection, id, .invalid(problem))
        }
        if params.ifAbsent == true, let existing {
            let reason = storedID == id ? DataErrorReason.exists : DataErrorReason.duplicateId
            throw refuse("put", collection, id, .conflict(reason: reason, revision: existing.revision))
        }
        if let expected = params.ifRevision {
            guard let existing else { throw refuse("put", collection, id, .conflict(reason: DataErrorReason.absent, revision: nil)) }
            guard existing.revision == expected else {
                throw refuse("put", collection, id, .conflict(reason: DataErrorReason.changed, revision: existing.revision))
            }
        }
        if collections[collection] == nil, collections.count >= limits.collections {
            throw refuse("put", collection, id, .limit(cap: DataErrorReason.collectionCount,
                                                       message: "the server holds \(limits.collections) collections, as many as it may"))
        }
        if existing == nil, stored.documents.count >= limits.documentsPerCollection {
            throw refuse("put", collection, id, .limit(cap: DataErrorReason.documentCount,
                                                       message: "a collection holds at most \(limits.documentsPerCollection) documents"))
        }
        let total = stored.bytes - (existing?.bytes ?? 0) + bytes
        guard total <= limits.collectionBytes else {
            throw refuse("put", collection, id, .limit(cap: DataErrorReason.collectionSize,
                                                       message: "a collection holds at most \(limits.collectionBytes) bytes of documents"))
        }
        id = storedID ?? id
        let modifiedAt = now()
        stored.revision += 1
        stored.documents[id] = StoredDocument(revision: stored.revision, modifiedAt: modifiedAt, modifiedBy: writer,
                                              summary: params.summary, body: params.body, writeId: params.writeId)
        stored.deleted[id] = nil
        try commit(stored, "put", id)
        report("put", collection, id, "revision \(stored.revision), \(bytes) bytes, \(stored.documents.count) documents")
        return result(collection, id, stored.revision, modifiedAt, deleted: false)
    }

    public func delete(_ params: DocumentDeleteParams, by writer: DocumentWriter) throws(DocumentStoreError) -> DocumentWriteResult {
        let collection = params.collection
        var id = params.id
        try Self.checkCollection(collection)
        try Self.checkID(id)
        try Self.checkWriteID(params.writeId)
        guard var stored = collections[collection], let storedID = stored.documentID(id), let existing = stored.documents[storedID] else {
            if let deletedID = collections[collection]?.deletedID(id), let tombstone = collections[collection]?.deleted[deletedID],
               tombstone.writeId == params.writeId {
                report("delete", collection, deletedID, "retried, revision \(tombstone.revision)")
                return result(collection, deletedID, tombstone.revision, tombstone.modifiedAt, deleted: true)
            }
            throw refuse("delete", collection, id, .conflict(reason: DataErrorReason.absent, revision: nil))
        }
        id = storedID
        guard existing.revision == params.ifRevision else {
            throw refuse("delete", collection, id, .conflict(reason: DataErrorReason.changed, revision: existing.revision))
        }
        let modifiedAt = now()
        stored.revision += 1
        stored.documents[id] = nil
        stored.deleted[id] = StoredTombstone(revision: stored.revision, modifiedAt: modifiedAt, modifiedBy: writer, writeId: params.writeId)
        if stored.deleted.count > limits.documentsPerCollection,
           let oldest = stored.deleted.min(by: { $0.value.revision < $1.value.revision }) {
            stored.deleted[oldest.key] = nil
        }
        try commit(stored, "delete", id)
        report("delete", collection, id, "revision \(stored.revision), \(stored.documents.count) documents")
        return result(collection, id, stored.revision, modifiedAt, deleted: true)
    }

    private func result(_ collection: String, _ id: String, _ revision: UInt64, _ modifiedAt: Date, deleted: Bool) -> DocumentWriteResult {
        DocumentWriteResult(collection: collection, id: id, revision: revision, collectionRevision: revision, deleted: deleted,
                            modifiedAt: modifiedAt)
    }

    /// Writes `stored` to its file, then makes it current and tells its observers. A failed write
    /// changes nothing.
    private func commit(_ stored: StoredCollection, _ operation: String, _ id: String) throws(DocumentStoreError) {
        if let folder {
            do {
                try Self.write(stored, to: folder)
            } catch {
                throw refuse(operation, stored.collection, id, .failed("the document store couldn't be saved"),
                             detail: " (\(error))")
            }
        }
        collections[stored.collection] = stored
        notify(stored.collection)
    }

    // MARK: - Change events

    /// `DocumentChanges` as JSON: the current state at once, then after every change, until the
    /// stream is cancelled. Newer replaces older when the reader falls behind.
    public nonisolated func updates(_ collection: String) -> AsyncThrowingStream<Data, any Error> {
        let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        let registration = Task { await self.observe(collection, id, continuation) }
        continuation.onTermination = { _ in
            registration.cancel()
            Task { await self.unobserve(collection, id) }
        }
        return stream
    }

    private func observe(_ collection: String, _ id: UUID, _ continuation: AsyncThrowingStream<Data, any Error>.Continuation) {
        guard !Task.isCancelled else { return }
        observers[collection, default: [:]][id] = continuation
        if let json = try? BelfryJSON.encoder().encode(changes(collection)) { continuation.yield(json) }
    }

    private func unobserve(_ collection: String, _ id: UUID) {
        observers[collection]?[id] = nil
        if observers[collection]?.isEmpty == true { observers[collection] = nil }
    }

    /// Live change streams, for tests.
    var observerCount: Int { observers.values.reduce(0) { $0 + $1.count } }

    private func notify(_ collection: String) {
        guard let watching = observers[collection], !watching.isEmpty,
              let json = try? BelfryJSON.encoder().encode(changes(collection)) else { return }
        for continuation in watching.values { continuation.yield(json) }
    }

    // MARK: - Checks and logging

    static func checkCollection(_ collection: String) throws(DocumentStoreError) {
        guard DocumentsService.isValidCollection(collection) else {
            throw .invalid("a collection is reverse-DNS: lowercase dot-separated segments of a-z, 0-9 and -, at most \(DocumentsService.maxNameBytes) bytes")
        }
    }

    static func checkID(_ id: String) throws(DocumentStoreError) {
        guard DocumentsService.isValidID(id) else {
            throw .invalid("a document id is 1 to \(DocumentsService.maxNameBytes) of A-Z a-z 0-9 - _")
        }
    }

    static func checkWriteID(_ id: String) throws(DocumentStoreError) {
        guard DocumentsService.isValidID(id) else {
            throw .invalid("a writeId is 1 to \(DocumentsService.maxNameBytes) of A-Z a-z 0-9 - _")
        }
    }

    private func report(_ operation: String, _ collection: String, _ id: String, _ outcome: String) {
        log("documents: \(operation) \(collection)/\(id): \(outcome)")
    }

    private func refuse(_ operation: String, _ collection: String, _ id: String, _ error: DocumentStoreError,
                        detail: String = "") -> DocumentStoreError {
        let outcome: String = switch error {
        case .invalid: "invalid"
        case .notFound: "not found"
        case .conflict(let reason, let revision): "conflict (\(reason), revision \(revision.map(String.init) ?? "none"))"
        case .limit(let cap, _): "limit (\(cap))"
        case .failed: "failed" + detail
        }
        report(operation, collection, id, "refused: " + outcome)
        return error
    }

    static var logger: Logger { BelfryLogging.logger("Documents") }

    // MARK: - Files

    static func fileName(_ collection: String) -> String { "\(collection).\(fileExtension)" }

    /// Creates `folder` (0700) when missing and reads every collection file in it.
    static func load(_ folder: URL, limits: DocumentLimits, log: @Sendable (String) -> Void) throws -> [String: StoredCollection] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        var collections: [String: StoredCollection] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() where name.hasSuffix("." + fileExtension) {
            let collection = String(name.dropLast(fileExtension.count + 1))
            guard DocumentsService.isValidCollection(collection) else { continue }
            let url = folder.appendingPathComponent(name)
            if let stored = read(url, collection: collection, limits: limits) {
                collections[collection] = stored
                log("documents: loaded \(collection): revision \(stored.revision), \(stored.documents.count) documents, \(stored.bytes) bytes")
            } else {
                let aside = "\(collection).unreadable-\(Int(Date().timeIntervalSince1970))"
                try FileManager.default.moveItem(at: url, to: folder.appendingPathComponent(aside))
                log("documents: \(collection) unreadable; moved aside to \(aside)")
            }
        }
        return collections
    }

    private static func read(_ url: URL, collection: String, limits: DocumentLimits) -> StoredCollection? {
        guard let data = try? Data(contentsOf: url), !JSONNesting.exceeds(data, depth: limits.depth),
              let stored = try? BelfryJSON.decoder().decode(StoredCollection.self, from: data),
              stored.formatVersion == formatVersion, stored.collection == collection,
              stored.revision < UInt64(Int64.max) else { return nil }
        return stored
    }

    /// A new file (0600) beside the old, renamed over it.
    static func write(_ stored: StoredCollection, to folder: URL) throws {
        let data = try BelfryJSON.encoder().encode(stored)
        let final = folder.appendingPathComponent(fileName(stored.collection)).path
        let temporary = folder.appendingPathComponent(".\(fileName(stored.collection)).\(UUID().uuidString)").path
        guard FileManager.default.createFile(atPath: temporary, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(temporary, final) == 0 else {
            let code = errno
            try? FileManager.default.removeItem(atPath: temporary)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}

/// One collection's file.
struct StoredCollection: Codable, Sendable {
    var formatVersion = DocumentStore.formatVersion
    var collection: String
    var revision: UInt64 = 0
    var documents: [String: StoredDocument] = [:]
    /// The last deletions, for change events and retried deletes.
    var deleted: [String: StoredTombstone] = [:]

    init(collection: String) {
        self.collection = collection
    }

    var bytes: Int { documents.values.reduce(0) { $0 + $1.bytes } }

    /// The stored spelling of `id` in any letter case (issue 0232). A file from before 0232 may hold
    /// several spellings of one id; `id` itself wins, then the first in code-point order (uppercase
    /// before lowercase). Not the oldest: the store keeps no creation time, and the lowest revision
    /// would move to the other spelling after each update.
    func documentID(_ id: String) -> String? { Self.spelling(of: id, in: documents) }

    func deletedID(_ id: String) -> String? { Self.spelling(of: id, in: deleted) }

    private static func spelling<Value>(of id: String, in stored: [String: Value]) -> String? {
        if stored[id] != nil { return id }
        let folded = id.lowercased()
        return stored.keys.filter { $0.lowercased() == folded }.min()
    }
}

struct StoredDocument: Codable, Sendable {
    var revision: UInt64
    var modifiedAt: Date
    var modifiedBy: DocumentWriter
    var summary: String?
    var body: String
    var writeId: String

    var bytes: Int { body.utf8.count + (summary?.utf8.count ?? 0) }
}

struct StoredTombstone: Codable, Sendable {
    var revision: UInt64
    var modifiedAt: Date
    var modifiedBy: DocumentWriter
    var writeId: String
}
