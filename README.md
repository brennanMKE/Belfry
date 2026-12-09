# Belfry

![Belfry: a neon bell tower with bats and a terminal prompt, linked to a laptop](Artwork/readme-banner.png)

Where the bats live: a Swift package that serves terminals (PTYs) over a secure HTTP API, and
the client to reach them from another Mac. Its first consumer is
Batty, a macOS terminal multiplexer.

| Product | What it is |
|---|---|
| `BelfryProtocol` | REST models, the binary `StreamFrame` format, protocol version negotiation |
| `BelfryIdentity` | Key pins, pairing codes, paired devices and their permissions |
| `BelfryServer` | REST + WebSocket terminal streams on [PhotonHTTP](https://github.com/brennanMKE/PhotonHTTP), mutual TLS with self-signed, key-pinned certificates |
| `BelfryClient` | List, create, attach to (controller or read-only observer), detach from and end terminals on another Mac |
| `BelfryShell` | A `PTYProvider` that runs the user's shell on real PTYs (the only target that spawns processes) |
| `BelfryWeb` | The browser UI: terminals in xterm.js, behind Tailscale identity and passkey sign-in |
| `BelfryCLIKit` | The `belfry` CLI's verbs, parsing, output and exit codes, over a `LocalTierClient` transport |
| `belfry` | The agent CLI for a server's local tier ([`docs/agent-cli.md`](docs/agent-cli.md)); its Unix socket transport waits on issue 0011 |
| `belfry-host` | Serves this Mac's shells to its owner's browser on the tailnet |

The libraries never spawn processes: terminals come from a `PTYProvider` the host app supplies.
`BelfryShell` is that provider for `belfry-host`.
Trust is key pinning: certificates are self-signed and only the peer's public-key hash is
trusted.

## Status

Early prototype. Server and client run end to end over mutual TLS with self-signed, key-pinned
identities. `belfry-host` serves real shells to a browser on the tailnet (milestone M0). Pairing
and discovery are not built yet; work is tracked in [`issues/`](issues/Issues.md). The contract Batty relies on is in [`docs/batty-integration.md`](docs/batty-integration.md). See [`docs/plan.md`](docs/plan.md) for the plan, decisions and phases.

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
.build/release/belfry-host --tailnet-port 8446
tailscale serve --bg --https=8446 http://127.0.0.1:7620
```

`belfry-host` prints the URL and a one-time setup code. Open the URL on the other Mac, enter
the code and create a passkey; after that, sign in with the passkey. Only the tailnet login this
Mac's Tailscale is signed in as gets in (`--owner` to change it), and the web listener binds to
loopback only, so nothing reaches it except through Tailscale Serve. Passkeys are kept in
`~/Library/Application Support/Belfry/passkeys.json`.

`--tailnet-port` must match the HTTPS port Tailscale Serve listens on, because passkeys are
bound to the exact origin. `--local-only` tries it on this Mac at `http://localhost:7620`.

To keep it running, install it as a launchd agent: it starts at login, restarts if it exits, and
is shared on the tailnet at port 7620 (local port 7621, since Tailscale Serve holds 7620):

```bash
scripts/install-agent.sh              # build, install, start; run again to upgrade
cat ~/Library/Logs/Belfry/belfry-host.log   # URL and setup code
scripts/install-agent.sh --check      # list the terminals a restart would end
scripts/install-agent.sh --uninstall
```

Upgrading or uninstalling stops belfry-host, which ends its shells. When the agent is serving
terminals, the script lists them (id, how long they have run, title and command) and asks
`Restart anyway? [y/N]` before it stops anything. Pass `--yes` (or `--force`) to skip the
question; without a terminal to ask on, it refuses unless given. It learns the terminals from
`~/Library/Application Support/Belfry/status.json`, which belfry-host rewrites (0600, ids, titles,
commands, pids and start times, never terminal input or output) whenever a terminal starts,
exits or changes its title, and removes on exit; nothing about it is served over HTTP. On
SIGTERM belfry-host logs how many shells it is ending.

## Contributing

Agent and contributor guidance is in [`AGENTS.md`](AGENTS.md).
