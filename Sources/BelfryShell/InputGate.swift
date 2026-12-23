// InputGate.swift

import Foundation

/// Decides what of a terminal's controller input is written to its PTY (issue 0191). It follows
/// bracketed pastes (`ESC[200~` ... `ESC[201~`), even with a marker split across frames, so that
/// an open paste can be closed when its controller goes, and it holds the unwritten input under
/// `limit`: a paste is admitted or refused whole at its start marker, by whether a paste of
/// `maxPaste` bytes would still fit; input outside a paste is admitted or refused frame by frame.
struct InputGate: Sendable {
    static let pasteStart = Data([0x1b, 0x5b, 0x32, 0x30, 0x30, 0x7e])
    static let pasteEnd = Data([0x1b, 0x5b, 0x32, 0x30, 0x31, 0x7e])

    enum Paste: Equatable, Sendable {
        case none
        /// Its start marker was written; everything to its end marker is written.
        case admitted
        /// Nothing of it is written, through its end marker.
        case refused
    }

    struct Outcome: Equatable, Sendable {
        /// What to write, in order.
        var write = Data()
        /// Input outside a paste was refused.
        var refusedInput = false
        /// A paste starting in this frame was refused.
        var refusedPaste = false
        /// Bytes of a paste refused in an earlier frame were dropped.
        var droppedPaste = false

        var refusedAny: Bool { refusedInput || refusedPaste || droppedPaste }
    }

    let limit: Int
    let maxPaste: Int
    private(set) var paste: Paste = .none
    /// How much of a marker the bytes so far end with: 0 to 5 of `ESC [ 2 0 x`, where `x` is
    /// `0` or `1` once 5 are matched.
    private var matched = 0
    private var matchedLast: UInt8 = 0
    /// For a start marker matched over earlier frames: whether each of its bytes was written.
    private var carriedWritten: [Bool] = []
    /// The bytes written, as the program reads them: whether it is in a paste.
    private var program = Scan(paste: false, matched: 0, last: 0)

    init(limit: Int, maxPaste: Int) {
        self.limit = limit
        self.maxPaste = maxPaste
    }

    /// `bytes` from the controller, with `waiting` bytes already queued and not yet written.
    mutating func admit(_ bytes: Data, waiting: Int) -> Outcome {
        let data = [UInt8](bytes)
        let (segments, scan) = Self.segments(data, from: Scan(paste: paste != .none, matched: matched, last: matchedLast))
        let outside = segments.reduce(0) { $0 + ($1.kind == .outside ? $1.range.count : 0) }
        let outsideFits = outside == 0 || waiting + outside <= limit
        var outcome = Outcome()
        var queued = waiting
        for segment in segments {
            switch segment.kind {
            case .outside:
                if outsideFits {
                    emit(data, segment.range, into: &outcome.write, paste: false)
                    queued += segment.range.count
                } else {
                    outcome.refusedInput = true
                }
            case .pasteStart(let carried):
                // The marker's bytes from earlier frames that reached the program; when they are a
                // prefix of it, writing the rest completes it, else the whole marker is written.
                let written = Array(carriedWritten.suffix(carried))
                let reached = written.prefix { $0 }.count
                let completes = !written.dropFirst(reached).contains(true)
                let rest = completes ? Data(Self.pasteStart.dropFirst(reached).prefix(carried - reached)) : Self.pasteStart.prefix(carried)
                if queued + maxPaste <= limit {
                    paste = .admitted
                    emit([UInt8](rest), 0..<rest.count, into: &outcome.write, paste: true)
                    emit(data, segment.range, into: &outcome.write, paste: true)
                    queued += rest.count + segment.range.count
                } else {
                    paste = .refused
                    outcome.refusedPaste = true
                    if reached > 0, completes {
                        // Part of the marker already reached the program: `emit` finishes it as an
                        // empty paste.
                        emit([UInt8](rest), 0..<rest.count, into: &outcome.write, paste: false)
                        emit(data, 0..<(Self.pasteStart.count - carried), into: &outcome.write, paste: false)
                    }
                }
                if segment.closes { paste = .none }
            case .pasteRest:
                if paste == .admitted {
                    emit(data, segment.range, into: &outcome.write, paste: true)
                    queued += segment.range.count
                } else if !segment.range.isEmpty {
                    outcome.droppedPaste = true
                }
                if segment.closes { paste = .none }
            }
        }
        matched = scan.matched
        matchedLast = scan.last
        updateCarried(frameBytes: data.count, outsideWritten: outsideFits)
        return outcome
    }

