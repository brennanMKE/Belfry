# Pairing by PIN: the PAKE

Status: spike result (issue 0099), for the owner and the security review (issue 0105). The
prototype is `PINPairing` in the `BelfryPAKE` target. Nothing on the wire or in the server has
changed; issue 0101 builds the routes.

The owner's goal (2026-12-11): pairing should work like AirPlay with an Apple TV. The server shows a
4-digit PIN and the user types it on the client. 4 digits is only 10,000 values, so the PIN must go
through a password-authenticated key exchange (PAKE). Then a machine in the middle gets at most one
online guess per run and can't test PINs offline. AirPlay and HomeKit use SRP-6a for this. The plan
of record names SPAKE2+ (RFC 9383) over P-256, built from a library, never from hand-written curve
math.

## What was checked

| Option | Platforms | Maturity, maintenance, license | Verdict |
|---|---|---|---|
| **CryptoKit** (macOS 27.2 SDK, Xcode's `CryptoKit.swiftinterface`) | Apple | Apple. No SPAKE, CPace, SRP or OPAQUE type, and no arithmetic on arbitrary P-256 points (only ECDH, ECDSA, HPKE, ML-KEM, ML-DSA, X-Wing). | Not possible |
| **Apple SPI**: `Security.tbd` exports `sec_identity_create_client_SPAKE2PLUSV1_identity` and related functions (TLS 1.3 PAKE). `SecurityFoundation.tbd` exports `SPAKE2Prover`/`SPAKE2Verifier` classes. | Apple only | No public header or Swift interface: these are SPI. They show Apple uses SPAKE2+ itself. | Can't use (private, Apple-only) |
| **swift-crypto public API** (`Crypto`, `CryptoExtras` 5.2.0) | macOS, Linux | Apple, Apache-2.0, active (5.2.0, 2026-11-24). Its OPRF, ARC and hash-to-curve code does use P-256 group operations, but through internal types (`GroupElement`, `OpenSSLCurvePoint` in `ECToolbox`), none of them public. `CCryptoBoringSSL` is not a product; its product line in `Package.swift` is commented out ("used only for symbol mangling"). | Not possible with supported API |
| **swift-crypto's vendored BoringSSL through `import CCryptoBoringSSL`**: BoringSSL's public `EC_POINT`/`BIGNUM` C API | macOS and Linux, the same code (BoringSSL is built from source on both, including the static musl SDK) | BoringSSL (Google, used by Chrome and Android). Constant-time P-256 scalar multiplication. The module is reachable because SwiftPM exposes the module maps of transitive C targets, but swift-crypto doesn't promise it. BoringSSL's own SPAKE2+ (`bssl::spake2plus`, RFC 9383, P-256) is internal C++ (`crypto/spake2plus/internal.h`), so it can't be reached. Its public `CPACE_*` (CPace-X25519, documented as experimental, "do not use in production") and `SPAKE2_*` (draft-02 SPAKE2 over Ed25519) can. | **Chosen** (see below) |
| **libsodium** through swift-sodium's `Clibsodium` product (jedisct1/swift-sodium 0.9.1) | macOS: a prebuilt binary xcframework. Linux: the system `libsodium-dev` through pkg-config, which the static musl SDK lacks and a deploy sysroot would need added. | libsodium is widely used and has been audited; ISC; maintained (pushed 2026-11). Its public ristretto255 API (`crypto_core_ristretto255_add`, `crypto_scalarmult_ristretto255`, `crypto_core_ristretto255_from_hash`) is enough for CPace-ristretto255. The protocol code would still be ours. | Fallback |
| **Pure-Swift EC**: leif-ibsen/SwiftECC | macOS, Linux | MIT, last pushed 2025-04, about 80 stars. BigInt arithmetic, not constant-time, not audited. | Rejected |
| **SRP-6a**: Bouke/SRP | macOS, Linux | MIT, last pushed 2022-11. attaswift BigInt, not constant-time. | Rejected |
| **CPace in Swift**: klolev/swift-cpace | | Describes itself as "very not verified by anyone". | Rejected |
| Writing curve math | | Forbidden by the plan. | Rejected |

No Swift package implements SPAKE2+. Go (`filippo.io/nistec` based), Rust (`pakery-spake2plus`)
and Dart implementations exist.

### SPAKE2+ or CPace

CPace (draft-irtf-cfrg-cpace-21) is the CFRG's recommended balanced PAKE. It is simpler than SPAKE2+:
there are no M and N constants whose discrete logs must be unknown. Our setting is balanced too:
both sides know the PIN, it is fresh, and nothing is stored, so SPAKE2+'s augmented property (a
stolen verifier doesn't give away the password) buys nothing here. But CPace isn't clearly better
for Belfry:

- SPAKE2+ is a published RFC (9383, 2023) with P-256 test vectors. CPace is still a draft, not yet
  an RFC.
- P-256 matches the device keys. CPace-P256 would also need `EC_hash_to_curve_p256_xmd_sha256_sswu`
  from the same unsupported BoringSSL import, so it doesn't avoid that risk.
- Apple uses SPAKE2+ itself (the SPI above, and Matter's PASE). If Apple ever publishes it, the
  Apple side could switch to a native API with the same messages.
- The owner already accepted SPAKE2+.

So: SPAKE2+, keeping CPace (on libsodium) as the fallback.

## The choice

**SPAKE2+, RFC 9383, ciphersuite P256-SHA256-HKDF-SHA256-HMAC-SHA256, with the RFC's M and N.**
The curve arithmetic is BoringSSL's: `EC_POINT_mul`, `EC_POINT_add`, `EC_POINT_invert`,
`EC_POINT_oct2point` (which checks the point is on the curve), `BN_nnmod` and `BN_rand_range_ex`,
from the BoringSSL that swift-crypto vendors. SHA-256, HKDF and HMAC come from `Crypto`, which is
CryptoKit on Apple platforms and swift-crypto elsewhere. The protocol steps are ours, about 150
lines in `Sources/BelfryPAKE/SPAKE2Plus.swift`. They are checked against every value in RFC 9383
Appendix C (L, shareP, shareV, Z, V on both sides, TT, K_main, both confirmation keys, both MACs,
K_shared).

**New dependency:** `apple/swift-crypto`, `.upToNextMinor(from: "5.2.0")`, Apache-2.0. It was
already planned for Linux (docs/design/remote-views.md, section 4). It comes with `apple/swift-asn1`
(Apache-2.0). It is used only by the new `BelfryPAKE` target. `CryptoExtras` is a dependency only
because it is what builds swift-crypto's BoringSSL on Apple platforms. `Crypto` alone builds it only
on Linux.

**Why this route despite the unsupported import:**

- It works identically on macOS and Linux, from one source file, with no system library. It compiles
  in `scripts/linux-compile-check.sh` (the static musl SDK), which libsodium can't do.
- It adds no third-party code beyond swift-crypto, which Belfry needs on Linux anyway, and no binary
  blobs.
- All curve arithmetic is BoringSSL's, which is better reviewed than any Swift alternative.
- The RFC test vectors pin its behaviour. If a swift-crypto update renames or hides the module, the
  build breaks loudly rather than silently.

**The risk:** `CCryptoBoringSSL` isn't swift-crypto API. A minor release could rename its symbol
prefix. A SwiftPM release that enforces product boundaries (explicit modules) could refuse the
import. Mitigations:

- One file imports it.
- The pin stops at the next minor release, so every bump is deliberate and runs the vectors.
- `PINPairing` is the only public surface, so swapping the backend changes nothing above it.

Fallbacks, in order:

1. Ask swift-crypto to expose SPAKE2+ in `CryptoExtras`. BoringSSL already implements it, and
   swift-crypto's contribution rules require new API to sit on BoringSSL.
2. Vend a minimal BoringSSL target ourselves.
3. CPace-ristretto255 on libsodium.

## Roles and inputs

- **Prover = client** (the device where the user types the PIN). **Verifier = server** (it made the
  PIN and shows it). The verifier knows the PIN, so it computes w0, w1 and L = w1*P itself. No
  registration record is stored or sent.
- **Context** (SPAKE2+'s customization string; it starts the transcript):
  `"belfry-pin-pairing-v1 SPAKE2+-P256-SHA256-HKDF-SHA256-HMAC-SHA256"`, then length-prefixed
  `SHA-256(client key)`, `SHA-256(server key)` (the two `KeyPin`s as raw bytes),
  `serverName` (UTF-8) and `pairingID` (UTF-8).
- **idProver** = the client's device public key and **idVerifier** = the server's, each 65 bytes
  X9.63. They come in through the transcript and through w0 and w1.
- Each side takes **both keys from the TLS connection, never from a message body**. The server
  takes the client's key from the connection's leaf client certificate (`connectionPin`). The client
  takes the server's key from the leaf certificate in the handshake. This is what ties the PAKE to
  the mutual-TLS channel.
- **w0, w1**: `w0s || w1s = HKDF-SHA256(ikm: len(pin) || pin || len(idProver) || idProver ||
  len(idVerifier) || idVerifier, salt: SHA-256(Context), info: label + " w0w1", 80 bytes)`. Each
  40-byte half is reduced mod n (bias under 2^-64). The lengths are 8-byte little-endian, as in the
  RFC. RFC 9383 recommends a slow PBKDF, which protects a stored verifier from offline guessing. Here
  nothing is stored and the PIN lives for one window, so a slow function adds only latency. This is
  open question 2.
- **PIN**: 4 ASCII digits from `SystemRandomNumberGenerator`, uniform over 0000–9999
  (`PINPairing.makePIN()`). Anything other than exactly four ASCII digits is refused, including
  full-width and Arabic-Indic digits.

## Message flow (what 0101 builds)

This runs over the existing mutual-TLS pairing connection. While the window is open, the server
admits unpaired keys to `GET /v1/info` and the pairing routes only, as it does now. The route names
are proposals for 0101. Capability: `pairing.pin`.

```
Client (prover)                                         Server (verifier)
  |  POST /v1/pairing/pin { deviceName }                   |  window open? one device per window
  |------------------------------------------------------->|  new PIN, shown in `belfry pair`, the
  |  201 { pairingID, serverName, expiresAt, triesLeft }   |  Pairing window and a notification
  |<-------------------------------------------------------|
  |  (user reads the PIN on the server, types it)          |
  |  Client(pin, context) -> shareP                        |
  |  POST /v1/pairing/pin/{id}/share { share: shareP }     |
  |------------------------------------------------------->|  counts one attempt NOW
  |                                                        |  Server(pin, context, shareP)
  |  200 { share: shareV, confirmation: confirmV }         |
  |<-------------------------------------------------------|
  |  finish(shareV, confirmV): wrong -> stop, retry        |
  |  POST /v1/pairing/pin/{id}/confirm { confirmP }        |
  |------------------------------------------------------->|  verify(confirmP), then store the key
  |  200 PairingResult { serverName, serverKeyHash, ... }  |  and close the window
  |<-------------------------------------------------------|
  |  client stores the server key                          |
```

- **Key confirmation.** It follows RFC 9383 section 3.4. The server sends confirmV =
  HMAC(K_confirmV, shareP) with shareV. The client checks it in constant time (`Client.finish`). Only
  if it matches does the client send confirmP = HMAC(K_confirmP, shareV). The server checks that
  (`Server.verify`), and only then stores the client's key with `DevicePermissions.standard`. The
  client stores the server's key only after confirmV checks out and the server answers 200.
- **An attempt counts when the server answers a share**, not when confirmP arrives. The client
  learns whether its guess was right from confirmV alone, so a client that stops after `share` has
  still used a guess.
- Each attempt is a fresh SPAKE2+ run: new x and y, and a new `Server` value. A confirmation from
  one run fails in any other run (tested).
- `K_shared` isn't needed: TLS already protects the channel. It is returned in case 0101 wants to
  MAC the final `PairingResult`.

## Failure and limit rules

- **Pairing must be open.** The PIN is shown only while `belfry pair` runs or Belfry.app's Pairing
  window is open (plus the notification). Otherwise `POST /v1/pairing/pin` gets `409` "pairing isn't
  open".
- **2-minute window.** It is opened by the user, as now. The PIN dies with the window.
- **One device per window.** The first `POST /v1/pairing/pin` binds the window's PIN to that
  connection's client key. Another key gets `409` until that pairing ends. A completed pairing closes
  the window.
- **3 wrong PINs, then a new PIN.** After three failed attempts on one PIN, the server makes and
  shows a new PIN, and the reply says so (`newPIN: true`, `triesLeft: 3`). The old guesses tell an
  attacker nothing about the new PIN.
- **At most 3 PINs per window.** After 9 failed attempts the window closes and only the user can
  reopen it. Per window, an attacker succeeds with probability at most 9/10,000 (0.09%), and every
  further try needs the user to reopen pairing.
- **Rate limit.** One attempt in flight per pairing ID. `429` for attempts over the limit, as
  `Limits(maxAttempts:)` does now. A malformed share (`invalidShare`) counts as an attempt.
- **Errors (machine-readable, for Batty's PIN screen):**
  - `wrongPIN(triesLeft)`;
  - `newPIN` (the PIN changed; ask again);
  - `windowClosed` (also on expiry and after the PIN limit);
  - `busy` (another device is pairing);
  - `notOpen`.

## What a machine in the middle can and can't do

The attacker sits on the path, terminates TLS with its own key toward each side, and relays or
rewrites messages.

**It can't:**

- **Test PINs offline.** The shares are blinded by w0*M and w0*N with fresh ephemerals. Without
  taking part, a transcript gives no PIN test, and TLS hides the transcript anyway.
- **Relay a run between the real client and server.** Each side's Context and identities contain
  the keys it actually sees on its TLS connection: the client sees the attacker's server key, the
  server sees the attacker's client key. w0, w1 and TT differ, so both confirmations fail (tested:
  swapping either key, or the server name or pairing ID, fails on both sides).
- **Test more than one PIN per run,** or more than 3 per PIN and 9 per window against the server.
- **Pair a key it doesn't hold.** The TLS handshake proves possession of the client key, and the
  server binds that key.
- **Replay** a share or a confirmation into another run.

**It can:**

- **Guess online.** It runs its own PAKE with the server as a client, once per attempt, with success
  at most 3/10,000 per PIN. It can also pose as the server to the real client, getting one guess per
  run the user starts.
- **Deny service.** It can burn the attempts so the window closes, or block traffic.
- **Learn that pairing is open,** and when.

If an online guess does succeed, the attacker's key is paired as `deviceName`. The server's UI must
show each new pairing (name and key hash), and unpair must stay one step. The real client fails at
the same moment, which the user will notice.

## Prototype

- `Sources/BelfryPAKE/SPAKE2Plus.swift`: RFC 9383 over BoringSSL. It is internal, and the only file
  that imports `CCryptoBoringSSL`.
- `Sources/BelfryPAKE/PINPairing.swift`: the Belfry profile. It holds `Context`, `makePIN()`,
  `Client` (`share`, `finish(serverShare:serverConfirmation:)`) and `Server` (`init(pin:context:clientShare:)`,
  `share`, `confirmation`, `verify(clientConfirmation:)`). The errors are `invalidPIN`,
  `invalidPublicKey`, `invalidShare`, `confirmationFailed` and `cryptoFailure`.
- `Tests/BelfryTests/PINPairingTests.swift`:
  - every RFC 9383 P-256/SHA-256 vector;
  - right PIN: both sides agree on confirmations and `K_shared`;
  - wrong PIN fails on both sides;
  - a different client key, server key, server name or pairing ID fails on both sides, as does
    swapping the two keys;
  - fresh shares per run, and confirmations bound to their run;
  - off-curve, identity-forcing, wrong-length and compressed shares are rejected;
  - out-of-range scalars, malformed PINs and malformed keys are rejected.
- `BelfryPAKE` is in `scripts/linux-compile-check.sh` and compiles for aarch64 Linux (static musl
  SDK). It doesn't depend on `BelfryIdentity`, which still needs Security. It takes raw key bytes,
  so 0101 can pass `DeviceIdentity.publicKeyBytes` and the TLS peer's key.
- A clean macOS build now also compiles BoringSSL (several hundred C files, about 15 s on this Mac).

## Open questions for the security review (0105)

1. **The unsupported `import CCryptoBoringSSL`.** Is pinning swift-crypto to a minor release, plus
   the RFC vectors, enough? Or should Belfry first ask swift-crypto for a supported SPAKE2+, or vend
   BoringSSL itself, before this ships outside Beta?
2. **HKDF rather than a slow PBKDF for w0/w1.** The argument is that nothing is stored and the PIN
   is single-use. Is it acceptable?
3. **The RFC's M and N,** or Belfry-specific seeds through RFC 9383 Appendix B? The RFC values are
   what the vectors test, and they are shared with every SPAKE2/SPAKE2+ deployment.
4. **Secret hygiene.** x, w0 and w1 are held in `Data` between steps and not wiped. Only BIGNUMs are
   cleared (`BN_clear_free`). `BN_bin2bn`, `BN_cmp` and `BN_is_zero` run on secret scalars and aren't
   documented as constant-time, though `EC_POINT_mul` is.
5. **The limits.** Is 3 tries per PIN, 3 PINs per window (0.09% per window) enough? Should the CLI
   or Linux offer 6 digits?
6. **The notification** "<device> wants to pair: 1234" can show on the lock screen. Hide the PIN
   there?
7. **Channel binding.** It binds the TLS public keys, not the TLS session. A TLS exporter
   (RFC 8446 section 7.5) in the Context would bind the exact connection. PhotonHTTP doesn't expose
   one today, and URLSession doesn't either.
8. **Should `K_shared` MAC the final `PairingResult`,** or is TLS enough?
9. **Context fields.** The server name in the Context comes from the server's own `201` reply.
   Binding it makes the two sides agree on it, but it doesn't make it trustworthy. Is the name
   needed there at all, or are the key hashes and pairing ID enough?

## Sources

- RFC 9383, SPAKE2+: https://www.rfc-editor.org/rfc/rfc9383
- draft-irtf-cfrg-cpace: https://datatracker.ietf.org/doc/draft-irtf-cfrg-cpace/
- BoringSSL SPAKE2+ (internal): https://boringssl.googlesource.com/boringssl/+/main/crypto/spake2plus/internal.h
  and the commit that added it: https://boringssl.googlesource.com/boringssl/+/2b19cd39ba3adcba04640dfb840666ec1874afcc
- swift-crypto (products, `ECToolbox`, vendored BoringSSL revision 0226f304 in 5.2.0): https://github.com/apple/swift-crypto
- swift-sodium: https://github.com/jedisct1/swift-sodium
