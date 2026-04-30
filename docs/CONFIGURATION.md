# Configuration Reference

Complete reference for every configuration file in the GLPI deployment stack.

---

## Table of Contents

1. [glpi.env — Environment Variables](#1-glpienv--environment-variables)
2. [compose.yml — Service Definitions](#2-composeyml--service-definitions)
3. [Apache httpd Configuration](#3-apache-httpd-configuration)
4. [Systemd Unit Configuration](#4-systemd-unit-configuration)
5. [Backup Timer Setup](#5-backup-timer-setup)

---

## 1. glpi.env — Environment Variables

Location: `/opt/glpi/glpi.env` (mounted into containers at runtime)

Template: [`examples/glpi.env`](../examples/glpi.env)

### Database parameters

| Variable | Required | Default | Description |
|----------|----------|---------|-------------|
| `MARIADB_ROOT_PASSWORD` | Yes | — | Root password for MariaDB. Set a strong value; used only for admin tasks. |
| `MARIADB_DATABASE` | Yes | `glpi` | Name of the GLPI database. Created automatically on first start. |
| `MARIADB_USER` | Yes | `glpi` | Dedicated MariaDB user for GLPI. |
| `MARIADB_PASSWORD` | Yes | — | Password for `MARIADB_USER`. Used by the GLPI app to connect. |
| `MARIADB_HOST` | No | `glpi-db` | Hostname of the database container. Change only if using an external DB. |
| `MARIADB_PORT` | No | `3306` | Database port. Change only for non-standard setups. |

### GLPI application parameters

| Variable | Required | Default | Description |
|----------|----------|---------|-------------|
| `GLPI_HOSTNAME` | Yes | — | Fully qualified domain name (FQDN) of the GLPI server. Used in URLs and TLS cert verification. Example: `glpi.example.com` |
| `GLPI_VERSION` | No | `10.0.x` | GLPI Docker image tag to pull. Pin to a specific patch version for production. |
| `GLPI_TIMEZONE` | No | `UTC` | PHP timezone. Example: `America/New_York`, `Europe/Paris`. |
| `GLPI_LANG` | No | `en_GB` | Default GLPI interface language code. |

### TLS / certificate parameters

| Variable | Required | Default | Description |
|----------|----------|---------|-------------|
| `TLS_CERT` | Yes | — | Absolute path on the **host** to the TLS certificate file (PEM format). Mounted read-only into `glpi-httpd`. |
| `TLS_KEY` | Yes | — | Absolute path on the **host** to the TLS private key file (PEM format). Mounted read-only into `glpi-httpd`. |
| `TLS_CA_BUNDLE` | No | — | Path to intermediate CA bundle (PEM). Required for non-root CA chains. |

### Example glpi.env

```env
# Database
MARIADB_ROOT_PASSWORD=S3cur3R00tP@ss!
MARIADB_DATABASE=glpi
MARIADB_USER=glpi
MARIADB_PASSWORD=S3cur3Gl1P@ss!
MARIADB_HOST=glpi-db
MARIADB_PORT=3306

# Application
GLPI_HOSTNAME=glpi.corp.example.com
GLPI_VERSION=10.0.16
GLPI_TIMEZONE=America/Chicago
GLPI_LANG=en_GB

# TLS
TLS_CERT=/etc/pki/tls/glpi/glpi.crt
TLS_KEY=/etc/pki/tls/glpi/glpi.key
# TLS_CA_BUNDLE=/etc/pki/tls/glpi/ca-bundle.crt
```

---

## 2. compose.yml — Service Definitions

Location: `examples/compose.yml`

### glpi-db service

```yaml
glpi-db:
  image: docker.io/library/mariadb:10.11
  container_name: glpi-db
  restart: unless-stopped
  env_file: /opt/glpi/glpi.env
  volumes:
    - glpi-db-data:/var/lib/mysql
  healthcheck:
    test: ["CMD", "healthcheck.sh", "--connect", "--innodb_initialized"]
    interval: 10s
    timeout: 5s
    retries: 10
    start_period: 30s
```

**Key points:**
- `env_file` provides all `MARIADB_*` variables.
- `glpi-db-data` volume persists the database across container restarts.
- The healthcheck uses MariaDB's built-in `healthcheck.sh` script.
- Port 3306 is **not** published to the host.

### glpi-app service

```yaml
glpi-app:
  image: docker.io/diouxx/glpi:10.0.x
  container_name: glpi-app
  restart: unless-stopped
  env_file: /opt/glpi/glpi.env
  depends_on:
    glpi-db:
      condition: service_healthy
  volumes:
    - glpi-app-data:/var/www/html/glpi/files
    - glpi-app-plugins:/var/www/html/glpi/plugins
    - glpi-app-logs:/var/www/html/glpi/files/_log
  healthcheck:
    test: ["CMD", "curl", "-f", "http://localhost/glpi"]
    interval: 30s
    timeout: 10s
    retries: 5
    start_period: 60s
```

**Key points:**
- `depends_on` with `service_healthy` waits for the DB health check before starting.
- Uploaded files and plugin data persist across updates.
- PHP logs are available on the `glpi-app-logs` volume.

### glpi-httpd service

```yaml
glpi-httpd:
  image: docker.io/library/httpd:2.4
  container_name: glpi-httpd
  restart: unless-stopped
  depends_on:
    glpi-app:
      condition: service_started
  ports:
    - "80:80"
    - "443:443"
  volumes:
    - ./httpd-conf/glpi.conf:/usr/local/apache2/conf/extra/glpi.conf:ro
    - ./httpd-conf/ssl.conf:/usr/local/apache2/conf/extra/ssl.conf:ro
    - ${TLS_CERT}:/etc/ssl/glpi/glpi.crt:ro
    - ${TLS_KEY}:/etc/ssl/glpi/glpi.key:ro
  healthcheck:
    test: ["CMD", "curl", "-fk", "https://localhost/glpi"]
    interval: 30s
    timeout: 10s
    retries: 5
```

**Key points:**
- Only service that publishes ports to the host.
- Apache config files and TLS certificates are mounted read-only.
- `${TLS_CERT}` and `${TLS_KEY}` are expanded from `glpi.env`.

### Volumes block

```yaml
volumes:
  glpi-db-data:
  glpi-app-data:
  glpi-app-plugins:
  glpi-app-logs:
```

All four volumes are named (managed by Podman) and persist independently of container lifecycle.

---

## 3. Apache httpd Configuration

### glpi.conf — Virtual host

Location: `examples/httpd-conf/glpi.conf`

```apache
# Redirect HTTP to HTTPS
<VirtualHost *:80>
    ServerName ${GLPI_HOSTNAME}
    Redirect permanent / https://${GLPI_HOSTNAME}/
</VirtualHost>

# HTTPS reverse proxy to GLPI application
<VirtualHost *:443>
    ServerName ${GLPI_HOSTNAME}

    SSLEngine on
    SSLCertificateFile    /etc/ssl/glpi/glpi.crt
    SSLCertificateKeyFile /etc/ssl/glpi/glpi.key
    # SSLCACertificateFile /etc/ssl/glpi/ca-bundle.crt

    # Proxy configuration
    ProxyPreserveHost On
    ProxyPass        /glpi  http://glpi-app:80/glpi
    ProxyPassReverse /glpi  http://glpi-app:80/glpi

    # Security headers
    Header always set Strict-Transport-Security "max-age=31536000; includeSubDomains"
    Header always set X-Frame-Options "SAMEORIGIN"
    Header always set X-Content-Type-Options "nosniff"

    ErrorLog  /usr/local/apache2/logs/glpi_error.log
    CustomLog /usr/local/apache2/logs/glpi_access.log combined
</VirtualHost>
```

### ssl.conf — TLS settings

Location: `examples/httpd-conf/ssl.conf`

```apache
# Load SSL module (already loaded in httpd:2.4 image)
LoadModule ssl_module modules/mod_ssl.so
LoadModule socache_shmcb_module modules/mod_socache_shmcb.so

SSLSessionCache        shmcb:/usr/local/apache2/logs/ssl_scache(512000)
SSLSessionCacheTimeout 300

# Minimum TLS version — disable SSLv3, TLSv1.0, TLSv1.1
SSLProtocol           all -SSLv3 -TLSv1 -TLSv1.1
SSLCipherSuite        ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:\
                      ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305:\
                      ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256
SSLHonorCipherOrder   off
SSLCompression        off
SSLSessionTickets     off
```

**Key settings explained:**

| Directive | Value | Reason |
|-----------|-------|--------|
| `SSLProtocol` | `all -SSLv3 -TLSv1 -TLSv1.1` | Enforce TLS 1.2+ |
| `SSLHonorCipherOrder` | `off` | Let client pick preferred cipher |
| `SSLCompression` | `off` | Prevent CRIME attack |
| `SSLSessionTickets` | `off` | Prevent session ticket key reuse |

---

## 4. Systemd Unit Configuration

Location: `/etc/systemd/system/glpi-pod.service`

Generated by `scripts/glpi.sh` from `podman generate systemd`. Reference content:

```ini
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
ExecStartPre=/usr/bin/podman pod exists glpi-pod || \
  /usr/bin/podman-compose -f /opt/glpi/compose.yml up --no-start
ExecStart=/usr/bin/podman pod start glpi-pod
ExecStop=/usr/bin/podman pod stop -t 30 glpi-pod
ExecStopPost=/usr/bin/podman pod rm -f glpi-pod

[Install]
WantedBy=multi-user.target
```

**Key directives explained:**

| Directive | Description |
|-----------|-------------|
| `After=network-online.target` | Waits for network before starting |
| `RequiresMountsFor=/opt/glpi` | Ensures the data mount is available |
| `Restart=on-failure` | Automatically restarts on crash |
| `TimeoutStartSec=300` | Allows time for image pulls on first start |
| `ExecStartPre` | Creates the pod if it doesn't already exist |

### Managing the service

```bash
# Enable on boot and start now
sudo systemctl enable --now glpi-pod.service

# Stop the stack
sudo systemctl stop glpi-pod.service

# View service logs
journalctl -u glpi-pod.service -f

# Reload after editing the unit file
sudo systemctl daemon-reload
sudo systemctl restart glpi-pod.service
```

---

## 5. Backup Timer Setup

Two systemd units create automated database and volume backups.

### glpi-backup.service

Location: `/etc/systemd/system/glpi-backup.service`

```ini
[Unit]
Description=GLPI database and volume backup
Requires=glpi-pod.service
After=glpi-pod.service

[Service]
Type=oneshot
User=root
ExecStart=/usr/local/bin/glpi-backup.sh

[Install]
WantedBy=multi-user.target
```

### glpi-backup.timer

Location: `/etc/systemd/system/glpi-backup.timer`

```ini
[Unit]
Description=Run GLPI backup daily at 02:00

[Timer]
OnCalendar=*-*-* 02:00:00
Persistent=true

[Install]
WantedBy=timers.target
```

Enable the timer:

```bash
sudo systemctl enable --now glpi-backup.timer
```

Verify it is scheduled:

```bash
systemctl list-timers glpi-backup.timer
```

### Backup script (`/usr/local/bin/glpi-backup.sh`)

```bash
#!/usr/bin/env bash
set -euo pipefail

BACKUP_DIR=/opt/glpi/backups
RETENTION_DAYS=14
DATE=$(date +%Y-%m-%d)

mkdir -p "${BACKUP_DIR}"

# Database dump
podman exec glpi-db \
  mysqldump -u root -p"${MARIADB_ROOT_PASSWORD}" --all-databases \
  | gzip > "${BACKUP_DIR}/glpi-db-${DATE}.sql.gz"

# Application data volume
podman volume export glpi-app-data \
  | gzip > "${BACKUP_DIR}/glpi-app-data-${DATE}.tar.gz"

# Plugins volume
podman volume export glpi-app-plugins \
  | gzip > "${BACKUP_DIR}/glpi-app-plugins-${DATE}.tar.gz"

# Remove backups older than retention period
find "${BACKUP_DIR}" -type f -mtime +${RETENTION_DAYS} -delete

echo "Backup completed: ${DATE}"
```

> The script reads `MARIADB_ROOT_PASSWORD` from the environment. Source `glpi.env` before running manually:
> ```bash
> source /opt/glpi/glpi.env && sudo bash /usr/local/bin/glpi-backup.sh
> ```
