# Releasing Belfry.app

The checklist for a release of Belfry.app: a Developer ID signed, notarized, stapled DMG that
Gatekeeper accepts on a Mac that has never seen it, offered to installed copies by Sparkle, plus
the `belfry` CLI on its own, for Macs that only reach other machines' servers. The
first release is **0.1.0**. The tag `vX.Y.Z` names both the app release and the Swift package
version (`BelfryVersion.string`).

Modeled on Batty's pipeline (`../Batty/scripts/RELEASE.md`), adapted to XcodeGen: `App/project.yml`
generates the gitignored `App/Belfry.xcodeproj`, and every script regenerates it first.

## The scripts

| Script | What it does | Who |
|---|---|---|
| `scripts/preflight.sh` | Every release gate: credentials, build and tests, versions, Sparkle, website, working tree. `--credentials-only` for "can this Mac release". Reads only. | anyone; `--check-sparkle-key` is the owner's |
| `scripts/release.sh` | Archive, export, re-sign the helpers, check every signature, keep the dSYMs, DMG, notarize, staple, verify, the standalone CLI zip (notarized), print the appcast item. | the owner; `--dry-run` anyone |
| `scripts/check-signatures.sh` | Checks every piece of code in an app one by one (used by `release.sh` and `verify-dmg.sh`). | anyone |
| `scripts/verify-dmg.sh` | Gatekeeper, notarization, stapling, the quarantined-download case, and every signature in the app. Reads only. | anyone |
| `scripts/check-cli-zip.sh` | The standalone CLI zip: one file, universal, signed (Developer ID, hardened runtime, timestamp), runs outside the app, and Gatekeeper sees its notarization (online). `--signed-only`, `--adhoc`. Reads only. | anyone |
| `scripts/check-website-version.sh` | The version and DMG link in `index.html`, `download.html` and `llms.txt` against the appcast's newest. Used by `deploy-website.sh` (refuses) and `preflight.sh` (warns). Reads only. | anyone |
| `scripts/check-cli-manifest.sh` | The CLI manifest (`belfry-cli.json`, `belfry-beta-cli.json`): keys, url on the website, team, the binary matching the variant, the zip's hash and contents. Used by `release.sh` and `deploy-website.sh --check`. Reads only. | anyone |
| `scripts/appcast-item.sh` | The Sparkle `<item>`, made from the DMG. Signing reads the Sparkle key. | the owner; `--dry-run` anyone |
| `scripts/build-number.sh` | The build number a release would get now, against the appcast's newest. | anyone |
| `scripts/tag-release.sh` | Annotated `vX.Y.Z` tag from `MARKETING_VERSION`; asks before pushing. | the owner (pushing) |
| `scripts/test-signature-checks.sh` | Proves `check-signatures.sh` catches an unsigned helper, a helper without hardened runtime, an unlisted helper and ad hoc code. | anyone |
| `scripts/test-cli-zip-checks.sh` | Proves `check-cli-zip.sh` catches an unsigned binary, no hardened runtime, one architecture, an extra file, a wrong version and ad hoc code. | anyone |
| `scripts/test-cli-manifest-checks.sh` | Proves `check-cli-manifest.sh` catches a cross-variant binary, a wrong hash, url or team, a missing key and malformed JSON. Needs no build. | anyone |
| `scripts/homebrew-formula.sh` | Writes the Homebrew formula (`Formula/belfry.rb`, `belfry-beta.rb`) from a CLI manifest, into `dist/homebrew/` (`--output`). Writes only the file. | anyone; pushing it to the tap is the owner's |
| `scripts/test-homebrew-formula.sh` | Proves `homebrew-formula.sh` writes a valid formula for each variant and none from a bad manifest (`--brew-style` also runs `brew style`). Needs no build. | anyone |
| `scripts/linux/build.sh` | Cross-compiles `belfry` and `belfry-host` for aarch64 Linux (glibc) on this Mac; `--output DIR` for a folder other than `dist/linux-aarch64`. | anyone |
| `scripts/linux/package.sh` | The Linux packages from those binaries (tar.gz, .deb, .rpm, `SHA256SUMS`) with nfpm, into `dist/linux-packages-X.Y.Z/`. Writes only there. | anyone |
| `scripts/linux/check-packages.sh` | The Linux packages: contents, modes, owners, the unit, names, versions, dependencies, package scripts, `SHA256SUMS`. Reads only. | anyone |
| `scripts/test-linux-package-checks.sh` | Proves `check-packages.sh` catches a wrong version, a missing package, a changed file, a wrong mode, a postinst that enables the unit and a packaged unit running `~/.local/bin`. | anyone |
| `App/build.sh package` | Hands over to `release.sh` (`--sign` → Developer ID, `--notarize` → notarized, neither → `--dry-run`). | as `release.sh` |

