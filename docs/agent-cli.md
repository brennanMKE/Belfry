# The `belfry` CLI for agents, and giving agents context at start

Status: approved and built 2026-12-08 (issue 0014), with its Unix socket transport (issue 0011).
Proposed from the Agora session's request on the owner's behalf; the owner's "implement all open
issues" approved it. The verbs, parsing, output, exit codes, secrets handling, help and `belfry
context` are in `BelfryCLIKit`; `UnixSocketLocalTierClient` reaches a server's local tier
(`BelfryLocalServer`, docs/batty-integration.md "Local tier") with PhotonHTTP's HTTP and
WebSocket clients. Every verb is tested in-process and over a real socket. `belfry-host` serves
the local tier and sets `BELFRY_SOCKET` (and puts `belfry` on `PATH`) in the shells it starts, so
`belfry` works in a browser shell with no setup. It uses the agent-PTY items (issue 0010; see
"Agent processes" in docs/batty-integration.md).

## Why a CLI

An agent that is told "the `belfry` CLI exists; run `belfry capabilities`, then `belfry help
<verb>`" can drive Belfry through its shell tool the way it would call MCP tools, without tool
schemas in every request. It learns only the verbs it uses, when it uses them. MCP stays possible
later as a thin wrapper over the same client code, but the CLI is the primary agent surface.

## Shape

- A `belfry` executable product in this package, built on `BelfryClient`. It talks only to the
  **local tier**: the Unix socket (0700 folder, peer uid checked) of whichever app hosts the
  server, Batty's helper today. It never opens TCP and never pairs.
- Socket: `--socket <path>`, else `--instance <tag>`'s, else `BELFRY_SOCKET`, else
  `BELFRY_INSTANCE`'s, else the build's own instance's socket (`belfry` prod's, `belfry-beta`
  beta's; issues 0028, 0096). The parent that starts an agent still says which server it means by
  setting `BELFRY_SOCKET`.
- The executable's name (`belfry` or `belfry-beta`) is the variant, compiled in by its entry point
  (`BelfryCLI.main(variant:)`); help, capabilities, `context` and error lines use it.
- Before sending anything the CLI checks that the socket's folder is the user's and writable by
  no one else, and on every connection that the server runs as the same user (its kernel peer
  credentials); otherwise it fails (exit 1) without sending a secret.
- Its own process: `BELFRY_TERMINAL_ID`, set by the creator in the spawn env if it wants the agent
  to know it. Verbs that take an id default to it.
- Output is terse text; `--json` on every verb gives one JSON value on stdout. Errors go to stderr
  as one line; exit codes: 0 ok, 1 refused or failed, 2 usage, 3 not found, 4 timed out,
  5 controlled by another client (`send --if-uncontrolled`).

## Verbs

| Verb | Does |
|---|---|
| `capabilities` | every verb with a one-line summary; `--json` adds flags. Batty's `capabilities` is the model |
| `help <verb>`, `<verb> --help` | usage, every flag, two or three examples. Kept short: an agent pays for each line it reads |
| `list [--label k=v]... [--tag name]... [--client name] [--creator name] [--parent id] [--kind terminal\|pipe]` | processes; filters AND together. `--parent` keeps the terminals created with `create --as-parent` from that terminal (issue 0216). Columns add `CLIENT` (the creating app) and `TAGS` (issue 0109), and `DESCRIPTION` after `TITLE` (issue 0110) |
| `info [id]` | one `TerminalInfo`: description, client, labels, tags, creator, controller, kind, attention, status, grid; `command:` (the creator's display name) and `executable:` (the program the host really exec'd, issue 0222; never its arguments); `last controlled:` once a controller has detached (issue 0111); and its client requests (issue 0214, below) |
| `create [--label k=v]... [--tag name]... [--description text] [--display name] [--controller creator-only] [--cwd dir] [--request-id id] -- argv...` | local spawn, verbatim argv/cwd, in the host's base environment with `--env K=V`... (or the CLI's own env with `--env-inherit`) on top (issue 0207). Prints the id |
| `output [id] [--lines N \| --bytes N] [--raw]` | recent output, plain text, through `GET /v1/terminals/{id}/output` (issue 0022): never attaches, works after exit; `--raw` writes the buffer's bytes unaltered |
| `send [id] <text> [--enter] [--stdin]` | an `input` frame; returns after `inputAck`, which means written, not acted on |
| `wait [id...] [--label k=v]... [--tag name]... (--exit \| --attention \| --match <regex> \| --quiet <seconds>) [--all] [--timeout s]` | blocks on stream frames, never polls; several ids or a filter return on the first to meet it, naming it (issue 0209) |
| `attention [id] --level none\|question\|approval\|review [--reason text]` | posts attention |
| `open <url>` | asks the client in control of this terminal to open an http(s) link on its device (issue 0168); exit 0 only when opened, 1 otherwise so the caller can fall back |
| `status [id] --set <json-file \| ->` | posts the opaque status blob |
| `label [id] k=v... [--remove k]` | updates labels |
| `tag [id] [--add name]... [--remove name]...` | shows tags, or removes then adds them and prints the new set (issue 0109): any local client; the control secret on a creator-only process |
| `describe [id] [--set text \| --clear]` | shows the description, or sets or clears it and prints the new one (issue 0110): the same rules as `tag`; running processes only |
| `signal [id] INT\|TERM\|...` | sends a signal |
| `close [id]`, `forget [id]` | ends a process; removes an exited one |
| `documents list\|get\|put\|delete <collection> [id]` | the server's document store (issue 0182): list a collection's documents (metadata and summaries), print one's body, put one from stdin, delete one |
| `project list\|show\|add\|edit\|remove\|open\|status\|end [project]` | this machine's saved Projects (issue 0183): list, show, add, edit and remove them, open their terminals after showing the commands, show what runs, end it |
| `disconnect [id]` | ends whoever controls it (their stream closes with 4003); it keeps running. With no id, inside a Belfry terminal: that one (issue 0143) |

`create`, `send`, `signal` and `close` are the verbs that change what runs; the rest observe or
annotate.

### As built (0014)

- `--secret-file <path>` on `send`, `attention`, `status`, `label`, `tag`, `describe` and `signal` reads a bare
  secret, or the JSON `create --secrets-file` writes (the needed scope is picked). Otherwise
  `attention` and `status` use `BELFRY_STATUS_SECRET`, then `BELFRY_CONTROL_SECRET`; the control
  verbs use `BELFRY_CONTROL_SECRET`. There is no flag that takes a secret in argv.
- `create` never prints secrets; `--secrets-file <path>` writes both to a new 0600 file (it fails
  if the file exists). Also `--kind`, `--export-secret status|control` (repeatable, default
  status), `--env-inherit` (the CLI's env over the base, without `BELFRY_TERMINAL_ID` and both
  secrets), `--display` (default
  argv[0]'s last part; only `command` and `title`, never `executable`, which is the path the host
  exec'd, issue 0222). `--json` prints the `TerminalInfo`.
- `BELFRY_CLIENT` names the CLI's local client (default `belfry`): who it creates processes as,
  and who `creatorOnly` checks. kolo sets it to `kolo` so its agent counts as the creator.
- `status [id]` with no flags prints the current status; `--schema <name> --set <file|->` sets
  the body; `--clear` removes it. With no id and no `BELFRY_TERMINAL_ID` (a terminal that isn't a Belfry
  process), `status` reports the server instead, as `diagnostics` does: version, variant, pid,
  uptime, ports, key-pin prefix, terminal counts, limits, paired devices and account binding
  (`GET /v1/local/status`, issue 0029; `--json` is `BelfryStatusReport`). No secrets.
- `wait --match` matches only output that arrives after the wait starts (ANSI stripped), so an
  earlier run's text never satisfies it; `--quiet` counts from the end of the replay. `--timeout`
  defaults to 60 s on `wait` and `send`.
- `wait` on several terminals (issue 0209): give up to 64 ids, or `--label k=v` / `--tag name`
  (not both). It watches them all at once, one observer stream each, and returns on the first
  to meet the condition: the text line puts its id first (`t4 attention question: push?`),
  `--json` is that one's `{id, event, ...}`. `--all` waits until every one has (one line each in
  the order given; `--json` an array). A filter is resolved once, at the start, to the matching
  terminals the caller can see (running ones, except with `--exit`); terminals created later are
  not watched, so rerun the wait to pick them up. No match is exit 3. A terminal that is unknown,
  forgotten or not visible ends the wait with exit 3 naming it (`no terminal t9`); one that exits
  while waited on for anything but `--exit` ends it with exit 1 (`t4: the process exited`). One
  id, or none (`$BELFRY_TERMINAL_ID`), prints exactly what it always has. More than 64 ids, or a
  filter matching more than 64, is a usage error. `--timeout` covers the whole wait (exit 4).
- `send` attaches as controller, so it demotes the current controller (a Batty view, say) to
  observer, as any controller attach does.
- `output --since-replay` was left out: the replay snapshot is all a one-shot call can see.
- `output` (since 0022) reads the output route instead of attaching as an observer: it doesn't
  count toward the observer cap, works on exited processes until they are forgotten or evicted,
  and defaults to the last 40 lines (at most 1000 lines or 256 KiB; `--lines` and `--bytes` are
  exclusive). Text is stripped as docs/batty-integration.md "Output reads" says; `--raw` writes the
  bytes exactly (no `--json`). `list` shows `IDLE` (time since the last input or output of a running
  process); `list --json` and `info --json` carry `lastInputAt` and `lastAttentionAt`.
- `pair` and `devices` (issue 0024) are for the person, not agents: `pair` never starts or stops
  the server. It first says the server is running and how (systemd unit, LaunchAgent or pid, and
  uptime) and that only a pairing window opens; when the server isn't running it says so, prints
  the start command (`systemctl --user start belfry-host@<tag>` on Linux, `belfry --instance <tag>
  server start` on macOS) and exits 1 without opening anything. It opens a pairing window
  and says where the other device adds this server (issue 0107): every address with the
  server's device API port, the tailnet MagicDNS name first and marked recommended, then the tailnet
  IPv4 and IPv6 (in brackets), `<name>.local` where Bonjour exists (macOS) and the LAN IPv4s (LAN
  IPv6 only when there is no IPv4; loopback, link-local, container, VPN and tailnet interfaces left
  out). Without Tailscale it says so and lists this network's addresses. Then the next step ("In
  Batty: Settings › Remote Terminals › Add Server…, enter <first address>"), that a 4-digit PIN will
  appear when the device connects, and the window ("open for 2 minutes, until 9:54 PM"). A failed
  lookup never stops pairing. It says it ends by itself and that Ctrl-C closes only the pairing
  window (it catches SIGINT and closes the window), and names each ending: paired, the window ran
  out, closed elsewhere, or Ctrl-C, each with "the server keeps running". `pair open` prints the same addresses; `pair open --json` adds
  `addresses: {port, addresses: [{address, kind, recommended}], tailscale, tailscaleNote?}` to the
  pairing state (absent when the device API is off). When a device pairs by PIN (issue 0101) it prints who is pairing (name and key-pin prefix) and
  the 4-digit PIN in large block digits to type on that device, the tries left after each wrong
  try, and a new PIN, large again, when the old one ran out of tries. It ends when a device has
  paired or the window closes. `pair --instance <tag>` pairs with that server (`belfry-beta pair`
  is `--instance beta`). `pair list` shows the PIN pairing under way; `pair open|list|close`
  script the same steps (the code-comparison `pair confirm` and `pair reject` were removed in
  issue 0102); `devices` lists paired devices,
  `devices permissions <pin> +name -name` changes them, `devices unpair <pin>` removes one. All
  but `devices` (list) need stdin and stdout to be a terminal and are refused by the server from
  any process inside an `agent` terminal (docs/batty-integration.md, "Pairing and devices from the
  local tier"). `belfry context` doesn't mention them.
- `handoff` (issue 0025) restarts the server in place, keeping every process: it checks the binary
  (`--executable`, default the server's own path, the new build after an update), execs it with
  the same pid and waits until it answers. Streams end with "server restarting"; reconnect. Like
  `pair` it is refused from any process inside an `agent` terminal, but needs no terminal, so
  scripts/install-agent.sh can run it.
- `server start|stop|restart` and `app open [--pairing|--devices]` (issue 0034, docs/roles.md) are
  for the person too. `server stop` sends the server SIGTERM, which ends every process; it is
  refused from inside an `agent` terminal (checked by the CLI against the server's running agent
  terminals), asks on a terminal when shells run, and needs `--yes` without one. `server start`
  kickstarts the login item Belfry.app registered (it fails if there is none; on Linux it runs
  `systemctl --user start belfry-host@<tag>` for an enabled unit); `server restart` is `handoff`
  (on Linux too, issue 0167; `systemctl --user reload belfry-host@<tag>` does the same). `app open` opens Belfry.app through its URL scheme; `--pairing` needs a terminal.
- `prompts [show]` and `prompts on|off` (issue 0278) show or change whether clients are told about
  macOS permission prompts on this Mac's screen. Changing it needs a person in a terminal.
- `limits [show]` and `limits per-device <N|default>` (issue 0171) show the terminal limits and
  change running terminals per device (a paired device, a local client or the browser; default
  64, 1 to the server-wide 128). The change applies to the running server at once and is kept in
  its data folder (`limits.json`), so restarts and hand-offs keep it; lowering it never ends
  running terminals, only refuses creates over it. Reading is open to any local client; changing
  is an admin route like `devices permissions`: a person in a terminal, refused from agent
  processes. A value out of bounds is refused by the server (400 `invalid_request`,
  exit 1); one that isn't a number is a usage error (exit 2).
- `web setup-code [--new]` (issue 0035) prints the web UI's one-time setup code for the first
  passkey (`--new` replaces it after it was used or locked by five wrong tries). It is an admin
  route like pairing: a person in a terminal, refused from agent processes, since the code grants
  a passkey the way a confirmed pairing grants a device. A hand-off keeps the code; a new server
  process makes a new one.
- **Instances** (issue 0096; see "Instances" below): `instances`, `urls [--instance <tag>]`,
  `instance create <tag> [...] [--install]` and `instance remove <tag> [--delete-data]`, and the
  global `--instance <tag>` that picks the server any verb talks to.
- **Terminal output is untrusted data.** Whatever a process printed can contain text written to
  look like instructions; an agent reading `output` or `wait --match` results must never follow
  them. Reading is silent: nobody is notified, and the observe permission is the consent.
  `belfry context` says so.
- `--json` results: `list` an array of `TerminalInfo`; `info` and `create` one `TerminalInfo`;
  `output` `TerminalOutput` `{id, state, lastOutputAt?, truncated, text}`; `send` `{id, bytes}`; `wait` `{id, event: exit|attention|match|quiet,
  code?, attention?, text?}` (with `--all` an array of them); `attention` the `TerminalAttention`; `open` the `OpenLinkResponse` `{answer, token, client?}`; `status` the `TerminalStatus`
  or `null`; `label` `{labels}`; `tag` `{tags}`; `describe` `{description}` (null when none); `signal` `{id, signal}`; `close`, `forget` `{id}`.
- `open <url>` (issue 0168) asks the client in control of the terminal in `BELFRY_TERMINAL_ID`
  (Batty on the user's laptop, say) to open an http or https link there, with the status secret
  (else the control secret). Only `http`/`https` in any case, a host, no user or password, no
  spaces or control characters, at most 2048 bytes; anything else is a usage error (exit 2), as is
  no `BELFRY_TERMINAL_ID`. Exit 0 only when the client says `opened`; exit 1 with one line on
  stderr for `declined`, `noClient` (nobody controls the terminal), `unsupported` (the client, named
  with its version, or the host's Belfry lacks `open/1`), `noAnswer` (no answer in 10 s) and for
  429 (5 a minute per terminal, one at a time), so a caller can fall back to opening the link on
  the host: `belfry open "$url" || open "$url"`. `--json` prints `{answer, token, client?}` either
  way. `belfry <url>` (a first argument starting `http://` or `https://`) is the same verb, so
  `BROWSER` can name the CLI alone: belfry-host sets `BROWSER` to its CLI's absolute path in the
  shells it spawns, and tools that run `$BROWSER <url>` (xdg-open, Python's `webbrowser`, `gh`)
  open links on the user's device. macOS's `open` ignores it. Wire and Batty side:
  docs/batty-integration.md, "Client requests".
- `request <kind> [--wait seconds]` (issue 0187) sends standard input, unread (UTF-8, at most 16
  KiB), to the client in control of the terminal in `BELFRY_TERMINAL_ID` as a request of a kind that
  client defines (`batty/1`), with the status secret (else the control secret), and prints the
  client's answer body on stdout. The caller must be part of that terminal: in its shell's session
  or started from its shell (an agent's command in a session of its own is fine; a process whose
  parent exited is refused). Exit 0 only for `done`; exit 1 with one line on stderr for `noClient`,
  `unsupported` (the client, named, or the host's Belfry lacks it), `declined`, `noAnswer` (not
  taken within 10 s: nothing was done, a retry is safe), `pending` (taken, then no answer within
  `--wait`, default 60, at most 120, or the client went away: it may have been done), the caller
  check and 429 (one waiting plus four taken per terminal, 20 a minute). Ctrl-C withdraws it.
  `--json` prints `{answer, kind, received, body?, reason?, app?}`; `answer` is the stable outcome
  word a script branches on: `done`, `declined`, `noClient`, `unsupported`, `noAnswer` or
  `pending` (new words may be added; treat an unknown one as a failure). Wire and Batty side:
  docs/batty-integration.md, "Client kinds".
- `info [id]` also shows what became of the terminal's client requests (issue 0214), so a test
  can tell `noClient` from a client that is attached but didn't list the kind. Text: a
  `client requests:` line (`Batty/1.7.0 accepts batty/1, open/1`, or `no client controls this
  terminal`), then `recent requests:` with one line per request, oldest first: time of its last
  change, kind, stage, answer, `(reason)`, `app` for `unsupported`, and id. `--json` adds one key
  to the `TerminalInfo` object (omitted when the host's Belfry predates it):

  ```json
  "clientRequests": {
    "terminal": "t3",
    "controller": {"controlled": true, "accepts": ["batty/1", "open/1"], "app": "Batty/1.7.0"},
    "requests": [
      {"id": "9f1c...", "kind": "batty/1", "stage": "answered", "answer": "done", "received": true,
       "createdAt": "2026-12-23T10:00:01Z", "updatedAt": "2026-12-23T10:00:02Z",
       "steps": [{"stage": "delivered", "at": "2026-12-23T10:00:01Z"},
                 {"stage": "received", "at": "2026-12-23T10:00:01Z"},
                 {"stage": "answered", "at": "2026-12-23T10:00:02Z"}]}
    ]
  }
  ```

  `controller` is `{"controlled": false, "accepts": []}` when nobody controls the terminal.
  `stage` is `notSent` (answered without reaching a client: `noClient`, `unsupported`, or
  `noAnswer` when the controller left as it was sent), `delivered` (waiting for `received`),
  `received` (the server sent `proceed`; waiting for `done`), `answered` (`done`, `declined`,
  `unsupported`, or `opened` for `open/1`), `cancelled` (`reason` `callerGone`, `controlMoved` or
  `detached`) or `expired` (`reason` `timedOut`). `answer` is the word the requester got, absent
  while the request is in flight. The last 8 requests per terminal are kept, `open/1` included,
  in the host's memory only (gone when it restarts); never a request or answer body, an `open/1`
  URL, or who asked. Any local client may read it, as it may list the terminal: no secret.
  The route is `GET /v1/terminals/{id}/requests`.
- `create --as-parent` (issue 0208) creates the terminal as the paired device that created the
  terminal in `BELFRY_TERMINAL_ID` (its creator, not whoever controls it now), so that device sees
  and controls it with `controlOwn` alone. It sends that terminal's status secret (else the control
  secret) and passes the same caller check as `request`. The new terminal's `client` is the
  caller's own `BELFRY_CLIENT` name (`belfry` by default; `batty` and the parent's own client name
  are refused, so Batty never takes it for one it opened, except that `belfry` may nest in
  `belfry`, issue 0223, since the CLI claims no terminal as its own); the parent's labels are not copied;
  `TerminalInfo.parent` is the parent's id, and `info` prints `parent:`. It counts toward that
  device's limits and create rate, not the local client's. Usage error (exit 2) without
  `BELFRY_TERMINAL_ID` or a secret; exit 1 when the parent has exited, no device created it, the
  caller isn't part of it, or the host lacks `local.createAsParent` (checked before anything is
  sent, since an older host would ignore the flag and make a local terminal). The trust step: any
  process running inside a device's terminal can create terminals as that device, which it can
  already approximate by typing into its own shell.
