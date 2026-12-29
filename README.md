# Belfry

![Belfry: a neon bell tower with bats and a terminal prompt, linked to a laptop](Artwork/readme-banner.png)

Where the bats live: a Swift package that serves terminals (PTYs) over a secure HTTP API, and
the client to reach them from another Mac. Its first consumer is
Batty, a macOS terminal multiplexer.

| Product | What it is |
|---|---|
| `BelfryProtocol` | REST models, the binary `StreamFrame` format, protocol version negotiation |
| `BelfryIdentity` | Key pins, paired devices and their permissions |
| `BelfryServer` | REST + WebSocket terminal streams on [PhotonHTTP](https://github.com/brennanMKE/PhotonHTTP), mutual TLS with self-signed, key-pinned certificates; the local tier on a Unix socket for same-user clients (`BelfryLocalServer`) |
| `BelfryClient` | List, create, attach to (controller or read-only observer), detach from and end terminals on another Mac |
| `BelfryShell` | A `PTYProvider` that runs the user's shell on real PTYs (the only target that spawns processes) |
| `BelfryWeb` | The browser UI: terminals in xterm.js, behind Tailscale identity and passkey sign-in |
| `BelfryCLIKit` | The `belfry` CLI's verbs, parsing, output and exit codes, and its Unix socket client |
| `belfry` | The agent CLI for a server's local tier ([`docs/agent-cli.md`](docs/agent-cli.md)) |
| `belfry-host` | Serves this Mac's shells to its owner's browser on the tailnet, and its local tier to `belfry` |
| `belfry-host-beta`, `belfry-beta` | The same programs built as Belfry Beta: their own ports, data folder and socket, to run beside prod |

The libraries never spawn processes: terminals come from a `PTYProvider` the host app supplies.
`BelfryShell` is that provider for `belfry-host`.
Trust is key pinning: certificates are self-signed and only the peer's public-key hash is
trusted.

## Status

Early prototype. Server and client run end to end over mutual TLS with self-signed, key-pinned
identities. `belfry-host` serves real shells to a browser on the tailnet (milestone M0) and its local tier
to the `belfry` CLI over a Unix socket (M3), and the paired-device API Batty connects to, with
Bonjour discovery and `belfry pair`. Work is tracked in [`issues/`](issues/Issues.md). The contract Batty relies on is in [`docs/batty-integration.md`](docs/batty-integration.md). How pairing works, compared with SSH keys, is in [`docs/pairing.md`](docs/pairing.md). See [`docs/plan.md`](docs/plan.md) for the plan, decisions and phases.

## Requirements

macOS 15+, Swift 6.2 toolchain (Swift 6 language mode).

```bash
swift build
swift test
```

## Use this Mac's terminals from another Mac

Both Macs need Tailscale, signed in as the same user, with HTTPS certificates on.

```bash
swift build -c release
.build/release/belfry-host
tailscale serve --bg --https=7620 http://127.0.0.1:7621
```

`belfry-host` prints the URL and a one-time setup code (also shown in Belfry.app's Status window
and by `belfry web setup-code`; `--new` makes another). Open the URL on the other Mac, enter
the code and create a passkey; after that, sign in with the passkey. Only the tailnet login this
Mac's Tailscale is signed in as gets in (`--owner` to change it), and the web listener binds to
loopback only, so nothing reaches it except through Tailscale Serve. Passkeys are kept in
`~/Library/Application Support/Belfry/passkeys.json`.

`--tailnet-port` must match the HTTPS port Tailscale Serve listens on, because passkeys are
bound to the exact origin (default 7620, the web UI's loopback port is 7621). `--local-only`
tries it on this Mac at `http://localhost:7621`.

To keep it running, install it as a launchd agent: it starts at login, restarts if it exits, and
is shared on the tailnet at port 7620 (local port 7621, since Tailscale Serve holds 7620):

```bash
scripts/install-agent.sh              # build, install, start; run again to upgrade (keeps shells)
cat ~/Library/Logs/Belfry/belfry-host.log   # URL and setup code
scripts/install-agent.sh --check      # list the terminals a restart would end
scripts/install-agent.sh --uninstall
```

Upgrading keeps every shell: when the agent is running, the script installs the new binaries and
runs `belfry handoff`, which has the running belfry-host check the new binary and then exec it in
place (same pid, so launchd and every shell carry on; browsers and clients reconnect and get a
replay). `belfry handoff` (or `kill -USR1 <pid>`) does the same any time, and
`belfry handoff --executable <path>` runs another build. When a hand-off can't happen (an agent
older than hand-off, changed ports, or `--restart`), and when uninstalling, the script stops
belfry-host, which ends its shells. When the agent is serving
terminals, the script lists them (id, how long they have run, title and command) and asks
`Restart anyway? [y/N]` before it stops anything. Pass `--yes` (or `--force`) to skip the
question; without a terminal to ask on, it refuses unless given. It learns the terminals from
`~/Library/Application Support/Belfry/status.json`, which belfry-host rewrites (0600, ids, titles,
commands, pids and start times, never terminal input or output) whenever a terminal starts,
exits or changes its title, and removes on exit; nothing about it is served over HTTP. On
SIGTERM belfry-host logs how many shells it is ending.

## Connect from Batty (paired devices)

`belfry-host` also serves the paired-device API that Batty's remote Tabs use: mutual TLS on every
interface at port 7622 (`--api-port`; `--api-off` to turn it off), advertised over Bonjour as
`_belfry._tcp` (`--no-advertise` to skip). Its device key is `device.key` and the devices allowed
in are `paired-devices.json`, both in the data folder. Nothing is trusted but each side's
public-key pin: no CA, no hostname check. The first connection from a Mac that isn't on the
Bonjour network goes over Tailscale to the mini's MagicDNS name, port 7622 (Tailscale Serve
isn't involved; the port is reached directly). macOS may ask once whether belfry-host may accept
incoming connections.

To pair a Mac running Batty, run `belfry pair` in a terminal on the server Mac (Terminal, Batty,
Screen Sharing, or a Belfry browser shell on it):

```bash
belfry pair                  # opens a two-minute window (--for 600 for longer)
```

`belfry pair` first prints every address the server can be added at, the recommended one first
(the tailnet name, e.g. `<mini>.<tailnet>.ts.net:7622`), and the next step: in Batty, Settings ›
Remote Terminals › Add Server…, enter that address (or pick it from the Bonjour list). When Batty
connects, `belfry pair` shows the device's name, key-pin prefix and a 4-digit PIN in large digits;
type the PIN in Batty. It ends by itself once the device has paired; it never starts or stops the server, and Ctrl-C closes only the pairing window (`belfry urls` prints the addresses at any
time). Then:

```bash
belfry devices                                   # paired devices and their permissions
belfry devices permissions 30d36a80 +observeLocal  # by the start of the pin
belfry devices unpair 30d36a80
```

Pairing and device changes need a person at a terminal: the CLI refuses when stdin or stdout isn't
one, and belfry-host refuses them from processes running inside agent terminals. `belfry-host
--pair` still opens a window at startup and asks on its own stdin. Each variant (prod, beta) has
its own ports, key and paired devices: see `docs/batty-integration.md`.

## A Mac that is only a client

A Mac that reaches other machines' servers, and never runs one, needs only the `belfry` command.
From the first release after 0.2.5 it installs on its own (`brew install brennanMKE/tap/belfry`, or
the notarized zip on [the download page](https://belfry.sstools.co/download.html#cli)); until
then, `swift build -c release --product belfry`. Run `belfry pair` on the host (or **Pair a
Device** in Belfry.app; `belfry pair --instance beta` for a Linux beta server), then on the
client:

```bash
belfry hosts pair mini.example.ts.net --name mini   # type the PIN the host shows; port 7622, beta 7632
belfry hosts default mini
belfry list                                          # the default host's terminals, by number
belfry attach --new                                  # a new terminal there, in this window
belfry control 2                                     # drive terminal 2
belfry observe 3                                     # watch terminal 3, read only
```

The guide: [`docs/client-only.md`](docs/client-only.md).

## Belfry Beta beside prod

`belfry-host-beta` and `belfry-beta` are the same code as `belfry-host` and `belfry` with the beta
variant compiled in (there is no flag to switch), so a development build runs on the same Mac as
the installed prod agent without touching its data:

| | prod | beta |
|---|---|---|
| Executables | `belfry-host`, `belfry` | `belfry-host-beta`, `belfry-beta` |
| Web UI, loopback / tailnet | 7621 / 7620 | 7631 / 7630 |
| Paired-device API | 7622 | 7632 |
| Data | `~/Library/Application Support/Belfry/` | `~/Library/Application Support/co.sstools.Belfry.beta/` |
| Socket | `<data>/run/belfry.sock` | the same, in beta's data folder |
| Log subsystem | `co.sstools.Belfry` | `co.sstools.Belfry.beta` |
| Bonjour TXT `variant` | `prod` | `beta` |

```bash
swift build -c release --product belfry-host-beta
swift build -c release --product belfry-beta
.build/release/belfry-host-beta --local-only          # in the foreground; Ctrl-C stops it
.build/release/belfry-beta pair                         # in another terminal; its own socket by default
```

`belfry-beta status` (or `diagnostics`) reports what the running host serves: version, pid,
uptime, ports, key pin, terminals, limits, paired devices. Logs go to the unified log under the
variant's subsystem; pairing steps, TLS connections, refusals and terminal starts and exits are
kept (never codes, secrets or terminal I/O):

```bash
log stream --level info --predicate 'subsystem == "co.sstools.Belfry.beta"'
log show --last 1h --info --predicate 'subsystem == "co.sstools.Belfry.beta"' > belfry-beta.log
```

Each CLI talks to its own build's socket unless `--socket` or `BELFRY_SOCKET` (set in every shell
a host starts) says otherwise, and names itself in its help. `scripts/install-agent.sh` installs
prod only.

## The `belfry` CLI in belfry-host's shells

`belfry-host` also serves its local tier on a Unix socket,
`~/Library/Application Support/Belfry/run/belfry.sock` (in a folder only you can open; `--socket`
moves it), and every shell it starts has `BELFRY_SOCKET` set and `belfry` on its `PATH`
(`scripts/install-agent.sh` installs both binaries side by side). So in a browser shell, with no
setup:

```bash
belfry capabilities            # the verbs
belfry list                    # this Mac's belfry-host terminals
id=$(belfry create --display build --env-inherit -- make test)
belfry wait "$id" --exit --timeout 600
belfry output "$id" --lines 20
```

Only processes running as you can use the socket: the server checks each caller's uid, and
`belfry` checks the server's. Outside belfry-host's shells, `belfry` uses
`~/Library/Application Support/Belfry/run/belfry.sock` when neither `--socket` nor `BELFRY_SOCKET`
names one (`belfry-beta` uses beta's). See [`docs/agent-cli.md`](docs/agent-cli.md).

## Limits

So agents can't run a Mac out of terminals, each creator (a paired Mac, a local client
name such as the one `belfry` sends from `BELFRY_CLIENT`, or the browser) may have 64 running terminals (the server's user changes it with `belfry limits
per-device <N>` or in Belfry.app Settings, issue 0171), 16 of them started as
agents (the local tier's default), and may create 3 at once and then 6 a minute; the whole server
allows 128 running terminals and 30 creates a minute, and 8 observers per terminal. Ended terminals
don't count; their scrollback is cut to the last 64 KiB, and past 256 of them (or 64 MiB) the
oldest are forgotten. A refused create says which limit and when to retry. Details and the wire
format: [`docs/batty-integration.md`](docs/batty-integration.md), "Limits".

## Contributing

Agent and contributor guidance is in [`AGENTS.md`](AGENTS.md).
