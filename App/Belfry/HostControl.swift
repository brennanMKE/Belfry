// HostControl.swift

import BelfryAppKit
import BelfryCLIKit
import Darwin
import Foundation

/// `launchctl print gui/<uid>/<label>`: read-only, to tell who started the running belfry-host.
struct LaunchctlQuery: LaunchdQuery {
    func job(label: String) async -> LaunchdJob {
        await Task.detached {
            let launchctl = Process()
            launchctl.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            launchctl.arguments = ["print", "gui/\(getuid())/\(label)"]
            let pipe = Pipe()
            launchctl.standardOutput = pipe
            launchctl.standardError = FileHandle.nullDevice
            do { try launchctl.run() } catch { return .unknown }
            let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
            launchctl.waitUntilExit()
            return LaunchdJob(launchctlStatus: launchctl.terminationStatus, output: String(decoding: data, as: UTF8.self))
        }.value
    }
}

/// SIGTERM to a hand-started belfry-host, which shuts down cleanly on it. Only from the user's
/// confirmation in Settings.
struct SignalStopper: ServerStopper {
    func stop(pid: Int32) throws {
        guard pid > 1 else { throw POSIXError(.ESRCH) }
        guard kill(pid, SIGTERM) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM) }
    }
}

/// The pid answering on the variant's socket: nil when nothing answers, 0 when something does
/// but its status can't be read (never mistaken for a stopped server or the expected pid).
struct SocketProbe: ServerProbe {
    let client: UnixSocketLocalTierClient

    func runningPID() async -> Int32? {
        do {
            return try await client.serverStatus().pid
        } catch let error as LocalTierError {
            if case .unavailable = error { return nil }
            return 0
        } catch {
            return 0
        }
    }
}
