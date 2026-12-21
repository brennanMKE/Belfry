#!/bin/bash
# homebrew-formula.sh: writes the Homebrew formula for the standalone CLI (issue 0156) from its
# manifest (dist/belfry-cli.json or belfry-beta-cli.json, issue 0159), so `brew install
# <tap>/belfry` (or belfry-beta) installs the zip the website serves.
#
#   scripts/homebrew-formula.sh [--output <dir>] <manifest.json>
#
#   --output <dir>   where Formula/<binary>.rb goes (default: dist/homebrew, so
#                    dist/homebrew/Formula/belfry.rb)
#
# The manifest is checked first (scripts/check-cli-manifest.sh; the zip beside it is optional).
# The formula names the manifest's url (on belfry.sstools.co), sha256 and version, needs macOS 15
# (Sequoia), installs the one binary, and its test runs `<binary> --version`. The tap is
# BELFRY_HOMEBREW_TAP in release-lib.sh (the owner's decision). Writes only the formula; never
# touches a tap repo.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=release-lib.sh
source "$SCRIPT_DIR/release-lib.sh"

output="$RELEASE_REPO/dist/homebrew"
manifest=""
while (( $# )); do
    case "$1" in
        --output) output="${2:?--output needs a folder}"; shift ;;
        -h|--help) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) echo "homebrew-formula: unknown flag $1" >&2; exit 64 ;;
        *) manifest="$1" ;;
    esac
    shift
done
if [[ -z "$manifest" || ! -f "$manifest" ]]; then
    echo "usage: scripts/homebrew-formula.sh [--output <dir>] <manifest.json>" >&2
    exit 64
fi

"$SCRIPT_DIR/check-cli-manifest.sh" "$manifest" >&2 \
    || { echo "error: $manifest failed its checks; no formula written" >&2; exit 1; }

# The check has validated every value (X.Y.Z, hex, the fixed url and binary names), so none needs
# quoting in Ruby.
read -r version url sha binary < <(python3 -I -c '
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
print(data["version"], data["url"], data["sha256"], data["binary"])
' "$manifest")

case "$binary" in
    belfry) class=Belfry; desc="Command-line client for Belfry terminal servers" ;;
    belfry-beta) class=BelfryBeta; desc="Command-line client for Belfry Beta terminal servers" ;;
    *) echo "error: unexpected binary $binary" >&2; exit 1 ;;
esac
manifest_url="$BELFRY_SITE/downloads/$(basename "$manifest")"

formula="$output/Formula/$binary.rb"
mkdir -p "$(dirname "$formula")"
# brew audit --strict calls a version that the url already names redundant.
version_line=""
[[ "$url" == *"-$version.zip" ]] || version_line=$'\n'"  version \"$version\""
cat > "$formula" <<EOF
class $class < Formula
  desc "$desc"
  homepage "$BELFRY_SITE"
  url "$url"$version_line
  sha256 "$sha"

  livecheck do
    url "$manifest_url"
    strategy :json do |json|
      json["version"]
    end
  end

  depends_on macos: :sequoia

  def install
    bin.install "$binary"
  end

  test do
    assert_match "$binary #{version}", shell_output("#{bin}/$binary --version")
  end
end
EOF
chmod 644 "$formula"
echo "$formula"
echo "    $class $version, $url" >&2
echo "    tap: $BELFRY_HOMEBREW_TAP (brew install $BELFRY_HOMEBREW_TAP/$binary)" >&2
