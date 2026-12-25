# Belfry on Linux

`belfry-host` and `belfry` for aarch64 Linux with glibc (Raspberry Pi 5, Debian 13). Built on the
Mac; nothing to install on the Pi but the two binaries and a systemd user unit. There is no web UI
and no Bonjour on Linux: devices reach the paired-device API directly over the tailnet.

Each release has packages (issue 0175; `scripts/RELEASE.md`, "Linux packages"): a .deb and an .rpm
for each of `belfry` (the CLI) and `belfry-host` (the server, which depends on `belfry`), and a
tarball with both for any other distro. They need glibc 2.38 or newer (Debian 13, Raspberry Pi OS
on Debian 13, Ubuntu 24.04, Fedora 40 and later), OpenSSL 3, zlib and libstdc++.

## Install from a package

```bash
sudo apt install ./belfry_X.Y.Z-1_arm64.deb ./belfry-host_X.Y.Z-1_arm64.deb    # Debian, Ubuntu, Raspberry Pi OS
sudo dnf install ./belfry-X.Y.Z-1.aarch64.rpm ./belfry-host-X.Y.Z-1.aarch64.rpm  # Fedora, RHEL
sha256sum -c --ignore-missing SHA256SUMS                                         # before installing
```

The binaries go in `/usr/bin` and the unit template in `/usr/lib/systemd/user/belfry-host@.service`.
Installing starts nothing. Each user who serves terminals runs, once:

```bash
systemctl --user enable --now belfry-host@prod
sudo loginctl enable-linger "$USER"   # keep it running with nobody logged in
```

Another instance: `belfry instance create alpha`, then `systemctl --user enable --now
belfry-host@alpha`. Leave out `--install`, which writes its own template to
`~/.config/systemd/user/` and so overrides the packaged one.

**Upgrade** the same way (`apt install` or `dnf upgrade` with the new files). The running host
keeps running the old build until you hand off, which keeps every shell:

```bash
systemctl --user daemon-reload        # only matters when the unit file changed
belfry handoff --instance prod        # or: systemctl --user reload belfry-host@prod
```

**Remove**: stop and disable your instances first (`systemctl --user disable --now
belfry-host@prod`), since removing the package stops nothing and, once the unit file is gone,
`systemctl --user disable` can't find it. Then `sudo apt remove belfry-host belfry` (or `dnf
remove`). The data folder, `~/.local/share/belfry`, stays until you delete it.

## Move from a manual install to the packages

A unit in `~/.config/systemd/user/` overrides the packaged one in `/usr/lib/systemd/user/`, and
`~/.local/bin` usually comes before `/usr/bin` on PATH, so a machine set up by hand (below) keeps
running its own copies until they are gone. Move over without ending a shell; the data folder
(`~/.local/share/belfry`, with the device key and paired devices) isn't touched:

```bash
sudo apt install ./belfry_X.Y.Z-1_arm64.deb ./belfry-host_X.Y.Z-1_arm64.deb
rm ~/.config/systemd/user/belfry-host@.service ~/.local/bin/belfry ~/.local/bin/belfry-host
systemctl --user daemon-reload                     # the running hosts keep running
hash -r                                            # the shell forgets ~/.local/bin/belfry
for tag in prod beta; do                           # the tags you run: belfry instances
  belfry handoff --instance $tag --executable /usr/bin/belfry-host
  systemctl --user reenable belfry-host@$tag       # its link now names the packaged unit
done
```

Remove only those three files: not `~/.config/systemd/user` (it holds the enable links and any
`systemctl --user edit` drop-ins in `belfry-host@<tag>.service.d/`) and never `~/.local/share/belfry`.
`belfry handoff` without `--executable` would look for the binary at the path the host was started
from, which is gone.

## Build (on the Mac)

```bash
scripts/linux/build.sh            # release; add --tests to also cross-compile the test target
```

`--output DIR` puts the binaries elsewhere; `scripts/linux/package.sh` makes the packages from
them. It needs the swift.org 6.4.3 toolchain (`swiftly install 6.4.3`) and a Swift SDK for Ubuntu 24.04
aarch64 with libssl-dev. It uses PhotonHTTP's (`../PhotonHTTP/.build/linux-sdk/sdks`, read only) or
makes its own under `.build/linux-sdk`. The binaries land in `dist/linux-aarch64/`, stripped, with
the Swift runtime inside. On the Pi they need only glibc, libssl3 and zlib, which a stock Debian 13
has.

## Install by hand (any distro, no root)

From the tarball (`belfry-X.Y.Z-linux-aarch64.tar.gz`, which has an `INSTALL.txt`) or a build:


```bash
mkdir -p ~/.local/bin ~/.config/systemd/user
install -m 755 belfry-host belfry ~/.local/bin/
install -m 644 belfry-host@.service ~/.config/systemd/user/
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
reload` hands off in place (see "Update in place"). Stopping or a crash kills only the host
(`KillMode=process`): its shells end because their PTYs close, and a process that ignores SIGHUP
outlives it, as on macOS. Raise the cap with
`systemctl --user edit belfry-host@<tag>` on a Pi with room to spare.

## Update in place (issue 0167)

This is the manual install's update; with the packages, see "Install from a package".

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
`journalctl --user-unit belfry-host@beta` for "handed off: N running and M ended terminals adopted".
The host runs the file at the unit's `ExecStart` path, so with no new binary there a reload
restarts the same build in place. A binary that can't adopt the running host's state (another
variant, a build without hand-off, not belfry-host) is refused, and the host serves on as it was.
`belfry handoff --executable /path/to/belfry-host` hands off to a binary somewhere else.

If the new binary crashes, exits or hangs before it serves (issue 0237), a hand-off keeper holds
every shell: systemd restarts the host (`Restart=on-failure`, 10 s later) and that start takes the
shells back, with their ids and scrollback; a hung host needs `systemctl --user restart
belfry-host@beta`. The journal shows `belfry-host hand-off keeper <pid>: ...` lines and "taken
back from hand-off keeper". This needs `KillMode=process` in the unit: with systemd's default it
kills the keeper and every shell along with the crashed host.

When the unit file changes (this one gained `ExecReload`, then `KillMode=process`), copy it first
and run `systemctl --user daemon-reload`; that doesn't touch the running host. A host started from a build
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
journalctl --user-unit belfry-host@beta -f
```

Not on Linux yet: the web UI, Bonjour, the host and process data services (only `files/1` is
served), and account binding (untested).
