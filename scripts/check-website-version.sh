#!/bin/zsh
# check-website-version.sh [website folder]: the pages offer the newest release in appcast.xml.
#
# index.html, download.html and llms.txt name a version by hand ("Belfry X.Y.Z", Belfry-X.Y.Z.dmg):
# every one of them must be the appcast's newest, and download.html must link its DMG. Reads only.

set -euo pipefail

site="${1:-${0:A:h:h}/website}"
python3 -I - "$site" <<'PY'
import re
import sys
from pathlib import Path

site = Path(sys.argv[1])
appcast = (site / "appcast.xml").read_text()
versions = re.findall(r'shortVersionString(?:="|>)(\d+(?:\.\d+)+)', appcast)
if not versions:
    print("OK: appcast.xml has no releases yet")
    sys.exit(0)
newest = max(versions, key=lambda v: [int(n) for n in v.split(".")])
failures = []
for name in ("index.html", "download.html", "llms.txt"):
    named = re.findall(r"Belfry[ -](\d+\.\d+\.\d+)", (site / name).read_text())
    if not named:
        failures.append(f"{name} names no version")
    for old in sorted(set(named) - {newest}):
        failures.append(f"{name} offers {old}, the newest in appcast.xml is {newest}")
if f'href="downloads/Belfry-{newest}.dmg"' not in (site / "download.html").read_text():
    failures.append(f"download.html doesn't link downloads/Belfry-{newest}.dmg")
for failure in failures:
    print(f"error: {failure}", file=sys.stderr)
if failures:
    sys.exit(1)
print(f"OK: the pages offer {newest}, the newest in appcast.xml")
PY
