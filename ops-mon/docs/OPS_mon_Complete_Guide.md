# OPS.mon — Complete Guide (OPS.mon 5.13 · MON Editor 2.4)

OPS.mon is a SQL Server monitoring, alerting and self-healing solution that lives **inside each SQL Server** (database `OPS`, schema `mon`) and is operated from one Windows program, **MON Editor** (`MON-Editor.exe`). It was built for Amazon RDS for SQL Server and works on EC2 / on-premises SQL Server 2016 SP2 or later.

> Short introduction for managers and DBAs: [OPS_mon_Introduction.md](OPS_mon_Introduction.md). Runbooks for every check: [OPS_mon_Runbooks.md](OPS_mon_Runbooks.md). Release notes: [../CHANGELOG.md](../CHANGELOG.md).

---

## Contents

1. [What it does](#1-what-it-does)
2. [Architecture](#2-architecture)
3. [Install, upgrade, uninstall](#3-install-upgrade-uninstall)
4. [The engine and the jobs](#4-the-engine-and-the-jobs)
5. [Checks](#5-checks)
6. [Issues and their life cycle](#6-issues-and-their-life-cycle)
7. [Emails](#7-emails)
8. [Diagnose and runbooks](#8-diagnose-and-runbooks)
9. [Backup retention](#9-backup-retention)
10. [Configuration drift](#10-configuration-drift)
11. [DDL change tracking](#11-ddl-change-tracking)
12. [Self-healing](#12-self-healing)
13. [Settings reference](#13-settings-reference)
14. [MON Editor](#14-mon-editor)
15. [AWS: Secrets Manager, SSO, accounts](#15-aws-secrets-manager-sso-accounts)
16. [Security and permissions](#16-security-and-permissions)
17. [Troubleshooting](#17-troubleshooting)
18. [T-SQL reference](#18-t-sql-reference)

---

## 1. What it does

| Area | What OPS.mon gives you |
|---|---|
| **Detection** | 30+ checks: backups (FULL / DIFF / LOG, retention, chain breaks), CHECKDB, log and file capacity, VLFs, blocking, long queries, open transactions, deadlocks, I/O latency, CPU, memory grants, tempdb, storage, SQL Agent jobs, RDS tasks, error log, failed logins, Database Mail, configuration drift and best practice, Query Store, Ola Hallengren CommandLog. |
| **Alerting** | Change-only email: a mail when something opens, escalates or resolves - never the same state twice. Daily report, short summary, tempdb check, weekly heartbeat. |
| **Explaining** | Every alert carries the next step and a one-line command (`usp_Diagnose`) that returns live data for that problem; a runbook per check with a fix template. |
| **Auditing** | Who changed which check / setting (`mon.CheckChangeLog`); who created / altered / dropped which object (`mon.DdlEvent`); configuration drift with the person who ran ALTER DATABASE. |
| **Self-healing** | Disabled jobs are re-enabled, a stopped engine / DDL capture / Database Mail is restarted, automatically every hour and on every MON Editor connect. |
| **Operating** | MON Editor: one exe for every server and AWS account - checks matrix, settings, issues workflow, reports in real time, runbooks, fleet view, SQL deploy, install / upgrade, Secrets Manager logins without passwords. |

---

## 2. Architecture

```
            +-------------------------- each SQL Server (RDS) -----------------------------+
            |  database OPS, schema mon                                                     |
            |    tables:  Setting, DatabaseCheck, ServerCheck, Issue, IssueChange, ...      |
 SQL Agent  |    procs:   usp_EngineLoop, usp_Collect*, usp_EvaluateIssues, usp_Send*,      |
 "MON -     |             usp_Diagnose, usp_SelfHeal, ...                                   |
  Engine" --+--> every 30 s: blocking sample  /  every 5 min: collect, evaluate, alert mail   |
 "MON -     |                                                                               |
  Digest &  +--> hourly: daily report / summary / tempdb check, self-heal, purge, watchdog    |
  Watchdog" |    XE session MON_DDL (ring buffer) -> DDL changes                           |
            +---------------------------^---------------------------------------------------+
                                        | ODBC (TLS), login from AWS Secrets Manager
                          MON Editor (MON-Editor.exe on the DBA's PC)
                          AWS IAM Identity Center (SSO): RDS list, secrets, accounts
```

* **Nothing outside schema `mon`** except the two Agent jobs and the Extended Events session `MON_DDL`. OPS.monitor (rev 4) can run side by side.
* **No agents, no extra servers, no Lambda.** The engine is T-SQL in SQL Agent; the editor talks to SQL Server directly.
* **Collected data** is kept 90 days by default (per-area settings), DDL history 400 days, audit of monitoring changes 360 days.

---

## 3. Install, upgrade, uninstall

### Install or upgrade (recommended: from MON Editor)

1. MON Editor → pick the server → **Connect**. A server without OPS.mon still connects and opens the **Doctor**.
2. **Emails → Mail setup**: choose an existing Database Mail profile, or create one (copy SMTP settings from another server, type only the SMTP password). Then **Delivery test**.
3. **Doctor → Install / upgrade OPS.mon**, type the server label (e.g. `ENT-PROD`, used in every mail subject). The installer is built into the exe.

### Install from SSMS

1. Download [`install/MON_Install.sql`](../install/MON_Install.sql).
2. New server only: set line 9 `DECLARE @NewServerLabel nvarchar(128) = N'ENT-PROD';`
3. Run it (F5) as the RDS master user or a sysadmin. It creates database `OPS` if missing.

### What the installer guarantees

* **Re-runnable:** an existing server label, mail profile, recipients and every check / setting you changed are kept.
* **Release gate:** the engine is paused during the install and resumed only when `mon.usp_SelfTest` passes. A failed self-test prints the ERROR rows and leaves the engine paused (`mon.ReleaseHistory` shows FAILED). Most common: the Database Mail profile is missing.
* **Light:** `SET DEADLOCK_PRIORITY LOW`, no forced rebuild of history; runs in 1–3 minutes.

### Uninstall

[`install/MON_Uninstall.sql`](../install/MON_Uninstall.sql): `@WhatIf = 1` lists what would be dropped; `@Confirm = 'REMOVE MON'` and `@WhatIf = 0` removes the jobs, the `MON_DDL` session and schema `mon`. Database Mail, Ola and msdb history are not touched.

---

## 4. The engine and the jobs

| Job | Schedule | What it does |
|---|---|---|
| **MON - Engine** | every minute (one run loops ~55 min) | Every `sample_interval_seconds` (30): blocking sampler + fast blocking alert. Every `collect_interval_minutes` (5): all collectors (databases, backups, agent, events, perf, tempdb, DDL), `usp_EvaluateIssues`, change-only alert mail. Error log every 15 min. |
| **MON - Digest & Watchdog** | hourly at :02 | Backup inventory snapshot, dead-man switch (engine stale → CRITICAL), `usp_SelfHeal`, scheduled emails (daily report / summary / heartbeat), tempdb check, purge every 6 h. |

`engine_enabled = 0` pauses the engine gracefully (installer uses it during upgrades). Collector health: `mon.ComponentStatus` (Overview tab → Collector health).

---

## 5. Checks

Database checks can be switched per database (Databases tab, `mon.DatabaseCheck`); server checks per server (Server checks tab, `mon.ServerCheck`). Thresholds are settings (section 13). Runbook for each: [OPS_mon_Runbooks.md](OPS_mon_Runbooks.md).

| Check | Scope | Raises when | Tuned by |
|---|---|---|---|
| FULL / DIFF / LOG backup | DB | last backup older than the SLA; LOG not applicable in SIMPLE | `full_max_age_minutes`, `diff_max_age_minutes`, `log_max_age_minutes`, `diff_backup_enabled` |
| Backup retention | DB | history shorter than target (SHORT), lifecycle shorter than target (POLICY), LOG chain broken after the newest FULL (GAPS, CRITICAL) | `backup_retention_target_days`, per-DB `retention_days` |
| CHECKDB | DB | last known good CHECKDB older than the SLA | `checkdb_max_age_days` |
| Log used % | DB | log fullness with log_reuse_wait reason | `log_used_warn_pct`, `log_used_crit_pct` |
| VLF count | DB | too many virtual log files | `vlf_warn_count` |
| File near MAXSIZE | DB | file at % of MAXSIZE | `file_near_max_pct` |
| Config drift | DB | watched setting differs from baseline | accept with `usp_AcceptConfigBaseline` |
| Best-practice config | DB | AUTO_CLOSE / AUTO_SHRINK on, PAGE_VERIFY not CHECKSUM | – |
| Query Store | DB | forced READ_ONLY | – |
| Blocking | DB | episode longer than threshold (sampled every 30 s) | `blocking_alert_minutes` |
| Long queries | DB | request runs longer than warn / crit | `long_query_warn_minutes`, `long_query_crit_minutes` |
| Open transactions | DB | transaction open longer than warn / crit | `open_tran_warn_minutes`, `open_tran_crit_minutes` |
| Deadlocks | DB | each deadlock (system_health) | `deadlock_severity` |
| I/O latency | DB/server | file latency ≥ limit sustained N minutes | `io_latency_warn_ms`, `io_pressure_minutes` |
| Database state | server | not ONLINE, SINGLE_USER, dropped | – |
| Agent job failures | server | any job failed / cancelled (re-mailed daily until fixed or acknowledged) | `jobfail_reminder_minutes` |
| Maintenance job SLA | server | Ola / RDS backup jobs late, disabled, missing | – |
| Job duration anomaly / job blocked | server | running job ≫ 30-day median, or its session blocked ≥ 5 min; the issue names the wait, the head blocker and both statements | `job_duration_factor`, `job_blocked_minutes` |
| RDS native tasks | server | backup / restore task failed or stuck | `rds_task_stuck_hours` |
| SQL error log | server | 823/824/825, 9002, 17883, severity ≥ 20 … | – |
| Failed logins | server | burst per hour | `failed_login_warn_per_hour` |
| Deadlock storm | server | many deadlocks in an hour | `deadlock_storm_per_hour` |
| CPU | server | 15-min average SQL CPU | `cpu_warn_pct`, `cpu_crit_pct` |
| Memory grants | server | grants pending in consecutive samples | – |
| tempdb | server | used % of allocated | `tempdb_used_warn_pct` |

> **Cost of the tempdb collector (5.13.2):** objects producing row versions are ranked with `sys.dm_tran_top_version_generators`, which reads every row version. It runs only when the version store is ≤ `tempdb_generators_max_vs_mb` (1024), at most every `tempdb_generators_every_minutes` (60), and pauses itself for 24 h when slower than `tempdb_generators_max_seconds` (30). Above the limit the per-database version store size is stored instead.

| Storage | server | volume free % | `storage_free_warn_pct`, `storage_free_crit_pct` |
| Restart / failover | server | SQL Server restarted | – |
| Database Mail | server | items failed / stuck | – |
| Ola CommandLog | server | failed Ola commands (only with `ola_enabled = 1`) | `ola_enabled` |

---

## 6. Issues and their life cycle

Every finding becomes an **issue** with a stable key (e.g. `BACKUP:LOG:FrontOffice`, `BLOCKING:FrontOffice:254`).

```
OPENED (NEW) ──► ACKNOWLEDGED (owner on it, no reminders) ──► RESOLVED (condition gone for resolve_grace_minutes)
     │                      ▲
     └──► MUTED (N hours) ──┘              events (deadlock, job failure, error log) EXPIRE after event_lookback_hours
```

* **Acknowledge / un-acknowledge / mute / resolve / diagnose**: MON Editor Issues tab, or `usp_AckIssue`, `usp_MuteIssue`, `usp_ResolveIssue`, `usp_Diagnose`.
* Switching a check off closes its open issues immediately and silently (`usp_CloseDisabledIssues`).

---

## 7. Emails

| Mail | When | To |
|---|---|---|
| **Alert** | an issue opens / escalates / resolves at or above `alert_min_severity` (change-only). Each row shows **Next step** and **More info: `EXEC OPS.mon.usp_Diagnose @IssueKey = N'…';`** | `alert_recipients` |
| **Daily report** (full) | `daily_email_mode = AUTO`: once a day when something is open or changed | `report_recipients` |
| **Daily summary** (short) | AUTO: when everything is fine | `summary_recipients` (empty = report) |
| **tempdb check** | only when yesterday had a tempdb finding | `tempdb_report_recipients` |
| **Heartbeat** | weekly on `heartbeat_weekday`, even with no changes | `report_recipients` |

MON Editor **Emails tab**: test button for every mail and sample alerts (sent with `[TEST]`), **Recent / now** (last 1–24 h only, current activity, or both — real reports), **Recipients**, **Mail setup**, delivery tracking until SENT / FAILED.

---

## 8. Diagnose and runbooks

* **`EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>';`** — read-only, safe on production. Returns (1) the issue and its runbook (first step, steps, fix template with the database filled in) and (2…n) live data for that check: e.g. blocking chain + open transactions + recent episodes; log space + VLFs + oldest transaction; backup history + RDS task status; top CPU / I/O statements; tempdb consumers; failed job steps with messages; Database Mail event log.
* Without an issue: `EXEC OPS.mon.usp_Diagnose @Check = 'LOGUSED', @Database = N'PSA';`
* **MON Editor Issues tab** (2.6): column *Diagnose (SSMS)* has the ready command for every issue; double-click a row = its runbook (causes, best fix, prevention) + live diagnosis in the Runbooks tab.
* **Every issue in every mail (alert, digest, summary) carries a `▶ Diagnose + runbook` link** (5.13.1) and the SSMS command next to it. The link (`monedit://diagnose?server=…&key=…&db=…`) opens MON Editor, connects to that server (matched by server label / saved name) and runs the diagnosis in the Runbooks tab. MON Editor registers the link for the current Windows user on every start (no admin rights). Outlook may ask once to allow the link; web mail that strips custom links still shows the SSMS command. In MON Editor: double-click an issue = diagnose; *Copy diagnose command* puts the `EXEC` on the clipboard.
* **`SELECT * FROM OPS.mon.Runbook;`** — one runbook per check. Fix templates are never executed automatically.
* **MON Editor**: Issues tab → **Diagnose / runbook**, or the **Runbooks** tab (pick a check, Run diagnosis, results per result set, **Open fix in Deploy SQL**, Save / email the result).

---

## 9. Backup retention

Sources: msdb backup history, RDS native task status (~36 days), RDS automated log backups (`rds_fn_list_tlog_backup_metadata`), Ola CommandLog. Per database and backup type the source with the most rows is used.

| Status | Meaning | Alert |
|---|---|---|
| OK | history ≥ target | – |
| SHORT | history shorter than target | WARNING |
| POLICY | declared storage lifecycle shorter than target | WARNING |
| NONE | no backups of an enabled type | WARNING |
| **GAPS** | the **LOG chain is broken (LSN) after the newest FULL** — point-in-time restore impossible until a new FULL | **CRITICAL** |

Slow intervals (a late LOG, a missed FULL) and breaks already closed by a later FULL are shown as history only (`Gaps (history)`), never alerted. Copy-only log backups are ignored for the chain.

---

## 10. Configuration drift

Watched per database: recovery model, compatibility level, owner, page verify, auto close, auto shrink, read only, RCSI, snapshot isolation, user access. The first value seen becomes the baseline. A different value opens `DRIFT:<db>:<property>` (WARNING).

* See it: MON Editor **Config drift** tab or `EXEC OPS.mon.usp_ShowConfigDrift @OnlyDrift = 1;` — baseline, now, since when, **who last ran ALTER DATABASE** (from DDL tracking).
* Intended change: **Accept** (or `EXEC OPS.mon.usp_AcceptConfigBaseline @DatabaseName = N'<db>';`).

---

## 11. DDL change tracking

`mon.DdlEvent`: who created / altered / dropped what, in which database, when, from which host and application, with the statement. Setting **`ddl_sources = AUTO`** reads every source that exists; the same change is stored once (best source first):

| Source | Gives | Who / statement |
|---|---|---|
| XE `MON_DDL` (own session, ring buffer) | every object change | login, host, app, statement |
| XE_OTHER | other running XE sessions with object events (ring buffer / .xel) | as captured |
| AUDIT | running SQL Server Audit files: objects, permissions, principals, role members | login, statement |
| TRACE | default trace: objects + logins, users, role membership, GRANT / DENY / REVOKE | login, host, app |
| ERRORLOG | "Setting database option … for database …" | – |
| SNAPSHOT | sys.objects of every database compared every 15 min | – |

Index maintenance (ALTER INDEX REBUILD / REORGANIZE) is ignored by default (`ddl_ignore_index_maintenance`). Read: MON Editor **DDL changes** tab or `EXEC OPS.mon.usp_ShowDdlEvents @Hours = 168, @Database = NULL, @Login = NULL;`

---

## 12. Self-healing

`mon.usp_SelfHeal` (hourly, and MON Editor Doctor on connect):

| Problem | Automatic action |
|---|---|
| MON job disabled | enabled again (unless the engine is paused on purpose) |
| Engine heartbeat stale | `MON - Engine` started |
| `MON_DDL` missing / stopped | re-created / started |
| Database Mail queue stopped | `sysmail_start_sp` |
| Failed install, paused engine, mail failures, failing collectors | reported (needs a person) |

Every repair is logged in `mon.SelfHealLog` (Doctor tab).

---

## 13. Settings reference

All settings live in `mon.Setting` (MON Editor Settings tab; **★ Important** filter for the ones changed most; every change audited in the Change log). The Help tab (F1) lists every setting with its current value and description. Most used:

| Setting | Default | Meaning |
|---|---|---|
| `server_label` | (install) | name in every subject |
| `mail_profile` | Notifications | Database Mail profile |
| `alert_recipients` / `report_recipients` / `summary_recipients` / `tempdb_report_recipients` | – | mail lists (`;`) |
| `alert_min_severity` | CRITICAL | below this, changes go to the daily report only |
| `daily_email_mode`, `full_report_hours_local` | AUTO, 8 | daily mail logic and hour |
| `engine_enabled` | 1 | 0 = engine paused |
| `blocking_alert_minutes` | 10 | blocking alert |
| `long_query_warn_minutes` / `_crit_` | 30 / 120 | long requests |
| `log_used_warn_pct` / `_crit_` | 80 / 90 | log fullness |
| `io_latency_warn_ms`, `io_pressure_minutes` | 200, 5 | I/O pressure |
| `cpu_warn_pct` / `_crit_` | 85 / 95 | CPU |
| `diff_backup_enabled`, `ola_enabled` | 0, 0 | global switches |
| `ddl_sources`, `ddl_capture` | AUTO, AUTO | DDL tracking |
| `history_retention_days`, `retention_ddl_days` | 90, 400 | data kept |
| `display_time_zone` | Eastern Standard Time | times in mails and the editor |

---

## 14. MON Editor

Download: <https://github.com/alexhdsale/code-for-sql-server/releases/latest/download/MON-Editor.exe> (single file, no install, no admin; needs ODBC Driver 18/17 for SQL Server — SSMS installs it). Settings are stored in `%APPDATA%\MON\mon_editor.json` (no passwords).

| Tab / button | Purpose |
|---|---|
| **Find servers / AWS accounts / Secret…** | every SQL Server of every AWS account of your SSO sign-in with its secret; re-read a rotated secret; copy password (clipboard cleared after 30 s) |
| **Databases / Server checks** | check matrix (ON / OFF / n/a), bulk check / uncheck, APPLY in one audited transaction |
| **Settings** | every setting, typed validation, ★ Important filter |
| **Backup retention / Ola CommandLog** | history depth, chain breaks, files; Ola commands and errors |
| **Emails** | test buttons, Recent / now reports, Recipients, Mail setup, mail statistics |
| **Change log** | who changed which check / setting |
| **Issues** | open issues; Diagnose / runbook, Acknowledge, Mute, Resolve |
| **Overview** | KPIs, engine, global switches, collector health, last 7 days |
| **Reports** | real mails rendered now and live pages (Last 6 hours, Current activity, Blocking now, Activity now, Open issues, Backup retention, Config drift, DDL, Server health) with auto-refresh, Save HTML, Email it |
| **Runbooks** | runbook per check, Run diagnosis (usp_Diagnose) with result grids, Open fix in Deploy SQL |
| **Fleet** | every saved server at a glance: critical / warning / engine / version / heartbeat; double-click to connect |
| **Config drift** | baseline vs now, who altered, Accept |
| **DDL changes** | who changed what, sources in use |
| **Deploy SQL** | run a script (GO batches) on one or many servers, results per server, local deploy log |
| **Doctor** | checks + **Fix all** (automatic on connect), Install / upgrade, Resume engine, Run self-test, Mail setup |
| **Help (F1)** | every check, counter, email and the live settings |

---

## 15. AWS: Secrets Manager, SSO, accounts

* MON Editor reads the SQL login from **AWS Secrets Manager** with *your* AWS identity (IAM Identity Center / SSO profile). The password stays in memory (15 min) and is never written to disk. A login failure drops the cached copy (rotation).
* **Expired SSO session**: MON Editor runs `aws sso login` itself — a browser page opens, click **Allow**.
* **AWS accounts…** lists every account of your SSO sign-in (Production, Stage, QA, Dev …), adds a profile per account to `~/.aws/config` (backup `config.mon-backup`) and **Find servers** searches the ticked accounts. Servers show their account: `AB-STG [Stage]`.
* **Permissions** in every searched account: `rds:DescribeDBInstances`, `secretsmanager:ListSecrets`, `secretsmanager:GetSecretValue`, `kms:Decrypt` on the secrets' KMS keys.
* First setup on a PC (once): `aws configure sso` (start URL of your access portal, region us-east-1). The Windows AWS CLI v2 MSI needs no admin when installed per user.

---

## 16. Security and permissions

* SQL: the installer needs the RDS master user (or sysadmin). Day-to-day MON Editor use can run with a least-privilege login (`tools/mon_editor/aws/opsmon_editor_login.sql`).
* All editor writes are parameterized; column names come from whitelists; APPLY uses optimistic concurrency (nothing is overwritten that someone else changed).
* Every change of checks / settings is audited (`mon.CheckChangeLog`), every repair (`mon.SelfHealLog`), every object change (`mon.DdlEvent`).
* Secrets: only secret **names** are stored in profiles. CloudTrail logs every secret read.

---

## 17. Troubleshooting

| Symptom | Cause / fix |
|---|---|
| Connect: *Invalid object name 'mon.ReleaseHistory'* / *mon.fn_Setting* | OPS.mon not installed on that server → Doctor → Install / upgrade |
| Install: *Database Mail profile – Notifications: profile not found* | Emails → Mail setup, then re-run the installer |
| Install: *There is already an object named '#MailProf'* | fixed in 5.11.3; re-run with the current installer |
| *Your AWS SSO session has expired* | MON Editor signs in by itself since 1.2; otherwise `aws sso login --profile <p>` |
| *HY000 Connection is busy* | fixed in MON Editor 1.1.1 |
| No mails | Doctor (mail queue), Emails → Delivery test, `msdb.dbo.sysmail_event_log` |
| Engine STALE / PAUSED | Doctor → Fix all / Resume engine; check the last install in Doctor |
| A check alerts for a database that does not need it | Databases tab → switch that check (or Monitored) off → APPLY |

---

## 18. T-SQL reference

```sql
EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>';                 -- live data + runbook for an issue
EXEC OPS.mon.usp_Diagnose @Check = 'TEMPDB';
SELECT * FROM OPS.mon.Runbook;
SELECT * FROM OPS.mon.vw_ActiveIssues;                           -- open issues
EXEC OPS.mon.usp_AckIssue     @KeyPattern = N'<key>', @Note = N'INC-123 owner Bob';
EXEC OPS.mon.usp_MuteIssue    @KeyPattern = N'<key>', @Hours = 8, @Reason = N'maintenance';
EXEC OPS.mon.usp_ResolveIssue @KeyPattern = N'<key>', @Note = N'killed session 254';
EXEC OPS.mon.usp_ShowChecks;                                     -- check matrix
EXEC OPS.mon.usp_SetCheck ...;                                    -- switch checks from T-SQL
EXEC OPS.mon.usp_ShowBackupRetention @Live = 1;
EXEC OPS.mon.usp_ShowConfigDrift @OnlyDrift = 1;
EXEC OPS.mon.usp_AcceptConfigBaseline @DatabaseName = N'<db>';
EXEC OPS.mon.usp_ShowDdlEvents @Hours = 24;
EXEC OPS.mon.usp_SelfHeal @Fix = 0;                              -- diagnose only
EXEC OPS.mon.usp_SelfTest;
EXEC OPS.mon.usp_ShowEmailStats @Days = 30;
EXEC OPS.mon.usp_SendDailyDigest @Force = 1, @PreviewOnly = 1;   -- preview the daily report
UPDATE OPS.mon.Setting SET setting_value = N'15' WHERE setting_name = 'blocking_alert_minutes';
```
