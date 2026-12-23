// InputGateTests.swift

@testable import BelfryShell
import Foundation
import Testing

/// Issue 0191: what of a controller's input reaches the PTY, and that a program is never left in
/// bracketed paste.
@Suite struct InputGateTests {
    static let start = "\u{1b}[200~"
    static let end = "\u{1b}[201~"

    func data(_ text: String) -> Data { Data(text.utf8) }

    /// Whether a program reading `bytes` would be in bracketed paste at the end.
    static func inPaste(_ bytes: Data) -> Bool {
        let text = [UInt8](bytes)
        var open = false
        var index = 0
        while index + 6 <= text.count {
            let window = Data(text[index..<index + 6])
            if window == InputGate.pasteStart, !open {
                open = true
                index += 6
            } else if window == InputGate.pasteEnd, open {
                open = false
                index += 6
            } else {
                index += 1
            }
        }
        return open
    }

    func feed(_ gate: inout InputGate, _ frames: [Data], waiting: Int = 0) -> (Data, [InputGate.Outcome]) {
        var written = Data()
        var outcomes: [InputGate.Outcome] = []
        for frame in frames {
            let outcome = gate.admit(frame, waiting: waiting)
            written.append(outcome.write)
            outcomes.append(outcome)
        }
        return (written, outcomes)
    }

    func split(_ bytes: Data, at cuts: [Int]) -> [Data] {
        var frames: [Data] = []
        var from = 0
        for cut in cuts.sorted() where cut > from && cut < bytes.count {
            frames.append(bytes.subdata(in: from..<cut))
            from = cut
        }
        frames.append(bytes.subdata(in: from..<bytes.count))
        return frames
    }

    @Test func writesEverythingUnderTheLimitWhereverTheFramesAreCut() {
        let input = data("ab" + Self.start + "hello\u{1b}[20x" + Self.end + "cd\u{1b}" + Self.start + "x")
        for cut in 0...input.count {
            for second in cut...input.count {
                var gate = InputGate(limit: 1 << 20, maxPaste: 1024)
                let (written, outcomes) = feed(&gate, split(input, at: [cut, second]))
                #expect(written == input)
                #expect(!outcomes.contains { $0.refusedAny })
                #expect(gate.paste == .admitted)
                #expect(gate.controllerChanged() == InputGate.pasteEnd)
                #expect(gate.paste == .none)
            }
        }
    }

    @Test func neverInventsAClose() {
        for text in ["plain", Self.start + "x" + Self.end, "\u{1b}[20", "\u{1b}[200", Self.end, "\u{1b}[201~\u{1b}[201~"] {
            var gate = InputGate(limit: 1 << 20, maxPaste: 1024)
            _ = gate.admit(data(text), waiting: 0)
            #expect(gate.controllerChanged().isEmpty, "\(text.debugDescription)")
        }
    }

    @Test func anEndMarkerSplitAcrossFramesClosesThePaste() {
        var gate = InputGate(limit: 1 << 20, maxPaste: 1024)
        _ = feed(&gate, [data(Self.start + "abc\u{1b}[2"), data("01"), data("~")])
        #expect(gate.paste == .none)
        #expect(gate.controllerChanged().isEmpty)
    }

    @Test func aPasteThatMightNotFitIsRefusedWholeAtItsStart() {
        var gate = InputGate(limit: 100, maxPaste: 50)
        let (written, outcomes) = feed(&gate, [data("a" + Self.start + "xyz"), data("more"), data(Self.end + "b")], waiting: 60)
        #expect(written == data("ab"))
        #expect(outcomes.map(\.refusedPaste) == [true, false, false])
        #expect(outcomes.map(\.droppedPaste) == [false, true, true])
        #expect(gate.paste == .none)
        #expect(gate.controllerChanged().isEmpty)
    }

    @Test func aRefusedPasteLeftOpenNeedsNoClose() {
        var gate = InputGate(limit: 100, maxPaste: 50)
        let outcome = gate.admit(data(Self.start + "xyz"), waiting: 60)
        #expect(outcome.write.isEmpty && outcome.refusedPaste)
        #expect(gate.paste == .refused)
        #expect(gate.controllerChanged().isEmpty)
        // The next controller starts afresh.
        #expect(gate.admit(data("k"), waiting: 0).write == data("k"))
    }

