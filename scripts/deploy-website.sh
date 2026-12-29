#!/bin/zsh
# deploy-website.sh
#
# Copies website/ to the server that serves https://belfry.sstools.co/ (the target is in
# scripts/website-target.sh; BELFRY_WEBSITE_TARGET or --dest overrides it). Run by the owner, or
# with the owner's go-ahead each time. Run -n first and read the list.
#
#   scripts/deploy-website.sh [-n|--dry-run] [--dest <rsync destination>] [--check] [-h]
#
#   -n, --dry-run   rsync -n: list what would be sent, change nothing
#   --dest DEST     rsync destination instead of the target (host:path, or a local directory)
#   --check         only check the site (links, assets, appcast, CLI manifests); copy nothing
#
# Before copying it checks that every internal link and asset in the pages, sitemap.xml,
# robots.txt and llms.txt resolves to a file in website/ (a missing downloads/*.dmg or *.zip is a
# warning only: older downloads live on the server alone), that every page's tags nest and its ids
# are unique, that appcast.xml and sitemap.xml are well-formed XML, that every CLI manifest
# (downloads/belfry*-cli.json, issue 0159) passes scripts/check-cli-manifest.sh (its zip missing is
# a warning; present, its SHA-256 must match), and that every file is world-readable. Any failure
# stops it.
#
# website/.deploy-hold holds the whole site: while it exists a real deploy is refused (its text
# says why), and a dry run warns. It is never copied, nor are README.md, .gitkeep and editor
# cruft.
#
# No rsync --delete: the server keeps files that exist only there (older DMGs), so a file removed
# from website/ has to be removed on the server by hand.

set -euo pipefail

SCRIPT_DIR="${0:A:h}"
REPO_ROOT="${SCRIPT_DIR:h}"
SITE_DIR="$REPO_ROOT/website"
source "$SCRIPT_DIR/website-target.sh"

DRY_RUN=0
CHECK_ONLY=0
DEST="$BELFRY_WEBSITE_TARGET"

usage() {
    print -u2 "usage: deploy-website.sh [-n|--dry-run] [--dest <rsync destination>] [--check] [-h]"
}

while (( $# )); do
    case "$1" in
        -n|--dry-run) DRY_RUN=1 ;;
        --check) CHECK_ONLY=1 ;;
        --dest)
            if (( $# < 2 )) || [[ -z "$2" ]]; then usage; exit 2; fi
            DEST="$2"; shift ;;
        -h|--help)
            sed -n '3,/^set -euo/p' "$0" | sed '/^set -euo/d' | sed 's/^# \{0,1\}//'
            exit 0 ;;
        *) print -u2 "deploy-website: unknown argument $1"; usage; exit 2 ;;
    esac
    shift
done

[[ -f "$SITE_DIR/index.html" ]] || { print -u2 "error: $SITE_DIR/index.html missing; nothing deployed"; exit 1; }
[[ -f "$SITE_DIR/appcast.xml" ]] || { print -u2 "error: $SITE_DIR/appcast.xml missing; Sparkle clients would get 404s"; exit 1; }

if ! xmllint --noout "$SITE_DIR/appcast.xml" "$SITE_DIR/sitemap.xml"; then
    print -u2 "error: appcast.xml or sitemap.xml is not well-formed; nothing deployed"
    exit 1
fi

# Every internal reference must resolve to a file in website/, and every page must nest its tags.
if ! python3 -I - "$SITE_DIR" "$BELFRY_WEBSITE_URL" <<'PY'
import posixpath
import re
import sys
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import unquote, urlsplit

site = Path(sys.argv[1])
host = urlsplit(sys.argv[2]).hostname
SKIP = ("mailto:", "tel:", "javascript:", "data:")


VOID = {"area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "source", "track", "wbr",
        "rect", "circle", "path", "line", "polyline", "polygon", "ellipse", "use", "stop"}
