# AGENTS.md: Belfry

Belfry is a Swift package that serves PTYs over a secure HTTP API (on PhotonHTTP) and provides
the client API to reach them. Its first consumer is Batty (`../Batty`), a macOS terminal
multiplexer, which depends on Belfry; Belfry must never depend on Batty.

## Read first

1. `docs/plan.md`: the plan of record, decisions, open questions and phases.
2. `docs/background/`: the Batty design docs Belfry grew from. Superseded where `docs/plan.md`
   disagrees (notably: the transport is HTTPS on PhotonHTTP, not SSH).

## Build and test

```bash
swift build
swift test
scripts/linux-compile-check.sh   # BelfryProtocol and BelfrySystem compile for Linux (needs the swift.org 6.4.3 toolchain and static Linux SDK)
```

Run both before every commit. Swift 6 language mode, macOS 15+.

Releasing Belfry.app: `scripts/RELEASE.md` (preflight, release, verify, appcast, tag). Agents run
only `scripts/preflight.sh`, `scripts/release.sh --dry-run` and the other read-only or dry-run steps it
marks as theirs.

## Rules

- **The libraries never spawn processes.** PTYs come from a `PTYProvider`; tests use an in-process
  provider. `BelfryShell` (used by `belfry-host`) is the one target that spawns, through the
  `BelfryPTYShim` fork/exec shim; nothing else may.
- **The web UI binds to loopback only** and sits behind Tailscale Serve. Every request needs the
  owner's `Tailscale-User-Login`; everything but sign-in needs a passkey session; state-changing
  requests and stream upgrades need our own `Origin`. Never log terminal input or output.
- **Trust is key pinning.** Certificates are self-signed; only the peer's public-key hash
  (`KeyPin`) is trusted. Never add hostname, CA or expiry checks as a substitute, and never add a
  path that skips client-certificate verification outside tests.
- **Keys are app-data Keychain items.** Never create, modify, export or delete code-signing
  identities or certificates, never touch Xcode accounts or provisioning profiles.
- **No sleeps in tests.** Await completion signals (`waitUntilRunning`, stream frames,
  continuations, injected clocks); every await has an upper bound only as a hang guard.
- **Compatibility.** Client and host must stay compatible across releases: additive changes keep
  the version; a breaking change bumps the version for that path (`/v2/...`, `show/2`, the protocol
  number) and keeps serving the old one. See "Compatibility" in `docs/batty-integration.md`.
- **PhotonHTTP** is pinned by version from GitHub. If Belfry needs a PhotonHTTP change, make it in
  `../PhotonHTTP` through that project's own workflow, release it, then bump the pin here.
- **No comments unless the why is non-obvious.** Minimal file headers (`// FileName.swift`). No
  emojis.
- **Logging** with `os.Logger`, never `print` in library code.
- **Shared-state actions** (pushing, tagging, releases) only with the user's go-ahead.
