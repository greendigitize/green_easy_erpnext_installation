<p align="center">
  <img src="./assets/green-digitize-banner.svg" width="100%">
</p>


# Green Digitize — ERPNext Easy Installation

> **One script to install ERPNext v15 / v16, and to repair it after a crash without losing your data.**
>
> Built for users who want a clean ERPNext installation on a fresh Ubuntu / Debian server or VirtualBox VM, with SSH-based administration and a built-in **Repair / Recovery** mode.

<p align="center">
  <img src="https://img.shields.io/badge/ERPNext-v15%20%7C%20v16-2490EF" alt="ERPNext v15 | v16">
  <img src="https://img.shields.io/badge/Ubuntu-24.04%20%7C%2026.04.1%20%7C%2026.10-E95420" alt="Ubuntu 24.04 | 26.04.1 | 26.10">
  <img src="https://img.shields.io/badge/Debian-13-A81D33" alt="Debian 13">
  <img src="https://img.shields.io/badge/Installer-v4.0.3-2E7D32" alt="Installer v4.0.3">
  <img src="https://img.shields.io/badge/License-MIT-green" alt="MIT License">
</p>

---

## 🚀 Installation Overview


    Fresh Ubuntu / Debian VM or Server
    Update System
    Connect Through SSH
    Install Git
    Clone Green Digitize Repository
    Run Installer
    Choose ERPNext Version
    Configure Database & Site
    Install ERPNext (+ optional apps)
    Production Setup
    Automatic Health Check
    Open ERPNext in Browser


---

## ✨ Features

**New installation**
- Version-aware: picks the right Frappe branch, Python, Node.js and MariaDB for ERPNext **v15** or **v16**
- Creates (or reuses) a dedicated Linux user for Frappe, with a validated sudo rule
- Isolated Python via `uv` and Node.js via `nvm` — the system Python is never changed
- MariaDB from the OS when compatible; official MariaDB 11.8 repository only when needed (v16 on Ubuntu 24.04). Ubuntu 26.04 / 26.04.1 and Debian 13 already ship MariaDB 11.8
- Patched-Qt `wkhtmltopdf` for PDF printing, verified with a test PDF
- Optional official apps: Frappe HR, Education, Healthcare, CRM, Insights, Helpdesk, Learning (LMS)
- Optional production setup: Nginx + Supervisor, starts automatically after reboot
- Unique internal ports per bench, so several benches can share one server
- Final health check: Supervisor programs, web server, Nginx on port 80 and static assets

**Repair / Recovery**
- Takes a verified SQL backup of the site database **before** changing anything
- Reads the apps really installed on the site **from the database**, not only from `apps.txt`
- Restores missing or damaged app code from each app's own git source and branch (custom apps too)
- Rebuilds a broken Python environment (wrong Python after an OS / `uv` upgrade, missing modules)
- Reinstalls Node packages, rebuilds assets, runs `migrate`, turns maintenance mode off
- Regenerates Redis, Supervisor and Nginx configuration and fixes file permissions
- **Resumes an installation that stopped half-way** (for example during ERPNext or HRMS install)
- Can restore the database from the newest backup if the database itself is missing
- **Never drops or recreates your database**

## 💡 Benefits

- One command for a clean, repeatable server — no copy-paste from long guides
- Automatically handles the problems most often reported on the Frappe forum: CSS/JS 403/404 after production setup, Socket.IO "spawn error", Supervisor `PermissionError`, `env/bin/python` not found, missing `log_format main` in Nginx, Apache holding port 80, out-of-memory during `bench build`, stalled Node.js downloads
- Safe re-runs: destructive options need an explicit `WIPE` confirmation and run only after the final review
- Every run is logged to `~/green_easy_erpnext_installer_logs/`

---

# 🖥️ 1. Compatibility

## 1.1 Recommended Environment

For a new ERPNext installation, use a **fresh Ubuntu or Debian VM / server**.

| Component | Recommendation |
|---|---|
| Operating System | Ubuntu 24.04 LTS, Ubuntu 26.04 LTS (including 26.04.1), Debian 13, or Ubuntu 26.10 (works; LTS is recommended for production) |
| CPU | 2+ cores recommended |
| RAM | 4 GB minimum for basic testing; more is recommended for production (2 GB works with swap — the installer offers to create it) |
| Disk | 40 GB+ recommended; 100 GB is a comfortable VM size (the installer stops below 3 GB free) |
| Access | SSH or local terminal with sudo access |
| User | Non-root Linux user with sudo privileges |

