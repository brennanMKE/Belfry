# Bug hunt, 2026-12-22 to 2026-12-24

Brennan, 2026-12-22 (in the Batty session, relayed): "I want to grind on this project along with
Belfry to find and fix as many bugs as possible." and "Tell the Belfry agent about this as well and
also tell it to set up a plan to iterate. We will grind together!" Runs until about 2026-12-24
21:30. Batty's plan is `docs/bug-hunt-2026-12.md` in the Batty repo; this is Belfry's.

## The loop

Each round, until the time is up:

1. **Hunt.** Take one area below. Read the code, then try to break it with throwaway tests: random
   and hostile input, slow or vanished peers, real PTYs through `ShellProvider`, hand-offs, wrong
   order, concurrency. A finding counts only with a failing test or an exact code path.
2. **File.** Every real finding becomes an issue (`issues/`, the issues skill) with its severity.
   Nothing is fixed without an issue.
3. **Fix.** In severity order. The failing test becomes the regression test.
4. **Prove.** Per merge: `swift build`, `swift test` (read the counts), and
   `scripts/linux-compile-check.sh` with the glibc SDK. Push to main after that passes.
5. **Report.** Findings on Batty's side go to Batty with a failing test or code path; Batty sends
   Belfry's the same way.

## Order of severity

1. Crashes of belfry-host, lost or altered terminal input or output, lost terminals or data
2. Acting on the wrong terminal, device or Project; permission or trust mistakes
3. Features that don't work, or fail without saying so
4. Wrong messages, docs that disagree with the code
5. Unreliable tests

## Areas

| # | Area | What to attack |
|---|---|---|
| 1 | Input and output | Large pastes, bracketed paste across frames, `sequencedInput`, floods of output, slow readers, replay and `since` (0191) |
| 2 | Untrusted bytes | Every decoder fed by a device or the local tier: data frames, stream frames, REST bodies, pairing, stored files; nesting, size, encoding (0188) |
| 3 | Hand-off and restart | `HandoffState`, records, documents and runs across hand-off and a real restart; input and typed input in flight; a hand-off during create or end |
| 4 | Control and many clients | Take and give control, `ifUncontrolled`, demotion during requests (0187), observers, many streams per device, reconnect storms |
| 5 | Permissions and pairing | `controlOthers`, revocation mid-stream, unpair, `creatorOnly`, data service gates, PIN pairing races |
| 6 | Stores | Records, documents (0182), runs (0186), paired devices, accounts: damaged, missing, read-only, full disk, wrong mode, concurrent writers |
| 7 | Connections | Idle close (0190), half-close, slow consumers, keepalive, connection limits, the local socket's folder and peer checks |
| 8 | CLI | Every verb with bad, missing and hostile input; no server; wrong instance; exit codes; `--json` shapes; `--env-inherit` (0189) |
| 9 | Data services | git, files, processes, host, logs: huge, empty, vanishing sources; limits and pausing |
| 10 | Linux | belfry-host on Linux paths (`/proc`, systemd unit, packages), only where it can be tested without disturbing yoyo or diane |

First round: 1, 2, 3, 4. Then 5, 6, 7. Then 8, 9, 10. Then again where most was found.

## Rules

- Running Projects (0186) and the `belfry project` CLI (0183) are being built first; the hunt works
  on main beside them and never edits the files an agent is changing.
- Never touch running belfry-host processes (prod or beta), `/Applications`, `~/Library/Application
  Support`, the Keychain, or the user's terminals. Tests use in-process providers, temporary data
  folders and their own sockets.
- cameron is shared with Batty: at most one VM at a time, none planned on Belfry's side. Nothing
  heavy on 2026-12-23 from 00:00 to 04:00 (LocalAI). Tell Batty before a long run. At most two Belfry
  agents build at once.
- Tests that prove a bug use fakes or private stand-ins, and no sleeps.
- Releases, signing, tags and closing issues are Brennan's, each time.
- Stage files by name; never `git add -A`.

## Results

| Round | Areas | Findings filed | Fixed |
|---|---|---|---|
| 1 (Dec 22) | 2 untrusted bytes | 0188, 0200–0204 | 0188, 0200–0203 (0204 flaky tests open) |
| 1 (Dec 22) | 1 input and output | 0191, 0210, 0211 | all |
| 1 (Dec 22) | Batty remote hunt | 0192–0196, 0233, 0234–0236 | 0192, 0196, 0233, 0234–0236 (0193–0195 open) |
| 1 (Dec 22) | running Projects, CLI | 0220, 0221, 0230–0232 | all |
| 1 (Dec 22) | 3 hand-off (with 0192) | 0240 | open |
| 1 (Dec 22) | 9 data services (git) | 0250 | all |
