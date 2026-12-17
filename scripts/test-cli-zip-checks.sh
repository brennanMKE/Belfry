#!/bin/bash
# test-cli-zip-checks.sh: proves scripts/check-cli-zip.sh catches a CLI zip that must not ship, on
# copies of a dry run's zip (ad hoc signing only; the Keychain is never used).
#
#   scripts/test-cli-zip-checks.sh <belfry-cli-X.Y.Z.zip>
#
# Use the zip from a dry run (<output>/dist/belfry-cli-<version>.zip). The intact zip must pass
# --adhoc; then, one at a time: the ad hoc zip checked as Developer ID, the binary unsigned, the
# binary without hardened runtime, a one-architecture binary, a second file in the zip and a wrong
# expected version. Each must fail.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
check="$SCRIPT_DIR/check-cli-zip.sh"
src="${1:-}"
[[ -n "$src" && -f "$src" ]] || { echo "usage: scripts/test-cli-zip-checks.sh <belfry-cli-X.Y.Z.zip>" >&2; exit 2; }

scratch=$(mktemp -d "${TMPDIR:-/tmp}/belfry-clizip-test.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
results=0

name=$(unzip -Z1 "$src" | head -1)
[[ -n "$name" ]] || { echo "$src is empty" >&2; exit 2; }
ditto -x -k "$src" "$scratch/orig"
version=$("$scratch/orig/$name" --version | awk '{ print $2 }')

# make_zip <zip> <files...>: a zip of the given files from $scratch/work, as release.sh makes it.
make_zip() {
    local zip="$1"; shift
    rm -f "$zip"
    (cd "$scratch/work" && zip -q -X "$zip" "$@")
}

fresh_binary() {
    rm -rf "$scratch/work"; mkdir -p "$scratch/work"
    ditto "$scratch/orig/$name" "$scratch/work/$name"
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

expect pass "intact ad hoc zip passes --adhoc" "" --adhoc --name "$name" --version "$version" "$src"
expect fail "ad hoc zip fails the Developer ID check" "ad hoc signed" --signed-only --name "$name" "$src"

fresh_binary
codesign --remove-signature "$scratch/work/$name"
make_zip "$scratch/unsigned.zip" "$name"
expect fail "unsigned binary is caught" "$name is not signed" --adhoc --name "$name" "$scratch/unsigned.zip"

fresh_binary
codesign --force --sign - "$scratch/work/$name" 2>/dev/null
make_zip "$scratch/noruntime.zip" "$name"
expect fail "binary without hardened runtime is caught" "no hardened runtime" --adhoc --name "$name" "$scratch/noruntime.zip"

fresh_binary
lipo "$scratch/work/$name" -thin "$(uname -m)" -output "$scratch/work/thin" && mv "$scratch/work/thin" "$scratch/work/$name"
codesign --force --sign - --options runtime "$scratch/work/$name" 2>/dev/null
make_zip "$scratch/thin.zip" "$name"
expect fail "one-architecture binary is caught" "not universal" --adhoc --name "$name" "$scratch/thin.zip"

fresh_binary
echo extra > "$scratch/work/README"
make_zip "$scratch/extra.zip" "$name" README
expect fail "a second file in the zip is caught" "expected exactly one entry" --adhoc --name "$name" "$scratch/extra.zip"

expect fail "a wrong version is caught" "expected '$name 0.0.0-test'" --adhoc --name "$name" --version 0.0.0-test "$src"

echo
if (( results == 0 )); then echo "All CLI zip check tests passed."; else echo "$results test(s) failed."; fi
(( results == 0 ))