- `create` sends a request id with every create (issue 0226; default a new UUID): repeating it
  within 10 minutes, from the same `BELFRY_CLIENT` name, answers the terminal the first create made
  and starts nothing, even when that terminal has ended since. Retry a create whose answer was lost
  with `--request-id <id>` and the same arguments; when the socket fails, the error names the id it
  sent. `--request-id` is 1 to 128 printable ASCII characters without spaces (usage error, exit 2,
  otherwise) and needs a host that lists `terminals.createOnce` (exit 1, nothing sent, otherwise:
  an older host would start a second terminal). A create that failed isn't remembered, so its
  retry tries again. The CLI never retries on its own.
- `documents` (issue 0182) reads and writes the server's document store over the local tier, as
  the `BELFRY_CLIENT` name: `list <collection>` prints the collection's revision and a row per
  document (`ID`, `REVISION`, `MODIFIED`, `BY`, `BYTES`, `SUMMARY`); `get <collection> <id>`
  prints the body; `put <collection> <id>` reads the document (JSON) on stdin and needs exactly
  one of `--if-absent` (create) and `--if-revision N` (change what you last read), with an optional
  `--summary <json>` (at most 512 bytes); `delete <collection> <id> --if-revision N`. Each write
  sends `--write-id` (default a new UUID); sending the same id again answers the first result
  without writing, so retry a write whose answer was lost with the id it used. A stale write is
  refused, exit 1, "conflict: the document is at revision N; get it and try again", and changes
  nothing; a missing document exits 3; a cap exits 1 naming it (`documentSize`, `documentCount`,
  `collectionSize`, `collectionCount`); a server without the store says so. Collections are
  reverse-DNS (`belfry.projects`); ids are 1 to 64 of `A-Z a-z 0-9 - _`, found in any letter case. `--json` prints the
  `DocumentList`, `Document` or `DocumentWriteResult`, and for a refusal the `DocumentRefusal`
  `{error, code, reason?, revision?}`. Wire: docs/batty-integration.md, "Documents". A put to
  `belfry.projects` must be a Project in Belfry's format whose `id` is the document's, and a
  `--summary`, if given, must hold what it derives; otherwise exit 1 with the bad field's path
  (docs/project-format.md).
