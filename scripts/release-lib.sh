#!/bin/bash
# release-lib.sh: shared by the release scripts. Sourced, never run. See scripts/RELEASE.md.
# shellcheck disable=SC2034  # the constants are read by the scripts that source this file

BELFRY_TEAM_ID="XV8BAAVZ6V"
BELFRY_SIGN_IDENTITY="Developer ID Application: Brennan Stehling (${BELFRY_TEAM_ID})"
# Notary credentials: the App Store Connect key file, so notarizing doesn't depend on the Keychain.
# A Keychain profile can't be read while the Mac's screen is locked, so one is used only when
# BELFRY_NOTARY_PROFILE is set, and neither route falls back to the other. The key file and its
# IDs are the ones Batty uses (Batty's scripts/notary-auth.sh). NOTARY_AUTH holds a path and
# identifiers, never the key's contents.
NOTARY_KEY_ID="${NOTARY_KEY_ID:-DWLP54ACTJ}"
NOTARY_ISSUER="${NOTARY_ISSUER:-69a6de6e-9f19-47e3-e053-5b8c7c11a4d1}"
NOTARY_KEY_PATH="${NOTARY_KEY_PATH:-$HOME/.appstoreconnect/AuthKey_$NOTARY_KEY_ID.p8}"
if [[ -n "${BELFRY_NOTARY_PROFILE:-}" ]]; then
    NOTARY_AUTH=(--keychain-profile "$BELFRY_NOTARY_PROFILE")
    NOTARY_ROUTE="keychain profile '$BELFRY_NOTARY_PROFILE'"
