# Roles: belfry-host, Belfry.app and the belfry CLI

Status: proposal for the owner's review (2026-12-09). The open decisions were **Decided 2026-12-09
(owner away; revisit)** by the Batty session on the owner's behalf and built in issue 0034; see
"Decisions" below.

## The model

| Piece | What it is | Owns state? | Needs |
|---|---|---|---|
| **belfry-host** | The server: a LaunchAgent (or started by hand). Runs the terminals, the paired devices and permissions, the device key, passkeys and limits. Serves the paired-device API (mutual TLS), the web UI and the local socket. | Yes, all of it | Nothing else running |
| **Belfry.app** | Menu-bar app. A client of belfry-host over the local socket, for the things a person does. Installs, updates and registers the LaunchAgent. | No: quitting it changes nothing | A running belfry-host (except to start or install one) |
| **belfry CLI** | A second client over the same socket, for people and agents. | No | A running belfry-host |

This is the reverse of Batty, where the app owns the terminals and `batty` drives the app. In
Belfry the server owns everything, so the server keeps running and keeps its shells when the
app quits, crashes or updates. Every CLI verb works whenever the server runs, with or without the
app.

## Who can do what

"Person" means the server refuses the request from a process inside a Belfry agent terminal, or
inside a terminal that a process in an agent terminal created through the local tier (and so on
down), and the CLI also requires a terminal on stdin and stdout. This keeps agents from approving
by mistake; it doesn't stop same-user code that detaches from its parents or types into a terminal
it didn't create (issue 0122). The app counts as a person: it isn't inside
a Belfry terminal and only acts on a click.

| Action | Belfry.app | belfry CLI | Needs a person | Needs the app running |
|---|---|---|---|---|
| Server status, version, ports, limits | Menu status line | `status`, `diagnostics` | No | No |
| Open pairing, see the code, approve or reject | Pair a Device… | `pair`, `pair open/list/confirm/reject/close` | Yes | No |
| List devices, change permissions, unpair | Devices… | `devices` | Yes (to change) | No |
| Create, list, read, send to, wait on, close terminals | No (Batty and the web UI do this) | `create`, `list`, `output`, `send`, `wait`, `close`… | No (secrets and permissions apply) | No |
| Restart in place, keeping shells | Restart Server; after an update | `handoff`, `server restart` | Yes | No |
| Open the web UI | Open Web UI | — | — | Yes |
| See the web UI's setup code, make a new one | Status window row, Copy, New setup code | `web setup-code [--new]` | Yes | No |
| Open the app or one of its windows | (it is the app) | `app open [--pairing\|--devices]` | `--pairing` only | No (it launches it) |
| Run the server at login (register the LaunchAgent) | Settings → Run belfry-host at login | — | Yes | Yes |
| Start the server now | Start Server | `server start` (kickstarts the login item) | No | No |
| Stop the server now (ends every shell) | Stop Server… | `server stop [--yes]` | Yes | No |
| Update Belfry | Check for Updates (Sparkle, then `handoff`) | — | Yes | Yes |
| Move the old `install-agent.sh` agent and data (prod) | Settings, once | — | Yes | Yes |

Why registering the LaunchAgent is app-only: `SMAppService` registers an agent bundled in an app
for the app that calls it, and Login Items shows it under the app's name. A CLI can't do that
for the app. Once registered, the server runs at login whether or not the app does.

## Decisions

**Decided 2026-12-09 (owner away; revisit).** Made on the owner's behalf by the Batty session;
built in issue 0034.

1. **Pairing notifications.** *Superseded (issues 0101, 0102): the notification is now "<device>
   wants to pair: 1234" for a device pairing by PIN, without the PIN while the screen is locked,
   and has no actions; a click opens Pair a Device. The code-comparison notification below, with
   Approve and Reject, is gone.* When a pairing request waits and Belfry.app's Pairing window isn't
   frontmost, the app posts a notification on the server Mac: title "Belfry: pairing request",
   body "<device> wants to pair. Code 123 456. Approve only if the other device shows the same
   code.", with **Approve** (needs the Mac unlocked) and **Reject**, which call the same admin
   routes as the window. Time-sensitive when the system allows it, else the default level. One
   per request id: never posted again once notified or seen in the window, and removed when the
   request is approved, rejected or expires (or the Pairing window comes to the front). Clicking
   the notification opens the Pairing window. Permission is asked only the first time pairing
   is opened from the app, never at launch.
   - belfry-host can't post it itself: it's a bare executable with no bundle, and macOS ties
     notifications and their permission to an app. Without the app, pairing works from the CLI.
   - The app learns of requests from the local socket: while the status report says pairing is
     open it long-polls the pairing state (the admin route `pair list` uses); belfry-host needs
     no change.
