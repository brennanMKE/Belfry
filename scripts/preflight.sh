#!/bin/bash
# preflight.sh: is Belfry ready to release, and can this Mac make the release? Reads only (it
# regenerates the gitignored App/Belfry.xcodeproj and, without --skip-build, builds and tests).
#
#   [ok] passing   [x] failing (exit 1)   [!] warning (exit 0 unless --strict)
#
#   --credentials-only   only "can this Mac sign, notarize and sign the update": the Developer ID
#                        identity, the notary login, the Sparkle key, the tools. What
#                        release.sh runs first. No build, no git.
#   --skip-build         skip swift build, swift test and the Release (-O) app build
#   --beta               for a Belfry Beta package: no Sparkle or appcast gates
#   --no-notarize        don't probe the notary login
#   --check-sparkle-key  THE OWNER'S: also compare the Sparkle private key's public half with
#                        BELFRY_SU_PUBLIC_ED_KEY (runs `generate_keys --account Belfry -p`, which
#                        reads the key and may ask for the Keychain). Without it, only the key's
#                        Keychain item is looked up, attributes only.
#   --allow-dirty        a working tree with changes is a warning, not a failure
#   --strict             warnings fail
#   --allow-major        THE OWNER'S, only when he says so: allow a version >= 1.0.0
#   NOTARY_KEY_PATH, NOTARY_KEY_ID, NOTARY_ISSUER  the App Store Connect key file (the default route)
#   BELFRY_NOTARY_PROFILE  notarize with this notarytool keychain profile instead

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=release-lib.sh
source "$SCRIPT_DIR/release-lib.sh"
REPO="$RELEASE_REPO"

credentials_only=0
skip_build=0
variant=prod
notary=1
check_sparkle_key=0
allow_dirty=0
strict=0
for arg in "$@"; do
    case "$arg" in
        --credentials-only) credentials_only=1; skip_build=1 ;;
        --skip-build) skip_build=1 ;;
        --beta) variant=beta ;;
        --no-notarize) notary=0 ;;
        --check-sparkle-key) check_sparkle_key=1 ;;
        --allow-dirty) allow_dirty=1 ;;
        --strict) strict=1 ;;
        --allow-major) allow_major=1 ;;
        -h|--help) sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "preflight: unknown flag $arg" >&2; exit 2 ;;
    esac
done

fails=0
warns=0
owner_items=()
pass() { echo "  [ok] $1"; }
fail() { echo "  [x]  $1"; fails=$((fails + 1)); }
warn() {
    if (( strict )); then echo "  [x]  $1 (strict)"; fails=$((fails + 1))
    else echo "  [!]  $1"; warns=$((warns + 1)); fi
}
# A failure only the owner can fix (a credential, a key, a decision).
owner() { fail "$1 (OWNER)"; owner_items+=("$1"); }
section() { echo; echo "$1"; }

# --- Credentials --------------------------------------------------------------

section "Credentials"

if grep -qF "\"$BELFRY_SIGN_IDENTITY\"" <<< "$(security find-identity -v -p codesigning 2>/dev/null)"; then
    # -v lists only identities whose private key is here too.
    pass "Developer ID identity with its private key: $BELFRY_SIGN_IDENTITY"
    enddate=$(security find-certificate -c "$BELFRY_SIGN_IDENTITY" -p 2>/dev/null | openssl x509 -noout -enddate 2>/dev/null | sed 's/^notAfter=//')
    end_epoch=$(LC_ALL=C TZ=GMT date -j -f "%b %e %T %Y %Z" "$enddate" +%s 2>/dev/null || true)
    if [[ -n "$end_epoch" ]]; then
        days=$(( (end_epoch - $(date +%s)) / 86400 ))
        if (( days < 0 )); then owner "Developer ID certificate expired ($enddate)"
        elif (( days < 30 )); then warn "Developer ID certificate expires in $days day(s) ($enddate)"
        else pass "Developer ID certificate valid for $days more days"; fi
    else
        warn "could not read the Developer ID certificate's expiry"
    fi
else
    owner "no '$BELFRY_SIGN_IDENTITY' identity with its private key on this Mac (the existing certificate, the same one Batty uses; never make a new one)"
fi

