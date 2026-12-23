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
}
#endif
