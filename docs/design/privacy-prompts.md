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

## What freefall does (reviewed 2026-12-17)

freefall (`~/Developer/AI/freefall`, 0.3.0, a computer-use app for the Mac) lives with TCC every
day: it needs Screen Recording, Accessibility, Input Monitoring and Microphone. It handles
*its own* grants; it doesn't run shells, so it never meets the file prompts Belfry's shells raise.
What carries over:

**1. Check without prompting, and only with public preflight calls.** `PermissionsModel`
(`app/Sources/FreefallApp/AppState.swift`, "Permission checks; none of these prompt") uses
`CGPreflightScreenCaptureAccess()`, `AXIsProcessTrusted()`, `CGPreflightPostEventAccess()`,
`CGPreflightListenEventAccess()` and `AVCaptureDevice.authorizationStatus(for:)`. Each has a public
no-prompt preflight. Full Disk Access and the folder services have none, which is why Belfry needs
the EPERM heuristic (option 1). If Belfry ever reports Accessibility, Screen Recording or
Automation for its shells, these are the calls to use.

**2. Don't trust the preflight alone; prove the grant by using it.** `InputReadiness.Permissions`
(`app/Sources/FreefallCore/InputReadiness.swift`) notes that `CGPreflightScreenCaptureAccess()`
"can say no while capture works (right after a grant, or after an update), so it is never the only
evidence". freefall treats a real captured frame in the last 5 s as proof (`screenFramesSeen`,
`screenRecordingWorks = screenRecording || screenFramesSeen`). 0.3.0's release notes: "A Screen
Recording check that wrongly says the permission is missing no longer stops a request." For Belfry:
`fullDiskAccess` should be `granted` if *either* the heuristic says so *or* a shell recently read
inside a protected folder without a prompt; and a `denied` from the heuristic should warn, never
block.

**3. Make the grant easy, at the right moment, for the right app.** Onboarding has a permissions
step that lists each grant with one line of why ("See your screen, so it knows where to click")
and a button per grant. `PermissionsModel.open(pane)` first triggers the system request
(`CGRequestScreenCaptureAccess()`, `AXIsProcessTrustedWithOptions(prompt: true)`,
`AVCaptureDevice.requestAccess`) because "macOS lists an app under a privacy setting only after the
app has asked for it", then opens
`x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture` (or
`Privacy_Accessibility`, `Privacy_Microphone`, `Privacy_ListenEvent`). For Belfry: Full Disk Access
doesn't have this problem (the list has a + button and the user can add Belfry.app), but the
Files & Folders entries do, so the narrow option needs Belfry to touch each folder once while the
user is at the Mac, from belfry-host so the entry is for the right responsible app.

**4. Re-check when the user comes back, poll only while the screen is open.** Onboarding refreshes
on `NSApplication.didBecomeActiveNotification` (the user returns from System Settings) and polls
once a second only while the permissions page is showing (`poll()`/`stopPolling()`). The Status
window can do the same: no background polling.

**5. Grants belong to the app, not the terminal; say so.** README and SECURITY.md say permissions
"must go to **Freefall**, not to the agent's terminal or editor", and `freefall doctor` reports
both the terminal's grants and Freefall.app's own, saying which one counts (0.3.0: "reports
Freefall.app's own permissions, not only those of the terminal it runs in"). For Belfry: the `belfry`
CLI run in Terminal would test Terminal's grant, not Belfry's. The answer has to come from
belfry-host (`/v1/info`), and the docs should say Full Disk Access goes to Belfry.app (and Belfry
Beta), not to Terminal or Batty.

**6. Grants are tied to the code signature.** README: "Every ad-hoc build has a new signature, and
macOS ties Screen Recording, Accessibility, Input Monitoring and Microphone to it, so after a
rebuild those permissions quietly stop working (System Settings still shows them on, for the old
build)." freefall's `make app-stable` signs with a stable identity. For Belfry: release and Beta
builds are Developer ID signed, so grants survive updates; but a dev build installed with
`scripts/install-agent.sh` must keep the same designated requirement, or Full Disk Access silently
stops working while Settings shows it on. Verify what `install-agent.sh` signs with.

**7. Grants apply to a new launch.** README: "after granting it, quit and reopen Freefall, since
macOS applies the permission only to a new launch." That's documented for Screen Recording. If it
also holds for Full Disk Access on a running belfry-host, the setup flow must restart belfry-host
after the grant, which ends every terminal. Test it (open question 7); file access is checked by
tccd per request, so it may not need a restart, but Belfry must not assume either way.

**8. System dialogs are recognisable by bundle id.** freefall's brain never types into these
(`ADOPT_NEVER`, `src/freefall/brain/loop.py`): `com.apple.SecurityAgent` (passwords, keychain),
`com.apple.CoreServicesUIAgent` / `com.apple.coreservices.uiagent` (Gatekeeper and other system
dialogs), `com.apple.UserNotificationCenter` (alerts, and the TCC file prompt seen above),
`com.apple.LocalAuthentication.UIAgent` (Touch ID). It reads them from
`NSWorkspace.shared.frontmostApplication`. For Belfry this suggests an **event-driven** signal with no
log and no polling: Belfry.app (which runs in the user's GUI session) observes
`NSWorkspace.didActivateApplicationNotification` and `didLaunchApplicationNotification`; when one of
these agents comes forward while a remote terminal is stalled, it tells belfry-host, which tells the
client "a system dialog (password / privacy / Gatekeeper / Touch ID) is open on <host>'s screen".
It names the kind of dialog but not the folder; the one-off `log show` query (option 3) can add the
detail for TCC. Unverified: whether a TCC prompt activates `UserNotificationCenter` when another app
is in front, and whether these notifications arrive when the screen is locked or nobody is logged
in to the GUI (then nothing can answer anyway).

**9. Name new permissions as macOS adds them.** 0.3.0: "macOS 27.3: ... the 'System & App
Protection Override' permission is named and explained." The list of prompts in this doc will go
stale; each macOS release needs a pass.

What freefall doesn't have: anything for Full Disk Access or folder prompts, a way to see prompts
raised by child processes, or remote answering. Nothing in it changes the conclusion that the grant
must be made at the Mac.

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
3. Stall-triggered prompt detection and the client event (option 3), in belfry-host. For the
   "a dialog is open" signal prefer Belfry.app's `NSWorkspace` activation notifications for the
   system agents freefall lists (event-driven, covers keychain, Gatekeeper and Touch ID too), and
   use the one-off `log show` query only to name the folder or service.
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
7. Does a Full Disk Access grant take effect for a running belfry-host, or only after a relaunch
   (as freefall documents for Screen Recording)? A relaunch ends every terminal.
8. Does `scripts/install-agent.sh` sign dev builds with a stable designated requirement, so grants
   survive reinstalls (freefall's point 6)?
9. Does a TCC file prompt make `UserNotificationCenter` the active app, so the `NSWorkspace`
   notification fires?

## References

- Issue 0150 (this work), 0067 (protected-path checks prompt on the server).
- `Sources/BelfrySystem/FileReader.swift`, `ProtectedLocations`.
- `Sources/BelfryServer/ProcessesDataService.swift`, foreground pids.
- Batty #0877 (client-side protected-path matching).
- freefall: `app/Sources/FreefallApp/AppState.swift` (`PermissionsModel`),
  `app/Sources/FreefallCore/InputReadiness.swift`, `src/freefall/brain/loop.py` (`ADOPT_NEVER`),
  README (permissions, signing), docs/release-notes/v0.3.0.md.
