#!/bin/bash
# check-packages.sh: are the Linux packages in a folder (scripts/linux/package.sh's output) ready to
# attach to a release? Issue 0175.
#
#   scripts/linux/check-packages.sh [--version X.Y.Z] [--release N] <folder>
#
# For every belfry-<version>-linux-<arch>.tar.gz in the folder, the four packages of that arch must
# be there too, and each is checked:
#   - tar.gz: exactly belfry, belfry-host (0755), belfry-host@.service, INSTALL.txt, LICENSE (0644)
#     in belfry-<version>-linux-<arch>/, owned by root; the unit runs %h/.local/bin/belfry-host.
#   - .deb and .rpm: name, version <version>-<N> (--release, default 1), arch, dependencies
#     (belfry-host on the same belfry), exactly the expected files with their modes, owned by
#     root; the unit in /usr/lib/systemd/user runs /usr/bin/belfry-host and otherwise matches the
#     tarball's; no package script but belfry-host's postinstall, which may only echo.
#   - the binaries are ELF for <arch>, carry <version>, and are the same bytes in every package.
#   - SHA256SUMS lists every package file in the folder, and each hash matches.
# The version defaults to BelfryVersion.string. Reads only; uses bsdtar for the rpm payload.
# Runs every check, then exits 0 only if all passed.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../release-lib.sh
source "$SCRIPT_DIR/../release-lib.sh"

version=""
release=1
folder=""
while [ $# -gt 0 ]; do
  case "$1" in
    --version) version="${2:?--version needs X.Y.Z}"; shift ;;
    --release) release="${2:?--release needs a number}"; shift ;;
    -h|--help) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "check-packages: unknown flag $1" >&2; exit 2 ;;
    *) folder="$1" ;;
  esac
  shift
done
[ -n "$folder" ] && [ -d "$folder" ] || { echo "usage: scripts/linux/check-packages.sh [--version X.Y.Z] [--release N] <folder>" >&2; exit 2; }
version="${version:-$(package_version)}"

python3 -I - "$folder" "$version" "$release" <<'PY'
import gzip, hashlib, io, lzma, os, re, struct, subprocess, sys, tarfile

folder, version, release = sys.argv[1], sys.argv[2], sys.argv[3]
full = f"{version}-{release}"
failures = []
ARCHES = {"aarch64": ("arm64", 183), "x86_64": ("amd64", 62)}

def fail(what):
    failures.append(what)
    print(f"FAIL: {what}")

def ok(what):
    print(f"ok: {what}")

def check_binary(label, name, data, arch):
    if data[:4] != b"\x7fELF" or data[4] != 2:
        return fail(f"{label}: {name} is not a 64-bit ELF file")
    machine = struct.unpack_from("<H", data, 18)[0]
    if machine != ARCHES[arch][1]:
        fail(f"{label}: {name} is for ELF machine {machine}, not {arch}")
    if not re.search(rb"(?<![\x20-\x7e])" + re.escape(version.encode()) + rb"(?![\x20-\x7e])", data):
        fail(f"{label}: {name} does not carry version {version}")

def check_script(label, name, text):
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#") or line.startswith("echo ") or line == "exit 0":
            continue
        fail(f"{label}: {name} does more than print a hint: {line!r}")
        return

def unit_body(text):
    return [l for l in text.splitlines() if not l.startswith("ExecStart=") and not l.startswith("# Install")]

def check_tree(label, files, expected):
    names = set(files)
    for path, mode in expected.items():
        if path not in files:
            fail(f"{label}: missing {path}")
            continue
        got_mode, owner, group = files[path]
        if got_mode != mode:
            fail(f"{label}: {path} has mode {oct(got_mode)}, expected {oct(mode)}")
        if (owner, group) != ("root", "root"):
            fail(f"{label}: {path} is owned by {owner}:{group}, not root:root")
    extra = sorted(names - set(expected))
    if extra:
        fail(f"{label}: unexpected files {', '.join(extra)}")

blobs = {}

def note_blob(label, name, data):
    blobs.setdefault(name, {})[label] = hashlib.sha256(data).hexdigest()

