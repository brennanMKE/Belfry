// ReplayCut.swift

import Foundation

/// Where a replay may start after output was dropped from its front. A cut at a byte offset can
/// land inside an escape sequence's payload (an OSC, DCS or APC string, often base64) or a
/// UTF-8 character, which a terminal then prints as text. Starting after the next newline puts
/// the replay at a line start, where those payloads have ended.
enum ReplayCut {
    static let searchLimit = 64 * 1024

    /// The number of bytes to drop from the front of `data`: up to and including the first
    /// newline within `searchLimit` bytes. 0 when there is none, or when nothing would be left.
    static func dropCount(_ data: Data) -> Int {
        let window = data.prefix(searchLimit)
        guard let newline = window.firstIndex(of: 0x0A) else { return 0 }
        let count = data.distance(from: data.startIndex, to: newline) + 1
        return count < data.count ? count : 0
    }

    /// `data` without the partial line at its front.
    static func trimmed(_ data: Data) -> Data {
        Data(data.dropFirst(dropCount(data)))
    }
}
