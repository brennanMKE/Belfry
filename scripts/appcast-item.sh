#!/bin/bash
# appcast-item.sh: the Sparkle <item> for a Belfry release DMG, made from the DMG itself: the
# version and build are read from the app inside it, the length is its byte count, and the EdDSA
# signature is Sparkle's sign_update over it (key in the Keychain, account "Belfry"). Never type
# these by hand (Batty #0226 shipped a hand-typed build number that didn't match its DMG).
#
#   scripts/appcast-item.sh dist/Belfry-<version>.dmg            THE OWNER'S: signs (may ask for
#                                                                the Keychain); prints the item
#   scripts/appcast-item.sh --insert dist/Belfry-<version>.dmg   the owner's: also puts the item
#                                                                first in website/appcast.xml and
#                                                                copies the DMG to
#                                                                website/downloads/Belfry-<version>.dmg
#   scripts/appcast-item.sh --dry-run <dmg>                      anyone: no signing (a placeholder
#                                                                signature); never publishable,
#                                                                so --insert is refused
#   --sign-update <path>                                         this sign_update binary
#
# The enclosure is https://belfry.sstools.co/downloads/Belfry-<version>.dmg and the release notes
# link https://belfry.sstools.co/changelog.html#v<X-Y-Z>.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=release-lib.sh
source "$SCRIPT_DIR/release-lib.sh"

dry_run=0
insert=0
sign_update=""
dmg=""
while (( $# )); do
    case "$1" in
        --dry-run) dry_run=1 ;;
        --insert) insert=1 ;;
        --sign-update) sign_update="${2:?--sign-update needs a path}"; shift ;;
        -h|--help) sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) echo "appcast-item: unknown flag $1" >&2; exit 2 ;;
        *) dmg="$1" ;;
    esac
    shift
done
if [[ -z "$dmg" || ! -f "$dmg" ]]; then
    echo "usage: scripts/appcast-item.sh [--dry-run | --insert] [--sign-update <path>] <Belfry-X.Y.Z.dmg>" >&2
    exit 2
fi
if (( dry_run && insert )); then
    echo "error: --insert with --dry-run would publish a placeholder signature" >&2
    exit 2
fi

mount_dir=$(mktemp -d "${TMPDIR:-/tmp}/belfry-appcast.XXXXXX")
mounted=""
cleanup() {
    [[ -n "$mounted" ]] && hdiutil detach "$mounted" -quiet 2>/dev/null
    rm -rf "$mount_dir"
}
trap cleanup EXIT
mounted=$(hdiutil attach "$dmg" -nobrowse -noautoopen -readonly -mountrandom "$mount_dir" \
    | awk -F'\t' '/\/belfry-appcast/ { print $NF }' | tail -1)
[[ -n "$mounted" && -d "$mounted" ]] || { echo "error: could not mount $dmg" >&2; exit 1; }
app=$(find "$mounted" -maxdepth 1 -name '*.app' -type d | head -1)
[[ -n "$app" ]] || { echo "error: no .app in $dmg" >&2; exit 1; }
plist="$app/Contents/Info.plist"
bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")
build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist")
min_system=$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$plist")
[[ "$bundle_id" == co.sstools.Belfry ]] || { echo "error: $dmg holds $bundle_id; only Belfry.app (co.sstools.Belfry) has an appcast" >&2; exit 1; }
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$build" =~ ^[0-9]{12}$ ]] \
    || { echo "error: version '$version' / build '$build' are not X.Y.Z / YYYYMMDDHHMM: not a release build" >&2; exit 1; }

newest_build=$(newest_appcast_build)
newest_version=$(newest_appcast_version)
order_ok=1
if ! build_number_is_newer "$build" "$newest_build"; then
    echo "warning: build $build is not greater than the appcast's newest sparkle:version $newest_build" >&2; order_ok=0
fi
if [[ -n "$newest_version" && "$(ver_cmp "$version" "$newest_version")" != 1 ]]; then
    echo "warning: version $version is not greater than the appcast's newest $newest_version" >&2; order_ok=0
