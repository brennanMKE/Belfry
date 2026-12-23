# Security review: browser control (issue 0006)

Reviewed 2026-12-08: `BelfryWeb` (`BelfryWebServer`, `WebAuthenticator`, `WebAuthn`, web assets),
`BelfryShell` (`ShellProvider`, `PTYProcess`), `BelfryServer.serveStream` and `belfry-host`.
Browser control means a signed-in browser can type into a shell. That is remote code execution
as the host's user by design, so every layer below exists to make sure the browser is the owner's.

## Threat model

- **In scope:** another tailnet user or device; a web page on another origin open in the owner's
  browser (CSRF, cross-site WebSocket hijacking, framing); another local user on the Mac who can
  reach the loopback port and forge headers; a slow or hostile signed-in client exhausting memory.
- **Out of scope:** a compromised owner account on Tailscale, a compromised owner browser or
  passkey provider, and code already running as the owner's user (it can run shells anyway).

## Layers as built

1. **Loopback listener.** `BelfryWebServer` refuses any host but `127.0.0.1`, `::1` or
   `localhost`. Tailscale Serve terminates HTTPS and forwards to it.
2. **Tailnet identity.** `WebGate` runs before every route and the WebSocket upgrade and requires
   `Tailscale-User-Login` to equal the owner (case-insensitive). This relies on Tailscale Serve
   setting the header from the caller's tailnet identity and replacing any copy the client sent.
3. **Passkey session.** Everything but the session status and the passkey ceremonies needs the
   `__Host-belfry` cookie (32 random bytes, `HttpOnly; Secure; SameSite=Strict; Path=/`, no
   `Domain`), minted only after a verified passkey registration or sign-in and kept in memory, so
   a restart signs every browser out.
4. **Origin.** Every request other than GET and HEAD must carry our exact `Origin`, and the
   WebSocket upgrade checks `Origin` too. GET routes change nothing.
5. **WebAuthn.** ES256 only; `clientDataJSON` type, challenge, exact origin and `crossOrigin`
   checked; RP ID hash, user present and user verified flags checked; assertions verify the
   signature over `authenticatorData || SHA-256(clientDataJSON)`; a counter that moves must move
   forward; challenges are single use, typed (registration or sign-in) and expire in 5 minutes.
6. **First passkey.** Needs the 8-digit setup code printed on the server Mac; 5 wrong tries
   disable it until belfry-host restarts. A signed-in browser may add more passkeys.
7. **Headers.** CSP `default-src 'self'` with `frame-ancestors 'none'`, `base-uri 'none'`,
   `form-action 'self'`; `X-Frame-Options: DENY`; `nosniff`; `Referrer-Policy: no-referrer`;
   JSON with `Cache-Control: no-store`. The page builds the DOM with `textContent` only.
