#!/usr/bin/env bash
#
# printguard_wake.sh
#
# Wakes the Proxmox host (Wake-on-LAN) and starts the PrintGuard LXC when
# Klipper starts (sistema_inicio_total). Returns immediately and works in the
# background so it never delays Klipper startup.
#
# No root and no systemd unit needed.

# Re-exec under bash when called as `sh printguard_wake.sh`.
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi

# Running it with sudo leaves root-owned files in the printer user's home.
if [[ ${EUID:-0} -eq 0 ]]; then
  echo "printguard-wake: run it as the printer user (e.g. pi), not with sudo" >&2
  exit 1
fi

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG="${PRINTGUARD_WAKE_CONFIG:-$SCRIPT_DIR/printguard-wake.env}"
LOG="${PRINTGUARD_WAKE_LOG:-$SCRIPT_DIR/printguard-wake.log}"

# --- detach: the macro must return at once ---------------------------------
if [[ "${1:-}" != "--background" ]]; then
  mkdir -p "$(dirname "$LOG")"
  nohup "$0" --background >>"$LOG" 2>&1 &
  exit 0
fi

log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

if [[ ! -f "$CONFIG" ]]; then
  log "ERROR: missing config $CONFIG"
  exit 1
fi

# shellcheck disable=SC1090
source "$CONFIG"

: "${PRINTGUARD_HEALTH:?PRINTGUARD_HEALTH is required}"
: "${PROXMOX_HOST:?PROXMOX_HOST is required}"
: "${PROXMOX_LXC:?PROXMOX_LXC is required}"
: "${PROXMOX_MAC:?PROXMOX_MAC is required}"

PROXMOX_USER="${PROXMOX_USER:-root}"
WOL_BROADCAST="${WOL_BROADCAST:-255.255.255.255}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/printguard_wake}"
SSH_FORCED_COMMAND="${SSH_FORCED_COMMAND:-0}"
WAIT_SECONDS="${WAIT_SECONDS:-180}"

health() { curl -fsS --max-time 3 "$PRINTGUARD_HEALTH" >/dev/null 2>&1; }
host_up() { ping -c1 -W1 "$PROXMOX_HOST" >/dev/null 2>&1; }

# One run at a time; wake and stop share the lock so they never overlap. A stop
# in progress is waited for: turning the printer on right after turning it off
# still ends with PrintGuard running.
exec 9>"${XDG_RUNTIME_DIR:-/tmp}/printguard-power.lock"
if command -v flock >/dev/null 2>&1 && ! flock -w "${LOCK_WAIT:-240}" 9; then
  log "another printguard action is already running; skipping"
  exit 0
fi

if health; then
  log "PrintGuard already responds; nothing to do"
  exit 0
fi

log "PrintGuard is down; target host $PROXMOX_HOST"

if ! host_up; then
  log "host is down; sending Wake-on-LAN to $PROXMOX_MAC via $WOL_BROADCAST"
  python3 - "$PROXMOX_MAC" "$WOL_BROADCAST" <<'PY'
import socket
import sys

mac = sys.argv[1].replace(":", "").replace("-", "").strip()
broadcast = sys.argv[2]
if len(mac) != 12:
    raise SystemExit("invalid MAC address")

payload = b"\xff" * 6 + bytes.fromhex(mac) * 16
for port in (9, 7):
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
    sock.sendto(payload, (broadcast, port))
    sock.close()
PY

  deadline=$((SECONDS + WAIT_SECONDS))
  while ! host_up; do
    if (( SECONDS >= deadline )); then
      log "ERROR: host did not come up within ${WAIT_SECONDS}s"
      exit 1
    fi
    sleep 3
  done
  log "host responds again"
fi

# Start the LXC if it is not running. onboot=1 should normally do this, but
# this also covers a host that was already up with the LXC stopped.
if command -v ssh >/dev/null 2>&1; then
  if [[ "${SSH_FORCED_COMMAND}" == "1" ]]; then
    # The key is restricted on Proxmox with a forced command. Sending no command
    # is required: OpenSSH ignores whatever the client asks for anyway.
    ssh -n -T -i "$SSH_KEY" \
        -o BatchMode=yes \
        -o ConnectTimeout=5 \
        -o StrictHostKeyChecking=accept-new \
        "$PROXMOX_USER@$PROXMOX_HOST" \
        >>"$LOG" 2>&1 || log "WARN: forced command failed for LXC $PROXMOX_LXC"
  else
    ssh -n -T -i "$SSH_KEY" \
        -o BatchMode=yes \
        -o ConnectTimeout=5 \
        -o StrictHostKeyChecking=accept-new \
        "$PROXMOX_USER@$PROXMOX_HOST" \
        "pct status $PROXMOX_LXC | grep -q running || pct start $PROXMOX_LXC" \
        >>"$LOG" 2>&1 || log "WARN: could not start LXC $PROXMOX_LXC over SSH"
  fi
else
  log "WARN: ssh not found; cannot start the LXC explicitly"
fi

deadline=$((SECONDS + WAIT_SECONDS))
while ! health; do
  if (( SECONDS >= deadline )); then
    log "ERROR: PrintGuard did not answer within ${WAIT_SECONDS}s"
    exit 1
  fi
  sleep 3
done

log "PrintGuard is ready"
exit 0
