# OPS.mon 5.11 — SQL Server Monitoring: Operations & User Guide

> **Version:** OPS.mon **5.11.2** · MON Editor **1.1.1** · updated 2026-12-07 · **Database:** OPS · **Schema:** mon · **Platform:** Amazon RDS for SQL Server 2016 SP2+ · **Owner:** DBA team (Aleksey Kokit)<br>**Source, installer, tools:** [github.com/alexhdsale/code-for-sql-server → ops-mon](https://github.com/alexhdsale/code-for-sql-server/tree/main/ops-mon) · **MON Editor download:** [MON-Editor.exe](https://github.com/alexhdsale/code-for-sql-server/releases/latest/download/MON-Editor.exe)

> **At a glance:** OPS.mon watches every SQL Server on RDS from inside the server (schema `mon` in database `OPS`) and mails **only when something changes**: a problem opens, gets worse, or is resolved. It covers backups, blocking, jobs, transactions, storage, tempdb, CPU, I/O, configuration drift and the monitoring itself. A desktop app (MON Editor) shows everything on one screen and switches checks on or off.

# 1. What is new (5.7 → 5.11)

| Version | Date | Change | Why it matters |
|---|---|---|---|
| 5.11.2 | 2026-12-07 | tempdb check mail now lists **every** finding (it showed only one of several). The engine itself is no longer listed as a top tempdb user. | Correct, complete daily mail. |
| 5.11.1 | 2026-12-03 | Fix `Msg 102 … near '^'` in the install-time collection batch; the release gate now fails if that batch did not run. | If a 5.11.0 install printed Msg 102, run the current installer once. |
| 5.11.0 | 2026-12-03 | Installer is **re-runnable on every server**: it keeps the existing `server_label`, mail profile and recipients. It asks for `@NewServerLabel` only on a new server. Lighter upgrade: `DEADLOCK_PRIORITY LOW`, no full error-log read, no forced backup-inventory rebuild, and a timing per step. | One file for all servers, no accidental renames, less load on busy production. |
| 5.10.1 | 2026-12-03 | Quiet install output: no `sysmail_profile` permission message on RDS. `Install-OpsMon.ps1` hides the informational 8153 warnings. | Clean Messages tab. |
| 5.10.0 | 2026-12-03 | **I/O alerts only for sustained pressure**: 200 ms or more for 5 minutes, ONE alert per server, held 15 min. The **daily tempdb email is sent only when needed**, in plain words; the before/after RCSI section is removed. Fixed the TEMPDB collector overflow. | Far fewer emails; each one is actionable. |
| 5.9.0 | 2026-11-30 | Simplified defaults: **DIFF backup check and Ola Hallengren monitoring OFF** by default (global switches `diff_backup_enabled`, `ola_enabled`), also on upgrade. New Python **MON Editor** with AWS Secrets Manager login. | No DIFF / Ola noise on RDS native backups. |
| 5.8.x | 2026-10 | tempdb / version store / RCSI tracking (5-minute samples, top consumers, version generators). Checks TEMPDB_VS, TEMPDB_GROWTH, RCSI. | Visibility into RCSI side effects. |
| 5.7.x | 2026-10 | DIFF backup and CHECKDB checks OFF for new databases. One daily email policy (brief if all good, full if not). | Fewer false alarms. |
| MON Editor 1.1.1 | 2026-12-03 | Ready-made **MON-Editor.exe** (no Python needed), built and tested by GitHub Actions. Fixed "Connection is busy with results for another command". | Runs on a locked-down PC without admin rights. |

# 2. How it works

| Part | What it does | When |
|---|---|---|
| Agent job **MON - Engine** | Blocking sampler every 30 s (fast BLOCKING alert). Every 5 min: all collectors, then the issue engine, then the change-only alert mail. | Starts every minute and runs about 55 min per run. |
| Agent job **MON - Digest & Watchdog** | Watchdog (alerts if the Engine stops), daily digest / summary emails, daily **tempdb check**, history purge every 6 h. | Hourly at :02 |
| Schema `OPS.mon` | Settings (`mon.Setting`), check matrix (`mon.DatabaseCheck`, `mon.ServerCheck`), issues and their history (`mon.Issue`, `mon.IssueChange`), samples, audit log (`mon.CheckChangeLog`), release history. | - |
| Issue lifecycle | OPENED → ESCALATED / DEESCALATED → RESOLVED (after a 10 min grace period, anti-flap) or EXPIRED (events after 24 h). | Each 5-minute cycle |
| Email | **Alert**: only new, escalated or resolved issues. **Daily digest**: brief if all good, full if not. **tempdb check**: only when something needs attention. | Immediately / daily |

# 3. What is monitored

Default state after a 5.11 install. Switch any check per database or per server in MON Editor, or with `usp_SetCheck`.

### Per database

| Check | What it detects | Default | Tuned by |
|---|---|---|---|
| Full backup | Last FULL backup age vs SLA (msdb, RDS native) | **ON** | `full_max_age_minutes` (1440) |
| Diff backup | Last DIFF/FULL age vs SLA | **OFF** global | `diff_backup_enabled` = 1 to use |
| Log backup | Last LOG backup age, broken chain (FULL recovery only) | **ON** | `log_max_age_minutes` (30) |
| Backup retention | History depth, gaps in the chain | **ON** | `backup_retention_target_days` |
| CHECKDB | Last known good DBCC CHECKDB age | **OFF** new DBs | `checkdb_max_age_days` (8) |
| Log used % | Log fullness with the log_reuse_wait reason | **ON** | 80 / 90 % |
| VLF count | Too many virtual log files | **ON** | 1000 |
| File near MAXSIZE | Data/log file close to MAXSIZE | **ON** | 90 % |
| Config drift | Recovery model, compat level, owner, RCSI … changed vs baseline | **ON** | `usp_AcceptConfigBaseline` |
| Best-practice config | AUTO_CLOSE / AUTO_SHRINK ON, PAGE_VERIFY not CHECKSUM | **ON** | - |
| Query Store | Forced READ_ONLY | **ON** | - |
| Blocking | Blocking episode longer than the limit (sampled every 30 s) | **ON** | `blocking_alert_minutes` (10) → CRITICAL |
| Long queries | Request running too long (Agent job steps excluded) | **ON** | 30 / 120 min |
| Open transactions | Idle or long open transaction (locks, log truncation) | **ON** | 15 / 60 min |
| Deadlocks | Each deadlock from system_health | **ON** | `deadlock_severity` (WARNING) |
| I/O latency **(5.10)** | Storage under **sustained** pressure: any file ≥ 200 ms per read or write for ≥ 5 min. ONE server-level issue. | **ON** | `io_latency_warn_ms` 200, `io_pressure_minutes` 5, `io_pressure_hold_minutes` 15 |

### Per server

| Check | What it detects | Default | Tuned by |
|---|---|---|---|
| Database state | Not ONLINE, SINGLE_USER, dropped | **ON** | - |
| Agent job failures | Any SQL Agent job failed or cancelled (mailed again daily until it succeeds) | **ON** | `jobfail_reminder_minutes` (1440) |
| Maintenance job SLA | RDS backup jobs (Ola jobs only if `ola_enabled` = 1) | **ON** | `mon.JobPolicy` |
| Job duration anomaly | Running job far longer than its 30-day median | **ON** | factor 2.0, min 15 min |
| RDS native tasks | RDS backup task failed, cancelled or stuck | **ON** | 4 h |
| SQL error log | 823/824/825, 9002, 17883, severity 20+ … | **ON** | - |
| Failed logins | Burst of failed logins | **ON** | 25 / h |
| Deadlock storm | Many deadlocks in one hour | **ON** | 10 / h |
| CPU | SQL CPU 15-minute average | **ON** | 85 / 95 % |
| Memory grants | Grants pending in consecutive samples | **ON** | - |
| tempdb | tempdb used % of allocated | **ON** | 80 % |
| tempdb version store | Version store share of tempdb, long versioning transactions | **ON** | 50 / 75 %, 30 / 120 min |
| tempdb autogrowth | Autogrowth bursts | **ON** | 10 / h |
| RCSI switched | READ COMMITTED SNAPSHOT turned on/off | **ON** | - |
| Storage | SQL-visible volume free space | **ON** | 15 / 10 % |
| Restart / failover | SQL Server restarted or failed over | **ON** | - |
| Database Mail | Mail items failed or stuck | **ON** | - |
| Ola CommandLog | Failed Ola commands | **OFF** global | `ola_enabled` = 1 to use |

> Switching a check OFF closes its open issues immediately and **silently** (no RESOLVED mail). Every change is audited in `mon.CheckChangeLog` (who, when, old → new).

# 4. Emails you will get

| Email | Sent when | Content |
|---|---|---|
| **[SERVER] CRITICAL/WARNING: …** (alert) | An issue opens, escalates or resolves (WARNING and above). Never repeated while nothing changes. | One line per change: severity, category, what happened, database, first seen. Pre-existing problems found at install time are not mailed; they appear in the digest. |
| **Daily digest / summary** | Once a day (`summary_*`, `full_report_*` settings) | Brief if all good; full report (backups, jobs, storage, top waits, I/O) if not. |
| **[SERVER] tempdb YYYY-MM-DD: …** (5.10) | Daily at 08:00 ET, **only if yesterday had a finding** (`tempdb_report_mode` = issues; `always` = every day) | "What needs attention": what happened / why it matters / what to do. Then the day at a glance (peak vs limit). Then details only for the findings: where row versions came from, who used tempdb, tempdb files. |
| **Slow storage** alert (5.10) | Any file ≥ 200 ms per I/O for ≥ 5 min | ONE alert per episode with the 5 slowest files and what to check (CloudWatch ReadLatency/WriteLatency, DiskQueueDepth, IOPS/throughput limit, heavy jobs). |
| Watchdog | MON - Engine has not completed a cycle for 15 min | CRITICAL: monitoring is not running. |

## Email examples – how to read them

*Screenshots of real mails are on the internal Confluence page.*

### Example 1 – CRITICAL alert (blocking)

| Part | How to read it |
|---|---|
| Subject | `[MS-APP-PROD] CRITICAL: Blocking 5h 04m – session 328 (sql_ms_admin) blocking 11 session(s) in FrontOffice …`: server, worst severity, the top line. "(+N more)" means more lines inside. |
| Red banner | CRITICAL in this mail; orange = WARNING only; green = only RESOLVED lines. "7 changes" = lines in this mail. |
| **New / escalated** | Only what opened or got worse since the last mail. Each line: severity, NEW/ESCALATED, category, what happened, database, first seen / open for. |
| Blocking line | **Head** = the blocker (status, open transactions and since when, host, program). **Wait** = what the victims wait on: `LCK_M_X on APPLICATION: …[<resource>]` is an `sp_getapplock` application lock, not a table lock. **Head SQL** = what the blocker runs. Here two loader sessions held exclusive applocks with `@LockTimeout = -1` (wait forever) for 5 h, so 10–11 sessions queued behind each. |
| ERRORLOG lines | `FlushCache: cleaned up … bufs … in 81474 ms`: a checkpoint took 80–100 s, which means the storage was slow at 04:49–04:57. Compare with the Slow storage alert and the CloudWatch WriteLatency at that time. |
| TEMPDB line | *Transaction holding the version store for 1h 19m*: an open transaction keeps row versions in tempdb. Commit it or ask the owner to. |
| **Resolved** | Issues that were mailed before and are now clear, with how long they were open. No further mail for them. |
| What to do | Look at the head session first: `EXEC sp_WhoIsActive @get_locks = 1;`. Kill it only with the owner's OK. To silence a known window: `EXEC OPS.mon.usp_MuteIssue @KeyPattern = N'BLOCKING:%', @Hours = 4, @Reason = N'nightly load';` |

### Example 2 – daily tempdb check (5.10+)

| Part | How to read it |
|---|---|
| Subject | `[MS-APP-PROD] tempdb 2026-12-03: tempdb disk 157 ms`: the day checked and the findings in short. No mail = tempdb was healthy. |
| What needs attention | One row per finding: what happened, why it matters, what to do. Here tempdb **writes averaged 157 ms** per I/O (healthy < 20 ms), and **one session used 90.65 GB = 66 %** of tempdb. Before 5.11.2 the mail could list only one of several findings; it now lists them all. |
| The day at a glance | The peak of each metric against its limit; **CHECK** marks the ones over the limit. |
| Who used tempdb | The biggest tempdb users of the day, with login, host, program and statement. Here: an ad-hoc SSMS query (`SELECT TOP 1000 * … ORDER BY <unindexed column>` → a 90 GB sort spill; an index on that column fixes it) and a Tableau report (39 GB). SQL Agent loop jobs (one session that runs for hours) can show large cumulative numbers. |

> Every email ends with `SELECT * FROM OPS.mon.vw_ActiveIssues;`. The same issues are in MON Editor → **Issues**, where you can acknowledge, mute or resolve them.

# 5. Install / upgrade

> **Re-runnable (5.11):** the same `MON_Install.sql` runs on every server. A server that already runs OPS.mon **keeps** its `server_label`, mail profile and recipients. Only a **new** server needs its name in the first line. Without it, the script stops at once and changes nothing.

```sql
DECLARE @NewServerLabel nvarchar(128) = N'MS-APP-PROD';   /* <<< new server only (first line of MON_Install.sql) */
```

### Option A – SSMS, one server

1. Download [install/MON_Install.sql](https://github.com/alexhdsale/code-for-sql-server/blob/main/ops-mon/install/MON_Install.sql) (or the repo ZIP).
2. Connect to the RDS endpoint with the master login, open the file, and press **F5** (whole file).
3. The last Messages line must read: `MON 5.11.2 installed: self-test passed (0 warning(s)). Engine resumed …`
4. Order: **STG first**, then PROD.

### Option B – many servers: Install-OpsMon.ps1

```powershell
cd <repo>\ops-mon\tools
copy servers.sample.json servers.json          # endpoint, server_label (used for NEW servers only), auth, secret_id
aws sso login --profile DBA-Access-783288634465   # when "auth": "secret"
powershell -ExecutionPolicy Bypass -File .\Install-OpsMon.ps1 -WhatIf         # connect + show version and label only
powershell -ExecutionPolicy Bypass -File .\Install-OpsMon.ps1 -Only MS-APP-STG
powershell -ExecutionPolicy Bypass -File .\Install-OpsMon.ps1                 # all servers, stops at first FAIL
```

PASS means `mon.ReleaseHistory` shows the new version as COMPLETED. Logs are written to `tools\logs\<server>_<time>.log`.

### Expected install messages (all harmless)

| Message | Meaning |
|---|---|
| `server_label = 'MS-APP-PROD' (kept from OPS.mon.Setting)` | The existing name is kept (5.11). |
| `Job 'MON - Engine' stopped successfully` | The engine is paused for the upgrade and restarts within 1 minute. |
| `Warning: Null value is eliminated by an aggregate …` | Informational message 8153 from the first collection. Not an error. Hidden by Install-OpsMon.ps1. |
| `initial collection: … N s` | The duration of each install step (5.11), to spot a slow one. |

### Verify after install

```sql
SELECT TOP (3) version, status, started_server_time, selftest_errors, selftest_warnings
FROM OPS.mon.ReleaseHistory ORDER BY release_id DESC;                    -- 5.11.2 COMPLETED
SELECT setting_name, setting_value FROM OPS.mon.Setting
WHERE setting_name IN ('server_label','engine_enabled','diff_backup_enabled','ola_enabled','io_latency_warn_ms','tempdb_report_mode');
SELECT TOP (4) j.name, a.start_execution_date, a.stop_execution_date        -- Engine running = empty stop date
FROM msdb.dbo.sysjobactivity a JOIN msdb.dbo.sysjobs j ON j.job_id = a.job_id
WHERE j.name LIKE 'MON - %' ORDER BY a.start_execution_date DESC;
```

# 6. MON Editor – the dashboard

A Windows desktop console for OPS.mon, laid out like the PowerShell Check Editor, plus an **Overview dashboard** and an **Issues** tab. It needs **no Python and no admin rights**: download [**MON-Editor.exe**](https://github.com/alexhdsale/code-for-sql-server/releases/latest/download/MON-Editor.exe) (one file, about 75 MB) and run it. It needs Microsoft ODBC Driver 17 or 18 for SQL Server, which SSMS 19+ installs. If SmartScreen warns, choose More info → Run anyway (the build is unsigned).

![editor_overview.png](https://raw.githubusercontent.com/alexhdsale/code-for-sql-server/main/ops-mon/docs/images/editor/editor_overview.png)

| Tab | What you see / do |
|---|---|
| **Overview** (dashboard) | KPIs (open issues by severity, databases, last engine cycle), **global switches** for DIFF backups and Ola, collector health, the last 7 days of activity. |
| Databases | Check matrix per database: green **ON**, red **OFF**, grey **n/a** (not monitored, SIMPLE recovery for log backups, or turned off by a global switch), orange **ON *** = changed but not applied. Also shows the last good CHECKDB and its source. |
| Server checks | The server-level checks on / off. |
| Settings | Every `mon.Setting` value, typed and validated (an int field only accepts numbers). |
| Backup retention | Totals and per database / type; *Live* = read from msdb now. |
| Ola CommandLog | Ola history (when `ola_enabled` = 1). |
| Emails | Sent mail statistics (per day, per type). |
| Change log | Audit of every check / setting change. |
| **Issues** | Open issues with detail; **acknowledge**, un-acknowledge, **mute** for N hours, **resolve**. |

![editor_databases.png](https://raw.githubusercontent.com/alexhdsale/code-for-sql-server/main/ops-mon/docs/images/editor/editor_databases.png)

**How to change something:** select cells, click **Check selected** / **Uncheck selected** (or click a badge), then **APPLY (n)** (Ctrl+S). Everything is saved in **one transaction**. If someone else changed the same row since you loaded it, nothing is saved and you are told why (optimistic concurrency). Refresh = F5; ◐ = dark theme.

<details><summary>Screenshots: pending change, Issues, Settings, Server checks, Retention, dark theme</summary>

![editor_databases_pending.png](https://raw.githubusercontent.com/alexhdsale/code-for-sql-server/main/ops-mon/docs/images/editor/editor_databases_pending.png)

![editor_issues.png](https://raw.githubusercontent.com/alexhdsale/code-for-sql-server/main/ops-mon/docs/images/editor/editor_issues.png)

![editor_settings.png](https://raw.githubusercontent.com/alexhdsale/code-for-sql-server/main/ops-mon/docs/images/editor/editor_settings.png)

![editor_server_checks.png](https://raw.githubusercontent.com/alexhdsale/code-for-sql-server/main/ops-mon/docs/images/editor/editor_server_checks.png)

![editor_retention.png](https://raw.githubusercontent.com/alexhdsale/code-for-sql-server/main/ops-mon/docs/images/editor/editor_retention.png)

![editor_databases_dark.png](https://raw.githubusercontent.com/alexhdsale/code-for-sql-server/main/ops-mon/docs/images/editor/editor_databases_dark.png)

</details>

### Login from AWS Secrets Manager (one-time setup, no admin rights)

1. The AWS CLI is already on the PC (`aws --version`). Open **cmd** or a normal PowerShell window; *PowerShell ISE does not work* ("No Windows console found").
2. Run `aws configure sso` and answer: session name `mio`; start URL `https://d-90676934b5.awsapps.com/start` (only up to `/start`); region `us-east-1`; scopes: Enter; approve in the browser; account **783288634465**, role **DBA-Access**; region `us-east-1`; profile name: accept `DBA-Access-783288634465`.
3. In MON Editor, open **Profiles… → + New** and fill in: Name `MS-APP-PROD`; **Endpoint empty** (the host comes from the secret); Database `OPS`; Login **AWS Secrets Manager**; Secret `/prod/cf-secretrds-rds-inv-ms-mssql-dbsecret`; AWS profile `DBA-Access-783288634465`; Region `us-east-1`.
4. Click **Test secret** (expect "OK – login …"), then **Save profile**, then **Connect**.
5. Daily, when the SSO session expires: `aws sso login --profile DBA-Access-783288634465`.

> The password is read at connect time with **your own** AWS identity, kept in memory only (max 15 min) and never written to disk. IAM decides who may read the secret; CloudTrail logs every read. After a secret rotation nothing needs changing. Profiles are stored in `%APPDATA%\MON\mon_editor.json`, without passwords. Least-privilege alternative: `tools/mon_editor/aws/opsmon_editor_login.sql` + `iam_policy_read_mon_secret.json`.

The legacy **PowerShell MON Check Editor** (`tools/MON-CheckEditor.ps1`, SQL login) still works and needs no ODBC driver.

# 7. Daily operations (T-SQL)

```sql
SELECT * FROM OPS.mon.vw_ActiveIssues;                                   -- what is open now
EXEC OPS.mon.usp_ShowChecks;                                             -- the check matrix
EXEC OPS.mon.usp_SetCheck @Database = N'MIO_LOAD', @Check = 'LOG', @Enabled = 0, @Notes = N'SIMPLE by design';
EXEC OPS.mon.usp_AckIssue   @KeyPattern = N'BACKUP:LOG:ops', @Note = N'on it';      -- stop reminders
EXEC OPS.mon.usp_MuteIssue  @KeyPattern = N'LONGQ:%', @Hours = 4, @Reason = N'ETL window';
EXEC OPS.mon.usp_ResolveIssue @KeyPattern = N'JOBFAIL:%', @Note = N'fixed, re-run OK';
EXEC OPS.mon.usp_AcceptConfigBaseline @DatabaseName = N'MyDb';          -- accept an intended config change
EXEC OPS.mon.usp_SendSummary;                                            -- short status mail now
EXEC OPS.mon.usp_SendTempdbReport @PreviewOnly = 1;                     -- tempdb check (html), yesterday
EXEC OPS.mon.usp_ShowTempdb;                                             -- tempdb / version store details
EXEC OPS.mon.usp_ShowBackupRetention;                                    -- backup history / retention grid
UPDATE OPS.mon.Setting SET setting_value = N'0' WHERE setting_name = 'engine_enabled';   -- pause monitoring
```

# 8. Key settings

| Setting | Default | Meaning |
|---|---|---|
| `server_label` | (set at first install) | Name in every mail subject. Never overwritten by the installer (5.11). |
| `alert_recipients` / `report_recipients` | DBA mailbox | Seeded only when missing. |
| `mail_profile` | Notifications | Database Mail profile. |
| `diff_backup_enabled` / `ola_enabled` | 0 / 0 | Global switches (5.9). |
| `io_latency_warn_ms` | 200 | I/O ms per read or write that counts as pressure (5.10). |
| `io_pressure_minutes` / `io_pressure_hold_minutes` / `io_pressure_min_ios` | 5 / 15 / 100 | Sustain, hold-open and minimum I/O for IOLAT. |
| `tempdb_report_mode` | issues | `issues` = mail only when needed; `always` = daily. |
| `tempdb_used_warn_pct` · `tempdb_vs_warn_pct` · `vs_tran_warn_minutes` | 80 · 50 · 30 | tempdb findings. |
| `tempdb_session_warn_pct` · `tempdb_latency_warn_ms` | 50 · 20 | tempdb findings (5.10). |
| `blocking_alert_minutes` | 10 | Blocking → CRITICAL. |
| `open_tran_warn_minutes` / `_crit_` | 15 / 60 | Open transaction WARNING / CRITICAL. |
| `resolve_grace_minutes` | 10 | Anti-flap before RESOLVED. |
| `engine_enabled` | 1 | 0 = pause the engine. |

# 9. Troubleshooting

| Symptom | Cause / fix |
|---|---|
| Install stops: *"OPS.mon has no server_label on … yet"* | New server. Set `@NewServerLabel` in the first line and run it again. Nothing was changed. |
| Wrong name in mail subjects (e.g. MS-APP-STG on PROD) | Installers before 5.11 force-applied the label. Fix once: `UPDATE OPS.mon.Setting SET setting_value = N'MS-APP-PROD' WHERE setting_name = 'server_label';` |
| MON Editor: "No AWS credentials found for profile …" / "could not be found" | Run `aws configure sso` in cmd (not ISE), then `aws sso login --profile DBA-Access-783288634465`. Restart MON Editor so it re-reads the profiles. |
| MON Editor: "Connection is busy with results for another command" | Fixed in 1.1.1. Download the latest exe. |
| SSMS: "The connection is broken and recovery is not possible" | A client-side network drop (VPN / AWS idle timeout) on an idle window. Reconnect. The installer kills no sessions; it only stops the MON - Engine job. |
| "mail_profile check skipped: SELECT permission denied on sysmail_profile" | The RDS master user cannot read that msdb table. Fixed in 5.10.1. Mail works. |
| SELF alert "Monitoring collector failing: TEMPDB – Arithmetic overflow" | Fixed in 5.10.0 (large version store). |
| Too many "Slow I/O" mails | Upgrade to 5.10+: one alert per sustained episode (≥ 200 ms for ≥ 5 min). |
| No tempdb email any more | By design since 5.10: it is sent only when something needs attention. Set `tempdb_report_mode` = `always` for a daily mail. |

# 10. Files

| File | Purpose |
|---|---|
| [install/MON_Install.sql](https://github.com/alexhdsale/code-for-sql-server/blob/main/ops-mon/install/MON_Install.sql) | Installer / upgrader (idempotent, run the whole file). Built from `src/sql/*.sql`. |
| tools/Install-OpsMon.ps1 + servers.sample.json | Install on many servers in one run (STG first, stop on failure, logs). |
| [MON-Editor.exe](https://github.com/alexhdsale/code-for-sql-server/releases/latest/download/MON-Editor.exe) (Releases) · tools/mon_editor/ | Python desktop console (dashboard) – exe built by GitHub Actions. |
| tools/MON-CheckEditor.ps1 | Legacy PowerShell check editor. |
| docs/MON_User_Guide_EN.md / _RU.md, docs/MON_Operations_Guide.md | Detailed guides. |
| CHANGELOG.md | Full version history. |
