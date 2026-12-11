#!/bin/bash
# build-number.sh: the build number a release made now would get (CFBundleVersion, Sparkle's
# sparkle:version: UTC YYYYMMDDHHMM, stamped by release.sh at archive time; never set by hand), the
# appcast's newest, and whether the new one is greater. Exits 1 if it isn't. The functions live in
# release-lib.sh.

set -euo pipefail

source "$(dirname "$0")/release-lib.sh"

now=$(release_build_number)
newest=$(newest_appcast_build)
echo "build number now:        $now"
echo "appcast's newest build:  ${newest:-none}"
echo "marketing version:       $(marketing_version) (appcast's newest: $(newest_appcast_version | grep . || echo none))"
if build_number_is_newer "$now" "$newest"; then
    echo "OK: $now is greater"
else
    echo "NOT GREATER: Sparkle would not offer a build made now" >&2
    exit 1
fi
