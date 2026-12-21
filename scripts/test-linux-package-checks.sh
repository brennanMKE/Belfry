#!/bin/bash
# test-linux-package-checks.sh: proves scripts/linux/check-packages.sh catches Linux packages that
# must not ship, on copies of scripts/linux/package.sh's output (issue 0175).
#
#   scripts/test-linux-package-checks.sh <folder>
#
# The intact folder must pass; then, one at a time: a wrong expected version, a package missing, a
# file that no longer matches SHA256SUMS, a binary in the tarball that isn't 0755, a belfry-host
# .deb whose postinst enables the unit, and one whose unit runs ~/.local/bin. Each must fail.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
check="$SCRIPT_DIR/linux/check-packages.sh"
src="${1:-}"
[[ -n "$src" && -d "$src" ]] || { echo "usage: scripts/test-linux-package-checks.sh <folder>" >&2; exit 2; }
version=$(ls "$src" | sed -nE 's/^belfry-(.+)-linux-[a-z0-9_]+\.tar\.gz$/\1/p' | head -1)
[[ -n "$version" ]] || { echo "$src has no belfry-<version>-linux-<arch>.tar.gz" >&2; exit 2; }

scratch=$(mktemp -d "${TMPDIR:-/tmp}/belfry-linuxpkg-test.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
results=0

fresh() {
    rm -rf "$scratch/work"
    cp -c -R "$src" "$scratch/work" 2>/dev/null || cp -R "$src" "$scratch/work"
}

resum() {
    (cd "$scratch/work" && shasum -a 256 belfry*.tar.gz belfry*.deb belfry*.rpm > SHA256SUMS)
}

# mutate <tar-mode|deb-postinst|deb-unit> <file>: rewrites one package in place.
mutate() {
    python3 -I - "$@" <<'PY'
import gzip, io, sys, tarfile
kind, path = sys.argv[1], sys.argv[2]

def retar(data, compressed, change):
    out = io.BytesIO()
    with tarfile.open(fileobj=io.BytesIO(gzip.decompress(data) if compressed else data)) as old, \
         tarfile.open(fileobj=out, mode="w") as new:
        for member in old.getmembers():
            body = old.extractfile(member).read() if member.isfile() else None
            member, body = change(member, body)
            new.addfile(member, io.BytesIO(body) if body is not None else None)
    return gzip.compress(out.getvalue(), compresslevel=1) if compressed else out.getvalue()

if kind == "tar-mode":
    def change(member, body):
        if member.name.endswith("/belfry-host"):
            member.mode = 0o700
        return member, body
    data = retar(open(path, "rb").read(), True, change)
    open(path, "wb").write(data)
    sys.exit(0)

data = open(path, "rb").read()
members, offset = [], 8
while offset < len(data):
    header = data[offset:offset + 60]
    size = int(header[48:58])
    members.append([header[:16].decode().strip().rstrip("/"), data[offset + 60:offset + 60 + size]])
    offset += 60 + size + (size & 1)

def change(member, body):
    if kind == "deb-postinst" and member.name.endswith("postinst"):
        body = body + b"systemctl --user enable --now belfry-host@prod\n"
    if kind == "deb-unit" and member.name.endswith("belfry-host@.service"):
        body = body.replace(b"ExecStart=/usr/bin/belfry-host", b"ExecStart=%h/.local/bin/belfry-host")
    if body is not None:
        member.size = len(body)
    return member, body

target = "control.tar" if kind == "deb-postinst" else "data.tar"
for member in members:
    if member[0].startswith(target):
        member[1] = retar(member[1], member[0].endswith(".gz"), change)
out = bytearray(b"!<arch>\n")
for name, body in members:
    out += f"{name:<16}{0:<12}{0:<6}{0:<6}{'100644':<8}{len(body):<10}`\n".encode() + body
    if len(body) & 1:
        out += b"\n"
open(path, "wb").write(bytes(out))
PY
}

# expect <pass|fail> <description> <text the output must contain, or ""> <check args...>
expect() {
    local want="$1" what="$2" needle="$3" out status
    shift 3
    out=$("$check" "$@" 2>&1); status=$?
    if [[ $want == pass && $status -eq 0 ]] || [[ $want == fail && $status -ne 0 && ( -z "$needle" || "$out" == *"$needle"* ) ]]; then
        echo "PASS: $what"
    else
        echo "FAIL: $what (exit $status)"; echo "$out" | sed 's/^/      /'
        results=$((results + 1))
    fi
}

expect pass "intact packages pass" "" --version "$version" "$src"
expect fail "a wrong version is caught" "no belfry-0.0.0-test-linux" --version 0.0.0-test "$src"

fresh
deb=$(cd "$scratch/work" && ls belfry_*.deb | head -1)
rm "$scratch/work/$deb"
expect fail "a missing package is caught" "missing $deb" --version "$version" "$scratch/work"

fresh
rpm=$(cd "$scratch/work" && ls belfry-host-*.rpm | head -1)
printf x >> "$scratch/work/$rpm"
expect fail "a file that doesn't match SHA256SUMS is caught" "$rpm doesn't match" --version "$version" "$scratch/work"

fresh
tarball=$(cd "$scratch/work" && ls belfry-*.tar.gz | head -1)
mutate tar-mode "$scratch/work/$tarball" && resum
expect fail "a binary that isn't 0755 is caught" "has mode 0o700, expected 0o755" --version "$version" "$scratch/work"

fresh
hostdeb=$(cd "$scratch/work" && ls belfry-host_*.deb | head -1)
mutate deb-postinst "$scratch/work/$hostdeb" && resum
expect fail "a postinst that enables the unit is caught" "postinst does more than print a hint" --version "$version" "$scratch/work"

fresh
mutate deb-unit "$scratch/work/$hostdeb" && resum
expect fail "a packaged unit running ~/.local/bin is caught" "packaged unit's ExecStart" --version "$version" "$scratch/work"

echo
if (( results == 0 )); then echo "All Linux package check tests passed."; else echo "$results test(s) failed."; fi
(( results == 0 ))
