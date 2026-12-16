#!/bin/zsh
# smoke-test-vm.sh
#
# Launches a Belfry DMG in a disposable Tart VM and checks that it keeps running: installs the app
# from the DMG, launches it, opens each window through its URL scheme (and Settings through the
# guest's own System Events), and fails on any crash report or a process that exited. Runs only
# in the guest; nothing is launched on this Mac.
#
#   scripts/smoke-test-vm.sh [--display WxH] <Belfry-X.Y.Z.dmg>
#
#   --display WxH   the guest display (default 1470x956, a 13-inch MacBook Air's default size)
#
# The golden image comes from `tart-golden require`; the slot from `tart-lease` (Homelab
# protocols/tart-golden and tart-lease). The clone is deleted on exit. Results, the guest's crash
# reports, its Belfry log and a screenshot after each window are left in dist/smoke-<run>/.

set -uo pipefail

DISPLAY_SIZE="1470x956"
DMG=""
while (( $# )); do
    case "$1" in
        --display) DISPLAY_SIZE="$2"; shift 2 ;;
        -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
        *) DMG="$1"; shift ;;
    esac
done
[[ -f "$DMG" ]] || { echo "usage: smoke-test-vm.sh [--display WxH] <Belfry-X.Y.Z.dmg>" >&2; exit 64; }
DMG="${DMG:A}"

REPO_ROOT="${0:A:h:h}"
RUN="$(date +%Y%m%d-%H%M%S)-$$"
CLONE="belfry-smoke-$RUN"
SHARE="$(mktemp -d -t belfry-smoke)"
RESULTS="$REPO_ROOT/dist/smoke-$RUN"
mkdir -p "$RESULTS"
cp "$DMG" "$SHARE/Belfry.dmg"
LEASE_ID=""
TART_RUN_PID=""

log() { print -r -- "==> $*"; }

cleanup() {
    trap - EXIT
    trap '' INT TERM HUP
    [[ -n "$TART_RUN_PID" ]] && { tart stop "$CLONE" --timeout 30 >/dev/null 2>&1; kill "$TART_RUN_PID" 2>/dev/null; wait "$TART_RUN_PID" 2>/dev/null; }
    tart delete "$CLONE" >/dev/null 2>&1
    [[ -n "$LEASE_ID" ]] && tart-lease release --id "$LEASE_ID" >/dev/null 2>&1
    rm -rf "$SHARE"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

GOLDEN="$(tart-golden require --xcode 27.0)" || { echo "error: no golden image (tart-golden require)" >&2; exit 2; }
log "Waiting for a VM slot (tart-lease)"
LEASE_ID="$(tart-lease acquire --label belfry-smoke --pid $$)" || { echo "error: tart-lease acquire failed" >&2; exit 2; }

log "Cloning $GOLDEN to $CLONE, display $DISPLAY_SIZE"
tart clone "$GOLDEN" "$CLONE" || exit 2
tart set "$CLONE" --display "$DISPLAY_SIZE" || exit 2

log "Booting (headless, muted, DMG shared read-only)"
tart run "$CLONE" --no-graphics --no-audio --no-clipboard --dir=run:"$SHARE":ro >"$RESULTS/tart-run.log" 2>&1 &
TART_RUN_PID=$!
deadline=$(( SECONDS + 300 ))
until tart exec "$CLONE" true >/dev/null 2>&1; do
    (( SECONDS < deadline )) || { echo "error: guest not reachable in 300 s" >&2; exit 2; }
    sleep 5
done
[[ "$(tart exec "$CLONE" /usr/sbin/sysctl -n kern.hv_vmm_present)" == 1 ]] || { echo "error: not a VM guest" >&2; exit 2; }

log "Installing and launching Belfry in the guest"
tart exec -i "$CLONE" /bin/zsh -s >"$RESULTS/guest.txt" 2>&1 <<'GUEST'
set -u
T='/usr/bin/perl -e "alarm shift; exec @ARGV" --'
fail=0
reports="$HOME/Library/Logs/DiagnosticReports"
mount=$(mktemp -d)
hdiutil attach -nobrowse -readonly -mountpoint "$mount" "/Volumes/My Shared Files/run/Belfry.dmg" >/dev/null || { echo "FAIL: can't attach the DMG"; exit 1; }
rm -rf /Applications/Belfry.app
ditto "$mount/Belfry.app" /Applications/Belfry.app
hdiutil detach "$mount" >/dev/null
echo "installed $(defaults read /Applications/Belfry.app/Contents/Info.plist CFBundleShortVersionString) ($(defaults read /Applications/Belfry.app/Contents/Info.plist CFBundleVersion))"

alive() { pgrep -x Belfry >/dev/null; }
check() {
    sleep "$2"
    if ! alive; then echo "FAIL: Belfry is not running after $1"; fail=1; return 1; fi
    if [[ -n "$(ls "$reports" 2>/dev/null | grep '^Belfry-.*\.ips$')" ]]; then echo "FAIL: crash report after $1"; fail=1; return 1; fi
    echo "ok: running after $1"
}

open /Applications/Belfry.app
check "launch" 15 || { echo "RESULT: FAIL"; exit 1; }
for w in status pairing devices; do
    open "belfry://open/$w"
    check "opening $w" 5 || break
    screencapture -x "/tmp/belfry-smoke-$w.png" 2>/dev/null
done
if alive; then
    eval $T 20 osascript -e 'tell application "System Events" to tell process "Belfry" to click menu bar item 1 of menu bar 2' \
        -e 'delay 1' \
        -e 'tell application "System Events" to tell process "Belfry" to click (first menu item of menu 1 of menu bar item 1 of menu bar 2 whose name starts with "Settings")' \
        >/dev/null 2>&1 && check "opening settings" 5 || echo "note: couldn't open Settings through System Events (no Accessibility access in the guest); not checked"
fi
ls "$reports" 2>/dev/null | grep '^Belfry-.*\.ips$' | sed 's/^/crash report: /'
(( fail )) && echo "RESULT: FAIL" || echo "RESULT: PASS"
(( ! fail ))
GUEST
rc=$?

log "Collecting crash reports and the Belfry log"
tart exec "$CLONE" /bin/zsh -c 'cat ~/Library/Logs/DiagnosticReports/Belfry-*.ips 2>/dev/null' >"$RESULTS/crash.ips" 2>/dev/null
[[ -s "$RESULTS/crash.ips" ]] || rm -f "$RESULTS/crash.ips"
for w in status pairing devices; do
    tart exec "$CLONE" /bin/cat "/tmp/belfry-smoke-$w.png" >"$RESULTS/$w.png" 2>/dev/null
    [[ -s "$RESULTS/$w.png" ]] || rm -f "$RESULTS/$w.png"
done
tart exec "$CLONE" /usr/bin/log show --last 10m --style compact --predicate 'process == "Belfry"' >"$RESULTS/belfry-log.txt" 2>/dev/null

cat "$RESULTS/guest.txt"
log "Results in $RESULTS"
# Only the guest's own verdict passes: a guest script that never ran must not.
grep -qx "RESULT: PASS" "$RESULTS/guest.txt" && (( rc == 0 )) && exit 0
echo "SMOKE TEST: FAIL" >&2
exit 1
