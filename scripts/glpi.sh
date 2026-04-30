#!/usr/bin/env bash
# glpi.sh — Main deployment script for GLPI on RHEL 9.7 with Podman + systemd
# Usage: sudo bash scripts/glpi.sh
set -euo pipefail

# ─── Configuration ────────────────────────────────────────────────────────────
GLPI_ENV_FILE="${GLPI_ENV_FILE:-/opt/glpi/glpi.env}"
COMPOSE_FILE="${COMPOSE_FILE:-/opt/glpi/compose.yml}"
SYSTEMD_UNIT="glpi-pod.service"
SYSTEMD_UNIT_FILE="/etc/systemd/system/${SYSTEMD_UNIT}"
POD_NAME="glpi-pod"
BACKUP_DIR="/opt/glpi/backups"

# ─── Helpers ──────────────────────────────────────────────────────────────────
log()  { echo "  [INFO]  $*"; }
warn() { echo "  [WARN]  $*" >&2; }
fail() { echo "  [ERROR] $*" >&2; exit 1; }

check_root() {
    [[ $EUID -eq 0 ]] || fail "This script must be run as root (use sudo)."
}

check_deps() {
    local missing=()
    for cmd in podman podman-compose systemctl firewall-cmd; do
        command -v "${cmd}" &>/dev/null || missing+=("${cmd}")
    done
    [[ ${#missing[@]} -eq 0 ]] || fail "Missing required commands: ${missing[*]}"
}

check_env_file() {
    [[ -f "${GLPI_ENV_FILE}" ]] || fail "Environment file not found: ${GLPI_ENV_FILE}
  Copy examples/glpi.env to ${GLPI_ENV_FILE} and fill in the required values."

    # Check required variables are set and non-empty
    local required_vars=(
        MARIADB_ROOT_PASSWORD
        MARIADB_DATABASE
        MARIADB_USER
        MARIADB_PASSWORD
        GLPI_HOSTNAME
        TLS_CERT
        TLS_KEY
    )

    # shellcheck source=/dev/null
    source "${GLPI_ENV_FILE}"

    for var in "${required_vars[@]}"; do
        [[ -n "${!var:-}" ]] || fail "Required variable '${var}' is not set in ${GLPI_ENV_FILE}"
    done

    [[ -f "${TLS_CERT}" ]] || fail "TLS_CERT file not found: ${TLS_CERT}"
    [[ -f "${TLS_KEY}"  ]] || fail "TLS_KEY file not found: ${TLS_KEY}"
}

check_compose_file() {
    [[ -f "${COMPOSE_FILE}" ]] || fail "Compose file not found: ${COMPOSE_FILE}
  Copy examples/compose.yml to ${COMPOSE_FILE}."
}

# ─── Firewall setup ───────────────────────────────────────────────────────────
setup_firewall() {
    log "Configuring firewall..."
    systemctl is-active firewalld &>/dev/null || systemctl start firewalld

    firewall-cmd --quiet --permanent --add-service=http  || true
    firewall-cmd --quiet --permanent --add-service=https || true
    firewall-cmd --quiet --reload
    log "Firewall: HTTP and HTTPS allowed."
}

# ─── SELinux setup ────────────────────────────────────────────────────────────
setup_selinux() {
    if command -v getenforce &>/dev/null && [[ "$(getenforce)" == "Enforcing" ]]; then
        log "Configuring SELinux booleans..."
        setsebool -P httpd_can_network_connect 1
        setsebool -P httpd_can_network_connect_db 1
        restorecon -Rq /opt/glpi 2>/dev/null || true
        log "SELinux booleans set."
    else
        warn "SELinux is not in Enforcing mode; skipping SELinux configuration."
    fi
}

# ─── Podman volumes ───────────────────────────────────────────────────────────
create_volumes() {
    log "Creating Podman volumes..."
    local volumes=(glpi-db-data glpi-app-data glpi-app-plugins glpi-app-logs)
    for vol in "${volumes[@]}"; do
        if ! podman volume inspect "${vol}" &>/dev/null; then
            podman volume create "${vol}"
            log "  Created volume: ${vol}"
        else
            log "  Volume already exists: ${vol}"
        fi
    done
}

# ─── Pull images ──────────────────────────────────────────────────────────────
pull_images() {
    log "Pulling container images..."
    # shellcheck source=/dev/null
    source "${GLPI_ENV_FILE}"
    local glpi_ver="${GLPI_VERSION:-10.0.16}"

    podman pull "docker.io/library/mariadb:10.11"
    podman pull "docker.io/diouxx/glpi:${glpi_ver}"
    podman pull "docker.io/library/httpd:2.4"
    log "Images pulled."
}

# ─── systemd unit ────────────────────────────────────────────────────────────
install_systemd_unit() {
    log "Installing systemd unit: ${SYSTEMD_UNIT}"
    cat > "${SYSTEMD_UNIT_FILE}" <<EOF
[Unit]
Description=GLPI Pod — MariaDB + GLPI App + Apache httpd
Wants=network-online.target
After=network-online.target
RequiresMountsFor=/opt/glpi

[Service]
Type=forking
Restart=on-failure
RestartSec=30s
TimeoutStartSec=300

Environment=PODMAN_SYSTEMD_UNIT=%n
ExecStartPre=/bin/bash -c 'podman pod exists "${POD_NAME}" || podman-compose -f "${COMPOSE_FILE}" up --no-start'
ExecStart=/usr/bin/podman pod start ${POD_NAME}
ExecStop=/usr/bin/podman pod stop -t 30 ${POD_NAME}
ExecStopPost=/usr/bin/podman pod rm -f ${POD_NAME}

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    log "systemd unit installed."
}

# ─── Start the stack ──────────────────────────────────────────────────────────
start_stack() {
    log "Starting GLPI pod via systemd..."
    systemctl enable --now "${SYSTEMD_UNIT}"

    # Wait up to 90 seconds for DB to become healthy
    log "Waiting for database to become healthy..."
    local retries=18
    local healthy=0
    for ((i=1; i<=retries; i++)); do
        if podman healthcheck run glpi-db &>/dev/null; then
            healthy=1
            break
        fi
        log "  Attempt ${i}/${retries}: database not yet healthy, waiting 5s..."
        sleep 5
    done

    if [[ $healthy -eq 0 ]]; then
        warn "Database health check did not pass within expected time."
        warn "Check logs with: podman logs glpi-db"
    else
        log "Database is healthy."
    fi
}

# ─── Create backup directory ──────────────────────────────────────────────────
setup_backup_dir() {
    mkdir -p "${BACKUP_DIR}"
    log "Backup directory: ${BACKUP_DIR}"
}

# ─── Summary ─────────────────────────────────────────────────────────────────
print_summary() {
    # shellcheck source=/dev/null
    source "${GLPI_ENV_FILE}"
    echo ""
    echo "  ╔══════════════════════════════════════════════════════════════╗"
    echo "  ║              GLPI Deployment Complete                        ║"
    echo "  ╚══════════════════════════════════════════════════════════════╝"
    echo ""
    echo "  GLPI URL  : https://${GLPI_HOSTNAME}/glpi"
    echo "  Env file  : ${GLPI_ENV_FILE}"
    echo "  Compose   : ${COMPOSE_FILE}"
    echo "  Unit      : ${SYSTEMD_UNIT_FILE}"
    echo "  Backups   : ${BACKUP_DIR}"
    echo ""
    echo "  Default credentials (change immediately after first login):"
    echo "    Administrator : glpi / glpi"
    echo "    Technical     : tech / tech"
    echo ""
    echo "  Status check:"
    echo "    sudo systemctl status ${SYSTEMD_UNIT}"
    echo "    podman pod ps"
    echo ""
}

# ─── Main ────────────────────────────────────────────────────────────────────
main() {
    echo ""
    echo "  GLPI 10.0.x — RHEL 9.7 Deployment Script"
    echo "  ─────────────────────────────────────────"
    echo ""

    check_root
    check_deps
    check_env_file
    check_compose_file
    setup_firewall
    setup_selinux
    create_volumes
    pull_images
    install_systemd_unit
    start_stack
    setup_backup_dir
    print_summary
}

main "$@"
