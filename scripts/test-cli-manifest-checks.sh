#!/bin/bash
# test-cli-manifest-checks.sh: proves check-cli-manifest.sh accepts good manifests and catches
# bad ones (issue 0159): malformed JSON, a missing key or teamID, the wrong team, a url off the
# website, a beta manifest naming belfry (and the reverse), a wrong hash, a zip holding something
# else, and a missing zip only when --require-zip. Works in a temporary folder; needs no build.
#
#   scripts/test-cli-manifest-checks.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
check="$SCRIPT_DIR/check-cli-manifest.sh"
scratch=$(mktemp -d "${TMPDIR:-/tmp}/belfry-climanifest.XXXXXX")
trap 'rm -rf "$scratch"' EXIT INT TERM
failures=0
team=XV8BAAVZ6V
site=https://belfry.sstools.co/downloads

make_zip() { # <folder> <zip name> <entry>...
    local folder="$1" name="$2"; shift 2
    local stage; stage=$(mktemp -d "$scratch/stage.XXXXXX")
    for entry in "$@"; do printf 'not a real binary\n' > "$stage/$entry"; done
    (cd "$stage" && zip -q -X "$folder/$name" "$@")
}

sha() { shasum -a 256 "$1" | awk '{ print $1 }'; }

# <folder> <file name> <binary> <version> [url] [sha] [team]
write_manifest() {
    local folder="$1" file="$2" binary="$3" version="$4"
    local url="${5:-$site/$binary-cli-$version.zip}" hash="${6:-}" teamid="${7:-$team}"
    [[ -n "$hash" ]] || hash=$(sha "$folder/$binary-cli-$version.zip")
    cat > "$folder/$file" <<EOF
{"version": "$version", "url": "$url", "sha256": "$hash", "minimumMacOS": "15.0", "teamID": "$teamid", "binary": "$binary"}
EOF
}

# <name> <expect: pass|fail> <command...>
expect() {
    local name="$1" want="$2"; shift 2
    local out status
    out=$("$@" 2>&1); status=$?
    # A failure must be the check's own FAIL line, not the script failing to run.
    if [[ $want == pass && $status == 0 ]] || [[ $want == fail && $status == 1 && $out == *"FAIL: "* ]]; then
        echo "PASS: $name"
    else
        echo "FAIL: $name (expected $want, exit $status)"
        echo "$out" | sed 's/^/    /'
        failures=$((failures + 1))
    fi
}

case_dir() { local d="$scratch/$1"; mkdir -p "$d"; echo "$d"; }

d=$(case_dir prod); make_zip "$d" belfry-cli-1.2.3.zip belfry; write_manifest "$d" belfry-cli.json belfry 1.2.3
expect "a good prod manifest" pass "$check" "$d/belfry-cli.json"

d=$(case_dir beta); make_zip "$d" belfry-beta-cli-1.2.3.zip belfry-beta; write_manifest "$d" belfry-beta-cli.json belfry-beta 1.2.3
expect "a good beta manifest" pass "$check" "$d/belfry-beta-cli.json"

d=$(case_dir nozip); write_manifest "$d" belfry-cli.json belfry 1.2.3 "" "$(printf '%064d' 0)"
expect "a missing zip is a warning" pass "$check" "$d/belfry-cli.json"
expect "a missing zip fails with --require-zip" fail "$check" --require-zip "$d/belfry-cli.json"

d=$(case_dir hash); make_zip "$d" belfry-cli-1.2.3.zip belfry; write_manifest "$d" belfry-cli.json belfry 1.2.3 "" "$(printf '%064d' 0)"
expect "a hash that doesn't match the zip" fail "$check" "$d/belfry-cli.json"

d=$(case_dir betaprod); make_zip "$d" belfry-cli-1.2.3.zip belfry; write_manifest "$d" belfry-beta-cli.json belfry 1.2.3
expect "belfry-beta-cli.json naming belfry" fail "$check" "$d/belfry-beta-cli.json"

d=$(case_dir prodbeta); make_zip "$d" belfry-beta-cli-1.2.3.zip belfry-beta; write_manifest "$d" belfry-cli.json belfry-beta 1.2.3
expect "belfry-cli.json naming belfry-beta" fail "$check" "$d/belfry-cli.json"

d=$(case_dir entry); make_zip "$d" belfry-cli-1.2.3.zip belfry-beta; write_manifest "$d" belfry-cli.json belfry 1.2.3
expect "a zip holding the other variant's binary" fail "$check" "$d/belfry-cli.json"

d=$(case_dir extra); make_zip "$d" belfry-cli-1.2.3.zip belfry README; write_manifest "$d" belfry-cli.json belfry 1.2.3
expect "a zip holding an extra file" fail "$check" "$d/belfry-cli.json"

d=$(case_dir host); make_zip "$d" belfry-cli-1.2.3.zip belfry
write_manifest "$d" belfry-cli.json belfry 1.2.3 "https://example.com/downloads/belfry-cli-1.2.3.zip"
expect "a url off belfry.sstools.co" fail "$check" "$d/belfry-cli.json"

d=$(case_dir urlversion); make_zip "$d" belfry-cli-1.2.3.zip belfry
write_manifest "$d" belfry-cli.json belfry 1.2.3 "$site/belfry-cli-1.2.2.zip" "$(sha "$d/belfry-cli-1.2.3.zip")"
expect "a url naming another version" fail "$check" "$d/belfry-cli.json"

d=$(case_dir team); make_zip "$d" belfry-cli-1.2.3.zip belfry; write_manifest "$d" belfry-cli.json belfry 1.2.3 "" "" ABCDE12345
expect "the wrong teamID" fail "$check" "$d/belfry-cli.json"

d=$(case_dir noteam); make_zip "$d" belfry-cli-1.2.3.zip belfry
printf '{"version": "1.2.3", "url": "%s/belfry-cli-1.2.3.zip", "sha256": "%s", "minimumMacOS": "15.0", "binary": "belfry"}\n' \
    "$site" "$(sha "$d/belfry-cli-1.2.3.zip")" > "$d/belfry-cli.json"
expect "no teamID" fail "$check" "$d/belfry-cli.json"

d=$(case_dir version); make_zip "$d" belfry-cli-1.2.zip belfry; write_manifest "$d" belfry-cli.json belfry 1.2
expect "a version that isn't X.Y.Z" fail "$check" "$d/belfry-cli.json"

d=$(case_dir json); printf '{"version": "1.2.3",\n' > "$d/belfry-cli.json"
expect "malformed JSON" fail "$check" "$d/belfry-cli.json"

d=$(case_dir name); make_zip "$d" belfry-cli-1.2.3.zip belfry; write_manifest "$d" belfry-nightly-cli.json belfry 1.2.3
expect "a manifest name that isn't belfry-cli.json or belfry-beta-cli.json" fail "$check" "$d/belfry-nightly-cli.json"

echo
if (( failures )); then echo "$failures case(s) failed"; exit 1; fi
echo "all cases passed"