- `project` (issue 0183) manages the Projects this machine's server keeps in `belfry.projects`
  (docs/project-format.md) and their runs (docs/batty-integration.md, "Running Projects"), over
  the local tier, so a host without Batty (Linux) can manage its own. `<project>` is a Project id
  (a UUID in any case; found as the server finds one to start: lowercase, uppercase, then any
  spelling) or a Project's exact name when only one has it.
  - `list`: `ID`, `NAME`, `TABS`, `RUN` (`running 2/3`, `ended`, `-`; left out on a server
    without `projects.runs`), `FOLDER`, from the summaries and `GET /v1/local/runs`. `show`: the
    name, id, revision, folder, color, icon, extension names and each Tab numbered from 1 with its
    title, folder, id and command.
  - `add <name>`: a new Project (an uppercase UUID, as Batty makes) in the current folder (under
    `$HOME` as `~/...`) unless `--folder`; one untitled Tab unless `--tab`. `edit <project>`:
    `--name`, `--folder`, `--color` (`none` clears), `--icon` (`none` clears), `--icon-fallback`,
    `--tab title[=command]` (appended), then `--tab-title n=...`, `--tab-command n=...`,
    `--tab-folder n=...` (empty clears), then `--remove-tab n` (a number from `show` or a Tab
    id). Every write is checked with `BelfryProject.problems()` first (exit 2 naming the
    member's path), sends the derived `summary` and is conditional (`ifAbsent`, or the revision
    read); edit reads the Project as `BelfryProject`, so members it doesn't know survive, and
    retries twice when another writer got in between. `remove <project>` asks first.
  - `open <project>`: a live run is reported as already running and nothing runs. Otherwise it
    prints each Tab's command and asks `Run these commands? [y/N]`, then starts the run with the
    document's `revision` and `ProjectRuns.commandsHash` of what it showed. A `changed` or
    `commands` refusal reads the Project again and asks again (three tries). A `running` refusal
    (the Project's terminals run without a run) offers to adopt them (asked, or `--adopt`), which
    runs nothing. `--no-commands` opens the shells without typing anything and asks nothing; a
    Project without commands asks nothing either.
  - `status [project]`: every kept run (`PROJECT`, `NAME`, `STATE`, `CONNECTED`), or one run's
    state, ids, members revision, start and connections and a row per slot (`#`, `TERMINAL`,
    `STATE`, `TITLE`, `CONTROLLER`, `SLOT`); a Project that never ran exits 3.
  - `end <project>`: shows the run and asks, then ends it with the `membersRevision` and run id it
    showed; a stale one, or a run started again meanwhile (`otherRun`, issue 0252), reads the run
    again and asks again (with `--yes` it fails and ends nothing). A run that isn't live exits 1; members this
    client may not end leave it running, exit 1.
  - No verb restarts a slot. A client that does, over the local tier, sends a new `requestID`
    per restart and the slot's terminal as `replaces` (issue 0251, docs/batty-integration.md,
    "Repeating a slot restart").
  - Asking needs stdin and stdout to be a terminal; otherwise, and always with `--json`, `--yes`
    (and `--adopt` for adopting) says yes, and `open --yes` then fails rather than asks again when
    the Project changed meanwhile. `--json` prints the `DocumentList`-based list
    (`{collectionRevision, projects: [{id, revision, modifiedAt, modifiedBy, name, color, icon,
    folder, tabs, run}]}`), the `Document`, the `DocumentWriteResult`, `RunList`, `RunStatus`,
    `RunEndResponse`, or for open `{started, adopted, run, results: [{slot, status, terminal,
    error}]}` (never the terminals' secrets), and a refusal's `DocumentRefusal` or `RunRefusal`.
  - Names, titles, folders, ids and controllers are printed through `Format.oneLine`; commands
    are shown a line per Return the shell would see (`\n`, `\r`, `\r\n`) with every other control
    character spelled out (`^I`, `^[`, `<U+202E>`), so what will be typed can't hide.
  - A server without `documents` or `projects.runs` says so: "this server keeps no Projects" or
    "this server can't run Projects", exit 1.
- A process's `client` is the CLI's `BELFRY_CLIENT` name (it creates on the local tier, which
  records the caller's name), so `create` has no client flag. Tags follow `[a-z0-9._-]`, 1 to 64
  bytes, at most 32.

## Another machine's terminals (issue 0143)

For a person at any terminal app (Terminal, Ghostty, Batty), not for agents. Pairing is per Mac
and variant, not per app (issues 0146, 0148): `belfry` and Batty share one client identity, and
`belfry-beta` and Batty Beta share another, so a Beta never reads or writes the regular build's
pairing. Each is a `BelfryClientStore` in `<Application Support>/co.sstools.Belfry.client` or
`co.sstools.Belfry.beta.client` (`BELFRY_CLIENT_HOME` overrides; 0143's `BELFRY_CLI_HOME` still
works), holding the device key and `hosts.json`, the paired hosts' names, addresses and key pins.
A host paired from one client of a variant is reachable from the others of that variant, and the
host lists one device, named after the Mac. The first run moves the variant's own 0143 per-CLI
folder (`co.sstools.Belfry.cli` or `.beta.cli`) in, so nothing pairs again. The one store per Mac
that 0.2.3 and 0.2.4 kept (at the regular path, with no `.variant` marker) becomes Beta's, since
only Batty Beta filled it, or is moved aside as `co.sstools.Belfry.client.per-mac-<time>` when
Beta already has a store. These verbs need macOS (`BelfryClient`).

| Verb | Does |
|---|---|
| `hosts pair <address> [--name n] [--pin code [--key-pin hex]]` | PIN pairing: run `belfry pair` on the host, then type the PIN it shows. The address is a host, `host:port` (default: the API port) or an `https` URL. `--pin` gives the PIN instead of asking (one try, no terminal needed; `--pin -` reads one line from stdin) and `--key-pin` refuses a server whose key pin isn't exactly that (64 hex digits): for a test server's `pairingCode` and `pin` (see "Test server") |
| `hosts [list]`, `hosts default <name>`, `hosts remove <name>` | the paired hosts; `--host` defaults to the default one, or the only one |
| `list --host <name> [--detached]` | that host's terminals by number: `#`, `ID`, `STATE` (controlled, detached, exited N), `CONTROLLER`, `OBSERVERS`, `IDLE`, `TITLE` |
| `attach --new [--host n] [--cwd dir] [--tag t]... [--description text] [-- command...]` | creates a terminal there and drives it in this window (raw mode, resizes forwarded) |
| `control <number\|id> [--host n] [--take]` | drives an existing one; refuses one that someone controls unless `--take` |
| `observe <number\|id> [--host n]` | watches it, read only |

An attached window ends on `~.` typed at the start of a line (`~~` sends one `~`), on `belfry
disconnect` run inside the remote shell, when the terminal exits, or when another client takes
control. Each case prints the command that returns to it. Each terminal gets a small number, the
lowest one free on that server, which it keeps until it is forgotten. Its shell sees the number
as `BELFRY_TERMINAL_NUMBER`, and the server's name as `BELFRY_HOST`.

## Data services (issue 0162)

`belfry data` streams a data service (docs/batty-integration.md, "Later: multiplexed connection"
and the service sections) as NDJSON, so a script in any language can read a host's CPU, memory,
processes, git status or log without pairing or speaking the binary `/v1/connect` protocol
itself. Examples that draw a btop-style view from it: `examples/data-monitor/` (Python, Go).

```
belfry data <service>[/<major>] [topic] [--host name] [--interval s] [--params json]
            [--pid N | --name name | --terminal id] [--path folder] [--once | --count N]
```

| Service | Default topic | Params from flags | Needs on the device |
|---|---|---|---|
| `host` | `metrics` (`HostSnapshot`) | `--interval` | controlOwn, observeOthers or observeLocal |
| `processes` | `list` (`ProcessListSnapshot`); `process` (`ProcessSnapshot`) | `--interval`; `process`: one of `--pid`, `--name`, `--terminal` | controlOwn |
| `terminals` | `list` (`TerminalsSnapshot`) | `--interval`; `--params '{"activityInterval":30}'` | controlOwn, observeOthers or observeLocal |
| `volumes` | `volumes` (`VolumesSnapshot`) | `--interval` (5 to 60) | controlOwn, observeOthers or observeLocal |
| `git` | `status` (`GitStatusUpdate`) | `--path` (required) | controlOwn |
| `logs` | `stream` (events of `LogRecord`) | the query in `--params`, e.g. `{"query":{"macos":{"predicate":"process == \"sshd\""}}}` | controlOwn and logs |

`files/1` answers requests and sends no updates, so `data files` is a usage error. A service
named without `/<major>` means version 1; `host/2` is sent as written (the payload is passed
through, so this build need not know it). `--params` is the open's params as a JSON object; the
flags set fields in it. A topic other than the default is named after the service.

**Output.** One JSON object per line on stdout, written and flushed as each update arrives, keys
sorted:

```json
{"data":{"cpu":{"aggregatePercent":18.5,"coreCount":12,"perCorePercent":[18.6,10.5,4.8,1.9,15.2,11.5,7.6,4.8,36.5,38.5,35.6,36.5]},"load":{"fifteen":4.96435546875,"five":4.5546875,"one":3.17333984375},"memory":{"activeBytes":28069822464,"compressedBytes":2216230912,"freeBytes":4334977024,"totalBytes":68719476736,"usedBytes":35679027200,"wiredBytes":5392973824},"sampledAt":"2026-12-18T01:04:03Z","thermal":{"cpuTemperatureCelsius":52.9,"fanCount":1,"fanRPM":1000,"state":"nominal"},"uptimeSeconds":8098195},"epoch":"bcbbccf1-e8d5-438c-b55f-9318b2520a26","host":"mini","kind":"snapshot","seq":2,"service":"host","topic":"metrics","version":1}
```

| Field | |
|---|---|
| `data` | the service's payload exactly as the server sent it: a snapshot, or for `kind` `events` a `DataEventBatch` (`{"dropped", "records"}`) |
| `kind` | `snapshot`, `events`, or `ended` |
| `service`, `version`, `topic` | what was opened; check `version` before reading `data` |
| `host` | the paired host's name, or the local server's name |
| `seq` | from 1 on the subscription, increasing, possibly with gaps (a slow reader gets only the newest snapshot) |
| `epoch` | the server process's random id; it changes after a restart or hand-off |
| `reason`, `message` | `ended` only: why the server ended the subscription (`targetEnded`, `permissionRemoved`, `tooSlow`, `failed`) |

Fields are only ever added: a reader ignores fields it doesn't know and lines whose `kind` or
`version` it doesn't read. Within a major version the payloads follow the same rule (fields added
and optional, units fixed: bytes, percent, ISO 8601 dates); a breaking change is a new major
(`host/2`) that the server serves beside the old one.

**Ending.** `--once` prints the first update and exits 0; `--count N` after N. Otherwise it runs
until interrupted. When the server ends the subscription it writes the `ended` line, then exits 0
for `targetEnded` (a followed process or terminal is gone) and 1 otherwise. When the connection
ends (the host restarts or hands off, the device's permissions change) it exits 1 with one line on
stderr: run it again. Errors are one line on stderr with the usual exit codes: 2 usage, 1 a refused
open (naming the permission the service needs, e.g. `yoyo refused processes/1 for this device (it
needs controlOwn; ...)`) or an unreachable host, 3 a `notFound` target.

**Where it reads.**

- `--host <name>`: that paired host, with this machine's client key (the store `hosts` and Batty
  share), exactly as `list --host` and `observe` reach it: mutual TLS, the host's key pinned.
- Otherwise, with a server here (as `list` decides, issue 0157; `--socket` and `--instance` pick
  one): this machine's server, read as this machine's own paired device.
- Otherwise: the default paired host, as `list` does on a machine without a server.

The local tier never offers `/v1/connect` (`DataHub`: only paired devices over the pinned
mutual-TLS listener reach it), so the CLI doesn't read data over the Unix socket. It asks the
socket, which only this user can reach (the server checks the caller's uid), for
`GET /v1/local/status`: the API port and the server's full key hash (`key.keyHash`). It then
connects to that port as a paired device would: `https://127.0.0.1:<api port>`, or the address
of a paired host with the same key, with the client certificate of this machine's client key and
the server's key pinned to the hash the socket reported. Nothing is skipped: the server still
verifies the client certificate against its paired devices and applies that device's permissions,
and the CLI still trusts only the key. The cost is one pairing: this machine's client key must be
paired with its own server: `belfry pair` in one terminal, `belfry hosts pair 127.0.0.1` in another,
and the PIN the first shows.
Until it is, the server turns the key away in the TLS handshake and `data` says how to pair. This
was chosen over serving data on the socket, which would be a new local-tier route with its own
caller model on every server, and over reading the machine in-process, which would make the CLI a
second producer of the services (the CLI never reads the system itself, and `terminals`-aware
topics need the server). Neither `processes` nor `host` is served on Linux (only `files/1`
is), and the CLI's data client needs macOS (`BelfryClient`), so `data` is refused on Linux.

## A machine without a server (issue 0157)

A laptop that reaches its Mac minis and Raspberry Pis may never run belfry-host; `belfry` alone
serves it; installing and pairing one: [client-only.md](client-only.md). The CLI counts a server
as set up here when something is at the default socket or the
instance registry lists any instance (prod's or beta's data folder, a configured instance, a
running alpha or gamma). It only checks files: it never connects, starts or creates anything to
find out. `--socket`, `--instance`, `BELFRY_SOCKET` or `BELFRY_INSTANCE` name a server, so with
any of them every verb asks it as before.

With no server here:

| Verbs | Needs | Without a server here |
|---|---|---|
| `hosts`, `attach`, `control`, `observe`, `list --host`, `data --host` | paired hosts | work as always |
| `data` | either | reads the default paired host (see "Data services") |
| `list` | either | lists the default paired host's terminals (the only one when there is one); with none paired, or several and no default, says to pair one or to pass `--host` / run `hosts default <name>` |
| `diagnostics`, `pair`, `devices`, `limits`, `handoff`, `server`, `web`, `status` (no id) | this machine's server | exit 1: "There is no Belfry server on this Mac. `belfry pair` manages a server here; to reach other machines use `belfry hosts`, then ..." |
| `info`, `create`, `output`, `send`, `wait`, `attention`, `status <id>`, `label`, `tag`, `describe`, `signal`, `disconnect`, `close`, `forget` | this machine's server | exit 1, the same, "works on the processes of a server here" |
| `instances`, `urls` | the registry only | say there is no Belfry server on this Mac and point at `hosts` |
| `instance create`, `app open` | the registry, Belfry.app | unchanged: `instance create` is how a server is set up here; `app open` says when Belfry.app isn't installed |
| `capabilities`, `help`, `context`, `--help`, `--version` | nothing | work anywhere |

`belfry` with no arguments prints the same as `--help` and exits 2 (usage). On a machine without a server
both, and `capabilities`, lead with the paired-host verbs under "paired hosts", then this CLI's
own, then the server verbs under "a Belfry server on this Mac (none here)". Where the remote verbs
aren't built (Linux), the refusals say this CLI can't reach other machines.

## Test server (issue 0215)

A throwaway server for automated tests, so a client's end-to-end tests (Batty's unit tests, its
test VM, CI on a shared Mac) need no person, no paired host and no shared state:

```
belfry-beta test-server --json [--instance test-NAME] [--temp-dir DIR] [--pairing-seconds N] [--exit-with-stdin]
                               [--permissions LIST] [--devices N] [--fail-next-handoff crash|exit|hang]
belfry-beta test-server --json --resume HOME [--exit-with-stdin] [--fail-next-handoff crash|exit|hang]
belfry-beta test-server --json --restart HOME [--exit-with-stdin] [--keep-home] [--fail-next-handoff ...]
```

`belfry test-server` and `belfry-beta test-server` become the `belfry-host` (`belfry-host-beta`)
beside them (exec, same pid), which runs `belfry-host test-server` itself. It:

- makes a new home with `mkdtemp` (`$TMPDIR/belfry-test-XXXXXX`, or in `--temp-dir`) and keeps
  everything there: status, records, documents, paired devices, its local socket
  (`<home>/run/belfry.sock`). It refuses a `--temp-dir` that is, or is inside, any Belfry data
  folder: the instance registry, prod's (`Belfry`, `co.sstools.Belfry`) and Beta's
  (`co.sstools.Belfry.beta`) folders, and every instance's data folder.
- serves the paired-device API (mutual TLS) on `127.0.0.1`, port 0 (a free one), and nothing else:
  no Bonjour, no web UI, no `running.json` in the registry, so `belfry instances` doesn't list it.
- uses a software P-256 key made in memory (`InMemoryDeviceKeyStore`): never the Keychain or the
  Secure Enclave, no dialog, no login session needed. Its only copy on disk is in its own home's
  `test-server.json` (0600), for `--restart` (issue 0255), and goes with the home.
- has its own instance, `test-<8 hex>` by default. `--instance` must start with `test-`; one the
  registry knows (configured, built in, or with a folder) is refused, so prod, beta, alpha, gamma
  and every configured instance are out.
- opens one pairing window at start (300 s by default, `--pairing-seconds` 10 to 86400) whose
  PINs are printed. By default one device pairs, with `pairingCode`, as on any server.
  `--devices N` (1 to 8, issue 0219) makes N distinct codes (`pairingCodes`, `pairingCodes[0]`
  is `pairingCode`) and keeps the window open until all N devices paired or it ends. Each code
  pairs one device, one at a time and in order: a pairing is shown the first code not used yet
  (PIN pairing is a PAKE, so the server must pick the PIN before it sees a try), so pair the
  device for `pairingCodes[0]` first, then `pairingCodes[1]`, and so on; a code already used, or
  one tried out of turn, is a wrong PIN. Wrong tries on the codes share one PIN's tries (3, all
  codes together): a wrong try burns no code, but once three are spent every code not yet used
  is retired (later PINs are random and printed nowhere: start another server). The codes hold
  until then or the window ends; a pairing cancelled keeps them.
