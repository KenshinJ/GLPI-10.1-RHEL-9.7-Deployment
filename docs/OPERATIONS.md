# Operations Runbook

Day-to-day management of the GLPI stack.

---

## Table of Contents

1. [Starting and Stopping the Stack](#1-starting-and-stopping-the-stack)
2. [Updating GLPI Version](#2-updating-glpi-version)
3. [Database Backup and Restoration](#3-database-backup-and-restoration)
4. [Log Rotation and Retention](#4-log-rotation-and-retention)
5. [Regular Maintenance Tasks](#5-regular-maintenance-tasks)

---

## 1. Starting and Stopping the Stack

### Start

```bash
sudo systemctl start glpi-pod.service
```

Verify all containers are running:

```bash
podman pod ps
podman ps --pod
```

### Stop

```bash
sudo systemctl stop glpi-pod.service
```

### Restart

```bash
sudo systemctl restart glpi-pod.service
```

Useful after changing `glpi.env` or updating configuration files.

### Enable on boot

```bash
sudo systemctl enable glpi-pod.service
```

### Disable on boot

```bash
sudo systemctl disable glpi-pod.service
```

### Start / stop individual containers (without stopping the pod)

```bash
# Stop only the app container (keeps DB running)
podman stop glpi-app

# Start it again
podman start glpi-app

# Restart only httpd
podman restart glpi-httpd
```

---

## 2. Updating GLPI Version

### 2.1 Review the GLPI changelog

Check the [GLPI GitHub releases](https://github.com/glpi-project/glpi/releases) for breaking changes, required PHP version, or database migration notes before upgrading.

### 2.2 Take a pre-upgrade backup

```bash
source /opt/glpi/glpi.env

# Database dump
podman exec glpi-db \
  mysqldump -u root -p"${MARIADB_ROOT_PASSWORD}" --all-databases \
  | gzip > /opt/glpi/backups/pre-upgrade-db-$(date +%F).sql.gz

# Volume snapshots
podman volume export glpi-app-data    | gzip > /opt/glpi/backups/pre-upgrade-app-data-$(date +%F).tar.gz
podman volume export glpi-app-plugins | gzip > /opt/glpi/backups/pre-upgrade-app-plugins-$(date +%F).tar.gz
```

### 2.3 Update the image tag

Edit `/opt/glpi/glpi.env` and set:

```env
GLPI_VERSION=10.0.17   # target version
```

### 2.4 Pull the new image

```bash
podman pull docker.io/diouxx/glpi:10.0.17
```

### 2.5 Stop the stack and recreate containers

```bash
sudo systemctl stop glpi-pod.service

podman-compose -f /opt/glpi/compose.yml down
podman-compose -f /opt/glpi/compose.yml up -d
```

Or run the deployment script again:

```bash
sudo bash scripts/glpi.sh
```

### 2.6 Run the GLPI database migration

After the containers start, open a browser and navigate to:

```
https://<GLPI_HOSTNAME>/glpi/front/update.php
```

Follow the migration wizard.

Or trigger via CLI:

```bash
podman exec glpi-app php /var/www/html/glpi/bin/console glpi:database:update
```

### 2.7 Verify the upgrade

```bash
# Check version shown in GLPI UI
curl -sk https://<GLPI_HOSTNAME>/glpi/ajax/getVersion.php

# Check container image
podman inspect --format='{{.Image}}' glpi-app
```

---

## 3. Database Backup and Restoration

### Manual database backup

```bash
source /opt/glpi/glpi.env

# Full dump of all databases
podman exec glpi-db \
  mysqldump -u root -p"${MARIADB_ROOT_PASSWORD}" --all-databases \
  | gzip > /opt/glpi/backups/glpi-db-$(date +%F-%H%M).sql.gz

# Dump only the GLPI database
podman exec glpi-db \
  mysqldump -u root -p"${MARIADB_ROOT_PASSWORD}" \
  --single-transaction --quick --lock-tables=false \
  "${MARIADB_DATABASE}" \
  | gzip > /opt/glpi/backups/glpi-db-only-$(date +%F-%H%M).sql.gz
```

### Restore database

> **Warning:** Restoring a database dump overwrites all current data. Stop the GLPI app before restoring.

```bash
source /opt/glpi/glpi.env

# Stop app and httpd, keep DB running
podman stop glpi-app glpi-httpd

# Restore from dump
zcat /opt/glpi/backups/glpi-db-2024-01-15.sql.gz \
  | podman exec -i glpi-db \
    mysql -u root -p"${MARIADB_ROOT_PASSWORD}"

# Start app and httpd again
podman start glpi-app glpi-httpd
```

### Restore application data volume

```bash
# Stop the app container
podman stop glpi-app

# Destroy and recreate the volume (clean restore)
podman volume rm glpi-app-data
podman volume create glpi-app-data

# Restore
zcat /opt/glpi/backups/glpi-app-data-2024-01-15.tar.gz \
  | podman run --rm -i \
    -v glpi-app-data:/restore \
    busybox tar -xz -C /restore

# Start the container
podman start glpi-app
```

---

## 4. Log Rotation and Retention

### Apache httpd log rotation

Create `/etc/logrotate.d/glpi-httpd`:

```
/opt/glpi/logs/access.log
/opt/glpi/logs/error.log {
    daily
    rotate 30
    compress
    delaycompress
    missingok
    notifempty
    sharedscripts
    postrotate
        podman exec glpi-httpd /bin/sh -c \
          'kill -USR1 $(cat /usr/local/apache2/logs/httpd.pid 2>/dev/null) 2>/dev/null || true'
    endscript
}
```

> Alternatively, mount a host directory into `glpi-httpd` for logs and rotate from the host directly.

### GLPI PHP log rotation

GLPI PHP logs live inside the `glpi-app-logs` volume. To rotate them, exec into the container or create a logrotate entry for the volume mount path.

Example if logs are bind-mounted to `/opt/glpi/logs/php/`:

```
/opt/glpi/logs/php/*.log {
    weekly
    rotate 8
    compress
    delaycompress
    missingok
    notifempty
}
```

Apply rotation manually:

```bash
sudo logrotate -f /etc/logrotate.d/glpi-httpd
```

### Container runtime log retention

Podman stores container stdout/stderr in the journal (or log driver). Limit journal size in `/etc/systemd/journald.conf`:

```ini
[Journal]
SystemMaxUse=2G
SystemKeepFree=1G
MaxRetentionSec=30day
```

Reload journald:

```bash
sudo systemctl restart systemd-journald
```

---

## 5. Regular Maintenance Tasks

### Weekly

```bash
# Rotate logs
sudo logrotate /etc/logrotate.d/glpi-httpd

# Check disk usage
df -h /opt/glpi
podman system df

# Review backup files
ls -lh /opt/glpi/backups/ | tail -20

# Check for stale/dead containers
podman ps -a | grep -v Up
```

### Monthly

```bash
# Pull latest patch images (review changelog first)
podman pull docker.io/library/mariadb:10.11
podman pull docker.io/library/httpd:2.4

# Check TLS certificate expiry (alert if < 60 days remaining)
openssl x509 -in /etc/pki/tls/glpi/glpi.crt -noout -enddate

# Run GLPI maintenance CLI task
podman exec glpi-app php /var/www/html/glpi/bin/console glpi:maintenance:enable
# ... perform tasks ...
podman exec glpi-app php /var/www/html/glpi/bin/console glpi:maintenance:disable

# Clean GLPI cache
podman exec glpi-app php /var/www/html/glpi/bin/console cache:clear

# Prune unused Podman images and build cache
podman image prune -f
```

### Quarterly

- Rotate the GLPI service account password in MariaDB and update `glpi.env`.
- Review and renew TLS certificates if expiry is within 90 days.
- Review LDAP service account password rotation policy.
- Audit GLPI user accounts and remove stale accounts.
- Test a backup restore on a non-production system.
- Review GLPI and MariaDB release notes for upcoming end-of-life dates.

### GLPI built-in maintenance commands

```bash
# List all available CLI commands
podman exec glpi-app php /var/www/html/glpi/bin/console list

# Check DB schema status
podman exec glpi-app php /var/www/html/glpi/bin/console glpi:database:check_schema_integrity

# Reset lost password
podman exec glpi-app php /var/www/html/glpi/bin/console glpi:user:change_active_user_passwords

# Clear compiled assets
podman exec glpi-app php /var/www/html/glpi/bin/console assets:precompile
```
