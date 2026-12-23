#!/bin/zsh
# beta-update.sh: build Belfry Beta from this checkout, install it into the Beta folder, and hand
# the running belfry-host-beta over to it in place (same pid, every terminal kept). Prints one JSON
# object on stdout, so an agent can decide what to do next; progress goes to stderr.
#
#   scripts/beta-update.sh [--home DIR] [--no-build] [--no-handoff]
#
# --home        the Beta folder holding bin/ (default $BELFRY_BETA_HOME, else ~/Gibson/Batty/belfry-beta)
# --no-build    install what .build/release already holds
# --no-handoff  install only; the running host keeps its build until a hand-off
#
# Exit 0: installed and, when a host was running, handed off and verified. 1: a step failed (the
# JSON says which). 2: usage. Run it from a process that isn't inside one of Beta's own agent
# terminals: the server refuses a hand-off from its agents' process trees.

set -u
setopt pipefail

home="${BELFRY_BETA_HOME:-$HOME/Gibson/Batty/belfry-beta}"
build=1
handoff=1
while (( $# )); do
    case "$1" in
        --home) home="${2:?--home needs a folder}"; shift 2 ;;
        --no-build) build=0; shift ;;
        --no-handoff) handoff=0; shift ;;
        -h|--help) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) print -u2 "beta-update: unknown argument $1"; exit 2 ;;
    esac
done

repo="${0:A:h:h}"
bin="$home/bin"
release="$repo/.build/release"
log() { print -u2 "beta-update: $*" }

json() {
    python3 -I -c 'import json, sys; print(json.dumps(json.loads(sys.argv[1]), sort_keys=True))' "$1"
}

fail() {
    local step="$1" message="$2"
    json "{\"ok\": false, \"step\": $(printf '%s' "$step" | python3 -I -c 'import json,sys; print(json.dumps(sys.stdin.read()))'), \"error\": $(printf '%s' "$message" | python3 -I -c 'import json,sys; print(json.dumps(sys.stdin.read()))'), \"commit\": \"$commit\", \"home\": \"$home\"}"
    exit 1
}

commit="$(git -C "$repo" rev-parse --short HEAD 2>/dev/null || print unknown)"
dirty=false
[[ -n "$(git -C "$repo" status --porcelain --untracked-files=no 2>/dev/null)" ]] && dirty=true

[[ -d "$bin" ]] || fail setup "no Beta folder at $bin"

if (( build )); then
    log "building belfry-host-beta and belfry-beta (release) at $commit"
    for product in belfry-host-beta belfry-beta; do
        swift build --package-path "$repo" -c release --product "$product" >&2 || fail build "swift build $product failed"
    done
fi
for product in belfry-host-beta belfry-beta; do
    [[ -x "$release/$product" ]] || fail build "$release/$product is missing"
done
built="$("$release/belfry-beta" --version 2>/dev/null | awk '{print $2}')"
[[ -n "$built" ]] || fail build "can't read the built version"

before="$("$bin/belfry-beta" diagnostics --instance beta --json 2>/dev/null)"
running=false
[[ -n "$before" ]] && running=true

log "backing up $bin to $home/bin.prev"
rm -rf "$home/bin.prev"
cp -Rp "$bin" "$home/bin.prev" || fail backup "can't copy $bin to $home/bin.prev"

# Copy then rename: a running belfry-host-beta keeps its own file until it hands off.
log "installing $built into $bin"
for product in belfry-host-beta belfry-beta; do
    cp "$release/$product" "$bin/.$product.new" && mv -f "$bin/.$product.new" "$bin/$product" ||
        fail install "can't install $product"
done
for bundle in "$release"/*.bundle(N); do
    name="${bundle:t}"
    rm -rf "$bin/.$name.new"
    cp -R "$bundle" "$bin/.$name.new" && rm -rf "$bin/$name" && mv "$bin/.$name.new" "$bin/$name" ||
        fail install "can't install $name"
done

if [[ "$running" == false ]]; then
    json "{\"ok\": true, \"commit\": \"$commit\", \"dirty\": $dirty, \"version\": \"$built\", \"home\": \"$home\", \"running\": false, \"handedOff\": false, \"backup\": \"$home/bin.prev\", \"note\": \"no Beta host was running; start it to use the new build\"}"
    exit 0
fi
if (( ! handoff )); then
    json "{\"ok\": true, \"commit\": \"$commit\", \"dirty\": $dirty, \"version\": \"$built\", \"home\": \"$home\", \"running\": true, \"handedOff\": false, \"backup\": \"$home/bin.prev\", \"before\": $before}"
    exit 0
fi

log "handing off in place"
"$bin/belfry-beta" handoff --instance beta --timeout 60 --json >/dev/null 2>"$home/.beta-update.err" ||
    fail handoff "$(cat "$home/.beta-update.err" 2>/dev/null)"
rm -f "$home/.beta-update.err"
after="$("$bin/belfry-beta" diagnostics --instance beta --json 2>/dev/null)"
[[ -n "$after" ]] || fail verify "the Beta host doesn't answer after the hand-off"

python3 -I - "$before" "$after" "$built" "$commit" "$dirty" "$home" <<'PY'
import json, sys
before, after = json.loads(sys.argv[1]), json.loads(sys.argv[2])
built, commit, dirty, home = sys.argv[3], sys.argv[4], sys.argv[5] == "true", sys.argv[6]
checks = {
    "samePid": before["pid"] == after["pid"],
    "newVersion": after["version"] == built,
    "handedOffOnce": after.get("handoffs", 0) == before.get("handoffs", 0) + 1,
    "terminalsKept": after["terminals"]["running"] >= before["terminals"]["running"],
}
print(json.dumps({
    "ok": all(checks.values()), "commit": commit, "dirty": dirty, "version": built, "home": home,
    "running": True, "handedOff": True, "backup": home + "/bin.prev", "checks": checks,
    "pid": after["pid"], "handoffs": after.get("handoffs"),
    "terminals": {"before": before["terminals"]["running"], "after": after["terminals"]["running"]},
}, sort_keys=True))
sys.exit(0 if all(checks.values()) else 1)
PY
