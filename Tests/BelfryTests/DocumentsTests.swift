// DocumentsTests.swift

@testable import BelfryCLIKit
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation
import Synchronization
import Testing

/// A store folder in a fresh temporary folder, removed at the end.
final class DocumentFolder: Sendable {
    let root: URL
    var url: URL { root.appendingPathComponent("documents") }

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("belfry-documents-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func mode(_ name: String? = nil) throws -> Int? {
        let path = name.map { url.appendingPathComponent($0).path } ?? url.path
        return try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
    }
}

/// Log lines a store writes, for checking that no contents reach them.
final class DocumentLogLines: Sendable {
    let lines = Mutex<[String]>([])
    var log: @Sendable (String) -> Void { { line in self.lines.withLock { $0.append(line) } } }
    var all: [String] { lines.withLock { $0 } }
}

let projects = "belfry.projects"
let documentLaptop = DocumentWriter.device(name: "book", keyHash: String(repeating: "ab", count: 32))

func documentPut(_ id: String, _ body: String, summary: String? = nil, ifRevision: UInt64? = nil, ifAbsent: Bool? = nil,
         writeId: String = UUID().uuidString, collection: String = projects) -> DocumentPutParams {
    DocumentPutParams(collection: collection, id: id, body: body, summary: summary, ifRevision: ifRevision, ifAbsent: ifAbsent,
                      writeId: writeId)
}

func storeError(_ body: () async throws -> Void) async -> DocumentStoreError? {
    do {
        try await body()
    } catch let error as DocumentStoreError {
        return error
    } catch {
        Issue.record("unexpected \(error)")
    }
    return nil
}