    /// The controller is gone or changed: what to write to close an open paste (nothing when no
    /// paste is open). Forgets any partial marker.
    mutating func controllerChanged() -> Data {
        var close = Data()
        if program.paste { emit([UInt8](Self.pasteEnd), 0..<Self.pasteEnd.count, into: &close, paste: false) }
        paste = .none
        matched = 0
        matchedLast = 0
        carriedWritten = []
        return close
    }

    /// Appends `bytes` and follows them as the program reads them. Bytes outside an admitted
    /// paste can still spell a start marker, around input that was refused; the paste they open is
    /// closed right away.
    private mutating func emit(_ bytes: [UInt8], _ range: Range<Int>, into out: inout Data, paste allowed: Bool) {
        bytes.withUnsafeBufferPointer { buffer in
            var from = range.lowerBound
            var index = range.lowerBound
            while let (after, event) = program.advance(buffer, from: index, to: range.upperBound) {
                index = after
                guard event == .start, !allowed else { continue }
                out.append(contentsOf: buffer[from..<index])
                out.append(Self.pasteEnd)
                for byte in Self.pasteEnd { _ = program.step(byte) }
                from = index
            }
            out.append(contentsOf: buffer[from..<range.upperBound])
        }
    }

    // MARK: - Scanning

    private struct Scan {
        var paste: Bool
        var matched: Int
        var last: UInt8

        enum Event { case start, end }

        /// Steps through `bytes[from..<to]` up to the next marker: the index just past it and which
        /// it was, or nil once all are read. Skips to the next ESC while nothing is matched.
        mutating func advance(_ bytes: UnsafeBufferPointer<UInt8>, from: Int, to end: Int) -> (Int, Event)? {
            var index = from
            while index < end {
                if matched == 0 {
                    guard let base = bytes.baseAddress, let found = memchr(base + index, 0x1b, end - index) else { return nil }
                    index = base.distance(to: found.assumingMemoryBound(to: UInt8.self))
                }
                let event = step(bytes[index])
                index += 1
                if let event { return (index, event) }
            }
            return nil
        }

        mutating func step(_ byte: UInt8) -> Event? {
            let restart = byte == 0x1b ? 1 : 0
            switch matched {
            case 1: matched = byte == 0x5b ? 2 : restart
            case 2: matched = byte == 0x32 ? 3 : restart
            case 3: matched = byte == 0x30 ? 4 : restart
            case 4:
                if byte == 0x30 || byte == 0x31 {
                    matched = 5
                    last = byte
                } else {
                    matched = restart
                }
            case 5:
                matched = restart
                guard byte == 0x7e else { return nil }
                if last == 0x30, !paste {
                    paste = true
                    return .start
                }
                if last == 0x31, paste {
                    paste = false
                    return .end
                }
            default: matched = restart
            }
            return nil
        }
    }

    private struct Segment {
        enum Kind: Equatable {
            case outside
            /// From a start marker (of which `carried` bytes came in earlier frames).
            case pasteStart(carried: Int)
            /// The frame begins inside a paste.
            case pasteRest
        }

        var kind: Kind
        var range: Range<Int>
        /// The paste's end marker is in this segment, at its end.
        var closes = false
    }

    /// The frame cut where pastes start and end, and the scan after it.
    private static func segments(_ data: [UInt8], from start: Scan) -> ([Segment], Scan) {
        var scan = start
        var segments: [Segment] = []
        var current = Segment(kind: start.paste ? .pasteRest : .outside, range: 0..<0)
        data.withUnsafeBufferPointer { buffer in
            var index = 0
            while let (after, event) = scan.advance(buffer, from: index, to: buffer.count) {
                index = after
                switch event {
                case .start:
                    let markerStart = index - pasteStart.count
                    current.range = current.range.lowerBound..<max(current.range.lowerBound, markerStart)
                    if !current.range.isEmpty { segments.append(current) }
                    current = Segment(kind: .pasteStart(carried: max(0, -markerStart)), range: max(0, markerStart)..<index)
                case .end:
                    current.range = current.range.lowerBound..<index
                    current.closes = true
                    segments.append(current)
                    current = Segment(kind: .outside, range: index..<index)
                }
            }
        }
        current.range = current.range.lowerBound..<data.count
        if !current.range.isEmpty || current.kind != .outside { segments.append(current) }
        return (segments, scan)
    }

    /// Keeps, for a start marker still being matched, which of its bytes were written.
    private mutating func updateCarried(frameBytes: Int, outsideWritten: Bool) {
        guard paste == .none, matched > 0, matched < 5 || matchedLast == 0x30 else {
            carriedWritten = []
            return
        }
        let fromThisFrame = min(matched, frameBytes)
        carriedWritten = Array(carriedWritten.suffix(matched - fromThisFrame)) + Array(repeating: outsideWritten, count: fromThisFrame)
    }
}
