#!/bin/bash
# test-signature-checks.sh: proves scripts/check-signatures.sh catches what a notary rejects, on a
# copy of a built app (ad hoc signing only; the Keychain is never used).
#
#   scripts/test-signature-checks.sh <Belfry.app>
#
# Use the app from a dry run (<output>/build/release-prod/Export/Belfry.app) or any
# App/build.sh build. The copy is re-signed ad hoc with hardened runtime, then broken one way at a
# time: a helper's signature removed, a helper without hardened runtime, an unsigned Mach-O added
# to Contents/Helpers (found by scanning, not a list), and the ad hoc copy checked as if it were
# Developer ID. Each must fail; the intact copy must pass.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
check="$SCRIPT_DIR/check-signatures.sh"
src="${1:-}"
[[ -n "$src" && -d "$src" ]] || { echo "usage: scripts/test-signature-checks.sh <Belfry.app>" >&2; exit 2; }

scratch=$(mktemp -d "${TMPDIR:-/tmp}/belfry-sigtest.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
results=0

fresh_copy() {
    rm -rf "$scratch/app"; mkdir -p "$scratch/app"
    ditto "${src%/}" "$scratch/app/Test.app"
    app="$scratch/app/Test.app"
    local f
    while IFS= read -r -d '' f; do
        if [[ "$(file -b "$f")" == *Mach-O* ]]; then codesign --force --sign - --options runtime --preserve-metadata=identifier,entitlements "$f" 2>/dev/null; fi
    done < <(find "$app/Contents/Helpers" -type f -print0)
    codesign --force --sign - --options runtime --preserve-metadata=identifier,entitlements "$app" 2>/dev/null
}

# expect <pass|fail> <description> <text the output must contain, or ""> <check args...>
expect() {
    local want="$1" what="$2" needle="$3" out status
    shift 3
    out=$("$check" "$@" 2>&1); status=$?
    if [[ $want == pass && $status -eq 0 ]] || [[ $want == fail && $status -ne 0 && ( -z "$needle" || "$out" == *"$needle"* ) ]]; then
        echo "PASS: $what"
    else
        echo "FAIL: $what (exit $status)"; echo "$out" | sed 's/^/      /'
        results=$((results + 1))
    fi
}

helper=$(find "${src%/}/Contents/Helpers" -maxdepth 1 -type f -name 'belfry-host*' | head -1)
[[ -n "$helper" ]] || { echo "no belfry-host in $src/Contents/Helpers" >&2; exit 2; }
helper=$(basename "$helper")

fresh_copy
expect pass "intact ad hoc copy passes --adhoc" "" --adhoc "$app"
expect fail "ad hoc copy fails the Developer ID check" "ad hoc signed" "$app"

fresh_copy
codesign --remove-signature "$app/Contents/Helpers/$helper"
expect fail "unsigned $helper is caught" "Contents/Helpers/$helper: not signed" --adhoc "$app"

fresh_copy
codesign --force --sign - --preserve-metadata=identifier "$app/Contents/Helpers/$helper" 2>/dev/null
codesign --force --sign - --options runtime "$app" 2>/dev/null
expect fail "$helper without hardened runtime is caught" "Contents/Helpers/$helper: no hardened runtime" --adhoc "$app"

fresh_copy
cp "$app/Contents/Helpers/$helper" "$app/Contents/Helpers/extra-tool"
codesign --remove-signature "$app/Contents/Helpers/extra-tool"
codesign --force --sign - --options runtime "$app" 2>/dev/null
expect fail "an unlisted unsigned helper is found by scanning" "Contents/Helpers/extra-tool: not signed" --adhoc "$app"

echo
if (( results == 0 )); then echo "All signature-check tests passed."; else echo "$results test(s) failed."; fi
(( results == 0 ))