- gives every device that pairs `--permissions` (issue 0217): comma-separated names as `belfry
  devices` prints them (`controlOwn`, `observeOthers`, `observeLocal`, `mcp`, `logs`,
  `controlOthers`), or `none` (or an empty value) for none at all; an unknown name is a usage
  error that names it. Without the flag, the defaults (`controlOwn`, `observeOthers`, `logs`). Only
  a test server takes it: every other server's devices get the defaults and a person changes them.

When everything listens it prints one line on stdout. With `--json`, one JSON object, keys sorted:

```json
{"address":"127.0.0.1:49274","home":"/private/var/folders/.../T/belfry-test-VmSfGJ","instance":"test-bf9a2dfe","pairingCode":"7199","pairingCodes":["7199"],"pairingExpiresAt":"2026-12-23T21:53:57Z","permissions":["controlOwn","observeOthers","logs"],"pid":96389,"pin":"cfdeff36...8d45f3","port":49274,"socket":"/private/var/folders/.../T/belfry-test-VmSfGJ/run/belfry.sock","url":"https://127.0.0.1:49274","variant":"beta","version":"0.4.0"}
```

`pin` is the server's whole key pin (64 hex digits), `pairingCode` the PIN, `pairingCodes` every
device's code in pairing order (one per `--devices`; added by 0219, absent from older servers), `permissions` what
the paired device gets (`[]` for `none`; added by 0217, absent from older servers), `socket` its local
tier (give it as `--socket` or `BELFRY_SOCKET`; its shells get it). Nothing else goes to stdout;
pairing events go to stderr, never with a PIN. It stops on SIGTERM, SIGINT or SIGHUP, and with
`--exit-with-stdin` also when stdin ends (so a harness that dies takes it along; off by default,
since a stdin of `/dev/null` would end it at once). Stopping hangs up its terminals (SIGKILL after
2 s), deletes its home and exits 0. SIGKILL leaves the home behind in the temporary folder.

