// BelfryHostMain.swift

import BelfryClient
import BelfryProtocol
import BelfryServer
import BelfryShell
import BelfryWeb
import Darwin
import Foundation
import Synchronization

/// belfry-host's command line. The executable picks the variant (`belfry-host` is `.prod`; there
/// is no variant flag) and with it the default instance; `--instance <tag>` serves another, and
/// every default (ports, data folder, socket, local-only, origin) comes from that instance's
/// registry entry (issue 0096).
public struct HostOptions: Sendable, Equatable {
    public var variant: BelfryVariant
    /// The `BelfryInstance` tag served.
    public var instance: String
    public var port: UInt16
    public var tailnetPort: UInt16
    public var origin: String?
    public var owner: String?
    public var data: URL
    public var socket: String?
    public var localOnly = false
    public var apiPort: UInt16
    public var apiOff = false
    public var advertise = true
    public var pair = false
    public var oidcIssuer: String?
    public var oidcAudience: String?
    /// Set only by a hand-off's exec (issue 0025): the fd of the previous image's state.
    public var adoptFD: Int32?

    public init(variant: BelfryVariant) {
        self.variant = variant
        instance = variant.defaultInstance
        port = variant.webPort
        tailnetPort = variant.tailnetPort
        data = variant.dataFolder
        apiPort = variant.apiPort
    }

    public init(variant: BelfryVariant, instance: BelfryInstance) {
        self.variant = variant
        self.instance = instance.tag
        port = instance.ports.web
        tailnetPort = instance.ports.tailnet
        apiPort = instance.ports.api
        data = instance.dataFolder
        if instance.socketPath != BelfryVariant.socketPath(in: instance.dataFolder) { socket = instance.socketPath }
        localOnly = instance.localOnly
        origin = instance.origin
    }

    public enum ParseError: Error, Equatable, CustomStringConvertible {
        case help
        case missingValue(String)
        case badValue(String, String)
        case unknown(String)
        case oidcNeedsBoth
        case instance(String)

        public var description: String {
            switch self {
            case .instance(let why): why
            case .help: "help"
            case .missingValue(let flag): "\(flag) needs a value"
            case .badValue(let flag, let value): "bad \(flag) \(value)"
            case .unknown(let flag): "unknown option \(flag)"
            case .oidcNeedsBoth: "--oidc-issuer and --oidc-audience go together"
            }
        }
    }

    /// `arguments` without the program name.
    public static func parse(_ arguments: [String], variant: BelfryVariant,
                             registry: BelfryInstanceRegistry = .current()) throws(ParseError) -> HostOptions {
        var tag = variant.defaultInstance
        if let index = arguments.firstIndex(of: "--instance") {
            guard index + 1 < arguments.count else { throw .missingValue("--instance") }
            tag = arguments[index + 1]
        }
        let instance: BelfryInstance
        do {
            guard let found = try registry.instance(tag) else {
                throw ParseError.instance("no instance \(tag): create it with `belfry instance create \(tag)`")
            }
            instance = found
        } catch let error as ParseError {
            throw error
        } catch {
            throw .instance("\(error)")
        }
        var options = HostOptions(variant: variant, instance: instance)
        var remaining = arguments[...]
        func value(_ flag: String) throws(ParseError) -> String {
            guard let value = remaining.popFirst() else { throw .missingValue(flag) }
            return value
        }
        func port(_ flag: String) throws(ParseError) -> UInt16 {
            let text = try value(flag)
            guard let number = UInt16(text) else { throw .badValue(flag, text) }
            return number
        }
        while let argument = remaining.popFirst() {
            switch argument {
            case "--instance": _ = try value(argument)
            case "--port": options.port = try port(argument)
            case "--tailnet-port": options.tailnetPort = try port(argument)
            case "--origin": options.origin = try value(argument)
            case "--owner": options.owner = try value(argument)
            // A leading `~` is expanded here: launchd doesn't, and Belfry.app's LaunchAgent plist names
            // the prod data folder that way.
            case "--data":
                options.data = URL(fileURLWithPath: (try value(argument) as NSString).expandingTildeInPath)
                if !arguments.contains("--socket") { options.socket = nil }
            case "--socket": options.socket = (try value(argument) as NSString).expandingTildeInPath
            case "--local-only": options.localOnly = true
            case "--api-port": options.apiPort = try port(argument)
            case "--api-off": options.apiOff = true
            case "--no-advertise": options.advertise = false
            case "--pair": options.pair = true
            case "--oidc-issuer": options.oidcIssuer = try value(argument)
            case "--oidc-audience": options.oidcAudience = try value(argument)
            case Handoff.adoptFlag:
                let text = try value(argument)
                guard let fd = Int32(text), fd > 2 else { throw .badValue(argument, text) }
                options.adoptFD = fd
            case "-h", "--help": throw .help
            default: throw .unknown(argument)
            }
        }
        guard (options.oidcIssuer == nil) == (options.oidcAudience == nil) else { throw .oidcNeedsBoth }
        return options
    }

