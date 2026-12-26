#!/bin/bash
# release.sh: builds the Belfry.app release DMG. The steps around it are in scripts/RELEASE.md.
#
#   scripts/release.sh                  THE OWNER'S: archive Release with the existing Developer ID
#                                       Application certificate (Manual signing), export, re-sign
#                                       every helper, check every signature, keep the dSYMs, make
#                                       and sign the DMG, notarize (the App Store Connect
#                                       key file, or $BELFRY_NOTARY_PROFILE if set), staple,
#                                       verify, and print the appcast item (signs with the Sparkle
#                                       key). Output: dist/Belfry-<version>.dmg and its dSYMs,
#                                       and dist/belfry-cli-<version>.zip (the CLI alone, for Macs
#                                       that never run a server; notarized, not stapled) with its
#                                       .sha256, and dist/belfry-cli.json (its manifest).
#   scripts/release.sh --no-notarize    the owner's: the same, Developer ID signed, but not
#                                       submitted to Apple (a signing check; not distributable)
#   scripts/release.sh --dry-run        anyone, agents included: the same pipeline signed ad hoc
#                                       (no certificate, no Keychain, no network to Apple, no
#                                       export, no notarization), into a temporary folder
#   --beta                              Belfry Beta.app instead (no Sparkle, no appcast gates)
#   --output <dir>                      where build/ and dist/ go (default: the repo's App/build
#                                       and dist/; a new temporary folder for --dry-run)
#   --allow-dirty                       with --dry-run or --no-notarize only: don't refuse a
#                                       working tree with changes
#   --skip-credential-check             skip `preflight.sh --credentials-only` (deliberate)
#   --allow-major                       THE OWNER'S, only when he says so: allow a version >= 1.0.0
#
# Never: a new certificate, Automatic signing, -allowProvisioningUpdates, or any change to the
# Keychain. Gates: a clean tree, MARKETING_VERSION set only in App/Config/App.xcconfig and equal to
# the package's BelfryVersion, a marketing version and build number greater than the appcast's
# newest (prod), the whole aarch64 Linux build (scripts/linux-compile-check.sh --require-glibc; not
# for --dry-run), and the built bundle's versions and Sparkle keys.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=release-lib.sh
source "$SCRIPT_DIR/release-lib.sh"
# shellcheck source=website-target.sh
source "$SCRIPT_DIR/website-target.sh"
REPO="$RELEASE_REPO"

dry_run=0
notarize=1
variant=prod
output=""
allow_dirty=0
skip_credentials=0
while (( $# )); do
    case "$1" in
        --dry-run) dry_run=1; notarize=0 ;;
        --no-notarize) notarize=0 ;;
        --beta) variant=beta ;;
        --prod) variant=prod ;;
        --output) output="${2:?--output needs a folder}"; shift ;;
        --allow-dirty) allow_dirty=1 ;;
        --skip-credential-check) skip_credentials=1 ;;
        --allow-major) allow_major=1 ;;
        -h|--help) sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "release.sh: unknown argument $1" >&2; exit 64 ;;
    esac
    shift
done
if (( allow_dirty && !dry_run && notarize )); then
    echo "error: --allow-dirty is only for --dry-run or --no-notarize; a notarized release comes from a clean tree" >&2
    exit 64
fi

step() { echo; echo "==> $*"; }
die() { echo "error: $*" >&2; exit 1; }

if [[ $variant == prod ]]; then
    app_name="Belfry"; bundle_id="co.sstools.Belfry"; override="$PROD_XCCONFIG"
else
    app_name="Belfry Beta"; bundle_id="co.sstools.Belfry.beta"; override="$BETA_XCCONFIG"
fi
file_stem="${app_name// /-}"

if (( dry_run )); then
    identity="-"
    team=""
    sign_mode=(--adhoc)
    timestamp="--timestamp=none"
    [[ -n "$output" ]] || output="$(mktemp -d "${TMPDIR:-/tmp}/belfry-release-dry.XXXXXX")"
    work="$output/build"
    dist="$output/dist"
