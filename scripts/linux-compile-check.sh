#!/bin/zsh
# linux-compile-check.sh: checks that BelfryProtocol, BelfrySystem, BelfryPAKE and BelfryIdentity compile for aarch64 Linux (static musl SDK).
# A compile check only; nothing runs on Linux. Builds in its own scratch path so the Xcode
# toolchain's .build is left alone. BelfryServer and the targets above it aren't checked yet: PhotonHTTP
# 0.0.3's HTTPCore doesn't build for musl (pthread_t in SharedTimer), and BelfryServer.run needs
# mutual TLS on PhotonHTTP's Linux listener (0.0.4) and TLSSocketListener in place of TCPListener.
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
for target in BelfryProtocol BelfrySystem BelfryPAKE BelfryIdentity; do
  "$toolchain/usr/bin/swift" build --swift-sdk "$sdk" --target "$target" --scratch-path "$scratch" "$@"
  echo "linux-compile-check: $target builds for $sdk"
done
