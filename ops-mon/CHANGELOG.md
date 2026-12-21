# OPS.mon — Changelog

Newest first. The installer `install/MON_Install.sql` is always the latest version; git tags `ops-mon-vX.Y` mark each release.

## MON Editor 2.7.1 — 2026-12-21
- **First start of a new team member runs by itself:** when there are no saved servers yet but AWS sign-in settings exist (team file or an AWS setup script), MON Editor opens *Connect with AWS*, signs in (browser: Allow), lists the accounts and searches them for SQL Servers - the person only picks a server and presses Connect.

## MON Editor 2.7.0 — 2026-12-15
- **Connect with AWS ...** (top bar) for everyone on the team: sign in (existing AWS profile or just the access portal URL) → tick accounts → Find SQL Servers → **Connect**, or copy the **connection string** (ODBC / ADO.NET-SSMS / sqlcmd) with the password hidden, or deliberately with it (clipboard cleared after 60 s).
- **AWS sign-in without the AWS CLI** (device authorization, same browser page as `aws sso login`; token written to the AWS CLI cache). Team members without admin rights need nothing but the exe.
- **Team file `mon_team.json`**: *Profiles... → Share with team ...* / *Import team file ...*; auto-imported at start from next to the exe, `%APPDATA%\MON` or `MON_TEAM_CONFIG` when it changed. Servers + AWS sign-in settings, no passwords; creates the AWS profiles on the new PC.
- **Version visible**: title bar (also when connected) and status bar button (About: editor, bundled OPS.mon installer, server OPS.mon). New release → download button in the status bar.
- Build: a newer push cancels older running builds, so the *latest* release is always the newest commit. Stable download link: `releases/latest/download/MON-Editor.exe`.

## OPS.mon 5.13.3 + MON Editor 2.6.1 — 2026-12-14
- **Blocked Agent jobs are named with their blocker.** New `mon.vw_AgentJobSessions`: every running T-SQL job step with its wait type, wait time, wait_resource, direct blocker, head of the blocking chain (login, host, program, status, open transactions) and both statements - read-only DMVs, no locks.
- `JOB_LONG` uses it: the issue becomes **"Job blocked: <job> (9m) - waits 9m on LCK_M_S, blocked by session 63"** with the head blocker's SQL and the job's SQL in the detail. It fires after `job_blocked_minutes` (default 5) of blocking even without a duration baseline; blocked ≥ `blocking_alert_minutes` = CRITICAL.
- `usp_Diagnose` for job issues returns the live job sessions and the job's step commands.
- Runbook JOB_LONG: how to make a statistics / monitoring job non-blocking (lock timeout per database, IDs first and names later, one database at a time, deltas).
- `usp_CollectDdlEvents` and `usp_SnapshotTempdbDaily` now also run with a lock timeout and low deadlock priority (every OPS.mon collector does).

## OPS.mon 5.13.2 + MON Editor 2.6.0 — 2026-12-14
- **Fix: the tempdb collector could run for 17+ minutes.** `sys.dm_tran_top_version_generators` reads and aggregates every row version in tempdb; on a busy RCSI server with a multi-GB version store one call took ~120 M reads, ~95 s CPU and ~2 GB of tempdb (sort spill) and held the engine cycle. Objects are now ranked only when the whole version store is ≤ `tempdb_generators_max_vs_mb` (default 1024), at most every `tempdb_generators_every_minutes` (60), and a ranking slower than `tempdb_generators_max_seconds` (30) pauses it for 24 h (`tempdb_generators_paused_until`). Otherwise only the cheap per-database size is stored.
- **Runbooks: "How to resolve it well"** per check (usual causes, best fix, prevention, what not to do) - new column `mon.Runbook.guide`, returned by `usp_Diagnose` as `how_to_resolve`, in [docs/OPS_mon_Runbooks.md](docs/OPS_mon_Runbooks.md). Source: `build/runbook_guides.py`.
- MON Editor 2.6: Issues tab shows **Diagnose (SSMS)** (the ready `EXEC OPS.mon.usp_Diagnose @IssueKey = N'…';`) and **Runbook** columns; the detail pane starts with the command and the runbook's first step. **Double-click** an issue opens its runbook at once (issue, command, steps, how to resolve it well, fix template) and runs the live diagnosis. Guides are built into the exe, so they show even before a server is upgraded.

