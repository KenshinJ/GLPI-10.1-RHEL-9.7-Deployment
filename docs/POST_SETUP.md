# Post-Setup Integration Guide

Integration steps for external services after the initial GLPI deployment.

---

## Table of Contents

1. [SMTP / Mail Configuration](#1-smtp--mail-configuration)
2. [LDAP / Active Directory Setup](#2-ldap--active-directory-setup)
3. [Backup Verification](#3-backup-verification)
4. [Zabbix Monitoring Integration](#4-zabbix-monitoring-integration)

---

## 1. SMTP / Mail Configuration

GLPI sends email notifications for tickets, alerts, and password resets. Configure SMTP in the GLPI web interface.

### 1.1 Open mail settings

**Administration → Setup → Notifications → Email followups configuration**

Or navigate to:

```
https://<GLPI_HOSTNAME>/glpi/front/notificationmailsetting.form.php
```

### 1.2 Configure SMTP settings

| Field | Value |
|-------|-------|
| **Send emails** | Yes |
| **Email method** | SMTP |
| **SMTP host** | `smtp.example.com` |
| **SMTP port** | `587` (STARTTLS) or `465` (SSL/TLS) |
| **SMTP connection security** | TLS or SSL |
| **SMTP username** | `glpi-notifications@example.com` |
| **SMTP password** | (SMTP account password) |
| **From email** | `glpi-notifications@example.com` |
| **From name** | `GLPI Help Desk` |

### 1.3 Test the configuration

After saving, click **Send a test email to the administrator** and verify delivery.

### 1.4 Configure notification triggers

Go to **Administration → Setup → Notifications** and enable the desired notification events (ticket created, updated, closed, etc.).

### 1.5 Enable automatic actions (for scheduled notifications)

Go to **Administration → Automatic actions → queuednotification** and set it to **Automated**.

---

## 2. LDAP / Active Directory Setup

### 2.1 Open LDAP configuration

**Administration → Setup → Authentication → LDAP directories**

Click **Add**.

### 2.2 Basic LDAP parameters

| Field | Value / Example |
|-------|----------------|
| **Name** | `Corporate AD` |
| **Server** | `ad.example.com` |
| **Port** | `636` (LDAPS) or `389` (LDAP) |
| **Base DN** | `DC=example,DC=com` |
| **Connection filter** | `(&(objectClass=user)(sAMAccountName=*))` |
| **Login field** | `sAMAccountName` |
| **Sync field** | `objectGUID` |

### 2.3 Service account for bind

| Field | Value |
|-------|-------|
| **Use bind credentials** | Yes |
| **Bind DN** | `CN=glpi-svc,OU=Service Accounts,DC=example,DC=com` |
| **Bind password** | (service account password) |

> Create a dedicated read-only service account in Active Directory. Do not use a personal or admin account.

### 2.4 Field mappings (Active Directory)

| GLPI field | LDAP attribute |
|-----------|---------------|
| First name | `givenName` |
| Last name | `sn` |
| Email | `mail` |
| Phone | `telephoneNumber` |
| Mobile | `mobile` |
| Title | `title` |
| Department | `department` |

### 2.5 Group synchronization

Under **Groups**, set:

| Field | Value |
|-------|-------|
| **Search in groups** | Yes |
| **User DN in group** | `member` |
| **Groups base DN** | `OU=Groups,DC=example,DC=com` |
| **Group name attribute** | `cn` |

### 2.6 Test the connection

Click **Test** on the LDAP configuration page. A successful test returns the number of users found.

### 2.7 Import users

**Administration → Users → LDAP directory link → Import new users**

Filter by OU or group and import.

### 2.8 Set up automatic LDAP synchronization

**Administration → Automatic actions → ldap_mass_sync** → set to **Automated**, frequency as needed (e.g., daily).

---

## 3. Backup Verification

After the backup timer runs (see [Backup Timer Setup](CONFIGURATION.md#5-backup-timer-setup)), verify backups are valid.

### 3.1 Check backup files exist

```bash
ls -lh /opt/glpi/backups/
```

Expected output lists files with today's date:

```
-rw-r--r-- 1 root root  5.2M 2024-01-15 02:00 glpi-db-2024-01-15.sql.gz
-rw-r--r-- 1 root root  1.1M 2024-01-15 02:00 glpi-app-data-2024-01-15.tar.gz
-rw-r--r-- 1 root root  840K 2024-01-15 02:00 glpi-app-plugins-2024-01-15.tar.gz
```

### 3.2 Verify the SQL dump is readable

```bash
zcat /opt/glpi/backups/glpi-db-2024-01-15.sql.gz | head -20
```

Expected: SQL header comments and `CREATE TABLE` statements.

### 3.3 Verify the volume archive is readable

```bash
zcat /opt/glpi/backups/glpi-app-data-2024-01-15.tar.gz | tar -tv | head -20
```

### 3.4 Test a restore (on non-production system)

```bash
# Restore database to a test container
podman run --rm -i \
  -e MARIADB_ROOT_PASSWORD=test \
  -e MARIADB_DATABASE=glpi_test \
  docker.io/library/mariadb:10.11 \
  mysql -u root -ptest glpi_test \
  < <(zcat /opt/glpi/backups/glpi-db-2024-01-15.sql.gz)
```

### 3.5 Check backup timer schedule

```bash
systemctl list-timers glpi-backup.timer
```

The `NEXT` column shows when the next backup will run.

---

## 4. Zabbix Monitoring Integration (Optional)

Monitor GLPI availability and container health from Zabbix.

### 4.1 Install Zabbix agent on the GLPI host

```bash
sudo dnf install -y zabbix-agent2
sudo systemctl enable --now zabbix-agent2
sudo firewall-cmd --permanent --add-port=10050/tcp
sudo firewall-cmd --reload
```

### 4.2 Configure the Zabbix agent

Edit `/etc/zabbix/zabbix_agent2.conf`:

```ini
Server=<zabbix-server-ip>
ServerActive=<zabbix-server-ip>
Hostname=glpi.example.com
```

Restart the agent:

```bash
sudo systemctl restart zabbix-agent2
```

### 4.3 Add custom checks for GLPI containers

Create `/etc/zabbix/zabbix_agent2.d/glpi.conf`:

```ini
# Check GLPI HTTPS endpoint (HTTP response code)
UserParameter=glpi.http_code,curl -sk -o /dev/null -w "%{http_code}" https://localhost/glpi

# Check pod running status (1=running, 0=not)
UserParameter=glpi.pod_running,podman pod inspect glpi-pod --format "{{.State}}" 2>/dev/null | grep -c "Running"

# Check individual container health
UserParameter=glpi.db_health,podman inspect --format "{{.State.Health.Status}}" glpi-db 2>/dev/null
UserParameter=glpi.app_health,podman inspect --format "{{.State.Health.Status}}" glpi-app 2>/dev/null
UserParameter=glpi.httpd_health,podman inspect --format "{{.State.Health.Status}}" glpi-httpd 2>/dev/null
```

Restart the agent:

```bash
sudo systemctl restart zabbix-agent2
```

### 4.4 Import Zabbix template

In the Zabbix web UI:

1. **Configuration → Templates → Import**
2. Import a standard **Apache by Zabbix agent** template for HTTP metrics.
3. Create a custom template with the items from step 4.3.

### 4.5 Recommended Zabbix triggers

| Trigger | Expression | Severity |
|---------|-----------|----------|
| GLPI web unreachable | `glpi.http_code <> 200` | High |
| GLPI pod not running | `glpi.pod_running = 0` | Disaster |
| DB container unhealthy | `glpi.db_health <> "healthy"` | High |
| App container unhealthy | `glpi.app_health <> "healthy"` | Average |

### 4.6 Allow Zabbix agent through SELinux (if enforcing)

```bash
sudo setsebool -P zabbix_can_network 1

# If using custom scripts
sudo semanage fcontext -a -t zabbix_agent_exec_t '/etc/zabbix/zabbix_agent2.d/.*\.conf'
sudo restorecon -Rv /etc/zabbix/
```