else
    identity="$BELFRY_SIGN_IDENTITY"
    team="$BELFRY_TEAM_ID"
    sign_mode=()
    timestamp="--timestamp"
    work="${output:-$REPO/App/build}/release-$variant"
    dist="${output:+$output/}dist"
    [[ -n "$output" ]] || dist="$REPO/dist"
fi
archive="$work/$app_name.xcarchive"
export_dir="$work/Export"
derived="$work/DerivedData"

echo "Belfry release: $app_name ($variant), $( ((dry_run)) && echo 'DRY RUN, ad hoc' || echo 'Developer ID')$( ((notarize)) && echo ', notarized')"
echo "  build: $work"
echo "  dist:  $dist"

# --- Gates -------------------------------------------------------------------

if (( !dry_run && !skip_credentials )); then
    step "Release credentials (scripts/preflight.sh --credentials-only)"
    flags=(--credentials-only)
    [[ $variant == beta ]] && flags+=(--beta)
    (( notarize )) || flags+=(--no-notarize)
    "$SCRIPT_DIR/preflight.sh" "${flags[@]}" || die "this Mac can't make this release; see the [x] items above (scripts/RELEASE.md, Credentials)"
fi

step "Gates"
problems=$(workspace_problems)
if [[ -n "$problems" ]]; then
    echo "$problems" | sed 's/^/    /'
    if (( allow_dirty || dry_run )); then
        echo "    warning: working tree not clean (allowed for this run)"
    else
        die "the working tree is not clean; commit or stash first"
    fi
else
    echo "    working tree clean"
fi

"$REPO/App/build.sh" project
strays=$(version_setting_strays)
if [[ -n "$strays" ]]; then
    echo "$strays" | sed 's/^/    /'
    die "MARKETING_VERSION / CURRENT_PROJECT_VERSION must be set in App/Config/App.xcconfig only"
fi
version=$(marketing_version)
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "MARKETING_VERSION '$version' in App/Config/App.xcconfig is not X.Y.Z"
[[ "$(package_version)" == "$version" ]] \
    || die "BelfryVersion.string ($(package_version), Sources/BelfryProtocol/Status.swift) != MARKETING_VERSION ($version); they ship and are tagged together"
refusal=$(major_bump_refusal "$version" "${allow_major:-0}"); [[ -z "$refusal" ]] || die "$refusal"
echo "    version $version (App.xcconfig only, equals BelfryVersion)"

build_number=$(release_build_number)
if [[ $variant == prod ]]; then
    newest_build=$(newest_appcast_build)
    newest_version=$(newest_appcast_version)
    if ! build_number_is_newer "$build_number" "$newest_build"; then
        die "build number $build_number (UTC YYYYMMDDHHMM) is not greater than the appcast's newest sparkle:version ($newest_build); Sparkle would not offer it. Check the clock$([[ $build_number == "$newest_build" ]] && echo '; equal: re-run next minute')."
    fi
    if [[ -n "$newest_version" && "$(ver_cmp "$version" "$newest_version")" != 1 ]]; then
        die "MARKETING_VERSION $version is not greater than the appcast's newest release $newest_version; bump it in App/Config/App.xcconfig (and BelfryVersion)"
    fi
    echo "    build $build_number > appcast's newest ${newest_build:-(none: first release)}; $version > ${newest_version:-(none)}"
else
    echo "    build $build_number (Beta: no appcast)"
fi

if (( !dry_run )); then
    # v0.4.3 was tagged from a tree that didn't build for Linux, while the check was skipped for
    # want of the SDK: a release now needs the whole glibc build to pass.
    step "Linux compile check (scripts/linux-compile-check.sh --require-glibc)"
    mkdir -p "$dist"
    "$REPO/scripts/linux-compile-check.sh" --require-glibc >"$dist/linux-compile-check.log" 2>&1 \
        || { tail -20 "$dist/linux-compile-check.log" | sed 's/^/    /'; die "Belfry doesn't build for Linux, or the glibc SDK is missing (scripts/linux/build.sh makes it); log: $dist/linux-compile-check.log"; }
    echo "    every target and the tests build for aarch64 Linux"
    rm -f "$dist/linux-compile-check.log"
