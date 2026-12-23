# Belfry plan

Status (2026-12-08): scaffolded; Phase 0 S1 (identity) and S2 (mutual TLS on loopback) done, and
Phase 1 end-to-end tests pass with real self-signed identities and an in-process echo provider.
S3 (PhotonHTTP peer identity) is done: PhotonHTTP 0.0.2 exposes the client certificate and the
server identifies each device by it (0007). The local tier (0011) runs on a Unix socket with
PhotonHTTP 0.0.3's Unix listener (peer credentials) and HTTP/WebSocket client; `belfry-host` serves it
and the `belfry` CLI uses it. The Batty contract is in
`docs/batty-integration.md`. This file is the plan of record; `docs/background/` holds the Batty design docs it
grew from, which predate the decisions below and are superseded where they disagree.

## What Belfry is

A Swift package that serves PTYs over a secure HTTP API and gives apps a client for it. A belfry
is the tower where bats live: Batty's terminals live in it.

- **Server** (`BelfryServer`): REST for listing, creating and ending terminals, a WebSocket
  stream per attached client, later `/mcp` and a web dashboard. Built on
  [PhotonHTTP](https://github.com/brennanMKE/PhotonHTTP).
- **Client** (`BelfryClient`): the async API Batty uses to discover, pair with, list, create,
  attach to (as controller or observer), detach from and end terminals on another Mac.
- **Belfry never spawns processes.** PTYs come from a `PTYProvider`. In Batty that is a gateway
  executable that talks to BattyHost (Batty's per-user PTY LaunchAgent) over its local socket.
  Belfry has no dependency on Batty; Batty depends on Belfry.

## Decisions so far (user, 2026-12-08)

1. **Transport: HTTPS + WebSocket on PhotonHTTP**, not SSH. Reverses Batty's 2026-12-02 "SSH is
   the transport" decision (`docs/background/remote-pty-hosts.md`).
2. **Certificates: self-signed, trusted by key pinning.** Each Mac has one P-256 identity used
   as both server and client certificate. Trust is the SHA-256 of the peer's public key
   (`KeyPin`), recorded at pairing; hostname, issuer and expiry are ignored, so `.local`, tailnet
   names and bare IPs all work. Mutual TLS is required: unpaired peers fail the TLS handshake
   before any HTTP is parsed.
3. **Pairing** is explicit and confirmed on both screens with a 6-digit code derived from both
   key pins and both nonces (`PairingCode`), so a machine in the middle produces mismatched
   codes. Pairing is possible only while the user has opened it on the server (about 2 minutes,
   rate-limited). *Superseded 2026-12-11 (issues 0101, 0102):* the server shows a 4-digit PIN that
   the user types on the device, checked by SPAKE2+ bound to both TLS keys
   (docs/design/pairing-pin.md); the code comparison and `PairingCode` are gone.
4. **Separate package and repo** (this one), named Belfry. Batty pins a pushed revision.
5. **Web UI** for managing PTYs and seeing their status, served by Belfry.
6. **Observers.** One controller per terminal plus any number of read-only observers. The
   controller's grid is the PTY's grid; observers render at that size.
7. **Close = detach.** Closing a client's view only disconnects; the terminal keeps running
   until someone ends it explicitly.

## Account binding decisions (user, 2026-12-08, issue 0013)

1. **Provider-neutral OpenID Connect.** Belfry verifies standard OIDC tokens (issuer, audience,
   the owner's subject, signature against the issuer's published JWKS, ES256 or RS256) and never
   depends on Portiko. Portiko is the owner's deployment, nothing more.
2. **The issuer is configuration.** The owner's Portiko is reachable from both Macs; its issuer
   URL is not set yet, so it is `OIDCConfiguration.issuer`. Tests use an in-process fake issuer.
3. **Offline:** a paired device keeps working while the issuer is unreachable, until its last
   token expires. Tokens are verified with the cached JWKS (kept in the `AccountStore`, so a
   restart offline still works); no request needs the network.
4. **Step-up:** creating, controlling or changing a terminal (and ending or forgetting one) needs a recent
   sign-in, `auth_time` within `OIDCConfiguration.recentSignIn` (default 10 minutes); listing and
   observing need only a valid token.

Account binding is opt-in (`BelfryServer(account:)`) and covers the TLS API only; BelfryWeb keeps
Tailscale identity plus passkeys. Every remote request then needs both the paired device key and
the owner's bearer token. Contract: docs/batty-integration.md, "Account binding".

## Open decisions (recommendations from the Batty session)

- Separate remote protocol version (`BelfryProtocolVersion`), translated by the gateway to
  BattyHost's local protocol. *Recommended; the scaffold assumes it.*
- Web UI exposure: `tailscale serve` in front (real `*.ts.net` certificate, `Tailscale-User-Login`
  header checked against the owner's tailnet login) plus localhost with a one-time token. No LAN
  web UI, because browsers can't pin a self-signed key. *Recommended.*
- Web UI scope for the prototype: status list plus terminate/detach only; a browser observer
  view later; browser control only with its own permission and a security review. *Recommended.*
- Tailnet discovery probes only peers owned by the same tailnet user by default. *Recommended.*
- Remote MCP (`/mcp`) behind a per-device permission, after terminals work. *Recommended.*
- A `belfry` CLI for agents on the local tier, with per-process control and status secrets, and
  how to give agents context at start: docs/agent-cli.md. *Approved 2026-12-08 (implement all open issues); built in 0014, its Unix socket
  transport in 0011.*
- When a second controller attaches: the first becomes an observer (`StreamFrame.role`).
  *Recommended.*

## Package layout

| Product | Contents | State |
|---|---|---|
| `BelfryProtocol` | REST models, `StreamFrame` binary format, protocol version negotiation, paths, `BelfryServiceTXT` / `DNSTXTRecord` (discovery TXT) | done, tested |
| `BelfryIdentity` | `KeyPin`, `PairedDevice`/permissions, device store protocol, `DeviceIdentity`, `SelfSignedCertificate`, `KeychainDeviceKey` | done and tested, except `KeychainDeviceKey` (needs a signed host with a keychain access group; untested) |
| `BelfryServer` | `PTYProvider`/`TerminalAttachment` seam, `StreamGate` role enforcement, `TerminalLimiter` / `TerminalLimits` / `EndedTerminalRetention` (0020), `BelfryServer` (routes, WebSocket stream, mTLS check, replay ordering), `PairingCoordinator`, `LiveStreams` (unpair drops streams), `Caller` (per-device permissions, 0009), `BelfryAdvertiser` (Bonjour, 0012), `AccountBinding` / `JWKSCache` / `JWT` (OIDC account binding, 0013) | runs end to end over mTLS in tests, the caller identified by its client certificate (0007); new devices pair over TLS while the window is open |
| `BelfryServer` (local tier) | `BelfryLocalServer` (Unix socket in a 0700 folder, peer uid check, `/v1/local` routes, 1 MiB create body), `LocalTier`, `LocalPTYProvider` (0011) | end to end over a real socket in tests; served by `belfry-host` |
| `BelfryShell` | `ShellProvider` (real PTYs through `BelfryPTYShim`; `LocalPTYProvider` for verbatim argv/env and signals), `TerminalStatusFile` | used by `belfry-host`, tested on real PTYs |
| `BelfryCLIKit` / `belfry` | the agent CLI and `UnixSocketLocalTierClient` (PhotonHTTP `HTTPClient` and WebSocket client, server uid checked) | every verb tested in-process and over a real socket |
| `BelfryClient` | `BelfryClient` (URLSession, pinning + client certificate delegate), `BelfryStream`, `BelfryBrowser`, `TailnetStatus`, `DiscoveredServer` (0012), `BelfryTokenProvider` (0013) | runs end to end over mTLS; Bonjour advertise/browse tested on the local-only interface |
| `BelfryWebUI` (to add) | static dashboard assets served by the server | not started |

API, as scaffolded:

- `GET /v1/info` → `ServerInfo` (name, version, protocol range, key hash)
- `GET /v1/device` → `DeviceInfo` (the caller's name, key hash, permission names, usage of its limits)
- `GET /v1/terminals` → `[TerminalInfo]` the caller may see (id, title, cwd, command, pid,
  created, last output, grid, controller, observer count, running/exited, owner)
- `POST /v1/terminals` `CreateTerminalRequest` → `201 CreatedTerminal`; `429` / `503` when a limit
  refuses it (0020)
- `DELETE /v1/terminals/{id}` → `204` (ends the process)
- `GET /v1/stream?terminal=<id>&role=controller|observer` → WebSocket of binary `StreamFrame`s:
  server sends `replay` chunks, `replayEnd`, `geometry`, then live `output`, `geometry`, `exited`,
  `role`, `error`; client sends
  `input`, `resize` (controller only; `StreamGate` refuses them from observers even if a provider
  forgets).

## PhotonHTTP requirements found while scaffolding

1. **Peer identity in handlers.** `TLSConfiguration.ClientAuthentication.verify` can accept or
   reject a client chain, but `ConnectionInfo` doesn't expose the client certificate (or its key)
   to handlers. Belfry needs it to know *which* paired device is calling (ownership, permissions,
   audit). Done in PhotonHTTP 0.0.2: `ConnectionInfo.peerCertificateChain: [[UInt8]]?` (leaf
   first, macOS TCP+TLS only); `BelfryServer.connectionPin` pins the leaf (0007).
2. **WebSocket path parameters.** `WebSocketUpgrade(path:)` matches an exact path, so terminal id
   and role travel in the query. Fine; noting it in case path patterns are added later.
3. Pin PhotonHTTP releases by version (`Package.swift` uses `from: "0.0.3"`).

## Local transport (for Batty 1.6, decided 2026-12-08 with the Batty session)

BattyHost speaks Belfry's protocol over a Unix socket; BattyGateway runs `BelfryServer` on TLS/TCP
with a `PTYProvider` that is a Belfry client of BattyHost. Local-only operations (full spawn spec,
client-chosen ids, opaque client metadata, signals, restore reaping) live in a local tier served
only on the Unix listener; see docs/batty-integration.md, "Local tier". Built in 0011 on
PhotonHTTP 0.0.3:

1. Unix-domain server listener with peer credentials (uid, gid, pid) in `ConnectionInfo`: done
   (`UnixSocketListener`, `ConnectionInfo.peerCredentials`).
2. A public HTTP/1.1 client over TCP, TLS or Unix: done (`HTTPClient`); `belfry` uses it.
3. A WebSocket client: done (`WebSocket.connect(to:)`); `belfry` uses it.
4. Client TLS trust (a verify closure or SPKI pin next to the client `identity`): still open.

With 4, `BelfryClient` can drop URLSession, which also removes the 403 quirk.

Protocol v1 freezes only after the pairing endpoints and the owner/permission fields are in.
Those (0008, 0009) and the agent-PTY items (0010: labels, `creator` replacing `owner`, `kind`,
`creatorOnly`, attention and status, sequenced input with acks, per-process secrets) are built;
frame kinds are only added after the freeze, and clients skip kinds they don't know. Fields are
only added too, each optional on decode: 0109 added `TerminalInfo.client` and `tags`, the create
fields that set them, `PATCH /v1/terminals/{id}/tags` and the `tag`/`client` list filters
(capabilities `terminals.tags`, `terminals.client`; see `docs/batty-integration.md`). 0110 added
`TerminalInfo.description`, set at create and changed with `PATCH /v1/terminals/{id}/description`
(capability `terminals.description`; a cleared one is `descriptionCleared: true` in a metadata
frame). 0111 added `TerminalInfo.lastControlledAt` (no capability: nil from older servers).

## Phases

Work is tracked in [`issues/`](../issues/Issues.md), grouped into milestones (2026-12-08): M0
browser UI on a Mac (0001-0006, 0015), M1 peer identity (0007), M2 protocol v1 freeze
(0008-0010), M3 local socket tier (0011), M4 discovery (0012), M5 account binding (0013), M6
agent CLI (0014). Spikes S1 and S2 and phase 1 are done. M0
came first at the user's request: `belfry-host` with `BelfryShell` (real PTYs) and `BelfryWeb`
(xterm.js UI on loopback behind Tailscale Serve, owner's tailnet login plus passkeys). This
brings the web UI forward from phase 4, with browser control included; its security review is
0006. The list below is the original order.

0. **Spikes**
   - S1 identity (done: `SelfSignedCertificate` is a minimal DER builder, no new dependency;
     `SecIdentityCreate` pairs it with the key; the Secure Enclave path is written but untested
     outside a signed host): generate a P-256 key and a self-signed X.509 certificate (no Security.framework
     API builds certificates; write a minimal DER builder or use `swift-certificates` if a
     dependency is acceptable), wrap as `SecIdentity`, use it as a PhotonHTTP `TLSIdentity` and as
     a URLSession client credential. Try a Secure Enclave key; fall back to a non-exportable
     Keychain key. Keys are app-data Keychain items, never a code-signing identity.
   - S2 mutual TLS end to end on loopback: server rejects an unknown client key during the
     handshake; client rejects a server whose key doesn't match its pin; hostname ignored.
   - S3 PhotonHTTP peer identity (requirement 1), as a PhotonHTTP change (done, 0.0.2; wired in 0007).
1. **Server and client end to end** with an in-memory test provider (an echo terminal) in the
   test target: REST, stream, replay ordering, role enforcement, second controller demotes the
   first, detach keeps the terminal, terminate ends it, protocol mismatch error. No sleeps: await
   `waitUntilRunning`, stream frames and explicit completion signals.
2. **Pairing** (0008, built; over TLS for new devices since 0007): server-side pairing window, nonce
   exchange (the client commits to its nonce first and signs the transcript), code confirmation
   on both sides, paired-device store persisted (`FilePairedDeviceStore`), revoke drops live
   streams, rate limits. See docs/batty-integration.md, "Pairing".
3. **Discovery** (done, 0012): Bonjour `_belfry._tcp` (TXT: protocol version, key-hash prefix), tailnet peers
   from `tailscale status --json` tried on the Belfry port, same-tailnet-user filter. The
   libraries take the status JSON as input and never run `tailscale`. Discovered servers are
   candidates only; trust stays the paired `KeyPin`. Default TLS port decided
   (2026-12-09, 0023): belfry-host's API is on 7622 (beta 7632; `BelfryVariant.apiPort`);
   tailnet candidates still take the port from the caller, since BattyGateway picks its own.
4. **Web UI (status):** list of terminals per server with live status events, Terminate,
   Detach controller. Served behind `tailscale serve` and on localhost with a one-time token.
5. **Batty integration** (in the Batty repo, behind `FeatureFlags.remoteTerminals`): `BattyGateway`
   LaunchAgent implementing `PTYProvider` over BattyHost; BattyHost v2 (roles, fan-out,
   per-client backpressure, `geometry`, ownership so remote terminals survive local restore);
   client UI, Terminals view, `batty remote …` CLI and MCP tools. See
   `docs/background/remote-terminals-prototype.md` for the Batty-side details.
6. **Remote MCP** behind its permission.

## Security notes

- Accepting input from a paired device is remote code execution as the server's user. Every
  device has explicit permissions (`DevicePermissions`), enforced server-side (0009): create and
  control its own terminals (`controlOwn`), observe other devices' (`observeOthers`), observe the
  server user's local terminals (`observeLocal`, opt-in, observe only; decision 3 of
  docs/background/remote-terminals-prototype.md). Nobody controls or ends a terminal another
  device or the local user opened, unless the server's user grants that device `controlOthers`
  (0016, off by default; never another creator's `creatorOnly` agent). Hidden terminals answer 404, refusals 409. A caller the server
  can't identify is refused, never guessed. Rules and wire details: docs/batty-integration.md,
  "Permissions".
- Nothing listens until the host app turns it on (Batty: Settings opt-in, progressive
  disclosure). Bind to LAN and tailnet addresses, never all interfaces by default.
- TLS 1.3 only. Unpaired peers never reach the HTTP parser, except while the server's user has
  a pairing window open; then an unpaired key (the handshake still proves the client holds it)
  reaches only `/v1/info` and the pairing routes. The caller is always the key of the
  connection's client certificate, checked against the store on every request (0007).
- Resources are bounded (0020): running terminals per creator (64 since 0171, changeable by the server's user; of which 16 agents) and per
  server (128), a create rate per creator (6/min, burst 3) and per server (30/min, burst 10), 8
  observers per terminal, and ended records (the same output kept as a running terminal, at most
  256 or 256 MiB, the oldest cut to 64 KiB before any is evicted; 0241). Refusals are 429 with the limit and the caller's usage, or 503 at the provider's own
  ceiling; never 403. `purpose: agent` is client-asserted, so its sub-limit is a budget, not a
  boundary. Contract: docs/batty-integration.md, "Limits".
- A security review of pairing and the server is required before anything ships outside Beta.
