// Launchctl.swift

import BelfryProtocol
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation

/// Runs `/bin/launchctl` for Belfry.app and the CLI's `server start`: `print` and `kickstart` on
/// the user's gui domain only. Lives here because BelfryShell is the one target that spawns.
public struct Launchctl: LaunchdControl {
    public init() {}

    public func job(label: String) async -> LaunchdJob {
        guard let (status, output) = try? await Self.run(["print", Self.target(label)]) else { return .unknown }
        return LaunchdJob(launchctlStatus: status, output: output)
    }

    public func kickstart(label: String) async throws {
        let (status, output) = try await Self.run(["kickstart", Self.target(label)])
        guard status == 0 else {
            let reason = output.split(whereSeparator: \.isNewline).first.map(String.init) ?? "exit \(status)"
            throw LaunchdError("launchctl kickstart \(label) failed: \(reason)")
        }
    }

    static func target(_ label: String) -> String { "gui/\(getuid())/\(label)" }

    /// Exit status and stdout plus stderr, read to the end before waiting so a long answer
    /// can't fill the pipe.
    static func run(_ arguments: [String]) async throws -> (Int32, String) {
        try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            process.standardInput = FileHandle.nullDevice
            try process.run()
            let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }.value
    }
}
