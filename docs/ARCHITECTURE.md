# Architecture Overview

Design and layout of the GLPI container stack on RHEL 9.7.

---

## Table of Contents

1. [Container Stack Layout](#1-container-stack-layout)
2. [Network Topology and Communication Flow](#2-network-topology-and-communication-flow)
3. [Volume Mounts and Persistence Strategy](#3-volume-mounts-and-persistence-strategy)
4. [Service Dependencies and Health Checks](#4-service-dependencies-and-health-checks)
5. [SELinux Policies](#5-selinux-policies)
6. [Firewall Rules](#6-firewall-rules)

---

## 1. Container Stack Layout

All containers run in a single **Podman pod** named `glpi-pod`. A pod shares a network namespace, so containers communicate over `localhost` within the pod, and only selected ports are published to the host.

```
┌─────────────────────────────── glpi-pod ──────────────────────────────────┐
│                                                                            │
│  ┌──────────────────┐   ┌──────────────────┐   ┌──────────────────────┐  │
│  │    glpi-db        │   │    glpi-app       │   │    glpi-httpd        │  │
│  │  mariadb:10.11   │   │  diouxx/glpi      │   │  httpd:2.4           │  │
│  │                  │   │  10.0.x           │   │                      │  │
│  │  port: 3306      │   │  port: 80 (fpm)   │   │  port: 80  (→ host)  │  │
│  │  (internal only) │   │  (internal only)  │   │  port: 443 (→ host)  │  │
│  └──────────────────┘   └──────────────────┘   └──────────────────────┘  │
│           │                       │                        │               │
│           └───────────────────────┴────────────────────────┘               │
│                          shared pod network                                │
└────────────────────────────────────────────────────────────────────────────┘
```

### Container roles

| Container | Image | Internal port | Exposed host port | Role |
|-----------|-------|--------------|-------------------|------|
| `glpi-db` | `mariadb:10.11` | 3306 | — | Stores all GLPI data |
| `glpi-app` | `diouxx/glpi:10.0.x` | 80 | — | PHP-FPM / GLPI application |
| `glpi-httpd` | `httpd:2.4` | 80, 443 | 80, 443 | TLS termination, reverse proxy |

### Managed by systemd

The pod lifecycle is controlled by a single systemd unit:

```
/etc/systemd/system/glpi-pod.service
```

Starting/stopping this unit starts/stops all three containers in dependency order.

---

## 2. Network Topology and Communication Flow

### External request flow

```
Client browser
      │
      │ HTTPS :443
      ▼
┌─────────────────────────────────────────┐
│  RHEL 9.7 host — firewalld              │
│  (ports 80 and 443 allowed)             │
└─────────────────────────────────────────┘
      │
      │ published port 443
      ▼
┌─────────────────┐
│  glpi-httpd     │  Apache httpd
│  TLS termination│  Receives HTTPS, strips TLS
│  Reverse proxy  │  Forwards plain HTTP to glpi-app
└─────────────────┘
      │
      │ HTTP :80 (internal pod network)
      ▼
┌─────────────────┐
│  glpi-app       │  PHP-FPM / GLPI
│  Application    │  Handles PHP, queries DB
└─────────────────┘
      │
      │ MySQL :3306 (internal pod network)
      ▼
┌─────────────────┐
│  glpi-db        │  MariaDB
│  Database       │  Stores GLPI data
└─────────────────┘
```

### HTTP redirect flow

```
Client browser
      │
      │ HTTP :80
      ▼
glpi-httpd → 301 Redirect → https://<hostname>/glpi
```

### Internal DNS resolution

Within a Podman pod, containers reference each other by their container name. `glpi-app` connects to the database at hostname `glpi-db` on port `3306`. `glpi-httpd` proxies to `glpi-app` at `http://glpi-app:80`.

---

## 3. Volume Mounts and Persistence Strategy

All persistent data lives in named Podman volumes stored under the container runtime root (typically `/var/lib/containers/storage/volumes/` for rootful Podman).

### Volume summary

| Volume name | Mounted in | Path inside container | Contains |
|------------|-----------|----------------------|----------|
| `glpi-db-data` | `glpi-db` | `/var/lib/mysql` | MariaDB data files |
| `glpi-app-data` | `glpi-app` | `/var/www/html/glpi/files` | GLPI uploaded files, config |
| `glpi-app-plugins` | `glpi-app` | `/var/www/html/glpi/plugins` | Installed GLPI plugins |
| `glpi-app-logs` | `glpi-app` | `/var/www/html/glpi/files/_log` | GLPI PHP logs |

### Backup strategy

Named volumes are backed up with `podman volume export`:

```bash
podman volume export glpi-db-data   | gzip > /backup/glpi-db-data-$(date +%F).tar.gz
podman volume export glpi-app-data  | gzip > /backup/glpi-app-data-$(date +%F).tar.gz
```

Database dumps are taken separately via `mysqldump` (see [Operations](OPERATIONS.md#database-backup)).

---

## 4. Service Dependencies and Health Checks

### Startup order

systemd starts `glpi-pod.service`, which launches containers in this order:

```
glpi-db  ──(healthy)──▶  glpi-app  ──(running)──▶  glpi-httpd
```

`glpi-app` waits for `glpi-db` to pass its health check before starting, preventing connection errors on first boot.

### Health check — glpi-db

```yaml
healthcheck:
  test: ["CMD", "healthcheck.sh", "--connect", "--innodb_initialized"]
  interval: 10s
  timeout: 5s
  retries: 10
  start_period: 30s
```

Check with:

```bash
podman healthcheck run glpi-db
```

### Health check — glpi-app

```yaml
healthcheck:
  test: ["CMD", "curl", "-f", "http://localhost/glpi"]
  interval: 30s
  timeout: 10s
  retries: 5
  start_period: 60s
```

### Health check — glpi-httpd

```yaml
healthcheck:
  test: ["CMD", "curl", "-fk", "https://localhost/glpi"]
  interval: 30s
  timeout: 10s
  retries: 5
```

---

## 5. SELinux Policies

RHEL 9.7 runs SELinux in enforcing mode by default. The following booleans and contexts are required.

### Required booleans

```bash
# Allow Apache to make outbound network connections (proxy to glpi-app)
sudo setsebool -P httpd_can_network_connect 1

# Allow Apache to connect to the database (needed if app and db are on separate contexts)
sudo setsebool -P httpd_can_network_connect_db 1
```

Verify:

```bash
getsebool httpd_can_network_connect
getsebool httpd_can_network_connect_db
```

### File contexts

| Path | Context |
|------|---------|
| `/opt/glpi` | `container_file_t` or `httpd_sys_content_t` |
| `/etc/pki/tls/glpi/glpi.crt` | `cert_t` |
| `/etc/pki/tls/glpi/glpi.key` | `cert_t` |

Restore contexts after any file copy:

```bash
sudo restorecon -Rv /opt/glpi
sudo restorecon -v /etc/pki/tls/glpi/glpi.crt
sudo restorecon -v /etc/pki/tls/glpi/glpi.key
```

### Checking for AVC denials

```bash
sudo ausearch -m avc -ts recent | grep glpi
sudo audit2why < /var/log/audit/audit.log | grep -A5 glpi
```

---

## 6. Firewall Rules

Managed by `firewalld` with the default zone (`public` unless changed).

### Required rules

```bash
sudo firewall-cmd --permanent --add-service=http    # port 80/tcp
sudo firewall-cmd --permanent --add-service=https   # port 443/tcp
sudo firewall-cmd --reload
```

### Verify

```bash
sudo firewall-cmd --list-services
# Output should include: http https
```

### Optional: restrict access by source IP

```bash
# Remove wide-open rule
sudo firewall-cmd --permanent --remove-service=https

# Add source-limited rule (replace with your admin network)
sudo firewall-cmd --permanent --add-rich-rule='
  rule family="ipv4"
  source address="10.0.0.0/8"
  service name="https"
  accept'

sudo firewall-cmd --reload
```

MariaDB port 3306 is intentionally **not** opened on the host firewall. Database traffic stays internal to the pod network.