@Suite(.timeLimit(.minutes(1))) struct DocumentStoreTests {
    let fixed = Date(timeIntervalSince1970: 1_800_000_000)

    func store(_ limits: DocumentLimits = .standard, log: DocumentLogLines? = nil) throws -> DocumentStore {
        let fixed = self.fixed
        return try DocumentStore(folder: nil, limits: limits, now: { fixed }, log: log.map(\.log) ?? { @Sendable _ in })
    }

    @Test func namesFollowTheRules() {
        for good in ["belfry.projects", "com.example.a-b", "a.b", "x1.y2.z3"] { #expect(DocumentsService.isValidCollection(good)) }
        for bad in ["projects", "Belfry.projects", "belfry..projects", ".belfry.projects", "belfry.projects.", "belfry.-x",
                    "belfry.x-", "belfry/projects", "b.\(String(repeating: "a", count: 63))", "belfry.pröjects"] {
            #expect(!DocumentsService.isValidCollection(bad), "\(bad)")
        }
        for good in ["p1", "A_b-9", String(repeating: "a", count: 64)] { #expect(DocumentsService.isValidID(good)) }
        for bad in ["", "a.b", "a/b", "a b", String(repeating: "a", count: 65)] { #expect(!DocumentsService.isValidID(bad)) }
    }

    @Test func conditionalCreateUpdateAndDelete() async throws {
        let store = try store()
        #expect(try await store.list(projects) == DocumentList(collection: projects, collectionRevision: 0, documents: []))
        let created = try await store.put(documentPut("p1", #"{"name":"Belfry"}"#, summary: #"{"name":"Belfry"}"#, ifAbsent: true), by: documentLaptop)
        #expect(created == DocumentWriteResult(collection: projects, id: "p1", revision: 1, collectionRevision: 1, deleted: false,
                                               modifiedAt: fixed))
        let other = try await store.put(documentPut("p2", "[1,2]", ifAbsent: true), by: .local("batty"))
        #expect(other.revision == 2)
        let updated = try await store.put(documentPut("p1", #"{"name":"Belfry 2"}"#, ifRevision: 1), by: .local("batty"))
        #expect(updated.revision == 3 && updated.collectionRevision == 3)

        let document = try await store.get(projects, "p1")
        #expect(document.body == #"{"name":"Belfry 2"}"# && document.summary == nil && document.revision == 3)
        #expect(document.modifiedBy == .local("batty") && document.collectionRevision == 3)
        let list = try await store.list(projects)
        #expect(list.collectionRevision == 3)
        #expect(list.documents.map(\.id) == ["p1", "p2"] && list.documents.map(\.revision) == [3, 2])
        #expect(list.documents[1].bytes == 5 && list.documents[1].modifiedBy == .local("batty"))

        let deleted = try await store.delete(DocumentDeleteParams(collection: projects, id: "p2", ifRevision: 2, writeId: "d1"), by: documentLaptop)
        #expect(deleted.deleted && deleted.revision == 4)
        #expect(await storeError { _ = try await store.get(projects, "p2") } == .notFound("belfry.projects/p2"))
        #expect(try await store.list(projects).documents.map(\.id) == ["p1"])
        #expect(await store.changes(projects) == DocumentChanges(collection: projects, collectionRevision: 4,
                                                                 changes: [DocumentChange(id: "p1", revision: 3),
                                                                           DocumentChange(id: "p2", revision: 4, deleted: true)]))
        // A deleted id can be created again.
        #expect(try await store.put(documentPut("p2", "{}", ifAbsent: true), by: documentLaptop).revision == 5)
        #expect(await store.changes(projects).changes.allSatisfy { !$0.deleted })
    }

    @Test func aConflictChangesNothingAndReportsTheCurrentRevision() async throws {
        let store = try store()
        _ = try await store.put(documentPut("p1", #"{"v":1}"#, ifAbsent: true), by: documentLaptop)
        _ = try await store.put(documentPut("p1", #"{"v":2}"#, ifRevision: 1), by: documentLaptop)
        let before = try await store.list(projects)

        #expect(await storeError { _ = try await store.put(documentPut("p1", #"{"v":3}"#, ifAbsent: true), by: documentLaptop) }
            == .conflict(reason: DataErrorReason.exists, revision: 2))
        #expect(await storeError { _ = try await store.put(documentPut("p1", #"{"v":3}"#, ifRevision: 1), by: documentLaptop) }
            == .conflict(reason: DataErrorReason.changed, revision: 2))
        #expect(await storeError { _ = try await store.put(documentPut("p9", #"{"v":3}"#, ifRevision: 1), by: documentLaptop) }
            == .conflict(reason: DataErrorReason.absent, revision: nil))
        #expect(await storeError {
            _ = try await store.delete(DocumentDeleteParams(collection: projects, id: "p1", ifRevision: 1, writeId: "d"), by: documentLaptop)
        } == .conflict(reason: DataErrorReason.changed, revision: 2))
        #expect(await storeError {
            _ = try await store.delete(DocumentDeleteParams(collection: projects, id: "p9", ifRevision: 1, writeId: "d"), by: documentLaptop)
        } == .conflict(reason: DataErrorReason.absent, revision: nil))

        #expect(try await store.list(projects) == before)
        #expect(try await store.get(projects, "p1").body == #"{"v":2}"#)
        let error = DocumentStoreError.conflict(reason: DataErrorReason.changed, revision: 2)
        #expect(error.dataError == DataError(code: .conflict, message: error.message, reason: "changed", revision: 2))
        #expect(error.refusal.status == 409 && error.refusal.body.code == BelfryErrorCode.conflict && error.refusal.body.revision == 2)
    }

    @Test func aRetriedWriteIDAnswersTheOriginalResult() async throws {
        let store = try store()
        let first = try await store.put(documentPut("p1", #"{"v":1}"#, ifAbsent: true, writeId: "w1"), by: documentLaptop)
        // The answer was lost; the same write again, which as a fresh write would conflict.
        #expect(try await store.put(documentPut("p1", #"{"v":1}"#, ifAbsent: true, writeId: "w1"), by: documentLaptop) == first)
        let second = try await store.put(documentPut("p1", #"{"v":2}"#, ifRevision: 1, writeId: "w2"), by: documentLaptop)
        #expect(try await store.put(documentPut("p1", #"{"v":2}"#, ifRevision: 1, writeId: "w2"), by: documentLaptop) == second)
        #expect(try await store.list(projects).collectionRevision == 2)
        // Only the last write's id is kept.
        #expect(await storeError { _ = try await store.put(documentPut("p1", #"{"v":1}"#, ifAbsent: true, writeId: "w1"), by: documentLaptop) }
            == .conflict(reason: DataErrorReason.exists, revision: 2))

        let delete = DocumentDeleteParams(collection: projects, id: "p1", ifRevision: 2, writeId: "w3")
        let deleted = try await store.delete(delete, by: documentLaptop)
        #expect(try await store.delete(delete, by: documentLaptop) == deleted)
        #expect(try await store.list(projects).collectionRevision == 3)
        #expect(await storeError {
            _ = try await store.delete(DocumentDeleteParams(collection: projects, id: "p1", ifRevision: 2, writeId: "w4"), by: documentLaptop)
        } == .conflict(reason: DataErrorReason.absent, revision: nil))
    }

    @Test func eachCapRefusesWithItsName() async throws {
        let limits = DocumentLimits(summaryBytes: 8, documentBytes: 40, documentsPerCollection: 2, collectionBytes: 65,
                                    collections: 2, depth: 4)
        let store = try store(limits)
        func cap(_ params: DocumentPutParams) async -> String? {
            if case .limit(let cap, _) = await storeError({ _ = try await store.put(params, by: documentLaptop) }) { return cap }
            return nil
        }
        let thirty = "\"" + String(repeating: "x", count: 28) + "\""
        #expect(await cap(documentPut("big", "\"" + String(repeating: "x", count: 39) + "\"", ifAbsent: true)) == DataErrorReason.documentSize)
        #expect(await cap(documentPut("big", thirty, summary: "\"0123456789\"", ifAbsent: true)) == nil)
        #expect(await cap(documentPut("big", "\"" + String(repeating: "x", count: 35) + "\"", summary: "123456", ifAbsent: true))
            == DataErrorReason.documentSize)
        _ = try await store.put(documentPut("a", thirty, ifAbsent: true), by: documentLaptop)
        #expect(await cap(documentPut("b", thirty + " ", summary: "1234567", ifAbsent: true)) == DataErrorReason.collectionSize)
        _ = try await store.put(documentPut("b", thirty, ifAbsent: true), by: documentLaptop)
        #expect(await cap(documentPut("c", "1", ifAbsent: true)) == DataErrorReason.documentCount)
        // Replacing a document counts its new size, not both.
        #expect(try await store.put(documentPut("b", thirty, ifRevision: 2), by: documentLaptop).revision == 3)
        _ = try await store.put(documentPut("a", "1", ifAbsent: true, collection: "com.example.two"), by: documentLaptop)
        #expect(await cap(documentPut("a", "1", ifAbsent: true, collection: "com.example.three")) == DataErrorReason.collectionCount)
        #expect(await store.collectionNames == [projects, "com.example.two"].sorted())

        let size = DocumentStoreError.limit(cap: DataErrorReason.documentSize, message: "m").refusal
        #expect(size.status == 413 && size.body.code == BelfryErrorCode.tooLarge && size.body.reason == "documentSize")
        let count = DocumentStoreError.limit(cap: DataErrorReason.documentCount, message: "m")
        #expect(count.refusal.status == 429 && count.refusal.body.code == BelfryErrorCode.limitReached)
        #expect(count.dataError == DataError(code: .limit, message: "m", reason: "documentCount"))
    }

    @Test func theStandardDocumentCapIsSixtyFourKibibytes() async throws {
        let store = try store()
        let body = "\"" + String(repeating: "x", count: 64 * 1024 - 2) + "\""
        #expect(try await store.put(documentPut("p1", body, ifAbsent: true), by: documentLaptop).revision == 1)
        if case .limit(let cap, _) = await storeError({ _ = try await store.put(documentPut("p2", body, summary: "1", ifAbsent: true), by: documentLaptop) }) {
            #expect(cap == DataErrorReason.documentSize)
        } else {
            Issue.record("a 64 KiB document plus a summary was taken")
        }
        let summary = "\"" + String(repeating: "s", count: 511) + "\""
        if case .invalid = await storeError({ _ = try await store.put(documentPut("p3", "1", summary: summary, ifAbsent: true), by: documentLaptop) }) {
        } else {
            Issue.record("a 513-byte summary was taken")
        }
    }

    @Test func bodiesAndSummariesMustBeJSONWithinTheDepthLimit() async throws {
        let store = try store()
        func refused(_ params: DocumentPutParams) async -> Bool {
            if case .invalid = await storeError({ _ = try await store.put(params, by: documentLaptop) }) { return true }
            return false
        }
        let deep = String(repeating: "[", count: 33) + String(repeating: "]", count: 33)
        let deepest = String(repeating: "[", count: 32) + String(repeating: "]", count: 32)
        #expect(await refused(documentPut("p1", deep, ifAbsent: true)))
        #expect(await refused(documentPut("p1", "1", summary: deep, ifAbsent: true)))
        #expect(await !refused(documentPut("p1", deepest, ifAbsent: true)))
        #expect(DocumentsService.jsonProblem(String(repeating: "[", count: 100_000)) == "nests deeper than 32 levels")
        for bad in ["{", "", "nope", "{\"a\":}", "[1,]", "{\"a\":1 ,\n}", "\u{FEFF}1", "1 2"] {
            #expect(await refused(documentPut("p2", bad, ifAbsent: true)), "\(bad)")
            #expect(await refused(documentPut("p2", "1", summary: bad, ifAbsent: true)), "summary \(bad)")
        }
        for good in ["1", "\"text\"", "null", " {\"a\": [true, false]} ", "[\",]\", \"\\\",}\"]"] { #expect(DocumentsService.jsonProblem(good) == nil) }
        // Neither or both conditions, and bad names, are refused before anything else.
        #expect(await refused(documentPut("p3", "1")))
        #expect(await refused(documentPut("p3", "1", ifRevision: 1, ifAbsent: true)))
        #expect(await refused(documentPut("p3", "1", ifAbsent: false)))
        #expect(await refused(documentPut("p 3", "1", ifAbsent: true)))
        #expect(await refused(documentPut("p3", "1", ifAbsent: true, writeId: "")))
        #expect(await refused(documentPut("p3", "1", ifAbsent: true, collection: "projects")))
        #expect(try await store.list(projects).collectionRevision == 1)
    }

    @Test func aCollectionsCheckRefusesWhatItRejects() async throws {
        let store = try DocumentStore(folder: nil, checks: [projects: { $0.body.contains("formatVersion") ? nil : "a Project needs formatVersion" }])
        #expect(await storeError { _ = try await store.put(documentPut("p1", "{}", ifAbsent: true), by: documentLaptop) }
            == .invalid("a Project needs formatVersion"))
        #expect(try await store.put(documentPut("p1", #"{"formatVersion":1}"#, ifAbsent: true), by: documentLaptop).revision == 1)
        #expect(try await store.put(documentPut("p1", "{}", ifAbsent: true, collection: "com.example.other"), by: documentLaptop).revision == 1)
    }

    @Test func changeEventsStartWithTheCurrentStateAndFollowEveryWrite() async throws {
        let store = try store()
        _ = try await store.put(documentPut("p1", "1", ifAbsent: true), by: documentLaptop)
        var updates = store.updates(projects).makeAsyncIterator()
        func next() async throws -> DocumentChanges {
            try BelfryJSON.decoder().decode(DocumentChanges.self, from: try #require(try await updates.next()))
        }
        #expect(try await next() == DocumentChanges(collection: projects, collectionRevision: 1, changes: [DocumentChange(id: "p1", revision: 1)]))
        _ = try await store.put(documentPut("p2", "2", ifAbsent: true), by: documentLaptop)
        #expect(try await next().changes == [DocumentChange(id: "p1", revision: 1), DocumentChange(id: "p2", revision: 2)])
        _ = try await store.delete(DocumentDeleteParams(collection: projects, id: "p1", ifRevision: 1, writeId: "d"), by: documentLaptop)
        let after = try await next()
        #expect(after.collectionRevision == 3 && after.changes.first == DocumentChange(id: "p1", revision: 3, deleted: true))
        // Another collection's writes don't reach it.
        _ = try await store.put(documentPut("x", "1", ifAbsent: true, collection: "com.example.other"), by: documentLaptop)
        _ = try await store.put(documentPut("p3", "3", ifAbsent: true), by: documentLaptop)
        #expect(try await next().collectionRevision == 4)
    }

    @Test func aCreateWhoseIDDiffersOnlyInCaseIsRefused() async throws {
        let store = try store()
        _ = try await store.put(documentPut("Abc", "1", ifAbsent: true), by: documentLaptop)
        let error = await storeError { _ = try await store.put(documentPut("abc", "2", ifAbsent: true), by: documentLaptop) }
        #expect(error == .conflict(reason: DataErrorReason.duplicateId, revision: 1))
        #expect(error?.dataError == DataError(code: .conflict, message: error?.message ?? "", reason: "duplicateId", revision: 1))
        #expect(error?.refusal.status == 409 && error?.refusal.body.code == BelfryErrorCode.conflict
            && error?.refusal.body.reason == "duplicateId")
        #expect(await storeError { _ = try await store.put(documentPut("Abc", "2", ifAbsent: true), by: documentLaptop) }
            == .conflict(reason: DataErrorReason.exists, revision: 1))
        _ = try await store.put(documentPut("abc", "3", ifAbsent: true, collection: "com.example.other"), by: documentLaptop)
        #expect(await storeError { _ = try await store.put(documentPut("ABC", "4", ifAbsent: true, collection: "com.example.other"), by: documentLaptop) }
            == .conflict(reason: DataErrorReason.duplicateId, revision: 1))
        #expect(try await store.list(projects).documents.map(\.id) == ["Abc"])
        #expect(try await store.get(projects, "Abc").body == "1")
    }

    @Test func readsUpdatesAndDeletesFindAnIDInAnyCase() async throws {
        let store = try store()
        _ = try await store.put(documentPut("Abc", "1", ifAbsent: true), by: documentLaptop)
        let read = try await store.get(projects, "aBC")
        #expect(read.id == "Abc" && read.body == "1")

        let updated = try await store.put(documentPut("abc", "2", ifRevision: 1, writeId: "w2"), by: documentLaptop)
        #expect(updated.id == "Abc" && updated.revision == 2)
        #expect(try await store.put(documentPut("ABC", "2", ifRevision: 1, writeId: "w2"), by: documentLaptop) == updated)
        #expect(await storeError { _ = try await store.put(documentPut("abc", "3", ifRevision: 1), by: documentLaptop) }
            == .conflict(reason: DataErrorReason.changed, revision: 2))
        #expect(try await store.list(projects).documents.map(\.id) == ["Abc"])
        #expect(try await store.get(projects, "abc").body == "2")

        let delete = DocumentDeleteParams(collection: projects, id: "ABC", ifRevision: 2, writeId: "d")
        let deleted = try await store.delete(delete, by: documentLaptop)
        #expect(deleted.id == "Abc" && deleted.deleted && deleted.revision == 3)
        #expect(try await store.delete(DocumentDeleteParams(collection: projects, id: "abc", ifRevision: 2, writeId: "d"), by: documentLaptop)
            == deleted)
        #expect(await storeError { _ = try await store.get(projects, "Abc") } == .notFound("belfry.projects/Abc"))
        #expect(try await store.list(projects).documents.isEmpty)
    }

    @Test func changeEventsCarryTheStoredSpelling() async throws {
        let store = try store()
        _ = try await store.put(documentPut("Abc", "1", ifAbsent: true), by: documentLaptop)
        var updates = store.updates(projects).makeAsyncIterator()
        func next() async throws -> DocumentChanges {
            try BelfryJSON.decoder().decode(DocumentChanges.self, from: try #require(try await updates.next()))
        }
        #expect(try await next().changes == [DocumentChange(id: "Abc", revision: 1)])
        _ = try await store.put(documentPut("abc", "2", ifRevision: 1), by: documentLaptop)
        #expect(try await next().changes == [DocumentChange(id: "Abc", revision: 2)])
        _ = try await store.delete(DocumentDeleteParams(collection: projects, id: "ABC", ifRevision: 2, writeId: "d"), by: documentLaptop)
        #expect(try await next().changes == [DocumentChange(id: "Abc", revision: 3, deleted: true)])
    }

    @Test func contentsNeverReachTheLog() async throws {
        let lines = DocumentLogLines()
        let store = try store(log: lines)
        let body = #"{"command":"s3cret-body"}"#
        _ = try await store.put(documentPut("p1", body, summary: #""s3cret-summary""#, ifAbsent: true, writeId: "w1"), by: documentLaptop)
        _ = try await store.put(documentPut("p1", body, summary: #""s3cret-summary""#, ifAbsent: true, writeId: "w1"), by: documentLaptop)
        _ = await storeError { _ = try await store.put(documentPut("p1", #"{"s3cret-conflict":1}"#, ifAbsent: true), by: documentLaptop) }
        _ = await storeError { _ = try await store.put(documentPut("p2", #"{"s3cret-bad":"#, ifAbsent: true), by: documentLaptop) }
        _ = try await store.delete(DocumentDeleteParams(collection: projects, id: "p1", ifRevision: 1, writeId: "d1"), by: documentLaptop)
        let logged = lines.all
        #expect(logged.count == 5)
        #expect(logged.allSatisfy { $0.hasPrefix("documents: ") && $0.contains("belfry.projects/") })
        #expect(logged.contains("documents: put belfry.projects/p1: revision 1, 41 bytes, 1 documents"))
        #expect(logged.contains("documents: put belfry.projects/p1: retried, revision 1"))
        #expect(logged.contains("documents: put belfry.projects/p1: refused: conflict (exists, revision 1)"))
        #expect(!logged.contains { $0.contains("s3cret") || $0.contains("command") })
    }
}

@Suite(.timeLimit(.minutes(1))) struct DocumentPersistenceTests {
    @Test func oneStoreWritesAndAnotherReadsAfterARestart() async throws {
        let folder = try DocumentFolder()
        let first = try DocumentStore(folder: folder.url)
        _ = try await first.put(documentPut("p1", #"{"name":"Belfry"}"#, summary: #"{"n":1}"#, ifAbsent: true, writeId: "w1"), by: documentLaptop)
        _ = try await first.put(documentPut("p2", "2", ifAbsent: true), by: .local("batty"))
        _ = try await first.delete(DocumentDeleteParams(collection: projects, id: "p2", ifRevision: 2, writeId: "d2"), by: documentLaptop)
        #expect(try folder.mode() == 0o700)
        #expect(try folder.mode("belfry.projects.json") == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.path) == ["belfry.projects.json"])

        let second = try DocumentStore(folder: folder.url)
        #expect(try await second.list(projects) == first.list(projects))
        #expect(try await second.get(projects, "p1") == first.get(projects, "p1"))
        #expect(await second.changes(projects) == first.changes(projects))
        // The kept write ids and deletions survive too.
        let retried = try await second.put(documentPut("p1", #"{"name":"Belfry"}"#, ifAbsent: true, writeId: "w1"), by: documentLaptop)
        #expect(retried.revision == 1)
        #expect(try await second.delete(DocumentDeleteParams(collection: projects, id: "p2", ifRevision: 2, writeId: "d2"), by: documentLaptop).revision == 3)
        #expect(try await second.put(documentPut("p3", "3", ifAbsent: true), by: documentLaptop).revision == 4)
        #expect(try await DocumentStore(folder: folder.url).list(projects).collectionRevision == 4)
    }

    @Test func aFileHoldingTwoSpellingsOfOneIDKeepsBoth() async throws {
        let folder = try DocumentFolder()
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        var stored = StoredCollection(collection: projects)
        stored.revision = 2
        let writer = DocumentWriter.local("batty"), at = Date(timeIntervalSince1970: 1_800_000_000)
        stored.documents["abc"] = StoredDocument(revision: 1, modifiedAt: at, modifiedBy: writer, body: "1", writeId: "w1")
        stored.documents["ABC"] = StoredDocument(revision: 2, modifiedAt: at, modifiedBy: writer, body: "2", writeId: "w2")
        try DocumentStore.write(stored, to: folder.url)

        let store = try DocumentStore(folder: folder.url)
        #expect(try await store.list(projects).documents.map(\.id) == ["ABC", "abc"])
        // The exact spelling first, then the first in code-point order.
        #expect(try await store.get(projects, "abc").body == "1")
        #expect(try await store.get(projects, "ABC").body == "2")
        let other = try await store.get(projects, "aBc")
        #expect(other.id == "ABC" && other.body == "2")
        #expect(await storeError { _ = try await store.put(documentPut("Abc", "3", ifAbsent: true), by: documentLaptop) }
            == .conflict(reason: DataErrorReason.duplicateId, revision: 2))
        let updated = try await store.put(documentPut("Abc", "3", ifRevision: 2), by: documentLaptop)
        #expect(updated.id == "ABC")
        #expect(try await store.get(projects, "abc").body == "1")
        _ = try await store.delete(DocumentDeleteParams(collection: projects, id: "abc", ifRevision: 1, writeId: "d"), by: documentLaptop)
        #expect(try await store.list(projects).documents.map(\.id) == ["ABC"])
    }

    @Test func anUnreadableOrTooDeepFileIsMovedAside() async throws {
        let folder = try DocumentFolder()
        let lines = DocumentLogLines()
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        try Data("{not json".utf8).write(to: folder.url.appendingPathComponent("com.example.bad.json"))
        let deep = String(repeating: "[", count: 40) + String(repeating: "]", count: 40)
        try Data((#"{"formatVersion":1,"collection":"com.example.deep","revision":1,"documents":{},"deleted":{},"x":"# + deep + "}").utf8)
            .write(to: folder.url.appendingPathComponent("com.example.deep.json"))
        try Data("ignored".utf8).write(to: folder.url.appendingPathComponent("notes.txt"))
        let store = try DocumentStore(folder: folder.url, log: lines.log)
        #expect(await store.collectionNames.isEmpty)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.url.path).sorted()
        #expect(names.count == 3 && names.contains("notes.txt"))
        #expect(names.filter { $0.hasPrefix("com.example.bad.unreadable-") || $0.hasPrefix("com.example.deep.unreadable-") }.count == 2)
        #expect(lines.all.count == 2 && lines.all.allSatisfy { $0.contains("unreadable; moved aside") })
        #expect(try folder.mode() == 0o700)
    }
}

@Suite(.timeLimit(.minutes(1))) struct DocumentLocalTierTests {
    @Test(arguments: CLITransport.allCases) func theCLIListsGetsPutsAndDeletes(_ transport: CLITransport) async throws {
        let store = try DocumentStore(folder: nil)
        let fixture = try await CLIFixture.make(transport, documents: store)
        let env = ["BELFRY_CLIENT": "batty"]

        let created = await fixture.run(["documents", "put", projects, "p1", "--if-absent", "--summary", #"{"name":"Belfry"}"#,
                                         "--write-id", "w1"], env: env, stdin: #"{"name":"Belfry","tabs":[]}"#)
        #expect(created.exitCode == .ok && created.stdout == "put belfry.projects/p1: revision 1\n", "\(created.stderr)")
        let again = await fixture.run(["documents", "put", projects, "p1", "--if-absent", "--write-id", "w1", "--json"], env: env,
                                       stdin: #"{"name":"Belfry","tabs":[]}"#)
        #expect(again.exitCode == .ok)
        #expect(try BelfryJSON.decoder().decode(DocumentWriteResult.self, from: Data(again.stdout.utf8)).revision == 1)

        let got = await fixture.run(["documents", "get", projects, "p1"])
        #expect(got.exitCode == .ok && got.stdout == "{\"name\":\"Belfry\",\"tabs\":[]}\n")
        let document = try BelfryJSON.decoder().decode(Document.self, from: Data(await fixture.run(["documents", "get", projects, "p1", "--json"]).stdout.utf8))
        #expect(document.modifiedBy == .local("batty") && document.summary == #"{"name":"Belfry"}"#)

        let listed = await fixture.run(["documents", "list", projects])
        #expect(listed.exitCode == .ok)
        #expect(listed.stdout.hasPrefix("belfry.projects at revision 1, 1 documents\nID\tREVISION\tMODIFIED\tBY\tBYTES\tSUMMARY\np1\t1\t"))
        #expect(listed.stdout.hasSuffix("\tbatty\t44\t{\"name\":\"Belfry\"}\n"))

        let stale = await fixture.run(["documents", "put", projects, "p1", "--if-revision", "7"], env: env, stdin: "{}")
        #expect(stale.exitCode == .failed && stale.stderr == "belfry: conflict: the document is at revision 1; get it and try again\n")
        let staleJSON = await fixture.run(["documents", "delete", projects, "p1", "--if-revision", "7", "--json"], env: env)
        #expect(staleJSON.exitCode == .failed)
        #expect(try BelfryJSON.decoder().decode(DocumentRefusal.self, from: Data(staleJSON.stdout.utf8))
            == DocumentRefusal(error: "the document changed; it is at revision 1", code: BelfryErrorCode.conflict, reason: "changed", revision: 1))

        let deleted = await fixture.run(["documents", "delete", projects, "p1", "--if-revision", "1"], env: env)
        #expect(deleted.exitCode == .ok && deleted.stdout == "deleted belfry.projects/p1: revision 2\n")
        let missing = await fixture.run(["documents", "get", projects, "p1"])
        #expect(missing.exitCode == .notFound && missing.stderr == "belfry: no document belfry.projects/p1\n")
        #expect(await fixture.run(["documents", "list", projects]).stdout == "belfry.projects at revision 2, 0 documents\n")

        let big = "\"" + String(repeating: "x", count: 64 * 1024) + "\""
        let tooBig = await fixture.run(["documents", "put", projects, "p2", "--if-absent"], env: env, stdin: big)
        #expect(tooBig.exitCode == .failed && tooBig.stderr.hasSuffix("(documentSize)\n"))

        for usage in [["documents"], ["documents", "list"], ["documents", "list", "Projects"], ["documents", "get", projects],
                      ["documents", "put", projects, "p3"], ["documents", "put", projects, "p3", "--if-absent", "--if-revision", "1"],
                      ["documents", "delete", projects, "p3"], ["documents", "get", projects, "p3", "--if-absent"],
                      ["documents", "move", projects]] {
            #expect(await fixture.run(usage, stdin: "{}").exitCode == .usage, "\(usage)")
        }
        #expect(await fixture.run(["documents", "put", projects, "p3", "--if-absent"], stdin: "{").exitCode == .usage)
        #expect(await fixture.run(["documents", "put", projects, "p3", "--if-absent"]).exitCode == .usage)
        #expect(await fixture.run(["help", "documents"]).stdout.contains("--if-revision <N>"))
        try await fixture.server?.stop()
    }

    @Test func aServerWithoutAStoreIsReportedAsLackingIt() async throws {
        let fixture = try await CLIFixture.make(.socket)
        let listed = await fixture.run(["documents", "list", projects])
        #expect(listed.exitCode == .failed && listed.stderr == "belfry: this server keeps no documents (it lacks documents); update it\n")
        let client = UnixSocketLocalTierClient(socketPath: try #require(fixture.server).path, client: "batty")
        await #expect(throws: LocalTierError.unsupported(ServerCapability.documents)) { _ = try await client.documents(projects) }
        let info = try BelfryJSON.decoder().decode(ServerInfo.self, from: try await rawRequest(fixture.server!.path, .get, BelfryPaths.info).body)
        #expect(!info.offers(ServerCapability.documents) && info.documentLimits == nil)
        try await fixture.server?.stop()
    }

    @Test func theSocketRoutesRecordTheClientAndRefuseWithCodes() async throws {
        let store = try DocumentStore(folder: nil)
        let server = try await LocalSocketServer.start(provider: EchoProvider(), documents: store)
        let batty = UnixSocketLocalTierClient(socketPath: server.path, client: "batty")
        let info = try BelfryJSON.decoder().decode(ServerInfo.self, from: try await rawRequest(server.path, .get, BelfryPaths.info).body)
        #expect(info.offers(ServerCapability.documents) && info.documentLimits == .standard)

        let created = try await batty.putDocument(projects, "p1", LocalDocumentPut(body: "[1]", ifAbsent: true, writeId: "w1"))
        #expect(created.revision == 1)
        #expect(try await store.get(projects, "p1").modifiedBy == .local("batty"))
        #expect(try await batty.document(projects, "p1").body == "[1]")
        #expect(try await batty.documents(projects).documents.map(\.id) == ["p1"])

        await #expect(throws: DocumentRefusal(error: "the document already exists, at revision 1", code: BelfryErrorCode.conflict,
                                              reason: "exists", revision: 1)) {
            _ = try await batty.putDocument(projects, "p1", LocalDocumentPut(body: "[2]", ifAbsent: true, writeId: "w2"))
        }
        let big = "\"" + String(repeating: "\u{1}", count: 64 * 1024) + "\""
        do {
            _ = try await batty.putDocument(projects, "p2", LocalDocumentPut(body: big, ifAbsent: true, writeId: "w3"))
            Issue.record("an oversized document was taken")
        } catch let refusal as DocumentRefusal {
            #expect(refusal.code == BelfryErrorCode.tooLarge && refusal.reason == DataErrorReason.documentSize)
        }
        let (code, body) = try await rawRequest(server.path, .put, BelfryLocalPaths.document(projects, "p3"), client: "batty",
                                                body: Data(#"{"body":"1","ifAbsent":true}"#.utf8))
        #expect(code == 400 && (try? BelfryJSON.decoder().decode(DocumentRefusal.self, from: body))?.code == BelfryErrorCode.invalidRequest)
        #expect(try await rawRequest(server.path, .put, BelfryLocalPaths.document(projects, "p3"), client: nil,
                                     body: Data(#"{"body":"1","ifAbsent":true,"writeId":"w"}"#.utf8)).code == 400)
        let deepEnvelope = Data((#"{"body":"1","ifAbsent":true,"writeId":"w","x":"# + String(repeating: "[", count: 3) + String(repeating: "]", count: 3) + "}").utf8)
        #expect(try await rawRequest(server.path, .put, BelfryLocalPaths.document(projects, "p3"), client: "batty", body: deepEnvelope).code == 400)
        #expect(try await rawRequest(server.path, .delete, BelfryLocalPaths.document(projects, "p1"), client: "batty").code == 400)
        let (missingCode, missing) = try await rawRequest(server.path, .get, BelfryLocalPaths.document(projects, "p9"))
        #expect(missingCode == 404 && (try? BelfryJSON.decoder().decode(DocumentRefusal.self, from: missing))?.code == BelfryErrorCode.notFound)

        let deleted = try await batty.deleteDocument(projects, "p1", ifRevision: 1, writeId: "d1")
        #expect(deleted.deleted && deleted.revision == 2)
        #expect(try await batty.deleteDocument(projects, "p1", ifRevision: 1, writeId: "d1") == deleted)
        try await server.stop()
    }
}

#if os(macOS)
@testable import BelfryClient

@Suite(.timeLimit(.minutes(1))) struct DocumentsServiceEndToEndTests {
    let clock = ManualDataClock()

    func failure(_ body: () async throws -> Void) async -> DataError? {
        do {
            try await body()
        } catch let BelfryDataError.requestFailed(error) {
            return error
        } catch let BelfryDataError.refused(error) {
            return error
        } catch {
            Issue.record("unexpected \(error)")
        }
        return nil
    }

    @Test func aPairedDeviceWritesReadsAndIsPushedChanges() async throws {
        let store = try DocumentStore(folder: nil)
        let hub = DataHub(services: [DocumentsDataService(store: store)], clock: clock)
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let client = server.client(book)
            let info = try await client.info()
            #expect(Array((info.capabilities ?? []).suffix(2)) == ["documents/1", ServerCapability.documents])
            #expect(info.documentLimits == .standard)
            let connection = try await client.dataConnection()
            #expect(connection.hello.capabilities == ["documents/1"])
            let requests = try await connection.subscribe(DataOpen(service: DataServiceName.documents, version: 1,
                                                                   topic: DocumentsService.Topic.store))
            let watch = try await connection.subscribe(DataOpen(service: DataServiceName.documents, version: 1,
                                                                topic: DocumentsService.Topic.collection,
                                                                params: .object(["collection": .string(projects)])))
            var updates = watch.makeAsyncIterator()
            func next() async throws -> DocumentChanges {
                try BelfryJSON.decoder().decode(DocumentChanges.self, from: try #require(try await updates.next()).value)
            }
            #expect(try await next() == DocumentChanges(collection: projects, collectionRevision: 0, changes: []))

            let body = #"{"name":"Belfry","tabs":[{"id":"7f3e"}]}"#
            let created = try await requests.request(DocumentsService.Request.put,
                                                     params: documentPut("p1", body, summary: #"{"name":"Belfry"}"#, ifAbsent: true, writeId: "w1"),
                                                     as: DocumentWriteResult.self)
            #expect(created.revision == 1 && !created.deleted)
            let writer = try await store.get(projects, "p1").modifiedBy
            #expect(writer.kind == DocumentWriter.deviceKind && writer.keyHash == book.pin.hex && !writer.name.isEmpty)
            _ = await clock.sleepers()
            clock.advance(by: .seconds(1))
            #expect(try await next() == DocumentChanges(collection: projects, collectionRevision: 1, changes: [DocumentChange(id: "p1", revision: 1)]))

            let document = try await watch.request(DocumentsService.Request.get, params: DocumentParams(collection: projects, id: "p1"),
                                                   as: Document.self)
            #expect(document.body == body && document.revision == 1)
            let list = try await requests.request(DocumentsService.Request.list, params: DocumentCollectionParams(collection: projects),
                                                  as: DocumentList.self)
            #expect(list.documents.map(\.summary) == [#"{"name":"Belfry"}"#] && list.collectionRevision == 1)
            #expect(try await requests.request(DocumentsService.Request.put, params: documentPut("p1", body, ifAbsent: true, writeId: "w1"),
                                               as: DocumentWriteResult.self) == created)

            let conflict = await failure {
                _ = try await requests.request(DocumentsService.Request.put, params: documentPut("p1", "{}", ifRevision: 9), as: DocumentWriteResult.self)
            }
            #expect(conflict?.code == .conflict && conflict?.code.rawValue == "conflict")
            #expect(conflict?.revision == 1 && conflict?.reason == DataErrorReason.changed)
            let tooMany = await failure {
                _ = try await requests.request(DocumentsService.Request.put,
                                               params: documentPut("p2", "\"" + String(repeating: "x", count: 64 * 1024) + "\"", ifAbsent: true),
                                               as: DocumentWriteResult.self)
            }
            #expect(tooMany?.code == .limit && tooMany?.reason == DataErrorReason.documentSize)
            #expect(await failure {
                _ = try await requests.request(DocumentsService.Request.get, params: DocumentParams(collection: projects, id: "p9"), as: Document.self)
            }?.code == .notFound)
            #expect(await failure {
                _ = try await requests.request(DocumentsService.Request.put, params: documentPut("p2", "{", ifAbsent: true), as: DocumentWriteResult.self)
            }?.code == .badParams)
            #expect(await failure { _ = try await requests.request(DataRequest(name: "drop")) }?.code == .unknownRequest)
            #expect(await failure {
                _ = try await connection.subscribe(DataOpen(service: DataServiceName.documents, version: 1, topic: DocumentsService.Topic.collection,
                                                            params: .object(["collection": .string("Projects")])))
            }?.code == .badParams)
            #expect(await failure {
                _ = try await connection.subscribe(DataOpen(service: DataServiceName.documents, version: 1, topic: "watch"))
            }?.code == .unknownRequest)

            // A local client's write reaches the device's subscription through the same store.
            let local = try await store.delete(DocumentDeleteParams(collection: projects, id: "p1", ifRevision: 1, writeId: "d1"), by: .local("batty"))
            _ = await clock.sleepers()
            clock.advance(by: .seconds(1))
            #expect(try await next() == DocumentChanges(collection: projects, collectionRevision: local.revision,
                                                        changes: [DocumentChange(id: "p1", revision: 2, deleted: true)]))
            await watch.close()
            await requests.close()
            connection.close()
        }
    }

    @Test func aDeviceWithoutControlOwnIsRefused() async throws {
        let store = try DocumentStore(folder: nil)
        let watcher = try DeviceIdentity.ephemeral(name: "watcher")
        try await LoopbackServer.with(pairedClients: [watcher], permissions: [.observeOthers],
                                      dataHub: DataHub(services: [DocumentsDataService(store: store)], clock: clock)) { server in
            let connection = try await server.client(watcher).dataConnection()
            #expect(connection.hello.capabilities.isEmpty)
            #expect(await failure {
                _ = try await connection.subscribe(DataOpen(service: DataServiceName.documents, version: 1, topic: DocumentsService.Topic.store))
            }?.code == .notPermitted)
            connection.close()
        }
        #expect(try await store.list(projects).collectionRevision == 0)
    }

    @Test func theConflictCodeIsAdditive() throws {
        let error = DataError(code: .conflict, message: "m", reason: "changed", revision: 4)
        let json = try BelfryJSON.encoder().encode(error)
        #expect(String(decoding: json, as: UTF8.self).contains(#""code":"conflict""#))
        #expect(try BelfryJSON.decoder().decode(DataError.self, from: json) == error)
        let older = try BelfryJSON.decoder().decode(DataError.self, from: Data(#"{"code":"limit"}"#.utf8))
        #expect(older.revision == nil && older.code == .limit)
    }
}
#endif