fi

# --- Archive -----------------------------------------------------------------

step "Archiving Release ($([[ -n $team ]] && echo "Developer ID, team $team, Manual" || echo 'ad hoc'))"
rm -rf "$archive" "$export_dir"
mkdir -p "$work" "$dist"
build_settings=(
    CODE_SIGN_STYLE=Manual
    "CODE_SIGN_IDENTITY=$([[ -n $team ]] && echo 'Developer ID Application' || echo '-')"
    "DEVELOPMENT_TEAM=$team"
    ENABLE_HARDENED_RUNTIME=YES
    "CURRENT_PROJECT_VERSION=$build_number"
)
[[ -n $team ]] && build_settings+=(OTHER_CODE_SIGN_FLAGS=--timestamp)
resolved_was_clean=0
package_resolved_clean && resolved_was_clean=1
# Only the committed App/Package.resolved (issue 0095): a release never floats a dependency.
xcodebuild archive -project "$REPO/App/Belfry.xcodeproj" -scheme Belfry -configuration Release \
    -onlyUsePackageVersionsFromResolvedFile \
    -destination 'generic/platform=macOS' -derivedDataPath "$derived" -xcconfig "$override" \
    -archivePath "$archive" -quiet "${build_settings[@]}"
if (( resolved_was_clean )); then restore_package_resolved; fi

archived_app="$archive/Products/Applications/$app_name.app"
[[ -d "$archived_app" ]] || die "no $app_name.app in $archive"
[[ -d "$archive/dSYMs/$app_name.app.dSYM" ]] || die "no $app_name.app.dSYM in the archive; a release without it can't be symbolicated"

# belfry-host and the CLI are built by `swift build` in the Embed phase, which makes no dSYM. Their
# debug map still points at the package's object files, so make them here, before anything else
# touches the binaries, and check each UUID matches its binary.
step "dSYMs for the helpers"
while IFS= read -r -d '' bin; do
    [[ "$(file -b "$bin")" == *Mach-O* ]] || continue
    dsym="$archive/dSYMs/$(basename "$bin").dSYM"
    rm -rf "$dsym"
    xcrun dsymutil "$bin" -o "$dsym" 2>&1 | grep -v '^warning: no debug symbols' || true
    want=$(xcrun dwarfdump --uuid "$bin" | awk '{ print $2 }' | sort)
    got=$(xcrun dwarfdump --uuid "$dsym" 2>/dev/null | awk '{ print $2 }' | sort)
    [[ -n "$got" && "$got" == "$want" ]] || die "dSYM for $(basename "$bin") doesn't match its UUIDs ($want)"
    echo "    $(basename "$bin").dSYM: $(echo "$want" | tr '\n' ' ')"
done < <(find "$archived_app/Contents/Helpers" -maxdepth 1 -type f -print0)

# --- Export ------------------------------------------------------------------

if [[ -n $team ]]; then
    step "Exporting (developer-id, Manual signing)"
    export_plist="$work/exportOptions.plist"
    cat > "$export_plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>developer-id</string>
    <key>teamID</key>
    <string>$team</string>
    <key>signingStyle</key>
    <string>manual</string>
    <key>signingCertificate</key>
    <string>Developer ID Application</string>
</dict>
</plist>
EOF
    xcodebuild -exportArchive -archivePath "$archive" -exportPath "$export_dir" -exportOptionsPlist "$export_plist"
else
    step "Copying the app out of the archive (dry run: no export)"
    mkdir -p "$export_dir"
    ditto "$archived_app" "$export_dir/$app_name.app"
fi
app="$export_dir/$app_name.app"
[[ -d "$app" ]] || die "no $app_name.app at $export_dir"

# --- Re-sign -----------------------------------------------------------------

