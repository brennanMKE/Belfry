# Security review: pairing and the server (issue 0105)

Reviewed 2026-12-12, before the first release (0.1.0). In scope: PIN pairing (`BelfryPAKE`,
`PairingCoordinator` and `PINPairingCoordinator`, `BelfryPINPairing`, docs/design/pairing-pin.md),
key pinning on macOS (PhotonHTTP's Network.framework listener) and Linux (PhotonHTTP 0.0.4's
`TLSSocketListener` and its OpenSSL verify callback), per-device permissions (`Caller`,
`ProcessAccess`, the tags and description routes from 0109 and 0110), the account gate, the local
tier, terminal records (0097), named instances (0096), the Linux build (0103), logging, denial of
service limits, and what changed in the web UI since docs/security-review-browser.md.

Method: reading the code at 54034ff, plus two scratch probes (below). Nothing ran against a real
host. Findings that need a code change are filed as issues 0120-0128 (milestone 0.1.0); none was
fixed here.

## Threat model

- **In scope:** anyone who can reach the API port (the LAN, the tailnet, any interface the port is
  bound on), before and while the owner has a pairing window open; a machine in the middle of a
  pairing; a paired device acting beyond its permissions, or after it is unpaired or demoted; a
  process inside an `agent` terminal (the local tier treats it as less trusted than a person);
  other local users of the machine; a slow or hostile peer exhausting resources.
- **Out of scope:** code running as the server's user outside an agent terminal (it can run shells
  anyway), a compromised owner account (Tailscale, OIDC issuer), a compromised paired device with
  `controlOwn` (it runs shells by design).

## Findings by severity

No critical or high finding. Nothing found lets a peer without the PIN, or without a paired key,
reach a shell. Two Medium, seven Low.

### Medium

**M1. Untrusted device names reach the owner's terminal and logs with control characters (#0120).**

- *What:* `startPIN` checks only that the device name is 1 to 64 characters after trimming
  (`Sources/BelfryServer/PINPairingCoordinator.swift:98-99`). The name comes from any peer that
  completes a TLS handshake while the window is open, so it is unauthenticated. `belfry pair`
  prints it through `Format.oneLine` (`Sources/BelfryCLIKit/Command.swift:680-702`), and `oneLine`
  removes only newlines and tabs (`Sources/BelfryCLIKit/Format.swift:42-44`), so ESC, CSI (U+009B),
  OSC and BEL sequences reach the terminal. `belfry-host --pair` prints the raw name, newlines
  included, to stdout (`Sources/BelfryHost/BelfryHostMain.swift:446-455`), which is `host.log` under
  launchd and the journal under systemd. The same name is the paired device's name afterwards
  (`belfry devices`, terminal creators) and goes into the notification text
  (`Sources/BelfryAppKit/PairingNotifications.swift:25-26`). `os.Logger` lines are safe:
  `LogText.name` replaces control characters. Terminal titles (set by any program's output with
  OSC 0/2) take the same `oneLine` path in `belfry list`.
- *Impact:* someone on the network during an open window can rewrite what `belfry pair` shows: clear
  the screen, fake the key hash prefix or a "Paired" line, set the window title, and in terminals
  that honour it write the clipboard (OSC 52). It can't learn the PIN or pair this way, but the PIN
  screen is exactly where the owner decides whom to trust.
- *Fix:* refuse device names containing control characters (general categories Cc, Cf such as bidi
  overrides, Zl, Zp) in `startPIN`, as `TerminalDescription.problem` does; make `Format.oneLine`
  replace every control character, C1 and DEL included; print the name in `printPairing` through
  `LogText.name` or `oneLine`.

**M2. BelfryPAKE imports swift-crypto's unsupported `CCryptoBoringSSL` module (#0121).**

- *What:* `Sources/BelfryPAKE/SPAKE2Plus.swift:10`. The 0105 decision accepted this for Beta and
  asked for it to be revisited before a release outside Beta. Nothing is exploitable today: the
  pin stops at the next minor (`Package.swift`, `.upToNextMinor(from: "5.2.0")`) and the RFC 9383
  vectors pin the behaviour.
- *Impact:* supply chain and maintenance, not a vulnerability. A swift-crypto minor release or a
  SwiftPM that enforces product boundaries breaks the build (loudly); there is no supported channel
  for BoringSSL fixes reaching this code other than the pin bump.
