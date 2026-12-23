// InputLedger.swift

import BelfryProtocol
import BelfryServer
import Foundation
import Synchronization

/// One terminal's `sequencedInput` progress per client (issue 0192). Written from the PTY's
/// queue as bytes reach the master, so a controller attach reads what was written up to then.
final class InputLedger: Sendable {
    private let progress: Mutex<[String: InputProgress]>

    init(_ progress: [String: InputProgress] = [:]) {
        self.progress = Mutex(progress)
    }

    /// The key a client's input is counted under: its device key, or its local client name.
    static func key(for client: ClientIdentity) -> String? {
        if let keyHash = client.keyHash { return "device:" + keyHash }
        return client.localClient.map { "local:" + $0 }
    }

    var all: [String: InputProgress] { progress.withLock { $0 } }

    func progress(for key: String) -> InputProgress {
        progress.withLock { $0[key] } ?? InputProgress()
    }

    func accepted(_ seq: UInt64, by key: String) {
        progress.withLock { all in
            var entry = all[key] ?? InputProgress()
            entry.accepted = max(entry.accepted ?? 0, seq)
            all[key] = entry
        }
    }

    func written(_ seq: UInt64, by key: String) {
        progress.withLock { all in
            var entry = all[key] ?? InputProgress()
            entry.written = max(entry.written ?? 0, seq)
            entry.accepted = max(entry.accepted ?? 0, seq)
            all[key] = entry
        }
    }
}
