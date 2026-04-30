#!/usr/bin/env bash
# glpi-start.sh — Start the GLPI pod and enable the systemd unit
# Usage: sudo bash scripts/glpi-start.sh
set -euo pipefail

SYSTEMD_UNIT="glpi-pod.service"
POD_NAME="glpi-pod"

log()  { echo "  [INFO]  $*"; }
fail() { echo "  [ERROR] $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || fail "Run as root (use sudo)."

# Enable and start the systemd unit
log "Enabling and starting ${SYSTEMD_UNIT}..."
systemctl enable "${SYSTEMD_UNIT}"
systemctl start  "${SYSTEMD_UNIT}"

# Wait briefly and show status
sleep 3

if systemctl is-active --quiet "${SYSTEMD_UNIT}"; then
    log "${SYSTEMD_UNIT} is running."
else
    fail "${SYSTEMD_UNIT} failed to start. Check: journalctl -u ${SYSTEMD_UNIT} -n 50"
fi

echo ""
log "Pod status:"
podman pod ps

echo ""
log "Container status:"
podman ps --pod --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"
