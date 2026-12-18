# Belfry on Linux

`belfry-host` and `belfry` for aarch64 Linux with glibc (Raspberry Pi 5, Debian 13). Built on the
Mac; nothing to install on the Pi but the two binaries and a systemd user unit. There is no web UI
and no Bonjour on Linux: devices reach the paired-device API directly over the tailnet.

## Build (on the Mac)

```bash
scripts/linux/build.sh            # release; add --tests to also cross-compile the test target
```

It needs the swift.org 6.4.3 toolchain (`swiftly install 6.4.3`) and a Swift SDK for Ubuntu 24.04
aarch64 with libssl-dev. It uses PhotonHTTP's (`../PhotonHTTP/.build/linux-sdk/sdks`, read only) or
makes its own under `.build/linux-sdk`. The binaries land in `dist/linux-aarch64/`, stripped, with
the Swift runtime inside. On the Pi they need only glibc, libssl3 and zlib, which a stock Debian 13
has.

## Install (on the Pi)

```bash
mkdir -p ~/.local/bin ~/.config/systemd/user
cp belfry-host belfry ~/.local/bin/
cp belfry-host@.service ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now belfry-host@prod belfry-host@beta
sudo loginctl enable-linger "$USER"   # keep them running with nobody logged in
```

Each instance is one unit of the template, run as `belfry-host --instance <tag>`:

| Instance | Unit | Device API (mutual TLS, every interface) | Data |
|---|---|---|---|
| prod | `belfry-host@prod` | 7622 | `~/.local/share/belfry/instances/prod/data` |
| beta | `belfry-host@beta` | 7632 | `~/.local/share/belfry/instances/beta/data` |

(`$XDG_DATA_HOME` moves the data folder.) The data folder holds the device key (`device.key`,
0600: a software key, since there's no Secure Enclave, so anyone with this account or root can read
it), the paired devices and terminal records. The CLI reaches each host on its local socket,
`<data>/run/belfry.sock`. Another tag (`belfry instance create alpha --install`) gets its own
ports, data and unit.

Tailscale is read from `/usr/bin/tailscale` when it's there; nothing needs `tailscale serve`, since
there's no web UI to put behind it.

The unit caps memory at 512 MB (`MemoryMax`) for the host and every shell it serves together, and
restarts the host only after a crash (`belfry server stop` ends it for good); `systemctl --user
reload` hands off in place (see "Update in place"). Raise the cap with
`systemctl --user edit belfry-host@<tag>` on a Pi with room to spare.

## Update in place (issue 0167)

An update keeps every shell: the running host checks the new binary, then execs it with the same
pid (an exec hand-off), so systemd sees no exit, the shells stay its children and devices
reconnect and get the replay. Copy the new binaries over with `install` (it replaces the file; a
`cp` onto the running binary fails with "Text file busy"), then hand off:

```bash
install -m 755 belfry-host belfry ~/.local/bin/
belfry handoff --instance beta              # waits until the same pid answers as the new build
systemctl --user reload belfry-host@beta    # the same, through systemd (ExecReload sends SIGUSR1)
```

`belfry handoff` reports the outcome; `systemctl --user reload` returns at once, so read
`journalctl --user -u belfry-host@beta` for "handed off: N running and M ended terminals adopted".
The host runs the file at the unit's `ExecStart` path, so with no new binary there a reload
restarts the same build in place. A binary that can't adopt the running host's state (another
variant, a build without hand-off, not belfry-host) is refused, and the host serves on as it was.
`belfry handoff --executable /path/to/belfry-host` hands off to a binary somewhere else.

When the unit file changes (this one gained `ExecReload`), copy it first and run
`systemctl --user daemon-reload`; that doesn't touch the running host. A host started from a build
older than this one refuses the hand-off, so the first update to it is a restart, which ends
every shell: `systemctl --user restart belfry-host@beta`.

Only a restart or `belfry server stop` ends the shells. Prefer the hand-off whenever the host is
running.

## Pair a device

On the Pi (over SSH is fine):

```bash
belfry pair --instance beta
```

It doesn't start or stop the server: it checks that beta is running (if not, it says so, prints
`systemctl --user start belfry-host@beta` and exits non-zero), opens beta's pairing window and
prints where to add the server, for example:

```
Belfry beta is running on yoyo (systemd unit belfry-host@beta, up 4h 21m). This opens a 2-minute pairing window on it; the server keeps running whatever happens here.

Pairing is open until 9:54 PM.

Add this server on the other device at:
  yoyo.sawfish-byzantine.ts.net:7632  (recommended: tailnet name)
  100.101.102.103:7632                (tailnet IPv4)
  [fd7a:115c:a1e0::1234:5678]:7632    (tailnet IPv6)
  192.168.4.50:7632                   (LAN IPv4)

In Batty: Settings › Remote Terminals › Add Server…, enter yoyo.sawfish-byzantine.ts.net:7632
A 4-digit PIN will appear here when the device connects.

Waiting for a device. This ends by itself when the device pairs or the window closes. Ctrl-C closes the pairing window only; the server keeps running.
```

In Batty Beta on the Mac, add the server at the first address and pair; the Pi's terminal then
shows the device's name and a PIN in large digits. Type that PIN in Batty. `belfry pair` ends by
itself once the device is paired (`Paired "<device>". Pairing is closed; the server keeps
running.`) or the window runs out; Ctrl-C closes only the pairing window. `belfry urls --instance
beta` prints the same addresses at any time. Use `--instance prod` for prod (port 7622).

## Day to day

```bash
belfry instances                     # what runs here, and on which ports
belfry urls --instance beta          # how devices reach beta
belfry diagnostics --instance beta   # status, paired devices, limits
belfry server stop --instance beta   # ends every shell; systemd leaves it stopped
belfry server start --instance beta  # systemctl --user start belfry-host@beta
belfry handoff --instance beta       # restart in place, every shell kept (also `server restart`)
journalctl --user -u belfry-host@beta -f
```

Not on Linux yet: the web UI, Bonjour, the host and process data services (only `files/1` is
served), and account binding (untested).
