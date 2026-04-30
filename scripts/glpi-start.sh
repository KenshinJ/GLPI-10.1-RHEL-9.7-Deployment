#!/usr/bin/env bash
# =============================================================================
# glpi-start.sh — GLPI stack startup
# Called by glpi-stack.service on every boot.
#
# Boot sequence:
#   1. Fix /run/user ownership (prevents user-runtime-dir failure)
#   2. Start systemd user session for glpi (user@994.service)
#   3. Kill orphaned podman service processes
#   4. Start podman socket
#   5. Force remove zombie containers
#   6. Start glpi-db + glpi-app via podman-compose
#   7. Wait for glpi-db healthy
#   8. Wait for glpi-app healthy
#   9. Write config_db.php (run db:install only if tables missing)
#  10. Start glpi-httpd via podman run (hardcoded cert paths)
# =============================================================================
set -euo pipefail

GLPI_USER="glpi"
GLPI_UID="$(id -u ${GLPI_USER})"
DEPLOY_BASE="/glpi-deployment"
RUNTIME_DIR="/run/user/${GLPI_UID}"
SOCK="${RUNTIME_DIR}/podman/podman.sock"
SECRETS_DIR="${DEPLOY_BASE}/secrets"
TLS_CRT="${DEPLOY_BASE}/tls/glpi.ops.io.crt"
TLS_KEY="${DEPLOY_BASE}/tls/glpi.ops.io.key"
HTTPD_CONF="${DEPLOY_BASE}/httpd-conf"
COMPOSE_NET="glpi_glpi-net"

DB_PW="$(cat ${SECRETS_DIR}/db-password)"
DB_ROOT_PW="$(cat ${SECRETS_DIR}/db-root-password)"
MARIADB_USER="glpiuser"
MARIADB_DATABASE="glpidb"
GLPI_TZ="Asia/Manila"

log()  { echo "[$(date '+%H:%M:%S')] $*"; }
die()  { echo "[$(date '+%H:%M:%S')] ERROR: $*" >&2; exit 1; }

# Helper: run a command as glpi with the correct socket environment
as_glpi() {
  runuser -l "${GLPI_USER}" -s /bin/bash -c "
    XDG_RUNTIME_DIR=${RUNTIME_DIR}
    DOCKER_HOST=unix://${SOCK}
    export XDG_RUNTIME_DIR DOCKER_HOST
    $*
  "
}

# ── Step 1: Fix /run/user ownership ──────────────────────────────────────────
log "Fixing /run/user ownership..."
chown root:root /run/user
chmod 755 /run/user

# ── Step 2: Start systemd user session for glpi ──────────────────────────────
log "Starting systemd user session for ${GLPI_USER}..."
systemctl start "user@${GLPI_UID}.service" 2>/dev/null || true
sleep 2

# ── Step 3: Kill orphaned podman service processes ───────────────────────────
log "Killing orphaned podman service processes..."
pkill -u "${GLPI_USER}" -f "podman system service" 2>/dev/null || true
sleep 2

# ── Step 4: Start podman socket ──────────────────────────────────────────────
log "Starting podman socket..."
mkdir -p "${RUNTIME_DIR}/podman"
chown -R "${GLPI_USER}:${GLPI_USER}" "${RUNTIME_DIR}"
chmod 700 "${RUNTIME_DIR}"

runuser -l "${GLPI_USER}" -s /bin/bash -c "
  XDG_RUNTIME_DIR=${RUNTIME_DIR}
  export XDG_RUNTIME_DIR
  nohup podman system service --time=0 \
    unix://${SOCK} \
    >/tmp/podman-glpi.log 2>&1 &
"

waited=0
until [ -S "${SOCK}" ]; do
  [[ $waited -ge 30 ]] && die "Podman socket never appeared at ${SOCK}"
  sleep 1; (( waited++ ))
done
log "Podman socket ready."

# ── Step 5: Force remove zombie containers ───────────────────────────────────
log "Cleaning up zombie containers..."
as_glpi "podman rm -f glpi-httpd glpi-app glpi-db 2>/dev/null || true"
as_glpi "podman pod rm -f --all 2>/dev/null || true"
sleep 2

# ── Step 6: Start glpi-db + glpi-app via podman-compose ──────────────────────
log "Starting glpi-db and glpi-app..."
as_glpi "cd ${DEPLOY_BASE} && podman-compose -f ${DEPLOY_BASE}/compose.yml up -d"

# ── Step 7: Wait for glpi-db healthy ─────────────────────────────────────────
log "Waiting for glpi-db to be healthy..."
waited=0
while true; do
  status=$(as_glpi "podman inspect glpi-db --format '{{.State.Health.Status}}' 2>/dev/null || echo none")
  status="${status//[$'\t\r\n ']}"
  log "  glpi-db: ${status}"
  [[ "${status}" == "healthy" ]] && break
  [[ $waited -ge 300 ]] && die "glpi-db not healthy after 300s."
  sleep 5; (( waited += 5 ))
done
log "glpi-db is healthy."

