#!/usr/bin/env bash
# Auto CPU Freq — install only the auto-cpufreq backend.
#
# Kept as a compatibility wrapper: extras/install.sh is the full installer.
# This runs the backend steps (package, power-daemon hand-off, service) without
# the privileged helper or the Omarchy plugin changes.
#
#   bash extras/install-daemon.sh
set -euo pipefail
SELF_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
exec bash "$SELF_DIR/install.sh" --daemon-only "$@"
