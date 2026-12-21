#!/bin/bash
# build.sh: cross-compiles belfry-host and belfry for aarch64 Linux (glibc) on the Mac, for the
# Raspberry Pis (Debian 13). Issue 0103.
#
#   scripts/linux/build.sh [--debug] [--tests] [--output DIR]
#
# The binaries carry the Swift runtime (--static-swift-stdlib) and link the system's glibc, libssl3
# and zlib, all in a stock Debian 13 or Ubuntu 24.04. They go to dist/linux-aarch64 (gitignored),
# stripped, or to --output DIR (or BELFRY_LINUX_DIST). --tests also cross-compiles the test target
# (it runs on the Pi, not here). scripts/linux/package.sh makes the release packages from them.
#
# The Swift SDK is PhotonHTTP's Ubuntu 24.04 aarch64 SDK with libssl-dev (its
# scripts/linux/build-ubuntu.sh makes it). It's looked for in BELFRY_LINUX_SDKS, then Belfry's own
# .build/linux-sdk/sdks, then ../PhotonHTTP/.build/linux-sdk/sdks (read only). If none has it, it's
# made under Belfry's .build/linux-sdk the same way: swift-sdk-generator, then Ubuntu's libssl-dev
# and libssl3t64 unpacked into the sysroot. Unlike photon, Belfry needs no QUIC, so it links the
# system's libssl.so.3 instead of a static OpenSSL 3.5.
#
# Needs the swift.org toolchain (swiftly install 6.4.3; Xcode's can't use Linux SDKs); making the
# SDK also needs curl, xz and zstd.
set -euo pipefail

