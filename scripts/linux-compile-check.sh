#!/bin/zsh
# linux-compile-check.sh: checks that Belfry compiles for aarch64 Linux. A compile check only;
# nothing runs on Linux here (the tests run on the Pi, issue 0104).
#
# 1. Static musl SDK: BelfryProtocol, BelfrySystem, BelfryPAKE, BelfryIdentity and BelfryPTYShim.
#    The rest can't build for musl: PhotonHTTP's NetworkTransport needs its OpenSSL trait there
#    (there's no libssl in the static SDK) and Belfry can't turn the trait off for one platform.
# 2. glibc SDK (Ubuntu 24.04 + libssl, what scripts/linux/build.sh uses), when one is found: every
#    target and the test target. Skipped, with a note, when there's none, unless --require-glibc
#    (what release.sh passes) makes that a failure.
# Builds in their own scratch paths, so the Xcode toolchain's .build is left alone.
set -euo pipefail

require_glibc=0
if [[ "${1:-}" == --require-glibc ]]; then require_glibc=1; shift; fi

toolchain="${BELFRY_LINUX_TOOLCHAIN:-$HOME/Library/Developer/Toolchains/swift-6.4.3-RELEASE.xctoolchain}"
sdk="${BELFRY_LINUX_SDK:-aarch64-swift-linux-musl}"
root="${0:A:h:h}"
scratch="${BELFRY_LINUX_SCRATCH:-${TMPDIR:-/tmp}/belfry-linux-build}"

if [[ ! -x "$toolchain/usr/bin/swift" ]]; then
  echo "linux-compile-check: no Swift toolchain at $toolchain (set BELFRY_LINUX_TOOLCHAIN)" >&2
  exit 2
fi

cd "$root"
for target in BelfryProtocol BelfrySystem BelfryPAKE BelfryIdentity BelfryPTYShim; do
  "$toolchain/usr/bin/swift" build --swift-sdk "$sdk" --target "$target" --scratch-path "$scratch" "$@"
  echo "linux-compile-check: $target builds for $sdk"
done

glibc_sdk="photon-6.4.3-ubuntu-24.04-aarch64-openssl"
sdks=""
# The main checkout's sibling too, from a git worktree.
main_checkout="$(git -C "$root" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)/.."
for candidate in "${BELFRY_LINUX_SDKS:-}" "$root/.build/linux-sdk/sdks" "$root/../PhotonHTTP/.build/linux-sdk/sdks" \
                 "$main_checkout/../PhotonHTTP/.build/linux-sdk/sdks"; do
  if [[ -n "$candidate" && -d "$candidate/$glibc_sdk.artifactbundle" ]]; then sdks="${candidate:A}"; break; fi
done
if [[ -z "$sdks" ]] && (( require_glibc )); then
  echo "linux-compile-check: no $glibc_sdk SDK found; the glibc build is required (scripts/linux/build.sh makes one)" >&2
  exit 2
fi
if [[ -z "$sdks" ]]; then
  echo "linux-compile-check: no $glibc_sdk SDK found; skipped the glibc build (scripts/linux/build.sh makes one)"
  exit 0
fi
sysroot=$(find "$sdks/$glibc_sdk.artifactbundle" -type d -path "*/usr/include" -prune -print | head -1)
sysroot="${sysroot%/usr/include}"
export PKG_CONFIG_PATH="$sysroot/usr/lib/aarch64-linux-gnu/pkgconfig"
export PKG_CONFIG_LIBDIR="$PKG_CONFIG_PATH"
export PKG_CONFIG_SYSROOT_DIR="$sysroot"
"$toolchain/usr/bin/swift" build --swift-sdks-path "$sdks" --swift-sdk "$glibc_sdk" --build-tests \
  --scratch-path "$root/.build/linux-glibc-aarch64" "$@"
echo "linux-compile-check: every target and the tests build for $glibc_sdk"
