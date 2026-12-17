#!/bin/bash
# check-cli-manifest.sh: is a standalone CLI manifest (belfry-cli.json or belfry-beta-cli.json,
# issue 0159) one that Batty can trust? Batty's Settings reads it to offer the current CLI; the
# contract is docs/batty-integration.md, "Installing the CLI".
#
#   scripts/check-cli-manifest.sh <manifest.json>               the zip it names is looked for
#                                                                beside it; missing is a warning
#   scripts/check-cli-manifest.sh --zip <zip> <manifest.json>    check against this zip
#   --require-zip                                                a missing zip fails (release.sh)
#
# Checks: well-formed JSON object; version X.Y.Z; url exactly
# https://belfry.sstools.co/downloads/<binary>-cli-<version>.zip; sha256 64 lowercase hex;
# minimumMacOS "15.0"; teamID the release team (release-lib.sh); binary belfry in belfry-cli.json
# and belfry-beta in belfry-beta-cli.json, never across variants. When the zip is there: its
# SHA-256 equals sha256 and it holds exactly one entry, the binary. Reads only.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=release-lib.sh
source "$SCRIPT_DIR/release-lib.sh"
# shellcheck source=website-target.sh
source "$SCRIPT_DIR/website-target.sh"

zip=""
manifest=""
require_zip=0
while (( $# )); do
    case "$1" in
        --zip) zip="${2:?--zip needs a file}"; shift ;;
        --require-zip) require_zip=1 ;;
        -h|--help) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) echo "check-cli-manifest: unknown flag $1" >&2; exit 2 ;;
        *) manifest="$1" ;;
    esac
    shift
done
if [[ -z "$manifest" || ! -f "$manifest" ]]; then
    echo "usage: scripts/check-cli-manifest.sh [--zip <zip>] [--require-zip] <manifest.json>" >&2
    exit 2
fi

python3 -I - "$manifest" "$zip" "$require_zip" "$BELFRY_WEBSITE_URL" "$BELFRY_TEAM_ID" <<'PY'
import hashlib
import json
import re
import sys
import zipfile
from pathlib import Path

manifest, zip_arg, require_zip, site, team = sys.argv[1:6]
path = Path(manifest)
failures, warnings = [], []
variants = {"belfry-cli.json": "belfry", "belfry-beta-cli.json": "belfry-beta"}


def done():
    for warning in warnings:
        print(f"    warning: {path.name}: {warning}")
    for failure in failures:
        print(f"    FAIL: {path.name}: {failure}")
    if not failures:
        print(f"    PASS: {path.name}")
    sys.exit(1 if failures else 0)


expected_binary = variants.get(path.name)
if expected_binary is None:
    failures.append(f"not a CLI manifest name ({', '.join(variants)})")
try:
    data = json.loads(path.read_text(encoding="utf-8"))
except (ValueError, UnicodeDecodeError) as error:
    failures.append(f"not well-formed JSON: {error}")
    done()
if not isinstance(data, dict):
    failures.append("not a JSON object")
    done()

required = ("version", "url", "sha256", "minimumMacOS", "teamID", "binary")
for key in required:
    if not isinstance(data.get(key), str) or not data.get(key):
        failures.append(f"missing or non-string \"{key}\"")
if failures:
    done()

version, url, sha, binary = data["version"], data["url"], data["sha256"], data["binary"]
if not re.fullmatch(r"\d+\.\d+\.\d+", version):
    failures.append(f"version \"{version}\" is not X.Y.Z")
if expected_binary and binary != expected_binary:
    failures.append(f"binary is \"{binary}\"; {path.name} only ever names {expected_binary}")
want_url = f"{site}/downloads/{binary}-cli-{version}.zip"
if url != want_url:
    failures.append(f"url is {url}, expected {want_url}")
if not re.fullmatch(r"[0-9a-f]{64}", sha):
    failures.append("sha256 is not 64 lowercase hex digits")
if data["minimumMacOS"] != "15.0":
    failures.append(f"minimumMacOS is \"{data['minimumMacOS']}\", expected \"15.0\"")
if data["teamID"] != team:
    failures.append(f"teamID is \"{data['teamID']}\", expected \"{team}\"")

zip_path = Path(zip_arg) if zip_arg else path.parent / url.rsplit("/", 1)[-1]
if not zip_path.is_file():
    message = f"{zip_path.name} is not beside it"
    if require_zip == "1":
        failures.append(message)
    else:
        warnings.append(f"{message} (fine once it is on the server)")
else:
    digest = hashlib.sha256(zip_path.read_bytes()).hexdigest()
    if digest != sha:
        failures.append(f"sha256 {sha} != {zip_path.name}'s {digest}")
    try:
        with zipfile.ZipFile(zip_path) as archive:
            entries = [name for name in archive.namelist() if not name.startswith("__MACOSX/")]
    except zipfile.BadZipFile:
        entries = None
        failures.append(f"{zip_path.name} is not a zip")
    if entries is not None and entries != [binary]:
        failures.append(f"{zip_path.name} holds {entries}, expected only [\"{binary}\"]")
done()
PY