    public var socketPath: String { socket ?? BelfryVariant.socketPath(in: data) }

    /// `arguments` without `--adopt-fd` and its value: what a hand-off passes on.
    public static func withoutAdoption(_ arguments: [String]) -> [String] {
        var kept: [String] = []
        var remaining = arguments[...]
        while let argument = remaining.popFirst() {
            if argument == Handoff.adoptFlag {
                _ = remaining.popFirst()
            } else {
                kept.append(argument)
            }
        }
        return kept
    }

    public static func usage(_ variant: BelfryVariant) -> String {
        let name = variant.hostExecutableName
        let data = variant.dataFolder.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
        return """
            usage: \(name) [--instance TAG] [--port N] [--tailnet-port N] [--origin URL] [--owner LOGIN] [--data DIR] [--socket PATH]
                   [--local-only] [--api-port N] [--api-off] [--no-advertise] [--pair]
                   [--oidc-issuer URL --oidc-audience ID]

            Serves this Mac's shells (\(variant.displayName)) to its owner's browser and paired devices.
            Put Tailscale Serve in front of the browser UI:
              tailscale serve --bg --https=\(variant.tailnetPort) http://127.0.0.1:\(variant.webPort)

              --instance TAG    which of this machine's servers to run (default \(variant.defaultInstance)); its ports, data folder
                                and socket come from `\(variant.cliExecutableName) instance create TAG` (alpha and gamma work
                                without it); the flags below override them
              --port N          loopback port for the web UI (default \(variant.webPort))
              --tailnet-port N  the HTTPS port Tailscale Serve listens on (default \(variant.tailnetPort))
              --origin URL      the exact origin browsers use (default https://<this Mac's tailnet name>:<tailnet-port>)
              --owner LOGIN     the tailnet login allowed in (default: the login this Mac's Tailscale is signed in as)
              --data DIR        passkeys, device key, paired devices and status.json (the running terminals,
                                for scripts/install-agent.sh) (default \(data))
              --socket PATH     the local tier's Unix socket, for the `\(variant.cliExecutableName)` CLI; its folder must be
                                yours with mode 0700 (default <data>/run/belfry.sock). Shells get it as BELFRY_SOCKET
              --local-only      no Tailscale: http://localhost:<port> only, for trying it on this Mac
              --api-port N      the paired-device API (mutual TLS), on every interface (default \(variant.apiPort); 0 picks one)
              --api-off         serve no paired-device API
              --no-advertise    don't advertise the API over Bonjour (_belfry._tcp)
              --pair            open a pairing window at startup; confirm codes on stdin when it is a terminal
              --oidc-issuer URL, --oidc-audience ID
                                bind the API to the owner's account (off by default; owner kept in <data>/account.json)

            `\(variant.cliExecutableName) handoff` (or SIGUSR1) restarts it in place, keeping every shell: after an update it
            execs the new binary with the same pid.
            """
    }
}

