// main.swift

import BelfryClient
import BelfryProtocol
import BelfryServer
import BelfryShell
import BelfryWeb
import Darwin
import Foundation

let usage = """
    usage: belfry-host [--port N] [--tailnet-port N] [--origin URL] [--owner LOGIN] [--data DIR] [--socket PATH] [--local-only]

    Serves this Mac's shells to its owner's browser. Put Tailscale Serve in front:
      tailscale serve --bg --https=8446 http://127.0.0.1:7620

      --port N          loopback port for the web UI (default 7620)
      --tailnet-port N  the HTTPS port Tailscale Serve listens on (default 8446)
      --origin URL      the exact origin browsers use (default https://<this Mac's tailnet name>:<tailnet-port>)
      --owner LOGIN     the tailnet login allowed in (default: the login this Mac's Tailscale is signed in as)
      --data DIR        where passkeys and status.json (the running terminals, for
                        scripts/install-agent.sh) are kept (default ~/Library/Application Support/Belfry)
      --socket PATH     the local tier's Unix socket, for the `belfry` CLI; its folder must be
                        yours with mode 0700 (default <data>/run/belfry.sock). Shells get it as BELFRY_SOCKET
      --local-only      no Tailscale: http://localhost:<port> only, for trying it on this Mac
    """

struct Options {
    var port: UInt16 = 7620
    var tailnetPort: UInt16 = 8446
    var origin: String?
    var owner: String?
    var data = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Belfry")
    var socket: String?
    var localOnly = false
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("belfry-host: \(message)\n".utf8))
    exit(2)
}

func port(_ text: String, _ flag: String) -> UInt16 {
    guard let number = UInt16(text) else { fail("bad \(flag) \(text)") }
    return number
}

func parseOptions() -> Options {
    var options = Options()
    var arguments = CommandLine.arguments.dropFirst()
    func value(_ flag: String) -> String {
        guard let value = arguments.popFirst() else { fail("\(flag) needs a value") }
        return value
    }
    while let argument = arguments.popFirst() {
        switch argument {
        case "--port": options.port = port(value(argument), argument)
        case "--tailnet-port": options.tailnetPort = port(value(argument), argument)
        case "--origin": options.origin = value(argument)
        case "--owner": options.owner = value(argument)
        case "--data": options.data = URL(fileURLWithPath: value(argument))
        case "--socket": options.socket = value(argument)
        case "--local-only": options.localOnly = true
        case "-h", "--help":
            print(usage)
            exit(0)
        default: fail("unknown option \(argument)\n\(usage)")
        }
    }
    return options
}

struct TailnetSelf {
    var dnsName: String
    var login: String
}

/// What this Mac's Tailscale says about itself: its MagicDNS name and the signed-in login. The
/// libraries never run `tailscale`; this executable does and hands the JSON to `TailnetStatus`.
func tailnetSelf() -> TailnetSelf? {
    let candidates = ["/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale",
                      "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]
    guard let binary = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: binary)
    process.arguments = ["status", "--json"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return nil }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard let status = try? TailnetStatus(json: data), let login = status.me.login else { return nil }
    return TailnetSelf(dnsName: status.me.dnsName, login: login)
}

setvbuf(stdout, nil, _IOLBF, 0)
let options = parseOptions()
let serverName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName

let owner: String?
let relyingParty: WebAuthnRelyingParty
if options.localOnly {
    owner = nil
    relyingParty = WebAuthnRelyingParty(id: "localhost", origin: options.origin ?? "http://localhost:\(options.port)")
} else {
    let tailnet = tailnetSelf()
    guard let login = options.owner ?? tailnet?.login else {
        fail("can't read Tailscale status; pass --owner and --origin, or --local-only")
    }
    let origin: String
    if let explicit = options.origin {
        origin = explicit
    } else if let tailnet {
        origin = "https://\(tailnet.dnsName)" + (options.tailnetPort == 443 ? "" : ":\(options.tailnetPort)")
    } else {
        fail("can't read Tailscale status; pass --origin")
    }
    guard let host = URL(string: origin)?.host else { fail("bad --origin \(origin)") }
    owner = login
    relyingParty = WebAuthnRelyingParty(id: host, origin: origin)
}

