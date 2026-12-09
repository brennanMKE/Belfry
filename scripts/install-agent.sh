#!/bin/zsh
# install-agent.sh
#
# Builds belfry-host and the belfry CLI in release mode, installs them under
# ~/Library/Application Support/Belfry (belfry-host puts that folder on its shells' PATH),
# runs it as a launchd agent (starts at login, restarts if it exits) and shares it on the tailnet
# with tailscale serve. Run again to upgrade; pass --uninstall to remove the agent and the share.
#
# Upgrading a running agent keeps its shells: the new binaries are installed beside it and
# `belfry handoff` has the running belfry-host exec the new one in place (same pid, so launchd
# and every shell carry on; issue 0025). When that can't happen (an agent older than hand-off,
# changed ports, a refused binary, or --restart), the agent has to be stopped, which ends every
# shell it serves; then this lists its terminals (from the 0600 status.json belfry-host keeps in
# its data folder, never over HTTP) and asks first. --yes skips the question; without a terminal
# to ask on it refuses unless given. --check only lists them.
#
#   scripts/install-agent.sh [--port 7621] [--tailnet-port 7620] [--yes] [--restart] [--check] [--uninstall]
#
# For testing the check: BELFRY_STATUS_FILE and BELFRY_AGENT_PID stand in for the status file
# and the agent's pid from launchctl.

set -euo pipefail

label=co.sstools.belfry-host
port=7621
tailnet_port=7620
uninstall=0
assume_yes=0
check_only=0
force_restart=0
while (( $# )); do
  case $1 in
    --port) port=$2; shift 2 ;;
    --tailnet-port) tailnet_port=$2; shift 2 ;;
    --uninstall) uninstall=1; shift ;;
    --yes|--force) assume_yes=1; shift ;;
    --check) check_only=1; shift ;;
    --restart) force_restart=1; shift ;;
    *) print -u2 "unknown option: $1"; exit 64 ;;
  esac
done

root=${0:A:h:h}
support="$HOME/Library/Application Support/Belfry"
bin="$support/bin"
logs="$HOME/Library/Logs/Belfry"
plist="$HOME/Library/LaunchAgents/$label.plist"
domain="gui/$(id -u)"
tailscale=$(command -v tailscale || print /usr/local/bin/tailscale)
status_file=${BELFRY_STATUS_FILE:-$support/status.json}

elapsed() {
  local s=$(( $1 < 0 ? 0 : $1 ))
  if (( s >= 86400 )); then print "$(( s / 86400 ))d $(( s % 86400 / 3600 ))h"
  elif (( s >= 3600 )); then print "$(( s / 3600 ))h $(( s % 3600 / 60 ))m"
  elif (( s >= 60 )); then print "$(( s / 60 ))m"
  else print "${s}s"
  fi
}

