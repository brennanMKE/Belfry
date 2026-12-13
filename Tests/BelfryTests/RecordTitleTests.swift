// RecordTitleTests.swift

import Foundation
import Testing
@testable import BelfryProtocol
@testable import BelfryServer

@Suite struct RecordTitleTests {
    func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("belfry-titles-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func aSavedRecordKeepsNoTitleInMemoryOrOnDisk() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent(TerminalRecordStore.fileName)
        let store = try TerminalRecordStore(url: url)
        try store.save(TerminalRecord(id: "t1", title: "export TOKEN=secret", createdAt: Date()))
        #expect(store.record("t1")?.title == "")
        #expect(!String(decoding: try Data(contentsOf: url), as: UTF8.self).contains("secret"))
        #expect(try TerminalRecordStore(url: url).record("t1")?.title == "")
        #expect(TerminalRecordStore(records: [TerminalRecord(id: "t2", title: "x", createdAt: Date())]).record("t2")?.title == "")
    }

    @Test func titlesInAnOlderFileAreDroppedAndTheFileRewritten() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent(TerminalRecordStore.fileName)
        let old = #"{"version": 1, "records": [{"id": "t1", "title": "mysql -psecret", "createdAt": "2027-01-15T08:00:00Z", "state": "running"}]}"#
        try Data(old.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let store = try TerminalRecordStore(url: url, now: { Date(timeIntervalSince1970: 1_800_000_000) })
        #expect(store.record("t1")?.title == "")
        #expect(!String(decoding: try Data(contentsOf: url), as: UTF8.self).contains("secret"))
    }
}
