// DocumentsService.swift

import Foundation

/// `documents/1` (issue 0182): a store of JSON documents in named collections that paired devices
/// (`/v1/connect`) and local clients (`BelfryLocalPaths.documents`) read and write. Belfry checks a
/// document only for being JSON and for size; it never reads or logs its contents.
///
/// Open `{service: "documents", version: 1, topic: "store"}` (no params) for requests only, or
/// `topic: "collection"` with `DocumentCollectionParams` to also be pushed `DocumentChanges`
/// snapshots: one at once with the collection's current state, then one after each change (newest
/// wins, at most one a second). Both carry the same requests:
///
/// - `list` with `DocumentCollectionParams`: answers `DocumentList` (metadata and summaries, never
///   bodies). A collection never written lists empty at revision 0.
/// - `get` with `DocumentParams`: answers `Document`, or fails `notFound`.
/// - `put` with `DocumentPutParams`: answers `DocumentWriteResult`.
/// - `delete` with `DocumentDeleteParams`: answers `DocumentWriteResult` with `deleted`.
///
/// Writes are conditional: `ifAbsent` (create) or `ifRevision` (the revision the client last
/// read). A stale write fails `DataErrorCode.conflict` with the document's current `revision`
/// (absent when it doesn't exist) and a `DataErrorReason` of `exists`, `changed`, `absent` or
/// `duplicateId`, and changes nothing. Ids are found in any letter case and answered in the stored
/// spelling; a create whose id differs from a stored one only in case is `duplicateId` (issue 0232). A write whose `writeId` equals the one stored with the document (for a delete,
/// with its deletion) answers the original result again, so a write whose answer was lost can be
/// retried. A cap fails `limit` with the cap as its reason (`DocumentLimits`).
///
/// Revisions count up per collection: every write takes the next one, so a document's revision
/// is also the collection revision it was written at. Offered to devices with controlOwn.
public enum DocumentsService {
    public static let version = 1

    public enum Topic {
        /// Requests only; no snapshots.
        public static let store = "store"
        /// `DocumentCollectionParams`: pushes `DocumentChanges`, and carries requests.
        public static let collection = "collection"
    }

    public enum Request {
        public static let list = "list"
        public static let get = "get"
        public static let put = "put"
        public static let delete = "delete"
    }

    /// The longest collection name, document id and write id, in bytes.
    public static let maxNameBytes = 64

    /// A collection name: reverse-DNS, two or more dot-separated segments of `a-z`, `0-9` and
    /// `-`, each starting and ending with a letter or digit, at most `maxNameBytes` in all.
    public static func isValidCollection(_ name: String) -> Bool {
        guard (1...maxNameBytes).contains(name.utf8.count) else { return false }
        let segments = name.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count >= 2 else { return false }
        return segments.allSatisfy { segment in
            guard let first = segment.unicodeScalars.first, let last = segment.unicodeScalars.last else { return false }
            let edge: (Unicode.Scalar) -> Bool = { ("a"..."z").contains($0) || ("0"..."9").contains($0) }
            return edge(first) && edge(last)
                && segment.unicodeScalars.allSatisfy { edge($0) || $0 == "-" }
        }
    }

    /// A document id or write id: 1 to `maxNameBytes` of `A-Z a-z 0-9 - _`.
    public static func isValidID(_ id: String) -> Bool {
        (1...maxNameBytes).contains(id.utf8.count)
            && id.unicodeScalars.allSatisfy {
                ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "-" || $0 == "_"
            }
    }

    /// Nil when `text` is one JSON value nesting at most `DocumentLimits.depth` deep, else why
    /// not. The depth is checked on the bytes before anything parses them. Foundation's parser
    /// takes a trailing comma and a byte order mark, which other parsers refuse, so they are
    /// refused here first.
    public static func jsonProblem(_ text: String, depth: Int = DocumentLimits.standard.depth) -> String? {
        let bytes = Data(text.utf8)
        if JSONNesting.exceeds(bytes, depth: depth) { return "nests deeper than \(depth) levels" }
        guard !bytes.starts(with: [0xEF, 0xBB, 0xBF]), !hasTrailingComma(bytes),
              (try? JSONSerialization.jsonObject(with: bytes, options: [.fragmentsAllowed])) != nil else { return "isn't JSON" }
        return nil
    }

    /// Whether a `,` outside strings is followed, past whitespace, by `]` or `}`.
    static func hasTrailingComma(_ bytes: Data) -> Bool {
        var inString = false
        var escaped = false
        var afterComma = false
        for byte in bytes {
            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
                continue
            }
            switch byte {
            case UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\n"), UInt8(ascii: "\r"): continue
            case UInt8(ascii: "]"), UInt8(ascii: "}"): if afterComma { return true }
            case UInt8(ascii: "\""): inString = true
            default: break
            }
            afterComma = byte == UInt8(ascii: ",")
        }
        return false
    }
}

