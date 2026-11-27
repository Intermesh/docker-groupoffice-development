#!/bin/bash
# Entrypoint of the kbot image, in front of the dev entrypoint.
#
# The dev entrypoint (docker-godev-entrypoint-250.sh) runs scripts/build.sh
# (composer and npm) as root when www/vendor is missing, which leaves
# root-owned files in the bind-mounted src/master on the host. Here the first
# build runs as www-data (the host user's UID), so the dev entrypoint finds
# www/vendor and skips its own build.
set -euo pipefail

SRC_DIR=/usr/local/share/src

if [ ! -d "$SRC_DIR/www/vendor" ]; then
	echo "kbot: building $SRC_DIR as www-data"
	runuser -u www-data -- env HOME=/home/kbot "$SRC_DIR/scripts/build.sh"
fi

exec docker-godev-entrypoint-250.sh "$@"
