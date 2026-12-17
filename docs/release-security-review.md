# Belfry broad release review

17 December 2026 · Revision `5c26364` · Swift package and host

**Status (2026-12-17):** all three findings fixed on main, each reproduced first with a failing test: finding 1 is #0152 (c3c67c9), finding 2 is #0153 (bd8a88b), finding 3 is #0154 (57da3ee; BattyHost still has to adopt the atomic attach, see docs/batty-integration.md "Limits"). The full suite (854 tests) passes on an unrestricted Mac, including the five tests that failed in the review's restricted environment. Not yet released.

**Hold broad release.** Fix the two confirmed enrollment bugs before shipping browser access. Enforce the observer cap before exposing shared hosts to multiple clients. Resolve the platform test failures on an unrestricted release machine.

The browser findings require access to the registration ceremony. Neither demonstrates entry by an unauthenticated Internet client. Their severity reflects what a persistent browser credential grants on a terminal server. The observer issue concerns availability and requires authorized access.

## 1. High · One setup code can authorize multiple passkeys

[WebAuthenticator.swift](../Sources/BelfryWeb/WebAuthenticator.swift#L248) lines 248–307 and 388–406. The server checks the code when issuing a challenge. At completion it checks the challenge and credential, then compares the code only to decide whether to clear it. Each pending challenge remains valid for up to five minutes, including after code consumption or renewal.

**Confirmed in process.** A temporary Swift test used the existing fake authenticator with distinct credential IDs. It started two registrations under one code, completed both, and observed two stored passkeys. The existing [renewal test](../Tests/BelfryTests/WebSetupCodeTests.swift#L62) also explicitly accepts an outstanding registration after rotation. Someone who previously had the code can finish enrolling after the owner believes it has been replaced or used. The caller still needs the applicable web identity checks.

**Fix and release test.** Bind each registration challenge to the current setup grant or authorizing session. Recheck that grant immediately before committing the credential. Invalidate sibling challenges when the grant is consumed, replaced or locked. Require the authorizing session to remain valid for session-based additions. Change the renewal test to require refusal while preserving the new code. Test two outstanding challenges with distinct IDs, rotation, lockout and sign-out. Only the first valid completion under a single setup grant should succeed. This follows the [OWASP guidance on final authorization checks](https://cheatsheetseries.owasp.org/cheatsheets/Transaction_Authorization_Cheat_Sheet.html).

## 2. High · Failed registration leaves a working credential

[WebAuthenticator.swift](../Sources/BelfryWeb/WebAuthenticator.swift#L299) lines 299–307, 334–352 and 442–455. Registration appends to the live credential list before saving. A storage error returns failure and leaves the code available. Sign-in consults that same list and ignores a subsequent save failure. A later successful save can persist the unexpected credential.

**Confirmed in process.** A temporary Swift test placed a regular file where the credential store needed a directory. Registration threw a storage error. The same fake authenticator then signed a fresh challenge and received a session token while storage was still unavailable. An operator cannot rely on the failed enrollment response to tell who has access.

**Fix and release test.** Encode and atomically save a candidate list before publishing it to the actor. Check the temporary file creation result. Keep the in-memory-only configuration explicit. Inject a failed write and verify the credential count stays unchanged, sign-in fails, and a later successful save and restart do not resurrect the rejected credential.

## 3. Medium · Controller replacement bypasses the observer cap

[Stream admission](../Sources/BelfryServer/BelfryServer.swift#L712) lines 712–714 and 743–780, [ShellProvider](../Sources/BelfryShell/ShellProvider.swift#L484) lines 484–509 and 948. The [contract](batty-integration.md#L1152) limits observers to eight by default. Only explicit observer requests check the count. A successful controller takeover demotes the old controller and keeps its attachment without checking capacity. Separately, observer admission reads a snapshot before an asynchronous attach, so simultaneous requests can see the same free slot.

**Static finding.** A permitted controller can leave extra observers attached, increasing output fan-out and per-client buffering. Individual queue limits do not bound the number of attachments. No load test was performed.

**Fix and release test.** Enforce capacity in the provider's serialized attachment mutation across all transports. At capacity, detach the displaced controller if takeover must succeed. With a cap of one, verify takeover with an existing observer, repeated replacement, and two concurrent observer requests for one slot. Assert both the count and which attachments still receive output.

## Verification and limits

- Swift build passed. Swift test ran 841 tests in 163 suites. Five tests reported seven issues. A focused rerun reproduced all five failures.
- GitServiceTests.swift:452 could not start FSEvents. HostServiceTests.swift:169 and ThermalSensorTests.swift:62 reported kern.boottime error 1. LogsShowTests.swift:450 and LogsStreamTests.swift:682–691 failed real system log checks. The restricted environment may explain these failures. Rerun on a release Mac and investigate any remaining failures before sign-off.
- The Linux compile script passed all five static musl targets. The glibc SDK was missing, so the script skipped the full glibc build. No Linux runtime tests were run. SwiftPM checks used --disable-sandbox inside the restricted workspace.
- The two additional regression probes were temporary and removed. No production changes were made.
- This was a targeted source and test review of web authentication, pairing and account gates, stream authorization and attachment limits. It did not independently audit the cryptography, PhotonHTTP, packaged app, live Tailscale deployment or every data service.
