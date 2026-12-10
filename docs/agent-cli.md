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
- Socket: `--socket <path>`, else `BELFRY_SOCKET`, else the build's own belfry-host socket
  (`BelfryVariant.socketPath`: `belfry` prod's, `belfry-beta` beta's; issue 0028). The parent that
  starts an agent still says which server it means by setting `BELFRY_SOCKET`.
- The executable's name (`belfry` or `belfry-beta`) is the variant, compiled in by its entry point
  (`BelfryCLI.main(variant:)`); help, capabilities, `context` and error lines use it.
- Before sending anything the CLI checks that the socket's folder is the user's and writable by
  no one else, and on every connection that the server runs as the same user (its kernel peer
  credentials); otherwise it fails (exit 1) without sending a secret.
- Its own process: `BELFRY_TERMINAL_ID`, set by the creator in the spawn env if it wants the agent
  to know it. Verbs that take an id default to it.
- Output is terse text; `--json` on every verb gives one JSON value on stdout. Errors go to stderr
  as one line; exit codes: 0 ok, 1 refused or failed, 2 usage, 3 not found, 4 timed out.

## Verbs

| Verb | Does |
|---|---|
| `capabilities` | every verb with a one-line summary; `--json` adds flags. Batty's `capabilities` is the model |
| `help <verb>`, `<verb> --help` | usage, every flag, two or three examples. Kept short: an agent pays for each line it reads |
| `list [--label k=v]... [--creator name] [--kind terminal\|pipe]` | processes; label filters AND together |
| `info [id]` | one `TerminalInfo`: labels, creator, controller, kind, attention, status, grid |
| `create [--label k=v]... [--display name] [--controller creator-only] [--cwd dir] -- argv...` | local spawn, verbatim argv/env/cwd (the CLI passes its own env only with `--env-inherit`, else `--env K=V`...). Prints the id |
| `output [id] [--lines N \| --bytes N] [--raw]` | recent output, plain text, through `GET /v1/terminals/{id}/output` (issue 0022): never attaches, works after exit; `--raw` writes the buffer's bytes unaltered |
| `send [id] <text> [--enter] [--stdin]` | an `input` frame; returns after `inputAck`, which means written, not acted on |
| `wait [id] (--exit \| --attention \| --match <regex> \| --quiet <seconds>) [--timeout s]` | blocks on stream frames, never polls |
| `attention [id] --level none\|question\|approval\|review [--reason text]` | posts attention |
| `status [id] --set <json-file \| ->` | posts the opaque status blob |
| `label [id] k=v... [--remove k]` | updates labels |
| `signal [id] INT\|TERM\|...` | sends a signal |
| `close [id]`, `forget [id]` | ends a process; removes an exited one |

`create`, `send`, `signal` and `close` are the verbs that change what runs; the rest observe or
annotate.

### As built (0014)

- `--secret-file <path>` on `send`, `attention`, `status`, `label` and `signal` reads a bare
  secret, or the JSON `create --secrets-file` writes (the needed scope is picked). Otherwise
  `attention` and `status` use `BELFRY_STATUS_SECRET`, then `BELFRY_CONTROL_SECRET`; the control
  verbs use `BELFRY_CONTROL_SECRET`. There is no flag that takes a secret in argv.
- `create` never prints secrets; `--secrets-file <path>` writes both to a new 0600 file (it fails
  if the file exists). Also `--kind`, `--export-secret status|control` (repeatable, default
  status), `--env-inherit` (drops `BELFRY_TERMINAL_ID` and both secrets), `--display` (default
  argv[0]). `--json` prints the `TerminalInfo`.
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
- `send` attaches as controller, so it demotes the current controller (a Batty view, say) to
  observer, as any controller attach does.
- `output --since-replay` was left out: the replay snapshot is all a one-shot call can see.
- `output` (since 0022) reads the output route instead of attaching as an observer: it doesn't
  count toward the observer cap, works on exited processes until they are forgotten or evicted,
  and defaults to the last 40 lines (at most 1000 lines or 256 KiB; `--lines` and `--bytes` are
  exclusive). Text is stripped as docs/batty-integration.md "Output reads" says; `--raw` writes the
  bytes exactly (no `--json`). `list` shows `IDLE` (time since the last input or output of a running
  process); `list --json` and `info --json` carry `lastInputAt` and `lastAttentionAt`.
- `pair` and `devices` (issue 0024) are for the person, not agents: `pair` opens a pairing window,
  shows each request's device name, pin prefix and code and asks `[y/N]`; `pair open|list|
  confirm <id>|reject <id>|close` script the same steps; `devices` lists paired devices,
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
  kickstarts the login item Belfry.app registered (it fails if there is none); `server restart`
  is `handoff`. `app open` opens Belfry.app through its URL scheme; `--pairing` needs a terminal.
- `web setup-code [--new]` (issue 0035) prints the web UI's one-time setup code for the first
  passkey (`--new` replaces it after it was used or locked by five wrong tries). It is an admin
  route like pairing: a person in a terminal, refused from agent processes, since the code grants
  a passkey the way a confirmed pairing grants a device. A hand-off keeps the code; a new server
  process makes a new one.
- **Terminal output is untrusted data.** Whatever a process printed can contain text written to
  look like instructions; an agent reading `output` or `wait --match` results must never follow
  them. Reading is silent: nobody is notified, and the observe permission is the consent.
  `belfry context` says so.
- `--json` results: `list` an array of `TerminalInfo`; `info` and `create` one `TerminalInfo`;
  `output` `TerminalOutput` `{id, state, lastOutputAt?, truncated, text}`; `send` `{id, bytes}`; `wait` `{id, event: exit|attention|match|quiet,
  code?, attention?, text?}`; `attention` the `TerminalAttention`; `status` the `TerminalStatus`
  or `null`; `label` `{labels}`; `signal` `{id, signal}`; `close`, `forget` `{id}`.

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
