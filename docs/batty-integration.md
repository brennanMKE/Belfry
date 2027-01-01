# Batty integration contract

What Batty relies on from Belfry. Kept current with every protocol or API change; Batty's
`docs/design/remote-terminals-prototype.md` mirrors it. Belfry never depends on Batty.

## Compatibility

Client and host need to be compatible, not on the same or newest release. Compatibility is
decided by what each side speaks, never by comparing app versions:

- **Versioned names.** REST paths carry a major version (`/v1/...`), data services and features a
  versioned token (`git/1`, `show/1`), and the stream a protocol range (`protocolMin`...
  `protocolMax` in `ServerInfo`). Each side advertises what it speaks; the highest common
  version is used.
- **Additive changes keep the version.** New fields, optional parameters, new enum cases a peer
  can treat as unknown, new endpoints. Both sides ignore fields they don't know.
- **A breaking change bumps the version for that path** (`/v2/...`, `show/2`, a new protocol
  number) and the old one keeps being served beside it, so older clients and hosts keep working.
  An old version is removed only with the owner's decision, recorded in the changelog below with
  the releases it affects.
- **Errors say which side lacks what** (the token or version needed), and app versions appear
  only in messages to people.

How BelfryProtocol and BelfryClient follow it (issue 0163):

- **Unknown enum values.** `TerminalKind`, `ControllerPolicy`, `AttentionLevel`, `TerminalRole`,
  `LimitScope`, `SecretScope`, `LocalWebSetupCode.State` and `TerminalOutputFormat` adopt
  `BelfryOpenEnum`: a value this build doesn't know decodes as `.unknown(String)` and encodes back
  unchanged; `allCases` and `init?(rawValue:)` cover the known values only. `TerminalCreator` has
  `.unknown(type:)` (encodes back as `{"type": ...}`), and `TerminalState` `.unknown(String)` (the
  JSON key; known states keep their form, `{"running":{}}`, `{"exited":{"code":N}}`).
  `TerminalPurpose` already decodes an unknown value as `agent`. `BelfryVariant` has no unknown
  case: it is never in a JSON response, and the Bonjour TXT parse already reads an unknown variant
  as nil.
- **Unknown means the cautious choice.** An unknown `ControllerPolicy` restricts control to the
  creator (`restrictsControlToCreator`); an unknown `SecretScope` satisfies nothing; an unknown
  `TerminalRole` is never `controller`, and a `role` frame with one is skipped; an unknown creator
  is nobody's (`isCreator`/`isController` false) and needs `observeOthers` (or `controlOthers`) to be seen; an unknown
  state is neither running nor exited; an unknown attention level is shown as needing attention.
- **Requests stay strict.** A server still refuses (400) a `CreateTerminalRequest` or
  `LocalCreateRequest` with a kind, policy or secret scope it doesn't know, and an attention
  level it doesn't know (`decodeKnownIfPresent`, `TerminalAttention.problem`).
- **Lists decode per record.** `BelfryClient.terminals()` leaves out a record it still can't
  decode, and `terminalStatuses(_:)` answers `unknown` for it, keeping the order; either logs the
  field and type, never content.

## Shape on the Batty side

- **BattyGateway**, a per-user LaunchAgent embedded in Batty.app, holds the Mac's key and does all
  network I/O in both directions:
  - runs `BelfryServer` with a `PTYProvider` backed by BattyHost (Batty's PTY helper, over its
    local socket);
  - uses `BelfryClient` for outgoing connections to other Macs and relays streams to the Batty
    app over a local channel.
- So `BelfryClient` works from a non-UI process and assumes no main-actor isolation. It is
  `Sendable` and runs its URLSession delegate on a private queue.
- `PTYProvider` is the only seam. Belfry never spawns processes.

## Identity

- `DeviceIdentity`: one P-256 key per Mac, presented in a self-signed certificate (built by
  `SelfSignedCertificate`) as both server and client certificate. Peers trust only its `KeyPin`.
  The certificate is rebuilt from the key on every load; only the key is stored.
- Key storage is a `DeviceKeyStore` (`loadOrCreate()`, `delete()`):
  - `FileDeviceKeyStore(url:protection:)`: **the one for BattyGateway**, a bare helper executable
    signed with hardened runtime and no entitlements. A 0600 file in a 0700 folder (for example
    `~/Library/Application Support/<bundle id>/Belfry/device.key`, one per Batty variant:
    `co.sstools.Batty` and `co.sstools.Batty.beta` run side by side and never share a key). With `.secureEnclave` (the default
    `.preferSecureEnclave` picks it when the Mac has one) the file holds a CryptoKit Secure
    Enclave key blob: the private key never leaves the Secure Enclave and the blob is useless on
    another Mac. No keychain, no entitlement, no prompts, so app updates don't matter.
    `.software` holds the raw key, protected only by file permissions. The blob becomes a
    `SecKey` through `kSecAttrTokenOID` ("toid"), which the SDK doesn't export; tested unsigned
    on Apple Silicon as both TLS server and client, still to be confirmed in Batty's Developer
    ID-signed gateway.
  - `loadOrCreate()` returns a `DeviceKey`: the `SecKey`, the `protection` it actually got
    (`.secureEnclave` or `.software`, for Settings and logs) and a `fallbackReason`. With
    `.preferSecureEnclave`, a new key falls back to `.software` (logged, reason returned) if the
    Secure Enclave key can't be made or used; `.secureEnclave` throws instead. An existing file
    is never replaced: if it can't be loaded, `loadOrCreate()` throws.
  - `KeychainDeviceKey` (deprecated 2026-12-08): data-protection Keychain, Secure Enclave by
    default. Needs a keychain access group, so only a bundled app with a provisioning profile can
    use it. Untested; Batty does not use it. Only the gateway holds the device key.
- `swift test` uses in-memory keys and temporary files only; nothing needs an entitlement.
- Server: `try BelfryServer.Configuration(host:port:identity: deviceIdentity, info:)` (issue
  0019; throws if the identity can't be used for TLS). Client: `BelfryClient(baseURL:serverPin:
  identity: deviceIdentity, token:)`; `BelfryPINPairing.start(baseURL:identity:deviceName:)`
  takes a `DeviceIdentity`. None of these needs `import NetworkTransport` or a PhotonHTTP
  dependency. The `TLSIdentity?` and `SecIdentity?` initializers remain (a nil identity is
  cleartext, for tests).

## Pairing

One way: **PIN pairing** (issue 0101), over a mutual-TLS pairing connection while the server's
pairing window is open. The server shows a 4-digit PIN and the user types it on the client, like
AirPlay with an Apple TV. The older code comparison (both screens showed a 6-digit code and both
users confirmed; `/v1/pairing`, `BelfryPairing`, `PairingCode`) was removed in issue 0102 with no
backward compatibility. Devices paired either way stay paired: the paired-device stores are
unchanged.

### PIN pairing (issue 0101)

Built and tested over mutual TLS. The PIN goes through SPAKE2+ (RFC 9383, P-256; `BelfryPAKE`,
docs/design/pairing-pin.md), bound to both TLS keys, the server's name and the pairing ID, so a
machine in the middle gets one online guess per try and can't test PINs offline.

- **Client** (`BelfryClient`):

  ```swift
  let pairing = try await BelfryPINPairing.start(baseURL: url, identity: identity, deviceName: "Batty on book")
  pairing.serverPin   // KeyPin from the TLS handshake
  pairing.serverName
  pairing.expiresAt   // the window's end; a new PIN doesn't move it
  pairing.triesLeft   // 3; back to 3 after .newPIN
  pairing.pinsLeft    // PINs the window may still issue after this one (nil if the server didn't say)
  let server: PairedDevice = try await pairing.submit(pin: "4821")
  await pairing.cancel()
  ```

  `start` reads `GET /v1/info` first and throws `.notOffered` when `pairing.pin` isn't listed, and
  when `POST /v1/pairing/pin` answers 404 or 405. A refused handshake (pairing closed, so an
  unknown key is turned away) is `.notOpen`. `submit` returns the server as a `PairedDevice` with
  no permissions; keep it in the store of servers this Mac paired with and use
  `BelfryClient(baseURL:serverPin: server.pin, identity:)` from then on. After `.wrongPIN` or
  `.newPIN`, call `submit` again on the same instance (same pairing ID and `expiresAt`). One
  `submit` at a time (a second concurrent one throws `.rateLimited`). Needs HTTPS: the server's key
  comes from the handshake.
- **Errors** (`BelfryPINPairingError`): `.wrongPIN(triesLeft:)`; `.newPIN` (the server now shows a
  new PIN: ask again); `.expired` (the window closed: expiry, closed on the server, all PINs used,
  or the pairing is gone); `.notOpen`; `.busy` (another device holds the window); `.notOffered`;
  `.rateLimited`; `.storeFailed`; `.serverConfirmationFailed` (the server's confirmation didn't
  verify with the typed PIN and the server didn't then say the PIN was wrong: a machine in the
  middle or a broken server; counted as a try, nothing stored); `.serverKeyMismatch` (the claimed
  `serverKeyHash` isn't the handshake's key; also when there was no handshake key);
  `.http(status:reason:)` for anything else, including `.http(400, "invalidPIN")` for a PIN that
  isn't four ASCII digits (nothing is sent). `start`
  can throw `.expired`, `.notOpen`, `.busy`, `.rateLimited`, `.notOffered`, `.serverKeyMismatch`;
  `submit` all but `.notOffered`. Network failures (`URLError`) pass through.
- **How a wrong PIN is told apart.** With RFC 9383 key confirmation the client alone can't tell a
  wrong PIN from a machine in the middle, and it must never send its own confirmation when the
  server's didn't verify (that would let a fake server test PINs offline). So it sends
  `confirm { confirmation: null }` and the server answers how many tries are left (`wrongPIN`,
  `newPIN` or `windowClosed`); any other answer is `.serverConfirmationFailed`.
- **Limits** (`PairingCoordinator.Limits`): a PIN is shown only while pairing is open (`belfry pair`
  or Belfry.app's Pair a Device window); a fresh PIN per window; one device per window (the first
  `POST /v1/pairing/pin` binds it to that connection's client key; the same key asking again gets
  the same pairing and PIN, another key gets `busy` until it ends or `DELETE`s); a try counts when
  the server answers the share; 3 wrong tries (`triesPerPIN`) and the server shows a new PIN, the
  reply says `newPIN`; at most 3 PINs per window (`pinsPerWindow`), then the window closes (9
  guesses per window, 0.09%); the 2-minute window; one try in flight per pairing (`429
  rateLimited` with `Retry-After` until its confirm comes, or `pinTryTimeout`, 30 s, after which
  the abandoned try counts as wrong); a malformed share counts as a wrong try. A completed pairing
  closes the window; a store failure ends the pairing (`500 storeFailed`) and keeps the window.
- **Account binding applies only after pairing.** The PIN routes need no bearer token, on an
  account-bound server too (`AccountGate` treats `/v1/pairing/pin` and everything under it like
  `GET /v1/info`): the PIN proves presence at the server, and a client can't hold the owner's token
  for a server it hasn't paired with. The token still guards everything else, so a newly paired key
  without it gets `401` on every terminal route and stream.
- **Wire** (JSON, `Data` as base64), capability `pairing.pin` (`ServerCapability.pairingPIN`),
  Bonjour TXT `pairing=pin` (`BelfryServiceTXT.offersPINPairing`):
  - `POST /v1/pairing/pin` `PINPairingStartRequest { deviceName }` → `201 PINPairingStartResponse {
    pairingID, serverName, serverKeyHash, expiresAt, triesLeft, pinsLeft }`.
  - `POST /v1/pairing/pin/{id}/share` `PINPairingShareRequest { share }` (shareP, 65 bytes) →
    `PINPairingShareResponse { share, confirmation }` (shareV, confirmV). Counts a try.
  - `POST /v1/pairing/pin/{id}/confirm` `PINPairingConfirmRequest { confirmation }` (confirmP, 32
    bytes, or null) → `PairingResult { serverName, serverKeyHash, pairedAt }`.
  - `DELETE /v1/pairing/pin/{id}` → `204`.
  - Refusals: `PINPairingRefusal { error, reason, triesLeft?, pinsLeft? }` with `reason`
    (`PINPairingReason`): `wrongPIN` 409 (with `triesLeft`, `pinsLeft`), `newPIN` 409 (`triesLeft`
    3), `windowClosed` 409, `notOpen` 409, `busy` 409, `rateLimited` 429, `notOffered` 404,
    `unknownPairing` 404, `invalidRequest` 400, `storeFailed` 500. Match on `reason`, never on
    `error`. Never 403.
  - The SPAKE2+ Context is the label `belfry-pin-pairing-v1 SPAKE2+-P256-SHA256-HKDF-SHA256-HMAC-SHA256`,
    then length-prefixed SHA-256 of the client key and of the server key, `serverName` and
    `pairingID`; each side takes both keys from the TLS connection, never from a body.
- **Server:** `PairingCoordinator(serverName:serverPin:devices:limits:serverPublicKey:)` with the
  same `PairedDeviceStore` the server uses, passed as `BelfryServer(..., pairing:)`.
  `serverPublicKey` is the server's device key (X9.63, `DeviceIdentity.publicKeyBytes`); PIN
  pairing is offered only with it (`offersPIN`). Without it the server lists no `pairing.pin` and
  answers 404 `notOffered` on the PIN routes. `open()` starts the window (`Limits.window`, 120 s),
  `close()` ends it, a completed pairing closes it. A new device gets `DevicePermissions.standard`;
  re-pairing a known key keeps its permissions. `BelfryServer.servedInfo` is `GET /v1/info` as
  served (capabilities included).
- **Server UI and tests:** `events()` sends `.pinIssued(PINRequest)` when a device asks and again
  when a new PIN replaces the old one (same `id`), `.pinTryFailed(id:triesLeft:)` per wrong try,
  then `.paired`, `.failed(id, .cancelled | .expired | .storeFailed)` or `.closed`. `PINRequest {
  id, deviceName, keyPin, pin, triesLeft, pinsLeft }`; `currentPIN` and `pinRequest` read it
  directly. The coordinator's PIN steps are `startPIN`, `sharePIN`, `confirmPIN`, `cancelPIN`
  (each takes the connection's client key; `BelfryServer.connectionPublicKey(_:)`), refusing with
  `PINPairingFailure`. The PIN is never logged.
- **Showing the PIN:** `belfry pair` (and `belfry pair --instance <tag>`, `belfry-beta pair`)
  prints who is pairing and the PIN in large block digits, prints it again when a new PIN
  replaces it and the tries left after each wrong try, and ends when the device has paired or the
  window closes. Belfry.app's Pair a Device window shows the PIN large with the device name and
  tries left, and posts a notification "<device> wants to pair: 1234"; with the screen locked the
  notification leaves the PIN out ("Open Pair a Device to see the PIN"), and one already up loses
  its PIN when the screen locks. The local tier's `LocalPairingState.pin` (`LocalPINPairing`)
  carries it (see "Pairing and devices from the local tier").

### Stores, unpairing and TLS

- Keep two stores on each Mac: the devices allowed to use this Mac's server, and the servers
  this Mac paired with. Pairing with a server never lets that server in.
  `FilePairedDeviceStore(url:)` persists either as JSON (0600 file in a 0700 folder, for example
  `~/Library/Application Support/<bundle id>/Belfry/paired-devices.json` and
  `.../paired-servers.json`). `init(url:)` starts empty only when the file is absent (ENOENT) and
  throws `.unreadable` for any file it can't read or decode (no permission, a folder in its
  place, bad JSON), rather than starting empty. `save` and `remove` are `throws` on the
  `PairedDeviceStore` protocol: a failed write throws `.unwritable` and leaves the store as it
  was. A custom store must do the same.
- Unpair: `try BelfryServer.unpair(pin)` removes the device and drops its open streams (close code
  1008, "device unpaired"); its next handshake fails, and requests on a connection it already
  has open are refused (`409 not permitted: this device is not paired`), since every request is
  checked against the store. If the store can't be written it throws and drops nothing.
  Client-side unpair is removing the server from the client's store.
- Over TLS (0007): the client presents its device certificate during pairing too (the
  handshake proves it holds the key, and it is the key paired). While the
  window is open the server's TLS layer also admits keys that aren't paired yet; such a
  connection reaches only `GET /v1/info` and the PIN pairing routes, and every other request answers
  `409 not permitted: this device is not paired` (streams: an `error` frame, then 1008). Once
  paired, the same key works at once, even on the connection it paired on. With the window
  closed an unknown key fails the handshake, as does a connection with no client certificate.
- Told apart from a bad network (issue 0225): when the server's key matched the pin, this device
  sent its certificate, and the connection then ended before any HTTP answer with `URLError`
  -1005 (`networkConnectionLost`), -1200 (`secureConnectionFailed`) or -1205
  (`clientCertificateRejected`), `BelfryClient` calls, `openDataConnection()`/`dataConnection()`
  throw `BelfryDeviceRefused` (`public struct BelfryDeviceRefused: Error, Sendable, Equatable`,
  with the `code`), and `BelfryStream.frames` finishes with it. It means **most likely unpaired**:
  a real network drop in the middle of the handshake can look the same, so retry once to confirm
  before asking the user to pair again. A failure before the certificate was sent (no route, the
  wrong server key, no certificate asked for) stays the `URLError`. PIN pairing uses the same rule
  for its `notOpen`/`expired`. A connection that was already open when the device was unpaired
  still gets `409 not permitted` (requests) or 1008 (streams, data connections).
  `BelfryDeviceRefused` doesn't prove that nothing was done: with a client made per call, a create
  that worked can lose its answer to -1005 and throw it. Before creating again, repeat the create
  with the same `requestID` (see "Repeating a create") or list terminals (by tag or label) first.

## Permissions

Built and tested (issue 0009). Each paired device has `DevicePermissions`, kept in the
`PairedDeviceStore` with the device and checked by the server on every terminal request and stream:

| Terminal | Listed and observable | Control, `DELETE`, forget |
|---|---|---|
| created by this device (`creator` is `.device` with its pin) | always | with `controlOwn` |
| created by another device | with `observeOthers`, or `controlOwn` + `controlOthers` | with `controlOwn` + `controlOthers` |
| created on this Mac (`creator` is `.local(client)` or nil) | with `observeLocal`, or `controlOwn` + `controlOthers` | with `controlOwn` + `controlOthers` |
| unknown creator type | with `observeOthers`, or `controlOwn` + `controlOthers` | with `controlOwn` + `controlOthers` |

- `POST /v1/terminals` needs `controlOwn`. `mcp` is reserved for `/mcp` (not built).
- `controlOthers` (issue 0016) lets a device do on every other creator's terminals what
  `controlOwn` lets it do on its own: attach as controller (taking control, or with
  `ifUncontrolled`), type, resize, tags, description, `DELETE` and forget. It counts only
  together with `controlOwn`; alone it grants nothing. It also lets the device see those
  terminals, whatever `observeOthers` and `observeLocal` say, since controlling a terminal it
  can't list is useless. A `creatorOnly` process (an agent) stays its creator's: another device
  with `controlOthers` sees and observes it, may forget it once it has exited, and is refused
  (`409 not permitted: only the creator of this process may control it`) controller attach,
  tags, description and `DELETE`. It is off for every device, new or already paired: it isn't in
  `.standard` or in the default-on bits, so `applyDefaultPermissions()` never grants it. The
  server's user turns it on per device (`belfry devices permissions <pin> +controlOthers`, or
  Belfry.app's Devices window). Raw bit `1 << 5`.
- **For Batty:** reconnecting from another Mac to a running Project on a host (attaching as
  controller to terminals the first Mac, or `belfry project open` on the host, created) needs
  `controlOthers` granted to that Mac on the host. Without it the second Mac can only observe
  (and, without `observeLocal`, doesn't see terminals opened on the host). Read
  `BelfryClient.device().permissions` and say which bit to grant, and where, instead of failing.
- A terminal created on the host with `belfry create --as-parent` (issue 0208, see "Local tier")
  from inside a terminal a device created has that device as `creator`: the first row applies, so
  the device lists and controls it with `controlOwn` alone, without `observeLocal` or
  `controlOthers`. Its `client` is the local caller's name and `TerminalInfo.parent` names the
  terminal it came from.
- New devices get `.standard` (`controlOwn`, `observeOthers`, `logs`); never `controlOthers`. `observeLocal` is the
  opt-in for Batty's "Allow other Macs to observe terminals open here"; give it per device.
- `logs` (issue 0053) gates `logs/1` together with `controlOwn`; it is on by default wherever
  `controlOwn` is. Devices paired before it existed are given it once, when a server with it
  first starts, if they have `controlOwn`: each stored device records the default-on bits it has
  been through (`defaultsApplied` in `paired-devices.json`), so the grant never repeats and an
  owner who turns `logs` off keeps it off. Later default-on bits (`exec`) use the same record.
- Refusals: a terminal the device may not see is `404 no terminal <id>` (so its existence doesn't
  leak) and is left out of `GET /v1/terminals`; one it may see but not act on is `409 not
  permitted: <why>`. On `/v1/stream` the server sends one `error(<same message>)` frame, then
  closes with 1008. Never 403.
- Server's user: `try BelfryServer.setPermissions(_:for:)` saves the change and returns the
  updated `PairedDevice` (nil if not paired); it throws the store's error, changing nothing, when
  the store can't be written. Taking a permission away closes that device's `/v1/connect` data
  connections, and the terminal streams it may no longer hold in their role (`Caller.mayHold`:
  for example its controller streams on other creators' terminals when `controlOthers` goes,
  while the streams on its own terminals and the observer streams it may still hold stay open),
  with **4001** (`BelfryCloseCode.permissionsChanged`,
  reason `BelfryCloseReason.permissionsChanged`, "device permissions changed"), not 1008: the
  device is still paired, so its clients reconnect at once and are checked against the new
  permissions (see "Close codes"). A grant that changes the capabilities the data hub offers
  the device closes only its `/v1/connect` data connections with 4001, so the reconnect's
  `hello` lists the new service; its terminal streams stay open, since a grant takes nothing from
  them. A grant that offers nothing new (or setting the same bits) closes nothing. REST requests read the
  store every time. List devices with `devices.all()`. Writing the store directly also
  works but leaves open streams alone.
- Client: `BelfryClient.device()` (`GET /v1/device`) returns `DeviceInfo { deviceName, keyHash,
  permissions: [String] }`; names are `controlOwn`, `observeOthers`, `observeLocal`, `mcp`, `logs`,
  `controlOthers`
  (`DevicePermissions(names:)` / `.names`); ignore names you don't know. Use it to hide actions
  the device can't take. Only the server's user changes permissions; there is no remote API.
- The caller is the device whose key is the connection's leaf client certificate
  (`BelfryServer.connectionPin`, from PhotonHTTP's `ConnectionInfo.peerCertificateChain`; issue
  0007), looked up in the store on every request. A connection with no client certificate (only
  possible on a cleartext test server) is refused with `409 not permitted: the server can't
  identify this device`; it is never guessed. `unpair` and `setPermissions` drop only that
  device's streams.

## Account binding

Built and tested (issue 0013); opt-in. Binds the TLS API to the owner's account at an OpenID
Connect issuer (provider-neutral; the owner's Portiko, whose issuer URL is still to be
configured). The browser UI (BelfryWeb) is unchanged. A server without it behaves as before.

- **Server:** `let account = AccountBinding(configuration: OIDCConfiguration(issuer:audience:),
  store: try FileAccountStore(url: .../Belfry/account.json))` and pass it as
  `BelfryServer(..., account:)`. `issuer` must equal the tokens' `iss` exactly; `audience` is the
  client id (or resource) the tokens name in `aud`. Keys come from `jwksURL`, or the issuer's
  `/.well-known/openid-configuration` `jwks_uri` (HTTPS only, its `issuer` must match). Other knobs:
  `recentSignIn` (600 s), `clockSkew` (60 s), `minimumRefetchInterval` (60 s),
  `keyRefreshInterval` (1 h), `algorithms` (ES256, RS256).
- **Owner:** the owner signs in on the server Mac (natively, in Batty) and BattyGateway calls
  `try await server.bindOwner(token:)` with that token: it must verify and be a recent sign-in;
  its issuer and subject become the owner, saved in the `AccountStore`. `try unbindOwner()`
  forgets it. Either drops all open streams. Both throw `AccountError.storeFailed`, changing
  nothing, when the store can't be written. `FileAccountStore(url:)` reads like
  `FilePairedDeviceStore` (empty only on ENOENT, otherwise throws), and `AccountStore.update` is
  `throws`. With binding configured and no owner, every request but
  `GET /v1/info` is refused (`409 not permitted: the server's owner hasn't signed in on it`).
- **Every request but `GET /v1/info` and the PIN pairing routes** (terminal routes, `/v1/device`,
  `/v1/stream`) needs `Authorization: Bearer <token>`: signed by a key in the issuer's
  JWKS, `iss` and `aud` as configured (`azp` too when `aud` has several), `exp` in the future,
  `nbf`/`iat` not in the future (each with the skew), `sub` the owner's. **Plus** the paired device
  key and permissions as before: the token never replaces the device key.
- **Step-up:** every change to a terminal (`POST /v1/terminals`, `POST /v1/terminals/batch`,
  `DELETE /v1/terminals/{id}`, `POST .../forget`, `PATCH .../tags` and `.../description`), every
  change to a Project's run (`POST`, `PUT` and `DELETE` under `/v1/projects/{id}/run`) and
  `/v1/stream?role=controller` need `auth_time` within `recentSignIn`. Reads need only a valid
  token: listing, `GET /v1/terminals/{id}`, `POST /v1/terminals/status` (a read that takes its ids
  in the body), output, `/v1/device`, `GET` on runs, `/v1/connect` and observer streams. Pairing by PIN (issue 0101) needs no token, since
  account binding applies only after pairing.
- **Refusals** (never 403): `401` with `WWW-Authenticate: Bearer realm="Belfry", ...`
  (`BelfryAuthChallenge`): no `error` for a missing token; `error="invalid_token"` for a
  malformed, badly signed, expired, other-issuer, other-audience or not-the-owner token;
  `error="insufficient_user_authentication", max_age=600` (RFC 9470) for an old sign-in. The body
  is the usual `ErrorBody`. `503` when the issuer's keys have never been fetched. Streams are
  refused before the upgrade (a 401 handshake), not with an `error` frame.
- **Keys and offline:** the JWKS is fetched on first use and cached (in memory and in the
  `AccountStore`, so a restart offline still verifies). A token with an unknown `kid` triggers a
  refetch (key rotation), and the set is refreshed after `keyRefreshInterval`; at most one fetch
  per `minimumRefetchInterval`. A failed fetch keeps the cached keys: while the issuer is
  unreachable a paired device keeps working until its token expires. No request waits on the
  network once keys are cached.
- **Streams** are authenticated when they open; an open stream outlives its token (it is not cut
  at `exp`). Unbinding or changing the owner drops them all.
- **`GET /v1/info`** answers without a token and carries `account: { issuer, audience,
  recentSignInSeconds }` when the server is bound (nil otherwise), so the client knows where to
  sign in. It comes over the pinned TLS connection.
- **Client:** signing in is the host app's job (Batty's native sign-in); Belfry only attaches
  the token. Pass `token: BelfryTokenProvider` (`@Sendable (BelfryTokenNeed) async throws ->
  String`) to `BelfryClient(baseURL:serverPin:identity:token:)` (`BelfryPINPairing.start` takes none). It is called for every request (cache tokens), with `.signedIn`, or
  `.recentSignIn(maxAge: nil)` for the step-up routes above and controller streams. A REST
  request refused with `insufficient_user_authentication` is retried once with
  `.recentSignIn(maxAge: 600)` (the server's window): return a token from a fresh sign-in then.
  Other 401s throw `BelfryClientError.unauthorized(BelfryAuthChallenge)`; a refused stream ends
  `frames` with the same error. `info()` never asks for a token.
- **BattyGateway:** both sides. As a server, configure `AccountBinding` and bind the owner from
  the server Mac's sign-in. As a client, get tokens from the Batty app (which signs in with the
  issuer in `ServerInfo.account`) over its local channel, and answer `.recentSignIn` by asking the
  app to re-authenticate when its last sign-in is older than `maxAge` (or than the server's
  `recentSignInSeconds` when `maxAge` is nil).

## Discovery

Built and tested (issue 0012). Discovery says where a server might be; it is never trust. Connect
with the `KeyPin` of a server this Mac paired with (or pair with it); the TLS handshake decides.

- Server: once `BelfryServer` is listening, `let advertiser = BelfryAdvertiser(info:port:name:
  variant:)` (variant default `.prod`) and `try await advertiser.start()` registers `_belfry._tcp` on that port (registration only, no
  socket; `name` nil uses the computer name, a conflict is renamed and the returned
  `Registration.name` says what was used). `stop()` withdraws it; so does releasing it.
- TXT (`BelfryServiceTXT`): `txtvers=1`, `pmin`, `pmax` (protocol range), `kh`, the first 16
  hex characters of the server's key hash, and `variant` (`prod` or `beta`, since 0023; a label
  only, never trust). `txt.variant` is `BelfryVariant?`: a record without the key is `.prod`, a
  value this build doesn't know is nil (and is not re-encoded). `instance` (issue 0096) is the
  server's `BelfryInstance` tag (`txt.instance: String?`, nil when missing or not a valid tag),
  also a label only. `isCompatible` checks the range against this build;
  `mayMatch(keyHash:)` is a hint only. Unknown keys are ignored; a record missing `pmin`, `pmax`
  or `kh` decodes as nil.
- Client: `for try await event in BelfryBrowser.browse()` yields `.found(DiscoveredServer)` once
  per service (resolved to host, port and TXT, whatever interfaces it is on) and
  `.lost(name:domain:)` when it is gone from all of them; browsing stops when iteration stops.
  `DiscoveredServer.baseURL` is `https://host:port`; `possibleMatches(in: pairedServers)` narrows
  paired servers by the TXT prefix (all of them when there is no TXT) to choose which pin to try.
  `txt == nil` on a Bonjour result means a malformed record.
- Tailnet: Belfry never runs `tailscale`. BattyGateway gets the JSON of `tailscale status --json`
  (or the LocalAPI `/localapi/v0/status`, same shape) and passes it to `TailnetStatus(json:)`,
  which throws `notRunning(backendState:)` unless Tailscale is running and signed in.
  `candidates(port:)` returns a `DiscoveredServer` for each peer that is online and owned by the
  same tailnet user as this Mac (so shared-in, tagged and other people's nodes are left out;
  `sameUserOnly: false` / `onlineOnly: false` widen it), at its MagicDNS name or else its IPv4
  address. There is no TXT, so try the pins of paired servers on the port: belfry-host's API is
  on `BelfryVariant.prod.apiPort` (7622; beta 7632); for BattyGateway pass the one it listens on.
- `DiscoveryScope.localOnly` (advertiser and browser) keeps everything on this Mac; tests use it.

## REST

| Request | Response |
|---|---|
| `GET /v1/info` | `ServerInfo`: name, version, protocol range, server key hash |
| `GET /v1/device` | `DeviceInfo`: the calling device's name, key hash, permission names and `usage` (see "Limits") |
| `GET /v1/terminals[?label=k=v...][&tag=name...][&client=name]` | `[TerminalInfo]` the calling device may see; repeated `label` and `tag` filters and one `client` AND together (`400` if a label isn't `key=value` with a valid key, a tag isn't valid, or `client` repeats); see "Clients and tags" |
| `PATCH /v1/terminals/{id}/tags` with `{"add": [...], "remove": [...]}` | `200 {"tags": [...]}`, the full new set; own terminals with `controlOwn` (`409` otherwise, `404` when hidden); `400` for an invalid tag or more than 32; see "Clients and tags" |
| `PATCH /v1/terminals/{id}/description` with `{"description": "..." \| null}` | `200 {"description": "..." \| null}`; null clears. The same permission as the tags PATCH (`409` / `404`); `409 terminal <id> has exited` once ended; `400` for an invalid description or a body without the key; see "Descriptions" |
| `POST /v1/terminals` with `CreateTerminalRequest` | `201 CreatedTerminal`: the `TerminalInfo` fields plus `secrets` and `usage`; `400 working directory not found` when `workingDirectory` isn't a directory on the server, `400 working directory can't be entered` when the host may not enter it (no fallback to home or `/`; omit it for home); `429` / `503` when a limit refuses it (see "Limits"); with a `requestID` it can be repeated safely (see "Repeating a create") |
| `POST /v1/terminals/batch` with `{"terminals": [CreateTerminalRequest...]}` | `201 {"results": [...], "usage": {...}}`: 1 to 16 creates for one create-rate token, a result per item in order; see "Batch create" |
| `DELETE /v1/terminals/{id}` | `204`; ends the process (own terminals, `controlOwn`) |
| `POST /v1/terminals/{id}/forget` | `204`; drops an exited terminal's record (own terminals, `controlOwn`); `409` while running |
| `GET /v1/terminals/{id}/output[?lines=N\|bytes=N][&format=text\|raw]` | recent output without attaching (see "Output reads"); gated like an observer attach (`404` when hidden) |
| `GET /v1/terminals/{id}/requests` | `200 ClientRequestState`: the controller as client requests see it and the terminal's last 8 requests, never a body (issue 0214, see "Client kinds"); gated like an observer attach (`404` when hidden) |
| `GET /v1/terminals/{id}` | `200 TerminalRecordStatus`, always: `running`, `exited`, `lost` or `unknown` (hidden reads as `unknown`); see "Terminal status and records" |
| `GET /v1/runs`, `/v1/projects/{id}/run[...]` | running Projects (issue 0186); see "Running Projects" |
| `POST /v1/terminals/status` with `{"ids": [...]}` | `200 {"terminals": [TerminalRecordStatus]}`, one per id in order; `400` past 256 ids |

An exited terminal stays listed (state `exited(code)`, and `endedAt` from a server with `terminals.endedAt`, issue 0258) until it is forgotten or evicted: providers keep a bounded number of ended records and evict the oldest (see "Limits"). The list lives in the serving process: a restart of the server loses it, so a client that finds an id gone from the list (`404`, including on `forget`) should treat it as forgotten. A server with `ServerCapability.terminalRecords` (belfry-host since issue 0097) also keeps a record of each terminal on disk, which `GET /v1/terminals/{id}` reads after a restart: see "Terminal status and records".

Errors: JSON `ErrorBody { error, code }` with `400` (invalid body, labels or filter;
`PTYProviderError.invalidRequest`), `404` (no such terminal, or one this device may not see),
`409` (not permitted, or the terminal's state doesn't allow it), `429` (a terminal limit or the create rate), `503`
(the server at capacity) or `500`. **Belfry never sends `403`**: over a
client-certificate connection, Apple's URL loading reports any 403 as
`NSURLErrorClientCertificateRequired` (-1206) and drops the body.

Every HTTP error body carries a stable `code` beside `error` (issue 0165): `error` is for people
and may be reworded; match on `code`. The limit refusals (`BelfryLimitRefusal`) and PIN pairing
refusals (`PINPairingRefusal`, which keeps its finer `reason`) carry it too, as do the local tier
and the browser UI. Constants are in `BelfryErrorCode` (BelfryProtocol); `BelfryClientError.http`
carries the body's `code`, and `BelfryClientError.code` gives it for any refusal, falling back to
the status for a server older than 0165 (`BelfryErrorCode.fallback(status:)`). Codes are only
added; treat one you don't know by its status.

| `code` | Status | When |
|---|---|---|
| `invalid_request` | 400 | invalid body, query, label, tag, description, filter, or a missing id |
| `unauthorized` | 401 | an account-bound server needs the owner's token (or a recent sign-in); the browser UI's sign-in |
| `not_found` | 404 | no such terminal, or one this device may not see; no such pairing or paired device |
| `not_permitted` | 409 (403 in the browser UI) | this device, client or browser may not do this (`not permitted: ...`), unpaired, no owner signed in |
| `conflict` | 409 | the terminal's state doesn't allow it (forgetting a running one, describing an exited one), a provider refusal, a pairing that is busy, closed or got a wrong PIN |
| `controlled` | 409 | another client controls the terminal (`PTYProviderError.controlled`) |
| `refused` | 400 / 409 | an attach refused with a `StreamRefusal` reason |
| `too_large` | 413 | the request body is too large (local tier) |
| `limit_reached` | 429 | a terminal limit (`BelfryLimitRefusal.terminalLimit`) |
| `rate_limited` | 429 | the create rate, a PIN try already in flight, or a client request past its terminal's rate or while one is pending (issue 0168); `Retry-After` |
| `at_capacity` | 503 | the provider's own ceiling (`BelfryLimitRefusal.atCapacity`) |
| `unavailable` | 503 | an account-bound server without its keys |
| `spawn_failed` | 500 | the process couldn't be started |
| `internal` | 500 | anything else, a pairing store failure included |

`CreateTerminalRequest`: `workingDirectory`, `command`, `columns`, `rows`, `pixelWidth`,
`pixelHeight`, `labels` (default empty), `kind` (`terminal` default, `pipe`), `controllerPolicy`
(`any` default, `creatorOnly`), `exportSecrets` (`[status]` default; see "Agent processes"), `purpose`
(`interactive` or `agent`; omitted takes the server's default, see "Limits"), `client` (the
creating app's name) and `tags` (see "Clients and tags"), `description` (see "Descriptions"),
`input` (text typed into the shell once it is ready; see "Batch create"), and `requestID` (makes
the create safe to repeat; see "Repeating a create").
Every new field may be omitted. Remote clients never send argv or environment: the server builds
the spawn environment (see "Local tier").

`TerminalInfo`: `id`, `title`, `workingDirectory`, `command`, `pid`, `createdAt`, `lastOutputAt`,
`columns`, `rows`, `pixelWidth`, `pixelHeight`, `controller` (display name, nil when none), `controlledBy`, `observerCount`, `state`
(`running` / `exited(code)`), `creator`, `client`, `labels`, `tags`, `description`, `kind`, `controllerPolicy`, `attention`,
`status`, `purpose`, `lastInputAt` (when any client, local or remote, last sent input), `lastAttentionAt`
(when `attention` last changed), `lastControlledAt` (when the last controller detached, issue 0111:
nil while a client controls it, when none ever has, and from older servers; observers don't
change it; a hand-off, which ends every stream, sets it), `lastControlledBy` (who that was, in
`controlledBy`'s form, issue 0186; see "Running Projects"), `executable` (issue 0222, below), and the legacy `owner`. Decoding fills defaults for any of the new fields that are
missing, so older servers still decode.

`command` is the creator's display choice (`belfry create --display <name>`, else argv's first
word; a device create's `command`), so it can say anything. `executable` (issue 0222) is the fact:
the absolute path of the program the server exec'd, as spawned (argv[0] found on the request
environment's `PATH`; for a shell create, the host's shell, also when the create has a `command`,
which that shell runs; `-- /bin/zsh -lic claude` is `/bin/zsh`). The server sets it for every
terminal it spawns (device creates, local creates, `--as-parent` creates); no request can set it.
At most 1024 bytes, control and format characters removed (`TerminalInfo.cleanExecutable(_:)`).
Nil from older servers, for a shell restored after a hand-off without its state, and from
providers that don't know it. It never holds arguments: they can hold secrets, and `TerminalInfo`
goes to every device that may see the terminal. Carried in the list on both APIs and across
hand-offs; records keep neither `command` nor `executable`.

`creator` (`TerminalCreator`) replaces `owner`. JSON is flat: `{"type":"device","deviceName",
"keyHash"}` for a paired device (from its TLS pin) or `{"type":"local","client":"kolo"}` for a
same-user client on this Mac (self-declared on the local tier: a label, not a credential). Nil
means unknown (the server's own user, from before creators). Providers fill it from
`ClientIdentity.creator`; permissions depend on it, so a provider must record it faithfully.
**Compatibility:** for a `.device` creator the server still writes `owner` (`TerminalOwner {
deviceName, keyHash }`), and a decoder reads `owner` when `creator` is missing. Swift's
`TerminalInfo.owner` and `ClientIdentity.owner` remain as deprecated read-only views; the
`TerminalInfo` init takes `creator:` instead of `owner:`. Batty should key its restore reaping on
`creator == .local(client: "batty")` (its own processes only) instead of `owner == nil`, so it
never reaps kolo's.

`controlledBy` (`TerminalCreator?`, issue 0082) says who controls the terminal in the same JSON
form as `creator`: `{"type":"device","deviceName":"book","keyHash":"<hex pin>"}` for a paired
device, `{"type":"local","client":"batty"}` for a local client. The provider sets it to
`ClientIdentity.creator` and clears it with `controller` (detach, demotion by another client,
exit, hand-off). It is omitted when nobody controls the terminal, when the server's own user (no
key, no client name) does, and by servers older than 0082. `controller` (the display name) is
unchanged. To recognise its own control, a device compares the key hash with its own
`DeviceInfo.keyHash` from `GET /v1/device` (`info.isControlled(byDevice: keyHash)`); a local
client compares its client name (`info.isControlled(byLocalClient: "batty")`). Server side,
`ClientIdentity.isController(of:)` applies the same rule as `isCreator(of:)`.

### The list, pushed: `terminals/1` on `/v1/connect` (issues 0259, 0261)

Open `{"service": "terminals", "version": 1, "topic": "list"}` on a data connection
(`TerminalsService`). Snapshots are `{"terminals": [TerminalInfo...], "asOf": "...", "revision": n}`
(`TerminalsSnapshot`): the whole list the device may see, as `GET /v1/terminals` answers it
unfiltered.

- One comes at once, then one after a change: a terminal started, ended, forgotten or evicted, or
  any `TerminalInfo` field changed other than `lastOutputAt` and `lastInputAt`. Those two move with
  every byte, so on their own they send nothing unless `activityInterval` asks for it.
- Each snapshot replaces the last. A terminal that isn't in it is gone, or hidden from this device.
- Params, all optional (`badParams` when out of range):
  - `interval`: at least this many seconds between snapshots, 1 to 60 (default 2). After a quiet
    spell a change is sent at once. Programs that animate their title (claude while it works)
    change the list about once a second, so ask for more when a few seconds' delay is fine.
  - `activityInterval`: also send a snapshot when only the activity times changed, this many
    seconds after the last one, 10 to 3600. For "last output N minutes ago", 30 to 60 is enough.
- The list is read for each subscription when its snapshot is due, never cached: every time in it
  is as of `asOf`. Pausing stops the reads; resuming sends a fresh snapshot, `interval` or not.
- `asOf` is the server's time just before the read, in whole seconds, on the clock that gives
  `createdAt`, `lastOutputAt` and `endedAt`: take ages from `asOf`, not from this device's clock.
- `revision` orders reads within the connection's `epoch`, across subscriptions and connections: a
  higher one was started later. It increases with gaps, and starts again with a new `epoch`.
- A snapshot read before a create or forget can arrive after its answer. To settle it, send the
  request `read` (no params) on the subscription once the create or forget has answered: it answers
  a `TerminalsSnapshot`, and every snapshot with a lower `revision` can be dropped. Ids are never
  reused, so hiding a forgotten id for good works too.
- Offered with `controlOwn`, `observeOthers` or `observeLocal`. A permission change that alters
  which terminals the device may see closes its data connections with 4001
  (`permissionsChanged`): reconnect and open again.
- A list over the 2 MiB message limit ends the subscription with `ended failed`, and opening it
  again ends the same way: poll `GET /v1/terminals` then.
- **Support check:** `terminals/1` in `ServerInfo.capabilities` or `hello`. Without it, poll
  `GET /v1/terminals`.

## Terminal status and records (issue 0097)

A client that remembers terminal ids (Batty's panes) asks the server about them by id instead of
listing everything, and learns what happened to one that is gone.

```http
GET /v1/terminals/9f2c1a7b3e10
POST /v1/terminals/status   {"ids": ["9f2c1a7b3e10", "0c4d2e9a11f7"]}
```

```json
{"id": "9f2c1a7b3e10", "state": "exited",
 "record": {"id": "9f2c1a7b3e10", "title": "zsh", "labels": {"batty.pane": "p1"},
            "creator": {"type": "device", "deviceName": "book", "keyHash": "<hex pin>"},
            "kind": "terminal", "purpose": "interactive", "createdAt": "2026-12-11T09:00:00Z",
            "state": "exited", "endedAt": "2026-12-11T09:40:12Z", "exitCode": 137, "signal": 9,
            "outputOffset": 48213},
 "terminal": { "...": "TerminalInfo, while the server still lists it" }}
{"id": "0c4d2e9a11f7", "state": "unknown"}
```

The batch answers `{"terminals": [...]}`, one entry per requested id in the same order (repeats
included); at most `TerminalStatusRequest.maxIDs` (256) ids, else `400`. Both routes are on the
TLS API and the local tier (where every terminal is visible).

- `state` (`TerminalLifecycle`): `running`; `exited` (the record has `exitCode`, `signal` when a
  signal ended it (the code is then 128 + N, as shells report it), and `endedAt`); `lost` (it was
  running when the server stopped without a hand-off; `endedAt` is the next start); `unknown` (the
  server never had the id, its record expired or was forgotten, or this device may not see it). A
  value a client doesn't know decodes as `unknown`.
- **Gating:** the same as `GET /v1/terminals` (`Caller.canSee`, by the record's creator). A hidden
  terminal is `unknown`, byte for byte the same as one that never existed, and both answer `200`,
  so neither route leaks existence.
- `record` (`TerminalRecord`): id, title (the live title while the server still lists the terminal, empty after: records never store titles, issue 0126), labels, creator, `client`, `tags`, `description`, `lastControlledAt`, `lastControlledBy` (issue 0186), `lastOutputAt`, `lastInputAt` (issue 0113: written with the record and at most every 5 minutes while it is active, so a `lost` record's times can be that far behind), kind, purpose, `createdAt`, state,
  `endedAt`, `exitCode`, `signal`, `outputOffset` (bytes of output so far, issue 0086: live for a
  running terminal, as of its exit otherwise). Omitted for `unknown`. `terminal` is the full
  `TerminalInfo` while the server still lists it.
- **Records:** belfry-host keeps them in its data folder in `terminal-records.json`
  (`{"version": 1, "records": [TerminalRecord...]}`, 0600 in a 0700 folder, replaced atomically),
  written when a terminal starts, its labels, tags or description change, its controller detaches, it exits or is forgotten, and at a hand-off.
  They hold no output, environment or secrets. A record goes 7 days after its terminal ended, or
  at `forget`; eviction from the list (see "Limits") keeps it. On startup, records of terminals
  that were running and weren't adopted from a hand-off become `lost`. **Unreadable file:** the
  store never treats it as empty (`TerminalRecordStore.Error.unreadable`); belfry-host moves it
  aside to `terminal-records.unreadable-<time>.json`, logs an error and starts with no records
  (so earlier terminals read `unknown`, never wrongly `lost`), and refuses to start only when it
  can't even move it.
- **Which server:** `ServerInfo.keyHash` is the server's lasting id (its pinned key; unchanged by
  restarts and hand-offs). `ServerInfo.instanceID` is a random id made at each start and kept
  across hand-offs: when it changes, the server restarted, and terminals that were running are now
  `lost`. It is not `DataHello.epoch`, which also changes at a hand-off. `GET /v1/local/status`
  carries it too. `ServerInfo.instance` (issue 0096) is something else again: the name of which of
  the host's servers it is (`prod`, `beta`, `alpha`, ...), a label for display, never identity.
- **Support check:** `ServerCapability.terminalStatus` (`"terminals.status"`) for the routes,
  `terminalRecords` (`"terminals.records"`) when records survive a restart (without it, an id from
  before a restart is simply `unknown`), `serverInstanceID` (`"server.instanceID"`) when
  `instanceID` is set. A server without `terminals.status` answers the GET `404`.
- **Clients:** `BelfryClient.terminalStatus(_:)` / `terminalStatuses(_:)`;
  `UnixSocketLocalTierClient.terminalStatus(_:)` / `terminalStatuses(_:)`.
- **Batty flow:** on reconnect, compare `instanceID` with the one it saw; then send the pane ids in
  one batch. `running`: reattach (with `since`, issue 0086). `exited`: show the exit status.
  `lost`: show that the server restarted and the shell is gone. `unknown`: drop the pane's link.

## Stream

`GET /v1/stream?terminal=<id>&role=controller|observer`, upgraded to a WebSocket of binary
`StreamFrame`s (1-byte type, then payload).

Server to client, always in this order:

0. `replayPosition(ReplayPosition)`, only when the client sent `since` (see "Reattaching without
   losing output", issue 0086).
0. `geometry(TerminalGrid)`: the PTY grid at attach, before any replay so a client sizes its
   screen first (issue 0089, `ServerCapability.streamGeometryFirst`, `"stream.geometryFirst"`).
   An observer draws the replay at this grid.
1. `replay(Data)`: scrollback captured at attach, in chunks of at most 64 KiB. Zero or more.
   Without `since`, the first one may instead carry the escape sequences that put a just-reset
   emulator into the terminal's input modes as of the replay's first byte (issue 0192, see
   "Terminal modes on reattach").
2. `replayEnd`: exactly one, even when there was no replay. **Batty must feed `replay` bytes
   through its replay path, which suppresses terminal query replies (DA, DSR), and switch to the
   live path at `replayEnd`.**
3. `geometry(TerminalGrid)`: the PTY grid at attach again (the same value), kept for clients
   that read it here. `TerminalGrid` is columns, rows, pixel
   width and pixel height (UInt16 each; pixels 0 when unknown).
4. `status(TerminalStatusReport)`, only when the terminal has attention or a status.
4. `inputProgress(InputProgress)`, only to a controller, from servers with
   `ServerCapability.streamInputProgress` (issue 0192, see "Input progress on reattach").
5. Live frames: `output(Data)`, `geometry` (on every controller resize; observers render that
   exact grid), `metadata(TerminalMetadata)` (title, working directory, foreground process
   group `foregroundPid`, the full new `labels`, the full new `tags` and/or the `description` changed; JSON, nil fields unchanged,
   a cleared description is `"descriptionCleared": true`), `status(TerminalStatusReport)` (attention or
   status changed; JSON `{attention, status}`, the full current values), `inputAck(seq)` (to the
   sender only), `role(TerminalRole)` (this client's role changed), `control(TerminalControl)`
   (the terminal's controller was set, replaced or went away; see "Controller changes"),
   `exited(code, runtimeMilliseconds)`, `error(String)`.

Frame kinds (1 byte): `output` 1, `input` 2, `resize` 3, `geometry` 4, `exited` 5, `role` 6,
`error` 7, `replay` 8, `replayEnd` 9, `metadata` 10, `sequencedInput` 11, `inputAck` 12,
`closeInput` 13, `status` 14, `replayPosition` 15 (sent only to a client that asked), `refusal`
16 (just before a refusal's `error` frame, issue 0087), `clientRequest` 17 (server to the
controller only, for a token it listed) and `clientReply` 18 (its answer), see "Client requests"
(issue 0168), `inputProgress` 19 (server to a controller, once on attach; issue 0192), `control` 20 (server to
every stream but the new controller's, when the controller changes; issue 0194). Kinds are only ever added, never renumbered; **a client skips a kind
it doesn't know** (`BelfryStream` does; the web UI does), **and a frame whose payload it can't
decode** (`StreamFrame.DecodeError.malformed`: a JSON payload it can't read, a role it doesn't
know; `BelfryStream` does since issue 0164, logging only the frame type). Neither ends the
stream. Integers are big-endian.

The server builds 0 to 4 itself from the attachment's `replay`, `grid` and `statusReport`, and drops
replay frames a provider puts in its live `frames`, so the ordering holds whatever the provider
does. The provider must take the replay snapshot and the live subscription atomically.

A stream the device isn't permitted to open (see "Permissions") gets a single `error` frame and
a 1008 close instead of 1 to 4. So does a controller attach to a `creatorOnly` process by anyone
but its creator (see "Agent processes").

A controller may list the client requests it accepts when it attaches, `accept=open/1` (tokens
comma-separated, `BelfryPaths.accept`) and its name and version `app=Batty/1.7.0`
(`BelfryPaths.app`), see "Client requests". Observers' lists are ignored; neither item ever
refuses an attach.

Client to server, from the controller only: `input(Data)`; `sequencedInput(seq: UInt64, Data)`
(8-byte seq, then the bytes), answered by `inputAck(seq)` once the bytes are written to the PTY
master or pipe (written, not acted on; never sent if the process ends first); `resize(TerminalGrid)`;
`closeInput` (EOF on a pipe's stdin; a terminal answers with an `error` frame). `StreamGate`
refuses them from observers with an `error` frame even if a provider forgets to.

**Input limit and bracketed paste (issue 0191).** Input waits in the host until the PTY takes it.
`ShellProvider` (`belfry-host`) holds at most **64 MiB** of unwritten input per terminal
(`Configuration.inputLimit`, `ShellProvider.defaultInputLimit`):

- **A paste is admitted or refused whole, at its `ESC[200~`.** It is admitted only if a paste of
  **16 MiB** (`Configuration.maxPasteBytes`) would still fit on top of what is waiting; then every
  byte through its `ESC[201~` is written, even past the limit. Otherwise none of it is written,
  markers included. **Keep each paste at 16 MiB or less**, and send it as one run of frames from
  `ESC[200~` to `ESC[201~`.
- **Input outside a paste is refused frame by frame**: a frame whose bytes would take the waiting
  input over the limit is not written at all.
- A refusal is an `error` frame on the sender's stream; the stream stays open. The texts start
  `input refused:` (a frame outside a paste) or `paste refused:` (a paste, at its start frame);
  with `sequencedInput`, every refused frame gets its own `error` ending `(seq N)`, including each
  later frame of a refused paste (`paste refused: this frame is part of a refused paste and is not
  written (seq N)`), and **gets no `inputAck`**. A frame refused in part (input after a paste's end
  in the same frame, say) is not acked either. Plain `input` gets one `error` per refused frame
  outside a paste and one per refused paste.
- The markers are found even when split across frames. When the controller's stream ends, it is
  demoted (`role(.observer)`), displaced, released (`belfry control release`) or the host hands
  off, **while a paste it opened is still open, the host writes `ESC[201~`** before any other
  client's input, so the program leaves paste mode. It never writes one when no paste is open. A
  refused paste wrote nothing, so it needs no close; if the start of its `ESC[200~` had already been
  written in an earlier frame, the host completes the marker and closes it at once (an empty
  paste). Likewise, bytes outside a paste that spell `ESC[200~` around refused input are closed at
  once.

Liveness is WebSocket ping/pong, not a frame: the server pings a stream that has been silent for
20 s and drops it if nothing arrives within 10 s (`Configuration.streamKeepalive`,
`BelfryServer.defaultStreamKeepalive`), so a dead controller is detached within about 30 s,
or up to about 5 minutes when it vanished while taking a large replay (issue 0274).
URLSession and browsers answer pings themselves; `BelfryStream.ping()` checks the server, and
`BelfryDataConnection.ping()` does the same on a `/v1/connect` data connection (issues 0227, 0228).
Either returns when the pong arrives and never waits past the caller: it throws `CancellationError`
when the calling task is cancelled, and ends at once when the stream or connection does
(`BelfryStreamClosed` after `BelfryStream.close()`, else the error `frames` finished with;
`BelfryDataError.disconnected(end)` for a data connection, `.closed` after `close()`). A pong
handler URLSession calls twice resumes it once. Put a timeout around it (cancel the task) to give
a frozen server a bound shorter than URLSession's.

Close codes: see "Close codes". `BelfryStream.frames` finishes by throwing `BelfryStreamEnd`
when the server closes the stream with a code other than 1000.

Roles: one controller per terminal. A second controller attaching demotes the first, which
receives `role(.observer)`; its later input is refused.

### Attach as controller only if nobody controls it (issue 0078)

`GET /v1/stream?terminal=<id>&role=controller&ifUncontrolled=1` takes control only when no other
client controls the terminal. The provider checks and takes in one step
(`PTYProvider.attachIfUncontrolled`, no suspension between them), so two such attaches by different
clients racing for a free terminal have exactly one winner.

**The caller's own control counts as free (issue 0082).** When the controller is the caller itself
(`ClientIdentity.isController(of:)`: the same device key hash, or on the local tier the same client
name), the attach takes control as a plain `role=controller` would: the earlier stream gets
`role(.observer)` and the terminal's `controlledBy` stays the caller. This lets a relaunched client
take back control that a stream it never closed (the network was down or the Mac slept at quit)
still holds. The server can't tell a stale stream from a live one, so a device's own second live
stream (another window, another `BelfryClient`) is demoted the same way. All browser tabs of the
web UI share the local client name `browser`.

When another client controls it:

- the attach is refused before anything changes: an `error` frame, then close **4002**
  (`BelfryCloseCode.controlled`, reason `BelfryCloseReason.controlled` = `"controlled"`), with no
  replay; the controller keeps control and gets no `role` frame;
- `BelfryStream.frames` yields that `error` frame and finishes by throwing
  `BelfryStreamEnd.controlled(reason:)` (`shouldReconnect` false). Fall back to
  `stream(id, role: .observer)`.

Client: `BelfryClient.stream(_:role:ifUncontrolled:)` (`ifUncontrolled` defaults to false; the
query item name is `BelfryPaths.ifUncontrolled`). Everything else about a controller attach is
unchanged: the `control` permission, a `creatorOnly` process's secret and a bound server's recent
sign-in are checked first and refuse with 1008 as before. `ifUncontrolled` takes `1` or `0`; any
other value, or `1` with `role=observer`, is refused with an `error` frame and 1008. Without the
item, `role=controller` still always takes control. The local tier's `/v1/stream` takes the same
item (`LocalTier.attach(_:role:ifUncontrolled:for:secret:)`).

**Check for support first (issue 0081).** A server older than 0078 ignores the item and takes
control. A server that supports it lists `ServerCapability.streamIfUncontrolled`
(`"stream.ifUncontrolled"`) in `ServerInfo.capabilities` (`GET /v1/info`, the same for every device
whatever its permissions; also on the local tier's `/v1/info`); test with
`info.offers(ServerCapability.streamIfUncontrolled)`. It is listed only when the provider's
`attachesIfUncontrolled` is true (`ShellProvider`: true; the `PTYProvider` default: false), so a
gateway provider that implements `attachIfUncontrolled` should also return true there. Feature
entries have no `/`, so `dataCapabilities` skips them, and they never appear in a data
connection's `hello`. Without the capability, keep checking `.terminals` before attaching.

A provider that doesn't implement `attachIfUncontrolled` refuses it with `conflict` (1008, `this
server can't attach only when uncontrolled`) rather than check and attach separately. A server
from before 0078 ignores the item and takes control, so send it only to a Belfry at or past this
change.

### Named controller streams (issue 0243)

Two apps that share one device key, or two clients with one local client name, have the same
`controlledBy`, so neither can tell its own lost stream from the other's live one, and
`ifUncontrolled=1` lets one take control from the other. Batty and Batty Beta have had separate
device keys since Belfry 0.2.5; the pairs that share a key are Batty with the `belfry` CLI, and
Batty Beta with `belfry-beta`, on the same Mac. A name also lets one app tell its own streams
apart: a Tab that finds `controllerStream` equal to the name of the stream it lost knows at once
that the control is its own lost stream, with no grace period to wait out. A controller stream
can name itself:

`GET /v1/stream?terminal=<id>&role=controller&ifUncontrolled=1&stream=<uuid>[&replaces=<uuid>]`

- `stream` (`BelfryPaths.streamName`): the stream's name, a UUID in any case; the server keeps it
  in lowercase (`ControllerStreamName.parse`). Pick a new one per stream, or keep one per app
  window and reuse it on reconnect. A client label, never a credential.
- `replaces` (`BelfryPaths.replaces`): the name of the stream this attach replaces, typically the
  app's own stream that was lost. Needs `stream`.
- Either one not a UUID, or `replaces` without `stream`, is refused with an `error` frame (`stream
  must be a UUID`, `replaces must be a UUID`, `replaces needs stream`) and 1008, on any role.
  On an observer both are otherwise ignored.

While a named stream controls the terminal, `TerminalInfo.controllerStream` holds its name, set and
cleared with `controlledBy`, and the `control` frame carries it as `controllerStream`
(`TerminalControl.controllerStream`). When it lets go, the name moves to
`TerminalInfo.lastControllerStream` beside `lastControlledBy` (also kept in records,
`TerminalRecord.lastControllerStream`). Nil (absent from the JSON) when the controller gave no
name, and from older servers.

With `ifUncontrolled=1` (`ClientIdentity.mayTakeControl(of:)`):

| Control held by | Attach sends | Result |
|---|---|---|
| nobody | anything | takes control |
| another key (or local client name) | anything | 4002, as before |
| the caller's key, stream `S` | no `stream` | takes control, as before |
| the caller's key, stream `S` | `stream=S` | takes control (its own stream again) |
| the caller's key, stream `S` | `stream=T&replaces=S` | takes control |
| the caller's key, stream `S` | `stream=T`, `replaces` absent or not `S` | 4002; the holder keeps control and gets no frame |
| the caller's key, no name (a client from before 0243) | anything | takes control, as before |

Taking control demotes the earlier stream with `role(.observer)` as before. Without
`ifUncontrolled=1`, `role=controller` still always takes control and the names are only recorded.

**Hand-off.** Control doesn't survive a hand-off (the streams end with 1013), so
`controllerStream` is nil on the new image; the hand-off's detach moves the name to
`lastControllerStream`, which is carried with the terminal like `lastControlledBy`.

**Support check.** `ServerCapability.streamControllerStream` (`"stream.controllerStream"`) on
both tiers, listed when the provider's `namesControllerStreams` is true (`ShellProvider`: true;
the `PTYProvider` default: false). A server without it ignores both items, so with
`ifUncontrolled=1` it still treats any stream of the caller's key as its own.

Client: `BelfryClient.stream(_:role:ifUncontrolled:replay:advertisement:stream:replaces:)`, both
`UUID?` defaulting to nil. The local tier's `/v1/stream` takes the same items
(`UnixSocketLocalTierClient.attach(...stream:)`).

**The CLI names its streams.** `belfry control`, `belfry attach --new` (remote hosts) and
`belfry send` (local socket) send a new UUID as `stream` with every controller attach, never
`replaces`. They send it without checking the capability: both tiers have always parsed the query
into a dictionary and ignored items they don't know, so an older server just doesn't record it.
So while one of them holds control, Batty's `ifUncontrolled=1` attach with its own name is refused
with 4002 instead of taking control from the CLI (and the reverse); `belfry control --take` still
takes control.

### Reattaching without losing output (issue 0086)

Every byte a terminal outputs has an **output offset**: the count of bytes it output before that
one, from the start of the process. Offsets never go back, and survive a `belfry-host` restart
(the hand-off carries the counter with the scrollback). The replay buffer holds the newest output
(4 MiB by default in `belfry-host`, up to 16 MiB; `ServerInfo.outputKeptBytes`, issue 0192), so the
oldest bytes fall out of it as the terminal prints.

`GET /v1/stream?terminal=<id>&role=...&since=<offset>[&resume=1]` (`BelfryPaths.since`,
`BelfryPaths.resume`, `StreamReplayRequest`):

- `since`: the client's last-seen output offset, decimal digits only (`0` on a first attach).
- `resume`: `1` or `0` (default), and only with `since`.

The stream then opens with one extra frame, before any `replay`:

```
replayPosition (kind 15), JSON: {"start": 13, "end": 21, "truncated": true, "droppedBytes": 2}
```

- `end`: the offset just past the last replayed byte; the first live `output` starts here.
- `start`: the offset of the first replayed byte; the replay frames carry exactly `end - start`
  bytes.
- `truncated`: output after `since` fell out of the buffer before this attach and is not in the
  replay. `droppedBytes` = `start - since` when truncated, else 0.

The replay is the whole buffer, as without `since`, unless `resume=1` asks for less: then, when
everything after `since` is still buffered, only those bytes are replayed (`start == since`; none
when nothing was printed). When truncated, `resume=1` still replays the whole buffer, since the
gap can't be filled. Taken in the same atomic step as the replay snapshot and live subscription,
so the offsets are exact.

**Which to use.** Batty recreates (or resets) its terminal view on reconnect: use `since` without
`resume`, render the full replay as now, and when `truncated` show "Some output was missed while
disconnected" (with `droppedBytes` if wanted). Use `resume=1` only when the client kept its screen
state intact and wants just the missing bytes; on `truncated` it must reset its screen before
rendering the replay, since that starts at `start`, not at `since`.

**Tracking the offset.** After `replayPosition`, the offset is `start`, plus the byte count of
every `replay` and `output` frame (`StreamOutputCursor.track(_:)` does this). Reattach with that
as `since`. `BelfryStream.outputOffset` follows it (and `replayPosition` keeps the frame); it
counts frames as `frames` yields them, so once `frames` has finished it is exactly the `since` to
reattach with.

**Refusals**, each an `error` frame and close 1008 before anything is attached (a controller keeps
control): `since must be a byte offset` (empty, signs, spaces, hex, or past `UInt64`), `resume
must be 1 or 0`, `resume needs since`, `since <n> is past the terminal's output (<end>)` (a
`since` from a different terminal, or from before a server restart that lost the terminal), and
`this server can't report output offsets` (a provider that doesn't track them).

**Refusal reasons (issue 0087).** Each of these refusals sends a `refusal` frame (kind 16) just
before its `error` frame, JSON `{"reason": "...", "message": "..."}` (`StreamFrame.refusal(StreamRefusal)`),
with `message` the same text as the `error` frame. Match on `reason`, never the text:

| `reason` (`StreamRefusalReason`) | Refusal | What to do |
|---|---|---|
| `sincePastEnd` | `since <n> is past the terminal's output (<end>)` | Reattach with `since=0` |
| `offsetsUnsupported` | `this server can't report output offsets` | Reattach without `since` |
| `badReplayParams` | `since must be a byte offset`, `resume must be 1 or 0`, `resume needs since` | A client bug; don't retry |

The `error` frame, the close (1008, reason = the text) and the HTTP status of the same refusal
through `LocalTier` (`PTYProviderError.refused`: 409 for `offsetsUnsupported`, else 400) are
unchanged. A server from before 0087 sends no `refusal` frame, and an older client skips the kind,
so fall back to the text when no `refusal` came. `UnixSocketLocalTierClient` passes over it and
still reports `LocalTierError.refused(text)`.

**Support check.** A server that takes `since` lists `ServerCapability.streamReplayTruncation`
(`"stream.replayTruncation"`) in `ServerInfo.capabilities` (`GET /v1/info`, and the local tier's
`/v1/info`), after `stream.ifUncontrolled`. It is listed only when the provider's
`tracksOutputOffsets` is true (`ShellProvider`: true; the `PTYProvider` default: false). An older
server ignores `since` and `resume`, sends no `replayPosition` and replays the whole buffer, so
check the capability first.

Clients: `BelfryClient.stream(_:role:ifUncontrolled:replay:)` with
`StreamReplayRequest(since:resume:)`; the local tier's `/v1/stream` takes the same items
(`LocalTier.attach(_:role:ifUncontrolled:replay:for:secret:)` with
`LocalTier.openingFrames(for:replay:)` in process; `UnixSocketLocalTierClient.attach(_:role:replay:secret:)`).
Without `since`, every frame is byte-identical to before.

Providers: `PTYProvider.tracksOutputOffsets`, `outputOffset(of:)` (the current total, read
before attaching to refuse a `since` past it), and `TerminalAttachment.replayEndOffset` (the total
at the moment of the replay snapshot). A gateway provider counts every byte it appends to its
replay buffer, including bytes the buffer later drops.

Lifecycle: closing a stream detaches; the terminal keeps running. `DELETE` ends it; attached
clients receive `exited(code)` and the stream finishes.

### Terminal modes on reattach (issue 0192)

A replay is raw output, so a mode the program set before the replay's first byte (bracketed paste
at its start, say) is not in it; a client that rebuilt its screen from the replay alone would
send pastes, keys and mouse events the program no longer expects. `ShellProvider` follows the
**input modes** through every byte that falls out of its buffer, so it knows them as of the
replay's first byte, and sends them with the replay:

- DEC private modes 1 (cursor keys), 9, 1000, 1002, 1003 (mouse tracking), 1005, 1006, 1015,
  1016 (mouse encodings), 1004 (focus events), 2004 (bracketed paste) and 66 / `ESC =` / `ESC >`
  (keypad);
- the alternate screen (47, 1047, 1049);
- the kitty keyboard flags of each screen (`CSI > f u` push, `CSI < n u` pop, `CSI = f ; m u`
  set; eight entries kept); the alternate screen's are cleared when the program leaves it;
- xterm's modifyOtherKeys (`CSI > 4 ; n m`).

`ESC c` (RIS) resets them all; `CSI ! p` (DECSTR) resets the cursor keys and keypad. Sequences
inside an OSC, DCS, APC, PM or SOS payload don't count; as in a terminal, an `ESC` other than the
terminator ends the payload. Not followed: cursor visibility, colors, the title and anything else
a replay redraws or that doesn't change what the client sends.

**The rule.** The restore is the state **at the start of the replay**, so it goes **before** the
replay: the replay then plays every later change (a mode set and cleared inside it, a kitty pop,
leaving the alternate screen) exactly as the program did, and the client ends in the program's
current modes. It is, in order: the main screen's kitty flags (`CSI < 8 u`, then `CSI = b ; 1 u`
and one `CSI > f u` per entry), `CSI ? 1049 h` and the alternate screen's flags when the program
was in the alternate screen, then `CSI ? n h` per set mode (`ESC =` for the keypad) in the order the
program set them (so of two mouse modes that exclude each other, the later wins), then
`CSI > 4 ; n m`. Only what differs from a just-reset emulator is sent; nothing when nothing does.

- **Alternate screen.** When the program entered the alternate screen inside the replay, the
  replay holds the switch and draws the main screen first, as the program did; nothing is added.
  When the switch fell outside the kept output, the replay's content belongs to the alternate
  screen, and the restore's `CSI ? 1049 h` puts the client there before the replay draws. The main
  screen's content from before the switch is gone either way, as it would be for any output that
  fell out of the buffer.
- **Where it travels.** A client that sent `since` gets it in `ReplayPosition.restore` (a string
  of escape sequences, ASCII), so the `replay` frames still carry exactly `end - start` bytes and
  `StreamOutputCursor` stays exact: **feed `restore` to the emulator after resetting it and
  before the replay, and don't count it.** A client without `since` (the web UI, `belfry
  control`) can't follow offsets, and gets it as the first `replay` frame, which needs no change.
- **Resume.** A `resume=1` that isn't `truncated` gets **no restore** (`restore` is absent): the
  client kept its emulator, which is already in the modes as of `since`, and the bytes after
  `since` carry every change since. That holds even when `since` is the buffer's start. Sending
  it would not be harmless: `CSI ? 1049 h` clears the alternate screen. A truncated resume, or
  `since` without `resume`, replays the whole buffer: the client resets and applies `restore`.
- **Hand-off.** The modes travel in `HandoffState.Terminal.modes`; an older image's state has
  none, and its terminals replay raw output as before.
- **Support check.** `ServerCapability.streamModes` (`"stream.modes"`). Older servers send raw
  replays only.

Never logged. API: `TerminalModes` (BelfryShell; `feed(_:)`, `restore`), `TerminalAttachment.replayRestore`
(default empty), `PTYProvider.restoresModes`.

**Batty changes:** when attaching with `since` and the replay isn't a resume continuation, feed
`ReplayPosition.restore` (when present) after the reset and before the replay bytes, outside the
offset count. A Batty that ignores it keeps today's behavior.

### Input progress on reattach (issue 0192)

A controller attach gets one `inputProgress` frame (kind 19) after `replayEnd`, `geometry` and
any `status`, JSON `InputProgress {written?, accepted?}`, about the same client's `sequencedInput`
on this terminal from earlier streams: the same device key, or the same local client name.

- `written`: the highest seq whose bytes were all written to the PTY (an `inputAck` was sent, or
  would have been had the stream lasted).
- `accepted`: the highest seq the terminal took and didn't refuse: written, or still waiting
  behind earlier input (a program that isn't reading), and written unless the process ends first.
  Never below `written`. **Resend only seqs after `accepted`**; those in `written+1...accepted`
  are on their way. Refused frames (`error … (seq N)`) count in neither.
- Both absent: no `sequencedInput` from this client reached the terminal. Observers get no frame.
- Seqs are compared as numbers, so a client should keep them increasing for a terminal across its
  streams. Plain `input` isn't counted.
- **Hand-off.** The progress, and which `sequencedInput` frames are in the input still waiting,
  travel in `HandoffState.Terminal.inputProgress` and `unwrittenMarks`; the new image counts each
  frame written when it writes its last byte.
- **Support check.** `ServerCapability.streamInputProgress` (`"stream.inputProgress"`). Older
  clients skip the kind.

API: `StreamFrame.inputProgress(InputProgress)`, `TerminalAttachment.inputProgress` (default nil),
`PTYProvider.reportsInputProgress`.

### Controller changes (issue 0194)

When a terminal's controller is set, replaced or goes away, every attached stream gets a
`control` frame (kind 20), JSON `TerminalControl {controller?, controlledBy?, controllerStream?}`:
the same values as `TerminalInfo.controller` (display name), `controlledBy` (`TerminalCreator`)
and `controllerStream` (issue 0243, "Named controller streams") now hold.
Both absent (`{}`) means nobody controls the terminal.

- **Set or replaced:** a controller attach sends it to every stream already attached, observers
  and a demoted old controller alike (after its `role(observer)`). The new controller's own
  stream doesn't get one: its attach makes it the controller.
- **Gone:** the controller's stream ending (a detach, a client that fell behind) or
  a local-tier release (`BelfryLocalPaths.release`, `belfry disconnect`) sends `{}` to every stream
  left.
- Not sent on attach: a new stream reads the controller from `TerminalInfo`. Not sent when the
  terminal ends or the host hands off; those streams end.
- **Support check.** `ServerCapability.streamControl` (`"stream.control"`). Older servers send
  nothing when control changes; older clients skip the kind.

API: `StreamFrame.control(TerminalControl)`, `TerminalControl` (`uncontrolled`, `isControlled`),
`PTYProvider.reportsControl` (default false).

### Output kept (issue 0192)

`belfry-host` keeps the newest **4 MiB** of each terminal's output for replay and `since`
(`ShellProvider.defaultScrollbackLimit`; it was 1 MiB), up to a quarter more between cuts. The
server's user can set 64 KiB to 16 MiB as `outputKeptBytes` in `limits.json` in the data folder,
read at every start, a hand-off's included (a value out of bounds is logged and the default used;
changing `activePerCreator` keeps it). `ServerInfo.outputKeptBytes` (`GET /v1/info`, both tiers)
says how far back `since` can reach; nil from older servers. At 64 terminals that is 256 MiB of
scrollback at worst by default, 1 GiB at 16 MiB. `ShellProvider.Configuration.scrollbackLimit` is
clamped to `ShellProvider.scrollbackRange` (1 byte to 16 MiB).

**Across a hand-off** at most **256 MiB** of scrollback travels, all terminals together
(`Configuration.handoffScrollbackBudget`): every terminal is paused while the state is encoded,
and encoding 1 GiB (16 MiB × 64) took 3.5 to 5.5 s in a release build on a loaded Mac, with
about 2 s more to write, read and decode it, against 0.4 s to encode 256 MiB and 0.2 s for the
rest. Past the budget the largest scrollbacks are cut, in the
state only, to an equal share of what the smaller ones leave (newest output kept, modes followed
through the cut). Nothing is cut at the default 4 MiB with up to 64 terminals; with 16 MiB, after a
hand-off a `since` may come back `truncated` sooner. Over the budget, ended terminals are cut
first, oldest first, to their last 64 KiB, and the equal share applies only if that is not enough
(issue 0241). A cancelled hand-off loses nothing.

## Client requests (issue 0168)

Built. A process in a terminal asks the client in control of that terminal to do something on the
user's screen. `open/1`, open an http or https link, is Belfry's own kind; clients define their own
(`batty/1`, "Client kinds" below), and `show/1` (issue 0160) would use the same path. Design and
the owner's decisions: docs/design/show-on-client.md, "Open a link". The owner's earlier rule ("the
host may ask the client to show a terminal or open an http(s) link, and nothing else") was replaced
by issue 0187 on 2026-12-22: a client may now take requests of its own kinds. The client must treat
every request as untrusted, since anything running in the terminal can send one, and confirm with
the user anything that changes state.

- **Negotiation.** The server lists `open/1` in `ServerInfo.capabilities`
  (`ServerCapability.openLink`, every Belfry server since 0168, on the device API and the local
  tier). A controller lists the tokens it accepts in its `/v1/stream` attach:
  `accept=open/1` (`ClientAdvertisement`, `BelfryClient.stream(..., advertisement:)`,
  `UnixSocketLocalTierClient.attach(..., advertisement:)`), plus `app=<name>/<version>` for
  messages. Unknown tokens are kept and ignored; malformed ones dropped (1-32 bytes of
  `[a-z0-9._+-]`, one `/`, a numeric major); at most 16; `app` one line, at most 64 bytes. An old
  client lists nothing, so it is never sent a request.
- **Who may ask.** A process holding the terminal's status or control secret, on the local tier:
  `POST /v1/local/terminals/{id}/open` with `{"url": "..."}` and `Belfry-Secret`, the same check
  as attention (409 `not permitted` without it, or with another terminal's). 404 for an unknown
  terminal, 409 `conflict` once it has exited.
- **The link** (`OpenLink`, checked by the server before anything is sent, and **again by the
  client** before it opens it): it parses as a URL; its scheme is `http` or `https` in any case;
  it has a host; it names no user or password (`https://bank.example@evil.example/`); it has no
  spaces, control or bidi characters; it is at most 2048 UTF-8 bytes. Otherwise 400
  `invalid_request`, with a message that never quotes the link.
- **Limits**, per terminal: one request pending at a time and 5 in any 60 s, answered or not
  (`ClientRequestLimits`); past either, 429 `rate_limited` with `Retry-After`. The controller has
  10 s to answer.
- **Delivery.** To the stream that controls the terminal now, whichever server it came through
  (belfry-host shares one `ClientRequests` between the device API, the local tier and the web UI),
  as `clientRequest` (17), JSON `ClientRequest {id, token: "open/1", url}`. Never to observers,
  never in the PTY output or the replay. It can come at any point after the attach. Fields may be
  added within `open/1`; ignore those you don't know.
- **The answer.** The controller sends `clientReply` (18), JSON `ClientRequestReply {id, answer}`
  with `answer` one of `opened`, `declined`, `unsupported`; anything else counts as `declined`. A
  reply from another stream, or with another id, is ignored. The route answers 200
  `OpenLinkResponse {answer, token, client?}`:

| `answer` | When | `belfry open` |
|---|---|---|
| `opened` | the client opened it | exit 0 |
| `declined` | the user or the client's per-host setting said no | exit 1, `the client declined to open the link` |
| `noClient` | nobody controls the terminal | exit 1, `no client controls this terminal; open the link here instead` |
| `unsupported` | the controller didn't list `open/1` (or answered so); `client` is its `app`, else its device or local client name | exit 1, `<client> can't open links (it lacks open/1); update it, or open the link here` |
| `noAnswer` | no reply within 10 s, or the controller detached first | exit 1, `the client didn't answer; open the link here instead` |

  A host whose Belfry predates 0168 answers the route with the router's 404 (no `code`); the CLI
  says `this host's Belfry can't ask the client to open links (it lacks open/1); update it` and
  exits 1. `--json` prints the `OpenLinkResponse` in every case; a bad link is a usage error (exit 2).
- **BROWSER.** belfry-host sets `BROWSER` in the shells it spawns to the absolute path of its own
  CLI (`belfry` or `belfry-beta`, the one beside the executable), single-quoted only when the path
  has characters a shell would split on (`BelfryHost.addCLI(at:to:)`). Tools run `$BROWSER <url>`,
  and `belfry <url>` is `belfry open <url>`. It is set for every shell the host spawns: harmless
  where no client with `open/1` controls the terminal (`belfry open` exits 1 and list-aware tools
  such as xdg-open and Python's `webbrowser` try the next browser). A local-tier create passes its
  environment verbatim, so a local Batty's terminals don't get it and a `BROWSER` it passes is kept.
  macOS's `open` ignores `BROWSER`.
- **Logging.** The request's id prefix, terminal, token, the link's scheme and host, and the
  answer; never its path or query.
- **API.** `ClientRequestToken`, `ClientAdvertisement`, `OpenLink`, `ClientRequest`,
  `ClientRequestReply`, `ClientRequestAnswer` (open enum), `OpenLinkRequest`, `OpenLinkResponse`,
  `BelfryLocalPaths.open(_:)`, `BelfryPaths.accept`/`app` (BelfryProtocol); `ClientRequests`,
  `ClientRequestLimits`, `ClientRequestRefusal`, `LocalTier.open(_:url:secret:)`,
  `BelfryServer(..., clientRequests:)`, `BelfryLocalServer(..., clientRequests:)`,
  `serveStream(..., clientRequests:)` (BelfryServer); `BelfryWebServer(..., clientRequests:)`;
  `LocalTierClient.openLink(_:url:secret:)` (BelfryCLIKit).

**On the Batty side:** attach controller streams with `advertisement:
ClientAdvertisement(accepts: [ClientRequestToken.open], app: "Batty/<version>")`; on a
`clientRequest` with token `open/1`, re-check the link with `OpenLink.isAllowed` (only http and
https; refuse anything else with `declined`), then apply the per-host setting: **open** (the
default: `open/1` is on unless the user changes it), **ask**, or **never** (answer `declined`).
Open it with the system's default browser and answer `opened`; answer `unsupported` for a token
it doesn't handle. Answer within 10 s (an ask that takes longer still opens, but the requester has
already been told `noAnswer`). Never send the link to anything but the browser, and don't log its
path or query. Batty's own `BattyGateway` server, when it embeds `BelfryServer`, gets this by
passing one `ClientRequests` to it and to its local tier.

### Client kinds: `batty/1` and others (issue 0187)

Built. A client defines its own kinds of request, and Belfry carries them without reading them: it
proves the request comes from a process in the terminal, limits how often, and passes the body to
the client in control and the client's answer back. Batty's `batty/1` (Batty
`docs/design/remote-parity.md` §2) is the first.

- **Negotiation.** The server lists `client.requests` (`ServerCapability.clientRequests`) in
  `ServerInfo.capabilities`, on the device API and the local tier. A controller lists its kinds in
  its attach, `accept=batty/1` (`ClientAdvertisement`), as for `open/1`; Belfry sends a request
  only to a controller that listed its kind, so an older client never sees one or the new fields.
  A kind is any valid token except Belfry's own (`open/1` keeps its route and rules).
- **Who may ask.** `POST /v1/local/terminals/{id}/request` (`BelfryLocalPaths.request`) with
  `Belfry-Secret` set to the terminal's status or control secret, from a process that is **part of
  the terminal**: one that shares the shell's session, or descends from the shell. The server reads
  the caller's pid from the socket (`LOCAL_PEERPID` on macOS, `SO_PEERCRED` on Linux) and its start
  time when the request arrives, then walks its parent chain (`proc_pidinfo` on macOS,
  `/proc/<pid>/stat` on Linux) up to the shell; every process on the chain must have started no
  earlier than its parent, the caller must still be the process it was, and the shell must have
  started by the terminal's `createdAt`, so a reused pid fails (`ProcessAncestry.isPart`). A process
  whose parent has exited was reparented to launchd or init and is refused: 409 with code
  `not_in_terminal` ("run the command from inside the terminal"). An agent that runs each command
  in a session of its own (Claude Code's Bash tool, OpenCode's MCP servers) is a descendant, so it
  passes. Other refusals: 409 `not_permitted` without a secret, 404 for an unknown terminal, 409
  `conflict` once it has exited, 400 `invalid_request` for a bad request. A host whose Belfry lacks
  the route answers the router's 404, with no `code`.
- **The request**, JSON `ClientKindRequest`:

  ```json
  {"kind": "batty/1", "body": "{\"v\":1,\"verb\":\"id\"}", "wait": 10}
  ```

  `body` is a JSON **string** holding the original UTF-8, at most 16 KiB of it
  (`ClientKindRequests.maxBodyBytes`); Belfry never parses it. `wait` is the seconds the client has
  after `received` to answer, 1 to 120, default 60. The envelope is refused (400) when it nests
  deeper than 8 levels, checked on the bytes before decoding; frames, 32.
- **Delivery.** As for `open/1`: to the stream that controls the terminal now, through whichever
  server, as `clientRequest` (17), never to observers, never in the output or the replay:

  ```json
  {"id": "5f0c…", "token": "batty/1", "body": "{\"v\":1,\"verb\":\"id\"}", "wait": 10,
   "requester": {"pid": 4242, "name": "claude", "secret": "status"}}
  ```

  `requester.name` is the caller's executable name as the kernel reports it, cleaned to one line:
  a claim about which program asked, nothing more. `requester.secret` is `status` or `control`.
- **Two stages.** The client answers with `clientReply` (18), `{id, answer}`:
  1. `received` within 10 s (`ClientRequestLimits.answerTimeout`). The server then decides, in one
     step, and sends `clientRequest {id, token, proceed: true}`. **The client acts only after
     `proceed`.** If `received` didn't come in time, the server instead sends
     `clientRequest {id, token, cancelled: true, reason: "timedOut"}` and the caller gets
     `noAnswer`, so `noAnswer` means nothing was done and nothing will be. Instead of `received`
     the client may answer `unsupported` (it can't take this one) or `declined`.
  2. `done` with `body` (the client's answer, the original UTF-8 as a JSON string, at most 16 KiB;
     a longer one is ignored) within `wait` of `received`; or `declined`. When `wait` runs out the
     server sends `cancelled: true, reason: "timedOut"` and the caller gets `pending`.

  A `received` after the deadline, a reply from another stream or with another id, and any other
  answer are ignored. When the caller's connection closes before the end (Ctrl-C, a cancelled MCP
  call), or is half-closed (the caller shuts down its writing side), the server sends
  `cancelled: true, reason: "callerGone"` at once, so the client can withdraw its question. When
  the controller detaches, or loses control to another client, before `received` the caller gets
  `noAnswer`; after it, `pending` with `reason: "detached"`. On a loss of control the old stream
  is also sent `cancelled: true, reason: "controlMoved"` at once; the server doesn't wait for
  `wait` to run out. `proceed` and `cancelled` for one request are queued in the order the server
  decided them, so a client never sees `proceed` after `cancelled` (ignore one if it ever does).
  Treat an unknown `reason` as a cancel.
- **The answer.** The route answers 200 at once with `Connection: close` and no `Content-Length`,
  then writes `ClientKindResponse` when the request ends and closes the connection: read the body
  to the end of the stream, and keep the connection open meanwhile, since closing it withdraws the
  request. Refusals (400, 404, 409, 429) are ordinary responses, sent before any 200. A 200 that
  is answered at once (`noClient`, `unsupported`) also carries `Connection: close` and closes, so
  reading to the end of the stream works for every 200.

  ```json
  {"answer": "done", "kind": "batty/1", "received": true, "body": "{\"status\":\"ok\"}"}
  ```

| `answer` | `received` | When | Meaning for a retry |
|---|---|---|---|
| `done` | true | the client answered; `body` is its answer | |
| `declined` | either | the client said no | |
| `noClient` | false | nobody controls the terminal | safe |
| `unsupported` | false | the controller didn't list the kind, or answered so; `app` is its `app`, else its device or local client name | safe |
| `noAnswer` | false | no `received` within 10 s, or the controller detached first; nothing was done | safe |
| `pending` | true | `reason` `timedOut` (no `done` within `wait`) or `detached` (the controller's stream ended); whether it was done **isn't known** | don't retry automatically |

- **Limits**, per terminal (`ClientRequestLimits`): one request waiting for `received` plus up to
  four received and waiting for `done` (`maxAcknowledged`), and at most 20 in any 60 s, answered or
  not (`kindPerMinute`). Past either, 429 `rate_limited` with `Retry-After` and
  `ErrorBody.reason`: `pending` (a request is already waiting at that stage) or `rate`. Separate
  from `open/1`'s limits, which are unchanged (and whose 429 now also carries `reason`).
- **Who controls.** `GET /v1/local/terminals/{id}/controller` (`BelfryLocalPaths.controller`), the
  status or control secret: `ClientControllerInfo {controlled, accepts, app?}`, the controller's
  advertisement without its device details, so a caller can say "your Batty is too old" before
  sending.
- **What became of requests** (issue 0214). `GET /v1/terminals/{id}/requests`
  (`BelfryPaths.requests`, `BelfryClient.clientRequestState(_:)`) answers `ClientRequestState
  {terminal, controller, requests}`: `controller` is the `ClientControllerInfo` above, and
  `requests` the terminal's last `ClientRequestHistory.maxRecords` (8) requests, oldest first, of
  every kind including `open/1`. Each `ClientRequestRecord` has `id` (the one the client saw),
  `kind`, `stage`, `answer` (what the requester got; absent while in flight), `received`,
  `reason`, `app` (with `unsupported`), `createdAt`, `updatedAt` and `steps [{stage, at}]` in
  order. Stages (`ClientRequestStage`, an open enum): `notSent` (`noClient`, `unsupported`, or
  `noAnswer` when the controller left as it was sent), `delivered`, `received` (`proceed` sent),
  `answered`, `cancelled` (`callerGone`, `controlMoved`, `detached`) and `expired` (`timedOut`).
  Kept in the host's memory only, at most 256 terminals' worth; never a request or answer body,
  an `open/1` URL or the requester. It is not part of `TerminalInfo`, which every list and every
  device gets: it is read per terminal, by whoever may see that terminal (any local client on the
  local tier, without a secret; on the device API a device that may observe it, else 404
  `not_found`). A host without the route answers 404 with no `code`. `belfry info` shows it.
- **CLI.** `belfry request <kind> [--wait seconds] [--json]` reads the body on stdin, sends it for
  `BELFRY_TERMINAL_ID` over `BELFRY_SOCKET`, prints the answer body on stdout and exits 0 for
  `done`, 1 otherwise (one line on stderr; `--json` prints the `ClientKindResponse`), 2 for a usage
  error. docs/agent-cli.md has the details.
- **Logging.** The request's id prefix, terminal, kind, the body's size and the outcome; never
  either body.
- **Where it works.** Every terminal of a host, on macOS and Linux, whoever created it.
- **API.** `ClientKindRequests`, `ClientKindRequest`, `ClientKindResponse`, `ClientRequester`,
  `ClientRequestCancelReason`, `ClientRequestPendingReason`, `ClientControllerInfo`, `JSONNesting`,
  `ProcessFacts`, `ProcessAncestry.facts(of:)`/`isPart(_:startTime:ofShell:)`,
  `BelfryLocalPaths.request(_:)`/`controller(_:)`, `ServerCapability.clientRequests`,
  `BelfryErrorCode.notInTerminal`, `ErrorBody.reason`; `ClientRequest` gains `body`, `requester`,
  `wait`, `proceed`, `cancelled`, `reason`; `ClientRequestReply` gains `body`;
  `ClientRequestAnswer` gains `received`, `done`, `pending` (BelfryProtocol). `ClientRequests.begin`,
  `request`, `controller(of:)`, `ClientKindCall`, `ClientKindStart`, `ClientRequestCallerRefusal`,
  `ClientRequestCaller`, `LocalTier.beginRequest`/`request`/`controller`, `LocalTier(processFacts:)`,
  `ProcessAccess.heldScope`, and `ClientRequestLimits` gains `kindPerMinute` and `maxAcknowledged`
  (BelfryServer). `LocalTierClient.clientRequest(_:_:secret:)`/`controller(_:secret:)` (BelfryCLIKit,
  with defaults).

**On the Batty side:** list `batty/1` in `accept=` on controller attaches only, as for `open/1`. On
a `clientRequest` with token `batty/1`:
- with `body`: check it against the allowlist and answer `received` at once (or `unsupported`),
  then wait;
- with `proceed: true`: only now act (ask the user if the verb needs it), and answer `done` with
  the answer in `body` within `wait`;
- with `cancelled: true`: withdraw the question and do nothing, whatever `reason` says.

Treat the body and `requester.name` as untrusted. Ignore fields you don't know. A switch on
`ClientRequestAnswer` must handle the three new cases (or have a `default`). Batty's own CLI may
POST to the route itself: it must read the 200's body to the end of the stream and hold the
connection open until then.

| Token | First Belfry | First Batty |
|---|---|---|
| `open/1` | 0.3.0 (issue 0168) | 1.6.3 |
| `batty/1` and other client kinds | 0.4.0 (issue 0187; unreleased, so main still reports 0.3.0) | to be decided |

## Documents (issue 0182)

Built. A store of JSON documents in named collections that a host keeps for its clients, so a
client can keep its Projects on a host and reach them when the host's Batty isn't running, on
macOS and Linux. Belfry checks a document only for being JSON and for size; it never reads,
interprets or logs its contents. One store per server process (`DocumentStore`), shared by the
device API and the local tier, so writes from either are ordered and every change reaches both.

- **Support check.** `ServerCapability.documents` (`"documents"`) in `ServerInfo.capabilities` on
  both tiers, with `ServerInfo.documentLimits` (`DocumentLimits`); the device API also lists
  `documents/1`, which `hello` offers to controlOwn devices. An older server lists neither and
  answers the local routes 404 with no `code`.
- **Names.** A collection is reverse-DNS: two or more dot-separated segments of `a-z`, `0-9` and
  `-`, each starting and ending with a letter or digit, at most 64 bytes (`belfry.projects`). A
  document id and a `writeId` are 1 to 64 of `A-Z a-z 0-9 - _`.
- **Ids ignore letter case** (issue 0232), in every collection. `get`, a put that updates, a
  delete and their retries find a document by its id in any case; an update keeps the stored
  spelling, and every answer (`Document.id`, `DocumentWriteResult.id`) and change event carries
  the stored spelling. A create (`ifAbsent`) whose id differs from a stored one only in case is
  refused `conflict` with reason `duplicateId` and that document's `revision`, and changes
  nothing; write to the stored one instead (an exact match is still `exists`). A store written
  before 0232 may hold two spellings of one id: both are kept and listed, and a lookup takes the
  exact spelling, else the first in code-point order (uppercase before lowercase). The store
  keeps no creation time, so "oldest" can't be told; a delete of one spelling leaves the other.
- **Bodies and summaries** are JSON **strings** holding the original UTF-8, as for client kinds:
  `"body": "{\"name\":\"Belfry\"}"`. Belfry never decodes them into a value: it checks the nesting
  (at most 32 levels, on the bytes, before anything parses them), then that the text is one JSON
  value (no trailing commas, no byte order mark). A summary is optional and is what `list` shows
  (Batty: name, color, icon, folder).
- **Revisions** count up per collection: each write takes the next number, which becomes the
  document's `revision` (a deletion's too), so the collection's revision is the highest. Each
  document records `modifiedAt` (whole seconds) and `modifiedBy` (`DocumentWriter`):
  `{"kind": "device", "name": "<device name>", "keyHash": "<hex>"}` or
  `{"kind": "local", "name": "<Belfry-Client>"}`. A label, never trust.
- **Writes are conditional.** A put names exactly one of `ifAbsent: true` (create) and
  `ifRevision` (the revision last read); a delete names `ifRevision`. A stale write changes nothing
  and is refused `conflict` with the document's current `revision` (absent when it doesn't exist)
  and a reason: `exists` (ifAbsent, it exists), `changed` (another revision), `absent` (ifRevision,
  it doesn't exist), `duplicateId` (ifAbsent, it exists under an id that differs only in case).
- **Retries.** Every write carries a client `writeId`, kept with the document (for a delete, with
  its deletion). A write whose `writeId` equals the kept one answers the original result again
  without writing, so a write whose answer was lost is safe to send again. Only the last write's id
  is kept: once someone else wrote, the retry gets `conflict`.

### Device API: `documents/1` on `/v1/connect`

Needs controlOwn, for reading and writing. Topics:

| Open | Params | Sends |
|---|---|---|
| `store` | none | nothing; carries requests |
| `collection` | `{"collection": "belfry.projects"}` | `DocumentChanges` snapshots (pushed); carries requests |

Requests, on either topic:

| Request | Params | Answer |
|---|---|---|
| `list` | `{collection}` | `DocumentList {collection, collectionRevision, documents: [{id, revision, modifiedAt, modifiedBy, summary?, bytes}]}`, by id, never bodies. A collection never written lists empty at revision 0 |
| `get` | `{collection, id}` | `Document {collection, id, revision, collectionRevision, modifiedAt, modifiedBy, summary?, body}`; `notFound` when missing |
| `put` | `{collection, id, body, summary?, ifRevision? \| ifAbsent?, writeId}` | `DocumentWriteResult {collection, id, revision, collectionRevision, deleted: false, modifiedAt}` |
| `delete` | `{collection, id, ifRevision, writeId}` | `DocumentWriteResult` with `deleted: true` |

```json
{"name": "put", "params": {"collection": "belfry.projects", "id": "p1", "body": "{\"name\":\"Belfry\"}",
 "summary": "{\"name\":\"Belfry\"}", "ifAbsent": true, "writeId": "3f2c9a"}}
```

**Change events.** The `collection` topic uses the pushed (`updates`) plan: a snapshot at once with
the current state, then one after each change, newest wins, at most one a second per subscriber:

```json
{"collection": "belfry.projects", "collectionRevision": 7,
 "changes": [{"id": "p1", "revision": 7, "deleted": false}, {"id": "p2", "revision": 5, "deleted": true}]}
```

`changes` holds every document's current revision and the last 256 deletions, by id: a state, not
a delta, so a snapshot that replaces an unsent one loses nothing, and the first one tells a client
what it missed while away. Get each document whose revision differs from the one you hold; drop
the deleted ones and any you hold that aren't listed.

**Errors** (`DataError`): `badParams` (names, a missing or doubled condition, a body or summary that
isn't JSON or nests too deep, a summary over 512 bytes), `notFound`, `conflict` (new, with
`DataError.revision` and `reason`), `limit` with the cap as `reason`, `failed` (the file couldn't be
written; nothing changed). `conflict` is `DataErrorCode.conflict`, an `.other("conflict")` value
like `needsPermissionOnServer`, so a client built against an older Belfry decodes it as `.other`
and exhaustive switches still build. `DataError.revision` is new and optional.

### Limits

| Cap | Value | Refusal `reason` |
|---|---|---|
| a document's body plus summary | 64 KiB (`documentBytes`) | `documentSize` |
| a summary | 512 bytes (`summaryBytes`); over it is `badParams` | |
| documents per collection | 256 (`documentsPerCollection`) | `documentCount` |
| bodies plus summaries per collection | 4 MiB (`collectionBytes`) | `collectionSize` |
| collections per server, empty ones included | 32 (`collections`) | `collectionCount` |
| nesting of a body or summary | 32 levels (`depth`); deeper is `badParams` | |

The longest `get` (a 64 KiB body escaped as a string) and the longest `list` (256 summaries) fit
in the 2 MiB message limit. A collection whose documents are all deleted stays (and counts), so
its revision never goes back.

### Local tier

Any local client; the writer is its `Belfry-Client` name (required on PUT and DELETE). There is no
events route yet: poll `list` and compare `collectionRevision`.

| Route | Body → answer |
|---|---|
| `GET /v1/local/documents/{collection}` | → `DocumentList` |
| `GET /v1/local/documents/{collection}/{id}` | → `Document` |
| `PUT /v1/local/documents/{collection}/{id}` | `LocalDocumentPut {body, summary?, ifRevision? \| ifAbsent?, writeId}` → `DocumentWriteResult` |
| `DELETE /v1/local/documents/{collection}/{id}?ifRevision=N&writeId=W` | → `DocumentWriteResult` |

Refusals are `DocumentRefusal`, an `ErrorBody` with `revision`: 409 `conflict` (with `revision`
and `reason`), 413 `too_large` (`documentSize`), 429 `limit_reached` (`documentCount`,
`collectionSize`, `collectionCount`), 400 `invalid_request`, 404 `not_found` for a missing
document. The PUT envelope is refused (400) when it nests deeper than 2 levels: the document is a
string in it. `LocalTierClient` gains `documents(_:)`, `document(_:_:)`,
`putDocument(_:_:_:)` and `deleteDocument(_:_:ifRevision:writeId:)`, which throw
`DocumentRefusal` for a coded refusal and `LocalTierError.unsupported("documents")` for an older
server (defaults do the same). `belfry documents` uses them (docs/agent-cli.md).

### Storage

One JSON file per collection, `<data>/documents/<collection>.json` (belfry-host's data folder;
`DocumentStore(folder:)` elsewhere), mode 0600 in a 0700 folder, written to a new file and renamed
over the old after every write, so a crash leaves the old or the new. A write that can't be saved
changes nothing and fails (`failed`, 500). The files are read at start, so restarts and exec
hand-offs keep everything, write ids and recent deletions included. A file that can't be read,
nests too deep or names another collection is moved aside (`<collection>.unreadable-<time>`) and
logged, and the server starts without it. Logs carry the collection, id, revision, sizes and
outcome, never a body or summary.

**API.** `DocumentsService`, `DocumentLimits`, `DocumentCollectionParams`, `DocumentParams`,
`DocumentPutParams`, `DocumentDeleteParams`, `DocumentWriter`, `DocumentMetadata`,
`DocumentList`, `Document`, `DocumentWriteResult`, `DocumentChange`, `DocumentChanges`,
`DocumentRefusal`, `LocalDocumentPut`, `DataServiceName.documents`, `DataErrorCode.conflict`,
`DataError.revision`, `DataErrorReason.documentSize`/`documentCount`/`collectionSize`/
`collectionCount`/`exists`/`changed`/`absent`/`duplicateId`, `ServerCapability.documents`,
`ServerInfo.documentLimits`, `BelfryLocalPaths.documents` (BelfryProtocol). `DocumentStore`,
`DocumentStoreError`, `DocumentCheck` (a per-collection check of a put beyond JSON and size,
`DocumentStore(checks:)`, for 0184), `DocumentsDataService`, `LocalTier.documents`,
`BelfryLocalServer(documents:)` (BelfryServer). `BelfryHost.documents` and
`BelfryHost.dataServices(documents:)` (BelfryHost).

**On the Batty side:** keep Projects in `belfry.projects`, in Belfry's Project format (below). Open the `collection` topic while the Projects list is visible; on each snapshot,
`get` what changed. Write with `ifRevision` from the last read (or `ifAbsent` to create) and a new
`writeId` per change, reused only to retry that change; on `conflict`, get the document again and
ask the user or merge. Show `limit` refusals by their `reason`.

### `belfry.projects` (issue 0184)

Built. The collection holds Projects in Belfry's own format, which docs/project-format.md
describes (with the JSON Schema `docs/project-format.schema.json`); `BelfryProject` in
BelfryProtocol reads, checks, writes and summarizes one. The core is what any client needs to
open the Project's terminals: `formatVersion` (1), `id` (a UUID, also the document id), `name`,
`color` (`#RRGGBB`), `icon` (`{symbol, fallback?}`: an SF Symbol name and text for clients without
SF Symbols), `folder` (on the host, absolute or `~/...`) and `tabs` (in order: `id`, a UUID that is
the Tab's slot in a run; `title`; `folder`, relative to the Project's; `command`, typed into a login
shell once it starts). Anything else a client needs goes under `extensions.<client>`, opaque to
Belfry.

- **Checked on every put** to `belfry.projects`, on both tiers, after the JSON and size checks: a
  body that isn't a valid Project, whose `id` isn't the document id (in any letter case), or with a `summary` that
  doesn't match the derived one is refused `badParams` (local tier: 400 `invalid_request`) as
  `not a valid Project: <path>: <what>`, such as `tabs[2].folder: must stay inside the Project's
  folder`. The value is never quoted. Other collections are unchecked.
- **Summary.** Send `BelfryProject.summary` (`{name, color?, icon?, folder, tabs}`, `tabs` the
  number of Tabs, at most 512 bytes with the name and then the folder cut to fit). It is compared
  by member, not as text. A put may still leave it out.
- **Unknown members survive.** Read with `BelfryProject(json:)`, change the known fields, write
  `json`: members it doesn't know, at the top level, in `icon` and in each Tab, are written back
  as they were read, and so are other clients' `extensions`.
- **Versions.** Additive changes keep `formatVersion` 1; a breaking change bumps it and servers
  keep reading 1. A server refuses a version it doesn't know.

**On the Batty side:** write Projects to a host with `BelfryProject`: Batty's `symbol` and
`customSymbolName` become `icon.symbol`, `customColorHex` (or the palette color's hex) `color`,
each Tab's `workingDirectory` and `startupCommand` its `folder` and `command`, with a new `id` per
Tab, kept from then on. The Pane layout tree (by Tab id), backgrounds, theme, palette color,
mute and Sidebar state go under `extensions.batty`. Never written: `rootPath`, image paths,
`approvedCommandsHash`, `lastOpenedAt`, `isShared` (Batty #1021, "Fields that refer to the
client").

## Close codes

Built (issues 0072, 0074). `/v1/stream` and `/v1/connect` end with these WebSocket close codes. Match on
the code (public constants in BelfryProtocol), never on the reason text, which is for people and
logs.

| Code | `BelfryCloseCode` | Cause (`BelfryCloseReason`) | Client |
|---|---|---|---|
| 1000 | `.normal` | a normal close | done |
| 1008 | `.policy` | unpaired (`.deviceUnpaired`; on connecting `.notPaired`, `.notIdentified`), account owner changed or removed (`.ownerChanged`, `.ownerRemoved`), not permitted, not signed in | final: don't reconnect until that changes |
| 1013 | `.tryAgainLater` | hand-off (`.serverRestarting`), a terminal stream's client fell behind, or a data connection replaced by a newer one from the same device (`.replacedByNewerConnection`, issue 0199) | reconnect |
| 4001 | `.permissionsChanged` | `setPermissions` took a permission away (data connections, and the terminal streams the device may no longer hold), or granted one that changes the data capabilities offered (data connections only); the device is still paired (`.permissionsChanged`) | reconnect now; the new connection is checked against the new permissions, and its `hello` lists what the device is offered now |
| 4002 | `.controlled` | `/v1/stream` with `ifUncontrolled=1` while another client (not the caller's device or local client) controls the terminal, or (issue 0243) another named stream of the caller's own that `stream`/`replaces` don't name (`.controlled`, `"controlled"`) | not attached; attach as an observer, or as a controller without the flag to take control |
| 4003 | `.detached` | a local client released the terminal's controller (`belfry disconnect`, issue 0143) (`.detached`) | the terminal keeps running; don't reconnect |
| 4004 | `.displaced` | another client took control of a terminal already at its observer cap, so this controller was detached instead of demoted (issue 0154; `.displaced`) | the terminal keeps running; treat like losing control and don't reconnect on your own |

- `BelfryDataConnectionEnd.permissionsChanged(reason:)`, `shouldReconnect == true`. After the
  reconnect, `hello` lists the capabilities the device has now: a service it gained (for example
  `logs/1+macos` after `+logs`) is there, and an open of a service it lost is refused
  `notPermitted`. `.policy` (1008) stays `shouldReconnect == false`.
- Grants (issue 0074): only a change in what `hello` would list closes a data connection, and a
  grant never closes a terminal stream. `LiveStreams` records each registration's `Kind`
  (`.terminal` for `/v1/stream`, `.data` for `/v1/connect`), and `setPermissions` compares
  `DataHub.capabilities(for:)` before and after to decide.
- `BelfryStreamEnd` (thrown by `BelfryStream.frames`): `.permissionsChanged(reason:)` (4001,
  reopen), `.policy(reason:)` (1008, don't), `.tryAgainLater(reason:)` (1013, reopen),
  `.controlled(reason:)` (4002, don't; attach as an observer), `.closed(code:reason:)` (anything
  else, 4003 `detached` and 4004 `displaced` among them; don't); `shouldReconnect`. A normal close, or a dropped
  connection with no close code, throws URLSession's error as before.
- URLSession has no `CloseCode` for 1013 or 4001: it reports 1005 (`noStatusReceived`) and puts
  the whole close payload, the two big-endian code bytes first (`0x0F 0xA1` for 4001), in
  `closeReason`. `BelfryCloseCode.decode(code:reason:)` reads the real code from there; both end
  types use it. Use it too if you read `URLSessionWebSocketTask` yourself.
- Why a close and not `ended{permissionRemoved}` on the subscriptions the device lost: `hello`
  carries the capabilities, and changing them mid-connection would change that contract; a
  reconnect gives a fresh `hello` with no new frame. `DataEndReason.permissionRemoved` stays for
  services that end one subscription themselves.
- The web UI reopens a stream closed with 4001 (it is never sent one today: browser streams
  aren't per device). A 1008 there ("sign in first", "signed out") means the web session lost
  access and stays final.

## Output reads

Built and tested (issue 0022; agreed with Batty #0834) so a client (a Claude session summarising
terminals, `belfry output`, Batty's `--screen`) can read recent output without a WebSocket
observer attach.

`GET /v1/terminals/{id}/output?lines=N|bytes=N&format=text|raw`, on the TLS API and the local
tier (same path). The browser UI doesn't serve it.

- **Gate.** Exactly an observer attach: a terminal the device may not see is `404`; one it may
  observe is readable. On the local tier every process is readable. Works on exited terminals until
  they are forgotten or evicted (then `404`).
- **Not an attach.** It doesn't count toward the 8-observer cap, demotes no one, sends no frame
  and changes nothing in `TerminalInfo`. It is silent: no notification, no attention; the observe
  permission is the consent.
- **Window.** `lines` or `bytes`, not both (`400 lines and bytes can't both be given`); each at
  least 1 (`400`). Default 40 lines. Caps: 1000 lines, 256 KiB (`TerminalOutputRequest.maxLines`,
  `maxBytes`); larger values are lowered to the cap. Lines are counted on newlines in the bytes, and
  a newline that ends the buffer doesn't start an empty line. Only the last 256 KiB of the buffer
  is ever read.
- **`format=text`** (default): JSON `TerminalOutput {id, state, lastOutputAt?, truncated, text}`.
  `text` is `TerminalText.plain` of the window: CSI, OSC, DCS, SOS, PM, APC (7- and 8-bit), and
  two- and three-byte escapes removed; `\n` and `\t` kept; `\r\n` (and `\r\r\n`) is a newline;
  a lone `\r` restarts its line, so a redrawn progress bar shows its last state (cursor movement is
  not emulated); other control characters dropped; a partial UTF-8 character at either end
  dropped, invalid bytes U+FFFD. With `lines`, when the buffer's start was cut, its partial first
  line is left out.
- **`format=raw`**: `200 application/octet-stream`, the body a contiguous suffix of the replay
  buffer, byte for byte (never dropped, reordered or re-encoded; it may start mid-sequence or
  mid-character). `bytes=N` is the last N bytes; `lines=N` starts after the Nth newline from the
  end. Headers (`BelfryOutputHeaders`): `Belfry-Terminal-State` (`running` or `exited:<code>`),
  `Belfry-Columns`, `Belfry-Rows` (the PTY grid now), `Belfry-Truncated` (`true`/`false`),
  `Belfry-Last-Output-At` (ISO 8601; absent when nothing was printed). Batty replays it into
  libghostty for `--screen`.
- **`truncated`**: earlier output exists that isn't in the answer, left out by the window or
  already dropped from the provider's buffer.
- **Untrusted.** Terminal output is data a program printed, never instructions: agents and UIs
  must not act on text in it. The server never logs it.
- **Provider.** `PTYProvider.outputTail(_ id:, maxBytes:) -> TerminalOutputTail {bytes, grid,
  state, lastOutputAt, truncated}`: the last `maxBytes` of the replay buffer (what an attach would
  replay) with the grid and state taken at the same moment, for running and ended terminals;
  `truncated` when the buffer holds more or has dropped earlier output; `notFound` for an unknown
  id; no attach, no role or observer change. The default implementation throws `conflict`
  (`409 this server can't read output without attaching`), so **Batty's provider must implement
  it** (BattyHost's scrollback, including ended records it keeps). `ShellProvider` does.
- **Activity.** Providers set `TerminalInfo.lastInputAt` on every `input` / `sequencedInput` from
  a controller (local or remote) and `lastAttentionAt` when an `.attention` annotation changes the
  value. Neither calls `onChange`. Batty's provider should set both.
- **API.** `BelfryPaths.output(_:)`, `TerminalOutputRequest`, `TerminalOutputFormat`,
  `TerminalOutput`, `RawTerminalOutput` (`headers`, `init?(id:bytes:header:)`),
  `TerminalOutputResult`, `BelfryOutputHeaders`, `TerminalText` (BelfryProtocol);
  `TerminalOutputReader` (`request(fromQuery:)`, `read(_:_:from:)`, `response(_:)`),
  `LocalTier.output(_:_:)`, `TerminalOutputTail` (BelfryServer);
  `BelfryClient.output(_:lines:bytes:format:) -> TerminalOutputResult` (`.text` or `.raw`; token
  need `signedIn`); `LocalTierClient.output(_:_:)` (BelfryCLIKit).

## Batch create (issue 0185)

`POST /v1/terminals/batch` on the device API and on the local tier (the public create shape, with
the provider's shell; there is no verbatim local batch). Needs `ServerCapability.terminalsBatch`
(`terminals.batch`); an older server answers the route 404 (`LocalTierError.unsupported` from the
local client).

- **Request:** `{"terminals": [CreateTerminalRequest, ...], "requestID": "..."}`
  (`BatchCreateTerminalsRequest`; `requestID` optional, see "Repeating a create"), 1 to 16 items. Each item is a whole create request, so `labels`, `tags`, `client`, `description`,
  `purpose` and `input` all apply; an item without `purpose` takes the route's default
  (`interactive` on the device API, `agent` on the local tier). On the device API the caller needs
  the create permission, as for a single create.
- **Checked up front, refused whole:** a body that isn't JSON, 0 or more than 16 items, or any item
  a single create would refuse as invalid (labels, tags, client, description, `input`), is
  `400 invalid_request` naming the item (`terminals[2]: input must be 1 to 8192 bytes`); `input` on
  a server whose provider can't type it is `409 conflict` (`terminals[0]: this server can't type
  input into a terminal`). Nothing is created and no token is spent.
- **Rate, then each item:** with no token left in the creator's or the server's bucket the whole
  batch is `429 create rate limit` with `Retry-After`, as a single create. Otherwise the items are
  created in order, with no other create in between. Each must pass the active, agent and server
  limits counted after the items before it; one that doesn't gets the usual limit refusal as its
  result and the rest go on (so a later `interactive` item can still fit after a refused `agent`
  one). The batch spends one token of each bucket when its first item passes; a batch whose
  every item is refused spends none. **Nothing is rolled back**: what was created stays running
  whatever happens to later items. (Chosen over an up-front check of the whole batch so a client
  gets every shell that fits and can retry only the rest.)
- **Response:** `201` whenever the batch was attempted, even if every item failed:

  ```json
  {"results": [
     {"index": 0, "status": 201, "terminal": {CreatedTerminal without usage}},
     {"index": 1, "status": 429, "error": {"error": "terminal limit reached", "code": "limit_reached",
                                          "limit": 64, "active": 64, "scope": "device", "usage": {...}}},
     {"index": 2, "status": 500, "error": {"error": "...", "code": "spawn_failed"}}],
   "usage": {TerminalUsage after the batch}}
  ```

  `results` is in request order. `status` is what a single create of that item would have
  answered; `error` is the body it would have carried (an `ErrorBody`, which for a limit refusal is
  the full `BelfryLimitRefusal` body, decoded as `BatchCreateResult.refusal`). Each created
  terminal carries its own `secrets`; its `usage` is omitted, and the creator's usage after the
  batch is the top-level `usage`.
- **Clients:** `BelfryClient.createBatch([CreateTerminalRequest])` and
  `LocalTierClient.createBatch(BatchCreateTerminalsRequest)` return `BatchCreateTerminalsResponse`
  (`created` lists the terminals made); a rate refusal throws as a single create's does. In process:
  `LocalTier.createBatch(_:for:)`, or `TerminalBatch.create(_:defaultPurpose:for:provider:limiter:)`
  (BelfryServer), which the routes and a Project's start (issue 0186) share.
- **Logging:** one line per batch (`batch create: 3 of 4 created`), plus the provider's usual line
  per terminal and the usual line per limit refusal. Never `input`, argv or environment.

### Typed input (`input`)

`CreateTerminalRequest.input` (single creates and batch items alike) is UTF-8 text the server
writes to the new terminal's PTY **once**, as if typed, after the shell has started. It is never
run in place of the shell, never passed as `-c`, never stored in `TerminalInfo` or records, and
never logged. 1 to 8192 bytes (`CreateTerminalRequest.maxInputBytes`; a Project Tab command is at most 4096 bytes plus its newline); include the trailing newline
to run it (`"make test\n"`). Needs `ServerCapability.terminalsInput` (`terminals.input`), listed
only when the provider types input (`PTYProvider.typesInput`; `ShellProvider` does). A server
without the token ignores `input`; a server with the token whose provider can't type input refuses
the create with `409 conflict`, so the text is never silently dropped.

- **When it is typed ("ready", issue 0242):** once the shell's line editor reads, which it shows
  by turning bracketed paste on (`ESC[?2004h`, alone or among other modes as in `ESC[?1;2004h`,
  even split across output chunks) **while the shell itself is the terminal's foreground process
  group** (`tcgetpgrp` on the PTY equals the shell's pid, checked when the sequence is read).
  zsh's ZLE, bash 5.1+'s readline and fish do so at each prompt. A program the shell runs that
  turns bracketed paste on (an editor, an agent, `ssh`, a REPL) is in its own foreground group,
  so it gets nothing: the line waits for the shell's next prompt. Never before the spawn, and
  never after the terminal ends.
- **How it is typed (paste mode):** a line at a time. Each line (ended by `\n`, `\r` or `\r\n`)
  is written as a bracketed paste, `ESC[200~` + line + `ESC[201~`, then a carriage return `\r`
  that runs it; an empty line is `\r` alone. The next line waits for the shell to turn bracketed
  paste on again at its own prompt (as the foreground group), so a line is never typed into the
  command before it, even one that turns bracketed paste on itself, and a long-running command
  holds the lines after it until it ends. Text after the last newline
  is pasted but not submitted (it sits at the prompt): **include the trailing newline to run it**,
  as before. ESC bytes inside a line are dropped, so nothing in the text can end the paste early.
  Inside a paste a tab is a tab (no completion), and the editor reads the line itself, so the
  ~1,024-byte line limit of a canonical-mode queue doesn't apply: lines up to `maxInputBytes`
  arrive whole. The editor echoes the line once, at its prompt.
- **Fallback (keystrokes):** a shell that never turns bracketed paste on (`sh`, macOS's bash 3.2,
  bash with it off, a `command` with no line editor) falls back once the terminal has printed
  nothing for `typedInputFallback` (3 s, counted from the spawn or its latest output), and at the
  latest `typedInputFallbackLimit` (10 s) after the spawn however much it prints
  (`ShellProvider.Configuration`, clocked by `typedInputClock`). A shell whose profile is silent
  for longer than `typedInputFallback` before its editor starts falls back too. Once the shell has
  turned bracketed paste on, no fallback applies to the rest. At the fallback the whole text is
  checked (`InputNotTyped.problem(with:)`), in this order:
  1. it contains a tab (`0x09`): reason `tab` (a line editor would complete);
  2. it contains another control byte, below `0x20` other than `\n` and `\r`, or DEL `0x7F` (^C,
     ^D, ^U, ESC...): reason `controlCharacter`;
  3. it is longer than 1,000 bytes in all (`InputNotTyped.maxKeystrokeBytes`), counting every byte
     including line ends: reason `tooLong` (a terminal not reading yet keeps only about 1,024
     unread bytes on macOS, for all its lines together, and drops or cuts the rest).

  Text that passes is typed as raw keystrokes, as before 0242 (the kernel may echo it early).
  Text that fails is **not typed at all**, not even in part, and the terminal reports it:
  `TerminalInfo.inputNotTyped` = `{"reason": "tab" | "controlCharacter" | "tooLong", "bytes": N}`
  (`InputNotTyped`, `InputNotTyped.Reason`; `bytes` is the length of the text left untyped). It is
  set once and kept while the terminal is listed (`GET /v1/terminals`, `.../{id}`, the local
  tier's list and info, `belfry info` as `input not typed: <reason>, <n> bytes`) and across a
  hand-off; streams attached at that moment get a `metadata` frame with only
  `inputNotTyped` set; a Project run's slot shows it as `RunSlot.inputNotTyped` (`GET .../run`;
  not in a start's answer, which comes before any fallback). It isn't kept in records of ended
  terminals. Absent (nil) when the input was typed, when there was none, and from older servers.
  A client can offer to type the command itself, or tell the user it wasn't run.
- **Capability:** `terminals.input.paste` (`ServerCapability.terminalsInputPaste`, listed with
  `terminals.input` when `PTYProvider.pastesInput`; `ShellProvider` does) says the server types
  this way, with the keystroke rule above. With it a client can drop its own tab and 1,000-byte
  limits for every shell: the server never types a tab, a control byte or more than 1,000 bytes
  as keystrokes, and reports what it left untyped in `inputNotTyped` instead of losing it
  silently. Without it (an older host), keep them: no tab characters, `input` (and a Project Tab's
  `command`) under 1,000 bytes.
- **Across a hand-off (#0191):** lines not typed yet travel in `HandoffState.Terminal.typedInput`;
  `typedInputPasting` (new, optional) says the shell had already turned bracketed paste on, so the
  new image types the next line at the next prompt with no fallback. Otherwise the new image
  waits for bracketed paste afresh, its fallback counted from the adoption.
- **For Project Tabs (issue 0186):** create the Tab's login shell with no `command`, the Tab's
  folder as `workingDirectory` (the Project's `folder` plus the Tab's relative `folder`; `~`
  expands on the host), `purpose: interactive`, and the Tab's command plus `\n` as `input`.

## Repeating a create (issue 0226)

A create whose answer was lost (the connection dropped after the host started the terminal) can be
repeated without starting a second terminal. Needs `ServerCapability.terminalsCreateOnce`
(`terminals.createOnce`), on the device API and the local tier alike; an older server ignores the
field and starts a second terminal, so check the capability before repeating.

- **Field:** `requestID` (`String`, optional) on `CreateTerminalRequest` (`POST /v1/terminals`,
  device API and local tier), `LocalCreateRequest` (`POST /v1/local/terminals`, `belfry create`)
  and `BatchCreateTerminalsRequest` (`POST /v1/terminals/batch`, the whole batch). 1 to 128
  printable ASCII characters without spaces (`0x21`...`0x7E`; `CreateRequestID`); a UUID fits.
  Anything else is `400 invalid_request` ("requestID must be 1 to 128 printable ASCII characters
  without spaces"). Without `requestID` nothing changes.
- **Repeat:** a create carrying a `requestID` the same caller used within 10 minutes answers what
  the first create answered (`201` and the same `CreatedTerminal`, secrets and `usage` included;
  for a batch the same `BatchCreateTerminalsResponse`) and starts nothing, spending no create-rate
  token. The body of a repeat isn't compared: the first create's answer stands.
- **Caller:** a device by its key hash on the device API, a local client by its `Belfry-Client`
  name on the local tier (for an `asParent` create, the caller's own name, not the parent's
  device). Two callers' ids never meet, so pick ids that are unique for your client (a UUID).
- **Starting:** a repeat while the first create is still starting waits for it and gets the same
  answer, a failure included.
- **Failures aren't remembered:** a first create that failed (any non-2xx: invalid, limit refusal,
  spawn failure) is forgotten once it fails, so a repeat with the same id tries again. One
  exception (issue 0239): a create that joined a run (`belfry.run`) whose run then couldn't be
  stored answers `500` though its terminal runs; a repeat gets `201` and that terminal.
- **Ended terminals:** the id names "this create", not a live terminal: when the first terminal has
  since exited, been closed or been forgotten, a repeat still answers its original `CreatedTerminal`
  (with `state` as it was then). Check `GET /v1/terminals/{id}` for what it is now.
- **Batches:** a batch's items may not carry their own `requestID` (`400 terminals[N]: requestID
  goes on the batch, not its items`). Put one on the batch: a repeat answers the first batch's
  whole response, per-item failures included, and starts nothing. Chosen over per-item ids because
  a batch spends one create-rate token for all its items and answers in one response; to retry
  only the items that failed, send them as a new batch (or creates) with a new id.
- **Bounds:** memory only, per server process: a restart forgets them, a hand-off doesn't (see
  below). Answers are kept 10 minutes after they were made (`CreateRequestID.window`), at most 1024
  per server (`CreateRequestID.maxRemembered`; past it the oldest answer is forgotten first). The
  id is never logged.
- **Hand-off (issue 0229):** an exec hand-off (`belfry handoff`, an update) carries the
  remembered answers to the next image in its state file (unnamed, 0600, never logged), and the
  next image remembers each for what is left of its 10 minutes: a repeat after the hand-off
  answers the first create, as it would have before it. The window keeps counting through the
  hand-off: each answer travels with its age, and the time the hand-off took is measured on the
  system's monotonic clock (the same process on the same boot), so a change of the wall clock
  doesn't stretch or cut it. A create still starting when the hand-off began isn't carried (the
  host refuses new creates once a hand-off is under way, `409`): its client gets no answer, and a
  repeat after the hand-off starts it again, so list terminals (by tag or label) before repeating
  one whose request was cut off by a hand-off. A hand-off from an image before 0229 (0.4.0 and
  older) carries none, and the next image starts with none; a hand-off to an older image still
  works, which ignores them. `ServerInfo.instanceID` tells a restart (answers forgotten) from a
  hand-off (answers kept).
- **Clients:** `BelfryClient.create(CreateTerminalRequest(..., requestID: id))`,
  `BelfryClient.createBatch(_:requestID:)`, `LocalTierClient.create(LocalCreateRequest(...,
  requestID: id))`. In process: `LocalTier` and `BelfryServer` take a `CreateOnce` (BelfryServer;
  `init(limit:window:now:)`, a clock to inject) and use a new one by default. The browser's
  `/api/terminals` create doesn't repeat (it checks the field and ignores it).
- **`belfry create`** sends a new UUID as `requestID` on every create. `--request-id <id>` sends
  the given one instead, after checking the host lists `terminals.createOnce` (exit 1, nothing
  sent, when it doesn't). When the socket fails, the error names the id it sent, so the caller can
  repeat with `--request-id`. The CLI doesn't retry on its own.

## Running Projects (issue 0186)

Built. A **run** is a Project whose terminals Belfry keeps together, so any paired Mac (or a local
client on the host) can open, reconnect to, arrange and end it, and nothing reruns a startup
command while anything of it runs. At most one run per Project id; one `RunStore` per server
process, shared by the device API and the local tier, so their requests are ordered per Project.
Needs `ServerCapability.projectsRuns` (`projects.runs`) in `ServerInfo.capabilities` (both
tiers); an older server answers the routes 404 with no `code`.

### Routes

The device API's routes; the local tier serves the same under `/v1/local`
(`/v1/local/runs`, `/v1/local/projects/{projectId}/run`, ...), for any local client, with the
writer named by `Belfry-Client`.

| Route | Body → answer |
|---|---|
| `GET /v1/runs` | → `RunList {runs: [RunSummary]}` |
| `GET /v1/projects/{projectId}/run` | → `RunStatus` |
| `POST /v1/projects/{projectId}/run` | `RunStartRequest` → `201 RunStartResponse` (started), `200` with `started: false` (a live run was there) |
| `DELETE /v1/projects/{projectId}/run?membersRevision=N[&run=ID]` | → `RunEndResponse` |
| `POST /v1/projects/{projectId}/run/members` | `RunMembersRequest {terminals: [id]}` → `RunStatus` |
| `PUT /v1/projects/{projectId}/run/arrangement` | `RunArrangementPut {arrangement, ifRevision, writeId}` → `RunArrangementResult {run, arrangementRevision}` |
| `POST /v1/projects/{projectId}/run/slots/{slot}/restart` | `RunRestartRequest {commandsHash?, commands?, requestID?, replaces?, client?, columns?, rows?}` → `RunStatus` |
| `DELETE /v1/projects/{projectId}/run/slots/{slot}` | → `RunStatus` (drops a slot that isn't running) |

Bodies are at most 6 × 64 KiB + 4 KiB and may nest at most 3 levels (the Project and the
arrangement are JSON strings in them).

**Project ids** (issue 0196) are UUIDs in any case: the server parses `{projectId}` as a UUID and
uses its lowercase form everywhere (`RunStatus.projectId`, `RunSummary.projectId`, the
`belfry.project` label, the stored runs), so `ABC...` and `abc...` name one run. Labels marking
a terminal for a Project (`belfry.project`, `batty.project`) match in either case
(`ProjectRuns.isLabelled`, `ProjectRuns.normalizedID`). Anything but a UUID is `400`.

**`RunStartRequest`:** `definition` (exactly one of `{"revision": N}`, the `belfry.projects`
document's revision the client read and showed, or `{"inline": "<Project JSON text>"}` in 0184's
format, checked by `BelfryProject`, whose `id` must be the route's), `commandsHash`, `commands`
(default true; false opens the shells without typing anything and needs no hash), `adopt`,
`adoptOnly` (issue 0244, below), `requestID` (issue 0239, see "Repeating a start"), `from` (`"arrangement"`), `client` (`CreateTerminalRequest.client` for its terminals), `columns`,
`rows`, and (issue 0196) `labels` (`{key: value}` on every terminal it creates), `slotLabels`
(`{slot: {key: value}}`, one slot's terminal, over `labels`; each must name a slot the start
makes), `tags` (on every terminal it creates) and `arrangement` (the run's first arrangement,
checked as a `PUT .../arrangement`'s, written with the run at revision 1, or the kept revision
plus 1 for `from: "arrangement"`; ignored when a live run is returned). Labels and tags are
checked as a create's, together with the run's three labels (at most 32 in all); a key starting
`belfry.` is refused `400`, so they can't change the run's own labels. A slot restart puts the
same labels and tags on its new terminal. Adopted and joined terminals keep their own. Batty sends
`batty.project` and `batty.slot` here, so an older Batty recognises the terminals.

**`RunStartResponse`:** `started`, `adopted`, `run` (`RunStatus`), `results` (one
`RunSlotResult {slot, status, terminal?, error?}` per terminal it created, in slot order; each
`terminal` is the `CreatedTerminal`, secrets included, as a create answers its creator).

**`RunStatus`:** `id` (the run's id, a new UUID per start), `projectId`, `state`,
`membersRevision`, `snapshot` (`RunSnapshotSummary {name, color?, icon?, folder, tabs, revision?}`:
the definition as it was at start), `slots` (in order), `connected` (`[RunConnection
{controlledBy, name, slots}]`: who controls its terminals now, from each running member's
`controller` and `controlledBy`), `lastConnectedAt` (with nobody connected, the latest
`lastControlledAt` of its members), `arrangement` (the client's JSON text, nil until written and
after an end), `arrangementRevision`, `startedAt`, `startedBy` (a `DocumentWriter` label),
`endedAt`. Each `RunSlot`: `slot`, `terminal`, `state` (`running`, `exited` with `exitCode`,
`lost`, `empty`), `title` (the terminal's description, else the name it was started with, else the
Tab's title, else its title), `controller`, `controlledBy`, `lastControlledAt`, `lastControlledBy`,
`creator`, `visible` (false for a terminal this device may not see: only `slot`, `state`,
`exitCode` and `command` are given), and `command` (issue 0196: the Tab's command from the run's
snapshot, for a caller with `controlOwn` only, so any Mac can show it before it sends a restart's
`commandsHash`; nil for a slot that isn't a Tab or has no command), and `folder` (issue 0254: the
folder a restart of the slot starts its terminal in, resolved as a restart resolves it: the Tab's
folder from the run's snapshot, else the folder the slot's terminal started in, else the
Project's; as the definition gives it, so it may begin with `~`; nil for a slot this device may
not see and from older servers, meaning unknown).

**`RunSummary`** (`GET /v1/runs`): `id`, `projectId`, `name`, `color`, `icon`, `state`, `members`
(`{total, running, exited, lost, empty}`), `membersRevision`, `arrangementRevision`, and (issue
0196) `connected` and `lastConnectedAt` as in its `RunStatus` (nil from older servers). Every kept
run is listed, live or not; a client shows "Running" for `running` and `ending`.

### `commandsHash`

`ProjectRuns.commandsHash` (BelfryProtocol) computes it; clients use the same function or this
definition. Lowercase hex SHA-256 of the UTF-8 text

```
belfry.commands/1\n
<bytes of slot>:<slot>\n<bytes of command>:<command>\n      (for each command that will run, in slot order)
```

with byte counts in decimal. Slots without a command are left out; no commands hash the first
line alone. For a start, the commands are each Tab's (`ProjectRuns.commandsHash(for: project)`);
for `from: "arrangement"`, each kept slot that is a Tab with a command, in the run's slot order;
for a restart, that slot's command alone (`commandsHash([(slot, command)])`). The server types
each command plus `\n` as the terminal's `input` (issue 0185), into a login shell, never in its
place. A start or restart that would type anything needs the hash: missing or different is
`conflict` with reason `commands`, so the client shows the commands and asks again.

### Start

In order, holding the Project's lock (two concurrent starts can't both create; the second gets
the first's run with `started: false`). So a start whose answer was lost (a dropped connection, a
timeout) may simply be sent again: it waits for the first, then returns its run with `started:
false` and runs nothing.

1. A live run (`running` or `ending`) is returned with `started: false`; nothing runs.
2. `from: "arrangement"` needs a `lost` run (else `conflict`, reason `notLost`).
3. The definition is resolved: `revision` must be the stored document's (else `conflict`, reason
   `changed`, with the current `revision`; a Project not stored is `changed` without one); `inline`
   must be a valid Project with the route's id (`400`).
4. Running terminals labelled for the Project (`belfry.project=<id>`, `batty.project=<id>`, or
   the previous run's `belfry.run`) with no live run: `conflict`, reason `running`, with their ids
   in `terminals`, unless the start says `adopt: true`.

   **Terminals being ended don't count** (issue 0253, `ServerCapability.projectsRunsStartSkipsEnding`,
   `projects.runs.startSkipsEnding`, both tiers). An end sends SIGHUP and its terminals can take a
   few seconds (SIGTERM, then SIGKILL) to exit. Steps 4 and 5 and `adoptOnly` leave out every
   terminal that an end (or `DELETE /v1/terminals/{id}`) has begun ending: a start never adopts
   one, `adoptOnly` with only those is `nothingToAdopt`, and a plain start starts the Project as
   if they had exited, while they finish exiting beside the new run (they keep the old run's
   labels, so nothing joins them to it). `POST .../run/members` refuses them too, `409 conflict`
   with reason `notRunning` and their ids in `terminals`, so a client that joins labelled running
   terminals can't put a dying one in the new run. A terminal that begins ending or exits while
   the start reads the terminals is never adopted: the start asks which are ending before and
   after it lists them and lists them again. The provider keeps the mark across an exec hand-off.
   An older server counts them as running until they exit.

   This only means no dying terminal is adopted or joined. The old programs still run for up to
   about 4 s: they can hold ports and lock files the new ones want, and they still count toward
   the terminal limit (`429`/`503`) until they exit.

   A run whose members were each ended one by one (`DELETE /v1/terminals/{id}`, not an End) is
   still the Project's live run: it reads `running` until they exit, so a start meanwhile answers
   `started: false` with that run. End the run (`DELETE .../run`) to start again at once.

   **`adoptOnly: true`** (issue 0244, `ServerCapability.projectsRunsAdoptOnly`,
   `projects.runs.adoptOnly`, both tiers) is checked after step 2 and before step 3: when none of
   the Project's terminals runs, the start is `409 conflict` with reason `nothingToAdopt` and
   creates nothing, whatever the definition (even a stale `revision`) and `commandsHash` say.
   Otherwise it adopts exactly as `adopt: true` does (steps 3 to 5; it needs a definition, and
   can't be combined with `from`). A live run is still returned with `started: false` (step 1).
   An older server ignores the field and goes on as without it, which can start the Project, so
   check the capability before relying on it.
5. **Adopt** (`adopt: true`, needs a definition): takes every one of those terminals and **never
   runs a command**. Each must be one the caller may control (`Caller.check(.control)` on the
   device API; on the local tier only another creator's `creatorOnly` process is refused), else
   `409 not_permitted` listing those it may not. A terminal keeps its `belfry.slot` (or
   `batty.slot`) as its slot when that is a valid slot (1 to 64 of A-Z a-z 0-9 - _, such as a Tab
   id) and free; when several share one, the oldest keeps it; the rest, terminals without a slot
   and those whose slot isn't valid (Batty 1.6.x's positions such as `0.1` aren't) get a new one
   (a UUID), in order of creation. Slots are the definition's Tabs
   in order (a Tab with no terminal is `empty` until restarted), then the others by creation. Each
   adopted terminal is labelled with the run (below).
6. Otherwise the hash is checked, and the terminals are made with `TerminalBatch.create` (16 per
   batch, one create-rate token per batch): per slot, `purpose: interactive`, `workingDirectory`
   the Project's `folder` plus the Tab's (`~` expands on the host), the Tab's title as
   `description`, `input` the command plus `\n` (unless `commands: false`), and the run's labels.
   Per-item failures come back in `results` and leave that slot `empty`; when none could be
   made, the start answers the first failure's status and body and keeps no run. A Project with
   no Tabs (or a lost run with no slots) has nothing to start: `400`. `from:
   "arrangement"` makes the lost run's slots, in order, named as last seen (the description in the
   old terminal's record), with the definition's commands (or the snapshot's when the start names
   none), and carries the arrangement and its revision into the new run.

**Labels.** Every member carries `belfry.run=<run id>`, `belfry.project=<project id>` and
`belfry.slot=<slot>`; the server sets them (adopted and joined terminals are relabelled; one with
no room for three more labels keeps its own).

### Repeating a start (issue 0239)

A start whose answer was lost can be repeated without starting a second run or typing anything
again, even when the first run has ended meanwhile. Needs `ServerCapability.projectsRunsStartOnce`
(`projects.runs.startOnce`), listed on both tiers wherever `projects.runs` is; an older server
ignores the field (a repeat then follows "Start" above: a live run comes back with `started:
false`, an ended one is started again), so check the capability before relying on it.

- **Field:** `requestID` (`String`, optional) on `RunStartRequest`, with a create's rules
  (`CreateRequestID`: 1 to 128 printable ASCII characters without spaces; a UUID fits). Anything
  else is `400 invalid_request`. Without it nothing changes.
- **Repeat:** a start carrying a `requestID` the same caller used within 10 minutes gets the first
  start's answer, the same status and body (`201` or `200` and the same `RunStartResponse`,
  `results` with their secrets included; but see the restart below: an answer read back from disk
  has no `terminal` in its `results`), and starts, adopts and types nothing. The body of a
  repeat isn't compared (another Project, another definition: the first answer stands), and the
  answer is the run as it was then, even after it ended: `GET .../run` says what it is now.
- **Caller:** as for creates, a device by its key hash, a local client by its `Belfry-Client`
  name; one caller's ids never meet another's. A repeat still needs `controlOwn`.
- **Starting:** a repeat while the first is still under way waits for it and gets its answer, a
  failure included.
- **Failures:** a start refused or failed before it created a terminal (`400`, `409` such as
  `commands` or `changed`, `429`, every terminal failing) is forgotten, so a repeat with the same
  id tries again. A start that created its terminals and then couldn't store the run (`500
  internal`, "the runs couldn't be saved") keeps that answer: a repeat gets the same `500` and
  starts nothing; read `GET /v1/terminals` (the `belfry.project` label) to find its terminals.
- **Bounds:** 10 minutes after the answer (`CreateRequestID.window`), at most 1024 per server
  (`CreateRequestID.maxRemembered`, oldest forgotten first), shared by both tiers. The id is never
  logged.
- **Restarts and hand-offs keep them.** The answers are written to `<data>/project-run-starts.json`
  (`RunStore.startsFileName`, beside `project-runs.json`; 0600, replaced atomically by rename) and
  read back at start; an exec hand-off also carries them in its state (`HostHandoffState.runStarts`,
  additive). Order: before a start creates any terminal it writes a `pending` entry naming its new
  run's id (when it can't, it answers `500` and creates nothing); then it creates the terminals and
  types their commands, stores the run, and writes its answer over the entry. So a server that
  stops at any point after a terminal may have been typed into finds the entry when it comes back:
  - its answer, when it was written: the repeat gets it, **without the terminals' secrets**: the
    file never holds a terminal secret, so each of its `results` keeps `slot`, `status` and
    `error` but leaves `terminal` out (the run's `slots` name the terminals; read them with `GET
    /v1/terminals/{id}`). A repeat answered in the same process or after a hand-off still carries
    `terminal` with its secrets. Treat a `201` result without `terminal` as "made; secrets not
    available". The file never holds the run's `arrangement` or a slot's `command` either (a
    command may hold a secret), so a repeat answered from disk has `run.arrangement` and every
    `run.slots[].command` nil; read `GET .../run` for them. In memory, for the 10-minute window,
    and after a hand-off the answer stays whole;
  - `pending` and the run was stored: the repeat gets that run as it is now, `201` with
    `started: true` and empty `results` (the terminals' secrets weren't kept);
  - `pending` and no run was stored (the server stopped while making the terminals): `409
    conflict` with reason `interrupted` (`RunRefusal.Reason.interrupted`). Nothing is started or
    typed; after a real restart the terminals it made are gone (after a hand-off they still run,
    labelled `belfry.project`, and a plain start without the id finds them: `conflict` `running`,
    adopt them). Start again with a new id when the user wants to.
- **Clocks:** within a process the window runs on the server's wall clock; across a restart the
  file's ages count from its `savedAt` by the wall clock (a clock set back counts as no time), and
  entries past their window are dropped from the file as it is read, at every write and at every
  End (`DELETE .../run`); a
  hand-off measures its own duration on the monotonic clock, as for creates (issue 0229).
- **A create that joins a run** (`belfry.run` label, single `POST /v1/terminals` on either tier,
  with a `requestID`): the terminal is made first and the run stored after. When storing fails
  the create answers `500` though its terminal runs; that create's answer is now remembered all the
  same, so a repeat with its `requestID` gets `201` and that terminal (with its secrets) and starts
  nothing. (Its slot in the run isn't stored; add it with `POST .../run/members`.)
- **Clients:** `BelfryClient.startRun` and `LocalTierClient.startRun` send the field as given. In
  process: `RunStore` keeps them (`exportStarts()`, `restoreStarts(_:elapsed:)`,
  `RememberedRunStart`).

### Repeating a slot restart (issue 0251)

A slot restart whose answer was lost can be retried without restarting the slot twice (which would
end nothing, but start a second terminal in the slot's place and type its command again). Two
fields on `RunRestartRequest`, each with its own capability, listed on both tiers wherever
`projects.runs` is; an older server ignores both and restarts the slot again, so check first.

- **`requestID`** (`projects.runs.restartOnce`, `ServerCapability.projectsRunsRestartOnce`): as a
  start's `requestID` above, with the same rules, caller, window (10 minutes), bound (1024, shared
  with starts) and failures: a repeat by the same caller gets the first restart's answer (the
  same `RunStatus`, as it was then) and starts and types nothing; a repeat while the first is under
  way waits for it; a restart refused before it created its terminal (`commands`, `slotRunning`,
  `notRunning`, `404`, a failed create) is forgotten; one that created its terminal and couldn't
  store the run keeps its `500`. Restart ids are kept apart from start ids: the same id on a start
  and on a restart names two requests. They are written to the same file,
  `<data>/project-run-starts.json`, under `restarts` (an older server ignores that key), with a
  `pending` entry (naming the slot) written before the terminal is created, and an exec hand-off
  carries them (`HostHandoffState.runStarts.restarts`, additive). A `RunStatus` holds no terminal
  secret; an answer read back from disk is the whole answer except its `arrangement` and each
  slot's `command`, which the file never holds (nil; read `GET .../run`). A repeat of a restart that was
  `pending` when the server stopped is `409 conflict` with reason `interrupted` and starts nothing:
  read the run (`GET .../run`) to see whether the slot holds a new terminal before asking again.
- **`replaces`** (`projects.runs.restartReplaces`, `ServerCapability.projectsRunsRestartReplaces`):
  the terminal id the client read in the slot and means to replace (either case). When the slot's
  terminal is another one, or the slot has none, the restart is `409 conflict` with reason
  `slotMoved` (`RunRefusal.Reason.slotMoved`) and starts nothing; it is checked after the run's
  state and before the slot's. An empty `replaces` (`""`) says the client read the slot `empty`:
  when the slot has a terminal now (running or not), `slotMoved` and nothing starts; when it is
  still empty, the restart goes on. Same capability (servers before it answered `""` with `400`).
  Without a lost answer to worry about it also stops a restart the client confirmed against an
  older slot.
- **Clients:** `BelfryClient.restartRunSlot` and `LocalTierClient.restartRunSlot` send the request
  as given; `RunRestartRequest(commandsHash:commands:requestID:replaces:)` defaults the new
  fields to nil. In process: `RunStore.restart(_:slot:_:for:)`, `exportRestarts()` (a hand-off),
  `restoreStarts(_:elapsed:)` (takes both), `RememberedRunStart.slot` and `.restarted`.

### Membership, slots and states

- **Joining.** A Tab added later joins by being created with the `belfry.run=<run id>` label
  (`POST /v1/terminals`, the batch, or the local tier's create with the provider's shell): it
  takes its `belfry.slot` when that slot is free, else a new one, and gets the other labels. A
  create naming a run that isn't running (unknown, ending, ended by an end or because every
  member exited, or `lost`) is refused `conflict`, reason `notRunning` (issue 0221); one that loses the race with an end is ended and refused the same way. A
  terminal started without the label (an older Batty) joins with `POST .../run/members`: running,
  labelled for the Project, visible and controllable by the caller (`404`, `conflict` with
  `terminals`, `409 not_permitted` with `terminals`); it keeps its slot when free. A terminal
  being ended (issue 0253) isn't running: `conflict`, reason `notRunning`, with it in `terminals`.
- **`membersRevision`** starts at 1 and goes up whenever a member joins or leaves: a join, a
  restart (the slot's terminal changes) or a removed slot. Exiting doesn't change it.
- **Slot states** are read live from the provider and its records: `running`, `exited` (with
  `exitCode` when known), `lost`, `empty` (no terminal). A terminal the server no longer lists
  and has no record of reads `exited` when the run saw it exit or the server saw it during this
  start (it ended and was forgotten or its record was cleaned up), and `lost` only otherwise: it
  vanished with no exit recorded, as after a restart without a hand-off (issue 0196). Exits the
  run sees are kept in it, so they outlast the terminal and its record.
- **Restart** (`POST .../slots/{slot}/restart`, `controlOwn`) starts an `exited`, `lost` or
  `empty` slot of a running run again, under the approval rule for that slot's command (from the
  snapshot), in its Tab's folder (or where its terminal started), named as before. `conflict`
  `slotRunning` for a running slot, `notRunning` when the run isn't running, `slotMoved` when
  `replaces` isn't the slot's terminal; `requestID` makes it safe to repeat (see "Repeating a slot
  restart"). `RunSlot.folder` says which folder that is (issue 0254). `client`, `columns` and
  `rows` (issue 0254, `projects.runs.restartSize`, `ServerCapability.projectsRunsRestartSize`,
  listed on both tiers wherever `projects.runs` is) go to the new terminal as a start's do: the
  terminal is created at that size (default 80 by 24; out-of-range sizes are clamped by the
  provider, as for a start) and `client` is its `CreateTerminalRequest.client`, checked as a
  create's (`400` when malformed). An older server
  ignores them and starts the terminal at 80 by 24. A restart repeated by `requestID` answers the
  first restart's `RunStatus` whatever size the repeat names.
- **Remove** (`DELETE .../slots/{slot}`) drops a slot that isn't running (`slotRunning` otherwise).

### States

```
            start / adopt
  (none) ─────────────────▶ running ──── DELETE: ending ──▶ ended   (nothing remains)
                              │  ▲                 │
     every member exited ─────┤  └── some remain ──┘          start ─▶ running (fresh run)
                              ▼
                            ended
     restart without hand-off: members gone ─▶ lost ── start (fresh, or from: arrangement) ─▶ running
```

- `running`: the run is active and a member runs. `ending`: an end is under way; it takes no
  members. `ended`: ended, or every member exited (Batty's "the last program ends"); the next
  start begins a fresh run. `lost`: a member was lost (the server restarted without a hand-off)
  and none runs; slots, snapshot and arrangement are kept for `from: "arrangement"`. A hand-off
  keeps the run running: runs are on disk and the terminals are adopted. A run left `ending` by
  a server that stopped during an end is settled before the next request: `ended` when none of its
  members runs, else `running` again (issue 0196).
- A live run is `running` or `ending`; a start returns it instead of starting.

### Arrangement

`PUT .../run/arrangement` with `{arrangement, ifRevision, writeId}`: the arrangement is a JSON
string the client defines (Panes, splits, sizes, Tab order and names), at most 64 KiB
(`ProjectRuns.maxArrangementBytes`, else `429 limit_reached`), nesting at most 32 levels and one
JSON value (else `400`). As 0182's writes: `ifRevision` is the revision last read (0 before the
first write); a stale one changes nothing and is `conflict`, reason `arrangement`, with the
current `revision`; a write whose `writeId` equals the last write's answers that result again
without writing (only the last id is kept). Allowed for any local client, and for a device with
`controlOwn` that may control at least one running member. Refused `notRunning` once the run has
ended. Kept while the run is `lost`; discarded by an end.

### End

`DELETE .../run?membersRevision=N` (`controlOwn`): `N` must be the run's `membersRevision`, else
`conflict`, reason `members`, with the current one, so a client asks again when a Tab joined
after the confirmation was shown. **`run=ID`** (issue 0252, `ServerCapability.projectsRunsEndNamesRun`,
`projects.runs.endNamesRun`, both tiers) names the run the client means to end, its `RunStatus.id` (either case):
`membersRevision` starts at 1 in every run, so without it an End confirmed for one run could end
the next run of the same Project. When the Project's run (live or not) is another one, the end is
`409 conflict`, reason `otherRun`, and ends nothing now. It means the run named is over, or no
longer the Project's: another run is there. An End repeated after a lost answer that gets
`otherRun` most likely went through the first time (the Project was started again since), so it
is not "nothing ended" for the run the user confirmed. It is checked before the run's state and
`membersRevision`, after visibility (a run the caller can't see is still `404`). An empty `run=`
is `400`. Without `run` an end behaves as before; an older server ignores the item and ends
whichever run is live, so check the capability before relying on it. Then the run is `ending` (no joins), and each running member the
caller may end is ended (`Caller.check(.terminate)`: its own with `controlOwn`, others' with
`controlOthers`, another creator's `creatorOnly` never; the local tier may end any). Terminals
carrying the run's label that slipped in are ended too. `RunEndResponse {state, membersRevision,
results: [{slot, terminal, outcome: ended|refused|notRunning, error?}], remaining: [slot]}` (a
member that vanished during the end, as when it exited and was forgotten, is `notRunning`, issue
0220):
when anything remains the run is `running` again and `remaining` lists it; only when nothing
remains is it `ended` (arrangement discarded). Ending a run that is `ended` or `lost` answers
`ended` and marks it so.

### Permissions and visibility

- Start, end, arrangement, members, restart and remove need `controlOwn` (`409 not_permitted`).
- Acting on other creators' members needs `controlOthers` (0016); `creatorOnly` members stay
  their creator's.
- **Visibility:** a device with `controlOwn` sees every run in `GET /v1/runs` and its status, even
  when it can see none of its members, because the definition is shared (its slots then have
  `visible: false`). A device without `controlOwn` sees a run when it can see a member
  (`Caller.canSee`); otherwise `404`.

### Errors

Refusals are `RunRefusal`, an `ErrorBody` with `reason`, `revision` and `terminals`:

| Status, `code` | `reason` | When |
|---|---|---|
| 400 `invalid_request` | | a bad body, id (not a UUID), definition, hash format, `writeId`, start labels or tags (or a `belfry.` key), or a Project with no Tabs |
| 404 `not_found` | | no run of that Project, no such slot, a hidden terminal |
| 409 `not_permitted` | | no `controlOwn`; adopting or adding terminals the caller may not control (`terminals`) |
| 409 `conflict` | `running` | the Project's terminals run without a run (`terminals`) |
| 409 `conflict` | `nothingToAdopt` | an `adoptOnly` start found none of the Project's terminals running; nothing started |
| 409 `conflict` | `interrupted` | a repeated `requestID` whose first start (or slot restart) was cut off by a server restart after it may have made terminals; nothing started |
| 409 `conflict` | `changed` | the stored definition's revision isn't the one named (`revision`) |
| 409 `conflict` | `commands` | `commandsHash` is missing or doesn't match |
| 409 `conflict` | `members` | a stale `membersRevision` (`revision`) |
| 409 `conflict` | `otherRun` | an end's `run` isn't the Project's run (the run named is over; another is there); this request ended nothing |
| 409 `conflict` | `arrangement` | a stale arrangement `ifRevision` (`revision`) |
| 409 `conflict` | `notRunning` | the run isn't running (members, restart, a labelled create), or has ended (arrangement) |
| 409 `conflict` | `notLost` | `from: "arrangement"` without a lost run |
| 409 `conflict` | `slotRunning` | restarting or removing a running slot |
| 409 `conflict` | `slotMoved` | a restart's `replaces` isn't the slot's terminal (or the slot has none); nothing started |
| 429 `limit_reached` | | an arrangement over 64 KiB; 256 runs kept, all live |
| 429 / 503 | | the create rate or a terminal limit refused the start's first batch (`BelfryLimitRefusal`) |

### Storage

`<data>/project-runs.json` (`RunStore.fileName`), `{"version": 1, "runs": [...]}`, 0600 in a 0700
folder, replaced atomically after every change, nesting checked before decoding, read at start.
Each run keeps its id, Project id, the snapshot (name, look, folder, Tabs with their commands),
its slots (slot, terminal id, folder, name), phase, `membersRevision`, arrangement and its
revision and last `writeId`, the start's own labels and tags, and the exits it has seen. At most
256 runs (`ProjectRuns.maxRuns`); a new one drops the oldest that has ended (by an end or because
every member exited), else the oldest `lost` one; with all 256 live it is `429`. A file that can't be read is moved aside (`project-runs.unreadable-<time>.json`)
and logged, and the store starts empty. Logs name Project and run ids, counts and outcomes; never
commands, names, folders or arrangements. Remembered starts (issue 0239) and slot restarts
(issue 0251) are in `<data>/project-run-starts.json` beside it (see "Repeating a start"); one that
can't be read is logged and ignored.

### Events

**None in this version: poll `GET /v1/runs`** (one request for every run) while a list is open,
and `GET .../run` for an open Project. A run's state also changes when its terminals exit, which
the store learns only by reading the provider, so a pushed `runs/1` service would need to watch
every terminal; it is left for later.

### Standalone remote terminals

- **`lastControlledBy`** (`TerminalInfo`, `TerminalRecord`): who last controlled the terminal, in
  `controlledBy`'s form (`{"type":"device","deviceName","keyHash"}` or `{"type":"local","client"}`).
  Set when a controller detaches (a hand-off included), kept while another controls it, written
  to records and carried across hand-offs, so a `lost` terminal still says who had it. Nil when
  none ever has, for the server's own user, and from older servers. Additive.
- **The `reattach` tag** is a client convention; Belfry stores the tag and never interprets it. A
  client that wants a standalone remote Tab restored sets the tag `reattach` and its `client`
  name; at launch it lists `GET /v1/terminals?tag=reattach&client=batty` that it may control and
  reconnects those whose `lastControlledBy` is itself, offering the others instead (with
  `ifUncontrolled=1` so two clients can't both take control). Disconnecting keeps the tag;
  closing the Tab on purpose removes it. A terminal in a run is restored through the run.

### Clients

`BelfryClient`: `runs()`, `run(_:)`, `startRun(_:_:)`, `endRun(_:membersRevision:run:)` (`run` optional),
`addRunMembers(_:terminals:)`, `putRunArrangement(_:_:)`, `restartRunSlot(_:slot:_:)`,
`removeRunSlot(_:slot:)`; refusals throw `RunRefusal`, limit refusals `BelfryClientError.limit`.
`LocalTierClient` has the same (defaults throw `LocalTierError.unsupported("projects.runs")`);
`UnixSocketLocalTierClient` implements them. In process: `RunStore` (BelfryServer) with
`RunCaller.device(Caller)` or `.local(ClientIdentity)`; `BelfryServer(runs:)`,
`BelfryLocalServer(runs:)` (defaults to the API's), `LocalTier(runs:)`, `BelfryHost.runs`.

**On the Batty side:** check `projects.runs`. Open: `startRun` with the definition and the hash
of the commands you showed; `started: false` is a reconnect (attach to each slot's terminal,
never type anything). On `conflict` `running`, offer to adopt (`adopt: true`, which runs nothing;
with `projects.runs.adoptOnly`, send `adoptOnly: true` too, and on `nothingToAdopt` the
terminals ended meanwhile: start again as a plain open). With `projects.runs.startOnce`, send a new
`requestID` with each start the user asks for and the same one when you repeat it after a lost
answer; on `interrupted`, read the run and the Project's terminals before asking again.
Restart a Tab with the slot's terminal id as `replaces` (`projects.runs.restartReplaces`) and a
new `requestID` per Restart the user asks for, the same one on a retry (`projects.runs.restartOnce`);
`slotMoved` means the slot already holds another terminal: read the run and attach to it.
On `commands` or `changed`, read the Project again and ask. Poll `runs()` for the Running list.
Write the arrangement with `ifRevision` and a fresh `writeId` per change; on `arrangement`, read
the run, apply your change to its arrangement and write again. End with the `membersRevision`
the confirmation showed and, with `projects.runs.endNamesRun`, that run's id as `run`; on
`otherRun` the run you named is over and another run is there now (the Project was started again):
this request ended nothing of it, and if it repeated an End whose answer was lost, that End went
through. Show the new run and ask before ending it.
With `projects.runs.startSkipsEnding`, a start right after an end leaves out the terminals still
exiting, so no dying terminal is adopted; the old programs can still hold ports and lock files for
up to about 4 s and count toward the terminal limit, so a new program may fail to bind until they
exit. Members ended one by one keep the run `running` until they exit; End the run instead. Add Tabs by creating them with the `belfry.run` and `belfry.slot` labels.
After a host restart (`lost`), Start Again is `from: "arrangement"`.

## Agent processes

Built and tested (issue 0010), from `../Batty/docs/design/agent-ptys-agora-belfry.md` and
`docs/agent-cli.md`. Belfry stays agent-agnostic: it stores and relays these fields and never
interprets output, screens or the status body.

- **Labels:** `[String: String]` set at create, read in `TerminalInfo`, filtered with
  `?label=k=v`. Keys `[a-z0-9._-]` 1 to 64 bytes, values up to 256 bytes, at most 32
  (`TerminalLabels`). Updated only on the local tier, with the control secret.
- **Client and tags:** see "Clients and tags" below (issue 0109).
- **Description:** see "Descriptions" below (issue 0110).
- **`kind`:** `terminal` or `pipe`. Providers that can't host pipes refuse at create with
  `conflict` (409); `ShellProvider` does. Pipe hosting itself, and how pipe output carries its
  stdout/stderr tag, come later as added frame kinds.
- **`controllerPolicy: creatorOnly`:** only the creator may attach as controller (and so send
  input or resize); everyone else, Batty and the browser included, observes. A device creator is
  recognised by its pin; a local creator by its client name plus the control secret. A creator's
  controller attach always takes control, demoting the current controller as usual. Ending a
  process is not gated on the local tier: the server's user may end any process. A paired
  device with `controlOthers` (issue 0016) still can't attach as controller to, tag, describe
  or `DELETE` another creator's `creatorOnly` process; it observes it like any terminal it sees.
- **`attention`** `{ level: none|question|approval|review, reason }` (reason one line, at most
  256 bytes) and opaque **`status`** `{ schema, body }` (schema 1 to 64 bytes, body up to 16 KiB,
  usually JSON, never parsed). Read in `TerminalInfo` and `status` frames; posted only on the
  local tier, never by a stream frame.
- **Per-process secrets:** the provider generates a control and a status secret per process
  (`ProcessSecrets.generate()`, 32 random bytes, base64url). They go to the creator only, in the
  create response's `secrets { control, status }`, and never appear in `TerminalInfo`, frames or
  logs (`ProcessSecret`'s description is redacted). The process gets `BELFRY_TERMINAL_ID` and the
  secrets named in `exportSecrets` in its environment: `BELFRY_STATUS_SECRET` by default,
  `BELFRY_CONTROL_SECRET` only when asked (`BelfryEnvironment`). The control secret allows input,
  signals, labels and controller attach on a `creatorOnly` process, and everything the status
  secret allows; the status secret allows attention and status for that one process. Compared in
  constant time; a refusal (`409 not permitted: this needs the process's <scope> secret`) never
  says which secret was wrong. On the local tier a secret travels in the `Belfry-Secret` header
  (`BelfryHeaders.secret`), never a query string. Same-user processes can read each other's
  environment, so secrets stop mistakes and confused agents, not malware running as the user.
- **Server API for the local tier:** `ProcessAccess(provider:)` checks and applies:
  `setAttention(_:_:secret:)`, `setStatus(_:_:secret:)`, `updateLabels(_:set:remove:secret:)`,
  `checkControl(_:by:secret:)` (for input and signals), `authorize(_:secret:needs:)`.
  `BelfryServer.serveStream(..., secret:)` runs `checkControl` on controller attach.
- **Provider seam changes:** `create` returns `CreatedTerminal` (reads through to its
  `TerminalInfo` with `created.id` etc.); new `annotate(_:_:)` (`TerminalAnnotation`: `.labels`,
  `.attention`, `.status`; the provider sends `metadata` / `status` frames) and
  `secrets(for:)`; `TerminalAttachment.statusReport` (default nil; return
  `info.statusReportIfSet`); answer `sequencedInput` with `inputAck` once written; `ClientIdentity`
  gains `localClient`, `creator`, `isCreator(of:)` and `.local(_:)`; `PTYProviderError` gains
  `invalidRequest` (400).
- **Restore:** `restoreComplete` (local tier) reaps only unclaimed processes whose creator is the
  caller's own local client, so a Batty relaunch never kills kolo's processes.
- **Parent** (issue 0208): `TerminalInfo.parent` (and `TerminalRecord.parent`) is the id of the
  terminal a `LocalCreateRequest.asParent` create came from; nil for every other terminal and from
  older servers. Fixed for the terminal's life: listed in `GET /v1/terminals` on both APIs, kept
  after the parent ends, in records, and across hand-offs.

## Clients and tags (issue 0109)

Which app created a terminal, and plain-string tags any app can attach, so terminals from Batty,
Batty Beta and Agora on one Mac (one paired device) can be told apart, grouped and acted on.

- **`client`** (`TerminalInfo.client`, `String?`): the creating app's name. A device sends it in
  `CreateTerminalRequest.client` on each create (`batty`, `agora`; the local client name rules:
  `[a-z0-9._-]`, 1 to 64 bytes, else `400`). On the local tier it is the caller's `Belfry-Client`
  name, whatever the body says. Self-declared, like a local client's name: a label for grouping,
  never a credential; permissions still follow `creator`. Nil when a device sent none, and from
  older servers. `TerminalCreator`'s cases are unchanged. Fixed at create: no route changes it,
  and terminal records keep it.
- **Recognising your own terminals** (to offer reconnecting): `creator` is your own device key
  (`.device` keyHash) or your own local client name (`.local`), and `client` is your own name or
  nil (terminals from before 0109). The key is the identity; `client` only separates apps that
  share one key. A terminal with no controller has `controller` and `controlledBy` nil.
- **`tags`** (`TerminalInfo.tags`, `[String]`, unique and sorted): each `[a-z0-9._-]`, 1 to 64
  bytes (the label key rules; use `.` to namespace, e.g. `agent.claude`), at most 32
  (`TerminalTags`). Set at create (`CreateTerminalRequest.tags`, `LocalCreateRequest.tags`;
  repeats are dropped) and changed with `PATCH .../tags` `{"add": [...], "remove": [...]}`
  (`TerminalTagsRequest`; removes, then adds; both optional), answered with the full set
  (`TerminalTagsResponse {tags}`). Empty from older servers. Separate from labels, which are
  unchanged.
- **Who may change tags:** whoever may control the terminal. Device API: the creating device with
  `controlOwn` (`Caller.check(.control)`): `409` for another device's or this Mac's terminal,
  `404` for one it may not see. Local tier: any local client, except that a `creatorOnly` process
  needs its creator with the control secret (`ProcessAccess.checkControl`, as for signals).
- **Observers** get the new set in a `metadata` frame (`TerminalMetadata.tags`), sent only when
  the set changed.
- **Filters:** `GET /v1/terminals?tag=a&tag=b&client=agora` on both the device API and the local
  tier (`TerminalFilter`), ANDed with each other and with `label` filters.
- **Records:** `TerminalRecord.client` and `.tags`, so an ended or lost terminal keeps them.
- **Support check:** `ServerCapability.terminalTags` (`"terminals.tags"`) and `terminalClient`
  (`"terminals.client"`) in `ServerInfo.capabilities`. A server without them ignores the create
  fields and the filters and answers the PATCH `404`.
- **Clients:** `BelfryClient.create(CreateTerminalRequest(..., client: "batty", tags: [...]))`,
  `terminals(labels:tags:client:)` (the old `terminals(labels:)` call still compiles),
  `updateTags(_:add:remove:) -> [String]`; `LocalTierClient.terminals(_: TerminalFilter)` and
  `updateTags(_:_:secret:)` (BelfryCLIKit).
- **Web UI:** groups the list by `client`, else the device name, else the local creator, else
  "this Mac"; shows tags as chips; filters by tag; **End all** per group and for the chosen tag,
  after one confirm, using the existing per-terminal `DELETE`.

## Descriptions (issue 0110)

Free text saying what a terminal is for, so a reconnect list can name terminals that were never
shown in an app (agent terminals, say). `title` stays what the shell sets.

- **`description`** (`TerminalInfo.description`, `String?`): 1 to 256 bytes of UTF-8, one line,
  no control characters (Unicode `Cc`, which covers tab, CR, LF, ESC, DEL and C1) and no U+2028
  or U+2029 (`TerminalDescription`); anything else is `400` with the reason. Nil when none was
  given, and from older servers.
- **At create:** `CreateTerminalRequest.description`; on the local tier
  `LocalCreateRequest.description` on the wire, `terminalDescription` in Swift (that type's own
  `description` is its redacted log text). Older servers ignore it.
- **Change or clear:** `PATCH /v1/terminals/{id}/description` (device API) or
  `PATCH /v1/local/terminals/{id}/description` (local tier) with `{"description": "..."}` or
  `{"description": null}` (`TerminalDescriptionRequest`; the key is required, so `{}` is `400`
  and never clears). Answer `200 {"description": "..." | null}` (`TerminalDescriptionResponse`).
  The same permission as tags: device API, the creating device with `controlOwn` (`409` for
  another device's or this Mac's terminal, `404` for one it may not see or that doesn't exist);
  local tier, any local client, with the creator and control secret on `creatorOnly`.
- **Running terminals only:** an ended terminal answers `409 terminal <id> has exited`, as
  signals and attaches do. (The tags PATCH still accepts ended terminals.)
- **Observers** get a `metadata` frame only when the value changed: `{"description": "..."}` when
  set, `{"descriptionCleared": true}` when cleared. Neither key means unchanged.
  `TerminalMetadata.descriptionChange` reads it as `.set(String)`, `.cleared` or nil.
- **Records and hand-off:** `TerminalRecord.description` keeps the last value through exit and
  `lost`; a hand-off carries it in the handed-off `TerminalInfo`.
- **Support check:** `ServerCapability.terminalDescription` (`"terminals.description"`). A server
  without it ignores the create field and answers the PATCH `404`.
- **Clients:** `BelfryClient.updateDescription(_:to:) -> String?`;
  `LocalTierClient.updateDescription(_:to:secret:)` (BelfryCLIKit).
- **Web UI:** the list shows the description as the row's name when set (the title otherwise, and
  as the tooltip).

## Local tier (built, issue 0011)

BattyHost will speak Belfry's protocol locally over a Unix socket in place of HostProtocol v1,
and BattyGateway runs `BelfryServer` (TLS/TCP) with a `PTYProvider` that is a client of it. No
trusted-header proxy. Operations only the local, same-user Batty app may use live in a separate
local tier, served only on the Unix listener (0700 folder, peer uid must equal the server's), and
never routed on TCP:

| HostProtocol v1 | Belfry |
|---|---|
| hello / helloAck | `GET /v1/info` (+ local: helper PID) |
| listSessions | `GET /v1/terminals`; local adds `clientMetadata`, `bufferedBytes` |
| create with SpawnSpec (path, argv, env, cwd, pixels), client-chosen id, clientMetadata | local: `POST /v1/local/terminals` with the full spawn spec, id and metadata. Public `POST /v1/terminals` keeps only cwd/command/grid; the server builds the environment |
| attach / snapshot / attached | `/v1/stream` replay, `replayEnd`, `geometry` (SIGWINCH to the foreground group on attach is provider behaviour) |
| detach | close the stream |
| input / output | `input` / `output` frames |
| resize with pixels | `resize(TerminalGrid)` (public) |
| setMetadata (opaque blob) | local: `PUT /v1/local/terminals/{id}/metadata` |
| exited(status, runtimeMilliseconds) | `exited(code, runtimeMilliseconds)` frame (public) |
| kill(signal) | local: `POST /v1/local/terminals/{id}/signal`; remote has only `DELETE` |
| close (HUP, TERM, KILL escalation, reap) | `DELETE /v1/terminals/{id}` (provider escalates) |
| forget | `POST /v1/terminals/{id}/forget` (public, owner-scoped) |
| restoreComplete(claimed) | local: `POST /v1/local/restore-complete`; reaps only unclaimed terminals whose `creator` is the caller's local client |
| title/cwd changes | `metadata` frame (public) |
| heartbeat | WebSocket ping/pong (server keepalive, 20 s + 10 s) |
| shutdown | local only, host-specific |
| error | `ErrorBody` / `error` frame |

Local spawn rules (for kolo as well as Batty): argv, env and cwd are used verbatim, with nothing
added. argv can be long (kolo passes a Seatbelt profile inline), so the local create body limit is
1 MiB (macOS `ARG_MAX` for argv plus env), not the public 64 KiB. Belfry never logs argv or env
and never returns env. `TerminalInfo.command` is a display string the creator supplies (for
example `claude`), never the argv, so observers don't see sandbox profiles or paths.

### As built

`BelfryLocalServer(configuration:provider:)` (BelfryServer) serves it:
`Configuration(socketPath:info:streamKeepalive:)`, `run(onListening:until:)` like `BelfryServer`.

- **Socket and folder.** The socket's folder is created with mode 0700 when missing; an existing
  one must be a real folder (not a link) owned by the server's user with mode exactly 0700, or
  `run` throws `BelfryLocalServerError.unsafeFolder`. `BelfryLocalServer.prepareFolder(_:)` does
  the same check up front. A stale socket left by a crashed server is replaced; anything else at
  the path (a live server, a file, a link) throws `.socketInUse`. Stopping removes the socket.
- **Who may call.** Every request and stream upgrade is refused (409, `not permitted`) unless the
  connection's kernel peer credentials (`ConnectionInfo.peerCredentials`) have the server's uid.
  There is no way to admit another uid.
- **Headers.** `Belfry-Client` (required, 1-64 of `A-Z a-z 0-9 - _ .`, else 400) names the caller:
  it is `ClientIdentity.local(name)`, the creator recorded on processes it starts, and what
  `creatorOnly` and restore check. `Belfry-Secret` carries a per-process secret. Never a query.
- **Routes** (errors as `ErrorBody`: 404 unknown process, 409 refused, 400 invalid, 413 too large):

| Route | Body → answer | Rule |
|---|---|---|
| `GET /v1/info` | → `ServerInfo` | |
| `GET /v1/terminals[?label=k=v...][&tag=name...][&client=name]` | → `[TerminalInfo]` (every process; never secrets) | |
| `GET /v1/terminals/{id}/output?...` | → `TerminalOutput` or raw bytes (see "Output reads") | every process |
| `GET /v1/terminals/{id}/requests` | → `ClientRequestState` (issue 0214, see "Client kinds") | every process; no secret |
| `POST /v1/terminals` | `CreateTerminalRequest` → `201 CreatedTerminal` | the provider's shell, as the caller |
| `POST /v1/terminals/batch` | `BatchCreateTerminalsRequest` (≤ 512 KiB) → `201 BatchCreateTerminalsResponse` | as `POST /v1/terminals`, 1-16 items for one create-rate token; see "Batch create" |
| `DELETE /v1/terminals/{id}` | → 204 | anyone (ending is never gated) |
| `POST /v1/terminals/{id}/forget` | → 204, 409 while running | |
| `POST /v1/local/terminals` | `LocalCreateRequest` (≤ 1 MiB) → `201 CreatedTerminal` | verbatim argv/env/cwd, client-chosen `id`, `clientMetadata`; with `asParent`, see below; `requestID`, see "Repeating a create" |
| `POST /v1/local/terminals/{id}/signal` | `LocalSignalRequest` → 204 | control secret on `creatorOnly` |
| `PUT /v1/local/terminals/{id}/attention` | `TerminalAttention` → 204 | status or control secret |
| `PUT /v1/local/terminals/{id}/status` | `LocalStatusRequest` → 204 | status or control secret |
| `POST /v1/local/terminals/{id}/open` | `OpenLinkRequest` `{url}` → `OpenLinkResponse` | status or control secret; running processes only; see "Client requests" |
| `POST /v1/local/terminals/{id}/request` | `ClientKindRequest` `{kind, body, wait?}` → 200 at once, then `ClientKindResponse` when it ends (close-delimited) | status or control secret, from a process in the terminal (409 `not_in_terminal`); see "Client kinds" |
| `GET /v1/local/terminals/{id}/controller` | → `ClientControllerInfo` | status or control secret |
| `PATCH /v1/local/terminals/{id}/labels` | `LocalLabelsRequest` → `LocalLabelsResponse` | control secret |
| `PATCH /v1/local/terminals/{id}/tags` | `TerminalTagsRequest` → `TerminalTagsResponse` | anyone; creator and control secret on `creatorOnly` |
| `PATCH /v1/local/terminals/{id}/description` | `TerminalDescriptionRequest` → `TerminalDescriptionResponse` | as tags; running processes only (409 once ended) |
| `GET`/`PUT /v1/local/terminals/{id}/metadata` | `LocalMetadataRequest` (≤ 64 KiB) | the creator (by client name) |
| `GET /v1/local/usage` | → `TerminalUsage` for the caller's `Belfry-Client` name | |
| `/v1/local/runs`, `/v1/local/projects/{id}/run[...]` | as the device API's | any local client; see "Running Projects" |
| `POST /v1/local/restore-complete` | `LocalRestoreCompleteRequest` → `LocalRestoreCompleteResponse` | ends only the caller's own unclaimed running processes |
| `GET /v1/local/status` | → `BelfryStatusReport` (404 when the server keeps none) | version, variant, pid, uptime, ports, key-pin prefix and full server `key.keyHash` (the pairing `serverKeyHash`, optional: older servers omit it), terminal counts, limits, paired devices, account binding; no secrets |
| `GET /v1/stream?terminal=&role=` | WebSocket, frames as on TCP | controller attach on `creatorOnly` needs the creator and control secret |

  Bodies other than local create are limited to 64 KiB. A refused stream gets an `error` frame
  (`no terminal <id>`, or the reason) and close 1008 before any replay.
- **Create as the parent's device** (issue 0208, `ServerCapability.localCreateAsParent`,
  `local.createAsParent`, listed in the local tier's `GET /v1/info` when the provider is a
  `LocalPTYProvider`). A `LocalCreateRequest` with `asParent: true` (omitted otherwise) and the
  caller's own terminal's status or control secret in `Belfry-Secret` is created as the device
  that created that terminal. The parent is the terminal the secret belongs to (compared in
  constant time; without a matching secret, 409 `not permitted: an as-parent create needs its terminal's status or control secret`, which never says which was
  wrong). The caller must be part of it, as for `request` (409 `not_in_terminal`); it must be
  running (409 `terminal <id> has exited`) and its `creator` a `.device` (409 `terminal <id> wasn't
  created by a paired device, so there is no device to create as`): never a terminal that quietly
  becomes local. The parent's device is its creator, not whoever controls it now. The new terminal
  has `creator` = that device, `client` = the caller's `Belfry-Client` name, which may not be
  `batty` or the parent's own `client` (400; the one exception is `belfry`, the CLI's default
  name, which may repeat its parent's, issue 0223), none of the parent's labels, and `parent` = the
  parent's id. It counts toward that device's limits and create rate (the limiter key
  `device:<keyHash>`), not the local client's. An older server ignores `asParent` and makes a
  local terminal, so a client checks the capability first; `belfry create --as-parent` does and
  fails without it. Trust: any process inside a device's terminal can create terminals as that
  device, which it can already approximate by typing into its own shell.
- **Logging.** Never argv, env, secrets, pairing PINs, tokens or terminal input/output.
  `LocalCreateRequest`'s descriptions are redacted. See "Logging" under belfry-host.
- **Provider.** Verbatim spawn, signals and metadata need `LocalPTYProvider`: `createLocal`,
  `signal`, `clientMetadata(for:)`, `setClientMetadata(_:_:)`. `ShellProvider` adopts it: argv as
  given (`argv[0]` without a slash is found on the request env's `PATH`, else 400 `program not
  found`), exactly the request's env plus `BELFRY_TERMINAL_ID` and the exported secrets, cwd as
  given (400 when missing), a client-chosen id (1-64 of `A-Z a-z 0-9 - _`; 409 when taken),
  `displayName` as title and command. A provider without it answers those routes with 409.
- **Client.** `UnixSocketLocalTierClient` (BelfryCLIKit) is the reference client: it refuses a
  socket whose folder isn't the user's or is writable by others, and checks each connection's
  server uid before sending a request, so a secret never reaches another user's server.
- **`belfry-host`** serves the local tier on `<data>/run/belfry.sock` (`--socket` to move it) next
  to the web UI, sets `BELFRY_SOCKET` in every shell it starts, and puts the folder holding
  `belfry-host` on their `PATH` when `belfry` is there (the install script copies both), with
  `BROWSER` naming that CLI (issue 0168, see "Client requests").

**What Batty changes** to adopt it: BattyHost (or whatever owns PTYs) runs `BelfryLocalServer`
with its provider adopting `LocalPTYProvider` (the four methods above), on a socket in a 0700
folder of its own; its clients send `Belfry-Client: batty`; restore calls
`POST /v1/local/restore-complete` with the ids it reclaimed; kolo sets `BELFRY_CLIENT=kolo` and
`BELFRY_SOCKET` and needs its Seatbelt profile to allow the socket path. Bump Belfry (it brings
the PhotonHTTP 0.0.3 pin). The TLS `BelfryServer` and its wire are unchanged.

## Processes: pinning a pid to its start time (issue 0083)

`processes/1` `process` (`ProcessesService`, `ProcessParams`) follows a terminal's foreground
process, a pid or a name. A `pid` target may carry the start time of the process the client means:

```json
{"target": {"pid": 4242}, "startedAt": "2026-12-10T09:15:02Z", "interval": 1}
```

- `startedAt` is optional and only for a `pid` target; with a `terminal` or `name` target the open
  (and any request on it) is refused `badParams`. Without it nothing changes: the pid's current
  process is followed, and a pid with no process is refused `notFound`.
- With it, the subscription always opens. If the pid has a process of the server's user whose
  start time matches, it runs as usual (and later reuse of the pid is `exited`, as before). If the
  pid has no process, another user's process, or one with another start time, the first snapshot
  is already `exited`, `pid` set and no `process`, and it stays `exited`. There is no separate
  refusal: "the process I pinned is gone" is the same answer whether it went before or after the
  open, so a client handles one state.
- **Precision:** start times match when equal to the whole second (`ProcessesService.startTimesMatch`:
  seconds since 1970, rounded down). BelfryJSON sends dates as ISO 8601 without fractional seconds,
  which drops the microseconds the macOS reader has, so a `startedAt` the server sent matches its
  process after the round trip. Send back exactly the value you received.
- **Client flow (Batty #0880):** when a Process Status Pane is pinned to a pid, store `pid` and
  `startedAt` from the `list` row (`ProcessListRow.startedAt`) or the `process` snapshot
  (`ProcessDetail.startedAt`). After a relaunch, subscribe with both and treat `exited` as "that
  process is gone"; no more comparing names. A server older than this ignores `startedAt` and
  follows whatever has the pid, so also treat a `running` snapshot whose `process.startedAt`
  fails `startTimesMatch` with the stored value as gone.

## Logs: paging back with `until` (issue 0085)

`logs/1` `show` (`LogsService`, `LogShowParams`) answers the newest at most `limit` (default and
most 2,000) records of a window, oldest first, with the older matching ones counted in `dropped`.
The window starts at `since`; `until` (optional) ends it, exclusive:

```json
{"query": {"macos": {"predicate": "process == \"app\""}}, "since": "2026-12-10T07:30:00.000000Z",
 "until": "2026-12-10T07:45:00.000000Z", "limit": 2000, "level": "info"}
```

- `until` is a `LogTime`, ISO 8601 on the wire like `since` (any zone; microsecond precision, the
  server sends `2026-12-10T07:45:00.000000Z`). Omitted when nil; params without it decode as
  before and read up to now.
- `until` must be later than `since`: `until <= since` is refused `badParams`
  (`"until must be later than since"`) before anything runs.
- The window is exactly `[since, until)`: records at or after `until` are never answered and are
  not counted in `dropped` (they are outside the window, like records before `since`). `log`
  takes whole seconds, so the server runs `log show --start @<since, rounded down> --end @<until,
  rounded up>` and cuts both edges to the microsecond itself. (`log show --end @N` reads records
  before second N; whether one at exactly N is included doesn't matter, since the server drops it.)
- The caps are unchanged: 2,000 records, 1 MiB of record JSON, 32 MiB of `log` output (else
  `limit` / `showTooLarge`), 10 s (else `timedOut`), 2 at once per server (`showBusy`).
- **Support check:** a server that honours `until` lists `ServerCapability.logsShowUntil`
  (`"logs.showUntil"`) in `ServerInfo.capabilities` (`GET /v1/info`), right after `logs/1+macos`,
  and only when it serves `logs/1` (`info.offers(ServerCapability.logsShowUntil)`). It has no `/`,
  so `dataCapabilities` skips it, and it is not in the data connection's `hello`, which lists data
  services only and is unchanged; the device's permission to use `logs/1` is still read from
  `hello`. An older server ignores `until` and answers the newest records up to now.
- **Client flow (Batty #0906, "Load Earlier Records"):** check `logs.showUntil` first; without it,
  don't offer the action (an older server would answer the newest records again). With it, page
  back in windows: the first `show` is `[now - 15 min, now)` (or omit `until`); each "Load Earlier"
  asks `[previous since - 15 min, previous since)`, so windows tile with no gap or overlap. If a
  window answers `dropped > 0`, the records left out are older ones inside it: page back with
  `until` = the oldest record's `time` (keeping the same `since`, or a narrower window) to reach
  them. Records that share that exact microsecond are not repeated by `[since, oldest)`; a client
  that must not lose one can re-ask `[since, oldest + 1 µs)` and dedupe. On `showTooLarge` or
  `timedOut`, halve the window.

## Git: asking for a rescan (issue 0090)

A `git/1` `status` subscription (`GitService`) takes a `rescan` request (`GitService.Request.rescan`)
with no params; it answers `{}` at once:

```swift
_ = try await subscription.request(DataRequest(name: GitService.Request.rescan))
```

- It asks the producer following the subscription's path to scan now: a status scan once the path
  is in a repository, or the toplevel lookup again while it isn't (so `notARepository` and a
  lookup that failed `gitUnavailable`, `timedOut` or `failed` are retried too).
- The limits are unchanged: the scan starts no sooner than max(`minimumScanSpacingSeconds`, twice
  the last scan) after the last one started, waits out a debounce already under way, and takes one
  of the server's `maxConcurrentScans` slots. A rescan while a scan is running makes one more run
  after it. Several rescans before the run starts make one run.
- The result arrives as a normal `GitStatusUpdate`, and is sent even when it equals the last
  state (a plain watcher-driven scan that finds nothing new sends nothing). Every subscription
  sharing that repository's monitor gets it; the hub's one-snapshot-a-second pacing still
  applies. There is no `loading` update in between.
- On a protected path the subscription didn't `touch`, it fails `needsPermissionOnServer`, as
  `diff` does; reopen with `touch` instead.
- **Support check:** a server that has it lists `ServerCapability.gitRescan` (`"git.rescan"`) in
  `ServerInfo.capabilities`, right after `git/1`, and only when it serves `git/1`
  (`info.offers(ServerCapability.gitRescan)`). It is not in the data connection's `hello`. An
  older server answers `rescan` with `unknownRequest`.
- **Client flow (Batty #0933):** offer Try Again (after `scanFailed`: `timedOut`, `failed`,
  `gitUnavailable`) and Refresh Now for a server only when it offers `git.rescan`, and send
  `rescan` on the open subscription; keep showing the current state until the next update. Without
  the capability, keep hiding them (or close and reopen the subscription).

## Files and Git: where the server already has access (issue 0273)

A macOS server that lists `ServerCapability.pathsJudgesAccess` (`"paths.judgesAccess"`, right after
`files/1`) remembers the guarded places it has read in, so macOS's permission question is needed
once per place, not once per project.

- **The promise:** without `touch`, `files/1` `stat` and `list` and `git/1` `status` on any path
  (`/Volumes` and the home folders included, also through symlinks and `..`) don't raise a privacy
  prompt. When the server can't tell, `list` and `diff` fail `needsPermissionOnServer`, `stat`
  answers `accessUnknown: true`, and `status` answers `scanFailed` with both.
- **A place** is one mounted volume, or Desktop, Documents or Downloads. It is remembered after a
  successful `list` or Git scan there, and works for `files/1` and `git/1` alike. A `stat` alone
  doesn't count. iCloud Drive and `Library/CloudStorage` always need `touch`.
- **It is forgotten** when the volume is unmounted or replaced by another, when macOS refuses a
  read there, and when the server stops. A hand-off between released builds keeps it.
- **Full Disk Access** covers every place but the cloud folders, with no `touch` at all. The
  server only tests for it on macOS 26; on 15 and 27 the test isn't confirmed to be silent, so
  there each place needs one `touch` per server start.
- **Known gap:** if someone resets the permission (`tccutil reset`) while the server runs, one
  request in a remembered place can prompt.
- **Batty changes:** when `info.offers(ServerCapability.pathsJudgesAccess)`, skip
  `ProtectedServerPath.mayPrompt` (`RemoteGitStatusSource.begin()`, `ServerFolderSuggestions`),
  send the request without `touch`, and show "Folder Needs Permission" only for the answers above.
  Its button still sends `touch: true`. After that succeeds, retry the other projects showing the
  screen for this server, without `touch`. Without the capability, or while the list isn't known,
  keep the check.

## Host: CPU temperature and fans (issue 0091)

`host/1` snapshots (`HostSnapshot`) carry the CPU temperature and fans in `thermal`, beside
`state`, in the `thermal.sensors` group (`HostService.Group.thermalSensors`):

```json
"thermal": {"state": "nominal", "cpuTemperatureCelsius": 48.5, "fanCount": 1, "fanRPM": 2566}
```

- `cpuTemperatureCelsius` (`Double?`): the hottest CPU die sensor, rounded to a tenth.
- `fanCount` (`Int?`): the host's fans; `0` on a fanless Mac (a MacBook Air) is a reading, not a
  gap.
- `fanRPM` (`Double?`): the fastest fan, in whole RPM (a JSON integer on the wire); absent with no
  fans. An idle Apple silicon fan may read 0.
- Each is left out when it can't be read, never sent as 0: a virtual machine reads none, a Mac
  whose SMC won't open sends the temperature without fans. An older server sends only `state`, and
  an older client ignores the new fields.
- **macOS:** in-process and unprivileged, nothing spawns (ported from Batty's `SMCThermalReader`,
  `HIDThermalReader` and `CPUTemperatureAggregation`). The temperature is the max over the Apple
  silicon IOHID die sensors (`PMU tdie*`, `pACC`/`eACC MTR Temp Sensor*`), falling back to the
  first SMC key that answers (`Tp*`, `Te05`, `Tf*` on Apple silicon, `TC0*` on Intel). Fans are
  SMC `FNum` and the fastest `F<n>Ac`. About 30 ms a read on an M4 Pro, mostly IOHID.
- **Linux:** `HwmonThermalReader` reads `/sys/class/hwmon` (temperature from `coretemp`,
  `k10temp`, `zenpower` or `cpu_thermal`; every `fan*_input`), but there is no Linux `host/1`
  reader to put it in yet, so a Linux server sends none of these.
- **Support check:** a server that reads them lists `ServerCapability.hostThermalSensors`
  (`"host.thermalSensors"`) in `ServerInfo.capabilities`, right after `host/1`, and
  `thermal.sensors` in the subscription's `opened.groups`. Like the other `host/1` groups it is
  listed whenever the server has the reader (every macOS belfry-host), not only when this machine's
  sensors answer, so a snapshot can still lack the fields (a VM).
- **Client flow (Batty #0934):** show the CPU temperature and fan tiles for a server when it offers
  `host.thermalSensors` (or `opened.groups` has `thermal.sensors`); fill them from each snapshot and
  show them as unavailable when a field is absent, as the local view does in a VM. Without the
  capability, keep hiding them.

## Processes: the working directory (issue 0092)

`processes/1` `process` snapshots carry the followed process's current folder in
`process.workingDirectory` (`ProcessDetail.workingDirectory`), in the `workingDirectory` group
(`ProcessesService.Group.workingDirectory`):

```json
"process": {"pid": 4242, "name": "node", "startedAt": "2026-12-10T09:15:02Z",
            "memoryMetric": "physFootprint", "workingDirectory": "/Users/me/src/app"}
```

- `workingDirectory` (`String?`) is read every tick, for every target (`terminal`, `pid`,
  `name`), so a process that changes folder shows the new one on the next snapshot. It is the
  kernel's resolved path: `/private/tmp`, not `/tmp`, and no symlinks.
- It is left out when it can't be read: the process is gone or a zombie, or the read failed. An
  `exited` or `waiting` snapshot keeps the last reading, folder included, like the other fields.
- **Permissions:** the same as the command line. `processes/1` is offered only to controlOwn
  devices (observers get host aggregates and no process data), and only the server user's
  processes are read: another user's process is still `{runState: permissionDenied, pid}` with no
  folder. The path is never logged.
- **macOS:** `proc_pidinfo(PROC_PIDVNODEPATHINFO)`, the same read as a terminal's `metadata`
  folder (`ForegroundProcess.workingDirectory(of:)`). It asks the kernel for the path it holds and
  never touches the folder, so a folder in ~/Documents or ~/Desktop reports its path without a
  privacy prompt on the server.
- **Linux:** `ForegroundProcess.workingDirectory(of:)` already reads `readlink /proc/<pid>/cwd`
  (a deleted folder reads as absent), but there is no Linux `ProcessReader` yet, so a Linux server
  serves no `processes/1` at all.
- **Support check:** a server that reads it lists `ServerCapability.processesWorkingDirectory`
  (`"processes.workingDirectory"`) in `ServerInfo.capabilities`, right after `processes/1`, and
  `workingDirectory` in a `process` subscription's `opened.groups`. With the capability, an absent
  field means "couldn't read it"; without it, the server predates the field.
- **Client flow (Batty #0935):** show the folder in Process Status for a server when it offers
  `processes.workingDirectory`, from each snapshot; show it as unavailable when the field is
  absent. Without the capability, hide the row.

## Volumes: storage (issue 0172)

`volumes/1`, topic `volumes` (`VolumesService`), sends the server's mounted volumes and their space.
`VolumesParams {interval?}` is 5 to 60 seconds, 10 by default. Every snapshot is a whole
`VolumesSnapshot`:

```json
{"sampledAt": "2026-12-27T18:00:00Z", "volumes": [
  {"id": "6DE2948A-...", "name": "Macintosh HD", "mountPath": "/", "fileSystem": "apfs",
   "kind": "internal", "bus": "appleFabric", "isRoot": true, "isEjectable": false,
   "isRemovable": false, "isReadOnly": false, "totalBytes": 994662584320,
   "availableBytes": 109028868096, "importantAvailableBytes": 114011683792,
   "purgeableBytes": 4982815696, "containerID": "AC03C60A-...", "state": "ok"},
  {"id": "09d2564e...", "name": "Media", "mountPath": "/Volumes/Media", "fileSystem": "smbfs",
   "kind": "network", "isRoot": false, "isEjectable": false, "isRemovable": false,
   "isReadOnly": false, "totalBytes": 10000796725248, "availableBytes": 5365760000000,
   "server": "nas", "state": "notResponding"}]}
```

- **Order and ids.** The root is first, then by mount path. `id` and `containerID` are opaque; `id`
  is unique in a snapshot and stays the same between snapshots. Volumes with the same `containerID`
  share their space, so count it once.
- **When.** At each subscription's own interval, and about a second after a mount or unmount to
  every subscription that isn't paused.
- **Sizes.** `availableBytes` is what a user other than root can write. On APFS both sizes are the
  container's. There is no used size: it is total less available. `totalBytes` 0 means never
  measured.
- **`importantAvailableBytes`, `purgeableBytes`:** macOS, `internal` volumes only, and left out when
  the system gives no value, or 0 beside free space. `purgeableBytes` is the first less
  `availableBytes`, never below 0.
- **`kind`** is `internal`, `external`, `diskImage` or `network`; treat an unknown one as
  `external`. **`bus`** is `usb`, `thunderbolt`, `pci`, `appleFabric`, `sata`, `sdCard` or `virtual`
  (`VolumeBus`), and absent when unknown.
- **`state`** is `ok` or `notResponding`; treat an unknown one as `notResponding`. A volume that
  hasn't answered in 2 s, or can't be read, is `notResponding` with the last sizes known. It holds
  up that snapshot for at most those 2 s and later ones not at all, since it isn't asked again until
  the first call returns.
- **`server`** (network volumes) is the host name or address alone, never a user, port or share;
  absent when it can't be told.
- **Left out:** on macOS what Finder hides (`MNT_DONTBROWSE`), `devfs` and `autofs`; on Linux kernel
  file systems, snaps and further mounts of a device already listed.
- **Groups** in `opened.groups`: `volumes.important`, `volumes.purgeable`, `volumes.container` (macOS
  servers; a Linux server lists none).
- **Permissions:** the same as `host/1`. Observers see volume names and mount paths. Neither is ever
  logged.
- **Privacy prompts:** the server never opens, lists or reads anything on a volume: it uses the mount
  table, DiskArbitration and `statfs`, and the important-use capacity on internal volumes only.
- **Support check:** `volumes/1` in `ServerInfo.capabilities` or `hello`.
- Nothing says "nearly full": the thresholds are the client's.

## Permission prompts on the server's screen (issue 0278)

`prompts/1`, topic `prompts` (`PromptsService`), no params, sends the permission prompts macOS shows on
the server's screen now. It only reports: nothing answers a prompt. A `PromptsSnapshot` is sent at the
start and whenever it changes, at most once a second:

```json
{"asOf": "2026-12-28T20:15:05Z", "watcher": "running", "prompts": [
  {"id": "p-3f9c2a7be41d", "kind": "folder", "permission": "kTCCServiceSystemPolicyDesktopFolder",
   "firstSeenAt": "2026-12-28T20:15:04Z", "origin": "thisServer", "source": "terminal",
   "terminalID": "e97d0d60cdda", "programName": "ls"}]}
```

- **`prompts`:** the oldest first, at most 32; `omitted` counts the rest. `id` is the same for as long
  as the prompt is open, also when the detector or the server restarts, and is never used again.
- **Cleared:** a prompt missing from a snapshot is gone only when `PromptsSnapshot.missingMeansCleared`:
  `watcher` is `running`, `complete` isn't false and nothing is omitted. Otherwise keep it. New prompts
  count in every snapshot. `complete` is false when the detector can't check everything, for example
  behind a locked screen.
- **`reason`** (`PromptWatchReason`), when the detector gives one: `screen-locked`,
  `cannot-list-windows`, `session-not-in-front` (another user or the login window is on the screen) or
  `login-window`. Absent means unknown: on macOS 26 a lock alone isn't reported.
- **`confidence`** of a prompt (`PromptConfidence`): `certain`, or `possible` when it can also be an
  ordinary alert. Absent means unknown.
- **`watcher`:** `running`, `off` (the server's switch), `notInstalled` or `failed`. The first snapshot
  waits up to 5 s for the detector's first list.
- **`origin`:** `thisServer`, `otherBelfry`, `batty`, `otherApp` or `unknown` (`PromptOrigin.notKnown`).
  The server decides it, from process ids with their start times and from who signed the program, never
  from a name.
- **`source`,** only with `thisServer`: `terminal`, `server` (its own work, such as `git`), or absent when
  it can't tell. **`terminalID`** only when proven and when this device may see the terminal.
- **`programName`, `appName`** (the latter with `otherApp`, or with `unknown` when
  only a name is known, as for local network) are other programs' text: one line, at
  most 128 bytes. Show them as plain text. `appNameVerified` isn't sent yet; absent means not verified.
- **`kind`** is a `PromptKind`; **`permission`** is macOS's own name for it, when known. Accept new values.
- **Not sent, and never logged:** paths, arguments, window titles, keychain item names.
- **Permissions:** `controlOwn`. macOS servers only. **Support check:** `prompts/1` in
  `ServerInfo.capabilities` or `hello`; it is listed while switched off too.
- **On the server:** off by default. Belfry.app's Settings or `belfry prompts on` turns it on, by a
  person only. It needs `promptwatch` in `/opt/homebrew/bin` or `/usr/local/bin`, which runs while a
  device is subscribed and for 5 minutes after.
- **Tests:** `belfry test-server --prompt-events FILE` (docs/agent-cli.md) needs no prompt and no
  `promptwatch`.

## Limits

Built and tested (issue 0020; agreed with Batty, its `docs/design/belfry-terminals-ux.md` Revision 3).
Every create through `BelfryServer`, `BelfryLocalServer` and the browser UI goes through a
`TerminalLimiter`, so agents creating remote terminals can't run a server out of resources.

- **Creator.** Limits are per creator: a paired device (its TLS key) on the TLS API, a
  `Belfry-Client` name on the local tier, and the owner's browser (`.local("browser")`) in the web
  UI. On a server bound to its owner (account binding) there is one owner, so the server-wide limit
  is the account's; there is no third counter.
- **Active terminals** (running only; ended ones never count): 64 per creator (32 before issue
  0171; the server's user can change it, see "Changing running terminals per creator"), 128 on the
  server (every running terminal the provider lists, whoever made it, Batty's local tabs included).
- **Purpose.** `CreateTerminalRequest.purpose` / `LocalCreateRequest.purpose`: `interactive` or
  `agent` (`TerminalPurpose`). Omitted, it is `interactive` on the TLS API and in the browser (which
  always creates `interactive`), and `agent` on the local tier. A value Belfry doesn't know decodes as
  `agent` (fail-safe). Agents have a sub-limit of 16 inside the creator's 64: an agent create is
  refused at 16 running agents or when the 64 are full; an interactive one only at 64, so agents
  never block a person. Shown as `TerminalInfo.purpose` (missing decodes as `interactive`). It is
  client-asserted: Belfry can't verify it, so it is a budget, not a security boundary.
- **Create rate:** a token bucket per creator, 6 per minute with a burst of 3, and one for the whole
  server, 30 per minute with a burst of 10. A create spends one token from each, only once the
  active limits pass; refused creates spend none. Tokens are not refunded when the provider fails.
  A batch create (`POST /v1/terminals/batch`, issue 0185) of up to 16 is **one** create: it spends
  one token from each bucket, when its first item passes the active limits. The active,
  agent and server limits still apply to each item, counted after the items before it; see
  "Batch create".
- **Project Tabs are `interactive`.** A client that opens a person's shells (a Project's Tabs, the
  future `belfry project open`) sends `purpose: interactive` on each create or batch item, so the
  agent cap of 16 doesn't apply; on the local tier an omitted purpose is `agent`.
- **Observers:** at most 8 per terminal (the controller doesn't count). A further observer attach
  is refused like other stream refusals: one `error("terminal <id> already has 8 observers")`
  frame, then close 1008 (the 409 class). Controller attaches are never refused by it. The provider
  checks the cap in the same step as the attach (issue 0154), on every transport, so concurrent
  observer requests for the last slot get exactly one attachment and the rest the refusal above.
  A controller that takes over a terminal already at the cap doesn't demote the old controller: that
  stream gets a last `error("control taken; the terminal has no room for another observer")` frame
  (`BelfryCloseReason.displaced`) and closes 4004 (`BelfryCloseCode.displaced`, issue 0166). With room, the old controller is demoted with
  `.role(.observer)` as before. Treat `displaced` like losing control: don't reconnect on your own.
  A provider implements `PTYProvider.attach(_:role:ifUncontrolled:maxObservers:for:)` to do this;
  the default checks a snapshot first, which concurrent requests can get past, and demotes as before.
  `ShellProvider` implements it, and remote terminals (belfry-host, Belfry.app) go through it. Batty
  today is only a Belfry client (its one `PTYProvider` is a test double), so it has nothing to
  implement; a provider that serves its own PTYs through `BelfryServer` (the gateway design in
  docs/plan.md, "Local transport") must implement it. Clients, Batty included, handle `displaced`.
- **Refusals** (never 403), JSON bodies (`BelfryLimitRefusal`):
  - `429 {"error":"terminal limit reached","limit":N,"active":N,"scope":"device"|"agent"|"server","usage":{...}}`
  - `429 {"error":"create rate limit","retryAfterSeconds":N,"usage":{...}}` with `Retry-After: N`
  - `503 {"error":"server at capacity"}`: the provider's own hard ceiling. `ShellProvider`'s
    `maxTerminals` (now 128, was 64) throws `BelfryLimitRefusal.atCapacity`; a Batty provider
    should throw the same when BattyHost is full.
  Other 429s (too many pairing attempts) and 503s (account keys never fetched) keep their old bodies.
- **Usage** (`TerminalUsage`): `{active, activeLimit, agentActive, agentLimit, createsRemaining,
  refillSeconds, server: {active, limit}}`. Per calling creator plus the server-wide total, never
  per process: an agent can't see what each other process on its Mac used, only its creator's
  totals. `createsRemaining` is the smaller of the creator's and the server's buckets;
  `refillSeconds` is the time to the creator's next token (0 when full). It is in
  `GET /v1/device` (`DeviceInfo.usage`), in `CreatedTerminal.usage` (after this create), in every
  429 body, and on the local tier at `GET /v1/local/usage` (per `Belfry-Client`). Older servers
  send none (nil).
- **Ended records (issue 0241).** An ended terminal keeps the output a running one does
  (`ServerInfo.outputKeptBytes`, 4 MiB by default), until it is forgotten or evicted, so a build
  that ends while the client's Mac sleeps can still be read in full. `ShellProvider` keeps at most
  256 ended records and 256 MiB of ended scrollback in all (`EndedTerminalRetention`: fixed in the
  build, not a `limits.json` setting). Past 256 records the oldest ended are evicted. Past 256 MiB
  the oldest ended are first cut to their last 64 KiB (`scrollbackBytes`; a `since` into the cut
  part comes back `truncated`), and only when that is not enough is the oldest evicted. At the
  defaults 64 ended terminals keep all 4 MiB, and 256 fit at 64 KiB or more each. Eviction is
  forgetting: it leaves the list, lookups and `forget` answer 404 (treat as forgotten).
  `EndedTerminalRetention` (BelfryServer) has the defaults and `cuts(_:)` (cut, then evict) for
  other providers (`evictions(_:)` evicts without cutting); BattyHost should do the same. Ended
  records live in memory: one survives a restart only through a hand-off (see "Output kept").
- **Server API.** `TerminalLimits(activePerCreator: 64, agentPerCreator: 16, activeServer: 128,
  createRate: .init(perMinute: 6, burst: 3), serverCreateRate: .init(perMinute: 30, burst: 10),
  maxObservers: 8)` in `BelfryServer.Configuration.limits`, `BelfryLocalServer.Configuration.limits`
  and `BelfryWebServer.Configuration.limits`. Each server makes its own `TerminalLimiter`; pass
  `limiter:` to share one (one server-wide bucket across servers) or to inject a clock
  (`TerminalLimiter(limits:now:)`). `LocalTier(provider:limiter:)` applies it to in-process callers
  too (`create`, `usage(for:)`). Creates through one limiter run one at a time, so concurrent
  creates can't overshoot. A provider should record `purpose` from the request (`ShellProvider`
  does); the limiter also remembers what it created, so counts hold if a provider doesn't.
- **Client.** `BelfryClientError.limit(BelfryLimitRefusal)`: `.terminalLimit(limit:active:scope:usage:)`,
  `.rateLimited(retryAfterSeconds:usage:)`, `.atCapacity`. The `belfry` CLI reports them as
  refusals (`terminal limit reached (agent: 16 of 16)`, `create rate limit; retry in 7 s`), and the
  web UI shows the reason when "New terminal" is refused.

### Changing running terminals per creator (issue 0171)

The server's user can change `activePerCreator` without a new build; nothing else in
`TerminalLimits` changes.

| Route | Body → answer |
|---|---|
| `GET /v1/local/limits` | → `LocalTerminalLimits {activePerCreator, activePerCreatorDefault, activePerCreatorMin, activePerCreatorMax, agentPerCreator, activeServer}`. Not an admin route |
| `PUT /v1/local/limits` | `LocalTerminalLimitsRequest {activePerCreator?}` → `LocalTerminalLimits`; an admin route (who may call: as in "Pairing and devices from the local tier"). `400 invalid_request` outside `1...activeServer`; nil changes nothing |

- **Applies at once.** `TerminalLimiter.setActivePerCreator(_:save:)` changes the limiter every
  server of the host shares (`limits` is no longer a stored `let`, but still a nonisolated read).
  Lowering it never ends running terminals; creates over it are refused with the usual 429
  (`scope: device`). `TerminalUsage.activeLimit` and the status report's
  `limits.activePerCreator` show the new value.
- **Kept.** belfry-host writes the change to `limits.json` (0600) in its data folder before it
  applies (`BelfryLocalServer.Configuration.saveLimits`; a failed write changes nothing and answers
  500), and reads it at every start, an exec hand-off included. Only a value other than the
  default is stored, so a later build's default reaches a server never changed. An unreadable file
  or a value out of bounds is logged and the default used.
- **Who changes it.** `belfry limits per-device <N|default>` (macOS and Linux) and Belfry.app
  Settings › Limits (its admin client). `belfry limits` shows the values to anyone.
- **Older hosts** answer both routes 404; `UnixSocketLocalTierClient` throws
  `LocalTierError.unsupported("/v1/local/limits")` and Settings shows the value read-only, as
  before.

### Data connections per device (issue 0199)

A device may hold `DataLimits.connectionsPerDevice` (2) `/v1/connect` connections at once, room for
a reconnect overlapping the old one. One more is never refused for the count: the server closes
the device's **oldest** data connection (most likely one the network cut, which keeps counting
until the keepalive ends it, about 30 s) with **1013** and `BelfryCloseReason.replacedByNewerConnection`
(`"replaced by a newer data connection from this device"`), and serves the new one. Other
devices' connections are untouched. During a hand-off a new connection is still refused with 1013
`.serverRestarting`. Before 0199 the new connection was refused with 1008 (`"this device already
has 2 data connections"`), which clients treat as final. A client that keeps more connections open
than the limit on purpose will see them replace each other; keep to one per server.

The 1008 reasons a data connection closes with are pinned (`BelfryCloseReason`) and unchanged:
`.notPaired` (`"not permitted: this device is not paired"`, on connecting or when a frame finds
the device gone), `.notIdentified` (`"not permitted: the server can't identify this device"`),
`.deviceUnpaired` (`"device unpaired"`), `.ownerChanged` (`"account owner changed"`) and
`.ownerRemoved` (`"account owner removed"`).

### Data connection limit refusals (issue 0076)

On a `/v1/connect` data connection a limit refuses an open (`refused{DataError}`, thrown as
`BelfryDataError.refused`) or fails a request (`response{error: DataError}`, thrown as
`BelfryDataError.requestFailed`) with `code: limit`. `DataError.reason: String?` tells them apart;
switch on it, not on `message`, which is for people and may be reworded. It's optional: older
servers leave it out, and a value the client doesn't know arrives unchanged as a string. The values
are pinned as `DataErrorReason` constants (BelfryProtocol):

| `reason` | Refuses | When |
|---|---|---|
| `perDevice` | an open | the device already has as many subscriptions to the service as it may (logs/1: 2) |
| `perHost` | an open | the server already runs as many distinct sources of the service as it may (logs/1: 4 distinct queries); subscribing to one already running is still allowed |
| `showBusy` | a request | the server already runs 2 logs/1 `show` (history) requests |
| `showTooLarge` | a request | the `log show` output since `since` (to `until`) is over 32 MiB; ask with a later `since`, an earlier `until` or a narrower query |
| `operationBudget` | an open or a request | the device spent its open/request budget (`DataLimits.operationsBurst`, refilled at `operationsPerMinute`); the message says when to try again |
| `perConnectionSubscriptions` | an open | the connection has `DataLimits.subscriptionsPerConnection` subscriptions |
| `perConnectionRequests` | a request | the connection has 8 requests in flight |
| `readsBusy` | a request | files/1 is still waiting on as many reads as it runs at once |

`code` stays `limit` and the messages are unchanged. The field is generic on `DataError`, so other
codes may set a reason later; treat an unknown or missing reason as the plain code.

## belfry-host (issue 0023)

belfry-host (and Belfry.app's agent, 0026) serves the same paired-device API as BattyGateway, so
a Batty client connects to a Mac mini with the same `BelfryClient` / `BelfryPINPairing` code.

- One `ShellProvider` (real login shells) behind three front ends: the browser UI (loopback,
  behind Tailscale Serve), the local tier (Unix socket, the `belfry` CLI) and the TLS API. They
  share one `TerminalLimiter`, so limits are per host: a terminal an agent creates through the
  local tier counts toward the API's server-wide usage (`/v1/device` `usage.server`) and limit.
- The API is mutual TLS on **every interface**, port **7622** (prod) / **7632** (beta). Tailscale
  Serve can't front it (it would end TLS and the client certificate), so peers reach the port
  directly: over the tailnet at the Mac's MagicDNS name or 100.x address, or on the LAN at its
  Bonjour host. Trust is the `KeyPin` only, as everywhere.
- Device key: `FileDeviceKeyStore(.preferSecureEnclave)` at `<data>/device.key`; paired devices:
  `FilePairedDeviceStore` at `<data>/paired-devices.json`; optional account binding
  (`--oidc-issuer` and `--oidc-audience`, off by default) keeps its owner in `<data>/account.json`.
  `ServerInfo.serverVersion` is `belfry-host`, `name` the Mac's computer name.
- Advertised as `_belfry._tcp` on the API port with TXT `variant` once the API listens
  (`--no-advertise` to skip; `--api-off` serves no API).
- Since issue 0096 these are the built-in **instances** `prod` and `beta` (`BelfryInstance`,
  docs/agent-cli.md "Instances"): one belfry-host serves any instance with `--instance <tag>`,
  each with its own data folder and so its own `KeyPin`; Bonjour TXT carries `instance=<tag>`
  beside `variant`. The table below is unchanged for prod and beta. The executables'
  `BelfryVariant` still names them and picks the default instance:

  | | prod (`belfry-host`, `belfry`) | beta (`belfry-host-beta`, `belfry-beta`; issue 0028) |
  |---|---|---|
  | Web UI, loopback / tailnet | 7621 / 7620 | 7631 / 7630 |
  | TLS API | 7622 | 7632 |
  | Data | `~/Library/Application Support/Belfry/` (until 0026 migrates it) | `~/Library/Application Support/co.sstools.Belfry.beta/` |
  | Socket | `<data>/run/belfry.sock` | same, in its own data folder |
  | TXT `variant`, log subsystem | `prod`, `co.sstools.Belfry` | `beta`, `co.sstools.Belfry.beta` |

- Pairing: the host's user opens the window and reads the PIN on the server Mac, with
  `belfry pair` (`belfry-beta pair`) in any terminal on that Mac, a Belfry browser shell included,
  or Belfry.app's Pair a Device window (issue 0024; see "Pairing and devices from the local
  tier"). `belfry-host --pair` still opens a window at startup and prints the PIN on its own
  stdout when run in a terminal. The client side: `BelfryPINPairing.start(baseURL:
  https://<mini>:7622, identity:, deviceName:)`, `submit(pin:)` with the PIN the user types, keep
  `serverPin`, then `BelfryClient(baseURL:serverPin:identity:)` (see "Pairing").

### Pairing and devices from the local tier (issue 0024)

`BelfryLocalServer(configuration:provider:limiter:api:)` serves these routes over the `api`
server's `PairingCoordinator` and device store (`BelfryLocalAdmin`, BelfryProtocol):

| Route | Body → answer |
|---|---|
| `GET /v1/local/pairing[?wait=1&known=...]` | → `LocalPairingState` (open, expiresAt, and `pin`: the PIN pairing under way with device name, key hash, PIN, tries and PINs left). With `wait` and `known` = `LocalPairingState.waitKnown`, answers once the window closes, a PIN is issued or replaced, a try fails or the pairing ends, or after 30 s |
| `POST /v1/local/pairing/open` | `LocalPairingOpenRequest` (seconds, 10-600; default 120) → `LocalPairingState` |
| `POST /v1/local/pairing/close` | → 204 |
| `GET /v1/local/devices` | → `[LocalDevice]` (name, key hash, paired/last-connected dates, permission names). Not an admin route |
| `PUT /v1/local/devices/{keyHash}/permissions` | `LocalDevicePermissionsRequest` (the whole set) → `LocalDevice`; when a permission is removed, drops the device's data connections and the terminal streams it may no longer hold |
| `DELETE /v1/local/devices/{keyHash}` | → 204: unpaired, streams dropped |

**Who may call** (all but `GET devices`; refused with 409 and logged): the request must carry
`Belfry-Client: belfry-admin` and no `Belfry-Secret`, and the socket peer's process (kernel pid)
must not be, or descend from, the process of a running terminal of this server whose purpose is
`agent`. The CLI sends `belfry-admin` only when its stdin and stdout are a terminal, and ignores
`BELFRY_CLIENT` for these verbs. So an agent started through the local tier (`belfry create`,
kolo) can't open a window or read the PIN; a person in an interactive shell, a Belfry browser
shell included, can. Limits, stated plainly: a same-user process can leave its parent chain
(re-parent to launchd) or fake a terminal, and an agent the person starts by hand in an
interactive shell is indistinguishable from the person. The real check is the PIN: it must be
typed on the other device, so reading it on the server alone pairs nothing.

### Logging and status (issue 0029)

- Every library logs through `BelfryLogging.logger(category)` under one subsystem. An executable
  calls `BelfryLogging.configure(subsystem:)` once at start, before any other Belfry API;
  belfry-host and the CLI use `BelfryVariant.logSubsystem` (`co.sstools.Belfry`,
  `co.sstools.Belfry.beta`). Unconfigured (an embedding app such as Batty), it is `Belfry`; Batty
  may call `configure` with its own subsystem.
- Notice level (persisted): pairing window open/close, each pairing's start, each PIN shown (its
  count, never the PIN), wrong tries, completion and failure with the reason; each TLS
  client handshake (pin prefix; admitted as a paired device, admitted to pair, or refused); TLS
  stream open/close (terminal, role, client, duration); refused requests (status and the message
  sent, never a token); limit refusals; terminal create (id, kind, purpose, creator), exit, forget
  and eviction; belfry-host's startup (version, variant, key pin prefix, ports, socket). Device
  names are put on one line and quoted; key hashes appear only as 16-hex-digit prefixes.
- `GET /v1/local/status` (`BelfryLocalServer.Configuration.status`) answers `BelfryStatusReport`;
  `belfry status` (no id, no `BELFRY_TERMINAL_ID`) and `belfry diagnostics` print it.

```bash
log stream --level info --predicate 'subsystem == "co.sstools.Belfry.beta"'     # live
log show --last 1h --info --predicate 'subsystem == "co.sstools.Belfry.beta"'   # after the fact
```

### Restarts that keep every terminal (issue 0025)

belfry-host restarts in place by **exec hand-off**: `POST /v1/local/admin/handoff`
(`LocalHandoffRequest`, an optional absolute `executable`; default the path the host was started
from, which after an update holds the new build: on macOS the exec path dyld reports, on Linux
argv[0] made absolute, which under systemd is the unit's `ExecStart` path, never `/proc/self/exe`,
which names the replaced, deleted file) → 202 `LocalHandoffResponse` (pid, executable, running
count, `startedAt`, `handoffs` so far). `belfry handoff [--executable path]` calls it and waits
until the same pid answers `GET /v1/local/status` with `handoffs` one higher; SIGUSR1 does the
same with the default binary, on macOS and Linux (issue 0167). On Linux the systemd unit has
`ExecReload=/bin/kill -USR1 $MAINPID`, so `systemctl --user reload belfry-host@<tag>` is the
in-place update; with no new binary it restarts the same build in place, and a binary that fails
the check below is refused and the host serves on. It is an admin route (same rules as pairing: `belfry-admin`, no
secret, not from an agent's process tree), but the CLI doesn't need a terminal for it.

1. The host runs `<binary> --handoff-check 1` and goes on only if it answers
   `belfry-host handoff-check ok variant=<its variant>`; an older build, another variant or any
   other binary is refused (409) and the host keeps running untouched. With
   `BELFRY_HANDOFF_CHECK_FEATURES` set in its environment (0.4.1 and later always set it), a
   candidate from 0.4.1 on also lists what it supports, one line each after the answer:
   `belfry-host handoff-check feature keeper` (it releases a hand-off keeper, below) and
   `... feature non-child` (it adopts shells that aren't its children). A host that has terminals
   it took back from a keeper refuses (409) a candidate without `non-child`, which would end them.
2. `ShellProvider.prepareHandoff()` stops reading every PTY (unread output stays in the kernel;
   an exit stays to be reaped), ends every stream (local, web, TLS) with an `error` frame and close
   reason **"server restarting"** (WebSocket 1013), and refuses creates and attaches with 409
   "server restarting". The servers stop listening.
3. The state (per terminal: `TerminalInfo` with ids, pids, creators, labels, purpose, kind, policy,
   attention, status, title, cwd, grid and dates; secrets; client metadata; scrollback; input
   accepted but not yet written to the PTY, with the `ESC[201~` that closes a paste the ended
   stream left open (issue 0191); `CreateTerminalRequest.input` not typed yet; ended records too;
   plus browser sign-in sessions) goes to a 0600 file in the data folder that never
   has a name (O_TMPFILE on Linux) or is unlinked as soon as it is created (macOS, or a Linux
   filesystem without O_TMPFILE), so its secrets never sit in a named file. Its header lists
   each running terminal's pid and master fd, so a later build that can't read the rest still
   serves those shells (as new `pid<N>` terminals).
4. Every other fd is marked close-on-exec (the fd list comes from `proc_pidinfo` on macOS and
   `/proc/self/fd` on Linux) and the host `execv`s the binary with its own arguments plus
   `--adopt-fd N`. Same pid: the shells stay its children, launchd or systemd sees no exit. The
   exit watches (a kqueue on macOS, a pidfd on Linux) are close-on-exec and are not carried: the
   pids stay this process's unreaped children, so the new image can watch them again without a
   race.
5. The new image reads the state, adopts each PTY (a fresh exit watch, then `waitpid(WNOHANG)`, so
   a shell that exited meanwhile is reported with its real code; a pidfd opens on such a zombie
   too, and is closed once it is reaped), writes each terminal's carried input before any new
   input, and re-arms typed input (as pastes at the shell's next prompt, or the keystroke fallback
   counted from the adoption; see "Typed input"), then listens. A terminal that
   can't be adopted is logged and kept as an ended record (code 129). If exec fails, the host
   undoes it all and serves on.

#### If the new image fails before it serves: the hand-off keeper (issue 0237)

Once `execv` succeeds, the new image is the only holder of the PTY masters; if it crashed, exited
or hung before serving, every shell would get SIGHUP. A **hand-off keeper** holds them meanwhile:

- **What it is.** `belfry_keeper_spawn` (BelfryPTYShim, called from `HandoffKeeper.spawn` in
  BelfryShell): the old image forks, the child calls `setsid` and forks again, and the grandchild
  is the keeper. It is a fork of the old image, so it needs no binary on disk (an update has
  already replaced it), and from the fork on it runs only async-signal-safe C: no malloc, no
  locks, no Swift. It holds dups of the state file and every running terminal's master, stdio,
  one end of a socket pair (the release channel), its own listening socket
  `<data>/run/keeper.<pid>.sock` (0600, in the 0700 run folder) and an exit watch on the host pid
  (kqueue `NOTE_EXIT`, a pidfd on Linux); everything else is closed. Its own session means
  launchd's kill of the job's process group on exit misses it; being a grandchild means the host
  never has to reap it. Starting it takes a few ms (a fork of a ~80 MB host) inside the hand-off's
  downtime.
- **When.** Only when the candidate listed `keeper`: the old image forks the keeper right after
  writing the state and passes the new image `--handoff-keeper <channel fd>:<keeper pid>`. An image
  started with `--adopt-fd` and no keeper (handed off by 0.4.0 or older) forks one for itself
  first thing (`HandoffKeeper.spawnForAdoption`, from the orphans in the state file's header), so
  even the first update to this build is covered from the moment its `main` runs; the check has
  already shown it gets that far.
- **Normal path.** The new image releases the keeper when it serves (the `.ready` event, after
  every terminal is adopted): one byte on the channel; the keeper removes its socket, closes
  everything and exits, and the image waits (at most 5 s, off the main path) for the channel to
  close. A failed exec releases it before the host serves on. An image never execs another with a
  keeper still held.
- **The new image dies** (crash, exit, killed): the keeper's exit watch fires; it writes one line to
  stderr and waits for a taker. The next `belfry-host` start of the instance (launchd's KeepAlive,
  systemd's `Restart=on-failure`, or by hand), before anything else that could fail, connects to
  `<data>/run/keeper.*.sock`, checks the peer is this user's process with the pid in the name
  (`getpeereid` + `LOCAL_PEERPID`, `SO_PEERCRED`) and receives the state and masters over
  `SCM_RIGHTS` (the keeper checks the taker's uid too). It adopts them as after a hand-off: same
  ids, pids, secrets, labels, scrollback, records and `instanceID`, the dead host's master numbers
  mapped to the fds received. Then it serves and releases the keeper the same way. If that start
  dies too, the keeper waits for the next one. A socket nobody listens on is removed; a keeper
  whose host still runs doesn't answer, and the start goes on without it.
- **The new image hangs:** the keeper holds the fds as long as the image lives, whatever the
  time, and says so on stderr after 120 s. It neither kills the image nor runs the old binary
  (which an update has replaced): restart the server (`launchctl kickstart -k`, `systemctl --user
  restart`) and the next start takes the terminals back.
- **Nobody takes them:** a keeper whose host died gives up after 10 minutes with no live taker
  (the count restarts whenever a taker dies before serving); then the shells get SIGHUP as before.
- **What a take-back loses.** Taken-back shells aren't the new host's children (launchd or init
  reaps them), so their exit is watched as a non-child's and reports **code 129** whatever the
  real status; a later hand-off adopts them as non-children again. Input that was accepted but
  not yet written at the hand-off, and `input` not typed yet, are dropped, never written twice
  (the image that died may have written them). Output the dead image read from a PTY and didn't
  hand on is gone from the replay. `handoffs` in the status starts again at 0 (new pid).
- **Test servers** (issue 0238): a `test-server` hands off the same way and carries its in-memory
  key; with no service manager to restart it, the caller runs `test-server --resume <home>` to take
  the terminals back. See "Handing off a test server" in docs/agent-cli.md. The status report's
  `takeBacks` counts take-backs (carried across hand-offs and take-backs) and `lastHandoff` says
  what this image adopted (`handedOff` or `takenBack`, with counts), on every host.
- **Compatibility.** 0.4.0 and older hand off to this build as before (the new image keeps
  itself); this build hands off to 0.4.0 without a keeper, unless it holds taken-back terminals
  (then 409). The flag, the feature lines and the socket are local to one machine and one user.

Clients reconnect and get the replay. Terminal records stay in the data folder, the adopted
terminals stay `running` (never `lost`) and `ServerInfo.instanceID` is carried (issue 0097). Not
carried: rate-limit buckets (a hand-off resets them), an open pairing window, the setup code (a
test server keeps its window and codes, issue 0238). **Batty:** treat close reason "server restarting" as
"reconnect", like a dropped connection; ids, secrets and labels are unchanged.

## Installing the CLI (issue 0159, Batty #0981)

A Mac that only reaches other machines' servers needs `belfry`, not Belfry.app. Each release puts
the CLI alone on the website, beside the DMGs, with a manifest that says which version is current:

| Variant | Manifest | Zip | Binary |
|---|---|---|---|
| prod | `https://belfry.sstools.co/downloads/belfry-cli.json` | `belfry-cli-X.Y.Z.zip` | `belfry` |
| Beta | `https://belfry.sstools.co/downloads/belfry-beta-cli.json` | `belfry-beta-cli-X.Y.Z.zip` | `belfry-beta` |

```json
{"version": "0.3.0", "url": "https://belfry.sstools.co/downloads/belfry-cli-0.3.0.zip",
 "sha256": "<64 lowercase hex>", "minimumMacOS": "15.0", "teamID": "XV8BAAVZ6V", "binary": "belfry"}
```

What Belfry promises (checked by `scripts/check-cli-manifest.sh` in `release.sh` and in
`deploy-website.sh --check` before every deploy):

- Every key above is always present, a string, and keeps its meaning; keys may be added, never
  dropped or renamed. `teamID` is always there.
- `url` is always `https://belfry.sstools.co/downloads/<binary>-cli-<version>.zip`: HTTPS, on
  belfry.sstools.co, naming the manifest's own version.
- `belfry-cli.json` only ever names `belfry` and `belfry-beta-cli.json` only `belfry-beta`, never
  across variants, and the zip holds exactly one file, named `binary`.
- `sha256` is the SHA-256 of the zip.
- The binary is universal (arm64, x86_64), signed with Developer ID by team `XV8BAAVZ6V`, hardened
  runtime, notarized (not stapled: a bare binary can't hold a ticket; Gatekeeper checks online).
- `<binary> --version` prints exactly one line, `<binary> X.Y.Z` and a newline, on stdout, exit 0,
  nothing on stderr, in any environment (pinned by `CLIVariantTests.versionIsOneParseableLine`).

What Batty does (Settings only):

1. **Only when the user asks** there (with Remote Terminals opted in): fetch the variant's manifest
   over HTTPS. Never in the background, never at launch.
2. **Compare** `version` with the installed `<binary> --version` (parse the one line; anything
   else, or no binary on the PATH, counts as not installed). Offer the install only when the
   manifest's version is greater, or nothing is installed. Refuse a manifest whose `binary` isn't
   the variant's name, or whose `url` isn't on `https://belfry.sstools.co/downloads/`.
3. **Download** the zip over HTTPS to a private temporary folder.
4. **Verify** before installing, and stop on any failure: the zip's SHA-256 equals `sha256`; it
   holds exactly one file, named `binary`; `codesign --verify --strict <file>` passes; `codesign
   -dv <file>` reports `TeamIdentifier=XV8BAAVZ6V` (compare with the manifest's `teamID` and with
   the team Batty has built in: both must match); the unpacked `<file> --version` prints
   `<binary> <version>` with the manifest's version.
5. **Where it goes**: `/usr/local/bin/<binary>`, with the user's admin consent (the system
   authorization prompt), as a regular file, mode 755.
6. **Never replace**:
   - a Homebrew-managed `belfry`: anything in `/opt/homebrew/bin` or under `/usr/local/Cellar`, or
     a symlink (at the install path or the one found on the PATH) whose target is in a Cellar.
     Say "Installed with Homebrew: run `brew upgrade belfry`" (`belfry-beta` for Beta) instead;
   - a symlink into a Belfry.app (`.../Belfry.app/Contents/Helpers/belfry` or `Belfry Beta.app`):
     Belfry.app's own Settings > Command Line made it, and it follows the app's updates. Say
     "Installed by Belfry.app; it updates with the app";
   - any other symlink, or a file that isn't a Mach-O signed by team `XV8BAAVZ6V`: say what is
     there and leave it.
   Replacing a regular file signed by `XV8BAAVZ6V` (an earlier install from this manifest) is fine.
7. Belfry.app's own installer treats a regular file at `/usr/local/bin/belfry` as not its own and
   won't replace it (`CLIInstaller.State.blockedByFile`); a user who later installs Belfry.app
   removes Batty's copy first. Batty's Settings should say so next to the install.

## Builds

Universal (arm64 + x86_64) Release at `-O`, Swift 6 language mode, macOS 15. Batty pins a pushed
revision of https://github.com/brennanMKE/Belfry.

## Changes

- 2026-12-08: `replay` / `replayEnd` frames; replay ordering moved from the provider to the
  server (`TerminalAttachment.replay`, `columns`, `rows`); `TerminalInfo.owner`;
  `DeviceIdentity`, `SelfSignedCertificate`, `KeychainDeviceKey`.
- 2026-12-08: `DeviceKeyStore` protocol; `FileDeviceKeyStore` (Secure Enclave blob or software
  key in a 0600 file, no entitlements) is the recommended store for BattyGateway.
- 2026-12-08: `DeviceKeyStore.loadOrCreate()` returns `DeviceKey` (key, protection,
  fallbackReason); key path is per Batty variant.
- 2026-12-08: `TerminalGrid` (pixel sizes) in `resize` / `geometry`, `CreateTerminalRequest` and
  `TerminalInfo`; `metadata` frame; `exited` carries `runtimeMilliseconds`;
  `POST /v1/terminals/{id}/forget`; `PTYProviderError.conflict`; no 403 responses; local tier
  decided (HostProtocol v1 mapping above).

- 2026-12-08: pairing (issue 0008): `PairingCoordinator`, `BelfryServer(pairing:)`,
  `BelfryServer.unpair(_:)`, `LiveStreams`, `/v1/pairing` routes and models, `BelfryPairing`,
  `FilePairedDeviceStore`, `DeviceIdentity.publicKeyBytes`, `PairingCode.commitment/sign/verify`.
  `serveStream` takes an optional `liveStreams`.
- 2026-12-08: per-device permissions (issue 0009): every terminal route and `/v1/stream` checked
  against the caller's `DevicePermissions` (see "Permissions"); `GET /v1/terminals` filtered;
  `GET /v1/device` / `DeviceInfo` / `BelfryClient.device()`; `BelfryServer.setPermissions(_:for:)`;
  `Caller`; `DevicePermissions.names` / `init(names:)`; refused streams get an `error` frame before
  the 1008 close; `LiveStreams.register` drop closures take a reason, `drop(_:reason:)`.
- 2026-12-08: discovery (issue 0012): `BelfryAdvertiser` (BelfryServer), `BelfryBrowser`,
  `DiscoveredServer`, `TailnetStatus` (BelfryClient), `BelfryDiscovery`, `BelfryServiceTXT`,
  `DNSTXTRecord`, `DiscoveryScope` (BelfryProtocol). See "Discovery". No wire change.
- 2026-12-08: agent-PTY protocol items (issue 0010), see "Agent processes" and "Stream":
  `TerminalInfo` gains `creator` (replacing `owner`, which is still written for device creators
  and read when `creator` is missing), `labels`, `kind`, `controllerPolicy`, `attention`,
  `status`; `CreateTerminalRequest` gains `labels`, `kind`, `controllerPolicy`, `exportSecrets`;
  `POST /v1/terminals` returns `CreatedTerminal` (`TerminalInfo` fields + `secrets`) and validates
  labels (400); `GET /v1/terminals?label=k=v`; frames `sequencedInput` 11, `inputAck` 12,
  `closeInput` 13, `status` 14, and `labels` in `metadata`; status frame after `geometry` on
  attach when set; clients skip unknown frame kinds; WebSocket keepalive configurable
  (`streamKeepalive`); `ProcessAccess`, `ProcessSecret(s)`, `SecretScope`, `BelfryEnvironment`,
  `BelfryHeaders`; provider seam: `create` → `CreatedTerminal`, `annotate`, `secrets(for:)`,
  `TerminalAttachment.statusReport`, `ClientIdentity.localClient`/`creator`;
  `PTYProviderError.invalidRequest`; `BelfryClient.create` returns `CreatedTerminal`,
  `terminals(labels:)`, `BelfryStream.ping()`. The browser's creator is `.local("browser")`.
- 2026-12-08: account binding (issue 0013), see "Account binding": `AccountBinding`,
  `OIDCConfiguration`, `AccountNeed`, `AccountError`, `JWKSCache`, `OIDCDiscovery`, `JWT`, `JWK`,
  `JWTAlgorithm` (BelfryServer); `AccountOwner`, `AccountRecord`, `AccountStore`,
  `InMemoryAccountStore`, `FileAccountStore` (BelfryIdentity); `AccountRequirements`,
  `ServerInfo.account`, `BelfryAuthChallenge` (BelfryProtocol); `BelfryServer(account:)`,
  `bindOwner(token:)`, `unbindOwner()`, `LiveStreams.dropAll(reason:)`; `BelfryTokenNeed`,
  `BelfryTokenProvider`, `BelfryClient(..., token:)`, `BelfryPairing.start(..., token:)`,
  `BelfryClientError.unauthorized`. `BelfryStream` now opens its WebSocket asynchronously (after
  the token); its API is unchanged. Wire: `Authorization: Bearer` on every request but
  `/v1/info` when the server is bound; 401 + `WWW-Authenticate`, 503 without keys.
- 2026-12-08: `KeychainDeviceKey` deprecated; the gateway holds the only device key, in
  `FileDeviceKeyStore`.
- 2026-12-08: peer identity (issue 0007): PhotonHTTP pinned `from: "0.0.2"`. The server now
  identifies each caller by its client certificate, so terminal routes and streams work over TLS
  for paired devices (no more blanket `409 ... can't identify this device`), `creator`/`owner`
  name the real device, and `unpair`/`setPermissions` drop only that device's streams. A new
  device pairs over HTTPS: while `PairingCoordinator` is open the TLS layer admits unknown keys,
  which reach only `/v1/info` and `/v1/pairing` (`409 ... this device is not paired` elsewhere).
  `PairingCoordinator.acceptsNewDevices` (nonisolated); `BelfryServer.connectionPin(_:)` is
  public. No wire change; Batty needs no code change, only the Belfry bump (it also brings the
  PhotonHTTP 0.0.2 pin).
- 2026-12-08: `POST /v1/terminals` refuses a missing `workingDirectory` with `400 working directory
  not found` (was: silently started in home). Exited terminals are kept until forgotten (documented;
  since 0020, until forgotten or evicted).
- 2026-12-08: local tier (issue 0011), see "Local tier": PhotonHTTP pinned `from: "0.0.3"`;
  `BelfryLocalServer`, `BelfryLocalServerError` (BelfryServer); `LocalPTYProvider` gains
  `clientMetadata(for:)` and `setClientMetadata(_:_:)`; `LocalTier.metadata`, `setMetadata`,
  `restoreComplete(claimed:by:)`; `LocalRestoreCompleteResponse`, `LocalMetadataRequest.maxBytes`,
  `BelfryEnvironment.socket` (BelfryProtocol); `ShellProvider` adopts `LocalPTYProvider`;
  `UnixSocketLocalTierClient` is real. TLS wire unchanged.
- 2026-12-08: store failures reach the caller (issue 0018). `FilePairedDeviceStore(url:)` and
  `FileAccountStore(url:)` start empty only on ENOENT and throw for any file they can't read
  (mode 000, a folder in its place) or decode. `PairedDeviceStore.save`/`remove` and
  `AccountStore.update` are now `throws`; a failed write throws (`FilePairedDeviceStore.Error`/
  `FileAccountStore.Error` `.unwritable`) and leaves memory and file unchanged.
  `BelfryServer.setPermissions(_:for:)`, `unpair(_:)` are `throws`; `BelfryServer.unbindOwner()`
  and `AccountBinding.unbindOwner()` are `throws(AccountError)`; new
  `AccountError.storeFailed(String)` (500) and `PairingError.storeFailed(String)` (pairing fails,
  client gets `500 the server couldn't save the pairing`). **Batty changes:** add `try` at those
  call sites; a custom `PairedDeviceStore`/`AccountStore` marks `save`/`remove`/`update`
  `throws`; handle `PairingError.storeFailed` in the pairing UI.
- 2026-12-08: `DeviceIdentity` initializers (issue 0019): `BelfryServer.Configuration(host:port:
  identity: DeviceIdentity, info:streamKeepalive:) throws` and `BelfryClient(baseURL:serverPin:
  identity: DeviceIdentity, token:)`. Existing initializers unchanged. **Batty changes:** replace
  `TLSIdentity(secIdentity: identity.secIdentity)` with the identity itself (adding `try` before
  `.init`/`Configuration(`), pass `identity:` instead of `identity.secIdentity` to
  `BelfryClient`, and drop the test-only PhotonHTTP / `NetworkTransport` dependency.

- 2026-12-08: limits on terminal creation (issue 0020), see "Limits": `TerminalPurpose`,
  `TerminalUsage`, `ServerUsage`, `LimitScope`, `BelfryLimitRefusal` (BelfryProtocol);
  `CreateTerminalRequest.purpose` and `LocalCreateRequest.purpose` (optional), `TerminalInfo.purpose`,
  `DeviceInfo.usage`, `CreatedTerminal.usage`, `BelfryLocalPaths.usage` (`GET /v1/local/usage`);
  `TerminalLimits`, `TerminalLimiter`, `EndedTerminalRetention`, `BelfryServer.checkObservers`,
  `Configuration.limits` on `BelfryServer`, `BelfryLocalServer` and `BelfryWebServer`, `limiter:` on
  their inits, `BelfryServer.limiter`, `LocalTier(provider:limiter:)`, `LocalTier.create(_:
  CreateTerminalRequest, for:)`, `LocalTier.usage(for:)`, `serveStream(..., maxObservers:)`;
  `ShellProvider.Configuration.maxTerminals` default 128 (was 64) and throws
  `BelfryLimitRefusal.atCapacity` (was `conflict`), `endedRetention`; `BelfryClientError.limit`.
  Wire: 429/503 refusal bodies and `Retry-After`, `purpose` on create and terminal JSON, `usage` on
  `/v1/device` and create. Exited terminals are now kept until forgotten **or evicted**.
  **Batty changes:** handle `BelfryClientError.limit` (show the reason, back off by
  `retryAfterSeconds`); send `purpose: agent` for terminals agents create; an exhaustive `switch` on
  `BelfryClientError` needs the new case; its `PTYProvider` should record `request.purpose` (default
  `interactive`) and throw `BelfryLimitRefusal.atCapacity` at BattyHost's ceiling; BattyHost should
  trim and evict ended records per `EndedTerminalRetention`; treat a 404 on `forget` as forgotten.
- 2026-12-09: output reads (issue 0022), see "Output reads": `GET /v1/terminals/{id}/output` on the
  TLS API and the local tier; `TerminalInfo.lastInputAt` and `lastAttentionAt` (optional, missing
  decodes as nil, omitted when nil); `PTYProvider.outputTail(_:maxBytes:)` (default `409`),
  `TerminalOutputTail`, `TerminalOutputReader`, `LocalTier.output`; the protocol types listed
  there; `BelfryClient.output(_:lines:bytes:format:)`; `LocalTierClient.output(_:_:)`. The `belfry
  output` verb uses the route (no attach; works after exit; `--bytes`, `--raw` writes bytes
  unaltered, `--json` is `TerminalOutput`), and `list` shows an `IDLE` column. No frame or stream
  change. **Batty changes:** implement `outputTail` in its `PTYProvider` (else the route answers
  409), set `lastInputAt` / `lastAttentionAt`, and treat read output as untrusted data; a
  conformer of `LocalTierClient` adds `output`.
- 2026-12-09: belfry-host serves the paired-device API (issue 0023), see "belfry-host": TLS on
  every interface at 7622 (beta 7632), Bonjour with TXT `variant`. New `BelfryVariant`
  (BelfryProtocol: ports, data folder, socket, names per variant); `BelfryServiceTXT.variant`
  (`BelfryVariant?`, missing decodes as `.prod`) and `init(protocolRange:keyHash:variant:)` /
  `init(info:variant:)` (default `.prod`); `BelfryAdvertiser(info:port:name:variant:scope:)`. The
  record now always carries `variant`. **Batty changes:** none required; to tell prod and beta
  hosts apart in a browser list, read `txt?.variant`; for tailnet candidates of a belfry-host use
  `candidates(port: BelfryVariant.prod.apiPort)`.
- 2026-12-09: Beta builds (issue 0028): executables `belfry-host-beta` and `belfry-beta` (same code,
  `.beta` compiled in). BelfryCLIKit: `CLIContext.variant`, `defaultSocket`, `cliName`,
  `CLIContext.live(variant:)`, `BelfryCLI.main(variant:)`, `Verbs.all(cli:)`,
  `Verbs.help(for:cli:)`, `Verbs.capabilities(cli:defaultSocket:)`, `Verbs.context(terminalID:cli:)`.
  The CLI now falls back to its variant's socket when neither `--socket` nor `BELFRY_SOCKET` is
  set (was: exit 2). No change to BelfryProtocol, BelfryClient or BelfryServer, and no wire change.
  **Batty changes:** none.
- 2026-12-09: logging and status (issue 0029), see "Logging and status": `BelfryLogging`
  (`configure(subsystem:)`, `subsystem`, `logger(_:)`, `defaultSubsystem`), `BelfryVersion`,
  `BelfryStatusReport`, `BelfryLocalPaths.serverStatus` (BelfryProtocol); BelfryIdentity now
  depends on BelfryProtocol; `BelfryLocalServer.Configuration.status` and its `init(...status:)`,
  `PairingCoordinator.windowExpiresAt` (BelfryServer); `LocalTierClient.serverStatus()` (default
  implementation throws), `HostConfiguration.tailnetPort`, `BelfryHost.statusReport()`,
  `BelfryHost.startedAt`. Library log lines that were `info` are now `notice`. Wire: the new local
  route only. **Batty changes:** none required; call `BelfryLogging.configure(subsystem:)` at launch
  to log Belfry under Batty's own subsystem.
- 2026-12-09: pairing and devices from the local tier (issue 0024), see "Pairing and devices from
  the local tier": `BelfryLocalAdmin`, `LocalPairingState`, `LocalPairingRequest`,
  `LocalPairingOpenRequest`, `LocalPairingConfirmResponse`, `LocalDevice`,
  `LocalDevicePermissionsRequest` (BelfryProtocol); `BelfryLocalServer(...api:)` and
  `BelfryLocalServer.api`, `PairingCoordinator.open(for:)` (default unchanged) (BelfryServer);
  `LocalTierClient` gains `pairingState`, `openPairing`, `closePairing`, `confirmPairing`,
  `rejectPairing`, `devices`, `setDevicePermissions`, `unpairDevice` (default implementations
  throw); `CLIContext.isInteractive`, `write`, `readLine`; CLI verbs `pair` and `devices`. TLS wire
  unchanged. **Batty changes:** none. BattyHost's own local server may pass its gateway's
  `BelfryServer` as `api:` to get the same routes.
- 2026-12-09: exec hand-off (issue 0025), see "Restarts that keep every terminal":
  `BelfryLocalAdmin.handoff`, `LocalHandoffRequest`, `LocalHandoffResponse`,
  `BelfryStatusReport.handoffs` (optional) (BelfryProtocol); `BelfryLocalServer.Configuration.handoff`
  and its `init(...handoff:)` (BelfryServer); `ShellProvider.prepareHandoff()`, `cancelHandoff()`,
  `adopt(_:)`, `adoptOrphans(_:)`, `republish()`, `ShellProvider.HandoffState`, `HandoffAdoption`,
  `restartingReason`, `HandoffOrphan`, `Handoff` (BelfryShell); `WebAuthenticator.exportSessions()`
  and `importSessions(_:)` (BelfryWeb); `BelfryHost.requestHandoff(_:)`, `pendingHandoff`,
  `execHandoff(arguments:)`, `adopt(_:)`, `executablePath`, `HostConfiguration.executablePath`,
  `HostOptions.adoptFD` and `withoutAdoption(_:)` (BelfryHost); `LocalTierClient.handoff(_:)`
  (default implementation throws) and the CLI verb `handoff`. Wire: the new local route, the
  status field, and streams that may end with reason "server restarting". **Batty changes:** none
  required; reconnect on that close reason.
- 2026-12-09: live foreground process and folder (issue 0045, piece F-R1.6, `terminals/1`):
  `TerminalInfo.foregroundPid` and `TerminalMetadata.foregroundPid` (optional), `ForegroundProcess`
  (BelfryProtocol); `TerminalProcessSampler`, `SystemTerminalProcessSampler`,
  `TerminalProcessSample`, `ProcessSampling` and `ShellProvider.Configuration.processSampling`
  (BelfryShell). `ShellProvider` reads the PTY's foreground process group (`tcgetpgrp`) and its
  leader's working directory (`proc_pidinfo(PROC_PIDVNODEPATHINFO)`; the shell's when the leader's
  can't be read) 500 ms after output goes quiet and every 2 s while a client is attached, and on a
  change updates `TerminalInfo` and sends a `metadata` frame with only the changed fields.
  `workingDirectory` is the kernel's resolved path. **Batty changes:** none required; it already
  merges `metadata.workingDirectory`, and may read `foregroundPid`.

- 2026-12-10: close codes (issue 0072), see "Close codes": `BelfryCloseCode` (`normal`, `policy`,
  `tryAgainLater`, `permissionsChanged` = 4001, `decode(code:reason:)`) and `BelfryCloseReason`
  (BelfryProtocol); `BelfryDataConnectionEnd.permissionsChanged(reason:)` (`shouldReconnect`
  true); `BelfryStreamEnd` (BelfryClient), which `BelfryStream.frames` now throws for a server
  close with a code (was: URLSession's error); `LiveStreams.Drop` (`.unpaired`,
  `.permissionsChanged`), `register` drop closures take a `Drop`, `drop(_:_:)` replaces
  `drop(_:reason:)` (BelfryServer). Wire: taking a permission away closes the device's streams
  and data connections with 4001 instead of 1008. **Batty changes:** an exhaustive `switch` on
  `BelfryDataConnectionEnd` needs the new case; treat it as reconnect now (no backoff), then
  re-subscribe and expect `notPermitted` for what was taken away. A terminal client may reopen on
  `BelfryStreamEnd.permissionsChanged`.

- 2026-12-10: grants reach `hello` (issue 0074), see "Close codes": a permissions grant that
  changes the data capabilities a device is offered closes its `/v1/connect` connections with
  4001; its terminal streams stay open. A change that offers nothing new closes nothing.
  `LiveStreams.Kind` (`.terminal`, `.data`); `register(_:kind:drop:)` takes the kind;
  `drop(_:_:kinds:)` (default both) and `count(_:)` (BelfryServer). **Batty changes:** none
  required if it already reconnects on `.permissionsChanged` (0072); after a grant the reconnect's
  `hello` lists the new service (e.g. `logs/1+macos`), so offer it again from there.
- 2026-12-10: limit reasons (issue 0076), see "Data connection limit refusals": `DataError.reason`
  (optional; `DataError(code:message:reason:)`, the new parameter defaults to nil) and
  `DataErrorReason` (`perDevice`, `perHost`, `showBusy`, `showTooLarge`, `operationBudget`,
  `perConnectionSubscriptions`, `perConnectionRequests`, `readsBusy`) in BelfryProtocol. Wire: every
  data connection `limit` refusal and failed request carries `reason`; codes and messages are
  unchanged, and an error without one decodes as before. **Batty changes:** none required; read
  `reason` from `BelfryDataError.refused` / `.requestFailed` instead of matching messages (keep the
  text match only for older servers).
- 2026-12-10: attach as controller only if uncontrolled (issue 0078), see "Attach as controller
  only if nobody controls it": the `/v1/stream` query item `ifUncontrolled=1` (`BelfryPaths.ifUncontrolled`),
  close code 4002 `BelfryCloseCode.controlled` and `BelfryCloseReason.controlled` (BelfryProtocol);
  `BelfryClient.stream(_:role:ifUncontrolled:)` and `BelfryStreamEnd.controlled(reason:)`
  (BelfryClient); `PTYProvider.attachIfUncontrolled(_:for:)` (default: refuses with `conflict`),
  `PTYProviderError.controlled` (409 over REST) and `LocalTier.attach`'s `ifUncontrolled`
  parameter (BelfryServer). `TerminalRole` and existing attaches are unchanged. **Batty changes:**
  an exhaustive `switch` on `BelfryStreamEnd` or `PTYProviderError` needs the new case. To restore
  a remote Tab without taking control back, attach with `ifUncontrolled: true` and on
  `.controlled` attach as an observer. A gateway `PTYProvider` that forwards to the local tier
  should implement `attachIfUncontrolled` by attaching there with `ifUncontrolled=1` and mapping
  close 4002 to `PTYProviderError.controlled`.
- 2026-12-10 (#0079): `BelfryStatusReport.Key.keyHash: String?`, the server's full public-key
  hash (the same hex as pairing's `serverKeyHash`), in the local-tier `GET /v1/local/status`.
  Optional: older servers omit it. Lets a Mac tell whether it is the server a Project opens on.
- 2026-12-10 (#0081): `ServerCapability.streamIfUncontrolled` (`"stream.ifUncontrolled"`) in
  `ServerInfo.capabilities` when the provider supports #0078's flag, and `ServerInfo.offers(_:)`
  (BelfryProtocol); `PTYProvider.attachesIfUncontrolled` (default false; BelfryServer).
  `ServerInfo.capabilities` is no longer nil from a server without data services. **Batty
  changes:** a gateway `PTYProvider` implementing `attachIfUncontrolled` should return true from
  `attachesIfUncontrolled`.
- 2026-12-10 (#0082): `TerminalInfo.controlledBy: TerminalCreator?` and
  `TerminalInfo.isControlled(byDevice:)` / `isControlled(byLocalClient:)` (BelfryProtocol),
  `ClientIdentity.isController(of:)` (BelfryServer); see `TerminalInfo` under "REST". Wire: an
  optional `controlledBy` object in `TerminalInfo` (terminals lists over TCP, the local tier and the
  web UI), the same shape as `creator`; omitted when nil, so older clients and servers are
  unaffected. **Semantics change to #0078 (unreleased):** with `ifUncontrolled=1`, a caller that
  already controls the terminal (same device key hash, or same local client name) takes control
  and its earlier stream is demoted with `role(.observer)`, instead of being refused with 4002;
  another client's control is still refused with 4002 and nothing changes. The
  `stream.ifUncontrolled` capability is unchanged and now means these semantics (no released
  Belfry had the old ones). **Batty changes:** to tell its own stale control from another Mac's,
  compare `controlledBy` with its own identity (`isControlled(byDevice:)` with
  `DeviceInfo.keyHash`) rather than `controller`. A gateway `PTYProvider` must set
  `controlledBy = client.creator` wherever it sets `controller` (and clear it with it), and its
  `attachIfUncontrolled` must apply the same rule: treat the terminal as free when
  `client.isController(of: info)`, demoting the earlier attachment, in the same atomic step.
  The `TerminalInfo` init's new `controlledBy:` parameter is defaulted, so existing calls compile.
- 2026-12-10 (#0083): `ProcessParams.startedAt: Date?` and `ProcessesService.startTimesMatch(_:_:)`
  (BelfryProtocol); see "Processes: pinning a pid to its start time". Wire: an optional
  `startedAt` (ISO 8601) in `process` params, omitted when nil, so older clients and params are
  unaffected; `badParams` with a non-pid target. An older server ignores the key, so it follows
  whatever process has the pid (check `process.startedAt` against it). **Batty changes:** store `pid` + `startedAt` for a pinned Process
  Status Pane and subscribe with both after a relaunch; `exited` from the first snapshot means the
  pid now belongs to another process (or none). The `ProcessParams` init's new `startedAt:`
  parameter is defaulted, so existing calls compile.
- 2026-12-10 (#0085): `LogShowParams.until: LogTime?` and `ServerCapability.logsShowUntil`
  (`"logs.showUntil"`) (BelfryProtocol); `DataService.features` (default none; BelfryServer),
  which `DataHub.capabilities` lists after the service's own entry. See "Logs: paging back with
  `until`". Wire: an optional `until` (ISO 8601) in `show` params, omitted when nil, so older
  clients are unaffected; `until <= since` is refused `badParams`. `GET /v1/info` lists
  `logs.showUntil` after `logs/1+macos` when the server serves `logs/1`; `hello` is unchanged.
  The `logs/1+macos` entry and every cap are unchanged. An older server ignores `until`.
  **Batty changes:** offer "Load Earlier Records" only when `info.offers(ServerCapability.logsShowUntil)`;
  page back with `[since, until)` windows (15 minutes, each ending at the previous `since`). A
  client comparing `ServerInfo.capabilities` as a whole list will now see the extra entry. The
  `LogShowParams` init's new `until:` parameter is defaulted, so existing calls compile.
- 2026-12-10 (#0086): reattaching without losing output, see "Reattaching without losing output".
  BelfryProtocol: `StreamFrame.replayPosition(ReplayPosition)` (kind 15, JSON
  `{start, end, truncated, droppedBytes}`), `StreamReplayRequest`, `StreamOutputCursor`,
  `BelfryPaths.since` / `.resume`, `ServerCapability.streamReplayTruncation`
  (`"stream.replayTruncation"`). BelfryServer: `PTYProvider.tracksOutputOffsets` and
  `outputOffset(of:)` (defaults false / nil), `TerminalAttachment.replayEndOffset` (default nil),
  `LocalTier.attach(..., replay:, ...)`, `LocalTier.openingFrames(for:replay:)`,
  `BelfryServer.checkReplay`. BelfryClient: `stream(_:role:ifUncontrolled:replay:)`,
  `BelfryStream.outputOffset` and `.replayPosition`. BelfryShell: `ShellProvider` counts output
  and hands the count off (`HandoffState.Terminal.outputOffset`, optional, so a state from an older
  image still decodes; it then counts from its scrollback). Wire: opt-in only; without `since`
  nothing changes, and `replayEnd` keeps its empty payload. `GET /v1/info` lists
  `stream.replayTruncation` after `stream.ifUncontrolled` with `ShellProvider`. **Batty changes
  (#0846):** check `info.offers(ServerCapability.streamReplayTruncation)`; open streams with
  `replay: StreamReplayRequest(since: 0)` on first attach and keep `BelfryStream.outputOffset` per
  Tab; on reconnect pass the last one as `since` (no `resume`, since the view is rebuilt from the
  full replay) and show "Some output was missed while disconnected" when the `replayPosition` says
  `truncated`. Treat a 1008 `since ... is past the terminal's output` as "not the same output
  stream": reattach without `since` (or with 0). A client comparing `ServerInfo.capabilities` as a
  whole list will now see the extra entry. A gateway `PTYProvider` that wants the capability
  implements the three members above.
- 2026-12-10 (#0087): stream replay refusals carry a reason, see "Refusal reasons".
  BelfryProtocol: `StreamFrame.refusal(StreamRefusal)` (kind 16, JSON `{reason, message}`),
  `StreamRefusal`, `StreamRefusalReason` (`sincePastEnd`, `offsetsUnsupported`,
  `badReplayParams`). BelfryServer: `PTYProviderError.refused(StreamRefusal)`, now thrown by
  `checkReplay`, `LocalTier.attach` and the `since`/`resume` parsing in place of the
  `conflict`/`invalidRequest` they threw in #0086 (same text). Wire: one extra frame before the
  `error` frame of those refusals only; no capability, since its presence is the signal. **Batty
  changes:** on a refused attach, take the `reason` of a `refusal` frame when one arrived and
  fall back to the text otherwise; an exhaustive `switch` over `PTYProviderError` needs the new
  case.

- 2026-12-10 (#0089): `geometry` before the replay, see "Stream". BelfryProtocol:
  `ServerCapability.streamGeometryFirst` (`"stream.geometryFirst"`), listed by every server from
  this build on, after the other `stream.*` features. BelfryServer: `openingFrames` sends
  `geometry` after `replayPosition` (when asked for) and before the first `replay`, and still
  after `replayEnd`. Wire: one extra `geometry` frame per attach; nothing removed or reordered
  among the existing frames. **Batty changes (#0845):** when
  `info.offers(ServerCapability.streamGeometryFirst)`, size the observer's screen from the first
  `geometry` and draw the replay as it arrives; otherwise hold the replay until the `geometry`
  after `replayEnd` as now. A client that counts frames before `replayEnd`, or compares
  `ServerInfo.capabilities` as a whole list, sees the extra entry.

- 2026-12-10 (#0090): `git/1` `rescan`, see "Git: asking for a rescan". BelfryProtocol:
  `GitService.Request.rescan` (`"rescan"`), `ServerCapability.gitRescan` (`"git.rescan"`), listed
  after `git/1`. BelfryServer: `GitDataService.features`; `ScanScheduler.rescan()`. Wire: one new
  request on a `status` subscription, answering `{}`; nothing else changes. **Batty changes
  (#0933):** when `info.offers(ServerCapability.gitRescan)`, show Try Again and Refresh Now for
  servers and send `rescan`; the result comes as the next status update. A client comparing
  `ServerInfo.capabilities` as a whole list sees the extra entry.

- 2026-12-10 (#0091): CPU temperature and fans in `host/1`, see "Host: CPU temperature and fans".
  BelfryProtocol: `HostSnapshot.Thermal.cpuTemperatureCelsius`, `fanCount`, `fanRPM` (all
  optional), `HostService.Group.thermalSensors` (`"thermal.sensors"`),
  `ServerCapability.hostThermalSensors` (`"host.thermalSensors"`), listed after `host/1`.
  BelfrySystem: `ThermalSensorReader`, `ThermalSensorReading`, `DarwinThermalSensorReader`,
  `HwmonThermalReader`; `DarwinHostReader(sensors:)`. BelfryServer: `HostDataService.features`.
  Wire: three optional fields in `thermal`; nothing removed. Reverses 0046's "no SMC temperature
  or fans". **Batty changes (#0934):** when `info.offers(ServerCapability.hostThermalSensors)`, show
  the temperature and fan tiles for servers. A client comparing `ServerInfo.capabilities` as a
  whole list sees the extra entry.

- 2026-12-10 (#0092): the working directory in `processes/1` `process`, see "Processes: the
  working directory". BelfryProtocol: `ProcessDetail.workingDirectory` (optional),
  `ProcessesService.Group.workingDirectory` (`"workingDirectory"`),
  `ServerCapability.processesWorkingDirectory` (`"processes.workingDirectory"`), listed after
  `processes/1`. BelfrySystem: `ProcessDetailReading.workingDirectory`;
  `DarwinProcessReader(uid:workingDirectory:)` fills it and lists the group. BelfryServer:
  `ProcessesDataService.features`. Wire: one optional field in `process`; nothing removed.
  **Batty changes (#0935):** when `info.offers(ServerCapability.processesWorkingDirectory)`, show
  the folder for a followed server process. A client comparing `ServerInfo.capabilities` as a
  whole list sees the extra entry.

- 2026-12-11 (#0097): terminal status by id and kept terminal records, see "Terminal status and
  records". BelfryProtocol: `TerminalLifecycle`, `TerminalRecord`, `TerminalRecordStatus`,
  `TerminalStatusRequest` (max 256 ids), `TerminalStatusResponse`, `BelfryPaths.terminalStatus`,
  `ServerInfo.instanceID` (optional) and `makeInstanceID()`, `BelfryStatusReport.instanceID`
  (optional), `ServerCapability.terminalStatus` (`"terminals.status"`), `terminalRecords`
  (`"terminals.records"`) and `serverInstanceID` (`"server.instanceID"`); `ServerInfo.keyHash` is
  documented as the lasting server id. BelfryServer: `GET /v1/terminals/{id}` and
  `POST /v1/terminals/status` on the TLS API and the local tier, `TerminalStatusLookup`,
  `TerminalRecordStore`, `Caller.canSee(creator:)`, `PTYProvider.terminalRecords(_:)` and
  `keepsTerminalRecords` (defaults: none, false). BelfryShell: `ShellProvider.Configuration.records`,
  `reconcileRecords(at:)`; hand-off state carries `endedAt` and `signal`. BelfryClient /
  BelfryCLIKit: `terminalStatus(_:)`, `terminalStatuses(_:)`. Wire: two new routes and optional
  fields; nothing removed. `ServerInfo.capabilities` gains `terminals.status` (every server),
  `terminals.records` (belfry-host) and `server.instanceID` (belfry-host), so a client comparing the
  list as a whole sees the extra entries.

- 2026-12-11 (#0096): named server instances. BelfryProtocol: `BelfryInstance` (tag rules, fixed
  port blocks, labels), `BelfryInstanceConfig`, `BelfryInstanceRunning`, `BelfryInstanceRegistry`,
  `BelfryServiceDefinition`, `InstanceServiceManager` / `InstanceServicePlan`,
  `ServerInfo.instance` (optional), `BelfryStatusReport.instance` (optional),
  `BelfryServiceTXT.instance` (TXT `instance=<tag>`; missing or not a valid tag decodes as nil),
  `ServerCapability.serverInstance` (`"server.instance"`, listed when `instance` is set). Wire:
  optional fields and a TXT key; nothing removed; `variant` keeps its meaning (`beta` for the beta
  instance, `prod` for every other). `ServerInfo.instance` is the instance's tag; `instanceID`
  stays one start's random id. BelfryShell: `LaunchAgentServiceManager`, `SystemdServiceManager`,
  `TailscaleCLI.serveStatusJSON()`. BelfryCLIKit: `instances`, `urls`, `instance create|remove`,
  global `--instance`, `BELFRY_INSTANCE`, `TailscaleSnapshot`. **Batty changes:** none required.
  To show "cameron (beta)" and keep one host's servers apart, read `info.instance` (or
  `txt?.instance` in a browser list) when `info.offers(ServerCapability.serverInstance)`; keep
  identifying servers by `KeyPin`, never by the tag. A client comparing `ServerInfo.capabilities`
  as a whole list sees the extra entry.

- 2026-12-11: PIN pairing (issue 0101), see "Pairing": `BelfryPINPairing` and
  `BelfryPINPairingError` (BelfryClient); `/v1/pairing/pin` routes, `PINPairingStartRequest`,
  `PINPairingStartResponse`, `PINPairingShareRequest`, `PINPairingShareResponse`,
  `PINPairingConfirmRequest`, `PINPairingRefusal`, `PINPairingReason`, `ServerCapability.pairingPIN`
  (`pairing.pin`), `BelfryServiceTXT.offersPINPairing` (TXT `pairing=pin`), `LocalPINPairing`,
  `LocalPairingState.pin` and `waitKnown` (BelfryProtocol); `PairingCoordinator` gains
  `serverPublicKey`, `methods` (`PairingMethod`), `Limits.triesPerPIN/pinsPerWindow/pinTryTimeout`,
  events `pinIssued` and `pinTryFailed`, `currentPIN`, `pinRequest`, `startPIN/sharePIN/confirmPIN/
  cancelPIN`, `PINPairingFailure`; `BelfryServer.connectionPublicKey(_:)` and `servedInfo`.
  BelfryClient and BelfryServer now depend on `BelfryPAKE` (swift-crypto). The PIN routes need no
  owner token on an account-bound server (`AccountGate`); everything after pairing still does.
  Code pairing and `BelfryPairing` are unchanged.
- 2026-12-11: **breaking:** code-comparison pairing removed (issue 0102); PIN pairing (issue 0101)
  is the only way to pair. No backward compatibility; existing pairings stay valid (the
  paired-device stores and their format are unchanged, as are unpair and device permissions).
  Removed:
  - Wire: `POST /v1/pairing`, `POST /v1/pairing/{id}/reveal`, `POST /v1/pairing/{id}/confirm`,
    `DELETE /v1/pairing/{id}` (now 404, or 401 first on an account-bound server without a token);
    there was never a `pairing.code` capability or Bonjour TXT entry, so `pairing.pin` and
    `pairing=pin` stay the signal. Local tier: `POST /v1/local/pairing/{id}/confirm` and
    `POST /v1/local/pairing/{id}/reject`; `LocalPairingState.requests` (the field is gone from the
    JSON; `waitKnown` is now just the `pin:` entry and a wait wakes on PIN changes only).
  - BelfryClient: `BelfryPairing`, `BelfryPairingError`.
  - BelfryIdentity: `PairingCode` (`derive`, `makeNonce`, `commitment`, `proofMessage`, `sign`,
    `verify`, `digits`, `nonceLength`).
  - BelfryProtocol: `BelfryPaths.pairing`, `pairing(_:)`, `pairingReveal(_:)`, `pairingConfirm(_:)`;
    `PairingStartRequest`, `PairingStartResponse`, `PairingRevealRequest`; `LocalPairingRequest`,
    `LocalPairingConfirmResponse`, `BelfryLocalAdmin.confirm(_:)`, `reject(_:)`;
    `LocalPairingState.init(open:expiresAt:requests:pin:)` loses `requests:`. `PairingResult` stays
    (the PIN confirm returns it). `BelfryStatusReport.Pairing.waiting` stays and now counts the PIN
    pairing under way (0 or 1).
  - BelfryServer: `PairingMethod` and `PairingCoordinator(...methods:)`, `methods`, `offersCode`
    (PIN pairing is on whenever the coordinator has `serverPublicKey`); `PairingCoordinator.Request`,
    `requests`, `confirm(_:)`, `reject(_:)`, `start(_:connectionPin:)`, `reveal(_:_:)`,
    `clientConfirm(_:)`, `cancel(_:)`; events `request` and `clientConfirmed`;
    `Limits.maxAttempts` (and `Limits.init(maxAttempts:)`); `PairingError` keeps only `cancelled`,
    `expired` and `storeFailed` (the reasons a PIN pairing reports in `.failed`).
    `BelfryHost.Configuration.API.pairingMethods`.
  - BelfryCLIKit: `belfry pair confirm <id>` and `belfry pair reject <id>` (now a usage error);
    `pair` and `pair list` show only the PIN; `LocalTierClient.confirmPairing(_:)`,
    `rejectPairing(_:)`. `belfry-host --pair` prints the PIN instead of asking `[y/N]`.
  - BelfryAppKit: `PairingNotification` (and its Approve/Reject actions and `Response`),
    `PairingNotificationCenter.post(_: PairingNotification)`, `PairingNotifier.update(requests:
    windowFrontmost:)`, `plan`, `Plan`, `answered(_:)`, `handled`, `shown`; `PairingDisplay.code`,
    `awaitingPause`, `closesServerWindow`, `next(after:mayOpen:awaitingApproval:)` (now
    `next(after:mayOpen:)`), `approvedNotice` (now `pairedNotice`). Belfry.app's Pair a Device
    window and notifications show only the PIN.
  **Batty changes:** none beyond #0936, which is PIN-only and no longer calls `BelfryPairing` or
  the code routes.

- 2026-12-17 (#0159): the standalone CLI manifest, see "Installing the CLI":
  `https://belfry.sstools.co/downloads/belfry-cli.json` and `belfry-beta-cli.json` (`version`,
  `url`, `sha256`, `minimumMacOS`, `teamID`, `binary`), written by `release.sh` and checked before
  every deploy; `belfry --version` pinned to one line. No API or wire change. The manifest is live
  once the owner deploys the first release that has it. **Batty changes (#0981):** the Settings
  install described there.

- 2026-12-17: "Compatibility" section: client and host must be compatible, not current; additive
  changes keep the version, a breaking change bumps the version for that path and keeps serving
  the old one. No API or wire change. **Batty changes:** follow the same rule (ignore unknown
  fields; negotiate on versioned names, never app versions).

- 2026-12-17 (#0166): `displaced` gets its own close code, 4004 (`BelfryCloseCode.displaced`),
  instead of sharing 1008 (`policy`); the reason text is unchanged. `BelfryStream.frames` throws
  `BelfryStreamEnd.closed(code: 4004, ...)` (`shouldReconnect == false`). Not a compatibility
  shim: `displaced` (issue 0154) is unreleased and came after BelfryProtocol 0.2.5. "Close codes"
  also lists 4003 (`detached`) now. **Batty changes:** match `displaced` on 4004 (or
  `.closed(code: BelfryCloseCode.displaced, ...)`), not on the reason text; treat it like losing
  control.


- 2026-12-17 (#0164): `BelfryStream` skips a frame that fails to decode
  (`StreamFrame.DecodeError.malformed`, and `.empty`) as it did an unknown kind, so a newer
  server's payload or role no longer ends the stream; it logs only the frame type. No wire change.
  **Batty changes:** none in code (the bump brings it); a client that reads frames itself should
  skip `.malformed` too.


- 2026-12-17 (#0163): one unknown enum value no longer fails a whole response, see
  "Compatibility": `BelfryOpenEnum` (`unknown(String)`, round-trips the raw value) on
  `TerminalKind`, `ControllerPolicy`, `AttentionLevel`, `TerminalRole`, `LimitScope`,
  `SecretScope`, `LocalWebSetupCode.State`, `TerminalOutputFormat`; `TerminalCreator.unknown(type:)`;
  `TerminalState.unknown(String)` with a hand-written coder (same JSON for known states);
  `ControllerPolicy.restrictsControlToCreator`; `KeyedDecodingContainer.decodeKnownIfPresent` /
  `decodeKnown`; `BelfryClient.terminals()` and `terminalStatuses(_:)` decode per record.
  These enums lose their synthesized `RawRepresentable` conformance (`rawValue` and
  `init?(rawValue:)` remain as members), and switches over them need an `.unknown` case. No wire
  change; requests a server acts on still refuse unknown values. **Batty changes:** add
  `.unknown` cases where Batty switches over these types (treat them cautiously, as above);
  nothing else, and a Batty on 0.2.5 is unaffected.


- 2026-12-17 (#0165): every HTTP error body gains a stable `code` beside `error`, see "REST":
  `ErrorBody.code`, `BelfryLimitRefusal` (`code` encoded and `.code`), `PINPairingRefusal.code`;
  constants in `BelfryErrorCode` (BelfryProtocol) with `fallback(status:)` and `code(in:status:)`.
  `BelfryClientError.http` gains `code: String? = nil` (the body's), and `BelfryClientError.code`
  gives the code of any refusal, falling back to the status. Wire: additive (old clients ignore
  `code`). Source: patterns that bind `.http`'s two values (`.http(let status, let message)`)
  need a third (`, _`), and an `.http(status:message:)` built to compare with a thrown error
  needs the code. **Batty changes:** add the third binding where it matches `.http`, and match
  on `code` (`BelfryErrorCode`) instead of English message text.

- 2026-12-17 (#0167): exec hand-off works on Linux too: `belfry handoff`, SIGUSR1 and, through the
  unit's new `ExecReload=/bin/kill -USR1 $MAINPID`, `systemctl --user reload belfry-host@<tag>`
  (`BelfryServiceDefinition.systemdTemplate` and `scripts/linux/belfry-host@.service`). On Linux
  the default binary is argv[0] made absolute (the `ExecStart` path), the state file is O_TMPFILE
  where the filesystem has it, and adopted shells get fresh pidfd exit watches. The 409 "hand-off
  isn't supported on Linux yet" is gone. No API or wire change. A host already running an older
  Linux build still refuses, so the first update to this build is a restart. **Batty changes:**
  none; a Linux server now closes streams with "server restarting" (1013) at an update, as a Mac
  does, and Batty reconnects with replay.

- 2026-12-18 (#0168): client requests, see "Client requests": a process in a terminal can ask the
  client in control of it to open an http or https link. `open/1` in `ServerInfo.capabilities`
  (`ServerCapability.openLink`, last in the list); the controller's `accept=` and `app=` query items
  on `/v1/stream`; frames `clientRequest` 17 (server to the controller only) and `clientReply` 18;
  `POST /v1/local/terminals/{id}/open` (status or control secret) answering
  `OpenLinkResponse {answer: opened|declined|unsupported|noClient|noAnswer, token, client?}`; 429
  `rate_limited` past 5 a minute or while one is pending; `belfry open <url>` (and `belfry <url>`),
  exit 0 only when opened; belfry-host sets `BROWSER` to its CLI in the shells it spawns. Wire:
  additive (old clients never list the token, so they are never sent the frames). Source:
  `CLIFailure` gains `stdout`, `LocalTierError` gains `.unsupported`, `LocalTierClient` gains
  `openLink` (with a default), and `serveStream`, `BelfryServer`, `BelfryLocalServer`,
  `BelfryWebServer`, `LocalTier`, `BelfryClient.stream` and `UnixSocketLocalTierClient.attach` gain
  defaulted parameters. **Batty changes:** list `open/1` (and `app=Batty/<version>`) when attaching
  as controller; handle `clientRequest` frames: re-check the link (http/https only), apply the
  per-host setting (open by default, ask, never), open it in the default browser and answer with
  `clientReply` within 10 s; treat unknown tokens as `unsupported`. A BattyGateway that serves its
  own `BelfryServer` and local tier shares one `ClientRequests` between them.

- 2026-12-19 (#0171): running terminals per creator defaults to 64 (was 32) and the server's user
  can change it: `GET`/`PUT /v1/local/limits` (`BelfryLocalAdmin.limits`, `LocalTerminalLimits`,
  `LocalTerminalLimitsRequest`; the PUT is an admin route), `belfry limits [show]` and `belfry
  limits per-device <N|default>`, and an editable field in Belfry.app Settings; kept in the host's
  `limits.json`, see "Changing running terminals per creator". Wire: additive (new routes and
  types; `BelfryStatusReport.Limits` unchanged). Source: `TerminalLimits.defaultActivePerCreator`,
  `activePerCreatorRange`, `TerminalLimiter.setActivePerCreator(_:save:)` (its `limits` is now a
  computed nonisolated property), `BelfryLocalServer.Configuration.saveLimits` (defaulted),
  `LocalTierClient.terminalLimits()`/`setTerminalLimits(_:)` (with defaults). **Batty changes:**
  none needed; a device may now get up to 64 running terminals before the 429, and should keep
  reading `TerminalUsage.activeLimit` rather than assume a number.

- 2026-12-22 (#0187): client requests of a kind the client defines (`batty/1`), see "Client
  kinds". The owner's rule that a host may ask a client only to show a terminal or open a link was
  replaced by this issue on 2026-12-22. New: `POST /v1/local/terminals/{id}/request` (a caller in
  the terminal's session or descended from its shell, else 409 `not_in_terminal`; the outcome
  follows a 200 head and ends with the connection) and `GET /v1/local/terminals/{id}/controller`;
  `ServerCapability.clientRequests` (`client.requests`); `belfry request`. Wire: additive.
  `clientRequest` (17) gains `body`, `requester`, `wait`, `proceed`, `cancelled` and `reason`, and
  `clientReply` (18) gains `body` and the answers `received` and `done`; only a client that lists a
  client kind is sent any of them, and `open/1` frames are unchanged. A 429 for `open/1` or a
  client kind carries `ErrorBody.reason` (`pending` or `rate`). `clientRequest` and `clientReply`
  frames nesting deeper than 32 levels are malformed. Source: `ClientRequestAnswer` gains
  `received`, `done` and `pending` (an exhaustive `switch` needs them), `BelfryErrorCode.all` gains
  `not_in_terminal`, `ServerInfo.capabilities` gains `client.requests`; the rest is new types,
  defaulted parameters (`ClientRequest`, `ClientRequestReply`, `ErrorBody`, `ClientRequestLimits`,
  `LocalTier`) and `LocalTierClient` methods with defaults. **Batty changes:** to take `batty/1`,
  list it when attaching as controller and follow "On the Batty side" under "Client kinds": answer
  `received` within 10 s, act only after `proceed`, answer `done` within `wait`, withdraw on
  `cancelled`.

- 2026-12-22 (#0182): the document store, see "Documents". New: the data service `documents/1`
  (topics `store` and `collection`; requests `list`, `get`, `put`, `delete`), the local routes
  `GET /v1/local/documents/{collection}` and `GET`/`PUT`/`DELETE
  /v1/local/documents/{collection}/{id}`, `ServerCapability.documents` (`documents`),
  `ServerInfo.documentLimits`, `belfry documents`. belfry-host keeps the store in
  `<data>/documents`. Wire: additive. `DataError` gains an optional `revision`, and a refusal may
  carry the code `conflict`, which older clients decode as `.other("conflict")`; new
  `DataErrorReason` values name the caps and conflicts. Source: `DataErrorCode.conflict` is a
  static `.other` value, not a case, so switches are unchanged; `DataError.init` gains a defaulted
  `revision`; `LocalTier`, `BelfryLocalServer` and `BelfryHost.dataServices` gain defaulted
  `documents` parameters; `LocalTierClient` gains four methods with defaults. **Batty changes:** to
  keep Projects on a host, follow "On the Batty side" under "Documents".

- 2026-12-22 (#0184): the Project format, see "`belfry.projects`" under "Documents" and
  docs/project-format.md (schema: docs/project-format.schema.json). New: `BelfryProject` (with
  `Tab`, `Icon`, `Member`, `Problem`) in BelfryProtocol, `DocumentStore.standardChecks` in
  BelfryServer; belfry-host checks every put to `belfry.projects` and refuses one that isn't a
  valid Project, names another id, or carries a summary that doesn't match, with `badParams` and
  the bad field's path. Wire: puts to `belfry.projects` that were taken before may now be refused;
  nothing else changes, and no released client writes there yet. Source: additive. **Batty
  changes:** write host Projects with `BelfryProject` and send its `summary`; keep Batty-only
  settings under `extensions.batty`.

- 2026-12-22 (#0185): batch create and typed input, see "Batch create". New: `POST
  /v1/terminals/batch` on the device API and the local tier (`BelfryPaths.terminalsBatch`,
  `BatchCreateTerminalsRequest`, `BatchCreateTerminalsResponse`, `BatchCreateResult`), one
  create-rate token per batch of up to 16 with per-item results and no rollback;
  `CreateTerminalRequest.input`, typed after the shell's first output (or a 2 s fallback);
  `ServerCapability.terminalsBatch` (`terminals.batch`) and `terminalsInput` (`terminals.input`);
  `PTYProvider.typesInput` (default false); `TerminalLimiter.createBatch`, `TerminalBatch.create`,
  `LocalTier.createBatch`; `BelfryClient.createBatch`, `LocalTierClient.createBatch` (with a
  default that throws `unsupported`); `ShellProvider.Configuration.typedInputFallback` and
  `typedInputClock`. Wire: additive (a new route, a new optional field, two capability tokens);
  older servers answer the route 404 and ignore `input`. Source: additive. **Batty changes:**
  open several shells with one batch (check `terminals.batch`), send `purpose: interactive` for a
  Project's Tabs, and put a Tab's command in `input` (check `terminals.input`), never in `command`.

- 2026-12-22 (#0016): `controlOthers`, a per-device permission, off by default, see
  "Permissions". With `controlOwn`, a device sees, controls (controller attach, taking control,
  `ifUncontrolled`, input, resize), tags, describes, ends and forgets terminals other devices
  and local clients created; another creator's `creatorOnly` processes stay observe-only. New:
  `DevicePermissions.controlOthers` (bit `1 << 5`, wire name `controlOthers`, in `DeviceInfo`,
  `LocalDevice` and `belfry devices`), `Caller.controlsOthers`, `Caller.mayHold(_:on:)`,
  `LiveStreams.Target`, `LiveStreams.Ticket.target`, `LiveStreams.drop(_:_:kinds:keeping:)`.
  Changed: taking any permission away now closes only the terminal streams the device may no
  longer hold (still every data connection), not all of its terminal streams. Wire: additive (a
  new permission name; older clients ignore it, older servers never list it). Source: additive.
  **Batty changes:** to reconnect a running host Project from another Mac, that Mac needs
  `controlOthers` on the host (`belfry devices permissions <pin> +controlOthers`); check
  `device().permissions` and tell the person, rather than failing, when it is missing.

- 2026-12-22 (#0186): running Projects, see "Running Projects". New: `GET /v1/runs`,
  `POST`/`GET`/`DELETE /v1/projects/{id}/run`, `.../run/members`, `.../run/arrangement`,
  `.../run/slots/{slot}` and `.../restart`, and the same under `/v1/local`;
  `ServerCapability.projectsRuns` (`projects.runs`); `ProjectRuns` (labels `belfry.run`,
  `belfry.project`, `belfry.slot`, `commandsHash`), `RunDefinition`, `RunStartRequest`,
  `RunStartResponse`, `RunStatus`, `RunSlot`, `RunState`, `RunSlotState`, `RunConnection`,
  `RunSnapshotSummary`, `RunIcon`, `RunSummary`, `RunMemberCounts`, `RunList`,
  `RunMembersRequest`, `RunRestartRequest`, `RunArrangementPut`, `RunArrangementResult`,
  `RunEndResponse`, `RunEndResult`, `RunRefusal`, `BelfryPaths`/`BelfryLocalPaths` run paths
  (BelfryProtocol); `RunStore`, `RunCaller`, `RunStoreError`, `BelfryServer(runs:)`,
  `BelfryLocalServer(runs:)`, `LocalTier(runs:)` (BelfryServer); `BelfryHost.runs` and
  `<data>/project-runs.json`; client calls on `BelfryClient` and `LocalTierClient` (defaults throw
  `unsupported`). `TerminalInfo.lastControlledBy` and `TerminalRecord.lastControlledBy`. Changed:
  a create carrying `belfry.run` joins that run, and is refused `conflict` when the run isn't
  running. Events: none; poll `GET /v1/runs`. Wire: additive (new routes, a capability, optional
  fields); older servers answer the routes 404 and leave `lastControlledBy` out. Source:
  additive. **Batty changes:** follow "On the Batty side" under "Running Projects"; keep the
  `reattach` convention there.
- 2026-12-22 (#0196): running Projects, Batty's gaps. Project ids are UUIDs in any case and are
  kept in lowercase (`ProjectRuns.normalizedID`; `isLabelled` ignores case); a non-UUID id is
  `400`. New: `RunStartRequest.labels`, `slotLabels`, `tags` and `arrangement`;
  `RunSlot.command` (for `controlOwn`); `RunSummary.connected` and `lastConnectedAt`;
  `ProjectRuns.reservedLabelPrefix`. Changed: a member that ended and was forgotten or cleaned up
  reads `exited`, not `lost`; a leftover `ending` is settled at start; at the run limit a run that
  ended by itself makes room; a Project with no Tabs is `400`, not `500`; no write undoes another
  made meanwhile. Wire: additive (optional fields); `projectId` in answers is now lowercase.
  Source: additive. **Batty changes:** send `batty.project`/`batty.slot` in `slotLabels`; read
  `RunSlot.command` for a restart's approval; compare Project ids without regard to case.
- 2026-12-22 (#0220, #0221): an end reports a member that vanished meanwhile as `notRunning`
  (it was `refused` and kept the run `running`); a create naming a run that ended because every
  member exited, or is `lost`, is refused `notRunning` (it joined and revived the old run). Wire:
  unchanged shapes. **Batty changes:** none.
- 2026-12-22 (#0188): untrusted JSON is checked for nesting before it is decoded. An `open` or
  `request` whose params nest deeper than `DataFrame.maxParamsDepth` (32) is refused `badParams`
  (`refused` for an open, a `response` error for a request) and the data connection stays up;
  before, such a frame could crash belfry-host. Any other frame, REST or local-tier body and
  stored file nesting deeper than `JSONNesting.maxDepth` (64) is refused as malformed (400
  `invalid_request` for a body, unreadable for a file), and `JSONValue` refuses to decode deeper
  than 64 levels wherever it is decoded. New: `JSONDecoder.decodeUntrusted(_:from:maxDepth:)`,
  `JSONNesting.maxDepth`, `JSONNesting.TooDeep`, `DataFrame.maxParamsDepth`,
  `DataFrame.DecodeError.paramsTooDeep`. Wire: nothing Belfry or Batty sends nests that deep.
  Source: a new `DataFrame.DecodeError` case breaks an exhaustive `switch` over it. **Batty
  changes:** none needed.

- 2026-12-22 (#0192): **reattach keeps terminal modes**; see "Terminal modes on reattach". Every
  non-resume attach puts the client into the program's input modes as of the replay's first byte:
  in `ReplayPosition.restore` (new optional string) for a client that sent `since`, else in a first
  `replay` frame. A `resume` that isn't truncated gets none. `ServerCapability.streamModes`. A
  controller attach gets a new **`inputProgress` frame (kind 19)**, JSON `{written?, accepted?}`,
  for the same client's earlier `sequencedInput` (see "Input progress on reattach");
  `ServerCapability.streamInputProgress`. `belfry-host` keeps **4 MiB** of output per terminal
  (was 1 MiB), `outputKeptBytes` in `limits.json` up to 16 MiB, stated in the new
  `ServerInfo.outputKeptBytes`; a hand-off carries at most 256 MiB of scrollback (see "Output
  kept"). `HandoffState.Terminal` gains `modes`, `inputProgress` and `unwrittenMarks`. New API:
  `TerminalModes`, `InputProgress`, `StreamFrame.inputProgress`, `TerminalAttachment.replayRestore`
  and `inputProgress`, `PTYProvider.restoresModes`, `reportsInputProgress`, `outputKeptBytes`
  (all with defaults). Source: a new `StreamFrame` case breaks an exhaustive `switch` over it.
  **Batty changes:** feed `ReplayPosition.restore` before a non-resume replay, outside the offset
  count; optionally read `inputProgress` to resend only seqs after `accepted`.

- 2026-12-22 (#0202): `ShellProvider` holds a created terminal's `columns` and `rows` to
  `StreamGate.maxGridCells` (4096), as a `resize` already was; a larger size is lowered, not
  refused, and `TerminalInfo` and `geometry` report the grid used. Wire and source: unchanged.
  **Batty changes:** none.

- 2026-12-22 (#0183): `belfry project list|show|add|edit|remove|open|status|end` manages a
  host's saved Projects and runs over the local tier (docs/agent-cli.md). It writes Projects as
  `BelfryProject` with the derived summary, keeping members it doesn't know, and opens a run only
  after a person approved the commands it shows (`definition: {revision}` plus `commandsHash`).
  Wire: unchanged. **Batty changes:** none; Projects the CLI adds have uppercase UUID ids, and a
  run the CLI starts names `local:belfry` (or `$BELFRY_CLIENT`) in `startedBy`.
- 2026-12-22 (#0230, #0231): a start from `definition: {revision}` finds a Project stored under a
  mixed-case id (it looked only for the lowercase and uppercase spellings and answered `changed`);
  `belfry wait --attention` and `belfry status` print attention reasons and status blobs inert.
  Wire: unchanged. **Batty changes:** none.
- 2026-12-22 (#0232): document ids ignore letter case, in every collection. A create whose id
  differs from a stored one only in case is refused 409 `conflict` with the new reason
  `duplicateId` (`DataErrorReason.duplicateId`) and that document's `revision`, so
  `belfry.projects` can no longer hold two documents for one Project, which shared one run. `get`,
  an update, a delete and their retries find a document in any case and answer, like change
  events, in the stored spelling; an update keeps it. A `belfry.projects` body's `id` must equal
  the document id ignoring case. A store that already holds two spellings keeps both; a lookup
  takes the exact spelling, else the first in code-point order. Wire: one new `reason` value,
  additive; a client that doesn't know it treats it as a `conflict`. **Batty changes:** none
  needed; Batty writes lowercase ids and can now read, update and delete Projects the CLI stored
  in uppercase through its lowercase id. Show `duplicateId` like `exists`.
- 2026-12-22 (#0234): `git/1` caps its debounce. Changes that never go quiet (a build, a log)
  are scanned `GitService.maxDebounceMilliseconds` (1 s) after the first change of the burst,
  still held to the spacing and the server's scan slots; before, they deferred the scan forever.
  Wire: one new public constant, no format change. **Batty changes:** none.
- 2026-12-22 (#0236): checked with real repositories: `git add`, commit and checkout in a linked
  worktree or a submodule each cause a scan (they write only into git folders outside its
  toplevel, which the server watches). Fixed: a linked worktree was also rescanned when the main
  worktree staged a file or merged, since the shared git folder's `index` and markers counted;
  now only what worktrees share (`HEAD`, refs) and each worktree's `HEAD` (the worktree list shows
  it) count there. Wire: no change. **Batty changes:** none.
- 2026-12-22 (#0235): every `GitStatusEntry` in a `git/1` snapshot carries `fingerprint`, an
  opaque 16-hex-digit string that changes when what the entry's diff shows may have changed: git's
  HEAD and index object ids for the file, and outside `staged` the working-tree file's size,
  modification time and inode (the stage ids for a conflict). A file that changes again while it
  is listed now sends a snapshot (before, the unchanged list sent nothing); a scan that finds
  nothing new still sends nothing. Wire: one optional field, additive; older servers omit it.
  **Batty changes:** while a diff is open, refetch it when its entry's `fingerprint` differs from
  the one it was fetched under; with no `fingerprint` (an older server), keep today's behavior.
- 2026-12-22 (#0250): a superproject's `git/1` status is rescanned when a submodule commits,
  stages or switches without touching its files (its `index`, `HEAD` and refs under
  `.git/modules/` now count). Wire: no change. **Batty changes:** none.
- 2026-12-23 (#0241): an ended terminal keeps the output a running one does
  (`ServerInfo.outputKeptBytes`, 4 MiB by default) instead of its last 64 KiB. Ended scrollback in
  all is capped at 256 MiB (was 64 MiB); past it the oldest ended terminals are cut to their last
  64 KiB before any is evicted. A hand-off over its 256 MiB budget cuts ended terminals the same
  way before it cuts running ones. See "Limits", "Ended records". New API:
  `EndedTerminalRetention.cuts(_:)` and `Cuts`; `maxTotalBytes` defaults to 256 MiB. Wire:
  unchanged. **Batty changes:** none needed; an ended terminal's `output` and `since` now reach
  as far back as a running one's.

- 2026-12-23 (#0194): **observers hear controller changes**; see "Controller changes". A new
  **`control` frame (kind 20)**, JSON `{controller?, controlledBy?}` (`{}`: nobody controls),
  goes to every attached stream but the new controller's when the terminal's controller is set,
  replaced or goes away (detach, release, a controller that fell behind).
  `ServerCapability.streamControl`. New API: `TerminalControl`, `StreamFrame.control`,
  `PTYProvider.reportsControl` (default false). Source: a new `StreamFrame` case breaks an
  exhaustive `switch` over it. **Batty changes:** on `control`, update the terminal's controller
  and `controlledBy` (and whether it may take control) from the frame.

- 2026-12-23 (#0198): a terminal whose folder exists but can't be entered is refused with `400
  working directory can't be entered`, and one whose folder can't be entered when the shell
  starts (removed or locked after the check) fails with `500 spawnFailed`. Before, the shell started
  in `/` while `workingDirectory` reported the requested folder. Wire unchanged. **Batty changes:**
  none needed; a create that used to start in `/` now fails like a missing folder.

- 2026-12-23 (#0207): a **local-tier create** (`POST /v1/local/terminals`, `belfry create`) now
  starts its process in the host's base environment, the one its shells get
  (`ShellProvider.Configuration.environment`: `HOME`, `USER`, `LOGNAME`, `SHELL`, `PATH`,
  `TERM`, `COLORTERM`, `TERM_PROGRAM`, `LANG`, `TMPDIR` when set, and from belfry-host
  `BELFRY_SOCKET`, `BELFRY_HOST`, `BELFRY_INSTANCE` and the CLI's folder first on `PATH`;
  not `BROWSER`, which stays out of local creates as in #0168), with the request's `environment` layered on top: a value the request sends wins.
  `BELFRY_TERMINAL_ID`, `BELFRY_TERMINAL_NUMBER` and the exported secrets are still set by the
  server last; secret names are never taken from the base. A bare `argv[0]` is looked up on the
  resulting `PATH`. Before, the process got exactly the request's environment. Wire unchanged;
  additive (variables only appear, none change for a caller that sent them). **Batty changes:**
  none needed. A Batty local terminal now also gets any base variable Batty doesn't send, notably
  `BELFRY_SOCKET`, `BELFRY_HOST` and `BELFRY_INSTANCE`; send a variable (an empty
  value counts) to override one.

- 2026-12-23 (#0208): **a terminal created from inside a device's terminal can belong to that
  device**: `belfry create --as-parent`, see "Create as the parent's device" under "Local tier"
  and "Permissions". New: `LocalCreateRequest.asParent` (wire, omitted when not set) and
  `LocalCreateRequest.parent` (server-set, never on the wire); `TerminalInfo.parent` and
  `TerminalRecord.parent`; `ServerCapability.localCreateAsParent` (`local.createAsParent`, local
  tier only); `LocalTier.create(_:for:secret:caller:)` (defaulted parameters);
  `LocalTierClient.createAsParent(_:secret:)` (default throws `unsupported`). Wire: additive; older
  clients ignore `parent`. **Batty changes:** none required. Batty may group a terminal whose
  `parent` is set under that terminal (its Tab or Pane), and should treat it as its own device's
  terminal only by `creator`, never by `client`: its `client` is the agent's name (`belfry`,
  `dumont`), never `batty`, and it carries none of the parent's labels, so it is never counted as
  a Project's terminal or typed a Project's startup command. `terminal.show` (Batty #1234) can
  open it.

- 2026-12-23 (#0206): on an account-bound server, **`POST /v1/terminals/status` needs only a
  valid token**, as `BelfryClient.terminalStatuses` has always asked (`.signedIn`). Before, the
  gate treated every POST under `/v1/terminals` as a change, so the status read was refused with
  `insufficient_user_authentication` once the sign-in was older than `recentSignIn`, and the
  client's retry with `.recentSignIn(maxAge: 600)` needed a fresh sign-in. The gate now also asks
  a recent sign-in for `PATCH .../tags` and `.../description` and for the `POST`, `PUT` and
  `DELETE` Project-run routes, which `BelfryClient` has always asked for with
  `.recentSignIn(maxAge: nil)` but the server accepted with any sign-in (see "Account binding").
  Wire unchanged. **Batty changes:** none.

- 2026-12-23 (#0199): **a device's data connection past `connectionsPerDevice` replaces its
  oldest** instead of being refused with 1008; see "Data connections per device" under "Limits".
  The oldest closes with 1013 (`BelfryCloseCode.tryAgainLater`) and the new reason
  `BelfryCloseReason.replacedByNewerConnection` (`"replaced by a newer data connection from this
  device"`); `BelfryDataConnectionEnd` reports it as `.restarting(reason:)`, `shouldReconnect ==
  true`. The hand-off refusal is unchanged (1013, `.serverRestarting`). New:
  `BelfryCloseReason.replacedByNewerConnection`, and `.notPaired` and `.notIdentified` naming the
  1008 reasons data connections already sent, byte for byte unchanged. 1008 is no longer sent for
  too many data connections. Wire: no new code; additive. **Batty changes:** none required; a
  1013 already reconnects. Batty up to 1.6.6 ends all of a server's views on any 1008, so with this
  server two network drops within the keepalive no longer end them. Batty 1.6.7's list of final
  1008 reasons (unpaired, owner changed or removed, "not permitted…") stays correct; it may match
  `BelfryCloseReason` constants instead of literals. A connection closed with
  `.replacedByNewerConnection` that Batty still uses means Batty had more than two open to one
  server: reconnect it once, not in a loop.

- 2026-12-23 (#0214): **what became of a terminal's client requests can be read**, so a test (or
  an agent) can tell `noClient` from a client that is attached but didn't list the kind, and see
  each request's stages without a person: `GET /v1/terminals/{id}/requests` on the device API (a
  device that may observe the terminal; 404 otherwise) and the local tier (any local client, no
  secret) answers `ClientRequestState {terminal, controller, requests}`, the controller's
  `ClientControllerInfo` and the last 8 requests (`ClientRequestRecord`: `id`, `kind`, `stage`,
  `answer`, `received`, `reason`, `app`, `createdAt`, `updatedAt`, `steps`), see "Client kinds".
  Never a body, an `open/1` URL or the requester; memory only. `belfry info` shows it in text and
  adds `clientRequests` to its `--json` (the `TerminalInfo` object plus that key);
  `TerminalInfo` itself is unchanged everywhere else. `belfry request --json`'s `answer` is
  documented as the stable outcome word (unchanged since #0187). New: `ClientRequestState`,
  `ClientRequestRecord`, `ClientRequestStep`, `ClientRequestStage`, `ClientRequestHistory`,
  `BelfryPaths.requests(_:)` (BelfryProtocol); `ClientRequests.requestState(of:)`,
  `LocalTier.requestState(_:)` (BelfryServer); `BelfryClient.clientRequestState(_:)`;
  `LocalTierClient.clientRequestState(_:)` (BelfryCLIKit, with a default). Wire: one new
  read-only route; the request channel's frames, routes, answers and behaviour are unchanged.
  **Batty changes:** none required. To test `batty/1` without a person, read
  `belfry info <id> --json` (or the route) after a `belfry request`: `controller.accepts` says
  whether Batty listed the kind, and the request's `steps` and `answer` say how far it got. A
  host without the route answers 404 with no `code`.

- 2026-12-23 (#0215): **a throwaway server for automated tests**: `belfry-host test-server`, also
  `belfry test-server` / `belfry-beta test-server`; see "Test server" in docs/agent-cli.md. It runs
  in a new temporary home on a free `127.0.0.1` port, with no Bonjour, no web UI, a software key
  only in memory (never the Keychain or Secure Enclave) and its own `test-*` instance, refuses a
  home in any Belfry data folder and any existing instance, and with `--json` prints one line:
  `{address, url, port, pin, socket, pid, instance, home, pairingCode, pairingExpiresAt, variant,
  version}`. Its one pairing window takes `pairingCode`. SIGTERM, SIGINT or SIGHUP (and stdin's end
  with `--exit-with-stdin`) end its terminals and delete its home. `hosts pair` gains `--pin
  <code>` (one try, no terminal needed; `-` reads stdin) and `--key-pin <hex>` (refuse any other
  server key). New API: `InMemoryDeviceKeyStore`; `HostConfiguration.API.keyStore` and
  `.presetPIN`; `PairingCoordinator.init(presetPIN:)`; `PINPairing.isPIN`; `TestServer`,
  `TestServerOptions`, `TestServerReady`; `CLIContext.exec` and `BelfryCLI.main(exec:)`. Wire:
  unchanged. **Batty changes:** none required. For end-to-end tests, start `belfry-beta test-server
  --json --exit-with-stdin`, read its line, pair with `BELFRY_CLIENT_HOME` set to a temporary folder
  (`belfry-beta hosts pair <address> --pin <pairingCode> --key-pin <pin>`, or
  `BelfryPINPairing.start` + `submit(pin:)` in-process with a key of the test's own), then point
  Batty at `url` with `pin` as the pinned key. The paired device has the default permissions; to
  see terminals, create them over the API. SIGTERM it when done.

- 2026-12-23 (#0217): **a test server's paired device gets the permissions you name**:
  `belfry-host test-server --permissions <list>` (also through `belfry` / `belfry-beta
  test-server`), comma-separated names as `belfry devices` prints them (`controlOwn`,
  `observeOthers`, `observeLocal`, `mcp`, `logs`, `controlOthers`), or `none`; an unknown name is a
  usage error. Without it, the defaults as before. Only the test server takes it. The `--json`
  ready line gains `permissions` (the list the paired device gets; `[]` for none); every other key
  and `hosts pair --pin`/`--pin -` are unchanged. New API: `TestServerOptions.permissions`,
  `.parsePermissions(_:)`, `TestServerReady.permissions` (optional, nil from an older server),
  `TestServer.permissions`, `HostConfiguration.API.pairedDevicePermissions`,
  `PairingCoordinator.init(newDevicePermissions:)`, `HostOptions.ParseError.unknownPermission`.
  Wire: unchanged. **Batty changes:** none required. To test an observe-only device, start
  `belfry-beta test-server --json --exit-with-stdin --permissions observeOthers`; with
  `observeLocal` the paired device sees terminals made on `socket`.

- 2026-12-23 (#0219): **a test server pairs up to 8 devices**: `belfry-host test-server --devices N`
  (1 to 8, default 1; also through `belfry` / `belfry-beta test-server`) makes N distinct pairing
  codes and keeps its pairing window open until all N devices paired or it ends; each code pairs
  one device (a key of its own), all with `--permissions`. The `--json` ready line gains
  `pairingCodes` (N codes; `pairingCodes[0] == pairingCode`); every other key, `pairingCode`
  included, is unchanged. Codes go in order: pair the device for `pairingCodes[0]` first, then
  the next (PIN pairing is a PAKE, so the server picks the PIN before a try; a code out of turn or
  used already is a wrong PIN). Wrong tries on the codes share one PIN's 3 tries; after the third,
  every unused code is retired. New API: `TestServerOptions.devices`, `TestServerReady.pairingCodes`
  (optional, nil from an older server), `TestServer.pairingCodes`, `HostConfiguration.API.presetPINs`,
  `PairingCoordinator.init(presetPINs:)`. Wire: unchanged. **Batty changes:** none required. To
  test two Macs, start `belfry-beta test-server --json --exit-with-stdin --devices 2 --permissions
  controlOwn` and pair each with its own `BELFRY_CLIENT_HOME`, `pairingCodes[0]` first.

- 2026-12-23 (#0222): **a terminal says which program really runs**: `TerminalInfo.executable`
  (optional string), the absolute path the server exec'd, set by the server for every terminal it
  spawns, never by a client; see `TerminalInfo` under "REST". At most 1024 bytes, no control
  characters, never the arguments. `belfry info` prints `executable: <path>` and `--json` has it.
  New API: `TerminalInfo.executable`, `TerminalInfo.maxExecutableBytes`,
  `TerminalInfo.cleanExecutable(_:)`; the `TerminalInfo` init gains `executable:` (defaulted).
  Wire: additive; older clients ignore it, older servers omit it. **Batty changes:** show
  `executable` in the question before Allow (for example "runs /opt/homebrew/bin/claude"), next to
  or instead of `command`, which is only the creator's display name; when it is nil (an older
  host), say the program is unknown rather than presenting `command` as fact.

- 2026-12-23 (#0223): **nested agents can use `--as-parent`**: a local-tier `asParent` create
  whose `Belfry-Client` is `belfry` (the CLI's default name, the beta CLI's too) is accepted when
  the parent's own `client` is also `belfry`, so an agent `belfry create --as-parent` started can
  start another. `batty` is still always refused, and any other name still may not repeat the
  parent's (`dumont` in a `dumont` terminal stays 400). The `belfry` CLI claims no terminal as its
  own by client name, so the rule's reason (a child must never look like an app's own terminal)
  doesn't apply to it. `belfry context` (inside a terminal) and docs/agent-cli.md say so. Wire:
  unchanged. **Batty changes:** none. Batty still recognises its own terminals by `client ==
  "batty"`, which no as-parent terminal has.

- 2026-12-24 (#0227, #0228): **pings that end on time**: `BelfryStream.ping()` resumes exactly once
  whatever URLSession's pong handler does (it can run twice), throws `CancellationError` when the
  calling task is cancelled, and throws `BelfryStreamClosed` when `close()` is called while it is
  open (or before it starts), or the error `frames` finished with when the stream ends; before, it
  waited for URLSession to give up and could resume its continuation twice. New:
  `BelfryDataConnection.ping()` (`func ping() async throws`), a WebSocket ping on the data
  connection with the same rules; it throws `BelfryDataError.disconnected(end)` once the
  connection has ended (`.disconnected(.closed)` after `close()`). New API: `BelfryStreamClosed`
  (`public struct BelfryStreamClosed: Error, Sendable, Equatable`), `BelfryDataConnection.ping()`.
  Wire: unchanged; servers already answer pings on both. **Batty changes:** ping each stream and
  data connection from one timer (Batty #0921), cancel a ping that outlives its budget, and treat
  `CancellationError` from that timeout as a frozen server (reconnect); `BelfryStreamClosed` and
  `.disconnected(.closed)` are this client's own close and need no action.

- 2026-12-24 (#0237): **a hand-off survives a new image that fails before it serves**: a
  hand-off keeper holds every PTY master and the state until the new image serves; if it crashes,
  exits or hangs first, the next start of the instance takes the terminals back (same ids, pids,
  secrets, scrollback, `instanceID`), see "If the new image fails before it serves". Taken-back
  shells report exit code 129 (their status goes to launchd or init), input in flight at the
  hand-off is dropped rather than typed twice, and `handoffs` starts at 0. `--handoff-check` lists
  features when `BELFRY_HANDOFF_CHECK_FEATURES` is set (`keeper`, `non-child`); new flag
  `--handoff-keeper` (internal, between images). The Linux unit gains `KillMode=process`.
  `belfry handoff` says when a new pid answers that the new image ended (terminals taken back).
  New API: `HandoffKeeper` (BelfryShell), `Handoff.keeperFlag`, `checkFeaturesVariable`,
  `keeperFeature`, `adoptsNonChildrenFeature`, `features`, `featureLine(_:)`, `peekOrphans(fd:)`;
  `Handoff.checkCandidate` returns the features (`@discardableResult`);
  `ShellProvider.adopt(_:children:)`, `adoptOrphans(_:children:)`, `runningNonChildren()`;
  `BelfryHost.adopt(_:recovered:)`, `holdKeeper(_:)`, `releaseKeeper()`,
  `handedOffInstanceID(_:hostPID:)`, `HostOptions.handoffKeeper`; C: `belfry_keeper_spawn`,
  `belfry_keeper_release`, `belfry_keeper_take`, `belfry_pty_session_leader`. Wire: unchanged.
  **Installed hosts:** macOS needs nothing (the LaunchAgent plists are unchanged: the keeper
  leaves the job's process group by itself); on Linux copy the new `belfry-host@.service` (or run
  `belfry instance create <tag> --install` again) and `systemctl --user daemon-reload`, without
  which systemd kills the keeper and every shell with the crashed host. Protection starts with
  the first hand-off *to* this build (the new image keeps itself) and is complete for hand-offs
  *from* it. **Batty changes:** none needed; a terminal taken back keeps its id and secrets, and
  its streams end with "server restarting" as in any hand-off.

- 2026-12-24 (#0229): **a hand-off keeps remembered create answers**: a create repeated with its
  `requestID` after an exec hand-off answers the first create and starts nothing; before, the
  hand-off forgot every answer and the repeat started a second terminal. Each answer keeps what is
  left of its 10 minutes (its age travels with it; the hand-off's own time is measured on the
  monotonic clock). Creates still starting at the hand-off aren't carried. The hand-off state gains
  an optional key; its format number stays 1, so 0.3.0 and 0.4.0 images hand off to this build
  (which then starts with no answers) and this build hands off to them (they ignore the key).
  Also in "Pairing": `BelfryDeviceRefused` doesn't prove a create didn't happen. New API:
  `CreateOnce.Remembered`, `CreateOnce.export()`, `CreateOnce.restore(_:elapsed:)`. Wire:
  unchanged. **Batty changes:** none needed; a repeat after a hand-off (same `instanceID`) is now
  safe, after a restart (new `instanceID`) answers are still gone.

- 2026-12-24 (#0226): **a create can be repeated safely**, see "Repeating a create". New:
  `requestID` (optional string, 1 to 128 printable ASCII without spaces) on `CreateTerminalRequest`,
  `LocalCreateRequest` and `BatchCreateTerminalsRequest` (the whole batch; a batch item carrying
  one is `400`); the capability `terminals.createOnce` (`ServerCapability.terminalsCreateOnce`) on
  the device API and the local tier. A create repeating an id the same caller (device key hash, or
  local client name) used within 10 minutes answers the first create's `201` body and starts
  nothing; a repeat while the first is starting waits for it; a failed create isn't remembered;
  an ended terminal's create still answers with it. Memory only, at most 1024 answers. An invalid
  id is `400 invalid_request`. New API: `CreateRequestID`, `CreateOnce` (BelfryServer),
  `BelfryServer(createOnce:)`, `LocalTier(createOnce:)`, `BelfryClient.createBatch(_:requestID:)`,
  `LocalTierClient.serverInfo()`; `belfry create --request-id`, and `belfry create` sends a new id
  every time. Wire: additive; an older host ignores the field (and starts a second terminal), so
  check the capability before repeating. **Batty changes:** send a new UUID `requestID` with each
  create (and each Project batch) when the host lists `terminals.createOnce`, keep it until the
  answer arrives, and repeat a create whose answer was lost with the same id; without the
  capability, list terminals (by tag or label) before creating again.

- 2026-12-24 (#0225): **an unpaired device is told apart from a bad network**: when the server's
  pinned key matched, this device presented its client certificate, and the connection ended
  before any HTTP answer with `URLError` -1005, -1200 or -1205, `BelfryClient` calls,
  `openDataConnection()`/`dataConnection()` throw `BelfryDeviceRefused`, and `BelfryStream.frames`
  finishes with it; before, all three threw (or finished with) the `URLError`, or, for a data
  connection, `BelfryDataError.disconnected(.failed(code: nil, ...))`. Any failure before the
  certificate was sent (no route, wrong server key, no client certificate asked for) is unchanged.
  It means "most likely unpaired": a network drop mid-handshake can look the same. New API:
  `BelfryDeviceRefused` (`public struct BelfryDeviceRefused: Error, Sendable, Equatable,
  CustomStringConvertible`, `public let code: URLError.Code`). It is a type of its own, not the
  `BelfryClientError.deviceRefused` Batty asked for, nor a new `BelfryStreamEnd` or
  `BelfryDataConnectionEnd` case: Batty switches exhaustively over all three
  (`GatewayCallErrorMapping.swift`, `GatewayDataHub.classify`), so a new case would break its
  build. Wire: unchanged; no host change. **Batty changes:** catch `BelfryDeviceRefused` (from
  calls, stream `frames` and data connections) before the `URLError`/transport mapping, retry once
  if you want to rule out a dropped network, then stop retrying and ask the user to pair this Mac
  again. Until Batty maps it, `GatewayCallError(error)` turns it into `.other(...)`, which the data
  hub treats as final rather than retrying.

- 2026-12-25 (#0244): **a start can adopt or do nothing**: `RunStartRequest.adoptOnly` (optional
  bool) adopts the Project's running terminals as `adopt` does; when none of them runs, the start
  answers `409 conflict` with the new reason `nothingToAdopt` (`RunRefusal.Reason.nothingToAdopt`)
  and creates nothing, whatever the definition and `commandsHash` say (checked before the
  definition is resolved or the hash checked; a live run is still returned with `started: false`).
  `adoptOnly` with `from` is `400`. New capability `projects.runs.adoptOnly`
  (`ServerCapability.projectsRunsAdoptOnly`), on both tiers wherever `projects.runs` is listed.
  `belfry project open` sends `adoptOnly: true` with each adoption and, on `nothingToAdopt`, reads
  the Project again and asks as a plain open. New API: `RunStartRequest.adoptOnly`,
  `RunStartRequest.init(..., adoptOnly:)` (last parameter, defaulted). Wire: additive; an older
  host ignores the field and may start the Project. **Batty changes:** when the host lists
  `projects.runs.adoptOnly`, send `adoptOnly: true` for an adoption instead of a hash that can't
  match, and treat `nothingToAdopt` as "nothing to adopt, nothing started"; keep the deliberate
  hash for hosts without it. The reason was first spelled `nothing_to_adopt`; it was renamed to
  `nothingToAdopt`, camelCase like its siblings (`notLost`, `slotRunning`), before 0.4.2 was
  released; compare with `RunRefusal.Reason.nothingToAdopt` rather than a literal.

- 2026-12-25 (#0239): **a run start can be repeated safely**: `RunStartRequest.requestID`
  (optional, `CreateRequestID`'s rules; invalid is `400`). A repeat with the same id from the same
  caller within 10 minutes gets the first start's status and body and starts, adopts and types
  nothing, even after that run ended; a repeat while it runs waits for it. Failures before a
  terminal was made are forgotten; a start that made its terminals and couldn't store its run
  keeps its `500`. The answers outlast a restart (`<data>/project-run-starts.json`, 0600, a
  `pending` entry written before any terminal is made) and a hand-off (`HostHandoffState.runStarts`).
  A repeat of a start cut off by a restart answers its run when it was stored, else `409 conflict`
  with the new reason `interrupted`. New capability `projects.runs.startOnce`
  (`ServerCapability.projectsRunsStartOnce`) on both tiers. Also: a single create with a
  `requestID` that joins a run (`belfry.run`) whose run then can't be stored still answers `500`,
  but a repeat now gets `201` and that terminal instead of starting a second. New API:
  `RunStartRequest.requestID`, `RunStartRequest.init(..., requestID:)` (last parameter,
  defaulted), `RunRefusal.Reason.interrupted`, `RememberedRunStart`, `RunStore.exportStarts()`,
  `RunStore.restoreStarts(_:elapsed:)`, `RunStore.startsURL`, `RunStore.startsFileName`,
  `RunStore.join(_:by:in:)`, `CreateOnce.AnsweredThenFailed`. Wire: additive; an older host
  ignores the field. **Batty changes:** when the host lists `projects.runs.startOnce`, send a new
  UUID as `requestID` with each start and repeat a start whose answer was lost with the same one;
  handle `interrupted` by reading the run and terminals before asking the user. Follow-up
  (same release): the starts file never holds terminal secrets, so a repeat answered from it after
  a restart has `results` without `terminal` (in memory and across a hand-off they stay); and
  entries past their 10 minutes are dropped from the file when it is read.

- 2026-12-25 (#0242): **typed input waits for the line editor and goes as pastes**:
  `CreateTerminalRequest.input` (and a Project Tab's command) is typed once the shell turns
  bracketed paste on (`ESC[?2004h`), a line at a time as `ESC[200~` line `ESC[201~` then `\r`, each
  line at its own prompt; text after the last newline is pasted, not run; ESC bytes inside a line
  are dropped. Tabs no longer complete and lines over ~1 KB are no longer lost. A shell that never
  turns it on gets keystrokes as before, after `typedInputFallback` (now 3 s) of no output or
  `typedInputFallbackLimit` (10 s) in all, with the old limits. New capability
  `terminals.input.paste` (`ServerCapability.terminalsInputPaste`). New API:
  `PTYProvider.pastesInput` (default false), `ShellProvider.Configuration.typedInputFallbackLimit`,
  `ShellProvider.HandoffState.Terminal.typedInputPasting`. Changed: `typedInputFallback` counts
  quiet time since the latest output rather than time since the spawn, and its default is 3 s.
  Wire: additive. **Batty changes:** when the host lists `terminals.input.paste`, drop the refusal
  of Tab commands with a tab or over 1,000 bytes; keep it for hosts without it.
  Follow-up (same release, from Batty's review): (1) the keystroke fallback no longer types text
  that isn't safe as keys: one with a tab (`tab`), another control byte below `0x20` other than
  `\n`/`\r` or DEL (`controlCharacter`), or over 1,000 bytes in all (`tooLong`) is left untyped
  and reported as `TerminalInfo.inputNotTyped` (`{reason, bytes}`, new `InputNotTyped`), in a
  `metadata` frame (`TerminalMetadata.inputNotTyped`) and as `RunSlot.inputNotTyped`; safe text is
  still typed raw. (2) A line is typed only when the shell itself is the PTY's foreground group as
  its `ESC[?2004h` is read, so a program it runs that turns bracketed paste on gets nothing. New
  API: `InputNotTyped` (`reason`, `bytes`, `Reason.tab`/`.controlCharacter`/`.tooLong`,
  `maxKeystrokeBytes` = 1000, `problem(with:)`), `TerminalInfo.inputNotTyped`,
  `TerminalMetadata.inputNotTyped`, `RunSlot.inputNotTyped` (each a defaulted last init
  parameter). Wire: additive. **Batty changes:** with `terminals.input.paste` drop the limits for
  every shell, and show a Tab whose `inputNotTyped` is set as "command not run" (with the reason).

- 2026-12-25 (#0243): **named controller streams**, see "Named controller streams" under
  "Stream". New `/v1/stream` query items `stream=<uuid>` and `replaces=<uuid>` (both tiers):
  with `ifUncontrolled=1`, control held by another named stream of the caller's own key (or local
  client name) is refused with 4002 unless `replaces` (or `stream`) names it. Control held by an
  unnamed stream, and an attach without `stream`, keep the old behaviour. New fields:
  `TerminalInfo.controllerStream`, `TerminalInfo.lastControllerStream`,
  `TerminalRecord.lastControllerStream`, `TerminalControl.controllerStream`. New capability
  `stream.controllerStream` (`ServerCapability.streamControllerStream`). New API:
  `BelfryPaths.streamName`, `BelfryPaths.replaces`, `ControllerStreamName`,
  `BelfryClient.stream(...stream:replaces:)` (defaulted), `ClientIdentity.controllerStream`,
  `.replacesStream`, `.mayTakeControl(of:)`, `PTYProvider.namesControllerStreams` (default false);
  the `TerminalInfo`, `TerminalRecord` and `TerminalControl` inits take the new fields as
  defaulted last parameters. A provider that implements it checks `mayTakeControl(of:)` in place
  of `isController(of:)` and sets `controllerStream` with `controlledBy`. Wire: additive.
  **Batty changes:** when the host lists `stream.controllerStream`, send `stream=` with each
  controller attach (and `ifUncontrolled=1`), and `replaces=` naming the app's own lost stream when
  taking it back; a 4002 then means the other app (or another key) holds control. Correction
  (same day): the reason given first was wrong. Batty and Batty Beta have had separate device keys
  since 0.2.5; the pairs sharing a key are Batty with the `belfry` CLI and Batty Beta with
  `belfry-beta`. Named streams also let a Tab recognise its own lost stream at once
  (`controllerStream` equal to the name it used) instead of waiting out a grace period. The CLI
  (`belfry control`, `belfry attach --new`, `belfry send`) now names every controller attach with
  a new UUID; an older server ignores the item.

- 2026-12-25 (#0238): **a test server can be handed off, and taken back after a failed image**:
  `belfry-beta handoff --socket <socket>` hands a `test-server` off like any host (same pid; same
  terminals, in-memory key, paired devices, port, home, instance and `instanceID`), and it prints
  its ready line again. `test-server --fail-next-handoff crash|exit|hang` makes the image after the
  next hand-off fail once (the existing `BELFRY_TEST_HANDOFF_FAILURE` failures, test servers only),
  leaving the terminals with the hand-off keeper (#0237). Nothing restarts a test server: the
  caller runs `test-server --json --resume <home>`, which takes them back and serves the same key,
  port and pairings under a new pid. See "Handing off a test server" in docs/agent-cli.md. Only a
  test server's hand-off state carries a key (`HostHandoffState.testServer`, filled only from an
  `InMemoryDeviceKeyStore`); every other host never writes one and refuses a state that has one.
  New ready-line fields: `handoffs`, `takeBacks`, `lastHandoff` (`HandoffOutcome`: `outcome`
  `handedOff` or `takenBack`, `at`, `running`, `ended`, `failed`) and `capabilities`
  (`["testServer.handoff"]`, `ServerCapability.testServerHandoff`, listed there only, not in
  `ServerInfo`). New status fields (`diagnostics --json`, `GET /v1/local/status`, every host):
  `takeBacks` (carried across hand-offs and take-backs) and `lastHandoff`. New API: `HandoffOutcome`,
  `BelfryStatusReport.takeBacks`, `.lastHandoff`, `TestServerOptions.failNextHandoff`, `.resume`,
  `TestServerReady.handoffs`, `.takeBacks`, `.lastHandoff`, `.capabilities`. Wire: additive.
  **Batty changes:** none required. To test that remote Tabs come back after an update: pair with a
  test server, hand it off and wait for the next ready line (`handoffs` one higher); for a failed
  update start it with `--fail-next-handoff`, hand it off, wait for its exit (for `hang`, kill it),
  then start `test-server --json --resume <home>` and wait for its ready line (`takeBacks` one
  higher). The address and key pin stay the same throughout.

- 2026-12-25 (#0252): **an end names its run**: `DELETE .../run` takes an optional `run=<run id>`
  query item next to `membersRevision`, on both tiers. When the Project's run is another one (it
  was ended and started again after the confirmation was read; every run's `membersRevision`
  starts at 1, so that guard alone can't tell), the end answers `409 conflict` with the new reason
  `otherRun` (`RunRefusal.Reason.otherRun`) and ends nothing. An empty `run=` is `400`; without
  the item an end behaves as before. New capability `projects.runs.endNamesRun`
  (`ServerCapability.projectsRunsEndNamesRun`), on both tiers wherever `projects.runs` is listed.
  `belfry project end` sends the id of the run it showed and, on `otherRun`, reads the run again
  and asks (with `--yes` it fails, ending nothing). New API: `BelfryClient.endRun(_:membersRevision:run:)`
  (`run` defaulted to nil), `RunStore.end(_:membersRevision:run:for:)`, and the `LocalTierClient`
  requirement is now `endRun(_:membersRevision:run:)` (an extension keeps
  `endRun(_:membersRevision:)` for callers; conformers implement the new one). Wire: additive; an
  older host ignores the item and ends whichever run is live. **Batty changes:** for End Project,
  when the host lists `projects.runs.endNamesRun`, send the confirmed run's `RunStatus.id` as
  `run` with `endRun(_:membersRevision:run:)`; treat `otherRun` as "the run you named is over;
  another run is there now" (on a repeat after a lost answer, the first End went through) and
  confirm again against the new run before ending it. Keep comparing the run id before sending
  for hosts without it.
- 2026-12-25 (#0251): **a slot restart can be repeated safely**: `RunRestartRequest` gains two
  optional fields, each with its own capability on both tiers wherever `projects.runs` is listed.
  `requestID` (`projects.runs.restartOnce`, `ServerCapability.projectsRunsRestartOnce`) works as a
  start's (#0239): same rules and window, keyed apart from start ids, a repeat gets the first
  restart's `RunStatus` and starts nothing, kept across a restart in
  `<data>/project-run-starts.json` (new key `restarts`; a `pending` entry is written before the
  terminal is made, and a repeat of one cut off by a server restart is `409 conflict`
  `interrupted`) and across a hand-off (`RunStartsHandoff.restarts`, additive). `replaces`
  (`projects.runs.restartReplaces`, `ServerCapability.projectsRunsRestartReplaces`) names the
  terminal the restart replaces: when the slot's terminal is another one (or none) the restart is
  `409 conflict` with the new reason `slotMoved` (`RunRefusal.Reason.slotMoved`) and starts
  nothing; an empty one is `400` (but see the follow-up below: `""` now names an empty slot). New API: `RunRestartRequest(commandsHash:commands:requestID:replaces:)`
  (new parameters defaulted), `RunStore.exportRestarts()`, `RememberedRunStart.slot` and
  `.restarted`. No CLI change: `belfry` doesn't restart slots. Wire: additive; an older host
  ignores both fields and restarts the slot again. **Batty changes:** for Restart, when the host
  lists them, send the slot's terminal id as `replaces` and a new UUID `requestID` per Restart
  (the same one on a retry after a lost answer); on `slotMoved` read the run and attach to the
  slot's terminal; on `interrupted` read the run before offering Restart again.

- 2026-12-25 (#0253): **a start leaves out terminals being ended**: after an end (Batty's "Start
  Project Again"), the Project's terminals take up to about 4 s to exit. A start, `adopt: true`
  or `adoptOnly` in that window now leaves them out instead of counting them as running: it
  never adopts one, `adoptOnly` with only those answers `nothingToAdopt`, and a plain start
  starts the Project while they finish exiting. The mark survives an exec hand-off (the shell
  provider already carried `terminating`). New capability `projects.runs.startSkipsEnding`
  (`ServerCapability.projectsRunsStartSkipsEnding`), on both tiers wherever `projects.runs` is
  listed. New API: `PTYProvider.endingTerminals()` (defaulted to none). Wire: unchanged. **Batty
  changes:** for Start Project Again, when the host lists `projects.runs.startSkipsEnding`, start
  right after the end answers (the old programs may still hold ports or lock files for a few
  seconds; see the follow-up below); without it, wait for the ended run's terminals to exit (or
  retry on `running`) before starting.
- 2026-12-25 (#0254): **a slot shows its folder, and a restart takes a size**: `RunSlot.folder`
  (optional) is the folder a restart of the slot starts its terminal in (the Tab's folder from the
  run's snapshot, else where the slot's terminal started, else the Project's; may begin with `~`;
  nil for a slot this device may not see). `RunRestartRequest` gains optional `client`, `columns`
  and `rows`, applied to the restarted terminal as a start applies them (`client` checked as a
  create's; the provider clamps the grid as for a start); a restart repeated by `requestID` answers the first
  restart's `RunStatus` whatever size it names. New capability `projects.runs.restartSize`
  (`ServerCapability.projectsRunsRestartSize`), on both tiers wherever `projects.runs` is listed;
  `RunSlot.folder` needs none (absent means unknown). New API:
  `RunRestartRequest(commandsHash:commands:requestID:replaces:client:columns:rows:)` and
  `RunSlot(...folder:)` (new parameters defaulted). Wire: additive; an older host omits `folder`
  and ignores the new restart fields, starting the terminal at 80 by 24. **Batty changes:** for
  Restart, when the host lists `projects.runs.restartSize`, send the Tab's `client`, `columns` and
  `rows`; show `RunSlot.folder` when present.

- 2026-12-25 (#0255): **a test server can restart as a real server does**: start it with
  `test-server --json --keep-home`, stop it with SIGTERM (it exits without ending its terminals
  and keeps its home) or SIGKILL, and start it again with `test-server --json --restart <home>`. It
  serves the same key, port, socket, instance, pairings and data (Projects, runs, terminal records,
  remembered run starts and restarts) with none of the terminals: they read `lost`, runs whose
  terminals are gone read `lost`, and a start or restart cut off by the stop answers `409
  interrupted`. Its key is kept for this in `<home>/test-server.json` (0600), only by a test server.
  New ready-line fields: `restarts`, `lastStart` (`start`, `restart`, `handoff`, `resume`) and
  `keepsHome`; `capabilities` adds `testServer.restart` (`ServerCapability.testServerRestart`). New
  API: `TestServerOptions.restart`, `.keepsHome`, `TestServerReady.restarts`, `.lastStart`,
  `.keepsHome`, `TestServerStart`. Wire: additive. See "Restarting a test server" in
  docs/agent-cli.md, which has a script. **Batty changes:** none required; to test a server
  restart, use the sequence there and expect remote Tabs to read lost with the same address and pin.
- 2026-12-25 (#0251, #0252, #0253 follow-ups, from Batty's review): **joins skip dying terminals,
  `replaces: ""` guards an empty slot, the starts file keeps no commands**.
  `POST .../run/members` now refuses a terminal being ended (by an End or `DELETE
  /v1/terminals/{id}`) as not running: `409 conflict`, reason `notRunning`, the ids in
  `terminals` (the refusal it already gave for unlabelled or exited terminals), so a client
  joining labelled running terminals after an End can't add a dying one or bump
  `membersRevision`. A start or adoption asks which terminals are ending before and after it lists
  them and lists them again, so one that begins ending or exits meanwhile is never adopted.
  `RunRestartRequest.replaces: ""` now means "I read the slot empty": `slotMoved` when the slot has
  a terminal, else the restart goes on (it was `400`; same capability,
  `projects.runs.restartReplaces`). `<data>/project-run-starts.json` no longer holds the run's
  `arrangement` or any slot's `command`; a repeat answered from disk after a restart has them nil
  (in memory and across a hand-off, which travels in an unlinked file, the answer stays whole).
  Expired entries now leave the file at every write and every End, as well as when it is read; a
  file from before is rewritten without them when read. Docs: Start Project Again no longer says
  it needs no wait (old programs can hold ports, lock files and terminal-limit room for up to about
  4 s); members ended one by one keep the run `running` until they exit; `otherRun` means the run
  named is over (another run is there), not that nothing ended. New capabilities: none. Wire:
  additive. **Batty changes:** send `replaces: ""` when restarting a slot you read `empty`; treat
  `notRunning` from `POST .../run/members` as "that terminal is going away, don't join it"; don't
  rely on `command` or `arrangement` in a repeated start's or restart's answer (read the run).

## Later: multiplexed connection

Batty's `docs/design/remote-views-belfry.md` proposes one multiplexed WebSocket per client and
server (`/v1/connect`) carrying channels for remote status views, with a `ViewProvider` seam
next to `PTYProvider`. Not built. Terminals stay on `/v1/stream` for the first release. To keep
that open: authentication is per connection (TLS device key, plus the owner's bearer token when
account binding is on), never per stream frame, and `StreamFrame` stays a self-contained payload that a channel
could carry unchanged.

- 2026-12-25 (#0257): **`belfry send --if-uncontrolled`** types only when no other client controls the
  terminal; otherwise it types nothing, the controller keeps control and it exits 5 (`--json`:
  `{"bytes":0,"controlled":true,"id":"<id>"}`). Another named stream of the same client counts as
  another client. A server without `stream.ifUncontrolled` is refused (exit 1) before attaching. New
  API: `ExitCode.controlled`, `LocalTierClient.attachIfUncontrolled(_:secret:)`,
  `LocalTierControlled`. Wire: unchanged, so it works against any server from issue 0078 on.
- 2026-12-25 (#0258): **`TerminalInfo.endedAt`**: when the terminal's process ended, the same time as
  `TerminalRecord.endedAt`, kept across hand-offs; absent while it runs. New capability
  `terminals.endedAt` (`ServerCapability.terminalsEndedAt`). An ended terminal from a server
  without it has no `endedAt`: read `state` to know whether it ended, and
  `GET /v1/terminals/{id}` (`TerminalRecordStatus.endedAt`) for the time. New API:
  `PTYProvider.reportsEndTimes` (default false). Wire: additive. **Batty changes:** show how long
  ago an agent ended from `endedAt`.
- 2026-12-25 (#0259): **the terminal list is pushed**: the data service `terminals/1`, topic `list`, see
  "The list, pushed". New API: `TerminalsService`, `TerminalsListParams`, `TerminalsSnapshot`,
  `TerminalsDataService`, `PTYProvider.terminalChanges()` and `.reportsTerminalChanges` (default
  false: the service isn't offered). `belfry data terminals` prints it. Behavior change: granting a
  device a permission that shows it more terminals (`observeLocal`, `observeOthers`,
  `controlOthers`) now also closes its data connections with 4001 on a server with `terminals/1`,
  as grants that add a service already did. Wire: additive. **Batty changes:** when the server
  lists `terminals/1`, subscribe instead of polling the list every minute
  (`subscribe(_:as: TerminalsSnapshot.self)`; an `interval` of a few seconds is enough for a list),
  and keep polling servers without it.
- 2026-12-26 (#0261): **`terminals/1` before its first release** (no released server has the older
  form): `TerminalsSnapshot` gains `asOf` and `revision`; params gain `activityInterval`; request
  `read`; the default `interval` is 2 s, not 1; the list is read for a subscription when it is due,
  so a resume or a second subscriber never gets old times and a paused one costs nothing. New API:
  `DataChangesPlan`, `DataReadReason`, `DataSubscriptionPlan.init(opened:interval:changes:)`,
  `TerminalsService.read`. **Batty changes:** pass `activityInterval` for "last output N minutes
  ago", take ages from `asOf`, and send `read` after a create or forget.
- 2026-12-26 (#0262): `belfry send --if-uncontrolled --json` names who has control on exit 5:
  `"controlledBy"`, a `TerminalCreator` as in `TerminalInfo`, absent when they have just left.
  What each exit code promises is in `docs/agent-cli.md`. `TerminalInfo.endedAt` is "at the latest" for a
  terminal that ended under a server too old to record it and was then adopted in a hand-off: the
  time of that hand-off. Wire: unchanged.
- 2026-12-27 (#0172): **`volumes/1`**: the server's volumes and their space, see "Volumes: storage".
  New API: `VolumesService`, `VolumesParams`, `VolumesSnapshot`, `Volume`, `VolumeKind`,
  `VolumeState`, `VolumeBus`, `VolumeReader` (`DarwinVolumeReader`, `LinuxVolumeReader`),
  `VolumesDataService`, `DataSubscriptionPlan.nudges`. `belfry data volumes` prints it. The
  capability list gains `volumes/1`. Wire: additive. **Batty changes:** the Storage view's remote
  source (Batty #1009).
- 2026-12-28 (#0278): **`prompts/1`**: the permission prompts on a Mac server's screen, see "Permission
  prompts on the server's screen". New API: `PromptsService`, `PromptsSnapshot`, `PermissionPrompt`,
  `PromptWatcherState`, `PromptOrigin`, `PromptSource`, `PromptKind`, `PromptPermission`,
  `LocalPromptAlerts`; `belfry data prompts`, `belfry prompts [show|on|off]`, `test-server
  --prompt-events`. The capability list of a macOS server gains `prompts/1`. Wire: additive. **Batty
  changes:** the alert (Batty #1354).
- 2027-01-01 (#0278): `prompts/1` gains `PermissionPrompt.confidence` and `PromptsSnapshot.reason`;
  `appName` can come with `PromptOrigin.notKnown`. Prompts whose responsible app has no PID (local
  network) are no longer missed, and a `permission` may have dots. Wire: additive. **Batty changes:**
  the alert's wording (Batty #1354).
