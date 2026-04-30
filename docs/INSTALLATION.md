# Installation Guide

Step-by-step walkthrough for deploying GLPI 10.0.x on RHEL 9.7 with Podman and systemd.

---

## Table of Contents

1. [Prerequisites and System Requirements](#1-prerequisites-and-system-requirements)
2. [Environment Setup](#2-environment-setup)
3. [Configure glpi.env](#3-configure-glpienv)
4. [Run the Deployment Script](#4-run-the-deployment-script)
5. [Verify the Stack](#5-verify-the-stack)
6. [Post-Installation Configuration](#6-post-installation-configuration)
7. [Initial Login and GLPI Web Setup](#7-initial-login-and-glpi-web-setup)

---

## 1. Prerequisites and System Requirements

### Hardware minimums

| Resource | Minimum | Recommended |
|----------|---------|-------------|
| CPU | 2 vCPU | 4 vCPU |
| RAM | 4 GB | 8 GB |
| Disk (`/opt/glpi`) | 20 GB | 50 GB |

### Software requirements

| Package | Version | Notes |
|---------|---------|-------|
| RHEL | 9.7 | Tested target |
| Podman | 4.6+ | Included in RHEL 9 BaseOS |
| podman-compose | 1.0+ | Install via pip or dnf |
| systemd | 252+ | Included in RHEL 9 |
| git | any | For cloning this repository |

### Network requirements

| Port | Protocol | Purpose |
|------|----------|---------|
| 80 | TCP | HTTP → HTTPS redirect |
| 443 | TCP | HTTPS (GLPI web UI) |
| 3306 | TCP | MariaDB (internal only; not exposed) |

---

## 2. Environment Setup

### 2.1 Register and update the system

```bash
sudo subscription-manager register --username <RHSM_USER> --password <RHSM_PASS>
sudo subscription-manager attach --auto
sudo dnf update -y
```

### 2.2 Install required packages

```bash
sudo dnf install -y \
  podman \
  podman-compose \
  git \
  curl \
  openssl \
  firewalld \
  policycoreutils-python-utils
```

> **Note:** On RHEL 9, `podman-compose` may also be installed via pip:
> ```bash
> sudo pip3 install podman-compose
> ```

### 2.3 Start and enable firewalld

```bash
sudo systemctl enable --now firewalld
```

### 2.4 Open firewall ports

```bash
sudo firewall-cmd --permanent --add-service=http
sudo firewall-cmd --permanent --add-service=https
sudo firewall-cmd --reload
sudo firewall-cmd --list-services
```

### 2.5 Create the GLPI working directory

```bash
sudo mkdir -p /opt/glpi
sudo chown $USER:$USER /opt/glpi
```

### 2.6 Clone this repository

```bash
cd /opt
git clone https://github.com/KenshinJ/GLPI-10.1-RHEL-9.7-Deployment.git glpi-deploy
cd glpi-deploy
```

### 2.7 Prepare TLS certificates

Place your certificates in a consistent location before configuring `glpi.env`. Example using a self-signed certificate for lab/testing:

```bash
sudo mkdir -p /etc/pki/tls/glpi
sudo openssl req -x509 -nodes -days 3650 \
  -newkey rsa:4096 \
  -keyout /etc/pki/tls/glpi/glpi.key \
  -out /etc/pki/tls/glpi/glpi.crt \
  -subj "/CN=$(hostname -f)"
sudo chmod 600 /etc/pki/tls/glpi/glpi.key
```

For production, use certificates signed by your internal CA or a public CA (e.g., Let's Encrypt).

---

## 3. Configure glpi.env

Copy the template and edit it before running the deployment script:

```bash
cp examples/glpi.env /opt/glpi/glpi.env
vi /opt/glpi/glpi.env
```

Minimum values to set:

```env
MARIADB_ROOT_PASSWORD=<strong-root-password>
MARIADB_DATABASE=glpi
MARIADB_USER=glpi
MARIADB_PASSWORD=<strong-glpi-password>
GLPI_HOSTNAME=glpi.example.com
TLS_CERT=/etc/pki/tls/glpi/glpi.crt
TLS_KEY=/etc/pki/tls/glpi/glpi.key
```

See [Configuration Reference](CONFIGURATION.md) for every parameter.

---

## 4. Run the Deployment Script

```bash
sudo bash scripts/glpi.sh
```

The script performs the following actions:

1. Validates that `glpi.env` exists and required variables are set.
2. Creates Podman volumes for MariaDB data, GLPI data, and GLPI logs.
3. Creates the `glpi-net` Podman network.
4. Pulls container images.
5. Generates the systemd unit file for the pod (`/etc/systemd/system/glpi-pod.service`).
6. Enables and starts the `glpi-pod.service`.
7. Waits for the database to become healthy.
8. Prints the URL to access GLPI.

---

## 5. Verify the Stack

### Check systemd unit

```bash
sudo systemctl status glpi-pod.service
```

Expected output: `Active: active (running)`

### Check pod and containers

```bash
podman pod ps
podman ps --pod
```

All three containers (`glpi-db`, `glpi-app`, `glpi-httpd`) should show `Up`.

### Check container health

```bash
podman healthcheck run glpi-db
```

Expected: `healthy`

### Confirm web server is responding

```bash
curl -k -o /dev/null -s -w "%{http_code}" https://localhost/glpi
```

Expected: `200` or `302`

---

## 6. Post-Installation Configuration

### Set SELinux booleans (if needed)

```bash
sudo setsebool -P httpd_can_network_connect 1
sudo setsebool -P httpd_can_network_connect_db 1
```

### Restore SELinux file contexts

```bash
sudo restorecon -Rv /opt/glpi
```

### Configure logrotate (optional)

A logrotate fragment for GLPI logs is included in [Operations](OPERATIONS.md#log-rotation).

---

## 7. Initial Login and GLPI Web Setup

### 7.1 Open the GLPI installer

Navigate to `https://<GLPI_HOSTNAME>/glpi` in a browser.

If using a self-signed certificate, accept the browser security warning.

### 7.2 Language selection

Select your language and click **OK**.

### 7.3 License agreement

Accept the GPL license to continue.

### 7.4 Install / Upgrade

Click **Install**.

### 7.5 Database connection

| Field | Value |
|-------|-------|
| SQL server | `glpi-db` (container name on internal network) |
| SQL user | Value of `MARIADB_USER` in `glpi.env` |
| SQL password | Value of `MARIADB_PASSWORD` in `glpi.env` |

Click **Continue**.

### 7.6 Select database

Select the database named in `MARIADB_DATABASE` (default: `glpi`) and click **Continue**.

### 7.7 Complete initialization

GLPI creates its schema. Once done, click **Continue** through the remaining confirmation screens.

### 7.8 Default credentials

| Account | Username | Password |
|---------|----------|----------|
| Administrator | `glpi` | `glpi` |
| Technical | `tech` | `tech` |
| Normal user | `normal` | `normal` |
| Read-only | `post-only` | `postonly` |

**Change all default passwords immediately after first login.**

Go to **Administration → Users**, select each account, and set a strong password.

### 7.9 Remove the install directory lock

After setup is complete, delete the install directory inside the GLPI container to prevent re-running the installer:

```bash
podman exec glpi-app rm -rf /var/www/html/glpi/install/install.php
```

---

## Troubleshooting Installation

If any step fails, consult the [Debugging Guide](DEBUGGING.md). Common first checks:

```bash
# View deployment script output
journalctl -u glpi-pod.service -n 50

# Check container logs
podman logs glpi-db
podman logs glpi-app
podman logs glpi-httpd
```
