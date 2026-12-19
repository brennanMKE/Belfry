# Show a terminal on the client (issue 0160)

## Problem

An agent in a remote Belfry terminal (Batty on the MacBook, shell on a Mac mini) cannot open a
Batty Pane for the user. `batty` there drives the Batty app on the host, if one runs, not the
user's screen; it reports success while the user sees nothing. `belfry attention` and
`belfry status` only mark the agent's own terminal.

## Goal

A process in a Belfry terminal can ask the client in control of that terminal to show another
terminal on the same host, in a new Pane. The principle: the host may ask the client to show a
terminal or open an http(s) link, and nothing else.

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

## Open a link (issue 0168)

Built. A program in a remote terminal that opens a URL (Claude Code's login link, `gh auth`,
`python -m webbrowser`) opened it in the host's browser, not on the device the user sits at. The
owner decided (2026-12-18): link opening is on by default, limited to http and https.

- **The general path.** `open/1` is the first client request; `show/1` will reuse it. The server
  lists the token in `ServerInfo.capabilities`; a controller lists the tokens it accepts when it
  attaches (`accept=open/1` on `/v1/stream`, with `app=<name>/<version>` for messages); the server
  sends a request only to the stream that controls the terminal now and listed the token, as a
  `clientRequest` frame (17) with an id, and the client answers with a `clientReply` frame (18):
  `opened`, `declined` or `unsupported`. Observers never get one; it is never PTY output, so it is
  never replayed. An old client never lists the token, so it is never sent one.
- **Who may ask.** A process holding the terminal's status or control secret, on the local tier:
  `POST /v1/local/terminals/{id}/open {"url": ...}`, as `belfry attention` works. The CLI verb is
  `belfry open <url>`; `belfry <url>` is the same, so `BROWSER` can name the CLI.
- **The link.** Parses, scheme `http` or `https` in any case, has a host, no user or password
  (`https://bank.example@evil.example/`), no spaces or control characters, at most 2048 bytes
  (`OpenLink`). The server checks before sending and the client checks again before opening.
- **Limits.** Per terminal: one pending request, 5 a minute (429 `rate_limited`), and the
  controller has 10 s to answer (`noAnswer` after, through an injected clock in tests).
- **Answers.** `opened` (exit 0); `declined`, `noClient` (nobody controls the terminal),
  `unsupported` (the controller didn't list `open/1`, with its app name and version), `noAnswer`
  (exit 1 each, one line on stderr, so callers open the link on the host instead). A host whose
  Belfry predates `open/1` answers the route 404 and the CLI says the host lacks it.
- **Client policy.** On by default: the client opens http(s) links without asking unless the user
  changes the per-host setting: ask, open (default) or never. That setting is the client's.
- **BROWSER.** belfry-host sets `BROWSER` to the absolute path of its own CLI (`belfry` or
  `belfry-beta`, beside the executable) in the shells it spawns. Most tools run `$BROWSER <url>`
  (xdg-open, Python's `webbrowser`, `gh`, git's `web--browse`), which becomes `belfry <url>`. A path
  with characters a shell splits on is single-quoted, which those tools unquote. It is set for
  every shell, not only those a remote device created: when nobody with `open/1` controls the
  terminal, `belfry open` exits 1 and list-aware tools fall back, and a shell's profile can still
  override it. A local-tier create (a local Batty's own terminals) passes its environment verbatim,
  so it never gets one it didn't ask for, and a `BROWSER` it passes is kept. macOS's `open` and
  tools that call it ignore `BROWSER`, so on a Mac host only the tools that honor it are redirected.
- **Logs.** The request's id, terminal, token, scheme and host, and the answer; never the path or
  query, which can carry tokens.
- **OAuth to localhost.** A login that redirects to `localhost:<port>` on the host won't complete
  when the link opens on the client (its localhost is another machine); such tools need their
  paste-the-code fallback.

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
