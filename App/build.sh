#!/bin/zsh
# build.sh: builds Belfry.app (App/) from the XcodeGen spec.
#
#   ./build.sh project                      generate Belfry.xcodeproj from project.yml
#   ./build.sh build [beta|prod] [--release]
#                                           local build, signed ad hoc (no team, no certificate,
#                                           no Keychain); Beta by default. The app lands in
#                                           App/build/<variant>/DerivedData/Build/Products/<Config>/
#   ./build.sh test                         swift test for the package, BelfryAppKit's tests included
#   ./build.sh package [beta|prod] --sign [--notarize]
#                                           THE OWNER'S ONLY: archive Release, signed with the
#                                           existing Developer ID Application certificate of
#                                           BELFRY_TEAM_ID (Manual signing; never
#                                           -allowProvisioningUpdates, never a new certificate),
#                                           and make dist/<App>-<version>.dmg. --notarize also
#                                           submits it with notarytool (keychain profile
#                                           BELFRY_NOTARY_PROFILE) and staples it: only with the
#                                           owner's go-ahead, each time.
#
# Prod or Beta is chosen by passing Config/Prod.xcconfig or Config/Beta.xcconfig as an override
# xcconfig; they set only BELFRY_* values, which only the Belfry target reads.

set -euo pipefail

APP_DIR="${0:A:h}"
REPO="${APP_DIR:h}"
PROJECT="$APP_DIR/Belfry.xcodeproj"
cd "$APP_DIR"

action="${1:-build}"
(( $# )) && shift
variant=beta
release=0
sign=0
notarize=0
for arg in "$@"; do
    case $arg in
        beta|prod) variant=$arg ;;
        --release) release=1 ;;
        --sign) sign=1 ;;
        --notarize) notarize=1 ;;
        *) print -u2 "unknown argument: $arg"; exit 64 ;;
    esac
done
override="$APP_DIR/Config/${(C)variant}.xcconfig"
# One per variant: Xcode drops the other variant's app from a shared products folder.
DERIVED="$APP_DIR/build/$variant/DerivedData"
app_name=$([[ $variant == prod ]] && print "Belfry" || print "Belfry Beta")

generate() {
    command -v xcodegen >/dev/null || { print -u2 "xcodegen is required: brew install xcodegen"; exit 2; }
    xcodegen generate --spec "$APP_DIR/project.yml" --project "$APP_DIR" --quiet
}

# Fails if the app's executable can't load its frameworks (bad signatures, library validation,
# missing symlinks): it runs with --load-check, which exits as soon as the app starts.
load_check() {
    local app=$1 executable
    executable=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Contents/Info.plist")
    if ! "$app/Contents/MacOS/$executable" --load-check; then
        print -u2 "load check failed: $app doesn't launch (see Console for the dyld error)"
        exit 1
    fi
    [[ -L "$app/Contents/Frameworks/Sparkle.framework/Versions/Current" ]] \
        || { print -u2 "load check failed: Sparkle.framework lost its symlinks"; exit 1; }
}

case $action in
    project)
        generate
        ;;
    build)
        generate
        configuration=$([[ $release == 1 ]] && print Release || print Debug)
        xcodebuild build -project "$PROJECT" -scheme Belfry -configuration "$configuration" \
            -destination 'platform=macOS' -derivedDataPath "$DERIVED" -xcconfig "$override" \
            CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= -quiet
        app="$DERIVED/Build/Products/$configuration/$app_name.app"
        codesign --verify --deep --strict "$app"
        load_check "$app"
        print "Built $app (ad hoc)"
        ;;
    test)
        swift build --package-path "$REPO"
        swift test --package-path "$REPO"
        ;;
    package)
        (( sign )) || { print -u2 "package needs --sign: a Developer ID build is the only kind worth packaging"; exit 64; }
        [[ -n ${BELFRY_TEAM_ID:-} ]] || { print -u2 "set BELFRY_TEAM_ID to the team whose existing Developer ID certificate signs it"; exit 2; }
        generate
        archive="$APP_DIR/build/$variant/$app_name.xcarchive"
        rm -rf "$archive"
        xcodebuild archive -project "$PROJECT" -scheme Belfry -configuration Release \
            -destination 'generic/platform=macOS' -derivedDataPath "$DERIVED" -xcconfig "$override" \
            -archivePath "$archive" \
            CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Developer ID Application" DEVELOPMENT_TEAM="$BELFRY_TEAM_ID" \
            ENABLE_HARDENED_RUNTIME=YES OTHER_CODE_SIGN_FLAGS=--timestamp
        app="$archive/Products/Applications/$app_name.app"
        codesign --verify --deep --strict --verbose=2 "$app"
        load_check "$app"
        version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
        mkdir -p "$REPO/dist"
        dmg="$REPO/dist/${app_name// /-}-$version.dmg"
        staging=$(mktemp -d "${TMPDIR:-/tmp}/belfry-dmg.XXXXXX")
        ditto "$app" "$staging/$app_name.app"
        ln -s /Applications "$staging/Applications"
        rm -f "$dmg"
        hdiutil create -volname "$app_name" -srcfolder "$staging" -format UDZO -fs HFS+ "$dmg"
        rm -rf "$staging"
        codesign --force --sign "Developer ID Application" --timestamp "$dmg"
        if (( notarize )); then
            [[ -n ${BELFRY_NOTARY_PROFILE:-} ]] || { print -u2 "set BELFRY_NOTARY_PROFILE (a notarytool keychain profile)"; exit 2; }
            xcrun notarytool submit "$dmg" --keychain-profile "$BELFRY_NOTARY_PROFILE" --wait
            xcrun stapler staple "$dmg"
            spctl --assess --type open --context context:primary-signature --verbose "$dmg"
        fi
        print "Packaged $dmg"
        ;;
    *)
        print -u2 "usage: build.sh project | build [beta|prod] [--release] | test | package [beta|prod] --sign [--notarize]"
        exit 64
        ;;
esac
