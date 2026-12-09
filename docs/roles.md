# Roles: belfry-host, Belfry.app and the belfry CLI

Status: proposal for the owner's review (2026-12-09). Items marked **Decision** need the owner.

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

"Person" means the server refuses the request from a process inside a Belfry agent terminal, and
the CLI also requires a terminal on stdin and stdout. The app counts as a person: it isn't inside
a Belfry terminal and only acts on a click.

| Action | Belfry.app | belfry CLI | Needs a person | Needs the app running |
|---|---|---|---|---|
| Server status, version, ports, limits | Menu status line | `status`, `diagnostics` | No | No |
| Open pairing, see the code, approve or reject | Pair a Device… | `pair`, `pair open/list/confirm/reject/close` | Yes | No |
| List devices, change permissions, unpair | Devices… | `devices` | Yes (to change) | No |
| Create, list, read, send to, wait on, close terminals | No (Batty and the web UI do this) | `create`, `list`, `output`, `send`, `wait`, `close`… | No (secrets and permissions apply) | No |
| Restart in place, keeping shells | After an update | `handoff` | Yes | No |
| Open the web UI | Open Web UI | — | — | Yes |
| Run the server at login (register the LaunchAgent) | Settings → Run belfry-host at login | — | Yes | Yes |
| Start or stop the server now | — (proposed) | — (proposed) | Yes | — |
| Update Belfry | Check for Updates (Sparkle, then `handoff`) | — | Yes | Yes |
| Move the old `install-agent.sh` agent and data (prod) | Settings, once | — | Yes | Yes |

Why registering the LaunchAgent is app-only: `SMAppService` registers an agent bundled in an app
for the app that calls it, and Login Items shows it under the app's name. A CLI can't do that
for the app. Once registered, the server runs at login whether or not the app does.

## Pairing notifications

**Recommendation:** when a pairing request arrives, Belfry.app (if running) posts a macOS
notification on the server Mac: "Brennan's MacBook Air wants to pair — code 123 456", with
**Approve** and **Reject** buttons. Approving there is the same as Confirm in the window: the
person compares the code with the one on the other device. The notification is only a shortcut:
without the app, pairing works from the CLI as today.

- belfry-host can't post it itself: it's a bare executable with no bundle, and macOS ties
  notifications and their permission to an app.
- The app learns of requests by watching the local socket's status (pending requests are already
  in `pair list`); belfry-host needs no change.
- Over Screen Sharing the notification shows on the shared screen like any other.

**Decision 1:** add the notification with Approve/Reject (recommended), notification only (Approve
opens the pairing window), or none.

## Gaps and decisions

- **Decision 2: starting and stopping the server.** Today there is only "Run at login" in the app,
  and no CLI verb. Proposal: the app's menu gets **Start Server / Stop Server**; the CLI gets
  `belfry server start|stop|restart`, which kicks or stops the app-registered LaunchAgent with
  `launchctl` (it can't register it). Stopping ends every shell, so both ask first and show the
  running count, as `install-agent.sh` does. `handoff` stays the way to restart while keeping shells.
- **Decision 3: `belfry app open`.** Proposed as the only verb that touches the app (it opens
  Belfry.app, for example to show the pairing window). Worth having, or leave it out?
- **Decision 4: one server only.** If a hand-started belfry-host is running when the app
  registers the LaunchAgent, the agent's copy can't bind and launchd retries every 10 s until the
  other one stops. Proposal: the app detects that case and offers "Stop the running server
  (ends N shells) and start it at login", instead of failing quietly. Built in 0033: the app compares the
  status report's pid with launchd's for its label (`launchctl print`), shows "started by hand",
  and asks before sending SIGTERM and registering.
- Belfry.app has been built (0026) but not yet run; the Beta copy in `~/Gibson/Batty/belfry-beta/`
  is its first real test.