# ── Step 8: Wait for glpi-app healthy ────────────────────────────────────────
log "Waiting for glpi-app to be healthy..."
waited=0
while true; do
  status=$(as_glpi "podman inspect glpi-app --format '{{.State.Health.Status}}' 2>/dev/null || echo none")
  status="${status//[$'\t\r\n ']}"
  log "  glpi-app: ${status}"
  [[ "${status}" == "healthy" ]] && break
  # If it exited, print logs and fail
  ctr_state=$(as_glpi "podman inspect glpi-app --format '{{.State.Status}}' 2>/dev/null || echo none")
  ctr_state="${ctr_state//[$'\t\r\n ']}"
  if [[ "${ctr_state}" == "exited" ]]; then
    as_glpi "podman logs --tail=20 glpi-app" || true
    die "glpi-app exited unexpectedly."
  fi
  [[ $waited -ge 300 ]] && die "glpi-app not healthy after 300s."
  sleep 5; (( waited += 5 ))
done
log "glpi-app is healthy."

# ── Step 9: Write config_db.php ──────────────────────────────────────────────
log "Writing config_db.php to /var/glpi/config/..."
cat > /tmp/config_db.php <<PHPEOF
<?php
class DB extends DBmysql {
   public \$dbhost = 'glpi-db:3306';
   public \$dbuser = '${MARIADB_USER}';
   public \$dbpassword = '${DB_PW}';
   public \$dbdefault = '${MARIADB_DATABASE}';
   public \$use_timezones = true;
   public \$use_utf8mb4 = true;
   public \$allow_myisam = false;
   public \$allow_datetime = false;
   public \$allow_signed_keys = false;
}
PHPEOF

as_glpi "podman cp /tmp/config_db.php glpi-app:/var/glpi/config/config_db.php"
log "config_db.php written."

# Run db:install only if tables are missing
TABLE_COUNT=$(as_glpi "podman exec glpi-db mysql \
  -u${MARIADB_USER} -p'${DB_PW}' ${MARIADB_DATABASE} \
  -e \"SELECT COUNT(*) FROM information_schema.tables \
      WHERE table_schema='${MARIADB_DATABASE}';\" \
  --skip-column-names 2>/dev/null || echo 0")
TABLE_COUNT="${TABLE_COUNT//[^0-9]/}"

if [[ "${TABLE_COUNT:-0}" -lt 100 ]]; then
  log "Running db:install (found ${TABLE_COUNT:-0} tables)..."
  as_glpi "podman exec glpi-app php /var/www/glpi/bin/console db:install \
    --db-host=glpi-db --db-port=3306 \
    --db-name=${MARIADB_DATABASE} \
    --db-user=${MARIADB_USER} \
    --db-password='${DB_PW}' \
    --no-interaction" || true

  # Timezone support
  as_glpi "podman exec glpi-db mysql -uroot -p'${DB_ROOT_PW}' \
    -e \"GRANT SELECT ON mysql.time_zone_name TO '${MARIADB_USER}'@'%'; \
        FLUSH PRIVILEGES;\"" 2>/dev/null || true
  as_glpi "podman exec glpi-db bash -c \
    \"mysql_tzinfo_to_sql /usr/share/zoneinfo | mysql -uroot -p'${DB_ROOT_PW}' mysql\"" \
    2>/dev/null || true
  as_glpi "podman exec glpi-app php /var/www/glpi/bin/console \
    glpi:config:set timezone '${GLPI_TZ}'" 2>/dev/null || true

  # Re-write config_db.php after db:install (it may have URL-encoded the password)
  as_glpi "podman cp /tmp/config_db.php glpi-app:/var/glpi/config/config_db.php"
  log "db:install complete."
else
  log "DB already initialized (${TABLE_COUNT} tables). Skipping db:install."
fi

# ── Step 10: Start glpi-httpd ─────────────────────────────────────────────────
log "Starting glpi-httpd..."
as_glpi "podman rm -f glpi-httpd 2>/dev/null || true"
as_glpi "podman run -d \
  --name glpi-httpd \
  --network ${COMPOSE_NET} \
  --restart no \
  -p 0.0.0.0:80:80 \
  -p 0.0.0.0:443:443 \
  -v ${HTTPD_CONF}/glpi.conf:/usr/local/apache2/conf/extra/glpi.conf:ro,z \
  -v ${HTTPD_CONF}/httpd.conf:/usr/local/apache2/conf/httpd.conf:ro,z \
  -v ${TLS_CRT}:/usr/local/apache2/conf/tls/server.crt:ro,z \
  -v ${TLS_KEY}:/usr/local/apache2/conf/tls/server.key:ro,z \
  docker.io/library/httpd:2.4"

# Verify httpd started cleanly
sleep 5
HTTPD_LOGS=$(as_glpi "podman logs --tail=5 glpi-httpd 2>&1" || true)
if echo "${HTTPD_LOGS}" | grep -q "Syntax error\|SSL.*error"; then
  echo "${HTTPD_LOGS}"
  die "glpi-httpd has config/SSL errors."
fi
log "glpi-httpd started."

log "══════════════════════════════════════════"
log "GLPI stack is up. https://glpi.ops.io/"
log "══════════════════════════════════════════"