#!/usr/bin/env bash
# =============================================================================
# GLPI 10.0.x — Production Deployment
# Target : RHEL 9.x + Podman + podman-compose + systemd
# VM     : 192.168.10.31  |  Accessible from 192.168.8.x via router
#
# Stack layout:
#   glpi-db    — MariaDB 10.11          (via podman-compose)
#   glpi-app   — docker.io/glpi/glpi    (via podman-compose)
#   glpi-httpd — httpd:2.4 TLS proxy   (via podman run in glpi-start.sh)
#
# Files managed (all written to DEPLOY_BASE = script directory):
#   compose.yml
#   secrets/db.env        — MariaDB credentials (mode 400)
#   secrets/app.env       — App DB connection   (mode 400)
#   httpd-conf/httpd.conf
#   httpd-conf/glpi.conf
#   tls/<hostname>.crt / .key
#
# Usage:
#   sudo bash glpi.sh [--env FILE] [--skip-db] [--skip-packages]
#                     [--dry-run] [--force-configs]
#
# Idempotent: safe to re-run after any config change.
#
# KEY DESIGN DECISIONS:
#   - DEPLOY_BASE always = directory containing glpi.sh (no split-brain)
#   - glpi-httpd started via podman run in glpi-start.sh, NOT in compose.yml,
#     to avoid shell variable expansion failure in volume mount paths
#   - DB password generated as hex (no special chars) to prevent URL-encoding
#     in config_db.php by GLPI's db:install command
#   - config_db.php written on every boot by glpi-start.sh (idempotent)
#   - /var/glpi volume (glpi-data) persists config, files, sessions, cache
#   - GLPI_SKIP_AUTOINSTALL=true prevents entrypoint from re-running demo install
#   - glpi user shell set to /bin/bash (required for runuser -l to work)
#   - net.ipv4.ip_unprivileged_port_start=80 allows rootless binding of 80/443
#   - /run/user owned root:root (prevents systemd user-runtime-dir failure)
# =============================================================================

set -euo pipefail
IFS=$'\n\t'

# ── Colour helpers ────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'
info()    { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }
die()     { echo -e "${RED}[ERROR]${NC} $*" >&2; exit 1; }
ok()      { echo -e "  ${GREEN}[OK]${NC}    $*"; }
section() {
  echo -e "\n${CYAN}${BOLD}══════════════════════════════════════════════════${NC}"
  echo -e "${CYAN}${BOLD}  $*${NC}"
  echo -e "${CYAN}${BOLD}══════════════════════════════════════════════════${NC}"
}

# ── Argument parsing ──────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "$(realpath "$0")")" && pwd)"
ENV_FILE="${SCRIPT_DIR}/glpi.env"
SKIP_DB=0
SKIP_PACKAGES=0
DRY_RUN=0
FORCE_CONFIGS=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env)           ENV_FILE="$2"; shift 2 ;;
    --skip-db)       SKIP_DB=1; shift ;;
    --skip-packages) SKIP_PACKAGES=1; shift ;;
    --dry-run)       DRY_RUN=1; shift ;;
    --force-configs) FORCE_CONFIGS=1; shift ;;
    *) die "Unknown flag: $1\nUsage: sudo bash glpi.sh [--env FILE] [--skip-db] [--skip-packages] [--dry-run] [--force-configs]" ;;
  esac
done

[[ $EUID -eq 0 ]] || die "Run as root: sudo bash $0"
[[ -f "${ENV_FILE}" ]] || die "Environment file not found: ${ENV_FILE}"

# ── Detect operator account ───────────────────────────────────────────────────
_resolve_operator() {
  local candidate="${SUDO_USER:-}"
  if [[ -z "${candidate}" || "${candidate}" == "root" ]]; then
    local loginuid
    loginuid="$(cat /proc/self/loginuid 2>/dev/null || echo '')"
    if [[ -n "${loginuid}" && "${loginuid}" != "4294967295" && "${loginuid}" != "0" ]]; then
      candidate="$(getent passwd "${loginuid}" | cut -d: -f1 2>/dev/null || echo '')"
    fi
  fi
  [[ -z "${candidate}" || "${candidate}" == "root" ]] && \
    candidate="$(logname 2>/dev/null || echo '')"
  echo "${candidate}"
}

OPERATOR_USER="$(_resolve_operator)"
[[ -z "${OPERATOR_USER}" || "${OPERATOR_USER}" == "root" ]] && \
  die "Could not determine operator account. Run as: sudo bash $0"

# ── Load environment ──────────────────────────────────────────────────────────
# shellcheck source=/dev/null
source "${ENV_FILE}"

# DEPLOY_BASE is always the script directory — overrides glpi.env value
DEPLOY_BASE="${SCRIPT_DIR}"
SECRETS_DIR="${DEPLOY_BASE}/secrets"
HTTPD_CONF_DIR="${DEPLOY_BASE}/httpd-conf"
TLS_DIR="${DEPLOY_BASE}/tls"
BACKUP_DIR="${DEPLOY_BASE}/backups"