/// The caps of `documents/1`, the same on the device API and the local tier, stated in
/// `ServerInfo.documentLimits`. A write over one fails `limit` (local tier: 413 or 429) with the
/// cap's name as its reason (`DataErrorReason.documentSize` and the others).
public struct DocumentLimits: Codable, Sendable, Equatable {
    /// A summary's UTF-8 bytes.
    public var summaryBytes: Int
    /// A document's body plus summary, UTF-8 bytes (`documentSize`).
    public var documentBytes: Int
    /// Documents in one collection (`documentCount`).
    public var documentsPerCollection: Int
    /// Bodies plus summaries in one collection (`collectionSize`).
    public var collectionBytes: Int
    /// Collections on the server, empty ones included (`collectionCount`).
    public var collections: Int
    /// How deep a body or summary may nest arrays and objects.
    public var depth: Int

    public init(summaryBytes: Int, documentBytes: Int, documentsPerCollection: Int, collectionBytes: Int, collections: Int, depth: Int) {
        self.summaryBytes = summaryBytes
        self.documentBytes = documentBytes
        self.documentsPerCollection = documentsPerCollection
        self.collectionBytes = collectionBytes
        self.collections = collections
        self.depth = depth
    }

    public static let standard = DocumentLimits(summaryBytes: 512, documentBytes: 64 * 1024, documentsPerCollection: 256,
                                                collectionBytes: 4 * 1024 * 1024, collections: 32, depth: 32)
}

/// `list` params, and the `collection` topic's.
public struct DocumentCollectionParams: Codable, Sendable, Equatable {
    public var collection: String

    public init(collection: String) {
        self.collection = collection
    }
}

/// `get` params.
public struct DocumentParams: Codable, Sendable, Equatable {
    public var collection: String
    public var id: String

    public init(collection: String, id: String) {
        self.collection = collection
        self.id = id
    }
}

/// `put` params: exactly one of `ifRevision` and `ifAbsent: true`.
public struct DocumentPutParams: Codable, Sendable, Equatable {
    public var collection: String
    public var id: String
    /// The document, as a JSON string holding the original UTF-8 (`"{\"name\":\"Belfry\"}"`).
    public var body: String
    /// At most `DocumentLimits.summaryBytes` of JSON, also a string; listed by `list`.
    public var summary: String?
    public var ifRevision: UInt64?
    public var ifAbsent: Bool?
    /// The client's id for this write, kept with the document so a retry is answered as the first.
    public var writeId: String

    public init(collection: String, id: String, body: String, summary: String? = nil, ifRevision: UInt64? = nil,
                ifAbsent: Bool? = nil, writeId: String) {
        self.collection = collection
        self.id = id
        self.body = body
        self.summary = summary
        self.ifRevision = ifRevision
        self.ifAbsent = ifAbsent
        self.writeId = writeId
    }
}

/// `delete` params.
public struct DocumentDeleteParams: Codable, Sendable, Equatable {
    public var collection: String
    public var id: String
    public var ifRevision: UInt64
    public var writeId: String

    public init(collection: String, id: String, ifRevision: UInt64, writeId: String) {
        self.collection = collection
        self.id = id
        self.ifRevision = ifRevision
        self.writeId = writeId
    }
}

/// Who wrote a document: a paired device (`kind` `device`, its name and key hash) or a local
/// client (`kind` `local`, its `Belfry-Client` name). A label, never trust.
public struct DocumentWriter: Codable, Sendable, Hashable {
    public var kind: String
    public var name: String
    public var keyHash: String?

    public init(kind: String, name: String, keyHash: String? = nil) {
        self.kind = kind
        self.name = name
        self.keyHash = keyHash
    }

    public static let deviceKind = "device"
    public static let localKind = "local"

    public static func device(name: String, keyHash: String) -> DocumentWriter {
        DocumentWriter(kind: deviceKind, name: name, keyHash: keyHash)
    }

    public static func local(_ name: String) -> DocumentWriter {
        DocumentWriter(kind: localKind, name: name)
    }
}

/// One document in a `DocumentList`: everything but the body.
public struct DocumentMetadata: Codable, Sendable, Equatable {
    public var id: String
    public var revision: UInt64
    public var modifiedAt: Date
    public var modifiedBy: DocumentWriter
    public var summary: String?
    /// Body plus summary, UTF-8 bytes.
    public var bytes: Int

    public init(id: String, revision: UInt64, modifiedAt: Date, modifiedBy: DocumentWriter, summary: String?, bytes: Int) {
        self.id = id
        self.revision = revision
        self.modifiedAt = modifiedAt
        self.modifiedBy = modifiedBy
        self.summary = summary
        self.bytes = bytes
    }
}

