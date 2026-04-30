#!/usr/bin/env bash
# glpi-stop.sh — Stop the GLPI pod (optionally disable the systemd unit)
# Usage:
#   sudo bash scripts/glpi-stop.sh          # stop only (unit stays enabled on boot)
#   sudo bash scripts/glpi-stop.sh --disable # stop and disable (won't start on boot)
set -euo pipefail

SYSTEMD_UNIT="glpi-pod.service"
DISABLE=false

log()  { echo "  [INFO]  $*"; }
fail() { echo "  [ERROR] $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || fail "Run as root (use sudo)."

# Parse flags
for arg in "$@"; do
    case "${arg}" in
        --disable) DISABLE=true ;;
        *) fail "Unknown argument: ${arg}" ;;
    esac
done

log "Stopping ${SYSTEMD_UNIT}..."
systemctl stop "${SYSTEMD_UNIT}"
log "${SYSTEMD_UNIT} stopped."

if [[ "${DISABLE}" == true ]]; then
    systemctl disable "${SYSTEMD_UNIT}"
    log "${SYSTEMD_UNIT} disabled (will not start on boot)."
fi

echo ""
log "Remaining containers:"
podman ps --all --format "table {{.Names}}\t{{.Status}}" | grep glpi || echo "  (none running)"