[[ $DRY_RUN -eq 1 ]] && warn "DRY-RUN mode — no files written, no services started."

# ── Utilities ─────────────────────────────────────────────────────────────────
need_cmd() { command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"; }

write_if_differs() {
  local target="$1"
  local mode="${2:-644}"
  local tmp="${target}.tmp.$$"
  local old_umask
  old_umask=$(umask)

  if [[ $DRY_RUN -eq 1 ]]; then
    info "  [dry-run] would write: ${target}"
    cat > /dev/null
    return
  fi

  if [[ $FORCE_CONFIGS -eq 1 && -f "${target}" ]]; then
    rm -f "${target}"
    info "  [force-configs] removed stale: ${target}"
  fi

  umask 077
  mkdir -p "$(dirname "${target}")"
  cat > "${tmp}"
  umask "${old_umask}"
  chmod "${mode}" "${tmp}"
  if cmp -s "${target}" "${tmp}" 2>/dev/null; then
    rm -f "${tmp}"
  else
    mv -f "${tmp}" "${target}"
    info "  wrote: ${target}"
  fi
}

# Run podman/podman-compose as GLPI_USER with the correct socket
_glpi_uid() { id -u "${GLPI_USER}"; }

run_podman() {
  local uid; uid="$(_glpi_uid)"
  runuser -l "${GLPI_USER}" -s /bin/bash -c \
    "XDG_RUNTIME_DIR=/run/user/${uid} \
     DOCKER_HOST=unix:///run/user/${uid}/podman/podman.sock \
     /usr/bin/podman $(printf '%q ' "$@")"
}

run_compose() {
  local uid; uid="$(_glpi_uid)"
  runuser -l "${GLPI_USER}" -s /bin/bash -c \
    "cd ${DEPLOY_BASE} && \
     XDG_RUNTIME_DIR=/run/user/${uid} \
     DOCKER_HOST=unix:///run/user/${uid}/podman/podman.sock \
     /usr/bin/podman-compose -f ${DEPLOY_BASE}/compose.yml $(printf '%q ' "$@")"
}

ensure_podman_socket() {
  local uid; uid="$(_glpi_uid)"
  local sock="/run/user/${uid}/podman/podman.sock"

  info "Ensuring clean podman socket for ${GLPI_USER}..."
  pkill -u "${GLPI_USER}" -f "podman system service" 2>/dev/null && sleep 2 || true

  mkdir -p "/run/user/${uid}/podman"
  chown -R "${GLPI_USER}:${GLPI_USER}" "/run/user/${uid}"
  chmod 700 "/run/user/${uid}"

  runuser -l "${GLPI_USER}" -s /bin/bash -c \
    "XDG_RUNTIME_DIR=/run/user/${uid} \
     nohup podman system service --time=0 \
     unix:///run/user/${uid}/podman/podman.sock \
     >/tmp/podman-glpi.log 2>&1 &"

  local waited=0
  until [[ -S "${sock}" ]]; do
    [[ $waited -ge 30 ]] && die "Podman socket never appeared at ${sock}"
    sleep 1; (( waited++ ))
  done
  ok "Podman socket ready: ${sock}"
}

# ── Section 0: Preflight ──────────────────────────────────────────────────────
section "0. Preflight checks"

if ss -tlnp 2>/dev/null | grep -q ":${HTTPD_HTTPS_PORT}\\b"; then
  warn "Port ${HTTPD_HTTPS_PORT} already bound — tearing down..."
  if id "${GLPI_USER}" &>/dev/null; then
    ensure_podman_socket
    run_compose down 2>/dev/null || true
    run_podman rm -f glpi-httpd 2>/dev/null || true
    sleep 2
  fi
  ss -tlnp 2>/dev/null | grep -q ":${HTTPD_HTTPS_PORT}\\b" && \
    die "Port ${HTTPD_HTTPS_PORT} still in use. Run: fuser -k ${HTTPD_HTTPS_PORT}/tcp"
  ok "Port ${HTTPD_HTTPS_PORT} cleared."
else
  ok "Port ${HTTPD_HTTPS_PORT} is free."
fi

for _svc_host in "${IDM_IP}" "${MAIL_IP}" "${ZABBIX_IP}"; do
  _svc_name=""
  [[ "${_svc_host}" == "${IDM_IP}" ]]    && _svc_name="${IDM_HOST}"
  [[ "${_svc_host}" == "${MAIL_IP}" ]]   && _svc_name="${MAIL_HOST}"
  [[ "${_svc_host}" == "${ZABBIX_IP}" ]] && _svc_name="${ZABBIX_HOST}"
  ping -c1 -W2 "${_svc_host}" &>/dev/null && \
    ok "${_svc_name} (${_svc_host}) reachable." || \
    warn "Cannot reach ${_svc_name} (${_svc_host}) — integration will fail until routing is fixed."
done
unset _svc_host _svc_name

# ── Section 1: Packages ───────────────────────────────────────────────────────
section "1. Host packages"

if [[ $SKIP_PACKAGES -eq 1 ]]; then
  warn "--skip-packages: skipping dnf."
else
  [[ $DRY_RUN -eq 0 ]] && {
    dnf module enable -y container-tools 2>/dev/null || \
      warn "container-tools module enable failed."
    dnf update -y

    APPSTREAM_ENABLED="$(dnf repolist enabled 2>/dev/null | grep -c 'appstream' || echo 0)"
    [[ "${APPSTREAM_ENABLED}" -eq 0 ]] && \
      die "No AppStream repo enabled.\n  subscription-manager repos --enable rhel-9-for-x86_64-appstream-rpms"
    ok "AppStream repo enabled."
  }

  dnf_pkgs=(
    podman netavark aardvark-dns
    firewalld openssl
    jq curl nftables rsync
    policycoreutils-python-utils container-selinux
    checkpolicy policycoreutils setools-console
    acl psmisc iproute tzdata python3-pip
  )
  [[ $DRY_RUN -eq 0 ]] && dnf install -y "${dnf_pkgs[@]}"

  [[ "${ZABBIX_AGENT_ENABLE:-0}" == "1" ]] && {
    [[ $DRY_RUN -eq 0 ]] && dnf install -y zabbix-agent2 || \
      warn "zabbix-agent2 not in repos."
  }
fi

need_cmd podman
need_cmd firewall-cmd
need_cmd curl
need_cmd ss

# Ensure podman-compose is available
if ! command -v podman-compose >/dev/null 2>&1; then
  warn "podman-compose not found. Installing via pip..."
  [[ $DRY_RUN -eq 0 ]] && pip3 install podman-compose --quiet
  command -v podman-compose >/dev/null 2>&1 || \
    die "podman-compose still not found. Install: pip3 install podman-compose"
  # Copy to /usr/bin so it's in root's PATH too
  [[ $DRY_RUN -eq 0 ]] && cp -f "$(command -v podman-compose)" /usr/bin/podman-compose
fi
ok "podman-compose: $(podman-compose --version 2>/dev/null | head -1)"

[[ $DRY_RUN -eq 0 ]] && {
  systemctl enable --now firewalld
  command -v aardvark-dns >/dev/null 2>&1 && \
    ok "aardvark-dns available." || \
    warn "aardvark-dns not found. Try: dnf install -y aardvark-dns"
}

# ── Section 2: Kernel — unprivileged port binding ────────────────────────────
section "2. Kernel — allow rootless binding of ports 80/443"

[[ $DRY_RUN -eq 0 ]] && {
  CURRENT_VAL="$(sysctl -n net.ipv4.ip_unprivileged_port_start 2>/dev/null || echo 1024)"
  if [[ "${CURRENT_VAL}" -gt 80 ]]; then
    sysctl -w net.ipv4.ip_unprivileged_port_start=80
    grep -q "ip_unprivileged_port_start" /etc/sysctl.conf 2>/dev/null || \
      echo "net.ipv4.ip_unprivileged_port_start=80" >> /etc/sysctl.conf
    ok "net.ipv4.ip_unprivileged_port_start set to 80."
  else
    ok "net.ipv4.ip_unprivileged_port_start already <= 80 (${CURRENT_VAL})."
  fi
}

# ── Section 3: Service user ───────────────────────────────────────────────────
section "3. Service user: ${GLPI_USER} | Operator: ${OPERATOR_USER}"

[[ $DRY_RUN -eq 0 ]] && {
  if ! id "${GLPI_USER}" &>/dev/null; then
    useradd -r -d "${DEPLOY_BASE}" -s /bin/bash \
            -c "GLPI service account" "${GLPI_USER}" 2>/dev/null || true
    ok "Created user ${GLPI_USER}."
  else
    # Ensure shell is /bin/bash (required for runuser -l)
    usermod -s /bin/bash "${GLPI_USER}"
    ok "User ${GLPI_USER} exists (uid=$(id -u "${GLPI_USER}"))."
  fi

  # Operator in wheel
  groups "${OPERATOR_USER}" 2>/dev/null | grep -qw wheel || {
    usermod -aG wheel "${OPERATOR_USER}"
    ok "Added ${OPERATOR_USER} to wheel."
    warn "Log out and back in for wheel to take effect."
  }

  loginctl enable-linger "${GLPI_USER}"

  # Subuid/subgid
  grep -q "^${GLPI_USER}:" /etc/subuid 2>/dev/null || {
    usermod --add-subuids 100000-165535 --add-subgids 100000-165535 "${GLPI_USER}" 2>/dev/null || {
      echo "${GLPI_USER}:100000:65536" >> /etc/subuid
      echo "${GLPI_USER}:100000:65536" >> /etc/subgid
    }
    ok "Subuid/subgid allocated."
  }

  # Fix /run/user ownership — must be root:root or systemd user session fails
  chown root:root /run/user 2>/dev/null || true
  chmod 755 /run/user 2>/dev/null || true

  # DOCKER_HOST in glpi user's environment
  GLPI_UID_VAL="$(id -u "${GLPI_USER}")"
  GLPI_HOME="$(getent passwd "${GLPI_USER}" | cut -d: -f6)"
  mkdir -p "${GLPI_HOME}/.bashrc.d"
  cat > "${GLPI_HOME}/.bashrc.d/podman-socket.sh" <<SOCKEOF
# Auto-generated by glpi.sh
export XDG_RUNTIME_DIR=/run/user/${GLPI_UID_VAL}
export DOCKER_HOST=unix:///run/user/${GLPI_UID_VAL}/podman/podman.sock
SOCKEOF
  chown -R "${GLPI_USER}:${GLPI_USER}" "${GLPI_HOME}/.bashrc.d"

  BASHRC="${GLPI_HOME}/.bashrc"
  touch "${BASHRC}"
  grep -q "bashrc.d" "${BASHRC}" 2>/dev/null || \
    echo 'for _f in ~/.bashrc.d/*.sh; do [ -r "$_f" ] && . "$_f"; done' >> "${BASHRC}"
  chown "${GLPI_USER}:${GLPI_USER}" "${BASHRC}"

  # sudoers drop-in
  write_if_differs "/etc/sudoers.d/glpi-compose" 440 <<SUDOEOF
# Allow wheel members to operate the GLPI stack as the glpi service account.
# Generated by glpi.sh — do not edit manually.
Defaults:${OPERATOR_USER} env_keep += "XDG_RUNTIME_DIR DOCKER_HOST"
Defaults:${GLPI_USER} !requiretty
%wheel ALL=(${GLPI_USER}) NOPASSWD: /usr/bin/podman-compose
%wheel ALL=(${GLPI_USER}) NOPASSWD: /usr/bin/podman
%wheel ALL=(root) NOPASSWD: /sbin/runuser -l ${GLPI_USER} *
SUDOEOF
  visudo -cf /etc/sudoers.d/glpi-compose && \
    ok "sudoers drop-in written." || {
    warn "sudoers syntax check failed — removing."
    rm -f /etc/sudoers.d/glpi-compose
  }
}

# ── Section 4: Firewall ───────────────────────────────────────────────────────
section "4. Firewall"

[[ $DRY_RUN -eq 0 ]] && {
  for port in "${HTTPD_HTTP_PORT}/tcp" "${HTTPD_HTTPS_PORT}/tcp"; do
    firewall-cmd --query-port="${port}" -q 2>/dev/null || \
      firewall-cmd --permanent --add-port="${port}"
    ok "Firewall port open: ${port}"
  done
  firewall-cmd --reload
}
hostnamectl set-hostname "${GLPI_HOSTNAME}"

# ── Section 5: /etc/hosts ─────────────────────────────────────────────────────
section "5. /etc/hosts"

inject_host() {
  local ip="$1" host="$2"
  grep -qP "^\\s*${ip}\\s+.*\\b${host}\\b" /etc/hosts 2>/dev/null && \
    ok "${host} already in /etc/hosts." || {
    [[ $DRY_RUN -eq 0 ]] && echo "${ip}  ${host}" >> /etc/hosts
    ok "Injected: ${ip}  ${host}"
  }
}
inject_host "${MAIL_IP}"   "${MAIL_HOST}"
inject_host "${ZABBIX_IP}" "${ZABBIX_HOST}"
inject_host "${IDM_IP}"    "${IDM_HOST}"
inject_host "${GLPI_IP}"   "${GLPI_HOSTNAME}"

# ── Section 6: SELinux ────────────────────────────────────────────────────────
section "6. SELinux"

[[ $DRY_RUN -eq 0 ]] && {
  setsebool -P httpd_can_network_connect 1
  setsebool -P container_manage_cgroup   1 2>/dev/null || true
  setsebool -P nis_enabled               1 2>/dev/null || true

  FCONTEXT_PATTERN="${DEPLOY_BASE}(/.*)?" 
  semanage fcontext -a -t container_file_t "${FCONTEXT_PATTERN}" 2>/dev/null || \
    semanage fcontext -m -t container_file_t "${FCONTEXT_PATTERN}" 2>/dev/null || \
    chcon -Rt container_file_t "${DEPLOY_BASE}" 2>/dev/null || \
    warn "SELinux fcontext failed — check: ls -Z ${DEPLOY_BASE}"
  restorecon -Rv "${DEPLOY_BASE}" 2>/dev/null || true
}

write_if_differs "/tmp/${SELINUX_POLICY_NAME}.te" <<TEEOF
module ${SELINUX_POLICY_NAME} 1.0;

require {
    type container_t;
    type container_file_t;
    type http_port_t;
    type mysqld_port_t;
    class tcp_socket { name_bind name_connect };
    class file { read write create unlink getattr setattr open };
    class dir  { read write add_name remove_name search getattr };
}

allow container_t http_port_t:tcp_socket name_connect;
allow container_t mysqld_port_t:tcp_socket name_connect;
allow container_t container_file_t:file { read write create unlink getattr setattr open };
allow container_t container_file_t:dir  { read write add_name remove_name search getattr };
TEEOF

[[ $DRY_RUN -eq 0 ]] && {
  pushd /tmp >/dev/null
  checkmodule -M -m -o "${SELINUX_POLICY_NAME}.mod" "${SELINUX_POLICY_NAME}.te" 2>/dev/null && \
  semodule_package -o "${SELINUX_POLICY_NAME}.pp" -m "${SELINUX_POLICY_NAME}.mod" 2>/dev/null && \
  semodule -i "${SELINUX_POLICY_NAME}.pp" 2>/dev/null && \
    ok "SELinux policy '${SELINUX_POLICY_NAME}' loaded." || \
    warn "SELinux policy compile failed — run: audit2allow -a"
  popd >/dev/null
}

# ── Section 7: Directories and secrets ───────────────────────────────────────
section "7. Directories and secrets"

[[ $DRY_RUN -eq 0 ]] && {
  mkdir -p "${DEPLOY_BASE}"/{httpd-conf,secrets,tls,backups}
  chmod 750 "${DEPLOY_BASE}"
  chmod 700 "${SECRETS_DIR}"
}

gen_secret() {
  local file="$1" hint="${2:-}"
  if [[ ! -f "${file}" ]]; then
    # Always generate hex passwords — no special chars that get URL-encoded
    if [[ -n "${hint}" ]]; then
      echo -n "${hint}"
    else
      openssl rand -hex 32
    fi > "${file}"
    [[ $DRY_RUN -eq 0 ]] && chmod 400 "${file}"
    ok "Generated: ${file}"
  else
    ok "Exists:    ${file}"
  fi
}

[[ $DRY_RUN -eq 0 ]] && {
  gen_secret "${SECRETS_DIR}/db-root-password" "${DB_ROOT_PASSWORD_HINT:-}"
  gen_secret "${SECRETS_DIR}/db-password"      "${DB_PASSWORD_HINT:-}"
}

DB_ROOT_PW="$(cat "${SECRETS_DIR}/db-root-password" 2>/dev/null || echo 'placeholder')"
DB_PW="$(cat      "${SECRETS_DIR}/db-password"      2>/dev/null || echo 'placeholder')"

write_if_differs "${SECRETS_DIR}/db.env" 400 <<EOF
MARIADB_ROOT_PASSWORD=${DB_ROOT_PW}
MARIADB_DATABASE=${MARIADB_DATABASE}
MARIADB_USER=${MARIADB_USER}
MARIADB_PASSWORD=${DB_PW}
MARIADB_CHARACTER_SET_SERVER=utf8mb4
MARIADB_COLLATION_SERVER=utf8mb4_unicode_ci
EOF

write_if_differs "${SECRETS_DIR}/app.env" 400 <<EOF
MARIADB_HOST=glpi-db
MARIADB_PORT=3306
MARIADB_DATABASE=${MARIADB_DATABASE}
MARIADB_USER=${MARIADB_USER}
MARIADB_PASSWORD=${DB_PW}
GLPI_TIMEZONE=${GLPI_TZ}
GLPI_SKIP_AUTOINSTALL=true
EOF

[[ $DRY_RUN -eq 0 ]] && {
  chown -R "${GLPI_USER}:${GLPI_USER}" "${SECRETS_DIR}"
  chmod 700 "${SECRETS_DIR}"
  chmod 400 "${SECRETS_DIR}"/db-root-password \
            "${SECRETS_DIR}"/db-password \
            "${SECRETS_DIR}"/db.env \
            "${SECRETS_DIR}"/app.env 2>/dev/null || true
}

# ── Section 8: TLS Certificate ───────────────────────────────────────────────
section "8. TLS — self-signed certificate for ${GLPI_HOSTNAME}"

[[ $DRY_RUN -eq 0 ]] && mkdir -p "${TLS_DIR}"

TLS_CRT="${TLS_DIR}/${GLPI_HOSTNAME}.crt"
TLS_KEY="${TLS_DIR}/${GLPI_HOSTNAME}.key"

if [[ ! -f "${TLS_CRT}" ]]; then
  info "Generating self-signed TLS certificate..."
  [[ $DRY_RUN -eq 0 ]] && \
  openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
    -keyout "${TLS_KEY}" -out "${TLS_CRT}" \
    -subj   "/CN=${GLPI_HOSTNAME}" \
    -addext "subjectAltName=DNS:${GLPI_HOSTNAME},IP:${GLPI_IP}" 2>/dev/null
  [[ $DRY_RUN -eq 0 ]] && {
    chmod 400 "${TLS_KEY}"; chmod 444 "${TLS_CRT}"
    chown "${GLPI_USER}:${GLPI_USER}" "${TLS_KEY}" "${TLS_CRT}"
    chcon -Rt container_file_t "${TLS_DIR}" 2>/dev/null || true
  }
  ok "Certificate generated: ${TLS_CRT}"
else
  ok "TLS certificate already exists."
fi

# ── Section 9: Apache httpd config ───────────────────────────────────────────
section "9. Apache httpd config"

write_if_differs "${HTTPD_CONF_DIR}/httpd.conf" <<'HTTPDEOF'
ServerRoot "/usr/local/apache2"

LoadModule mpm_event_module modules/mod_mpm_event.so
LoadModule authn_file_module modules/mod_authn_file.so
LoadModule authn_core_module modules/mod_authn_core.so
LoadModule authz_host_module modules/mod_authz_host.so
LoadModule authz_groupfile_module modules/mod_authz_groupfile.so
LoadModule authz_user_module modules/mod_authz_user.so
LoadModule authz_core_module modules/mod_authz_core.so
LoadModule access_compat_module modules/mod_access_compat.so
LoadModule auth_basic_module modules/mod_auth_basic.so
LoadModule reqtimeout_module modules/mod_reqtimeout.so
LoadModule filter_module modules/mod_filter.so
LoadModule mime_module modules/mod_mime.so
LoadModule log_config_module modules/mod_log_config.so
LoadModule env_module modules/mod_env.so
LoadModule headers_module modules/mod_headers.so
LoadModule setenvif_module modules/mod_setenvif.so
LoadModule version_module modules/mod_version.so
LoadModule proxy_module modules/mod_proxy.so
LoadModule proxy_http_module modules/mod_proxy_http.so
LoadModule ssl_module modules/mod_ssl.so
LoadModule unixd_module modules/mod_unixd.so
LoadModule status_module modules/mod_status.so
LoadModule autoindex_module modules/mod_autoindex.so
LoadModule dir_module modules/mod_dir.so
LoadModule alias_module modules/mod_alias.so
LoadModule rewrite_module modules/mod_rewrite.so
LoadModule socache_shmcb_module modules/mod_socache_shmcb.so
LoadModule request_module modules/mod_request.so

ServerAdmin webmaster@localhost
ServerTokens Prod
ServerSignature Off
Listen 80
Listen 443
User daemon
Group daemon
TypesConfig conf/mime.types
AddType application/x-compress .Z
AddType application/x-gzip .gz .tgz
ErrorLog /proc/self/fd/2
LogLevel warn
LogFormat "%h %l %u %t \"%r\" %>s %b \"%{Referer}i\" \"%{User-Agent}i\"" combined
CustomLog /proc/self/fd/1 combined
Include conf/extra/glpi.conf
HTTPDEOF

write_if_differs "${HTTPD_CONF_DIR}/glpi.conf" <<GLPICONF
<VirtualHost *:80>
    ServerName ${GLPI_HOSTNAME}
    ServerAlias ${GLPI_IP}
    RewriteEngine On
    RewriteRule ^/?(.*)$ https://%{SERVER_NAME}:${HTTPD_HTTPS_PORT}/\$1 [R=301,L]
</VirtualHost>

<VirtualHost *:443>
    ServerName ${GLPI_HOSTNAME}
    ServerAlias ${GLPI_IP}

    SSLEngine on
    SSLProtocol             all -SSLv3 -TLSv1 -TLSv1.1
    SSLCipherSuite          ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:!aNULL:!MD5
    SSLHonorCipherOrder     off
    SSLSessionTickets       off
    SSLCertificateFile      /usr/local/apache2/conf/tls/server.crt
    SSLCertificateKeyFile   /usr/local/apache2/conf/tls/server.key

    Header always set Strict-Transport-Security "max-age=63072000; includeSubDomains; preload"
    Header always set X-Frame-Options "SAMEORIGIN"
    Header always set X-Content-Type-Options "nosniff"
    Header always set Referrer-Policy "strict-origin-when-cross-origin"
    Header always set X-XSS-Protection "1; mode=block"

    LimitRequestBody 20971520
    ProxyPreserveHost On
    ProxyRequests Off
    <Proxy *>
        Require all granted
    </Proxy>
    RequestHeader set X-Forwarded-Proto "https"
    RequestHeader set X-Forwarded-Port  "${HTTPD_HTTPS_PORT}"
    ProxyPass        / http://glpi-app:80/
    ProxyPassReverse / http://glpi-app:80/
    ProxyTimeout 300
    Timeout      300
    ErrorLog  /proc/self/fd/2
    CustomLog /proc/self/fd/1 combined
</VirtualHost>
GLPICONF

[[ $DRY_RUN -eq 0 ]] && {
  chown -R "${GLPI_USER}:${GLPI_USER}" "${HTTPD_CONF_DIR}"
  chcon -Rt container_file_t "${HTTPD_CONF_DIR}" 2>/dev/null || true
}
ok "Apache httpd config written."

# ── Section 10: compose.yml ───────────────────────────────────────────────────
section "10. compose.yml"

write_if_differs "${DEPLOY_BASE}/compose.yml" <<COMPOSEEOF
name: glpi

networks:
  glpi-net:
    driver: bridge

volumes:
  glpi-mariadb:
  glpi-data:
  glpi-log:

services:

  glpi-db:
    image: ${IMG_MARIADB}
    container_name: glpi-db
    restart: always
    networks:
      - glpi-net
    env_file:
      - secrets/db.env
    volumes:
      - glpi-mariadb:/var/lib/mysql:z
    healthcheck:
      test: ["CMD", "healthcheck.sh", "--connect", "--innodb_initialized"]
      interval: 10s
      timeout: 5s
      retries: 10
      start_period: 30s

  glpi-app:
    image: ${IMG_GLPI}
    container_name: glpi-app
    restart: always
    networks:
      - glpi-net
    depends_on:
      glpi-db:
        condition: service_healthy
    env_file:
      - secrets/app.env
    extra_hosts:
      - "${MAIL_HOST}:${MAIL_IP}"
      - "${ZABBIX_HOST}:${ZABBIX_IP}"
      - "${IDM_HOST}:${IDM_IP}"
    volumes:
      - glpi-data:/var/glpi:z
      - glpi-log:/var/log/glpi:z
    expose:
      - "80"
    healthcheck:
      test: ["CMD", "curl", "-sf", "http://127.0.0.1:80/"]
      interval: 15s
      timeout: 5s
      retries: 10
      start_period: 120s
COMPOSEEOF

[[ $DRY_RUN -eq 0 ]] && {
  chown "${GLPI_USER}:${GLPI_USER}" "${DEPLOY_BASE}/compose.yml"
  chcon -t container_file_t "${DEPLOY_BASE}/compose.yml" 2>/dev/null || true
}
ok "compose.yml written."

# ── Section 11: Install glpi-start.sh and glpi-stop.sh ───────────────────────
section "11. Installing glpi-start.sh and glpi-stop.sh"

# Copy startup scripts if they exist alongside glpi.sh
for _script in glpi-start.sh glpi-stop.sh; do
  if [[ -f "${SCRIPT_DIR}/${_script}" ]]; then
    [[ $DRY_RUN -eq 0 ]] && {
      cp -f "${SCRIPT_DIR}/${_script}" "/usr/local/bin/${_script}"
      chmod 755 "/usr/local/bin/${_script}"
    }
    ok "Installed /usr/local/bin/${_script}"
  else
    warn "${_script} not found in ${SCRIPT_DIR} — ensure it is present before first boot."
  fi
done
unset _script

# ── Section 12: systemd unit ──────────────────────────────────────────────────
section "12. systemd unit — glpi-stack.service"

write_if_differs "/etc/systemd/system/glpi-stack.service" <<SVCEOF
[Unit]
Description=GLPI Podman Stack
Documentation=file://${DEPLOY_BASE}/compose.yml
After=network-online.target firewalld.service systemd-user-sessions.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/glpi-start.sh
ExecStop=/usr/local/bin/glpi-stop.sh
TimeoutStartSec=600
TimeoutStopSec=120
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
SVCEOF

[[ $DRY_RUN -eq 0 ]] && {
  systemctl daemon-reload
  systemctl enable glpi-stack.service
  ok "glpi-stack.service enabled."
}

# ── Section 13: DB backup timer ───────────────────────────────────────────────
section "13. DB backup timer"

write_if_differs "/usr/local/bin/glpi-backup.sh" 755 <<BACKUPEOF
#!/usr/bin/env bash
set -euo pipefail
BACKUP_DIR="${BACKUP_DIR}"
RETENTION="${BACKUP_RETENTION_DAYS}"
DB_PW="\$(cat ${SECRETS_DIR}/db-password)"
STAMP="\$(date +%Y%m%d_%H%M%S)"
GLPI_UID="\$(id -u ${GLPI_USER})"
export XDG_RUNTIME_DIR="/run/user/\${GLPI_UID}"
export DOCKER_HOST="unix:///run/user/\${GLPI_UID}/podman/podman.sock"

DEST="\${BACKUP_DIR}/glpidb_\${STAMP}.sql.gz"
runuser -l "${GLPI_USER}" -s /bin/bash -c \
  "XDG_RUNTIME_DIR=\${XDG_RUNTIME_DIR} DOCKER_HOST=\${DOCKER_HOST} \
   podman exec glpi-db mysqldump \
     -uroot -p\"\${DB_PW}\" \
     --single-transaction --routines --triggers \
     ${MARIADB_DATABASE}" \
  | gzip > "\${DEST}"
chmod 600 "\${DEST}"; chown "${GLPI_USER}:${GLPI_USER}" "\${DEST}"

FILES_DEST="\${BACKUP_DIR}/glpi-files_\${STAMP}.tar.gz"
runuser -l "${GLPI_USER}" -s /bin/bash -c \
  "XDG_RUNTIME_DIR=\${XDG_RUNTIME_DIR} DOCKER_HOST=\${DOCKER_HOST} \
   podman exec glpi-app tar czf - -C /var/glpi ." \
  > "\${FILES_DEST}"
chmod 600 "\${FILES_DEST}"; chown "${GLPI_USER}:${GLPI_USER}" "\${FILES_DEST}"

find "\${BACKUP_DIR}" -name 'glpidb_*.sql.gz'     -mtime +"\${RETENTION}" -delete
find "\${BACKUP_DIR}" -name 'glpi-files_*.tar.gz' -mtime +"\${RETENTION}" -delete
echo "Backup complete: \${DEST}"
BACKUPEOF

write_if_differs "/etc/systemd/system/glpi-backup.service" <<BSVCEOF
[Unit]
Description=GLPI database and files backup
After=glpi-stack.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/glpi-backup.sh
StandardOutput=journal
StandardError=journal
BSVCEOF

write_if_differs "/etc/systemd/system/glpi-backup.timer" <<BTIMEREOF
[Unit]
Description=GLPI backup — daily at 02:00
Requires=glpi-backup.service

[Timer]
OnCalendar=${BACKUP_SCHEDULE}
RandomizedDelaySec=300
Persistent=true

[Install]
WantedBy=timers.target
BTIMEREOF

[[ $DRY_RUN -eq 0 ]] && {
  systemctl daemon-reload
  systemctl enable --now glpi-backup.timer
  ok "Backup timer enabled."
}

# ── Section 14: Start the stack ───────────────────────────────────────────────
section "14. Starting GLPI stack"

[[ $DRY_RUN -eq 0 ]] && {
  info "Starting glpi-stack.service..."
  systemctl start glpi-stack.service && \
    ok "glpi-stack.service started." || \
    die "glpi-stack.service failed. Check: journalctl -u glpi-stack.service"
}

# ── Section 15: Final health check ───────────────────────────────────────────
section "15. Final health check"

[[ $DRY_RUN -eq 0 ]] && {
  GLPI_UID_VAL="$(id -u "${GLPI_USER}")"

  for ctr in glpi-db glpi-app glpi-httpd; do
    waited=0
    while true; do
      status="$(runuser -l "${GLPI_USER}" -s /bin/bash -c \
        "XDG_RUNTIME_DIR=/run/user/${GLPI_UID_VAL} \
         DOCKER_HOST=unix:///run/user/${GLPI_UID_VAL}/podman/podman.sock \
         podman inspect ${ctr} --format '{{.State.Status}}' 2>/dev/null || echo none")"
      status="${status//[$'\t\r\n ']}"
      [[ "$status" == "running" ]] && { ok "${ctr}: running"; break; }
      [[ $waited -ge 120 ]] && { warn "${ctr} not running after 120s."; break; }
      sleep 3; (( waited += 3 ))
    done
  done

  info "Probing HTTPS..."
  waited=0; code="000"
  until [[ "$code" =~ ^(200|301|302)$ ]]; do
    code="$(curl -sk -o /dev/null -w "%{http_code}" \
      --max-time 5 "https://127.0.0.1:${HTTPD_HTTPS_PORT}/" 2>/dev/null || echo 000)"
    [[ "$code" =~ ^(200|301|302)$ ]] && break
    [[ $waited -ge 60 ]] && { warn "HTTPS returned ${code} after 60s."; break; }
    sleep 3; (( waited += 3 ))
  done
  ok "HTTPS responded ${code}."
}

# ── Section 16: Post-install notes ───────────────────────────────────────────
section "16. Post-install checklist"

cat <<NOTES

  ┌─────────────────────────────────────────────────────────────────────┐
  │  GLPI is up. Complete these steps:                                  │
  ├─────────────────────────────────────────────────────────────────────┤
  │                                                                     │
  │  ACCESS                                                             │
  │  ▸ https://${GLPI_HOSTNAME}/                                        │
  │                                                                     │
  │  DEFAULT CREDENTIALS (change immediately!):                         │
  │    glpi/glpi   tech/tech   normal/normal   post-only/postonly       │
  │                                                                     │
  │  SMTP: Setup > Notifications > Email followups                      │
  │    Host: ${SMTP_HOST}  Port: ${SMTP_PORT}  From: ${SMTP_FROM}      │
  │                                                                     │
  │  LDAP: Setup > Authentication > LDAP directories                    │
  │    Base DN: dc=ops,dc=io  Server: ${IDM_HOST}                       │
  │                                                                     │
  │  BACKUPS: ${BACKUP_DIR}                                             │
  │    Retention: ${BACKUP_RETENTION_DAYS} days                         │
  │    Check: systemctl list-timers glpi-backup.timer                   │
  │                                                                     │
  │  STACK MANAGEMENT:                                                  │
  │    sudo systemctl start glpi-stack.service                          │
  │    sudo systemctl stop glpi-stack.service                           │
  │    sudo journalctl -u glpi-stack.service -f                         │
  │                                                                     │
  │  RE-RUN AFTER CONFIG CHANGES:                                       │
  │    sudo bash glpi.sh --skip-packages --force-configs                │
  └─────────────────────────────────────────────────────────────────────┘

  URL: https://${GLPI_HOSTNAME}/
NOTES