// HostileTextCLITests.swift

import BelfryCLIKit
import BelfryProtocol
import Foundation
import Testing

/// Text another process put on a terminal reaches the person's own terminal only with its
/// control characters made inert (issue 0230).
@Suite(.timeLimit(.minutes(1))) struct HostileTextCLITests {
    static let escapes = "\u{1B}]52;c;Zm9v\u{07}\u{1B}[2J\u{9B}31m\u{202E}"

    static func inert(_ text: String) -> Bool {
        !text.unicodeScalars.contains { DisplayText.isUnsafe($0) && $0 != "\n" && $0 != "\t" }
    }

    @Test(arguments: CLITransport.allCases) func attentionReasonsAndStatusBlobsArePrintedInert(_ transport: CLITransport) async throws {
        let fixture = try await CLIFixture.make(transport)
        let created = try await fixture.create()
        let env = ["BELFRY_TERMINAL_ID": created.id, "BELFRY_STATUS_SECRET": created.secrets.status.value]
        #expect(await fixture.run(["attention", "--level", "question", "--reason", "why" + Self.escapes], env: env).exitCode == .ok)
        #expect(await fixture.run(["status", "--schema", "s" + Self.escapes, "--set", "-"], env: env,
                                  stdin: "line 1\(Self.escapes)\nline 2").exitCode == .ok)

        let waited = await fixture.run(["wait", "--attention"], env: env)
        #expect(waited.exitCode == .ok && waited.stdout.hasPrefix("attention question: why "))
        #expect(Self.inert(waited.stdout), "\(waited.stdout.debugDescription)")
        let status = await fixture.run(["status"], env: env)
        #expect(status.stdout.hasPrefix("s ") && status.stdout.contains("\nline 1 ") && status.stdout.hasSuffix("\nline 2\n"))
        #expect(Self.inert(status.stdout), "\(status.stdout.debugDescription)")
        for verb in [["info"], ["list"]] {
            let shown = await fixture.run(verb, env: env)
            #expect(Self.inert(shown.stdout), "\(verb): \(shown.stdout.debugDescription)")
        }
        let raw = await fixture.run(["status", "--json"], env: env)
        #expect(try BelfryJSON.decoder().decode(TerminalStatus.self, from: Data(raw.stdout.utf8)).schema == "s" + Self.escapes)
    }
}