CONF=release
TESTS=0
OUTPUT="${BELFRY_LINUX_DIST:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --debug) CONF=debug ;;
    --tests) TESTS=1 ;;
    --output) [ $# -ge 2 ] || { echo "build.sh: --output needs a folder" >&2; exit 2; }; OUTPUT="$2"; shift ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "usage: $0 [--debug] [--tests] [--output DIR]" >&2; exit 2 ;;
  esac
  shift
done

SWIFT_VERSION="${SWIFT_VERSION:-6.4.3}"
ARCH=aarch64
TRIPLE=aarch64-unknown-linux-gnu
MULTIARCH=aarch64-linux-gnu
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TOOLCHAIN="${BELFRY_LINUX_TOOLCHAIN:-$HOME/Library/Developer/Toolchains/swift-$SWIFT_VERSION-RELEASE.xctoolchain}"
SWIFT="$TOOLCHAIN/usr/bin/swift"
OBJDUMP="$TOOLCHAIN/usr/bin/llvm-objdump"
SDK_NAME="photon-$SWIFT_VERSION-ubuntu-24.04-$ARCH-openssl"
[ -x "$SWIFT" ] || { echo "build.sh: no swift.org toolchain at $TOOLCHAIN (swiftly install $SWIFT_VERSION, or set BELFRY_LINUX_TOOLCHAIN)" >&2; exit 1; }

SDKS=""
# The main checkout's sibling too, from a git worktree.
MAIN_CHECKOUT="$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || echo "$ROOT/.git")/.."
for candidate in "${BELFRY_LINUX_SDKS:-}" "$ROOT/.build/linux-sdk/sdks" "$ROOT/../PhotonHTTP/.build/linux-sdk/sdks" \
                 "$MAIN_CHECKOUT/../PhotonHTTP/.build/linux-sdk/sdks"; do
  if [ -n "$candidate" ] && [ -d "$candidate/$SDK_NAME.artifactbundle" ]; then SDKS="$(cd "$candidate" && pwd)"; break; fi
done

if [ -z "$SDKS" ]; then
  # Make the SDK under Belfry's own scratch folder (PhotonHTTP's build-ubuntu.sh, steps 1 and 2).
  for tool in curl xz zstd ar; do command -v $tool >/dev/null || { echo "build.sh: making the SDK needs $tool" >&2; exit 1; }; done
  CACHE="$ROOT/.build/linux-sdk"
  SDKS="$CACHE/sdks"
  GEN="$CACHE/swift-sdk-generator"
  mkdir -p "$SDKS"
  [ -d "$GEN" ] || git clone -q --depth 1 --branch "swift-$SWIFT_VERSION-RELEASE" https://github.com/swiftlang/swift-sdk-generator.git "$GEN"
  echo "==> generating the Ubuntu 24.04 $ARCH Swift SDK (downloads the Swift Ubuntu toolchain; a few minutes)"
  (cd "$GEN" && "$SWIFT" run -c release -j "${JOBS:-3}" swift-sdk-generator make-linux-sdk \
      --target "$TRIPLE" --distribution-name ubuntu --distribution-version 24.04 \
      --swift-version "$SWIFT_VERSION-RELEASE" --sdk-name "$SDK_NAME")
  GENERATED="$GEN/Bundles/$SDK_NAME.artifactbundle"
  [ -d "$GENERATED" ] || GENERATED=$(ls -d "$GEN"/Bundles/*.artifactbundle | head -1)
  cp -R "$GENERATED" "$SDKS/$SDK_NAME.artifactbundle"
fi

BUNDLE="$SDKS/$SDK_NAME.artifactbundle"
SYSROOT=$(find "$BUNDLE" -type d -path "*/usr/include" -prune -print | head -1)
SYSROOT="${SYSROOT%/usr/include}"
[ -d "$SYSROOT/usr/lib" ] || { echo "build.sh: no sysroot in $BUNDLE" >&2; exit 1; }

# Ubuntu's libssl-dev and libssl3t64 in the sysroot, when this SDK lacks them (only an SDK of our own).
if [ ! -e "$SYSROOT/usr/include/openssl/ssl.h" ] || [ ! -e "$SYSROOT/usr/lib/$MULTIARCH/libssl.so.3" ]; then
  case "$SDKS" in "$ROOT"/*) ;; *) echo "build.sh: $BUNDLE has no OpenSSL; not changing an SDK outside Belfry" >&2; exit 1 ;; esac
  MIRROR=http://ports.ubuntu.com/ubuntu-ports
  DEBS="$ROOT/.build/linux-sdk/debs-$ARCH"; mkdir -p "$DEBS"
  for suite in noble-updates noble; do
    curl -fsSL "$MIRROR/dists/$suite/main/binary-arm64/Packages.xz" | xz -d > "$DEBS/Packages-$suite"
  done
  for package in libssl-dev libssl3t64; do
    file=""
    for suite in noble-updates noble; do
      file=$(awk -v p="$package" '$1=="Package:"{ok=($2==p)} ok&&$1=="Filename:"{print $2}' "$DEBS/Packages-$suite" | tail -1)
      [ -n "$file" ] && break
    done
    [ -n "$file" ] || { echo "build.sh: package $package not found" >&2; exit 1; }
    echo "==> $file"
    curl -fsSL -o "$DEBS/$package.deb" "$MIRROR/$file"
    work="$DEBS/$package"; rm -rf "$work"; mkdir -p "$work"
    (cd "$work" && ar x "../$package.deb")
    data=$(ls "$work"/data.tar.* | head -1)
    case "$data" in
      *.zst) zstd -dq -c "$data" | tar -x -C "$SYSROOT" ;;
      *) tar -x -f "$data" -C "$SYSROOT" ;;
    esac
  done
fi

# COpenSSL is found with pkg-config: the sysroot's openssl.pc, never Homebrew's.
export PKG_CONFIG_PATH="$SYSROOT/usr/lib/$MULTIARCH/pkgconfig"
export PKG_CONFIG_LIBDIR="$PKG_CONFIG_PATH"
export PKG_CONFIG_SYSROOT_DIR="$SYSROOT"

SCRATCH="$ROOT/.build/linux-glibc-$ARCH"   # its own module cache, apart from the Mac build's
COMMON=(--scratch-path "$SCRATCH" -c "$CONF" -j "${JOBS:-4}" --swift-sdks-path "$SDKS" --swift-sdk "$SDK_NAME" --static-swift-stdlib)
cd "$ROOT"
echo "==> building belfry-host and belfry ($CONF, $TRIPLE, Swift SDK $SDK_NAME from $SDKS)"
for product in belfry-host belfry; do
  "$SWIFT" build "${COMMON[@]}" -Xlinker --strip-all --product "$product"
done
if [ "$TESTS" = 1 ]; then
  echo "==> cross-compiling the test target (debug: the tests use @testable)"
  "$SWIFT" build --scratch-path "$SCRATCH" -c debug -j "${JOBS:-4}" --swift-sdks-path "$SDKS" --swift-sdk "$SDK_NAME" --build-tests
fi
BIN="$("$SWIFT" build "${COMMON[@]}" --show-bin-path)"

DIST="${OUTPUT:-$ROOT/dist/linux-$ARCH}"
mkdir -p "$DIST"
DIST="$(cd "$DIST" && pwd)"
for product in belfry-host belfry; do
  cp "$BIN/$product" "$DIST/$product"
  file "$DIST/$product"
  ls -lh "$DIST/$product" | awk '{print "  size " $5}'
done
echo "NEEDED (belfry-host):"; "$OBJDUMP" -p "$DIST/belfry-host" | awk '/NEEDED/ {print "  " $2}'
GLIBC=$("$OBJDUMP" -T "$DIST/belfry-host" | grep -o 'GLIBC_[0-9.]*' | sort -uV | tail -1)
echo "highest glibc symbol version: $GLIBC (Ubuntu 24.04 has 2.39, Debian 13 has 2.41)"
for lib in $("$OBJDUMP" -p "$DIST/belfry-host" "$DIST/belfry" | awk '/NEEDED/ {print $2}' | sort -u); do
  case "$lib" in
    libssl.so.3|libcrypto.so.3|libz.so.1|libc.so.6|libm.so.6|libstdc++.so.6|libgcc_s.so.1|ld-linux*|libdl.so.2|libpthread.so.0|librt.so.1|libutil.so.1) ;;
    *) echo "warning: $lib is not in a stock Debian 13 install" >&2 ;;
  esac
done
echo "$DIST"
