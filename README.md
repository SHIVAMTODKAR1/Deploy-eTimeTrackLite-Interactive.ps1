# Deploy-eTimeTrackLite-Interactive.ps1

A universal, interactive PowerShell deployment script for **eTimeTrackLiteWeb** (`/iclock`, Employee Self Service `/ESS`, bare-IP redirect, optional custom domain, Windows Firewall rules, and `eTimeTrackWebScheduler` hardening) built to run on any Windows Server with any domain, SQL Server instance, and credentials—without editing code beforehand.

---

## How to Run on Any Windows Server

1. **Copy the file** to the target server (for example, `C:\Scripts\Deploy-eTimeTrackLite-Interactive.ps1`).
2. **Open 64-bit Windows PowerShell as Administrator** (right-click **Windows PowerShell** → **Run as Administrator**).
3. **Unblock and run the script:**

```powershell
Unblock-File -Path "C:\Scripts\Deploy-eTimeTrackLite-Interactive.ps1"
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force
& "C:\Scripts\Deploy-eTimeTrackLite-Interactive.ps1"
```

4. **Follow the 5 on-screen prompts** (press **Enter** on any prompt to accept the `[Default]` value), review the final summary table, and enter `Y` to start deployment.

---

## What the Interactive Wizard Configures

| Prompt Step | What It Asks / Auto-Detects | Built-In Safeguards |
| --- | --- | --- |
| **1. Source Files** | Path to the extracted `eTimeTrackLiteWeb` folder (defaults to `%USERPROFILE%\Downloads\eTimeTrackLiteWeb`). | Auto-detects triple-nested `iclock`, `Employee Self Service` / `ESS`, and `DbFiles\Ms SQL Server 2005` folders (with recursive fallback). |
| **2. SQL Server & Credentials** | Local vs. remote SQL Server, TCP port (`1433`), database name (`etimetracklite1`), SQL username (`sa` or dedicated login), and masked password. | Auto-detects local SQL instances, offers to enable **Mixed Mode** if disabled, safely auto-attaches `.MDF`/`.LDF` only if the database is missing, tests both `SqlClient` and OLE DB (`SQLOLEDB` / `MSOLEDBSQL`), and allows interactive credential retry. |
| **3. IIS & Bare-IP Access** | Base `wwwroot` directory, IIS site name, biometric push port (`81`), and Port `80` bare-IP auto-redirect to `/ESS/`. | Uses an empty `eTimeTrackRoot` with an `index.html` redirect so `http://SERVER_IP` opens `/ESS/` and admins swap `ESS` to `iclock`, preventing `Web.config` inheritance crashes. Configures dedicated 32-bit Classic v4.0 `AlwaysRunning` App Pools. |
| **4. Custom Domain (Optional)** | Any hostname (e.g., `essl.company.com`, or leave blank to skip) and HTTP port (`80`). | Supports **Mode 1** (`http://domain/` opens ESS directly) or **Mode 2** (`http://domain/` redirects to `/ESS/` and also exposes `http://domain/iclock/`). |
| **5. Firewall & Confirmation** | Opens IIS HTTP ports automatically; asks whether to open SQL TCP `1433` on Domain/Private LAN (defaults to `N`). | Displays a full **Deployment Summary** and makes **zero changes** until you confirm `Y`. Saves a full transcript log to `C:\Scripts\Logs\`. |

---

## URL Routing Behavior

| URL Entered | Result | Notes |
| --- | --- | --- |
| `http://SERVER_IP` | Redirects to `http://SERVER_IP/ESS/` | Easiest employee access (no port or path required) |
| `http://SERVER_IP:81` | Redirects to `http://SERVER_IP:81/ESS/` | Works identically if `:81` is included |
| `http://SERVER_IP/iclock/` | Opens Admin Login | Admin swaps `ESS` to `iclock` in the address bar |
| `http://SERVER_IP:81/iclock/` | Opens Admin Login | Preserves biometric push endpoint (`/iclock/cdata.aspx`) |
| `http://your-domain.com/` | Opens ESS directly (Mode 1) | Requires a DNS A-record pointing to the server IP |

---

## Pre-Run Checklist

- **SQL Server:** Must be installed and running. Ensure your SQL login (`sa` or a dedicated account like `etimetrack_app`) is enabled and mapped as `db_owner` on the target database. Avoid `;` or `"` in the SQL password for legacy `SQLOLEDB` compatibility.
- **Maintenance Window (Live Servers):** Run during off-peak hours (outside shift punch-in/out windows), as restarting SQL Server (if TCP/IP or Mixed Mode changes) and recycling IIS App Pools briefly drops connections for 5–15 seconds.
- **Backups:** Before re-deploying on an active production server, back up the `etimetracklite1` database and existing `C:\inetpub\wwwroot\iclock` and `ESS` directories. (The script also automatically creates timestamped `Web.config.bak_*` backups.)
- **Perimeter Firewall & DNS:** Allow LAN/VPN biometric terminals to reach TCP `81` and employee subnets to reach TCP `80`. Never expose SQL Server TCP `1433` to the public internet.

---

## Logs & Post-Deployment Verification

- **Deployment Logs:** Saved automatically to `C:\Scripts\Logs\eTimeTrackDeploy_YYYYMMDD_HHMMSS.log`.
- **Expected Verification Output:** Phase 12 checks `/`, `/ESS/`, `/iclock/`, `/iclock/cdata.aspx`, and any configured custom domain via `curl.exe --noproxy "*"` and should return `HTTP/1.1 200 OK` or `HTTP/1.1 302 Found`.
- **Default Admin Login:** Typically `essl` / `essl` on `/iclock/` (change after first login).
