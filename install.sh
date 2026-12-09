#!/usr/bin/env bash
#
# printguard-wake installer.
#
# Configures the script in place, writes the environment file, prepares the SSH key and
# installs the Klipper macros and the Moonraker update-manager entry.
# Everything it edits is backed up first. No systemd, no sudo.

set -euo pipefail

SRC="$(cd "$(dirname "$0")" && pwd)"
DEST="${HOME}"
ENV_FILE="${SRC}/printguard-wake.env"
SCRIPT="${SRC}/printguard_wake.sh"
STOP_SCRIPT="${SRC}/printguard_stop.sh"
CONFIG_DIR="${PRINTER_CONFIG:-${DEST}/printer_data/config}"
BACKUP_DIR="${DEST}/config_backups/printguard-wake-install-$(date +%Y%m%d-%H%M%S)"
STAMP="$(date +%Y-%m-%dT%H:%M:%S)"

say() { printf '%s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

if [[ "${EUID}" -eq 0 ]]; then
  die "run this as your normal user (pi), not with sudo"
fi

[[ -f "${SRC}/printguard_wake.sh" ]] || die "printguard_wake.sh not found next to install.sh"

# ---------------------------------------------------------------- backup ----
backup() {
  local file="$1"
  [[ -f "${file}" ]] || return 0
  mkdir -p "${BACKUP_DIR}"
  cp -a "${file}" "${BACKUP_DIR}/"
}

# --------------------------------------------------------------- values -----
if [[ -t 0 ]]; then
  say "PrintGuard wake setup"
  say "Press Enter to accept the value in brackets."
  read -r -p "PrintGuard health URL [http://192.168.20.202:8000/api/health]: " health
  health="${health:-http://192.168.20.202:8000/api/health}"

  read -r -p "Proxmox host IP: " host
  [[ -n "${host}" ]] || die "the Proxmox host IP is required"

  read -r -p "PrintGuard LXC ID (see pct list): " lxc
  [[ -n "${lxc}" ]] || die "the LXC ID is required (pct list)"

  read -r -p "Proxmox NIC MAC (AA:BB:CC:DD:EE:FF): " mac
  [[ "${mac}" =~ ^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$ ]] || die "invalid MAC address"

  read -r -p "Wake-on-LAN broadcast [192.168.20.255]: " broadcast
  broadcast="${broadcast:-192.168.20.255}"

  read -r -p "SSH key [${DEST}/.ssh/printguard_wake]: " key
  key="${key:-${DEST}/.ssh/printguard_wake}"

  read -r -p "Restrict this key to pct status/start on Proxmox? [Y/n]: " restrict
  if [[ "${restrict:-Y}" =~ ^[Yy] ]]; then
    forced=1
  else
    forced=0
  fi

  read -r -p "Wait seconds [180]: " wait
  wait="${wait:-180}"

  cat >"${ENV_FILE}" <<EOF
PRINTGUARD_HEALTH=${health}
PROXMOX_HOST=${host}
PROXMOX_USER=root
PROXMOX_LXC=${lxc}
PROXMOX_MAC=${mac}
WOL_BROADCAST=${broadcast}
SSH_KEY=${key}
SSH_FORCED_COMMAND=${forced:-0}
SSH_STOP_KEY=${DEST}/.ssh/printguard_sleep
SSH_STOP_FORCED_COMMAND=1
WAIT_SECONDS=${wait}
STOP_WAIT_SECONDS=90
EOF
  chmod 600 "${ENV_FILE}"
  say "wrote ${ENV_FILE}"
else
  if [[ ! -f "${ENV_FILE}" ]]; then
    install -m 600 "${SRC}/printguard-wake.env.example" "${ENV_FILE}"
    say "created ${ENV_FILE} from the example; edit it before the first print"
  else
    say "kept ${ENV_FILE}"
  fi
fi

# --------------------------------------------------------------- script -----
chmod 755 "${SCRIPT}"
chmod 755 "${STOP_SCRIPT}" 2>/dev/null || true
say "using ${SCRIPT} and ${STOP_SCRIPT} (the scripts stay in the repo)"

# ------------------------------------------------------------- ssh key ------
if [[ -f "${ENV_FILE}" ]]; then
  chmod 600 "${ENV_FILE}" 2>/dev/null || true
  # shellcheck disable=SC1090
  source "${ENV_FILE}"
fi
: "${PROXMOX_LXC:?PROXMOX_LXC is required in ${ENV_FILE}}"
key="${SSH_KEY:-${DEST}/.ssh/printguard_wake}"
forced="${SSH_FORCED_COMMAND:-0}"
stop_key="${SSH_STOP_KEY:-${DEST}/.ssh/printguard_sleep}"
if [[ ! -f "${key}" ]]; then
  if [[ -t 0 ]]; then
    read -r -p "SSH key ${key} does not exist. Create it now? [Y/n]: " answer
    if [[ "${answer:-Y}" =~ ^[Yy] ]]; then
      mkdir -p "$(dirname "${key}")"
      ssh-keygen -t ed25519 -f "${key}" -N "" -C "printguard-wake"
      say "created ${key}"
    fi
  fi
fi
if [[ -f "${key}.pub" ]]; then
  say "copy the public key to Proxmox with:"
  say "  ssh-copy-id -i ${key}.pub root@${PROXMOX_HOST:-PROXMOX_HOST}"
  if [[ "${forced}" == "1" ]]; then
    say ""
    say "Then restrict it on the Proxmox host. Edit /root/.ssh/authorized_keys"
    say "and put this in front of the printguard-wake line:"
    say "command=\"/usr/sbin/pct status ${PROXMOX_LXC} | grep -q running || /usr/sbin/pct start ${PROXMOX_LXC}\",restrict"
    say "Remove any older printguard-wake line first: only the FIRST match counts,"
    say "so a stale line with another VMID would win over this one."
  fi
fi

# ---------------------------------------------------------- stop ssh key ----
# The stop uses its own key so the wake key can never shut the LXC down.
if [[ ! -f "${stop_key}" ]] && [[ -t 0 ]]; then
  read -r -p "SSH key ${stop_key} does not exist. Create it now? [Y/n]: " answer
  if [[ "${answer:-Y}" =~ ^[Yy] ]]; then
    mkdir -p "$(dirname "${stop_key}")"
    ssh-keygen -t ed25519 -f "${stop_key}" -N "" -C "printguard-stop"
    say "created ${stop_key}"
  fi
fi
if [[ -f "${stop_key}.pub" ]]; then
  say ""
  say "Add this line to /root/.ssh/authorized_keys on the Proxmox host so the stop key"
  say "can shut the LXC down (and nothing else):"
  say "command=\"/usr/sbin/pct shutdown ${PROXMOX_LXC} --timeout 30\",restrict $(cat "${stop_key}.pub")"
fi

# ------------------------------------------------------------- klipper ------
install_klipper() {
  [[ -d "${CONFIG_DIR}" ]] || { say "no printer config at ${CONFIG_DIR}; skipping Klipper"; return; }

  local shell_cfg="${CONFIG_DIR}/shell_command.cfg"
  local other_cfg="${CONFIG_DIR}/Macros/other_functions.cfg"
  local print_cfg="${CONFIG_DIR}/Macros/print_main.cfg"
  local printer_cfg="${CONFIG_DIR}/printer.cfg"

  if [[ -f "${shell_cfg}" ]] && ! grep -q '^\[gcode_shell_command PRINTGUARD_WAKE\]' "${shell_cfg}"; then
    backup "${shell_cfg}"
    cat >>"${shell_cfg}" <<EOF

###########################
# DESPERTAR PRINTGUARD AL ARRANCAR KLIPPER
###########################
[gcode_shell_command PRINTGUARD_WAKE]
command: ${SCRIPT}
timeout: 5
verbose: False
EOF
    say "added PRINTGUARD_WAKE to shell_command.cfg"
  fi

  if [[ -f "${shell_cfg}" ]] && ! grep -q '^\[gcode_shell_command PRINTGUARD_STOP\]' "${shell_cfg}"; then
    backup "${shell_cfg}"
    cat >>"${shell_cfg}" <<EOF

###########################
# APAGAR PRINTGUARD AL APAGAR LA IMPRESORA
###########################
[gcode_shell_command PRINTGUARD_STOP]
command: ${STOP_SCRIPT} --wait
timeout: 150
verbose: False
EOF
    say "added PRINTGUARD_STOP to shell_command.cfg"
  fi

  if [[ -f "${other_cfg}" ]] && ! grep -q '^\[gcode_macro _PRINTGUARD_WAKE\]' "${other_cfg}"; then
    backup "${other_cfg}"
    cat >>"${other_cfg}" <<'EOF'

###########################
# DESPERTAR PRINTGUARD AL ARRANCAR KLIPPER
###########################
[gcode_macro _PRINTGUARD_WAKE]
description: "Despierta el M93p y PrintGuard si no están activos"
gcode:
    RUN_SHELL_COMMAND CMD=PRINTGUARD_WAKE
EOF
    say "added _PRINTGUARD_WAKE to other_functions.cfg"
  fi

  if [[ -f "${other_cfg}" ]] && ! grep -q '^\[gcode_macro _PRINTGUARD_STOP\]' "${other_cfg}"; then
    backup "${other_cfg}"
    cat >>"${other_cfg}" <<'EOF'

###########################
# APAGAR PRINTGUARD AL APAGAR LA IMPRESORA
###########################
[gcode_macro _PRINTGUARD_STOP]
description: "Apaga el CT de PrintGuard antes de cortar la alimentación"
gcode:
    RUN_SHELL_COMMAND CMD=PRINTGUARD_STOP
EOF
    say "added _PRINTGUARD_STOP to other_functions.cfg"
  fi

  power_cfg="${CONFIG_DIR}/Macros/power_management.cfg"
  if [[ -f "${power_cfg}" ]] && grep -q '^\[delayed_gcode poweroff_safe_check\]' "${power_cfg}" \
     && ! grep -q '_PRINTGUARD_STOP' "${power_cfg}"; then
    backup "${power_cfg}"
    python3 - "${power_cfg}" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
lines = path.read_text(encoding="utf-8").splitlines()
out = []
inside = False
inserted = False
for line in lines:
    if line.strip() == "[delayed_gcode poweroff_safe_check]":
        inside = True
    if inside and not inserted and line.strip() == "M81":
        indent = line[:len(line) - len(line.lstrip())]
        out.append(indent + "_PRINTGUARD_STOP")
        inserted = True
    out.append(line)
if not inserted:
    raise SystemExit("poweroff_safe_check M81 not found")
path.write_text("\n".join(out) + "\n", encoding="utf-8")
PY
    say "added _PRINTGUARD_STOP before M81 in power_management.cfg"
  fi

  # Old installs called it from START_PRINT; remove that line if present.
  if [[ -f "${print_cfg}" ]] && grep -qE '^[[:space:]]*_PRINTGUARD_WAKE[[:space:]]*$' "${print_cfg}"; then
    backup "${print_cfg}"
    sed -i -E '/^[[:space:]]*_PRINTGUARD_WAKE[[:space:]]*$/d' "${print_cfg}"
    say "removed _PRINTGUARD_WAKE from START_PRINT"
  fi

  if [[ -f "${printer_cfg}" ]] && ! grep -q '_PRINTGUARD_WAKE' "${printer_cfg}"; then
    backup "${printer_cfg}"
    python3 - "${printer_cfg}" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
lines = path.read_text(encoding="utf-8").splitlines()
out = []
inside = False
inserted = False
for line in lines:
    if line.strip() == "[delayed_gcode sistema_inicio_total]":
        inside = True
        out.append(line)
        continue
    if inside and not inserted and line.strip().startswith("gcode:"):
        out.append(line)
        out.append("    _PRINTGUARD_WAKE")
        inserted = True
        inside = False
        continue
    out.append(line)
if not inserted:
    raise SystemExit("sistema_inicio_total delayed_gcode not found")
path.write_text("\n".join(out) + "\n", encoding="utf-8")
PY
    say "added _PRINTGUARD_WAKE to sistema_inicio_total"
  fi
}

install_moonraker() {
  local mconf="${CONFIG_DIR}/moonraker.conf"
  [[ -f "${mconf}" ]] || { say "no moonraker.conf; skipping update manager"; return; }
  if grep -q '^\[update_manager printguard-wake\]' "${mconf}"; then
    say "update_manager printguard-wake already present"
    return
  fi

  local origin
  origin="$(git -C "${SRC}" remote get-url origin 2>/dev/null || true)"
  origin="${origin:-https://github.com/joseto1298/printguard-wake.git}"

  backup "${mconf}"
  cat >>"${mconf}" <<EOF

[update_manager printguard-wake]
type: git_repo
path: ~/printguard-wake
origin: ${origin}
primary_branch: main
EOF
  say "added update_manager printguard-wake to moonraker.conf"
}

[[ "${1:-}" == "--no-klipper" ]] || install_klipper
[[ "${1:-}" == "--no-moonraker" ]] || install_moonraker

# ---------------------------------------------------------- dependencies ----
missing=0
for cmd in curl ping ssh python3; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    say "MISSING: ${cmd}"
    missing=1
  fi
done
if ! command -v flock >/dev/null 2>&1; then
  say "note: flock not found; concurrent runs will not be skipped"
fi
if (( missing == 1 )); then
  say "install the missing commands before using the script"
fi

cat <<EOF

Backups: ${BACKUP_DIR}

Next steps:
  1. Edit ${ENV_FILE} if needed.
  2. Add the stop key line to /root/.ssh/authorized_keys on Proxmox (printed above).
  3. Test: ${SCRIPT}
     Log:  ${SRC}/printguard-wake.log
     Stop: ${STOP_SCRIPT}   (log ${SRC}/printguard-stop.log)
  4. Klipper: FIRMWARE_RESTART
  5. Moonraker: restart it to load the update-manager entry
     (with off_when_shutdown the printer powers off).
EOF
