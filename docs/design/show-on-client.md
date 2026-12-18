# Show a terminal on the client (issue 0160)

## Problem

An agent in a remote Belfry terminal (Batty on the MacBook, shell on a Mac mini) cannot open a
Batty Pane for the user. `batty` there drives the Batty app on the host, if one runs, not the
user's screen; it reports success while the user sees nothing. `belfry attention` and
`belfry status` only mark the agent's own terminal.

## Goal

A process in a Belfry terminal can ask the client in control of that terminal to show another
terminal on the same host, in a new Pane. The host never asks the client to run anything on the
client's machine.

## Design

- **Verbs.** `belfry show <id> [--split right|down|tab]` asks to show an existing terminal;
  `belfry create --show [--split ...] -- <argv>` creates one and asks to show it. Both act for the
  terminal in `BELFRY_TERMINAL_ID`.
- **Authorization.** The request needs that terminal's status or control secret (as `attention`
  does). The terminal to show must be on the same server and visible to the requester's creator.
- **Delivery.** Over the existing client connection, to the client in control of the requesting
  terminal only; never to observers, never in the PTY output.
- **Answer.** The client replies `opened`, `declined` or `unsupported`; with no client in control
  the server answers `noClient`. The CLI maps these to exit codes and `--json`. The request is not
  queued: it is answered or it fails, so it never fires twice.
- **Limits.** Per terminal: a small rate (a few a minute) and one pending request at a time;
  oversized fields refused.
- **Client policy.** The client decides, per host: open automatically, ask first, or never. It
  places the Pane next to the requesting terminal's Pane.
- **Versions on both ends.** The feature needs a current Belfry on the host and a current Batty
  on the client, and each end reports the other's age plainly rather than failing silently:
  - The server lists a `ServerCapability` for it in `ServerInfo` beside `serverVersion`. A client
    that finds it missing tells the user the host's Belfry is too old and which version has it.
  - The client advertises support, with its name and version, when it attaches as controller. A
    controller that hasn't gets nothing sent; the server answers `unsupported` with that client's
    name and version, and the CLI tells the agent to update that client.
  - An old server answers the request as unknown; the CLI says the host's Belfry needs updating.
  - The minimum versions of both are stated in the release notes and docs/batty-integration.md.

## Why not an OSC escape sequence

Anything that writes to the terminal can emit one: `cat` of a file, a crafted commit message, a
fetched page, model output. Belfry replays scrollback on attach, so a request would fire again on
every reconnect, and every attached client, observers included, sees it. A secret inside the
sequence would land in scrollback. Escape sequences stay for harmless hints that terminals
already handle (title, cwd, notifications). A "suggest" sequence that the client shows as a
clickable offer, acting only on the user's click, may come later.

## Open questions

1. Placement vocabulary beyond right, down and tab.
2. Whether a declined or ignored request should set a short cooldown for that terminal.
3. Whether the web UI should honor the request (likely not at first).