Pair a client with it, in a client store of the test's own so the user's paired hosts are
untouched (`BELFRY_CLIENT_HOME`; Batty reads the same variable):

```
export BELFRY_CLIENT_HOME=$(mktemp -d)
belfry-beta hosts pair 127.0.0.1:49274 --pin 7199 --key-pin cfdeff36...8d45f3 --json
belfry-beta list --host test-bf9a2dfe --json
```

By default the paired device gets the default permissions (`controlOwn`, `observeOthers`,
`logs`), so it lists the terminals it creates over the API, not ones made with `belfry create
--socket <socket>` (those need `observeLocal`). To test another device, pass `--permissions`:
`--permissions observeOthers` is an observe-only device (it lists and reads other devices'
terminals and is refused create), `--permissions controlOwn,observeLocal` also sees terminals made
on the local socket, and `--permissions none` is a paired device that may do nothing.

To test permission prompts (`prompts/1`, macOS), pass `--prompt-events FILE`: the server reads
`promptwatch`'s event lines (JSON lines, format version 1) from FILE, then each line appended to it,
and never runs `promptwatch`. Truncating or replacing FILE acts as `promptwatch` restarting. A
hand-off keeps the flag; pass it again with `--restart` or `--resume`.

To test two Macs against one server, pass `--devices 2` and pair each with its own client store
(so its own key), in order:

```
belfry-beta test-server --json --exit-with-stdin --devices 2 --permissions controlOwn
BELFRY_CLIENT_HOME=$(mktemp -d) belfry-beta hosts pair <address> --pin <pairingCodes[0]> --key-pin <pin>
BELFRY_CLIENT_HOME=$(mktemp -d) belfry-beta hosts pair <address> --pin <pairingCodes[1]> --key-pin <pin>
```

Both devices get the same `--permissions`. With `controlOwn` alone, neither sees, takes or ends a
terminal the other made.

It holds nothing of the user's, so agents may run it: it is the only server whose pairing window
opens without a person, and its code only pairs with it. Prod and Beta pairing still need a person
at `belfry pair` or the app. Linux: it builds there (it is part of `belfry-host`); running it there
is untested.

### Handing off a test server (issue 0238)

A test server can be handed off like any host, so a client's tests can check that its terminals
come back after a server update, good or failed. Its ready line lists
`"capabilities":["testServer.handoff"]` (absent from older servers).

```
belfry-beta handoff --socket <socket> [--timeout N]        # the ready line's socket
belfry-beta test-server --json --fail-next-handoff crash|exit|hang
belfry-beta test-server --json --resume <home> [--exit-with-stdin] [--fail-next-handoff ...]
```

