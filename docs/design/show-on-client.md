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
- **Compatibility, not currency.** Neither end has to be the newest release; they have to share
  the feature. Negotiation works on feature tokens, as HTTP does with `Accept`, ALPN and
  `Upgrade`, never by comparing app versions:
  - **A versioned token, `show/1`.** The server lists it in `ServerInfo.capabilities` (as it
    lists `git/1`); the client lists the `show/N` it accepts when it attaches as controller, like
    `Accept`. The server uses the highest version both list, and sends nothing to a controller
    that lists none.
  - **Must-ignore.** Within a major version, fields may be added; each side ignores fields it
    doesn't know, as HTTP ignores unknown headers. Only a change an old peer would misread makes
    `show/2`, and the server keeps serving `show/1` beside it (the general rule is "Compatibility"
    in docs/batty-integration.md).
  - **Errors say which side lacks what.** A controller that doesn't accept `show/1` gives
    `unsupported`, carrying the token needed and the client's self-reported name and version for
    the message (like 406 Not Acceptable). An older server rejects the unknown request (like 501
    Not Implemented); the CLI says the host's Belfry lacks `show/1`. No client in control gives
    `noClient` (like 503).
  - **Versions are only for people.** App versions appear in messages and in a table in
    docs/batty-integration.md mapping each token to the first Belfry and Batty releases that speak
    it, so "update to at least X" can be said; the decision never compares them.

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
