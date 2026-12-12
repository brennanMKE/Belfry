// TailscaleCLI.swift

import Foundation

/// Runs the `tailscale` CLI for the host. Lives here because BelfryShell is the one target that
/// spawns processes; the other libraries take the JSON as input (`TailnetStatus`).
public enum TailscaleCLI {
    public static let candidates = ["/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale",
                                    "/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/usr/bin/tailscale"]

    /// `tailscale status --json`, or nil when Tailscale isn't installed or can't be run.
    public static func statusJSON() -> Data? { run(["status", "--json"]) }

    /// `tailscale serve status --json` (read-only), or nil when it can't be run.
    public static func serveStatusJSON() -> Data? { run(["serve", "status", "--json"]) }

    static func run(_ arguments: [String]) -> Data? {
        guard let binary = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return data
    }
}
