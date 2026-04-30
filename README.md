# GLPI 10.0.x — RHEL 9.7 Deployment with Podman + systemd

Internal reference for deploying and operating GLPI 10.0.x on Red Hat Enterprise Linux 9.7 using Podman containers managed by systemd.

---

## Overview

This repository contains:

- **Deployment scripts** — automated setup for the full GLPI container stack
- **Configuration templates** — `glpi.env`, `compose.yml`, Apache httpd, systemd units
- **Documentation** — installation walkthrough, architecture overview, configuration reference, debugging guide, post-setup integrations, and operations runbook

The stack runs three containers under a single Podman pod managed by systemd:

| Container | Image | Purpose |
|-----------|-------|---------|
| `glpi-db` | `docker.io/library/mariadb:10.11` | Database backend |
| `glpi-app` | `docker.io/diouxx/glpi:10.0.x` | GLPI PHP application |
| `glpi-httpd` | `docker.io/library/httpd:2.4` | Apache reverse proxy / TLS termination |

---

## Quick Start

```bash
# 1. Clone the repository
git clone https://github.com/KenshinJ/GLPI-10.1-RHEL-9.7-Deployment.git
cd GLPI-10.1-RHEL-9.7-Deployment

# 2. Copy and edit the environment file
cp examples/glpi.env /opt/glpi/glpi.env
vi /opt/glpi/glpi.env          # set passwords, hostname, TLS paths

# 3. Run the deployment script (as root or with sudo)
sudo bash scripts/glpi.sh

# 4. Verify the stack is up
sudo systemctl status glpi-pod.service
podman pod ps
```

After the stack starts, open `https://<your-hostname>/glpi` in a browser and complete the web installer.

---

## Repository Structure

```
GLPI-10.1-RHEL-9.7-Deployment/
├── README.md                   ← You are here
├── docs/
│   ├── INSTALLATION.md         ← Full step-by-step install guide
│   ├── ARCHITECTURE.md         ← Stack design, networking, volumes, SELinux
│   ├── CONFIGURATION.md        ← All config file parameters explained
│   ├── DEBUGGING.md            ← Troubleshooting commands and procedures
│   ├── POST_SETUP.md           ← SMTP, LDAP, backups, monitoring
│   └── OPERATIONS.md           ← Day-to-day management and maintenance
├── scripts/
│   ├── glpi.sh                 ← Main deployment script
│   ├── glpi-start.sh           ← Start the pod / enable systemd unit
│   └── glpi-stop.sh            ← Stop the pod / disable systemd unit
└── examples/
    ├── glpi.env                ← Environment variable template
    ├── compose.yml             ← Podman Compose service definitions
    └── httpd-conf/
        ├── glpi.conf           ← Apache virtual host (HTTP redirect + HTTPS proxy)
        └── ssl.conf            ← TLS / SSL configuration snippet
```

---

## Documentation Index

| Document | Description |
|----------|-------------|
| [Installation Guide](docs/INSTALLATION.md) | Prerequisites, system setup, deployment walkthrough, first login |
| [Architecture Overview](docs/ARCHITECTURE.md) | Container stack, network topology, volumes, SELinux/firewall |
| [Configuration Reference](docs/CONFIGURATION.md) | Every parameter in `glpi.env`, `compose.yml`, Apache, systemd |
| [Debugging Guide](docs/DEBUGGING.md) | Log inspection, health checks, DB tests, SELinux, TLS verification |
| [Post-Setup Integration](docs/POST_SETUP.md) | SMTP, LDAP/AD, backup verification, Zabbix monitoring |
| [Operations Runbook](docs/OPERATIONS.md) | Start/stop, updates, backups, log rotation, maintenance tasks |

---

## Requirements

| Component | Minimum version |
|-----------|----------------|
| RHEL | 9.7 |
| Podman | 4.6+ |
| podman-compose | 1.0+ |
| systemd | 252+ |
| Available RAM | 4 GB |
| Available disk | 20 GB (`/opt/glpi`) |

---

## License

Internal use. Not for redistribution.