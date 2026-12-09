// FrameOutlet.swift

import BelfryProtocol
import Foundation

/// The live side of one attachment: the `AsyncStream` a provider hands out as
/// `TerminalAttachment.frames`, with a cap on what it holds for a client that reads slower than
/// the terminal writes. Past the cap the client gets one `.error` frame and the stream finishes,
/// so the server never holds more than the cap. Cutting the client off beats dropping frames:
/// output with holes in it corrupts the screen, while a reconnect gets a coherent replay.
public final class FrameOutlet: @unchecked Sendable {
    public struct Limits: Sendable, Equatable {
        /// Payload bytes queued for the client.
        public var maxBytes: Int
        /// Frames queued for the client.
        public var maxFrames: Int

        public init(maxBytes: Int = 4 << 20, maxFrames: Int = 4096) {
            precondition(maxBytes > 0 && maxFrames > 0)
            self.maxBytes = maxBytes
            self.maxFrames = maxFrames
        }
    }

    public enum YieldResult: Sendable, Equatable {
        case enqueued
        /// The client fell behind: it was sent the overflow error and the stream finished.
        case overflowed
        /// The stream had already finished; nothing was sent.
        case finished
    }

    public static let overflowMessage = "fell too far behind the terminal's output; reopen to catch up"

    public let frames: AsyncStream<StreamFrame>
    private let continuation: AsyncStream<StreamFrame>.Continuation
    private let limits: Limits
    private let lock = NSLock()
    /// Sizes of the frames still queued, oldest first, from `head`.
    private var sizes: [Int] = []
    private var head = 0
    private var queuedBytes = 0
    private var isFinished = false

    public init(limits: Limits = Limits()) {
        self.limits = limits
        // One slot more than the cap, so the overflow error always fits.
        (frames, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(limits.maxFrames + 1))
    }

    @discardableResult
    public func yield(_ frame: StreamFrame) -> YieldResult {
        lock.withLock {
            guard !isFinished else { return .finished }
            switch continuation.yield(frame) {
            case .enqueued(let remaining):
                // The stream's own count says how many of our most recent frames are still
                // queued; everything older than that has been consumed.
                let queued = limits.maxFrames + 1 - remaining
                sizes.append(Self.size(of: frame))
                queuedBytes += sizes[sizes.count - 1]
                while sizes.count - head > queued {
                    queuedBytes -= sizes[head]
                    head += 1
                }
                if head > 1024, head * 2 > sizes.count {
                    sizes.removeFirst(head)
                    head = 0
                }
                guard queued >= limits.maxFrames || queuedBytes > limits.maxBytes else { return .enqueued }
                continuation.yield(.error(Self.overflowMessage))
                finishLocked()
                return .overflowed
            case .dropped:
                finishLocked()
                return .overflowed
            case .terminated:
                finishLocked()
                return .finished
            @unknown default:
                finishLocked()
                return .finished
            }
        }
    }

    public func finish() {
        lock.withLock { finishLocked() }
    }

    private func finishLocked() {
        guard !isFinished else { return }
        isFinished = true
        sizes = []
        head = 0
        queuedBytes = 0
        continuation.finish()
    }

    static func size(of frame: StreamFrame) -> Int {
        switch frame {
        case .output(let data), .replay(let data), .input(let data), .sequencedInput(_, let data): data.count
        case .error(let message): message.utf8.count
        default: 16
        }
    }
}
