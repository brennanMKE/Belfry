#!/bin/zsh
# linux-compile-check.sh: checks that BelfryProtocol, BelfrySystem and BelfryPAKE compile for aarch64 Linux (static musl SDK).
# A compile check only; nothing runs on Linux. Builds in its own scratch path so the Xcode
# toolchain's .build is left alone.
set -euo pipefail

toolchain="${BELFRY_LINUX_TOOLCHAIN:-$HOME/Library/Developer/Toolchains/swift-6.4.3-RELEASE.xctoolchain}"
sdk="${BELFRY_LINUX_SDK:-aarch64-swift-linux-musl}"
root="${0:A:h:h}"
scratch="${BELFRY_LINUX_SCRATCH:-${TMPDIR:-/tmp}/belfry-linux-build}"

if [[ ! -x "$toolchain/usr/bin/swift" ]]; then
  echo "linux-compile-check: no Swift toolchain at $toolchain (set BELFRY_LINUX_TOOLCHAIN)" >&2
  exit 2
fi

cd "$root"
for target in BelfryProtocol BelfrySystem BelfryPAKE; do
  "$toolchain/usr/bin/swift" build --swift-sdk "$sdk" --target "$target" --scratch-path "$scratch" "$@"
  echo "linux-compile-check: $target builds for $sdk"
done