## OPS.mon 5.13.1 + MON Editor 2.5.0 — 2026-12-10
- **Clickable diagnosis in every mail:** each issue in alert, digest (what changed + active issues) and summary mails has a **▶ Diagnose + runbook** link and the SSMS command `EXEC OPS.mon.usp_Diagnose @IssueKey = N'…';` next to it (`mon.fn_DiagnoseHtml`, `mon.fn_UrlEncode`).
- MON Editor 2.5: registers `monedit://` for the current Windows user; a link opens the editor, connects to that server (by server label) and runs the diagnosis in the Runbooks tab. Issues tab: double-click = diagnose, **Copy diagnose command**.
- MON Editor 2.5: install / upgrade and every other window can be **maximized** (maximize button, F11 / Ctrl+M, *Maximize* button, resize grip); the install window opens at 85 % of the screen and the script preview can be hidden.
- MON Editor 2.5: **Fleet → Check all servers searches every AWS account first** (Prod / Stage / QA; sign-in page opens if expired) and adds new servers. Rows also show what AWS returned but cannot be checked: **NO SECRET** (instance found, no login secret), **AWS ERROR** (account / role failed), **NO SQL SERVERS** (nothing visible in that account / region).

## OPS.mon 5.13.0 + MON Editor 2.4.0 — 2026-12-10
- **Runbooks** for every check (`mon.Runbook`: first step, steps, fix template; source `build/runbooks.py`, also [docs/OPS_mon_Runbooks.md](docs/OPS_mon_Runbooks.md)).
- **`mon.usp_Diagnose @IssueKey / @Check / @Database`** — read-only live diagnosis of any warning or failure: the issue + its runbook, then the data for that check (blocking chain and open transactions, log space / VLFs / oldest transaction, backup history and RDS task status, top CPU / I/O statements, tempdb consumers, failed job steps, mail event log ...).
- **Alert mails** show, per issue, the **Next step** and **More info: `EXEC OPS.mon.usp_Diagnose @IssueKey = N'...';`**.
- MON Editor 2.4: **Runbooks** tab (runbook per check, Run diagnosis with result grids, Open fix in Deploy SQL, save / email the result), Issues tab **Diagnose / runbook**, **Fleet** tab (every saved server: critical / warning / engine / version / heartbeat, double-click to connect).
- **Upgrade check:** when the installer inside MON Editor is newer than the server's OPS.mon, the action bar shows **Upgrade OPS.mon 5.11.1 → 5.13.0** (or *Install OPS.mon …*). One click opens the install window: server, installed and new version, the generated script with `@NewServerLabel` filled in (*Save script…* for SSMS), **Install / upgrade now**. Fleet tab: *upgrade_to* column and **Upgrade selected servers**.
- **SSMS-style output** for installs and Deploy SQL: *Results* (a grid per result set) and *Messages* (PRINT lines, `(n rows affected)`, `Msg n, Level 16, State 1, Line n`, `Completion time: …`).
- Docs: [Complete guide](docs/OPS_mon_Complete_Guide.md), [Introduction for managers and DBAs](docs/OPS_mon_Introduction.md) (also .docx / .pdf).

