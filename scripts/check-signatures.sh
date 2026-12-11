#!/bin/bash
# check-signatures.sh: checks the signature of every piece of code in a built Belfry.app, one by
# one. `codesign --verify --deep` alone is not enough: it doesn't look at everything a notary
# rejects (a missing secure timestamp, no hardened runtime, the right team on the wrong
# certificate) and a Mach-O sealed as a resource passes it unsigned.
#
#   scripts/check-signatures.sh <App.app>            Developer ID: every item signed by
#                                                    "Developer ID Application: ... (XV8BAAVZ6V)",
#                                                    team XV8BAAVZ6V, hardened runtime, secure
#                                                    timestamp, no get-task-allow
#   scripts/check-signatures.sh --adhoc <App.app>    a dry run's ad hoc build: every item signed
#                                                    and valid, code with hardened runtime
#
# Items: the app; every bundle inside it (Sparkle.framework, its XPC services and Updater.app,
# the web UI's resource bundle); every Mach-O file found by scanning the bundle (belfry-host,
# belfry, Sparkle's Autoupdate, ...), not a fixed list. Loose helpers must not load anything by
# @rpath, and the LaunchAgent's BundleProgram must exist. Exits 0 only if every check passes.

set -uo pipefail

source "$(dirname "$0")/release-lib.sh"

mode=developer-id
app=""
for arg in "$@"; do
    case "$arg" in
        --adhoc) mode=adhoc ;;
        -h|--help) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) echo "check-signatures: unknown flag $arg" >&2; exit 2 ;;
        *) app="$arg" ;;
    esac
done
if [[ -z "$app" || ! -d "$app" ]]; then
    echo "usage: scripts/check-signatures.sh [--adhoc] <App.app>" >&2
    exit 2
fi
app="${app%/}"

fails=0
checked=0
ok() { echo "    OK:   $*"; }
bad() { echo "    FAIL: $*"; fails=$((fails + 1)); }

rel() { echo "${1#"$app"/}"; }

is_macho() {
    [[ "$(file -b "$1" 2>/dev/null)" == *Mach-O* ]]
}

# Whether a bundle has an executable (a resource bundle has none, so no runtime flag).
bundle_has_code() {
    local exe
    exe=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$1/Contents/Info.plist" 2>/dev/null \
        || /usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$1/Resources/Info.plist" 2>/dev/null) || return 1
    [[ -n "$exe" ]]
}

check_item() {
    local item="$1" has_code="$2" name info authority team problems=()
    name=$(rel "$item"); [[ "$item" == "$app" ]] && name="$(basename "$app")"
    checked=$((checked + 1))

    info=$(codesign -dvvv "$item" 2>&1)
    if grep -q 'not signed at all' <<< "$info"; then
        bad "$name: not signed"
        return
    fi
    if ! codesign --verify --strict "$item" >/dev/null 2>&1; then
        problems+=("signature does not verify: $(codesign --verify --strict "$item" 2>&1 | tail -1)")
    fi
    if [[ "$has_code" == 1 ]] && ! grep -qE '^CodeDirectory.*flags=.*runtime' <<< "$info"; then
        problems+=("no hardened runtime")
    fi
    if [[ "$mode" == developer-id ]]; then
        if grep -q '^Signature=adhoc' <<< "$info"; then
            problems+=("ad hoc signed")
        fi
        # The first Authority line is the leaf certificate. awk keeps reading (no exit) so codesign
        # never gets SIGPIPE.
        authority=$(echo "$info" | awk -F= '/^Authority=/ && !seen { print $2; seen = 1 }')
        team=$(echo "$info" | awk -F= '/^TeamIdentifier=/ { print $2 }')
        [[ "$authority" == "$BELFRY_SIGN_IDENTITY" ]] || problems+=("Authority is '${authority:-none}', expected '$BELFRY_SIGN_IDENTITY'")
        [[ "$team" == "$BELFRY_TEAM_ID" ]] || problems+=("TeamIdentifier is '${team:-none}', expected '$BELFRY_TEAM_ID'")
        grep -q '^Timestamp=' <<< "$info" || problems+=("no secure timestamp")
        if grep -q 'com.apple.security.get-task-allow' <<< "$(codesign -d --entitlements - --xml "$item" 2>/dev/null)"; then
            problems+=("has com.apple.security.get-task-allow (notarization rejects it)")
        fi
    fi
    if (( ${#problems[@]} )); then
        local p
        for p in "${problems[@]}"; do bad "$name: $p"; done
    else
        if [[ "$mode" == developer-id ]]; then
            ok "$name (Developer ID, team $BELFRY_TEAM_ID, $([[ $has_code == 1 ]] && echo 'hardened runtime, ')timestamp)"
        else
            ok "$name (signed$([[ $has_code == 1 ]] && echo ', hardened runtime'))"
        fi
    fi
}

echo "==> Signatures in $(basename "$app") ($mode)"

# Every bundle, deepest first, then the app itself.
while IFS= read -r bundle; do
    [[ -n "$bundle" ]] || continue
    if bundle_has_code "$bundle"; then check_item "$bundle" 1; else check_item "$bundle" 0; fi
done < <(find "$app/Contents" -type d \( -name '*.app' -o -name '*.framework' -o -name '*.xpc' \
            -o -name '*.bundle' -o -name '*.appex' -o -name '*.plugin' \) -print \
         | awk '{ print length($0) "\t" $0 }' | sort -rn | cut -f2-)

# Every Mach-O file (symlinks skipped: a framework's Versions/Current links to the real one).
machos=0
while IFS= read -r -d '' f; do
    is_macho "$f" || continue
    machos=$((machos + 1))
    check_item "$f" 1
done < <(find "$app/Contents" -type f -print0)

helpers="$app/Contents/Helpers"
helper_count=0
if [[ -d "$helpers" ]]; then
    while IFS= read -r -d '' f; do
        is_macho "$f" || continue
        helper_count=$((helper_count + 1))
        # Loose helpers run outside the app's own rpath setup: anything by @rpath would not load.
        if grep -qE '@(rpath|loader_path|executable_path)/' <<< "$(otool -L "$f" 2>/dev/null | tail -n +2)"; then
            bad "$(rel "$f"): loads libraries by @rpath/@loader_path/@executable_path"
        fi
    done < <(find "$helpers" -maxdepth 1 -type f -print0)
fi
(( helper_count > 0 )) || bad "no Mach-O helpers in Contents/Helpers (belfry-host and the CLI are missing)"

for plist in "$app"/Contents/Library/LaunchAgents/*.plist; do
    [[ -f "$plist" ]] || continue
    program=$(/usr/libexec/PlistBuddy -c 'Print :BundleProgram' "$plist" 2>/dev/null)
    if [[ -n "$program" && -f "$app/$program" ]] && is_macho "$app/$program"; then
        ok "$(rel "$plist"): BundleProgram $program is present"
    else
        bad "$(rel "$plist"): BundleProgram '${program:-none}' is not a Mach-O in the app"
    fi
done

check_item "$app" 1
if codesign --verify --deep --strict "$app" >/dev/null 2>&1; then
    ok "codesign --verify --deep --strict $(basename "$app")"
else
    bad "codesign --verify --deep --strict: $(codesign --verify --deep --strict "$app" 2>&1 | tail -2 | tr '\n' ' ')"
fi

echo "    $checked item(s) checked ($machos Mach-O file(s), $helper_count loose helper(s)), $fails failure(s)"
(( fails == 0 ))
