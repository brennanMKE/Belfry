// StreamFrameSkipTests.swift

#if os(macOS)
@testable import BelfryClient
import BelfryProtocol
import Foundation
import Testing

@Suite struct StreamFrameSkipTests {
    @Test func framesANewerServerSendsAreSkippedAndLaterFramesArrive() {
        let wire: [Data] = [
            StreamFrame.output(Data("a".utf8)).encoded(),
            Data([10]) + Data("{not json".utf8),
            Data([6]) + Data("overseer".utf8), // a role this build doesn't know
            Data([5, 0, 0]),
            Data([99, 1, 2, 3]),
            Data(),
            StreamFrame.role(.observer).encoded(),
            StreamFrame.output(Data("b".utf8)).encoded(),
        ]
        #expect(wire.compactMap(BelfryStream.frame(decoding:)) == [
            .output(Data("a".utf8)), .role(.observer), .output(Data("b".utf8)),
        ])
    }

    @Test func aMalformedPayloadIsStillReportedByTheDecoder() {
        #expect(throws: StreamFrame.DecodeError.malformed(6)) {
            try StreamFrame(decoding: Data([6]) + Data("overseer".utf8))
        }
    }
}
#endif
