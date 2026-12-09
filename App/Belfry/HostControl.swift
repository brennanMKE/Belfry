// HostControl.swift

import BelfryAppKit
import BelfryCLIKit
import Foundation

/// The pid answering on the variant's socket: nil when nothing answers, 0 when something does
/// but its status can't be read (never mistaken for a stopped server or the expected pid).
struct SocketProbe: ServerProbe {
    let client: UnixSocketLocalTierClient

    func runningPID() async -> Int32? {
        await ServerControl.answeringPID(client)
    }
}