## MON Editor 2.3.0 — 2026-12-10 (no SQL change)
- **Emails tab → Recent / now:** pick a window (last 1 / 3 / 6 / 12 / 24 h) and send **What happened in the window** (only issue changes, blocking episodes, job failures, deadlocks, error log, CPU peak, failed logins and DDL changes of those hours - not the daily report's "since the last report" history), **Current activity** (live: blocking chains, running requests, open transactions > 1 min, tempdb, waits, CPU) or **both** in one mail. The subject carries the counts, e.g. `[MS-APP-PROD] Last 6 hours: 2 opened, 1 resolved, 1 blocking, 0 job failures`. Also on the Reports tab (Last 6 hours, Current activity) with auto-refresh.

## MON Editor 2.2.0 — 2026-12-10 (no SQL change)
- **Stage / QA / Dev servers from AWS Secrets Manager:** *AWS accounts...* (and Find servers itself) reads every account your IAM Identity Center sign-in can open (the same list as the AWS access portal), adds one AWS profile per account to `~/.aws/config` (`<Role>-<AccountId>`, same sso-session, the role you already use when the account has it; a backup `config.mon-backup` is kept) and Find servers searches every ticked account for SQL Servers and their secrets. No `aws configure sso` per account, no password. Servers show their account: `AB-STG   [Stage]`.

## OPS.mon 5.12.2 + MON Editor 2.1.1 — 2026-12-10
- **DDL changes from every source SQL Server already has** (new setting `ddl_sources`, default `AUTO` = all that exist), so changes are captured even where MON may not create its own XE session:
  - `XE` MON's own session `MON_DDL` (login, host, app, statement);
  - `XE_OTHER` any other running Extended Events session that captures `object_created / altered / deleted` (ring buffer or event_file);
  - `AUDIT` running SQL Server Audit files (object, permission, principal and role changes);
  - `TRACE` the default trace, now also logins, users, server / database role membership and GRANT / DENY / REVOKE;
  - `ERRORLOG` "Setting database option … for database …" (recovery model, read only, …);
  - `SNAPSHOT` sys.objects of every database compared every 15 minutes (created / modified / renamed / dropped) - needs no permission beyond reading the databases; cannot tell who.
  The same change seen by several sources is stored once, best source first (XE > XE_OTHER > AUDIT > TRACE > ERRORLOG > SNAPSHOT). `ddl_capture` now only controls MON's own session.
- MON Editor 2.1.1: DDL changes tab shows which sources are active.

## MON Editor 2.1.0 + OPS.mon 5.12.1 — 2026-12-10
**OPS.mon 5.12.1** (installer, safe over 5.12.0 / 5.11.x):
- **Backup retention gaps:** `GAPS` now means only a real **LOG chain break (LSN) after the newest FULL** — point-in-time restore is broken until the next FULL — and raises a **CRITICAL** RETENTION issue ("take a FULL backup"). Slow intervals (a late LOG or a missed FULL) and breaks that a later FULL closed are shown as history only (`Gaps (history)` column, small text in the daily report) and never alert. Copy-only log backups are ignored for the chain. Older snapshots are corrected on install.
- **`mon.usp_ShowConfigDrift`:** every watched database property with its accepted baseline, current value, since when it drifted, and who last ran ALTER DATABASE (from DDL tracking).

**MON Editor 2.1.0:** **Reports** tab — the real daily report / summary / tempdb check / pending alerts rendered now, plus live pages (Blocking now, Activity now, Open issues, Backup retention, Config drift, DDL changes, Server health) with auto-refresh (15 s – 5 min), Save HTML, Open in browser, Email it. **Config drift** tab — baseline vs now, who altered the database, *Accept selected* as the new baseline.

## MON Editor 2.0.0 + OPS.mon 5.12.0 — 2026-12-09
**OPS.mon 5.12.0** (installer, safe over 5.11.x):
- **DDL change tracking:** `mon.DdlEvent` — who created / altered / dropped what, where, when, from which host / application, with the statement. Source: Extended Events session `MON_DDL` (ring buffer, no files; tempdb, statistics and index maintenance excluded), or the default trace when XE is not allowed. Collected every engine cycle; `EXEC mon.usp_ShowDdlEvents @Hours, @Database, @Login`. Settings `ddl_capture` (AUTO / XE / TRACE / OFF), `ddl_ignore_index_maintenance`, `retention_ddl_days` (400).
- **Self-healing:** `mon.usp_SelfHeal` runs hourly from *MON - Digest & Watchdog*: re-enables a disabled MON job, starts the engine when its heartbeat is stale, re-creates / starts `MON_DDL`, starts a stopped Database Mail; reports what needs a person (failed install, paused engine, mail failures, failing collectors). Every repair is logged in `mon.SelfHealLog`.
- Uninstall also drops the `MON_DDL` session.

**MON Editor 2.0.0:** test-email buttons for every mail type with preview and delivery tracking, recipients editor, Database Mail setup, **Doctor** (automatic fix on connect, install / upgrade OPS.mon from the exe — the installer is built in), **DDL changes** tab, **Deploy SQL** to one or many servers, **Help** for every check / counter / setting, **Secret...** (re-read after rotation, metadata, copy password), *Important* settings filter, reconnect to the last server on start.

## 5.11.3 — 2026-12-09
- Fix: re-running the installer in the same SSMS window printed `There is already an object named '#MailProf'` and skipped the mail_profile check. No other change; safe to run over 5.11.2.
- New server tip: the self-test fails with `Database Mail profile - Notifications: profile not found` when Database Mail is not set up on that instance. Create the profile (or point `mail_profile` at an existing one) and re-run.

## MON Editor 1.2.0 — 2026-12-09 (no SQL change)
- **Find servers:** finds every SQL Server RDS instance of your AWS account(s) and its login secret in Secrets Manager, and adds them to the Server list. Servers are named after their OPS.mon `server_label`. It also runs at start-up for the AWS accounts already in use, so new servers appear by themselves. Without `rds:DescribeDBInstances` it falls back to a Secrets Manager scan. Only secret names are stored, never values.
- **No more "Your AWS SSO session has expired":** Connect and Find servers run `aws sso login` themselves when the sign-in expired (one click in the browser), then retry. No password is ever typed into MON Editor.
- 33 automated tests (moto: RDS + Secrets Manager discovery, SSO retry, merge into the server list).

## 5.11.2 — 2026-12-07
- Includes the 5.11.1 fix (Msg 102). If an install printed `Msg 102 … near '^'`, run this installer once.
- Fix: the tempdb check mail said "2 things need attention" but listed only one, and the subject named only one. It now lists every finding.
- The OPS.mon engine's own session is no longer listed under "Who used tempdb". Its hour-long session piled up deferred-drop pages, which showed as a fake 37 GB consumer running `waitfor delay`.

## 5.11.1 — 2026-12-03
- **Fix:** 5.11.0 failed with `Msg 102 Incorrect syntax near '^'` (twice) in the initial-collection batch: `EXEC ... @param = @upgrade ^ 1` is not valid T-SQL. The whole batch was skipped (policy sync, initial collection, issue evaluation), yet the install reported "self-test passed". The value is now computed into a variable first.
- **Release gate:** the install now fails, and the engine stays paused, when the initial-collection batch did not run to its end.
- If you installed 5.11.0: run the 5.11.1 installer once; nothing else is needed.

## 5.11.0 — 2026-12-03
**Re-runnable on every server, gentler on busy servers.**
- **server_label is never overwritten.** The installer reads the existing `OPS.mon.Setting.server_label` and keeps it.
  - Only a server without one needs `DECLARE @NewServerLabel nvarchar(128) = N'<name>';` (first line of `MON_Install.sql`).
  - If neither is set, the script stops at once with a message and changes nothing (`SET NOEXEC ON`; the session is usable again afterwards).
- `mail_profile`, `alert_recipients` and `report_recipients` are no longer re-applied on every install; they are seeded only when missing. The same file can be run on every server.
- `Install-OpsMon.ps1` uses `servers.json` `server_label` only for a new server, and shows the label it keeps.
- **Lighter install:**
  - the installer session runs with `DEADLOCK_PRIORITY LOW`, so it never wins a deadlock against application sessions;
  - an upgrade skips the full error-log read and the forced backup-inventory rebuild (the engine does them in its next cycles);
  - each install-time collection step prints its duration.

## 5.10.1 — 2026-12-03
- Quieter install output. The mail_profile check no longer reads `msdb.dbo.sysmail_profile`, which the RDS master user may not do (it used to print "mail_profile check skipped: The SELECT permission was denied"). When that table is not readable, it asks `msdb.dbo.sysmail_help_principalprofile_sp` quietly, and the self-test still checks that mail works.
- `Install-OpsMon.ps1` hides the informational warning 8153 ("Null value is eliminated by an aggregate") and prints only a count. In SSMS these lines still appear; they are harmless.

## 5.10.0 — 2026-12-03
Fewer, clearer emails.
- **I/O latency (IOLAT) — only sustained pressure, one alert per server.** Before: any file averaging 50 ms over an hour opened its own issue, so a busy hour mailed 4–6 "Slow I/O" lines. Now:
  - an issue opens only when a file's read or write latency stays at **200 ms or more for 5 minutes** (`io_latency_warn_ms` = 200, `io_pressure_minutes` = 5; at least `io_pressure_min_ios` = 100 I/Os per interval);
  - it is **one** issue, `IOLAT:SERVER`, listing the slowest files and what to check (CloudWatch latency / queue depth, IOPS / throughput limit, heavy jobs at that time);
  - it stays open `io_pressure_hold_minutes` = 15 after the pressure ends, so burst–pause–burst is one alert, not several;
  - file I/O counters are taken every collect cycle (`mon.FileStatsRecent`, kept 3 hours);
  - upgrade: a never-changed 50 ms becomes 200 ms, and old per-file IOLAT issues close silently.
- **Daily tempdb email → "tempdb check", sent only when needed** (`tempdb_report_mode` = `issues`; `always` = every day). Each finding says what happened, why it matters and what to do. It covers tempdb nearly full, row versions taking a large share of tempdb, a long transaction holding row versions, file growths, one session using ≥ 50 % of tempdb, slow tempdb disk (≥ 20 ms avg) and the tempdb log filling. Details appear only for the findings that need them. The 15-line baseline table, the **before/after RCSI** section and the hourly profile are gone (`usp_ShowTempdb` still has the details).
- **Fix:** "Monitoring collector failing: TEMPDB — Arithmetic overflow … int". `sys.dm_tran_top_version_generators` overflows when one object has more than 2 GB of row versions. The collector now falls back to per-database version store sizes instead of failing.

## MON Editor 1.1.1 — 2026-12-03 (no SQL change)
- **Fix:** "Connection is busy with results for another command" (HY000) on Connect. The tabs load in parallel worker threads over one ODBC connection, and SQL Server without MARS allows only one active result set. `MonRepository` now runs every statement under a lock, so parallel loads queue. Regression test `tests/test_concurrency.py` (25 tests).
- Ready-made **MON-Editor.exe** built by GitHub Actions on every MON Editor change (tests first): https://github.com/alexhdsale/code-for-sql-server/releases/latest. Launchers find Python properly and offer a per-user install; `build_exe.bat` reports failures.

## 5.9.0 — 2026-11-30
- **Simplified defaults.** Two global switches in `mon.Setting`, both **0 = OFF**, applied on upgrade as well:
  - `diff_backup_enabled` — DIFF backup check for every database. While 0 the per-database `diff_backup` checkboxes are kept but ignored (`vw_BackupHealth`, `vw_DatabaseCheckFlat`, retention grid, `usp_ShowChecks` shows "off (global)"); open DIFF issues close silently at the next cycle.
  - `ola_enabled` — Ola Hallengren monitoring: the engine skips `usp_CollectOlaCommandLog`, `OLA_LOG` issues are off, auto-discovered Ola jobs (`DatabaseBackup*`, `DatabaseIntegrityCheck*`, `IndexOptimize*`, cleanup jobs) are not monitored by `JOB_SLA` (`vw_JobHealth.is_monitored`), the digest's Ola section is hidden. RDS native backup (`DBMaintenance - Daily Backups`) and custom `JobPolicy` rows are unaffected. Collected Ola history stays.
  - New helper `mon.fn_IsOlaJob`; `mon.fn_IsCheckEnabled` honours both switches, so switching off closes the issues silently (`usp_CloseDisabledIssues`).
- **MON Editor** (`tools/mon_editor`, Python / PySide6): dark/light desktop console — overview KPIs + collector health, issues with acknowledge / mute / resolve, check matrix with ON/OFF pills, server checks, typed settings editor, backups / emails / change log / Ola pages, staged changes applied in one transaction with optimistic concurrency. **SQL login from AWS Secrets Manager** (boto3, your AWS profile / SSO; in memory only, re-read after rotation); IAM policy and least-privilege login script in `tools/mon_editor/aws`. Builds to a single `MON-Editor.exe` (`build_exe.bat`). 22 automated tests (moto for Secrets Manager, offscreen Qt).

## reports v2 — 2026-10-27
- **`reports/RCSI_Impact_Report.sql` v2** after the first MS-APP-PROD run: BEFORE = the **same weekdays one week earlier** (the plain 7-days-before window stays as a grey reference column) so batch days are in both periods; **same-queries index** (every query that ran in both periods at its before execution count — a workload-mix-free "faster or slower", split OLTP / batch); **plain-language findings** at the top (workload comparability, was there lock waiting to remove, same-queries verdict, batch statements with more reads on the same plan = version-tag page splits, blocking by wait type with head blockers, version store size / holder / risk, disk I/O, fragmentation of the versioned tables, writes); blocking explained by wait type of the blocked sessions (LCK_M_S = what RCSI removes vs X/U/SCH); who held the longest versioning transactions, which tables generate versions, **fragmentation / fill-factor check** of those tables (`@CheckFragmentation`); queries that got slower / faster with reads ratio, plan-changed flag and NOLOCK tag; GB / "x N" formatting; glossary. Same mail path as OPS.mon.

## reports — 2026-10-27
- **`reports/RCSI_Impact_Report.sql`**: standalone before/after READ COMMITTED SNAPSHOT report for an instance (built for MS-APP-PROD). Reads the Query Store of every selected database (runtime stats + `sys.query_store_wait_stats`) and OPS.mon 5.8 history (blocking, deadlocks, server waits, CPU, tempdb / version store, I/O latency). Result sets for SSMS + one self-contained HTML: KPI tiles, scorecard (per-hour / per-day rates, BETTER / WORSE / SAME at ±10 %), query waits by category, day-by-day bars, top regressed / improved queries by impact (s/h), queries that waited on locks before the cutover, per-database table. Cutover and databases default to `OPS.mon.RcsiCutover` / `is_read_committed_snapshot_on`. The HTML is emailed through Database Mail to `@Recipients` (one parameter at the top; `@SendMail = 0` for result sets only; profile = OPS.mon `mail_profile` or the instance's only profile). Writes nothing else.

## 5.8.1 — 2026-10-14
- Fix: 5.8.0 install failed its self-test — `mon.usp_CollectTempdb` was not created (Msg 10714: the RCSI-cutover `MERGE` had two `WHEN MATCHED … UPDATE` clauses; SQL Server allows one). ON and OFF switches are now one `WHEN MATCHED AND s.is_on <> t.is_on` with `CASE`. Re-run the installer; the engine resumes after the self-test passes.

## 5.8.0 — 2026-10-14
- **tempdb / version store / RCSI before-after tracking** (new source file `03c_tempdb_rcsi.sql`). Every 5 minutes `mon.usp_CollectTempdb` stores: tempdb size / used / free split into user objects, internal objects, version store and mixed extents; per-file size, used, max size, growth setting; **version store per database** (`sys.dm_tran_version_store_space_usage`) with active versioning transactions and the longest one (who / which database / program); **top row-version generators** resolved to `schema.table` / index (`sys.dm_tran_top_version_generators`); **top tempdb consumers** (session + running tasks, login / host / program / database, statement text); cumulative tempdb I/O; tempdb **autogrowth events** from the default trace; RCSI / SI database counts. Tables `mon.TempdbSample`, `mon.TempdbFileSample`, `mon.TempdbVersionStoreDb`, `mon.TempdbVersionGenerator`, `mon.TempdbTopConsumer`, `mon.TempdbGrowthEvent`.
- **RCSI cutover** is detected automatically per database and recorded in `mon.RcsiCutover` (raises a WARNING event `RCSI:<db>:<time>` once, check `RCSI`). Databases already ON when monitoring starts get no date — set it with `EXEC OPS.mon.usp_SetRcsiCutover @Database = N'MyDb', @EnabledLocal = '2026-10-20 22:00';`.
- **Daily aggregates** `mon.TempdbDaily` (min / avg / p95 / max per local day, I/O deltas, autogrowths) kept `retention_tempdb_daily_days` (400); raw samples kept `retention_tempdb_days` (30). `mon.usp_ShowTempdb` for SSMS (now, cutovers, daily, by database, generators, consumers).
- **Separate daily email "MON - TempDB RCSI"** (`mon.usp_SendTempdbReport`, scheduled by `mon.usp_RunTempdbReport` in the hourly job at `tempdb_report_hours_local` = 08:00, recipients `tempdb_report_recipients` or `report_recipients`): KPI tiles; **reported day vs previous day vs 7-day baseline** (avg / p95 / max with colored deltas); **BEFORE vs AFTER RCSI** (`rcsi_compare_days` before the first cutover vs everything since the last one); version store by database; top row-version generators; top tempdb consumers with statements; hourly profile bars; tempdb files + autogrowths. Preview: `EXEC OPS.mon.usp_SendTempdbReport @PreviewOnly = 1;`. Disable: `tempdb_report_enabled = 0`.
- New server checks: **TEMPDB_VS** (version store ≥ `tempdb_vs_warn_pct` 50 % / `tempdb_vs_crit_pct` 75 % of tempdb; a transaction holding the version store longer than `vs_tran_warn_minutes` 30 / `vs_tran_crit_minutes` 120), **TEMPDB_GROWTH** (≥ `tempdb_growth_warn_per_hour` 10 autogrowths in an hour), **RCSI**. Issue category `TEMPDB`.
- Installer: the release gate now **prints every self-test ERROR / WARN row in the Messages tab** next to the failure message (`usp_SelfTest @Print = 1`); the failure message names the usual cause on a new instance (Database Mail profile). A forced `mail_profile` that does not exist on the instance **falls back to the only Database Mail profile defined there** (printed); otherwise a warning with the fix is printed before the self-test.

## 5.7.3 — 2026-10-13
- **DIFF backup and CHECKDB checks start OFF.** New databases get `diff_backup = 0` and `checkdb = 0` in `mon.DatabaseCheck` (settings `new_db_diff_backup` / `new_db_checkdb`, default 0; set to 1 for the old behaviour).
- One-time on upgrade: existing databases whose DIFF / CHECKDB checkbox was never changed by hand (no `mon.CheckChangeLog` row) are switched OFF too; open DIFF / CHECKDB issues close silently at the next cycle. Checkboxes switched on deliberately are kept.
- Enable per database: `EXEC OPS.mon.usp_SetCheck @Database = N'MyDb', @Check = 'DIFF', @Enabled = 1;` (same with `'CHECKDB'`), or in the Check Editor.

## 5.7.2 — 2026-10-07
- Failed SQL Agent jobs are **re-mailed daily** (`jobfail_reminder_minutes`, default 1440) until the job succeeds, is disabled or deleted, or the issue is acknowledged / muted. Reminder-only mails carry the subject prefix **STILL OPEN**. Independent of the generic `reminder_minutes`.

## 5.7.1 — 2026-10-06
- `alert_style` = **BRIEF** (default): the alert mail contains only what changed — the failure or the resolution, one line per issue with a short detail. No "still active" context table, no counts, no issue keys. `FULL` restores the 5.6 layout.
- Check Editor: system-DPI mode with pixel-scaled fonts (proportional on mixed-DPI monitors), legend in the status bar, header/row heights from the font; removed `SetCompatibleTextRenderingDefault` (failed on re-run in the same console).

## 5.7.0 — 2026-10-06
- **Email policy AUTO** (`daily_email_mode`, applied on upgrade): failures and anomalies (WARNING + CRITICAL) are emailed when they happen, once per change, no reminders; **one daily email at 08:00** — the short summary when everything is good, the full report when something is open, **no email when nothing changed** (weekly proof-of-life on `heartbeat_weekday`). `SCHEDULE` keeps the 5.6 behaviour.
- Fix: a failed Agent job (e.g. unscheduled `_test_job`) was auto-resolved after 7 days although its last run still failed. `job_failure_max_age_days` now defaults to 0 = open until the job succeeds, is disabled or deleted.
- Check Editor: high-DPI aware (no more clipped buttons / tiny text boxes at 125-200 % scaling), every size scales with the monitor; tool bars, legend chips, rounded badges, two-line headers that never clip, tab and section typography.
- Fix: RDS native backup task times (`rds_task_status`) are UTC; on an instance with a non-UTC time zone they were shifted into the future ("0s ago" for every FULL backup). Auto-detected (`rds_task_times_utc`), stored rows corrected; a time still ahead of the clock shows **TIME AHEAD** instead of "0s ago".

## 5.6.4 — 2026-10-06
- CHECKDB issues are reported under category **INTEGRITY** instead of BACKUP (open issues move over at the next 5-minute cycle).

## 5.6.3 — 2026-10-06
- `usp_ShowChecks` is created before `usp_SetCheck` — no more "depends on the missing object" message during install.
- Release gate finds this install's `ReleaseHistory` row through `SESSION_CONTEXT` (the previous run was reported as "previous: none"); the start message shows the last version even if it was not recorded as COMPLETED.

## 5.6.2 — 2026-10-06
- Fix: `msdb.dbo.syssessions` is no longer used (not readable by the RDS master user — Msg 229): the installer's engine-running check and the JOBLONG running-job list now use sysjobactivity (last 2 days) and Agent job-step sessions.

## 5.6.1 — 2026-10-06
- Fix: `usp_ResolveIssue` failed to compile (Msg 1046 — subquery inside PRINT), which made the 5.6 self-test fail and left the engine paused.
- Fix: installer no longer prints Msg 22022 when `MON - Engine` is not running (stops the job only if it is active).

## 5.6 — 2026-10-06
- **Three kinds of email:** issue alerts (immediate, change-only — nothing changed = no email), a scheduled **short summary** (`mon.usp_SendSummary`: KPI tiles + every open issue with NEEDS ACTION / ACK / MUTED) and a scheduled **full report** (everything monitored). Scheduler `mon.usp_RunScheduledEmails` in the hourly job; settings `summary_email_hours_local`, `summary_email_weekdays`, `summary_recipients`, `summary_max_issues`, `summary_skip_when_full`, `full_report_hours_local`, `full_report_weekdays`, `full_report_change_only`. Defaults: summary daily 08:00, full report Monday + Thursday 08:00. Empty `full_report_hours_local` = old behaviour.
- **Issue workflow:** `mon.usp_AckIssue` (owner + note, no reminders while acknowledged), `mon.usp_ResolveIssue` (manual close with a note, re-opens if the condition persists); `vw_ActiveIssues.workflow_state`.
- **Retention per area:** `retention_perf_days`, `retention_backup_days`, `retention_issue_days`, `retention_email_days`, `retention_audit_days`; `mon.usp_ShowDataRetention` shows rows / MB / retention per table.
- New `docs/MON_Operations_Guide.md`: deployment, Agent jobs, retention, email schedule, issue resolution.

## 5.5 — 2026-10-06
- **Performance:** `mon.vw_BackupRetention` rewritten to read every source once and aggregate once (was re-evaluated per database × backup type through OUTER APPLY — `usp_ShowBackupRetention` took ~36 s). Server-time → UTC offset computed once instead of a per-row scalar UDF on msdb history; settings read inline.
- Backup collector: msdb history scan bounded to 400 days (sargable); latest RDS log backup per database via index seek instead of ROW_NUMBER over the whole table.
- New `src/sql/01c_performance_indexes.sql`: covering index on `mon.TlogBackup`, purge/time indexes on `TlogBackup`, `OlaCommand`, `AgentJobRun`, `EngineRun`, `RdsTask`; `IssueChange(issue_id)`, `Notification(mailitem_id)` / `(created_utc)`. All idempotent, all in schema `mon`.

## 5.4 — 2026-10-06
- **Release guard:** every install is recorded in `mon.ReleaseHistory`; the engine is paused (`engine_enabled = 0`) during the install; `mon.usp_SelfTest @Deep = 1` runs at the end (required objects, views bind, modules compile, no broken references, nothing created outside schema `mon`, jobs, settings, mail profile, check catalog). The engine resumes only with 0 errors; otherwise the release is `FAILED` and the watchdog raises CRITICAL `MON_RELEASE`.
- **Email statistics:** `mon.usp_ShowEmailStats @Days` — MON emails per day / type, last 100, all Database Mail on the server split MON vs others; Check Editor tab *Emails (30 days)*.
- **`MON_Uninstall.sql`:** removes both jobs and the whole `mon` schema (WhatIf by default).

## 5.3 — 2026-09-30 … 2026-10-06
- Switching a check off closes its open issues immediately (`mon.usp_CloseDisabledIssues`, called by APPLY, `usp_SetCheck`, digest, alerts).
- DIFF alerts show which backup counted (`via FULL/...` / `via DIFF/...`).
- CHECKDB becomes CRITICAL after SLA × `checkdb_crit_factor` (4); dates older than 300 days show the year.
- Check Editor: green ON / red OFF / grey n/a badges, click-to-toggle, Last good CHECKDB column, 30-day Ola tab; faster Refresh/APPLY (lazy tabs, snapshot retention, 3 s lock wait).
- `usp_ShowBackupRetention` evaluates the msdb-based view once instead of twice.

## 5.2 — 2026-09-29
- Backup files made / last 24 h / on storage; declared storage retention, POLICY status.
- Last good CHECKDB from DATABASEPROPERTYEX → DBCC DBINFO → Ola CommandLog.
- Ola Hallengren CommandLog collector with outcomes CORRUPTION FOUND / SKIPPED / FAILED.
- Failed jobs stay open while the last run failed (up to 7 days, STILL FAILED).
- PowerShell Check Editor.

## 5.1
- Check matrix (`mon.DatabaseCheck` / `mon.ServerCheck`) with audit; backup retention grid; SSMS custom report.

## 5.0
- New `mon` schema; issue lifecycle; change-only alerts + daily digest + Monday heartbeat; 30-s blocking sampler with 10-minute alert; long queries, open transactions, job duration anomalies, config drift, perf snapshot.
