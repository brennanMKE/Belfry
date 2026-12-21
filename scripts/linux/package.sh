#!/bin/bash
# package.sh: makes the Linux release packages from scripts/linux/build.sh's binaries. Issue 0175.
#
#   scripts/linux/package.sh [--arch aarch64|x86_64] [--input DIR] [--output DIR] [--release N]
#
# From DIR (default dist/linux-<arch>) holding belfry and belfry-host, it writes to the output
# folder (default dist/linux-packages-<version>, gitignored):
#
#   belfry-<version>-linux-<arch>.tar.gz     both binaries, the unit for ~/.local/bin, INSTALL.txt
#   belfry_<version>-<N>_<debarch>.deb       /usr/bin/belfry
#   belfry-host_<version>-<N>_<debarch>.deb  /usr/bin/belfry-host, the unit in /usr/lib/systemd/user
#   belfry-<version>-<N>.<arch>.rpm          the same as the .deb files
#   belfry-host-<version>-<N>.<arch>.rpm
#   SHA256SUMS                               over every package file in the folder
#
# <debarch> is arm64 or amd64. nfpm's own file names.
#
# The version is BelfryVersion.string (Sources/BelfryProtocol/Status.swift); <N>, --release
# (default 1), is the package revision, raised only to repackage the same version. The binaries
# are refused unless they are ELF for <arch> and carry that version string (they can't run here;
# the VM test in scripts/RELEASE.md runs --version). The minimum glibc in the packages'
# dependencies is the binaries' highest GLIBC_ symbol version. The packages come from
# scripts/linux/nfpm/*.yaml; the packaged unit is the repo's belfry-host@.service with ExecStart
# at /usr/bin/belfry-host. Nothing is signed. Check the result with scripts/linux/check-packages.sh.
#
# Needs nfpm (brew install nfpm) and the swift.org toolchain's llvm-objdump.
set -euo pipefail

ARCH=aarch64
RELEASE=1
INPUT=""
OUTPUT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --arch|--input|--output|--release)
      [ $# -ge 2 ] || { echo "package.sh: $1 needs a value" >&2; exit 2; }
      case "$1" in --arch) ARCH="$2" ;; --input) INPUT="$2" ;; --output) OUTPUT="$2" ;; --release) RELEASE="$2" ;; esac
      shift ;;
    -h|--help) sed -n '2,26p' "$0"; exit 0 ;;
    *) echo "usage: $0 [--arch aarch64|x86_64] [--input DIR] [--output DIR] [--release N]" >&2; exit 2 ;;
  esac
  shift
done

case "$ARCH" in
  aarch64) NFPM_ARCH=arm64; ELF_ARCH="ARM aarch64" ;;
  x86_64) NFPM_ARCH=amd64; ELF_ARCH="x86-64" ;;
  *) echo "package.sh: unknown arch $ARCH (aarch64 or x86_64)" >&2; exit 2 ;;
esac

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=../release-lib.sh
source "$ROOT/scripts/release-lib.sh"
VERSION="$(package_version)"
[ -n "$VERSION" ] || { echo "package.sh: no BelfryVersion.string in Sources/BelfryProtocol/Status.swift" >&2; exit 1; }
[[ "$RELEASE" =~ ^[1-9][0-9]*$ ]] || { echo "package.sh: --release must be a positive number" >&2; exit 2; }
SWIFT_VERSION="${SWIFT_VERSION:-6.4.3}"
TOOLCHAIN="${BELFRY_LINUX_TOOLCHAIN:-$HOME/Library/Developer/Toolchains/swift-$SWIFT_VERSION-RELEASE.xctoolchain}"
OBJDUMP="$TOOLCHAIN/usr/bin/llvm-objdump"
command -v nfpm >/dev/null || { echo "package.sh: needs nfpm (brew install nfpm)" >&2; exit 1; }
[ -x "$OBJDUMP" ] || { echo "package.sh: no llvm-objdump at $OBJDUMP (set BELFRY_LINUX_TOOLCHAIN)" >&2; exit 1; }

INPUT="${INPUT:-$ROOT/dist/linux-$ARCH}"
OUTPUT="${OUTPUT:-$ROOT/dist/linux-packages-$VERSION}"
for binary in belfry belfry-host; do
  [ -f "$INPUT/$binary" ] || { echo "package.sh: no $INPUT/$binary (run scripts/linux/build.sh)" >&2; exit 1; }
  file -b "$INPUT/$binary" | grep "^ELF 64-bit .*$ELF_ARCH" >/dev/null \
    || { echo "package.sh: $INPUT/$binary is not an ELF $ARCH executable: $(file -b "$INPUT/$binary")" >&2; exit 1; }
  strings -n 5 "$INPUT/$binary" | grep -xF "$VERSION" >/dev/null \
    || { echo "package.sh: $INPUT/$binary does not carry version $VERSION (built from another checkout?)" >&2; exit 1; }