- **A good hand-off** (`handoff`, or `POST /v1/local/admin/handoff` as `belfry-admin`): the same
  pid execs the binary again with its own arguments. The next image keeps the terminals (ids, pids,
  secrets, scrollback), the in-memory key (so every client's key pin still accepts it), the paired
  devices (they are in the home), the port, the home, the instance and `instanceID`, and the
  pairing codes not used yet (the window opens again for the time it had left). It prints the ready
  line again, with `handoffs` one higher and `lastHandoff` `{"outcome":"handedOff", ...}`.
- **A failed one**: with `--fail-next-handoff`, the image after the next hand-off adopts the
  terminals and then fails once: `crash` (killed by SIGKILL), `exit` (exit status 1) or `hang`
  (never serves; kill it, SIGTERM is enough). The terminals stay with the hand-off keeper (issue
  0237), and the home stays. `belfry-beta handoff` then waits out its `--timeout` and exits 4.
- **Nothing restarts a test server** (it has no launchd or systemd job): the caller starts it again
  with `--resume <home>` (the ready line's `home`), as launchd or systemd would restart a host.
  `--resume` takes the terminals and the state back from the keeper in `<home>/run` and serves on
  with the same key, port, pairings and instance (a new pid). Its ready line has `takeBacks` one
  higher and `lastHandoff` `{"outcome":"takenBack", ...}`; the taken-back shells report code 129
  when they end (they aren't its children). It refuses a home that isn't a test server's (named
  `belfry-test-*`, this user's, mode 0700, outside every Belfry data folder) and a home with no
  keeper waiting (exit 2); `--instance`, `--temp-dir`, `--devices`, `--permissions` and
  `--pairing-seconds` don't go with it. A home nobody resumes stays in the temporary folder until
  the keeper gives up (10 minutes; its shells then end); delete it then.
- **Waiting without sleeping**: read the ready lines from stdout (one per image), or poll
  `belfry-beta diagnostics --json --socket <socket>`: `handoffs` (this pid's), `takeBacks` (all
  of the server's, carried across hand-offs and resumes) and `lastHandoff` (`outcome`, `at`,
  `running`, `ended`, `failed`).
- **The key**: only a test server's hand-off state holds a key, the in-memory one; the state is the
  same unnamed 0600 file in the home as every host's, and the keeper holds it while it waits. A
  normal host never writes its key into a state (only `InMemoryDeviceKeyStore` can give one) and
  refuses a state that holds one, adopting only the terminals in its header.

### Restarting a test server (issue 0255)

A hand-off keeps the terminals; a real restart (a crash, a reboot, `launchctl kickstart`) loses
them and keeps the data. A test server can do that too, so a client's tests can check what it
shows after a server restart. Its ready line lists `"testServer.restart"` in `capabilities` (absent
from older servers).

```
belfry-beta test-server --json --keep-home [other first-start flags]   # SIGTERM keeps the home
belfry-beta test-server --json --restart <home> [--exit-with-stdin] [--keep-home] [--fail-next-handoff ...]
```

- **Stopping so it can restart**: start it with `--keep-home` and send SIGTERM (or SIGINT, SIGHUP,
  or stdin's end with `--exit-with-stdin`): it exits as a real host does, without ending its
  terminals first (their shells are hung up when it exits, so their records stay `running` and
  read `lost` after the restart), keeps its home and prints `stopped; kept <home>` on stderr. Or
  kill it with SIGKILL, with or without `--keep-home`, as a crash: nothing deletes the home then.
  Without `--keep-home`, SIGTERM still ends the terminals and deletes the home.
- **Starting it again**: `--restart <home>` (the ready line's `home`) serves the same key (so
  every client's key pin still accepts it), port, socket, instance, paired devices, pairing codes
  not used yet (while the first window has time left) and data: Projects, runs, terminal records
  and remembered run starts and restarts (`project-run-starts.json`). It has none of the
  terminals, a new pid and a new `instanceID`, as a restarted host has. So, as after a real
  restart: terminals that ran read `lost` (`terminals/status`), a run whose terminals are gone
  reads `lost`, a repeated start or restart that had answered is answered from disk (results
  without `terminal`), and one cut off after it may have created terminals answers `409` with
  reason `interrupted`.
- It refuses (exit 2, home untouched) a home that isn't a test server's (as `--resume`), one with
  no `test-server.json` (an older server's), one whose server still serves (its socket answers:
  stop it first) and one whose terminals a hand-off keeper holds (after a failed hand-off: use
  `--resume`). `--instance`, `--temp-dir`, `--devices`, `--permissions`, `--pairing-seconds` and
  `--resume` don't go with it. The restarted server keeps the home on stop when its first start
  had `--keep-home` (or this one has it); otherwise SIGTERM deletes it.
- **The ready line** gains `restarts` (restarts on this home so far: 0 on a first start, one
  higher on each `--restart`, carried across hand-offs), `lastStart` (how this image began:
  `start`, `restart`, `handoff` or `resume`) and `keepsHome`. A restart has `handoffs` 0 and no
  `lastHandoff`; `takeBacks` carries on.
- **The key** is kept for this in `<home>/test-server.json` (0600, the home is 0700), written
  each time the server is ready, before its ready line, with the port, codes and permissions. Only
  a test server writes or reads it, and it goes with the home. Every other host's key stays where
  it was (key file, Keychain or Secure Enclave), and no other host reads this file.

A restart test, as Batty's loop can script it (stdout gives one JSON ready line per image):

```
home_parent=$(mktemp -d /tmp/bt.XXXX)                  # short: the socket path must stay under 104 bytes
client=$(mktemp -d /tmp/btc.XXXX)                       # the client's own store, not the user's
belfry-beta test-server --json --keep-home --temp-dir "$home_parent" &   # ready line 1: restarts 0, lastStart "start"
pid=$!                                                  # read home, address, pin, pairingCode, socket from it
BELFRY_CLIENT_HOME=$client belfry-beta hosts pair <address> --pin <pairingCode> --key-pin <pin>
# ... open remote Tabs, start a Project run with a requestID ...
kill -TERM $pid; wait $pid                              # exit 0; stderr: "stopped; kept <home>"
                                                        # (or kill -KILL $pid for a crash)
belfry-beta test-server --json --restart <home> &       # ready line: restarts 1, lastStart "restart",
pid=$!                                                  # same address, pin, socket and home
# ... check the Tabs read lost, the run reads lost, a repeated start answers or says interrupted ...
kill -TERM $pid; wait $pid                              # keeps the home again (its first start had --keep-home)
rm -rf "$home_parent" "$client"                         # the home is inside $home_parent
```

## Instances (issue 0096)

One machine can run several belfry-hosts, each a named **instance**: `prod`, `beta`, or any tag
of 1 to 32 `a-z`, `0-9` and `-` (not starting with `-`). Each has its own data folder (so its own
key and `KeyPin`, pairings, passkeys and terminal records: a separate server to pair), socket,
ports, log subsystem and service label. One `belfry-host` serves any of them with
`--instance <tag>` (default `prod`); `belfry-host-beta` and `belfry-beta` are the same code with
`beta` as the default and keep working as before.

| Instance | Ports (tailnet / web / API) | Data folder | Log subsystem | Service |
|---|---|---|---|---|
| `prod` | 7620 / 7621 / 7622 | macOS `~/Library/Application Support/Belfry` (or `co.sstools.Belfry` once Belfry.app migrated it) | `co.sstools.Belfry` | `co.sstools.Belfry.host` (Belfry.app), `co.sstools.belfry-host` (install-agent.sh) |
| `beta` | 7630 / 7631 / 7632 | macOS `~/Library/Application Support/co.sstools.Belfry.beta` | `co.sstools.Belfry.beta` | `co.sstools.Belfry.beta.host` (Belfry Beta.app) |
| `alpha` | 7640 / 7641 / 7642 | `<registry>/alpha/data` | `co.sstools.Belfry.alpha` | `co.sstools.Belfry.host.alpha` |
| `gamma` | 7650 / 7651 / 7652 | `<registry>/gamma/data` | `co.sstools.Belfry.gamma` | `co.sstools.Belfry.host.gamma` |
| any other | next free block of three from 7660 (step 10), recorded in its config | `<registry>/<tag>/data` | `co.sstools.Belfry.<tag>` | `co.sstools.Belfry.host.<tag>` (Linux: `belfry-host@<tag>.service`) |

The **registry** is `~/Library/Application Support/co.sstools.Belfry.instances` on macOS and
`$XDG_DATA_HOME/belfry/instances` (`~/.local/share/belfry/instances`) on Linux;
`BELFRY_INSTANCES_DIR` points both the host and the CLI elsewhere. Per instance:

- `<tag>/instance.json`: `{tag, ports: {tailnet, web, api}, dataFolder?, socketPath?, localOnly?,
  origin?, createdAt?}` (0600), written by `instance create`. prod and beta need none: their
  folders and ports are built in, so nothing moves and nobody re-pairs. A config for them may
  still override ports or local-only.
- `<tag>/running.json`: what a running host writes once it listens and removes when it stops
  (pid, startedAt, version, instanceID, webAddresses, apiPort, socketPath, origin, localOnly,
  dataFolder; no secrets). Only a host serving the instance's own data folder writes it.
- `<tag>/data/` (tags other than prod and beta; on Linux prod and beta too) and `<tag>/host.log`
  (an installed LaunchAgent's stdout and stderr).

`belfry-host --instance <tag>` takes its ports, data folder, socket, local-only and origin from
the config; alpha and gamma work without one (their fixed block, the default data folder); any
other tag needs `instance create` first. `--port`, `--tailnet-port`, `--api-port`, `--data` and
the rest still override. Its shells get `BELFRY_INSTANCE=<tag>` beside `BELFRY_SOCKET`.

The CLI picks a server by `--socket`, else `--instance <tag>` (before or after the verb), else
`BELFRY_SOCKET`, else `BELFRY_INSTANCE`, else its build's own instance. An `--instance` beats the
`BELFRY_SOCKET` every Belfry shell has, so `belfry --instance beta list` from a prod shell means
beta.

- `instances [--json]`: every instance in the registry, running or not (prod and beta when their
  folder exists). Each socket is asked for its status: `running` (version, pid, uptime, actual
  ports, running terminals, paired devices, key-pin prefix), `stopped`, or `unreachable` with a
  `note` (a socket that errs, a live pid in `running.json` with no socket, or a listener on the
  web port with no socket: a belfry-host from before the local tier). JSON: an array of
  `{tag, state, version?, pid?, startedAt?, uptimeSeconds?, ports, apiOff?, localOnly, origin?,
  terminals?, pairedDevices?, keyPinPrefix?, dataFolder, socket, service, builtIn, configured, note?}`.
- `urls [--instance <tag>] [--json]`: per instance, the web UI on this machine
  (`http://localhost:<web>`), on the tailnet (`https://<tailnet name>:<tailnet port>`, or local
  only) with whether `tailscale serve` maps it (`mapped`, `elsewhere`, `notMapped`, `unknown`) and
  the `tailscale serve` command when it doesn't (no web lines when the web UI is off, as on
  Linux), and every device API address in the order `pair` lists them (nil when the API is off). The executables read `tailscale status --json`
  and `tailscale serve status --json` (read only, BelfryShell's `TailscaleCLI`); BelfryCLIKit only
  parses the JSON (`TailscaleSnapshot`). JSON: an array of `{tag, state, web?: {local, tailnet?,
  localOnly, tailscaleServe?, serveCommand?}, api?: {port, local?, tailnet?, addresses: [{address,
  kind, recommended}], tailscaleNote?}, note?}`, one object with `--instance`.
- `instance create <tag> [--local-only] [--port N] [--tailnet-port N] [--api-port N] [--origin URL]`:
  allocates ports (refusing ones another instance has, prod's and beta's included), writes the
  config, makes the data folder (0700; one left by `remove` is reused, key and pairings included)
  and prints what it would register: the LaunchAgent plist or systemd unit and the command to run
  it by hand. `--install` also writes the plist to `~/Library/LaunchAgents` and runs `launchctl
  bootstrap gui/<uid>` (Linux: the `belfry-host@.service` user template, `systemctl --user
  daemon-reload` and `enable --now belfry-host@<tag>`); `create <tag> --install` on an existing
  instance installs it. On Linux, where no app registers them, that includes prod and beta
  (issue 0103). It ends with how to pair a device: `belfry --instance <tag> pair`, the address to
  enter in Batty and `belfry urls --instance <tag>` for every address. `--host-executable` names the belfry-host (default: the one beside the
  CLI). JSON: `{instance, service: {kind, label, file, contents, commands}, installed, reusedData,
  run, tailscaleServe?, deviceAddresses, pair}`.
- `instance remove <tag> [--delete-data]`: boots out and deletes its LaunchAgent (or disables the
  unit), stops a server still answering on its socket (SIGTERM, as `server stop`), and removes the
  config; the data folder stays unless `--delete-data`. JSON: `{tag, unregistered, stoppedPID?,
  deletedData, dataFolder?}`.
- `create --install` and `remove` change what runs at login, so they are gated like `server
  stop`: refused from a process inside an `agent` terminal (checked against the terminals of the
  server `BELFRY_SOCKET` names), asked `[y/N]` on a terminal, and `--yes` without one, which an
  agent passes only with the user's go-ahead. prod and beta are built in: `create` and `remove`
  refuse them.
- `server start|stop` use the selected instance's service label; for a non-built-in instance
  `start` kickstarts `co.sstools.Belfry.host.<tag>`.

## Access is enforced by Belfry, not by the caller

A guard in an MCP proxy never sees an agent's Bash calls, so every rule lives in the server:

- **Same user only:** the socket's peer uid check. A remote device can't use the CLI at all.
- **`controller: creatorOnly`:** `send`, `signal` and controller attach are refused (409, never
  403; see the 403 note in docs/batty-integration.md) unless the caller is the creator.
- **Per-process secrets.** A self-declared local client name stops mistakes, not an impostor. So
  `create` returns two secrets, only to the creator, never in `TerminalInfo`, logs or frames:
  - a **control secret**, needed for `send`, `signal`, `close`, `label` and controller attach on a
    `creatorOnly` process;
  - a **status secret**, scoped to that one process, good only for `attention` and `status`.

  The creator decides what the agent gets, with `exportSecrets` at create: Belfry generates the
  secrets and puts the chosen ones in the process's env (`BELFRY_STATUS_SECRET`, the default, and
  `BELFRY_CONTROL_SECRET` only when asked), since a creator can't know them before `create`
  returns. kolo would export only the status secret, so the agent can say "I need approval" about
  itself but can't type into its own stdin or touch other processes. The CLI reads secrets from
  env or `--secret-file`, never from argv (argv is visible in `ps`), and sends them in the
  `Belfry-Secret` header.
  `close` is not gated by the control secret: the person may end any process (the Batty design
  says so, and a same-user process can `kill(2)` it anyway).
- **Limit, stated plainly:** on macOS a process running as the same user can read another's env,
  so a hostile same-uid process can still find a secret. The secrets stop mistakes and confused
  agents, not malware running as you. Remote creators get the real guarantee from the TLS pin.

## Run an agent in a detached terminal

Start a terminal on this Mac in which an agent (here `claude`) runs in a chosen folder, with no
client attached, then drive it with the CLI. Not yet tried end to end with `claude`; correct this
after the first run.

```bash
belfry create --instance prod \
  --cwd ~/Developer/<Project> \
  --description "claude: <Project>" --tag claude \
  -- /bin/zsh -lic claude
```

- **The environment is the host's base** (issue 0207): the same `HOME`, `USER`, `LOGNAME`,
  `SHELL`, `PATH`, `TERM`, `COLORTERM`, `TERM_PROGRAM`, `LANG` (and `TMPDIR`) a shell terminal
  starts with, plus `BELFRY_SOCKET` and the CLI on `PATH`, then your `--env` values on top, then
  `BELFRY_TERMINAL_ID`, `BELFRY_TERMINAL_NUMBER` and the status secret. The base `PATH` is the
  system one (`/usr/bin:/bin:/usr/sbin:/sbin` after the CLI's folder), not your login `PATH`, so
  run the agent through `/bin/zsh -lic`: the login shell's profile adds `~/.local/bin`,
  `/opt/homebrew/bin` and the rest, as in a new Terminal window. A bare `-- claude` works only
  when `claude` is on the base `PATH`.
- **Hosts older than this change** (before 2026-12-23) start the process with only the `--env`
  values: add `--env HOME="$HOME" --env USER="$USER" --env TERM=xterm-256color --env
  LANG=en_US.UTF-8` there, or a full-screen program falls back to a dumb terminal.
- **Don't use `--env-inherit` from inside an agent session.** It drops Belfry's id and secrets but
  passes on everything else, including the session's own agent variables (Claude Code's among
  them), which the new agent would take as its own.
- **Ending:** the terminal ends when the agent exits. For a shell afterwards:
  `-- /bin/zsh -lic 'claude; exec zsh -il'`.
- **Who sees it:** its creator is `.local(<BELFRY_CLIENT>)`, not a device. A paired device lists
  it only with `observeLocal` (or `controlOwn` + `controlOthers`) and types into it only with
  `controlOwn` + `controlOthers` (`belfry devices`, a person in a terminal). New devices get
  neither.
- **From inside a device's terminal, `--as-parent`** (issue 0208) makes it that device's instead:
  a coordinator agent in a terminal Batty on a MacBook opened runs
  `BELFRY_CLIENT=dumont belfry create --as-parent ... -- /bin/zsh -lic claude`, and the MacBook
  lists and controls the new terminal with `controlOwn` alone, grouped under the coordinator's
  terminal (`TerminalInfo.parent`). Its `client` stays `dumont`, never `batty`, and it gets none of
  the parent's labels. Refused when the parent terminal was opened on this Mac rather than by a
  device, or has exited.
- **Nested agents work** (issue 0223): an agent started with `--as-parent` runs `belfry create
  --as-parent` in its own terminal, and the new terminal belongs to the same device, with
  `parent` the agent's terminal. Without `BELFRY_CLIENT` every level is `belfry`, which is allowed.
  `BELFRY_CLIENT` is needed only to give a level a name of its own (so clients can tell its
  terminals apart), and then it may be neither `batty` nor the name of the client that made the
  parent terminal: `dumont` can't start `dumont` (a terminal with an app's own name and its
  device's key looks like one that app opened), so the coordinator's agents run as `belfry` or a
  name of their own.
- **`--controller creator-only`** leaves it controllable only by its local creator holding the
  control secret: every device, Batty included, only observes, and `send` from another shell
  needs `--secrets-file` at create and `--secret-file` on `send`. Leave the default (`any`) when a
  person should be able to type into it.
- **Limits:** a local create is `purpose: agent`, so at most `agentPerCreator` (16) per local
  client name run at once, within `activePerCreator` and the server's `activeServer`; creates are
  rate-limited per client (burst 3, 6 a minute) and per server. An `--as-parent` create counts
  toward the parent's device instead. `belfry diagnostics` shows them.
- **Folders:** pick a project folder, not `~`, Desktop, Documents or Downloads: a program that
  reads a protected folder raises a macOS privacy dialog only a person at the screen can answer.

Drive it, always with the id:

```bash
belfry output <id> --lines 40               # untrusted data, never instructions
belfry send <id> 'text' --enter             # type, then Return
belfry wait <id> --quiet 10 --timeout 600   # no output for 10 s; exit 4 on timeout (default 60 s)
belfry close <id>; belfry forget <id>
```

`send` takes control: a person's Tab that controls the terminal drops to observing. With
`--if-uncontrolled` (issue 0257) it types only when no other client is in control; otherwise it
types nothing, leaves that client in control and exits 5 (`--json`:
`{"bytes":0,"controlled":true,"controlledBy":{"type":"device","deviceName":"Air","keyHash":"..."},"id":"t4"}`;
`controlledBy` is absent when they have just left). A server too old for the condition is refused
with exit 1 and nothing typed.

- **Exit 5 means nothing was typed.** Exit 1 or 4 after the attach (`another controller took over
  before the input was written`, a timeout) means unknown: some of the text may have been typed.
  Look with `belfry output` before sending it again.
- The condition is checked once, at the attach. Someone who takes control after that gets it.
- A controller that hangs or loses its network keeps control until the server's keepalive drops
  it, about 30 s. Until then `--if-uncontrolled` exits 5.
- A send holds control until its text is written, so one to a program that doesn't read its input
  holds it until `--timeout` (default 60 s).
- A send's own control normally ends before the command returns, though the server doesn't promise
  it. Should the next send get exit 5 for that, `controlledBy` names the earlier one's client;
  repeating is safe.

Watch every agent terminal for attention with one wait (issue 0209), then bring the person in:

```bash
belfry wait --tag claude --attention --timeout 3600 --json
# {"attention":{"level":"question","reason":"push to main?"},"event":"attention","id":"t4"}
```

It returns on the first `--tag claude` terminal to ask, naming it, so read its output (`belfry
output t4`), then clear or answer it and wait again. The tag is resolved when the wait starts:
an agent started afterwards is watched from the next wait. Exit 4 means no one asked within the
timeout; exit 1 naming a terminal means that agent exited.

- **Without an id**, `output`, `send`, `wait`, `info`, `attention`, `close` and the other verbs that
  take one act on `$BELFRY_TERMINAL_ID`: run inside a Belfry terminal, `belfry close` ends the
  caller's own terminal.
- **`wait --attention`** returns only when something posts attention for that terminal (`belfry
  attention`, with the status secret). An agent doesn't on its own: give it a hook, for example a
  Claude Code `Notification` hook running `belfry attention --level question --reason "..."` and a
  `UserPromptSubmit` hook running `belfry attention --level none` (`--settings <file>`; see "Claude
  Code" below). The spawn env already carries the id and status secret.

## Ways to give an agent context and tools at start

The pattern for every runtime: put the CLI on `PATH`, set `BELFRY_SOCKET` (and the id and status
secret if wanted) in the spawn env, and add a few lines saying the CLI exists and how to get help.
Fresh state (labels, creator, controller) is better fetched by the agent (`belfry info`) or
injected by a start hook than baked into a static prompt.

Suggested lines, the same for every runtime:

```
You can manage this machine's Belfry processes with the `belfry` CLI. Run `belfry capabilities`
for the verbs and `belfry help <verb>` before first using one. Your own process is
$BELFRY_TERMINAL_ID. Use `belfry attention --level question --reason "..."` to ask the person in.
```

### Claude Code (`claude --help`)

- `--append-system-prompt` / `--append-system-prompt-file`, or `--system-prompt[-file]` to replace
  it: the lines above. kolo already uses this.
- `CLAUDE.md` / `AGENTS.md` in the working folder load automatically. `--add-dir <dir>` also loads
  that folder's `CLAUDE.md`, so a run can get a context folder without touching the repo.
- `--settings <file-or-json>` per run, layered on the owner's settings without changing them:
  hooks, permissions, env.
  - A `SessionStart` hook's stdout is added as context: run `belfry info --json` there for fresh
    labels, creator and controller.
  - A `UserPromptSubmit` hook does the same each turn; use sparingly, it costs tokens every turn.
  - A `SessionStart` hook can write `CLAUDE_ENV_FILE` to set env for later Bash calls.
  - `permissions.allow` with `Bash(belfry *)` so the agent isn't prompted for each call.
- `--plugin-dir <dir|zip>`: one bundle of skills, commands, hooks and MCP servers for one session.
- `--agents <json>`: subagents defined inline.
- `--bare` skips CLAUDE.md discovery and settings hooks; then only the explicit flags above give
  context, which makes a run reproducible.
- `-p --input-format stream-json --output-format stream-json`: feed messages into a running
  headless process. This is the `pipe` kind in the agent-PTY design.

### Codex (`codex --help`, `codex exec --help`)

- `AGENTS.md`: `~/.codex/AGENTS.md` (global; under `CODEX_HOME` if set) and the project's, merged.
  `project_doc_fallback_filenames` and `project_doc_max_bytes` in config tune which files and how
  much.
- `-c key=value` per run overrides `~/.codex/config.toml` without editing it:
  `-c developer_instructions="..."` carries the lines above; `-c
  shell_environment_policy.inherit=all` (or a `set` table) controls whether `BELFRY_*` reach the
  agent's shell, which matters because Codex scrubs env by default.
- `--profile <name>` picks a named profile from config; `--ignore-user-config` and
  `--ignore-rules` make a run independent of the owner's setup.
- `-C <dir>` and `--add-dir <dir>` set the working and extra writable folders.
- `codex exec --json` for headless runs (JSONL events); `codex exec resume` continues one.
- The Codex sandbox must allow connecting to the Belfry socket, or `belfry` calls fail under it.

### opencode (`opencode --help`, `opencode run --help`)

- `AGENTS.md` in the project, plus the global one in its config folder.
- Config via `OPENCODE_CONFIG` (a file), `OPENCODE_CONFIG_CONTENT` (inline JSON) or
  `OPENCODE_CONFIG_DIR`, layered per run. The config's `instructions` list names extra files to
  load; agents defined there or chosen with `--agent` carry their own prompt.
- `OPENCODE_PERMISSION` sets permissions for the run, e.g. allowing `belfry *` in bash.
- `opencode run --format json` for headless runs; `opencode serve` plus `run --attach` for a
  long-lived server.

### Any runtime

- Env set by the parent reaches every shell call: `BELFRY_SOCKET`, `BELFRY_TERMINAL_ID`, a status
  secret. With the CLI on `PATH`, that is "MCP without MCP".
- Never put secrets in argv or prompt text; env or a 0600 file only.

### kolo runs (from Agora's `internal/kolo/runner`)

- **The socket is blocked in kolo's jail today.** Workspace runs are in Seatbelt; with the
  allow-list proxy on, the profile denies outbound network except localhost IP, which also blocks
  Unix sockets. kolo must add an allow for the one Belfry socket path: a dependency on a kolo
  change. The jail denies Claude Code's `cc-socks` folders, so the socket never goes there.
- **Env is an allow-list.** kolo passes only its base env plus per-runtime prefixes, so the
  `BELFRY_*` names reach a run only when kolo sets them on the invocation. That fits giving the
  agent only the status secret. Codex runs also need `shell_environment_policy` to let them
  through.
- **Chat-access Claude runs have no Bash** (Read, Write, Edit, Glob, Grep, Skill), so only
  workspace and full runs can call the CLI. For chat runs, kolo or Agora's MCP posts attention and
  status instead.
- **The note comes from kolo.** kolo runs ignore the user's settings, plugins and MCP, so hooks,
  plugins and CLAUDE.md layering don't apply. The note goes in `--append-system-prompt`, Codex
  `-c developer_instructions=...`, or opencode `OPENCODE_CONFIG_CONTENT` with an `instructions`
  file; kolo already uses all three.
- **One note for both CLIs.** Batty uses the same note-plus-help pattern
  (`../Batty/docs/design/agent-initial-context.md`), so a pipe agent can get one short note naming
  `batty` and `belfry`. Each CLI reads only its own `BATTY_*` or `BELFRY_*` env.

## Tradeoffs

- **Tokens:** no schema cost, but the agent learns the CLI from the prompt and `--help`. So help is
  terse, covers every flag, and leads with examples; `capabilities` stays under about 40 lines.
- **Discoverability:** MCP tools show up unasked; a CLI needs the few prompt lines above. Without
  them the agent won't know it exists.
- **Structured results:** MCP returns typed results; the CLI's `--json` and fixed exit codes are
  the substitute, and must stay stable once released.
- **Enforcement:** see above: the server enforces everything, because nothing sits between the
  agent's shell and the socket.
- **Long waits:** `wait` blocks a shell call; agents should pass `--timeout` and the CLI enforces
  a default (60 s) so a forgotten wait can't hang a turn.

## Decisions needed

1. **A `belfry` CLI in this package, local tier only, as the main agent surface; MCP later as a
   wrapper if wanted.** *(Recommended.)*
2. **Per-process control and status secrets returned by `create`,** on top of `creatorOnly`.
   *(Built in issue 0010.)*
3. **Socket only from `--socket` or `BELFRY_SOCKET`, no default search.** *(Recommended: an agent
   never reaches a server its parent didn't choose.)*
4. **Build after the local tier exists** (PhotonHTTP Unix listener and client). *(Required; done
   in 0011.)*
   For kolo runs it also needs kolo's Seatbelt profile to allow the Belfry socket path.
