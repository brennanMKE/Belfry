#!/bin/bash
# tag-release.sh: tags HEAD as v<MARKETING_VERSION> (annotated), the version read from
# App/Config/App.xcconfig, which the package's BelfryVersion must equal. The tag names both the
# app release and the Swift package version. Run it after the release is published (appcast
# deployed); it asks before pushing.
#
#   scripts/tag-release.sh              tag, then ask whether to push it to origin
#   scripts/tag-release.sh --no-push    tag locally only
#   scripts/tag-release.sh --push       tag and push without asking (the owner's, deliberately)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=release-lib.sh
source "$SCRIPT_DIR/release-lib.sh"
cd "$RELEASE_REPO"

push=ask
for arg in "$@"; do
    case "$arg" in
        --push) push=yes ;;
        --no-push) push=no ;;
        -h|--help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "tag-release: unknown flag $arg" >&2; exit 2 ;;
    esac
done

version=$(marketing_version)
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "error: MARKETING_VERSION '$version' is not X.Y.Z" >&2; exit 1; }
[[ "$(package_version)" == "$version" ]] || { echo "error: BelfryVersion.string ($(package_version)) != MARKETING_VERSION ($version)" >&2; exit 1; }
tag="v$version"

if [[ -n "$(git status --porcelain --untracked-files=no)" ]]; then
    echo "error: the working tree has changes; commit them (the appcast edit too) first" >&2
    git status --short --untracked-files=no >&2
    exit 1
fi
if git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
    echo "error: tag $tag already exists (git show $tag)" >&2
    exit 1
fi

git tag -a "$tag" -m "Belfry $version"
echo "==> Tagged $(git rev-parse --short HEAD) as $tag"
git show --no-patch --format='    %H%n    %an, %ad%n    %s' "$tag"

case $push in
    yes) git push origin "$tag" ;;
    no) echo "Not pushed. To publish: git push origin $tag" ;;
    ask)
        if [[ -t 0 ]]; then
            printf 'Push %s to origin? [y/N] ' "$tag"
            read -r reply
            if [[ "$reply" == y || "$reply" == Y || "$reply" == yes ]]; then
                git push origin "$tag"
            else
                echo "Not pushed. To publish later: git push origin $tag"
            fi
        else
            echo "Not interactive, so not pushed. To publish: git push origin $tag"
        fi
        ;;
esac
