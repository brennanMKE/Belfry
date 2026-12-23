// UntrustedInputTests.swift

#if os(macOS)
@testable import BelfryProtocol
@testable import BelfryServer
import BelfryShell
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

    // 0202: a create could ask for a grid of 65535 x 65535, which a resize is refused.
    @Test func aCreatedGridIsHeldToTheResizeLimit() async throws {
        let provider = ShellProvider(configuration: .init(shell: "/bin/sh", loginShell: false, environment: ["PATH": "/usr/bin:/bin"],
                                                          homeDirectory: NSTemporaryDirectory(), terminateGrace: .milliseconds(200)))
        let client = ClientIdentity(deviceName: "test")
        let info = try await provider.create(CreateTerminalRequest(command: "cat", columns: 65535, rows: 65535,
                                                                   pixelWidth: 65535, pixelHeight: 65535), for: client)
        #expect(info.columns == Int(StreamGate.maxGridCells) && info.rows == Int(StreamGate.maxGridCells))
        try await provider.terminate(info.id, by: client)
    }

    // 0203: `belfry label` printed label values as stored, so a value another client set could
    // carry escape sequences or newlines into the caller's terminal.
    @Test func theLabelVerbPrintsValuesOnOneLine() async throws {
        let fixture = try await CLIFixture.make(.inProcess)
        let created = try await fixture.create(labels: ["note": "a\u{1B}]0;pwned\u{07}\nfake=1"])
        let env = ["BELFRY_TERMINAL_ID": created.id, "BELFRY_CONTROL_SECRET": created.secrets.control.value]
        let updated = await fixture.run(["label", "phase=review"], env: env)
        #expect(updated.exitCode == .ok)
        #expect(updated.stdout.split(separator: "\n").allSatisfy { DisplayText.isSafe(String($0)) })
        #expect(updated.stdout.split(separator: "\n").count == 2)
    }
}
#endif