if (( notary )); then
    if [[ -z "${BELFRY_NOTARY_PROFILE:-}" && ! -r "$NOTARY_KEY_PATH" ]]; then
        owner "can't read the notary key file $NOTARY_KEY_PATH (shared with Batty; see scripts/RELEASE.md, Credentials)"
    elif xcrun notarytool history "${NOTARY_AUTH[@]}" >/dev/null 2>&1; then
        pass "notarytool login: $NOTARY_ROUTE"
    elif [[ -n "${BELFRY_NOTARY_PROFILE:-}" ]]; then
        owner "notarytool $NOTARY_ROUTE missing or not working (a Keychain profile can't be read while the screen is locked; unset BELFRY_NOTARY_PROFILE to use the key file)"
    else
        owner "notarytool can't log in with $NOTARY_ROUTE (see scripts/RELEASE.md, Credentials)"
    fi
else
    pass "notary login not probed (--no-notarize)"
fi

for tool in xcodebuild codesign hdiutil spctl xmllint ditto openssl perl git; do
    if command -v "$tool" >/dev/null 2>&1; then pass "$tool"; else fail "$tool not on PATH (Xcode / Command Line Tools)"; fi
done
for tool in notarytool stapler dsymutil dwarfdump; do
    if xcrun --find "$tool" >/dev/null 2>&1; then pass "xcrun $tool"; else fail "xcrun $tool missing (needs Xcode)"; fi
done
for tool in xcodegen create-dmg; do
    if command -v "$tool" >/dev/null 2>&1; then pass "$tool"; else fail "$tool not on PATH: brew install $tool"; fi
done

if [[ $variant == prod ]]; then
    sign_update=$(find_sparkle_tool sign_update) || sign_update=""
    if [[ -n "$sign_update" ]]; then
        pass "Sparkle sign_update (${sign_update#"$REPO"/})"
    else
        warn "Sparkle sign_update not found: App/build.sh build prod (once) fetches it; appcast-item.sh needs it"
    fi
    pub_key=$(xcconfig_value BELFRY_SU_PUBLIC_ED_KEY "$PROD_XCCONFIG")
    if sparkle_key_item_present; then
        pass "Sparkle EdDSA private key in the Keychain (account '$BELFRY_SPARKLE_ACCOUNT'; attributes only)"
    else
        owner "no Sparkle EdDSA private key in the Keychain for account '$BELFRY_SPARKLE_ACCOUNT': generate_keys --account $BELFRY_SPARKLE_ACCOUNT (or -f to import the backup); see scripts/RELEASE.md, Sparkle key"
    fi
    if (( check_sparkle_key )); then
        generate_keys=$(find_sparkle_tool generate_keys) || generate_keys=""
        if [[ -z "$generate_keys" ]]; then
            fail "generate_keys not found (App/build.sh build prod once)"
        else
            keychain_pub=$("$generate_keys" --account "$BELFRY_SPARKLE_ACCOUNT" -p 2>/dev/null || true)
            if [[ -n "$keychain_pub" && "$keychain_pub" == "$pub_key" ]]; then
                pass "the Sparkle private key matches BELFRY_SU_PUBLIC_ED_KEY"
            else
                owner "the Sparkle key's public half ('${keychain_pub:-none}') != BELFRY_SU_PUBLIC_ED_KEY ('${pub_key:-empty}') in App/Config/Prod.xcconfig: installed apps couldn't verify updates"
            fi
        fi
    fi
fi

if (( credentials_only )); then
    section "Summary"
    echo "  $fails failure(s), $warns warning(s)"
    for item in ${owner_items[@]+"${owner_items[@]}"}; do echo "  owner: $item"; done
    (( fails == 0 )) && echo "  This Mac can make the release." || echo "  This Mac can't make the release yet."
    (( fails == 0 ))
    exit
fi

# --- Build --------------------------------------------------------------------

section "Build"

logs=$(mktemp -d "${TMPDIR:-/tmp}/belfry-preflight.XXXXXX")
if (( skip_build )); then
    pass "build and tests skipped (--skip-build)"
else
    if swift build --package-path "$REPO" >"$logs/build.log" 2>&1; then pass "swift build"
    else fail "swift build (log: $logs/build.log)"; fi
    if swift test --package-path "$REPO" >"$logs/test.log" 2>&1; then
        pass "swift test ($(grep -oE 'Test run with [0-9]+ tests' "$logs/test.log" | tail -1 | grep -oE '[0-9]+ tests' || echo passed))"
    else
        fail "swift test (log: $logs/test.log; issue 0088 is a known flake: rerun once)"
    fi
    resolved_was_clean=0
    package_resolved_clean && resolved_was_clean=1
    if "$REPO/App/build.sh" build "$variant" --release >"$logs/app.log" 2>&1; then pass "App/build.sh build $variant --release (Release, -O, ad hoc)"
    else fail "App/build.sh build $variant --release (log: $logs/app.log)"; fi
    if (( resolved_was_clean )); then restore_package_resolved; fi