fi

length=$(stat -f '%z' "$dmg")
if (( dry_run )); then
    signature="DRY-RUN-NOT-SIGNED"
else
    [[ -n "$sign_update" ]] || sign_update=$(find_sparkle_tool sign_update) || {
        echo "error: sign_update not found; run App/build.sh build prod once (it fetches Sparkle), or pass --sign-update" >&2
        exit 1
    }
    sig_line=$("$sign_update" --account "$BELFRY_SPARKLE_ACCOUNT" "$dmg")
    signature=$(echo "$sig_line" | grep -oE 'sparkle:edSignature="[^"]+"' | sed -E 's/.*="([^"]+)"/\1/')
    signed_length=$(echo "$sig_line" | grep -oE 'length="[0-9]+"' | grep -oE '[0-9]+')
    [[ -n "$signature" && "$signed_length" == "$length" ]] \
        || { echo "error: sign_update output not understood, or its length isn't the DMG's ($length): $sig_line" >&2; exit 1; }
fi

item=$(cat <<EOF
    <item>
      <title>${version}</title>
      <pubDate>$(LC_ALL=C date -u +"%a, %d %b %Y %H:%M:%S +0000")</pubDate>
      <sparkle:minimumSystemVersion>${min_system}</sparkle:minimumSystemVersion>
      <sparkle:releaseNotesLink>${BELFRY_SITE}/changelog.html#v${version//./-}</sparkle:releaseNotesLink>
      <description><![CDATA[
        TODO: user-visible release notes for ${version}.
      ]]></description>
      <enclosure
        url="${BELFRY_SITE}/downloads/Belfry-${version}.dmg"
        sparkle:version="${build}"
        sparkle:shortVersionString="${version}"
        sparkle:edSignature="${signature}"
        length="${length}"
        type="application/octet-stream" />
    </item>
EOF
)
echo "$item"
echo >&2
echo "Belfry ${version} (build ${build}), ${length} bytes$( ((dry_run)) && echo ', NOT SIGNED (dry run): never publish this item')." >&2

if (( !insert )); then
    echo "  Next: scripts/appcast-item.sh --insert \"$dmg\", or paste it as the FIRST <item> in website/appcast.xml" >&2
    echo "        and copy the DMG to website/downloads/Belfry-${version}.dmg; fill in <description>." >&2
    exit 0
fi

(( order_ok )) || { echo "error: refusing --insert: this release is not newer than the appcast's newest" >&2; exit 1; }
if [[ ! -f "$APPCAST" ]]; then
    echo "error: website/appcast.xml doesn't exist yet (the website is issue 0094). The item is printed above." >&2
    exit 1
fi
if grep -q "sparkle:version=\"${build}\"" "$APPCAST"; then
    echo "error: website/appcast.xml already has build ${build}" >&2
    exit 1
fi
item_file="$mount_dir.item"
echo "$item" > "$item_file"
# First <item> (newest first); before </channel> in an empty channel.
ITEM_FILE="$item_file" perl -0777 -i -pe '
    BEGIN { local $/; open my $f, "<", $ENV{ITEM_FILE} or die; $item = <$f>; }
    s{^([ \t]*<item>)}{$item\n$1}m or s{^([ \t]*</channel>)}{$item\n$1}m or die "no <item> or </channel>\n";
' "$APPCAST"
rm -f "$item_file"
xmllint --noout "$APPCAST" || { echo "error: website/appcast.xml no longer parses; check the edit (git diff website/appcast.xml)" >&2; exit 1; }
mkdir -p "$RELEASE_REPO/website/downloads"
cp "$dmg" "$RELEASE_REPO/website/downloads/Belfry-${version}.dmg"
echo "  Inserted into website/appcast.xml and copied to website/downloads/Belfry-${version}.dmg." >&2
echo "  Fill in its <description>, then git diff website/." >&2
