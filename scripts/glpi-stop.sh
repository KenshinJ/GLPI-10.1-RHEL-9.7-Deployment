#!/usr/bin/env bash
# =============================================================================
# glpi-stop.sh — GLPI stack shutdown
# Called by glpi-stack.service on stop/reboot.
# =============================================================================
set -euo pipefail

GLPI_USER="glpi"
GLPI_UID="$(id -u ${GLPI_USER})"
DEPLOY_BASE="/glpi-deployment"
RUNTIME_DIR="/run/user/${GLPI_UID}"
SOCK="${RUNTIME_DIR}/podman/podman.sock"

log() { echo "[$(date '+%H:%M:%S')] $*"; }

as_glpi() {
  runuser -l "${GLPI_USER}" -s /bin/bash -c "
    XDG_RUNTIME_DIR=${RUNTIME_DIR}
    DOCKER_HOST=unix://${SOCK}
    export XDG_RUNTIME_DIR DOCKER_HOST
    $*
  " 2>/dev/null || true
}

log "Stopping GLPI stack..."

# Stop httpd first (reverse proxy, no data)
log "Stopping glpi-httpd..."
as_glpi "podman rm -f glpi-httpd"

# Stop app and db via compose
log "Stopping glpi-app and glpi-db..."
as_glpi "cd ${DEPLOY_BASE} && podman-compose -f ${DEPLOY_BASE}/compose.yml down"

# Kill podman socket
log "Stopping podman socket..."
pkill -u "${GLPI_USER}" -f "podman system service" 2>/dev/null || true

log "GLPI stack stopped."