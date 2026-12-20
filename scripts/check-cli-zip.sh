#!/bin/bash
# check-cli-zip.sh: is a standalone CLI zip (dist/belfry-cli-<version>.zip, issue 0155) ready to
# hand out? It must hold exactly one file, the CLI, at the top level: a universal (arm64 and
# x86_64) Mach-O, signed, with hardened runtime, that runs from a folder outside any app bundle.
#
#   scripts/check-cli-zip.sh <zip>                  every check: Developer ID (the identity and
#                                                   team in release-lib.sh), secure timestamp, no
#                                                   get-task-allow, and Gatekeeper's notarization
#                                                   source (online: a bare binary can't be stapled)
#   scripts/check-cli-zip.sh --signed-only <zip>    Developer ID signatures only, for --no-notarize
#   scripts/check-cli-zip.sh --adhoc <zip>          a dry run's ad hoc zip: signed, valid, hardened
#                                                   runtime, universal, runs
#   --name <cli>                                    the file the zip must hold (default: belfry)
#   --version <X.Y.Z>                               `<cli> --version` must print "<cli> X.Y.Z"
#
# Reads only; unzips into a temporary folder and runs only `<cli> --version` there, with
# BELFRY_CLIENT_HOME pointed at that folder. Runs every check, then exits 0 only if all passed.

# shellcheck disable=SC2015  # pass never fails, so `check && pass || fail` is an if-else
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=release-lib.sh
source "$SCRIPT_DIR/release-lib.sh"

mode=full
zip=""
name=belfry
want_version=""
while (( $# )); do
    case "$1" in
        --signed-only) mode=signed ;;
        --adhoc) mode=adhoc ;;
        --name) name="${2:?--name needs a file name}"; shift ;;
        --version) want_version="${2:?--version needs X.Y.Z}"; shift ;;
        -h|--help) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) echo "check-cli-zip: unknown flag $1" >&2; exit 2 ;;
        *) zip="$1" ;;
    esac
    shift
done
if [[ -z "$zip" || ! -f "$zip" ]]; then
    echo "usage: scripts/check-cli-zip.sh [--signed-only | --adhoc] [--name <cli>] [--version X.Y.Z] <zip>" >&2
    exit 2
fi

fails=0
scratch=$(mktemp -d "${TMPDIR:-/tmp}/belfry-clizip.XXXXXX")
trap 'rm -rf "$scratch"' EXIT INT TERM
pass() { echo "    PASS: $*"; }
fail() { echo "    FAIL: $*"; fails=$((fails + 1)); }

echo "==> CLI zip $(basename "$zip") ($mode)"

entries=$(unzip -Z1 "$zip" 2>/dev/null)
if [[ "$entries" == "$name" ]]; then
    pass "holds only $name, at the top level"
else
    fail "expected exactly one entry '$name', found: $(echo "${entries:-none}" | tr '\n' ' ')"
fi

ditto -x -k "$zip" "$scratch/out" 2>/dev/null
bin="$scratch/out/$name"
if [[ ! -f "$bin" ]]; then
    fail "no $name after unzipping"
    echo "    $fails failure(s)"
    exit 1
fi

[[ -x "$bin" ]] && pass "$name is executable" || fail "$name lost its executable bit"
[[ "$(file -b "$bin")" == *Mach-O* ]] && pass "$name is a Mach-O" || fail "$name is not a Mach-O: $(file -b "$bin")"

archs=$(lipo -archs "$bin" 2>/dev/null)
if [[ " $archs " == *" arm64 "* && " $archs " == *" x86_64 "* ]]; then
    pass "universal: $archs"
else
    fail "not universal (arm64 and x86_64): '${archs:-none}'"
fi

info=$(codesign -dvvv "$bin" 2>&1)
if grep -q 'not signed at all' <<< "$info"; then
    fail "$name is not signed"
else
    if codesign --verify --strict "$bin" >/dev/null 2>&1; then
        pass "codesign --verify --strict"
    else
        fail "signature does not verify: $(codesign --verify --strict "$bin" 2>&1 | tail -1)"
    fi
    grep -qE '^CodeDirectory.*flags=.*runtime' <<< "$info" && pass "hardened runtime" || fail "no hardened runtime"
    if [[ $mode != adhoc ]]; then
        authority=$(echo "$info" | awk -F= '/^Authority=/ && !seen { print $2; seen = 1 }')
        team=$(echo "$info" | awk -F= '/^TeamIdentifier=/ { print $2 }')
        if grep -q '^Signature=adhoc' <<< "$info"; then fail "ad hoc signed"; fi
        [[ "$authority" == "$BELFRY_SIGN_IDENTITY" ]] && pass "Authority $authority" || fail "Authority is '${authority:-none}', expected '$BELFRY_SIGN_IDENTITY'"
        [[ "$team" == "$BELFRY_TEAM_ID" ]] && pass "team $team" || fail "TeamIdentifier is '${team:-none}', expected '$BELFRY_TEAM_ID'"
        grep -q '^Timestamp=' <<< "$info" && pass "secure timestamp" || fail "no secure timestamp"
        if grep -q 'com.apple.security.get-task-allow' <<< "$(codesign -d --entitlements - --xml "$bin" 2>/dev/null)"; then
            fail "has com.apple.security.get-task-allow (notarization rejects it)"
        else
            pass "no get-task-allow"
        fi
    fi
fi

# Libraries by @rpath would resolve against the folder it is installed in, not the app.
if grep -qE '@(rpath|loader_path|executable_path)/' <<< "$(otool -L "$bin" 2>/dev/null | tail -n +2)"; then
    fail "$name loads libraries by @rpath/@loader_path/@executable_path; it won't run outside the app"
else
    pass "links only absolute paths (system libraries)"
fi

# Run from the temporary folder, away from any app bundle, so a lookup of a sibling helper or a
# bundle resource that only works inside Belfry.app shows up here.
version_out=$(cd "$scratch/out" && BELFRY_CLIENT_HOME="$scratch/client" "$bin" --version 2>&1); status=$?
if (( status != 0 )); then
    fail "$name --version exited $status outside the app: $version_out"
elif [[ -n "$want_version" && "$version_out" != "$name $want_version" ]]; then
    fail "$name --version printed '$version_out', expected '$name $want_version'"
else
    pass "runs outside the app: $version_out"
fi

if [[ $mode == full ]]; then
    # A notarized command-line tool is "rejected" by spctl's execute assessment (it isn't an app);
    # what matters is the source: Gatekeeper found the notarization ticket (online, since a bare
    # binary can't carry a stapled one). macOS 27's execute assessment no longer names the source
    # for a non-app, so fall back to the install assessment, which does.
    assess=$(spctl --assess --type execute -vv "$bin" 2>&1)
    if ! grep -q 'source=Notarized Developer ID' <<< "$assess"; then
        assess=$(spctl --assess --type install -vv "$bin" 2>&1)
    fi
    if grep -q 'source=Notarized Developer ID' <<< "$assess"; then
        pass "Gatekeeper: source=Notarized Developer ID"
    else
        fail "Gatekeeper doesn't see a notarization ticket: $(echo "$assess" | tr '\n' ' ')"
    fi
fi

echo "    $fails failure(s)"
(( fails == 0 ))