    @Test func anAdmittedPasteIsNeverRefusedPartway() {
        var gate = InputGate(limit: 100, maxPaste: 50)
        #expect(gate.admit(data(Self.start + "x"), waiting: 50).write == data(Self.start + "x"))
        let middle = gate.admit(Data(repeating: 0x61, count: 500), waiting: 5000)
        #expect(middle.write.count == 500 && !middle.refusedAny)
        let last = gate.admit(data("y" + Self.end), waiting: 5000)
        #expect(last.write == data("y" + Self.end) && !last.refusedAny)
        // Outside the paste the limit holds again.
        let after = gate.admit(data("z"), waiting: 5000)
        #expect(after.write.isEmpty && after.refusedInput)
    }

    @Test func inputOutsideAPasteIsRefusedWholeFrameByFrame() {
        var gate = InputGate(limit: 10, maxPaste: 4)
        let refused = gate.admit(data("abc"), waiting: 8)
        #expect(refused.write.isEmpty && refused.refusedInput)
        #expect(gate.admit(data("ab"), waiting: 8).write == data("ab"))
    }

    @Test func aStartMarkerSplitOverARefusedFrameIsWrittenWhole() {
        var gate = InputGate(limit: 20, maxPaste: 5)
        let first = gate.admit(data("\u{1b}[2"), waiting: 19)
        #expect(first.write.isEmpty && first.refusedInput)
        let second = gate.admit(data("00~x"), waiting: 0)
        #expect(second.write == data(Self.start + "x") && !second.refusedAny)
        #expect(gate.paste == .admitted)
    }

    @Test func aRefusedPasteWhoseMarkerWasPartlyWrittenBecomesAnEmptyPaste() {
        var gate = InputGate(limit: 100, maxPaste: 50)
        let first = gate.admit(data("a\u{1b}[2"), waiting: 0)
        #expect(first.write == data("a\u{1b}[2"))
        let second = gate.admit(data("00~secret" + Self.end + "b"), waiting: 60)
        #expect(second.refusedPaste)
        #expect(second.write == data("00~" + Self.end + "b"))
        #expect(!Self.inPaste(first.write + second.write))
    }

    @Test func aMarkerSpelledAroundRefusedInputIsClosedAtOnce() {
        var gate = InputGate(limit: 40, maxPaste: 20)
        #expect(gate.admit(data("\u{1b}[20"), waiting: 0).write == data("\u{1b}[20"))
        #expect(gate.admit(data("refused"), waiting: 39).refusedInput)
        #expect(gate.admit(data("0~b"), waiting: 0).write == data("0~" + Self.end + "b"))
        #expect(gate.controllerChanged().isEmpty)
    }

    /// Random input, cuts, room and controller changes: when nothing is refused the bytes are
    /// written as sent, and after a controller change the program is never in paste mode.
    @Test func neverLeavesTheProgramInPasteMode() {
        var random = SplitMix(seed: 0x0191)
        let pieces = ["a", "bc", Self.start, Self.end, "\u{1b}", "\u{1b}[", "\u{1b}[20", "0~", "1~", "~", "\u{1b}[2"]
        for _ in 0..<3000 {
            var input = Data()
            for _ in 0..<Int(random.next() % 12) { input.append(data(pieces[Int(random.next() % UInt64(pieces.count))])) }
            let cuts = (0..<Int(random.next() % 6)).map { _ in Int(random.next() % UInt64(input.count + 1)) }
            var gate = InputGate(limit: 40, maxPaste: 20)
            var written = Data()
            var refused = false
            for frame in split(input, at: cuts) {
                let waiting = Int(random.next() % 4) == 0 ? 30 : 0
                let outcome = gate.admit(frame, waiting: waiting)
                written.append(outcome.write)
                refused = refused || outcome.refusedAny
                #expect(Self.inPaste(written) == (gate.paste == .admitted), "\(String(decoding: input, as: UTF8.self).debugDescription) \(cuts) \(String(decoding: written, as: UTF8.self).debugDescription)")
            }
            if !refused { #expect(written == input) }
            written.append(gate.controllerChanged())
            #expect(!Self.inPaste(written), "\(String(decoding: input, as: UTF8.self).debugDescription) \(cuts) \(String(decoding: written, as: UTF8.self).debugDescription)")
        }
    }
}

struct SplitMix {
    var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9e37_79b9_7f4a_7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
        return z ^ (z >> 31)
    }
}
