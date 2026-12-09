#!/bin/zsh
# embed-host.sh: the Belfry target's Embed phase (run by Xcode, after compiling, before signing).
#
# Builds the variant's belfry-host and CLI from the package (release) and puts them, with the web
# UI's resource bundle, in Contents/Helpers: not Contents/MacOS, where prod's `belfry` and the app's
# `Belfry` are one file on a case-insensitive volume. belfry-host finds the bundle beside itself
# and puts its own folder (so the CLI) on its shells' PATH. The variant's LaunchAgent goes in
# Contents/Library/LaunchAgents. Every
# piece is signed with the build's own identity: ad hoc ("-") for local builds; the Developer ID
# identity, hardened runtime and a secure timestamp only when build.sh package --sign runs it.

set -euo pipefail

case "${BELFRY_VARIANT:-}" in
    prod) host=belfry-host; cli=belfry; other_host=belfry-host-beta; other_cli=belfry-beta ;;
    beta) host=belfry-host-beta; cli=belfry-beta; other_host=belfry-host; other_cli=belfry ;;
    *) print -u2 "error: BELFRY_VARIANT must be prod or beta (got '${BELFRY_VARIANT:-}')"; exit 1 ;;
esac
label="${PRODUCT_BUNDLE_IDENTIFIER}.host"
plist_src="${SRCROOT}/Config/LaunchAgents/${label}.plist"
[[ -f $plist_src ]] || { print -u2 "error: no LaunchAgent plist for ${PRODUCT_BUNDLE_IDENTIFIER}"; exit 1 }

archflags=()
for a in ${=ARCHS}; do archflags+=(--arch "$a"); done
package="${SRCROOT:h}"
# Xcode's environment points the compiler at the app's SDK settings; swift build sets its own.
unset SDKROOT MACOSX_DEPLOYMENT_TARGET SWIFT_DEBUG_INFORMATION_FORMAT
for product in $host $cli; do
    xcrun swift build --package-path "$package" -c release --product "$product" "${archflags[@]}"
done
bin="$(xcrun swift build --package-path "$package" -c release "${archflags[@]}" --show-bin-path)"

helpers="${TARGET_BUILD_DIR}/${CONTENTS_FOLDER_PATH}/Helpers"
agents="${TARGET_BUILD_DIR}/${CONTENTS_FOLDER_PATH}/Library/LaunchAgents"
mkdir -p "$helpers" "$agents"
# A product folder that held the other variant keeps none of its pieces.
rm -f "$helpers/$other_host" "$helpers/$other_cli"
find "$agents" -maxdepth 1 -name '*.host.plist' ! -name "${label}.plist" -delete
rm -rf "$helpers/$host" "$helpers/$cli" "$helpers/Belfry_BelfryWeb.bundle"
/bin/cp -f "$bin/$host" "$bin/$cli" "$helpers/"
/bin/cp -R "$bin/Belfry_BelfryWeb.bundle" "$helpers/"
/bin/cp -f "$plist_src" "$agents/${label}.plist"

if [[ ${CODE_SIGNING_ALLOWED:-NO} == YES && -n ${EXPANDED_CODE_SIGN_IDENTITY:-} ]]; then
    timestamp=--timestamp=none
    [[ ${ACTION:-build} == install ]] && timestamp=--timestamp
    for item in "$helpers/Belfry_BelfryWeb.bundle" "$helpers/$cli" "$helpers/$host"; do
        codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY}" --options runtime $timestamp "$item"
    done
else
    print "note: code signing disabled; embedded helpers left as the linker signed them"
fi
