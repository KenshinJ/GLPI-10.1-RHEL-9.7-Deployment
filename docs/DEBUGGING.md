# Debugging and Troubleshooting Guide

Diagnostic commands and procedures for every component of the GLPI stack.

---

## Table of Contents

1. [Quick Triage Checklist](#1-quick-triage-checklist)
2. [Service Status](#2-service-status)
3. [Log Inspection](#3-log-inspection)
4. [Health Check Verification](#4-health-check-verification)
5. [Database Connectivity Testing](#5-database-connectivity-testing)
6. [Container State Inspection](#6-container-state-inspection)
7. [Port and Firewall Verification](#7-port-and-firewall-verification)
8. [SELinux Troubleshooting](#8-selinux-troubleshooting)
9. [TLS Certificate Validation](#9-tls-certificate-validation)

---

## 1. Quick Triage Checklist

Run these commands first when something is broken:

```bash
# 1. Is the systemd unit running?
sudo systemctl status glpi-pod.service

# 2. Are all three containers up?
podman pod ps
podman ps --pod

# 3. Any obvious errors in the last 50 lines of the service journal?
journalctl -u glpi-pod.service -n 50 --no-pager

# 4. Are ports 80 and 443 listening?
ss -tlnp | grep -E ':80|:443'

# 5. Can you reach GLPI locally?
curl -k -I https://localhost/glpi
```

---

## 2. Service Status

### systemd unit

```bash
# Overall status
sudo systemctl status glpi-pod.service

# Follow live log output
journalctl -u glpi-pod.service -f

# Last 100 lines
journalctl -u glpi-pod.service -n 100 --no-pager

# Entries since a specific time
journalctl -u glpi-pod.service --since "2024-01-15 08:00:00" --no-pager
```

Expected healthy output from `systemctl status`:

```
● glpi-pod.service - GLPI Pod — MariaDB + GLPI App + Apache httpd
     Loaded: loaded (/etc/systemd/system/glpi-pod.service; enabled; preset: disabled)
     Active: active (running) since Mon 2024-01-15 08:00:00 UTC; 2h ago
```

### Backup timer

```bash
systemctl status glpi-backup.timer
systemctl list-timers glpi-backup.timer
```

---

## 3. Log Inspection

### MariaDB container logs

```bash
# Tail live
podman logs -f glpi-db

# Last 100 lines
podman logs --tail 100 glpi-db

# Timestamps
podman logs -t glpi-db 2>&1 | tail -50
```

**Common error patterns:**

| Log message | Cause | Fix |
|------------|-------|-----|
| `Access denied for user` | Wrong password in `glpi.env` | Check `MARIADB_PASSWORD` |
| `Table ... doesn't exist` | Schema not initialized | Run web installer |
| `Can't connect to MySQL server` | Container not started | Check `podman ps` |
| `InnoDB: Unable to lock ./ibdata1` | Dirty shutdown; data dir in use | `podman restart glpi-db` |

### GLPI application container logs

```bash
podman logs -f glpi-app
podman logs --tail 100 glpi-app
```

GLPI PHP logs are also written to the `glpi-app-logs` volume:

```bash
# Access log files directly from the volume
podman run --rm -v glpi-app-logs:/logs:ro busybox ls -la /logs
podman run --rm -v glpi-app-logs:/logs:ro busybox tail -f /logs/php-errors.log
```

Or exec into the container:

```bash
podman exec -it glpi-app tail -f /var/www/html/glpi/files/_log/php-errors.log
podman exec -it glpi-app tail -f /var/www/html/glpi/files/_log/cron.log
```

### Apache httpd container logs

```bash
podman logs -f glpi-httpd
podman logs --tail 200 glpi-httpd

# Inside container
podman exec -it glpi-httpd tail -f /usr/local/apache2/logs/glpi_error.log
podman exec -it glpi-httpd tail -f /usr/local/apache2/logs/glpi_access.log
```

**Common error patterns:**

| Log message | Cause | Fix |
|------------|-------|-----|
| `AH00558: httpd: Could not reliably determine the server's FQDN` | Missing `ServerName` | Set `GLPI_HOSTNAME` in `glpi.env` |
| `SSL_ERROR_RX_RECORD_TOO_LONG` | HTTP proxied to HTTPS backend | Check `ProxyPass` URL scheme |
| `Connection refused` to glpi-app | App container not running | `podman start glpi-app` |
| `certificate verify failed` | Self-signed cert, client not trusting CA | Add CA to trust store or use `-k` |

---

## 4. Health Check Verification

### Check health status of each container

```bash
podman inspect --format='{{.Name}}: {{.State.Health.Status}}' \
  glpi-db glpi-app glpi-httpd
```

Expected output:

```
/glpi-db: healthy
/glpi-app: healthy
/glpi-httpd: healthy
```

### Run a health check manually

```bash
podman healthcheck run glpi-db
podman healthcheck run glpi-app
podman healthcheck run glpi-httpd
```

Exit code `0` = healthy, non-zero = unhealthy.

### View health check history

```bash
podman inspect glpi-db | python3 -c "
import sys, json
data = json.load(sys.stdin)
for log in data[0]['State']['Health']['Log'][-5:]:
    print(log['Start'], log['ExitCode'], log['Output'][:200])
"
```

---

## 5. Database Connectivity Testing

### Connect from host via podman exec

```bash
# Source env file to get credentials
source /opt/glpi/glpi.env

# Test connection as GLPI user
podman exec -it glpi-db \
  mysql -u "${MARIADB_USER}" -p"${MARIADB_PASSWORD}" \
  -e "SELECT 1;" "${MARIADB_DATABASE}"
```

Expected output: `1`

### Connect as root

```bash
source /opt/glpi/glpi.env
podman exec -it glpi-db \
  mysql -u root -p"${MARIADB_ROOT_PASSWORD}" \
  -e "SHOW DATABASES;"
```

### Check database tables exist

```bash
source /opt/glpi/glpi.env
podman exec -it glpi-db \
  mysql -u "${MARIADB_USER}" -p"${MARIADB_PASSWORD}" "${MARIADB_DATABASE}" \
  -e "SHOW TABLES;" | head -20
```

If empty, the GLPI web installer has not been completed yet.

### Test connectivity from the app container

```bash
podman exec -it glpi-app \
  bash -c "mysql -h glpi-db -u glpi -pYourPassword glpi -e 'SELECT 1;'"
```

### Check active DB connections

```bash
source /opt/glpi/glpi.env
podman exec glpi-db \
  mysql -u root -p"${MARIADB_ROOT_PASSWORD}" \
  -e "SHOW PROCESSLIST;"
```

---

## 6. Container State Inspection

### Full container inspect

```bash
podman inspect glpi-db
podman inspect glpi-app
podman inspect glpi-httpd
```

Useful fields to check:

```bash
# State, exit code, started time
podman inspect --format='{{.State.Status}} ExitCode={{.State.ExitCode}} Started={{.State.StartedAt}}' glpi-db

# Environment variables (verify glpi.env was loaded)
podman inspect --format='{{range .Config.Env}}{{println .}}{{end}}' glpi-db | grep MARIADB

# Volume mounts
podman inspect --format='{{range .Mounts}}{{.Source}} → {{.Destination}}{{"\n"}}{{end}}' glpi-app

# Image used
podman inspect --format='{{.Image}}' glpi-app
```

### Check image versions

```bash
podman images | grep -E 'mariadb|diouxx/glpi|httpd'
```

### List all volumes and their sizes

```bash
podman volume ls
podman system df -v
```

### Enter a running container for manual inspection

```bash
# GLPI app shell
podman exec -it glpi-app /bin/bash

# MariaDB shell
podman exec -it glpi-db /bin/bash

# httpd shell
podman exec -it glpi-httpd /bin/bash
```

---

## 7. Port and Firewall Verification

### Check listening ports on host

```bash
ss -tlnp | grep -E ':(80|443)'
```

Expected:

```
LISTEN  0  128  0.0.0.0:80   0.0.0.0:*  users:(("conmon",pid=...))
LISTEN  0  128  0.0.0.0:443  0.0.0.0:*  users:(("conmon",pid=...))
```

### Verify firewalld allows the ports

```bash
sudo firewall-cmd --list-all
```

Check that `services:` includes `http` and `https`.

If missing:

```bash
sudo firewall-cmd --permanent --add-service=http
sudo firewall-cmd --permanent --add-service=https
sudo firewall-cmd --reload
```

### Test HTTP redirect

```bash
curl -v http://localhost/
# Expect: 301 Moved Permanently → https://...
```

### Test HTTPS endpoint

```bash
# Ignore cert errors (self-signed)
curl -vk https://localhost/glpi

# With CA bundle
curl -v --cacert /etc/pki/tls/glpi/ca-bundle.crt https://glpi.example.com/glpi
```

### Test from another host

```bash
curl -vk https://<host-ip>/glpi
```

---

## 8. SELinux Troubleshooting

### Check current SELinux mode

```bash
getenforce
# Expected: Enforcing
```

### Check required booleans are set

```bash
getsebool httpd_can_network_connect
getsebool httpd_can_network_connect_db
# Expected: httpd_can_network_connect --> on
```

If off, enable them:

```bash
sudo setsebool -P httpd_can_network_connect 1
sudo setsebool -P httpd_can_network_connect_db 1
```

### Search for AVC denials

```bash
# Recent denials
sudo ausearch -m avc -ts recent --no-pager

# Filter for httpd/container denials
sudo ausearch -m avc -ts today | grep -E 'httpd|container'

# Human-readable explanation
sudo audit2why < /var/log/audit/audit.log
```

### Generate a local policy to allow a denied action

```bash
# Capture denials and generate policy module
sudo ausearch -m avc -ts recent | audit2allow -M glpi-local
sudo semodule -i glpi-local.pp
```

> Use this only as a last resort. Prefer fixing the root cause (wrong file context, wrong boolean) over creating custom policies.

### Restore file contexts

```bash
sudo restorecon -Rv /opt/glpi
sudo restorecon -v /etc/pki/tls/glpi/glpi.crt
sudo restorecon -v /etc/pki/tls/glpi/glpi.key
```

### Check file contexts

```bash
ls -lZ /opt/glpi
ls -lZ /etc/pki/tls/glpi/
```

---

## 9. TLS Certificate Validation

### View certificate details

```bash
openssl x509 -in /etc/pki/tls/glpi/glpi.crt -text -noout | grep -E 'Subject:|DNS:|Not Before:|Not After'
```

### Check certificate expiry

```bash
openssl x509 -in /etc/pki/tls/glpi/glpi.crt -noout -enddate
```

### Verify private key matches certificate

```bash
# These two fingerprints must match
openssl x509 -noout -modulus -in /etc/pki/tls/glpi/glpi.crt | md5sum
openssl rsa  -noout -modulus -in /etc/pki/tls/glpi/glpi.key | md5sum
```

### Test the live TLS handshake

```bash
openssl s_client -connect localhost:443 -servername glpi.example.com </dev/null 2>&1 \
  | grep -E 'subject=|issuer=|verify|Cipher|Protocol'
```

### Test with curl and show full certificate chain

```bash
curl -v --cacert /etc/pki/tls/glpi/glpi.crt https://glpi.example.com/glpi 2>&1 \
  | grep -E 'SSL|certificate|expire|subject|issuer'
```

### Verify certificate is loaded in Apache

```bash
podman exec glpi-httpd \
  openssl s_client -connect localhost:443 </dev/null 2>&1 \
  | grep -E 'subject|issuer|Cipher'
```

### Check certificate permissions

```bash
ls -l /etc/pki/tls/glpi/
# glpi.crt should be 644 (world-readable)
# glpi.key should be 600 (root-only)
```

Fix permissions if wrong:

```bash
sudo chmod 644 /etc/pki/tls/glpi/glpi.crt
sudo chmod 600 /etc/pki/tls/glpi/glpi.key
sudo chown root:root /etc/pki/tls/glpi/glpi.key
```