# Prints what stopping the agent would end. Returns 0 when nothing would, 1 when shells would
# (or might) end.
describe_running() {
  local agent_pid=${BELFRY_AGENT_PID-$(launchctl print "$domain/$label" 2>/dev/null | awk '$1 == "pid" && $2 == "=" { print $3; exit }')}
  if [[ -z $agent_pid ]]; then
    print "belfry-host is not running."
    return 0
  fi
  local host_pid="" count=""
  if [[ -r $status_file ]]; then
    host_pid=$(plutil -extract pid raw -o - "$status_file" 2>/dev/null) || host_pid=""
    count=$(plutil -extract terminals raw -o - "$status_file" 2>/dev/null) || count=""
  fi
  if [[ $host_pid != "$agent_pid" || $count != <-> ]]; then
    print "belfry-host is running (pid $agent_pid) but $status_file doesn't list its terminals"
    print "(an older build?). Stopping it ends any shells it serves."
    return 1
  fi
  if (( count == 0 )); then
    print "belfry-host is running (pid $agent_pid) with no terminals."
    return 0
  fi
  if (( count == 1 )); then
    print "belfry-host (pid $agent_pid) is running 1 terminal; stopping it ends it:"
  else
    print "belfry-host (pid $agent_pid) is running $count terminals; stopping it ends them:"
  fi
  local now=$(date +%s) i id title command started
  for (( i = 0; i < count; i++ )); do
    id=$(plutil -extract "terminals.$i.id" raw -o - "$status_file" 2>/dev/null) || id="?"
    title=$(plutil -extract "terminals.$i.title" raw -o - "$status_file" 2>/dev/null) || title=""
    command=$(plutil -extract "terminals.$i.command" raw -o - "$status_file" 2>/dev/null) || command=""
    started=$(plutil -extract "terminals.$i.startedAt" raw -o - "$status_file" 2>/dev/null) || started=""
    [[ -n $command && $command != "$title" ]] && title="$title ($command)"
    title=${title//[[:cntrl:]]/?}
    [[ $started == <-> ]] && started="up $(elapsed $(( now - started )))" || started="up ?"
    printf '  %-12s  %-10s  %s\n' "${id//[[:cntrl:]]/?}" "$started" "$title"
  done
  return 1
}

# Lists the running terminals and asks before ending them; returns 0 to go ahead.
confirm_stop() {
  describe_running && return 0
  (( assume_yes )) && return 0
  if [[ ! -t 0 ]]; then
    print -u2 "Not asking without a terminal; pass --yes to $1 anyway."
    return 1
  fi
  local answer=""
  read -r "answer?${(C)1} anyway? [y/N] " || true
  [[ $answer == [yY] || $answer == [yY][eE][sS] ]]
}

if (( check_only )); then
  describe_running || true
  exit 0
fi

if (( uninstall )); then
  confirm_stop "uninstall" || { print "Left belfry-host running."; exit 1; }
  launchctl bootout "$domain/$label" 2>/dev/null || true
  rm -f "$plist"
  "$tailscale" serve --https="$tailnet_port" off 2>/dev/null || true
  print "Removed the agent and the tailnet share. Passkeys stay in $support."
  exit 0
fi

swift build --package-path "$root" -c release --product belfry-host
swift build --package-path "$root" -c release --product belfry
release="$root/.build/release"

install_binaries() {
  umask 077
  mkdir -p "$bin" "$logs" "${plist:h}"
  rm -rf "$bin/belfry-host" "$bin/belfry" "$bin/Belfry_BelfryWeb.bundle"
  cp "$release/belfry-host" "$release/belfry" "$bin/"
  cp -R "$release/Belfry_BelfryWeb.bundle" "$bin/"
}

write_plist() {
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key>
  <array>
    <string>$bin/belfry-host</string>
    <string>--port</string><string>$port</string>
    <string>--tailnet-port</string><string>$tailnet_port</string>
  </array>
  <key>WorkingDirectory</key><string>$HOME</string>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>ProcessType</key><string>Interactive</string>
  <key>Umask</key><integer>63</integer>
  <key>StandardOutPath</key><string>$logs/belfry-host.log</string>
  <key>StandardErrorPath</key><string>$logs/belfry-host.log</string>
</dict>
</plist>
EOF
}

# A running agent whose plist wouldn't change can take the new build without stopping: the
# hand-off checks the new binary first and leaves the agent as it was if it can't adopt.
agent_pid=${BELFRY_AGENT_PID-$(launchctl print "$domain/$label" 2>/dev/null | awk '$1 == "pid" && $2 == "=" { print $3; exit }')}
if (( ! force_restart )) && [[ -n $agent_pid && -r $plist ]] && [[ "$(write_plist)" == "$(<$plist)" ]]; then
  install_binaries
  if "$bin/belfry" handoff --socket "$support/run/belfry.sock" --timeout 30; then
    print
    print "belfry-host (pid $agent_pid) now runs the new build; its shells kept running."
    print "Agent:  launchctl print $domain/$label"
    print "Log:    $logs/belfry-host.log"
    exit 0
  fi
  print "The hand-off didn't happen (above); restarting belfry-host instead."
fi

confirm_stop "restart" || { print "Left belfry-host running (it picks up the new build at its next restart)."; exit 1; }

launchctl bootout "$domain/$label" 2>/dev/null || true

install_binaries
write_plist > "$plist"
chmod 644 "$plist"

: > "$logs/belfry-host.log"
launchctl bootstrap "$domain" "$plist"
"$tailscale" serve --bg --https="$tailnet_port" "http://127.0.0.1:$port" >/dev/null

for _ in {1..50}; do
  grep -q "listening" "$logs/belfry-host.log" 2>/dev/null && break
  sleep 0.2
done
cat "$logs/belfry-host.log"
print
print "Agent:  launchctl print $domain/$label"
print "Log:    $logs/belfry-host.log"