public enum BelfryHostMain {
    /// The whole executable: parse flags, start every server for `variant`, print where they
    /// are, run until SIGINT or SIGTERM.
    public static func run(variant: BelfryVariant) async -> Never {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == Handoff.checkFlag { answerHandoffCheck(arguments, variant: variant) }
        setvbuf(stdout, nil, _IOLBF, 0)
        let registry = BelfryInstanceRegistry.current()
        let options: HostOptions
        do {
            options = try HostOptions.parse(arguments, variant: variant, registry: registry)
            BelfryLogging.configure(subsystem: BelfryInstance.logSubsystem(options.instance))
        } catch .help {
            print(HostOptions.usage(variant))
            exit(0)
        } catch {
            fail(variant, "\(error)\n\(HostOptions.usage(variant))")
        }
        // First, so the state file is closed whatever happens next.
        let handedOff = options.adoptFD.map { Handoff.readState(fd: $0) }
        let serverName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName

        let owner: String?
        let relyingParty: WebAuthnRelyingParty
        if options.localOnly {
            owner = nil
            relyingParty = WebAuthnRelyingParty(id: "localhost", origin: options.origin ?? "http://localhost:\(options.port)")
        } else {
            let tailnet = TailscaleCLI.statusJSON().flatMap { try? TailnetStatus(json: $0) }
            guard let login = options.owner ?? tailnet?.me.login else {
                fail(variant, "can't read Tailscale status; pass --owner and --origin, or --local-only")
            }
            let origin: String
            if let explicit = options.origin {
                origin = explicit
            } else if let tailnet {
                origin = "https://\(tailnet.me.dnsName)" + (options.tailnetPort == 443 ? "" : ":\(options.tailnetPort)")
            } else {
                fail(variant, "can't read Tailscale status; pass --origin")
            }
            guard let host = URL(string: origin)?.host else { fail(variant, "bad --origin \(origin)") }
            owner = login
            relyingParty = WebAuthnRelyingParty(id: host, origin: origin)
        }

        var shell = ShellProvider.Configuration.currentUser()
        // Shells reach this host's local tier with the CLI, which sits beside the executable.
        if let folder = Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent(),
           FileManager.default.isExecutableFile(atPath: folder.appendingPathComponent(variant.cliExecutableName).path) {
            shell.environment["PATH"] = folder.path + ":" + (shell.environment["PATH"] ?? "/usr/bin:/bin")
        }
        let api = options.apiOff ? nil : HostConfiguration.API(
            port: options.apiPort,
            oidc: options.oidcIssuer.flatMap { issuer in
                options.oidcAudience.map { OIDCConfiguration(issuer: issuer, audience: $0) }
            },
            advertise: options.advertise, opensPairingAtStart: options.pair)
        let configuration = HostConfiguration(variant: variant, serverName: serverName, data: options.data,
                                              socketPath: options.socketPath, webPort: options.port,
                                              tailnetPort: options.localOnly ? nil : options.tailnetPort, relyingParty: relyingParty, owner: owner, api: api, shell: shell,
                                              instanceID: BelfryHost.handedOffInstanceID(handedOff) ?? ServerInfo.makeInstanceID(),
                                              instance: options.instance,
                                              registry: registersRunning(options, registry: registry) ? registry : nil)
        let host: BelfryHost
        do {
            host = try BelfryHost(configuration: configuration)
        } catch {
            fail(variant, "\(error)")
        }

        if let handedOff {
            let adoption = await host.adopt(handedOff)
            print("\(variant.hostExecutableName): handed off: \(adoption.running.count) running and \(adoption.ended.count) ended terminals adopted"
                + (adoption.failed.isEmpty ? "" : "; \(adoption.failed.count) failed: \(adoption.failed.joined(separator: "; "))"))
        }

        let stop = StopSignal()
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        signal(SIGUSR1, SIG_IGN)
        var signalSources = [SIGINT, SIGTERM].map { number in
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { stop.fire() }
            source.resume()
            return source
        }
        let usr1 = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        usr1.setEventHandler {
            Task {
                do {
                    let accepted = try await host.requestHandoff(LocalHandoffRequest())
                    print("\(variant.hostExecutableName): SIGUSR1: handing off to \(accepted.executable)")
                } catch {
                    print("\(variant.hostExecutableName): SIGUSR1: no hand-off: \(error)")
                }
            }
        }
        usr1.resume()
        signalSources.append(usr1)

        let setupCode = await host.authenticator.currentSetupCode
        let passkeys = await host.authenticator.status(cookieHeader: nil).passkeyCount
        let prompt = options.pair && isatty(STDIN_FILENO) == 1 ? PairingPrompt(host: host) : nil
        while true {
            await serve(host, options: options, variant: variant, setupCode: setupCode, passkeys: passkeys, prompt: prompt,
                        stop: stop)
            guard let executable = host.pendingHandoff else { break }
            print("\(variant.hostExecutableName): handing off to \(executable)")
            let failure = await host.execHandoff(arguments: arguments)
            print("\(variant.hostExecutableName): hand-off failed: \(failure); serving on")
            await host.provider.republish()
        }
        withExtendedLifetime(signalSources) {}
        exit(0)
    }

