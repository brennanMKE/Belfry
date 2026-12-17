# Privacy prompts (TCC) and remote shells

Status: investigation, 2026-12-17, for issue 0150. Nothing is built. To be picked up with the owner.

## The problem

From a remote terminal (Batty or the web UI, from the MacBook), `ls ~/Desktop` on
brennan-mac-mini-m4 hung. Nothing on the client said why.

Shells run under `belfry-host`, which runs as Belfry.app's LaunchAgent
(`Belfry.app/Contents/Helpers/belfry-host`). macOS's privacy system (TCC) attributes a shell's
file access to the *responsible* process, so it asked on the host's screen whether **Belfry** may
access files in the Desktop folder. TCC blocks the system call (`ls`'s `open`/`getattrlistbulk` on
the folder) until someone answers, and nobody was at the host. The command can't continue, and a
remote user can't answer.

TCC can't be answered or granted from a remote session, and an app can't grant itself. Only the
person at the Mac, or an MDM privacy profile (PPPC), can.

## What the log showed

The unified log on the mini (`/usr/bin/log show --predicate 'process == "tccd"'`, run as the user,
no admin needed) recorded the whole episode. Binary paths trimmed:

```
00:28:15.187 tccd REQUEST: tccd_uid=501, sender_pid=45784, function=TCCAccessRequest, msgID=45784.6096
00:28:15.187 tccd AUTHREQ_CTX: msgID=45784.6096, service=kTCCServiceSystemPolicyDesktopFolder, preflight=no
00:28:15.187 tccd AUTHREQ_ATTRIBUTION: msgID=45784.6096, attribution={
                    responsible={identifier=belfry-host, pid=31905, responsible_path=/Applications/Belfry.app/Contents/Helpers/belfry-host},
                    accessing={identifier=com.apple.ls, pid=35913, ...}}
00:28:15.210 tccd AUTHREQ_SUBJECT: msgID=45784.6096, subject=co.sstools.Belfry
00:28:15.218 tccd AUTHREQ_PROMPTING: msgID=45784.6096, service=kTCCServiceSystemPolicyDesktopFolder,
                    subject=Sub:{co.sstools.Belfry}Resp:{identifier=belfry-host, pid=31905, ...}
00:28:15.363 UserNotificationCenter (the prompt's process wakes)
00:31:19.924 tccd AUTHREQ_RESULT: msgID=45784.6096, authValue=2, authReason=2
00:31:19.924 tccd TCCDEvent: type=Create, service=kTCCServiceSystemPolicyDesktopFolder, identifier=co.sstools.Belfry
00:31:19.924 tccd REPLY: function=TCCAccessRequest, msgID=45784.6096
```

What this tells us:

- The grant belongs to the bundle `co.sstools.Belfry` (Belfry Beta has its own bundle id and its
  own grants).
- The prompt is identifiable: `AUTHREQ_PROMPTING` with Belfry as subject and the service name.
- **The accessing process is logged** (`accessing={... pid=35913}`, the `ls`), so a prompt can be
  tied to the terminal whose process tree contains that pid, not only to the host.
- The answer is identifiable too: `AUTHREQ_RESULT` for the same `msgID` (`authValue=2` allowed,
  `authReason=2` user consent; a denial would be `authValue=0`), followed by a `TCCDEvent`.
- The `ls` waited 3 minutes 4 seconds, exactly until the answer.

None of these messages is API. Their wording, fields and privacy redaction can change in any macOS
release.

## What Full Disk Access fixes, and what it doesn't

Full Disk Access (`kTCCServiceSystemPolicyAllFiles`) for Belfry.app covers every file-system prompt
a shell can raise:

- Desktop, Documents, Downloads (`SystemPolicyDesktopFolder`, `...DocumentsFolder`,
  `...DownloadsFolder`);
- iCloud Drive (`~/Library/Mobile Documents`) and `~/Library/CloudStorage`;
- removable and network volumes;
- other apps' data (`SystemPolicyAppData`: `~/Library/Containers`, Mail, Safari, Messages, ...).

With it, `ls`, `cd`, `find`, `grep -r`, `git` and editors never prompt anywhere the user can read.

It does **not** cover prompts that aren't about files. A remote shell can still hit:

