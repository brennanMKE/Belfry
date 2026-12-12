// ServerVerbs.swift

import BelfryProtocol
import Foundation

// MARK: - server start|stop|restart, app open

extension Command {
    func server(socket: String) async throws -> String {
        switch parsed.positionals.first {
        case "start":
            try noExtraPositionals(1)
            return try await startServer(socket: socket)
        case "stop":
            try noExtraPositionals(1)
            return try await stopServer()
        case "restart":
            try noExtraPositionals(1)
            var rest = parsed
            rest.positionals.removeFirst()
            return try await Command(parsed: rest, json: json, context: context, client: client, instance: instance,
                                     clientName: clientName).handoff()
        case nil:
            throw UsageError("server takes start, stop or restart")
        case let other?:
            throw UsageError("server takes start, stop or restart, not \(other)")
        }
    }

    /// Kickstarts the login item's job; it never registers one.
    func startServer(socket: String) async throws -> String {
        let label = BelfryInstance.serviceLabel(instance)
        let answering = await ServerControl.answeringPID(client)
        switch ServerControl.startPlan(answeringPID: answering, job: await context.launchd.job(label: label)) {
        case .alreadyRunning(let pid):
            return json ? try BelfryCLI.encode(ServerResult(state: "running", pid: pid)) : "already running (pid \(pid))\n"
        case .notRegistered:
            throw CLIFailure(code: .failed, message: BelfryInstance.isBuiltIn(instance) && BelfryInstanceRegistry.Layout.current == .macOS
                ? ServerControl.notRegisteredMessage(BelfryInstance.variantLabel(instance))
                : "\(label) isn't registered: run `\(context.cliName) instance create \(instance) --install` (a person, or with the user's go-ahead), or run belfry-host --instance \(instance) by hand")
        case .unknown:
            throw CLIFailure(code: .failed, message: "can't ask \(BelfryInstanceRegistry.Layout.current == .macOS ? "launchd" : "systemd") about \(label)")
        case .kickstart:
            do {
                try await context.launchd.kickstart(label: label)
            } catch {
                throw CLIFailure(code: .failed, message: "\(error)")
            }
        }
        for _ in 0...ServerControl.attempts {
            if let pid = await ServerControl.answeringPID(client), pid != 0 {
                return json ? try BelfryCLI.encode(ServerResult(state: "started", pid: pid)) : "started (pid \(pid))\n"
            }
            try await context.sleep(ServerControl.interval)
        }
        throw CLIFailure(code: .timedOut, message: "\(BelfryInstanceRegistry.Layout.current == .macOS ? "launchd" : "systemd") started \(label) but nothing answers on \(socket) yet")
    }

    /// SIGTERM to the answering server after the checks: not from inside an agent terminal, and
    /// a person said yes (asked on a terminal when shells run) or passed `--yes`.
    func stopServer() async throws -> String {
        let cli = context.cliName
        let report: BelfryStatusReport
        do {
            report = try await client.serverStatus()
        } catch let error as LocalTierError {
            if case .unavailable = error {
                return json ? try BelfryCLI.encode(ServerResult(state: "stopped", pid: nil)) : "not running\n"
            }
            throw error
        }
        if let agent = try await insideAgentTerminal() {
            throw CLIFailure(code: .failed, message: "a process inside agent terminal \(agent.id) can't stop the server")
        }
        if instance == BelfryInstance.prod, let legacy = BelfryVariant.prod.legacyLaunchAgentLabel,
           await context.launchd.job(label: legacy).pid == report.pid {
            throw CLIFailure(code: .failed,
                             message: "install-agent.sh's \(legacy) runs this server and launchd would start it again; remove it with scripts/install-agent.sh --uninstall, or turn on Run belfry-host at login in Belfry.app")
        }
        let running = report.terminals.running
        if !parsed.has("yes") {
            guard context.isInteractive() else {
                throw CLIFailure(code: .failed,
                                 message: "`\(cli) server stop` ends every shell: run it in a terminal on this Mac, or pass --yes")
            }
            if running > 0 {
                context.write(ServerControl.stopQuestion(runningShells: running) + " [y/N] ")
                let answer = await context.readLine()?.trimmingCharacters(in: .whitespaces).lowercased()
                guard answer == "y" || answer == "yes" else {
                    throw CLIFailure(code: .failed, message: "not stopped")
                }
            }
        }
        let client = self.client
        let sleep = context.sleep
        let result: ServerControl.StopResult
        do {
            result = try await ServerControl.stop(pid: report.pid, stopper: context.stopper,
                                                  answering: { await ServerControl.answeringPID(client) }, pause: sleep)
        } catch let error as LocalTierError {
            throw error
        } catch {
            throw CLIFailure(code: .failed, message: "can't stop pid \(report.pid): \(error)")
        }
        switch result {
        case .stopped:
            if json { return try BelfryCLI.encode(ServerResult(state: "stopped", pid: report.pid)) }
            return "stopped \(context.variant.hostExecutableName) (pid \(report.pid))"
                + (running == 0 ? "\n" : ", ending \(running) shell\(running == 1 ? "" : "s")\n")
        case .changed:
            throw CLIFailure(code: .failed, message: "the running server changed; check `\(cli) status` and try again")
        case .stillAnswering:
            throw CLIFailure(code: .timedOut, message: "pid \(report.pid) is still answering after SIGTERM")
        }
    }

    /// The running agent terminal this process descends from (or `BELFRY_TERMINAL_ID` names).
    /// Same-user processes can get around it, as with the server's admin check: it keeps agents
    /// from stopping the server by mistake.
    func insideAgentTerminal() async throws -> TerminalInfo? {
        let ownID = context.environment[BelfryEnvironment.terminalID].flatMap { $0.isEmpty ? nil : $0 }
        return ServerControl.agentTerminal(lineage: context.lineage(), ownID: ownID,
                                           terminals: try await client.terminals(labels: [:]))
    }

    func app() async throws -> String {
        guard parsed.positionals.first == "open" else {
            throw UsageError(parsed.positionals.first.map { "app takes open, not \($0)" } ?? "app takes open")
        }
        try noExtraPositionals(1)
        let window: AppLink.Window
        switch (parsed.has("pairing"), parsed.has("devices")) {
        case (true, true): throw UsageError("--pairing or --devices, not both")
        case (true, false): window = .pairing
        case (false, true): window = .devices
        case (false, false): window = .status
        }
        if window == .pairing {
            // Showing Pair a Device opens the server's pairing window, so it needs what `pair` does.
            guard context.isInteractive() else {
                throw CLIFailure(code: .failed,
                                 message: "`\(context.cliName) app open --pairing` needs a person: run it in a terminal on this Mac")
            }
            if let agent = try? await insideAgentTerminal() {
                throw CLIFailure(code: .failed, message: "a process inside agent terminal \(agent.id) can't open pairing")
            }
        }
        let variant = context.variant
        let link = AppLink(window: window)
        do {
            try await context.appOpener.open(link.url(variant), bundleIdentifier: variant.bundleIdentifier)
        } catch AppOpenerError.notInstalled {
            throw CLIFailure(code: .notFound,
                             message: "\(variant.displayName).app (\(variant.bundleIdentifier)) isn't installed")
        } catch AppOpenerError.failed(let why) {
            throw CLIFailure(code: .failed, message: "can't open \(variant.displayName).app: \(why)")
        }
        return json ? try BelfryCLI.encode(["url": link.url(variant).absoluteString]) : ""
    }
}

struct ServerResult: Encodable {
    var state: String
    var pid: Int32?
}
