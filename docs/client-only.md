# A Mac that is only a client

A laptop that reaches Mac minis and Raspberry Pis, and never runs a server, needs only the
`belfry` command: not Belfry.app, not belfry-host. With no server on the Mac, `belfry` leads with
the commands for paired hosts and says so when a verb needs a server here
([agent-cli.md](agent-cli.md), "A machine without a server").

## Install

The standalone command needs macOS 15 or later. It ships with the first release after Belfry
0.2.5; until then, build it from source (below).

With Homebrew:

```bash
brew install brennanMKE/tap/belfry
brew upgrade belfry          # later, to update
```

Or from the zip. `https://belfry.sstools.co/downloads/belfry-cli.json` names the current version
and the zip's SHA-256:

```bash
curl -fLO https://belfry.sstools.co/downloads/belfry-cli-X.Y.Z.zip
shasum -a 256 belfry-cli-X.Y.Z.zip     # must match the manifest's sha256
unzip belfry-cli-X.Y.Z.zip
sudo mv belfry /usr/local/bin/          # or any folder on PATH, such as ~/bin
```

It is signed with a Developer ID and notarized. A bare command can't carry its ticket, so
Gatekeeper checks it online the first time it runs after a browser download. Batty 1.7.0, coming
next, will offer to install and update it in its Settings.

From source:

```bash
swift build -c release --product belfry
cp .build/release/belfry /usr/local/bin/
```

## Pair with a host

On the host, open a pairing window. It prints the addresses to use, the tailnet name first, and
then shows a 4-digit PIN when this Mac connects:

| Host | Command |
|---|---|
| Mac | `belfry pair`, or **Pair a Device** in Belfry's menu |
| Linux | `belfry pair` (prod), `belfry pair --instance beta` (beta) |

On this Mac, pair by that address and type the PIN the host shows:

```bash
belfry hosts pair mini.example.ts.net --name mini
belfry hosts pair pi.example.ts.net:7632 --name pi-beta   # a beta server
belfry hosts default mini
belfry hosts                                               # the paired hosts
```

Without a port, `belfry` uses 7622, the prod API port; a beta server listens on 7632. The name
defaults to the server's own. `belfry` and Batty on the same Mac share one pairing, so a host
Batty already paired is in `belfry hosts` too (`belfry-beta` and Batty Beta share another).

## Use its terminals

```bash
belfry list                 # the default host's terminals, by number
belfry list --host pi-beta  # another paired host
belfry attach --new         # a new terminal on the default host, driven in this window
belfry control 2            # drive terminal 2; --take if another client controls it
belfry observe 3            # watch terminal 3, read only
```

`--host <name>` picks another paired host for any of them. Type `~.` at the start of a line to
leave an attached window (`~~` sends one `~`); the terminal keeps running. `belfry help <verb>`
has every flag.

## Read a host's data

`belfry data` streams a host's data services as one JSON object per line, for scripts:

```bash
belfry data host --once                    # the default host's CPU, memory, load, uptime
belfry data processes --host pi-beta       # its process table, every second
belfry data host | jq -c '.data.cpu.aggregatePercent'
```

With no server on this Mac it reads the default paired host; `--host <name>` picks another.
`processes` needs the device's `controlOwn` permission on that host; `host` is also offered to
devices that may only observe. `examples/data-monitor/` has a btop-style view in Python and in Go
built on it. Line format, services and exit codes: [agent-cli.md](agent-cli.md), "Data services".