fi

# --- Versions -----------------------------------------------------------------

section "Versions"

if "$REPO/App/build.sh" project >"$logs/project.log" 2>&1; then
    pass "App/Belfry.xcodeproj generated from App/project.yml"
else
    fail "xcodegen failed (log: $logs/project.log)"
fi
version=$(marketing_version)
if [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    pass "MARKETING_VERSION $version (App/Config/App.xcconfig)"
else
    fail "MARKETING_VERSION '${version}' in App/Config/App.xcconfig is missing or not X.Y.Z"
fi
strays=$(version_setting_strays)
if [[ -z "$strays" ]]; then
    pass "MARKETING_VERSION and CURRENT_PROJECT_VERSION set nowhere else (project.yml, other xcconfigs, generated project, Info.plist)"
else
    while IFS= read -r line; do fail "set outside App.xcconfig: $line"; done <<< "$strays"
fi
if [[ "$(package_version)" == "$version" ]]; then
    pass "BelfryVersion.string equals it (one tag, v$version, for the app and the package)"
else
    fail "BelfryVersion.string ($(package_version), Sources/BelfryProtocol/Status.swift) != MARKETING_VERSION ($version)"
fi
refusal=$(major_bump_refusal "$version" "${allow_major:-0}")
if [[ -n "$refusal" ]]; then fail "$refusal"; else pass "version stays on 0.x (minor bumps only)"; fi
if git -C "$REPO" rev-parse -q --verify "refs/tags/v$version" >/dev/null; then
    fail "tag v$version already exists: bump MARKETING_VERSION (and BelfryVersion)"
else
    pass "tag v$version not taken"
fi

if [[ $variant == prod ]]; then
    if [[ ! -f "$APPCAST" ]]; then
        warn "website/appcast.xml not found (the website is issue 0094); version gates use main's copy if any"
    fi
    newest_build=$(newest_appcast_build)
    newest_version=$(newest_appcast_version)
    now=$(release_build_number)
    if build_number_is_newer "$now" "$newest_build"; then
        pass "build number now ($now) > appcast's newest (${newest_build:-none: first release})"
    else
        fail "build number now ($now, UTC YYYYMMDDHHMM) is not greater than the appcast's newest sparkle:version ($newest_build)"
    fi
    if [[ -z "$newest_version" || "$(ver_cmp "$version" "$newest_version")" == 1 ]]; then
        pass "MARKETING_VERSION $version > appcast's newest (${newest_version:-none: first release})"
    else
        fail "MARKETING_VERSION $version is not greater than the appcast's newest $newest_version: bump it"
    fi
fi

# --- Sparkle ------------------------------------------------------------------

section "Sparkle"

feed=$(xcconfig_value BELFRY_SU_FEED_URL "$PROD_XCCONFIG")
key=$(xcconfig_value BELFRY_SU_PUBLIC_ED_KEY "$PROD_XCCONFIG")
beta_feed=$(xcconfig_value BELFRY_SU_FEED_URL "$BETA_XCCONFIG")
beta_key=$(xcconfig_value BELFRY_SU_PUBLIC_ED_KEY "$BETA_XCCONFIG")
if [[ "$feed" == "$BELFRY_FEED_URL" ]]; then
    pass "Prod feed $feed"
else
    fail "BELFRY_SU_FEED_URL in App/Config/Prod.xcconfig is '${feed}', expected $BELFRY_FEED_URL"
fi
if [[ $variant == prod ]]; then
    if [[ "$key" =~ ^[A-Za-z0-9+/]{43}=$ ]]; then
        pass "Prod BELFRY_SU_PUBLIC_ED_KEY set"
    else
        owner "BELFRY_SU_PUBLIC_ED_KEY in App/Config/Prod.xcconfig is empty or not an EdDSA public key: paste the public key generate_keys --account $BELFRY_SPARKLE_ACCOUNT printed"
    fi
fi
if [[ -z "$beta_feed" && -z "$beta_key" ]]; then
    pass "Beta has no Sparkle feed or key"
else
    fail "App/Config/Beta.xcconfig sets a Sparkle feed or key; Belfry Beta has no updates"
fi
if grep -qE 'exactVersion|revision' <<< "$(grep -A3 -E '^  Sparkle:' "$REPO/App/project.yml")"; then
    pass "Sparkle pinned in App/project.yml"
else
    warn "Sparkle is a version range in App/project.yml, not exactVersion: each release can resolve a different Sparkle"
fi

# --- Website ------------------------------------------------------------------

if [[ $variant == prod ]]; then
    section "Website"
    if [[ -f "$APPCAST" ]]; then
        if xmllint --noout "$APPCAST" 2>/dev/null; then pass "website/appcast.xml parses"
        else fail "website/appcast.xml is not valid XML"; fi
        # The newest item against its DMG, when that DMG is in website/downloads.
        a_version=$(newest_appcast_version)
        if [[ -n "$a_version" ]]; then
            item=$(perl -0777 -ne 'print $1 if /(<item>(?:(?!<\/item>).)*shortVersionString="\Q'"$a_version"'\E".*?<\/item>)/s' "$APPCAST")
            a_build=$(echo "$item" | grep -oE 'sparkle:version="[0-9]+"' | grep -oE '[0-9]+')
            a_length=$(echo "$item" | grep -oE 'length="[0-9]+"' | grep -oE '[0-9]+')
            local_dmg="$REPO/website/downloads/Belfry-$a_version.dmg"
            if [[ -f "$local_dmg" ]]; then
                if [[ "$(stat -f '%z' "$local_dmg")" == "$a_length" ]]; then pass "appcast length matches Belfry-$a_version.dmg"
                else fail "appcast length ($a_length) != Belfry-$a_version.dmg's size"; fi
                mp=$(mktemp -d "${TMPDIR:-/tmp}/belfry-preflight-dmg.XXXXXX")
                mounted=$(hdiutil attach "$local_dmg" -nobrowse -noautoopen -readonly -mountrandom "$mp" 2>/dev/null | awk -F'\t' '/belfry-preflight-dmg/ { print $NF }' | tail -1)
                if [[ -n "$mounted" ]]; then
                    p="$mounted/Belfry.app/Contents/Info.plist"
                    d_version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$p" 2>/dev/null)
                    d_build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$p" 2>/dev/null)
                    if [[ "$d_version" == "$a_version" && "$d_build" == "$a_build" ]]; then pass "Belfry-$a_version.dmg is $d_version ($d_build), as advertised"
                    else fail "Belfry-$a_version.dmg is $d_version ($d_build), the appcast says $a_version ($a_build)"; fi
                    hdiutil detach "$mounted" -quiet 2>/dev/null
                else
                    warn "could not mount Belfry-$a_version.dmg to compare versions"
                fi
                rm -rf "$mp"
            else
                warn "newest appcast item is $a_version but website/downloads/Belfry-$a_version.dmg is not here to compare"
            fi
        else
            pass "appcast has no items yet"
        fi
    else
        warn "website/appcast.xml not found (issue 0094): needed before the appcast step"
    fi
fi

if [[ -f "$APPCAST" ]]; then
    if says=$("$REPO/scripts/check-website-version.sh" 2>&1); then pass "${says#OK: }"
    else warn "website pages: $(echo "$says" | tr '\n' ' ') (deploy-website.sh refuses this)"; fi
fi

# --- Working tree -------------------------------------------------------------

section "Working tree"

problems=$(workspace_problems)
if [[ -z "$problems" ]]; then
    pass "clean (website/ edits and unrelated untracked files allowed)"
elif (( allow_dirty )); then
    warn "not clean (--allow-dirty): $(echo "$problems" | tr '\n' ' ')"
else
    fail "not clean: $(echo "$problems" | tr '\n' ' ')"
fi
branch=$(git -C "$REPO" rev-parse --abbrev-ref HEAD)
if [[ "$branch" == main ]]; then pass "on main"; else warn "on $branch, not main"; fi
if git -C "$REPO" fetch origin --quiet 2>/dev/null; then
    behind=$(git -C "$REPO" rev-list --count HEAD..origin/main 2>/dev/null || echo 0)
    ahead=$(git -C "$REPO" rev-list --count origin/main..HEAD 2>/dev/null || echo 0)
    if (( behind > 0 )); then fail "behind origin/main by $behind: pull first"
    elif (( ahead > 0 )); then warn "ahead of origin/main by $ahead: push before tagging"
    else pass "HEAD is origin/main"; fi
else
    warn "could not fetch origin"
fi

section "Summary"
echo "  $fails failure(s), $warns warning(s)"
for item in ${owner_items[@]+"${owner_items[@]}"}; do echo "  owner: $item"; done
(( fails == 0 )) && rm -rf "$logs"
(( fails == 0 ))
