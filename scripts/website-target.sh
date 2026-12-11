# website-target.sh
#
# Sourced, not run: the one place the website's deploy target lives, used by deploy-website.sh.
# An rsync destination, host:path or a local directory. `photon` is an ~/.ssh/config alias.
# BELFRY_WEBSITE_TARGET in the environment overrides it. website/README.md "Deploy" names the
# same default; keep them in step.

BELFRY_WEBSITE_TARGET="${BELFRY_WEBSITE_TARGET:-photon:/var/www/vhosts/belfry.sstools.co}"
BELFRY_WEBSITE_URL="https://belfry.sstools.co"