The website (`website/`, its `appcast.xml` and `downloads/`, and `scripts/deploy-website.sh`) is
issue 0094.

## Owner or agent

Agents never make or change a certificate, profile or Keychain item, never sign with the
Developer ID identity, never contact Apple's notary service, never push, tag, deploy or publish.

| Step | Who |
|---|---|
| `swift build`, `swift test`, `App/build.sh build prod --release` | agent |
| `scripts/preflight.sh` (any flags but `--check-sparkle-key`) | agent |
| `scripts/release.sh --dry-run`, `scripts/appcast-item.sh --dry-run`, `scripts/verify-dmg.sh`, `scripts/check-cli-zip.sh`, `scripts/check-cli-manifest.sh`, `scripts/test-signature-checks.sh`, `scripts/test-cli-zip-checks.sh`, `scripts/test-cli-manifest-checks.sh`, `scripts/homebrew-formula.sh`, `scripts/test-homebrew-formula.sh`, `scripts/linux/build.sh`, `scripts/linux/package.sh`, `scripts/linux/check-packages.sh`, `scripts/test-linux-package-checks.sh`, the Linux package VM test | agent |
| Confirming the bundle ids, making the Sparkle key, pasting its public key | **owner** |
| `scripts/release.sh` (signs with Developer ID, notarizes) and `--no-notarize` | **owner** |
| `scripts/appcast-item.sh` without `--dry-run` (reads the Sparkle private key) | **owner** |
| Deploying the website | **owner** |
| Creating the Homebrew tap repo, pushing a formula to it | **owner** |
| Pushing the tag, `gh release create` | **owner** |
| Attaching the Linux packages to the GitHub release, putting them on the website | **owner** |

## Credentials

Names and places only; no secret goes in this repo or in a message.

| What | Where | Used by |
|---|---|---|
| Developer ID Application: Brennan Stehling (XV8BAAVZ6V), certificate and private key | login Keychain. The one shared certificate (Batty signs with it too). Never make a new one: a second identity with the same name makes `codesign --sign <name>` ambiguous, and revoking one breaks every app signed with it. | `release.sh`, Manual signing |
| Notary key file `~/.appstoreconnect/AuthKey_<key ID>.p8`, key ID and issuer in `scripts/release-lib.sh` (override: `NOTARY_KEY_PATH`, `NOTARY_KEY_ID`, `NOTARY_ISSUER`; `BELFRY_NOTARY_PROFILE=<name>` uses that notarytool Keychain profile instead) | the App Store Connect API key shared with Batty (Batty's `scripts/notary-auth.sh` and `RELEASE-CREDENTIALS.md`). Works while the screen is locked; a Keychain profile does not. Never copy, print or commit the key | `release.sh` |
| Sparkle EdDSA private key, account `Belfry` | login Keychain, generic password, service `https://sparkle-project.org`, account `Belfry` | `appcast-item.sh` (`sign_update --account Belfry`) |
| Sparkle EdDSA public key | `BELFRY_SU_PUBLIC_ED_KEY` in `App/Config/Prod.xcconfig` (public, committed) | the app (`SUPublicEDKey`) |
| Website deploy access | issue 0094 | `deploy-website.sh` |

`scripts/preflight.sh --credentials-only` checks them on this Mac without reading any secret: it
lists code-signing identities, reads the certificate's expiry, runs `notarytool history` with the
notary login, and looks up the Sparkle key's Keychain item by its attributes. `--check-sparkle-key`
also runs `generate_keys --account Belfry -p` (reads the key, may ask for the Keychain) to compare
its public half with `BELFRY_SU_PUBLIC_ED_KEY`.

## Signing, hardened runtime and entitlements

- **Manual signing only**, with the existing Developer ID Application certificate of team
  `XV8BAAVZ6V`, passed on `release.sh`'s command line (`CODE_SIGN_STYLE=Manual`,
  `CODE_SIGN_IDENTITY="Developer ID Application"`, `DEVELOPMENT_TEAM=XV8BAAVZ6V`). Never
  Automatic signing, never `-allowProvisioningUpdates`. The export is `method developer-id`,
  `signingStyle manual`. Local builds stay ad hoc (`App/Config/App.xcconfig`).