OPTIONAL_END = {"p", "li", "dt", "dd", "tr", "td", "th", "option", "thead", "tbody"}


class Refs(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.refs, self.ids, self.stack, self.problems = [], set(), [], []

    def handle_endtag(self, tag):
        if tag in VOID:
            return
        while self.stack and self.stack[-1][0] != tag and self.stack[-1][0] in OPTIONAL_END:
            self.stack.pop()
        if self.stack and self.stack[-1][0] == tag:
            self.stack.pop()
        else:
            self.problems.append(f"{self.getpos()[0]}: </{tag}> doesn't close an open <{tag}>")

    def close(self):
        super().close()
        for tag, line in self.stack:
            if tag not in OPTIONAL_END:
                self.problems.append(f"{line}: <{tag}> is never closed")

    def handle_starttag(self, tag, attrs):
        if tag not in VOID:
            self.stack.append((tag, self.getpos()[0]))
        values = dict(attrs)
        if values.get("id") in self.ids:
            self.problems.append(f"{self.getpos()[0]}: duplicate id {values['id']}")
        if values.get("id"):
            self.ids.add(values["id"])
        if tag == "a" and values.get("name"):
            self.ids.add(values["name"])
        for name in ("href", "src", "poster", "action"):
            if values.get(name):
                self.refs.append((values[name], self.getpos()[0]))
        for candidate in (values.get("srcset") or "").split(","):
            if candidate.split():
                self.refs.append((candidate.split()[0], self.getpos()[0]))
        if tag == "meta" and values.get("property") in ("og:image", "og:url"):
            self.refs.append((values.get("content") or "", self.getpos()[0]))

    def handle_startendtag(self, tag, attrs):
        self.handle_starttag(tag, attrs)
        if tag not in VOID:
            self.stack.pop()


def parse(path):
    parser = Refs()
    parser.feed(path.read_text(encoding="utf-8"))
    parser.close()
    return parser


def target(ref, page_rel):
    ref = ref.strip()
    if not ref or ref.lower().startswith(SKIP):
        return None
    parts = urlsplit(ref)
    if parts.scheme or parts.netloc:
        if parts.scheme not in ("http", "https") or parts.hostname != host:
            return None
        path = parts.path or "/"
    else:
        path = parts.path
        if not path:
            return ("", page_rel, parts.fragment) if parts.fragment else None
    if not path.startswith("/"):
        path = posixpath.join(posixpath.dirname(page_rel), path)
    rel = posixpath.normpath("/" + unquote(path)).lstrip("/")
    if rel in ("", "."):
        rel = "index.html"
    if (site / rel).is_dir():
        rel = posixpath.join(rel, "index.html")
    return (ref, rel, parts.fragment)


pages = [p.relative_to(site).as_posix() for p in site.rglob("*.html")]
parsed = {rel: parse(site / rel) for rel in pages}
failures, warnings, checked = [], [], 0


def check(page_rel, ref, line):
    global checked
    resolved = target(ref, page_rel)
    if resolved is None:
        return
    checked += 1
    _, rel, fragment = resolved
    where = f"{page_rel}:{line}"
    if not (site / rel).is_file():
        if rel.startswith("downloads/") and rel.endswith((".dmg", ".zip")):
            warnings.append(f"{where}: {rel} is not in website/ (fine once it is on the server)")
        else:
            failures.append(f"{where}: {ref} -> {rel} does not exist")
        return
    if fragment and rel.endswith(".html") and fragment not in parsed[rel].ids:
        failures.append(f"{where}: {ref} -> no id \"{fragment}\" in {rel}")


for rel, parser in parsed.items():
    failures += [f"{rel}:{problem}" for problem in parser.problems]
    for ref, line in parser.refs:
        check(rel, ref, line)

for css in site.rglob("*.css"):
    rel = css.relative_to(site).as_posix()
    for number, text in enumerate(css.read_text(encoding="utf-8").splitlines(), 1):
        for ref in re.findall(r"url\(\s*['\"]?([^'\")]+)", text):
            check(rel, ref, number)

for name, pattern in (("sitemap.xml", r"<loc>\s*([^<\s]+)"), ("robots.txt", r"(?im)^\s*sitemap\s*:\s*(\S+)"),
                      ("llms.txt", r"\]\((\S+?)\)")):
    path = site / name
    if not path.is_file():
        failures.append(f"{name}: missing")
        continue
    for number, text in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        for ref in re.findall(pattern, text):
            check(name, ref, number)

for warning in warnings:
    print(f"warning: {warning}", file=sys.stderr)
for failure in failures:
    print(f"broken: {failure}", file=sys.stderr)
if failures:
    sys.exit(1)
print(f"OK: {len(pages)} pages nest their tags, {checked} internal references resolve")
PY
then
    print -u2 "error: the site check failed; nothing deployed"
    exit 1
fi

if ! "$SCRIPT_DIR/check-website-version.sh" "$SITE_DIR"; then
    print -u2 "error: the pages offer another version than appcast.xml; nothing deployed"
    exit 1
fi

# The CLI manifests Batty's Settings reads (docs/batty-integration.md, "Installing the CLI").
manifest_failed=0
for manifest in "$SITE_DIR"/downloads/belfry*-cli.json(N); do
    "$SCRIPT_DIR/check-cli-manifest.sh" "$manifest" || manifest_failed=1
done
if (( manifest_failed )); then
    print -u2 "error: a CLI manifest in website/downloads is wrong; nothing deployed"
    exit 1
fi

# rsync keeps each file's mode (macOS's openrsync ignores --chmod), so the web server can read
# only what is world-readable here.
unreadable=$(find "$SITE_DIR" \( -type f ! -perm -o+r \) -o \( -type d ! -perm -o+rx \) | sed "s|^$SITE_DIR/||")
if [[ -n "$unreadable" ]]; then
    print -u2 "error: not world-readable, so the server would answer 403 (chmod 644 files, 755 folders):"
    print -u2 "$unreadable"
    exit 1
fi

(( CHECK_ONLY )) && exit 0

HOLD="$SITE_DIR/.deploy-hold"
if [[ -e "$HOLD" ]]; then
    if (( DRY_RUN )); then
        print -u2 "warning: website/.deploy-hold exists, so a real deploy would be refused:"
        sed 's/^/    /' "$HOLD" >&2
    else
        print -u2 "error: website/.deploy-hold exists; nothing deployed. It says:"
        sed 's/^/    /' "$HOLD" >&2
        print -u2 "Remove it when the hold is over."
        exit 1
    fi
fi

print "==> Deploying website to $DEST"
print "    Source: $SITE_DIR/"
(( DRY_RUN )) && print "    DRY RUN (rsync -n): nothing is changed"

# rsync makes files, not the destination folder itself: fail clearly on a mistyped path.
if [[ "$DEST" == *:* ]]; then
    dest_host="${DEST%%:*}"
    dest_path="${DEST#*:}"
    if ! ssh "$dest_host" "test -d '$dest_path'"; then
        print -u2 "error: $dest_path does not exist on $dest_host; create it there, then run again"
        exit 1
    fi
elif [[ ! -d "$DEST" ]]; then
    print -u2 "error: directory $DEST does not exist"
    exit 1
fi

dry_flag=()
(( DRY_RUN )) && dry_flag=(-n)

rsync -avz "${dry_flag[@]}" \
    --exclude=.deploy-hold --exclude=README.md --exclude=.gitkeep \
    --exclude=.DS_Store --exclude='*.swp' --exclude='*.bak' --exclude='*~' \
    "$SITE_DIR/" "${DEST%/}/"

if (( DRY_RUN )); then
    print "==> Dry run only. Read the list: no README.md, no .deploy-hold."
else
    print "==> Done. Run the curl -sI checks in website/README.md \"Deploy\"."
fi