2. **Start, Stop and Restart Server.**
   - App: Start Server, Stop Server…, Restart Server in the menu and the Status window. Stop asks
     first when shells run ("Stop the server? N running shells will end."); when a hand-started
     server holds the ports while the login item is registered it asks "Stop the server started
     by hand?" and the login item then takes over (0033's SIGTERM-then-wait). A server run by
     install-agent.sh's agent isn't stopped (launchd would start it again); the app says so.
   - CLI: `belfry server start|stop|restart` (`belfry-beta` for Beta). `stop` refuses inside an
     agent terminal (the caller's parents, or `BELFRY_TERMINAL_ID`, against the server's running
     agent terminals), asks on a terminal when shells run unless `--yes`, and refuses without a
     terminal and without `--yes`. `restart` is `handoff`. `start` kickstarts the registered login
     item (`launchctl kickstart gui/<uid>/<label>`, no `-k`); if it isn't registered it fails:
     turn on Run belfry-host at login in Belfry.app, or run belfry-host by hand.
   - The bundled agent has `KeepAlive = { SuccessfulExit = false }`: launchd restarts belfry-host
     after a crash only. belfry-host exits 0 after SIGTERM (it ends its shells first), so a
     stopped server stays stopped until Start Server, `server start` or the next login. Stop sends
     SIGTERM to the pid that answers on the socket (the same for a launchd or hand-started one).
   - launchctl runs only in BelfryShell's `Launchctl` (`print`, `kickstart`), behind
     `LaunchdControl`, used by the CLI executables and the app. Nothing calls bootstrap, bootout,
     enable or disable for the `SMAppService` agent.
3. **`belfry app open [--pairing|--devices]`.** Opens the variant's Belfry.app (found by bundle id)
   and shows Status, or that window, through the app's URL scheme: `belfry://open/<window>`
   (prod) and `belfry-beta://open/<window>` (Beta), declared in its Info.plist and opened with
   NSWorkspace (no process is spawned). It fails clearly when the app isn't installed.
   `--pairing` opens the server's pairing window, so it needs a person in a terminal, like `pair`.
4. **When the Status window shows.** At the first launch ever and whenever the user opens the
   app (Finder, Spotlight, a Dock reopen, `belfry app open`); not when it is launched as a login
   item (the launch event's `keyAELaunchedAsLogInItem`) or relaunched by Sparkle after an update
   (a flag written in `updaterWillRelaunchApplication`, or a build change since the last
   launch). When the launch can't be told apart, nothing shows. The app itself isn't a login
   item today; only its agent is.
5. **Run at login stays off** until the user turns it on in Settings: nothing registers the agent
   on its own.
6. **One server only** (built in 0033). If a hand-started belfry-host is running when the app
   registers the LaunchAgent, the app compares the status report's pid with launchd's for its
   label (`launchctl print`), shows "started by hand", and asks "Stop the running server (ends N
   running shells) and start it at login?" before sending SIGTERM and registering.
7. **The web setup code is a person's action** (issue 0035). The code lets a browser add a passkey
   with no other sign-in, the way a confirmed pairing lets a device in, so `GET
   /v1/local/admin/web/setup-code` and `POST …/setup-code/new` follow the pairing rules: the
   `belfry-admin` client, no process secret, and a caller that isn't inside a running agent
   terminal. An agent can't read or renew it; it asks the person to run `belfry web setup-code`
   or look in the app. The Status window reads the live code while it shows (so a new server
   process's new code appears) and hides the row once a passkey exists. A hand-off carries the
   code, its state and the wrong-try count to the next image. Open Web UI opens the origin the
   server reports: the tailnet origin normally, localhost with `--local-only`, where the window
   says a passkey made there works only on this Mac.

Belfry.app has been built (0026) but not yet run; the Beta copy in `~/Gibson/Batty/belfry-beta/`
is its first real test.