> **Important:** Resource requirements depend on the number of users, background jobs, reports, attachments and other workloads. Production systems should be sized for the expected workload.

## 1.2 ERPNext Version

This installer supports ERPNext **v15** and **v16** and selects the matching runtime automatically.

| Runtime | ERPNext v15 | ERPNext v16 |
|---|---|---|
| Frappe branch | `version-15` | `version-16` |
| Python | 3.11 (uv) | 3.14 (uv) |
| Node.js | 18 | 24 |
| MariaDB | 10.6.6+ | 11.8.x |
| Yarn | 1.22 | 1.22 |

Always select the version you intentionally plan to deploy.

> Do not install multiple major ERPNext versions into the same server environment. Use a separate VM/server for a different major version when possible.

---

# 🛠️ 2. Installation

## 2.1 Update and Upgrade the System

Run:

```bash
sudo apt update && sudo apt -y upgrade
```

When the upgrade finishes, reboot the server:

```bash
sudo reboot
```

Reconnect through SSH after the server comes back online.

---

## 2.2 No Need to Panic About Creating a New User

The installer will prompt you to create a new user and automatically configure the required permissions for that user.

If a bench already exists for your current user (for example `frappe`), just press **Enter** to keep using it.

<p align="center">
  <img src="./assets/user_creation.png" width="100%">
</p>

---

## 2.3 Install Git and Clone the Green Digitize Installer Repository

Minimal server images do not include Git, so install it first:

```bash
sudo apt install -y git
```

Clone this repository:

```bash
git clone https://github.com/greendigitize/green_easy_erpnext_installation.git
```

Enter the directory:

```bash
cd green_easy_erpnext_installation
```

---

## 2.4 Make the Installer Executable

Run:

```bash
chmod +x green_easy_erpnext_installer.sh
```

---

## 2.5 Start the Installer

Run:

```bash
bash green_easy_erpnext_installer.sh
```

The installer will guide you through the setup interactively.

> **Do not run the installer as root.**

Other options:

```bash
bash green_easy_erpnext_installer.sh --repair    # Repair / Recover an existing bench
bash green_easy_erpnext_installer.sh --version   # show installer version
bash green_easy_erpnext_installer.sh --help
```

---

# 📊 3. Choose ERPNext Version

When the installer displays its version menu, choose the version you want to install.

<p align="center">
  <img src="./assets/green-erpnext.png" width="100%">
</p>

Type `1` for **ERPNext v15** or `2` for **ERPNext v16**.

---

# ⚙️❓4. Installation Questions

The installer asks the following, then shows a **Review** summary. Nothing is changed until you confirm with `y`.

## 4.1 Frappe Bench

The installer creates a Frappe Bench environment where the framework, ERPNext and the site are managed.

A typical bench directory is:

```text
frappe-bench-v16
```

If the folder already exists, the installer offers **Repair / Recover** (recommended, keeps your data) instead of overwriting it.

## 4.2 Site Name

The site is the ERPNext database/site identity.

For local testing you may use a name such as:

```text
erpnext.local
```

For a real deployment, use the domain name you have configured for the server.

## 4.3 Administrator Password

Set a strong ERPNext **Administrator** password and store it securely.

This password is for logging into ERPNext. It is not the same thing as the MariaDB database root password.

## 4.4 Database Passwords

The installer configures MariaDB and asks for the MariaDB **root** password.

Keep all database credentials safe. They are important for maintenance, backup, recovery and migration work.

## 4.5 Production Services

Answer `y` to configure **Nginx + Supervisor** (recommended for a server). Answer `N` for a development setup started with `bench start`.

## 4.6 Optional Apps

Choose any official apps you want: Frappe HR (hrms), Education, Healthcare, CRM, Insights, Helpdesk, Learning (LMS).

---

# 📥5. Install ERPNext

After you confirm the review, the installer fetches ERPNext and your selected apps and installs them into the Frappe Bench environment, then sets up production services and runs a health check.

During this stage, allow the commands to finish. Large installations can take significant time depending on CPU, RAM, disk speed and network bandwidth.

When it finishes you will see **INSTALLATION COMPLETE** with your site URL.

