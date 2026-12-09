#!/usr/bin/env bash
#
# printguard_stop.sh
#
# Stops the PrintGuard LXC when the printer is powered off (POWER_OFF_SAFE).
# It is the counterpart of printguard_wake.sh.
#
# Modes:
#   (no args)  detach and return at once, for manual use.
#   --wait     run in the foreground until PrintGuard is down (or the wait
#              expires). Klipper must use this: the process lives in the
#              klipper.service cgroup, and M81 stops that service, so a
#              detached child would be killed before the LXC finishes shutting
#              down.
#
# It is best-effort: every failure path exits 0 so that M81 always runs and the
# printer is never left on because PrintGuard could not be stopped. Problems go
# to printguard-stop.log.
#
# No root and no systemd unit needed. The SSH key must be restricted on Proxmox
# to `pct shutdown <vmid> --timeout 30` (see README).

# Re-exec under bash when called as `sh printguard_stop.sh`.
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi

# Running it with sudo leaves root-owned files in the printer user's home.
if [[ ${EUID:-0} -eq 0 ]]; then
  echo "printguard-stop: run it as the printer user (e.g. pi), not with sudo" >&2
  exit 1
fi

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG="${PRINTGUARD_STOP_CONFIG:-${PRINTGUARD_WAKE_CONFIG:-$SCRIPT_DIR/printguard-wake.env}}"
LOG="${PRINTGUARD_STOP_LOG:-$SCRIPT_DIR/printguard-stop.log}"

# --- detach unless the caller wants to wait --------------------------------
case "${1:-}" in
  --wait|--background) shift ;;
  *)
    mkdir -p "$(dirname "$LOG")"
    nohup "$0" --wait "$@" >>"$LOG" 2>&1 &
    exit 0
    ;;
esac
exec >>"$LOG" 2>&1

log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

if [[ ! -f "$CONFIG" ]]; then
  log "ERROR: missing config $CONFIG"
  exit 0
fi

# shellcheck disable=SC1090
source "$CONFIG"

: "${PRINTGUARD_HEALTH:?PRINTGUARD_HEALTH is required}"
: "${PROXMOX_HOST:?PROXMOX_HOST is required}"
: "${PROXMOX_LXC:?PROXMOX_LXC is required}"

PROXMOX_USER="${PROXMOX_USER:-root}"
SSH_STOP_KEY="${SSH_STOP_KEY:-$HOME/.ssh/printguard_sleep}"
SSH_STOP_FORCED_COMMAND="${SSH_STOP_FORCED_COMMAND:-1}"
STOP_WAIT_SECONDS="${STOP_WAIT_SECONDS:-90}"
MOONRAKER_PRINT_STATS="${MOONRAKER_PRINT_STATS:-http://127.0.0.1:7125/printer/objects/query?print_stats}"

health() { curl -fsS --max-time 3 "$PRINTGUARD_HEALTH" >/dev/null 2>&1; }
host_up() { ping -c1 -W1 "$PROXMOX_HOST" >/dev/null 2>&1; }
printer_state() {
  curl -fsS --max-time 3 "$MOONRAKER_PRINT_STATS" 2>/dev/null \
    | python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["status"]["print_stats"].get("state",""))' 2>/dev/null
}

# Same lock as the wake script: wake and stop never run at the same time. If a
# wake is in progress the stop waits for it, so turning the printer off while
# PrintGuard is starting still ends with the LXC down.
exec 9>"${XDG_RUNTIME_DIR:-/tmp}/printguard-power.lock"
if command -v flock >/dev/null 2>&1 && ! flock -w "${LOCK_WAIT:-240}" 9; then
  log "another printguard action is already running; skipping"
  exit 0
fi

# Never stop PrintGuard while it is watching a live print. `M81` sets the relay
# off only after POWER_OFF_SAFE has checked this, but the script can also be
# run by hand: FORCE=1 overrides the check.
if [[ "${FORCE:-0}" != "1" ]]; then
  state="$(printer_state)"
  case "$state" in
    printing|paused)
      log "printer is $state; not stopping PrintGuard"
      exit 0
      ;;
    "") log "WARN: printer state unknown; continuing" ;;
    *) log "printer state: $state" ;;
  esac
fi

if ! host_up; then
  log "Proxmox host $PROXMOX_HOST is down; nothing to do"
  exit 0
fi

if health; then
  log "PrintGuard is up; requesting shutdown of LXC $PROXMOX_LXC on $PROXMOX_HOST"
else
  log "PrintGuard does not answer; requesting shutdown of LXC $PROXMOX_LXC anyway"
fi

if [[ ! -f "$SSH_STOP_KEY" ]]; then
  log "ERROR: missing SSH key $SSH_STOP_KEY"
  exit 0
fi

if [[ "${SSH_STOP_FORCED_COMMAND}" == "1" ]]; then
  # The key is restricted on Proxmox with a forced command; sending no command
  # is required (OpenSSH ignores whatever the client asks for anyway).
  ssh -n -T -i "$SSH_STOP_KEY" \
      -o BatchMode=yes \
      -o ConnectTimeout=5 \
      -o StrictHostKeyChecking=accept-new \
      "$PROXMOX_USER@$PROXMOX_HOST" \
      >>"$LOG" 2>&1
else
  ssh -n -T -i "$SSH_STOP_KEY" \
      -o BatchMode=yes \
      -o ConnectTimeout=5 \
      -o StrictHostKeyChecking=accept-new \
      "$PROXMOX_USER@$PROXMOX_HOST" \
      "pct shutdown $PROXMOX_LXC --timeout 30" \
      >>"$LOG" 2>&1
fi
rc=$?
if (( rc != 0 )); then
  # A stopped container also makes pct return non-zero; keep going and let the
  # health check below decide whether PrintGuard really went down.
  log "WARN: shutdown request returned $rc (key restriction or container already stopped)"
fi

deadline=$((SECONDS + STOP_WAIT_SECONDS))
while health; do
  if (( SECONDS >= deadline )); then
    log "ERROR: PrintGuard still answers after ${STOP_WAIT_SECONDS}s"
    exit 0
  fi
  sleep 3
done

log "PrintGuard is down"
exit 0