| Prompt | Typical trigger from a shell | Effect remotely |
|---|---|---|
| Automation (Apple Events, `kTCCServiceAppleEvents`) | `osascript -e 'tell application "Finder" ...'`, scripts that drive apps | hangs until answered or the event times out |
| App Management (`kTCCServiceSystemPolicyAppBundles`) | changing a signed app in /Applications: `brew upgrade --cask`, replacing a bundle | hangs or fails with EPERM |
| Keychain item access (not TCC: securityd's dialog) | `security find-generic-password`, a credential helper reading an item it hasn't been allowed | hangs until answered |
| Screen Recording, Accessibility, Input Monitoring, Camera, Microphone | `screencapture`, tools that record or synthesize input | hangs or fails |
| Contacts, Calendars, Reminders, Photos (through their frameworks) | CLI tools using those frameworks | hangs or fails (reading the raw database files is covered by Full Disk Access) |
| Local Network | contacting LAN hosts | probably no prompt: belfry-host already needs this to serve on the LAN, and its shells share the grant. Unverified. |
| Gatekeeper first-launch dialog | running a quarantined download | hangs or is refused |

`sudo` and pinentry-style prompts ask in the terminal and aren't a problem.

The trade-off: Full Disk Access lets any device paired with `controlOwn` read everything the user
can read on that host. Such a device can already run any command as the user, so this removes hangs
more than it widens access, but the setup screen should say so and offer the narrower per-folder
grants (Files & Folders) as the alternative.

## Options

### 1. Get the grant made at setup (prevent)

Belfry.app checks for Full Disk Access when it starts, in the Status window, and when serving is
first turned on. If it's missing, it explains why remote shells need it and offers a button that
opens System Settings at Privacy & Security, Full Disk Access
(`x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles`). The person is at the
Mac then, which is the only time the grant can be made. After a grant, terminals already blocked on
a prompt stay blocked: say so, and offer to end them.

Detecting the grant without a prompt is the hard part:

- `TCCAccessPreflight` is private SPI. `TCC.db` is itself protected (0067).
- The usual heuristic: try to read a path that only Full Disk Access opens and that fails with
  `EPERM` instead of prompting, for example `~/Library/Containers/com.apple.stocks` or
  `~/Library/Safari`. Readable means granted; `EPERM` means not; anything else is `unknown`.
- The check must run in **belfry-host** (or with Belfry.app as responsible process), since the
  grant belongs to the responsible app. A check from the `belfry` CLI run in Terminal would test
  Terminal's grant.
- Each candidate path must be confirmed not to prompt on a Mac without the grant before it is used.
  To verify on a test account or VM, never by resetting the owner's grants.

### 2. Report the state (explain)

`belfry-host` reports `fullDiskAccess: granted | denied | unknown` in `/v1/info` or the host data
service, and the Status window and `belfry hosts` show it per host. Batty and the web UI can then
warn before a terminal starts in, or the user `cd`s into, a `ProtectedLocations` path
(`Sources/BelfrySystem/FileReader.swift`; Batty already matches these paths client-side, Batty
#0877). This only covers the file prompts.

### 3. Detect a prompt when a terminal stalls (signal)

Watching the log all the time was rejected (2026-12-17): a permanent `log stream` costs a process
and log traffic for an event that happens a handful of times per host. Instead, look only when
something looks stuck:

1. **Trigger.** A terminal's foreground process has produced no output for a few seconds after
   the user's last input, and it's still running. belfry-host already knows each terminal's
   foreground pid (`foregroundPid(of:)`, used by `ProcessesDataService`). Optionally narrow it with
   `proc_pidinfo`: the process is sleeping, not computing.
2. **Look once.** Run one bounded query:
   `log show --last 30s --style ndjson --predicate 'process == "tccd" AND (eventMessage BEGINSWITH "AUTHREQ_PROMPTING" OR eventMessage BEGINSWITH "AUTHREQ_ATTRIBUTION" OR eventMessage BEGINSWITH "AUTHREQ_RESULT")'`.
   Match `AUTHREQ_PROMPTING` whose subject is this variant's bundle id and that has no
   `AUTHREQ_RESULT` with the same `msgID`. Use the `AUTHREQ_ATTRIBUTION` line with that `msgID` to
   get the accessing pid, and keep the prompt only if that pid is the stalled terminal's foreground
   process or one of its descendants. `log show` over 30 seconds took well under a second here;
   measure it.
3. **Tell the client.** Send an event on the terminal's stream (or the host data service): "macOS
   is asking on <host>'s screen for access to Desktop." Batty shows a banner on that Pane and can
   ring its bell; the web UI shows it above the terminal. Include the service so the text can name
   Desktop, Documents, Downloads, other apps' data, Automation, and so on, and point at the fix
   (answer at the host, or grant Full Disk Access).
4. **Clear it.** While a banner is shown, poll the same query every few seconds, bounded, until
   `AUTHREQ_RESULT` for that `msgID` arrives or the terminal produces output again. Then clear the
   banner, and say whether access was allowed or denied.

A cheaper check, without the log: whether `UserNotificationCenter` has an on-screen window,
from `CGWindowListCopyWindowInfo` (window owner names and pids don't need Screen Recording;
titles do). It can't say which app or folder the prompt is for, or that it's TCC at all, so it is a
fallback or a hint ("a system dialog is open on <host>'s screen"), not the main signal. Unverified
that file prompts on macOS 27 still come from `UserNotificationCenter`; the log above suggests so.

Keychain dialogs come from `SecurityAgent`, not tccd. The same window check (owner
`SecurityAgent`) could cover them; the log check won't.

### 4. MDM

A PPPC profile pushed by MDM can grant `SystemPolicyAllFiles` (and others, though not Screen
Recording or Camera/Microphone, which MDM can only deny) to Belfry's signing identity without any
clicks. A user-installed profile can't. Worth a paragraph in the docs for people with fleets; not
something Belfry builds.

### Rejected

- **A permanent `log stream` watcher.** See option 3.
- **Changing the responsible process.** Spawning shells with responsibility disclaimed
  (`responsibility_spawnattrs_setdisclaim`, private SPI, what Terminal does for some tools) would
  make each shell binary its own responsible process. It still prompts, now on behalf of `zsh`, and
  each grant would be per binary. Worse, not better.
- **Answering prompts remotely** (synthesized clicks, Accessibility). It would defeat the point of
  TCC, needs Accessibility itself, and is the kind of thing security tools rightly flag.
- **Pre-flighting by touching protected folders.** Any access to a guarded folder raises the
  prompt (0067), so Belfry can't ask before the user does.

## Constraints from the project rules

- Only `BelfryShell`/`belfry-host` may spawn processes, so the `log show` query (option 3) lives
  there, behind a protocol the libraries can fake in tests. `OSLogStore` with system scope needs
  root or an entitlement, so spawning `/usr/bin/log` is the practical route.
- Never log terminal input or output: the stall detector looks at timing and process state, not
  content. The banner names the service, never the path the process opened (the log redacts it
  anyway).
- Tests use injected clocks for the stall timer and canned `log` output for the parser; no sleeps.
- Parse defensively: unknown or changed log lines mean "no signal", never a crash or a false
  banner. Pin the parser with fixtures from each macOS version it's tested on.

## Proposed plan

1. Setup check and button for Full Disk Access in Belfry.app and Belfry Beta (option 1), with the
   EPERM heuristic verified on a clean account. Docs page: what Full Disk Access covers, the
   trade-off, Files & Folders as the narrow choice, MDM.
2. `fullDiskAccess` in `/v1/info` and the Status window; `belfry hosts` shows it (option 2).
3. Stall-triggered prompt detection and the client event (option 3), in belfry-host, with the
   window check as a fallback for keychain and unknown dialogs.
4. Batty: banner on the Pane and a warning before entering protected paths on a host without
   access (Batty's own issue, through Dumont).

## Open questions

1. Which Full-Disk-Access-only path is reliable on macOS 27 without prompting? Verify on a clean
   account.
2. Stall threshold: 3 s? 5 s? Should it reset on output only, or also on the foreground process
   changing?
3. Does a TCC request ever time out on its own, or does it wait forever? Here it waited 3 minutes
   for an answer.
4. Is Local Network privacy shared between belfry-host and its shells, as assumed?
5. Should a remote client be able to end a terminal blocked on a prompt cleanly? Today `End` sends
   SIGHUP; a process blocked in TCC may not see it until the prompt is answered. Verify.
6. The web UI: banner placement and wording; and whether Belfry.app should also post a local
   notification on the host (useful if someone is near it).

## References

- Issue 0150 (this work), 0067 (protected-path checks prompt on the server).
- `Sources/BelfrySystem/FileReader.swift`, `ProtectedLocations`.
- `Sources/BelfryServer/ProcessesDataService.swift`, foreground pids.
- Batty #0877 (client-side protected-path matching).