# Export re-signs nested code it recognizes (Contents/Frameworks, Sparkle's XPC services and
# Autoupdate), but a loose Mach-O in Contents/Helpers keeps whatever the Embed phase gave it (Batty
# #0273). Re-sign everything in Helpers, found by scanning, inside out, then the app to refresh its
# seal. No entitlements are added; any already present are kept.
step "Re-signing Contents/Helpers and re-sealing the app ($([[ -n $team ]] && echo "$identity" || echo 'ad hoc'))"
sign() {
    codesign --force --sign "$identity" --options runtime "$timestamp" --preserve-metadata=identifier,entitlements "$1"
    echo "    signed: ${1#"$app"/}"
}
helpers="$app/Contents/Helpers"
[[ -d "$helpers" ]] || die "no Contents/Helpers in $app_name.app"
while IFS= read -r -d '' f; do
    if [[ "$(file -b "$f")" == *Mach-O* ]]; then sign "$f"; fi
done < <(find "$helpers" -type f -print0)
while IFS= read -r d; do
    [[ -n "$d" ]] && sign "$d"
done < <(find "$helpers" -mindepth 1 -type d \( -name '*.bundle' -o -name '*.framework' -o -name '*.app' -o -name '*.xpc' \) -print \
         | awk '{ print length($0) "\t" $0 }' | sort -rn | cut -f2-)
codesign --force --sign "$identity" --options runtime "$timestamp" --preserve-metadata=identifier,entitlements "$app"
echo "    signed: $app_name.app (seal refreshed)"

"$SCRIPT_DIR/check-signatures.sh" ${sign_mode[@]+"${sign_mode[@]}"} "$app" || die "a signature in $app_name.app is wrong (FAIL lines above); nothing was submitted"

# --- Bundle contents ---------------------------------------------------------

step "Checking the built bundle"
plist="$app/Contents/Info.plist"
read_key() { /usr/libexec/PlistBuddy -c "Print :$1" "$plist" 2>/dev/null || true; }
[[ "$(read_key CFBundleIdentifier)" == "$bundle_id" ]] || die "CFBundleIdentifier is $(read_key CFBundleIdentifier), expected $bundle_id"
[[ "$(read_key CFBundleShortVersionString)" == "$version" ]] || die "CFBundleShortVersionString $(read_key CFBundleShortVersionString) != MARKETING_VERSION $version"
[[ "$(read_key CFBundleVersion)" == "$build_number" ]] || die "CFBundleVersion $(read_key CFBundleVersion) != build number $build_number"
feed=$(read_key SUFeedURL); key=$(read_key SUPublicEDKey)
if [[ $variant == prod ]]; then
    [[ "$feed" == "$BELFRY_FEED_URL" ]] || die "SUFeedURL is '$feed', expected $BELFRY_FEED_URL (App/Config/Prod.xcconfig)"
    if [[ -z "$key" ]]; then
        (( dry_run )) || die "SUPublicEDKey is empty: set BELFRY_SU_PUBLIC_ED_KEY in App/Config/Prod.xcconfig (scripts/RELEASE.md, Sparkle key)"
        echo "    warning: SUPublicEDKey is empty (allowed for a dry run; a release refuses it)"
    fi
else
    [[ -z "$feed" && -z "$key" ]] || die "Belfry Beta must not carry a Sparkle feed or key (App/Config/Beta.xcconfig)"
fi
sparkle_version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Frameworks/Sparkle.framework/Resources/Info.plist" 2>/dev/null || echo unknown)
echo "    $bundle_id $version ($build_number), SUFeedURL ${feed:-none}, Sparkle $sparkle_version"

if (( dry_run )); then
    echo "    load check skipped (dry run: the app is never run)"
else
    executable=$(read_key CFBundleExecutable)
    "$app/Contents/MacOS/$executable" --load-check || die "$app_name.app doesn't load its frameworks (see Console for the dyld error)"
    echo "    load check passed"
fi

# --- dSYMs -------------------------------------------------------------------