- *Fix (decision for the owner):* ship 0.1.0 on the pin, with the vectors as the gate, and open the
  swift-crypto request for a `CryptoExtras` SPAKE2+ now; or vend a minimal BoringSSL target. The
  review's recommendation is the former: the arithmetic is BoringSSL's either way, and the import
  is confined to one file behind `PINPairing`.

### Low

**L1. A process in an agent terminal can reach the admin routes through a terminal it creates (#0122).**

- *What:* `LocalAdmin.check` refuses a peer whose process descends from a running `agent` terminal
  (`Sources/BelfryServer/LocalAdminRoutes.swift:14-25`). The comment says a process gets around it
  only by detaching from its parent. An agent can instead create an interactive terminal on the
  local tier (`POST /v1/terminals`, `Sources/BelfryServer/BelfryLocalServer.swift:262`), attach as
  its controller, and type `belfry pair` or `belfry devices permissions` there: the new shell is a
  child of belfry-host, not of the agent.
- *Impact:* an agent can open pairing and read the PIN (and the web setup code, and change device
  permissions) with no trick beyond the API. Same-user code was always able to; the point of the
  check is that an agent doesn't do it by accident or under prompt injection without effort.
- *Fix:* record that a terminal was created by a process inside an agent terminal (the creating
  peer's lineage at create time) and treat it, and its descendants, as agent for `LocalAdmin.check`.
  At least correct the comment and docs, which understate the gap.

**L2. A device unpaired or demoted while its stream opens keeps that stream (#0123).**

- *What:* `/v1/stream` resolves the caller and checks permissions
  (`Sources/BelfryServer/BelfryServer.swift:544-547`), then attaches, and registers with
  `LiveStreams` only after the attach (`:707`). `DataHub.serve` does the same for `/v1/connect`
  (`Sources/BelfryServer/DataHub.swift:104-118`). An unpair or permission change that lands between
  the check and the registration drops nothing, and a terminal stream isn't checked again.
- *Impact:* a device being revoked, which opens streams in a loop, can keep a controller stream on
  its own terminals (input to a shell) after it is unpaired, until the stream ends. The window is
  small (the attach), but the result is a revoked key with a live shell.
- *Fix:* register first (or under the same lock as the check), then re-resolve the caller after
  registering and close if it no longer passes; or give `LiveStreams` a generation counter per pin
  that `drop` bumps and `register` checks.

**L3. The device key file is loaded whatever its permissions (#0124).**

- *What:* `FileDeviceKeyStore.existingContents` (`Sources/BelfryIdentity/FileDeviceKeyStore.swift:129-142`)
  reads the file without checking its mode or owner. New files are created 0600 with `O_EXCL`
  (`:153`), but a file copied in, restored from a backup or edited with a permissive umask is used
  as is. On Linux this file is the software private key (0103).
- *Impact:* a key readable by other local users lets them impersonate the server to every paired
  device, silently.
- *Fix:* `fstat` the opened file; refuse (or at least log an error and refuse to serve) when it is
  not a regular file owned by this user or when group or other bits are set, as OpenSSH does.
  Check the folder is not group or world writable.

**L4. `BelfryClient` skips key pinning on an `http://` base URL (#0125).**

- *What:* `BelfryClient.init(baseURL:serverPin:identity:token:)`
  (`Sources/BelfryClient/BelfryClient.swift:56-61`) accepts any scheme. Over `http`, the pinning
  delegate (`:475-490`) never runs, so a `serverPin` is silently ignored, and the owner's bearer
  token (OIDC, 0013) is sent in cleartext. Discovery always builds `https` URLs
  (`Sources/BelfryClient/Discovery.swift:40`), so this needs a caller mistake.
- *Impact:* a client app that stores or builds a wrong URL leaks the owner token and talks to any
  server.
- *Fix:* when `serverPin` or `token` is given, require `https` (throw or precondition); keep
  cleartext for tests only, explicitly.

**L5. Terminal records keep the titles programs set, which shells fill with typed commands (#0126).**

- *What:* `TerminalRecordStore` stores each terminal's title for seven days
  (`Sources/BelfryServer/TerminalRecordStore.swift:13`). The title starts as the create request's
  command line (`Sources/BelfryShell/ShellProvider.swift:182`) and is then replaced by any OSC 0/2
  title in the output (`:743-745`); the record is saved again at exit (`:776-777`). zsh and bash
  prompts commonly set the title to the command being run.
- *Impact:* a command typed with a secret in it (`export TOKEN=...`, `mysql -p...`) can sit on disk
  for a week in `terminal-records.json`. The file is 0600 in a 0700 folder and the API only shows
  it to devices that may see the terminal, so the exposure is to backups and to anyone who later
  reads the data folder. The rule is that terminal input and output are never stored; the title is
  a piece of output.
- *Fix (decision):* store only the title from creation (or none) in records and keep live OSC titles
  in memory; or accept and document it next to `status.json`, which already holds titles.

**L6. The Linux TLS listener issues session tickets it can't honour (#0127).**

- *What:* PhotonHTTP's server context (`.build/checkouts/PhotonHTTP/Sources/NetworkTransport/OpenSSLIdentity.swift:155-160`,
  options in `Sources/COpenSSL/shim.h:26-28`) leaves OpenSSL's TLS 1.3 tickets on and sets no
  session id context. Probe 1 (below) shows a client that offers a ticket gets the handshake
  aborted (`session id context uninitialized`), so today resumption fails closed: the verify
  callback is never skipped. A paired client that caches tickets loses that connection.
- *Impact:* none exploitable now. The risk is a future "fix" for those failed handshakes that sets a
  session id context: OpenSSL would then resume without calling the verify callback, and a key
  unpaired since (or admitted only during a window) would complete handshakes for the ticket's
  lifetime (2 hours by default). Belfry would still refuse every route but `/v1/info` and pairing,
  but unpaired keys would reach the HTTP parser again.
- *Fix:* in PhotonHTTP, for contexts with client authentication, turn tickets off
  (`SSL_OP_NO_TICKET`, `SSL_CTX_set_num_tickets(ctx, 0)`, session cache off), through that
  project's workflow, then bump the pin.

**L7. PIN pairing edge cases: a non-P-256 key burns tries below zero, and `--pair` prints the PIN when only stdin is a terminal (#0128).**

- *What:* on macOS the TLS check pins any key type, so a peer with an RSA or P-384 certificate
  passes during a window, and `startPIN` binds the window to it. Each share then decrements
  `triesLeft` before the context is built (`Sources/BelfryServer/PINPairingCoordinator.swift:134-142`),
  the context throws, and `tryFailed` never runs: no PAKE runs, but the tries count goes negative
  and the pairing holds the window until it expires. Separately, `belfry-host --pair` shows the PIN
  when stdin is a terminal (`Sources/BelfryHost/BelfryHostMain.swift:316`), while the comment at
  `:447` says the PIN only goes to a person's terminal; with stdout redirected (`> host.log`, `| tee`)
  the PIN lands in a file.
- *Impact:* small: the first is a confusing state an attacker could also reach with `busy`; the
  second writes a PIN that lives at most one window to a file of the user's.
- *Fix:* refuse a connection key that isn't a 65-byte X9.63 P-256 key in `startPIN`; decide
  `showsPIN` on `isatty(STDOUT_FILENO)` (and stdin).

## Checked and sound

### PIN pairing protocol (RFC 9383)

- **Transcript and key schedule** match RFC 9383 section 3.3-3.4: TT is
  len-prefixed Context, idProver, idVerifier, M, N, shareP, shareV, Z, V, w0 (8-byte little-endian
  lengths); K_main = SHA-256(TT); K_confirmP || K_confirmV = HKDF(salt nil, K_main,
  "ConfirmationKeys", 64); K_shared = HKDF(K_main, "SharedKey", 32); confirmP = HMAC(K_confirmP,
  shareV), confirmV = HMAC(K_confirmV, shareP). `PINPairingTests` checks every value of the
  P256-SHA256 vectors in Appendix C.
- **Point validation.** A peer share must be 65 bytes starting 0x04 (`SPAKE2Plus.unblind`),
  `EC_POINT_oct2point` checks it is on the curve, the identity is refused, and so is a share whose
  unblinded value is the identity. P-256 has cofactor 1. Scalars are checked in [1, n).
- **Constant time.** Both confirmations are checked with `HMAC.isValidAuthenticationCode`
  (CryptoKit, swift-crypto: constant time). Scalar multiplications are BoringSSL's `EC_POINT_mul`,
  which converts in-range BIGNUMs to fixed-width scalars and multiplies in constant time.
  `BN_is_zero` and `BN_cmp` on secret scalars can only leak whether a scalar is zero or past n, an
  event of probability about 2^-256 for derived values. `ProcessSecret.matches` compares SHA-256
  digests with an OR of XORs.
- **Binding.** Context and idProver/idVerifier carry both keys, each taken from the TLS connection,
  never a message body: the server from the leaf client certificate (`connectionPublicKey`), the
  client from the handshake (`PairingTrustDelegate`, which also refuses a different server key
  later in the same pairing). A machine in the middle must present its own key to each side, so w0,
  w1 and TT differ and both confirmations fail. Binding keys rather than a TLS exporter is enough:
  TLS 1.3 CertificateVerify proves each side holds its key.
- **No offline test.** A passive observer sees nothing (TLS). An active attacker gets one guess per
  run: the client sends its confirmation only after confirmV verifies, and its failure report
  (`reportFailedTry`) sends a nil confirmation, which carries nothing. The server always answers a
  share with a share and a confirmation, right PIN or wrong, so the answer is no oracle.
- **The open questions in pairing-pin.md:** HKDF instead of a PBKDF is acceptable (nothing is
  stored, and 10^4 PINs fall to any offline attack however slow the KDF, so only the online limits
  matter); the RFC's M and N are fine (shared, nothing-up-my-sleeve, what the vectors test); `Data`
  copies of x, w0 and w1 left in memory are reachable only by same-user code; the lock screen hides
  the PIN (built in 0101); a TLS exporter and a K_shared MAC over `PairingResult` add nothing over
  the key binding plus TLS; the server name in the Context is harmless.

### PIN pairing server state machine

- **Limits hold.** A try is counted (`triesLeft -= 1`) before the PAKE runs; an answered share must
  be confirmed within 30 s or the next share counts it as failed; a malformed share and a nil or
  wrong confirmation are failed tries; three failed tries issue a new PIN; the window allows three
  PINs, then closes. Cancel (`DELETE`) and a failed save drop the pairing but never reset
  `pinsIssued`, and a restarted pairing takes one of the window's PINs, so a window allows at most
  9 PAKE runs: success at most 9/10,000 per window, and only the owner reopens windows (local admin
  route, 10 to 600 s). The coordinator is an actor and `startPIN`, `sharePIN` and `confirmPIN` don't
  suspend, so tries can't interleave.
- **One device per window.** The first key binds the pairing; any other key gets `busy` on every
  pairing route (`pinPairing` checks the connection key, not just the pairing ID). A completed
  pairing closes the window.
- **PIN generation** is uniform over 0000-9999 from `SystemRandomNumberGenerator`; the PIN is never
  logged (`LogText` lines name the pairing ID, PIN count and tries only) and `printPairing` shows
  it only with `--pair` on a terminal (see L7).
- **What a network attacker can do during an open window:** complete a TLS handshake with any key
  it holds; read `GET /v1/info` (name, version, key hash, account issuer and audience,
  capabilities, instance); start a pairing and so hold the window (`busy` for the real device: the
  owner sees the attacker's name and key prefix); spend up to 9 guesses (0.09%); inject a device
  name (M1). If a guess succeeds the key is saved with `DevicePermissions.standard`
  (`controlOwn`: it can run shells), the window closes, the pairing shows in `belfry pair`, the app
  and `belfry devices`, and the real device fails at the same moment. Accepted as designed.
- **Routes without the owner token.** On an account-bound server, `AccountGate` exempts only
  `GET /v1/info` (exact path) and `/v1/pairing/pin` and its sub-paths. Router and WebSocket upgrades
  match the same raw, still percent-encoded path bytes as the gate and resolve no dot segments, so
  no path reaches another route through an exempt prefix. A key paired by PIN still needs the token
  for everything else.

### Key pinning

- **macOS (Network.framework).** `sec_protocol_options_set_peer_authentication_required(true)` plus
  the verify block, which admits a leaf whose `KeyPin` is paired, or any key while the window is
  open (`BelfryServer.run`). Probe 2 (below) shows no certificate is refused (`certificate
  required`), a key the block refuses is refused, and the listener issues no session tickets, so no
  handshake skips the block. The off-loopback relay (`TCPRelay`) forwards bytes; TLS still ends in
  the listener, which another local user can reach on loopback only through the same TLS check.
- **Linux (PhotonHTTP 0.0.4 `TLSSocketListener`).** `SSL_VERIFY_PEER | SSL_VERIFY_FAIL_IF_NO_PEER_CERT`
  on each connection; the context's `SSL_CTX_set_cert_verify_callback` hands the leaf
  (`X509_STORE_CTX_get0_cert`) and the sent chain to Belfry's closure, and reports
  `X509_V_ERR_CERT_REJECTED` otherwise. OpenSSL checks CertificateVerify against the same leaf,
  so possession is proven. Probe 1 confirms no certificate fails and resumption fails closed (L6).
  TLS 1.3 only; renegotiation off.
- **Parsing.** `KeyPin(certificateDER:)` on Linux walks the certificate structurally (`SEQUENCE`,
  tbs, optional `[0]`, serial, signature algorithm, issuer, validity, subject, SPKI) and requires
  id-ecPublicKey with prime256v1 and an uncompressed point: the same SPKI OpenSSL takes the key
  from, so an attacker can't make Belfry pin a different key than the one the handshake proved. On
  macOS both sides use `SecCertificateCopyKey`. `connectionPublicKey` and the pin come from the same
  leaf.
- **Client.** `PinningDelegate` cancels any server whose leaf key doesn't hash to `serverPin`, and
  cancels when no pin or no identity is set; hostnames, issuers and expiry are never trusted. Only
  `BelfryPINPairing` accepts an unknown server key, and only to bind it into the PAKE. See L4 for
  `http` URLs.
- **Per request.** Every route but `/v1/info` and pairing, both stream upgrades and the data
  connection resolve the caller from the connection's leaf against the store on each request, so
  an admitted-but-unpaired key or an unpaired device on a kept-alive connection gets nothing.

### Per-device permissions and the device API

- `Caller.check` hides terminals a device may not see (404) and allows control, end and forget only
  on its own terminals with `controlOwn`; local and unknown creators need `observeLocal` to be seen
  and are never controllable from a device. Status lookups and records use `canSee(creator:)`.
- The 0109/0110 routes (`PATCH /v1/terminals/:id/tags`, `/description`) need `Caller.check(.control)`
  and then `ProcessAccess.checkControl` (creator-only processes need their creator); tags are
  `[a-z0-9._-]`, at most 32 of 64 bytes; descriptions are 1-256 bytes on one line without control
  characters, and only on running processes. Create validates labels, client, tags and
  description before the provider sees them. Responses never use 403.
- `setPermissions` drops a device's streams when a permission is taken away; `unpair` drops them
  all (see L2 for the race).

### Local tier

- The socket's folder must be a real folder owned by the user with mode 0700
  (`prepareFolder`, `lstat`), and every request and stream upgrade needs the peer's kernel uid to be
  the server's (`LocalPeerGate`, `admits`). Peer pid comes from the kernel. Child processes get no
  server descriptors: the PTY shim closes everything from fd 3.
- `Belfry-Client` is self-declared, and the design says so: it names a creator, it is not a
  credential. Control of creator-only processes, labels, attention and status need per-process
  secrets (compared in constant time, never logged). Ending any process is the user's right. Client
  metadata is checked by client name only, so any same-user process can read another client's blob
  by naming it; accepted, as it holds no secrets. `GET /v1/local/devices` lists devices without the
  admin check; accepted (names, key prefixes, permissions; same user). Admin routes return the PIN
  to any same-user process outside an agent terminal; accepted (see L1).

### Terminal records (0097)

- `terminal-records.json` is written 0600 through a temporary file and `rename`, in the data
  folder (0700, and both service definitions set umask 077). It holds ids, titles, labels, tags,
  descriptions, creators, client names, purpose, times, exit status and the output offset; never
  output, input, secrets, argv or environment (see L5 for titles). An unreadable file is set aside
  rather than overwritten. Records of terminals a device may not see are hidden from it.

### Named instances (0096)

- Each instance has its own data folder (key, `KeyPin`, pairings, passkeys, records), socket,
  ports, log subsystem and service label. Tags are `[a-z0-9-]{1,32}` not starting with `-`, so they
  are safe in paths, `launchctl` and `systemctl` arguments. The registry and data folders are made
  0700, configs and `running.json` 0600 through a temporary file. `plan` refuses ports another
  instance has; at run time a second listener on a taken port fails to bind. A squatter on another
  instance's port can't impersonate it: clients pin the key, not the port. One instance can't reach
  another's data over the API; on disk they are the same user, which is no boundary and isn't
  claimed to be.

### Linux (0103)

- The software device key is created 0600 with `O_EXCL` in a 0700 folder (L3 covers loading). The
  `belfry-host@.service` template sets `UMask=0077` and memory and task limits; it can't sandbox
  further without sandboxing the shells it serves. Paths follow `$XDG_DATA_HOME` (absolute values
  only). The web UI is always off on Linux (`webOffByDefault`), so the browser review's surface
  isn't there. The API binds `::` (all interfaces, IPv4 included), as macOS binds every interface:
  the TLS check is the gate. `BelfryLogger` writes to stderr (the journal), redacts non-public
  strings as `os` does and folds newlines.

### Web UI since the browser review

- Changes since 2026-12-08: the setup code can be shown and renewed through the local admin routes
  (agent terminals refused) and the app's Status window; sign-in sessions and the setup code survive
  an exec hand-off through an unlinked 0600 file; a loopback cookie name for plain-http
  `--local-only`. The gates (owner header, passkey session, `Origin`, CSP, limits) are unchanged.
  Renewal resets the 5-try lock, which only a same-user process can do and which can read the code
  anyway.

### Logging

- No terminal input or output, PIN, share, confirmation, key material, secret or token is logged.
  `os.Logger` interpolations are `.public` only for `LogText` strings built from ids, counts, key
  prefixes and sanitized names; error descriptions that could hold paths are `.private`. The
  exceptions are stdout lines (M1) and the PIN on stdout (L7).

### Denial of service

- Unauthenticated peers: TLS handshakes time out, HTTP/1.1 heads and idle connections time out
  (10 s and 5 s), and the server holds at most 1024 connections (PhotonHTTP defaults). A peer
  without a paired key fails the handshake outside a window. Each handshake costs the server one
  signature (a Secure Enclave operation on a Mac with one), so a handshake flood costs CPU: accepted,
  as for any TLS service.
- During a window: one pairing at a time, one try in flight, PAKE work only for the bound key; an
  attacker can hold the window or burn its tries (accepted, the owner reopens).
- Paired devices: creation limits, observers per terminal, output buffers per attachment, data
  connection limits (`DataLimits`), request bodies of 64 KiB, status lookups of 256 ids.

## Accepted risks

- An attacker on the network can hold or exhaust a pairing window (DoS) and learns when pairing is
  open. The owner sees who holds it.
- 9/10,000 success per window for an online guesser; each window needs the owner. 4 digits stay
  (0105 decision).
- Same-user code outside agent terminals can open pairing, read the PIN and change devices: it
  could run shells anyway.
- `Belfry-Client` is a label, not a credential (metadata by name, list of devices without the
  admin check).
- Handshake floods cost CPU.

## Probes

Both live in the session scratchpad and touched no host or keychain item.

1. **OpenSSL resumption (Linux semantics).** A C server built against Homebrew OpenSSL 3.5 with
   exactly PhotonHTTP 0.0.4's settings (`TLS_server_method`, its option set, the context's cert
   verify callback, `SSL_VERIFY_PEER | SSL_VERIFY_FAIL_IF_NO_PEER_CERT`, TLS 1.3 minimum), driven by
   `openssl s_client -sess_out/-sess_in`. Connection 1 (admitted) got a ticket; connection 2 (callback
   would refuse) and 3 (callback would admit) offered it, and both handshakes failed with
   `ssl_get_prev_session: session id context uninitialized`, verify callback not called. No
   certificate: `peer did not return a certificate`.
2. **Network.framework (macOS).** A PhotonHTTP 0.0.4 `TCPListener` with an ephemeral
   `DeviceIdentity` and a verify closure that admits only its first call. Connection 1: 200; no
   `NewSessionTicket` was sent, so `-sess_out` wrote nothing; connection 2: `certificate unknown`.
   No certificate: `certificate required`.

## Before 0.1.0

M1 (#0120) should be fixed before 0.1.0: it is reachable by an unauthenticated peer and lands on the
pairing screen. M2 (#0121) needs the owner's decision recorded. The Lows can follow, though L2
(#0123) and L3 (#0124) are small and worth taking with M1.
