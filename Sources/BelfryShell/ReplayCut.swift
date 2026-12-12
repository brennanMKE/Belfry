// ReplayCut.swift

import Foundation

/// Where a replay may start after output was dropped from its front. A cut at a byte offset can
/// land inside an escape sequence's payload (an OSC, DCS or APC string such as a kitty-graphics
/// chunk's base64) or a UTF-8 character, which a terminal then prints as text.
enum ReplayCut {
    static let searchLimit = 64 * 1024

    /// The number of bytes to drop from the front of `data`, within `searchLimit`:
    /// - inside a string payload (a string terminator, ESC \ or BEL, comes before any other
    ///   escape): up to and including that terminator, so the replay starts at the next sequence;
    /// - otherwise up to and including the first newline, so it starts at a line;
    /// - 0 when neither is found, or when nothing would be left.
    static func dropCount(_ data: Data) -> Int {
        let window = Array(data.prefix(searchLimit))
        var count = 0
        if let end = stringTerminatorEnd(window) {
            count = end
        } else if let newline = window.firstIndex(of: 0x0A) {
            count = newline + 1
        }
        return count < data.count ? count : 0
    }

    /// `data` without the partial sequence or line at its front.
    static func trimmed(_ data: Data) -> Data {
        Data(data.dropFirst(dropCount(data)))
    }

    /// Just past the first ESC \ or BEL when no other escape or newline comes before it: the
    /// front of `bytes` is the rest of a string sequence's payload.
    private static func stringTerminatorEnd(_ bytes: [UInt8]) -> Int? {
        for (index, byte) in bytes.enumerated() {
            switch byte {
            case 0x07:
                return index + 1
            case 0x1B:
                return index + 1 < bytes.count && bytes[index + 1] == 0x5C ? index + 2 : nil
            case 0x0A:
                return nil
            default:
                continue
            }
        }
        return nil
    }
}
