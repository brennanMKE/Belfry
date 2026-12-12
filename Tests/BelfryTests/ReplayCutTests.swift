// ReplayCutTests.swift

import Foundation
import Testing
@testable import BelfryShell

struct ReplayCutTests {
    @Test func aCutStartsAfterTheFirstNewline() {
        let payload = Data("DQf/PA8J/0EPCP9DEQj/RREI\u{07}\r\nuser@yoyo:~$ ls\r\n".utf8)
        #expect(ReplayCut.trimmed(payload) == Data("user@yoyo:~$ ls\r\n".utf8))
    }

    @Test func aSliceIsMeasuredFromItsOwnStart() {
        let whole = Data("xxxxabc\ndef".utf8)
        let slice = whole.dropFirst(4)
        #expect(ReplayCut.dropCount(slice) == 4)
        #expect(ReplayCut.trimmed(slice) == Data("def".utf8))
    }

    @Test func noNewlineWithinTheLimitKeepsEverything() {
        let long = Data(repeating: 0x41, count: ReplayCut.searchLimit) + Data("\nrest".utf8)
        #expect(ReplayCut.dropCount(long) == 0)
        #expect(ReplayCut.trimmed(Data("abc".utf8)) == Data("abc".utf8))
    }

    @Test func aBufferThatIsOneLineIsKept() {
        let line = Data("aaaa\r\n".utf8)
        #expect(ReplayCut.trimmed(line) == line)
    }
}