- **No provisioning profile.** Nothing in Belfry uses a restricted entitlement.
- **Hardened runtime on everything** (`--options runtime`), with a secure timestamp.
- **No entitlements, for the app or for `belfry-host` and `belfry`.** The hardened runtime limits
  what a process may do to itself (JIT, unsigned memory, DYLD variables, loading libraries signed
  by another team, being debugged), not what it may start or open:
  - `fork`/`exec` of shells (BelfryPTYShim): allowed. The shells are other executables with their
    own signatures; the runtime isn't inherited.
  - Sockets (the loopback web UI, the paired-device API, the local socket, Bonjour): allowed. Only
    the App Sandbox limits the network, and Belfry is not sandboxed: a terminal server has to run
    whatever its owner runs.
  - Keys: the device key is a CryptoKit Secure Enclave key kept as a file
    (`FileDeviceKeyStore`), turned into a `SecKey` without a Keychain item, which needs no
    entitlement (no `keychain-access-groups`, which would need a profile).
  - Library validation stays on: the helpers link only system libraries, and Sparkle.framework is
    re-signed with our team by the export.
  - No `get-task-allow`: notarization rejects it; `check-signatures.sh` fails on it.
  Batty's broker and host run the same way with no entitlements. Adding one is a reviewed change:
  it changes what the signature promises and what notarization accepts.