done

GLIBC=$("$OBJDUMP" -T "$INPUT/belfry" "$INPUT/belfry-host" | grep -o 'GLIBC_[0-9.]*' | sed 's/GLIBC_//' | sort -uV | tail -1)
[ -n "$GLIBC" ] || { echo "package.sh: no GLIBC_ symbol versions in the binaries" >&2; exit 1; }
for lib in $("$OBJDUMP" -p "$INPUT/belfry" "$INPUT/belfry-host" | awk '/NEEDED/ {print $2}' | sort -u); do
  case "$lib" in
    libssl.so.3|libcrypto.so.3|libz.so.1|libc.so.6|libm.so.6|libstdc++.so.6|libgcc_s.so.1|ld-linux*) ;;
    *) echo "package.sh: the binaries need $lib, which the packages don't depend on (scripts/linux/nfpm/*.yaml)" >&2; exit 1 ;;
  esac
done

STAGE=$(mktemp -d "${TMPDIR:-/tmp}/belfry-package.XXXXXX")
STAGE="$(cd "$STAGE" && pwd -P)"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$OUTPUT"
OUTPUT="$(cd "$OUTPUT" && pwd)"

install -m 755 "$INPUT/belfry" "$INPUT/belfry-host" "$STAGE/"
sed -e 's|^ExecStart=%h/\.local/bin/belfry-host |ExecStart=/usr/bin/belfry-host |' \
    -e 's|^# Install to ~/\.config/systemd/user/, then: |# Installed by the belfry-host package. Each user runs: |' \
    "$ROOT/scripts/linux/belfry-host@.service" > "$STAGE/belfry-host@.service"
grep -qx 'ExecStart=/usr/bin/belfry-host --instance %i' "$STAGE/belfry-host@.service" \
  || { echo "package.sh: scripts/linux/belfry-host@.service's ExecStart isn't %h/.local/bin/belfry-host --instance %i" >&2; exit 1; }
chmod 644 "$STAGE/belfry-host@.service"

TARNAME="belfry-$VERSION-linux-$ARCH"
mkdir -p "$STAGE/tar/$TARNAME"
chmod 755 "$STAGE/tar/$TARNAME"
install -m 755 "$INPUT/belfry" "$INPUT/belfry-host" "$STAGE/tar/$TARNAME/"
install -m 644 "$ROOT/scripts/linux/belfry-host@.service" "$ROOT/LICENSE" "$STAGE/tar/$TARNAME/"
sed -e "s/@VERSION@/$VERSION/g" -e "s/@ARCH@/$ARCH/g" -e "s/@GLIBC@/$GLIBC/g" "$ROOT/scripts/linux/INSTALL.txt" > "$STAGE/tar/$TARNAME/INSTALL.txt"
chmod 644 "$STAGE/tar/$TARNAME/INSTALL.txt"
rm -f "$OUTPUT/$TARNAME.tar.gz"
COPYFILE_DISABLE=1 tar -c -z --no-mac-metadata --no-xattrs --uid 0 --gid 0 --uname root --gname root \
  -f "$OUTPUT/$TARNAME.tar.gz" -C "$STAGE/tar" "$TARNAME"
echo "==> $OUTPUT/$TARNAME.tar.gz"

export BELFRY_VERSION="$VERSION" BELFRY_RELEASE="$RELEASE" BELFRY_NFPM_ARCH="$NFPM_ARCH" BELFRY_GLIBC="$GLIBC" BELFRY_PKG_STAGE="$STAGE"
cd "$ROOT"
# nfpm expands variables in only some fields, so every ${BELFRY_...} is filled in here.
for package in belfry belfry-host; do
  perl -pe 's/\$\{(BELFRY_\w+)\}/defined $ENV{$1} ? $ENV{$1} : die "unset $1\n"/ge' \
    "scripts/linux/nfpm/$package.yaml" > "$STAGE/$package.yaml"
done
for package in belfry belfry-host; do
  for format in deb rpm; do
    case "$format" in
      deb) name="${package}_$VERSION-${RELEASE}_$NFPM_ARCH.deb" ;;
      rpm) name="$package-$VERSION-$RELEASE.$ARCH.rpm" ;;
    esac
    rm -f "$OUTPUT/$name"
    nfpm package --config "$STAGE/$package.yaml" --packager "$format" --target "$OUTPUT/$name" >/dev/null
    echo "==> $OUTPUT/$name"
  done
done

(cd "$OUTPUT" && chmod 644 belfry*.tar.gz belfry*.deb belfry*.rpm && rm -f SHA256SUMS && shasum -a 256 belfry*.tar.gz belfry*.deb belfry*.rpm > SHA256SUMS && chmod 644 SHA256SUMS)
echo "==> $OUTPUT/SHA256SUMS"
echo "version $VERSION, $ARCH, glibc >= $GLIBC"
echo "$OUTPUT"
