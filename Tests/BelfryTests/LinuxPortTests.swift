// LinuxPortTests.swift

@testable import BelfryCLIKit
@testable import BelfryHost
import BelfryIdentity
import BelfryProtocol
import BelfryServer
@testable import BelfryShell
import Foundation
import HTTPCore
import Testing

/// The pieces issue 0103 added for Linux hosts. They run on both platforms; the ones that only
/// make sense on one say so.
@Suite(.timeLimit(.minutes(1))) struct LinuxPortTests {
    @Test func systemctlShowMapsToALaunchdJob() {
        func job(_ lines: String...) -> LaunchdJob { SystemctlControl.job(showOutput: lines.joined(separator: "\n")) }
        #expect(job("LoadState=loaded", "ActiveState=active", "UnitFileState=enabled", "MainPID=4242") == .loaded(pid: 4242))
        #expect(job("LoadState=loaded", "ActiveState=inactive", "UnitFileState=enabled", "MainPID=0") == .loaded(pid: nil))
        // Loaded from the template but never enabled: not registered.
        #expect(job("LoadState=loaded", "ActiveState=inactive", "UnitFileState=disabled", "MainPID=0") == .notLoaded)
        #expect(job("LoadState=not-found", "ActiveState=inactive", "UnitFileState=", "MainPID=0") == .notLoaded)
        #expect(job("ActiveState=active") == .unknown)
        // Started by hand with `systemctl --user start`, not enabled: running is what counts.
        #expect(job("LoadState=loaded", "ActiveState=active", "UnitFileState=disabled", "MainPID=7") == .loaded(pid: 7))
    }

    @Test func systemctlControlAsksAndStartsTheUserUnit() async throws {
        let commands = InstanceTests.Commands { call in
            call[2] == "show" ? (0, "LoadState=loaded\nActiveState=inactive\nUnitFileState=enabled\nMainPID=0\n") : (0, "")
        }
        let control = SystemctlControl(systemctl: "/usr/bin/systemctl", run: commands.runner)
        #expect(await control.job(label: "belfry-host@beta.service") == .loaded(pid: nil))
        try await control.kickstart(label: "belfry-host@beta.service")
        // A launchd label (prod's legacy agent check) is never asked about.
        #expect(await control.job(label: "co.sstools.Belfry.host") == .notLoaded)
        let calls = commands.calls.withLock { $0 }
        #expect(calls == [
            ["/usr/bin/systemctl", "--user", "show", "--property=LoadState,ActiveState,UnitFileState,MainPID", "belfry-host@beta.service"],
            ["/usr/bin/systemctl", "--user", "start", "belfry-host@beta.service"],
        ])

        let failing = SystemctlControl(systemctl: "/usr/bin/systemctl", run: InstanceTests.Commands { _ in (5, "Unit not found.\n") }.runner)
        #expect(await failing.job(label: "belfry-host@x.service") == .unknown)
        await #expect(throws: LaunchdError.self) { try await failing.kickstart(label: "belfry-host@x.service") }
    }

    @Test func theUnitTemplateIsLeanAndRestartsOnlyOnFailure() {
        let unit = BelfryServiceDefinition.systemdTemplate(hostExecutable: "/home/pi/.local/bin/belfry-host")
        #expect(unit.contains("ExecStart=/home/pi/.local/bin/belfry-host --instance %i"))
        #expect(unit.contains("Restart=on-failure"))
        // `systemctl --user reload` is the in-place update (issue 0167).
        #expect(unit.contains("ExecReload=/bin/kill -USR1 $MAINPID"))
        // A crash kills only the host, not a hand-off keeper and its shells (issue 0237).
        #expect(unit.contains("\nKillMode=process\n"))
        #expect(unit.contains("MemoryMax=512M") && unit.contains("MemoryHigh=384M"))
        #expect(unit.contains("WantedBy=default.target"))
        // The shipped unit, when the checkout is here (not on a host running a cross-compiled runner).
        let shipped = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("scripts/linux/belfry-host@.service")
        if FileManager.default.fileExists(atPath: shipped.path) {
            #expect((try? String(contentsOf: shipped, encoding: .utf8))?.contains("\nKillMode=process\n") == true)
        }
    }

    @Test func theServiceLabelIsThePlatformsOwn() {
        #if os(macOS)
        #expect(BelfryInstance.serviceLabel("prod") == "co.sstools.Belfry.host")
        #expect(BelfryInstance.serviceLabel("alpha") == "co.sstools.Belfry.host.alpha")
        #else
        #expect(BelfryInstance.serviceLabel("prod") == "belfry-host@prod.service")
        #expect(BelfryInstance.serviceLabel("beta") == "belfry-host@beta.service")
        #endif
        #expect(BelfryInstance.systemdUnit("beta") == "belfry-host@beta.service")
    }

    @Test func signalNamesMapToThisPlatformsNumbers() {
        // Literals, not SIGUSR1 etc., so a wrong mapping can't pass by comparing a constant with itself.
        #if os(macOS)
        let expected: [String: Int32] = ["USR1": 30, "USR2": 31, "STOP": 17, "TSTP": 18, "CONT": 19, "WINCH": 28]
        #else
        let expected: [String: Int32] = ["USR1": 10, "USR2": 12, "STOP": 19, "TSTP": 20, "CONT": 18, "WINCH": 28]
        #endif
        for (name, number) in expected {
            #expect(Signals.number(name) == number, "\(name)")
            #expect(Signals.number("SIG" + name.lowercased()) == number, "SIG\(name)")
        }
        for (name, number) in ["HUP": Int32(1), "INT": 2, "QUIT": 3, "KILL": 9, "TERM": 15] {
            #expect(Signals.number(name) == number, "\(name)")
        }
        #expect(Signals.number("31") == 31)
        // Real-time signals are out of range on purpose: the CLI only names the classic set.
        #expect(Signals.number("34") == nil)
        #expect(Signals.number("0") == nil)
        #expect(Signals.number("BOGUS") == nil)
    }

    @Test func tailscaleIsFoundWhereDebianPutsIt() {
        #expect(TailscaleCLI.candidates.contains("/usr/bin/tailscale"))
    }

    @Test func webOffIsAFlagAndLinuxsDefault() throws {
        let registry = InstanceTests.registry()
        defer { InstanceTests.cleanUp(registry) }
        let defaults = try HostOptions.parse([], variant: .prod, registry: registry)
        #if os(macOS)
        #expect(!defaults.webOff)
        #else
        #expect(defaults.webOff)
        #endif
        #expect(try HostOptions.parse(["--web-off"], variant: .prod, registry: registry).webOff)
        #expect(HostOptions.usage(.prod).contains("--web-off"))
    }

    /// The API on Linux is `TLSSocketListener` with this identity's PEM; on macOS, Network.framework.
    @Test func aHostWithoutTheWebUIServesTheAPIAndTheLocalTier() async throws {
        let folder = try RunningHost.makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        var configuration = RunningHost.configuration(folder: folder)
        configuration.servesWeb = false
        let running = try await RunningHost.start(configuration, folder: folder)
        #expect(running.host.web == nil)
        #expect(running.ready.webAddresses.isEmpty)
        #expect((running.ready.apiPort ?? 0) > 0)
        let report = await running.host.statusReport()
        #expect(report.ports.api == running.ready.apiPort)
        #expect(report.ports.web == nil)
        #expect(report.ports.tailnet == nil)
        let status = await AdminCLI(socket: running.ready.socketPath).run(["status"])
        #expect(status.exitCode == .ok)
        #expect(status.stdout.contains("web        off"))
        try await running.shutdown()
    }

    @Test func theConnectionKeyIsTheClientCertificatesKey() throws {
        let folder = try RunningHost.makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let key = try FileDeviceKeyStore(url: URL(fileURLWithPath: folder + "/client.key"), protection: .software).loadOrCreate()
        let identity = try DeviceIdentity(key: key, name: "book")
        let connection = ConnectionInfo(isSecure: true, peerCertificateChain: [[UInt8](identity.certificateDER)])
        #expect(BelfryServer.connectionPublicKey(connection) == identity.publicKeyBytes)
        #expect(BelfryServer.connectionPin(connection) == identity.pin)
        #expect(BelfryServer.connectionPublicKey(ConnectionInfo()) == nil)
    }

    /// Issue 0167: a hand-off's default binary is the path the host was started from (systemd's
    /// ExecStart, argv[0]), which after an update holds the new build.
    @Test func theHandOffBinaryIsThePathTheHostWasStartedFrom() {
        let executables: Set<String> = ["/usr/local/bin/belfry-host", "/home/pi/.local/bin/belfry-host"]
        func resolve(_ argv0: String, cwd: String = "/home/pi", path: String? = "/usr/bin:/home/pi/.local/bin:/usr/local/bin") -> String? {
            BelfryHost.launchPath(argv0: argv0, currentDirectory: cwd, searchPath: path, isExecutable: { executables.contains($0) })
        }
        #expect(resolve("/home/pi/.local/bin/belfry-host") == "/home/pi/.local/bin/belfry-host")
        #expect(resolve("/home/pi/.local/bin/../bin/./belfry-host") == "/home/pi/.local/bin/belfry-host")
        #expect(resolve(".local/bin/belfry-host") == "/home/pi/.local/bin/belfry-host")
        #expect(resolve("./belfry-host", cwd: "/usr/local/bin") == "/usr/local/bin/belfry-host")
        // A bare name is looked up in PATH, first match wins, as the shell that ran it did.
        #expect(resolve("belfry-host") == "/home/pi/.local/bin/belfry-host")
        #expect(resolve("belfry-host", path: "/usr/local/bin:/home/pi/.local/bin") == "/usr/local/bin/belfry-host")
        #expect(resolve("belfry-host", cwd: "/home/pi/.local/bin", path: "/usr/bin::") == "/home/pi/.local/bin/belfry-host")
        #expect(resolve("belfry-host", path: "/usr/bin") == nil)
        #expect(resolve("belfry-host", path: nil) == nil)
        #expect(resolve("") == nil)
        // /proc/self/exe after an install replaced the file: the path, not the deleted file.
        #expect(BelfryHost.withoutDeletedSuffix("/home/pi/.local/bin/belfry-host (deleted)") == "/home/pi/.local/bin/belfry-host")
        #expect(BelfryHost.withoutDeletedSuffix("/home/pi/.local/bin/belfry-host") == "/home/pi/.local/bin/belfry-host")
    }

    @Test func aHostHandsOffToItsOwnAbsolutePathByDefault() throws {
        let folder = try RunningHost.makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let host = try BelfryHost(configuration: RunningHost.configuration(folder: folder))
        #expect(host.executablePath.hasPrefix("/") && !host.executablePath.hasSuffix(" (deleted)"))
        #expect(FileManager.default.isExecutableFile(atPath: host.executablePath))
        #expect(host.pendingHandoff == nil)
    }
}
