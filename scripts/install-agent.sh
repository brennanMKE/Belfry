#!/bin/zsh
# install-agent.sh
#
# Builds belfry-host in release mode, installs it under ~/Library/Application Support/Belfry,
# runs it as a launchd agent (starts at login, restarts if it exits) and shares it on the tailnet
# with tailscale serve. Run again to upgrade; pass --uninstall to remove the agent and the share.
#
#   scripts/install-agent.sh [--port 7621] [--tailnet-port 7620] [--uninstall]

set -euo pipefail

label=co.sstools.belfry-host
port=7621
tailnet_port=7620
uninstall=0
while (( $# )); do
  case $1 in
    --port) port=$2; shift 2 ;;
    --tailnet-port) tailnet_port=$2; shift 2 ;;
    --uninstall) uninstall=1; shift ;;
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

if (( uninstall )); then
  launchctl bootout "$domain/$label" 2>/dev/null || true
  rm -f "$plist"
  "$tailscale" serve --https="$tailnet_port" off 2>/dev/null || true
  print "Removed the agent and the tailnet share. Passkeys stay in $support."
  exit 0
fi

swift build --package-path "$root" -c release --product belfry-host
release="$root/.build/release"

launchctl bootout "$domain/$label" 2>/dev/null || true

umask 077
mkdir -p "$bin" "$logs" "${plist:h}"
rm -rf "$bin/belfry-host" "$bin/Belfry_BelfryWeb.bundle"
cp "$release/belfry-host" "$bin/"
cp -R "$release/Belfry_BelfryWeb.bundle" "$bin/"

cat > "$plist" <<EOF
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
