#!/usr/bin/env bash
#
# Installs printguard_wake.sh for the current user. No systemd, no sudo.

set -euo pipefail

SRC="$(cd "$(dirname "$0")" && pwd)"
DEST="${HOME}"
ENV_FILE="${DEST}/printguard-wake.env"

install -m 755 "${SRC}/printguard_wake.sh" "${DEST}/printguard_wake.sh"
echo "installed ${DEST}/printguard_wake.sh"

if [[ -f "${ENV_FILE}" ]]; then
  echo "kept ${ENV_FILE}"
else
  install -m 600 "${SRC}/printguard-wake.env.example" "${ENV_FILE}"
  echo "created ${ENV_FILE} (edit it before the first print)"
fi

missing=0
for cmd in curl ping ssh python3; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "MISSING: ${cmd}"
    missing=1
  fi
done
if ! command -v flock >/dev/null 2>&1; then
  echo "note: flock not found; concurrent runs will not be skipped"
fi
(( missing == 0 )) || echo "install the missing commands before using the script"

cat <<'EOF'

Klipper side (add to shell_command.cfg):

[gcode_shell_command PRINTGUARD_WAKE]
command: /home/pi/printguard_wake.sh
timeout: 5
verbose: False

Macros/other_functions.cfg:

[gcode_macro _PRINTGUARD_WAKE]
description: "Despierta el M93p y PrintGuard si no están activos"
gcode:
    RUN_SHELL_COMMAND CMD=PRINTGUARD_WAKE

Then call _PRINTGUARD_WAKE at the start of START_PRINT.

Optional: copy moonraker-update-manager.cfg into moonraker.conf to update from
Mainsail. The repo must be cloned at ~/printguard-wake for that block.

Edit ${DEST}/printguard-wake.env, then test:
  /home/pi/printguard_wake.sh
  tail -f ~/printguard-wake.log
EOF