    /// Only a host serving the instance's own data folder writes its `running.json`, so a trial
    /// run with `--data` elsewhere can't stand in for it.
    static func registersRunning(_ options: HostOptions, registry: BelfryInstanceRegistry) -> Bool {
        guard let instance = try? registry.instance(options.instance) else { return false }
        return instance.dataFolder.standardizedFileURL.path == options.data.standardizedFileURL.path
    }

    static func serve(_ host: BelfryHost, options: HostOptions, variant: BelfryVariant, setupCode: String?, passkeys: Int,
                      prompt: PairingPrompt?, stop: StopSignal) async {
        do {
            try await host.run(onEvent: { event in
                switch event {
                case .ready(let ready):
                    printReady(ready, host: host, options: options, setupCode: setupCode, passkeys: passkeys)
                case .advertised(let registration):
                    let configuration = host.configuration
                    print("  bonjour    \(BelfryDiscovery.serviceType) \"\(registration.name)\" variant=\(configuration.variantLabel.rawValue) instance=\(configuration.instance)")
                case .advertiseFailed(let reason):
                    print("  bonjour    not advertised: \(reason)")
                case .pairing(let event):
                    printPairing(event, prompt: prompt, cli: host.configuration.cliCommand)
                }
            }, until: {
                await stop.wait()
                let running = await host.provider.terminals().filter { $0.state == .running }.count
                print("\(variant.hostExecutableName): stopping, ending \(running) shell\(running == 1 ? "" : "s")")
            })
        } catch {
            fail(variant, "\(error)")
        }
    }

    /// `--handoff-check <format>`: answers before anything else, so a running host can tell
    /// whether this binary can adopt its state before it execs it.
    static func answerHandoffCheck(_ arguments: [String], variant: BelfryVariant) -> Never {
        guard arguments.count == 2, let format = UInt32(arguments[1]), Handoff.readableVersions.contains(format) else {
            print("belfry-host handoff-check unsupported")
            exit(3)
        }
        print(Handoff.checkAnswer(variant: variant.rawValue))
        exit(0)
    }