- **Production:** open `http://<your-site-name>` (add the site name to your PC's hosts file or DNS)
- **Development:** `cd ~/frappe-bench-v16 && bench start`, then open the URL shown at the end

---

# 🧰6. Troubleshooting

## 6.1 First Step for Any Problem: Repair Mode

If ERPNext stops working (Redis / Socket.IO errors, broken CSS/JS, services not starting, a failed update, a broken Python environment), run:

```bash
cd ~/green_easy_erpnext_installation
git pull
bash green_easy_erpnext_installer.sh --repair
```

Repair regenerates Redis, Socket.IO, Supervisor and Nginx configuration for you and keeps the existing Redis ports.

## 6.2 Redis Connection Problem (manual)

From the Bench directory:

```bash
cd ~/frappe-bench
bench setup redis
bench setup socketio
bench setup supervisor --yes
sudo supervisorctl reread
sudo supervisorctl update
sudo supervisorctl restart all
```

Then inspect service status:

```bash
sudo supervisorctl status
```

Avoid changing Redis ports randomly. First confirm which ports and services the current Bench configuration expects:

```bash
cat ~/frappe-bench/sites/common_site_config.json
```

## 6.3 Installation Seems Stuck

If the screen does not move for a long time (for example while downloading Node.js), press **Ctrl + C** and check the network:

```bash
curl -I --max-time 20 https://nodejs.org/dist/
curl -4 -I --max-time 20 https://nodejs.org/dist/
```

If only the second command works, IPv6 is broken in the VM. Then run the installer again — finished steps are not repeated.

## 6.4 Version Menu Not Visible (Ubuntu 26.04 / 26.04.1)

Ubuntu 26.04 uses a newer `sudo`. Installer versions before **v4.0.3** stopped showing the screen text after switching to the Frappe user, so the `1 / 2` version menu stayed hidden. Press **Ctrl + C**, update and run again:

```bash
cd ~/green_easy_erpnext_installation
git pull
bash green_easy_erpnext_installer.sh --version   # must show 4.0.3 or newer
bash green_easy_erpnext_installer.sh
```

## 6.5 Logs

| What | Where |
|---|---|
| Installer | `~/green_easy_erpnext_installer_logs/` |
| Bench | `~/frappe-bench/logs/` |
| Nginx | `/var/log/nginx/error.log` |

---

# 💾 7. Backup and Recovery

ERPNext is recoverable when the important data has been preserved.

The key rule is:

> **Application files can often be rebuilt; deleted database/site data cannot be recreated automatically.**

A damaged application environment does not necessarily mean that all business data is lost. The database and site data may remain intact and can be used during a rebuild — this is exactly what **Repair mode** does.

However, if the database, site directory, files or backups have been deleted or corrupted, the original data may not be recoverable without a valid backup.

## 7.1 Before Destructive Repair

Before removing an existing ERPNext installation, preserve:

- Database backup
- Site files
- Private files
- Public files
- Configuration information
- Encryption/secrets where required by your deployment

Take a regular backup with:

```bash
cd ~/frappe-bench
bench --site <site> backup --with-files
```

Backups are stored in `sites/<site>/private/backups/`. Copy them off the server.

> Never delete `sites/<site>/site_config.json`: it holds the database password and the **encryption key**. Without it, saved passwords inside ERPNext cannot be decrypted.

## 7.2 Rebuild Concept

A typical recovery flow is:

```text
Existing ERPNext problem
        │
        ▼
Create / verify backups
        │
        ▼
Determine whether the problem is application or data related
        │
        ├───────────────┐
        ▼               ▼
Application issue    Data issue
        │               │
        ▼               ▼
Repair/rebuild      Restore valid backup
        │               │
        └───────┬───────┘
                ▼
        Run migrations/checks
                │
                ▼
          Start services
                │
                ▼
          Verify ERPNext
```

## 7.3 Automatic Repair / Recovery

The installer performs this whole flow for you. **Take a VM snapshot first** if you can, then run:

```bash
cd ~/green_easy_erpnext_installation
bash green_easy_erpnext_installer.sh --repair
```

Running without `--repair` also works: when a bench already exists, the installer shows:

```text
[1] Repair / Recover existing bench
[2] New installation (separate new bench)
[3] Exit
```

Choose the repair level:

| Option | What it does |
|---|---|
| **Quick repair** | Keeps healthy app code and fixes only what is broken |
| **Deep repair** | Re-downloads every app from its git source (same branch) and rebuilds the Python environment from scratch |

What happens, step by step:

```text
1. Database backup   → ~/green-erpnext-recovery-backups/repair-<date>/
2. App list read from the database → apps-manifest.tsv
3. Missing / damaged apps downloaded again (old folders kept in the backup)
4. Python environment checked and rebuilt if needed
5. Node packages, assets build, migrate, cache clear, maintenance mode off
6. Unfinished app installs from a crashed run are completed
7. Redis, Supervisor and Nginx regenerated, permissions fixed, services restarted
8. Health check
```

**Custom apps** (installed from your own GitHub repository): their git URL is read from the app folder. If the folder is gone, the installer asks for the URL once and remembers it in `~/.green_easy_erpnext_installer/app-sources.conf`:

```text
# app_name  git_url                                   branch
my_app      https://github.com/<owner>/my_app.git     main
```

## 7.4 Important Recovery Warning

Do not assume that reinstalling ERPNext will automatically bring back:

- users
- passwords
- invoices
- customers
- accounting data
- attachments
- customizations

Those depend on the database, site files and backups being preserved and restored correctly.

---

# 🆕 8. Fresh Reinstallation

A completely fresh reinstall should be treated as a **destructive operation** unless you have confirmed that all required data is backed up.

In the installer, the **WIPE** option moves the old bench into a backup folder and **erases all MariaDB databases** on the server. It needs the word `WIPE` typed to confirm. Use **Repair** whenever you want to keep data.

Recommended sequence:

```text
1. Stop and assess
2. Take backups
3. Confirm backup integrity
4. Document site/database information
5. Remove or rebuild only what is necessary
6. Reinstall ERPNext
7. Restore data when appropriate
8. Run migrations
9. Verify services
10. Verify login and business data
```

Never delete the old environment first and investigate backups later.

---

# 🧩 9. Additional Apps

The safest first installation path is:

```text
ERPNext
   ↓
Verify ERPNext
   ↓
Take a backup
   ↓
Install additional apps one at a time
   ↓
Verify after each major change
```

Third-party apps can have their own compatibility requirements. Test them separately instead of treating every additional app as part of the base ERPNext installation.

---

# 🔃 10. Clean Installation Checklist

Use this checklist before declaring the installation complete:

- [ ] Server is updated
- [ ] SSH access works
- [ ] Non-root sudo user is being used
- [ ] Repository cloned successfully
- [ ] Installer is executable
- [ ] ERPNext version selected intentionally
- [ ] Database credentials stored securely
- [ ] ERPNext Administrator password stored securely
- [ ] Site created successfully
- [ ] ERPNext installed successfully
- [ ] `sudo supervisorctl status` shows every program `RUNNING` (production)
- [ ] `sudo nginx -t` reports `syntax is ok`
- [ ] Browser login works and the page loads with styling (no 403/404 on CSS/JS)
- [ ] A test PDF print works
- [ ] `bench --site <site> list-apps` works
- [ ] Initial backup has been created and copied off the server

---

# 🔄 11. Update the Installer

```bash
cd ~/green_easy_erpnext_installation
git pull
bash green_easy_erpnext_installer.sh --version
```

---


# 🌱 12. Green Digitize

**Green Digitize** provides this repository as an easy starting point for deploying ERPNext with a clear installation path and built-in repair and recovery.

The goal of this project is to make the installation process easier to understand, easier to repeat and easier to recover when something goes wrong.

---

## 📌 Important Notes

- This repository is an installation aid; always review the installer before using it on a production server.
- Test on a VM snapshot first.
- ERPNext, Frappe Framework and third-party applications have their own release cycles and compatibility requirements.
- Always maintain verified backups for production systems.
- Do not expose database credentials, tokens, `site_config.json` or other secrets in GitHub.

---

## 📚 Official Resources

- [ERPNext Documentation](https://docs.erpnext.com)
- [Frappe Framework Documentation](https://docs.frappe.io)
- [ERPNext on GitHub](https://github.com/frappe/erpnext)
- [Frappe Framework on GitHub](https://github.com/frappe/frappe)
- [Frappe Forum](https://discuss.frappe.io)

---

## 📬 Contact

**Green Digitize** · HAFIZ SAQIB
📧 greendigitize@gmail.com
🐙 [github.com/greendigitize](https://github.com/greendigitize)

## 📄 License

[MIT](LICENSE)

---

**Green Digitize — ERPNext Easy Installation**

Simple installation. Clear steps. Safer recovery.

<p align="center">Made with 💝 from Pakistan</p>
