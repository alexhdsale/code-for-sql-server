# OPS.mon — SQL Server monitoring with change-only email

Self-contained monitoring for SQL Server / Amazon RDS for SQL Server. Everything lives in **one schema (`mon`) of the OPS database**; the only objects outside it are two SQL Agent jobs (`MON - Engine`, `MON - Digest & Watchdog`). Easy to upgrade, move or remove as one unit.

**Current version: OPS.mon 5.13.0 · MON Editor 2.4.0** — see [CHANGELOG.md](CHANGELOG.md).

**Documentation:** [Complete guide](docs/OPS_mon_Complete_Guide.md) · [Introduction for managers and DBAs](docs/OPS_mon_Introduction.md) ([Word](docs/OPS_mon_Introduction.docx), [PDF](docs/OPS_mon_Introduction.pdf)) · [Runbooks](docs/OPS_mon_Runbooks.md) · [MON Editor](tools/mon_editor/README.md)

**Fastest start:** download [MON-Editor.exe](https://github.com/alexhdsale/code-for-sql-server/releases/latest/download/MON-Editor.exe) → Find servers → Connect → Doctor → Install / upgrade OPS.mon (the installer is built in).

## Install and run

### 1. Get the files
Download the repository ([Code > Download ZIP](https://github.com/alexhdsale/code-for-sql-server/archive/refs/heads/main.zip)) or `git clone https://github.com/alexhdsale/code-for-sql-server.git`, and use the `ops-mon` folder.

### 2. Install / upgrade OPS.mon on the servers
**Option A - all servers in one run (recommended):** `tools/Install-OpsMon.ps1` (Windows PowerShell 5.1 or 7, no modules; run it from a PC that can reach the RDS endpoints, e.g. on the VPN).
1. Copy `tools/servers.sample.json` to `tools/servers.json` and fill in one entry per server: `name`, `endpoint`, `port`, `server_label` (shown in mail subjects), `auth` = `secret` (AWS Secrets Manager through the AWS CLI: `secret_id`, `aws_profile`, `aws_region`), `sql` (asks for login + password) or `windows`. Put STG first.
2. Install on STG first, then everything:
   ```powershell
   cd ops-mon\tools
   powershell -ExecutionPolicy Bypass -File .\Install-OpsMon.ps1 -Only MS-APP-STG
   powershell -ExecutionPolicy Bypass -File .\Install-OpsMon.ps1            # all servers in file order, stops at the first FAIL
   powershell -ExecutionPolicy Bypass -File .\Install-OpsMon.ps1 -WhatIf    # connect + show current version only
   ```
   Every server shows **PASS** (`OPS.mon.ReleaseHistory` = new version COMPLETED) or **FAIL**; full output in `tools/logs/<server>_<time>.log`.

**Option B - SSMS, one server at a time:** open [`install/MON_Install.sql`](install/MON_Install.sql), connect with the RDS master login and run the whole file (F5). A server that already runs OPS.mon keeps its `server_label`, mail profile and recipients. Only on a **new** server, set its name first in the line `DECLARE @NewServerLabel nvarchar(128) = N'';` at the very top. Without it, the script stops at once and changes nothing. It is idempotent: re-running upgrades in place and keeps settings, check matrix and history.

Either way the installer pauses the engine, installs, runs `mon.usp_SelfTest`, and resumes the engine only if the self-test passes. Check: `EXEC OPS.mon.usp_SelfTest;` and `SELECT TOP (5) * FROM OPS.mon.ReleaseHistory ORDER BY release_id DESC;` - test mail: `EXEC OPS.mon.usp_SendDailyDigest @Force = 1;`. Recipients: `alert_recipients`, `report_recipients`, `mail_profile` in `src/sql/01_header_tables.sql` before the install, or in `mon.Setting` afterwards.

### 3. Run MON Editor (Python desktop app)
Needs **Python 3.10+** (python.org, tick "Add to PATH") and **Microsoft ODBC Driver 18 for SQL Server** (installed with SSMS 19+, or from Microsoft's download page).
1. Double-click `tools/mon_editor/run_mon_editor.bat` - the first run creates `.venv` and installs PySide6, pyodbc and boto3, then the app opens. (Or build one file with `build_exe.bat` -> `dist\MON-Editor.exe`, copy it to any PC that has the ODBC driver.)
2. In the top bar: **Server** = the RDS endpoint (or a saved profile), **Login** = *AWS Secrets Manager* + the secret name (your AWS profile / `aws sso login` must be valid), or *SQL login* + password, or *Windows*. Press **Connect**. *Profiles...* stores port, database, AWS profile / region per server (never a password).
3. Tabs as in the PowerShell editor: Databases (click a badge to switch a check; *Check / Uncheck selected* for many), Server checks, Settings, Backup retention, Ola CommandLog, Emails, Change log, plus Issues and Overview. Changes are written only by **APPLY**. Details: [`tools/mon_editor/README.md`](tools/mon_editor/README.md).

The older PowerShell editor still works: `powershell -ExecutionPolicy Bypass -File tools\MON-CheckEditor.ps1`.

## Simplified defaults (5.9)
- **DIFF backup alerts are off** for every database: `diff_backup_enabled = 0`. Per-database DIFF checkboxes are kept but ignored until the switch is 1.
- **Ola Hallengren monitoring is off**: `ola_enabled = 0` — no CommandLog collection, no `OLA_LOG` alerts, Ola jobs (DatabaseBackup / DatabaseIntegrityCheck / IndexOptimize / cleanup) drop out of the maintenance-job SLA check. RDS native backup and custom jobs are still checked.
- Both apply to new installs **and** on upgrade. Turn back on: `UPDATE OPS.mon.Setting SET setting_value = N'1' WHERE setting_name IN ('diff_backup_enabled', 'ola_enabled');` or the switches on the MON Editor Overview page.

## Layout
| Path | What |
|---|---|
| `install/MON_Install.sql` | **Latest installer / upgrader** (built from `src/sql`) |
| `install/MON_Uninstall.sql` | Removes jobs + schema `mon` (WhatIf by default) |
| `src/sql/*.sql` | Source, one file per area; build with `python build/build_install.py` |
| `tools/mon_editor/` | **MON Editor (Python, 5.9)** — desktop console: overview, issues (ack / mute / resolve), check matrix, server checks, settings, global DIFF / Ola switches; SQL login from **AWS Secrets Manager**. See its README |
| `tools/MON-CheckEditor.ps1` | Older Windows PowerShell GUI (still works) |
| `tools/Install-OpsMon.ps1` | **Install / upgrade on many servers in one run**: `servers.json` (copy `servers.sample.json`), login from AWS Secrets Manager / prompt / Windows, per-server `server_label`, PASS = `ReleaseHistory` COMPLETED, stops at the first FAIL, logs in `tools/logs` |
| `reports/MON_Checks_and_Retention.rdl` | SSMS custom report |
| `reports/RCSI_Impact_Report.sql` | **RCSI before/after performance report v2**: same-weekday windows, same-queries index, plain-language findings, blocking by wait type, version store holders / generating tables / fragmentation; result sets in SSMS + HTML emailed through Database Mail to `@Recipients` |
| `docs/MON_Operations_Guide.md` | **Operations:** deploy, SQL Agent jobs, data retention, email schedule (alerts / summary / full report), issue resolution |
| `docs/MON_User_Guide_EN.md` | User guide (English); `MON_User_Guide_RU.md` — Russian |
| `docs/images` | Sample alert / digest emails and screenshots |

## Useful commands
```sql
EXEC OPS.mon.usp_ShowChecks;            -- what is checked, per database
EXEC OPS.mon.usp_ShowEmailStats;        -- how many emails, per day / type / sender
EXEC OPS.mon.usp_SendSummary;           -- short status email now
EXEC OPS.mon.usp_AckIssue @KeyPattern = N'<key>', @Note = N'on it';
EXEC OPS.mon.usp_ShowBackupRetention;   -- backup history, files, retention
EXEC OPS.mon.usp_ShowOlaLog;            -- Ola Hallengren CommandLog
EXEC OPS.mon.usp_ShowTempdb;            -- tempdb / version store details (SSMS)
EXEC OPS.mon.usp_SendTempdbReport @PreviewOnly = 1;   -- the daily "tempdb check" email (sent only when needed), html only
SELECT * FROM OPS.mon.vw_ActiveIssues;  -- open issues now
```