8. **Logging.** Nothing logs terminal input or output: `os.Logger` calls cover spawn failures,
   refused auth (error kind only), passkey names and dropped attachments. The setup code goes to
   stdout, which `scripts/install-agent.sh` writes to a 0600 log under `~/Library/Logs/Belfry`.
   The running terminals' ids, titles, commands, pids and start times go to a 0600 `status.json`
   in the data folder for `install-agent.sh` (#0015), not to any HTTP route, since Tailscale
   Serve proxies every path to the loopback listener.

## Findings fixed

| # | Finding | Fix | Test |
|---|---|---|---|
| 1 | **Unbounded output per attachment.** Each attachment's `AsyncStream` buffered without limit, so a browser that stopped reading made the server hold everything the shell printed. | `FrameOutlet` (BelfryServer) bounds each attachment at 4 MiB or 4096 frames queued. Past either, the client gets one `.error` frame and the stream finishes; `ShellProvider` drops the attachment, and `serveStream` closes the socket with 1013 and the reason. Cutting the client off was chosen over dropping frames (`bufferingNewest`/`Oldest`) because a terminal stream with holes in it leaves the screen corrupt, while reopening gets a coherent replay from scrollback. Queued bytes are counted exactly, from the stream's own remaining-capacity count, without instrumenting the consumer. | `FrameOutletTests` (3), `ShellLimitTests.dropsAnAttachmentThatFallsBehind` |
| 2 | **Attachment leak on a failed send.** If a send to the socket threw (client gone mid-write), `serveStream` rethrew before `attachment.detach()`, leaving the attachment registered, holding the controller slot and buffering output forever. | `serveStream` detaches on every exit path. | - |
| 3 | **Signing out did not end live streams.** A session ending (sign-out or the 12-hour expiry) only stopped new requests; an open terminal stream kept working. | `WebAuthenticator.waitUntilSessionEnds` resumes on sign-out or expiry; the stream handler races it and closes the socket with 1008 "signed out". | `WebServerTests.signingOutEndsLiveStreams`, `WebSessionTests.waitingEndsWithTheSession`, `cancellingAWaitReturns` |
| 4 | **Stream refused only after the upgrade.** A request without a session got `101` and then a close. | `WebGate` answers `401` on `/api/stream` without a live session, before the upgrade; the in-handler check stays. | `WebServerTests.streamsNeedASessionBeforeTheUpgrade` |
| 5 | **Unbounded pending challenges.** Anyone passing the owner check (or a local user forging the header) could ask for sign-in options in a loop and grow the challenge table for 5 minutes at a time. | At most 32 pending challenges; the oldest is dropped. | `WebSessionTests.pendingChallengesAreCapped` |
| 6 | **Expired sessions never pruned** unless their cookie came back. | Pruned whenever a session is minted. | - |
| 7 | **Same credential registrable twice.** | Refused with `credential already registered`. | `WebSessionTests.aCredentialRegistersOnce` |
| 8 | **Resize unbounded.** Any non-zero grid up to 65535 x 65535 reached `TIOCSWINSZ`, making full-screen programs allocate huge buffers. | `StreamGate` refuses grids with a zero side or a side over 4096, for every provider. | `StreamInputTests.refusesGridsOutOfRange` |
| 9 | **Inbound messages up to 16 MiB** (PhotonHTTP's default) went straight to the PTY. | The browser stream takes messages up to 1 MiB; the page sends input in 64 KiB pieces so large pastes still work. | - |
| 10 | **Close reasons over 123 bytes throw.** An attach error naming a long, client-chosen terminal id made `close` throw instead of closing. | `BelfryServer.closeReason` truncates on a character boundary. | `StreamInputTests.closeReasonsFitInAControlFrame` |
| 11 | **Unbounded terminals.** Each holds a PTY (the system has a few hundred) and up to 1 MiB of scrollback. | `ShellProvider` allows 64 running terminals by default (`maxTerminals`). Since 0020 the browser is one creator under `TerminalLimits` (64 running since 0171, changeable by the server's user; 3 at once then 6 a minute, 429 with the reason), the provider's ceiling is 128 (503), and ended terminals keep 64 KiB each, at most 256 or 64 MiB in all (since 0241 they keep the output a running one does, at most 256 or 256 MiB in all, the oldest cut to 64 KiB before any is evicted). | `ShellLimitTests.capsRunningTerminals`, `WebServerTests.browserCreatesAreLimitedAsOneInteractiveCreator`, `EndedRetentionTests` |
| 13 | **Observers per terminal not capped** (was an accepted risk). | 0020: at most 8 observers per terminal (`TerminalLimits.maxObservers`), checked in `BelfryServer.serveStream` for the browser, the TLS API and the local tier; a further observer gets an `error` frame and close 1008. | `LimitsEndToEndTests.observersPastTheCapAreRefused`, `LocalTierLimitTests` |
| 12 | **Missing hardening headers.** | Added `Strict-Transport-Security`, `Cross-Origin-Opener-Policy: same-origin`, `Cross-Origin-Resource-Policy: same-origin` and a `Permissions-Policy` denying camera, microphone and geolocation. | `WebServerTests.responsesCarrySecurityHeaders` |

## Accepted risks

- **Local users can forge `Tailscale-User-Login`.** The listener is loopback cleartext, so any
  process on the Mac can send the owner's login. The passkey session is what stops them; the setup
  code (printed only to the owner's 0600 log and terminal) stops them enrolling a passkey. With
  `--local-only` the owner check is off entirely, which is the same exposure.
- **A setup code exists on every start**, even when passkeys are enrolled, so the owner can
  recover from a lost passkey. Whoever can read the owner's log can enroll a passkey; that is
  already the owner's account. Five wrong tries disable it (a local user can burn it, forcing a
  restart: denial of service only).
- **The registered public key is not bound to the attested credential data.** The browser hands
  over `getPublicKey()` and no CBOR is parsed. A client that lies only registers a key it holds
  itself, and it needed the setup code or a session to get here. Attestation is "none" by design.
- **Session lifetime is a fixed 12 hours, with no idle timeout,** and a sign-in does not revoke an
  older token the same browser held. Tokens live only in memory and in an `HttpOnly`,
  `SameSite=Strict` cookie; revisit if sessions ever persist across restarts.
- **`style-src 'unsafe-inline'`** stays in the CSP: xterm.js sets inline styles. Scripts remain
  `'self'` only, and the page never inserts HTML.
- **Input to a PTY that isn't reading** (`PTYProcess.pending`) is not bounded. Only the signed-in
  controller can send it, inbound messages are capped at 1 MiB and read one at a time, and
  dropping keystrokes silently would be worse. Revisit if non-owner controllers are added.
- **Attachments per terminal** beyond the 8-observer cap (0020) are bounded only by one
  controller at a time; each attachment is bounded by `FrameOutlet`, and only the owner can open them.
- **Setup code comparison is not constant time.** Five tries for a 10^8 space make timing moot.
- **`GET /api/session` and the sign-in options** reveal the server name, owner login, passkey
  count and credential ids to anyone passing the owner check. None of it grants access.

## Follow-ups

- Per-device permissions and audit for browser control once PhotonHTTP exposes peer identity
  (0007); today every browser acts as `ClientIdentity("browser")`.
- The page could reconnect by itself after a 1013 close instead of showing the reason.