else
    NOTARY_AUTH=(--key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER")
    NOTARY_ROUTE="key file $NOTARY_KEY_PATH (key ID $NOTARY_KEY_ID)"
fi
# Sparkle's generate_keys/sign_update keep the EdDSA private key as a generic password with this
# service and account (`generate_keys --account Belfry`).
BELFRY_SPARKLE_ACCOUNT="Belfry"
BELFRY_SPARKLE_SERVICE="https://sparkle-project.org"
BELFRY_SITE="https://belfry.sstools.co"
BELFRY_FEED_URL="${BELFRY_SITE}/appcast.xml"
# The Homebrew tap (issue 0156): `brew install <tap>/belfry`. The owner's decision; the repo is
# github.com/<owner>/homebrew-<name> for tap <owner>/<name>. Proposed, not yet created.
BELFRY_HOMEBREW_TAP="${BELFRY_HOMEBREW_TAP:-brennanMKE/tap}"

RELEASE_REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_XCCONFIG="$RELEASE_REPO/App/Config/App.xcconfig"
PROD_XCCONFIG="$RELEASE_REPO/App/Config/Prod.xcconfig"
BETA_XCCONFIG="$RELEASE_REPO/App/Config/Beta.xcconfig"
APPCAST="$RELEASE_REPO/website/appcast.xml"

# Value of the first "KEY = value" line for $1 in xcconfig $2, split on the first '=' only (a
# base64 key ends in '='). `$()` (the empty expansion that keeps "//" from starting a comment) is
# removed.
xcconfig_value() {
    grep -E "^$1[[:space:]]*=" "$2" 2>/dev/null | head -1 \
        | sed -E 's/^[^=]*=[[:space:]]*//; s/[[:space:]]*$//; s/\$\(\)//g'
}

marketing_version() {
    xcconfig_value MARKETING_VERSION "$APP_XCCONFIG"
}

# The package's own version (`belfry status`, the host's log); released and tagged with the app.
package_version() {
    sed -nE 's/.*public static let string = "([^"]+)".*/\1/p' "$RELEASE_REPO/Sources/BelfryProtocol/Status.swift" | head -1
}

# Prints 1, 0 or -1 as dotted version $1 is greater than, equal to or less than $2.
# The owner's rule (2026-12-11): Belfry stays on 0.x and bumps the minor (0.9.0 -> 0.10.0); the
# major goes to 1 only when the owner says so, by passing --allow-major.
major_bump_refusal() {
    local version="$1" allow="$2"
    if [[ "${version%%.*}" != 0 && "$allow" != 1 ]]; then
        echo "MARKETING_VERSION $version leaves 0.x: Belfry bumps the minor (0.9.0 -> 0.10.0), never the major, until the owner says so (then pass --allow-major)"
    fi
}

ver_cmp() {
    local a="${1%%-*}" b="${2%%-*}" i x y
    local IFS=.
    # shellcheck disable=SC2206
    local A=($a) B=($b)
    for i in 0 1 2; do
        x="${A[$i]:-0}"; y="${B[$i]:-0}"
        if (( 10#$x > 10#$y )); then echo 1; return; fi
        if (( 10#$x < 10#$y )); then echo -1; return; fi
    done
    echo 0
}

# The release build number (CFBundleVersion, Sparkle's sparkle:version): UTC YYYYMMDDHHMM at
# archive time (Batty #0537), so releases can happen several times a day, once a minute at most.
release_build_number() {
    date -u +%Y%m%d%H%M
}

# The checked-out appcast and main's committed copy, comments removed. Empty when neither exists
# (before the first release, or before website/ exists: issue 0094).
appcast_text() {
    {
        [[ -f "$APPCAST" ]] && cat "$APPCAST"
        if git -C "$RELEASE_REPO" rev-parse --verify -q main >/dev/null 2>&1; then
            git -C "$RELEASE_REPO" show main:website/appcast.xml 2>/dev/null
        fi
        true
    } | perl -0777 -pe 's/<!--.*?-->//gs'
}

newest_appcast_build() {
    appcast_text \
        | grep -oE 'sparkle:version="[0-9]+"|<sparkle:version>[0-9]+<' \
        | grep -oE '[0-9]+' | sort -rn | head -1 || true
}

newest_appcast_version() {
    local newest="" v
    for v in $(appcast_text \
        | grep -oE 'sparkle:shortVersionString="[^"]+"|<sparkle:shortVersionString>[^<]+<' \
        | sed -E 's/.*[">]([^"<]+)["<]$/\1/'); do
        if [[ -z "$newest" || "$(ver_cmp "$v" "$newest")" == 1 ]]; then newest="$v"; fi
    done
    echo "$newest"
}

# Succeeds when $2 is empty or $1 is strictly greater.
build_number_is_newer() {
    [[ -z "$2" ]] && return 0
    (( $1 > $2 ))
}

# sign_update / generate_keys ship as Sparkle's SPM artifacts: in any App/build DerivedData that
# resolved Sparkle (`App/build.sh build prod` once makes one), or Xcode's own DerivedData.
find_sparkle_tool() {
    local name="$1" c
    for c in "$RELEASE_REPO"/App/build/*/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin/"$name" \
             "$RELEASE_REPO"/App/build/*/*/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin/"$name" \
             "$HOME"/Library/Developer/Xcode/DerivedData/Belfry-*/SourcePackages/artifacts/sparkle/Sparkle/bin/"$name"; do
        if [[ -x "$c" ]]; then echo "$c"; return 0; fi
    done
    return 1
}

# Whether the Sparkle private key's Keychain item exists. Reads its attributes only (no -g/-w),
# so it never prompts and never reads the key.
sparkle_key_item_present() {
    security find-generic-password -s "$BELFRY_SPARKLE_SERVICE" -a "$BELFRY_SPARKLE_ACCOUNT" >/dev/null 2>&1
}

# Prints the problems with the working tree for a release, one per line; prints nothing when it
# is fit. Changes to tracked files fail (website/ excepted: the appcast is edited during a
# release), and so do untracked files where the build reads sources. Other untracked files (such
# as another agent's .claude/worktrees) don't go into the app and are ignored.
workspace_problems() {
    local tracked untracked
    tracked=$(git -C "$RELEASE_REPO" status --porcelain --untracked-files=no | sed 's/^...//' | grep -v '^website/' || true)
    untracked=$(git -C "$RELEASE_REPO" ls-files --others --exclude-standard -- Package.swift Package.resolved Sources App || true)
    [[ -n "$tracked" ]] && echo "$tracked" | sed 's/^/changed: /'
    [[ -n "$untracked" ]] && echo "$untracked" | sed 's/^/untracked: /'
    true
}

# Prints where MARKETING_VERSION or CURRENT_PROJECT_VERSION is set besides App/Config/App.xcconfig,
# one per line; nothing when App.xcconfig is the only place. Run `App/build.sh project` first so
# the generated project is current.
version_setting_strays() {
    local f
    for f in "$RELEASE_REPO/App/project.yml" "$RELEASE_REPO"/App/Config/*.xcconfig; do
        [[ "$f" == "$APP_XCCONFIG" ]] && continue
        grep -nE '(MARKETING_VERSION|CURRENT_PROJECT_VERSION)[[:space:]]*[:=]' "$f" 2>/dev/null \
            | sed "s|^|${f#"$RELEASE_REPO"/}:|"
    done
    f="$RELEASE_REPO/App/Belfry.xcodeproj/project.pbxproj"
    if [[ -f "$f" ]]; then
        grep -nE '(MARKETING_VERSION|CURRENT_PROJECT_VERSION) = ' "$f" | sed "s|^|${f#"$RELEASE_REPO"/}:|"
    fi
    f="$RELEASE_REPO/App/Config/Info.plist"
    if ! grep -A1 'CFBundleShortVersionString' "$f" | grep -q '\$(MARKETING_VERSION)'; then
        echo "App/Config/Info.plist: CFBundleShortVersionString is not \$(MARKETING_VERSION)"
    fi
    if ! grep -A1 '<key>CFBundleVersion</key>' "$f" | grep -q '\$(CURRENT_PROJECT_VERSION)'; then
        echo "App/Config/Info.plist: CFBundleVersion is not \$(CURRENT_PROJECT_VERSION)"
    fi
    true
}

# A guard: xcodebuild writes the app's pins into the package's own Package.resolved when the
# generated project has no lock file of its own (issue 0095; App/build.sh copies App/Package.resolved
# in). Callers note whether it was unmodified before a build and, if so, put it back afterwards.
package_resolved_clean() {
    git -C "$RELEASE_REPO" diff --quiet -- Package.resolved
}
restore_package_resolved() {
    if ! package_resolved_clean; then
        git -C "$RELEASE_REPO" checkout -q -- Package.resolved
        echo "    note: put back Package.resolved, which the app build rewrote (issue 0095)"
    fi
}
