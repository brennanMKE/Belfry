// UntrustedInputTests.swift

#if os(macOS)
@testable import BelfryProtocol
@testable import BelfryServer
import Foundation
import Testing

@Suite struct UntrustedInputTests {
    // 0200: a terminal id from a percent-decoded path, or a `kind` from a create body, reached
    // the public log with its newlines.
    @Test func refusalLogLinesStayOnOneLine() {
        let forged = "x\nrefused 200: paired \"evil\"\u{2028}more\u{1B}[2J"
        for error in [PTYProviderError.notFound(forged), .conflict("this server can't host \(forged) processes")] {
            let line = LogText.refused(404, BelfryServer.message(for: error))
            #expect(DisplayText.isSafe(line), "\(line.debugDescription)")
        }
    }

    // 0201: a collection file at the largest revision loaded, and the next write trapped on
    // `revision += 1`.
    @Test func aDocumentCollectionAtTheLastRevisionIsMovedAside() async throws {
        let folder = try DocumentFolder()
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        let file = #"{"formatVersion":1,"collection":"com.example.full","revision":\#(UInt64.max),"documents":{},"deleted":{}}"#
        try Data(file.utf8).write(to: folder.url.appendingPathComponent("com.example.full.json"))
        let store = try DocumentStore(folder: folder.url, log: DocumentLogLines().log)
        #expect(await store.collectionNames.isEmpty)
    }
}
#endif