step "Keeping the dSYMs"
dsym_zip="$dist/$file_stem-$version-$build_number-dSYM.zip"
dsym_txt="$dist/$file_stem-$version-$build_number-dSYM.txt"
rm -f "$dsym_zip" "$dsym_txt"
# --sequesterRsrc keeps AppleDouble files out of the dSYMs, where they break dwarfdump.
ditto -c -k --sequesterRsrc --keepParent "$archive/dSYMs" "$dsym_zip"
{
    echo "$app_name $version (build $build_number), $(git -C "$REPO" rev-parse --short HEAD), Sparkle $sparkle_version"
    echo "UUIDs, to match a crash report's Binary Images:"
    (cd "$archive" && xcrun dwarfdump --uuid dSYMs/*.dSYM)
} > "$dsym_txt"
echo "    $dsym_zip"
if (( !dry_run )); then
    saved="$HOME/Library/Developer/Xcode/Archives/$(date -u +%Y-%m-%d)/$app_name $version $build_number.xcarchive"
    mkdir -p "$(dirname "$saved")" && rm -rf "$saved" && ditto "$archive" "$saved" \
        && echo "    archive kept at $saved" || echo "    warning: could not keep the archive in Xcode's Archives (non-fatal)"
fi

# --- DMG ---------------------------------------------------------------------

# The DMG is built under the volume's name and renamed once done: macOS can rename a DMG whose
# file name differs from its volume during notarization (Batty).
step "Making the DMG"
work_dmg="$dist/$app_name.dmg"
dmg="$dist/$file_stem-$version.dmg"
rm -f "$work_dmg" "$dmg"
command -v create-dmg >/dev/null || die "create-dmg is required: brew install create-dmg"
icon="$app/Contents/Resources/$(read_key CFBundleIconFile)"; [[ "$icon" == *.icns ]] || icon="$icon.icns"
make_dmg() {
    local extra=("$@") volicon=()
    [[ -f "$icon" ]] && volicon=(--volicon "$icon")
    create-dmg --volname "$app_name" ${volicon[@]+"${volicon[@]}"} --window-pos 200 120 --window-size 600 400 \
        --icon-size 100 --icon "$app_name.app" 175 190 --hide-extension "$app_name.app" \
        --app-drop-link 425 190 --no-internet-enable ${extra[@]+"${extra[@]}"} "$work_dmg" "$app"
}
# A dry run never drives Finder (its window layout is AppleScript); a release tries the styled
# layout first and falls back to a plain one, as Batty does.
if (( dry_run )); then
    make_dmg --skip-jenkins >/dev/null || die "create-dmg failed"
elif ! make_dmg; then
    echo "    warning: styled DMG failed; retrying without the Finder layout"
    rm -f "$dist"/rw.*.dmg "$work_dmg"
    make_dmg --skip-jenkins || die "create-dmg failed twice"
fi

if [[ -n $team ]]; then
    step "Signing the DMG"
    codesign --force --sign "$identity" --timestamp "$work_dmg"
fi

if (( notarize )); then
    step "Notarizing ($NOTARY_ROUTE; usually 2-10 minutes)"
    notary_out=$(xcrun notarytool submit "$work_dmg" "${NOTARY_AUTH[@]}" --wait --timeout 30m 2>&1) || true
    echo "$notary_out" | sed 's/^/    /'
    if ! grep -qE '^[[:space:]]*status: Accepted' <<< "$notary_out"; then
        submission=$(echo "$notary_out" | awk '/^[[:space:]]*id:/ { print $2; exit }')
        die "notarization was not accepted. Log: xcrun notarytool log ${submission:-<id>} $(printf '%q ' "${NOTARY_AUTH[@]}")"
    fi
    step "Stapling"
    xcrun stapler staple "$work_dmg"
    xcrun stapler validate "$work_dmg"
fi

mv "$work_dmg" "$dmg"

step "Verifying the DMG"
if (( dry_run )); then
    "$SCRIPT_DIR/verify-dmg.sh" --adhoc "$dmg"
elif (( !notarize )); then
    "$SCRIPT_DIR/verify-dmg.sh" --signed-only "$dmg"
else
    "$SCRIPT_DIR/verify-dmg.sh" "$dmg"
fi

# --- Standalone CLI zip --------------------------------------------------------

# A client-only Mac needs the CLI, not the server app (issue 0155). The binary is the one in the
# app's Contents/Helpers, already re-signed and checked above. A bare Mach-O can't be stapled, so
# the zip is notarized and Gatekeeper looks the ticket up online at first run.
step "Making the standalone CLI zip"
if [[ $variant == prod ]]; then cli_name=belfry; else cli_name=belfry-beta; fi
cli_bin="$helpers/$cli_name"
[[ -f "$cli_bin" ]] || die "no $cli_name in $app_name.app/Contents/Helpers"
cli_zip="$dist/$cli_name-cli-$version.zip"
cli_stage="$work/cli"
rm -rf "$cli_stage" "$cli_zip" "$cli_zip.sha256"
mkdir -p "$cli_stage"
ditto "$cli_bin" "$cli_stage/$cli_name"
ditto -c -k --norsrc "$cli_stage/$cli_name" "$cli_zip"
echo "    $cli_zip"

if (( notarize )); then
    step "Notarizing the CLI zip ($NOTARY_ROUTE; no stapling: a bare binary can't hold a ticket)"
    notary_out=$(xcrun notarytool submit "$cli_zip" "${NOTARY_AUTH[@]}" --wait --timeout 30m 2>&1) || true
    echo "$notary_out" | sed 's/^/    /'
    if ! grep -qE '^[[:space:]]*status: Accepted' <<< "$notary_out"; then
        submission=$(echo "$notary_out" | awk '/^[[:space:]]*id:/ { print $2; exit }')
        die "the CLI zip's notarization was not accepted. Log: xcrun notarytool log ${submission:-<id>} $(printf '%q ' "${NOTARY_AUTH[@]}")"
    fi
fi

step "Verifying the CLI zip"
if (( dry_run )); then cli_mode=(--adhoc); elif (( !notarize )); then cli_mode=(--signed-only); else cli_mode=(); fi
"$SCRIPT_DIR/check-cli-zip.sh" ${cli_mode[@]+"${cli_mode[@]}"} --name "$cli_name" --version "$version" "$cli_zip" \
    || die "the CLI zip failed its checks (FAIL lines above)"
(cd "$dist" && shasum -a 256 "$(basename "$cli_zip")" > "$(basename "$cli_zip").sha256")
cli_sha=$(awk '{ print $1 }' "$cli_zip.sha256")
echo "    SHA-256 $cli_sha ($(basename "$cli_zip").sha256)"

# The manifest Batty's Settings reads to offer the current CLI (issue 0159), served beside the zip
# on the website. Each variant's manifest names only its own binary.
step "Writing the CLI manifest"
cli_manifest="$dist/$cli_name-cli.json"
cli_url="$BELFRY_WEBSITE_URL/downloads/$(basename "$cli_zip")"
cat > "$cli_manifest" <<EOF
{
  "version": "$version",
  "url": "$cli_url",
  "sha256": "$cli_sha",
  "minimumMacOS": "15.0",
  "teamID": "$BELFRY_TEAM_ID",
  "binary": "$cli_name"
}
EOF
"$SCRIPT_DIR/check-cli-manifest.sh" --require-zip --zip "$cli_zip" "$cli_manifest" \
    || die "the CLI manifest failed its checks (FAIL lines above)"
echo "    $cli_manifest"

if (( !dry_run )); then
    # Leaving a Release Belfry.app on disk lets LaunchServices pick it for co.sstools.Belfry.
    rm -rf "$export_dir"
fi

echo
echo "Done: $dmg"
echo "      $dsym_zip ($(basename "$dsym_txt") has the UUIDs)"
echo "      $cli_zip (SHA-256 $cli_sha)"
echo "      $cli_manifest (for website/downloads, beside the zip)"
echo "      $app_name $version, build $build_number"
if [[ $variant == prod ]]; then
    echo
    echo "==> Appcast item"
    if (( notarize )); then
        "$SCRIPT_DIR/appcast-item.sh" "$dmg" || echo "note: run scripts/appcast-item.sh \"$dmg\" once the Sparkle key is available"
    else
        "$SCRIPT_DIR/appcast-item.sh" --dry-run "$dmg" || true
        echo "(not notarized: this DMG must not be published)"
    fi
fi