- **Re-signing.** The export re-signs the code it knows (Sparkle.framework, its XPC services,
  Autoupdate and Updater.app). Loose Mach-Os in `Contents/Helpers` keep what the Embed phase gave
  them (Batty #0273), so `release.sh` re-signs everything in `Contents/Helpers`, found by scanning
  (not a list), inside out, then the app to refresh its seal.
- **Checking.** `codesign --verify --deep --strict` skips things the notary checks, so
  `check-signatures.sh` checks every bundle and every Mach-O in the app on its own: valid, the
  Developer ID Application authority (not Apple Development: same team, wrong certificate), team
  `XV8BAAVZ6V`, hardened runtime, secure timestamp, no `get-task-allow`; helpers load nothing by
  `@rpath`; the LaunchAgent's `BundleProgram` exists. `release.sh` stops before notarizing if any
  fails.

## Version and build number

- `MARKETING_VERSION` is set **only** in `App/Config/App.xcconfig`. Preflight and `release.sh`
  fail if `App/project.yml`, another xcconfig, the generated project or `App/Config/Info.plist`
  sets it (or `CURRENT_PROJECT_VERSION`). It must equal `BelfryVersion.string`
  (`Sources/BelfryProtocol/Status.swift`): one tag names both.
- **Stay on 0.x (the owner's rule, 2026-12-11).** Bump the minor, then the patch: 0.9.0 is followed by
  0.10.0, never 1.0.0. The major goes to 1 only when the owner says so; until then `preflight.sh` and
  `release.sh` refuse any version >= 1.0.0 unless given `--allow-major`, which only the owner passes.
- Each release's `MARKETING_VERSION` must be greater than the appcast's newest
  `sparkle:shortVersionString`. Bump both places in one commit: `Bump version to X.Y.Z`.
- `CFBundleVersion` (Sparkle's `sparkle:version`) is **stamped by `release.sh`** at archive time
  as UTC `YYYYMMDDHHMM` (Batty #0537), never set by hand; it must be greater than the appcast's
  newest (checked against `website/appcast.xml` and `main`'s copy). The `1` in `App.xcconfig` is
  for local builds. `scripts/build-number.sh` shows the number a release would get now.

## One-time setup (the owner, before 0.1.0)

1. **Confirm the bundle ids**: `co.sstools.Belfry` (Belfry.app) and `co.sstools.Belfry.beta`
   (Belfry Beta.app), and the LaunchAgent labels `co.sstools.Belfry.host` /
   `co.sstools.Belfry.beta.host`. They can't change after release without breaking updates and
   Login Items.
2. **Check the Mac**: `scripts/preflight.sh --credentials-only`. The Developer ID identity and
   the notary key file are already set up on the Macs that release Batty. Never make a new
   certificate.
3. **Make the Sparkle key** (once, ever; on the Mac that releases):

   ```bash
   App/build.sh build prod          # fetches Sparkle, which carries generate_keys and sign_update
   App/build/prod/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys --account Belfry
   ```

   It stores the private key in the login Keychain and prints the public key. Paste the public key
   into `App/Config/Prod.xcconfig` as `BELFRY_SU_PUBLIC_ED_KEY = <key>` and commit it. Then back up
   the private key somewhere safe and offline (`generate_keys --account Belfry -x <file>`; import
   it on another Mac with `-f <file>`), and delete the exported file from the Mac. **Losing it means
   installed copies can never be updated** (they'd have to be reinstalled by hand); leaking it lets
   anyone ship an "update". Confirm with `scripts/preflight.sh --credentials-only --check-sparkle-key`.
4. **The website** (issue 0094) serves `https://belfry.sstools.co/appcast.xml` (the feed in
   `App/Config/Prod.xcconfig`) and `https://belfry.sstools.co/downloads/Belfry-X.Y.Z.dmg`.

## Release steps

0. **Preflight** (agent or owner):

   ```bash
   scripts/preflight.sh
   ```

   Fix every `[x]`; read the `[!]`s. It builds and tests (`--skip-build` to skip), so it takes a
   few minutes. Lines marked `(OWNER)` are the owner's to fix.

1. **Version** (agent or owner): bump `MARKETING_VERSION` in `App/Config/App.xcconfig` and
   `BelfryVersion.string`, commit `Bump version to X.Y.Z`. For 0.1.0 both already say 0.1.0.

2. **Build and tests** (agent): `swift build && swift test` (issue 0088 is a known flake: rerun
   once), `App/build.sh build prod --release`. All green before going on.

3. **Dry run** (agent): the whole pipeline signed ad hoc, into a temporary folder:

   ```bash
   scripts/release.sh --dry-run
   scripts/test-signature-checks.sh <the printed build folder>/release-prod/Export/Belfry.app
   scripts/test-cli-zip-checks.sh <the printed dist folder>/belfry-cli-X.Y.Z.zip
   scripts/test-cli-manifest-checks.sh
   scripts/test-homebrew-formula.sh
   ```

   Before the version is bumped past the appcast's newest, a prod dry run stops at the version
   gate; `--beta` runs the whole pipeline (it makes `belfry-beta-cli-X.Y.Z.zip` and
   `belfry-beta-cli.json`).

4. **Release** (**owner**, from a clean `main`):

   ```bash
   scripts/release.sh
   ```

   Runs `preflight.sh --credentials-only` first and stops if this Mac can't release. Then the
   gates (clean tree, versions, build number, and the whole aarch64 Linux build:
   `linux-compile-check.sh --require-glibc`, which fails when the glibc SDK is missing, so fetch it
   first with `scripts/linux/build.sh`), archive, export, re-sign, signature checks, bundle
   checks (bundle id, versions, `SUFeedURL`, `SUPublicEDKey`), load check, dSYMs, DMG, DMG
   signature, notarization (`notarytool submit --wait`, usually 2-10 minutes), stapling and
   `verify-dmg.sh`. Output:
   - `dist/Belfry-X.Y.Z.dmg`
   - `dist/Belfry-X.Y.Z-<build>-dSYM.zip` and `.txt` (every dSYM, the helpers' included, and
     their UUIDs). Keep them with the release: they're the only way to symbolicate a crash report.
     The archive is also copied to `~/Library/Developer/Xcode/Archives/`.
   - `dist/belfry-cli-X.Y.Z.zip` and `dist/belfry-cli-X.Y.Z.zip.sha256`: the CLI alone, and
     `dist/belfry-cli.json`, its manifest (see "The standalone CLI" below).
   - the appcast item (signed with the Sparkle key).

   `scripts/release.sh --no-notarize` does all but notarization: a signing check, not
   distributable.

5. **Verify** (agent or owner): `scripts/verify-dmg.sh dist/Belfry-X.Y.Z.dmg`. Every check must
   pass, including the quarantined copy.

6. **Try it on a Mac that has never run it** (owner): a new user account or a spare Mac. Open the
   DMG, drag Belfry to Applications, open it: no "unidentified developer" warning, no right-click.

7. **Appcast** (**owner**):

   ```bash
   scripts/appcast-item.sh --insert dist/Belfry-X.Y.Z.dmg
   ```

   Signs the DMG with the Sparkle key, puts the item first in `website/appcast.xml`, and copies
   the DMG to `website/downloads/Belfry-X.Y.Z.dmg`. Fill in the item's `<description>` and the
   changelog entry (`website/changelog.html#vX-Y-Z`), put X.Y.Z in `website/index.html`,
   `website/download.html` (the DMG link too) and `website/llms.txt`, run `scripts/preflight.sh` again (it checks
   the newest item against its DMG).

   Then the standalone CLI, beside the DMG:

   ```bash
   cp dist/belfry-cli-X.Y.Z.zip dist/belfry-cli.json website/downloads/
   chmod 644 website/downloads/belfry-cli-X.Y.Z.zip website/downloads/belfry-cli.json
   scripts/deploy-website.sh --check      # the manifest's keys, url, team and the zip's hash
   ```

   Commit `website/` (the DMG and the zip are gitignored; `belfry-cli.json` is committed, so the
   repo shows which CLI the site offers).

8. **Deploy the website** (**owner**): issue 0094's `scripts/deploy-website.sh` (dry run first).
   Sparkle clients check the feed on their schedule; "Check for Updates" sees it at once. The zip
   goes up with the manifest that names it; afterwards `curl -sI
   https://belfry.sstools.co/downloads/belfry-cli.json` and the zip's url return 200. Batty's
   Settings offers the new CLI from then on.

9. **Homebrew tap** (**owner**: the tap is public; an agent only writes the formula): once the
   zip's url returns 200, write the formula from the manifest and push it to the tap:

   ```bash
   scripts/homebrew-formula.sh dist/belfry-cli.json    # dist/homebrew/Formula/belfry.rb
   ```

   Copy `Formula/belfry.rb` into a clone of the tap repo, run `brew style Formula/belfry.rb` there,
   commit `belfry X.Y.Z` and push. Then `brew update && brew upgrade brennanMKE/tap/belfry` (or
   `brew install` the first time), `brew test belfry` and `brew audit --strict belfry`. Users get
   it with `brew upgrade belfry`. See "Homebrew" below for the tap.

10. **Tag** (**owner** pushes): `scripts/tag-release.sh`, which tags `vX.Y.Z` (annotated) and asks
    before pushing.

11. **GitHub release** (**owner**): from the website copy, so both places serve the same file:

    ```bash
    gh release create vX.Y.Z website/downloads/Belfry-X.Y.Z.dmg website/downloads/belfry-cli-X.Y.Z.zip \
        dist/belfry-cli-X.Y.Z.zip.sha256 --repo brennanMKE/Belfry \
        --verify-tag --title "X.Y.Z" --notes-file dist/release-notes-X.Y.Z.md
    ```

12. **Linux packages** (agent builds and checks; **owner** attaches): see "Linux packages" below.

## The standalone CLI

A Mac that only reaches other machines' servers (a MacBook driving Mac minis and Raspberry Pis)
needs `belfry`, not Belfry.app. `release.sh` makes `dist/belfry-cli-X.Y.Z.zip` (with `--beta`,
`belfry-beta-cli-X.Y.Z.zip`) holding one file, `belfry` (`belfry-beta`), taken from the exported
app's `Contents/Helpers` after the re-sign and `check-signatures.sh`: the same bytes the app ships,
universal (arm64, x86_64), Developer ID, hardened runtime, secure timestamp, no entitlements (its
device key is a Secure Enclave blob in a file, `FileDeviceKeyStore`, which needs none). It links
only system libraries and finds nothing beside itself it can't do without: away from the app,
`belfry-host` isn't found beside it and verbs that start a server fall back to the name on PATH.

- **Notarized, not stapled.** `notarytool submit --wait` sends the zip with the same login as the
  DMG. A bare Mach-O has nowhere to hold a ticket, so there is no staple step: Gatekeeper looks the
  ticket up online the first time a quarantined copy runs. A Mac that's offline at that moment
  can't confirm it and refuses a quarantined copy; Homebrew installs don't quarantine.
- **Checked** by `check-cli-zip.sh`: one top-level entry, universal, `codesign --verify --strict`,
  hardened runtime, Developer ID authority and team, timestamp, no `get-task-allow`, no
  `@rpath` loads, `--version` prints the release's version when run from a temporary folder, and
  `spctl --assess --type execute` reports `source=Notarized Developer ID` (spctl calls any command
  line tool "rejected... does not seem to be an app"; the source line is what shows the ticket).
  A `--no-notarize` run checks the signatures only; a dry run makes the same zip signed ad hoc and
  checks it with `--adhoc`.
- **SHA-256** is printed and written to `<zip>.sha256` (`shasum -a 256` format).
- **Manifest** (issue 0159): `release.sh` writes `dist/belfry-cli.json` (`belfry-beta-cli.json`
  with `--beta`) and checks it with `check-cli-manifest.sh --require-zip`:

  ```json
  {"version": "X.Y.Z", "url": "https://belfry.sstools.co/downloads/belfry-cli-X.Y.Z.zip",
   "sha256": "<hex>", "minimumMacOS": "15.0", "teamID": "XV8BAAVZ6V", "binary": "belfry"}
  ```

  `belfry-cli.json` only ever names `belfry`, `belfry-beta-cli.json` only `belfry-beta`; the check
  fails otherwise, and when the zip holds anything but that one binary. Batty's Settings reads it
  to offer the current CLI (docs/batty-integration.md, "Installing the CLI"), so its fields are a
  contract: don't rename or drop one.
- **Published on the website** (owner): the zip and the manifest go in `website/downloads/`, next
  to the DMGs (step 7), and up with the deploy (step 8):
  `https://belfry.sstools.co/downloads/belfry-cli-X.Y.Z.zip` and
  `https://belfry.sstools.co/downloads/belfry-cli.json`. That url is the one the manifest and the
  Homebrew formula (issue 0156) name. The GitHub release attaches the same zip as a mirror (step
  11); nothing points at it. `deploy-website.sh --check` checks every `belfry*-cli.json` there: its
  keys, url and team, and, when the zip is beside it, the hash (a missing zip is a warning, as for
  older DMGs, which live on the server alone). A Beta CLI, when the owner publishes one, goes up
  the same way as `belfry-beta-cli-X.Y.Z.zip` and `belfry-beta-cli.json`; the Beta DMG is still
  never published.
- **Recovery**: rejected: `xcrun notarytool log <id> --key <key file> --key-id <key ID> --issuer <issuer>` (release.sh prints it); the DMG is
  already done, so fix and re-run `release.sh` (new build number), or, if only the CLI check
  failed on the Gatekeeper source right after acceptance, re-run `scripts/check-cli-zip.sh
  dist/belfry-cli-X.Y.Z.zip` once the ticket has propagated.

## Homebrew

`brew install brennanMKE/tap/belfry` (and `belfry-beta`), `brew upgrade belfry` to update (issue
0156). The formula comes from the manifest (`scripts/homebrew-formula.sh`), so it names the same
url on belfry.sstools.co and the same SHA-256 as Batty's Settings install. It needs macOS 15
(`depends_on macos: :sequoia`), installs the one binary, its `test do` checks `belfry --version`
prints `belfry X.Y.Z`, and its `livecheck` reads the manifest's `version`. Homebrew doesn't
quarantine what it installs, so the online Gatekeeper check of the unstapled binary doesn't apply.

- **The tap's name is the owner's decision.** Proposed: `brennanMKE/tap`, the GitHub repo
  `brennanMKE/homebrew-tap` (Homebrew adds the `homebrew-` prefix). It is one variable,
  `BELFRY_HOMEBREW_TAP` in `scripts/release-lib.sh`, used in what `homebrew-formula.sh` prints;
  change it there and in this section. Created 2026-12-20 with belfry 0.3.0.
- **Creating and pushing the tap is the owner's** (or with the owner's go-ahead each time): it is
  public. The tap holds `Formula/belfry.rb` and, if a Beta CLI is published, `Formula/belfry-beta.rb`.
- **The tap is shared with PhotonHTTP** (`Formula/photon.rb`, since PhotonHTTP 0.1.0). Clone it fresh or `git pull` before changing `Formula/belfry.rb`, and touch only that file and Belfry's part of the README.
- Don't push a formula before the zip's url returns 200: `brew install` would fail for everyone.
- Later, optionally: the Linux aarch64 `belfry` in the same formula (an `on_linux` block), pointing
  at the Linux tarball ("Linux packages") once it is published.

## Linux packages

Every release also ships Belfry for Linux (issue 0175): `belfry` and `belfry-host` for aarch64
with glibc (Raspberry Pi 5 on Debian 13, Ubuntu 24.04, Fedora), as a tarball for any distro and as
.deb and .rpm packages, all described once in `scripts/linux/nfpm/*.yaml` (nfpm, `brew install
nfpm`). x86_64 comes later: `package.sh --arch x86_64` is ready, but there is no x86_64 Swift SDK
yet. Nothing is signed; apt and dnf repositories (which need a GPG key) are a later owner decision.

1. **Build** (agent): `scripts/linux/build.sh --output dist/linux-aarch64-X.Y.Z` from the release
   commit. It prints the libraries the binaries need and their highest glibc symbol version.
2. **Package** (agent): `scripts/linux/package.sh --input dist/linux-aarch64-X.Y.Z` writes
   `dist/linux-packages-X.Y.Z/`:

   | File | What |
   |---|---|
   | `belfry-X.Y.Z-linux-aarch64.tar.gz` | `belfry`, `belfry-host`, the unit for `~/.local/bin`, `INSTALL.txt`, `LICENSE` |
   | `belfry_X.Y.Z-1_arm64.deb` | `/usr/bin/belfry` |
   | `belfry-host_X.Y.Z-1_arm64.deb` | `/usr/bin/belfry-host`, `/usr/lib/systemd/user/belfry-host@.service`; depends on `belfry (= X.Y.Z-1)` |
   | `belfry-X.Y.Z-1.aarch64.rpm`, `belfry-host-X.Y.Z-1.aarch64.rpm` | the same for Fedora and RHEL |
   | `SHA256SUMS` | every file above |

   The names are nfpm's (`-1` is the package revision; `--release 2` repackages the same version).
   The version is `BelfryVersion.string`; `package.sh` refuses binaries that aren't ELF for the
   arch or don't carry that version. The packaged unit is generated from
   `scripts/linux/belfry-host@.service` with `ExecStart=/usr/bin/belfry-host`, so the two never
   drift. Dependencies: glibc at least the binaries' highest `GLIBC_` symbol version (2.38 for
   0.3.0, so Debian 12's 2.36 is out), OpenSSL 3, zlib, libstdc++ and libgcc, named per format.
   The only package script is belfry-host's postinstall, which prints a hint: installing,
   upgrading or removing never enables, starts, stops or restarts a unit.
3. **Check** (agent): `scripts/linux/check-packages.sh dist/linux-packages-X.Y.Z` (and
   `scripts/test-linux-package-checks.sh dist/linux-packages-X.Y.Z` after changing the checks).
4. **Install test in a Linux VM** (agent, with tart; delete the VMs afterwards): `tart clone
   ghcr.io/cirruslabs/debian:trixie` (and `fedora:42`, `ubuntu:24.04`), `tart run --no-graphics`,
   copy the files in with `tart exec -i <vm> sh -c 'cat > ...'`, then install both packages
   (`sudo apt install ./belfry_*.deb ./belfry-host_*.deb`, `sudo dnf install ./*.rpm`), check both
   `--version`s, `sudo loginctl enable-linger admin`, `systemctl --user enable --now
   belfry-host@prod` (with `XDG_RUNTIME_DIR=/run/user/1000`), `belfry instances`, `belfry create --
   /bin/sleep 600`, install a `--release 2` build over it, `systemctl --user daemon-reload`, `belfry
   handoff --instance prod` (same pid, the terminal still running), `systemctl --user disable --now
   belfry-host@prod`, remove both packages and check nothing is left.
5. **Attach** (**owner**): `gh release upload vX.Y.Z dist/linux-packages-X.Y.Z/* --repo
   brennanMKE/Belfry`. `SHA256SUMS` covers the Linux files only; the DMG and the CLI zip keep their
   own checks.
6. **Website** (**owner**, not yet): the same files under `website/downloads/` and a Linux section
   on `download.html`, waiting on the owner's go-ahead (issue 0175).

## First release (0.1.0) extras

These have never been exercised; do them in this order, Beta first where there's a choice.

- **Bundle ids**: confirmed (one-time setup, step 1).
- **The first real `SMAppService` registration.** Install the release, turn on "Run belfry-host at
  login" in Settings, and allow Belfry in System Settings > General > Login Items. Check
  `launchctl print gui/$(id -u)/co.sstools.Belfry.host` and the Status window.
- **Migration from `scripts/install-agent.sh`.** On a Mac running install-agent.sh's
  `co.sstools.belfry-host`, the prod app removes that agent and moves
  `~/Library/Application Support/Belfry` to `~/Library/Application Support/co.sstools.Belfry`.
  **That ends every shell that agent serves** (no hand-off across the switch), so close them first
  (`belfry status` lists them). The migration has only run against temporary folders. Afterwards,
  the `belfry` CLI outside a Belfry shell still defaults to the old socket (issue 0026, notes).
- **The update hand-off** (issue 0025): unit-tested only. After 0.1.0 is installed and serving
  shells, release 0.1.1 (or point a test copy at a test feed) and update through Sparkle; the
  shells must survive (`belfry status` shows `handoffs` up by one, same pid).
- **Sparkle under hardened runtime**: on the installed 0.1.0, "Check for Updates" opens Sparkle's
  window (no update yet). `verify-dmg.sh` has already checked its XPC services, Autoupdate and
  Updater.app are signed with our team.

## Beta packages

`scripts/release.sh --beta` makes `dist/Belfry-Beta-X.Y.Z.dmg` (Belfry Beta.app,
`co.sstools.Belfry.beta`) the same way, with the build number stamped but no appcast gates:
Belfry Beta has no Sparkle (`App/Config/Beta.xcconfig` keeps the feed and key empty; preflight and
`release.sh` fail if not). `--no-notarize` for a signed Beta to install by hand. Never published.

## Recovery

- **A gate fails before archiving**: nothing was built; fix and re-run.
- **Build number equal to the appcast's newest**: two releases in one minute; re-run next minute.
  Lower: check the clock.
- **`check-signatures.sh` fails after export**: nothing was submitted. The FAIL line names the
  item. Sparkle items not ours: the export didn't re-sign the framework; re-sign Sparkle's nested
  code inside out (Autoupdate, Updater.app, `XPCServices/*.xpc`, then the framework) with
  `--options runtime --timestamp`, keeping `Downloader.xpc`'s entitlements, then the app (see
  Sparkle's documentation, "Code signing"). A helper is wrong: the scan in `release.sh` missed it;
  fix the scan, don't add a special case.
- **Notarization rejected**: `xcrun notarytool log <id> --key <key file> --key-id <key ID> --issuer <issuer>` (release.sh prints it) (the id
  is printed). Usual causes: a binary without hardened runtime or timestamp, `get-task-allow`, an
  unsigned nested binary. Fix, then run `release.sh` again (new build number).
- **`release.sh` stops after notarization** (stapling, verification): `xcrun stapler staple
  dist/Belfry.dmg`, `mv` it to `dist/Belfry-X.Y.Z.dmg`, `scripts/verify-dmg.sh`; or run
  `release.sh` again.
- **The appcast is wrong after deploying**: fix `website/appcast.xml` (regenerate the item with
  `appcast-item.sh`, never hand-edit numbers) and deploy again. A released build can't be
  withdrawn from Macs that installed it; ship a newer one.
- **The Sparkle key is lost**: restore it from the backup (`generate_keys --account Belfry -f
  <file>`). Without a backup, installed copies can't verify new updates; a new key needs a new
  `BELFRY_SU_PUBLIC_ED_KEY` and a manual reinstall by every user.
- **The certificate expires or is revoked**: renew the existing Developer ID certificate in the
  owner's Apple account (owner only). Preflight warns 30 days ahead.
- **`Package.resolved` changed after an app build**: the generated project had no lock file of
  its own, so xcodebuild wrote the app's pins into the package's (issue 0095). `App/build.sh`
  copies the committed `App/Package.resolved` into the project; `release.sh` and `preflight.sh`
  also put the package's file back when it was unmodified before. Otherwise `git checkout --
  Package.resolved`; never commit that change.
- **Bumping Sparkle or a package dependency**: change `exactVersion` in `App/project.yml` (or
  `Package.swift`), run `App/build.sh resolve`, and commit the updated `App/Package.resolved`.
  `release.sh` archives with `-onlyUsePackageVersionsFromResolvedFile`, so a stale
  `App/Package.resolved` fails the release instead of floating. `release.sh` prints the Sparkle
  version it shipped and writes it in the dSYM `.txt`.
- **DMG fails Gatekeeper on the test Mac**: an older unstapled copy may be cached; `spctl
  --reset-default` or log out and in.