def check_tarball(path, arch):
    label = os.path.basename(path)
    top = f"belfry-{version}-linux-{arch}"
    files, contents = {}, {}
    with tarfile.open(path, "r:gz") as tar:
        for member in tar.getmembers():
            name = member.name.rstrip("/")
            if member.isdir():
                if name != top:
                    fail(f"{label}: unexpected folder {name}")
                elif member.mode & 0o7777 != 0o755:
                    fail(f"{label}: {name}/ has mode {oct(member.mode & 0o7777)}, expected 0o755")
                continue
            owner = member.uname or str(member.uid)
            group = member.gname or str(member.gid)
            if member.uid != 0 or member.gid != 0:
                owner, group = str(member.uid), str(member.gid)
            files[name] = (member.mode & 0o7777, owner, group)
            if member.isfile():
                contents[name] = tar.extractfile(member).read()
            else:
                fail(f"{label}: {name} is not a regular file")
    check_tree(label, files, {f"{top}/belfry": 0o755, f"{top}/belfry-host": 0o755,
                              f"{top}/belfry-host@.service": 0o644, f"{top}/INSTALL.txt": 0o644,
                              f"{top}/LICENSE": 0o644})
    for binary in ("belfry", "belfry-host"):
        data = contents.get(f"{top}/{binary}")
        if data is not None:
            check_binary(label, binary, data, arch)
            note_blob(label, binary, data)
    unit = contents.get(f"{top}/belfry-host@.service", b"").decode()
    if "ExecStart=%h/.local/bin/belfry-host --instance %i" not in unit.splitlines():
        fail(f"{label}: the unit's ExecStart isn't %h/.local/bin/belfry-host --instance %i")
    install = contents.get(f"{top}/INSTALL.txt", b"").decode()
    if version not in install or "@" in install.replace("belfry-host@", ""):
        fail(f"{label}: INSTALL.txt doesn't name {version} or has an unfilled @PLACEHOLDER@")
    return unit

def decompress(name, data):
    if name.endswith(".gz"):
        return gzip.decompress(data)
    if name.endswith(".xz"):
        return lzma.decompress(data)
    if name.endswith(".zst"):
        return subprocess.run(["zstd", "-dc"], input=data, capture_output=True, check=True).stdout
    return data

def ar_members(data):
    if data[:8] != b"!<arch>\n":
        raise ValueError("not an ar archive")
    members, offset = {}, 8
    while offset < len(data):
        header = data[offset:offset + 60]
        name = header[:16].decode().strip().rstrip("/")
        size = int(header[48:58].decode().strip())
        members[name] = data[offset + 60:offset + 60 + size]
        offset += 60 + size + (size & 1)
    return members

def expected_depends(package, fmt):
    if fmt == "deb":
        base = [r"libc6 \(>= [0-9.]+\)", re.escape("libssl3 | libssl3t64"), "zlib1g", re.escape("libstdc++6"), "libgcc-s1"]
        return ([re.escape(f"belfry (= {full})")] if package == "belfry-host" else []) + base
    base = [r"glibc >= [0-9.]+", "openssl-libs >= 3", "zlib", re.escape("libstdc++"), "libgcc"]
    return ([re.escape(f"belfry = {full}")] if package == "belfry-host" else []) + base

def check_depends(label, package, fmt, depends):
    patterns = expected_depends(package, fmt)
    if len(depends) != len(patterns) or not all(re.fullmatch(p, d) for p, d in zip(patterns, depends)):
        fail(f"{label}: depends are {depends}, expected {patterns}")

def expected_files(package):
    files = {f"/usr/bin/{package}": 0o755, f"/usr/share/doc/{package}/copyright": 0o644}
    if package == "belfry-host":
        files["/usr/lib/systemd/user/belfry-host@.service"] = 0o644
    return files

def check_packaged_unit(label, unit, tar_unit):
    if "ExecStart=/usr/bin/belfry-host --instance %i" not in unit.splitlines():
        fail(f"{label}: the packaged unit's ExecStart isn't /usr/bin/belfry-host --instance %i")
    if tar_unit and unit_body(unit) != unit_body(tar_unit):
        fail(f"{label}: the packaged unit differs from the tarball's beyond ExecStart")

