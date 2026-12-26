// TypedInput.swift

import Foundation

/// Counts the times output turns bracketed paste on (`CSI ? … 2004 … h`), the sign that a line
/// editor (zsh's ZLE, readline, fish) is reading (issue 0242). A byte scanner; a sequence split
/// across `feed` calls is followed.
struct BracketedPasteWatch: Sendable, Equatable {
    private enum Parse: Sendable, Equatable { case ground, escape, csi }

    private static let maxParameters = 64

    private var parse: Parse = .ground
    private var parameters: [UInt8] = []
    private var intermediate = false
    private var overflow = false

    /// How many times `data` turned bracketed paste on.
    mutating func feed(_ data: Data) -> Int {
        var count = 0
        for byte in data where parse != .ground || byte == 0x1B {
            if step(byte) { count += 1 }
        }
        return count
    }

    private mutating func step(_ byte: UInt8) -> Bool {
        switch parse {
        case .ground:
            if byte == 0x1B { parse = .escape }
        case .escape:
            switch byte {
            case 0x1B:
                break
            case UInt8(ascii: "["):
                parse = .csi
                parameters.removeAll(keepingCapacity: true)
                intermediate = false
                overflow = false
            default:
                parse = .ground
            }
        case .csi:
            switch byte {
            case 0x30...0x3F:
                if intermediate || parameters.count >= Self.maxParameters { overflow = true } else { parameters.append(byte) }
            case 0x20...0x2F:
                intermediate = true
            case 0x40...0x7E:
                parse = .ground
                return byte == UInt8(ascii: "h") && !intermediate && !overflow && Self.setsPaste(parameters)
            case 0x1B:
                parse = .escape
            case 0x18, 0x1A:
                parse = .ground
            default:
                break
            }
        }
        return false
    }

    private static func setsPaste(_ parameters: [UInt8]) -> Bool {
        guard parameters.first == UInt8(ascii: "?") else { return false }
        return parameters.dropFirst().split(separator: UInt8(ascii: ";"), omittingEmptySubsequences: false)
            .contains { $0.elementsEqual("2004".utf8) }
    }
}

/// `CreateTerminalRequest.input` as a line editor gets it (issue 0242): each line as a bracketed
/// paste and a carriage return, one line per prompt.
enum TypedInput {
    static let pasteStart = Data("\u{1B}[200~".utf8)
    static let pasteEnd = Data("\u{1B}[201~".utf8)

    /// The bytes for `input`'s first line and what is left after it. A line ends at `\n`, `\r`
    /// or `\r\n`, and is sent as a paste then `\r`; an empty line as `\r` alone. Text after the
    /// last line end is pasted without `\r`, so it isn't run. ESC bytes are dropped from a paste,
    /// so nothing in it can end the paste early.
    static func nextLine(of input: Data) -> (bytes: Data, rest: Data?) {
        let end = input.firstIndex { $0 == 0x0A || $0 == 0x0D }
        let line = input[input.startIndex..<(end ?? input.endIndex)].filter { $0 != 0x1B }
        var bytes = Data()
        if !line.isEmpty {
            bytes.append(pasteStart)
            bytes.append(contentsOf: line)
            bytes.append(pasteEnd)
        }
        guard var restStart = end else { return (bytes, nil) }
        bytes.append(0x0D)
        if input[restStart] == 0x0D, input.index(after: restStart) < input.endIndex, input[input.index(after: restStart)] == 0x0A {
            restStart = input.index(after: restStart)
        }
        restStart = input.index(after: restStart)
        return (bytes, restStart < input.endIndex ? Data(input[restStart...]) : nil)
    }
}
