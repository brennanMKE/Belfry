# Remote views and a Linux belfry-host

Status: **superseded where it conflicts** by the final remote data services plan, Batty `docs/design/remote-data-services.md` (commit `b8153d62`). Belfry has no view-shaped feeds; it offers versioned data services instead. Its pieces are filed as issues 0040–0059. This doc keeps its inventories, the Linux port assessment and the cost measurements.

Earlier status: plan for the owner's review (2026-12-10).

**Owner decision, 2026-12-10:** "Make Linux a lower priority for now. Just keep in mind we want to
support it and we should not box ourselves into Mac only." Remote views on macOS servers (cameron)
come first. The Linux track (section 4, track L) is kept as written but is unscheduled, and nothing
touches yoyo yet. The portability guardrails in section 5 stay binding during the macOS work.

This is the Belfry side of Batty's plan,
[`../Batty/docs/design/remote-views-belfry.md`](../../../Batty/docs/design/remote-views-belfry.md)
(path from the repo root; revised 2026-12-10, Batty commit `2f093e76`). Where the two agree, this
doc uses Batty's shape and names. Where Belfry needs something different, the difference and the
reason are listed in "Differences from the Batty doc".

The goal, in the owner's words: open a Project on the MacBook with every view backed by
cameron (the Mac mini), and also run Belfry on Linux, with yoyo as the test host.

## Summary

- **belfry-host computes everything; Batty is a client.** The feed payload types are Belfry's, in
  `BelfryProtocol`, which Batty imports and which builds on Linux. Batty adapts them to its own
  view models.
- **Three feeds, all state:** `git-status`, `process-status`, `system-metrics`. The newest value
  wins, resume sends one fresh snapshot, and there is no history ring. LM Studio is gone.
- **One multiplexed WebSocket per client and server,** `GET /v1/connect`, for feeds. Terminals
  stay on `/v1/stream`. On-demand calls (git diff, open files, children, the process list) are
  request and response messages on the same socket.
- **`ServerInfo` gains `platform` and `feeds`,** early, because Batty's Linux support needs only
  that.
- **Remote views on macOS come first; Linux is later and unscheduled.** When it comes, PhotonHTTP
  needs mutual TLS on its OpenSSL listener. Belfry's identity moves off `SecKey` to swift-crypto.
  The PTY shim, `/proc` and systemd replace their Mac counterparts. Deploy builds are
  cross-compiled from the Mac.
- **Portability guardrails (binding now):** no new work boxes Belfry into macOS. See "Portability
  guardrails" in section 5.

## What is there today

Read from the sources:

- **API transport.** `BelfryServer` serves HTTP/1.1 only (`Server(listeners:, protocols:
  [HTTP1()])`) on PhotonHTTP's Network.framework `TCPListener`, TLS 1.3, client certificate
  required, the caller identified per request by `connectionPin` (the leaf of
  `ConnectionInfo.peerCertificateChain`). Off loopback, the TLS listener sits on loopback behind
  `TCPRelay`, a BSD-socket byte relay, because a Network.framework listener never completes
  handshakes that arrive over Tailscale's utun.
- **Terminal streams.** `GET /v1/stream?terminal=&role=` upgrades to one WebSocket per attached
  terminal: binary `StreamFrame`s (1-byte kind, big-endian payload), replay then live frames,
  ping after 20 s of silence and drop 10 s later. `FrameOutlet` caps what a slow reader may queue.
  Over HTTP/1.1 each WebSocket is its own TCP and TLS connection. `LiveStreams` drops a device's
  streams on unpair or a permission change.
- **`ServerInfo`** (`GET /v1/info`) has `name`, `serverVersion`, the protocol range, `keyHash` and
  `account`. Only paired keys reach it, plus unpaired ones while a pairing window is open.
- **Permissions.** `DevicePermissions` bits `controlOwn`, `observeOthers`, `observeLocal`, `mcp`;
  new devices get `controlOwn` and `observeOthers`. Hidden terminals answer 404, refusals 409.
- **Terminals.** `ShellProvider` (BelfryShell) spawns login shells through `BelfryPTYShim`
  (`forkpty`, a kqueue `EVFILT_PROC`/`NOTE_EXIT` registered before exec), with
  `TERM=xterm-256color`. `TerminalInfo.workingDirectory` is only the folder the terminal was
  created in: nothing updates it, and the stream's `metadata` frame never carries a working
  directory from Belfry today. There is no foreground-process field.
- **`~`.** `ShellProvider.workingDirectory(_:home:)` (0032) maps nil, empty and `~` to the host's
  home and `~/x` to `<home>/x`.
- **Labels** (0010) let Batty's Projects reconnect to their terminals.
- **Hand-off** (0025) execs a new belfry-host with the same pid and keeps every PTY. Streams end
  "server restarting" (1013).
- **Local tier and admin.** A Unix socket in a 0700 folder with the peer's uid checked (PhotonHTTP
  `UnixSocketListener`, which already works on Linux with `SO_PEERCRED`). `belfry pair` and
  `belfry devices` run there.
- **Identity.** One P-256 key per host in `FileDeviceKeyStore` (`<data>/device.key`, 0600 in a 0700
  folder; a Secure Enclave blob or a software key) and a self-signed certificate from
  `SelfSignedCertificate`, a small DER builder signing through `SecKeyCreateSignature`. Both are
  wrapped as `SecIdentity` for PhotonHTTP and URLSession. Trust is `KeyPin` only.