/// The answer to `list`, documents by id.
public struct DocumentList: Codable, Sendable, Equatable {
    public var collection: String
    public var collectionRevision: UInt64
    public var documents: [DocumentMetadata]

    public init(collection: String, collectionRevision: UInt64, documents: [DocumentMetadata]) {
        self.collection = collection
        self.collectionRevision = collectionRevision
        self.documents = documents
    }
}

/// The answer to `get`.
public struct Document: Codable, Sendable, Equatable {
    public var collection: String
    public var id: String
    public var revision: UInt64
    public var collectionRevision: UInt64
    public var modifiedAt: Date
    public var modifiedBy: DocumentWriter
    public var summary: String?
    /// The JSON as it was put, in a string.
    public var body: String

    public init(collection: String, id: String, revision: UInt64, collectionRevision: UInt64, modifiedAt: Date,
                modifiedBy: DocumentWriter, summary: String?, body: String) {
        self.collection = collection
        self.id = id
        self.revision = revision
        self.collectionRevision = collectionRevision
        self.modifiedAt = modifiedAt
        self.modifiedBy = modifiedBy
        self.summary = summary
        self.body = body
    }
}

/// The answer to `put` and `delete`, and to a retry of either.
public struct DocumentWriteResult: Codable, Sendable, Equatable {
    public var collection: String
    public var id: String
    /// The document's new revision (for a delete, the revision of the deletion).
    public var revision: UInt64
    /// The collection's revision right after this write.
    public var collectionRevision: UInt64
    public var deleted: Bool
    public var modifiedAt: Date

    public init(collection: String, id: String, revision: UInt64, collectionRevision: UInt64, deleted: Bool, modifiedAt: Date) {
        self.collection = collection
        self.id = id
        self.revision = revision
        self.collectionRevision = collectionRevision
        self.deleted = deleted
        self.modifiedAt = modifiedAt
    }
}

/// One entry of `DocumentChanges`.
public struct DocumentChange: Codable, Sendable, Equatable {
    public var id: String
    public var revision: UInt64
    public var deleted: Bool

    public init(id: String, revision: UInt64, deleted: Bool = false) {
        self.id = id
        self.revision = revision
        self.deleted = deleted
    }
}

/// A `collection` topic snapshot: every document's current revision and the recent deletions,
/// by id, so a snapshot that replaces an unsent one loses nothing. A client gets each document
/// whose revision differs from the one it holds and drops the deleted ones (and any it holds that
/// aren't listed). Deletions are kept for the last `DocumentLimits.documentsPerCollection`.
public struct DocumentChanges: Codable, Sendable, Equatable {
    public var collection: String
    public var collectionRevision: UInt64
    public var changes: [DocumentChange]

    public init(collection: String, collectionRevision: UInt64, changes: [DocumentChange]) {
        self.collection = collection
        self.collectionRevision = collectionRevision
        self.changes = changes
    }
}

/// A refused document request on the local tier (`BelfryLocalPaths.documents`), and the error
/// `LocalTierClient`'s document calls throw for it. An `ErrorBody` with `revision`: 409
/// `conflict` with the current revision (absent when the document doesn't exist) and `reason`
/// `exists`, `changed`, `absent` or `duplicateId`; 413 `too_large` (`documentSize`) and 429 `limit_reached`
/// (`documentCount`, `collectionSize`, `collectionCount`) with the cap as `reason`; 400
/// `invalid_request`; 404 `not_found` for a missing document.
public struct DocumentRefusal: Codable, Sendable, Equatable, Error, CustomStringConvertible {
    public var error: String
    public var code: String
    public var reason: String?
    public var revision: UInt64?

    public init(error: String, code: String, reason: String? = nil, revision: UInt64? = nil) {
        self.error = error
        self.code = code
        self.reason = reason
        self.revision = revision
    }

    public var description: String { error }
}

/// The body of `PUT /v1/local/documents/{collection}/{id}`: `DocumentPutParams` without the names.
public struct LocalDocumentPut: Codable, Sendable, Equatable {
    public var body: String
    public var summary: String?
    public var ifRevision: UInt64?
    public var ifAbsent: Bool?
    public var writeId: String

    public init(body: String, summary: String? = nil, ifRevision: UInt64? = nil, ifAbsent: Bool? = nil, writeId: String) {
        self.body = body
        self.summary = summary
        self.ifRevision = ifRevision
        self.ifAbsent = ifAbsent
        self.writeId = writeId
    }

    public func params(collection: String, id: String) -> DocumentPutParams {
        DocumentPutParams(collection: collection, id: id, body: body, summary: summary, ifRevision: ifRevision,
                          ifAbsent: ifAbsent, writeId: writeId)
    }
}
