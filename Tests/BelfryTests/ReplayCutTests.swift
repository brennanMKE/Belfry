// ReplayCutTests.swift

import Foundation
import Testing
@testable import BelfryShell

struct ReplayCutTests {
    @Test func aCutStartsAfterTheFirstNewline() {
        let payload = Data("0EPCP9DEQj partial line\r\nuser@yoyo:~$ ls\r\n".utf8)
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

    /// A kitty image is hundreds of APC chunks with no newline; a cut inside one starts the replay
    /// at the next chunk, not in its base64.
    @Test func aCutInsideAStringPayloadStartsAtTheNextSequence() {
        let chunk = "\u{1B}_Gm=1;QUJDRA==\u{1B}\\"
        let cut = Data(("RA/QUJD==\u{1B}\\" + chunk + chunk).utf8)
        #expect(ReplayCut.trimmed(cut) == Data((chunk + chunk).utf8))
        let osc = Data("tle\u{07}\u{1B}[0mprompt$ ".utf8)
        #expect(ReplayCut.trimmed(osc) == Data("\u{1B}[0mprompt$ ".utf8))
    }

    /// An escape before any terminator means the front isn't a payload: fall back to the newline.
    @Test func ordinaryEscapesUseTheNewlineRule() {
        let text = Data("lo \u{1B}[1mbold\u{1B}[0m\r\nnext \u{1B}]0;t\u{07}".utf8)
        #expect(ReplayCut.trimmed(text) == Data("next \u{1B}]0;t\u{07}".utf8))
    }

    @Test func aBufferThatIsOneLineIsKept() {
        let line = Data("aaaa\r\n".utf8)
        #expect(ReplayCut.trimmed(line) == line)
    }
}