def check_deb(path, package, arch, tar_unit):
    label = os.path.basename(path)
    members = ar_members(open(path, "rb").read())
    if members.get("debian-binary") != b"2.0\n":
        fail(f"{label}: debian-binary isn't 2.0")
    control_name = next((n for n in members if n.startswith("control.tar")), None)
    data_name = next((n for n in members if n.startswith("data.tar")), None)
    if not control_name or not data_name:
        return fail(f"{label}: no control or data archive")
    control_files = {}
    with tarfile.open(fileobj=io.BytesIO(decompress(control_name, members[control_name]))) as tar:
        for member in tar.getmembers():
            if member.isfile():
                control_files[member.name.lstrip("./")] = tar.extractfile(member).read().decode()
    fields = {}
    for line in control_files.get("control", "").splitlines():
        if ":" in line and not line.startswith(" "):
            key, value = line.split(":", 1)
            fields[key] = value.strip()
    for key, want in (("Package", package), ("Version", full), ("Architecture", ARCHES[arch][0])):
        if fields.get(key) != want:
            fail(f"{label}: {key} is {fields.get(key)!r}, expected {want!r}")
    check_depends(label, package, "deb", [d.strip() for d in fields.get("Depends", "").split(",") if d.strip()])
    scripts = sorted(set(control_files) - {"control", "md5sums", "conffiles"})
    allowed = ["postinst"] if package == "belfry-host" else []
    if scripts != allowed:
        fail(f"{label}: package scripts {scripts}, expected {allowed}")
    for script in scripts:
        check_script(label, script, control_files[script])
    files, contents = {}, {}
    with tarfile.open(fileobj=io.BytesIO(decompress(data_name, members[data_name]))) as tar:
        for member in tar.getmembers():
            if member.isdir():
                continue
            name = "/" + member.name.lstrip("./")
            owner = member.uname if member.uid == 0 else str(member.uid)
            group = member.gname if member.gid == 0 else str(member.gid)
            files[name] = (member.mode & 0o7777, owner or "root", group or "root")
            if member.isfile():
                contents[name] = tar.extractfile(member).read()
    check_tree(label, files, expected_files(package))
    if f"/usr/bin/{package}" in contents:
        check_binary(label, package, contents[f"/usr/bin/{package}"], arch)
        note_blob(label, package, contents[f"/usr/bin/{package}"])
    if package == "belfry-host":
        check_packaged_unit(label, contents.get("/usr/lib/systemd/user/belfry-host@.service", b"").decode(), tar_unit)

def rpm_header(data, offset):
    if data[offset:offset + 3] != b"\x8e\xad\xe8":
        raise ValueError("bad rpm header magic")
    count, size = struct.unpack_from(">II", data, offset + 8)
    index = offset + 16
    store = index + 16 * count
    tags = {}
    for i in range(count):
        tag, kind, off, n = struct.unpack_from(">IIII", data, index + 16 * i)
        at = store + off
        if kind in (6, 8, 9):
            values, pos = [], at
            for _ in range(n if kind != 6 else 1):
                end = data.index(b"\0", pos)
                values.append(data[pos:end].decode())
                pos = end + 1
            tags[tag] = values[0] if kind == 6 else values
        elif kind == 4:
            tags[tag] = list(struct.unpack_from(f">{n}I", data, at))
        elif kind == 3:
            tags[tag] = list(struct.unpack_from(f">{n}H", data, at))
    return tags, store + size