let authenticator: WebAuthenticator
do {
    authenticator = try WebAuthenticator(configuration: .init(
        ownerLogin: owner, relyingParty: relyingParty, serverName: serverName,
        credentialsFile: options.data.appendingPathComponent("passkeys.json")))
} catch {
    fail("\(error)")
}

let statusFile = TerminalStatusFile(url: options.data.appendingPathComponent("status.json"))
let writeStatus: @Sendable ([TerminalInfo]) -> Void = { [statusFile] terminals in
    do {
        try statusFile.write(terminals)
    } catch {
        FileHandle.standardError.write(Data("belfry-host: can't write \(statusFile.url.path): \(error)\n".utf8))
    }
}
let socketPath = options.socket ?? options.data.appendingPathComponent("run/belfry.sock").path
do {
    try FileManager.default.createDirectory(at: options.data, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    try BelfryLocalServer.prepareFolder((socketPath as NSString).deletingLastPathComponent)
} catch {
    fail("\(error)")
}

var shellConfiguration = ShellProvider.Configuration.currentUser()
shellConfiguration.onChange = writeStatus
// Shells reach this server's local tier with the `belfry` CLI, which sits beside belfry-host.
shellConfiguration.environment[BelfryEnvironment.socket] = socketPath
if let folder = Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent(),
   FileManager.default.isExecutableFile(atPath: folder.appendingPathComponent("belfry").path) {
    shellConfiguration.environment["PATH"] = folder.path + ":" + (shellConfiguration.environment["PATH"] ?? "/usr/bin:/bin")
}
let shells = ShellProvider(configuration: shellConfiguration)
writeStatus([])

let web: BelfryWebServer
do {
    web = try BelfryWebServer(configuration: .init(host: "127.0.0.1", port: options.port),
                              provider: shells, authenticator: authenticator)
} catch {
    fail("\(error)")
}

let local = BelfryLocalServer(configuration: .init(socketPath: socketPath,
                                                   info: ServerInfo(name: serverName, serverVersion: "belfry-host", keyHash: "")),
                              provider: shells)

let (stopSignals, stop) = AsyncStream.makeStream(of: Void.self)
let (localStop, stopLocal) = AsyncStream.makeStream(of: Void.self)
signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let signalSources = [SIGINT, SIGTERM].map { number in
    let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
    source.setEventHandler { stop.yield() }
    source.resume()
    return source
}

let setupCode = await authenticator.currentSetupCode
let passkeys = await authenticator.status(cookieHeader: nil).passkeyCount
do {
    try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask {
            do {
                try await local.run(until: {
                    for await _ in localStop { return }
                })
            } catch {
                stop.yield()
                throw error
            }
        }
        group.addTask {
            defer { stopLocal.finish() }
            try await web.run(onListening: { addresses in
                print("""
                    Belfry on \(serverName)
                      listening  \(addresses.joined(separator: ", ")) (loopback only)
                      open       \(relyingParty.origin)
                      owner      \(owner ?? "anyone on this Mac (--local-only)")
                      passkeys   \(passkeys)
                      setup code \(setupCode ?? "none") (enter it in the browser to add a passkey)
                      local tier \(socketPath) (BELFRY_SOCKET in its shells, for the belfry CLI)
                    """)
                if !options.localOnly {
                    print("  tailnet    tailscale serve --bg --https=\(options.tailnetPort) http://127.0.0.1:\(options.port)")
                }
            }, until: {
                var iterator = stopSignals.makeAsyncIterator()
                _ = await iterator.next()
                let running = await shells.terminals().filter { $0.state == .running }.count
                print("belfry-host: stopping, ending \(running) shell\(running == 1 ? "" : "s")")
            })
        }
        try await group.waitForAll()
    }
} catch {
    statusFile.remove()
    fail("\(error)")
}
statusFile.remove()
withExtendedLifetime(signalSources) {}