- **Discovery and service.** `BelfryAdvertiser` uses `dnssd`. Belfry.app registers the LaunchAgent
  with `SMAppService`; `belfry server start` uses `launchctl` (BelfryShell's `Launchctl`).
- **Spawning helpers.** Besides the shim, BelfryShell runs `launchctl` and `tailscale` with
  Foundation's `Process`. That is the precedent for running `git` there.
- **CLI signals.** `BelfryCLIKit/Command.swift:627` (`enum Signals`) maps names to macOS numbers
  (`USR1: 30`, `USR2: 31`, `STOP: 17`, `TSTP: 18`, `CONT: 19`). Linux's are 10, 12, 19, 20 and 18.
  The CLI turns names into numbers on the same host as the server, so the fix is to use the
  platform's own `SIGUSR1`, `SIGTERM` and other constants. It is in the Linux track (L4).

## 1. Feeds API

### Server info: `platform` and `feeds`

`ServerInfo` gains two optional fields, as Batty asks. Older clients ignore them.

```
ServerPlatform { os: macOS|linux, osVersion, architecture, hostName }
ServerInfo.platform: ServerPlatform?
ServerInfo.feeds: [FeedDescriptor]?      FeedDescriptor { kind, schemaVersion }
```

A server with no `feeds` (or an older one, which answers 404 on `/v1/connect`) doesn't serve remote
views. Batty shows "Update Belfry on cameron". This ships first and alone (V1), because Batty's
Linux work needs only `platform`.

### One multiplexed WebSocket: `GET /v1/connect`

All feeds between one client and one server share one WebSocket, `GET /v1/connect`, on the same
pinned mutual-TLS listener as `/v1/stream`. Terminals stay on `/v1/stream`.

Why one socket rather than a WebSocket per feed, given what is there:

- **Belfry speaks HTTP/1.1 only.** A WebSocket per feed is a TCP connection and a TLS handshake
  per feed, each with its own keepalive pings. HTTP/2 WebSockets (RFC 8441) would make per-feed
  streams cheap, but Belfry doesn't serve HTTP/2. Batty's client is URLSession, whose WebSocket
  task doesn't use extended CONNECT.
- **Pause, resume and on-demand requests** are messages on the connection that carries the data,
  so their order is clear.
- **Head-of-line blocking stays small.** Terminals keep their own connections. Feeds are small,
  newest-wins state at most once a second. The worst case is a large git snapshot briefly
  delaying a metrics update, which nobody sees.
- **Authentication is per connection** already: the device key, plus the owner's token when
  account binding is on.

The upgrade goes through the same gates as `/v1/stream`. The connection is registered in
`LiveStreams`, so unpairing or removing a permission drops it (1008). Keepalive is the same
20 s / 10 s, and a hand-off ends it with 1013 like a stream. Credit flow control and a fair
scheduler aren't needed while terminals have their own sockets. Their message types are
reserved for protocol v2, if terminals ever move onto this connection.

### Envelope

Binary WebSocket messages, big-endian like `StreamFrame`:

```
u8  type
u32 channel        0 = connection-level; feed channels are chosen by the client, nonzero
... payload        by type; JSON uses Belfry's coder (ISO 8601 dates)
```

| Type | Dir | Payload |
|---|---|---|
| 1 `hello` | S→C, first | `{protocol, epoch, feeds: [{kind, schemaVersion}], limits: {maxFeeds, maxMessageBytes}}` |
| 2 `open` | C→S | `{kind, params}` |
| 3 `opened` | S→C | `FeedOpened {kind, schemaVersion, platform, capabilities: [String]}` |
| 4 `refused` | S→C | `{code: unknownKind\|notPermitted\|notFound\|badParams\|limit, message, reason?}` (`reason`: issue 0076) |
| 5 `pause`, 6 `resume`, 7 `close` | C→S | none |
| 8 `ended` | S→C | `{reason}`: the terminal ended, a permission was removed, too slow |
| 9 `request` | C→S | `u32 requestID`, then `{name, params}` |
| 10 `response` | S→C | `u32 requestID`, then `{ok: value}` or `{error: {code, message, reason?}}` |
| 16 `snapshot` | S→C | `u64 seq`, then the feed's JSON state |
| 17 `delta` | | reserved, not sent in v1 |
| 32 and up | | reserved for protocol v2 (credits, terminal channels) |

Unknown types are skipped. `seq` counts up for each feed. `epoch` is a random id made when the
server process starts, so a client can drop stale frames across a reconnect or hand-off.
`capabilities` names the optional groups this server fills for the kind (for example `thermal`,
`memory.wired`, `memory.cached`, `processes`), so Batty lays the view out before the first snapshot.

### The feeds (Batty's shapes)

Every feed is **state**. Rules, from Batty:

- A field this server can't measure is **absent**: the group is hidden. A present field that has
  no value right now shows the view's dash.
- CPU is a percentage computed on the server, never ticks.
- Each kind has `schemaVersion`. Unknown fields are ignored, and fields are only added.

```
git-status v1                 params: { path }   absolute, or "~/..." on the server
  state: loading | notARepository{path} | scanFailed{message} | snapshot{...}
  snapshot: repoName, repositoryToplevel, branch?, detachedSHA?, ahead, behind, hasUpstream,
            stashCount, submoduleParentName?, isWorktree,
            operation: none|rebase|merge|cherryPick,
            conflicted|staged|unstaged|untracked: [{ path, origPath?, status }],
            worktrees: [{ path, headSHA?, branch?, isDetached, isBare, isLocked, lockReason?,
                          isPrunable, pruneReason?, isCurrent }],
            totals?: { conflicted, staged, unstaged, untracked }     (Belfry addition: only when capped)
            updatedAt
  request diff { file, staged } -> { text?, truncated }              (256 KiB cap)

process-status v1             params: { target: terminal{id} | pid{n} | name{s} }
  runState: running|exited|permissionDenied|unavailable|waiting|noForeground
  snapshot: pid, name, listedName?, executablePath?, commandLine?, cpuPercent?,
            memoryBytes?, memoryMetric: physFootprint|pss|rss, residentBytes?,
            threadCount?, openFileCount?
  lastSeenAt
  request openFiles -> [{ fd, kind: file|socket|pipe|other, path? }] | unavailable
  request children  -> [{ pid, name }] | unavailable
  request processes -> [{ pid, name, executablePath?, startedAt }]       (the picker; same user)

system-metrics v1             params: { intervalSeconds = 1 }
  cpu:     aggregatePercent?, perCorePercent?, coreCount
  memory:  totalBytes, usedBytes, availableBytes?, freeBytes?,
           activeBytes?, wiredBytes?, compressedBytes?,          (macOS)
           cachedBytes?, buffersBytes?,                          (Linux)
           swapUsedBytes?, swapTotalBytes?,
           pressure?: normal|warn|critical
  load:    one, five, fifteen
  thermal?: state?, cpuTemperatureCelsius?, temperatureDetail?, fanCount?, fanRPM?, unavailableReason?
  processes?: [{ pid, name, path?, cpuPercent?, memoryBytes? }], memoryMetric
  sampledAt
```

In Swift these are `Codable, Sendable, Equatable` types under a `Feeds` namespace
(`Feeds.GitStatusState`, `Feeds.ProcessStatus`, `Feeds.SystemMetrics`, `Feeds.ServerPlatform`...),
so they don't collide with Batty's own `GitStatusSnapshot` and `SystemMetricsSnapshot` in files
that import both. Batty's adapters map them field for field.

**Requests** are scoped to the feed they're sent on. `diff` is relative to that feed's repository.
`openFiles` and `children` are for the process the feed currently resolves to. `processes` may be
sent on any `process-status` feed. Requests carry the same permission checks as the feed, plus
their own (below).

### Pause, resume, coalescing

- **Pause.** The server sends nothing on a paused feed. When every feed on a source is paused or
  closed, the source stops: no git scans, no process sampling, the file watcher released. CPU
  baselines are kept while paused (they're a few numbers per process), so the first snapshot
  after a resume already has CPU%.
- **Resume.** The server recomputes and sends one fresh snapshot.
- **Newest wins.** The server holds at most one unsent snapshot per feed. A new one replaces it,
  so a slow client skips intermediate states and a feed can never build a queue.
- **Shared sources.** One git producer per repository root, one process sampler per target, one
  host sampler, however many feeds and clients watch them. Batty's gateway also shares one Belfry
  feed across its own Panes, and keeps the connection for a 30 s linger after the last close.
  Belfry needs nothing for that.
- **Reconnect.** The client opens its feeds again and gets one fresh snapshot each. `epoch` and
  `seq` let it drop anything stale.

### Rates, sizes and limits

Starting values, in a `FeedLimits` value next to `TerminalLimits`:

| What | Limit |
|---|---|
| Feeds per connection | 32 |
| `/v1/connect` connections per device | 2 (room for a reconnect overlapping the old one) |
| `open` and `request` rate per device | 60 a minute, burst 20 (token bucket, like `TerminalLimiter`) |
| Message size | 2 MiB |
| Snapshots per feed | at most 1 a second (`intervalSeconds` from 1 to 60 for metrics) |
| git: debounce after a file event | 400 ms (Batty's local value) |
| git: spacing between scans | at least max(1 s, 2 × the last scan's duration) |
| git: one scan | killed after 10 s and reported as `scanFailed("timed out")`; retried on the next change |
| git: repositories scanning at once | 4 per host |
| git: entries per list | 2,000, with `totals` giving the true counts |
| git: diff | 256 KiB, `truncated` past it |
| Process list in metrics, `processes` request | 4,000 processes |
| `commandLine` | 4 KiB |
| `openFiles` | 1,024 entries |

### Permissions (Belfry's final shape)

Batty proposes that existing terminal permissions cover the common case, and that a new grant,
`inspect`, covers arbitrary paths, pids, names and the full process list. Belfry adopts that,
made concrete:

| Feed or request | Allowed with |
|---|---|
| `system-metrics`: CPU, memory, load, thermal | any paired device |
| `system-metrics` `processes` (the full list) | `inspect`; without it the field is absent and `processes` isn't in `capabilities` |
| `git-status` with a path inside the current or starting folder of a terminal the device may see | the existing rules for seeing that terminal |
| `git-status` with any other path | `inspect` |
| `process-status` `terminal{id}` | being allowed to see that terminal |
| `process-status` `pid{n}`, `name{s}`, the `processes` request | `inspect` |
| `commandLine`, `openFiles` | `inspect`, or a terminal the device created; otherwise absent or `unavailable` |
| folder routes (section 3) | `controlOwn` |

- **"Inside a visible terminal's folder"** means the path resolves (after `~` and symlinks) to the
  folder of a terminal the device may see, or below it. The current folder counts as well as the
  starting one. The server can't check a Batty Project's root, because it doesn't know Projects
  (see Differences). A remote Project opens its terminals in its root first, so its Git Status
  path is covered.
- **`inspect`** is a new bit (`1 << 4`). The owner grants it in Belfry.app's Devices window or with
  `belfry devices permissions <pin> +inspect`. Whether new devices get it by default is decision 3.
- `commandLine` and open files of another device's terminal can hold secrets that the screen
  doesn't show, so plain observers don't get them.
- Account binding: the token is checked on the upgrade. No step-up, since nothing changes state.
- The server checks every `open` and `request`; Batty only hides what it can't use. Refusals are
  `refused{notPermitted}`. A terminal the device can't see is `notFound`, as REST answers 404.
- Logging follows `LogText`: kind, feed id, pin prefix and refusal codes. Never paths, file names,
  process names, command lines or values.

## 2. What Belfry computes server-side

### Where the code goes

| Target | Holds | Linux |
|---|---|---|
| `BelfryProtocol` | `ServerPlatform`, `FeedDescriptor`, the envelope, the `Feeds.*` payloads and request types, `HomePath.expand` (moved from `ShellProvider`) | must build: it's the module Batty imports and both OSes produce |
| `BelfryServer` | `FeedProvider` seam, `FeedHub` (feeds, pause, newest-wins, request dispatch, limits, permission checks), the `/v1/connect` upgrade, the folder routes; a fake provider in tests (injected clock, awaited frames, no sleeps) | must build |
| **`BelfrySystem`** (new library) | read-only host readers: process table, per-process stats, host CPU, memory, load and thermal, a terminal's cwd and foreground pid, file watching (FSEvents, inotify). Never spawns | macOS and Linux back ends behind one protocol each |
| `BelfryShell` | `GitStatusScanner`, which runs `git` with `Process` as `Launchctl` and `TailscaleCLI` do, and `SystemFeedProvider`, which belfry-host serves | must build |

`GitStatusScanner` takes an injected `GitRunner`, so another host (BattyGateway, if it ever serves
again) can supply its own.

### git

- **Commands**, the ones Batty runs today: `git --no-optional-locks -C <path> rev-parse
  --path-format=absolute --show-toplevel --git-dir --git-common-dir`, `git --no-optional-locks -C
  <path> status --porcelain=v2 --branch --show-stash -z`, `git -C <path> worktree list
  --porcelain -z`, plus a marker-file check for rebase, merge and cherry-pick. For `diff`: `git
  --literal-pathspecs -C <path> diff --no-color [--cached] -- <file>`, with `file` checked to be
  inside the repository.
- **Parsing** happens on the server (Batty decision 3). Batty's `GitStatusPorcelainParser` and its
  test fixtures are ported, so both sides parse identically.
- **Environment:** `GIT_OPTIONAL_LOCKS=0`, `GIT_TERMINAL_PROMPT=0`, `LC_ALL=C`, and the host user's
  `PATH` plus the usual git locations. Output is capped at 16 MiB.
- **Change triggers:**
  - macOS: FSEvents on the working tree and the git dir, latency 0.15 s, then the 400 ms debounce.
  - Linux: inotify isn't recursive. The watcher adds a watch per directory of the working tree,
    plus `index`, `HEAD`, `refs` and the operation markers in the git dir. It watches new
    directories as they are created, up to a budget of 4,000 directories per repository. Past
    the budget, the feed falls back to a rescan every 5 s while live, which is slower.
  - A scan also runs on resume.

### Processes

- **A terminal's foreground process and folder** (V6). `tcgetpgrp` on the PTY master that
  `ShellProvider` holds gives the foreground process group. Its leader is the
  `process-status` target for `terminal{id}`, re-resolved every tick, or `noForeground` when there
  is none. The leader's cwd comes from `proc_pidinfo(PROC_PIDVNODEPATHINFO)` on macOS and
  `readlink /proc/<pid>/cwd` on Linux; the shell's cwd is the fallback.
  - It's sampled every 2 s while a client is attached or a feed watches the terminal, and after
    output goes quiet for 500 ms.
  - A change updates `TerminalInfo.workingDirectory` and sends the `metadata` frame, which Batty
    already merges. Linux shells without OSC 7 then report their folder.
  - New optional field: `TerminalInfo.foregroundPid`.
- **macOS**: libproc, as Batty's `ProcessInspector` does:
  - `proc_pidinfo(PROC_PIDTASKALLINFO)` for name, ppid, pgid, threads, CPU time and resident size;
  - `proc_pid_rusage` for `phys_footprint` (`memoryMetric: physFootprint`);
  - `proc_pidpath`; `KERN_PROCARGS2` for the command line;
  - `PROC_PIDLISTFDS` and the fd info calls for open files;
  - `proc_listchildpids` for children.
  - CPU% is the change in CPU time (converted from Mach ticks) over wall time.
- **Linux**: `/proc`:
  - `/proc/<pid>/stat` for ppid, pgrp, state, utime and stime, start time and threads;
  - `/proc/<pid>/status` for `Uid` and `VmRSS`;
  - `/proc/<pid>/smaps_rollup` `Pss` for memory (`memoryMetric: pss`, Batty decision 6);
  - `/proc/<pid>/cmdline`, `readlink /proc/<pid>/exe`;
  - `/proc/<pid>/fd` with `readlink` for open files;
  - children from one scan of `/proc`.
  - CPU% uses `sysconf(_SC_CLK_TCK)`. `startedAt` comes from `starttime` plus the boot time
    (`btime` in `/proc/stat`), to a clock tick rather than a microsecond.
- Same-user processes only. Others read as `permissionDenied` or are left out of lists.

### Host metrics

- **macOS**:
  - `host_processor_info(PROCESSOR_CPU_LOAD_INFO)` deltas, per core and in total;
  - `host_statistics64(HOST_VM_INFO64)` with `hw.memsize` and the page size for memory
    (used = active + wired + compressed, as Batty computes it today);
  - `kern.memorystatus_vm_pressure_level` for pressure, `vm.swapusage` for swap, `getloadavg`;
  - `ProcessInfo.thermalState`.
  - SMC temperature and fans (Batty's `SMCThermalReader`, IOKit) come later; until then
    `thermal` holds only `state`.
- **Linux**:
  - `/proc/stat` deltas per core;
  - `/proc/meminfo`, with used = `MemTotal - MemAvailable` and cached, buffers and swap from the
    same file;
  - `/proc/pressure/memory`, where PSI `some avg10` maps to normal, warn and critical (thresholds
    to tune on yoyo; start at 10 and 40);
  - `/proc/loadavg`;
  - `/sys/class/thermal/thermal_zone*/temp` for CPU temperature, and `/sys/class/hwmon/*/fan1_input`
    when present.
- **The process list** is the same readers as above, for every same-user process, every
  `intervalSeconds`, only while a feed with `inspect` is live. On Linux, reading `smaps_rollup`
  for every process each second costs more than `stat`. It is measured on yoyo. If a sweep goes
  over 100 ms, the list falls back to resident size and says so with `memoryMetric: rss`, which
  Batty labels.

## 3. Remote Project support

What the server provides so a Project can open with its folder on the server (Batty #0855):

- **`GET /v1/fs/stat?path=`** answers `{resolved, exists, isDirectory, readable, home,
  homeRelative?, repository: {toplevel, isWorktree}?}`. It's "does `~/Developer/Batty` exist on
  cameron" plus the repository root in one call. `~` follows the 0032 rule through the shared
  `HomePath.expand`. The repository check walks up looking for `.git` (a directory, or a file with
  `gitdir:` for worktrees and submodules) in-process, without spawning. `home` lets Batty store
  `~`-relative paths for Linux homes (`/home/<user>`).
- **`GET /v1/fs/list?path=&directoriesOnly=true&showHidden=false`** answers `{resolved, entries:
  [{name, isDirectory, isRepository, isSymlink}], truncated}`, sorted, at most 1,000 entries. It's
  for suggestions in the Remote folder field and Git Status's folder field, which replace
  `NSOpenPanel` for a remote view. Names only; it never reads file contents.
- Both need `controlOwn`. A device that may create a terminal in any folder learns no more.
- **Creating in a folder** already works (`workingDirectory: "~/..."`, 0032). Reconnecting by label
  already works. A missing folder is refused with 400 "working directory not found", which Batty
  shows as "doesn't exist on cameron"; it never falls back to home.

## 4. Linux port of belfry-host

The test host is **yoyo**: Raspberry Pi 5, aarch64, Debian 13 (trixie), 4 cores, 16 GB, Tailscale
installed, git present, no Swift yet. The first milestone: from Batty Beta on the MacBook, create
and attach a terminal on yoyo (Batty's T1, terminal half). Key pinning stays the only trust. There
are no hostname, CA or expiry checks, as AGENTS.md says.

### Is PhotonHTTP ready?

Checked in `../PhotonHTTP` (main at `31be812`, tags up to 0.0.3), from its `Package.swift`,
`Sources/NetworkTransport`, `docs/guide/linux.md` and issues 0177, 0179 and 0180:

- **It builds and is tested on Linux, on yoyo itself** (milestone M19). It has:
  - an epoll event loop and `BSDSocketListener`;
  - `UnixSocketListener` with `SO_PEERCRED`;
  - a TLS server, `TLSSocketListener`, over the system OpenSSL 3 through a Linux-only
    `.systemLibrary` target (`COpenSSL`, the `OpenSSL` trait, on by default).
  - WebSockets, the HTTP/1.1 client and the WebSocket client over Unix sockets pass on yoyo (0179,
    0180).
  - On Linux, `TLSIdentity` loads PEM or PKCS#12 from memory.
- **Gaps that block Belfry:**
  1. **No client-certificate authentication on Linux.** The OpenSSL `TLSConfiguration` has no
     `clientAuthentication`. Issue 0177 says so and names the fix: `SSL_CTX_set_verify` with a
     callback that accepts the self-signed chain and hands the DER to `verify`.
  2. **`ConnectionInfo.peerCertificateChain` is nil on Linux,** so `connectionPin` can't identify the
     caller. The fix fills it from `SSL_get0_peer_certificate` and `SSL_get_peer_cert_chain`, leaf
     first, because OpenSSL's server-side chain leaves the leaf out.
  3. `TCPListener` (Network.framework) doesn't exist on Linux. Belfry uses `TLSSocketListener`
     there. It needs no relay, which exists only for Network.framework on utun.
  4. There's no TLS client on Linux. belfry-host doesn't need one.
- **Static SDK builds have no TLS.** The Static Linux SDK has no OpenSSL, so
  `scripts/linux/build-static.sh` leaves the trait out. TLS needs a glibc build against libssl.
  PhotonHTTP already makes one from the Mac with `scripts/linux/build-ubuntu.sh`:
  swift-sdk-generator, an Ubuntu 24.04 sysroot plus `libssl-dev`, `--static-swift-stdlib`, and it
  runs on Debian 13.

Gaps 1 and 2 are a PhotonHTTP change, made in `../PhotonHTTP` through its own workflow, released
as 0.0.4, then pinned here (L1).

### Apple-only dependencies Belfry uses, and their replacements

From the imports and calls in `Sources/`:

| Dependency | Where | Linux replacement |
|---|---|---|
| `os.Logger` | `BelfryProtocol/Logging.swift` and about 25 files | `BelfryLogging.logger(_:)` returns a small Belfry `Logger` on Linux with the same call shape (levels, `privacy:` interpolation). It writes one line per entry to stderr, which journald keeps, and redacts `.private` values. No swift-log dependency. |
| CryptoKit | `AgentFields`, `KeyPin`, `PairingCode`, `FileDeviceKeyStore`, `JWT`, `WebAuthn`, `WebAuthenticator` | **swift-crypto** (`Crypto`, the same API; `_CryptoExtras` for RSA in `JWT`), a Linux-only dependency picked by `#if canImport(CryptoKit)` |
| Security `SecKey`, `SecCertificate`, `SecIdentity` | `DeviceIdentity`, `KeyPin`, `SelfSignedCertificate`, `PairingCode`, `FileDeviceKeyStore`, `JWT`, `BelfryClient` | A platform-neutral identity: a `DeviceSigner` (a P-256 key that signs and gives its public key, whether software or Secure Enclave) plus the certificate DER. `SelfSignedCertificate` already builds DER and needs only a signing closure. `KeyPin` hashes the 65 public-key bytes. `SecIdentity` is made only on Apple platforms, at the TLS and URLSession edges. |
| Secure Enclave | `FileDeviceKeyStore`, `BelfryHost` | None on a Pi. The software key file (0600 in a 0700 folder) is the protection. Its format (`0x01` + X9.63 private key) is already portable. |
| Keychain (`KeychainDeviceKey`) | `DeviceIdentity.swift` (deprecated) | compiled out |
| TLS identity for PhotonHTTP | `BelfryServer.Configuration(identity:)` | Linux: `TLSIdentity(pkcs12:password:)` from in-memory PEM bytes (the certificate, then the key from swift-crypto's `pemRepresentation`). Nothing is written to disk. |
| Network.framework `TCPListener` | `BelfryServer` (API), `BelfryWeb` (loopback) | `TLSSocketListener` with mTLS (after L1) for the API; `BSDSocketListener` for the web UI. No `TCPRelay`. |
| `dnssd` (Bonjour) | `BelfryAdvertiser`, `BelfryClient/Discovery` | Compiled out on Linux. Batty adds yoyo by `host:port` or as a tailnet candidate (#0830). Avahi's `libdns_sd` compat layer could restore it later with the same code. |
| launchd, `SMAppService`, `launchctl` | `BelfryAppKit/AgentManager`, `BelfryShell/Launchctl`, CLI `server start` | A **systemd user unit** (`~/.config/systemd/user/belfry-host.service`, `Restart=on-failure`, `KillSignal=SIGTERM`) plus `loginctl enable-linger`. `LaunchdControl` becomes `ServiceControl`, with a `systemctl --user` implementation in BelfryShell. |
| Menu-bar app, AppKit, UserNotifications, Sparkle | `BelfryAppKit`, `AppLink` (`NSWorkspace`) | None: left out of Linux builds. `belfry app open` says it's unavailable. Pairing and devices use the CLI. |
| libproc `PROC_PIDLISTFDS` | `Handoff.openDescriptors` | `/proc/self/fd` |
| `sysctl(KERN_PROC)` | `ProcessAncestry` | `/proc/<pid>/stat` field 4 |
| kqueue `EVFILT_PROC`/`NOTE_EXIT` | `BelfryPTYShim.c`, `PTYProcess` | `pidfd_open` (Linux 5.3+). The parent opens it before releasing the child, and a pidfd stays valid for an unreaped child, so no exit is missed. It's watched with the same read `DispatchSource`. |
| `<util.h>` `forkpty` | `BelfryPTYShim.c` | `<pty.h>` `forkpty` (in glibc's libc since 2.34; musl has it). The rest of the shim is POSIX. |
| Signal numbers | `BelfryCLIKit/Command.swift:627` | the platform's `SIG*` constants (L4) |
| `Darwin` module | about 10 files | `Glibc` (or `Musl`) under `#if canImport` |
| `Host.current().localizedName` | `BelfryHostMain` | `gethostname` |
| `.applicationSupportDirectory` | `BelfryVariant.dataFolder` | `~/.local/share/Belfry` (beta `co.sstools.Belfry.beta`), set explicitly rather than left to corelibs Foundation |
| `tailscale` paths | `TailscaleCLI.candidates` | add `/usr/bin/tailscale` |
| URLSession | `BelfryClient`, `JWKSCache` | belfry-host doesn't need it except for account binding's JWKS fetch (`FoundationNetworking`). Account binding stays off on Linux until it's tested there. `TailnetStatus` moves to `BelfryProtocol`, so `BelfryHost` no longer imports `BelfryClient`. |
| Exec hand-off | `Handoff`, `ShellProvider.adopt` | Portable in principle (`execve` keeps the pid and the inherited fds; exit watches are re-armed with `pidfd_open`). Off on Linux until it's tested there. |

### Build and toolchain

Installed on this Mac (read-only check):

- Xcode's Swift 6.4.2;
- a swift.org 6.4.3 toolchain in `~/Library/Developer/Toolchains`, with `swiftly`;
- one Swift SDK registered, `swift-6.4.3-RELEASE_static-linux-0.1.0`, the static musl SDK.

PhotonHTTP's `.build/linux-sdk/sdks` also holds generated glibc SDKs (Ubuntu 24.04, aarch64 and
x86_64, with OpenSSL).

- **Deploy builds: cross-compile from the Mac with a glibc SDK.** Use PhotonHTTP's recipe
  (swift-sdk-generator, Ubuntu 24.04 aarch64 plus `libssl-dev`, the 6.4.3 toolchain,
  `--static-swift-stdlib`). The binary needs only glibc, libssl3 and zlib, all on stock Debian 13.
  A Belfry `scripts/linux/build.sh` reuses it.
- **Static musl SDK for compile checks only.** It can't produce a TLS server, but it builds every
  Belfry target in seconds with no host. `scripts/linux/check.sh` runs it. It keeps
  `BelfryProtocol` and the new targets Linux-clean while the views work goes on.
- **Tests need Swift on yoyo:** swiftly 6.4.3 there, then PhotonHTTP's `test-remote.sh` approach
  (`git archive`, then build and test with `-j 2`). PhotonHTTP's records show 6.4.3 ran on a Pi 5
  with Debian 13. This needs the owner's go-ahead for SSH and the install.
- PhotonHTTP's manifest is tools-version 6.4, so Belfry already needs a 6.4 toolchain, whatever its
  own manifest says.

### Pairing without the Mac app

Already there. On yoyo, `belfry-beta pair` (or `belfry pair`) shows each request's device name, pin
prefix and 6-digit code and asks `[y/N]`. Run it over SSH or in a terminal on another Belfry server.
`belfry-host --pair` does the same on its own stdin. Batty Beta adds `yoyo:7632` by hand or as a
tailnet candidate and shows the same code. Nothing new is needed beyond the CLI building on Linux.

### Order of work, and the first milestone

1. L1: PhotonHTTP mTLS and the peer chain on `TLSSocketListener`, tested on yoyo, released as 0.0.4.
2. L2: Belfry compiles for Linux under the musl check (logging shim, `canImport` guards, `/proc`
   replacements, `TailnetStatus` moved, Mac-only targets left out).
3. L3: identity on swift-crypto. Tests check that one key gives byte-identical certificates and
   pins on both back ends, and that pairing codes match.
4. L4: BelfryShell on Linux: the shim with `pidfd`, `PTYProcess`, hand-off fd listing, systemd
   `ServiceControl`, the CLI's signal numbers.
5. L5: belfry-host on Linux: `TLSSocketListener`, `--web-off`, the XDG data folder,
   `scripts/linux/build.sh`, and the systemd unit with its docs.
6. L6: Swift on yoyo; `swift test` passes there.
7. **L7, milestone:** belfry-host-beta on yoyo under systemd. Run `belfry-beta pair` on yoyo; Batty
   Beta on the MacBook pairs with `yoyo:7632`. Create a terminal and type, resize, and run
   `htop` and `vim`. Detach and reattach with the screen restored, then end it. `belfry-beta list`
   on yoyo shows the MacBook as its creator.

### Effort and risks, honestly

- **Size.** Roughly two to three weeks of focused work to the milestone. The PhotonHTTP change is
  small (a day or two with tests on yoyo). The identity refactor is the largest and riskiest
  piece. It touches pairing and trust, so it needs care and a place in the planned security
  review. The rest is many small shims.
- **The identity refactor touches the Mac.** Every Mac test must keep passing, and peers already
  paired must see the same pin: the key file format and the pin computation must not change.
- **OpenSSL client certificates.** The server must accept a self-signed client certificate:
  override `X509_V_ERR_DEPTH_ZERO_SELF_SIGNED_CERT` and other chain errors, since trust comes only
  from `verify` and the pin. It must also request the certificate during the TLS 1.3 handshake,
  which URLSession on the Mac answers. Tests must use a URLSession client from the Mac against
  yoyo.
- **Foundation on Linux.** `Process` and `FileManager` edge cases, `Host`, `FoundationNetworking`.
  Some types carry fewer `Sendable` annotations, so `@preconcurrency import Foundation` may be
  needed.
- **Swift 6 strict concurrency.** Glibc's `stdout`, `stderr` and `errno` are global vars that Swift 6
  flags. Expect a round of fixes macOS never showed.
- **inotify** isn't recursive and has per-user limits; huge repositories poll instead.
- **PSS cost.** `smaps_rollup` for every process every second is the most expensive read in the
  plan. It's measured on yoyo, with the `rss` fallback described above.
- **Tests that use Security** (`DeviceIdentity.ephemeral`) must move to the neutral identity, or
  the test target won't build on Linux.
- **No Secure Enclave.** The yoyo key is a 0600 file: anyone with the user's account, or root, can
  read it. The Linux docs say so.

## 5. Phases

Remote views on macOS servers go first (owner decision, 2026-12-10). The Linux track moves after
them and is unscheduled. `ServerInfo.platform` (V1) still ships early, because it is cheap and
keeps Batty from assuming macOS. **[Batty]** marks a piece that ships with a Batty change.

### Portability guardrails (binding during the macOS work)

- **Feed types build on Linux.** `BelfryProtocol` (the V2 types) builds with the installed static
  Linux SDK (`swift build --swift-sdk swift-6.4.3-RELEASE_static-linux-0.1.0 --target
  BelfryProtocol`). V0 adds that compile check to the verification steps, and to CI if there is
  one. It is a compile check only: no yoyo, no swiftly.
- **Payloads are platform-neutral.** An optional field that is absent means "not measured", and
  `ServerInfo.platform` says which OS answered. No field's meaning depends on the OS beyond what
  `memoryMetric` and `platform` state.
- **`BelfrySystem` sits behind protocols** (a process reader, a host metrics reader, a folder
  watcher). The macOS implementations come first and the Linux ones later (V11). Feed code depends
  only on the protocols.
- **No new Apple-only dependency where Linux would need the same code.** New code doesn't use
  Network.framework, Keychain or launchd outside the parts that are already Mac-only (the app,
  `BelfryAppKit`, the launchd parts of `BelfryShell`). Anything else that needs an Apple API sits
  behind `#if canImport` with a neutral interface.
- **0037** (CLI signal numbers) waits for the Linux track.

### Track V: remote views and remote Projects (first)

| # | Piece | Needs | Batty |
|---|---|---|---|
| V0 | Linux compile check for `BelfryProtocol` with the static SDK (`--swift-sdk aarch64-swift-linux-musl`, swift.org 6.4.3 toolchain, about 6 s), in the verification steps. It fails today on three files: `AgentFields.swift` (`CryptoKit`), `Logging.swift` (`os`) and `ProcessAncestry.swift` (`Darwin`). V0 puts those behind `#if canImport` or moves them out of the target; this is part of L2, done early | — | — |
| V1 | `ServerInfo.platform` and `feeds` (empty until V3) | — | **[Batty]** B3 |
| V2 | Wire types in `BelfryProtocol`: the envelope, `FeedOpened`, the three `Feeds.*` payloads and their requests, `HomePath.expand` | V0 | **[Batty]** B5 adapters |
| V3 | `FeedHub` and `/v1/connect`: hello, open, refuse, pause, resume, close, requests, newest-wins, epochs, `FeedLimits`, `LiveStreams`; fake provider and tests | V2 | — |
| V4 | `BelfryClient` feeds API: one connection, open, pause, resume, close, requests, an `AsyncSequence` per feed | V3 | **[Batty]** B6 gateway relay |
| V5 | `inspect` permission and the per-feed checks; `belfry devices permissions +inspect`; Belfry.app's Devices window | V3 | **[Batty]** B10 refusals |
| V6 | Live cwd and foreground pid: `tcgetpgrp`, cwd readers, `metadata` frames, `TerminalInfo.foregroundPid` | — | Batty already merges `metadata`; helps Linux (no OSC 7) |
| V7 | `BelfrySystem` (macOS) and `system-metrics` | V3, V5 | **[Batty]** B7 |
| V8 | `GitStatusScanner` (ported parser and fixtures), FSEvents watcher, shared producer per repository, caps, `diff` | V3, V5, V6 | **[Batty]** B8 |
| V9 | `process-status`: `terminal{id}` via V6, `pid`, `name`, `openFiles`, `children`, `processes` | V3, V5, V6 | **[Batty]** B9 |
| V10 | Folder routes: `GET /v1/fs/stat`, `GET /v1/fs/list` | V2 | **[Batty]** #0855 Remote folder field; B8's folder field |
| V11 | Linux back ends: `/proc` and `/sys` readers, PSS with the `rss` fallback, inotify watcher with its budget | V7 to V9, L7 | **[Batty]** T1, views half |
| V12 | Later: terminals on `/v1/connect` (protocol v2), credits, deltas if repositories need them | real use | **[Batty]** |

### Track L: Linux (later, unscheduled)

| # | Piece | Batty |
|---|---|---|
| L1 | PhotonHTTP: mTLS and `peerCertificateChain` on `TLSSocketListener`; tested on yoyo; release 0.0.4; bump the pin | — |
| L2 | Musl compile check, logging shim, `canImport` guards, `/proc` `ProcessAncestry`, `TailnetStatus` moved, Mac-only targets left out | — |
| L3 | Identity on swift-crypto: `DeviceSigner`, neutral `DeviceIdentity`, `KeyPin`, `PairingCode`, `FileDeviceKeyStore`, PEM `TLSIdentity`; byte-identical tests on both back ends | — |
| L4 | BelfryShell on Linux: shim (`<pty.h>`, `pidfd`), `PTYProcess`, hand-off fd listing, systemd `ServiceControl`, `tailscale` path, CLI signal numbers | — |
| L5 | belfry-host and `belfry` on Linux: `TLSSocketListener` API, `--web-off`, XDG data folder, hostname, `scripts/linux/build.sh`, the systemd unit, a Linux section in `docs/batty-integration.md` | — |
| L6 | Swift on yoyo; the test target builds on Linux; `swift test -j 2` passes | — |
| L7 | **Milestone on yoyo** (above) | **[Batty]** T1, terminal half (B3's copy only) |
| L9 | Later: web UI on Linux (BelfryWeb on swift-crypto, `tailscale serve` on yoyo), hand-off on Linux, Avahi, account binding on Linux | — |

Order: V0 and V1 now. V2 to V5 once the owner settles decisions 1 to 5. Then V6, V7 (the first
visible view), V8, V9 (Batty's order: metrics, git, process). V10 goes whenever #0855 is ready.
Track L (L1 to L7, then V11) comes later, when the owner schedules it.

Mapping to the Batty doc's placeholder names: its F1 is V1, F2 is V2, F3 is V3 and V4, F4 is V3's
fake provider, F5 is V7, F6 is V8, F7 is V9 and V6, F8 is V5, F9 is L1 to L7, and F10 is V11.

The two tracks share `BelfryProtocol` (V2's types, built under V0's check), the `BelfrySystem`
protocols (V7 to V9 on macOS, V11 on Linux), the git scanner (it spawns `git` the same way on both)
and the logging shim.

## Differences from the Batty doc

Everything not listed here is adopted as Batty wrote it: Belfry owns the types, the three feeds are
state, Batty's field lists, `FeedOpened`, `ServerPlatform`, the `capabilities` and absent-field
rules, server-computed CPU%, PSS, `total - MemAvailable` and PSI on Linux, baselines kept while
paused, newest wins, server-side `workingDirectory`, the 1-second full process list, and Linux
first.

1. **Requests ride the feeds socket, scoped to a feed.** Batty leaves the transport open (the
   gateway uses its own request/response pair). Belfry carries `diff`, `openFiles`, `children` and
   `processes` as `request`/`response` messages on `/v1/connect`, tied to a feed. The server then
   already knows the repository or process and its permission, and the client needs no second
   connection.
2. **`inspect` gates the process list inside System Metrics, too.** Batty's permission rule says
   the full process list needs `inspect`, but its `system-metrics` feed sends every process to
   anyone with terminal permissions. Belfry follows the rule: host numbers for any paired device;
   `processes` only with `inspect` (absent otherwise, and missing from `capabilities`).
3. **The server can't check "the Project root".** Projects are Batty's. Belfry allows `git-status`
   paths at or under the current or starting folder of a terminal the device may see. A remote
   Project opens its terminals in its root, so that covers it. Any other path needs `inspect`.
4. **`commandLine` and open files of other devices' terminals need `inspect`.** Batty allows
   Process Status for any terminal the device may observe. Belfry agrees for the process itself,
   but command lines and open files can hold secrets the screen doesn't show.
5. **Caps on top of Batty's shapes.** These are additive optional fields: git lists capped at
   2,000 with `totals`, a 256 KiB diff, 4,000 processes, a 4 KiB `commandLine`, and an `rss`
   fallback when a PSS sweep is too slow on Linux.
6. **"One feeds connection shared with the terminal connection where possible": not in v1.**
   Terminal streams keep their own WebSockets. `/v1/connect` carries feeds only, and terminals
   move onto it only in protocol v2. The 30 s linger is the gateway's. Belfry just keeps idle
   connections alive with pings.
7. **`epoch` beside `seq`,** so a seq from before a restart or hand-off is never compared with a new
   one.
8. **Folder routes** (`fs/stat`, `fs/list`) are REST, not feeds, and need `controlOwn`. Batty's doc
   asks for a server-side folder check and suggestions; this is that.
9. **The `system-metrics` `thermal` group on macOS starts as `state` only.** SMC temperature and fans
   need an IOKit port of Batty's reader and come later. Linux reports temperature from
   `/sys/class/thermal` from the start.

## Decisions for the owner

1. **Belfry owns the feed payload types** in `BelfryProtocol`, under a `Feeds` namespace, built on
   Linux; Batty adapts them. (Batty's decision 2, agreed.) *Recommended.*
2. **One multiplexed WebSocket, `/v1/connect`, for feeds and their requests;** terminals stay on
   `/v1/stream` until a protocol v2. *Recommended.*
3. **Permissions as in section 1:** existing terminal rules for metrics, git in visible terminals'
   folders, and those terminals' process status. A new `inspect` bit covers any other path, any
   pid or name, the full process list, and other devices' command lines and open files. New
   devices **don't** get `inspect` by default; the owner grants it per device, once, for the
   MacBook. Alternative: give it to every device with `controlOwn`, which can already run `ps` in a
   shell. *Recommended: not by default.*
4. **All three feeds are state; no history ring,** with CPU baselines kept while paused. (Batty's
   decision 4, agreed.) *Recommended.*
5. **No git deltas in v1:** whole snapshots at most once a second, capped at 2,000 entries per list
   with true counts. *Recommended.*
6. **Decided 2026-12-10: remote views on macOS first; Linux later and unscheduled,** with the
   portability guardrails in section 5. `ServerInfo.platform` (V1) still ships early.
7. **Linux crypto: add apple/swift-crypto** as a Linux-only package dependency, Belfry's second.
   *Recommended.*
8. **Linux TLS: extend PhotonHTTP** with mTLS and the peer chain on its OpenSSL listener (0.0.4),
   rather than moving Belfry to swift-nio-ssl. *Recommended.*
9. **Withdrawn for now (2026-12-10):** Linux builds and Swift on yoyo. No SSH to yoyo and no
   swiftly install until the Linux track is scheduled. Only the static-SDK compile check (V0)
   runs now.
10. **Linux milestone scope:** belfry-host-beta (port 7632, matching Batty Beta) under a systemd user
    unit with linger; web UI off (`--web-off`); no Bonjour; account binding and hand-off off until
    tested on Linux. *Recommended.*
11. **On Linux, measure PSS for the full process list,** falling back to labelled RSS if a sweep
    goes over 100 ms. *Recommended.*