def check_rpm(path, package, arch, tar_unit):
    label = os.path.basename(path)
    data = open(path, "rb").read()
    if data[:4] != b"\xed\xab\xee\xdb":
        return fail(f"{label}: not an rpm")
    _, end = rpm_header(data, 96)
    end = (end + 7) & ~7
    tags, _ = rpm_header(data, end)
    for tag, key, want in ((1000, "name", package), (1001, "version", version), (1002, "release", release), (1022, "arch", arch)):
        if tags.get(tag) != want:
            fail(f"{label}: {key} is {tags.get(tag)!r}, expected {want!r}")
    names, flags, versions = tags.get(1049, []), tags.get(1048, []), tags.get(1050, [])
    depends = []
    for name, flag, ver in zip(names, flags, versions):
        if name.startswith("rpmlib(") or name.startswith("/"):
            continue
        op = {8: "=", 12: ">=", 10: "<=", 4: ">", 2: "<"}.get(flag & 14, "")
        depends.append(f"{name} {op} {ver}" if op and ver else name)
    check_depends(label, package, "rpm", depends)
    scripts = [key for tag, key in ((1023, "preinstall"), (1024, "postinstall"), (1025, "preremove"), (1026, "postremove"),
                                    (1151, "pretrans"), (1152, "posttrans")) if tag in tags]
    allowed = ["postinstall"] if package == "belfry-host" else []
    if scripts != allowed:
        fail(f"{label}: package scripts {scripts}, expected {allowed}")
    if 1024 in tags:
        check_script(label, "postinstall", tags[1024])
    dirnames, basenames, indexes = tags.get(1118, []), tags.get(1117, []), tags.get(1116, [])
    modes, users, groups = tags.get(1030, []), tags.get(1039, []), tags.get(1040, [])
    files = {}
    for i, base in enumerate(basenames):
        mode = modes[i]
        if mode & 0o170000 == 0o040000:
            continue
        files[dirnames[indexes[i]] + base] = (mode & 0o7777, users[i], groups[i])
    check_tree(label, files, expected_files(package))
    def payload(member):
        result = subprocess.run(["bsdtar", "-xOf", path, "." + member], capture_output=True)
        if result.returncode != 0:
            fail(f"{label}: can't read {member}: {result.stderr.decode().strip()}")
        return result.stdout
    binary = payload(f"/usr/bin/{package}")
    if binary:
        check_binary(label, package, binary, arch)
        note_blob(label, package, binary)
    if package == "belfry-host":
        check_packaged_unit(label, payload("/usr/lib/systemd/user/belfry-host@.service").decode(), tar_unit)

present = sorted(n for n in os.listdir(folder) if n.startswith("belfry") and n.endswith((".tar.gz", ".deb", ".rpm")))
arches = []
for name in present:
    m = re.fullmatch(rf"belfry-{re.escape(version)}-linux-(\w+)\.tar\.gz", name)
    if m:
        arches.append(m.group(1))
if not arches:
    fail(f"no belfry-{version}-linux-<arch>.tar.gz in {folder}")
expected = set()
for arch in arches:
    if arch not in ARCHES:
        fail(f"unknown arch {arch}")
        continue
    debarch = ARCHES[arch][0]
    tarball = f"belfry-{version}-linux-{arch}.tar.gz"
    expected.add(tarball)
    try:
        tar_unit = check_tarball(os.path.join(folder, tarball), arch)
    except Exception as error:
        fail(f"{tarball}: {error}")
        tar_unit = ""
    for package in ("belfry", "belfry-host"):
        for name, check in ((f"{package}_{full}_{debarch}.deb", check_deb), (f"{package}-{full}.{arch}.rpm", check_rpm)):
            expected.add(name)
            path = os.path.join(folder, name)
            if not os.path.exists(path):
                fail(f"missing {name}")
                continue
            try:
                check(path, package, arch, tar_unit)
            except Exception as error:
                fail(f"{name}: {error}")
    for binary in ("belfry", "belfry-host"):
        hashes = {label: h for label, h in blobs.get(binary, {}).items() if arch in label or debarch in label}
        if len(set(hashes.values())) > 1:
            fail(f"{arch}: {binary} differs between {', '.join(sorted(hashes))}")
    ok(f"{arch}: checked {len(expected)} files")
stray = sorted(set(present) - expected)
if stray:
    fail(f"files for another version or arch: {', '.join(stray)}")

sums_path = os.path.join(folder, "SHA256SUMS")
if not os.path.exists(sums_path):
    fail("no SHA256SUMS")
else:
    listed = {}
    for line in open(sums_path).read().splitlines():
        m = re.fullmatch(r"([0-9a-f]{64}) [ *](\S+)", line)
        if not m:
            fail(f"SHA256SUMS: bad line {line!r}")
            continue
        listed[m.group(2)] = m.group(1)
    for name in sorted(set(present) | set(listed)):
        if name not in listed:
            fail(f"SHA256SUMS doesn't list {name}")
        elif name not in present:
            fail(f"SHA256SUMS lists {name}, which isn't here")
        else:
            digest = hashlib.sha256(open(os.path.join(folder, name), "rb").read()).hexdigest()
            if digest != listed[name]:
                fail(f"SHA256SUMS: {name} doesn't match")
    ok(f"SHA256SUMS: {len(listed)} files")

if failures:
    print(f"{len(failures)} check(s) failed.")
    sys.exit(1)
print(f"All Linux package checks passed for {version}.")
PY
