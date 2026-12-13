#!/bin/zsh
# build.sh: builds Belfry.app (App/) from the XcodeGen spec.
#
#   ./build.sh project                      generate Belfry.xcodeproj from project.yml
#   ./build.sh resolve [beta|prod]          resolve packages; updates App/Package.resolved after a
#                                           dependency bump (Sparkle in project.yml, Package.swift)
#   ./build.sh build [beta|prod] [--release]
#                                           local build, signed ad hoc (no team, no certificate,
#                                           no Keychain); Beta by default. The app lands in
#                                           App/build/<variant>/DerivedData/Build/Products/<Config>/
#   ./build.sh test                         swift test for the package, BelfryAppKit's tests included
#   ./build.sh package [beta|prod] [--sign] [--notarize]
#                                           the release DMG: hands over to scripts/release.sh, the
#                                           one implementation (see scripts/RELEASE.md). Without
#                                           --sign, its ad hoc --dry-run; --sign (THE OWNER'S) is
#                                           Developer ID, Manual signing, existing certificate only;
#                                           --notarize (the owner's, with go-ahead each time) also
#                                           notarizes and staples.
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

# The app's own lock file (Sparkle plus the package's dependencies), committed as
# App/Package.resolved and copied into the generated project. Without one there, Xcode writes the
# app's pins into the package's Package.resolved instead (issue 0095).
PROJECT_RESOLVED="$PROJECT/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
APP_RESOLVED="$APP_DIR/Package.resolved"

generate() {
    command -v xcodegen >/dev/null || { print -u2 "xcodegen is required: brew install xcodegen"; exit 2; }
    xcodegen generate --spec "$APP_DIR/project.yml" --project "$APP_DIR" --quiet
    mkdir -p "${PROJECT_RESOLVED:h}"
    cp "$APP_RESOLVED" "$PROJECT_RESOLVED"
}

# After a build resolved something new (a bumped dependency), carry it back to the committed copy.
keep_resolved() {
    if ! cmp -s "$PROJECT_RESOLVED" "$APP_RESOLVED"; then
        cp "$PROJECT_RESOLVED" "$APP_RESOLVED"
        print "App/Package.resolved changed: commit it with the dependency bump"
    fi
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
    resolve)
        generate
        xcodebuild -resolvePackageDependencies -project "$PROJECT" -scheme Belfry -derivedDataPath "$DERIVED" -quiet
        keep_resolved
        ;;
    build)
        generate
        configuration=$([[ $release == 1 ]] && print Release || print Debug)
        xcodebuild build -project "$PROJECT" -scheme Belfry -configuration "$configuration" \
            -destination 'platform=macOS' -derivedDataPath "$DERIVED" -xcconfig "$override" \
            CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= -quiet
        keep_resolved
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
        flags=(--$variant)
        if (( sign )); then
            (( notarize )) || flags+=(--no-notarize)
        else
            (( notarize )) && { print -u2 -- "--notarize needs --sign"; exit 64; }
            flags+=(--dry-run)
        fi
        exec "$REPO/scripts/release.sh" "${flags[@]}"
        ;;
    *)
        print -u2 "usage: build.sh project | resolve [beta|prod] | build [beta|prod] [--release] | test | package [beta|prod] [--sign] [--notarize]"
        exit 64
        ;;
esac