    static func printReady(_ ready: BelfryHost.Ready, host: BelfryHost, options: HostOptions, setupCode: String?,
                           passkeys: Int) {
        let configuration = host.configuration
        var lines = [
            "\(configuration.variant.displayName) on \(configuration.serverName) (instance \(configuration.instance))",
            "  listening  \(ready.webAddresses.joined(separator: ", ")) (loopback only)",
            "  open       \(configuration.relyingParty.origin)",
            "  owner      \(configuration.owner ?? "anyone on this Mac (--local-only)")",
            "  passkeys   \(passkeys)",
            "  setup code \(setupCode ?? "none") (enter it in the browser to add a passkey; also in \(configuration.variantLabel.displayName) app › Status and `\(configuration.cliCommand) web setup-code`)",
            "  local tier \(ready.socketPath) (BELFRY_SOCKET in its shells, for `\(configuration.cliCommand)`)",
        ]
        if let port = ready.apiPort, let identity = host.identity {
            let paired = host.devices?.all().count ?? 0
            let protection = host.keyProtection.map { $0 == .secureEnclave ? "Secure Enclave" : "software" } ?? "?"
            lines.append("  device API port \(port) on every interface (mutual TLS; https://<this Mac's tailnet or .local name>:\(port))")
            lines.append("  key pin    \(identity.pin.hex.prefix(BelfryDiscovery.keyHashPrefixLength))… (\(protection) key)")
            lines.append("  paired     \(paired) device\(paired == 1 ? "" : "s")")
            if let oidc = configuration.api?.oidc { lines.append("  account    \(oidc.issuer) (audience \(oidc.audience))") }
        } else {
            lines.append("  device API off")
        }
        if !options.localOnly {
            lines.append("  tailnet    tailscale serve --bg --https=\(options.tailnetPort) http://127.0.0.1:\(options.port)")
        }
        print(lines.joined(separator: "\n"))
    }

    static func printPairing(_ event: PairingCoordinator.Event, prompt: PairingPrompt?, cli: String) {
        switch event {
        case .opened(let expiresAt):
            print("pairing: window open until \(expiresAt.formatted(date: .omitted, time: .standard))")
        case .request(let request):
            print("pairing: \"\(request.deviceName)\" (\(request.pin.hex.prefix(BelfryDiscovery.keyHashPrefixLength))…) shows code \(request.code)")
            if let prompt {
                prompt.offer(request)
            } else {
                print("pairing: confirm it with `\(cli) pair` in a terminal on this Mac")
            }
        case .pinIssued(let request):
            // Under launchd stdout is a log file: the PIN only goes to a person's terminal.
            let who = "\"\(request.deviceName)\" (\(request.keyPin.hex.prefix(BelfryDiscovery.keyHashPrefixLength))…)"
            if prompt != nil {
                print("pairing: \(who) wants to pair: type PIN \(request.pin) on it")
            } else {
                print("pairing: \(who) wants to pair by PIN: see `\(cli) pair` in a terminal on this Mac")
            }
        case .pinTryFailed(_, let triesLeft):
            print("pairing: wrong PIN, \(triesLeft) \(triesLeft == 1 ? "try" : "tries") left")
        case .clientConfirmed:
            print("pairing: the other device confirmed the code")
        case .paired(let device):
            print("pairing: paired \"\(device.name)\" (\(device.pin.hex.prefix(BelfryDiscovery.keyHashPrefixLength))…)")
        case .failed(_, let error):
            print("pairing: failed: \(error)")
        case .closed:
            print("pairing: window closed")
        }
    }

    static func fail(_ variant: BelfryVariant, _ message: String) -> Never {
        FileHandle.standardError.write(Data("\(variant.hostExecutableName): \(message)\n".utf8))
        exit(2)
    }
}

/// Confirms pairing codes typed on this host's terminal, for a host run in the foreground with
/// `--pair` (`belfry pair` does the same from any terminal on this Mac).
final class PairingPrompt: Sendable {
    private let latest = Mutex<PairingCoordinator.Request?>(nil)

    init(host: BelfryHost) {
        Task.detached { [weak self] in
            do {
                for try await line in FileHandle.standardInput.bytes.lines {
                    guard let self, let request = self.take() else { continue }
                    let answer = line.trimmingCharacters(in: .whitespaces).lowercased()
                    if answer == "y" || answer == "yes" {
                        do {
                            try await host.pairing?.confirm(request.id)
                        } catch {
                            print("pairing: can't confirm: \(error)")
                        }
                    } else {
                        await host.pairing?.reject(request.id)
                    }
                }
            } catch {}
        }
    }

    private func take() -> PairingCoordinator.Request? {
        latest.withLock { current in
            defer { current = nil }
            return current
        }
    }

    func offer(_ request: PairingCoordinator.Request) {
        latest.withLock { $0 = request }
        print("pairing: does \"\(request.deviceName)\" show \(request.code)? [y/N] ", terminator: "")
        fflush(stdout)
    }
}
