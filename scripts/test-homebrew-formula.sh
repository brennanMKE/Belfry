#!/bin/bash
# test-homebrew-formula.sh: proves homebrew-formula.sh writes a valid formula for each variant from
# its manifest, and writes none from a manifest that fails its check (issue 0156). Works in a
# temporary folder with stand-in zips; needs no build and no network.
#
#   scripts/test-homebrew-formula.sh [--brew-style]
#
#   --brew-style   also run `brew style` on each formula (Homebrew's RuboCop rules; the first run
#                  may install Homebrew's style gems)

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
formula_script="$SCRIPT_DIR/homebrew-formula.sh"
brew_style=0
[[ "${1:-}" == --brew-style ]] && brew_style=1
scratch=$(mktemp -d "${TMPDIR:-/tmp}/belfry-formula.XXXXXX")
trap 'rm -rf "$scratch"' EXIT INT TERM
failures=0
pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; failures=$((failures + 1)); }

# <folder> <binary> <version> [manifest binary]: a stand-in zip and its manifest.
make_release() {
    local folder="$1" binary="$2" version="$3" named="${4:-$2}"
    mkdir -p "$folder/stage"
    printf 'not a real binary\n' > "$folder/stage/$binary"
    (cd "$folder/stage" && zip -q -X "$folder/$named-cli-$version.zip" "$binary")
    local hash; hash=$(shasum -a 256 "$folder/$named-cli-$version.zip" | awk '{ print $1 }')
    local manifest="$folder/$2-cli.json"
    [[ "$named" == "$binary" ]] || manifest="$folder/$binary-cli.json"
    cat > "$manifest" <<EOF
{"version": "$version", "url": "https://belfry.sstools.co/downloads/$named-cli-$version.zip", "sha256": "$hash", "minimumMacOS": "15.0", "teamID": "XV8BAAVZ6V", "binary": "$named"}
EOF
    echo "$hash"
}

# <variant binary> <class>
check_variant() {
    local binary="$1" class="$2" folder="$scratch/$1" version=1.2.3
    local hash out formula
    hash=$(make_release "$folder" "$binary" "$version")
    out=$("$formula_script" --output "$folder/tap" "$folder/$binary-cli.json" 2>"$folder/stderr"); status=$?
    formula="$folder/tap/Formula/$binary.rb"
    if (( status != 0 )) || [[ "$out" != "$formula" || ! -f "$formula" ]]; then
        fail "$binary: no formula at $formula (exit $status): $(cat "$folder/stderr")"
        return
    fi
    pass "$binary: wrote Formula/$binary.rb"
    if ruby -c "$formula" >/dev/null 2>&1; then pass "$binary: ruby -c"; else fail "$binary: ruby -c: $(ruby -c "$formula" 2>&1)"; fi
    local want=(
        "class $class < Formula"
        "  homepage \"https://belfry.sstools.co\""
        "  url \"https://belfry.sstools.co/downloads/$binary-cli-$version.zip\""
        "  version \"$version\""
        "  sha256 \"$hash\""
        "    url \"https://belfry.sstools.co/downloads/$binary-cli.json\""
        "  depends_on macos: :sequoia"
        "    bin.install \"$binary\""
        "    assert_match \"$binary #{version}\", shell_output(\"#{bin}/$binary --version\")"
    )
    for line in "${want[@]}"; do
        if grep -qxF "$line" "$formula"; then pass "$binary: has: ${line#"${line%%[! ]*}"}"; else fail "$binary: missing line: $line"; fi
    done
    [[ "$(stat -f '%Lp' "$formula")" == 644 ]] && pass "$binary: mode 644" || fail "$binary: mode $(stat -f '%Lp' "$formula")"
    if (( brew_style )); then
        if HOMEBREW_NO_AUTO_UPDATE=1 brew style "$formula" >"$folder/style" 2>&1; then
            pass "$binary: brew style"
        else
            fail "$binary: brew style: $(tail -5 "$folder/style")"
        fi
    fi
}

check_variant belfry Belfry
check_variant belfry-beta BelfryBeta

# A beta manifest naming the prod binary must not become a formula.
folder="$scratch/cross"
make_release "$folder" belfry-beta 1.2.3 belfry >/dev/null
if "$formula_script" --output "$folder/tap" "$folder/belfry-beta-cli.json" >/dev/null 2>&1; then
    fail "cross-variant manifest: a formula was written"
elif compgen -G "$folder/tap/Formula/*.rb" >/dev/null; then
    fail "cross-variant manifest: refused but left a formula"
else
    pass "cross-variant manifest: refused, nothing written"
fi

echo
if (( failures )); then echo "$failures check(s) failed"; exit 1; fi
echo "all checks passed"
