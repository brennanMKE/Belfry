#!/bin/bash
# verify-dmg.sh: is a Belfry DMG ready to hand out? Signed, notarized, stapled, accepted by
# Gatekeeper (also as a quarantined copy, as a browser download is), and every signature inside
# the app right (scripts/check-signatures.sh).
#
#   scripts/verify-dmg.sh dist/Belfry-<version>.dmg                 every check
#   scripts/verify-dmg.sh --signed-only dist/Belfry-<version>.dmg   Developer ID signatures only,
#                                                                   for a --no-notarize build
#   scripts/verify-dmg.sh --adhoc <dmg>                             a dry run's ad hoc DMG: mounts
#                                                                   it and checks the app's ad hoc
#                                                                   signatures only
#
# Reads only; touches nothing outside a temporary copy and mount. Runs every check, then exits 0
# only if all passed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=release-lib.sh
source "$SCRIPT_DIR/release-lib.sh"

mode=full
dmg=""
for arg in "$@"; do
    case "$arg" in
        --signed-only) mode=signed ;;
        --adhoc) mode=adhoc ;;
        -h|--help) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) echo "verify-dmg: unknown flag $arg" >&2; exit 2 ;;
        *) dmg="$arg" ;;
    esac
done
if [[ -z "$dmg" || ! -f "$dmg" ]]; then
    echo "usage: scripts/verify-dmg.sh [--signed-only | --adhoc] <file.dmg>" >&2
    exit 2
fi

fails=0
mount_point=""
scratch=$(mktemp -d "${TMPDIR:-/tmp}/belfry-verify.XXXXXX")
# shellcheck disable=SC2329  # run by the trap
cleanup() {
    [[ -n "$mount_point" && -d "$mount_point" ]] && hdiutil detach "$mount_point" -quiet 2>/dev/null
    rm -rf "$scratch"
}
trap cleanup EXIT INT TERM

step() { echo; echo "==> $*"; }
pass() { echo "    PASS: $*"; }
fail() { echo "    FAIL: $*"; fails=$((fails + 1)); }

if [[ $mode == full ]]; then
    step "Stapled notarization ticket"
    if xcrun stapler validate "$dmg" >/dev/null 2>&1; then
        pass "ticket stapled and valid"
    else
        fail "no stapled ticket: a Mac offline at first open would warn"
    fi

    step "Gatekeeper (DMG)"
    out=$(spctl --assess --type open --context context:primary-signature -vv "$dmg" 2>&1)
    echo "$out" | sed 's/^/    /'
    if grep -q 'source=Notarized Developer ID' <<< "$out"; then
        pass "notarized Developer ID"
    elif grep -q 'source=Developer ID' <<< "$out"; then
        fail "signed but NOT notarized"
    else
        fail "rejected by Gatekeeper"
    fi

    step "Gatekeeper (quarantined copy, as a browser download)"
    copy="$scratch/$(basename "$dmg")"
    cp "$dmg" "$copy"
    xattr -w com.apple.quarantine "0083;$(printf '%x' "$(date +%s)");Safari;|com.apple.Safari" "$copy"
    out=$(spctl --assess --type open --context context:primary-signature -vv "$copy" 2>&1)
    if grep -q 'source=Notarized Developer ID' <<< "$out"; then
        pass "quarantined copy accepted: no warning for the person who downloads it"
    else
        echo "$out" | sed 's/^/    /'
        fail "quarantined copy rejected: people who download it WILL see a Gatekeeper warning"
    fi
fi

if [[ $mode != adhoc ]]; then
    step "DMG signature"
    out=$(codesign -dvvv "$dmg" 2>&1)
    authority=$(echo "$out" | awk -F= '/^Authority=/ && !seen { print $2; seen = 1 }')
    if codesign --verify --strict "$dmg" >/dev/null 2>&1 && [[ "$authority" == "$BELFRY_SIGN_IDENTITY" ]] \
        && grep -q '^Timestamp=' <<< "$out"; then
        pass "signed by $authority, with a secure timestamp"
    else
        fail "DMG signature missing, invalid, without a timestamp or by '${authority:-nobody}'"
    fi
fi

step "Mounting the DMG"
attach=$(hdiutil attach -nobrowse -noautoopen -readonly -mountrandom "$scratch" "$dmg" 2>&1)
mount_point=$(echo "$attach" | awk -F'\t' '/\/belfry-verify/ { print $NF }' | tail -1)
if [[ -z "$mount_point" || ! -d "$mount_point" ]]; then
    echo "$attach" | sed 's/^/    /'
    fail "could not mount the DMG"
else
    pass "mounted at $mount_point"
    app=$(find "$mount_point" -maxdepth 1 -name '*.app' -type d | head -1)
    if [[ -z "$app" ]]; then
        fail "no .app in the DMG"
    else
        if [[ -L "$mount_point/Applications" ]]; then
            pass "Applications link present"
        else
            fail "no Applications link to drag to"
        fi
        info="$app/Contents/Info.plist"
        echo "    $(basename "$app"): $(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$info") $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$info") ($(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$info"))"

        step "Signatures inside the app"
        if [[ $mode == adhoc ]]; then
            "$SCRIPT_DIR/check-signatures.sh" --adhoc "$app" || fail "a signature in the app is wrong (above)"
        else
            "$SCRIPT_DIR/check-signatures.sh" "$app" || fail "a signature in the app is wrong (above)"
        fi

        if [[ $mode == full ]]; then
            step "Gatekeeper (app)"
            out=$(spctl --assess --type execute -vv "$app" 2>&1)
            if grep -q 'source=Notarized Developer ID' <<< "$out"; then
                pass "app accepted as notarized Developer ID"
            else
                echo "$out" | sed 's/^/    /'
                fail "app not accepted by Gatekeeper"
            fi
        fi
    fi
fi

echo
echo "================================================================"
if (( fails == 0 )); then
    case $mode in
        full) echo "  READY TO DISTRIBUTE: every check passed" ;;
        signed) echo "  SIGNATURES OK (not checked for notarization: not distributable)" ;;
        adhoc) echo "  AD HOC DRY RUN OK (not distributable)" ;;
    esac
    echo "================================================================"
    exit 0
fi
echo "  NOT READY: $fails check(s) failed"
echo "================================================================"
exit 1
