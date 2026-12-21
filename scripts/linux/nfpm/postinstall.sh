#!/bin/sh
# postinstall.sh: belfry-host's only package script. It prints a hint and changes nothing: no unit
# is enabled, started, stopped or restarted by installing or upgrading.
echo "belfry-host: start it once per user with 'systemctl --user enable --now belfry-host@prod'; after an upgrade, 'systemctl --user daemon-reload' then 'belfry handoff --instance <tag>' moves each running host to the new binary, every shell kept."
exit 0
