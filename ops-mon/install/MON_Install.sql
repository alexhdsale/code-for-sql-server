/* ==================================================================================================
   SERVER LABEL  [5.11]  - the name shown in every mail subject, e.g. [MS-APP-PROD].
   * Server that already runs OPS.mon: NOTHING to change - its current server_label is kept.
   * NEW server (no OPS.mon yet): put its name on the next line, then run the script.
   The installer never overwrites an existing label, mail profile or recipients, so the same file can be
   re-run on every server. Change a label later with:
       UPDATE OPS.mon.Setting SET setting_value = N'<name>' WHERE setting_name = 'server_label';
   ================================================================================================== */
DECLARE @NewServerLabel nvarchar(128) = N'';      /* <<< new server only, e.g. N'MS-APP-PROD' */

DECLARE @label nvarchar(128) = NULL, @src nvarchar(40) = NULL;
IF DB_ID(N'OPS') IS NOT NULL AND OBJECT_ID(N'OPS.mon.Setting', N'U') IS NOT NULL
    EXEC sys.sp_executesql N'SELECT @l = NULLIF(LTRIM(RTRIM(setting_value)), N'''') FROM OPS.mon.Setting WHERE setting_name = N''server_label'';',
                           N'@l nvarchar(128) OUTPUT', @l = @label OUTPUT;
IF @label IS NOT NULL SET @src = N'kept from OPS.mon.Setting';
ELSE IF NULLIF(LTRIM(RTRIM(@NewServerLabel)), N'') IS NOT NULL
    SELECT @label = LTRIM(RTRIM(@NewServerLabel)), @src = N'new - from @NewServerLabel';

IF @label IS NULL
BEGIN
    DECLARE @srv nvarchar(128) = @@SERVERNAME;
    RAISERROR(N'OPS.mon has no server_label on %s yet. Create it first: set @NewServerLabel at the top of this script (e.g. N''MS-APP-PROD'') and run it again. Nothing was changed.', 16, 1, @srv);
    SET NOEXEC ON;          /* stops the rest of the script; the last line switches it back off */
END
ELSE
BEGIN
    EXEC sys.sp_set_session_context @key = N'mon_server_label', @value = @label;
    PRINT CONCAT(N'server_label = ''', @label, N''' (', @src, N').',
                 CASE WHEN @src LIKE N'kept%' AND @NewServerLabel <> N'' AND @NewServerLabel <> @label
                      THEN CONCAT(N' @NewServerLabel ''', @NewServerLabel, N''' ignored - the server already has a label.') ELSE N'' END);
END;
GO

/*
================================================================================
    MON  -  SQL Server Operational Monitoring & Change-Only Email Delivery
    Target : MS-APP-STG  (Amazon RDS for SQL Server, 2016 SP2 or later)
    Home   : [OPS] database, schema [mon]  (nothing is created in any other schema)
    Author : DBA team / generated with Claude
    Rev    : 5.13.3 (successor of OPS.monitor Rev 4 - runs side-by-side with it)
             5.1 adds: check matrix with checkboxes (mon.DatabaseCheck / mon.ServerCheck),
                       audit of every change (mon.CheckChangeLog), backup retention &
                       inventory grid (mon.vw_BackupRetention, daily mon.BackupInventoryDaily),
                       usp_SetCheck / usp_ShowChecks / usp_ShowBackupRetention, and an
                       SSMS custom report (MON_Checks_and_Retention.rdl).
             5.3 : switching a check OFF closes its open issues immediately
                   (mon.usp_CloseDisabledIssues, called by APPLY / usp_SetCheck /
                   digest / alerts); DIFF issue shows which backup counted
                   (FULL/... or DIFF/...); CHECKDB older than 4x SLA = CRITICAL
                   (setting checkdb_crit_factor); dates older than 300 days show the year.
             5.4 : release guard (mon.ReleaseHistory, engine paused during install,
                   mon.usp_SelfTest gate), email statistics (mon.usp_ShowEmailStats),
                   separate uninstall script (MON_Uninstall.sql).
             5.5 : performance - vw_BackupRetention evaluated in one pass (was ~36 s),
                   no per-row scalar UDF on msdb history, date-bounded msdb scans,
                   covering / purge indexes on mon tables (01c_performance_indexes).
             5.6 : three email types - issue alerts (change-only), scheduled SHORT summary,
                   scheduled FULL report (summary_* / full_report_* settings, usp_RunScheduledEmails);
                   issue workflow: usp_AckIssue / usp_ResolveIssue, no reminders for acknowledged issues.
             5.6.1: fix Msg 1046 in usp_ResolveIssue; no Msg 22022 when the engine job is idle.
             5.6.2: no msdb.dbo.syssessions anywhere (Msg 229 on RDS): installer engine check, JOBLONG running-job list.
             5.6.3: object order (no "depends on the missing object" message); release gate finds its own
                    ReleaseHistory row via SESSION_CONTEXT, so the history records COMPLETED reliably.
             5.6.4: CHECKDB issues are category INTEGRITY (were BACKUP).
             5.7.0: email policy AUTO - one daily email (short when all good, full when something is open,
                    none when nothing changed); WARNING+CRITICAL alerts when they happen, no reminders.
                    Failed Agent job stays open until it succeeds (no 7-day auto-resolve).
                    RDS task times: UTC auto-detected (fixes backups shown "0s ago" / in the future).
             5.7.1: alert_style BRIEF (default) - the alert mail contains only the failure / resolution itself.
             5.7.2: failed Agent jobs are re-mailed daily (jobfail_reminder_minutes) until fixed / acknowledged / muted.
             5.7.3: DIFF backup and CHECKDB checks start OFF for every database (settings new_db_diff_backup /
                    new_db_checkdb = 0); switch them on per database with usp_SetCheck or the Check Editor.
             5.8.0: tempdb / version store / RCSI before-after tracking (03c): 5-minute samples of tempdb
                    space split, version store per database, row-version generators (objects), top tempdb
                    consumers with statement text, autogrowth events, RCSI cutover detection (mon.RcsiCutover),
                    daily aggregates (mon.TempdbDaily); separate daily email "MON - TempDB RCSI"
                    (usp_SendTempdbReport: day vs previous day vs 7-day baseline, BEFORE vs AFTER RCSI);
                    checks TEMPDB_VS, TEMPDB_GROWTH, RCSI. Installer: self-test failures are printed in the
                    Messages tab; a forced mail_profile that does not exist on this instance falls back to
                    the only profile defined here.
             5.8.1: fix Msg 10714 in usp_CollectTempdb (MERGE with two WHEN MATCHED UPDATE clauses) - 5.8.0 failed its self-test.
             5.9.0: simplified defaults - global switches diff_backup_enabled = 0 (DIFF backup check OFF for every
                    database) and ola_enabled = 0 (Ola Hallengren CommandLog collector, OLA_LOG check and the
                    Ola jobs in the maintenance-job SLA check OFF). Applied on upgrade too; 1 = back on.
                    New Python Check Editor (tools/mon_editor) with AWS Secrets Manager login.
             5.10.0: fewer, clearer mails. I/O latency (IOLAT) is ONE server-level issue that opens only when
                    storage stays under pressure (any file >= io_latency_warn_ms, default 200 ms, for at least
                    io_pressure_minutes, default 5) and stays open io_pressure_hold_minutes after it clears (no
                    flapping); 5-minute file-stat deltas in mon.FileStatsRecent. The daily tempdb email is sent
                    only when something needs attention (tempdb_report_mode = issues) and explains each finding
                    in plain words (what happened / why it matters / what to do); the before/after RCSI section
                    and the baseline tables are gone. Fix: TEMPDB collector "Arithmetic overflow ... int" in
                    sys.dm_tran_top_version_generators on a large version store (falls back to per-database sizes).
             5.10.1: quieter install output - the mail_profile check no longer reads msdb.dbo.sysmail_profile
                    (denied to the RDS master user) only when allowed, otherwise asks
                    msdb.dbo.sysmail_help_principalprofile_sp quietly. Install-OpsMon.ps1 hides the 8153 warnings.
             5.11.0: re-runnable on every server - the installer keeps the server's existing server_label (asks
                    for @NewServerLabel at the top only when there is none), and no longer re-applies mail_profile /
                    alert_recipients / report_recipients. Lighter on busy servers: the session runs with
                    DEADLOCK_PRIORITY LOW, an upgrade skips the full error-log read and the forced backup-inventory
                    rebuild (the engine does them in its next cycles), each install step prints its duration.
             5.11.1: fix Msg 102 in the initial-collection batch (EXEC parameter = expression); the release gate fails
                    when that batch did not run.
             5.13.3: JOB_LONG shows the live state of the job session (wait, wait_resource, direct blocker, head of the
                     chain, both statements; mon.vw_AgentJobSessions) and fires after job_blocked_minutes (5) of blocking
                     without a duration baseline ("Job blocked: ..."); usp_Diagnose adds the job's step commands.
             5.13.2: the tempdb collector no longer runs sys.dm_tran_top_version_generators on a big version store
                     (it reads every row version: 17+ min, ~120 M reads, ~2 GB tempdb on a busy RCSI server); ranked only
                     when the store is <= tempdb_generators_max_vs_mb, at most every tempdb_generators_every_minutes, and
                     paused for 24 h after a slow run. mon.Runbook.guide: causes / best fix / prevention per check.
             5.13.1: every issue in every mail (alert, daily report, summary) has a 'Diagnose + runbook' link that
                     opens MON Editor on that server and runs usp_Diagnose, plus the SSMS command (mon.fn_DiagnoseHtml).
             5.13.0: runbooks (mon.Runbook) for every check and mon.usp_Diagnose @IssueKey - live diagnosis of any
                     warning / failure; alert mails show the next step and the diagnose command per issue.
             5.12.2: DDL from every source SQL Server already has (ddl_sources = AUTO): MON_DDL, other running XE
                     sessions with object events, SQL Server Audit files, the default trace incl. logins / users / roles /
                     permissions, the error log (database options) and a schema snapshot of sys.objects; one row per change.
             5.12.1: backup retention GAPS = only a LOG chain break (LSN) after the newest FULL (CRITICAL); slow
                     intervals and breaks closed by a later FULL are history (shown, never alerted);
                     mon.usp_ShowConfigDrift (baseline vs current, who altered the database).
             5.12.0: DDL change tracking (mon.DdlEvent, XE session MON_DDL or the default trace: who / what / where /
                     when / statement), self-healing (mon.usp_SelfHeal hourly: re-enables jobs, restarts the engine,
                     the DDL session and Database Mail; mon.SelfHealLog).
             5.11.3: re-running the installer in the same SSMS window no longer prints 'There is already an object
                     named #MailProf' (the mail_profile check was skipped on the second run).
             5.11.2: tempdb check mail listed only ONE finding when there were several (variable concatenation with
                    ORDER BY an expression); the engine's own session no longer shows as a top tempdb consumer.
================================================================================

WHAT IS NEW COMPARED WITH OPS.monitor REV 4
  1. Everything lives in the new [mon] schema. OPS.monitor and its two
     "OPS - ..." Agent jobs are NOT touched (they keep running in parallel).
  2. Issue engine with a lifecycle instead of "fire every cycle":
        OPENED -> (ESCALATED / DEESCALATED) -> RESOLVED | EXPIRED
     - state issues resolve only after a grace period (anti-flapping)
     - event issues (deadlock, job failure, error-log entry) expire silently
     - mute rules (mon.IssueMute) for maintenance windows / known issues
  3. CHANGE-ONLY EMAIL
     - Alert mail: sent only when something was OPENED / ESCALATED at or above
       the alert severity, or when an alerted issue RESOLVED. No change = no mail.
     - Daily digest (08:00 Eastern, DST-aware): sent only when at least one
       issue changed since the last digest. Otherwise the decision is logged as
       DIGEST_SKIPPED. Every Monday an "all quiet" HEARTBEAT digest is sent even
       when nothing changed, proving the monitor itself is alive.
     - Outbox semantics: if sp_send_dbmail fails, the changes stay pending and
       are re-sent on the next cycle; nothing is silently lost.
  4. BLOCKING > 10 MINUTES
     - Sampler every 30 seconds (inside the looping engine job), captures the
       full chain: head blocker login/host/program/status, open transaction
       age, head SQL + input buffer, blocked statements, wait resource.
     - Episodes are tracked per head-blocker connection. CRITICAL alert when an
       episode reaches 10 minutes, RESOLVED mail with the final duration when it
       clears. Detects the classic "sleeping session with open transaction".
     - Never kills anything.
  5. New checks: long-running requests, idle/open transactions, Agent jobs
     running far longer than their 30-day median, database configuration drift
     (baseline + accept procedure), auto_close / auto_shrink / page_verify,
     last known good CHECKDB, VLF count, files near MAXSIZE, % autogrowth,
     Query Store forced READ_ONLY, CPU (ring buffer), memory grants pending,
     tempdb / version store, I/O latency per file (hourly delta), top waits
     (hourly delta, benign waits filtered), failed-login bursts, Database Mail
     failures, restarts/failovers, and monitor self-health (watchdog).
  6. Transaction-log backup verification now also uses sys.dm_db_log_stats
     (log_backup_time), which sees RDS automated log backups even when
     msdb/backupset and rds_fn_list_tlog_backup_metadata do not.
  7. Email design built for Outlook desktop (Word engine), OWA, Gmail, mobile:
     table layout, inline styles + bgcolor attributes, no flexbox, no <style>
     dependency, per-CELL anomaly highlighting, row caps to stay under
     Gmail's ~102 KB clipping limit.
  8. All timestamps stored in UTC; displayed in America/New_York.
  9. Agent history friendly: one looping engine job (~24 history rows/day)
     instead of a 1-minute job that would flush msdb job history on RDS.

JOBS CREATED (in msdb, the only objects outside OPS.mon)
  MON - Engine              every minute; the job loops ~55 min internally
                            (Agent skips starts while it is running):
                              - blocking sampler every 30 s
                              - full collection + issue evaluation + alert
                                mail every 5 min
  MON - Digest & Watchdog   hourly; sends the digest when due, purges history,
                            and raises an alert if the engine stopped beating.

HOW TO RUN
  Execute this entire file in SSMS as the RDS master login (SQLCMD mode not
  required). Idempotent: re-running preserves all settings, policies, mutes,
  baselines, and history. No email is sent by the installer.

QUICK REFERENCE (after install)
  EXEC OPS.mon.usp_SendDailyDigest @Force = 1;              -- send a digest now
  EXEC OPS.mon.usp_SendDailyDigest @Force = 1, @PreviewOnly = 1;  -- HTML only
  SELECT * FROM OPS.mon.vw_ActiveIssues;                    -- what is open
  SELECT * FROM OPS.mon.vw_BlockingNow;                     -- live chains
  EXEC OPS.mon.usp_ShowChecks;                              -- everything that is checked (matrix)
  EXEC OPS.mon.usp_SetCheck @Database = N'DWH_Stage', @Check = 'LOG', @Enabled = 0;
  EXEC OPS.mon.usp_ShowBackupRetention;                     -- retention / inventory grid
  EXEC OPS.mon.usp_MuteIssue @KeyPattern = N'LONGQ:%', @Hours = 4, @Reason = N'ETL';
  EXEC OPS.mon.usp_AcceptConfigBaseline @DatabaseName = N'MyDb';
  UPDATE OPS.mon.Setting SET setting_value = N'15' WHERE setting_name = 'blocking_alert_minutes';
  UPDATE OPS.mon.Setting SET setting_value = N'0'  WHERE setting_name = 'engine_enabled'; -- stop
================================================================================
*/

SET NOCOUNT ON;
SET XACT_ABORT ON;
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
SET ANSI_PADDING ON;
SET ANSI_WARNINGS ON;
SET ARITHABORT ON;
SET CONCAT_NULL_YIELDS_NULL ON;
SET NUMERIC_ROUNDABORT OFF;
SET DEADLOCK_PRIORITY LOW;      /* [5.11] never win a deadlock against application sessions */
GO

/* ---------- Pre-flight: SQL Server 2016 SP2 (13.0.5026) or later ---------- */
IF CONVERT(int, SERVERPROPERTY('ProductMajorVersion')) < 13
   OR (CONVERT(int, SERVERPROPERTY('ProductMajorVersion')) = 13
       AND CONVERT(int, PARSENAME(CONVERT(varchar(32), SERVERPROPERTY('ProductVersion')), 2)) < 5026)
BEGIN
    RAISERROR(N'MON requires SQL Server 2016 SP2 or later (sys.dm_db_log_stats, dm_exec_input_buffer). Install aborted.', 16, 1);
    SET NOEXEC ON;
END;
GO

IF DB_ID(N'OPS') IS NULL
    CREATE DATABASE [OPS];
GO

USE [OPS];
GO

IF CONVERT(sysname, DATABASEPROPERTYEX(N'OPS', 'Collation')) <> CONVERT(sysname, SERVERPROPERTY('Collation'))
    PRINT N'WARNING: OPS collation differs from the server collation. Temp tables use COLLATE DATABASE_DEFAULT; '
        + N'if you see error 468 (collation conflict) create OPS with the server collation.';

IF SCHEMA_ID(N'mon') IS NULL
    EXEC(N'CREATE SCHEMA mon AUTHORIZATION dbo;');
GO

/* =============================================================================
   RELEASE GUARD [rev 5.4]
   - every install/upgrade is recorded in mon.ReleaseHistory (version, who, when, result);
   - the engine is PAUSED (engine_enabled = 0) for the duration of the install, so a
     half-installed version never runs;
   - at the end mon.usp_SelfTest validates every object; only if it passes is the engine
     resumed and the release marked COMPLETED. Otherwise the engine stays paused, the
     release is marked FAILED and the hourly watchdog raises a CRITICAL issue.
   - nothing outside schema [mon] is created (the self-test verifies this too); the only
     objects outside OPS are the two SQL Agent jobs "MON - Engine" and "MON - Digest & Watchdog".
   ============================================================================= */
IF OBJECT_ID(N'mon.ReleaseHistory', N'U') IS NULL
BEGIN
    CREATE TABLE mon.ReleaseHistory
    (
        release_id          int            IDENTITY(1,1) NOT NULL CONSTRAINT PK_mon_ReleaseHistory PRIMARY KEY,
        version             varchar(20)    NOT NULL,
        status              varchar(20)    NOT NULL,     /* INSTALLING / COMPLETED / FAILED */
        started_utc         datetime2(0)   NOT NULL,
        started_server_time datetime2(0)   NOT NULL,     /* SYSDATETIME(): comparable with sys.objects.create_date */
        finished_utc        datetime2(0)   NULL,
        prev_version        varchar(20)    NULL,
        prev_engine_enabled nvarchar(20)   NULL,
        installed_by        sysname        NOT NULL CONSTRAINT DF_mon_RH_by   DEFAULT (ORIGINAL_LOGIN()),
        host_name           nvarchar(128)  NULL     CONSTRAINT DF_mon_RH_host DEFAULT (HOST_NAME()),
        selftest_errors     int            NULL,
        selftest_warnings   int            NULL,
        notes               nvarchar(4000) NULL
    );
END;
GO

DECLARE @version varchar(20) = '5.13.3';
DECLARE @prev varchar(20) = (SELECT TOP (1) version FROM mon.ReleaseHistory WHERE status = 'COMPLETED' ORDER BY release_id DESC);
/* an earlier install whose gate could not find its row (fixed in 5.6.3) is still the version that runs */
IF @prev IS NULL
    SET @prev = (SELECT TOP (1) CONCAT(version, N' (', status, N')') FROM mon.ReleaseHistory ORDER BY release_id DESC);
DECLARE @prev_engine nvarchar(20) = NULL;

/* Abandon an earlier install that never finished (e.g. the script was stopped half way). */
UPDATE mon.ReleaseHistory SET status = 'FAILED', finished_utc = SYSUTCDATETIME(),
       notes = CONCAT(notes, N' Superseded by a new install before it completed.')
WHERE status = 'INSTALLING';

IF OBJECT_ID(N'mon.Setting', N'U') IS NOT NULL
BEGIN
    SELECT @prev_engine = setting_value FROM mon.Setting WHERE setting_name = 'engine_enabled';
    /* If a previous failed install left the engine paused, restore the value it had before that install. */
    IF @prev_engine = N'0'
       AND EXISTS (SELECT 1 FROM mon.ReleaseHistory WHERE status = 'FAILED' AND prev_engine_enabled IS NOT NULL)
        SELECT TOP (1) @prev_engine = prev_engine_enabled FROM mon.ReleaseHistory
        WHERE prev_engine_enabled IS NOT NULL ORDER BY release_id DESC;
    UPDATE mon.Setting SET setting_value = N'0' WHERE setting_name = 'engine_enabled';
END;

INSERT mon.ReleaseHistory(version, status, started_utc, started_server_time, prev_version, prev_engine_enabled)
VALUES (@version, 'INSTALLING', SYSUTCDATETIME(), DATEADD(SECOND, -1, SYSDATETIME()), @prev, @prev_engine);
/* [5.6.3] remember THIS install's row for the release gate at the end of the script */
DECLARE @rid int = SCOPE_IDENTITY();
EXEC sys.sp_set_session_context @key = N'mon_release_id', @value = @rid;
EXEC sys.sp_set_session_context @key = N'mon_initial_ok', @value = 0;   /* [5.11.1] set to 1 by the initial-collection batch */

PRINT CONCAT(N'MON install ', @version, N' started (previous: ', ISNULL(@prev, N'none'), N'). Engine paused until the self-test passes.');
GO

/*
   Re-install / upgrade: stop the running engine loop first. Altering mon.usp_EngineLoop while
   it runs makes that execution fail with error 2801 ("definition ... has changed since it was
   compiled"). The job's every-minute schedule restarts it automatically with the new code.
*/
/* [5.6.2] stop only when it is really running (sp_stop_job on an idle job prints Msg 22022 even inside TRY).
   msdb.dbo.syssessions is not readable by the RDS master user (Msg 229), so "running" = an activity row
   started within the last 2 hours (one engine run lasts ~55 min) that has not stopped. */
IF EXISTS (SELECT 1
           FROM msdb.dbo.sysjobs AS j
           JOIN msdb.dbo.sysjobactivity AS a ON a.job_id = j.job_id
           WHERE j.name = N'MON - Engine'
             AND a.start_execution_date >= DATEADD(HOUR, -2, GETDATE())
             AND a.stop_execution_date IS NULL)
BEGIN
    BEGIN TRY
        EXEC msdb.dbo.sp_stop_job @job_name = N'MON - Engine';
        PRINT N'MON - Engine was running: stopped for the upgrade (restarts within 1 minute).';
        WAITFOR DELAY '00:00:05';
    END TRY
    BEGIN CATCH
        PRINT N'MON - Engine: could not be stopped (' + ERROR_MESSAGE() + N') - continuing.';
    END CATCH;
END;
GO

/* =============================================================================
   SECTION 1  -  CONFIGURATION
   ============================================================================= */

IF OBJECT_ID(N'mon.Setting', N'U') IS NULL
BEGIN
    CREATE TABLE mon.Setting
    (
        setting_name    varchar(64)     NOT NULL CONSTRAINT PK_mon_Setting PRIMARY KEY,
        setting_value   nvarchar(4000)  NOT NULL,
        value_type      varchar(10)     NOT NULL,
        category        varchar(30)     NOT NULL,
        description     nvarchar(1000)  NOT NULL,
        modified_utc    datetime2(0)    NOT NULL CONSTRAINT DF_mon_Setting_Mod DEFAULT SYSUTCDATETIME(),
        modified_by     sysname         NOT NULL CONSTRAINT DF_mon_Setting_By  DEFAULT ORIGINAL_LOGIN(),
        CONSTRAINT CK_mon_Setting_Type CHECK (value_type IN ('int','decimal','bit','text'))
    );
END;
GO

/*
   Seed. Every value is inserted only when missing, so per-server values (server_label, mail profile,
   recipients) and DBA overrides survive re-installation [5.11: nothing is force-applied any more].
   server_label comes from the label step at the top of the script (session context).
*/
;WITH Seed AS
(
    SELECT * FROM (VALUES
    /* name                            value                              type      category     force  description */
     ('server_label',                  CONVERT(nvarchar(4000), SESSION_CONTEXT(N'mon_server_label')), 'text', 'identity', 0, N'Display name used in subjects and headers.')
    ,('mail_profile',                  N'Notifications',                  'text',   'identity',   0, N'Database Mail profile.')
    ,('alert_recipients',              N'aleksey_kokit@miopartners.com',  'text',   'identity',   0, N'Recipients of immediate alert mail (semicolon separated).')
    ,('report_recipients',             N'aleksey_kokit@miopartners.com',  'text',   'identity',   0, N'Recipients of the daily digest / weekly heartbeat.')
    ,('display_time_zone',             N'Eastern Standard Time',          'text',   'identity',   0, N'Windows time-zone name used for display and the digest hour (DST aware).')
    ,('display_time_zone_label',       N'ET',                             'text',   'identity',   0, N'Short label printed after local times.')
    ,('blocking_sample_retention_days',N'30',                             'int',    'issues',     0, N'Retention for mon.BlockingSample chain rows (bulky).')
    ,('engine_enabled',                N'1',                              'bit',    'engine',     0, N'0 = the engine loop exits at the next iteration (graceful stop).')
    ,('engine_loop_minutes',           N'55',                             'int',    'engine',     0, N'How long one MON - Engine job execution loops before exiting.')
    ,('sample_interval_seconds',       N'30',                             'int',    'engine',     0, N'Blocking sampler interval inside the engine loop.')
    ,('collect_interval_minutes',      N'5',                              'int',    'engine',     0, N'Full collection + evaluation + alert interval.')
    ,('errorlog_interval_minutes',     N'15',                             'int',    'engine',     0, N'How often the RDS error log is read.')
    ,('send_immediate_alerts',         N'1',                              'bit',    'email',      0, N'Master switch for alert mail.')
    ,('send_daily_digest',             N'1',                              'bit',    'email',      0, N'Master switch for the digest.')
    ,('report_hour_local',             N'8',                              'int',    'email',      0, N'Digest hour in display_time_zone. If missed (outage) it is sent later the same day.')
    ,('heartbeat_weekday',             N'1',                              'int',    'email',      0, N'ISO weekday (1=Mon..7=Sun) on which a digest is sent even with no changes. 0 = never.')
    ,('alert_min_severity',            N'CRITICAL',                       'text',   'email',      0, N'CRITICAL or WARNING. Changes below this go to the digest only.')
    ,('alert_style',                   N'BRIEF',                          'text',   'email',      0, N'BRIEF = alert mail shows only what changed (the failure / the resolution), one line per issue. FULL = also the "still active" context table and the active counts.')
    ,('alert_on_resolve',              N'1',                              'bit',    'email',      0, N'Send a RESOLVED mail for issues that were alerted.')
    ,('reminder_minutes',              N'0',                              'int',    'email',      0, N'Re-send still-active CRITICAL issues after N minutes. 0 = off (pure change-only).')
    ,('jobfail_reminder_minutes',      N'1440',                           'int',    'email',      0, N'[5.7.2] A failed SQL Agent job is re-mailed every N minutes until the job succeeds, is disabled/deleted, or the issue is acknowledged (usp_AckIssue) or muted. Default daily. 0 = mail once only.')
    ,('realert_suppress_minutes',      N'60',                             'int',    'email',      0, N'Do not re-alert an escalation of an issue that was alerted CRITICAL within N minutes.')
    ,('email_max_rows_per_section',    N'40',                             'int',    'email',      0, N'Row cap per digest section (keeps mail under Gmail 102 KB clipping).')
    ,('resolve_grace_minutes',         N'10',                             'int',    'issues',     0, N'A state issue must be absent this long before it is RESOLVED (anti-flap).')
    ,('event_lookback_hours',          N'24',                             'int',    'issues',     0, N'Event issues (deadlock, job failure, error log) stay open this long, then EXPIRE silently.')
    ,('history_retention_days',        N'90',                             'int',    'issues',     0, N'Retention for all mon history tables.')
    ,('deadlock_severity',             N'WARNING',                        'text',   'issues',     0, N'Severity of a single deadlock (CRITICAL to alert on every deadlock).')
    ,('deadlock_storm_per_hour',       N'10',                             'int',    'issues',     0, N'Deadlocks in the last hour that raise a CRITICAL DEADLOCK_STORM.')
    ,('full_max_age_minutes',          N'1440',                           'int',    'backup',     0, N'Default FULL SLA for newly discovered databases.')
    ,('diff_max_age_minutes',          N'360',                            'int',    'backup',     0, N'Default DIFF/effective data backup SLA for new databases.')
    ,('diff_backup_enabled',           N'0',                              'bit',    'backup',     0, N'[5.9] Global switch for the DIFF backup check. 0 = OFF for every database (default; per-database checkboxes are kept but ignored). 1 = the per-database diff_backup checkbox decides.')
    ,('ola_enabled',                   N'0',                              'bit',    'ola',        0, N'[5.9] Global switch for Ola Hallengren monitoring: CommandLog collector, OLA_LOG check (CommandLog errors) and the Ola jobs (DatabaseBackup / DatabaseIntegrityCheck / IndexOptimize / cleanup) in the JOB_SLA check. 0 = OFF (default), 1 = ON. RDS native backup and custom jobs are not affected.')
    ,('log_max_age_minutes',           N'30',                             'int',    'backup',     0, N'Default LOG SLA for new FULL-recovery databases.')
    ,('checkdb_max_age_days',          N'8',                              'int',    'backup',     0, N'Default last-known-good CHECKDB SLA for new databases.')
    ,('rds_task_stuck_hours',          N'4',                              'int',    'backup',     0, N'RDS native backup task CREATED/IN_PROGRESS longer than this = stuck.')
    ,('blocking_capture_min_seconds',  N'15',                             'int',    'blocking',   0, N'Blocked waits shorter than this are ignored by the sampler.')
    ,('blocking_alert_minutes',        N'10',                             'int',    'blocking',   0, N'Blocking episode duration that raises a CRITICAL alert.')
    ,('blocking_max_sample_rows',      N'200',                            'int',    'blocking',   0, N'Max blocked-session rows stored per sample.')
    ,('long_query_warn_minutes',       N'30',                             'int',    'workload',   0, N'Request elapsed time -> WARNING.')
    ,('long_query_crit_minutes',       N'120',                            'int',    'workload',   0, N'Request elapsed time -> CRITICAL.')
    ,('long_query_exclude_agent',      N'1',                              'bit',    'workload',   0, N'Ignore SQL Agent job steps in the long-query check (covered by job duration check).')
    ,('open_tran_warn_minutes',        N'15',                             'int',    'workload',   0, N'Open transaction age -> WARNING.')
    ,('open_tran_crit_minutes',        N'60',                             'int',    'workload',   0, N'Open transaction age -> CRITICAL.')
    ,('job_duration_factor',           N'2.0',                            'decimal','jobs',       0, N'Running job elapsed > factor x 30-day median -> WARNING (2 x factor -> CRITICAL).')
    ,('job_duration_min_minutes',      N'15',                             'int',    'jobs',       0, N'Ignore job duration anomalies below this elapsed time.')
    ,('job_blocked_minutes',           N'5',                              'int',    'jobs',       0, N'[5.13.3] A running Agent job whose session is BLOCKED this long raises the JOB_LONG issue at once (no baseline needed) and names the head blocker.')
    ,('job_duration_baseline_days',    N'30',                             'int',    'jobs',       0, N'Window for the job duration median.')
    ,('log_used_warn_pct',             N'80',                             'int',    'capacity',   0, N'Transaction log used % -> WARNING.')
    ,('log_used_crit_pct',             N'90',                             'int',    'capacity',   0, N'Transaction log used % -> CRITICAL.')
    ,('storage_free_warn_pct',         N'15',                             'int',    'capacity',   0, N'Volume free % -> WARNING.')
    ,('storage_free_crit_pct',         N'10',                             'int',    'capacity',   0, N'Volume free % -> CRITICAL.')
    ,('file_near_max_pct',             N'90',                             'int',    'capacity',   0, N'File size vs MAXSIZE % -> CRITICAL.')
    ,('vlf_warn_count',                N'1000',                           'int',    'capacity',   0, N'VLF count -> WARNING.')
    ,('tempdb_used_warn_pct',          N'80',                             'int',    'capacity',   0, N'tempdb used % of allocated -> WARNING.')
    ,('cpu_warn_pct',                  N'85',                             'int',    'perf',       0, N'Average SQL CPU over the last 15 minutes -> WARNING.')
    ,('cpu_crit_pct',                  N'95',                             'int',    'perf',       0, N'Average SQL CPU over the last 15 minutes -> CRITICAL.')
    ,('io_latency_warn_ms',            N'200',                            'int',    'perf',       0, N'[5.10] Storage I/O pressure: average read OR write latency of a database file (ms per I/O) at or above this, sustained for io_pressure_minutes -> one server-level WARNING (IOLAT). Also the "slow" mark in the daily digest.')
    ,('io_latency_min_ios',            N'1000',                           'int',    'perf',       0, N'Daily digest only: minimum I/Os per hour before a file''s latency is shown.')
    ,('io_pressure_minutes',           N'5',                              'int',    'perf',       0, N'[5.10] Minutes the I/O latency must stay at/above io_latency_warn_ms before IOLAT opens (measured every collect_interval_minutes).')
    ,('io_pressure_min_ios',           N'100',                            'int',    'perf',       0, N'[5.10] Minimum reads (or writes) of a file in one collect interval before its latency counts - ignores a handful of slow I/Os on an idle file.')
    ,('io_pressure_hold_minutes',      N'15',                             'int',    'perf',       0, N'[5.10] IOLAT stays open this long after the pressure ends, so a burst-pause-burst pattern is one alert, not many.')
    ,('failed_login_warn_per_hour',    N'25',                             'int',    'security',   0, N'Failed logins in the last hour -> WARNING.')
    ,('collector_stale_minutes',       N'15',                             'int',    'self',       0, N'No successful full cycle for N minutes -> CRITICAL (watchdog).')
    ) AS v(setting_name, setting_value, value_type, category, force_update, description)
)
MERGE mon.Setting AS t
USING Seed AS s ON t.setting_name = s.setting_name
WHEN NOT MATCHED BY TARGET THEN
    INSERT (setting_name, setting_value, value_type, category, description)
    VALUES (s.setting_name, s.setting_value, s.value_type, s.category, s.description)
WHEN MATCHED AND (s.force_update = 1 OR t.description <> s.description OR t.category <> s.category) THEN
    UPDATE SET setting_value = CASE WHEN s.force_update = 1 THEN s.setting_value ELSE t.setting_value END,
               description   = s.description,
               category      = s.category,
               modified_utc  = SYSUTCDATETIME(),
               modified_by   = ORIGINAL_LOGIN();
GO

/* [5.10] one-time: the old I/O default (50 ms over an hour, per file) mailed on every busy hour. Move a
   never-changed 50 to the new 200 ms "sustained pressure" default; a value set by hand is kept. */
IF NOT EXISTS (SELECT 1 FROM mon.ReleaseHistory WHERE version = '5.10.0' AND status = 'COMPLETED')
BEGIN
    UPDATE mon.Setting SET setting_value = N'200', modified_utc = SYSUTCDATETIME(), modified_by = ORIGINAL_LOGIN()
    WHERE setting_name = 'io_latency_warn_ms' AND setting_value = N'50';
    IF @@ROWCOUNT > 0 PRINT N'5.10: io_latency_warn_ms 50 -> 200 ms (sustained for io_pressure_minutes = 5).';
END;
GO

/* [5.10] per-file cumulative I/O counters at every collect cycle (kept 3 hours) - IOLAT works on these deltas */
IF OBJECT_ID(N'mon.FileStatsRecent', N'U') IS NULL
BEGIN
    CREATE TABLE mon.FileStatsRecent
    (
        sample_utc         datetime2(0)  NOT NULL,
        database_id        int           NOT NULL,
        file_id            int           NOT NULL,
        num_reads          bigint        NOT NULL,
        io_stall_read_ms   bigint        NOT NULL,
        num_writes         bigint        NOT NULL,
        io_stall_write_ms  bigint        NOT NULL,
        CONSTRAINT PK_mon_FileStatsRecent PRIMARY KEY (sample_utc, database_id, file_id)
    );
END;
GO

/* [5.8] Deploying the same script on another instance: the forced mail_profile ('Notifications') may not
   exist there. If exactly one Database Mail profile is defined on this instance, use it (and say so). */
/* [5.10.1] On RDS the master user may not SELECT msdb.dbo.sysmail_profile (Msg 229). Ask Database Mail which
   profiles THIS login may use (sysmail_help_principalprofile_sp, allowed for DatabaseMailUserRole) - no error output. */
BEGIN TRY
    DECLARE @mp sysname = (SELECT setting_value FROM mon.Setting WHERE setting_name = 'mail_profile'),
            @only sysname = NULL, @nprof int = 0, @from_help bit = 0;
    IF OBJECT_ID(N'tempdb..#MailProf') IS NOT NULL DROP TABLE #MailProf;   /* [5.11.3] re-run in the same SSMS window */
    CREATE TABLE #MailProf (principal_id int NULL, principal_name sysname NULL, profile_id int NULL, profile_name sysname NULL, is_default bit NULL);
    BEGIN TRY
        INSERT #MailProf(profile_name) SELECT name FROM msdb.dbo.sysmail_profile;
    END TRY
    BEGIN CATCH
        SET @from_help = 1;
        INSERT #MailProf(principal_id, principal_name, profile_id, profile_name, is_default)
        EXEC msdb.dbo.sysmail_help_principalprofile_sp;
    END CATCH;
    SELECT @nprof = COUNT(DISTINCT profile_name), @only = MAX(profile_name) FROM #MailProf WHERE profile_name IS NOT NULL;
    /* only the full list (msdb.dbo.sysmail_profile) can prove a profile is missing; the per-login list from
       sysmail_help_principalprofile_sp cannot (public profiles, sysadmin) - then stay quiet, the self-test checks mail */
    IF @from_help = 0 AND NOT EXISTS (SELECT 1 FROM #MailProf WHERE profile_name = @mp)
    BEGIN
        IF @nprof = 1
        BEGIN
            UPDATE mon.Setting SET setting_value = @only, modified_utc = SYSUTCDATETIME(), modified_by = ORIGINAL_LOGIN()
            WHERE setting_name = 'mail_profile';
            PRINT CONCAT(N'mail_profile: ''', @mp, N''' does not exist on this instance - using the only Database Mail profile here: ''', @only, N'''.');
        END
        ELSE
            PRINT CONCAT(N'WARNING: mail_profile ''', @mp, N''' does not exist on this instance (', @nprof,
                         N' profile(s) in msdb.dbo.sysmail_profile). The self-test will fail: UPDATE OPS.mon.Setting SET setting_value = N''<profile>'' WHERE setting_name = ''mail_profile''; and re-run.');
    END;
    DROP TABLE #MailProf;
END TRY
BEGIN CATCH
    IF OBJECT_ID(N'tempdb..#MailProf') IS NOT NULL DROP TABLE #MailProf;
    PRINT CONCAT(N'mail_profile check skipped (not allowed to list Database Mail profiles here; sending is checked by the self-test): ', ERROR_MESSAGE());
END CATCH;
GO

IF OBJECT_ID(N'mon.DatabasePolicy', N'U') IS NULL
BEGIN
    CREATE TABLE mon.DatabasePolicy
    (
        database_name           sysname        NOT NULL CONSTRAINT PK_mon_DatabasePolicy PRIMARY KEY,
        is_monitored            bit            NOT NULL CONSTRAINT DF_mon_DBP_Mon   DEFAULT (1),
        require_full            bit            NOT NULL CONSTRAINT DF_mon_DBP_Full  DEFAULT (1),
        require_diff            bit            NOT NULL CONSTRAINT DF_mon_DBP_Diff  DEFAULT (1),
        require_log             bit            NOT NULL CONSTRAINT DF_mon_DBP_Log   DEFAULT (1),
        require_checkdb         bit            NOT NULL CONSTRAINT DF_mon_DBP_Chk   DEFAULT (1),
        full_max_age_minutes    int            NOT NULL,
        diff_max_age_minutes    int            NOT NULL,
        log_max_age_minutes     int            NOT NULL,
        checkdb_max_age_days    int            NOT NULL,
        notes                   nvarchar(1000) NULL,
        added_utc               datetime2(0)   NOT NULL CONSTRAINT DF_mon_DBP_Added DEFAULT SYSUTCDATETIME(),
        CONSTRAINT CK_mon_DBP_Ages CHECK (full_max_age_minutes > 0 AND diff_max_age_minutes > 0
                                          AND log_max_age_minutes > 0 AND checkdb_max_age_days > 0)
    );
END;
GO

IF OBJECT_ID(N'mon.JobPolicy', N'U') IS NULL
BEGIN
    CREATE TABLE mon.JobPolicy
    (
        job_id                  uniqueidentifier NOT NULL CONSTRAINT PK_mon_JobPolicy PRIMARY KEY,
        job_name                sysname          NOT NULL,
        job_type                varchar(30)      NOT NULL,
        is_monitored            bit              NOT NULL CONSTRAINT DF_mon_JP_Mon  DEFAULT (1),
        max_hours_since_success decimal(9,2)     NOT NULL,
        auto_discovered         bit              NOT NULL CONSTRAINT DF_mon_JP_Auto DEFAULT (1),
        last_seen_utc           datetime2(0)     NOT NULL CONSTRAINT DF_mon_JP_Seen DEFAULT SYSUTCDATETIME(),
        notes                   nvarchar(1000)   NULL,
        CONSTRAINT CK_mon_JP_Age CHECK (max_hours_since_success > 0)
    );
END;
GO

IF OBJECT_ID(N'mon.WaitTypeIgnore', N'U') IS NULL
BEGIN
    CREATE TABLE mon.WaitTypeIgnore
    (
        wait_type nvarchar(60) NOT NULL CONSTRAINT PK_mon_WaitTypeIgnore PRIMARY KEY
    );
END;
GO

/* Benign / idle waits (SQLskills list, trimmed to what matters on 2016-2022 + RDS). */
INSERT mon.WaitTypeIgnore(wait_type)
SELECT v.w
FROM (VALUES
 (N'BROKER_EVENTHANDLER'),(N'BROKER_RECEIVE_WAITFOR'),(N'BROKER_TASK_STOP'),(N'BROKER_TO_FLUSH'),
 (N'BROKER_TRANSMITTER'),(N'CHECKPOINT_QUEUE'),(N'CHKPT'),(N'CLR_AUTO_EVENT'),(N'CLR_MANUAL_EVENT'),
 (N'CLR_SEMAPHORE'),(N'CXCONSUMER'),(N'DBMIRROR_DBM_EVENT'),(N'DBMIRROR_EVENTS_QUEUE'),(N'DBMIRROR_WORKER_QUEUE'),
 (N'DBMIRRORING_CMD'),(N'DIRTY_PAGE_POLL'),(N'DISPATCHER_QUEUE_SEMAPHORE'),(N'EXECSYNC'),(N'FSAGENT'),
 (N'FT_IFTS_SCHEDULER_IDLE_WAIT'),(N'FT_IFTSHC_MUTEX'),(N'HADR_CLUSAPI_CALL'),(N'HADR_FILESTREAM_IOMGR_IOCOMPLETION'),
 (N'HADR_LOGCAPTURE_WAIT'),(N'HADR_NOTIFICATION_DEQUEUE'),(N'HADR_TIMER_TASK'),(N'HADR_WORK_QUEUE'),
 (N'KSOURCE_WAKEUP'),(N'LAZYWRITER_SLEEP'),(N'LOGMGR_QUEUE'),(N'MEMORY_ALLOCATION_EXT'),(N'ONDEMAND_TASK_QUEUE'),
 (N'PARALLEL_REDO_DRAIN_WORKER'),(N'PARALLEL_REDO_LOG_CACHE'),(N'PARALLEL_REDO_TRAN_LIST'),(N'PARALLEL_REDO_WORKER_SYNC'),
 (N'PARALLEL_REDO_WORKER_WAIT_WORK'),(N'PREEMPTIVE_OS_FLUSHFILEBUFFERS'),(N'PREEMPTIVE_XE_GETTARGETSTATE'),
 (N'PVS_PREALLOCATE'),(N'PWAIT_ALL_COMPONENTS_INITIALIZED'),(N'PWAIT_DIRECTLOGCONSUMER_GETNEXT'),
 (N'PWAIT_EXTENSIBILITY_CLEANUP_TASK'),(N'QDS_PERSIST_TASK_MAIN_LOOP_SLEEP'),(N'QDS_ASYNC_QUEUE'),
 (N'QDS_CLEANUP_STALE_QUERIES_TASK_MAIN_LOOP_SLEEP'),(N'QDS_SHUTDOWN_QUEUE'),(N'REDO_THREAD_PENDING_WORK'),
 (N'REQUEST_FOR_DEADLOCK_SEARCH'),(N'RESOURCE_QUEUE'),(N'SERVER_IDLE_CHECK'),(N'SLEEP_BPOOL_FLUSH'),
 (N'SLEEP_DBSTARTUP'),(N'SLEEP_DCOMSTARTUP'),(N'SLEEP_MASTERDBREADY'),(N'SLEEP_MASTERMDREADY'),
 (N'SLEEP_MASTERUPGRADED'),(N'SLEEP_MSDBSTARTUP'),(N'SLEEP_SYSTEMTASK'),(N'SLEEP_TASK'),(N'SLEEP_TEMPDBSTARTUP'),
 (N'SNI_HTTP_ACCEPT'),(N'SOS_WORK_DISPATCHER'),(N'SP_SERVER_DIAGNOSTICS_SLEEP'),(N'SQLTRACE_BUFFER_FLUSH'),
 (N'SQLTRACE_INCREMENTAL_FLUSH_SLEEP'),(N'SQLTRACE_WAIT_ENTRIES'),(N'UCS_SESSION_REGISTRATION'),
 (N'VDI_CLIENT_OTHER'),(N'WAIT_FOR_RESULTS'),(N'WAITFOR'),(N'WAITFOR_TASKSHUTDOWN'),(N'WAIT_XTP_RECOVERY'),
 (N'WAIT_XTP_HOST_WAIT'),(N'WAIT_XTP_OFFLINE_CKPT_NEW_LOG'),(N'WAIT_XTP_CKPT_CLOSE'),(N'XE_DISPATCHER_JOIN'),
 (N'XE_DISPATCHER_WAIT'),(N'XE_TIMER_EVENT'),(N'XE_LIVE_TARGET_TVF'),(N'BACKUPIO'),(N'BACKUPBUFFER'),
 (N'BACKUPTHREAD')  /* backup waits: RDS log backups every 5 min would dominate the list otherwise */
) AS v(w)
WHERE NOT EXISTS (SELECT 1 FROM mon.WaitTypeIgnore AS i WHERE i.wait_type = v.w);
GO

/* =============================================================================
   SECTION 2  -  COLLECTED STATE & HISTORY  (all *_utc columns are UTC)
   ============================================================================= */

IF OBJECT_ID(N'mon.RdsTask', N'U') IS NULL
BEGIN
    CREATE TABLE mon.RdsTask
    (
        task_id             int            NOT NULL CONSTRAINT PK_mon_RdsTask PRIMARY KEY,
        task_type           nvarchar(128)  NULL,
        database_name       sysname        NULL,
        percent_complete    decimal(9,2)   NULL,
        duration_minutes    int            NULL,
        lifecycle           nvarchar(40)   NULL,
        task_info           nvarchar(max)  NULL,
        last_updated_utc    datetime2(0)   NULL,
        created_utc         datetime2(0)   NULL,
        s3_object_arn       nvarchar(4000) NULL,
        first_collected_utc datetime2(0)   NOT NULL CONSTRAINT DF_mon_RdsTask_F DEFAULT SYSUTCDATETIME(),
        last_collected_utc  datetime2(0)   NOT NULL CONSTRAINT DF_mon_RdsTask_L DEFAULT SYSUTCDATETIME()
    );
    CREATE INDEX IX_mon_RdsTask_Db ON mon.RdsTask(database_name, task_type, last_updated_utc DESC);
END;
GO

IF OBJECT_ID(N'mon.TlogBackup', N'U') IS NULL
BEGIN
    CREATE TABLE mon.TlogBackup
    (
        database_name        sysname        NOT NULL,
        rds_backup_seq_id    int            NOT NULL,
        backup_file_time_utc datetime2(0)   NOT NULL,
        starting_lsn         numeric(25,0)  NULL,
        ending_lsn           numeric(25,0)  NULL,
        is_log_chain_broken  bit            NULL,
        file_size_bytes      bigint         NULL,
        collected_utc        datetime2(0)   NOT NULL CONSTRAINT DF_mon_Tlog_C DEFAULT SYSUTCDATETIME(),
        CONSTRAINT PK_mon_TlogBackup PRIMARY KEY (database_name, rds_backup_seq_id)
    );
    CREATE INDEX IX_mon_TlogBackup_Time ON mon.TlogBackup(database_name, backup_file_time_utc DESC);
END;
GO

IF OBJECT_ID(N'mon.BackupStatus', N'U') IS NULL
BEGIN
    CREATE TABLE mon.BackupStatus
    (
        database_name     sysname        NOT NULL CONSTRAINT PK_mon_BackupStatus PRIMARY KEY,
        collected_utc     datetime2(0)   NOT NULL,
        full_finish_utc   datetime2(0)   NULL,
        full_duration_s   int            NULL,
        full_size_bytes   bigint         NULL,
        full_source       varchar(20)    NULL,
        full_location     nvarchar(1000) NULL,
        diff_finish_utc   datetime2(0)   NULL,
        diff_duration_s   int            NULL,
        diff_size_bytes   bigint         NULL,
        diff_source       varchar(20)    NULL,
        log_finish_utc    datetime2(0)   NULL,
        log_size_bytes    bigint         NULL,
        log_source        varchar(20)    NULL,
        log_chain_broken  bit            NULL,
        note              nvarchar(1000) NULL
    );
END;
GO

IF OBJECT_ID(N'mon.DatabaseStatus', N'U') IS NULL
BEGIN
    CREATE TABLE mon.DatabaseStatus
    (
        database_name            sysname        NOT NULL CONSTRAINT PK_mon_DatabaseStatus PRIMARY KEY,
        database_id              int            NULL,
        is_present               bit            NOT NULL,
        collected_utc            datetime2(0)   NOT NULL,
        state_desc               nvarchar(60)   NULL,
        user_access_desc         nvarchar(60)   NULL,
        is_read_only             bit            NULL,
        recovery_model           nvarchar(60)   NULL,
        compatibility_level      tinyint        NULL,
        owner_name               sysname        NULL,
        page_verify              nvarchar(60)   NULL,
        is_auto_close_on         bit            NULL,
        is_auto_shrink_on        bit            NULL,
        is_rcsi_on               bit            NULL,
        snapshot_isolation       nvarchar(60)   NULL,
        log_reuse_wait_desc      nvarchar(60)   NULL,
        create_date_utc          datetime2(0)   NULL,
        data_size_mb             decimal(19,2)  NULL,
        data_used_mb             decimal(19,2)  NULL,
        log_size_mb              decimal(19,2)  NULL,
        log_used_pct             decimal(9,2)   NULL,
        vlf_total                int            NULL,
        vlf_active               int            NULL,
        log_since_backup_mb      decimal(19,2)  NULL,
        dmv_log_backup_utc       datetime2(0)   NULL,
        last_checkdb_utc         datetime2(0)   NULL,
        qs_desired_state         nvarchar(60)   NULL,
        qs_actual_state          nvarchar(60)   NULL,
        qs_readonly_reason       int            NULL,
        pct_growth_files         int            NULL,
        max_file_pct_of_maxsize  decimal(9,2)   NULL,
        max_file_name            sysname        NULL,
        collection_error         nvarchar(1000) NULL
    );
END;
GO

IF OBJECT_ID(N'mon.DatabaseConfigBaseline', N'U') IS NULL
BEGIN
    CREATE TABLE mon.DatabaseConfigBaseline
    (
        database_name   sysname        NOT NULL,
        property_name   varchar(40)    NOT NULL,
        baseline_value  nvarchar(256)  NULL,
        accepted_utc    datetime2(0)   NOT NULL CONSTRAINT DF_mon_Base_Acc DEFAULT SYSUTCDATETIME(),
        accepted_by     sysname        NOT NULL CONSTRAINT DF_mon_Base_By  DEFAULT ORIGINAL_LOGIN(),
        CONSTRAINT PK_mon_DatabaseConfigBaseline PRIMARY KEY (database_name, property_name)
    );
END;
GO

IF OBJECT_ID(N'mon.AgentJobRun', N'U') IS NULL
BEGIN
    CREATE TABLE mon.AgentJobRun
    (
        job_id          uniqueidentifier NOT NULL,
        instance_id     int              NOT NULL,
        job_name        sysname          NOT NULL,
        run_status      tinyint          NOT NULL,   /* 0 fail, 1 ok, 2 retry, 3 cancel */
        run_start_utc   datetime2(0)     NOT NULL,
        duration_s      int              NOT NULL,
        message         nvarchar(4000)   NULL,
        imported_utc    datetime2(0)     NOT NULL CONSTRAINT DF_mon_AJR_Imp DEFAULT SYSUTCDATETIME(),
        CONSTRAINT PK_mon_AgentJobRun PRIMARY KEY (job_id, instance_id)
    );
    CREATE INDEX IX_mon_AgentJobRun_Start ON mon.AgentJobRun(job_id, run_start_utc DESC) INCLUDE (run_status, duration_s);
END;
GO

IF OBJECT_ID(N'mon.AgentFailure', N'U') IS NULL
BEGIN
    CREATE TABLE mon.AgentFailure
    (
        job_id            uniqueidentifier NOT NULL,
        instance_id       int              NOT NULL,
        job_name          sysname          NOT NULL,
        run_status        tinyint          NOT NULL,
        run_start_utc     datetime2(0)     NOT NULL,
        duration_s        int              NOT NULL,
        failed_step_id    int              NULL,
        failed_step_name  sysname          NULL,
        message           nvarchar(4000)   NULL,
        collected_utc     datetime2(0)     NOT NULL CONSTRAINT DF_mon_AF_C DEFAULT SYSUTCDATETIME(),
        CONSTRAINT PK_mon_AgentFailure PRIMARY KEY (job_id, instance_id)
    );
    CREATE INDEX IX_mon_AgentFailure_Time ON mon.AgentFailure(run_start_utc DESC);
END;
GO

IF OBJECT_ID(N'mon.Deadlock', N'U') IS NULL
BEGIN
    CREATE TABLE mon.Deadlock
    (
        deadlock_hash     binary(32)     NOT NULL CONSTRAINT PK_mon_Deadlock PRIMARY KEY,
        event_utc         datetime2(3)   NOT NULL,
        database_name     sysname        NULL,
        process_count     int            NULL,
        victim_login      sysname        NULL,
        victim_host       nvarchar(128)  NULL,
        victim_app        nvarchar(256)  NULL,
        victim_sql        nvarchar(2000) NULL,
        survivor_sql      nvarchar(2000) NULL,
        objects           nvarchar(1000) NULL,
        deadlock_xml      xml            NOT NULL,
        collected_utc     datetime2(0)   NOT NULL CONSTRAINT DF_mon_DL_C DEFAULT SYSUTCDATETIME()
    );
    CREATE INDEX IX_mon_Deadlock_Time ON mon.Deadlock(event_utc DESC);
END;
GO

IF OBJECT_ID(N'mon.ErrorLogEvent', N'U') IS NULL
BEGIN
    CREATE TABLE mon.ErrorLogEvent
    (
        event_hash      binary(32)     NOT NULL CONSTRAINT PK_mon_ErrorLogEvent PRIMARY KEY,
        log_utc         datetime2(0)   NOT NULL,
        process_info    nvarchar(100)  NULL,
        error_number    int            NULL,
        severity        varchar(10)    NOT NULL,
        message         nvarchar(4000) NOT NULL,
        collected_utc   datetime2(0)   NOT NULL CONSTRAINT DF_mon_ELE_C DEFAULT SYSUTCDATETIME()
    );
    CREATE INDEX IX_mon_ErrorLogEvent_Time ON mon.ErrorLogEvent(log_utc DESC);
END;
GO

IF OBJECT_ID(N'mon.LoginFailure', N'U') IS NULL
BEGIN
    CREATE TABLE mon.LoginFailure
    (
        hour_utc        datetime2(0)   NOT NULL,
        login_name      nvarchar(128)  NOT NULL,
        client_address  nvarchar(64)   NOT NULL,
        reason          nvarchar(200)  NOT NULL,
        failures        int            NOT NULL,
        CONSTRAINT PK_mon_LoginFailure PRIMARY KEY (hour_utc, login_name, client_address, reason)
    );
END;
GO

IF OBJECT_ID(N'mon.PerfSample', N'U') IS NULL
BEGIN
    CREATE TABLE mon.PerfSample
    (
        sample_utc               datetime2(0)  NOT NULL CONSTRAINT PK_mon_PerfSample PRIMARY KEY,
        ple_sec                  bigint        NULL,
        memory_grants_pending    int           NULL,
        batch_requests_total     bigint        NULL,
        user_connections         int           NULL,
        target_mem_mb            bigint        NULL,
        total_mem_mb             bigint        NULL,
        tempdb_size_mb           decimal(19,2) NULL,
        tempdb_used_mb           decimal(19,2) NULL,
        tempdb_version_store_mb  decimal(19,2) NULL,
        tempdb_user_obj_mb       decimal(19,2) NULL,
        tempdb_internal_obj_mb   decimal(19,2) NULL,
        sqlserver_start_utc      datetime2(0)  NULL
    );
END;
GO

IF OBJECT_ID(N'mon.CpuSample', N'U') IS NULL
BEGIN
    CREATE TABLE mon.CpuSample
    (
        sample_utc      datetime2(0) NOT NULL CONSTRAINT PK_mon_CpuSample PRIMARY KEY,
        sql_cpu_pct     tinyint      NOT NULL,
        other_cpu_pct   tinyint      NOT NULL
    );
END;
GO

IF OBJECT_ID(N'mon.StorageSample', N'U') IS NULL
BEGIN
    CREATE TABLE mon.StorageSample
    (
        sample_utc          datetime2(0)  NOT NULL,
        volume_mount_point  nvarchar(256) NOT NULL,
        total_bytes         bigint        NULL,
        available_bytes     bigint        NULL,
        CONSTRAINT PK_mon_StorageSample PRIMARY KEY (sample_utc, volume_mount_point)
    );
END;
GO

IF OBJECT_ID(N'mon.WaitStatsSnapshot', N'U') IS NULL
BEGIN
    CREATE TABLE mon.WaitStatsSnapshot
    (
        snapshot_utc    datetime2(0)  NOT NULL,
        wait_type       nvarchar(60)  NOT NULL,
        waiting_tasks   bigint        NOT NULL,
        wait_ms         bigint        NOT NULL,
        signal_ms       bigint        NOT NULL,
        CONSTRAINT PK_mon_WaitStatsSnapshot PRIMARY KEY (snapshot_utc, wait_type)
    );
END;
GO

IF OBJECT_ID(N'mon.FileStatsSnapshot', N'U') IS NULL
BEGIN
    CREATE TABLE mon.FileStatsSnapshot
    (
        snapshot_utc       datetime2(0)  NOT NULL,
        database_id        int           NOT NULL,
        file_id            int           NOT NULL,
        database_name      sysname       NULL,
        logical_name       sysname       NULL,
        type_desc          nvarchar(60)  NULL,
        num_reads          bigint        NOT NULL,
        io_stall_read_ms   bigint        NOT NULL,
        num_writes         bigint        NOT NULL,
        io_stall_write_ms  bigint        NOT NULL,
        bytes_read         bigint        NOT NULL,
        bytes_written      bigint        NOT NULL,
        CONSTRAINT PK_mon_FileStatsSnapshot PRIMARY KEY (snapshot_utc, database_id, file_id)
    );
END;
GO

/* ---------- Blocking ---------- */

IF OBJECT_ID(N'mon.BlockingEpisode', N'U') IS NULL
BEGIN
    CREATE TABLE mon.BlockingEpisode
    (
        episode_id           bigint         IDENTITY(1,1) NOT NULL CONSTRAINT PK_mon_BlockingEpisode PRIMARY KEY,
        head_session_id      smallint       NOT NULL,
        head_login_time      datetime       NOT NULL,   /* identifies the connection */
        blocked_since_utc    datetime2(0)   NOT NULL,   /* earliest wait start seen */
        first_sample_utc     datetime2(0)   NOT NULL,
        last_seen_utc        datetime2(0)   NOT NULL,
        ended_utc            datetime2(0)   NULL,
        is_open              bit            NOT NULL,
        sample_count         int            NOT NULL,
        max_blocked_count    int            NOT NULL,
        max_wait_ms          bigint         NOT NULL,
        head_status          nvarchar(30)   NULL,
        head_login           nvarchar(128)  NULL,
        head_host            nvarchar(128)  NULL,
        head_program         nvarchar(256)  NULL,
        head_database        sysname        NULL,
        head_open_tran_count int            NULL,
        head_tran_begin_utc  datetime2(0)   NULL,
        head_command         nvarchar(32)   NULL,
        head_wait_type       nvarchar(60)   NULL,
        head_sql             nvarchar(4000) NULL,
        head_input_buffer    nvarchar(4000) NULL,
        top_wait_type        nvarchar(60)   NULL,
        top_wait_resource    nvarchar(256)  NULL,
        blocked_sql_sample   nvarchar(2000) NULL,
        databases_affected   nvarchar(1000) NULL
    );
    CREATE INDEX IX_mon_BlockingEpisode_Open ON mon.BlockingEpisode(is_open, head_session_id, head_login_time);
    CREATE INDEX IX_mon_BlockingEpisode_Time ON mon.BlockingEpisode(last_seen_utc DESC);
END;
GO

IF OBJECT_ID(N'mon.BlockingSample', N'U') IS NULL
BEGIN
    CREATE TABLE mon.BlockingSample
    (
        sample_utc           datetime2(0)   NOT NULL,
        episode_id           bigint         NOT NULL,
        session_id           smallint       NOT NULL,
        blocking_session_id  smallint       NOT NULL,
        chain_level          tinyint        NOT NULL,
        wait_type            nvarchar(60)   NULL,
        wait_ms              bigint         NULL,
        wait_resource        nvarchar(256)  NULL,
        database_name        sysname        NULL,
        login_name           nvarchar(128)  NULL,
        host_name            nvarchar(128)  NULL,
        program_name         nvarchar(256)  NULL,
        statement_text       nvarchar(2000) NULL,
        CONSTRAINT PK_mon_BlockingSample PRIMARY KEY (sample_utc, session_id)
    );
    CREATE INDEX IX_mon_BlockingSample_Episode ON mon.BlockingSample(episode_id, sample_utc);
END;
GO

/* =============================================================================
   SECTION 3  -  ISSUE ENGINE, MUTES, NOTIFICATIONS, SELF-HEALTH
   ============================================================================= */

IF OBJECT_ID(N'mon.Issue', N'U') IS NULL
BEGIN
    CREATE TABLE mon.Issue
    (
        issue_id          bigint          IDENTITY(1,1) NOT NULL CONSTRAINT PK_mon_Issue PRIMARY KEY,
        issue_key         nvarchar(400)   NOT NULL,
        category          varchar(40)     NOT NULL,
        severity          varchar(10)     NOT NULL,
        is_event          bit             NOT NULL,
        database_name     sysname         NULL,
        title             nvarchar(400)   NOT NULL,
        detail            nvarchar(4000)  NULL,
        ref_id            bigint          NULL,
        event_utc         datetime2(0)    NULL,
        first_seen_utc    datetime2(0)    NOT NULL,
        last_seen_utc     datetime2(0)    NOT NULL,
        last_critical_utc datetime2(0)    NULL,
        resolved_utc      datetime2(0)    NULL,
        close_type        varchar(10)     NULL,
        is_active         bit             NOT NULL,
        is_muted          bit             NOT NULL CONSTRAINT DF_mon_Issue_Muted DEFAULT (0),
        alert_sent_utc    datetime2(0)    NULL,
        alert_severity    varchar(10)     NULL,
        last_reminder_utc datetime2(0)    NULL,
        CONSTRAINT CK_mon_Issue_Sev CHECK (severity IN ('CRITICAL','WARNING'))
    );
    CREATE UNIQUE INDEX UX_mon_Issue_ActiveKey ON mon.Issue(issue_key) WHERE is_active = 1;
    CREATE INDEX IX_mon_Issue_Active ON mon.Issue(is_active, category) INCLUDE (severity, issue_key, last_seen_utc);
    CREATE INDEX IX_mon_Issue_Resolved ON mon.Issue(resolved_utc) WHERE resolved_utc IS NOT NULL;
END;
GO

IF OBJECT_ID(N'mon.IssueChange', N'U') IS NULL
BEGIN
    CREATE TABLE mon.IssueChange
    (
        change_id        bigint        IDENTITY(1,1) NOT NULL CONSTRAINT PK_mon_IssueChange PRIMARY KEY,
        issue_id         bigint        NOT NULL,
        change_type      varchar(12)   NOT NULL,
        old_severity     varchar(10)   NULL,
        new_severity     varchar(10)   NULL,
        change_utc       datetime2(0)  NOT NULL,
        alert_status     varchar(10)   NULL,        /* NULL = pending, SENT, SKIPPED */
        alert_utc        datetime2(0)  NULL,
        notification_id  bigint        NULL,
        CONSTRAINT CK_mon_IssueChange_Type CHECK (change_type IN ('OPENED','ESCALATED','DEESCALATED','RESOLVED','EXPIRED'))
    );
    CREATE INDEX IX_mon_IssueChange_Pending ON mon.IssueChange(change_id) INCLUDE (issue_id, change_type) WHERE alert_status IS NULL;
    CREATE INDEX IX_mon_IssueChange_Time ON mon.IssueChange(change_utc) INCLUDE (issue_id, change_type);
END;
GO

IF OBJECT_ID(N'mon.IssueMute', N'U') IS NULL
BEGIN
    CREATE TABLE mon.IssueMute
    (
        mute_id       int            IDENTITY(1,1) NOT NULL CONSTRAINT PK_mon_IssueMute PRIMARY KEY,
        key_pattern   nvarchar(400)  NOT NULL,     /* LIKE pattern on issue_key, e.g. N'LONGQ:%' */
        until_utc     datetime2(0)   NOT NULL,
        reason        nvarchar(400)  NOT NULL,
        created_utc   datetime2(0)   NOT NULL CONSTRAINT DF_mon_Mute_C  DEFAULT SYSUTCDATETIME(),
        created_by    sysname        NOT NULL CONSTRAINT DF_mon_Mute_By DEFAULT ORIGINAL_LOGIN()
    );
END;
GO

IF OBJECT_ID(N'mon.Notification', N'U') IS NULL
BEGIN
    CREATE TABLE mon.Notification
    (
        notification_id    bigint          IDENTITY(1,1) NOT NULL CONSTRAINT PK_mon_Notification PRIMARY KEY,
        notification_type  varchar(20)     NOT NULL,   /* ALERT, DIGEST, HEARTBEAT, DIGEST_SKIPPED, WATCHDOG */
        created_utc        datetime2(0)    NOT NULL,
        report_date_local  date            NULL,
        subject            nvarchar(255)   NULL,
        recipients         nvarchar(4000)  NULL,
        mailitem_id        int             NULL,
        send_ok            bit             NULL,
        error_message      nvarchar(2000)  NULL,
        change_count       int             NULL,
        active_critical    int             NULL,
        active_warning     int             NULL,
        body_kb            int             NULL,
        last_change_id     bigint          NULL
    );
    CREATE INDEX IX_mon_Notification_Type ON mon.Notification(notification_type, created_utc DESC);
END;
GO

IF COL_LENGTH(N'mon.Notification', N'last_change_id') IS NULL
    ALTER TABLE mon.Notification ADD last_change_id bigint NULL;
GO
/* [rev 5.6] issue workflow: acknowledge (who is working on it) and manual resolution notes */
IF COL_LENGTH(N'mon.Issue', N'ack_utc') IS NULL
    ALTER TABLE mon.Issue ADD ack_utc datetime2(0) NULL, ack_by sysname NULL, ack_note nvarchar(1000) NULL,
                              resolve_note nvarchar(1000) NULL, resolved_by sysname NULL;
GO

IF OBJECT_ID(N'mon.ComponentStatus', N'U') IS NULL
BEGIN
    CREATE TABLE mon.ComponentStatus
    (
        component_name        varchar(40)    NOT NULL CONSTRAINT PK_mon_ComponentStatus PRIMARY KEY,
        last_attempt_utc      datetime2(3)   NOT NULL,
        last_success_utc      datetime2(3)   NULL,
        last_duration_ms      int            NULL,
        consecutive_failures  int            NOT NULL CONSTRAINT DF_mon_CS_Fail DEFAULT (0),
        last_error_number     int            NULL,
        last_error_message    nvarchar(2000) NULL,
        watermark_utc         datetime2(3)   NULL
    );
END;
GO

IF OBJECT_ID(N'mon.EngineRun', N'U') IS NULL
BEGIN
    CREATE TABLE mon.EngineRun
    (
        engine_run_id      bigint         IDENTITY(1,1) NOT NULL CONSTRAINT PK_mon_EngineRun PRIMARY KEY,
        started_utc        datetime2(0)   NOT NULL,
        last_heartbeat_utc datetime2(0)   NOT NULL,
        ended_utc          datetime2(0)   NULL,
        iterations         int            NOT NULL CONSTRAINT DF_mon_ER_It DEFAULT (0),
        full_cycles        int            NOT NULL CONSTRAINT DF_mon_ER_Fc DEFAULT (0),
        end_reason         nvarchar(400)  NULL
    );
END;
GO

/* =============================================================================
   SECTION 3b  -  CHECK MATRIX (what is monitored) + BACKUP INVENTORY    [rev 5.1]
   mon.DatabaseCheck  : one row per database, one bit column per check.
                        Edit in SSMS: right-click table > Edit Top 200 Rows,
                        or EXEC mon.usp_SetCheck. Source of truth for on/off.
   mon.ServerCheck    : instance-level checks (one row per check).
   mon.CheckCatalog   : what every check does, which issue keys it owns.
   mon.CheckChangeLog : audit of every change (who / when / old -> new).
   mon.BackupInventoryDaily : daily retention/inventory snapshot per DB/type.
   mon.DatabasePolicy keeps the SLA minutes only; its require_* / is_monitored
   flags are migrated once into mon.DatabaseCheck and no longer read.
   ============================================================================= */

INSERT mon.Setting(setting_name, setting_value, value_type, category, description)
SELECT v.n, v.v, v.t, v.c, v.d
FROM (VALUES
    ('backup_retention_target_days', N'7', 'int', 'backup',
     N'Default number of days of backup history each database must have (per-DB override: mon.DatabaseCheck.retention_days).')
) AS v(n, v, t, c, d)
WHERE NOT EXISTS (SELECT 1 FROM mon.Setting AS s WHERE s.setting_name = v.n);
GO

IF OBJECT_ID(N'mon.CheckCatalog', N'U') IS NULL
BEGIN
    CREATE TABLE mon.CheckCatalog
    (
        check_code     varchar(20)    NOT NULL CONSTRAINT PK_mon_CheckCatalog PRIMARY KEY,
        scope          varchar(10)    NOT NULL,          /* DATABASE | SERVER */
        column_name    sysname        NULL,              /* column in mon.DatabaseCheck (DATABASE scope) */
        key_pattern    nvarchar(100)  NULL,              /* LIKE pattern on mon.Issue.issue_key it owns */
        display_name   nvarchar(60)   NOT NULL,
        description    nvarchar(1000) NOT NULL,
        threshold_info nvarchar(400)  NULL,              /* which mon.Setting rows tune it */
        sort_order     int            NOT NULL,
        CONSTRAINT CK_mon_CheckCatalog_Scope CHECK (scope IN ('DATABASE', 'SERVER'))
    );
END;
GO

;WITH Seed AS
(
    SELECT * FROM (VALUES
    /* code            scope       column                   key pattern          display                  sort description / thresholds */
     ('MONITORED',     'DATABASE', 'monitored',             NULL,                N'Monitored',             10, N'Master switch. OFF = the database is ignored by every check and its open issues are closed silently.', NULL)
    ,('FULL',          'DATABASE', 'full_backup',           N'BACKUP:FULL:%',    N'Full backup',           20, N'Last FULL backup age vs SLA (msdb, RDS native task).', N'DatabasePolicy.full_max_age_minutes')
    ,('DIFF',          'DATABASE', 'diff_backup',           N'BACKUP:DIFF:%',    N'Diff backup',           30, N'Last DIFF or FULL (effective data backup) age vs SLA. Global switch: setting diff_backup_enabled (default 0 = OFF everywhere).', N'DatabasePolicy.diff_max_age_minutes / diff_backup_enabled')
    ,('LOG',           'DATABASE', 'log_backup',            N'BACKUP:LOG:%',     N'Log backup',            40, N'Last LOG backup age vs SLA, broken log chain. Not applicable to SIMPLE recovery.', N'DatabasePolicy.log_max_age_minutes')
    ,('RETENTION',     'DATABASE', 'backup_retention',      N'RETENTION:%',      N'Backup retention',      50, N'Backup history depth (days) vs target, no backups of an enabled type, gaps in the chain.', N'DatabaseCheck.retention_days / setting backup_retention_target_days')
    ,('CHECKDB',       'DATABASE', 'checkdb',               N'CHECKDB:%',        N'CHECKDB',               60, N'Last known good DBCC CHECKDB age.', N'DatabasePolicy.checkdb_max_age_days')
    ,('LOGUSED',       'DATABASE', 'log_used',              N'LOGUSED:%',        N'Log used %',            70, N'Transaction log fullness with log_reuse_wait explanation.', N'log_used_warn_pct / log_used_crit_pct')
    ,('VLF',           'DATABASE', 'vlf_count',             N'VLF:%',            N'VLF count',             80, N'Too many virtual log files.', N'vlf_warn_count')
    ,('FILEMAX',       'DATABASE', 'file_near_max',         N'FILEMAX:%',        N'File near MAXSIZE',     90, N'Data/log file close to its MAXSIZE.', N'file_near_max_pct')
    ,('DRIFT',         'DATABASE', 'config_drift',          N'DRIFT:%',          N'Config drift',         100, N'Recovery model, compat level, owner, page verify, RCSI, read-only... changed vs accepted baseline.', N'EXEC mon.usp_AcceptConfigBaseline')
    ,('CONFIG',        'DATABASE', 'config_best_practice',  N'CONFIG:%',         N'Best-practice config', 110, N'AUTO_CLOSE / AUTO_SHRINK ON, PAGE_VERIFY not CHECKSUM.', NULL)
    ,('QSTORE',        'DATABASE', 'query_store',           N'QSTORE:%',         N'Query Store',          120, N'Query Store forced to READ_ONLY (e.g. size limit reached).', NULL)
    ,('BLOCKING',      'DATABASE', 'blocking',              N'BLOCKING:%',       N'Blocking',             130, N'Blocking episode longer than the alert threshold (sampled every 30 s).', N'blocking_alert_minutes')
    ,('LONGQ',         'DATABASE', 'long_queries',          N'LONGQ:%',          N'Long queries',         140, N'Requests running longer than the thresholds.', N'long_query_warn_minutes / long_query_crit_minutes')
    ,('OPENTRAN',      'DATABASE', 'open_trans',            N'OPENTRAN:%',       N'Open transactions',    150, N'Idle or long open transactions (locks, log truncation).', N'open_tran_warn_minutes / open_tran_crit_minutes')
    ,('DEADLOCK',      'DATABASE', 'deadlocks',             N'DEADLOCK:%',       N'Deadlocks',            160, N'Each deadlock from system_health.', N'deadlock_severity')
    ,('IOLAT',         'DATABASE', 'io_latency',            N'IOLAT:%',          N'I/O latency',          170, N'[5.10] Storage under sustained pressure: a file''s read or write latency at/above the limit for several minutes. One server-level issue; unticking a database leaves its files out.', N'io_latency_warn_ms / io_pressure_minutes / io_pressure_min_ios / io_pressure_hold_minutes')
    ,('DB_STATE',      'SERVER',   NULL,                    N'DBSTATE:%',        N'Database state',       200, N'Database not ONLINE, SINGLE_USER, or dropped.', NULL)
    ,('AGENT_FAIL',    'SERVER',   NULL,                    N'JOBFAIL:%',        N'Agent job failures',   210, N'Any SQL Agent job failed or was cancelled.', N'event_lookback_hours')
    ,('JOB_SLA',       'SERVER',   NULL,                    N'JOBSLA:%',         N'Maintenance job SLA',  220, N'Ola Hallengren / RDS backup jobs: hours since last success, disabled, missing. Ola jobs only when ola_enabled = 1.', N'mon.JobPolicy.max_hours_since_success / ola_enabled')
    ,('JOB_LONG',      'SERVER',   NULL,                    N'JOBLONG:%',        N'Job duration anomaly', 230, N'Running job far longer than its 30-day median.', N'job_duration_factor / job_duration_min_minutes')
    ,('RDS_TASKS',     'SERVER',   NULL,                    N'RDS%',             N'RDS native tasks',     240, N'RDS native backup task failed, cancelled or stuck.', N'rds_task_stuck_hours')
    ,('ERRORLOG',      'SERVER',   NULL,                    N'ERRLOG:%',         N'SQL error log',        250, N'High-signal error log entries (823/824/825, 9002, 17883, sev 20+...).', NULL)
    ,('LOGIN_FAIL',    'SERVER',   NULL,                    N'LOGINFAIL',        N'Failed logins',        260, N'Burst of failed logins.', N'failed_login_warn_per_hour')
    ,('DEADLOCK_STORM','SERVER',   NULL,                    N'DEADLOCK_STORM',   N'Deadlock storm',       270, N'Many deadlocks in one hour.', N'deadlock_storm_per_hour')
    ,('CPU',           'SERVER',   NULL,                    N'CPU',              N'CPU',                  280, N'SQL Server CPU 15-minute average.', N'cpu_warn_pct / cpu_crit_pct')
    ,('MEMGRANTS',     'SERVER',   NULL,                    N'MEMGRANTS',        N'Memory grants',        290, N'Memory grants pending in consecutive samples.', NULL)
    ,('TEMPDB',        'SERVER',   NULL,                    N'TEMPDB',           N'tempdb',               300, N'tempdb used % of allocated.', N'tempdb_used_warn_pct')
    ,('STORAGE',       'SERVER',   NULL,                    N'STORAGE:%',        N'Storage',              310, N'SQL-visible volume free space.', N'storage_free_warn_pct / storage_free_crit_pct')
    ,('RESTART',       'SERVER',   NULL,                    N'RESTART:%',        N'Restart / failover',   320, N'SQL Server restarted or failed over.', NULL)
    ,('MAIL',          'SERVER',   NULL,                    N'MAIL:%',           N'Database Mail',        330, N'Database Mail items failed / stuck unsent.', NULL)
    ) AS v(check_code, scope, column_name, key_pattern, display_name, sort_order, description, threshold_info)
)
MERGE mon.CheckCatalog AS t
USING Seed AS s ON t.check_code = s.check_code
WHEN MATCHED THEN UPDATE SET scope = s.scope, column_name = s.column_name, key_pattern = s.key_pattern,
     display_name = s.display_name, description = s.description, threshold_info = s.threshold_info, sort_order = s.sort_order
WHEN NOT MATCHED THEN INSERT (check_code, scope, column_name, key_pattern, display_name, description, threshold_info, sort_order)
     VALUES (s.check_code, s.scope, s.column_name, s.key_pattern, s.display_name, s.description, s.threshold_info, s.sort_order);
GO

SET XACT_ABORT ON;
DECLARE @first_install bit = CASE WHEN OBJECT_ID(N'mon.DatabaseCheck', N'U') IS NULL THEN 1 ELSE 0 END;

IF @first_install = 1
BEGIN
    BEGIN TRANSACTION;   /* create + migrate atomically: a failed migration leaves no empty table behind */
    CREATE TABLE mon.DatabaseCheck
    (
        database_name         sysname        NOT NULL CONSTRAINT PK_mon_DatabaseCheck PRIMARY KEY,
        monitored             bit            NOT NULL CONSTRAINT DF_mon_DC_mon   DEFAULT (1),
        full_backup           bit            NOT NULL CONSTRAINT DF_mon_DC_full  DEFAULT (1),
        diff_backup           bit            NOT NULL CONSTRAINT DF_mon_DC_diff  DEFAULT (1),
        log_backup            bit            NOT NULL CONSTRAINT DF_mon_DC_log   DEFAULT (1),
        backup_retention      bit            NOT NULL CONSTRAINT DF_mon_DC_ret   DEFAULT (1),
        retention_days        int            NULL,     /* NULL = setting backup_retention_target_days */
        checkdb               bit            NOT NULL CONSTRAINT DF_mon_DC_chk   DEFAULT (1),
        log_used              bit            NOT NULL CONSTRAINT DF_mon_DC_logu  DEFAULT (1),
        vlf_count             bit            NOT NULL CONSTRAINT DF_mon_DC_vlf   DEFAULT (1),
        file_near_max         bit            NOT NULL CONSTRAINT DF_mon_DC_fmax  DEFAULT (1),
        config_drift          bit            NOT NULL CONSTRAINT DF_mon_DC_drift DEFAULT (1),
        config_best_practice  bit            NOT NULL CONSTRAINT DF_mon_DC_cfg   DEFAULT (1),
        query_store           bit            NOT NULL CONSTRAINT DF_mon_DC_qs    DEFAULT (1),
        blocking              bit            NOT NULL CONSTRAINT DF_mon_DC_blk   DEFAULT (1),
        long_queries          bit            NOT NULL CONSTRAINT DF_mon_DC_lq    DEFAULT (1),
        open_trans            bit            NOT NULL CONSTRAINT DF_mon_DC_ot    DEFAULT (1),
        deadlocks             bit            NOT NULL CONSTRAINT DF_mon_DC_dl    DEFAULT (1),
        io_latency            bit            NOT NULL CONSTRAINT DF_mon_DC_io    DEFAULT (1),
        notes                 nvarchar(400)  NULL,
        modified_utc          datetime2(0)   NOT NULL CONSTRAINT DF_mon_DC_mod   DEFAULT SYSUTCDATETIME(),
        modified_by           sysname        NOT NULL CONSTRAINT DF_mon_DC_by    DEFAULT ORIGINAL_LOGIN(),
        CONSTRAINT CK_mon_DC_Retention CHECK (retention_days IS NULL OR retention_days BETWEEN 1 AND 3650)
    );

    /* One-time migration of the rev 5.0 flags from mon.DatabasePolicy. */
    INSERT mon.DatabaseCheck(database_name, monitored, full_backup, diff_backup, log_backup, checkdb, notes)
    SELECT p.database_name, p.is_monitored, p.require_full, p.require_diff,
           CASE WHEN EXISTS (SELECT 1 FROM sys.databases AS d
                             WHERE d.name = p.database_name AND d.recovery_model_desc <> N'FULL')
                THEN 1 ELSE p.require_log END,   /* SIMPLE today: keep ON so a later switch to FULL is watched */
           p.require_checkdb, LEFT(p.notes, 400)
    FROM mon.DatabasePolicy AS p;
    COMMIT;
END;
GO

IF COL_LENGTH(N'mon.DatabaseCheck', N'storage_retention_days') IS NULL
    ALTER TABLE mon.DatabaseCheck ADD storage_retention_days int NULL;   /* declared file lifecycle on storage (days) [5.2] */
GO

IF OBJECT_ID(N'mon.ServerCheck', N'U') IS NULL
BEGIN
    CREATE TABLE mon.ServerCheck
    (
        check_code    varchar(20)   NOT NULL CONSTRAINT PK_mon_ServerCheck PRIMARY KEY,
        display_name  nvarchar(60)  NOT NULL,
        is_enabled    bit           NOT NULL CONSTRAINT DF_mon_SC_en  DEFAULT (1),
        notes         nvarchar(400) NULL,
        modified_utc  datetime2(0)  NOT NULL CONSTRAINT DF_mon_SC_mod DEFAULT SYSUTCDATETIME(),
        modified_by   sysname       NOT NULL CONSTRAINT DF_mon_SC_by  DEFAULT ORIGINAL_LOGIN()
    );
END;
GO

INSERT mon.ServerCheck(check_code, display_name)
SELECT c.check_code, c.display_name
FROM mon.CheckCatalog AS c
WHERE c.scope = 'SERVER'
  AND NOT EXISTS (SELECT 1 FROM mon.ServerCheck AS s WHERE s.check_code = c.check_code);

UPDATE s SET s.display_name = c.display_name
FROM mon.ServerCheck AS s JOIN mon.CheckCatalog AS c ON c.check_code = s.check_code
WHERE s.display_name <> c.display_name;
GO

IF OBJECT_ID(N'mon.CheckChangeLog', N'U') IS NULL
BEGIN
    CREATE TABLE mon.CheckChangeLog
    (
        change_log_id  bigint         IDENTITY(1,1) NOT NULL CONSTRAINT PK_mon_CheckChangeLog PRIMARY KEY,
        changed_utc    datetime2(0)   NOT NULL CONSTRAINT DF_mon_CCL_utc DEFAULT SYSUTCDATETIME(),
        changed_by     sysname        NOT NULL CONSTRAINT DF_mon_CCL_by  DEFAULT ORIGINAL_LOGIN(),
        host_name      nvarchar(128)  NULL     CONSTRAINT DF_mon_CCL_host DEFAULT HOST_NAME(),
        object_name    varchar(40)    NOT NULL,     /* DatabaseCheck | ServerCheck | Setting | DatabasePolicy */
        item_name      nvarchar(128)  NOT NULL,     /* database name, check code or setting name */
        property_name  nvarchar(128)  NOT NULL,
        old_value      nvarchar(4000) NULL,
        new_value      nvarchar(4000) NULL
    );
    CREATE INDEX IX_mon_CheckChangeLog_Time ON mon.CheckChangeLog(changed_utc DESC);
END;
GO

IF OBJECT_ID(N'mon.BackupInventoryDaily', N'U') IS NULL
BEGIN
    CREATE TABLE mon.BackupInventoryDaily
    (
        snapshot_date     date           NOT NULL,
        database_name     sysname        NOT NULL,
        backup_type       varchar(4)     NOT NULL,     /* FULL | DIFF | LOG */
        status            varchar(10)    NOT NULL,     /* OK | GAPS | SHORT | NONE | OFF | N/A */
        source_name       varchar(20)    NULL,
        backup_count      int            NOT NULL,
        oldest_utc        datetime2(0)   NULL,
        newest_utc        datetime2(0)   NULL,
        retention_days    decimal(9,1)   NULL,
        target_days       int            NULL,
        gaps              int            NULL,
        avg_interval_min  int            NULL,
        avg_bytes         bigint         NULL,
        total_bytes       bigint         NULL,
        captured_utc      datetime2(0)   NOT NULL CONSTRAINT DF_mon_BID_c DEFAULT SYSUTCDATETIME(),
        CONSTRAINT PK_mon_BackupInventoryDaily PRIMARY KEY (snapshot_date, database_name, backup_type)
    );
END;
GO

/* ---------- Audit triggers: every checkbox / setting change is logged ---------- */

CREATE OR ALTER TRIGGER mon.trg_DatabaseCheck_Audit
ON mon.DatabaseCheck
AFTER UPDATE
AS
BEGIN
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(@@PROCID) > 1 RETURN;

    INSERT mon.CheckChangeLog(object_name, item_name, property_name, old_value, new_value)
    SELECT 'DatabaseCheck', i.database_name, v.col, v.old_v, v.new_v
    FROM inserted AS i
    JOIN deleted AS d ON d.database_name = i.database_name
    CROSS APPLY (VALUES
        (N'monitored',            CONVERT(nvarchar(20), d.monitored),            CONVERT(nvarchar(20), i.monitored)),
        (N'full_backup',          CONVERT(nvarchar(20), d.full_backup),          CONVERT(nvarchar(20), i.full_backup)),
        (N'diff_backup',          CONVERT(nvarchar(20), d.diff_backup),          CONVERT(nvarchar(20), i.diff_backup)),
        (N'log_backup',           CONVERT(nvarchar(20), d.log_backup),           CONVERT(nvarchar(20), i.log_backup)),
        (N'backup_retention',     CONVERT(nvarchar(20), d.backup_retention),     CONVERT(nvarchar(20), i.backup_retention)),
        (N'retention_days',       CONVERT(nvarchar(20), d.retention_days),       CONVERT(nvarchar(20), i.retention_days)),
        (N'storage_retention_days', CONVERT(nvarchar(20), d.storage_retention_days), CONVERT(nvarchar(20), i.storage_retention_days)),
        (N'checkdb',              CONVERT(nvarchar(20), d.checkdb),              CONVERT(nvarchar(20), i.checkdb)),
        (N'log_used',             CONVERT(nvarchar(20), d.log_used),             CONVERT(nvarchar(20), i.log_used)),
        (N'vlf_count',            CONVERT(nvarchar(20), d.vlf_count),            CONVERT(nvarchar(20), i.vlf_count)),
        (N'file_near_max',        CONVERT(nvarchar(20), d.file_near_max),        CONVERT(nvarchar(20), i.file_near_max)),
        (N'config_drift',         CONVERT(nvarchar(20), d.config_drift),         CONVERT(nvarchar(20), i.config_drift)),
        (N'config_best_practice', CONVERT(nvarchar(20), d.config_best_practice), CONVERT(nvarchar(20), i.config_best_practice)),
        (N'query_store',          CONVERT(nvarchar(20), d.query_store),          CONVERT(nvarchar(20), i.query_store)),
        (N'blocking',             CONVERT(nvarchar(20), d.blocking),             CONVERT(nvarchar(20), i.blocking)),
        (N'long_queries',         CONVERT(nvarchar(20), d.long_queries),         CONVERT(nvarchar(20), i.long_queries)),
        (N'open_trans',           CONVERT(nvarchar(20), d.open_trans),           CONVERT(nvarchar(20), i.open_trans)),
        (N'deadlocks',            CONVERT(nvarchar(20), d.deadlocks),            CONVERT(nvarchar(20), i.deadlocks)),
        (N'io_latency',           CONVERT(nvarchar(20), d.io_latency),           CONVERT(nvarchar(20), i.io_latency)),
        (N'notes',                CONVERT(nvarchar(400), d.notes),               CONVERT(nvarchar(400), i.notes))
    ) AS v(col, old_v, new_v)
    WHERE ISNULL(v.old_v, N'~') <> ISNULL(v.new_v, N'~');

    UPDATE t SET modified_utc = SYSUTCDATETIME(), modified_by = ORIGINAL_LOGIN()
    FROM mon.DatabaseCheck AS t JOIN inserted AS i ON i.database_name = t.database_name;
END;
GO

CREATE OR ALTER TRIGGER mon.trg_ServerCheck_Audit
ON mon.ServerCheck
AFTER UPDATE
AS
BEGIN
    SET NOCOUNT ON;
    IF TRIGGER_NESTLEVEL(@@PROCID) > 1 RETURN;

    INSERT mon.CheckChangeLog(object_name, item_name, property_name, old_value, new_value)
    SELECT 'ServerCheck', i.check_code, v.col, v.old_v, v.new_v
    FROM inserted AS i
    JOIN deleted AS d ON d.check_code = i.check_code
    CROSS APPLY (VALUES
        (N'is_enabled', CONVERT(nvarchar(20), d.is_enabled), CONVERT(nvarchar(20), i.is_enabled)),
        (N'notes',      CONVERT(nvarchar(400), d.notes),     CONVERT(nvarchar(400), i.notes))
    ) AS v(col, old_v, new_v)
    WHERE ISNULL(v.old_v, N'~') <> ISNULL(v.new_v, N'~');

    UPDATE t SET modified_utc = SYSUTCDATETIME(), modified_by = ORIGINAL_LOGIN()
    FROM mon.ServerCheck AS t JOIN inserted AS i ON i.check_code = t.check_code;
END;
GO

CREATE OR ALTER TRIGGER mon.trg_Setting_Audit
ON mon.Setting
AFTER UPDATE
AS
BEGIN
    SET NOCOUNT ON;
    INSERT mon.CheckChangeLog(object_name, item_name, property_name, old_value, new_value)
    SELECT 'Setting', i.setting_name, N'setting_value', d.setting_value, i.setting_value
    FROM inserted AS i
    JOIN deleted AS d ON d.setting_name = i.setting_name
    WHERE d.setting_value <> i.setting_value;
END;
GO

CREATE OR ALTER TRIGGER mon.trg_DatabasePolicy_Audit
ON mon.DatabasePolicy
AFTER UPDATE
AS
BEGIN
    SET NOCOUNT ON;
    INSERT mon.CheckChangeLog(object_name, item_name, property_name, old_value, new_value)
    SELECT 'DatabasePolicy', i.database_name, v.col, v.old_v, v.new_v
    FROM inserted AS i
    JOIN deleted AS d ON d.database_name = i.database_name
    CROSS APPLY (VALUES
        (N'full_max_age_minutes', CONVERT(nvarchar(20), d.full_max_age_minutes), CONVERT(nvarchar(20), i.full_max_age_minutes)),
        (N'diff_max_age_minutes', CONVERT(nvarchar(20), d.diff_max_age_minutes), CONVERT(nvarchar(20), i.diff_max_age_minutes)),
        (N'log_max_age_minutes',  CONVERT(nvarchar(20), d.log_max_age_minutes),  CONVERT(nvarchar(20), i.log_max_age_minutes)),
        (N'checkdb_max_age_days', CONVERT(nvarchar(20), d.checkdb_max_age_days), CONVERT(nvarchar(20), i.checkdb_max_age_days))
    ) AS v(col, old_v, new_v)
    WHERE ISNULL(v.old_v, N'~') <> ISNULL(v.new_v, N'~');
END;
GO

/* [5.9] Is this JobPolicy row an Ola Hallengren job (auto-discovered, not the RDS native backup job)? */
CREATE OR ALTER FUNCTION mon.fn_IsOlaJob(@job_type varchar(30), @auto_discovered bit)
RETURNS bit
AS
BEGIN
    RETURN CASE WHEN @auto_discovered = 1
                 AND @job_type IN ('BACKUP_LOG', 'BACKUP_DIFF', 'BACKUP_FULL', 'INTEGRITY_CHECK', 'INDEX_OPTIMIZE', 'CLEANUP')
                THEN 1 ELSE 0 END;
END;
GO

/* Flat (unpivoted) view of the matrix: one row per database and check.
   [5.9] DIFF is effective only when the global setting diff_backup_enabled = 1. */
CREATE OR ALTER VIEW mon.vw_DatabaseCheckFlat
AS
SELECT c.database_name, c.monitored, v.check_code, v.is_enabled
FROM mon.DatabaseCheck AS c
CROSS JOIN (SELECT CONVERT(bit, ISNULL(MAX(CASE WHEN s.setting_name = 'diff_backup_enabled'
                                                THEN TRY_CONVERT(int, s.setting_value) END), 0)) AS diff_on
            FROM mon.Setting AS s) AS g
CROSS APPLY (VALUES
    ('FULL', c.full_backup), ('DIFF', CONVERT(bit, c.diff_backup & g.diff_on)), ('LOG', c.log_backup), ('RETENTION', c.backup_retention),
    ('CHECKDB', c.checkdb), ('LOGUSED', c.log_used), ('VLF', c.vlf_count), ('FILEMAX', c.file_near_max),
    ('DRIFT', c.config_drift), ('CONFIG', c.config_best_practice), ('QSTORE', c.query_store),
    ('BLOCKING', c.blocking), ('LONGQ', c.long_queries), ('OPENTRAN', c.open_trans),
    ('DEADLOCK', c.deadlocks), ('IOLAT', c.io_latency)
) AS v(check_code, is_enabled);
GO

/* Is the check that owns this issue key enabled for this database / instance? */
CREATE OR ALTER FUNCTION mon.fn_IsCheckEnabled(@issue_key nvarchar(400), @database_name sysname)
RETURNS bit
AS
BEGIN
    DECLARE @code varchar(20), @scope varchar(10);

    SELECT TOP (1) @code = c.check_code, @scope = c.scope
    FROM mon.CheckCatalog AS c
    WHERE c.key_pattern IS NOT NULL AND @issue_key LIKE c.key_pattern
    ORDER BY LEN(c.key_pattern) DESC;

    IF @code IS NULL RETURN 1;                        /* self-health etc.: never switchable */

    /* An unmonitored database produces nothing at all - database AND server-level issues about it. */
    IF @database_name IS NOT NULL
       AND EXISTS (SELECT 1 FROM mon.DatabaseCheck AS d WHERE d.database_name = @database_name AND d.monitored = 0)
        RETURN 0;

    /* [5.9] global Ola switch: OLA_LOG off, and Ola jobs (not RDS native / custom ones) drop out of JOB_SLA */
    /* (mon.fn_SettingInt is created later in the installer - read mon.Setting directly here) */
    IF ISNULL((SELECT TRY_CONVERT(int, x.setting_value) FROM mon.Setting AS x WHERE x.setting_name = 'ola_enabled'), 0) = 0
    BEGIN
        IF @code = 'OLA_LOG' RETURN 0;
        IF @code = 'JOB_SLA'
           AND EXISTS (SELECT 1 FROM mon.JobPolicy AS p
                       WHERE CONCAT(N'JOBSLA:', p.job_id) = @issue_key AND mon.fn_IsOlaJob(p.job_type, p.auto_discovered) = 1)
            RETURN 0;
    END;

    IF @scope = 'SERVER'
        RETURN ISNULL((SELECT s.is_enabled FROM mon.ServerCheck AS s WHERE s.check_code = @code), 1);

    RETURN ISNULL((SELECT f.is_enabled FROM mon.vw_DatabaseCheckFlat AS f
                   WHERE f.database_name = @database_name AND f.check_code = @code), 1);
END;
GO

/* =============================================================================
   SECTION 3c  -  OLA HALLENGREN COMMANDLOG + BACKUP FILE / STORAGE TRACKING  [rev 5.2]
   ============================================================================= */

INSERT mon.Setting(setting_name, setting_value, value_type, category, description)
SELECT v.n, v.v, v.t, v.c, v.d
FROM (VALUES
    ('ola_commandlog_database', N'', 'text', 'ola',
     N'Database that holds Ola Hallengren dbo.CommandLog. Empty = auto-discover (every online database + master, re-checked hourly).'),
    ('job_failure_max_age_days', N'0', 'int', 'jobs',
     N'A job whose LAST run failed stays an open issue (and is listed in the digest) until it succeeds, is disabled/deleted, or the issue is muted. N > 0 = also stop after N days. 0 (default since 5.7) = no age limit - also for unscheduled / manually started jobs.'),
    ('checkdb_crit_factor', N'4', 'int', 'backup',
     N'CHECKDB issue becomes CRITICAL when the last clean CHECKDB is older than checkdb_max_age_days x this factor (WARNING before that).'),
    ('ola_initial_load_days', N'35', 'int', 'ola',
     N'How many days of CommandLog history are imported on the first run.'),
    ('backup_storage_retention_days', N'', 'text', 'backup',
     N'DECLARED lifecycle of backup files on storage (S3 lifecycle rule / Ola @CleanupTime in days). Empty = not declared. Per-DB override: mon.DatabaseCheck.storage_retention_days. Used to estimate how many files are still on storage.')
) AS v(n, v, t, c, d)
WHERE NOT EXISTS (SELECT 1 FROM mon.Setting AS s WHERE s.setting_name = v.n);
GO

IF COL_LENGTH(N'mon.TlogBackup', N'last_seen_utc') IS NULL
    ALTER TABLE mon.TlogBackup ADD last_seen_utc datetime2(0) NULL;       /* last time RDS still listed the file */
GO
IF COL_LENGTH(N'mon.BackupInventoryDaily', N'files_total') IS NULL
    ALTER TABLE mon.BackupInventoryDaily ADD files_total int NULL, files_24h int NULL, files_on_storage int NULL,
                                             storage_days int NULL, storage_basis varchar(20) NULL;
GO
IF COL_LENGTH(N'mon.BackupInventoryDaily', N'open_breaks') IS NULL       /* [5.12.1] LSN breaks in the LOG chain */
    ALTER TABLE mon.BackupInventoryDaily ADD chain_breaks int NULL, open_breaks int NULL, last_full_utc datetime2(0) NULL;
GO
IF COL_LENGTH(N'mon.DatabaseStatus', N'checkdb_source') IS NULL
    ALTER TABLE mon.DatabaseStatus ADD checkdb_source varchar(20) NULL;   /* DBPROPERTY | DBINFO */
GO

MERGE mon.CheckCatalog AS t
USING (VALUES ('OLA_LOG', 'SERVER', CONVERT(sysname, NULL), N'OLAFAIL:%', N'Ola CommandLog errors', 245,
               N'Failed commands in Ola Hallengren dbo.CommandLog (backup, DBCC CHECKDB, index/statistics maintenance, cleanup). Only when ola_enabled = 1.',
               N'ola_enabled / ola_commandlog_database')) AS s(check_code, scope, column_name, key_pattern, display_name, sort_order, description, threshold_info)
ON t.check_code = s.check_code
WHEN MATCHED THEN UPDATE SET scope = s.scope, key_pattern = s.key_pattern, display_name = s.display_name,
     sort_order = s.sort_order, description = s.description, threshold_info = s.threshold_info
WHEN NOT MATCHED THEN INSERT (check_code, scope, column_name, key_pattern, display_name, description, threshold_info, sort_order)
     VALUES (s.check_code, s.scope, s.column_name, s.key_pattern, s.display_name, s.description, s.threshold_info, s.sort_order);

INSERT mon.ServerCheck(check_code, display_name)
SELECT c.check_code, c.display_name FROM mon.CheckCatalog AS c
WHERE c.scope = 'SERVER' AND NOT EXISTS (SELECT 1 FROM mon.ServerCheck AS s WHERE s.check_code = c.check_code);
GO

IF OBJECT_ID(N'mon.OlaSource', N'U') IS NULL
BEGIN
    CREATE TABLE mon.OlaSource
    (
        database_name   sysname       NOT NULL CONSTRAINT PK_mon_OlaSource PRIMARY KEY,
        last_id         bigint        NOT NULL CONSTRAINT DF_mon_OlaSrc_Id DEFAULT (0),
        discovered_utc  datetime2(0)  NOT NULL CONSTRAINT DF_mon_OlaSrc_D  DEFAULT SYSUTCDATETIME(),
        last_read_utc   datetime2(0)  NULL,
        is_active       bit           NOT NULL CONSTRAINT DF_mon_OlaSrc_A  DEFAULT (1)
    );
END;
GO

IF OBJECT_ID(N'mon.OlaCommand', N'U') IS NULL
BEGIN
    CREATE TABLE mon.OlaCommand
    (
        source_db        sysname        NOT NULL,
        ola_id           bigint         NOT NULL,
        database_name    sysname        NULL,
        command_type     nvarchar(60)   NOT NULL,
        object_name      nvarchar(300)  NULL,
        index_name       sysname        NULL,
        statistics_name  sysname        NULL,
        command          nvarchar(4000) NULL,
        backup_type      varchar(4)     NULL,      /* FULL | DIFF | LOG for BACKUP_* commands */
        backup_file      nvarchar(1000) NULL,      /* first target file / URL */
        file_count       int            NULL,      /* number of DISK= / URL= targets */
        start_utc        datetime2(0)   NOT NULL,
        end_utc          datetime2(0)   NULL,
        duration_s       int            NULL,
        error_number     int            NULL,
        error_message    nvarchar(2000) NULL,
        collected_utc    datetime2(0)   NOT NULL CONSTRAINT DF_mon_OlaCmd_C DEFAULT SYSUTCDATETIME(),
        CONSTRAINT PK_mon_OlaCommand PRIMARY KEY (source_db, ola_id)
    );
    CREATE INDEX IX_mon_OlaCommand_Type ON mon.OlaCommand(command_type, start_utc DESC) INCLUDE (database_name, error_number, end_utc);
    CREATE INDEX IX_mon_OlaCommand_Db   ON mon.OlaCommand(database_name, command_type, end_utc DESC) INCLUDE (error_number);
END;
GO

/* [5.7.3] DIFF backup and CHECKDB start OFF.
   New databases: usp_SyncPolicies uses settings new_db_diff_backup / new_db_checkdb (default 0).
   One-time on the first install of 5.7.3 (settings not there yet): existing databases whose DIFF / CHECKDB
   checkbox was never changed by a person (no row in mon.CheckChangeLog) are switched OFF too.
   A checkbox someone switched on deliberately is kept. Open DIFF / CHECKDB issues close silently
   at the next cycle (usp_CloseDisabledIssues). Switch on per database:
       EXEC OPS.mon.usp_SetCheck @Database = N'MyDb', @Check = 'DIFF',    @Enabled = 1;
       EXEC OPS.mon.usp_SetCheck @Database = N'MyDb', @Check = 'CHECKDB', @Enabled = 1;  */
IF OBJECT_ID(N'mon.DatabaseCheck', N'U') IS NOT NULL
   AND NOT EXISTS (SELECT 1 FROM mon.Setting WHERE setting_name = 'new_db_diff_backup')
BEGIN
    DECLARE @diff_off int, @chk_off int;

    UPDATE c SET diff_backup = 0
    FROM mon.DatabaseCheck AS c
    WHERE c.diff_backup = 1
      AND NOT EXISTS (SELECT 1 FROM mon.CheckChangeLog AS l
                      WHERE l.object_name = 'DatabaseCheck' AND l.item_name = c.database_name
                        AND l.property_name = N'diff_backup');
    SET @diff_off = @@ROWCOUNT;

    UPDATE c SET checkdb = 0
    FROM mon.DatabaseCheck AS c
    WHERE c.checkdb = 1
      AND NOT EXISTS (SELECT 1 FROM mon.CheckChangeLog AS l
                      WHERE l.object_name = 'DatabaseCheck' AND l.item_name = c.database_name
                        AND l.property_name = N'checkdb');
    SET @chk_off = @@ROWCOUNT;

    PRINT CONCAT(N'5.7.3: DIFF backup check switched OFF for ', @diff_off, N' database(s), CHECKDB for ', @chk_off,
                 N' (never changed by hand). Enable per database: EXEC OPS.mon.usp_SetCheck @Database = N''<db>'', @Check = ''DIFF'' | ''CHECKDB'', @Enabled = 1;');
END;
GO

INSERT mon.Setting(setting_name, setting_value, value_type, category, description)
SELECT v.n, v.v, v.t, v.c, v.d
FROM (VALUES
    ('new_db_diff_backup', N'0', 'bit', 'backup',
     N'[5.7.3] DIFF backup check for newly discovered databases. 0 = OFF (default; enable per database with usp_SetCheck @Check = ''DIFF''), 1 = ON.'),
    ('new_db_checkdb',     N'0', 'bit', 'backup',
     N'[5.7.3] CHECKDB check for newly discovered databases. 0 = OFF (default; enable per database with usp_SetCheck @Check = ''CHECKDB''), 1 = ON.')
) AS v(n, v, t, c, d)
WHERE NOT EXISTS (SELECT 1 FROM mon.Setting AS s WHERE s.setting_name = v.n);
GO

/* =============================================================================
   SECTION 3d  -  PERFORMANCE INDEXES   [rev 5.5]
   Idempotent: each index is created only if missing (or rebuilt with DROP_EXISTING
   when its definition changed). All indexes live on mon.* tables only.
   ============================================================================= */

/* Retention view + backup collector: per-database latest log backup and the 35-day window,
   covering so no key lookups on ~50k rows. Replaces IX_mon_TlogBackup_Time (same keys, now with INCLUDE). */
IF EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'mon.TlogBackup') AND name = N'IX_mon_TlogBackup_Time')
   AND NOT EXISTS (SELECT 1 FROM sys.index_columns AS ic JOIN sys.indexes AS i ON i.object_id = ic.object_id AND i.index_id = ic.index_id
                   WHERE i.object_id = OBJECT_ID(N'mon.TlogBackup') AND i.name = N'IX_mon_TlogBackup_Time' AND ic.is_included_column = 1)
    CREATE INDEX IX_mon_TlogBackup_Time ON mon.TlogBackup(database_name, backup_file_time_utc DESC)
        INCLUDE (file_size_bytes, is_log_chain_broken, last_seen_utc) WITH (DROP_EXISTING = ON);
GO
/* Purge (DELETE ... WHERE backup_file_time_utc < @cut) and the cross-database 35-day filter */
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'mon.TlogBackup') AND name = N'IX_mon_TlogBackup_FileTime')
    CREATE INDEX IX_mon_TlogBackup_FileTime ON mon.TlogBackup(backup_file_time_utc)
        INCLUDE (database_name, file_size_bytes, last_seen_utc);
GO
/* Retention view: successful RDS native backups */
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'mon.RdsTask') AND name = N'IX_mon_RdsTask_Lifecycle')
    CREATE INDEX IX_mon_RdsTask_Lifecycle ON mon.RdsTask(lifecycle, task_type)
        INCLUDE (database_name, last_updated_utc, created_utc);
GO
/* Retention view: Ola backups only (filtered) */
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'mon.OlaCommand') AND name = N'IX_mon_OlaCommand_Backup')
    CREATE INDEX IX_mon_OlaCommand_Backup ON mon.OlaCommand(database_name, backup_type, end_utc)
        INCLUDE (error_number, file_count) WHERE backup_type IS NOT NULL;
GO
/* Purge by time */
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'mon.OlaCommand') AND name = N'IX_mon_OlaCommand_Start')
    CREATE INDEX IX_mon_OlaCommand_Start ON mon.OlaCommand(start_utc);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'mon.AgentJobRun') AND name = N'IX_mon_AgentJobRun_Time')
    CREATE INDEX IX_mon_AgentJobRun_Time ON mon.AgentJobRun(run_start_utc);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'mon.EngineRun') AND name = N'IX_mon_EngineRun_Started')
    CREATE INDEX IX_mon_EngineRun_Started ON mon.EngineRun(started_utc);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'mon.RdsTask') AND name = N'IX_mon_RdsTask_Collected')
    CREATE INDEX IX_mon_RdsTask_Collected ON mon.RdsTask(last_collected_utc);
GO
/* Issue history joins (digest "what changed", purge DELETE ... JOIN Issue) */
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'mon.IssueChange') AND name = N'IX_mon_IssueChange_Issue')
    CREATE INDEX IX_mon_IssueChange_Issue ON mon.IssueChange(issue_id, change_id);
GO
/* Email statistics: MON vs other senders (EXISTS by mailitem_id) */
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'mon.Notification') AND name = N'IX_mon_Notification_Mailitem')
    CREATE INDEX IX_mon_Notification_Mailitem ON mon.Notification(mailitem_id) WHERE mailitem_id IS NOT NULL;
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'mon.Notification') AND name = N'IX_mon_Notification_Created')
    CREATE INDEX IX_mon_Notification_Created ON mon.Notification(created_utc) INCLUDE (notification_type, send_ok, body_kb);
GO
/* =============================================================================
   SECTION 3d  -  RUNBOOKS  [5.13]  (generated by build/gen_runbooks.py - edit build/runbooks.py)
   One row per check: what to do, first step (shown in alert mails), fix template (never run automatically).
   SELECT * FROM OPS.mon.Runbook;    EXEC OPS.mon.usp_Diagnose @IssueKey = N'<issue key>';
   ============================================================================= */
IF OBJECT_ID(N'mon.Runbook', N'U') IS NULL
BEGIN
    CREATE TABLE mon.Runbook
    (
        check_code  varchar(20)    NOT NULL CONSTRAINT PK_mon_Runbook PRIMARY KEY,
        title       nvarchar(200)  NOT NULL,
        first_step  nvarchar(400)  NOT NULL,
        steps       nvarchar(max)  NOT NULL,
        fix_sql     nvarchar(max)  NULL
    );
END;
GO
IF COL_LENGTH(N'mon.Runbook', N'guide') IS NULL
    ALTER TABLE mon.Runbook ADD guide nvarchar(max) NULL;     /* [5.13.2] causes / best fix / prevent / don't */
GO

MERGE mon.Runbook AS t
USING (VALUES
    (N'FULL', N'FULL backup overdue', N'Check the backup job / RDS backup task and run a FULL backup.', N'1. EXEC OPS.mon.usp_Diagnose @IssueKey = N''<key>''; - last backups, RDS task status, free space.
2. Is the backup job (Ola DatabaseBackup / RDS native backup) enabled and did it fail? Check its history.
3. RDS: EXEC msdb.dbo.rds_task_status @db_name = N''<db>''; - S3 bucket, IAM role, KMS key errors.
4. Take a FULL backup now; the issue resolves at the next 5-minute cycle.
5. If the database does not need backups (scratch / restore copy): Databases tab, Full backup = OFF, or Monitored = OFF.', N'-- RDS native FULL backup to S3 (replace bucket / database):
EXEC msdb.dbo.rds_backup_database @source_db_name = N''<db>'', @s3_arn_to_backup_to = N''arn:aws:s3:::<bucket>/<db>_FULL.bak'', @type = N''FULL'';
-- On-prem / EC2: BACKUP DATABASE [<db>] TO DISK = N''<path>\<db>_FULL.bak'' WITH COMPRESSION, CHECKSUM, STATS = 10;', N'USUAL CAUSES
- The backup job is disabled, failed, or its schedule was changed; on RDS the native backup task failed (S3 permission, KMS key, bucket policy, full disk on the S3 side is not possible - look at the task message).
- A new database was created and nobody added it to the backup job (Ola @Databases = ''USER_DATABASES'' picks it up, a hard-coded list does not).
- The backup runs but takes longer than the window (database grew) and the next one is skipped.
BEST FIX
1. Run the diagnosis: it shows the last FULL, the RDS task status and its error text.
2. Fix the cause shown (IAM role / option group SQLSERVER_BACKUP_RESTORE, S3 ARN, KMS key) and start a FULL now.
3. Large database: use more files (RDS @number_of_files, Ola @NumberOfFiles) and COMPRESSION so it fits the window.
PREVENT IT
- Back up USER_DATABASES, never a fixed list. Alert on job failure (AGENT_FAIL is on by default).
- RDS: keep automated backups (retention > 0) as the safety net next to native backups.
DON''T
- Don''t switch the check off to silence it; set Full backup = OFF only for databases that truly need no backup.'),
    (N'DIFF', N'DIFF backup overdue', N'Run the differential backup, or switch the DIFF check off if you use FULL + LOG only.', N'1. EXEC OPS.mon.usp_Diagnose @IssueKey = N''<key>'';
2. If your strategy is FULL + LOG only (RDS automated backups), set diff_backup_enabled = 0 (Overview tab) - DIFF is then never checked.
3. Otherwise check the DIFF job and run it.', N'EXEC msdb.dbo.rds_backup_database @source_db_name = N''<db>'', @s3_arn_to_backup_to = N''arn:aws:s3:::<bucket>/<db>_DIFF.bak'', @type = N''DIFFERENTIAL'';', N'USUAL CAUSES
- The strategy is FULL + LOG (RDS automated backups) and DIFF was never planned - then the check should be off.
- The DIFF job failed or was disabled; a FULL taken WITH COPY_ONLY does not reset the differential base.
BEST FIX
- No DIFF in your strategy: diff_backup_enabled = 0. Otherwise run the DIFF job and fix its failure.
PREVENT IT
- Big databases with few changes: FULL weekly + DIFF daily + LOG every 5-15 minutes keeps restores short.'),
    (N'LOG', N'LOG backup overdue / chain broken', N'Run a LOG backup; if the chain is broken take a FULL backup first.', N'1. EXEC OPS.mon.usp_Diagnose @IssueKey = N''<key>''; - log backups of the last 24 h, recovery model, log_reuse_wait.
2. Log backup job running? On RDS, automated backups do the log backups every 5 minutes - check the instance''s backup retention > 0.
3. Recovery model switched to SIMPLE and back? The chain is broken: take a FULL backup.
4. Log keeps growing until log backups run (see LOGUSED).', N'-- On-prem / EC2:
BACKUP LOG [<db>] TO DISK = N''<path>\<db>_LOG.trn'' WITH COMPRESSION, CHECKSUM;', N'USUAL CAUSES
- The log backup job stopped, is blocked behind a long FULL backup of the same database, or failed (path, S3, permissions).
- RDS: the log backup is done by automated backups every 5 minutes - "overdue" usually means backup retention = 0 or the instance was busy restoring / modifying.
- Many databases overdue at the same minute = one shared job did not run (look at the job, not the databases).
- Chain broken: recovery model was switched to SIMPLE and back, or someone took a log backup to an unknown place.
BEST FIX
1. Diagnose shows the last log backups and how they were found (MSDB / DMV_LOG_STATS).
2. Run the log backup job now; if it is blocked by a FULL, let the FULL finish (log backups can run during a FULL since 2005, but not two log backups at once).
3. Chain broken: take a FULL now, then log backups continue.
PREVENT IT
- Separate jobs for FULL and LOG; LOG every 5-15 minutes; alert on job failure.
- Never back up the log to NUL / an ad-hoc folder in production.
DON''T
- Don''t switch to SIMPLE recovery to "fix" log growth on a database that needs point-in-time restore.'),
    (N'RETENTION', N'Backup history short / chain broken after the last FULL', N'GAPS: take a FULL backup now. SHORT / POLICY: fix the cleanup or lifecycle rule.', N'1. EXEC OPS.mon.usp_Diagnose @IssueKey = N''<key>''; and the Backup retention tab (Live).
2. GAPS (LOG chain broken after the newest FULL): point-in-time restore does not work until a new FULL - take it now.
3. SHORT: history is shorter than the target (new database? cleanup job too aggressive?).
4. POLICY: the declared storage lifecycle (S3 rule / Ola @CleanupTime) deletes files before the target - align them.
5. A deliberate shorter target: Databases tab, Retention target (d).', N'', N'USUAL CAUSES
- GAPS: the LOG chain is broken after the newest FULL (SIMPLE <-> FULL switch, missing log file, out-of-band log backup).
- SHORT: new database, or the cleanup (Ola @CleanupTime, S3 lifecycle rule) deletes files sooner than the target.
- POLICY: the declared retention of the storage is shorter than the database target.
BEST FIX
- GAPS: take a FULL now - point-in-time restore is impossible across the gap until then.
- SHORT / POLICY: align the cleanup / S3 lifecycle with the target, or lower the target on purpose (Databases tab).
PREVENT IT
- One owner for retention: the S3 lifecycle rule and @CleanupTime should be written down next to the target.'),
    (N'CHECKDB', N'CHECKDB overdue', N'Run DBCC CHECKDB (or the Ola integrity job) and check it found no corruption.', N'1. EXEC OPS.mon.usp_Diagnose @IssueKey = N''<key>''; - last known good CHECKDB, Ola runs.
2. Run the integrity job, or DBCC CHECKDB in a quiet window (it is I/O heavy).
3. Corruption found: do not repair first - restore from backup is the safe path; open a ticket / AWS support case.', N'DBCC CHECKDB (N''<db>'') WITH NO_INFOMSGS, ALL_ERRORMSGS;', N'USUAL CAUSES
- The integrity job is disabled, fails on one database (offline / restoring) and stops, or was moved off the schedule after it ran too long.
BEST FIX
- Run the Ola IntegrityCheck job (or DBCC CHECKDB WITH PHYSICAL_ONLY on very large databases during the week, full CHECKDB on the weekend).
- Corruption found: STOP. Do not run REPAIR_ALLOW_DATA_LOSS. Find the newest clean backup, restore it side by side, and compare; open an AWS / Microsoft case.
PREVENT IT
- Weekly CHECKDB per database; on RDS restore a snapshot to a test instance and check it there to keep the I/O off production.'),
    (N'LOGUSED', N'Transaction log almost full', N'Find the log_reuse_wait reason: LOG_BACKUP = run a log backup, ACTIVE_TRANSACTION = find the open transaction.', N'1. EXEC OPS.mon.usp_Diagnose @IssueKey = N''<key>''; - log size / used %, log_reuse_wait_desc, oldest transaction, VLFs.
2. LOG_BACKUP: run a log backup (RDS: check automated backups).
3. ACTIVE_TRANSACTION: the diagnosis lists the oldest open transaction - contact the owner; KILL rolls it back (can take long).
4. REPLICATION / AVAILABILITY_REPLICA: the reader is behind - check CDC / replication / secondary.
5. Not enough space: grow the log file (RDS: storage autoscaling); never shrink while the cause is active.', N'-- add log space (adjust size):
ALTER DATABASE [<db>] MODIFY FILE (NAME = N''<log_logical_name>'', SIZE = 20GB);', N'USUAL CAUSES (log_reuse_wait_desc tells which)
- LOG_BACKUP: log backups are not running - see LOG.
- ACTIVE_TRANSACTION: one open transaction (often an application session left open, or a huge DELETE / UPDATE / index rebuild).
- REPLICATION / AVAILABILITY_REPLICA: CDC, replication or a secondary is behind.
BEST FIX
1. Diagnose lists the oldest transaction with login, host, program and its SQL.
2. ACTIVE_TRANSACTION: ask the owner to commit; KILL only after agreement - the rollback can take as long as the work done.
3. Big batch jobs: change them to commit in chunks (e.g. DELETE TOP (5000) ... in a loop).
4. If the disk is about to fill: add log space first (grow the file / RDS storage), then fix the cause.
PREVENT IT
- Fixed log growth (1-8 GB), log backups every 5-15 minutes, chunked batch jobs, alert on OPENTRAN.
DON''T
- Don''t shrink the log while the cause is active, and don''t switch to SIMPLE on production.'),
    (N'VLF', N'Too many virtual log files', N'In a quiet window: log backup, shrink the log, grow it back in big fixed steps.', N'1. EXEC OPS.mon.usp_Diagnose @IssueKey = N''<key>''; - VLF count and log growth settings.
2. Quiet window: BACKUP LOG (FULL recovery), then DBCC SHRINKFILE on the log, then grow it in 8 GB steps to the needed size.
3. Set a fixed autogrowth (e.g. 1-8 GB), never percent.', N'USE [<db>];
DBCC SHRINKFILE (N''<log_logical_name>'', 1024);
ALTER DATABASE [<db>] MODIFY FILE (NAME = N''<log_logical_name>'', SIZE = 8GB, FILEGROWTH = 1GB);', N'USUAL CAUSES
- Log grew in many small steps (percent growth or 1 MB / 64 MB growth) - thousands of VLFs slow down recovery, restore and log backups.
BEST FIX
- Quiet window: log backup, DBCC SHRINKFILE (log) to a small size, then grow it back in 8 GB steps to the size it needs, and set FILEGROWTH to a fixed 1-8 GB.
PREVENT IT
- Size the log once for the biggest batch (index maintenance) instead of letting it autogrow.'),
    (N'FILEMAX', N'File close to MAXSIZE', N'Raise MAXSIZE (or UNLIMITED) before inserts fail.', N'1. EXEC OPS.mon.usp_Diagnose @IssueKey = N''<key>''; - file sizes, max sizes, growth.
2. Raise MAXSIZE or set UNLIMITED; check free volume space / RDS allocated storage.', N'ALTER DATABASE [<db>] MODIFY FILE (NAME = N''<logical_name>'', MAXSIZE = UNLIMITED);', N'USUAL CAUSES
- A data or log file has a MAXSIZE set and is close to it; growth will fail with error 1105 / 9002.
BEST FIX
- Raise MAXSIZE (or UNLIMITED) if the disk / RDS storage allows it, or add a file to the filegroup.
- Find what grows: large tables, a runaway log (see LOGUSED).
PREVENT IT
- Use MAXSIZE only on purpose and track growth per month (Backup retention / database size history).'),
    (N'DRIFT', N'Database configuration changed', N'Intended: accept the new baseline (Config drift tab). Not intended: revert it.', N'1. Config drift tab (or EXEC OPS.mon.usp_ShowConfigDrift @OnlyDrift = 1;) shows baseline vs now and who altered the database.
2. Intended change: EXEC OPS.mon.usp_AcceptConfigBaseline @DatabaseName = N''<db>'';
3. Not intended: revert with ALTER DATABASE and ask the person in ''last ALTER by''.', N'EXEC OPS.mon.usp_AcceptConfigBaseline @DatabaseName = N''<db>'';', N'USUAL CAUSES
- Someone changed a database option (recovery model, auto close / shrink, compatibility level, RCSI, Query Store) - by hand, a deployment, or a restore.
BEST FIX
1. DDL changes tab / Config drift tab: who, when, from which host.
2. Intended: accept it (Config drift tab) so it becomes the new baseline. Not intended: change it back.
PREVENT IT
- Database options in source control and deploy scripts; limit ALTER DATABASE rights.'),
    (N'CONFIG', N'Best-practice setting wrong', N'Switch AUTO_CLOSE / AUTO_SHRINK off and use PAGE_VERIFY CHECKSUM.', N'1. EXEC OPS.mon.usp_Diagnose @IssueKey = N''<key>'';
2. Apply the fix below in a normal change window (no downtime).', N'ALTER DATABASE [<db>] SET AUTO_CLOSE OFF;
ALTER DATABASE [<db>] SET AUTO_SHRINK OFF;
ALTER DATABASE [<db>] SET PAGE_VERIFY CHECKSUM;', N'USUAL CAUSES
- A server or database setting differs from best practice: AUTO_SHRINK / AUTO_CLOSE on, PAGE_VERIFY not CHECKSUM, MAXDOP / cost threshold left at defaults, old compatibility level.
BEST FIX
- The diagnosis shows the setting and the recommended value; change it in a maintenance window (compatibility level and MAXDOP change query plans - test first).
PREVENT IT
- Build new servers from a checked template (RDS parameter group).'),
    (N'QSTORE', N'Query Store went READ_ONLY', N'Raise MAX_STORAGE_SIZE_MB or clean it, then set it back to READ_WRITE.', N'1. EXEC OPS.mon.usp_Diagnose @IssueKey = N''<key>''; - size, limit, readonly_reason.
2. Raise the limit (or lower retention / purge), then switch back to READ_WRITE.', N'ALTER DATABASE [<db>] SET QUERY_STORE (MAX_STORAGE_SIZE_MB = 2048);
ALTER DATABASE [<db>] SET QUERY_STORE (OPERATION_MODE = READ_WRITE);', N'USUAL CAUSES
- Query Store reached MAX_STORAGE_SIZE_MB and switched to READ_ONLY; plan forcing still works but no new data is captured.
BEST FIX
- Raise MAX_STORAGE_SIZE_MB (1-4 GB is normal), set SIZE_BASED_CLEANUP_MODE = AUTO and a shorter STALE_QUERY_THRESHOLD_DAYS, then set OPERATION_MODE = READ_WRITE.
PREVENT IT
- QUERY_CAPTURE_MODE = AUTO (not ALL) on busy OLTP databases.'),
    (N'BLOCKING', N'Blocking', N'Find the head blocker (session, login, host, statement), ask the owner, KILL only if needed.', N'1. EXEC OPS.mon.usp_Diagnose @IssueKey = N''<key>''; - live chain, head blocker statement, open transaction age; or Reports > Blocking now.
2. A sleeping head blocker with an open transaction = an application that did not COMMIT: contact the owner.
3. If business is impacted and the owner agrees: KILL <head session> (rollback can take as long as the work done).
4. Recurring: index the blocked query, shorten transactions, consider READ_COMMITTED_SNAPSHOT.', N'-- only after checking with the owner:
KILL <head_session_id>;', N'USUAL CAUSES
- The head blocker is in an open transaction doing nothing (status sleeping, open_tran > 0): an application that did not commit, or an SSMS window left open.
- A long write (big DELETE / UPDATE, index rebuild) holds locks that readers need. With RCSI readers are not blocked by writers - then the waits are writer vs writer or schema locks.
- Application locks (sp_getapplock) and schema locks (LCK_M_SCH_S / SCH_M) on temp tables or during DDL serialize work by design - the "blocking" is the application queueing itself.
BEST FIX
1. Diagnose shows the chain: head session, its login / host / program, open transaction age and SQL.
2. Sleeping head with an old transaction: contact the owner; KILL only after agreement (rollback takes time).
3. Running head: let it finish if it will soon; otherwise find why it is slow (missing index, scan) and fix the statement.
4. sp_getapplock / LCK_M_SCH_S in tempdb: a process holds an exclusive app lock (e.g. @LockOwner = ''Session'', @LockTimeout = -1 waits forever). Ask the team to use @LockOwner = ''Transaction'', a finite @LockTimeout, and to release the lock (sp_releaseapplock) in a CATCH block.
PREVENT IT
- Short transactions, chunked batch jobs, indexes for the WHERE of UPDATE / DELETE, RCSI for read-heavy databases, a lock timeout in the application.
- Raise blocking_alert_minutes for known batch windows instead of muting the check.'),
    (N'LONGQ', N'Long-running request', N'Check the plan and waits of the request; decide with the owner whether to stop it.', N'1. EXEC OPS.mon.usp_Diagnose @IssueKey = N''<key>''; - the request, waits, CPU, reads, statement.
2. Plan regression? Query Store > Regressed queries; force the last good plan.
3. Stop it only with the owner''s agreement.', N'KILL <session_id>;', N'USUAL CAUSES
- A plan regression (new plan after statistics update / recompile), a missing index, parameter sniffing, or blocking.
BEST FIX
- Diagnose shows the statement, its wait and the plan handle. Compare with Query Store: if an older plan was faster, force it (sp_query_store_force_plan) and fix the root cause later.
- Waiting on locks: see BLOCKING. Waiting on memory: see MEMGRANTS.
PREVENT IT
- Query Store on, statistics maintenance, review of new deployments'' top queries.'),
    (N'OPENTRAN', N'Old open transaction', N'Find the session holding the transaction (often an app that forgot COMMIT).', N'1. EXEC OPS.mon.usp_Diagnose @IssueKey = N''<key>''; - session, login, host, transaction age, log used.
2. It blocks log truncation and the tempdb version store. Contact the owner; KILL rolls it back.', N'KILL <session_id>;', N'USUAL CAUSES
- A session started a transaction and never committed: application connection pooling bug, an SSMS window with BEGIN TRAN, an interactive tool.
- It blocks log reuse (LOGUSED) and version-store cleanup (TEMPDB with RCSI / snapshot).
BEST FIX
- Diagnose shows the session, host, program and last SQL. Ask the owner to commit / close; KILL after agreement.
PREVENT IT
- SET XACT_ABORT ON in procedures; no implicit transactions in tools; alert threshold vs_tran_warn_minutes.'),
    (N'DEADLOCK', N'Deadlock', N'Read the graph (objects, statements); fix access order or indexing.', N'1. EXEC OPS.mon.usp_Diagnose @IssueKey = N''<key>''; - recent deadlocks with victim / survivor statements and the XML.
2. Open the deadlock_xml in SSMS (save as .xdl) to see the graph.
3. Typical fixes: same table order in both code paths, covering index, shorter transactions, RCSI.', N'', N'USUAL CAUSES
- Two code paths update the same tables in opposite order, or an UPDATE / DELETE scans because of a missing index and locks more rows than needed.
BEST FIX
- Diagnose shows the deadlock graph (victim, both statements, resources). Fix the order of access or add the index the scan needs; RCSI removes reader / writer deadlocks.
- The application must retry error 1205.
PREVENT IT
- Same table order in all procedures; short transactions; covering indexes for foreign-key lookups.'),
    (N'DEADLOCK_STORM', N'Many deadlocks in one hour', N'Find the repeating pair of statements and fix the pattern.', N'1. EXEC OPS.mon.usp_Diagnose @Check = ''DEADLOCK'';
2. Group by objects / statements: one pattern usually explains most.', N'', N'USUAL CAUSES
- A new release or a batch job colliding with OLTP traffic; usually one pair of statements repeated many times.
BEST FIX
- Group the graphs by statement (diagnosis); fix the top pair first. Short term: move the batch job or lower its batch size.'),
    (N'IOLAT', N'Storage I/O pressure', N'Check RDS storage limits (IOPS / throughput / burst) and the workload at that time.', N'1. EXEC OPS.mon.usp_Diagnose @IssueKey = N''<key>''; - latency per file now, pending I/O, top I/O queries.
2. CloudWatch: ReadLatency, WriteLatency, DiskQueueDepth, ReadIOPS / WriteIOPS vs provisioned, BurstBalance (gp2).
3. Short term: move heavy jobs; long term: gp3 with more IOPS / throughput, or tune the top I/O queries.', N'', N'USUAL CAUSES
- Storage at its IOPS / throughput limit (RDS gp2 burst credits exhausted, gp3 / io1 provisioned too low), big scans, backups or CHECKDB at the same time as load.
BEST FIX
- Diagnose shows latency per file and the top I/O statements. Tune the top readers (indexes), move heavy jobs off peak, and check CloudWatch (ReadIOPS, WriteIOPS, BurstBalance, DiskQueueDepth).
- Persistently at the limit: gp3 with more IOPS / throughput or io2.
PREVENT IT
- Spread maintenance windows; watch BurstBalance; tempdb on its own fast storage where possible.'),
    (N'DB_STATE', N'Database not ONLINE', N'Check the error log for the reason before changing anything.', N'1. EXEC OPS.mon.usp_Diagnose @IssueKey = N''<key>''; - state, user access, error log lines.
2. RECOVERING: wait (large transactions roll back). RECOVERY_PENDING / SUSPECT: storage or corruption - open a case.
3. SINGLE_USER by mistake: ALTER DATABASE [<db>] SET MULTI_USER;', N'ALTER DATABASE [<db>] SET MULTI_USER;', N'USUAL CAUSES
- RESTORING (a restore is running or stopped half way), RECOVERING after a restart (big log), SUSPECT / RECOVERY_PENDING (file missing, disk full, corruption), OFFLINE on purpose.
BEST FIX
- RECOVERING: wait, watch the error log for progress. RECOVERY_PENDING: check disk space and file paths. SUSPECT: restore from backup - EMERGENCY mode repair is the last resort.
- Intended OFFLINE: set Monitored = OFF for that database.'),
    (N'AGENT_FAIL', N'SQL Agent job failed', N'Read the failed step''s message in the job history and re-run after the fix.', N'1. EXEC OPS.mon.usp_Diagnose @IssueKey = N''<key>''; - failed steps with full messages.
2. Fix the cause (data, permissions, timeout), then start the job again.
3. Re-mailed daily until the job succeeds, is disabled, or the issue is acknowledged (Issues tab).', N'EXEC msdb.dbo.sp_start_job @job_name = N''<job name>'';', N'USUAL CAUSES
- The step''s error is in the job history (permissions, missing object after a deployment, timeout, deadlock victim, linked server down).
- A test or retired job that nobody owns any more keeps failing for months.
BEST FIX
1. Diagnose shows the failed steps with the full message.
2. Fix and rerun; for transient errors add step retries (retry_attempts / retry_interval).
3. Old / test jobs (e.g. _test_job): disable or delete them - then the issue resolves. Or mute the issue with a reason.
PREVENT IT
- Every job has an owner and a notification; review failing jobs weekly.'),
    (N'JOB_SLA', N'Maintenance job late / disabled / missing', N'Re-enable or re-create the maintenance job.', N'1. EXEC OPS.mon.usp_Diagnose @IssueKey = N''<key>''; - job list with last run / outcome / enabled.
2. Enable the job or fix its schedule.', N'EXEC msdb.dbo.sp_update_job @job_name = N''<job name>'', @enabled = 1;', N'USUAL CAUSES
- A maintenance job (backup, integrity, index) is disabled, has no schedule, or did not run within its SLA window.
BEST FIX
- Enable / reschedule the job, or adjust the SLA in the Server checks tab if the schedule changed on purpose.'),
    (N'JOB_LONG', N'Job running much longer than usual', N'Check what the job session waits on (blocking, I/O).', N'1. EXEC OPS.mon.usp_Diagnose @IssueKey = N''<key>''; - running jobs, their sessions and waits.
2. Blocked? see BLOCKING. Plan change? Query Store.', N'', N'USUAL CAUSES
- The job waits on blocking, does much more work than usual (data volume, a missed run before), or got a worse plan.
- Jobs whose median is ~0-1 s (data collection / logging jobs such as sp_WhoIsActive to a table, IndexOperationalStats) run long when the server is busy or the target table is large and unindexed.
- Statistics / monitoring jobs that read metadata (OBJECT_NAME(), sys.objects, sys.indexes, sys.partitions) in a database
  wait behind DDL or schema locks taken by application code (CREATE INDEX / TRUNCATE / ALTER / SELECT INTO inside a long
  transaction). Since 5.13.3 the issue says "Job blocked: ..." and names the head blocker and both statements.
BEST FIX
1. Diagnose shows the job''s session now (wait type, wait_resource, direct blocker, head of the chain, both statements) and
   the job''s step commands.
2. Blocked by an application transaction: see BLOCKING - the job is the victim, the head blocker is the problem.
3. Busy on a big table: add an index / purge the history table it writes to.
4. Collection jobs that overlap with themselves: make the schedule less frequent or add a "skip if already running" check.
MAKE A COLLECTION JOB NON-BLOCKING (pattern used by OPS.mon)
- SET LOCK_TIMEOUT 3000 and SET DEADLOCK_PRIORITY LOW at the top; wrap each database in TRY / CATCH and on error 1222
  skip that database for this run (log it) instead of waiting.
- Collect IDs only from the DMV (database_id, object_id, index_id + counters) - no OBJECT_NAME() / sys.objects joins in the
  big query. Resolve names afterwards in a separate, short step per database (with the lock timeout), or from a name cache
  table refreshed when it can get the locks; unresolved rows keep the IDs and are filled in on the next run.
- Query one database at a time (sys.dm_db_index_operational_stats(DB_ID(N''db''), NULL, NULL, NULL)), not all at once,
  and store deltas between runs instead of the cumulative counters.
- READ UNCOMMITTED / NOLOCK does not help here: metadata functions and catalog views still take schema-stability locks.
PREVENT IT
- Purge history tables of logging jobs; keep monitoring collectors light (OPS.mon pauses its own expensive collectors automatically).
- job_blocked_minutes (default 5) raises the issue as soon as a job is blocked, without waiting for the duration baseline.'),
    (N'RDS_TASKS', N'RDS native backup / restore task failed', N'Read the task_info of rds_task_status.', N'1. EXEC msdb.dbo.rds_task_status; (or usp_Diagnose) - task_info has the error.
2. Usual causes: S3 bucket policy, IAM role of the option group, KMS key, file already exists.', N'', N'USUAL CAUSES
- Error text in rds_task_status: S3 access denied (IAM role, bucket policy, KMS key), wrong ARN, the database is in use (restore), or a write failure to S3 (error 18210 / 3041 "BackupVirtualDeviceFile ... Flush failure") - a network / S3 throttling problem or a backup larger than the configured file count can handle.
- Several databases failing in the same minute = one shared cause (role, bucket, network), not per-database problems.
BEST FIX
1. Diagnose shows the task id, its % complete and the full task_info message.
2. Access / KMS errors: check the option group (SQLSERVER_BACKUP_RESTORE) role and its policy on the bucket and key.
3. 18210 / 3041 write failure: rerun the backup with @number_of_files = 4-10 (smaller parts per file), check S3 request throttling, and avoid many large backups at the same minute.
4. Rerun the task; the issue resolves when a newer task for the database succeeds.
PREVENT IT
- Stagger native backups; multi-file backups for databases > 100 GB; one alert per failed task (the matching error log lines are the same event).'),
    (N'ERRORLOG', N'Serious error log entry', N'823 / 824 / 825 = I/O or corruption: run CHECKDB now. 9002 = log full. 17883 = scheduler.', N'1. EXEC OPS.mon.usp_Diagnose @IssueKey = N''<key>''; - recent high-signal error log lines.
2. 823/824/825: DBCC CHECKDB on the database, check storage, open an AWS case.
3. 9002: see LOGUSED.', N'', N'USUAL CAUSES
- Severity 16+ messages: backup failures (18210, 3041 - usually the same event as a failed backup task), I/O errors (823 / 824 / 825 - treat as urgent), memory or tempdb errors (701, 1105, 9002).
BEST FIX
- 18210 / 3041: see RDS_TASKS / LOG / FULL - fix the backup and the error log entries stop.
- 823 / 824 / 825: run CHECKDB on the database at once and check the storage.
- 9002 / 1105: see LOGUSED / FILEMAX / STORAGE.
PREVENT IT
- Known harmless messages: Issues tab > Mute ... with a reason, so real errors stand out.'),
    (N'LOGIN_FAIL', N'Burst of failed logins', N'See which login and client fail - usually an app with an old password after a rotation.', N'1. EXEC OPS.mon.usp_Diagnose @IssueKey = N''<key>''; - failures per login / client / reason.
2. Old password after a secret rotation: update the application. Unknown client: security team.', N'', N'USUAL CAUSES
- An application with an old password after a secret rotation, a disabled / dropped login, a wrong default database, or someone guessing passwords.
BEST FIX
- Diagnose shows the login, client IP and state. State 8 = wrong password, 5 = unknown login, 38 / 40 = default database missing. Fix the application''s secret or the login.
- Unknown source IPs with many logins: tighten the security group and tell security.'),
    (N'CPU', N'High CPU', N'Find the top CPU queries now and in Query Store.', N'1. EXEC OPS.mon.usp_Diagnose @IssueKey = N''<key>''; - running requests by CPU, top CPU statements, last hour of samples.
2. Plan regression: force the last good plan in Query Store. Missing index: check the plan.
3. Sustained growth: larger instance class.', N'', N'USUAL CAUSES
- A few expensive statements (scans, plan regression), a parallel batch job, or too many compiles; on RDS also an undersized instance class.
BEST FIX
- Diagnose shows top CPU statements now and from Query Store. Tune the top one first (index / rewrite / force a good plan).
- Check MAXDOP and cost threshold for parallelism (50 is a good start).
PREVENT IT
- Review new releases'' top queries; keep statistics current.'),
    (N'MEMGRANTS', N'Queries waiting for memory', N'Find the queries with huge memory grants.', N'1. EXEC OPS.mon.usp_Diagnose @IssueKey = N''<key>''; - grants waiting / granted.
2. Big sorts / hashes from bad estimates: update statistics, add indexes, MAX_GRANT_PERCENT hint as a stop-gap.', N'', N'USUAL CAUSES
- Queries asking for big memory grants (large sorts / hashes, bad row estimates) wait on RESOURCE_SEMAPHORE.
BEST FIX
- Diagnose lists the waiting queries and their requested grant. Fix estimates (statistics, avoid table variables / functions on columns), add indexes that remove sorts; SQL 2019+ memory grant feedback helps over time.
- Short term: Resource Governor REQUEST_MAX_MEMORY_GRANT_PERCENT for the offending workload.'),
    (N'TEMPDB', N'tempdb filling up', N'Find the consumer: version store (long transaction), internal objects (sorts / hashes) or user objects (#tables).', N'1. EXEC OPS.mon.usp_Diagnose @IssueKey = N''<key>''; - space by type, top sessions, version store per database.
2. Version store: find the oldest open transaction (OPENTRAN).
3. Internal / user objects: the session in the list - contact the owner.', N'', N'USUAL CAUSES
- Version store (RCSI / snapshot) kept alive by one old transaction - the diagnosis shows it.
- One session with big temp tables / spills (sorts, hashes) - shown as top consumer.
- Monitoring that reads the whole version store (sys.dm_tran_top_version_generators, sys.dm_tran_version_store): on a large version store it reads millions of pages and spills into tempdb itself. OPS.mon 5.13.2 ranks generators only when the version store is <= tempdb_generators_max_vs_mb and pauses itself if it is slow.
BEST FIX
1. Version store: end the old transaction (OPENTRAN); the store is cleaned up within a minute.
2. Session: fix its statement (spill = bad estimate / missing index) or move it off peak.
3. Add tempdb space only after the cause is known.
PREVENT IT
- Equal-size tempdb files (1 per core up to 8), fixed growth, short transactions on RCSI databases.'),
    (N'STORAGE', N'Low free space', N'Increase RDS allocated storage (or enable autoscaling) or free space.', N'1. EXEC OPS.mon.usp_Diagnose @IssueKey = N''<key>''; - volumes and biggest files.
2. RDS: Modify > Allocated storage (online), or enable storage autoscaling.', N'', N'USUAL CAUSES
- Data growth, a log that cannot be reused (LOGUSED), forgotten backup files on local disk, tempdb growth.
BEST FIX
- RDS: enable storage autoscaling or modify allocated storage (it takes effect online but only once per 6 hours).
- Find the biggest files / tables (diagnosis) and purge or archive old data.'),
    (N'RESTART', N'SQL Server restarted / failed over', N'Check RDS events for the reason.', N'1. RDS console > Events (maintenance, failover, reboot, storage full).
2. EXEC OPS.mon.usp_Diagnose @IssueKey = N''<key>''; - start time, error log around it.', N'', N'USUAL CAUSES
- RDS maintenance window patching, Multi-AZ failover, instance class change, or a crash (look for a stack dump / 17066 in the error log).
BEST FIX
- Check RDS events (console / CloudWatch) for the reason; after a failover check that jobs, logins and linked servers work on the new primary.
PREVENT IT
- Put the RDS maintenance window in a quiet time and announce it.'),
    (N'MAIL', N'Database Mail failing', N'Read sysmail_event_log; usually SMTP credentials, server or port.', N'1. EXEC OPS.mon.usp_Diagnose @IssueKey = N''<key>''; - mail queue status, failed items, event log.
2. MON Editor: Emails > Mail setup, then Delivery test. Doctor > Fix starts a stopped queue.', N'EXEC msdb.dbo.sysmail_start_sp;', N'USUAL CAUSES
- SMTP credentials expired / rotated, the SES identity not verified, port 587 blocked, or the Database Mail profile was renamed.
BEST FIX
- Diagnose shows sysmail_event_log. Fix the account (Emails tab, Database Mail setup) and send a test mail.
- Messages sent while mail was broken are not resent - check the Issues tab.'),
    (N'OLA_LOG', N'Ola Hallengren command failed', N'Read the error of the failed command in dbo.CommandLog.', N'1. EXEC OPS.mon.usp_Diagnose @IssueKey = N''<key>''; or the Ola CommandLog tab.
2. Fix and re-run the job step.', N'', N'USUAL CAUSES
- An index / statistics / backup command in Ola''s CommandLog failed: lock timeout, deadlock victim, a dropped object, or not enough log space.
BEST FIX
- Ola CommandLog tab shows the command and error. Lock timeouts: run IndexOptimize in a quieter window or with @LockTimeout and @TimeLimit. Log space: see LOGUSED.')
) AS s(check_code, title, first_step, steps, fix_sql, guide)
ON t.check_code = s.check_code
WHEN MATCHED THEN UPDATE SET title = s.title, first_step = s.first_step, steps = s.steps, fix_sql = NULLIF(s.fix_sql, N''),
    guide = NULLIF(s.guide, N'')
WHEN NOT MATCHED THEN INSERT (check_code, title, first_step, steps, fix_sql, guide)
    VALUES (s.check_code, s.title, s.first_step, s.steps, NULLIF(s.fix_sql, N''), NULLIF(s.guide, N''));
GO

/* =============================================================================
   SECTION 4  -  HELPER FUNCTIONS  (formatting, time, HTML building blocks)
   All HTML is inline-styled and table-based for Outlook desktop (Word engine),
   Outlook web/mobile, Gmail and Apple Mail. The file is pure ASCII on purpose:
   special characters are emitted as HTML entities.
   ============================================================================= */

CREATE OR ALTER FUNCTION mon.fn_Setting(@name varchar(64))
RETURNS nvarchar(4000)
AS
BEGIN
    RETURN (SELECT s.setting_value FROM mon.Setting AS s WHERE s.setting_name = @name);
END;
GO

CREATE OR ALTER FUNCTION mon.fn_SettingInt(@name varchar(64))
RETURNS int
AS
BEGIN
    RETURN (SELECT TRY_CONVERT(int, s.setting_value) FROM mon.Setting AS s WHERE s.setting_name = @name);
END;
GO

CREATE OR ALTER FUNCTION mon.fn_ServerToUtc(@dt datetime2(3))
RETURNS datetime2(3)
AS
BEGIN
    /* Server-local (GETDATE-based) value -> UTC using the current server offset.
       RDS instances run in UTC unless a time zone was chosen at creation. */
    RETURN CASE WHEN @dt IS NULL THEN NULL
                ELSE DATEADD(MINUTE, -DATEPART(TZOFFSET, SYSDATETIMEOFFSET()), @dt) END;
END;
GO

CREATE OR ALTER FUNCTION mon.fn_UtcToLocal(@utc datetime2(3), @tz nvarchar(100))
RETURNS datetime2(0)
AS
BEGIN
    RETURN CASE WHEN @utc IS NULL THEN NULL
                ELSE CONVERT(datetime2(0), (@utc AT TIME ZONE 'UTC') AT TIME ZONE @tz) END;
END;
GO

CREATE OR ALTER FUNCTION mon.fn_FmtLocal(@utc datetime2(3), @tz nvarchar(100))
RETURNS nvarchar(20)
AS
BEGIN
    /* 'MM-DD HH:MM' in the display time zone; 'YYYY-MM-DD' when older than 300 days (no ambiguous year). */
    RETURN CASE WHEN @utc IS NULL THEN N'never'
                WHEN @utc < DATEADD(DAY, -300, SYSUTCDATETIME())
                     THEN CONVERT(nvarchar(10), mon.fn_UtcToLocal(@utc, @tz), 120)
                ELSE SUBSTRING(CONVERT(nvarchar(16), mon.fn_UtcToLocal(@utc, @tz), 120), 6, 11) END;
END;
GO

CREATE OR ALTER FUNCTION mon.fn_Duration(@seconds bigint)
RETURNS nvarchar(20)
AS
BEGIN
    IF @seconds IS NULL RETURN N'-';
    IF @seconds < 0 SET @seconds = 0;
    RETURN CASE
        WHEN @seconds < 60    THEN CONCAT(@seconds, N's')
        WHEN @seconds < 3600  THEN CONCAT(@seconds / 60, N'm')
        WHEN @seconds < 86400 THEN CONCAT(@seconds / 3600, N'h ', RIGHT(CONCAT(N'0', (@seconds % 3600) / 60), 2), N'm')
        ELSE CONCAT(@seconds / 86400, N'd ', RIGHT(CONCAT(N'0', (@seconds % 86400) / 3600), 2), N'h')
    END;
END;
GO

CREATE OR ALTER FUNCTION mon.fn_HtmlEncode(@value nvarchar(max))
RETURNS nvarchar(max)
AS
BEGIN
    IF @value IS NULL RETURN N'';
    SET @value = REPLACE(@value, N'&', N'&amp;');
    SET @value = REPLACE(@value, N'<', N'&lt;');
    SET @value = REPLACE(@value, N'>', N'&gt;');
    SET @value = REPLACE(@value, N'"', N'&quot;');
    SET @value = REPLACE(@value, N'''', N'&#39;');
    RETURN @value;
END;
GO

CREATE OR ALTER FUNCTION mon.fn_OneLine(@value nvarchar(max), @max_len int)
RETURNS nvarchar(max)
AS
BEGIN
    /* Collapse whitespace of SQL text / messages and truncate, then HTML-encode. */
    IF @value IS NULL RETURN N'';
    SET @value = REPLACE(REPLACE(REPLACE(@value, NCHAR(13), N' '), NCHAR(10), N' '), NCHAR(9), N' ');
    WHILE CHARINDEX(N'  ', @value) > 0 SET @value = REPLACE(@value, N'  ', N' ');
    SET @value = LTRIM(RTRIM(@value));
    RETURN mon.fn_HtmlEncode(LEFT(@value, @max_len))
         + CASE WHEN LEN(@value) > @max_len THEN N'&#8230;' ELSE N'' END;
END;
GO

CREATE OR ALTER FUNCTION mon.fn_CleanAgentMessage(@m nvarchar(max))
RETURNS nvarchar(max)
AS
BEGIN
    /* Agent step output repeats harmless ANSI warnings (8153 'Null value is eliminated...') that hide
       the real error. Strip them so the message starts with what matters. */
    IF @m IS NULL RETURN NULL;
    SET @m = REPLACE(@m, N'Warning: Null value is eliminated by an aggregate or other SET operation. [SQLSTATE 01003] (Message 8153)', N'');
    SET @m = REPLACE(@m, N'Warning: Null value is eliminated by an aggregate or other SET operation.', N'');
    WHILE CHARINDEX(N'  ', @m) > 0 SET @m = REPLACE(@m, N'  ', N' ');
    RETURN LTRIM(RTRIM(@m));
END;
GO

CREATE OR ALTER FUNCTION mon.fn_SevLevel(@severity varchar(10))
RETURNS varchar(4)
AS
BEGIN
    RETURN CASE @severity WHEN 'CRITICAL' THEN 'CRIT' WHEN 'WARNING' THEN 'WARN' ELSE 'INFO' END;
END;
GO

CREATE OR ALTER FUNCTION mon.fn_Pill(@text nvarchar(200), @level varchar(4))
RETURNS nvarchar(max)
AS
BEGIN
    /* Colored status badge. Levels: CRIT, WARN, OK, INFO, NA, MUTE */
    DECLARE @bg varchar(7), @fg varchar(7);
    SELECT @bg = CASE @level WHEN 'CRIT' THEN '#DC2626' WHEN 'WARN' THEN '#F59E0B' WHEN 'OK' THEN '#16A34A'
                              WHEN 'INFO' THEN '#2563EB' WHEN 'MUTE' THEN '#9CA3AF' ELSE '#E5E7EB' END,
           @fg = CASE @level WHEN 'WARN' THEN '#111827' WHEN 'NA' THEN '#374151' ELSE '#FFFFFF' END;
    RETURN CONCAT(N'<span style="display:inline-block;padding:1px 7px;border-radius:9px;font-size:10px;',
                  N'font-weight:700;letter-spacing:.3px;white-space:nowrap;background:', @bg, N';color:', @fg, N'">',
                  mon.fn_HtmlEncode(@text), N'</span>');
END;
GO

CREATE OR ALTER FUNCTION mon.fn_Td(@html nvarchar(max), @level varchar(4))
RETURNS nvarchar(max)
AS
BEGIN
    /* Table cell. Base style comes from the td.c class in the email <style> block (keeps the
       digest under Gmail's ~102 KB clipping limit); anomalies add bgcolor (Outlook) + inline tint. */
    DECLARE @bg varchar(7) = CASE @level WHEN 'CRIT' THEN '#FEE2E2' WHEN 'WARN' THEN '#FEF3C7'
                                         WHEN 'OK' THEN '#F0FDF4' ELSE NULL END;
    IF @bg IS NULL
        RETURN CONCAT(CONVERT(nvarchar(max), N'<td class="c" valign="top">'), @html, N'</td>');
    RETURN CONCAT(CONVERT(nvarchar(max), N'<td class="c" valign="top" bgcolor="'), @bg, N'" style="background:', @bg,
                  N';color:', CASE @level WHEN 'CRIT' THEN '#7F1D1D' WHEN 'WARN' THEN '#78350F' ELSE '#14532D' END,
                  N'">', @html, N'</td>');
END;
GO

CREATE OR ALTER FUNCTION mon.fn_Small(@html nvarchar(max))
RETURNS nvarchar(max)
AS
BEGIN
    RETURN CONCAT(CONVERT(nvarchar(max), N'<span style="font-size:11px;font-weight:400;color:#6B7280">'), @html, N'</span>');
END;
GO

/* [5.13.1] Per issue in every mail: a link that opens MON Editor on this server and runs the diagnosis
   (monedit:// is registered by MON Editor for the current Windows user), plus the command to paste into SSMS. */
CREATE OR ALTER FUNCTION mon.fn_UrlEncode(@v nvarchar(4000))
RETURNS nvarchar(4000)
AS
BEGIN
    IF @v IS NULL RETURN N'';
    SET @v = REPLACE(@v, N'%', N'%25');
    SET @v = REPLACE(@v, N' ', N'%20');
    SET @v = REPLACE(@v, N'&', N'%26');
    SET @v = REPLACE(@v, N'#', N'%23');
    SET @v = REPLACE(@v, N'?', N'%3F');
    SET @v = REPLACE(@v, N'+', N'%2B');
    SET @v = REPLACE(@v, N'"', N'%22');
    SET @v = REPLACE(@v, N'''', N'%27');
    SET @v = REPLACE(@v, N'<', N'%3C');
    SET @v = REPLACE(@v, N'>', N'%3E');
    RETURN @v;
END;
GO

CREATE OR ALTER FUNCTION mon.fn_DiagnoseHtml(@issue_key nvarchar(400), @database sysname)
RETURNS nvarchar(max)
AS
BEGIN
    IF @issue_key IS NULL RETURN N'';
    DECLARE @server nvarchar(128) = ISNULL(mon.fn_Setting('server_label'), @@SERVERNAME);
    RETURN CONCAT(CONVERT(nvarchar(max), N'<span style="font-size:11px;font-weight:400;color:#6B7280">'),
        N'<a href="monedit://diagnose?server=', mon.fn_UrlEncode(@server), N'&amp;key=', mon.fn_UrlEncode(@issue_key),
        CASE WHEN @database IS NOT NULL THEN CONCAT(N'&amp;db=', mon.fn_UrlEncode(@database)) END,
        N'" style="color:#2563EB;font-weight:600;text-decoration:none">&#9654;&nbsp;Diagnose&nbsp;+&nbsp;runbook</a>',
        N' &middot; SSMS: <code style="font-size:11px;background:#F3F4F6;padding:0 3px">EXEC OPS.mon.usp_Diagnose @IssueKey = N''',
        mon.fn_HtmlEncode(REPLACE(@issue_key, N'''', N'''''')), N''';</code></span>');
END;
GO

CREATE OR ALTER FUNCTION mon.fn_Nw(@html nvarchar(max))
RETURNS nvarchar(max)
AS
BEGIN
    /* no-wrap wrapper for short values (times, sizes) */
    RETURN CONCAT(CONVERT(nvarchar(max), N'<span style="white-space:nowrap">'), @html, N'</span>');
END;
GO

CREATE OR ALTER FUNCTION mon.fn_Section(@title nvarchar(200), @subtitle nvarchar(1000), @header_cells nvarchar(max), @rows nvarchar(max))
RETURNS nvarchar(max)
AS
BEGIN
    /* One titled table section of the email. @header_cells = pipe separated column names. */
    DECLARE @th nvarchar(max) = N'', @rest nvarchar(max) = @header_cells + N'|', @pos int, @col nvarchar(200);
    /* Ordered split without STRING_SPLIT (order not guaranteed, needs compat 130). */
    SET @pos = CHARINDEX(N'|', @rest);
    WHILE @pos > 0
    BEGIN
        SET @col = LTRIM(RTRIM(LEFT(@rest, @pos - 1)));
        SET @rest = SUBSTRING(@rest, @pos + 1, 4000);
        SET @th += N'<th class="h" align="left" bgcolor="#1E3A5F" style="color:#FFFFFF">' + mon.fn_HtmlEncode(@col) + N'</th>';
        SET @pos = CHARINDEX(N'|', @rest);
    END;

    RETURN CONCAT(
        N'<tr><td style="padding:18px 24px 4px 24px">',
        N'<div style="font-size:15px;font-weight:700;color:#0F172A;margin:0">', mon.fn_HtmlEncode(@title), N'</div>',
        CASE WHEN @subtitle IS NOT NULL AND @subtitle <> N''
             THEN CONCAT(N'<div style="font-size:11px;color:#6B7280;margin:2px 0 6px 0">', @subtitle, N'</div>')
             ELSE N'<div style="height:6px;line-height:6px;font-size:6px">&nbsp;</div>' END,
        N'<table role="presentation" width="100%" cellpadding="5" cellspacing="0" border="0" ',
        N'style="border-collapse:collapse;border:1px solid #E5E7EB;font-family:Segoe UI,Arial,Helvetica,sans-serif">',
        N'<tr>', @th, N'</tr>', @rows, N'</table></td></tr>');
END;
GO

CREATE OR ALTER FUNCTION mon.fn_EmptyRow(@colspan int, @text nvarchar(400))
RETURNS nvarchar(max)
AS
BEGIN
    RETURN CONCAT(CONVERT(nvarchar(max), N'<tr><td colspan="'), @colspan, N'" bgcolor="#F0FDF4" style="padding:8px;font-size:12px;color:#166534;background:#F0FDF4">',
                  N'&#10003; ', mon.fn_HtmlEncode(@text), N'</td></tr>');
END;
GO

/* =============================================================================
   SECTION 5  -  COMPONENT STATUS (self-monitoring of every collector)
   ============================================================================= */

CREATE OR ALTER PROCEDURE mon.usp_SetComponentStatus
    @Component    varchar(40),
    @Succeeded    bit,
    @StartedUtc   datetime2(3) = NULL,
    @ErrorNumber  int = NULL,
    @ErrorMessage nvarchar(2000) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @now datetime2(3) = SYSUTCDATETIME();
    DECLARE @ms int = CASE WHEN @StartedUtc IS NULL THEN NULL ELSE DATEDIFF(MILLISECOND, @StartedUtc, @now) END;

    UPDATE mon.ComponentStatus
       SET last_attempt_utc     = @now,
           last_success_utc     = CASE WHEN @Succeeded = 1 THEN @now ELSE last_success_utc END,
           last_duration_ms     = @ms,
           consecutive_failures = CASE WHEN @Succeeded = 1 THEN 0 ELSE consecutive_failures + 1 END,
           last_error_number    = CASE WHEN @Succeeded = 1 THEN NULL ELSE @ErrorNumber END,
           last_error_message   = CASE WHEN @Succeeded = 1 THEN NULL ELSE LEFT(@ErrorMessage, 2000) END
     WHERE component_name = @Component;

    IF @@ROWCOUNT = 0
        INSERT mon.ComponentStatus(component_name, last_attempt_utc, last_success_utc, last_duration_ms,
                                   consecutive_failures, last_error_number, last_error_message)
        VALUES (@Component, @now, CASE WHEN @Succeeded = 1 THEN @now END, @ms,
                CASE WHEN @Succeeded = 1 THEN 0 ELSE 1 END,
                CASE WHEN @Succeeded = 0 THEN @ErrorNumber END,
                CASE WHEN @Succeeded = 0 THEN LEFT(@ErrorMessage, 2000) END);
END;
GO

/* =============================================================================
   SECTION 6  -  COLLECTORS
   Every collector is independent, runs with LOCK_TIMEOUT + DEADLOCK_PRIORITY LOW,
   records its own success/failure in mon.ComponentStatus and never throws to
   the engine. Version/RDS-specific objects are referenced through dynamic SQL
   so a missing object is a catchable runtime error, not a compile failure.
   ============================================================================= */

CREATE OR ALTER PROCEDURE mon.usp_SyncPolicies
AS
BEGIN
    SET NOCOUNT ON;
    SET LOCK_TIMEOUT 5000;
    SET DEADLOCK_PRIORITY LOW;

    DECLARE @started datetime2(3) = SYSUTCDATETIME();
    BEGIN TRY
        /* New user databases get default policy; existing rows are never overwritten. */
        INSERT mon.DatabasePolicy
            (database_name, require_log, full_max_age_minutes, diff_max_age_minutes,
             log_max_age_minutes, checkdb_max_age_days)
        SELECT d.name,
               CASE WHEN d.recovery_model_desc = N'FULL' THEN 1 ELSE 0 END,
               ISNULL(mon.fn_SettingInt('full_max_age_minutes'), 1440),
               ISNULL(mon.fn_SettingInt('diff_max_age_minutes'), 360),
               ISNULL(mon.fn_SettingInt('log_max_age_minutes'), 30),
               ISNULL(mon.fn_SettingInt('checkdb_max_age_days'), 8)
        FROM sys.databases AS d
        WHERE d.database_id > 4
          AND d.name <> N'rdsadmin'
          AND d.source_database_id IS NULL
          AND NOT EXISTS (SELECT 1 FROM mon.DatabasePolicy AS p WHERE p.database_name = d.name);

        /* Check matrix row for every new database: all checks ON except DIFF and CHECKDB, which follow
           settings new_db_diff_backup / new_db_checkdb (default 0 = OFF) [5.7.3]. Edit mon.DatabaseCheck to change. */
        INSERT mon.DatabaseCheck(database_name, diff_backup, checkdb)
        SELECT d.name,
               CASE WHEN ISNULL(mon.fn_SettingInt('new_db_diff_backup'), 0) = 1 THEN 1 ELSE 0 END,
               CASE WHEN ISNULL(mon.fn_SettingInt('new_db_checkdb'), 0) = 1 THEN 1 ELSE 0 END
        FROM sys.databases AS d
        WHERE d.database_id > 4
          AND d.name <> N'rdsadmin'
          AND d.source_database_id IS NULL
          AND NOT EXISTS (SELECT 1 FROM mon.DatabaseCheck AS c WHERE c.database_name = d.name);

        /* Standard Ola Hallengren + RDS native backup job discovery. Overrides preserved. */
        ;WITH J AS
        (
            SELECT j.job_id, j.name,
                   CASE
                       WHEN j.name LIKE N'DatabaseBackup%LOG%'        THEN 'BACKUP_LOG'
                       WHEN j.name LIKE N'DatabaseBackup%DIFF%'       THEN 'BACKUP_DIFF'
                       WHEN j.name LIKE N'DatabaseBackup%FULL%'       THEN 'BACKUP_FULL'
                       WHEN j.name LIKE N'DatabaseIntegrityCheck%'    THEN 'INTEGRITY_CHECK'
                       WHEN j.name LIKE N'IndexOptimize%'             THEN 'INDEX_OPTIMIZE'
                       WHEN j.name = N'DBMaintenance - Daily Backups' THEN 'RDS_NATIVE_BACKUP'
                       ELSE 'CLEANUP'
                   END AS job_type,
                   CONVERT(decimal(9,2),
                   CASE
                       WHEN j.name LIKE N'DatabaseBackup%LOG%'        THEN 0.5
                       WHEN j.name LIKE N'DatabaseBackup%DIFF%'       THEN 6
                       WHEN j.name LIKE N'DatabaseBackup%FULL%'       THEN 24
                       WHEN j.name = N'DBMaintenance - Daily Backups' THEN 24
                       ELSE 192
                   END) AS max_hours
            FROM msdb.dbo.sysjobs AS j
            WHERE j.name LIKE N'DatabaseBackup%'
               OR j.name LIKE N'DatabaseIntegrityCheck%'
               OR j.name LIKE N'IndexOptimize%'
               OR j.name = N'DBMaintenance - Daily Backups'
               OR j.name IN (N'CommandLog Cleanup', N'Output File Cleanup',
                             N'sp_delete_backuphistory', N'sp_purge_jobhistory')
        )
        INSERT mon.JobPolicy(job_id, job_name, job_type, max_hours_since_success)
        SELECT J.job_id, J.name, J.job_type, J.max_hours
        FROM J
        WHERE NOT EXISTS (SELECT 1 FROM mon.JobPolicy AS p WHERE p.job_id = J.job_id);

        UPDATE p
           SET p.job_name = j.name, p.last_seen_utc = SYSUTCDATETIME()
        FROM mon.JobPolicy AS p
        JOIN msdb.dbo.sysjobs AS j ON j.job_id = p.job_id;

        EXEC mon.usp_SetComponentStatus 'POLICY_SYNC', 1, @started;
    END TRY
    BEGIN CATCH
        DECLARE @en int = ERROR_NUMBER(), @em nvarchar(2000) = ERROR_MESSAGE();
        EXEC mon.usp_SetComponentStatus 'POLICY_SYNC', 0, @started, @en, @em;
    END CATCH;
END;
GO

/* ---------------------------------------------------------------------------
   Database state: inventory, sizes, log usage, VLFs, CHECKDB, Query Store,
   configuration baseline.
   --------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE mon.usp_CollectDatabaseState
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT OFF;
    SET LOCK_TIMEOUT 5000;
    SET DEADLOCK_PRIORITY LOW;

    DECLARE @started datetime2(3) = SYSUTCDATETIME(),
            @now datetime2(0) = SYSUTCDATETIME(),
            @errors nvarchar(2000) = NULL;

    BEGIN TRY
        CREATE TABLE #Db
        (
            database_name sysname COLLATE DATABASE_DEFAULT PRIMARY KEY, database_id int, state_desc nvarchar(60),
            user_access_desc nvarchar(60), is_read_only bit, recovery_model nvarchar(60),
            compatibility_level tinyint, owner_name sysname NULL, page_verify nvarchar(60),
            is_auto_close_on bit, is_auto_shrink_on bit, is_rcsi_on bit, snapshot_isolation nvarchar(60),
            log_reuse_wait_desc nvarchar(60), create_date_utc datetime2(0),
            data_size_mb decimal(19,2), data_used_mb decimal(19,2) NULL, log_size_mb decimal(19,2),
            log_used_pct decimal(9,2) NULL, vlf_total int NULL, vlf_active int NULL,
            log_since_backup_mb decimal(19,2) NULL, dmv_log_backup_utc datetime2(0) NULL,
            last_checkdb_utc datetime2(0) NULL, qs_desired_state nvarchar(60) NULL,
            qs_actual_state nvarchar(60) NULL, qs_readonly_reason int NULL,
            pct_growth_files int NULL, max_file_pct_of_maxsize decimal(9,2) NULL,
            max_file_name sysname NULL, collection_error nvarchar(1000) NULL, checkdb_source varchar(20) NULL
        );
        CREATE TABLE #DbInfo(ParentObject nvarchar(255), [Object] nvarchar(255), Field nvarchar(255), [Value] nvarchar(255));

        INSERT #Db(database_name, database_id, state_desc, user_access_desc, is_read_only, recovery_model,
                   compatibility_level, owner_name, page_verify, is_auto_close_on, is_auto_shrink_on,
                   is_rcsi_on, snapshot_isolation, log_reuse_wait_desc, create_date_utc,
                   data_size_mb, log_size_mb, pct_growth_files, last_checkdb_utc)
        SELECT d.name, d.database_id, d.state_desc, d.user_access_desc, d.is_read_only, d.recovery_model_desc,
               d.compatibility_level, SUSER_SNAME(d.owner_sid), d.page_verify_option_desc,
               d.is_auto_close_on, d.is_auto_shrink_on, d.is_read_committed_snapshot_on,
               d.snapshot_isolation_state_desc, d.log_reuse_wait_desc,
               mon.fn_ServerToUtc(d.create_date),
               mf.data_mb, mf.log_mb, mf.pct_growth_files,
               CASE WHEN d.state_desc = N'ONLINE' THEN
                    mon.fn_ServerToUtc(NULLIF(TRY_CONVERT(datetime2(3),
                        DATABASEPROPERTYEX(d.name, 'LastGoodCheckDbTime')), '19000101'))
               END
        FROM sys.databases AS d
        OUTER APPLY
        (
            SELECT SUM(CASE WHEN f.type = 0 THEN CONVERT(bigint, f.size) END) * 8 / 1024.0 AS data_mb,
                   SUM(CASE WHEN f.type = 1 THEN CONVERT(bigint, f.size) END) * 8 / 1024.0 AS log_mb,
                   SUM(CASE WHEN f.is_percent_growth = 1 AND f.growth > 0 THEN 1 ELSE 0 END) AS pct_growth_files
            FROM sys.master_files AS f
            WHERE f.database_id = d.database_id
        ) AS mf
        WHERE d.database_id > 4
          AND d.name <> N'rdsadmin'
          AND d.source_database_id IS NULL;

        UPDATE #Db SET checkdb_source = 'DBPROPERTY' WHERE last_checkdb_utc IS NOT NULL;

        /* Files closest to MAXSIZE (max_size -1 = unlimited, 0 = no growth). */
        ;WITH F AS
        (
            SELECT DB_NAME(f.database_id) AS database_name, f.name,
                   CONVERT(decimal(9,2), f.size * 100.0 / NULLIF(f.max_size, 0)) AS pct,
                   ROW_NUMBER() OVER (PARTITION BY f.database_id ORDER BY f.size * 1.0 / NULLIF(f.max_size, 0) DESC) AS rn
            FROM sys.master_files AS f
            WHERE f.database_id > 4 AND f.max_size > 0 AND f.growth > 0
              AND f.max_size <> 268435456   /* 2 TB log default = effectively unlimited */
        )
        UPDATE d SET d.max_file_pct_of_maxsize = F.pct, d.max_file_name = F.name
        FROM #Db AS d JOIN F ON F.database_name = d.database_name AND F.rn = 1;

        /* Log utilization (cheap, instance wide). */
        BEGIN TRY
            CREATE TABLE #LogSpace(database_name sysname COLLATE DATABASE_DEFAULT, log_size_mb decimal(19,2), log_used_pct decimal(9,2), status_code int);
            INSERT #LogSpace EXEC (N'DBCC SQLPERF(LOGSPACE) WITH NO_INFOMSGS;');
            UPDATE d SET d.log_used_pct = l.log_used_pct
            FROM #Db AS d JOIN #LogSpace AS l ON l.database_name = d.database_name;
        END TRY
        BEGIN CATCH
            SET @errors = CONCAT(@errors, N' LOGSPACE: ', ERROR_MESSAGE());
        END CATCH;

        /* VLFs + last log backup as seen by the engine itself (includes RDS automated log backups). */
        BEGIN TRY
            CREATE TABLE #LogStats(database_id int PRIMARY KEY, total_vlf int, active_vlf int,
                                   since_mb decimal(19,2), log_backup_time datetime2(3) NULL);
            INSERT #LogStats
            EXEC sys.sp_executesql N'
                SELECT d.database_id, ls.total_vlf_count, ls.active_vlf_count,
                       ls.log_since_last_log_backup_mb, NULLIF(ls.log_backup_time, ''19000101'')
                FROM sys.databases AS d
                CROSS APPLY sys.dm_db_log_stats(d.database_id) AS ls
                WHERE d.database_id > 4 AND d.state_desc = N''ONLINE'' AND d.is_in_standby = 0
                  AND d.source_database_id IS NULL;';
            UPDATE d SET d.vlf_total = s.total_vlf, d.vlf_active = s.active_vlf,
                         d.log_since_backup_mb = s.since_mb,
                         d.dmv_log_backup_utc = mon.fn_ServerToUtc(s.log_backup_time)
            FROM #Db AS d JOIN #LogStats AS s ON s.database_id = d.database_id;
        END TRY
        BEGIN CATCH
            SET @errors = CONCAT(@errors, N' dm_db_log_stats: ', ERROR_MESSAGE());
        END CATCH;

        /* Per-database context: data space used + Query Store state. */
        DECLARE @dbinfo_denied bit = 0;
        DECLARE @db sysname, @proc nvarchar(300), @du decimal(19,2), @qd nvarchar(60), @qa nvarchar(60), @qr int;
        DECLARE c CURSOR LOCAL FAST_FORWARD FOR
            SELECT database_name FROM #Db WHERE state_desc = N'ONLINE' AND user_access_desc <> N'SINGLE_USER';
        OPEN c;
        FETCH NEXT FROM c INTO @db;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            BEGIN TRY
                SELECT @du = NULL, @qd = NULL, @qa = NULL, @qr = NULL;
                SET @proc = QUOTENAME(@db) + N'.sys.sp_executesql';
                EXEC @proc N'
                    SELECT @du = SUM(CONVERT(bigint, FILEPROPERTY(name, ''SpaceUsed''))) * 8 / 1024.0
                    FROM sys.database_files WHERE type = 0;
                    SELECT @qd = desired_state_desc, @qa = actual_state_desc, @qr = readonly_reason
                    FROM sys.database_query_store_options;',
                    N'@du decimal(19,2) OUTPUT, @qd nvarchar(60) OUTPUT, @qa nvarchar(60) OUTPUT, @qr int OUTPUT',
                    @du = @du OUTPUT, @qd = @qd OUTPUT, @qa = @qa OUTPUT, @qr = @qr OUTPUT;
                UPDATE #Db SET data_used_mb = @du, qs_desired_state = @qd, qs_actual_state = @qa,
                               qs_readonly_reason = @qr
                WHERE database_name = @db;

                /* CHECKDB fallback when DATABASEPROPERTYEX('LastGoodCheckDbTime') is not available on this build:
                   read dbi_dbccLastKnownGood from the boot page (DBCC DBINFO). Ola CommandLog is a third source (view). */
                IF @dbinfo_denied = 0 AND EXISTS (SELECT 1 FROM #Db WHERE database_name = @db AND last_checkdb_utc IS NULL)
                BEGIN
                    BEGIN TRY
                        TRUNCATE TABLE #DbInfo;
                        INSERT #DbInfo EXEC @proc N'DBCC DBINFO WITH TABLERESULTS, NO_INFOMSGS;';
                        UPDATE #Db
                           SET last_checkdb_utc = mon.fn_ServerToUtc(NULLIF(TRY_CONVERT(datetime2(3),
                                   (SELECT TOP (1) i.[Value] FROM #DbInfo AS i WHERE i.Field = N'dbi_dbccLastKnownGood')), '19000101')),
                               checkdb_source = 'DBINFO'
                         WHERE database_name = @db;
                        UPDATE #Db SET checkdb_source = NULL WHERE database_name = @db AND last_checkdb_utc IS NULL;
                    END TRY
                    BEGIN CATCH
                        SET @dbinfo_denied = 1;   /* not permitted (RDS: not sysadmin) - stop trying this run; Ola CommandLog remains */
                    END CATCH;
                END;
            END TRY
            BEGIN CATCH
                UPDATE #Db SET collection_error = LEFT(ERROR_MESSAGE(), 1000) WHERE database_name = @db;
            END CATCH;
            FETCH NEXT FROM c INTO @db;
        END;
        CLOSE c;
        DEALLOCATE c;

        /* Upsert current state; databases no longer present are flagged, not deleted. */
        MERGE mon.DatabaseStatus AS t
        USING #Db AS s ON t.database_name = s.database_name
        WHEN MATCHED THEN UPDATE SET
            database_id = s.database_id, is_present = 1, collected_utc = @now, state_desc = s.state_desc,
            user_access_desc = s.user_access_desc, is_read_only = s.is_read_only, recovery_model = s.recovery_model,
            compatibility_level = s.compatibility_level, owner_name = s.owner_name, page_verify = s.page_verify,
            is_auto_close_on = s.is_auto_close_on, is_auto_shrink_on = s.is_auto_shrink_on, is_rcsi_on = s.is_rcsi_on,
            snapshot_isolation = s.snapshot_isolation, log_reuse_wait_desc = s.log_reuse_wait_desc,
            create_date_utc = s.create_date_utc, data_size_mb = s.data_size_mb, data_used_mb = s.data_used_mb,
            log_size_mb = s.log_size_mb, log_used_pct = s.log_used_pct, vlf_total = s.vlf_total,
            vlf_active = s.vlf_active, log_since_backup_mb = s.log_since_backup_mb,
            dmv_log_backup_utc = s.dmv_log_backup_utc, last_checkdb_utc = s.last_checkdb_utc,
            qs_desired_state = s.qs_desired_state, qs_actual_state = s.qs_actual_state,
            qs_readonly_reason = s.qs_readonly_reason, pct_growth_files = s.pct_growth_files,
            max_file_pct_of_maxsize = s.max_file_pct_of_maxsize, max_file_name = s.max_file_name,
            collection_error = s.collection_error, checkdb_source = s.checkdb_source
        WHEN NOT MATCHED BY TARGET THEN INSERT
            (database_name, database_id, is_present, collected_utc, state_desc, user_access_desc, is_read_only,
             recovery_model, compatibility_level, owner_name, page_verify, is_auto_close_on, is_auto_shrink_on,
             is_rcsi_on, snapshot_isolation, log_reuse_wait_desc, create_date_utc, data_size_mb, data_used_mb,
             log_size_mb, log_used_pct, vlf_total, vlf_active, log_since_backup_mb, dmv_log_backup_utc,
             last_checkdb_utc, qs_desired_state, qs_actual_state, qs_readonly_reason, pct_growth_files,
             max_file_pct_of_maxsize, max_file_name, collection_error, checkdb_source)
        VALUES
            (s.database_name, s.database_id, 1, @now, s.state_desc, s.user_access_desc, s.is_read_only,
             s.recovery_model, s.compatibility_level, s.owner_name, s.page_verify, s.is_auto_close_on,
             s.is_auto_shrink_on, s.is_rcsi_on, s.snapshot_isolation, s.log_reuse_wait_desc, s.create_date_utc,
             s.data_size_mb, s.data_used_mb, s.log_size_mb, s.log_used_pct, s.vlf_total, s.vlf_active,
             s.log_since_backup_mb, s.dmv_log_backup_utc, s.last_checkdb_utc, s.qs_desired_state,
             s.qs_actual_state, s.qs_readonly_reason, s.pct_growth_files, s.max_file_pct_of_maxsize,
             s.max_file_name, s.collection_error, s.checkdb_source)
        WHEN NOT MATCHED BY SOURCE AND t.is_present = 1 THEN UPDATE SET
            is_present = 0, collected_utc = @now, state_desc = N'NOT_FOUND';

        /* Configuration baseline: first observation of every property is accepted automatically. */
        ;WITH P AS
        (
            SELECT s.database_name, v.property_name, v.property_value
            FROM mon.DatabaseStatus AS s
            CROSS APPLY (VALUES
                ('recovery_model',      CONVERT(nvarchar(256), s.recovery_model)),
                ('compatibility_level', CONVERT(nvarchar(256), s.compatibility_level)),
                ('owner_name',          CONVERT(nvarchar(256), s.owner_name)),
                ('page_verify',         CONVERT(nvarchar(256), s.page_verify)),
                ('auto_close',          CONVERT(nvarchar(256), s.is_auto_close_on)),
                ('auto_shrink',         CONVERT(nvarchar(256), s.is_auto_shrink_on)),
                ('read_only',           CONVERT(nvarchar(256), s.is_read_only)),
                ('rcsi',                CONVERT(nvarchar(256), s.is_rcsi_on)),
                ('snapshot_isolation',  CONVERT(nvarchar(256), s.snapshot_isolation)),
                ('user_access',         CONVERT(nvarchar(256), s.user_access_desc))
            ) AS v(property_name, property_value)
            WHERE s.is_present = 1 AND s.state_desc = N'ONLINE'
        )
        INSERT mon.DatabaseConfigBaseline(database_name, property_name, baseline_value)
        SELECT P.database_name, P.property_name, P.property_value
        FROM P
        WHERE NOT EXISTS (SELECT 1 FROM mon.DatabaseConfigBaseline AS b
                          WHERE b.database_name = P.database_name AND b.property_name = P.property_name);

        IF @errors IS NULL
            EXEC mon.usp_SetComponentStatus 'DATABASE_STATE', 1, @started;
        ELSE
            EXEC mon.usp_SetComponentStatus 'DATABASE_STATE', 0, @started, 50001, @errors;
    END TRY
    BEGIN CATCH
        DECLARE @en int = ERROR_NUMBER(), @em nvarchar(2000) = ERROR_MESSAGE();
        EXEC mon.usp_SetComponentStatus 'DATABASE_STATE', 0, @started, @en, @em;
    END CATCH;
END;
GO

/* ---------------------------------------------------------------------------
   Backups: msdb history, RDS native task status, RDS log-backup metadata and
   sys.dm_db_log_stats. Latest evidence per database/type -> mon.BackupStatus.
   --------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE mon.usp_CollectBackups
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT OFF;
    SET LOCK_TIMEOUT 5000;
    SET DEADLOCK_PRIORITY LOW;

    DECLARE @started datetime2(3) = SYSUTCDATETIME(), @now datetime2(0) = SYSUTCDATETIME(),
            @note nvarchar(1000) = NULL, @task_error bit = 0;

    BEGIN TRY
        /* 1. RDS native backup/restore task status (asynchronous tasks). */
        CREATE TABLE #RdsTasks
        (
            task_id int, task_type nvarchar(128) COLLATE DATABASE_DEFAULT, database_name sysname COLLATE DATABASE_DEFAULT NULL,
            percent_complete_text nvarchar(100), duration_minutes_text nvarchar(100),
            lifecycle nvarchar(40), task_info nvarchar(max), last_updated datetime, created_at datetime,
            s3_object_arn nvarchar(max), overwrite_s3_backup_file nvarchar(100),
            kms_master_key_arn nvarchar(max), filepath nvarchar(max), overwrite_file nvarchar(100)
        );
        BEGIN TRY
            INSERT #RdsTasks EXEC msdb.dbo.rds_task_status;
        END TRY
        BEGIN CATCH
            SET @note = CONCAT(N'rds_task_status unavailable: ', LEFT(ERROR_MESSAGE(), 300));
            SET @task_error = 1;
        END CATCH;

        /* [5.7] Are rds_task_status times UTC or server-local? On an instance with a non-UTC time zone
           a UTC value of a fresh task is ahead of the server clock -> UTC (remembered in rds_task_times_utc).
           Wrong guess = backups shown in the future ("0s ago"). */
        DECLARE @rds_utc_setting nvarchar(10) = ISNULL(mon.fn_Setting('rds_task_times_utc'), N'AUTO'),
                @tz_off int = DATEPART(TZOFFSET, SYSDATETIMEOFFSET()), @rds_utc bit = 0;
        IF @rds_utc_setting = N'1' OR @tz_off = 0
            SET @rds_utc = 1;
        ELSE IF @rds_utc_setting = N'AUTO'
             AND EXISTS (SELECT 1 FROM #RdsTasks
                         WHERE last_updated > DATEADD(MINUTE, 10, GETDATE()) OR created_at > DATEADD(MINUTE, 10, GETDATE()))
        BEGIN
            SET @rds_utc = 1;
            UPDATE mon.Setting SET setting_value = N'1', modified_utc = SYSUTCDATETIME()
            WHERE setting_name = 'rds_task_times_utc';
            /* rows stored earlier were shifted by the server offset: put them back */
            UPDATE mon.RdsTask SET last_updated_utc = DATEADD(MINUTE, @tz_off, last_updated_utc),
                                   created_utc      = DATEADD(MINUTE, @tz_off, created_utc);
        END;

        MERGE mon.RdsTask AS t
        USING (SELECT task_id, task_type, database_name,
                      TRY_CONVERT(decimal(9,2), REPLACE(percent_complete_text, N'%', N'')) AS pct,
                      TRY_CONVERT(int, duration_minutes_text) AS dur,
                      lifecycle, task_info,
                      CASE WHEN @rds_utc = 1 THEN CONVERT(datetime2(3), last_updated) ELSE mon.fn_ServerToUtc(last_updated) END AS last_updated_utc,
                      CASE WHEN @rds_utc = 1 THEN CONVERT(datetime2(3), created_at)   ELSE mon.fn_ServerToUtc(created_at)   END AS created_utc,
                      LEFT(s3_object_arn, 4000) AS arn
               FROM #RdsTasks) AS s
        ON t.task_id = s.task_id
        WHEN MATCHED THEN UPDATE SET
            task_type = s.task_type, database_name = s.database_name, percent_complete = s.pct,
            duration_minutes = s.dur, lifecycle = s.lifecycle, task_info = s.task_info,
            last_updated_utc = s.last_updated_utc, created_utc = s.created_utc,
            s3_object_arn = s.arn, last_collected_utc = @now
        WHEN NOT MATCHED THEN INSERT
            (task_id, task_type, database_name, percent_complete, duration_minutes, lifecycle, task_info,
             last_updated_utc, created_utc, s3_object_arn)
        VALUES (s.task_id, s.task_type, s.database_name, s.pct, s.dur, s.lifecycle, s.task_info,
                s.last_updated_utc, s.created_utc, s.arn);

        /* 2. RDS automated transaction-log backup metadata (requires T-log backup access feature). */
        CREATE TABLE #Tlog
        (
            db_name sysname COLLATE DATABASE_DEFAULT, db_id int, family_guid uniqueidentifier, rds_backup_seq_id int,
            backup_file_epoch bigint, backup_file_time_utc datetime, starting_lsn numeric(25,0),
            ending_lsn numeric(25,0), is_log_chain_broken bit, file_size_bytes bigint, error_message varchar(4000)
        );
        DECLARE @db sysname, @tlog_errors int = 0, @since datetime,
                @full_scan bit = CASE WHEN EXISTS (SELECT 1 FROM mon.ComponentStatus WHERE component_name = 'TLOG_FULL_SCAN'
                                                   AND last_success_utc > DATEADD(HOUR, -24, SYSUTCDATETIME())) THEN 0 ELSE 1 END;
        DECLARE c CURSOR LOCAL FAST_FORWARD FOR
            SELECT p.database_name
            FROM mon.DatabaseCheck AS p
            JOIN sys.databases AS d ON d.name = p.database_name
            WHERE p.monitored = 1 AND (p.log_backup = 1 OR p.backup_retention = 1)
              AND d.state_desc = N'ONLINE' AND d.recovery_model_desc = N'FULL';
        OPEN c;
        FETCH NEXT FROM c INTO @db;
        WHILE @@FETCH_STATUS = 0 AND @tlog_errors < 2   /* feature disabled -> stop probing after 2 errors */
        BEGIN
            /* first time for this database: load the whole RDS retention window (for the retention grid) */
            /* Full RDS retention window on first contact and once a day (marks which files RDS still has);
               otherwise only the last 2 days. */
            SET @since = CASE WHEN @full_scan = 1 OR NOT EXISTS (SELECT 1 FROM mon.TlogBackup WHERE database_name = @db)
                              THEN '20000101' ELSE DATEADD(DAY, -2, SYSUTCDATETIME()) END;
            BEGIN TRY
                INSERT #Tlog
                EXEC sys.sp_executesql N'
                    SELECT db_name, db_id, family_guid, rds_backup_seq_id, backup_file_epoch,
                           backup_file_time_utc, starting_lsn, ending_lsn, is_log_chain_broken,
                           file_size_bytes, [Error]
                    FROM msdb.dbo.rds_fn_list_tlog_backup_metadata(@p_db)
                    WHERE backup_file_time_utc >= @p_since;',
                    N'@p_db sysname, @p_since datetime', @p_db = @db, @p_since = @since;
            END TRY
            BEGIN CATCH
                SET @tlog_errors += 1;
            END CATCH;
            FETCH NEXT FROM c INTO @db;
        END;
        CLOSE c;
        DEALLOCATE c;

        INSERT mon.TlogBackup(database_name, rds_backup_seq_id, backup_file_time_utc, starting_lsn,
                              ending_lsn, is_log_chain_broken, file_size_bytes, last_seen_utc)
        SELECT m.db_name, m.rds_backup_seq_id, m.backup_file_time_utc, m.starting_lsn, m.ending_lsn,
               m.is_log_chain_broken, m.file_size_bytes, @now
        FROM #Tlog AS m
        WHERE m.rds_backup_seq_id IS NOT NULL AND m.backup_file_time_utc IS NOT NULL
          AND NOT EXISTS (SELECT 1 FROM mon.TlogBackup AS t
                          WHERE t.database_name = m.db_name AND t.rds_backup_seq_id = m.rds_backup_seq_id);

        /* Files RDS still lists = still on storage. */
        UPDATE t SET t.last_seen_utc = @now
        FROM mon.TlogBackup AS t
        JOIN #Tlog AS m ON m.db_name = t.database_name AND m.rds_backup_seq_id = t.rds_backup_seq_id;

        IF @full_scan = 1   /* once a day, whatever the outcome (a failing DB must not force a full scan every cycle) */
            EXEC mon.usp_SetComponentStatus 'TLOG_FULL_SCAN', 1, NULL;

        /* 3. Candidate evidence from every source, normalized to UTC. */
        CREATE TABLE #Cand
        (
            database_name sysname COLLATE DATABASE_DEFAULT, backup_type char(1), finish_utc datetime2(0), duration_s int NULL,
            size_bytes bigint NULL, source_name varchar(20), location nvarchar(1000) NULL, chain_broken bit NULL
        );

        ;WITH B AS
        (
            SELECT b.database_name, b.type, b.backup_start_date, b.backup_finish_date,
                   COALESCE(b.compressed_backup_size, b.backup_size) AS size_bytes, b.media_set_id,
                   ROW_NUMBER() OVER (PARTITION BY b.database_name, b.type ORDER BY b.backup_finish_date DESC) AS rn
            FROM msdb.dbo.backupset AS b
            WHERE b.type IN ('D', 'I', 'L')
              AND b.backup_finish_date >= DATEADD(DAY, -400, GETDATE())   /* [5.5] sargable on msdb backupset date index; no full-history scan */
              AND EXISTS (SELECT 1 FROM mon.DatabasePolicy AS p WHERE p.database_name = b.database_name)
        )
        INSERT #Cand
        SELECT B.database_name, B.type, mon.fn_ServerToUtc(B.backup_finish_date),
               DATEDIFF(SECOND, B.backup_start_date, B.backup_finish_date), B.size_bytes, 'MSDB',
               LEFT(mf.physical_device_name, 1000), NULL
        FROM B
        OUTER APPLY (SELECT TOP (1) f.physical_device_name
                     FROM msdb.dbo.backupmediafamily AS f
                     WHERE f.media_set_id = B.media_set_id
                     ORDER BY f.family_sequence_number) AS mf
        WHERE B.rn = 1;

        INSERT #Cand
        SELECT r.database_name, CASE WHEN r.task_type = N'BACKUP_DB' THEN 'D' ELSE 'I' END,
               r.last_updated_utc, r.duration_minutes * 60, NULL, 'RDS_TASK', LEFT(r.s3_object_arn, 1000), NULL
        FROM mon.RdsTask AS r
        WHERE r.lifecycle = N'SUCCESS'
          AND r.task_type IN (N'BACKUP_DB', N'BACKUP_DB_DIFFERENTIAL')
          AND r.last_updated_utc IS NOT NULL
          AND r.database_name IS NOT NULL;

        INSERT #Cand
        /* [5.5] latest file per database: one index seek each (was ROW_NUMBER over the whole table) */
        SELECT p.database_name, 'L', t.backup_file_time_utc, NULL, t.file_size_bytes, 'RDS_TLOG', NULL, t.is_log_chain_broken
        FROM mon.DatabasePolicy AS p
        CROSS APPLY (SELECT TOP (1) x.backup_file_time_utc, x.file_size_bytes, x.is_log_chain_broken
                     FROM mon.TlogBackup AS x
                     WHERE x.database_name = p.database_name
                     ORDER BY x.backup_file_time_utc DESC) AS t;

        INSERT #Cand
        SELECT s.database_name, 'L', s.dmv_log_backup_utc, NULL, NULL, 'DMV_LOG_STATS', NULL, NULL
        FROM mon.DatabaseStatus AS s
        WHERE s.is_present = 1 AND s.dmv_log_backup_utc IS NOT NULL AND s.recovery_model = N'FULL';

        ;WITH L AS
        (
            SELECT c.*, ROW_NUMBER() OVER (PARTITION BY c.database_name, c.backup_type
                                           ORDER BY c.finish_utc DESC, c.source_name) AS rn
            FROM #Cand AS c
        )
        SELECT * INTO #Latest FROM L WHERE rn = 1;

        MERGE mon.BackupStatus AS t
        USING
        (
            SELECT p.database_name,
                   f.finish_utc AS full_finish_utc, f.duration_s AS full_duration_s, f.size_bytes AS full_size_bytes,
                   f.source_name AS full_source, f.location AS full_location,
                   i.finish_utc AS diff_finish_utc, i.duration_s AS diff_duration_s, i.size_bytes AS diff_size_bytes,
                   i.source_name AS diff_source,
                   l.finish_utc AS log_finish_utc, l.size_bytes AS log_size_bytes, l.source_name AS log_source,
                   (SELECT MAX(CONVERT(tinyint, t.is_log_chain_broken)) FROM mon.TlogBackup AS t
                    WHERE t.database_name = p.database_name
                      AND t.backup_file_time_utc >= DATEADD(HOUR, -24, @now)) AS chain_broken
            FROM mon.DatabasePolicy AS p
            LEFT JOIN #Latest AS f ON f.database_name = p.database_name AND f.backup_type = 'D'
            LEFT JOIN #Latest AS i ON i.database_name = p.database_name AND i.backup_type = 'I'
            LEFT JOIN #Latest AS l ON l.database_name = p.database_name AND l.backup_type = 'L'
        ) AS s
        ON t.database_name = s.database_name
        WHEN MATCHED THEN UPDATE SET
            collected_utc = @now, full_finish_utc = s.full_finish_utc, full_duration_s = s.full_duration_s,
            full_size_bytes = s.full_size_bytes, full_source = s.full_source, full_location = s.full_location,
            diff_finish_utc = s.diff_finish_utc, diff_duration_s = s.diff_duration_s,
            diff_size_bytes = s.diff_size_bytes, diff_source = s.diff_source,
            log_finish_utc = s.log_finish_utc, log_size_bytes = s.log_size_bytes, log_source = s.log_source,
            log_chain_broken = s.chain_broken, note = @note
        WHEN NOT MATCHED THEN INSERT
            (database_name, collected_utc, full_finish_utc, full_duration_s, full_size_bytes, full_source,
             full_location, diff_finish_utc, diff_duration_s, diff_size_bytes, diff_source, log_finish_utc,
             log_size_bytes, log_source, log_chain_broken, note)
        VALUES
            (s.database_name, @now, s.full_finish_utc, s.full_duration_s, s.full_size_bytes, s.full_source,
             s.full_location, s.diff_finish_utc, s.diff_duration_s, s.diff_size_bytes, s.diff_source,
             s.log_finish_utc, s.log_size_bytes, s.log_source, s.chain_broken, @note)
        WHEN NOT MATCHED BY SOURCE THEN DELETE;

        IF @task_error = 0
            EXEC mon.usp_SetComponentStatus 'BACKUPS', 1, @started;
        ELSE
            EXEC mon.usp_SetComponentStatus 'BACKUPS', 0, @started, 50003, @note;
    END TRY
    BEGIN CATCH
        DECLARE @en int = ERROR_NUMBER(), @em nvarchar(2000) = ERROR_MESSAGE();
        EXEC mon.usp_SetComponentStatus 'BACKUPS', 0, @started, @en, @em;
    END CATCH;
END;
GO

/* ---------------------------------------------------------------------------
   SQL Agent: every job outcome (for SLA + duration baselines, and to outlive
   the small msdb history limit) and every failed/cancelled job run with the
   step that actually failed.
   --------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE mon.usp_CollectAgent
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT OFF;
    SET LOCK_TIMEOUT 5000;
    SET DEADLOCK_PRIORITY LOW;

    DECLARE @started datetime2(3) = SYSUTCDATETIME();
    BEGIN TRY
        DECLARE @since_int int = CONVERT(int, CONVERT(char(8), DATEADD(DAY, -35, GETDATE()), 112));

        INSERT mon.AgentJobRun(job_id, instance_id, job_name, run_status, run_start_utc, duration_s, message)
        SELECT h.job_id, h.instance_id, j.name, h.run_status,
               mon.fn_ServerToUtc(DATETIMEFROMPARTS(h.run_date / 10000, (h.run_date / 100) % 100, h.run_date % 100,
                                                    h.run_time / 10000, (h.run_time / 100) % 100, h.run_time % 100, 0)),
               (h.run_duration / 10000) * 3600 + ((h.run_duration / 100) % 100) * 60 + h.run_duration % 100,
               LEFT(mon.fn_CleanAgentMessage(h.message), 4000)
        FROM msdb.dbo.sysjobhistory AS h
        JOIN msdb.dbo.sysjobs AS j ON j.job_id = h.job_id
        WHERE h.step_id = 0
          AND h.run_date >= @since_int
          AND NOT EXISTS (SELECT 1 FROM mon.AgentJobRun AS x WHERE x.job_id = h.job_id AND x.instance_id = h.instance_id);

        INSERT mon.AgentFailure(job_id, instance_id, job_name, run_status, run_start_utc, duration_s,
                                failed_step_id, failed_step_name, message)
        SELECT r.job_id, r.instance_id, r.job_name, r.run_status, r.run_start_utc, r.duration_s,
               st.step_id, st.step_name, COALESCE(st.message, r.message)
        FROM mon.AgentJobRun AS r
        OUTER APPLY
        (
            /* The failing step of this execution: last failed step row before the outcome row. */
            SELECT TOP (1) s.step_id, s.step_name, LEFT(mon.fn_CleanAgentMessage(s.message), 4000) AS message
            FROM msdb.dbo.sysjobhistory AS s
            WHERE s.job_id = r.job_id AND s.step_id > 0 AND s.run_status = 0
              AND s.instance_id < r.instance_id
              AND s.instance_id > ISNULL((SELECT MAX(p.instance_id)
                                          FROM msdb.dbo.sysjobhistory AS p
                                          WHERE p.job_id = r.job_id AND p.step_id = 0
                                            AND p.instance_id < r.instance_id), 0)
            ORDER BY s.instance_id DESC
        ) AS st
        WHERE r.run_status IN (0, 3)
          AND r.run_start_utc >= DATEADD(DAY, -7, SYSUTCDATETIME())
          AND NOT EXISTS (SELECT 1 FROM mon.AgentFailure AS f WHERE f.job_id = r.job_id AND f.instance_id = r.instance_id);

        EXEC mon.usp_SetComponentStatus 'AGENT', 1, @started;
    END TRY
    BEGIN CATCH
        DECLARE @en int = ERROR_NUMBER(), @em nvarchar(2000) = ERROR_MESSAGE();
        EXEC mon.usp_SetComponentStatus 'AGENT', 0, @started, @en, @em;
    END CATCH;
END;
GO

/* ---------------------------------------------------------------------------
   Events: deadlocks (system_health ring buffer), high-signal error-log entries,
   failed logins (aggregated per hour/login/client/reason).
   --------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE mon.usp_CollectEvents
    @ReadErrorLog bit = 1
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT OFF;
    SET LOCK_TIMEOUT 5000;
    SET DEADLOCK_PRIORITY LOW;

    DECLARE @started datetime2(3) = SYSUTCDATETIME();

    /* ---- Deadlocks ---- */
    BEGIN TRY
        DECLARE @rb xml;
        SELECT @rb = TRY_CAST(t.target_data AS xml)
        FROM sys.dm_xe_session_targets AS t
        JOIN sys.dm_xe_sessions AS s ON s.address = t.event_session_address
        WHERE s.name = N'system_health' AND t.target_name = N'ring_buffer';

        ;WITH D AS
        (
            SELECT TRY_CONVERT(datetime2(3), n.value('@timestamp', 'nvarchar(50)')) AS event_utc,
                   n.query('(data/value/deadlock)[1]') AS dx
            FROM @rb.nodes('/RingBufferTarget/event[@name="xml_deadlock_report"]') AS x(n)
        ), S AS
        (
            SELECT D.event_utc, D.dx,
                   HASHBYTES('SHA2_256', CONVERT(varbinary(max), CONVERT(nvarchar(max), D.dx))) AS h,
                   D.dx.value('(/deadlock/victim-list/victimProcess/@id)[1]', 'nvarchar(100)') AS victim_id,
                   D.dx.value('count(/deadlock/process-list/process)', 'int') AS pc
            FROM D
            WHERE D.event_utc IS NOT NULL AND D.dx.exist('/deadlock') = 1
        )
        INSERT mon.Deadlock(deadlock_hash, event_utc, database_name, process_count, victim_login, victim_host,
                            victim_app, victim_sql, survivor_sql, objects, deadlock_xml)
        SELECT S.h, S.event_utc,
               COALESCE(NULLIF(v.p.value('@currentdbname', 'nvarchar(128)'), N''),
                        DB_NAME(v.p.value('@currentdb', 'int'))),
               S.pc,
               v.p.value('@loginname', 'nvarchar(128)'),
               v.p.value('@hostname', 'nvarchar(128)'),
               v.p.value('@clientapp', 'nvarchar(256)'),
               LEFT(LTRIM(v.p.value('(inputbuf)[1]', 'nvarchar(max)')), 2000),
               LEFT(LTRIM(S.dx.value('(/deadlock/process-list/process[@id != sql:column("S.victim_id")]/inputbuf)[1]', 'nvarchar(max)')), 2000),
               LEFT(o.objects, 1000),
               S.dx
        FROM S
        OUTER APPLY S.dx.nodes('(/deadlock/process-list/process[@id = sql:column("S.victim_id")])[1]') AS v(p)
        OUTER APPLY
        (
            SELECT STUFF((
                SELECT DISTINCT N', ' + r.value('@objectname', 'nvarchar(256)')
                FROM S.dx.nodes('/deadlock/resource-list/*') AS rr(r)
                WHERE r.value('@objectname', 'nvarchar(256)') IS NOT NULL
                FOR XML PATH(''), TYPE).value('(./text())[1]', 'nvarchar(max)'), 1, 2, N'') AS objects
        ) AS o
        WHERE NOT EXISTS (SELECT 1 FROM mon.Deadlock AS x WHERE x.deadlock_hash = S.h);

        EXEC mon.usp_SetComponentStatus 'DEADLOCKS', 1, @started;
    END TRY
    BEGIN CATCH
        DECLARE @en1 int = ERROR_NUMBER(), @em1 nvarchar(2000) = ERROR_MESSAGE();
        EXEC mon.usp_SetComponentStatus 'DEADLOCKS', 0, @started, @en1, @em1;
    END CATCH;

    /* ---- Error log + failed logins ---- */
    IF @ReadErrorLog = 1
    BEGIN
        SET @started = SYSUTCDATETIME();
        BEGIN TRY
            DECLARE @wm datetime2(3) =
                ISNULL((SELECT watermark_utc FROM mon.ComponentStatus WHERE component_name = 'ERRORLOG'),
                       DATEADD(DAY, -1, SYSUTCDATETIME()));
            DECLARE @is_rds bit = 1;

            CREATE TABLE #EL
            (
                row_id int IDENTITY(1,1) PRIMARY KEY, log_idx tinyint NULL,
                LogDate datetime, ProcessInfo nvarchar(100) COLLATE DATABASE_DEFAULT, [Text] nvarchar(max) COLLATE DATABASE_DEFAULT
            );

            BEGIN TRY
                INSERT #EL(LogDate, ProcessInfo, [Text]) EXEC rdsadmin.dbo.rds_read_error_log @index = 0, @type = 1;
            END TRY
            BEGIN CATCH
                SET @is_rds = 0;   /* not RDS: fall back to the standard reader */
                INSERT #EL(LogDate, ProcessInfo, [Text]) EXEC sys.xp_readerrorlog 0, 1;
            END CATCH;
            UPDATE #EL SET log_idx = 0 WHERE log_idx IS NULL;

            /* Previous log only when the current one starts after our watermark (restart / recycle). */
            IF mon.fn_ServerToUtc((SELECT MIN(LogDate) FROM #EL)) > @wm
            BEGIN
                BEGIN TRY
                    IF @is_rds = 1
                        INSERT #EL(LogDate, ProcessInfo, [Text]) EXEC rdsadmin.dbo.rds_read_error_log @index = 1, @type = 1;
                    ELSE
                        INSERT #EL(LogDate, ProcessInfo, [Text]) EXEC sys.xp_readerrorlog 1, 1;
                    UPDATE #EL SET log_idx = 1 WHERE log_idx IS NULL;
                END TRY
                BEGIN CATCH
                    /* previous log may not exist on a new instance */
                END CATCH;
            END;

            ;WITH R AS
            (
                SELECT e.row_id, mon.fn_ServerToUtc(e.LogDate) AS log_utc, e.ProcessInfo, e.[Text],
                       LEAD(e.[Text]) OVER (PARTITION BY e.log_idx ORDER BY e.row_id) AS next_text,
                       LAG(e.[Text])  OVER (PARTITION BY e.log_idx ORDER BY e.row_id) AS prev_text
                FROM #EL AS e
            ), C AS
            (
                SELECT R.*,
                       CASE WHEN R.[Text] LIKE N'Error: %, Severity: %'
                            THEN TRY_CONVERT(int, SUBSTRING(R.[Text], 8, CHARINDEX(N',', R.[Text]) - 8)) END AS err_no,
                       CASE WHEN R.[Text] LIKE N'Error: %, Severity: %'
                            THEN TRY_CONVERT(int, REPLACE(SUBSTRING(R.[Text], CHARINDEX(N'Severity: ', R.[Text]) + 10, 2), N',', N'')) END AS sev
                FROM R
                WHERE R.log_utc > DATEADD(MINUTE, -10, @wm)
            ), K AS
            (
                SELECT C.*,
                       CASE
                           WHEN C.err_no IN (17806, 17830, 17832, 17835, 17836, 18456) THEN NULL   /* scanners / logins */
                           WHEN C.err_no IN (605, 701, 802, 823, 824, 825, 829, 832, 845, 1105, 3041, 3313, 3314,
                                             3414, 3624, 9001, 9002, 17883, 17884, 17888, 18204, 18210) THEN 'CRITICAL'
                           WHEN C.err_no IN (833, 1204, 5144, 5145, 17890) THEN 'WARNING'
                           WHEN C.sev >= 20 THEN 'CRITICAL'
                           WHEN C.err_no IS NULL AND ISNULL(C.prev_text, N'') NOT LIKE N'Error: %, Severity: %'
                                AND (C.[Text] LIKE N'%SQL Server Assertion%' OR C.[Text] LIKE N'%Stack Signature%'
                                     OR C.[Text] LIKE N'%non-yielding%' OR C.[Text] LIKE N'%deadlocked schedulers%'
                                     OR C.[Text] LIKE N'%stack dump%') THEN 'CRITICAL'
                           WHEN C.err_no IS NULL AND ISNULL(C.prev_text, N'') NOT LIKE N'Error: %, Severity: %'
                                AND (C.[Text] LIKE N'%I/O requests taking longer than 15 seconds%'
                                     OR C.[Text] LIKE N'FlushCache: cleaned up%'
                                     OR C.[Text] LIKE N'%significant part of sql server process memory has been paged out%') THEN 'WARNING'
                       END AS sev_level
                FROM C
            ), H AS
            (
                SELECT K.log_utc, K.ProcessInfo, K.err_no, K.sev_level,
                       LEFT(CASE WHEN K.err_no IS NOT NULL
                                 THEN CONCAT(K.next_text, N'  [', K.[Text], N']')
                                 ELSE K.[Text] END, 4000) AS message
                FROM K
                WHERE K.sev_level IS NOT NULL
            )
            INSERT mon.ErrorLogEvent(event_hash, log_utc, process_info, error_number, severity, message)
            SELECT DISTINCT
                   HASHBYTES('SHA2_256', CONVERT(varbinary(max), CONCAT(CONVERT(nvarchar(23), H.log_utc, 121), N'|',
                             H.ProcessInfo, N'|', H.message))),
                   H.log_utc, H.ProcessInfo, H.err_no, H.sev_level, H.message
            FROM H
            WHERE NOT EXISTS (SELECT 1 FROM mon.ErrorLogEvent AS x
                              WHERE x.event_hash = HASHBYTES('SHA2_256', CONVERT(varbinary(max),
                                    CONCAT(CONVERT(nvarchar(23), H.log_utc, 121), N'|', H.ProcessInfo, N'|', H.message))));

            /* [5.12.2] DDL source ERRORLOG: database option changes ("Setting database option X to Y for database 'Z'.") */
            IF OBJECT_ID(N'mon.usp_SaveDdlEvents', N'P') IS NOT NULL
               AND ISNULL(NULLIF(mon.fn_Setting('ddl_sources'), N''), N'AUTO') <> N'OFF'
               AND (ISNULL(NULLIF(mon.fn_Setting('ddl_sources'), N''), N'AUTO') = N'AUTO'
                    OR CHARINDEX(N'ERRORLOG', UPPER(mon.fn_Setting('ddl_sources'))) > 0)
            BEGIN
                BEGIN TRY
                    CREATE TABLE #DdlNew (event_utc datetime2(3), action varchar(10), object_type nvarchar(60), database_name sysname NULL,
                                          object_name nvarchar(256) NULL, login_name nvarchar(256) NULL, host_name nvarchar(256) NULL,
                                          app_name nvarchar(256) NULL, sql_text nvarchar(max) NULL, source varchar(10), prio int, window_s int);
                    INSERT #DdlNew
                    SELECT mon.fn_ServerToUtc(e.LogDate), 'ALTER', N'DATABASE', x.db, x.db, NULL, NULL, NULL,
                           CONCAT(e.[Text], N'  (', e.ProcessInfo, N', error log)'), 'ERRORLOG', 5, 120
                    FROM #EL AS e
                    CROSS APPLY (SELECT CHARINDEX(N'for database ''', e.[Text]) AS p) AS q
                    CROSS APPLY (SELECT SUBSTRING(e.[Text], q.p + 14,
                                                  LEN(e.[Text]) - q.p - 14 - CASE WHEN RIGHT(e.[Text], 2) = N'''.' THEN 1 ELSE 0 END) AS db) AS x
                    WHERE e.[Text] LIKE N'Setting database option % for database %'
                      AND q.p > 0
                      AND mon.fn_ServerToUtc(e.LogDate) > DATEADD(MINUTE, -10, @wm);
                    EXEC mon.usp_SaveDdlEvents;
                    DROP TABLE #DdlNew;
                END TRY
                BEGIN CATCH
                    IF OBJECT_ID(N'tempdb..#DdlNew') IS NOT NULL DROP TABLE #DdlNew;
                END CATCH;
            END;

            /* Failed logins newer than the watermark, aggregated per hour. */
            ;WITH L AS
            (
                SELECT mon.fn_ServerToUtc(e.LogDate) AS log_utc, e.[Text] AS t
                FROM #EL AS e
                WHERE e.[Text] LIKE N'Login failed for user %'
                  AND mon.fn_ServerToUtc(e.LogDate) > @wm
            ), P AS
            (
                SELECT L.log_utc, L.t,
                       CHARINDEX(N'''', L.t) AS q1,
                       CHARINDEX(N'''', L.t, CHARINDEX(N'''', L.t) + 1) AS q2,
                       CHARINDEX(N'Reason: ', L.t) AS r1,
                       CHARINDEX(N'[CLIENT: ', L.t) AS c1
                FROM L
            ), V AS
            (
                SELECT CONVERT(datetime2(0), DATEADD(HOUR, DATEDIFF(HOUR, CONVERT(datetime2(0), '19000101'), P.log_utc),
                               CONVERT(datetime2(0), '19000101'))) AS hour_utc,
                       LEFT(CASE WHEN P.q1 > 0 AND P.q2 > P.q1 THEN SUBSTRING(P.t, P.q1 + 1, P.q2 - P.q1 - 1) ELSE N'?' END, 128) AS login_name,
                       LEFT(CASE WHEN P.c1 > 0 THEN REPLACE(SUBSTRING(P.t, P.c1 + 9, 64), N']', N'') ELSE N'?' END, 64) AS client_address,
                       LEFT(CASE WHEN P.r1 > 0
                                 THEN LTRIM(RTRIM(SUBSTRING(P.t, P.r1 + 8,
                                          CASE WHEN P.c1 > P.r1 THEN P.c1 - P.r1 - 8 ELSE 400 END)))
                                 ELSE N'(no reason)' END, 200) AS reason
                FROM P
            )
            MERGE mon.LoginFailure AS t
            USING (SELECT hour_utc, login_name, LTRIM(RTRIM(client_address)) AS client_address, reason, COUNT(*) AS n
                   FROM V GROUP BY hour_utc, login_name, LTRIM(RTRIM(client_address)), reason) AS s
            ON t.hour_utc = s.hour_utc AND t.login_name = s.login_name
               AND t.client_address = s.client_address AND t.reason = s.reason
            WHEN MATCHED THEN UPDATE SET failures = t.failures + s.n
            WHEN NOT MATCHED THEN INSERT (hour_utc, login_name, client_address, reason, failures)
                                  VALUES (s.hour_utc, s.login_name, s.client_address, s.reason, s.n);

            DECLARE @new_wm datetime2(3) = mon.fn_ServerToUtc((SELECT MAX(LogDate) FROM #EL));
            EXEC mon.usp_SetComponentStatus 'ERRORLOG', 1, @started;
            UPDATE mon.ComponentStatus
               SET watermark_utc = CASE WHEN @new_wm > ISNULL(watermark_utc, '19000101') THEN @new_wm ELSE watermark_utc END
             WHERE component_name = 'ERRORLOG';
        END TRY
        BEGIN CATCH
            DECLARE @en2 int = ERROR_NUMBER(), @em2 nvarchar(2000) = ERROR_MESSAGE();
            EXEC mon.usp_SetComponentStatus 'ERRORLOG', 0, @started, @en2, @em2;
        END CATCH;
    END;
END;
GO

/* ---------------------------------------------------------------------------
   Performance & capacity: CPU (ring buffer), counters, tempdb, storage, and
   hourly cumulative snapshots of wait stats and file I/O stats.
   --------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE mon.usp_CollectPerf
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT OFF;
    SET LOCK_TIMEOUT 5000;
    SET DEADLOCK_PRIORITY LOW;

    DECLARE @started datetime2(3) = SYSUTCDATETIME(),
            @now datetime2(0) = SYSUTCDATETIME(),
            @errors nvarchar(2000) = NULL;

    /* CPU history: one record per minute kept by SQLOS for ~4 hours. */
    BEGIN TRY
        DECLARE @ms_ticks bigint = (SELECT ms_ticks FROM sys.dm_os_sys_info);
        DECLARE @last_cpu datetime2(0) = ISNULL((SELECT MAX(sample_utc) FROM mon.CpuSample), '19000101');

        ;WITH RB AS
        (
            SELECT r.[timestamp] AS ts, CONVERT(xml, r.record) AS rec
            FROM sys.dm_os_ring_buffers AS r
            WHERE r.ring_buffer_type = N'RING_BUFFER_SCHEDULER_MONITOR'
              AND r.record LIKE N'%<SystemHealth>%'
              AND @ms_ticks - r.[timestamp] < 2000000000
        ), V AS
        (
            SELECT CONVERT(datetime2(0), DATEADD(MILLISECOND, -CONVERT(int, @ms_ticks - RB.ts), SYSUTCDATETIME())) AS sample_utc,
                   RB.rec.value('(./Record/SchedulerMonitorEvent/SystemHealth/ProcessUtilization)[1]', 'int') AS sql_cpu,
                   RB.rec.value('(./Record/SchedulerMonitorEvent/SystemHealth/SystemIdle)[1]', 'int') AS idle
            FROM RB
        )
        INSERT mon.CpuSample(sample_utc, sql_cpu_pct, other_cpu_pct)
        SELECT V.sample_utc, V.sql_cpu,
               CASE WHEN 100 - ISNULL(V.idle, 100) - V.sql_cpu < 0 THEN 0 ELSE 100 - ISNULL(V.idle, 100) - V.sql_cpu END
        FROM V
        WHERE V.sample_utc > DATEADD(SECOND, 30, @last_cpu)
          AND V.sql_cpu BETWEEN 0 AND 100;
    END TRY
    BEGIN CATCH
        SET @errors = CONCAT(@errors, N' CPU: ', ERROR_MESSAGE());
    END CATCH;

    /* Counters + tempdb. */
    BEGIN TRY
        INSERT mon.PerfSample(sample_utc, ple_sec, memory_grants_pending, batch_requests_total, user_connections,
                              target_mem_mb, total_mem_mb, tempdb_size_mb, tempdb_used_mb, tempdb_version_store_mb,
                              tempdb_user_obj_mb, tempdb_internal_obj_mb, sqlserver_start_utc)
        SELECT @now, pc.ple, pc.grants, pc.batch, pc.conns, pc.target_kb / 1024, pc.total_kb / 1024,
               tf.size_mb, tf.used_mb, tf.vs_mb, tf.uo_mb, tf.io_mb,
               (SELECT mon.fn_ServerToUtc(sqlserver_start_time) FROM sys.dm_os_sys_info)
        FROM
        (
            SELECT MAX(CASE WHEN RTRIM(counter_name) = N'Page life expectancy' AND object_name LIKE N'%Buffer Manager%' THEN cntr_value END) AS ple,
                   MAX(CASE WHEN RTRIM(counter_name) = N'Memory Grants Pending' THEN cntr_value END) AS grants,
                   MAX(CASE WHEN RTRIM(counter_name) = N'Batch Requests/sec' THEN cntr_value END) AS batch,
                   MAX(CASE WHEN RTRIM(counter_name) = N'User Connections' THEN cntr_value END) AS conns,
                   MAX(CASE WHEN RTRIM(counter_name) = N'Target Server Memory (KB)' THEN cntr_value END) AS target_kb,
                   MAX(CASE WHEN RTRIM(counter_name) = N'Total Server Memory (KB)' THEN cntr_value END) AS total_kb
            FROM sys.dm_os_performance_counters
            WHERE counter_name IN (N'Page life expectancy', N'Memory Grants Pending', N'Batch Requests/sec',
                                   N'User Connections', N'Target Server Memory (KB)', N'Total Server Memory (KB)')
        ) AS pc
        CROSS JOIN
        (
            SELECT SUM(total_page_count) / 128.0 AS size_mb,
                   SUM(total_page_count - unallocated_extent_page_count) / 128.0 AS used_mb,
                   SUM(version_store_reserved_page_count) / 128.0 AS vs_mb,
                   SUM(user_object_reserved_page_count) / 128.0 AS uo_mb,
                   SUM(internal_object_reserved_page_count) / 128.0 AS io_mb
            FROM tempdb.sys.dm_db_file_space_usage
        ) AS tf
        WHERE NOT EXISTS (SELECT 1 FROM mon.PerfSample WHERE sample_utc = @now);
    END TRY
    BEGIN CATCH
        SET @errors = CONCAT(@errors, N' Counters: ', ERROR_MESSAGE());
    END CATCH;

    /* SQL-visible storage (CloudWatch FreeStorageSpace stays authoritative on RDS). */
    BEGIN TRY
        INSERT mon.StorageSample(sample_utc, volume_mount_point, total_bytes, available_bytes)
        SELECT @now, COALESCE(NULLIF(v.volume_mount_point, N''), N'(RDS volume)'),
               MAX(v.total_bytes), MIN(v.available_bytes)
        FROM sys.master_files AS f
        CROSS APPLY sys.dm_os_volume_stats(f.database_id, f.file_id) AS v
        GROUP BY COALESCE(NULLIF(v.volume_mount_point, N''), N'(RDS volume)')
        HAVING NOT EXISTS (SELECT 1 FROM mon.StorageSample AS x WHERE x.sample_utc = @now);
    END TRY
    BEGIN CATCH
        SET @errors = CONCAT(@errors, N' Storage: ', ERROR_MESSAGE());
    END CATCH;

    /* [5.10] I/O counters every collect cycle for the sustained-pressure check (IOLAT); kept 3 hours. */
    BEGIN TRY
        INSERT mon.FileStatsRecent(sample_utc, database_id, file_id, num_reads, io_stall_read_ms, num_writes, io_stall_write_ms)
        SELECT @now, vfs.database_id, vfs.file_id, vfs.num_of_reads, vfs.io_stall_read_ms, vfs.num_of_writes, vfs.io_stall_write_ms
        FROM sys.dm_io_virtual_file_stats(NULL, NULL) AS vfs
        WHERE NOT EXISTS (SELECT 1 FROM mon.FileStatsRecent AS x WHERE x.sample_utc = @now);
        DELETE FROM mon.FileStatsRecent WHERE sample_utc < DATEADD(HOUR, -3, @now);
    END TRY
    BEGIN CATCH
        SET @errors = CONCAT(@errors, N' File stats: ', ERROR_MESSAGE());
    END CATCH;

    /* Hourly cumulative snapshots; deltas are computed at report / evaluation time. */
    IF NOT EXISTS (SELECT 1 FROM mon.WaitStatsSnapshot WHERE snapshot_utc > DATEADD(MINUTE, -55, @now))
    BEGIN
        BEGIN TRY
            INSERT mon.WaitStatsSnapshot(snapshot_utc, wait_type, waiting_tasks, wait_ms, signal_ms)
            SELECT @now, w.wait_type, w.waiting_tasks_count, w.wait_time_ms, w.signal_wait_time_ms
            FROM sys.dm_os_wait_stats AS w
            WHERE w.waiting_tasks_count > 0
              AND w.wait_type NOT LIKE N'SLEEP[_]%'
              AND w.wait_type NOT LIKE N'PREEMPTIVE[_]HADR%'
              AND NOT EXISTS (SELECT 1 FROM mon.WaitTypeIgnore AS i WHERE i.wait_type = w.wait_type);

            INSERT mon.FileStatsSnapshot(snapshot_utc, database_id, file_id, database_name, logical_name, type_desc,
                                         num_reads, io_stall_read_ms, num_writes, io_stall_write_ms, bytes_read, bytes_written)
            SELECT @now, vfs.database_id, vfs.file_id, DB_NAME(vfs.database_id), mf.name, mf.type_desc,
                   vfs.num_of_reads, vfs.io_stall_read_ms, vfs.num_of_writes, vfs.io_stall_write_ms,
                   vfs.num_of_bytes_read, vfs.num_of_bytes_written
            FROM sys.dm_io_virtual_file_stats(NULL, NULL) AS vfs
            LEFT JOIN sys.master_files AS mf ON mf.database_id = vfs.database_id AND mf.file_id = vfs.file_id;
        END TRY
        BEGIN CATCH
            SET @errors = CONCAT(@errors, N' Hourly snapshots: ', ERROR_MESSAGE());
        END CATCH;
    END;

    IF @errors IS NULL
        EXEC mon.usp_SetComponentStatus 'PERF', 1, @started;
    ELSE
        EXEC mon.usp_SetComponentStatus 'PERF', 0, @started, 50002, @errors;
END;
GO

/* ---------------------------------------------------------------------------
   BLOCKING SAMPLER  (called every sample_interval_seconds by the engine)
   Builds blocking trees from one consistent DMV snapshot, keeps one episode
   per head-blocker connection (session_id + login_time), and stores the
   chain details of every sample for forensics.
   --------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE mon.usp_CaptureBlocking
    @OpenEpisodes int = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT OFF;
    SET LOCK_TIMEOUT 2000;
    SET DEADLOCK_PRIORITY LOW;
    SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

    DECLARE @started datetime2(3) = SYSUTCDATETIME(),
            @now datetime2(0) = SYSUTCDATETIME(),
            @min_ms bigint = ISNULL(mon.fn_SettingInt('blocking_capture_min_seconds'), 15) * 1000,
            @max_rows int = ISNULL(mon.fn_SettingInt('blocking_max_sample_rows'), 200);

    BEGIN TRY
        /* Fast path: nothing blocked -> just close open episodes. */
        /* dm_os_waiting_tasks (not dm_exec_requests) so blocked PARALLEL queries are seen too:
           their request row shows CXPACKET/CXCONSUMER while a worker task waits on the lock. */
        IF NOT EXISTS (SELECT 1 FROM sys.dm_os_waiting_tasks
                       WHERE blocking_session_id > 0 AND blocking_session_id <> session_id)
        BEGIN
            UPDATE mon.BlockingEpisode SET is_open = 0, ended_utc = last_seen_utc WHERE is_open = 1;
            SET @OpenEpisodes = 0;
            EXEC mon.usp_SetComponentStatus 'BLOCKING', 1, @started;
            RETURN;
        END;

        /* One consistent snapshot of all requests, one row per session (MARS can return several). */
        ;WITH R AS
        (
            SELECT r.session_id, r.blocking_session_id, r.wait_type, CONVERT(bigint, r.wait_time) AS wait_ms,
                   r.wait_resource, r.database_id, r.command, r.status, r.start_time,
                   r.sql_handle, r.statement_start_offset, r.statement_end_offset,
                   ROW_NUMBER() OVER (PARTITION BY r.session_id
                                      ORDER BY CASE WHEN r.blocking_session_id > 0 THEN 0 ELSE 1 END, r.wait_time DESC) AS rn
            FROM sys.dm_exec_requests AS r
            WHERE r.session_id <> @@SPID
        )
        SELECT session_id, blocking_session_id, wait_type, wait_ms, wait_resource, database_id, command, status,
               start_time, sql_handle, statement_start_offset, statement_end_offset
        INTO #Req
        FROM R WHERE rn = 1;

        /* Blocked edges from waiting tasks: one blocker per session (longest wait), self-waits excluded. */
        ;WITH W AS
        (
            SELECT wt.session_id, wt.blocking_session_id, CONVERT(bigint, wt.wait_duration_ms) AS wait_ms,
                   ROW_NUMBER() OVER (PARTITION BY wt.session_id ORDER BY wt.wait_duration_ms DESC) AS rn
            FROM sys.dm_os_waiting_tasks AS wt
            WHERE wt.session_id > 0
              AND wt.blocking_session_id > 0
              AND wt.blocking_session_id <> wt.session_id
              AND wt.session_id <> @@SPID
        )
        SELECT session_id, blocking_session_id, wait_ms
        INTO #Edge
        FROM W WHERE rn = 1;

        ;WITH Heads AS
        (
            SELECT DISTINCT e.blocking_session_id AS head
            FROM #Edge AS e
            WHERE NOT EXISTS (SELECT 1 FROM #Edge AS x WHERE x.session_id = e.blocking_session_id)
        ), Tree AS
        (
            SELECT h.head, e.session_id, e.blocking_session_id, e.wait_ms, CONVERT(int, 1) AS lvl
            FROM Heads AS h JOIN #Edge AS e ON e.blocking_session_id = h.head
            UNION ALL
            SELECT t.head, e.session_id, e.blocking_session_id, e.wait_ms, t.lvl + 1
            FROM Tree AS t JOIN #Edge AS e ON e.blocking_session_id = t.session_id
            WHERE t.lvl < 50
        )
        SELECT head, session_id, blocking_session_id, wait_ms, lvl
        INTO #Tree
        FROM Tree
        OPTION (MAXRECURSION 60);

        /* Qualifying heads: something in the tree has waited at least the capture threshold. */
        SELECT t.head,
               COUNT(*) AS blocked_count,
               MAX(t.wait_ms) AS max_wait_ms,
               /* start = longest DIRECT wait on this head (a new head must not inherit an older chain's age) */
               DATEADD(SECOND, -CONVERT(int, ISNULL(MAX(CASE WHEN t.lvl = 1 THEN t.wait_ms END), MAX(t.wait_ms)) / 1000), @now) AS blocked_since_utc
        INTO #Head
        FROM #Tree AS t
        GROUP BY t.head
        HAVING MAX(t.wait_ms) >= @min_ms;

        /* Head details (session may be sleeping with an open transaction: no request row). */
        SELECT h.head, h.blocked_count, h.max_wait_ms, h.blocked_since_utc,
               s.login_time, s.status AS head_status, s.login_name, s.host_name, s.program_name,
               DB_NAME(s.database_id) AS head_database, s.open_transaction_count,
               hr.command AS head_command, hr.wait_type AS head_wait_type,
               LEFT(COALESCE(
                    CASE WHEN hr.sql_handle IS NOT NULL THEN
                        SUBSTRING(ht.text, hr.statement_start_offset / 2 + 1,
                                  (CASE hr.statement_end_offset WHEN -1 THEN DATALENGTH(ht.text)
                                        ELSE hr.statement_end_offset END - hr.statement_start_offset) / 2 + 1) END,
                    ct.text), 4000) AS head_sql,
               LEFT(ib.event_info, 4000) AS head_input_buffer,
               tr.tran_begin_utc,
               w.top_wait_type, w.top_wait_resource, w.blocked_sql, w.dbs
        INTO #HeadInfo
        FROM #Head AS h
        JOIN sys.dm_exec_sessions AS s ON s.session_id = h.head
        LEFT JOIN #Req AS hr ON hr.session_id = h.head
        OUTER APPLY sys.dm_exec_sql_text(hr.sql_handle) AS ht
        LEFT JOIN sys.dm_exec_connections AS c ON c.session_id = h.head AND c.parent_connection_id IS NULL
        OUTER APPLY sys.dm_exec_sql_text(c.most_recent_sql_handle) AS ct
        OUTER APPLY sys.dm_exec_input_buffer(h.head, NULL) AS ib
        OUTER APPLY
        (
            SELECT mon.fn_ServerToUtc(MIN(at.transaction_begin_time)) AS tran_begin_utc
            FROM sys.dm_tran_session_transactions AS st
            JOIN sys.dm_tran_active_transactions AS at ON at.transaction_id = st.transaction_id
            WHERE st.session_id = h.head
        ) AS tr
        OUTER APPLY
        (
            SELECT TOP (1) q.wait_type AS top_wait_type, q.wait_resource AS top_wait_resource,
                   LEFT(SUBSTRING(qt.text, q.statement_start_offset / 2 + 1,
                                  (CASE q.statement_end_offset WHEN -1 THEN DATALENGTH(qt.text)
                                        ELSE q.statement_end_offset END - q.statement_start_offset) / 2 + 1), 2000) AS blocked_sql,
                   STUFF((SELECT DISTINCT N', ' + DB_NAME(q2.database_id)
                          FROM #Tree AS t2 JOIN #Req AS q2 ON q2.session_id = t2.session_id
                          WHERE t2.head = h.head
                          FOR XML PATH(''), TYPE).value('(./text())[1]', 'nvarchar(1000)'), 1, 2, N'') AS dbs
            FROM #Tree AS t
            JOIN #Req AS q ON q.session_id = t.session_id
            OUTER APPLY sys.dm_exec_sql_text(q.sql_handle) AS qt
            WHERE t.head = h.head
            ORDER BY t.wait_ms DESC
        ) AS w;

        /* Episode upsert: same head connection = same episode. */
        UPDATE e
           SET e.last_seen_utc        = @now,
               e.sample_count         = e.sample_count + 1,
               e.blocked_since_utc    = CASE WHEN i.blocked_since_utc < e.blocked_since_utc THEN i.blocked_since_utc ELSE e.blocked_since_utc END,
               e.max_blocked_count    = CASE WHEN i.blocked_count > e.max_blocked_count THEN i.blocked_count ELSE e.max_blocked_count END,
               e.max_wait_ms          = CASE WHEN i.max_wait_ms > e.max_wait_ms THEN i.max_wait_ms ELSE e.max_wait_ms END,
               e.head_status          = i.head_status,
               e.head_database        = i.head_database,
               e.head_open_tran_count = i.open_transaction_count,
               e.head_tran_begin_utc  = COALESCE(i.tran_begin_utc, e.head_tran_begin_utc),
               e.head_command         = i.head_command,
               e.head_wait_type       = i.head_wait_type,
               e.head_sql             = COALESCE(i.head_sql, e.head_sql),
               e.head_input_buffer    = COALESCE(i.head_input_buffer, e.head_input_buffer),
               e.top_wait_type        = COALESCE(i.top_wait_type, e.top_wait_type),
               e.top_wait_resource    = COALESCE(i.top_wait_resource, e.top_wait_resource),
               e.blocked_sql_sample   = COALESCE(e.blocked_sql_sample, i.blocked_sql),
               e.databases_affected   = COALESCE(i.dbs, e.databases_affected)
        FROM mon.BlockingEpisode AS e
        JOIN #HeadInfo AS i ON i.head = e.head_session_id AND i.login_time = e.head_login_time
        WHERE e.is_open = 1;

        INSERT mon.BlockingEpisode
            (head_session_id, head_login_time, blocked_since_utc, first_sample_utc, last_seen_utc, is_open,
             sample_count, max_blocked_count, max_wait_ms, head_status, head_login, head_host, head_program,
             head_database, head_open_tran_count, head_tran_begin_utc, head_command, head_wait_type, head_sql,
             head_input_buffer, top_wait_type, top_wait_resource, blocked_sql_sample, databases_affected)
        SELECT i.head, i.login_time, i.blocked_since_utc, @now, @now, 1,
               1, i.blocked_count, i.max_wait_ms, i.head_status, i.login_name, i.host_name, i.program_name,
               i.head_database, i.open_transaction_count, i.tran_begin_utc, i.head_command, i.head_wait_type, i.head_sql,
               i.head_input_buffer, i.top_wait_type, i.top_wait_resource, i.blocked_sql, i.dbs
        FROM #HeadInfo AS i
        WHERE i.login_time IS NOT NULL
          AND NOT EXISTS (SELECT 1 FROM mon.BlockingEpisode AS e
                          WHERE e.is_open = 1 AND e.head_session_id = i.head AND e.head_login_time = i.login_time);

        /* Close episodes whose head is no longer blocking anybody long enough. */
        UPDATE e SET e.is_open = 0, e.ended_utc = e.last_seen_utc
        FROM mon.BlockingEpisode AS e
        WHERE e.is_open = 1
          AND NOT EXISTS (SELECT 1 FROM #HeadInfo AS i
                          WHERE i.head = e.head_session_id AND i.login_time = e.head_login_time);

        /* Chain details for forensics. */
        INSERT mon.BlockingSample(sample_utc, episode_id, session_id, blocking_session_id, chain_level, wait_type,
                                  wait_ms, wait_resource, database_name, login_name, host_name, program_name, statement_text)
        SELECT TOP (@max_rows) @now, e.episode_id, t.session_id, t.blocking_session_id, t.lvl, q.wait_type, t.wait_ms,
               q.wait_resource, DB_NAME(q.database_id), s.login_name, s.host_name, s.program_name,
               LEFT(SUBSTRING(qt.text, q.statement_start_offset / 2 + 1,
                              (CASE q.statement_end_offset WHEN -1 THEN DATALENGTH(qt.text)
                                    ELSE q.statement_end_offset END - q.statement_start_offset) / 2 + 1), 2000)
        FROM #Tree AS t
        JOIN #HeadInfo AS i ON i.head = t.head
        JOIN mon.BlockingEpisode AS e ON e.is_open = 1 AND e.head_session_id = i.head AND e.head_login_time = i.login_time
        JOIN #Req AS q ON q.session_id = t.session_id
        LEFT JOIN sys.dm_exec_sessions AS s ON s.session_id = t.session_id
        OUTER APPLY sys.dm_exec_sql_text(q.sql_handle) AS qt
        WHERE NOT EXISTS (SELECT 1 FROM mon.BlockingSample AS b WHERE b.sample_utc = @now AND b.session_id = t.session_id)
        ORDER BY t.wait_ms DESC;

        SET @OpenEpisodes = (SELECT COUNT(*) FROM mon.BlockingEpisode WHERE is_open = 1);
        EXEC mon.usp_SetComponentStatus 'BLOCKING', 1, @started;
    END TRY
    BEGIN CATCH
        DECLARE @en int = ERROR_NUMBER(), @em nvarchar(2000) = ERROR_MESSAGE();
        EXEC mon.usp_SetComponentStatus 'BLOCKING', 0, @started, @en, @em;
        SET @OpenEpisodes = NULL;
    END CATCH;
END;
GO

/* ---------------------------------------------------------------------------
   What an Ola CommandLog error actually means:
     CORRUPTION - DBCC CHECK* COMPLETED and REPORTED consistency/allocation errors
                  (the check worked - the database is damaged)
     SKIPPED    - command could not run: lock timeout (1222) / deadlock victim (1205)
     FAILED     - anything else (backup failed, CHECKDB could not run, ...)
     OK         - ErrorNumber 0
   --------------------------------------------------------------------------- */
CREATE OR ALTER FUNCTION mon.fn_OlaOutcome(@command_type nvarchar(60), @error_number int)
RETURNS varchar(12)
AS
BEGIN
    RETURN CASE
        WHEN ISNULL(@error_number, 0) = 0 THEN 'OK'
        WHEN @command_type LIKE N'DBCC[_]CHECK%'
             AND (@error_number BETWEEN 2500 AND 2599 OR @error_number BETWEEN 7900 AND 7999
                  OR @error_number BETWEEN 8900 AND 8999 OR @error_number IN (823, 824, 825, 5250))
            THEN 'CORRUPTION'
        WHEN @error_number IN (1222, 1205) THEN 'SKIPPED'
        ELSE 'FAILED' END;
END;
GO

/* ---------------------------------------------------------------------------
   OLA HALLENGREN COMMANDLOG COLLECTOR   [rev 5.2]
   Finds dbo.CommandLog (setting ola_commandlog_database, or auto-discovery in every
   online database + master), imports new rows incrementally and re-reads rows that
   were still running (EndTime NULL) so their outcome is captured.
   Parses BACKUP commands: backup type (FULL/DIFF/LOG), target file and number of files.
   --------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE mon.usp_CollectOlaCommandLog
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT OFF;
    SET LOCK_TIMEOUT 5000;
    SET DEADLOCK_PRIORITY LOW;
    SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;   /* never block Ola while it writes its log */

    DECLARE @started datetime2(3) = SYSUTCDATETIME(), @now datetime2(0) = SYSUTCDATETIME(),
            @cfg sysname = NULLIF(LTRIM(RTRIM(mon.fn_Setting('ola_commandlog_database'))), N''),
            @init_days int = ISNULL(mon.fn_SettingInt('ola_initial_load_days'), 35),
            @db sysname, @from_id bigint, @sql nvarchar(max), @errors nvarchar(2000) = NULL;

    BEGIN TRY
        /* ---- discovery (hourly, or immediately when configured explicitly) ---- */
        IF @cfg IS NOT NULL
        BEGIN
            IF NOT EXISTS (SELECT 1 FROM mon.OlaSource WHERE database_name = @cfg)
                INSERT mon.OlaSource(database_name) VALUES (@cfg);
            UPDATE mon.OlaSource SET is_active = CASE WHEN database_name = @cfg THEN 1 ELSE 0 END;
        END
        ELSE
            UPDATE mon.OlaSource SET is_active = 0
            WHERE database_name NOT IN (SELECT name FROM sys.databases WHERE state_desc = N'ONLINE');

        IF @cfg IS NULL AND NOT EXISTS (SELECT 1 FROM mon.ComponentStatus WHERE component_name = 'OLA_DISCOVERY'
                            AND last_success_utc > DATEADD(HOUR, -1, SYSUTCDATETIME()))
        BEGIN
            DECLARE d CURSOR LOCAL FAST_FORWARD FOR
                SELECT name FROM sys.databases
                WHERE state_desc = N'ONLINE' AND (database_id > 4 OR name = N'master')
                  AND name NOT IN (N'rdsadmin', N'tempdb', N'model') AND source_database_id IS NULL;
            OPEN d;
            FETCH NEXT FROM d INTO @db;
            WHILE @@FETCH_STATUS = 0
            BEGIN
                IF OBJECT_ID(QUOTENAME(@db) + N'.dbo.CommandLog', N'U') IS NOT NULL
                   AND COL_LENGTH(QUOTENAME(@db) + N'.dbo.CommandLog', N'CommandType') IS NOT NULL
                BEGIN
                    IF NOT EXISTS (SELECT 1 FROM mon.OlaSource WHERE database_name = @db)
                        INSERT mon.OlaSource(database_name) VALUES (@db);
                    ELSE
                        UPDATE mon.OlaSource SET is_active = 1 WHERE database_name = @db;
                END
                ELSE
                    UPDATE mon.OlaSource SET is_active = 0 WHERE database_name = @db;
                FETCH NEXT FROM d INTO @db;
            END;
            CLOSE d;
            DEALLOCATE d;
            EXEC mon.usp_SetComponentStatus 'OLA_DISCOVERY', 1, NULL;
        END;

        /* ---- incremental import ---- */
        CREATE TABLE #C
        (
            ola_id bigint PRIMARY KEY, database_name sysname COLLATE DATABASE_DEFAULT NULL,
            command_type nvarchar(60) COLLATE DATABASE_DEFAULT, object_name nvarchar(300) COLLATE DATABASE_DEFAULT NULL,
            index_name sysname COLLATE DATABASE_DEFAULT NULL, statistics_name sysname COLLATE DATABASE_DEFAULT NULL,
            command nvarchar(max) COLLATE DATABASE_DEFAULT NULL, start_time datetime2(3), end_time datetime2(3) NULL,
            error_number int NULL, error_message nvarchar(2000) COLLATE DATABASE_DEFAULT NULL
        );

        DECLARE s CURSOR LOCAL FAST_FORWARD FOR SELECT database_name FROM mon.OlaSource WHERE is_active = 1;
        OPEN s;
        FETCH NEXT FROM s INTO @db;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            BEGIN TRY
                TRUNCATE TABLE #C;
                /* restart point: oldest still-running command of the last 2 days, else the high-water mark */
                SET @from_id = ISNULL((SELECT MIN(ola_id) - 1 FROM mon.OlaCommand
                                       WHERE source_db = @db AND end_utc IS NULL
                                         AND start_utc > DATEADD(DAY, -2, @now)),
                                      (SELECT last_id FROM mon.OlaSource WHERE database_name = @db));

                SET @sql = N'
                    SELECT c.ID, c.DatabaseName, c.CommandType,
                           CASE WHEN c.ObjectName IS NOT NULL THEN CONCAT(c.SchemaName, N''.'', c.ObjectName) END,
                           c.IndexName, c.StatisticsName, c.Command, c.StartTime, c.EndTime, c.ErrorNumber,
                           LEFT(c.ErrorMessage, 2000)
                    FROM ' + QUOTENAME(@db) + N'.dbo.CommandLog AS c
                    WHERE c.ID > @from_id
                      AND c.StartTime >= DATEADD(DAY, -@init_days, GETDATE());';
                INSERT #C EXEC sys.sp_executesql @sql, N'@from_id bigint, @init_days int', @from_id = @from_id, @init_days = @init_days;

                ;WITH P AS
                (
                    SELECT c.*,
                           UPPER(REPLACE(REPLACE(REPLACE(c.command, NCHAR(13), N' '), NCHAR(10), N' '), NCHAR(9), N' ')) AS u
                    FROM #C AS c
                ), Q AS
                (
                    SELECT P.*,
                           CASE WHEN P.command_type LIKE N'BACKUP[_]LOG%' OR P.u LIKE N'%BACKUP LOG%' THEN 'LOG'
                                WHEN P.command_type LIKE N'BACKUP%' AND P.u LIKE N'%DIFFERENTIAL%' THEN 'DIFF'
                                WHEN P.command_type LIKE N'BACKUP%' THEN 'FULL' END AS btype,
                           CHARINDEX(N'DISK = N''', P.u) AS p_disk,
                           CHARINDEX(N'URL = N''', P.u) AS p_url,
                           (LEN(P.u) - LEN(REPLACE(P.u, N'DISK = N''', N''))) / 9
                         + (LEN(P.u) - LEN(REPLACE(P.u, N'URL = N''', N''))) / 8 AS n_files
                    FROM P
                )
                MERGE mon.OlaCommand AS t
                USING
                (
                    SELECT Q.ola_id, Q.database_name, Q.command_type, Q.object_name, Q.index_name, Q.statistics_name,
                           LEFT(Q.command, 4000) AS command,
                           CASE WHEN Q.command_type LIKE N'BACKUP%' THEN Q.btype END AS backup_type,
                           CASE WHEN Q.command_type LIKE N'BACKUP%' AND (Q.p_disk > 0 OR Q.p_url > 0) THEN
                                LEFT(SUBSTRING(Q.command,
                                               CASE WHEN Q.p_disk > 0 THEN Q.p_disk + 9 ELSE Q.p_url + 8 END,
                                               ISNULL(NULLIF(CHARINDEX(N'''', Q.command,
                                                   CASE WHEN Q.p_disk > 0 THEN Q.p_disk + 9 ELSE Q.p_url + 8 END), 0), LEN(Q.command) + 1)
                                               - CASE WHEN Q.p_disk > 0 THEN Q.p_disk + 9 ELSE Q.p_url + 8 END), 1000) END AS backup_file,
                           CASE WHEN Q.command_type LIKE N'BACKUP%' THEN NULLIF(Q.n_files, 0) END AS file_count,
                           CONVERT(datetime2(0), mon.fn_ServerToUtc(Q.start_time)) AS start_utc,
                           CONVERT(datetime2(0), mon.fn_ServerToUtc(Q.end_time)) AS end_utc,
                           DATEDIFF(SECOND, Q.start_time, Q.end_time) AS duration_s,
                           Q.error_number, Q.error_message
                    FROM Q
                ) AS x
                ON t.source_db = @db AND t.ola_id = x.ola_id
                WHEN MATCHED AND (t.end_utc IS NULL OR ISNULL(t.error_number, -1) <> ISNULL(x.error_number, -1)) THEN UPDATE SET
                    end_utc = x.end_utc, duration_s = x.duration_s, error_number = x.error_number,
                    error_message = x.error_message, collected_utc = @now
                WHEN NOT MATCHED THEN INSERT
                    (source_db, ola_id, database_name, command_type, object_name, index_name, statistics_name, command,
                     backup_type, backup_file, file_count, start_utc, end_utc, duration_s, error_number, error_message)
                VALUES
                    (@db, x.ola_id, x.database_name, x.command_type, x.object_name, x.index_name, x.statistics_name, x.command,
                     x.backup_type, x.backup_file, x.file_count, x.start_utc, x.end_utc, x.duration_s, x.error_number, x.error_message);

                UPDATE mon.OlaSource
                   SET last_id = CASE WHEN (SELECT MAX(ola_id) FROM #C) > last_id THEN (SELECT MAX(ola_id) FROM #C) ELSE last_id END,
                       last_read_utc = @now
                 WHERE database_name = @db;
            END TRY
            BEGIN CATCH
                SET @errors = LEFT(CONCAT(@errors, N' ', @db, N': ', ERROR_MESSAGE()), 2000);
            END CATCH;
            FETCH NEXT FROM s INTO @db;
        END;
        CLOSE s;
        DEALLOCATE s;

        IF @errors IS NULL
            EXEC mon.usp_SetComponentStatus 'OLA_COMMANDLOG', 1, @started;
        ELSE
            EXEC mon.usp_SetComponentStatus 'OLA_COMMANDLOG', 0, @started, 50004, @errors;
    END TRY
    BEGIN CATCH
        DECLARE @en int = ERROR_NUMBER(), @em nvarchar(2000) = ERROR_MESSAGE();
        EXEC mon.usp_SetComponentStatus 'OLA_COMMANDLOG', 0, @started, @en, @em;
    END CATCH;
END;
GO

/* Ola maintenance overview for SSMS. */
CREATE OR ALTER PROCEDURE mon.usp_ShowOlaLog
    @Hours    int = 24,
    @Database sysname = N'%'
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @since datetime2(0) = DATEADD(HOUR, -@Hours, SYSUTCDATETIME()),
            @tz nvarchar(100) = ISNULL(mon.fn_Setting('display_time_zone'), N'Eastern Standard Time');

    /* 1. Summary per command type */
    SELECT o.command_type AS [Command type], COUNT(*) AS [Commands],
           SUM(CASE WHEN mon.fn_OlaOutcome(o.command_type, o.error_number) = 'CORRUPTION' THEN 1 ELSE 0 END) AS [Corruption found],
           SUM(CASE WHEN mon.fn_OlaOutcome(o.command_type, o.error_number) = 'FAILED' THEN 1 ELSE 0 END) AS [Failed],
           SUM(CASE WHEN mon.fn_OlaOutcome(o.command_type, o.error_number) = 'SKIPPED' THEN 1 ELSE 0 END) AS [Skipped (lock)],
           SUM(CASE WHEN o.end_utc IS NULL THEN 1 ELSE 0 END) AS [Running / unfinished],
           mon.fn_Duration(SUM(CONVERT(bigint, o.duration_s))) AS [Total time],
           mon.fn_Duration(MAX(o.duration_s)) AS [Longest],
           COUNT(DISTINCT o.database_name) AS [Databases],
           SUM(ISNULL(o.file_count, 0)) AS [Backup files],
           mon.fn_UtcToLocal(MAX(o.start_utc), @tz) AS [Last start (local)]
    FROM mon.OlaCommand AS o
    WHERE o.start_utc >= @since AND ISNULL(o.database_name, N'') LIKE @Database
    GROUP BY o.command_type
    ORDER BY [Corruption found] DESC, [Failed] DESC, o.command_type;

    /* 2. Failures */
    SELECT mon.fn_UtcToLocal(o.start_utc, @tz) AS [Start (local)], mon.fn_OlaOutcome(o.command_type, o.error_number) AS [Outcome],
           o.database_name AS [Database], o.command_type AS [Type],
           o.object_name AS [Object], o.index_name AS [Index], o.error_number AS [Error], o.error_message AS [Message],
           o.command AS [Command], o.source_db AS [CommandLog in]
    FROM mon.OlaCommand AS o
    WHERE o.start_utc >= @since AND ISNULL(o.error_number, 0) <> 0 AND ISNULL(o.database_name, N'') LIKE @Database
    ORDER BY o.start_utc DESC;

    /* 3. Last successful CHECKDB / FULL / DIFF / LOG per database according to Ola */
    SELECT o.database_name AS [Database],
           mon.fn_UtcToLocal(MAX(CASE WHEN o.command_type = N'DBCC_CHECKDB' THEN o.end_utc END), @tz) AS [Last CHECKDB ok],
           mon.fn_Duration(MAX(CASE WHEN o.command_type = N'DBCC_CHECKDB' THEN o.duration_s END)) AS [Longest CHECKDB],
           mon.fn_UtcToLocal(MAX(CASE WHEN o.backup_type = 'FULL' THEN o.end_utc END), @tz) AS [Last FULL ok],
           mon.fn_UtcToLocal(MAX(CASE WHEN o.backup_type = 'DIFF' THEN o.end_utc END), @tz) AS [Last DIFF ok],
           mon.fn_UtcToLocal(MAX(CASE WHEN o.backup_type = 'LOG'  THEN o.end_utc END), @tz) AS [Last LOG ok],
           SUM(CASE WHEN o.command_type IN (N'ALTER_INDEX') THEN 1 ELSE 0 END) AS [Index ops],
           SUM(CASE WHEN o.command_type IN (N'UPDATE_STATISTICS') THEN 1 ELSE 0 END) AS [Stats updates]
    FROM mon.OlaCommand AS o
    WHERE ISNULL(o.error_number, 0) = 0 AND o.end_utc IS NOT NULL AND o.database_name LIKE @Database
    GROUP BY o.database_name
    ORDER BY o.database_name;

    /* 4. Where the CommandLog was found */
    SELECT database_name AS [CommandLog database], is_active AS [Active], last_id AS [Last ID read],
           mon.fn_UtcToLocal(last_read_utc, @tz) AS [Last read (local)]
    FROM mon.OlaSource;
END;
GO
/* =============================================================================
   SECTION 7c  -  TEMPDB USAGE / VERSION STORE / RCSI BEFORE-AFTER TRACKING   [rev 5.8]

   Why: READ COMMITTED SNAPSHOT (RCSI) moves row versions into the tempdb version
   store. This module measures tempdb before and after the switch so the effect is
   a number, not an impression.

   Every collect_interval_minutes (5 min) mon.usp_CollectTempdb stores:
     mon.TempdbSample            one row per sample: tempdb size / used / free, user objects,
                                 internal objects, version store, mixed extents, data file
                                 count + skew, tempdb log, version-store transactions (count,
                                 longest, who), sessions using tempdb, top session, RCSI / SI
                                 database counts, cumulative tempdb I/O (deltas at report time).
     mon.TempdbFileSample        per tempdb file: size, used, max size, growth setting.
     mon.TempdbVersionStoreDb    version store reserved per database (sys.dm_tran_version_store_space_usage)
                                 + active snapshot transactions per database.
     mon.TempdbVersionGenerator  top objects generating row versions (sys.dm_tran_top_version_generators,
                                 resolved to schema.table / index).
     mon.TempdbTopConsumer       top sessions by tempdb allocation (session + running tasks) with
                                 login / host / program / database / statement text.
     mon.TempdbGrowthEvent       tempdb autogrowth events from the default trace (scanned every
                                 tempdb_growth_scan_minutes).
     mon.RcsiCutover             when RCSI was switched ON / OFF per database (auto-detected; or
                                 EXEC mon.usp_SetRcsiCutover for the real date).
     mon.TempdbDaily             one row per local day (min / avg / p95 / max of the samples), kept
                                 retention_tempdb_daily_days (default 400) - the before/after and
                                 7-day baseline source. Raw samples are kept retention_tempdb_days (30).

   Checks (mon.ServerCheck, switchable):
     TEMPDB_VS      version store >= tempdb_vs_warn_pct / tempdb_vs_crit_pct of tempdb size (TEMPDBVS:SIZE),
                    a transaction has held the version store longer than vs_tran_warn_minutes /
                    vs_tran_crit_minutes (TEMPDBVS:TRAN).
     TEMPDB_GROWTH  tempdb autogrew >= tempdb_growth_warn_per_hour times in the last hour.
     RCSI           RCSI switched ON / OFF for a database (event; the cutover is recorded).

   Email: daily "tempdb check", only when something needs attention (06c_tempdb_report.sql, rev 5.10).
   ============================================================================= */
USE [OPS];
GO

INSERT mon.Setting(setting_name, setting_value, value_type, category, description)
SELECT v.n, v.v, v.t, v.c, v.d
FROM (VALUES
    ('tempdb_collect_enabled',       N'1',    'bit',  'tempdb', N'Master switch for the tempdb / version store / RCSI collector (every collect_interval_minutes).'),
    ('tempdb_top_consumers',         N'10',   'int',  'tempdb', N'Sessions stored per sample, by tempdb allocation (user + internal objects, session + running tasks).'),
    ('tempdb_top_min_mb',            N'50',   'int',  'tempdb', N'A session is stored as a top consumer only when it holds at least this many MB of tempdb.'),
    ('tempdb_top_generators',        N'10',   'int',  'tempdb', N'Objects stored per sample from sys.dm_tran_top_version_generators (row-version producers).'),
    ('tempdb_generators_max_vs_mb',  N'1024', 'int',  'tempdb', N'[5.13.2] Rank objects with sys.dm_tran_top_version_generators only while the whole version store is at most this many MB. The DMV reads and sorts EVERY row version (a 20 GB version store = minutes of CPU, millions of reads and a big sort in tempdb); above the limit only the cheap per-database size is stored. 0 = never rank objects.'),
    ('tempdb_generators_every_minutes', N'60', 'int', 'tempdb', N'[5.13.2] Rank version generators at most this often (the per-database version store size is still collected every cycle).'),
    ('tempdb_generators_max_seconds', N'30',  'int',  'tempdb', N'[5.13.2] If ranking took longer than this, it is paused for 24 hours automatically (tempdb_generators_paused_until).'),
    ('tempdb_generators_paused_until', N'',   'text', 'tempdb', N'[5.13.2] Set automatically (UTC) after a slow ranking; empty = not paused. Clear it to rank again now.'),
    ('tempdb_capture_sql',           N'1',    'bit',  'tempdb', N'1 = store the running statement (max 2000 chars) of every top consumer; 0 = login / host / program / database only.'),
    ('tempdb_growth_scan_minutes',   N'15',   'int',  'tempdb', N'How often the default trace is scanned for tempdb autogrowth events.'),
    ('tempdb_vs_warn_pct',           N'50',   'int',  'tempdb', N'Version store >= this % of tempdb allocated size -> WARNING (check TEMPDB_VS).'),
    ('tempdb_vs_crit_pct',           N'75',   'int',  'tempdb', N'Version store >= this % of tempdb allocated size -> CRITICAL.'),
    ('vs_tran_warn_minutes',         N'30',   'int',  'tempdb', N'A transaction holding the version store (sys.dm_tran_active_snapshot_database_transactions) longer than this -> WARNING.'),
    ('vs_tran_crit_minutes',         N'120',  'int',  'tempdb', N'... longer than this -> CRITICAL (the version store cannot be cleaned up behind it).'),
    ('tempdb_growth_warn_per_hour',  N'10',   'int',  'tempdb', N'tempdb autogrowth events in the last hour that raise a WARNING (check TEMPDB_GROWTH).'),
    ('rcsi_compare_days',            N'7',    'int',  'tempdb', N'Days before an RCSI cutover kept for comparison in usp_ShowTempdb (not used by the email since 5.10).'),
    ('tempdb_report_enabled',        N'1',    'bit',  'email',  N'1 = the daily "tempdb check" email is on (see tempdb_report_mode). 0 = never.'),
    ('tempdb_report_mode',           N'issues', 'text', 'email', N'[5.10] issues = send the daily tempdb email only when yesterday had something that needs attention (default); always = every day.'),
    ('tempdb_latency_warn_ms',       N'20',   'int',  'tempdb', N'[5.10] tempdb read or write latency (daily average, ms per I/O) at/above this is reported as slow tempdb storage.'),
    ('tempdb_session_warn_pct',      N'50',   'int',  'tempdb', N'[5.10] One session using at least this % of the tempdb size is reported in the daily tempdb email.'),
    ('tempdb_report_hours_local',    N'8',    'text', 'email',  N'Local hours (comma list, 0-23) when the daily tempdb check runs (mail only if tempdb_report_mode finds something).'),
    ('tempdb_report_weekdays',       N'1,2,3,4,5,6,7', 'text', 'email', N'ISO weekdays of the daily tempdb check (1 = Monday ... 7 = Sunday).'),
    ('tempdb_report_recipients',     N'',     'text', 'email',  N'Recipients of the daily tempdb email. Empty = report_recipients.'),
    ('retention_tempdb_days',        N'30',   'int',  'issues', N'Days kept for raw tempdb samples (TempdbSample, TempdbFileSample, TempdbVersionStoreDb, TempdbVersionGenerator, TempdbTopConsumer).'),
    ('retention_tempdb_daily_days',  N'400',  'int',  'issues', N'Days kept for the daily tempdb aggregates (TempdbDaily) and autogrowth events.')
) AS v(n, v, t, c, d)
WHERE NOT EXISTS (SELECT 1 FROM mon.Setting AS s WHERE s.setting_name = v.n);
GO

/* [5.10] new wording for the simplified daily tempdb email */
UPDATE mon.Setting SET description = N'1 = the daily "tempdb check" email is on (see tempdb_report_mode). 0 = never.' WHERE setting_name = 'tempdb_report_enabled';
UPDATE mon.Setting SET description = N'Local hours (comma list, 0-23) when the daily tempdb check runs (mail only if tempdb_report_mode finds something).' WHERE setting_name = 'tempdb_report_hours_local';
UPDATE mon.Setting SET description = N'ISO weekdays of the daily tempdb check (1 = Monday ... 7 = Sunday).' WHERE setting_name = 'tempdb_report_weekdays';
UPDATE mon.Setting SET description = N'Recipients of the daily tempdb email. Empty = report_recipients.' WHERE setting_name = 'tempdb_report_recipients';
UPDATE mon.Setting SET description = N'Days before an RCSI cutover kept for comparison in usp_ShowTempdb (not used by the email since 5.10).' WHERE setting_name = 'rcsi_compare_days';
GO

MERGE mon.CheckCatalog AS t
USING (VALUES
    ('TEMPDB_VS',     'SERVER', CONVERT(sysname, NULL), N'TEMPDBVS:%',   N'tempdb version store',  302,
     N'Version store size vs tempdb size, and transactions holding the version store too long (RCSI / snapshot isolation).',
     N'tempdb_vs_warn_pct / tempdb_vs_crit_pct / vs_tran_warn_minutes / vs_tran_crit_minutes'),
    ('TEMPDB_GROWTH', 'SERVER', CONVERT(sysname, NULL), N'TEMPDBGROWTH', N'tempdb autogrowth',     304,
     N'tempdb data / log file autogrowth events per hour (default trace).', N'tempdb_growth_warn_per_hour'),
    ('RCSI',          'SERVER', CONVERT(sysname, NULL), N'RCSI:%',       N'RCSI switched',         306,
     N'READ COMMITTED SNAPSHOT switched ON or OFF for a database (the cutover is recorded in mon.RcsiCutover for the before/after report).', NULL)
) AS s(check_code, scope, column_name, key_pattern, display_name, sort_order, description, threshold_info)
ON t.check_code = s.check_code
WHEN MATCHED THEN UPDATE SET scope = s.scope, key_pattern = s.key_pattern, display_name = s.display_name,
     sort_order = s.sort_order, description = s.description, threshold_info = s.threshold_info
WHEN NOT MATCHED THEN INSERT (check_code, scope, column_name, key_pattern, display_name, description, threshold_info, sort_order)
     VALUES (s.check_code, s.scope, s.column_name, s.key_pattern, s.display_name, s.description, s.threshold_info, s.sort_order);

INSERT mon.ServerCheck(check_code, display_name)
SELECT c.check_code, c.display_name FROM mon.CheckCatalog AS c
WHERE c.scope = 'SERVER' AND NOT EXISTS (SELECT 1 FROM mon.ServerCheck AS s WHERE s.check_code = c.check_code);
GO

IF OBJECT_ID(N'mon.TempdbSample', N'U') IS NULL
BEGIN
    CREATE TABLE mon.TempdbSample
    (
        sample_utc              datetime2(0)  NOT NULL CONSTRAINT PK_mon_TempdbSample PRIMARY KEY,
        size_mb                 decimal(19,2) NULL,     /* allocated size of the data files */
        used_mb                 decimal(19,2) NULL,
        free_mb                 decimal(19,2) NULL,
        user_obj_mb             decimal(19,2) NULL,     /* temp tables, table variables */
        internal_obj_mb         decimal(19,2) NULL,     /* sorts, hashes, spools, cursors */
        version_store_mb        decimal(19,2) NULL,     /* row versions (RCSI / SI / triggers / MARS / online index) */
        mixed_extent_mb         decimal(19,2) NULL,
        data_file_count         int           NULL,
        data_file_min_mb        decimal(19,2) NULL,
        data_file_max_mb        decimal(19,2) NULL,
        log_size_mb             decimal(19,2) NULL,
        log_used_pct            decimal(9,2)  NULL,
        vs_db_count             int           NULL,     /* databases with version store reserved */
        vs_active_tran          int           NULL,     /* active snapshot / versioning transactions */
        vs_longest_tran_s       int           NULL,
        vs_longest_session_id   int           NULL,
        vs_longest_login        sysname       NULL,
        vs_longest_database     sysname       NULL,
        vs_longest_program      nvarchar(128) NULL,
        sessions_using_tempdb   int           NULL,     /* sessions holding >= 1 MB */
        top_session_mb          decimal(19,2) NULL,
        top_session_id          int           NULL,
        rcsi_db_count           int           NULL,
        si_db_count             int           NULL,
        io_reads                bigint        NULL,     /* cumulative since SQL start: all tempdb files */
        io_writes               bigint        NULL,
        io_bytes_read           bigint        NULL,
        io_bytes_written        bigint        NULL,
        io_stall_read_ms        bigint        NULL,
        io_stall_write_ms       bigint        NULL,
        collection_error        nvarchar(1000) NULL
    );
END;
GO

IF OBJECT_ID(N'mon.TempdbFileSample', N'U') IS NULL
BEGIN
    CREATE TABLE mon.TempdbFileSample
    (
        sample_utc    datetime2(0)  NOT NULL,
        file_id       int           NOT NULL,
        logical_name  sysname       NULL,
        type_desc     nvarchar(60)  NULL,
        size_mb       decimal(19,2) NULL,
        used_mb       decimal(19,2) NULL,
        max_size_mb   decimal(19,2) NULL,     /* -1 = unlimited */
        growth_desc   nvarchar(40)  NULL,
        CONSTRAINT PK_mon_TempdbFileSample PRIMARY KEY (sample_utc, file_id)
    );
END;
GO

IF OBJECT_ID(N'mon.TempdbVersionStoreDb', N'U') IS NULL
BEGIN
    CREATE TABLE mon.TempdbVersionStoreDb
    (
        sample_utc       datetime2(0)  NOT NULL,
        database_name    sysname       NOT NULL,
        database_id      int           NULL,
        reserved_mb      decimal(19,2) NULL,
        active_tran      int           NULL,
        longest_tran_s   int           NULL,
        is_rcsi_on       bit           NULL,
        is_si_on         bit           NULL,
        CONSTRAINT PK_mon_TempdbVersionStoreDb PRIMARY KEY (sample_utc, database_name)
    );
END;
GO

IF OBJECT_ID(N'mon.TempdbVersionGenerator', N'U') IS NULL
BEGIN
    CREATE TABLE mon.TempdbVersionGenerator
    (
        sample_utc     datetime2(0)  NOT NULL,
        database_name  sysname       NOT NULL,
        rowset_id      bigint        NOT NULL,
        object_name    nvarchar(300) NULL,
        index_name     sysname       NULL,
        version_mb     decimal(19,2) NULL,
        CONSTRAINT PK_mon_TempdbVersionGenerator PRIMARY KEY (sample_utc, database_name, rowset_id)
    );
END;
GO

IF OBJECT_ID(N'mon.TempdbTopConsumer', N'U') IS NULL
BEGIN
    CREATE TABLE mon.TempdbTopConsumer
    (
        sample_utc        datetime2(0)  NOT NULL,
        session_id        int           NOT NULL,
        login_name        sysname       NULL,
        host_name         nvarchar(128) NULL,
        program_name      nvarchar(128) NULL,
        database_name     sysname       NULL,
        status            nvarchar(30)  NULL,
        user_obj_mb       decimal(19,2) NULL,
        internal_obj_mb   decimal(19,2) NULL,
        total_mb          decimal(19,2) NULL,
        request_elapsed_s int           NULL,
        wait_type         nvarchar(60)  NULL,
        query_hash        binary(8)     NULL,
        sql_text          nvarchar(2000) NULL,
        CONSTRAINT PK_mon_TempdbTopConsumer PRIMARY KEY (sample_utc, session_id)
    );
END;
GO

IF OBJECT_ID(N'mon.TempdbGrowthEvent', N'U') IS NULL
BEGIN
    CREATE TABLE mon.TempdbGrowthEvent
    (
        event_utc     datetime2(3)  NOT NULL,
        file_name     sysname       NOT NULL,
        event_type    varchar(10)   NOT NULL,     /* DATA | LOG */
        growth_mb     decimal(19,2) NULL,
        duration_ms   int           NULL,
        CONSTRAINT PK_mon_TempdbGrowthEvent PRIMARY KEY (event_utc, file_name)
    );
END;
GO

IF OBJECT_ID(N'mon.RcsiCutover', N'U') IS NULL
BEGIN
    CREATE TABLE mon.RcsiCutover
    (
        database_name  sysname       NOT NULL CONSTRAINT PK_mon_RcsiCutover PRIMARY KEY,
        is_on          bit           NOT NULL,
        enabled_utc    datetime2(0)  NULL,          /* NULL = already ON when monitoring started: set it with usp_SetRcsiCutover */
        disabled_utc   datetime2(0)  NULL,
        change_utc     datetime2(0)  NULL,          /* last ON/OFF switch seen by the collector (raises the RCSI event) */
        source         varchar(10)   NOT NULL,      /* AUTO | MANUAL | INSTALL */
        note           nvarchar(400) NULL,
        modified_utc   datetime2(0)  NOT NULL CONSTRAINT DF_mon_RC_mod DEFAULT SYSUTCDATETIME(),
        modified_by    sysname       NOT NULL CONSTRAINT DF_mon_RC_by  DEFAULT ORIGINAL_LOGIN()
    );
END;
GO

IF OBJECT_ID(N'mon.TempdbDaily', N'U') IS NULL
BEGIN
    CREATE TABLE mon.TempdbDaily
    (
        report_date            date          NOT NULL CONSTRAINT PK_mon_TempdbDaily PRIMARY KEY,   /* local date (display_time_zone) */
        samples                int           NOT NULL,
        size_max_mb            decimal(19,2) NULL,
        used_min_mb            decimal(19,2) NULL,
        used_avg_mb            decimal(19,2) NULL,
        used_p95_mb            decimal(19,2) NULL,
        used_max_mb            decimal(19,2) NULL,
        user_obj_avg_mb        decimal(19,2) NULL,
        user_obj_max_mb        decimal(19,2) NULL,
        internal_obj_avg_mb    decimal(19,2) NULL,
        internal_obj_max_mb    decimal(19,2) NULL,
        vs_avg_mb              decimal(19,2) NULL,
        vs_p95_mb              decimal(19,2) NULL,
        vs_max_mb              decimal(19,2) NULL,
        vs_tran_max_s          int           NULL,
        vs_active_tran_max     int           NULL,
        sessions_max           int           NULL,
        top_session_max_mb     decimal(19,2) NULL,
        log_used_max_pct       decimal(9,2)  NULL,
        io_read_mb             bigint        NULL,     /* sum of per-sample deltas (restart-safe) */
        io_write_mb            bigint        NULL,
        io_read_ms_avg         decimal(9,2)  NULL,     /* stall per I/O over the day */
        io_write_ms_avg        decimal(9,2)  NULL,
        growth_events          int           NULL,
        rcsi_db_count_max      int           NULL,
        computed_utc           datetime2(0)  NOT NULL CONSTRAINT DF_mon_TD_comp DEFAULT SYSUTCDATETIME()
    );
END;
GO

/*
   Record (or correct) the real RCSI cutover of a database - the before/after report uses it.
     EXEC OPS.mon.usp_SetRcsiCutover @Database = N'MyDb', @EnabledLocal = '2026-10-20 22:00', @Note = N'change CHG-1234';
     EXEC OPS.mon.usp_SetRcsiCutover @Database = N'MyDb', @EnabledLocal = NULL;   -- unknown again
   @EnabledLocal is in display_time_zone (Eastern by default).
*/
CREATE OR ALTER PROCEDURE mon.usp_SetRcsiCutover
    @Database     sysname,
    @EnabledLocal datetime2(0) = NULL,
    @Note         nvarchar(400) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @tz nvarchar(100) = ISNULL(mon.fn_Setting('display_time_zone'), N'Eastern Standard Time');
    DECLARE @utc datetime2(0) = CASE WHEN @EnabledLocal IS NULL THEN NULL
                                     ELSE CONVERT(datetime2(0), (@EnabledLocal AT TIME ZONE @tz) AT TIME ZONE 'UTC') END;
    DECLARE @on bit = ISNULL((SELECT is_read_committed_snapshot_on FROM sys.databases WHERE name = @Database), 0);

    IF EXISTS (SELECT 1 FROM mon.RcsiCutover WHERE database_name = @Database)
        UPDATE mon.RcsiCutover
           SET enabled_utc = @utc, source = 'MANUAL', note = ISNULL(@Note, note), is_on = @on,
               modified_utc = SYSUTCDATETIME(), modified_by = ORIGINAL_LOGIN()
         WHERE database_name = @Database;
    ELSE
        INSERT mon.RcsiCutover(database_name, is_on, enabled_utc, source, note)
        VALUES (@Database, @on, @utc, 'MANUAL', @Note);

    SELECT database_name, is_on, mon.fn_UtcToLocal(enabled_utc, @tz) AS enabled_local, mon.fn_UtcToLocal(disabled_utc, @tz) AS disabled_local,
           source, note, modified_by, mon.fn_UtcToLocal(modified_utc, @tz) AS modified_local
    FROM mon.RcsiCutover ORDER BY database_name;
END;
GO

/* ---------------------------------------------------------------------------
   COLLECTOR  (every collect_interval_minutes, after usp_CollectPerf)
   --------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE mon.usp_CollectTempdb
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT OFF;
    SET LOCK_TIMEOUT 5000;
    SET DEADLOCK_PRIORITY LOW;

    IF ISNULL(mon.fn_SettingInt('tempdb_collect_enabled'), 1) = 0 RETURN;

    DECLARE @started datetime2(3) = SYSUTCDATETIME(),
            @now datetime2(0) = SYSUTCDATETIME(),
            @errors nvarchar(2000) = NULL,
            @sql nvarchar(max),
            @topn int = ISNULL(mon.fn_SettingInt('tempdb_top_consumers'), 10),
            @minmb int = ISNULL(mon.fn_SettingInt('tempdb_top_min_mb'), 50),
            @topgen int = ISNULL(mon.fn_SettingInt('tempdb_top_generators'), 10),
            @capture_sql bit = ISNULL(mon.fn_SettingInt('tempdb_capture_sql'), 1),
            @scan_m int = ISNULL(mon.fn_SettingInt('tempdb_growth_scan_minutes'), 15),
            @first bit = CASE WHEN EXISTS (SELECT 1 FROM mon.TempdbSample) THEN 0 ELSE 1 END;

    IF EXISTS (SELECT 1 FROM mon.TempdbSample WHERE sample_utc = @now) RETURN;

    /* ---- 1. files + space split ---- */
    CREATE TABLE #F (file_id int PRIMARY KEY, logical_name sysname, type_desc nvarchar(60), size_mb decimal(19,2),
                     used_mb decimal(19,2), max_size_mb decimal(19,2), growth_desc nvarchar(40));
    DECLARE @size decimal(19,2), @used decimal(19,2), @free decimal(19,2), @uo decimal(19,2), @io decimal(19,2),
            @vs decimal(19,2), @mx decimal(19,2), @nfiles int, @fmin decimal(19,2), @fmax decimal(19,2),
            @log_mb decimal(19,2), @log_pct decimal(9,2);
    BEGIN TRY
        INSERT #F(file_id, logical_name, type_desc, size_mb, used_mb, max_size_mb, growth_desc)
        SELECT mf.file_id, mf.name, mf.type_desc, mf.size / 128.0,
               CASE WHEN mf.type = 0 THEN (u.total_page_count - u.unallocated_extent_page_count) / 128.0 END,
               CASE WHEN mf.max_size = -1 OR mf.max_size = 268435456 THEN -1 ELSE mf.max_size / 128.0 END,
               CASE WHEN mf.is_percent_growth = 1 THEN CONCAT(mf.growth, N'%') ELSE CONCAT(mf.growth / 128, N' MB') END
        FROM sys.master_files AS mf
        LEFT JOIN tempdb.sys.dm_db_file_space_usage AS u ON u.file_id = mf.file_id
        WHERE mf.database_id = 2;

        SELECT @size = SUM(u.total_page_count) / 128.0,
               @used = SUM(u.total_page_count - u.unallocated_extent_page_count) / 128.0,
               @free = SUM(u.unallocated_extent_page_count) / 128.0,
               @uo   = SUM(u.user_object_reserved_page_count) / 128.0,
               @io   = SUM(u.internal_object_reserved_page_count) / 128.0,
               @vs   = SUM(u.version_store_reserved_page_count) / 128.0,
               @mx   = SUM(u.mixed_extent_page_count) / 128.0
        FROM tempdb.sys.dm_db_file_space_usage AS u;

        SELECT @nfiles = COUNT(*), @fmin = MIN(size_mb), @fmax = MAX(size_mb)
        FROM #F WHERE type_desc = N'ROWS';
        SELECT @log_mb = SUM(size_mb) FROM #F WHERE type_desc = N'LOG';

        INSERT mon.TempdbFileSample(sample_utc, file_id, logical_name, type_desc, size_mb, used_mb, max_size_mb, growth_desc)
        SELECT @now, file_id, logical_name, type_desc, size_mb, used_mb, max_size_mb, growth_desc FROM #F;
    END TRY
    BEGIN CATCH
        SET @errors = CONCAT(@errors, N' Space: ', ERROR_MESSAGE());
    END CATCH;

    BEGIN TRY
        SELECT @log_pct = CONVERT(decimal(9,2), used_log_space_in_percent) FROM tempdb.sys.dm_db_log_space_usage;
    END TRY
    BEGIN CATCH
        SET @log_pct = NULL;   /* optional */
    END CATCH;

    /* ---- 2. version store per database + versioning transactions ---- */
    CREATE TABLE #VS (database_id int PRIMARY KEY, reserved_mb decimal(19,2));
    CREATE TABLE #AT (session_id int, database_id int NULL, elapsed_s int);
    DECLARE @vs_db int, @vs_tran int, @vs_long int, @vs_sid int, @vs_login sysname, @vs_db_name sysname, @vs_prog nvarchar(128),
            @rcsi int, @si int;
    BEGIN TRY
        IF OBJECT_ID(N'sys.dm_tran_version_store_space_usage') IS NOT NULL
            EXEC sys.sp_executesql N'INSERT #VS(database_id, reserved_mb)
                                     SELECT database_id, reserved_space_kb / 1024.0 FROM sys.dm_tran_version_store_space_usage;';

        INSERT #AT(session_id, database_id, elapsed_s)
        SELECT a.session_id, s.database_id, a.elapsed_time_seconds
        FROM sys.dm_tran_active_snapshot_database_transactions AS a
        LEFT JOIN sys.dm_exec_sessions AS s ON s.session_id = a.session_id;

        SELECT @vs_db = COUNT(*) FROM #VS WHERE reserved_mb > 0;
        SELECT @vs_tran = COUNT(*), @vs_long = MAX(elapsed_s) FROM #AT;

        SELECT TOP (1) @vs_sid = a.session_id, @vs_login = s.login_name, @vs_db_name = DB_NAME(a.database_id), @vs_prog = s.program_name
        FROM #AT AS a LEFT JOIN sys.dm_exec_sessions AS s ON s.session_id = a.session_id
        ORDER BY a.elapsed_s DESC;

        SELECT @rcsi = SUM(CASE WHEN is_read_committed_snapshot_on = 1 THEN 1 ELSE 0 END),
               @si   = SUM(CASE WHEN snapshot_isolation_state = 1 THEN 1 ELSE 0 END)
        FROM sys.databases WHERE database_id > 4;

        INSERT mon.TempdbVersionStoreDb(sample_utc, database_name, database_id, reserved_mb, active_tran, longest_tran_s, is_rcsi_on, is_si_on)
        SELECT @now, d.name, d.database_id, ISNULL(v.reserved_mb, 0), ISNULL(t.n, 0), t.longest,
               d.is_read_committed_snapshot_on, CASE WHEN d.snapshot_isolation_state = 1 THEN 1 ELSE 0 END
        FROM sys.databases AS d
        LEFT JOIN #VS AS v ON v.database_id = d.database_id
        LEFT JOIN (SELECT database_id, COUNT(*) AS n, MAX(elapsed_s) AS longest FROM #AT GROUP BY database_id) AS t ON t.database_id = d.database_id
        WHERE ISNULL(v.reserved_mb, 0) > 0 OR ISNULL(t.n, 0) > 0;
    END TRY
    BEGIN CATCH
        SET @errors = CONCAT(@errors, N' Version store: ', ERROR_MESSAGE());
    END CATCH;

    /* ---- 3. top version generators (objects producing row versions) ----
       [5.13.2] sys.dm_tran_top_version_generators is NOT a cheap DMV: it reads every row version in tempdb and
       aggregates them (sort / hash spilling into tempdb itself). On a busy RCSI server with a multi-GB version store
       one call ran 17+ minutes with ~120 M reads and ~2 GB of tempdb. So the ranking runs only when
         - the whole version store is <= tempdb_generators_max_vs_mb (default 1 GB),
         - the last ranking is older than tempdb_generators_every_minutes (default 60), and
         - it is not paused (a ranking slower than tempdb_generators_max_seconds pauses it for 24 h).
       Otherwise the cheap per-database size (sys.dm_tran_version_store_space_usage) is stored as rowset 0. */
    BEGIN TRY
        CREATE TABLE #G (database_id int, rowset_id bigint, version_mb decimal(19,2), object_name nvarchar(300) NULL, index_name sysname NULL);
        DECLARE @gen_max_mb int = ISNULL(mon.fn_SettingInt('tempdb_generators_max_vs_mb'), 1024),
                @gen_every int = ISNULL(mon.fn_SettingInt('tempdb_generators_every_minutes'), 60),
                @gen_max_s int = ISNULL(mon.fn_SettingInt('tempdb_generators_max_seconds'), 30),
                @gen_paused datetime2(0) = TRY_CONVERT(datetime2(0), mon.fn_Setting('tempdb_generators_paused_until')),
                @gen_last datetime2(0), @gen_t0 datetime2(3), @gen_why nvarchar(200) = NULL;
        SELECT @gen_last = MAX(sample_utc) FROM mon.TempdbVersionGenerator WHERE rowset_id <> 0;
        IF @topgen <= 0 OR @gen_max_mb <= 0
            SET @gen_why = N'ranking off';
        ELSE IF ISNULL(@vs, @gen_max_mb + 1) > @gen_max_mb      /* size unknown = do not rank */
            SET @gen_why = N'version store above tempdb_generators_max_vs_mb, objects not ranked';
        ELSE IF @gen_paused > @now
            SET @gen_why = N'ranking paused after a slow run, see tempdb_generators_paused_until';
        ELSE IF @gen_last > DATEADD(MINUTE, -@gen_every, @now)
            SET @gen_why = N'';                      /* ranked recently: store the per-database size only */

        IF @gen_why IS NULL
        BEGIN TRY
            SET @gen_t0 = SYSUTCDATETIME();
            INSERT #G(database_id, rowset_id, version_mb)
            SELECT TOP (@topgen) g.database_id, g.rowset_id, g.aggregated_record_length_in_bytes / 1048576.0
            FROM sys.dm_tran_top_version_generators AS g
            ORDER BY g.aggregated_record_length_in_bytes DESC;
            IF DATEDIFF(SECOND, @gen_t0, SYSUTCDATETIME()) > @gen_max_s
                UPDATE mon.Setting SET setting_value = CONVERT(nvarchar(30), DATEADD(HOUR, 24, @now), 120)
                WHERE setting_name = 'tempdb_generators_paused_until';
        END TRY
        BEGIN CATCH
            /* [5.10] The DMV sums record lengths as int: with more than 2 GB of row versions for one object it raises
               8115 "Arithmetic overflow ... int". That is a big version store, not a broken collector: fall back to
               the per-database size (rowset 0 = whole database) and do not flag the TEMPDB collector as failing. */
            IF DATEDIFF(SECOND, @gen_t0, SYSUTCDATETIME()) > @gen_max_s
                UPDATE mon.Setting SET setting_value = CONVERT(nvarchar(30), DATEADD(HOUR, 24, @now), 120)
                WHERE setting_name = 'tempdb_generators_paused_until';
            IF ERROR_NUMBER() <> 8115 THROW;
            DELETE FROM #G;
            SET @gen_why = N'version store too large to rank objects';
        END CATCH;

        IF @gen_why IS NOT NULL                     /* cheap: per-database size only (rowset 0 = whole database) */
            INSERT #G(database_id, rowset_id, version_mb, object_name)
            SELECT TOP (CASE WHEN @topgen > 0 THEN @topgen ELSE 10 END) v.database_id, 0, v.reserved_mb,
                   CONCAT(N'(whole database', CASE WHEN @gen_why <> N'' THEN N' - ' + @gen_why END, N')')
            FROM #VS AS v
            WHERE v.reserved_mb > 0
            ORDER BY v.reserved_mb DESC;

        DECLARE @gdb int, @gname sysname;
        DECLARE gen CURSOR LOCAL FAST_FORWARD FOR
            SELECT DISTINCT g.database_id, d.name
            FROM #G AS g JOIN sys.databases AS d ON d.database_id = g.database_id
            WHERE d.state_desc = N'ONLINE' AND d.user_access_desc = N'MULTI_USER';
        OPEN gen; FETCH NEXT FROM gen INTO @gdb, @gname;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            BEGIN TRY
                SET @sql = N'UPDATE g SET object_name = QUOTENAME(s.name) + N''.'' + QUOTENAME(o.name), index_name = i.name
                            FROM #G AS g
                            JOIN ' + QUOTENAME(@gname) + N'.sys.partitions AS p ON p.hobt_id = g.rowset_id
                            JOIN ' + QUOTENAME(@gname) + N'.sys.objects AS o ON o.object_id = p.object_id
                            JOIN ' + QUOTENAME(@gname) + N'.sys.schemas AS s ON s.schema_id = o.schema_id
                            LEFT JOIN ' + QUOTENAME(@gname) + N'.sys.indexes AS i ON i.object_id = p.object_id AND i.index_id = p.index_id
                            WHERE g.database_id = @d;';
                EXEC sys.sp_executesql @sql, N'@d int', @d = @gdb;
            END TRY
            BEGIN CATCH
                /* database not readable: object stays unresolved (rowset id only) */
            END CATCH;
            FETCH NEXT FROM gen INTO @gdb, @gname;
        END;
        CLOSE gen; DEALLOCATE gen;

        INSERT mon.TempdbVersionGenerator(sample_utc, database_name, rowset_id, object_name, index_name, version_mb)
        SELECT @now, ISNULL(DB_NAME(g.database_id), CONCAT(N'db ', g.database_id)), g.rowset_id,
               ISNULL(g.object_name, CONCAT(N'(rowset ', g.rowset_id, N')')), g.index_name, g.version_mb
        FROM #G AS g
        WHERE g.version_mb > 0;
    END TRY
    BEGIN CATCH
        SET @errors = CONCAT(@errors, N' Generators: ', ERROR_MESSAGE());
    END CATCH;

    /* ---- 4. top tempdb consumers (session + running tasks) ---- */
    DECLARE @sess int, @top_mb decimal(19,2), @top_sid int;
    BEGIN TRY
        CREATE TABLE #S (session_id int PRIMARY KEY, user_mb decimal(19,2), int_mb decimal(19,2));
        INSERT #S(session_id, user_mb, int_mb)
        SELECT su.session_id,
               (su.user_objects_alloc_page_count - su.user_objects_dealloc_page_count + ISNULL(t.uo, 0)) / 128.0,
               (su.internal_objects_alloc_page_count - su.internal_objects_dealloc_page_count + ISNULL(t.io, 0)) / 128.0
        FROM sys.dm_db_session_space_usage AS su
        LEFT JOIN (SELECT session_id,
                          SUM(user_objects_alloc_page_count - user_objects_dealloc_page_count) AS uo,
                          SUM(internal_objects_alloc_page_count - internal_objects_dealloc_page_count) AS io
                   FROM sys.dm_db_task_space_usage GROUP BY session_id) AS t ON t.session_id = su.session_id
        WHERE su.session_id <> @@SPID;   /* [5.11.1] not the engine itself: its ~1 h session piles up deferred-drop pages */

        SELECT @sess = COUNT(*) FROM #S WHERE user_mb + int_mb >= 1;
        SELECT TOP (1) @top_mb = user_mb + int_mb, @top_sid = session_id FROM #S ORDER BY user_mb + int_mb DESC;

        INSERT mon.TempdbTopConsumer(sample_utc, session_id, login_name, host_name, program_name, database_name, status,
                                     user_obj_mb, internal_obj_mb, total_mb, request_elapsed_s, wait_type, query_hash, sql_text)
        SELECT TOP (@topn) @now, s.session_id, es.login_name, es.host_name, es.program_name, DB_NAME(es.database_id), es.status,
               s.user_mb, s.int_mb, s.user_mb + s.int_mb,
               CASE WHEN r.session_id IS NOT NULL THEN r.total_elapsed_time / 1000 END, r.wait_type, r.query_hash,
               CASE WHEN @capture_sql = 1
                    THEN LEFT(COALESCE(
                              SUBSTRING(st.text, r.statement_start_offset / 2 + 1,
                                        CASE WHEN r.statement_end_offset = -1 THEN 2000
                                             ELSE (r.statement_end_offset - r.statement_start_offset) / 2 + 1 END),
                              st.text, ib.event_info), 2000) END
        FROM #S AS s
        LEFT JOIN sys.dm_exec_sessions AS es ON es.session_id = s.session_id
        LEFT JOIN sys.dm_exec_requests AS r ON r.session_id = s.session_id
        OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) AS st
        OUTER APPLY sys.dm_exec_input_buffer(s.session_id, NULL) AS ib
        WHERE s.user_mb + s.int_mb >= @minmb
        ORDER BY s.user_mb + s.int_mb DESC;
    END TRY
    BEGIN CATCH
        SET @errors = CONCAT(@errors, N' Consumers: ', ERROR_MESSAGE());
    END CATCH;

    /* ---- 5. cumulative tempdb I/O ---- */
    DECLARE @rd bigint, @wr bigint, @brd bigint, @bwr bigint, @srd bigint, @swr bigint;
    BEGIN TRY
        SELECT @rd = SUM(num_of_reads), @wr = SUM(num_of_writes), @brd = SUM(num_of_bytes_read), @bwr = SUM(num_of_bytes_written),
               @srd = SUM(io_stall_read_ms), @swr = SUM(io_stall_write_ms)
        FROM sys.dm_io_virtual_file_stats(2, NULL);
    END TRY
    BEGIN CATCH
        SET @errors = CONCAT(@errors, N' IO: ', ERROR_MESSAGE());
    END CATCH;

    /* ---- 6. the sample row ---- */
    INSERT mon.TempdbSample(sample_utc, size_mb, used_mb, free_mb, user_obj_mb, internal_obj_mb, version_store_mb, mixed_extent_mb,
                            data_file_count, data_file_min_mb, data_file_max_mb, log_size_mb, log_used_pct,
                            vs_db_count, vs_active_tran, vs_longest_tran_s, vs_longest_session_id, vs_longest_login, vs_longest_database, vs_longest_program,
                            sessions_using_tempdb, top_session_mb, top_session_id, rcsi_db_count, si_db_count,
                            io_reads, io_writes, io_bytes_read, io_bytes_written, io_stall_read_ms, io_stall_write_ms, collection_error)
    VALUES (@now, @size, @used, @free, @uo, @io, @vs, @mx, @nfiles, @fmin, @fmax, @log_mb, @log_pct,
            @vs_db, @vs_tran, @vs_long, @vs_sid, @vs_login, @vs_db_name, @vs_prog,
            @sess, @top_mb, @top_sid, @rcsi, @si,
            @rd, @wr, @brd, @bwr, @srd, @swr, LEFT(@errors, 1000));

    /* ---- 7. RCSI cutover detection (per user database) ---- */
    BEGIN TRY
        MERGE mon.RcsiCutover AS t
        USING (SELECT d.name, d.is_read_committed_snapshot_on AS is_on
               FROM sys.databases AS d WHERE d.database_id > 4 AND d.state_desc = N'ONLINE') AS s
        ON t.database_name = s.name
        WHEN NOT MATCHED BY TARGET AND s.is_on = 1 THEN
            INSERT (database_name, is_on, enabled_utc, change_utc, source, note)
            VALUES (s.name, 1,
                    CASE WHEN @first = 1 THEN NULL ELSE @now END,
                    CASE WHEN @first = 1 THEN NULL ELSE @now END,
                    CASE WHEN @first = 1 THEN 'INSTALL' ELSE 'AUTO' END,
                    CASE WHEN @first = 1 THEN N'RCSI was already ON when tempdb monitoring started; no pre-RCSI baseline. Set the real date: EXEC mon.usp_SetRcsiCutover.'
                         ELSE N'RCSI switched ON (detected by the collector).' END)
        /* [5.8.1] one WHEN MATCHED ... UPDATE only (Msg 10714): ON and OFF switches handled with CASE */
        WHEN MATCHED AND s.is_on <> t.is_on THEN
            UPDATE SET is_on        = s.is_on,
                       enabled_utc  = CASE WHEN s.is_on = 1 THEN @now ELSE t.enabled_utc END,
                       disabled_utc = CASE WHEN s.is_on = 1 THEN NULL ELSE @now END,
                       change_utc   = @now,
                       source       = CASE WHEN s.is_on = 1 AND t.source <> 'MANUAL' THEN 'AUTO' ELSE t.source END,
                       note         = CASE WHEN s.is_on = 1 THEN N'RCSI switched ON (detected by the collector).'
                                           ELSE N'RCSI switched OFF (detected by the collector).' END,
                       modified_utc = @now,
                       modified_by  = N'mon.usp_CollectTempdb';
    END TRY
    BEGIN CATCH
        SET @errors = CONCAT(@errors, N' RCSI: ', ERROR_MESSAGE());
    END CATCH;

    /* ---- 8. autogrowth events from the default trace (every tempdb_growth_scan_minutes) ---- */
    DECLARE @wm datetime2(3) = (SELECT watermark_utc FROM mon.ComponentStatus WHERE component_name = 'TEMPDB_GROWTH');
    IF @wm IS NULL OR @wm < DATEADD(MINUTE, -@scan_m, @started)
    BEGIN
        BEGIN TRY
            DECLARE @path nvarchar(260) = (SELECT TOP (1) path FROM sys.traces WHERE is_default = 1 AND status = 1);
            IF @path IS NOT NULL
            BEGIN
                /* base file name: log_123.trc -> log.trc reads the whole rollover set */
                IF CHARINDEX(N'_', REVERSE(@path)) > 0
                    SET @path = LEFT(@path, LEN(@path) - CHARINDEX(N'_', REVERSE(@path))) + N'.trc';
                DECLARE @since datetime = (SELECT ISNULL(DATEADD(MINUTE, -1, MAX(event_utc)), DATEADD(DAY, -3, @now)) FROM mon.TempdbGrowthEvent);
                /* trace times are server-local: shift the lower bound into server time */
                SET @since = DATEADD(MINUTE, DATEPART(TZOFFSET, SYSDATETIMEOFFSET()), @since);

                INSERT mon.TempdbGrowthEvent(event_utc, file_name, event_type, growth_mb, duration_ms)
                SELECT x.event_utc, x.file_name, x.event_type, x.growth_mb, x.duration_ms
                FROM (SELECT CONVERT(datetime2(3), mon.fn_ServerToUtc(t.StartTime)) AS event_utc,
                             ISNULL(t.FileName, N'?') AS file_name,
                             CASE t.EventClass WHEN 92 THEN 'DATA' ELSE 'LOG' END AS event_type,
                             CONVERT(decimal(19,2), t.IntegerData / 128.0) AS growth_mb,
                             CONVERT(int, t.Duration / 1000) AS duration_ms
                      FROM sys.fn_trace_gettable(@path, DEFAULT) AS t
                      WHERE t.EventClass IN (92, 93) AND t.DatabaseName = N'tempdb' AND t.StartTime > @since) AS x
                WHERE NOT EXISTS (SELECT 1 FROM mon.TempdbGrowthEvent AS e WHERE e.event_utc = x.event_utc AND e.file_name = x.file_name);
            END;
            EXEC mon.usp_SetComponentStatus 'TEMPDB_GROWTH', 1, @started;
        END TRY
        BEGIN CATCH
            DECLARE @gen int = ERROR_NUMBER(), @gem nvarchar(2000) = ERROR_MESSAGE();
            EXEC mon.usp_SetComponentStatus 'TEMPDB_GROWTH', 0, @started, @gen, @gem;
        END CATCH;
        UPDATE mon.ComponentStatus SET watermark_utc = @started WHERE component_name = 'TEMPDB_GROWTH';
    END;

    IF @errors IS NULL
        EXEC mon.usp_SetComponentStatus 'TEMPDB', 1, @started;
    ELSE
        EXEC mon.usp_SetComponentStatus 'TEMPDB', 0, @started, 50003, @errors;
END;
GO

/* ---------------------------------------------------------------------------
   DAILY AGGREGATES  (hourly job; fills every complete local day that has samples
   but no mon.TempdbDaily row yet; @Date re-computes one day)
   --------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE mon.usp_SnapshotTempdbDaily
    @Date date = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET LOCK_TIMEOUT 10000;         /* [5.13.3] */
    SET DEADLOCK_PRIORITY LOW;
    DECLARE @tz nvarchar(100) = ISNULL(mon.fn_Setting('display_time_zone'), N'Eastern Standard Time');
    DECLARE @today date = CONVERT(date, mon.fn_UtcToLocal(SYSUTCDATETIME(), @tz));

    IF @Date IS NOT NULL
        DELETE FROM mon.TempdbDaily WHERE report_date = @Date;
    ELSE
        /* a row computed while its day was still running (preview / manual run) is recomputed once the day is over */
        DELETE d FROM mon.TempdbDaily AS d
        WHERE d.report_date < @today
          AND d.computed_utc < CONVERT(datetime2(0), (CONVERT(datetime2(0), DATEADD(DAY, 1, d.report_date)) AT TIME ZONE @tz) AT TIME ZONE 'UTC');

    ;WITH L AS
    (
        SELECT s.*, CONVERT(date, (s.sample_utc AT TIME ZONE 'UTC') AT TIME ZONE @tz) AS d
        FROM mon.TempdbSample AS s
        WHERE s.sample_utc >= DATEADD(DAY, -45, SYSUTCDATETIME())
    ), D AS
    (
        SELECT L.d FROM L
        WHERE (@Date IS NULL AND L.d < @today) OR L.d = @Date
        GROUP BY L.d
        HAVING NOT EXISTS (SELECT 1 FROM mon.TempdbDaily AS t WHERE t.report_date = L.d)
    ), P AS
    (
        SELECT L.d,
               PERCENTILE_CONT(0.95) WITHIN GROUP (ORDER BY L.used_mb)          OVER (PARTITION BY L.d) AS used_p95,
               PERCENTILE_CONT(0.95) WITHIN GROUP (ORDER BY L.version_store_mb) OVER (PARTITION BY L.d) AS vs_p95,
               L.io_bytes_read  - LAG(L.io_bytes_read)  OVER (PARTITION BY L.d ORDER BY L.sample_utc) AS d_brd,
               L.io_bytes_written - LAG(L.io_bytes_written) OVER (PARTITION BY L.d ORDER BY L.sample_utc) AS d_bwr,
               L.io_reads  - LAG(L.io_reads)  OVER (PARTITION BY L.d ORDER BY L.sample_utc) AS d_rd,
               L.io_writes - LAG(L.io_writes) OVER (PARTITION BY L.d ORDER BY L.sample_utc) AS d_wr,
               L.io_stall_read_ms  - LAG(L.io_stall_read_ms)  OVER (PARTITION BY L.d ORDER BY L.sample_utc) AS d_srd,
               L.io_stall_write_ms - LAG(L.io_stall_write_ms) OVER (PARTITION BY L.d ORDER BY L.sample_utc) AS d_swr,
               L.sample_utc, L.size_mb, L.used_mb, L.user_obj_mb, L.internal_obj_mb, L.version_store_mb, L.vs_longest_tran_s,
               L.vs_active_tran, L.sessions_using_tempdb, L.top_session_mb, L.log_used_pct, L.rcsi_db_count
        FROM L
        WHERE L.d IN (SELECT d FROM D)
    )
    INSERT mon.TempdbDaily(report_date, samples, size_max_mb, used_min_mb, used_avg_mb, used_p95_mb, used_max_mb,
                           user_obj_avg_mb, user_obj_max_mb, internal_obj_avg_mb, internal_obj_max_mb,
                           vs_avg_mb, vs_p95_mb, vs_max_mb, vs_tran_max_s, vs_active_tran_max, sessions_max, top_session_max_mb,
                           log_used_max_pct, io_read_mb, io_write_mb, io_read_ms_avg, io_write_ms_avg, growth_events, rcsi_db_count_max)
    SELECT P.d, COUNT(*), MAX(P.size_mb), MIN(P.used_mb), AVG(P.used_mb), MAX(P.used_p95), MAX(P.used_mb),
           AVG(P.user_obj_mb), MAX(P.user_obj_mb), AVG(P.internal_obj_mb), MAX(P.internal_obj_mb),
           AVG(P.version_store_mb), MAX(P.vs_p95), MAX(P.version_store_mb), MAX(P.vs_longest_tran_s), MAX(P.vs_active_tran),
           MAX(P.sessions_using_tempdb), MAX(P.top_session_mb), MAX(P.log_used_pct),
           SUM(CASE WHEN P.d_brd > 0 THEN P.d_brd ELSE 0 END) / 1048576,
           SUM(CASE WHEN P.d_bwr > 0 THEN P.d_bwr ELSE 0 END) / 1048576,
           CONVERT(decimal(9,2), SUM(CASE WHEN P.d_srd > 0 THEN P.d_srd ELSE 0 END) * 1.0 / NULLIF(SUM(CASE WHEN P.d_rd > 0 THEN P.d_rd ELSE 0 END), 0)),
           CONVERT(decimal(9,2), SUM(CASE WHEN P.d_swr > 0 THEN P.d_swr ELSE 0 END) * 1.0 / NULLIF(SUM(CASE WHEN P.d_wr > 0 THEN P.d_wr ELSE 0 END), 0)),
           (SELECT COUNT(*) FROM mon.TempdbGrowthEvent AS g
             WHERE CONVERT(date, (g.event_utc AT TIME ZONE 'UTC') AT TIME ZONE @tz) = P.d),
           MAX(P.rcsi_db_count)
    FROM P
    GROUP BY P.d;
END;
GO

/*
   What does tempdb look like, and what happened before / after RCSI?  (SSMS, 6 result sets)
     EXEC OPS.mon.usp_ShowTempdb;              -- last 30 days
     EXEC OPS.mon.usp_ShowTempdb @Days = 7;
*/
CREATE OR ALTER PROCEDURE mon.usp_ShowTempdb
    @Days int = 30
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @tz nvarchar(100) = ISNULL(mon.fn_Setting('display_time_zone'), N'Eastern Standard Time');
    DECLARE @since datetime2(0) = DATEADD(DAY, -@Days, SYSUTCDATETIME());

    /* 1) now */
    SELECT TOP (1) mon.fn_UtcToLocal(s.sample_utc, @tz) AS [Sample (local)],
           s.size_mb AS [tempdb MB], s.used_mb AS [Used MB], s.free_mb AS [Free MB],
           s.user_obj_mb AS [User objects MB], s.internal_obj_mb AS [Internal MB], s.version_store_mb AS [Version store MB],
           s.data_file_count AS [Data files], s.data_file_min_mb AS [Smallest file MB], s.data_file_max_mb AS [Largest file MB],
           s.log_size_mb AS [Log MB], s.log_used_pct AS [Log used %],
           s.vs_active_tran AS [Versioning trans], s.vs_longest_tran_s AS [Longest tran s], s.vs_longest_session_id AS [Longest session],
           s.vs_longest_login AS [Longest login], s.vs_longest_database AS [Longest db],
           s.sessions_using_tempdb AS [Sessions >= 1 MB], s.top_session_mb AS [Top session MB], s.top_session_id AS [Top session],
           s.rcsi_db_count AS [RCSI dbs], s.si_db_count AS [SI dbs], s.collection_error AS [Collection error]
    FROM mon.TempdbSample AS s ORDER BY s.sample_utc DESC;

    /* 2) RCSI cutovers */
    SELECT c.database_name AS [Database], c.is_on AS [RCSI on], mon.fn_UtcToLocal(c.enabled_utc, @tz) AS [Enabled (local)],
           mon.fn_UtcToLocal(c.disabled_utc, @tz) AS [Disabled (local)], c.source AS [Source], c.note AS [Note],
           c.modified_by AS [By], mon.fn_UtcToLocal(c.modified_utc, @tz) AS [Modified (local)]
    FROM mon.RcsiCutover AS c ORDER BY c.database_name;

    /* 3) daily */
    SELECT d.report_date AS [Day], d.samples AS [Samples], d.size_max_mb AS [tempdb MB], d.used_avg_mb AS [Used avg], d.used_p95_mb AS [Used p95],
           d.used_max_mb AS [Used max], d.user_obj_max_mb AS [User obj max], d.internal_obj_max_mb AS [Internal max],
           d.vs_avg_mb AS [VS avg], d.vs_p95_mb AS [VS p95], d.vs_max_mb AS [VS max], d.vs_tran_max_s AS [Longest tran s],
           d.vs_active_tran_max AS [Versioning trans max], d.sessions_max AS [Sessions max], d.top_session_max_mb AS [Top session max MB],
           d.log_used_max_pct AS [Log used max %], d.io_read_mb AS [Read MB], d.io_write_mb AS [Write MB],
           d.io_read_ms_avg AS [Read ms], d.io_write_ms_avg AS [Write ms], d.growth_events AS [Autogrowths], d.rcsi_db_count_max AS [RCSI dbs]
    FROM mon.TempdbDaily AS d WHERE d.report_date >= CONVERT(date, @since) ORDER BY d.report_date DESC;

    /* 4) version store by database (last 24 h) */
    SELECT v.database_name AS [Database], MAX(CONVERT(tinyint, v.is_rcsi_on)) AS [RCSI], MAX(CONVERT(tinyint, v.is_si_on)) AS [SI],
           MAX(v.reserved_mb) AS [VS max MB], AVG(v.reserved_mb) AS [VS avg MB], MAX(v.active_tran) AS [Versioning trans max],
           MAX(v.longest_tran_s) AS [Longest tran s], COUNT(*) AS [Samples]
    FROM mon.TempdbVersionStoreDb AS v WHERE v.sample_utc >= DATEADD(HOUR, -24, SYSUTCDATETIME())
    GROUP BY v.database_name ORDER BY [VS max MB] DESC;

    /* 5) top version generators (last 24 h) */
    SELECT TOP (30) g.database_name AS [Database], g.object_name AS [Object], g.index_name AS [Index],
           MAX(g.version_mb) AS [Max MB], AVG(g.version_mb) AS [Avg MB], COUNT(*) AS [Samples],
           mon.fn_UtcToLocal(MAX(g.sample_utc), @tz) AS [Last seen (local)]
    FROM mon.TempdbVersionGenerator AS g WHERE g.sample_utc >= DATEADD(HOUR, -24, SYSUTCDATETIME())
    GROUP BY g.database_name, g.object_name, g.index_name ORDER BY [Max MB] DESC;

    /* 6) top consumers (last 24 h) */
    SELECT TOP (50) mon.fn_UtcToLocal(c.sample_utc, @tz) AS [Sample (local)], c.session_id AS [Session], c.login_name AS [Login],
           c.host_name AS [Host], c.program_name AS [Program], c.database_name AS [Database], c.status AS [Status],
           c.total_mb AS [tempdb MB], c.user_obj_mb AS [User obj MB], c.internal_obj_mb AS [Internal MB],
           c.request_elapsed_s AS [Running s], c.wait_type AS [Wait], c.sql_text AS [Statement]
    FROM mon.TempdbTopConsumer AS c WHERE c.sample_utc >= DATEADD(HOUR, -24, SYSUTCDATETIME())
    ORDER BY c.total_mb DESC;
END;
GO
/* =============================================================================
   SECTION 7d  -  DDL CHANGE TRACKING  [5.12]
   Who created / altered / dropped what, where and when - every database on the server.
   * Source 1 (preferred): Extended Events session MON_DDL (ring buffer, in memory only, no files):
       object_created / object_altered / object_deleted, commit phase only, tempdb and auto
       statistics excluded. Captures login, host, application and the statement text.
   * Source 2 (fallback): the SQL Server default trace (events 46 / 47 / 164) when this login may
       not create event sessions. No statement text there.
   * The engine copies new events into mon.DdlEvent every collect cycle; the session is re-created /
     restarted automatically when it is missing or stopped (self-healing).
   * [5.12.2] More sources (ddl_sources = AUTO reads every one that exists): other running XE sessions with
     object events, SQL Server Audit files, the default trace incl. logins / users / roles / permissions,
     the error log (database options) and a schema snapshot (sys.objects every 15 min, needs nothing).
   Settings: ddl_capture (own XE session), ddl_sources, ddl_ignore_index_maintenance, retention_ddl_days.
   Read:     EXEC mon.usp_ShowDdlEvents @Hours = 168, @Database = NULL, @Login = NULL;
   ============================================================================= */

INSERT mon.Setting(setting_name, setting_value, value_type, category, description)
SELECT v.n, v.v, v.t, v.c, v.d
FROM (VALUES
    ('ddl_capture',                    N'AUTO', 'text', 'ddl',
     N'[5.12] MON''s own Extended Events session MON_DDL: AUTO / XE = create and keep it running (when allowed); TRACE or OFF = do not create it (other sources in ddl_sources are still read).'),
    ('ddl_ignore_index_maintenance',   N'1',    'bit',  'ddl',
     N'[5.12] 1 = ignore ALTER INDEX REBUILD / REORGANIZE (index maintenance jobs), keep CREATE / DROP INDEX.'),
    ('retention_ddl_days',             N'400',  'int',  'ddl',
     N'[5.12] Days of DDL history kept in mon.DdlEvent.'),
    ('ddl_sources',                    N'AUTO', 'text', 'ddl',
     N'[5.12.2] Where DDL changes are read from: AUTO = every source that exists, or a list of XE, XE_OTHER (existing XE sessions with object events), AUDIT (SQL Server Audit files), TRACE (default trace: objects, logins, users, roles, permissions), ERRORLOG (database options), SNAPSHOT (sys.objects compared every 15 min). OFF = no DDL tracking.')
) AS v(n, v, t, c, d)
WHERE NOT EXISTS (SELECT 1 FROM mon.Setting AS s WHERE s.setting_name = v.n);
UPDATE mon.Setting SET description = N'[5.12] MON''s own Extended Events session MON_DDL: AUTO / XE = create and keep it running (when allowed); TRACE or OFF = do not create it (other sources in ddl_sources are still read).'
WHERE setting_name = 'ddl_capture' AND description NOT LIKE N'%ddl_sources%';
GO

IF OBJECT_ID(N'mon.DdlEvent', N'U') IS NULL
BEGIN
    CREATE TABLE mon.DdlEvent
    (
        ddl_event_id   bigint         IDENTITY(1,1) NOT NULL CONSTRAINT PK_mon_DdlEvent PRIMARY KEY,
        event_utc      datetime2(3)   NOT NULL,
        action         varchar(10)    NOT NULL,          /* CREATE | ALTER | DROP */
        object_type    nvarchar(60)   NULL,
        database_name  sysname        NULL,
        object_name    nvarchar(256)  NULL,
        login_name     nvarchar(256)  NULL,
        host_name      nvarchar(256)  NULL,
        app_name       nvarchar(256)  NULL,
        sql_text       nvarchar(4000) NULL,
        source         varchar(10)    NOT NULL,          /* XE | TRACE */
        collected_utc  datetime2(0)   NOT NULL CONSTRAINT DF_mon_DdlEvent_Col DEFAULT SYSUTCDATETIME(),
        event_hash     binary(32)     NOT NULL
    );
    CREATE UNIQUE INDEX UX_mon_DdlEvent_Hash ON mon.DdlEvent(event_hash) WITH (IGNORE_DUP_KEY = ON);
    CREATE INDEX IX_mon_DdlEvent_Utc ON mon.DdlEvent(event_utc) INCLUDE (database_name, login_name, action);
END;
GO

/* Object type code (trace / XE numeric value = two ASCII chars, little-endian) -> readable name. */
CREATE OR ALTER FUNCTION mon.fn_DdlObjectType(@code int)
RETURNS nvarchar(60)
AS
BEGIN
    DECLARE @c varchar(2) = RTRIM(CONCAT(CHAR(@code % 256), CHAR(@code / 256)));
    RETURN CASE @c
        WHEN 'U'  THEN N'TABLE'           WHEN 'V'  THEN N'VIEW'             WHEN 'P'  THEN N'PROCEDURE'
        WHEN 'FN' THEN N'FUNCTION'        WHEN 'IF' THEN N'FUNCTION'         WHEN 'TF' THEN N'FUNCTION'
        WHEN 'TR' THEN N'TRIGGER'         WHEN 'IX' THEN N'INDEX'            WHEN 'SN' THEN N'SYNONYM'
        WHEN 'SO' THEN N'SEQUENCE'        WHEN 'SC' THEN N'SCHEMA'           WHEN 'US' THEN N'USER'
        WHEN 'SL' THEN N'LOGIN'           WHEN 'SU' THEN N'LOGIN'            WHEN 'DB' THEN N'DATABASE'
        WHEN 'TT' THEN N'TABLE TYPE'      WHEN 'TY' THEN N'TYPE'             WHEN 'RL' THEN N'ROLE'
        WHEN 'SG' THEN N'SERVER ROLE'     WHEN 'ST' THEN N'STATISTICS'       WHEN 'D'  THEN N'CONSTRAINT'
        WHEN 'C'  THEN N'CONSTRAINT'      WHEN 'F'  THEN N'CONSTRAINT'       WHEN 'PK' THEN N'CONSTRAINT'
        WHEN 'UQ' THEN N'CONSTRAINT'      WHEN 'AS' THEN N'ASSEMBLY'         WHEN 'PF' THEN N'PARTITION FUNCTION'
        WHEN 'PS' THEN N'PARTITION SCHEME' WHEN 'SQ' THEN N'QUEUE'           WHEN 'SV' THEN N'SERVICE'
        WHEN 'EN' THEN N'EVENT NOTIFICATION' WHEN 'XM' THEN N'XML SCHEMA'    WHEN 'CT' THEN N'CERTIFICATE'
        ELSE NULLIF(CONCAT(N'TYPE ', @c), N'TYPE ') END;
END;
GO

/* Create / start the MON_DDL session (or confirm the trace fallback). Safe to call often. */
CREATE OR ALTER PROCEDURE mon.usp_EnsureDdlCapture
    @Source varchar(10) = NULL OUTPUT,           /* XE | TRACE | OFF | NONE */
    @Note   nvarchar(400) = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @mode varchar(10) = UPPER(ISNULL(NULLIF(LTRIM(RTRIM(mon.fn_Setting('ddl_capture'))), N''), N'AUTO')),
            @skip_ix bit = ISNULL(mon.fn_SettingInt('ddl_ignore_index_maintenance'), 1),
            @sql nvarchar(max);
    SET @Note = NULL;

    IF @mode = 'OFF'
    BEGIN
        BEGIN TRY
            IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = N'MON_DDL')
                EXEC sys.sp_executesql N'DROP EVENT SESSION [MON_DDL] ON SERVER;';
        END TRY BEGIN CATCH END CATCH;
        SELECT @Source = 'OFF', @Note = N'ddl_capture = OFF';
        RETURN;
    END;

    IF @mode IN ('AUTO', 'XE')
    BEGIN
        BEGIN TRY
            IF NOT EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = N'MON_DDL')
            BEGIN
                /* ddl_phase 1 = commit; database_id 2 = tempdb; object_type 21587 = STATISTICS, 22601 = INDEX */
                DECLARE @where nvarchar(400) = N'[ddl_phase] = (1) AND [database_id] <> (2) AND [object_type] <> (21587)',
                        @act nvarchar(400) = N'sqlserver.server_principal_name, sqlserver.client_hostname, sqlserver.client_app_name, sqlserver.database_name, sqlserver.sql_text';
                SET @sql = CONCAT(N'CREATE EVENT SESSION [MON_DDL] ON SERVER ',
                    N'ADD EVENT sqlserver.object_created (ACTION (', @act, N') WHERE (', @where, N')), ',
                    N'ADD EVENT sqlserver.object_altered (ACTION (', @act, N') WHERE (', @where,
                        CASE WHEN @skip_ix = 1 THEN N' AND [object_type] <> (22601)' ELSE N'' END, N')), ',
                    N'ADD EVENT sqlserver.object_deleted (ACTION (', @act, N') WHERE (', @where, N')) ',
                    N'ADD TARGET package0.ring_buffer (SET max_memory = (4096), max_events_limit = (5000)) ',
                    N'WITH (MAX_MEMORY = 4096 KB, EVENT_RETENTION_MODE = ALLOW_SINGLE_EVENT_LOSS, ',
                    N'MAX_DISPATCH_LATENCY = 5 SECONDS, STARTUP_STATE = ON);');
                EXEC sys.sp_executesql @sql;
            END;
            IF NOT EXISTS (SELECT 1 FROM sys.dm_xe_sessions WHERE name = N'MON_DDL')
                EXEC sys.sp_executesql N'ALTER EVENT SESSION [MON_DDL] ON SERVER STATE = START;';
            SET @Source = 'XE';
            RETURN;
        END TRY
        BEGIN CATCH
            SET @Note = LEFT(CONCAT(N'Extended Events not available (', ERROR_MESSAGE(), N')'), 400);
            IF @mode = 'XE'
            BEGIN
                SET @Source = 'NONE';
                RETURN;
            END;
        END CATCH;
    END;

    /* TRACE (or AUTO fallback): the default trace must exist and be readable */
    BEGIN TRY
        IF EXISTS (SELECT 1 FROM sys.traces WHERE is_default = 1 AND status = 1)
        BEGIN
            DECLARE @probe int, @tpath nvarchar(260) = (SELECT TOP (1) path FROM sys.traces WHERE is_default = 1);
            SELECT TOP (1) @probe = g.EventClass FROM sys.fn_trace_gettable(@tpath, 1) AS g;
            SET @Source = 'TRACE';
        END
        ELSE
            SELECT @Source = 'NONE', @Note = CONCAT(@Note + N'; ', N'the default trace is off');
    END TRY
    BEGIN CATCH
        SELECT @Source = 'NONE', @Note = LEFT(CONCAT(@Note + N'; ', N'default trace not readable (', ERROR_MESSAGE(), N')'), 400);
    END CATCH;
END;
GO

/* [5.12.2] schema snapshot: the alternative that needs nothing (no XE, no trace, no audit). Detects created / altered
   (modify_date) / renamed / dropped objects per database by comparing sys.objects with the previous snapshot.
   No login / host (SQL Server does not keep them) - a row is only added when no other source saw the change. */
IF OBJECT_ID(N'mon.ObjectSnapshot', N'U') IS NULL
BEGIN
    CREATE TABLE mon.ObjectSnapshot
    (
        database_name  sysname       NOT NULL,
        object_id      int           NOT NULL,
        schema_name    sysname       NOT NULL,
        object_name    sysname       NOT NULL,
        type_desc      nvarchar(60)  NOT NULL,
        create_utc     datetime2(3)  NOT NULL,
        modify_utc     datetime2(3)  NOT NULL,
        CONSTRAINT PK_mon_ObjectSnapshot PRIMARY KEY (database_name, object_id)
    );
END;
GO
IF OBJECT_ID(N'mon.ObjectSnapshotDb', N'U') IS NULL
BEGIN
    CREATE TABLE mon.ObjectSnapshotDb
    (
        database_name  sysname       NOT NULL CONSTRAINT PK_mon_ObjectSnapshotDb PRIMARY KEY,
        seeded_utc     datetime2(0)  NOT NULL,
        last_utc       datetime2(0)  NOT NULL
    );
END;
GO

/* Insert collected rows (#DdlNew) into mon.DdlEvent, best source first; a row is skipped when a better source already
   recorded the same change (same database / object / action within @WindowSec seconds). */
CREATE OR ALTER PROCEDURE mon.usp_SaveDdlEvents
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @p int = 1;
    WHILE @p <= 6
    BEGIN
        INSERT mon.DdlEvent(event_utc, action, object_type, database_name, object_name, login_name, host_name, app_name, sql_text, source, event_hash)
        SELECT n.event_utc, n.action, n.object_type, n.database_name, NULLIF(n.object_name, N''), n.login_name, n.host_name, n.app_name,
               LEFT(n.sql_text, 4000), n.source,
               HASHBYTES('SHA2_256', CONCAT(CONVERT(nvarchar(30), n.event_utc, 126), N'|', n.action, N'|', n.database_name, N'|',
                                            n.object_name, N'|', n.login_name, N'|', LEFT(n.sql_text, 1000)))
        FROM #DdlNew AS n
        WHERE n.prio = @p
          AND NOT EXISTS (SELECT 1 FROM mon.DdlEvent AS e
                          WHERE e.event_utc BETWEEN DATEADD(SECOND, -n.window_s, n.event_utc) AND DATEADD(SECOND, n.window_s, n.event_utc)
                            AND e.action = n.action
                            AND ISNULL(e.database_name, N'') = ISNULL(n.database_name, N'')
                            AND ISNULL(e.object_name, N'') = ISNULL(NULLIF(n.object_name, N''), N'')
                            AND e.source <> n.source);
        SET @p += 1;
    END;
END;
GO

CREATE OR ALTER PROCEDURE mon.usp_SnapshotObjects
    @MinMinutes int = 15
AS
BEGIN
    SET NOCOUNT ON;
    SET DEADLOCK_PRIORITY LOW;
    SET LOCK_TIMEOUT 5000;
    DECLARE @started datetime2(3) = SYSUTCDATETIME(), @db sysname, @sql nvarchar(max), @now datetime2(0) = SYSUTCDATETIME(),
            @off int = DATEDIFF(MINUTE, GETDATE(), GETUTCDATE());
    IF EXISTS (SELECT 1 FROM mon.ComponentStatus WHERE component_name = 'DDL_SNAPSHOT'
               AND last_success_utc > DATEADD(MINUTE, -@MinMinutes, SYSUTCDATETIME()))
        RETURN;
    BEGIN TRY
        CREATE TABLE #O (database_name sysname, object_id int, schema_name sysname, object_name sysname, type_desc nvarchar(60),
                         create_utc datetime2(3), modify_utc datetime2(3), PRIMARY KEY (database_name, object_id));
        DECLARE d CURSOR LOCAL FAST_FORWARD FOR
            SELECT name FROM sys.databases
            WHERE state_desc = N'ONLINE' AND database_id > 4 AND name NOT IN (N'rdsadmin') AND HAS_DBACCESS(name) = 1;
        OPEN d; FETCH NEXT FROM d INTO @db;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            SET @sql = CONCAT(N'SELECT @db, o.object_id, s.name, o.name, o.type_desc, DATEADD(MINUTE, @off, o.create_date), ',
                              N'DATEADD(MINUTE, @off, o.modify_date) FROM ', QUOTENAME(@db), N'.sys.objects AS o JOIN ', QUOTENAME(@db),
                              N'.sys.schemas AS s ON s.schema_id = o.schema_id WHERE o.is_ms_shipped = 0 ',
                              N'AND o.type IN (''U'', ''V'', ''P'', ''FN'', ''IF'', ''TF'', ''TR'', ''SN'', ''SO'', ''TT'', ''PC'', ''FS'', ''FT'');');
            BEGIN TRY
                INSERT #O EXEC sys.sp_executesql @sql, N'@db sysname, @off int', @db = @db, @off = @off;
            END TRY
            BEGIN CATCH
            END CATCH;
            FETCH NEXT FROM d INTO @db;
        END;
        CLOSE d; DEALLOCATE d;

        CREATE TABLE #DdlNew (event_utc datetime2(3), action varchar(10), object_type nvarchar(60), database_name sysname NULL,
                              object_name nvarchar(256) NULL, login_name nvarchar(256) NULL, host_name nvarchar(256) NULL,
                              app_name nvarchar(256) NULL, sql_text nvarchar(max) NULL, source varchar(10), prio int, window_s int);
        /* only databases seen before (the first snapshot of a database only seeds it) */
        INSERT #DdlNew
        SELECT o.create_utc, 'CREATE', REPLACE(o.type_desc, N'SQL_', N''), o.database_name, o.object_name, NULL, NULL, NULL,
               CONCAT(N'-- detected by the schema snapshot: ', o.schema_name, N'.', o.object_name, N' created'), 'SNAPSHOT', 6, 300
        FROM #O AS o
        JOIN mon.ObjectSnapshotDb AS sd ON sd.database_name = o.database_name
        WHERE NOT EXISTS (SELECT 1 FROM mon.ObjectSnapshot AS p WHERE p.database_name = o.database_name AND p.object_id = o.object_id)
        UNION ALL
        SELECT o.modify_utc, 'ALTER', REPLACE(o.type_desc, N'SQL_', N''), o.database_name, o.object_name, NULL, NULL, NULL,
               CONCAT(N'-- detected by the schema snapshot: ', o.schema_name, N'.', o.object_name,
                      CASE WHEN p.object_name <> o.object_name OR p.schema_name <> o.schema_name
                           THEN CONCAT(N' renamed / moved from ', p.schema_name, N'.', p.object_name) ELSE N' modified' END),
               'SNAPSHOT', 6, 300
        FROM #O AS o
        JOIN mon.ObjectSnapshot AS p ON p.database_name = o.database_name AND p.object_id = o.object_id
        WHERE o.modify_utc > p.modify_utc OR p.object_name <> o.object_name OR p.schema_name <> o.schema_name
        UNION ALL
        SELECT @now, 'DROP', REPLACE(p.type_desc, N'SQL_', N''), p.database_name, p.object_name, NULL, NULL, NULL,
               CONCAT(N'-- detected by the schema snapshot: ', p.schema_name, N'.', p.object_name, N' no longer exists (dropped since ',
                      CONVERT(varchar(16), sd.last_utc, 120), N' UTC)'), 'SNAPSHOT', 6, 1800
        FROM mon.ObjectSnapshot AS p
        JOIN mon.ObjectSnapshotDb AS sd ON sd.database_name = p.database_name
        WHERE EXISTS (SELECT 1 FROM #O AS x WHERE x.database_name = p.database_name)      /* database was readable now */
          AND NOT EXISTS (SELECT 1 FROM #O AS o WHERE o.database_name = p.database_name AND o.object_id = p.object_id);
        EXEC mon.usp_SaveDdlEvents;

        /* new snapshot */
        DELETE p FROM mon.ObjectSnapshot AS p
        WHERE EXISTS (SELECT 1 FROM #O AS x WHERE x.database_name = p.database_name)
          AND NOT EXISTS (SELECT 1 FROM #O AS o WHERE o.database_name = p.database_name AND o.object_id = p.object_id);
        UPDATE p SET schema_name = o.schema_name, object_name = o.object_name, type_desc = o.type_desc, modify_utc = o.modify_utc
        FROM mon.ObjectSnapshot AS p JOIN #O AS o ON o.database_name = p.database_name AND o.object_id = p.object_id
        WHERE o.modify_utc <> p.modify_utc OR p.object_name <> o.object_name OR p.schema_name <> o.schema_name;
        INSERT mon.ObjectSnapshot(database_name, object_id, schema_name, object_name, type_desc, create_utc, modify_utc)
        SELECT o.database_name, o.object_id, o.schema_name, o.object_name, o.type_desc, o.create_utc, o.modify_utc
        FROM #O AS o
        WHERE NOT EXISTS (SELECT 1 FROM mon.ObjectSnapshot AS p WHERE p.database_name = o.database_name AND p.object_id = o.object_id);
        MERGE mon.ObjectSnapshotDb AS t
        USING (SELECT DISTINCT database_name FROM #O) AS s ON t.database_name = s.database_name
        WHEN MATCHED THEN UPDATE SET last_utc = @now
        WHEN NOT MATCHED THEN INSERT (database_name, seeded_utc, last_utc) VALUES (s.database_name, @now, @now);
        EXEC mon.usp_SetComponentStatus 'DDL_SNAPSHOT', 1, @started;
    END TRY
    BEGIN CATCH
        DECLARE @en int = ERROR_NUMBER(), @em nvarchar(2000) = ERROR_MESSAGE();
        EXEC mon.usp_SetComponentStatus 'DDL_SNAPSHOT', 0, @started, @en, @em;
    END CATCH;
END;
GO

/* [5.12.2] DDL from every place SQL Server already keeps it (ddl_sources; AUTO = all that exist):
     XE        MON's own session MON_DDL (ring buffer)              login, host, app, statement
     XE_OTHER  any OTHER running XE session that captures object_created / altered / deleted
               (ring buffer or event_file target) - e.g. a DBA session that already exists
     AUDIT     SQL Server Audit files (schema / database object, permission, principal and role changes)
     TRACE     the default trace: object changes + logins / users / roles / GRANT-DENY-REVOKE (no statement for objects)
     ERRORLOG  "Setting database option ... for database ..." (read by the error-log collector, no login)
     SNAPSHOT  sys.objects compared with the previous snapshot every 15 minutes (no login; catches what nothing else saw)
   The same change seen by several sources is stored once (best source first). */
CREATE OR ALTER PROCEDURE mon.usp_CollectDdlEvents
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT OFF;
    SET DEADLOCK_PRIORITY LOW;
    SET LOCK_TIMEOUT 5000;          /* [5.13.3] never wait behind application locks */
    DECLARE @started datetime2(3) = SYSUTCDATETIME(), @src varchar(10), @note nvarchar(400), @err nvarchar(2000) = NULL,
            @skip_ix bit = ISNULL(mon.fn_SettingInt('ddl_ignore_index_maintenance'), 1),
            @sources nvarchar(200) = UPPER(REPLACE(ISNULL(NULLIF(LTRIM(RTRIM(mon.fn_Setting('ddl_sources'))), N''), N'AUTO'), N' ', N'')),
            @since datetime2(3), @used nvarchar(200) = N'', @x xml, @sql nvarchar(max), @path nvarchar(520), @sess sysname,
            @major int = CONVERT(int, SERVERPROPERTY('ProductMajorVersion'));
    DECLARE @all bit = CASE WHEN @sources = N'AUTO' THEN 1 ELSE 0 END;
    SET @sources = CONCAT(N',', @sources, N',');

    IF @sources = N',OFF,'
    BEGIN
        DELETE mon.ComponentStatus WHERE component_name IN ('DDL_CAPTURE', 'DDL_SNAPSHOT');
        RETURN;
    END;

    BEGIN TRY
        CREATE TABLE #DdlNew (event_utc datetime2(3), action varchar(10), object_type nvarchar(60), database_name sysname NULL,
                              object_name nvarchar(256) NULL, login_name nvarchar(256) NULL, host_name nvarchar(256) NULL,
                              app_name nvarchar(256) NULL, sql_text nvarchar(max) NULL, source varchar(10), prio int, window_s int);
        CREATE TABLE #Ev (ev xml, src varchar(10));
        SET @since = DATEADD(MINUTE, -15, ISNULL((SELECT MAX(event_utc) FROM mon.DdlEvent WHERE source <> 'SNAPSHOT'),
                                                 DATEADD(DAY, -1, SYSUTCDATETIME())));

        /* ---- XE: MON_DDL (created / restarted here = self-healing) ---- */
        IF @all = 1 OR CHARINDEX(N',XE,', @sources) > 0
        BEGIN
            BEGIN TRY
                EXEC mon.usp_EnsureDdlCapture @Source = @src OUTPUT, @Note = @note OUTPUT;
                IF @src = 'XE'
                BEGIN
                    SELECT @x = TRY_CONVERT(xml, t.target_data)
                    FROM sys.dm_xe_sessions AS s JOIN sys.dm_xe_session_targets AS t ON t.event_session_address = s.address
                    WHERE s.name = N'MON_DDL' AND t.target_name = N'ring_buffer';
                    INSERT #Ev(ev, src) SELECT q.n.query('.'), 'XE' FROM @x.nodes(N'/RingBufferTarget/event') AS q(n);
                    SET @used += N'XE ';
                END
                ELSE IF @note IS NOT NULL
                    SET @err = CONCAT(@err + N'; ', @note);
            END TRY
            BEGIN CATCH
                SET @err = CONCAT(@err + N'; ', N'XE: ', ERROR_MESSAGE());
            END CATCH;
        END;

        /* ---- XE_OTHER: existing sessions of others that capture object_* events ---- */
        IF @all = 1 OR CHARINDEX(N',XE_OTHER,', @sources) > 0
        BEGIN
            BEGIN TRY
                DECLARE xs CURSOR LOCAL FAST_FORWARD FOR
                    SELECT DISTINCT s.name
                    FROM sys.dm_xe_sessions AS s
                    JOIN sys.dm_xe_session_events AS e ON e.event_session_address = s.address
                    WHERE s.name NOT IN (N'MON_DDL', N'system_health', N'AlwaysOn_health', N'telemetry_xevents', N'sp_server_diagnostics session')
                      AND e.event_name IN (N'object_created', N'object_altered', N'object_deleted');
                OPEN xs; FETCH NEXT FROM xs INTO @sess;
                WHILE @@FETCH_STATUS = 0
                BEGIN
                    BEGIN TRY
                        SET @x = NULL;
                        SELECT @x = TRY_CONVERT(xml, t.target_data)
                        FROM sys.dm_xe_sessions AS s JOIN sys.dm_xe_session_targets AS t ON t.event_session_address = s.address
                        WHERE s.name = @sess AND t.target_name = N'ring_buffer';
                        IF @x IS NOT NULL
                            INSERT #Ev(ev, src) SELECT q.n.query('.'), 'XE_OTHER' FROM @x.nodes(N'/RingBufferTarget/event') AS q(n);
                        SET @path = NULL;
                        SELECT @path = CONVERT(nvarchar(520), c.column_value)
                        FROM sys.dm_xe_sessions AS s
                        JOIN sys.dm_xe_session_object_columns AS c ON c.event_session_address = s.address
                        WHERE s.name = @sess AND c.object_name = N'event_file' AND c.column_name = N'filename';
                        IF @path IS NOT NULL
                        BEGIN
                            IF @path NOT LIKE N'%.xel' SET @path += N'.xel';
                            SET @path = CONCAT(LEFT(@path, LEN(@path) - 4), N'*.xel');
                            SET @sql = N'SELECT TRY_CONVERT(xml, f.event_data), ''XE_OTHER'' FROM sys.fn_xe_file_target_read_file(@p, NULL, NULL, NULL) AS f
                                         WHERE f.object_name IN (N''object_created'', N''object_altered'', N''object_deleted'')'
                                       + CASE WHEN @major >= 14 THEN N' AND f.timestamp_utc >= @since;' ELSE N';' END;
                            INSERT #Ev(ev, src) EXEC sys.sp_executesql @sql, N'@p nvarchar(520), @since datetime2(3)', @p = @path, @since = @since;
                        END;
                        SET @used += CONCAT(N'XE_OTHER(', @sess, N') ');
                    END TRY
                    BEGIN CATCH
                        SET @err = CONCAT(@err + N'; ', N'XE session ', @sess, N': ', ERROR_MESSAGE());
                    END CATCH;
                    FETCH NEXT FROM xs INTO @sess;
                END;
                CLOSE xs; DEALLOCATE xs;
            END TRY
            BEGIN CATCH
                SET @err = CONCAT(@err + N'; ', N'XE_OTHER: ', ERROR_MESSAGE());
            END CATCH;
        END;

        /* parse every XE event (ring buffer or file) the same way */
        INSERT #DdlNew
        SELECT e.utc,
               CASE e.ev WHEN N'object_created' THEN 'CREATE' WHEN N'object_altered' THEN 'ALTER' ELSE 'DROP' END,
               COALESCE(mon.fn_DdlObjectType(e.otype), e.otype_text),
               COALESCE(e.dbname, DB_NAME(e.dbid)), e.oname, e.login, e.host, e.app, e.stmt, v.src,
               CASE v.src WHEN 'XE' THEN 1 ELSE 2 END, 5
        FROM #Ev AS v
        CROSS APPLY v.ev.nodes(N'/event') AS q(n)
        CROSS APPLY (SELECT q.n.value(N'@name', N'nvarchar(60)') AS ev,
                            q.n.value(N'@timestamp', N'datetime2(3)') AS utc,
                            q.n.value(N'(data[@name="object_type"]/value)[1]', N'int') AS otype,
                            q.n.value(N'(data[@name="object_type"]/text)[1]', N'nvarchar(60)') AS otype_text,
                            q.n.value(N'(data[@name="ddl_phase"]/value)[1]', N'int') AS phase,
                            q.n.value(N'(data[@name="database_id"]/value)[1]', N'int') AS dbid,
                            q.n.value(N'(action[@name="database_name"]/value)[1]', N'sysname') AS dbname,
                            q.n.value(N'(data[@name="object_name"]/value)[1]', N'nvarchar(256)') AS oname,
                            q.n.value(N'(action[@name="server_principal_name"]/value)[1]', N'nvarchar(256)') AS login,
                            q.n.value(N'(action[@name="client_hostname"]/value)[1]', N'nvarchar(256)') AS host,
                            q.n.value(N'(action[@name="client_app_name"]/value)[1]', N'nvarchar(256)') AS app,
                            q.n.value(N'(action[@name="sql_text"]/value)[1]', N'nvarchar(max)') AS stmt) AS e
        WHERE e.utc >= @since
          AND ISNULL(e.phase, 1) = 1                   /* commit only (other sessions may capture begin / rollback too) */
          AND ISNULL(e.dbid, 0) <> 2 AND ISNULL(e.otype, 0) <> 21587;

        /* ---- AUDIT: SQL Server Audit files that are running ---- */
        IF @all = 1 OR CHARINDEX(N',AUDIT,', @sources) > 0
        BEGIN
            BEGIN TRY
                DECLARE au CURSOR LOCAL FAST_FORWARD FOR
                    SELECT CONCAT(f.log_file_path, CASE WHEN RIGHT(f.log_file_path, 1) = N'\' THEN N'' ELSE N'\' END, f.name, N'*.sqlaudit')
                    FROM sys.server_file_audits AS f
                    JOIN sys.dm_server_audit_status AS st ON st.audit_id = f.audit_id
                    WHERE st.status_desc = N'STARTED';
                OPEN au; FETCH NEXT FROM au INTO @path;
                WHILE @@FETCH_STATUS = 0
                BEGIN
                    BEGIN TRY
                        INSERT #DdlNew
                        SELECT CONVERT(datetime2(3), a.event_time),
                               CASE WHEN a.action_id IN ('CR') THEN 'CREATE' WHEN a.action_id IN ('AL') THEN 'ALTER'
                                    WHEN a.action_id IN ('DR') THEN 'DROP' WHEN a.action_id IN ('G', 'GWG') THEN 'GRANT'
                                    WHEN a.action_id = 'D' THEN 'DENY' WHEN a.action_id = 'R' THEN 'REVOKE'
                                    WHEN a.action_id = 'APRL' THEN 'ADD MEMBER' ELSE 'DROP MEMBER' END,
                               ISNULL(m.class_type_desc, a.class_type), NULLIF(a.database_name, N''),
                               NULLIF(a.object_name, N''), a.server_principal_name, NULL, NULL, a.statement, 'AUDIT', 3, 5
                        FROM sys.fn_get_audit_file(@path, DEFAULT, DEFAULT) AS a
                        LEFT JOIN sys.dm_audit_class_type_map AS m ON m.class_type = a.class_type
                        WHERE a.event_time >= @since AND a.succeeded = 1
                          AND a.action_id IN ('CR', 'AL', 'DR', 'G', 'GWG', 'D', 'R', 'APRL', 'DPRL')
                          AND ISNULL(a.database_name, N'') <> N'tempdb';
                        SET @used += N'AUDIT ';
                    END TRY
                    BEGIN CATCH
                        SET @err = CONCAT(@err + N'; ', N'audit ', @path, N': ', ERROR_MESSAGE());
                    END CATCH;
                    FETCH NEXT FROM au INTO @path;
                END;
                CLOSE au; DEALLOCATE au;
            END TRY
            BEGIN CATCH
                SET @err = CONCAT(@err + N'; ', N'AUDIT: ', ERROR_MESSAGE());
            END CATCH;
        END;

        /* ---- TRACE: default trace - objects + security (logins, users, roles, permissions) ---- */
        IF @all = 1 OR CHARINDEX(N',TRACE,', @sources) > 0
        BEGIN
            BEGIN TRY
                DECLARE @tpath nvarchar(260) = (SELECT TOP (1) path FROM sys.traces WHERE is_default = 1 AND status = 1),
                        @offset_min int = DATEDIFF(MINUTE, GETDATE(), GETUTCDATE()), @base nvarchar(260);
                IF @tpath IS NOT NULL
                BEGIN
                    SET @base = CONCAT(LEFT(@tpath, LEN(@tpath) - CHARINDEX(N'\', REVERSE(@tpath)) + 1), N'log.trc');
                    BEGIN TRY
                        SELECT TOP (1) @offset_min = @offset_min FROM sys.fn_trace_gettable(@base, DEFAULT);
                        SET @tpath = @base;
                    END TRY
                    BEGIN CATCH
                    END CATCH;
                    INSERT #DdlNew
                    SELECT DATEADD(MINUTE, @offset_min, g.StartTime),
                           CASE WHEN g.EventClass = 46 THEN 'CREATE' WHEN g.EventClass = 47 THEN 'DROP' WHEN g.EventClass = 164 THEN 'ALTER'
                                WHEN g.EventClass IN (102, 103, 105) THEN CASE g.EventSubClass WHEN 1 THEN 'GRANT' WHEN 2 THEN 'REVOKE' ELSE 'DENY' END
                                WHEN g.EventClass IN (104, 109) THEN CASE g.EventSubClass WHEN 1 THEN 'CREATE' WHEN 2 THEN 'DROP'
                                                                                          WHEN 3 THEN 'GRANT' ELSE 'REVOKE' END
                                WHEN g.EventClass IN (108, 110) THEN CASE g.EventSubClass WHEN 1 THEN 'ADD MEMBER' ELSE 'DROP MEMBER' END
                                WHEN g.EventClass = 106 THEN 'ALTER'
                                WHEN g.EventClass = 152 THEN 'ALTER' ELSE 'ALTER' END,
                           CASE g.EventClass WHEN 102 THEN N'DATABASE PERMISSION' WHEN 103 THEN N'OBJECT PERMISSION'
                                             WHEN 105 THEN N'LOGIN PERMISSION' WHEN 104 THEN N'LOGIN' WHEN 106 THEN N'LOGIN'
                                             WHEN 109 THEN N'USER' WHEN 108 THEN N'SERVER ROLE' WHEN 110 THEN N'DATABASE ROLE'
                                             WHEN 152 THEN N'DATABASE OWNER'
                                             ELSE mon.fn_DdlObjectType(g.ObjectType) END,
                           g.DatabaseName,
                           CASE WHEN g.EventClass IN (104, 105, 106) THEN COALESCE(g.TargetLoginName, g.ObjectName)
                                WHEN g.EventClass IN (108, 110) THEN CONCAT(g.TargetLoginName, g.TargetUserName, N' -> ', g.RoleName)
                                WHEN g.EventClass = 109 THEN COALESCE(g.TargetUserName, g.ObjectName)
                                ELSE CONCAT(g.ObjectName, N'') END,
                           g.LoginName, g.HostName, g.ApplicationName, CONVERT(nvarchar(max), g.TextData), 'TRACE', 4, 5
                    FROM sys.fn_trace_gettable(@tpath, DEFAULT) AS g
                    WHERE DATEADD(MINUTE, @offset_min, g.StartTime) >= @since
                      AND ISNULL(g.DatabaseID, 0) <> 2
                      AND ((g.EventClass IN (46, 47, 164) AND g.EventSubClass = 1 AND ISNULL(g.ObjectType, 0) <> 21587)
                           OR g.EventClass IN (102, 103, 104, 105, 106, 108, 109, 110, 152));
                    SET @used += N'TRACE ';
                END;
            END TRY
            BEGIN CATCH
                SET @err = CONCAT(@err + N'; ', N'TRACE: ', ERROR_MESSAGE());
            END CATCH;
        END;

        /* index maintenance noise (Ola / maintenance plans) */
        IF @skip_ix = 1
            DELETE #DdlNew WHERE action = 'ALTER' AND object_type = N'INDEX'
                              AND (sql_text IS NULL OR sql_text LIKE N'%REBUILD%' OR sql_text LIKE N'%REORGANIZE%');

        EXEC mon.usp_SaveDdlEvents;
        DROP TABLE #DdlNew;              /* usp_SnapshotObjects creates its own */

        /* ---- SNAPSHOT (every 15 minutes) ---- */
        IF @all = 1 OR CHARINDEX(N',SNAPSHOT,', @sources) > 0
        BEGIN
            EXEC mon.usp_SnapshotObjects;
            SET @used += N'SNAPSHOT ';
        END;
        IF @all = 1 OR CHARINDEX(N',ERRORLOG,', @sources) > 0
            SET @used += N'ERRORLOG ';

        IF @used = N''
            EXEC mon.usp_SetComponentStatus 'DDL_CAPTURE', 0, @started, 50000, @err;
        ELSE
        BEGIN
            EXEC mon.usp_SetComponentStatus 'DDL_CAPTURE', 1, @started;
            UPDATE mon.ComponentStatus SET last_error_message = LEFT(CONCAT(N'sources: ', RTRIM(@used),
                                                   CASE WHEN @err IS NOT NULL THEN CONCAT(N' | skipped: ', @err) END), 2000)
            WHERE component_name = 'DDL_CAPTURE';
        END;
    END TRY
    BEGIN CATCH
        DECLARE @en int = ERROR_NUMBER(), @em nvarchar(2000) = ERROR_MESSAGE();
        EXEC mon.usp_SetComponentStatus 'DDL_CAPTURE', 0, @started, @en, @em;
    END CATCH;
END;
GO

/* Who changed what: newest first, times in display_time_zone. */
CREATE OR ALTER PROCEDURE mon.usp_ShowDdlEvents
    @Hours    int = 168,
    @Database sysname = NULL,
    @Login    nvarchar(256) = NULL,
    @Top      int = 2000
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @tz nvarchar(100) = ISNULL(mon.fn_Setting('display_time_zone'), N'Eastern Standard Time'),
            @cut datetime2(3) = DATEADD(HOUR, -ABS(ISNULL(@Hours, 168)), SYSUTCDATETIME());
    SELECT TOP (ISNULL(@Top, 2000))
           CONVERT(varchar(19), mon.fn_UtcToLocal(e.event_utc, @tz), 120) AS [when],
           e.action, e.object_type, e.database_name, e.object_name, e.login_name, e.host_name, e.app_name,
           e.sql_text, e.source
    FROM mon.DdlEvent AS e
    WHERE e.event_utc >= @cut
      AND (@Database IS NULL OR e.database_name = @Database)
      AND (@Login IS NULL OR e.login_name LIKE @Login)
    ORDER BY e.event_utc DESC, e.ddl_event_id DESC;

    /* summary: who / where / how many */
    SELECT e.database_name, e.login_name, COUNT(*) AS changes,
           SUM(CASE WHEN e.action = 'CREATE' THEN 1 ELSE 0 END) AS creates,
           SUM(CASE WHEN e.action = 'ALTER' THEN 1 ELSE 0 END) AS alters,
           SUM(CASE WHEN e.action = 'DROP' THEN 1 ELSE 0 END) AS drops,
           CONVERT(varchar(19), mon.fn_UtcToLocal(MAX(e.event_utc), @tz), 120) AS last_change
    FROM mon.DdlEvent AS e
    WHERE e.event_utc >= @cut
      AND (@Database IS NULL OR e.database_name = @Database)
      AND (@Login IS NULL OR e.login_name LIKE @Login)
    GROUP BY e.database_name, e.login_name
    ORDER BY changes DESC;
END;
GO

/* start capturing right away (the engine keeps it running) */
BEGIN TRY
    DECLARE @ddl_src varchar(10), @ddl_note nvarchar(400);
    EXEC mon.usp_EnsureDdlCapture @Source = @ddl_src OUTPUT, @Note = @ddl_note OUTPUT;
    PRINT CONCAT(N'DDL change tracking: ', @ddl_src, CASE WHEN @ddl_note IS NOT NULL THEN CONCAT(N' (', @ddl_note, N')') ELSE N'' END, N'.');
END TRY
BEGIN CATCH
    PRINT CONCAT(N'DDL change tracking not started: ', ERROR_MESSAGE());
END CATCH;
GO

/* =============================================================================
   SECTION 7  -  HEALTH VIEWS
   ============================================================================= */

CREATE OR ALTER VIEW mon.vw_BackupHealth
AS
WITH B AS
(
    SELECT p.database_name,
           ISNULL(dc.monitored, 1) AS is_monitored,       /* on/off flags come from the check matrix */
           ISNULL(dc.full_backup, 1) AS require_full,
           CASE WHEN g.diff_on = 1 THEN ISNULL(dc.diff_backup, 1) ELSE 0 END AS require_diff,   /* [5.9] global switch */
           ISNULL(dc.log_backup, 1) AS require_log, ISNULL(dc.checkdb, 1) AS require_checkdb,
           p.full_max_age_minutes, p.diff_max_age_minutes, p.log_max_age_minutes, p.checkdb_max_age_days,
           ISNULL(s.is_present, 0) AS is_present, s.state_desc, s.recovery_model, s.create_date_utc,
           /* CHECKDB: newest of DATABASEPROPERTYEX / DBCC DBINFO (DatabaseStatus) and Ola CommandLog DBCC_CHECKDB */
           CASE WHEN oc.last_ok_utc > ISNULL(s.last_checkdb_utc, '19000101') THEN oc.last_ok_utc ELSE s.last_checkdb_utc END AS last_checkdb_utc,
           CASE WHEN oc.last_ok_utc > ISNULL(s.last_checkdb_utc, '19000101') THEN 'OLA' ELSE s.checkdb_source END AS checkdb_source,
           ol.start_utc AS checkdb_last_attempt_utc, ol.duration_s AS checkdb_last_duration_s,
           ol.error_number AS checkdb_last_error, ol.error_message AS checkdb_last_error_message,
           s.data_size_mb, s.data_used_mb, s.log_size_mb, s.log_used_pct, s.vlf_total,
           s.log_reuse_wait_desc,
           b.full_finish_utc, b.full_duration_s, b.full_size_bytes, b.full_source, b.full_location,
           b.diff_finish_utc, b.diff_duration_s, b.diff_size_bytes, b.diff_source,
           b.log_finish_utc, b.log_size_bytes, b.log_source, b.log_chain_broken,
           CASE WHEN b.full_finish_utc IS NULL OR b.diff_finish_utc > b.full_finish_utc
                THEN b.diff_finish_utc ELSE b.full_finish_utc END AS effective_data_utc,
           CASE WHEN b.full_finish_utc IS NULL OR b.diff_finish_utc > b.full_finish_utc
                THEN CONCAT('DIFF/', b.diff_source) ELSE CONCAT('FULL/', b.full_source) END AS effective_data_source,
           CONVERT(datetime2(0), SYSUTCDATETIME()) AS now_utc,
           cd.checkdb_supported
    FROM mon.DatabasePolicy AS p
    LEFT JOIN mon.DatabaseCheck  AS dc ON dc.database_name = p.database_name
    CROSS JOIN (SELECT ISNULL(MAX(CASE WHEN x.setting_name = 'diff_backup_enabled'
                                       THEN TRY_CONVERT(int, x.setting_value) END), 0) AS diff_on
                FROM mon.Setting AS x) AS g
    LEFT JOIN mon.DatabaseStatus AS s ON s.database_name = p.database_name
    LEFT JOIN mon.BackupStatus   AS b ON b.database_name = p.database_name
    OUTER APPLY (SELECT MAX(o.end_utc) AS last_ok_utc FROM mon.OlaCommand AS o
                 WHERE o.database_name = p.database_name AND o.command_type = N'DBCC_CHECKDB'
                   AND ISNULL(o.error_number, 0) = 0 AND o.end_utc IS NOT NULL) AS oc
    OUTER APPLY (SELECT TOP (1) o.start_utc, o.duration_s, o.error_number, o.error_message FROM mon.OlaCommand AS o
                 WHERE o.database_name = p.database_name AND o.command_type = N'DBCC_CHECKDB'
                 ORDER BY o.start_utc DESC) AS ol
    CROSS JOIN (SELECT CASE WHEN COUNT(last_checkdb_utc) > 0
                              OR EXISTS (SELECT 1 FROM mon.OlaCommand WHERE command_type = N'DBCC_CHECKDB') THEN 1 ELSE 0 END AS checkdb_supported
                FROM mon.DatabaseStatus) AS cd
)
SELECT B.*,
       DATEDIFF(MINUTE, B.full_finish_utc, B.now_utc)    AS full_age_min,
       DATEDIFF(MINUTE, B.effective_data_utc, B.now_utc) AS diff_age_min,
       DATEDIFF(MINUTE, B.log_finish_utc, B.now_utc)     AS log_age_min,
       DATEDIFF(HOUR, B.last_checkdb_utc, B.now_utc)     AS checkdb_age_hours,
       CASE
           WHEN B.is_monitored = 0 THEN 'NOT_MONITORED'
           WHEN B.is_present = 0 THEN 'NOT_FOUND'
           WHEN B.state_desc <> N'ONLINE' THEN 'NOT_ONLINE'
           WHEN B.require_full = 0 THEN 'NOT_REQUIRED'
           WHEN B.full_finish_utc IS NULL AND B.create_date_utc > DATEADD(MINUTE, -B.full_max_age_minutes, B.now_utc) THEN 'PENDING'
           WHEN B.full_finish_utc IS NULL THEN 'MISSING'
           WHEN DATEDIFF(MINUTE, B.full_finish_utc, B.now_utc) > B.full_max_age_minutes THEN 'OVERDUE'
           ELSE 'OK'
       END AS full_status,
       CASE
           WHEN B.is_monitored = 0 THEN 'NOT_MONITORED'
           WHEN B.is_present = 0 THEN 'NOT_FOUND'
           WHEN B.state_desc <> N'ONLINE' THEN 'NOT_ONLINE'
           WHEN B.require_diff = 0 THEN 'NOT_REQUIRED'
           WHEN B.full_finish_utc IS NULL AND B.diff_finish_utc IS NULL THEN 'NEEDS_FULL'   /* one cause, one alert (FULL) */
           WHEN B.effective_data_utc IS NULL AND B.create_date_utc > DATEADD(MINUTE, -B.full_max_age_minutes, B.now_utc) THEN 'PENDING'
           WHEN B.effective_data_utc IS NULL THEN 'MISSING'
           WHEN DATEDIFF(MINUTE, B.effective_data_utc, B.now_utc) > B.diff_max_age_minutes THEN 'OVERDUE'
           ELSE 'OK'
       END AS diff_status,
       CASE
           WHEN B.is_monitored = 0 THEN 'NOT_MONITORED'
           WHEN B.is_present = 0 THEN 'NOT_FOUND'
           WHEN B.state_desc <> N'ONLINE' THEN 'NOT_ONLINE'
           WHEN B.require_log = 0 OR B.recovery_model <> N'FULL' THEN 'NOT_REQUIRED'
           WHEN B.log_chain_broken = 1 THEN 'CHAIN_BROKEN'
           WHEN B.log_finish_utc IS NULL
                AND (B.full_finish_utc IS NULL OR B.create_date_utc > DATEADD(MINUTE, -B.log_max_age_minutes, B.now_utc)) THEN 'PENDING'
           WHEN B.log_finish_utc IS NULL THEN 'MISSING'
           WHEN DATEDIFF(MINUTE, B.log_finish_utc, B.now_utc) > B.log_max_age_minutes THEN 'OVERDUE'
           ELSE 'OK'
       END AS log_status,
       CASE
           WHEN B.is_monitored = 0 THEN 'NOT_MONITORED'
           WHEN B.is_present = 0 OR B.state_desc <> N'ONLINE' THEN 'NOT_ONLINE'
           WHEN B.require_checkdb = 0 THEN 'NOT_REQUIRED'
           WHEN B.checkdb_supported = 0 THEN 'UNKNOWN'
           WHEN B.last_checkdb_utc IS NULL AND B.create_date_utc > DATEADD(DAY, -B.checkdb_max_age_days, B.now_utc) THEN 'PENDING'
           WHEN B.last_checkdb_utc IS NULL THEN 'NEVER'
           WHEN DATEDIFF(HOUR, B.last_checkdb_utc, B.now_utc) > B.checkdb_max_age_days * 24 THEN 'OVERDUE'
           ELSE 'OK'
       END AS checkdb_status
FROM B;
GO

CREATE OR ALTER VIEW mon.vw_JobDurationBaseline
AS
SELECT DISTINCT r.job_id,
       PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY r.duration_s) OVER (PARTITION BY r.job_id) AS median_s,
       COUNT(*) OVER (PARTITION BY r.job_id) AS successful_runs
FROM mon.AgentJobRun AS r
WHERE r.run_status = 1
  AND r.run_start_utc >= DATEADD(DAY, -ISNULL(mon.fn_SettingInt('job_duration_baseline_days'), 30), SYSUTCDATETIME());
GO

/* [5.13.3] Live state of every running T-SQL Agent job step: what it waits on, who blocks it (direct and head of the
   chain) and both statements. Read-only DMVs, no locks. Used by the JOB_LONG issue and usp_Diagnose. */
CREATE OR ALTER VIEW mon.vw_AgentJobSessions
AS
WITH J AS
(
    SELECT s.session_id,
           TRY_CONVERT(uniqueidentifier, TRY_CONVERT(binary(16), SUBSTRING(s.program_name, CHARINDEX(N'(Job 0x', s.program_name) + 5, 34), 1)) AS job_id,
           TRY_CONVERT(int, SUBSTRING(s.program_name, CHARINDEX(N': Step ', s.program_name) + 7,
                       CHARINDEX(N')', s.program_name + N')', CHARINDEX(N': Step ', s.program_name) + 7)
                       - CHARINDEX(N': Step ', s.program_name) - 7)) AS step_id
    FROM sys.dm_exec_sessions AS s
    WHERE s.program_name LIKE N'SQLAgent - TSQL JobStep (Job 0x%'
),
Edge AS
(
    SELECT r.session_id, r.blocking_session_id FROM sys.dm_exec_requests AS r
    UNION ALL
    SELECT s.session_id, 0 FROM sys.dm_exec_sessions AS s
    WHERE NOT EXISTS (SELECT 1 FROM sys.dm_exec_requests AS r WHERE r.session_id = s.session_id)
),
Chain AS
(
    SELECT e.session_id AS job_session_id, e.session_id, e.blocking_session_id, 0 AS lvl
    FROM Edge AS e JOIN J ON J.session_id = e.session_id
    UNION ALL
    SELECT c.job_session_id, e.session_id, e.blocking_session_id, c.lvl + 1
    FROM Chain AS c JOIN Edge AS e ON e.session_id = c.blocking_session_id
    WHERE c.blocking_session_id > 0 AND c.blocking_session_id <> c.session_id AND c.lvl < 20
),
Head AS
(
    SELECT c.job_session_id, c.session_id AS head_session_id, c.lvl AS chain_depth,
           ROW_NUMBER() OVER (PARTITION BY c.job_session_id ORDER BY c.lvl DESC) AS rn
    FROM Chain AS c
)
SELECT J.session_id, J.job_id, jb.name AS job_name, J.step_id,
       r.status, r.command, r.start_time, r.wait_type, r.wait_time AS wait_ms, r.wait_resource,
       NULLIF(r.blocking_session_id, 0) AS blocking_session_id,
       CASE WHEN h.chain_depth > 0 THEN h.head_session_id END AS head_blocker_session_id,
       hs.login_name AS head_login, hs.host_name AS head_host, hs.program_name AS head_program, hs.status AS head_status,
       hs.open_transaction_count AS head_open_tran,
       LEFT(REPLACE(REPLACE(ISNULL(SUBSTRING(jt.text, r.statement_start_offset / 2 + 1,
                 (CASE WHEN r.statement_end_offset = -1 THEN DATALENGTH(jt.text) ELSE r.statement_end_offset END
                  - r.statement_start_offset) / 2 + 1), jt.text), NCHAR(13), N' '), NCHAR(10), N' '), 1000) AS job_sql,
       CASE WHEN h.chain_depth > 0 THEN LEFT(REPLACE(REPLACE(COALESCE(
                 SUBSTRING(ht.text, hr.statement_start_offset / 2 + 1,
                     (CASE WHEN hr.statement_end_offset = -1 THEN DATALENGTH(ht.text) ELSE hr.statement_end_offset END
                      - hr.statement_start_offset) / 2 + 1), ht.text, hct.text), NCHAR(13), N' '), NCHAR(10), N' '), 1000) END AS head_sql
FROM J
LEFT JOIN msdb.dbo.sysjobs AS jb ON jb.job_id = J.job_id
LEFT JOIN sys.dm_exec_requests AS r ON r.session_id = J.session_id
OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) AS jt
LEFT JOIN Head AS h ON h.job_session_id = J.session_id AND h.rn = 1
LEFT JOIN sys.dm_exec_sessions AS hs ON hs.session_id = h.head_session_id AND h.chain_depth > 0
LEFT JOIN sys.dm_exec_requests AS hr ON hr.session_id = h.head_session_id AND h.chain_depth > 0
OUTER APPLY sys.dm_exec_sql_text(hr.sql_handle) AS ht
LEFT JOIN sys.dm_exec_connections AS hc ON hc.session_id = h.head_session_id AND h.chain_depth > 0 AND hr.session_id IS NULL
OUTER APPLY sys.dm_exec_sql_text(hc.most_recent_sql_handle) AS hct;
GO

CREATE OR ALTER VIEW mon.vw_JobHealth
AS
SELECT p.job_id, p.job_name, p.job_type, p.max_hours_since_success,
       /* [5.9] Ola jobs count only when ola_enabled = 1 */
       CONVERT(bit, CASE WHEN g.ola_on = 0 AND mon.fn_IsOlaJob(p.job_type, p.auto_discovered) = 1 THEN 0
                         ELSE p.is_monitored END) AS is_monitored,
       j.enabled AS agent_enabled,
       lr.run_status AS last_run_status, lr.run_start_utc AS last_run_utc, lr.duration_s AS last_duration_s,
       lr.message AS last_message, ls.last_success_utc, bl.median_s, bl.successful_runs,
       CASE
           WHEN j.job_id IS NULL THEN 'NOT_FOUND'
           WHEN p.is_monitored = 0 OR (g.ola_on = 0 AND mon.fn_IsOlaJob(p.job_type, p.auto_discovered) = 1) THEN 'NOT_MONITORED'
           WHEN j.enabled = 0 THEN 'DISABLED'
           WHEN lr.run_status IN (0, 3) THEN 'FAILED'
           WHEN ls.last_success_utc IS NULL THEN 'NEVER_SUCCEEDED'
           WHEN DATEDIFF(MINUTE, ls.last_success_utc, SYSUTCDATETIME()) > p.max_hours_since_success * 60 THEN 'OVERDUE'
           ELSE 'OK'
       END AS health_status
FROM mon.JobPolicy AS p
CROSS JOIN (SELECT ISNULL(MAX(CASE WHEN x.setting_name = 'ola_enabled'
                                   THEN TRY_CONVERT(int, x.setting_value) END), 0) AS ola_on
            FROM mon.Setting AS x) AS g
LEFT JOIN msdb.dbo.sysjobs AS j ON j.job_id = p.job_id
OUTER APPLY (SELECT TOP (1) r.run_status, r.run_start_utc, r.duration_s, r.message
             FROM mon.AgentJobRun AS r WHERE r.job_id = p.job_id
             ORDER BY r.run_start_utc DESC, r.instance_id DESC) AS lr
OUTER APPLY (SELECT MAX(r.run_start_utc) AS last_success_utc
             FROM mon.AgentJobRun AS r WHERE r.job_id = p.job_id AND r.run_status = 1) AS ls
LEFT JOIN mon.vw_JobDurationBaseline AS bl ON bl.job_id = p.job_id;
GO

CREATE OR ALTER VIEW mon.vw_ActiveIssues
AS
SELECT i.issue_id, i.severity, i.category, i.database_name, i.title, i.detail, i.issue_key,
       i.is_event, i.is_muted, i.first_seen_utc, i.last_seen_utc,
       DATEDIFF(MINUTE, i.first_seen_utc, SYSUTCDATETIME()) AS open_minutes,
       i.alert_sent_utc, i.alert_severity,
       i.ack_utc, i.ack_by, i.ack_note,
       CASE WHEN i.is_muted = 1 THEN 'MUTED' WHEN i.ack_utc IS NOT NULL THEN 'ACKNOWLEDGED' ELSE 'NEW' END AS workflow_state
FROM mon.Issue AS i
WHERE i.is_active = 1;
GO

CREATE OR ALTER VIEW mon.vw_RecentChanges
AS
SELECT c.change_id, c.change_utc, c.change_type, c.old_severity, c.new_severity, c.alert_status,
       i.category, i.database_name, i.title, i.issue_key, i.is_event
FROM mon.IssueChange AS c
JOIN mon.Issue AS i ON i.issue_id = c.issue_id
WHERE c.change_utc >= DATEADD(DAY, -7, SYSUTCDATETIME());
GO

CREATE OR ALTER VIEW mon.vw_BlockingNow
AS
SELECT e.episode_id, e.head_session_id, e.head_login, e.head_host, e.head_program, e.head_status,
       e.head_open_tran_count, e.head_tran_begin_utc,
       DATEDIFF(SECOND, e.blocked_since_utc, e.last_seen_utc) AS duration_s,
       e.max_blocked_count, e.top_wait_type, e.top_wait_resource, e.databases_affected,
       e.head_sql, e.head_input_buffer, e.blocked_sql_sample,
       s.session_id AS blocked_session_id, s.blocking_session_id, s.chain_level, s.wait_type, s.wait_ms,
       s.wait_resource, s.login_name, s.host_name, s.program_name, s.statement_text
FROM mon.BlockingEpisode AS e
LEFT JOIN mon.BlockingSample AS s
       ON s.episode_id = e.episode_id
      AND s.sample_utc = (SELECT MAX(x.sample_utc) FROM mon.BlockingSample AS x WHERE x.episode_id = e.episode_id)
WHERE e.is_open = 1;
GO

/* [rev 5.3] Close open issues whose check is switched off - immediately, silently (no RESOLVED mail).
   Called by the engine, the digest, the alert sender, usp_SetCheck and the PowerShell editor (APPLY). */
CREATE OR ALTER PROCEDURE mon.usp_CloseDisabledIssues
    @Closed        int = NULL OUTPUT,
    @LockTimeoutMs int = 30000
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @now datetime2(0) = SYSUTCDATETIME(), @lock int;
    DECLARE @chg TABLE(issue_id bigint, old_sev varchar(10));
    SET @Closed = 0;

    EXEC @lock = sys.sp_getapplock @Resource = N'mon_IssueMerge', @LockMode = 'Exclusive',
                                   @LockOwner = 'Session', @LockTimeout = @LockTimeoutMs;
    IF @lock < 0 RETURN;                                   /* engine busy: it will do the same at its merge */
    BEGIN TRY
        UPDATE t
           SET t.is_active = 0, t.resolved_utc = @now, t.close_type = 'DISABLED'
        OUTPUT inserted.issue_id, deleted.severity INTO @chg(issue_id, old_sev)
        FROM mon.Issue AS t
        WHERE t.is_active = 1 AND mon.fn_IsCheckEnabled(t.issue_key, t.database_name) = 0;

        INSERT mon.IssueChange(issue_id, change_type, old_severity, new_severity, change_utc, alert_status, alert_utc)
        SELECT c.issue_id, 'EXPIRED', c.old_sev, NULL, @now, 'SKIPPED', @now FROM @chg AS c;
        SET @Closed = @@ROWCOUNT;
    END TRY
    BEGIN CATCH
        EXEC sys.sp_releaseapplock @Resource = N'mon_IssueMerge', @LockOwner = 'Session';
        THROW;
    END CATCH;
    EXEC sys.sp_releaseapplock @Resource = N'mon_IssueMerge', @LockOwner = 'Session';
END;
GO

/* =============================================================================
   SECTION 8  -  ISSUE ENGINE
   @Scope = 'ALL'       every check (full cycle, every 5 min)
          = 'BLOCKING'  blocking only (every sample, 30 s)
          = 'WATCHDOG'  engine heartbeat only (digest job, hourly)
   A category is auto-resolved only when its check ran successfully in this
   pass AND the collector feeding it succeeded on its last attempt, so a
   broken collector never produces false "RESOLVED" mail.
   ============================================================================= */
CREATE OR ALTER PROCEDURE mon.usp_EvaluateIssues
    @Scope varchar(10) = 'ALL'
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT OFF;
    SET LOCK_TIMEOUT 5000;
    SET DEADLOCK_PRIORITY LOW;

    DECLARE @now datetime2(0) = SYSUTCDATETIME(), @started datetime2(3) = SYSUTCDATETIME();
    DECLARE @tz nvarchar(100)   = ISNULL(mon.fn_Setting('display_time_zone'), N'Eastern Standard Time'),
            @grace int          = ISNULL(mon.fn_SettingInt('resolve_grace_minutes'), 10),
            @lookback int       = ISNULL(mon.fn_SettingInt('event_lookback_hours'), 24),
            @blk_min int        = ISNULL(mon.fn_SettingInt('blocking_alert_minutes'), 10),
            @lq_warn int        = ISNULL(mon.fn_SettingInt('long_query_warn_minutes'), 30),
            @lq_crit int        = ISNULL(mon.fn_SettingInt('long_query_crit_minutes'), 120),
            @lq_ex_agent bit    = ISNULL(mon.fn_SettingInt('long_query_exclude_agent'), 1),
            @ot_warn int        = ISNULL(mon.fn_SettingInt('open_tran_warn_minutes'), 15),
            @ot_crit int        = ISNULL(mon.fn_SettingInt('open_tran_crit_minutes'), 60),
            @jd_factor decimal(9,2) = ISNULL(TRY_CONVERT(decimal(9,2), mon.fn_Setting('job_duration_factor')), 2.0),
            @jd_min int         = ISNULL(mon.fn_SettingInt('job_duration_min_minutes'), 15),
            @jb_min int         = ISNULL(mon.fn_SettingInt('job_blocked_minutes'), 5),
            @log_warn int       = ISNULL(mon.fn_SettingInt('log_used_warn_pct'), 80),
            @log_crit int       = ISNULL(mon.fn_SettingInt('log_used_crit_pct'), 90),
            @st_warn int        = ISNULL(mon.fn_SettingInt('storage_free_warn_pct'), 15),
            @st_crit int        = ISNULL(mon.fn_SettingInt('storage_free_crit_pct'), 10),
            @fmax int           = ISNULL(mon.fn_SettingInt('file_near_max_pct'), 90),
            @vlf int            = ISNULL(mon.fn_SettingInt('vlf_warn_count'), 1000),
            @tdb int            = ISNULL(mon.fn_SettingInt('tempdb_used_warn_pct'), 80),
            @cpu_warn int       = ISNULL(mon.fn_SettingInt('cpu_warn_pct'), 85),
            @cpu_crit int       = ISNULL(mon.fn_SettingInt('cpu_crit_pct'), 95),
            @io_ms int          = ISNULL(mon.fn_SettingInt('io_latency_warn_ms'), 50),
            @io_min int         = ISNULL(mon.fn_SettingInt('io_latency_min_ios'), 1000),
            @login_warn int     = ISNULL(mon.fn_SettingInt('failed_login_warn_per_hour'), 25),
            @dl_sev varchar(10) = ISNULL(NULLIF(mon.fn_Setting('deadlock_severity'), N''), 'WARNING'),
            @dl_storm int       = ISNULL(mon.fn_SettingInt('deadlock_storm_per_hour'), 10),
            @stuck_h int        = ISNULL(mon.fn_SettingInt('rds_task_stuck_hours'), 4),
            @stale int          = ISNULL(mon.fn_SettingInt('collector_stale_minutes'), 15);

    IF @dl_sev NOT IN ('CRITICAL', 'WARNING') SET @dl_sev = 'WARNING';

    CREATE TABLE #Issue
    (
        issue_key     nvarchar(400)  NOT NULL PRIMARY KEY,
        category      varchar(40)    NOT NULL,
        severity      varchar(10)    NOT NULL,
        is_event      bit            NOT NULL,
        database_name sysname        NULL,
        title         nvarchar(400)  NOT NULL,
        detail        nvarchar(4000) NULL,
        ref_id        bigint         NULL,
        event_utc     datetime2(0)   NULL,
        first_seen    datetime2(0)   NULL,          /* optional: real start (e.g. blocking episode start) */
        is_muted      bit            NOT NULL DEFAULT (0)
    );
    CREATE TABLE #Scope(category varchar(40) NOT NULL PRIMARY KEY);
    CREATE TABLE #EvalError(check_name varchar(40), error_message nvarchar(2000));

    /* Components whose LAST attempt succeeded. */
    SELECT component_name INTO #CompOk
    FROM mon.ComponentStatus
    WHERE last_success_utc IS NOT NULL AND last_success_utc >= last_attempt_utc;

    /* ======================= BLOCKING ======================= */
    IF @Scope IN ('ALL', 'BLOCKING')
    BEGIN
    BEGIN TRY
        INSERT #Issue(issue_key, category, severity, is_event, database_name, title, detail, ref_id, first_seen)
        SELECT CONCAT(N'BLOCKING:', e.episode_id), 'BLOCKING', 'CRITICAL', 0, e.head_database,
               LEFT(CONCAT(N'Blocking ', mon.fn_Duration(DATEDIFF(SECOND, e.blocked_since_utc, e.last_seen_utc)),
                      N' - session ', e.head_session_id, N' (', ISNULL(e.head_login, N'?'), N') blocking ',
                      e.max_blocked_count, N' session(s)',
                      CASE WHEN e.databases_affected IS NOT NULL THEN CONCAT(N' in ', e.databases_affected) END), 400),
               LEFT(CONCAT(
                   CASE WHEN e.head_status = N'sleeping' AND ISNULL(e.head_open_tran_count, 0) > 0
                        THEN N'DIAGNOSIS: head blocker is IDLE inside an open transaction (application did not COMMIT/ROLLBACK). ' END,
                   N'Head: status=', ISNULL(e.head_status, N'?'),
                   N', open_tran=', ISNULL(CONVERT(nvarchar(10), e.head_open_tran_count), N'?'),
                   CASE WHEN e.head_tran_begin_utc IS NOT NULL
                        THEN CONCAT(N' since ', mon.fn_FmtLocal(e.head_tran_begin_utc, @tz),
                                    N' (', mon.fn_Duration(DATEDIFF(SECOND, e.head_tran_begin_utc, @now)), N')') END,
                   N', host=', ISNULL(e.head_host, N'?'), N', program=', ISNULL(e.head_program, N'?'),
                   N' | Wait: ', ISNULL(e.top_wait_type, N'?'), N' on ', ISNULL(e.top_wait_resource, N'?'),
                   N', longest wait ', mon.fn_Duration(e.max_wait_ms / 1000),
                   N' | Head SQL: ', LEFT(COALESCE(e.head_input_buffer, e.head_sql, N'(not available)'), 1200),
                   N' | Blocked SQL: ', LEFT(ISNULL(e.blocked_sql_sample, N'(not available)'), 800)), 4000),
               e.episode_id, e.blocked_since_utc
        FROM mon.BlockingEpisode AS e
        WHERE e.is_open = 1
          AND DATEDIFF(SECOND, e.blocked_since_utc, e.last_seen_utc) >= @blk_min * 60;

        IF EXISTS (SELECT 1 FROM #CompOk WHERE component_name = 'BLOCKING')
            INSERT #Scope VALUES ('BLOCKING');
    END TRY
    BEGIN CATCH
        INSERT #EvalError VALUES ('BLOCKING', ERROR_MESSAGE());
    END CATCH;
    END;

    /* ======================= WATCHDOG ======================= */
    IF @Scope IN ('ALL', 'WATCHDOG')
    BEGIN
    BEGIN TRY
        DECLARE @last_cycle datetime2(3) = (SELECT last_success_utc FROM mon.ComponentStatus WHERE component_name = 'ENGINE_CYCLE');
        IF @Scope = 'WATCHDOG'
           AND (@last_cycle IS NULL OR @last_cycle < DATEADD(MINUTE, -@stale, @now))
            INSERT #Issue(issue_key, category, severity, is_event, title, detail)
            VALUES (N'ENGINE_STALE', 'ENGINE', 'CRITICAL', 0,
                    N'Monitoring engine is not running (no successful cycle)',
                    CONCAT(N'Last successful full cycle: ', ISNULL(mon.fn_FmtLocal(@last_cycle, @tz), N'never'),
                           N'. Check SQL Agent job "MON - Engine" (history, owner, enabled) and mon.EngineRun.'));
        /* [rev 5.4] an install/upgrade that failed or never finished leaves the engine paused */
        IF @Scope = 'WATCHDOG' AND OBJECT_ID(N'mon.ReleaseHistory', N'U') IS NOT NULL
            INSERT #Issue(issue_key, category, severity, is_event, title, detail)
            SELECT TOP (1) N'MON_RELEASE', 'ENGINE', 'CRITICAL', 0,
                   CONCAT(N'Monitoring release ', r.version, N' is ', r.status, N' - engine may be paused'),
                   CONCAT(N'Started ', mon.fn_FmtLocal(r.started_utc, @tz), N' by ', r.installed_by,
                          N'; self-test errors: ', ISNULL(CONVERT(nvarchar(10), r.selftest_errors), N'n/a'),
                          N'. Run EXEC OPS.mon.usp_SelfTest; fix the errors and re-run the installer.')
            FROM mon.ReleaseHistory AS r
            WHERE r.release_id = (SELECT MAX(release_id) FROM mon.ReleaseHistory)
              AND (r.status = 'FAILED' OR (r.status = 'INSTALLING' AND r.started_utc < DATEADD(MINUTE, -30, @now)));
        INSERT #Scope VALUES ('ENGINE');
    END TRY
    BEGIN CATCH
        INSERT #EvalError VALUES ('WATCHDOG', ERROR_MESSAGE());
    END CATCH;
    END;

    IF @Scope = 'ALL'
    BEGIN
        /* ======================= DATABASE STATE / CAPACITY / CONFIG ======================= */
        BEGIN TRY
            INSERT #Issue(issue_key, category, severity, is_event, database_name, title, detail)
            SELECT CONCAT(N'DBSTATE:', s.database_name), 'DATABASE',
                   CASE WHEN s.is_present = 0 THEN 'WARNING'
                        WHEN s.state_desc <> N'ONLINE' THEN 'CRITICAL' ELSE 'WARNING' END, 0, s.database_name,
                   CASE WHEN s.is_present = 0 THEN CONCAT(N'Database ', s.database_name, N' no longer exists')
                        WHEN s.state_desc <> N'ONLINE' THEN CONCAT(N'Database ', s.database_name, N' is ', s.state_desc)
                        ELSE CONCAT(N'Database ', s.database_name, N' is in ', s.user_access_desc, N' mode') END,
                   CASE WHEN s.is_present = 0
                        THEN CONCAT(N'Dropped or renamed. If intentional: EXEC OPS.mon.usp_SetCheck @Database = N''', s.database_name, N''', @Check = ''MONITORED'', @Enabled = 0;')
                        ELSE CONCAT(N'recovery=', s.recovery_model, N', log_reuse_wait=', ISNULL(s.log_reuse_wait_desc, N'?')) END
            FROM mon.DatabaseStatus AS s
            JOIN mon.DatabaseCheck AS p ON p.database_name = s.database_name AND p.monitored = 1
            WHERE s.is_present = 0 OR s.state_desc <> N'ONLINE' OR s.user_access_desc = N'SINGLE_USER';

            INSERT #Issue(issue_key, category, severity, is_event, database_name, title, detail)
            SELECT CONCAT(N'LOGUSED:', s.database_name), 'CAPACITY',
                   CASE WHEN s.log_used_pct >= @log_crit THEN 'CRITICAL' ELSE 'WARNING' END, 0, s.database_name,
                   CONCAT(N'Transaction log ', CONVERT(decimal(9,1), s.log_used_pct), N'% full in ', s.database_name),
                   CONCAT(N'Log size ', CONVERT(decimal(19,1), s.log_size_mb / 1024.0), N' GB; log_reuse_wait=',
                          ISNULL(s.log_reuse_wait_desc, N'?'), N'; generated since last log backup ',
                          ISNULL(CONVERT(nvarchar(30), CONVERT(decimal(19,0), s.log_since_backup_mb)), N'?'), N' MB.',
                          CASE s.log_reuse_wait_desc
                               WHEN N'ACTIVE_TRANSACTION' THEN N' Look for a long open transaction (see OPEN_TRAN issues).'
                               WHEN N'LOG_BACKUP' THEN N' Log backups are not keeping up.'
                               WHEN N'REPLICATION' THEN N' Replication/CDC log reader is behind.' ELSE N'' END)
            FROM mon.DatabaseStatus AS s
            WHERE s.is_present = 1 AND s.state_desc = N'ONLINE' AND s.log_used_pct >= @log_warn;

            INSERT #Issue(issue_key, category, severity, is_event, database_name, title, detail)
            SELECT CONCAT(N'VLF:', s.database_name), 'CAPACITY', 'WARNING', 0, s.database_name,
                   CONCAT(N'High VLF count (', s.vlf_total, N') in ', s.database_name),
                   N'Slow recovery/restore and log backups. Fix: shrink the log in a quiet window and regrow in large fixed increments (e.g. 8 GB).'
            FROM mon.DatabaseStatus AS s
            WHERE s.is_present = 1 AND s.vlf_total >= @vlf;

            INSERT #Issue(issue_key, category, severity, is_event, database_name, title, detail)
            SELECT CONCAT(N'FILEMAX:', s.database_name), 'CAPACITY', 'CRITICAL', 0, s.database_name,
                   CONCAT(N'File ', s.max_file_name, N' is at ', s.max_file_pct_of_maxsize, N'% of MAXSIZE (', s.database_name, N')'),
                   N'The file will stop growing at MAXSIZE -> error 1105/9002. Raise MAXSIZE or free space.'
            FROM mon.DatabaseStatus AS s
            WHERE s.is_present = 1 AND s.max_file_pct_of_maxsize >= @fmax;

            INSERT #Issue(issue_key, category, severity, is_event, database_name, title, detail)
            SELECT CASE WHEN v.prop = N'query_store' THEN CONCAT(N'QSTORE:', s.database_name)
                        ELSE CONCAT(N'CONFIG:', s.database_name, N':', v.prop) END, 'CONFIG', 'WARNING', 0, s.database_name,
                   CONCAT(s.database_name, N': ', v.msg), v.fix
            FROM mon.DatabaseStatus AS s
            CROSS APPLY (VALUES
                (N'auto_close',  CASE WHEN s.is_auto_close_on = 1 THEN N'AUTO_CLOSE is ON' END,
                                 N'ALTER DATABASE ... SET AUTO_CLOSE OFF;'),
                (N'auto_shrink', CASE WHEN s.is_auto_shrink_on = 1 THEN N'AUTO_SHRINK is ON' END,
                                 N'ALTER DATABASE ... SET AUTO_SHRINK OFF;'),
                (N'page_verify', CASE WHEN s.page_verify <> N'CHECKSUM' THEN CONCAT(N'PAGE_VERIFY is ', s.page_verify) END,
                                 N'ALTER DATABASE ... SET PAGE_VERIFY CHECKSUM; (protects only pages written afterwards)'),
                (N'query_store', CASE WHEN s.qs_desired_state = N'READ_WRITE' AND s.qs_actual_state = N'READ_ONLY'
                                      THEN CONCAT(N'Query Store forced READ_ONLY (reason ', s.qs_readonly_reason, N')') END,
                                 N'Reason 65536 = MAX_STORAGE_SIZE_MB reached: raise the limit or purge, then SET QUERY_STORE (OPERATION_MODE = READ_WRITE).')
            ) AS v(prop, msg, fix)
            WHERE s.is_present = 1 AND s.state_desc = N'ONLINE' AND v.msg IS NOT NULL;

            /* Drift against the accepted baseline. */
            INSERT #Issue(issue_key, category, severity, is_event, database_name, title, detail)
            SELECT CONCAT(N'DRIFT:', b.database_name, N':', b.property_name), 'CONFIG', 'WARNING', 0, b.database_name,
                   LEFT(CONCAT(b.database_name, N': ', b.property_name, N' changed from ', ISNULL(b.baseline_value, N'NULL'),
                          N' to ', ISNULL(c.property_value, N'NULL')), 400),
                   CONCAT(N'Baseline accepted ', mon.fn_FmtLocal(b.accepted_utc, @tz), N' by ', b.accepted_by,
                          N'. If intended: EXEC OPS.mon.usp_AcceptConfigBaseline @DatabaseName = N''', b.database_name, N''';')
            FROM mon.DatabaseConfigBaseline AS b
            JOIN mon.DatabaseStatus AS s ON s.database_name = b.database_name AND s.is_present = 1 AND s.state_desc = N'ONLINE'
            CROSS APPLY (SELECT CASE b.property_name
                                    WHEN 'recovery_model'      THEN CONVERT(nvarchar(256), s.recovery_model)
                                    WHEN 'compatibility_level' THEN CONVERT(nvarchar(256), s.compatibility_level)
                                    WHEN 'owner_name'          THEN CONVERT(nvarchar(256), s.owner_name)
                                    WHEN 'page_verify'         THEN CONVERT(nvarchar(256), s.page_verify)
                                    WHEN 'auto_close'          THEN CONVERT(nvarchar(256), s.is_auto_close_on)
                                    WHEN 'auto_shrink'         THEN CONVERT(nvarchar(256), s.is_auto_shrink_on)
                                    WHEN 'read_only'           THEN CONVERT(nvarchar(256), s.is_read_only)
                                    WHEN 'rcsi'                THEN CONVERT(nvarchar(256), s.is_rcsi_on)
                                    WHEN 'snapshot_isolation'  THEN CONVERT(nvarchar(256), s.snapshot_isolation)
                                    WHEN 'user_access'         THEN CONVERT(nvarchar(256), s.user_access_desc)
                                END AS property_value) AS c
            WHERE ISNULL(b.baseline_value, N'~') <> ISNULL(c.property_value, N'~');

            IF EXISTS (SELECT 1 FROM #CompOk WHERE component_name = 'DATABASE_STATE')
                INSERT #Scope VALUES ('DATABASE'), ('CONFIG');
        END TRY
        BEGIN CATCH
            INSERT #EvalError VALUES ('DATABASE', ERROR_MESSAGE());
        END CATCH;

        /* ======================= BACKUPS / CHECKDB / RDS TASKS ======================= */
        BEGIN TRY
            INSERT #Issue(issue_key, category, severity, is_event, database_name, title, detail)
            SELECT CONCAT(N'BACKUP:', v.btype, N':', h.database_name), 'BACKUP', v.sev, 0, h.database_name,
                   CONCAT(v.btype, N' backup ', v.st, N': ', h.database_name,
                          CASE WHEN v.age_min IS NOT NULL THEN CONCAT(N' (last ', mon.fn_Duration(v.age_min * 60), N' ago)') END),
                   CONCAT(N'SLA ', mon.fn_Duration(v.sla_min * 60), N'; last ', ISNULL(mon.fn_FmtLocal(v.last_utc, @tz), N'never'),
                          N' via ', ISNULL(v.src, N'-'), N'; recovery=', ISNULL(h.recovery_model, N'?'),
                          CASE WHEN v.st = 'CHAIN_BROKEN' THEN N'. Log chain broken: take a FULL (or DIFF) backup now to restart the chain.' END)
            FROM mon.vw_BackupHealth AS h
            CROSS APPLY (VALUES
                ('FULL', h.full_status, h.full_age_min, h.full_max_age_minutes, h.full_finish_utc, h.full_source,
                 CASE WHEN h.full_status IN ('MISSING', 'OVERDUE') THEN 'CRITICAL' END),
                ('DIFF', h.diff_status, h.diff_age_min, h.diff_max_age_minutes, h.effective_data_utc, h.effective_data_source,
                 CASE WHEN h.diff_status IN ('MISSING', 'OVERDUE') THEN 'CRITICAL' END),
                ('LOG',  h.log_status, h.log_age_min, h.log_max_age_minutes, h.log_finish_utc, h.log_source,
                 CASE WHEN h.log_status IN ('MISSING', 'OVERDUE', 'CHAIN_BROKEN') THEN 'CRITICAL' END)
            ) AS v(btype, st, age_min, sla_min, last_utc, src, sev)
            WHERE v.sev IS NOT NULL;

            INSERT #Issue(issue_key, category, severity, is_event, database_name, title, detail)
            SELECT CONCAT(N'CHECKDB:', h.database_name), 'INTEGRITY',   /* [5.6.4] database integrity, not a backup */
                   CASE WHEN h.checkdb_age_hours > h.checkdb_max_age_days * 24 * ISNULL(mon.fn_SettingInt('checkdb_crit_factor'), 4)
                        THEN 'CRITICAL' ELSE 'WARNING' END, 0, h.database_name,
                   CONCAT(N'No clean CHECKDB ', CASE WHEN h.checkdb_status = 'NEVER' THEN N'ever recorded'
                          ELSE CONCAT(N'for ', mon.fn_Duration(h.checkdb_age_hours * 3600)) END, N': ', h.database_name),
                   CONCAT(N'SLA ', h.checkdb_max_age_days, N' days; last known good ', ISNULL(CONVERT(nvarchar(16), mon.fn_UtcToLocal(h.last_checkdb_utc, @tz), 120), N'never'),
                          N'. Check the DatabaseIntegrityCheck job.')
            FROM mon.vw_BackupHealth AS h
            WHERE h.checkdb_status IN ('NEVER', 'OVERDUE');

            INSERT #Issue(issue_key, category, severity, is_event, database_name, title, detail, event_utc)
            SELECT CONCAT(N'RDSTASK:', r.task_id), 'BACKUP', 'CRITICAL', 1, r.database_name,
                   CONCAT(N'RDS native ', r.task_type, N' task ', r.task_id, N' ', r.lifecycle, N': ', ISNULL(r.database_name, N'?')),
                   LEFT(CONCAT(N'Created ', mon.fn_FmtLocal(r.created_utc, @tz), N'; S3=', ISNULL(r.s3_object_arn, N'-'),
                               N'; info: ', ISNULL(r.task_info, N'')), 4000),
                   r.created_utc
            FROM mon.RdsTask AS r
            WHERE r.task_type IN (N'BACKUP_DB', N'BACKUP_DB_DIFFERENTIAL')
              AND r.lifecycle IN (N'ERROR', N'CANCELLED')
              AND r.created_utc >= DATEADD(HOUR, -@lookback, @now);

            INSERT #Issue(issue_key, category, severity, is_event, database_name, title, detail)
            SELECT CONCAT(N'RDSSTUCK:', r.task_id), 'BACKUP', 'WARNING', 0, r.database_name,
                   CONCAT(N'RDS ', r.task_type, N' task ', r.task_id, N' stuck ', mon.fn_Duration(DATEDIFF(SECOND, r.created_utc, @now)),
                          N': ', ISNULL(r.database_name, N'?')),
                   CONCAT(N'lifecycle=', r.lifecycle, N'; ', ISNULL(CONVERT(nvarchar(20), r.percent_complete), N'?'), N'% complete')
            FROM mon.RdsTask AS r
            WHERE r.lifecycle IN (N'CREATED', N'IN_PROGRESS')
              AND r.created_utc < DATEADD(HOUR, -@stuck_h, @now);

            /* Retention / inventory (from the latest daily snapshot - cheap). */
            INSERT #Issue(issue_key, category, severity, is_event, database_name, title, detail)
            SELECT CONCAT(N'RETENTION:', r.backup_type, N':', r.database_name), 'BACKUP',
                   CASE WHEN r.status = 'GAPS' THEN 'CRITICAL' ELSE 'WARNING' END, 0, r.database_name,
                   CASE r.status
                        WHEN 'NONE'  THEN CONCAT(N'No ', r.backup_type, N' backups recorded: ', r.database_name)
                        WHEN 'SHORT' THEN CONCAT(r.backup_type, N' backup history only ', r.retention_days, N' of ', r.target_days,
                                                 N' days: ', r.database_name)
                        WHEN 'POLICY' THEN CONCAT(r.backup_type, N' storage lifecycle (', r.storage_days, N' d) is shorter than required retention (',
                                                  r.target_days, N' d): ', r.database_name)
                        ELSE CONCAT(N'LOG backup chain broken after the last FULL (', r.open_breaks,
                                    N' LSN break(s)) - point-in-time restore not possible until a new FULL: ', r.database_name) END,
                   CONCAT(N'Snapshot ', CONVERT(nvarchar(10), r.snapshot_date, 120), N': ', r.backup_count, N' backups, oldest ',
                          ISNULL(mon.fn_FmtLocal(r.oldest_utc, @tz), N'-'), N', newest ', ISNULL(mon.fn_FmtLocal(r.newest_utc, @tz), N'-'),
                          N', source ', ISNULL(r.source_name, N'-'),
                          N'. Target: mon.DatabaseCheck.retention_days (default setting backup_retention_target_days).')
            FROM mon.BackupInventoryDaily AS r
            WHERE r.snapshot_date = (SELECT MAX(snapshot_date) FROM mon.BackupInventoryDaily)
              AND r.status IN ('NONE', 'SHORT', 'GAPS', 'POLICY')
              AND (r.status <> 'GAPS' OR ISNULL(r.open_breaks, 0) > 0);   /* [5.12.1] snapshots before 5.12.1 counted old gaps */

            IF EXISTS (SELECT 1 FROM #CompOk WHERE component_name = 'BACKUPS')
               AND EXISTS (SELECT 1 FROM #CompOk WHERE component_name = 'DATABASE_STATE')
                INSERT #Scope VALUES ('BACKUP'), ('INTEGRITY');
        END TRY
        BEGIN CATCH
            INSERT #EvalError VALUES ('BACKUP', ERROR_MESSAGE());
        END CATCH;

        /* ======================= SQL AGENT ======================= */
        BEGIN TRY
            /* Failures: active while the job's LAST outcome failed, or it failed in the last 30 min
               (guarantees a fail-then-succeed between two cycles is still reported once). */
            ;WITH F AS
            (
                SELECT f.job_id, f.job_name, f.run_status, f.run_start_utc, f.failed_step_id, f.failed_step_name, f.message,
                       ROW_NUMBER() OVER (PARTITION BY f.job_id ORDER BY f.run_start_utc DESC, f.instance_id DESC) AS rn,
                       SUM(CASE WHEN f.run_start_utc >= DATEADD(HOUR, -@lookback, @now) THEN 1 ELSE 0 END) OVER (PARTITION BY f.job_id) AS fails
                FROM mon.AgentFailure AS f
                /* not only the event window: a job whose LAST run failed stays open until it succeeds (max N days) */
                /* [5.7] default 0 = no age limit: an unscheduled job that failed 7+ days ago is still failed */
                WHERE f.run_start_utc >= DATEADD(DAY, -ISNULL(NULLIF(mon.fn_SettingInt('job_failure_max_age_days'), 0), 36500), @now)
                  /* the engine itself: cancel by the installer / error 2801 after a redeploy are expected;
                     real engine outages are caught by the ENGINE_STALE watchdog */
                  AND NOT (f.job_name LIKE N'MON - Engine%' AND (f.run_status = 3 OR ISNULL(f.message, N'') LIKE N'%Error 2801%'))
            )
            INSERT #Issue(issue_key, category, severity, is_event, title, detail, event_utc)
            SELECT CONCAT(N'JOBFAIL:', F.job_id), 'AGENT', 'CRITICAL', 0,
                   LEFT(CONCAT(N'Job ', CASE WHEN F.run_status = 3 THEN N'cancelled' ELSE N'failed' END, N': ', F.job_name,
                          CASE WHEN F.fails > 1 THEN CONCAT(N' (', F.fails, N' failures in ', @lookback, N'h)') END), 400),
                   LEFT(CONCAT(N'Last failure ', mon.fn_FmtLocal(F.run_start_utc, @tz),
                               N' (', mon.fn_Duration(DATEDIFF(SECOND, F.run_start_utc, @now)), N' ago; no successful run since)',
                               N'; step ', ISNULL(CONVERT(nvarchar(10), F.failed_step_id), N'?'), N' "', ISNULL(F.failed_step_name, N'(job outcome)'),
                               N'": ', ISNULL(mon.fn_CleanAgentMessage(F.message), N'')), 4000),
                   F.run_start_utc
            FROM F
            OUTER APPLY (SELECT TOP (1) r.run_status FROM mon.AgentJobRun AS r
                         WHERE r.job_id = F.job_id ORDER BY r.run_start_utc DESC, r.instance_id DESC) AS last_run
            WHERE F.rn = 1
              AND (last_run.run_status IN (0, 3) OR F.run_start_utc >= DATEADD(MINUTE, -30, @now))
              /* [5.7] deleted or disabled job: nothing left to fix -> resolves */
              AND EXISTS (SELECT 1 FROM msdb.dbo.sysjobs AS sj WHERE sj.job_id = F.job_id AND sj.enabled = 1);

            INSERT #Issue(issue_key, category, severity, is_event, title, detail)
            SELECT CONCAT(N'JOBSLA:', j.job_id), 'AGENT',
                   CASE WHEN j.health_status IN ('OVERDUE', 'NEVER_SUCCEEDED') THEN 'CRITICAL' ELSE 'WARNING' END, 0,
                   CONCAT(N'Maintenance job ', j.health_status, N': ', j.job_name),
                   CONCAT(N'Type ', j.job_type, N'; SLA ', j.max_hours_since_success, N'h; last success ',
                          ISNULL(mon.fn_FmtLocal(j.last_success_utc, @tz), N'never'), N'; last run ',
                          ISNULL(mon.fn_FmtLocal(j.last_run_utc, @tz), N'never'))
            FROM mon.vw_JobHealth AS j
            WHERE j.is_monitored = 1
              AND j.health_status IN ('OVERDUE', 'NEVER_SUCCEEDED', 'DISABLED', 'NOT_FOUND');

            /* Running jobs vs 30-day median. [5.6.2] RDS: msdb.dbo.syssessions is not readable (Msg 229), so the
               running list comes from the Agent job-step sessions (VIEW SERVER STATE), plus sysjobactivity rows
               started in the last 2 days and not stopped (covers non-T-SQL steps). */
            CREATE TABLE #Running(job_id uniqueidentifier, start_utc datetime2(0));
            INSERT #Running
            SELECT j.job_id, MIN(j.start_utc)
            FROM (SELECT TRY_CONVERT(uniqueidentifier, TRY_CONVERT(binary(16),
                             SUBSTRING(s.program_name, CHARINDEX(N'(Job 0x', s.program_name) + 5, 34), 1)) AS job_id,
                         mon.fn_ServerToUtc(s.login_time) AS start_utc
                  FROM sys.dm_exec_sessions AS s
                  WHERE s.program_name LIKE N'SQLAgent - TSQL JobStep (Job 0x%') AS j
            WHERE j.job_id IS NOT NULL
            GROUP BY j.job_id;
            BEGIN TRY
                INSERT #Running
                EXEC sys.sp_executesql N'
                    SELECT ja.job_id, MIN(mon.fn_ServerToUtc(ja.start_execution_date))
                    FROM msdb.dbo.sysjobactivity AS ja
                    WHERE ja.start_execution_date >= DATEADD(DAY, -2, GETDATE())
                      AND ja.stop_execution_date IS NULL
                    GROUP BY ja.job_id;';
                /* keep one row per job (earliest start) */
                ;WITH d AS (SELECT *, ROW_NUMBER() OVER (PARTITION BY job_id ORDER BY start_utc) AS rn FROM #Running)
                DELETE FROM d WHERE rn > 1;
            END TRY
            BEGIN CATCH
            END CATCH;

            /* [5.13.3] live state of each running job session: wait, direct blocker, head of the chain, both statements */
            CREATE TABLE #JobNow(job_id uniqueidentifier, session_id int, step_id int, wait_type nvarchar(60), wait_ms bigint,
                                 wait_resource nvarchar(256), blocking_session_id int, head_session_id int, head_login nvarchar(128),
                                 head_host nvarchar(128), head_program nvarchar(128), head_status nvarchar(30), head_open_tran int,
                                 job_sql nvarchar(1000), head_sql nvarchar(1000));
            BEGIN TRY
                INSERT #JobNow
                SELECT a.job_id, a.session_id, a.step_id, a.wait_type, a.wait_ms, a.wait_resource, a.blocking_session_id,
                       a.head_blocker_session_id, a.head_login, a.head_host, a.head_program, a.head_status, a.head_open_tran,
                       a.job_sql, a.head_sql
                FROM mon.vw_AgentJobSessions AS a
                WHERE a.job_id IS NOT NULL;
            END TRY
            BEGIN CATCH
                /* live state is a bonus: the duration check still works without it */
            END CATCH;

            INSERT #Issue(issue_key, category, severity, is_event, title, detail)
            SELECT CONCAT(N'JOBLONG:', r.job_id, N':', CONVERT(nvarchar(19), r.start_utc, 126)), 'AGENT',
                   CASE WHEN n.blocked = 1 AND n.wait_ms >= @blk_min * 60000 THEN 'CRITICAL'
                        WHEN b.median_s IS NOT NULL AND DATEDIFF(SECOND, r.start_utc, @now) > b.median_s * @jd_factor * 2 THEN 'CRITICAL'
                        ELSE 'WARNING' END, 0,
                   LEFT(CONCAT(CASE WHEN n.blocked = 1 THEN N'Job blocked: ' ELSE N'Job running long: ' END, j.name,
                          N' (', mon.fn_Duration(DATEDIFF(SECOND, r.start_utc, @now)),
                          CASE WHEN b.median_s IS NOT NULL THEN CONCAT(N' vs median ', mon.fn_Duration(CONVERT(bigint, b.median_s))) END, N')',
                          CASE WHEN n.blocked = 1 THEN CONCAT(N' - waits ', mon.fn_Duration(n.wait_ms / 1000), N' on ', n.wait_type,
                                    N', blocked by session ', n.blocking_session_id,
                                    CASE WHEN n.head_session_id <> n.blocking_session_id THEN CONCAT(N' (head ', n.head_session_id, N')') END) END), 400),
                   LEFT(CONCAT(N'Started ', mon.fn_FmtLocal(r.start_utc, @tz),
                          CASE WHEN b.median_s IS NOT NULL THEN CONCAT(N'; median of ', b.successful_runs, N' successful runs; threshold ',
                                                                       @jd_factor, N'x median.') ELSE N'.' END,
                          CASE WHEN n.session_id IS NOT NULL THEN CONCAT(
                               N' | NOW: session ', n.session_id, N' step ', ISNULL(CONVERT(nvarchar(10), n.step_id), N'?'),
                               CASE WHEN n.wait_type IS NOT NULL THEN CONCAT(N', wait ', n.wait_type, N' ', mon.fn_Duration(n.wait_ms / 1000),
                                                                             N' on ', ISNULL(n.wait_resource, N'?')) ELSE N', running' END,
                               CASE WHEN n.blocked = 1 THEN CONCAT(
                                    N' | BLOCKED BY session ', n.blocking_session_id,
                                    N' | HEAD BLOCKER: session ', n.head_session_id, N' (', ISNULL(n.head_login, N'?'), N'@', ISNULL(n.head_host, N'?'),
                                    N', ', ISNULL(n.head_program, N'?'), N', status=', ISNULL(n.head_status, N'?'),
                                    N', open_tran=', ISNULL(CONVERT(nvarchar(10), n.head_open_tran), N'?'), N')',
                                    N' | Head SQL: ', ISNULL(n.head_sql, N'(not available)')) END,
                               N' | Job SQL: ', ISNULL(n.job_sql, N'(not available)'))
                          ELSE N' Possibly hung or blocked (see BLOCKING).' END), 4000)
            FROM #Running AS r
            JOIN msdb.dbo.sysjobs AS j ON j.job_id = r.job_id
            LEFT JOIN mon.vw_JobDurationBaseline AS b ON b.job_id = r.job_id AND b.successful_runs >= 3
            OUTER APPLY (SELECT TOP (1) x.*, CONVERT(bit, CASE WHEN x.blocking_session_id > 0 THEN 1 ELSE 0 END) AS blocked
                         FROM #JobNow AS x WHERE x.job_id = r.job_id
                         ORDER BY CASE WHEN x.blocking_session_id > 0 THEN 0 ELSE 1 END, x.wait_ms DESC) AS n
            WHERE j.name NOT LIKE N'MON - %'
              AND (   (b.median_s IS NOT NULL
                       AND DATEDIFF(SECOND, r.start_utc, @now) >= @jd_min * 60
                       AND DATEDIFF(SECOND, r.start_utc, @now) > b.median_s * @jd_factor)
                   OR (n.blocked = 1 AND n.wait_ms >= @jb_min * 60000));

            /* Ola Hallengren CommandLog failures (one issue per failed command, event). */
            INSERT #Issue(issue_key, category, severity, is_event, database_name, title, detail, event_utc)
            SELECT CONCAT(N'OLAFAIL:', o.source_db, N':', o.ola_id), 'OLA',
                   CASE WHEN x.outcome = 'CORRUPTION' THEN 'CRITICAL'
                        WHEN x.outcome = 'SKIPPED' THEN 'WARNING'
                        WHEN o.command_type LIKE N'BACKUP%' OR o.command_type LIKE N'DBCC%' OR o.command_type LIKE N'RESTORE%'
                        THEN 'CRITICAL' ELSE 'WARNING' END, 1, o.database_name,
                   LEFT(CASE x.outcome
                        WHEN 'CORRUPTION' THEN CONCAT(N'CHECKDB found CORRUPTION in ', ISNULL(o.database_name, N'?'),
                                                      N' (error ', o.error_number, N') - the check ran and reported damage')
                        WHEN 'SKIPPED' THEN CONCAT(N'Ola ', o.command_type, N' skipped (', CASE o.error_number WHEN 1222 THEN N'lock timeout' ELSE N'deadlock victim' END,
                                                   N'): ', ISNULL(o.database_name, N'?'),
                                                   CASE WHEN o.object_name IS NOT NULL THEN CONCAT(N'.', o.object_name) END,
                                                   CASE WHEN o.index_name IS NOT NULL THEN CONCAT(N' (', o.index_name, N')') END)
                        ELSE CONCAT(N'Ola ', o.command_type, N' failed: ', ISNULL(o.database_name, N'?'),
                                    CASE WHEN o.object_name IS NOT NULL THEN CONCAT(N'.', o.object_name) END,
                                    CASE WHEN o.index_name IS NOT NULL THEN CONCAT(N' (', o.index_name, N')') END,
                                    N' - error ', o.error_number) END, 400),
                   LEFT(CONCAT(N'Started ', mon.fn_FmtLocal(o.start_utc, @tz), N', ran ', mon.fn_Duration(o.duration_s),
                               N' | Error ', o.error_number, N': ', ISNULL(o.error_message, N''),
                               N' | Command: ', ISNULL(o.command, N''), N' | Source: ', o.source_db, N'.dbo.CommandLog ID ', o.ola_id), 4000),
                   o.start_utc
            FROM mon.OlaCommand AS o
            CROSS APPLY (SELECT mon.fn_OlaOutcome(o.command_type, o.error_number) AS outcome) AS x
            WHERE ISNULL(o.error_number, 0) <> 0
              AND o.start_utc >= DATEADD(HOUR, -@lookback, @now);

            IF EXISTS (SELECT 1 FROM #CompOk WHERE component_name = 'OLA_COMMANDLOG')
               OR ISNULL(mon.fn_SettingInt('ola_enabled'), 0) = 0          /* [5.9] off: nothing to wait for */
                INSERT #Scope VALUES ('OLA');

            IF EXISTS (SELECT 1 FROM #CompOk WHERE component_name = 'AGENT')
                INSERT #Scope VALUES ('AGENT');
        END TRY
        BEGIN CATCH
            INSERT #EvalError VALUES ('AGENT', ERROR_MESSAGE());
        END CATCH;

        /* ======================= WORKLOAD (live) ======================= */
        BEGIN TRY
            INSERT #Issue(issue_key, category, severity, is_event, database_name, title, detail)
            SELECT CONCAT(N'LONGQ:', r.session_id, N':', r.request_id, N':', CONVERT(nvarchar(19), r.start_time, 126)), 'WORKLOAD',
                   CASE WHEN r.total_elapsed_time >= @lq_crit * 60000 THEN 'CRITICAL' ELSE 'WARNING' END, 0,
                   DB_NAME(r.database_id),
                   CONCAT(N'Long-running request ', mon.fn_Duration(r.total_elapsed_time / 1000), N' - session ', r.session_id,
                          N' (', s.login_name, N') in ', DB_NAME(r.database_id)),
                   LEFT(CONCAT(N'command=', r.command, N', status=', r.status, N', wait=', ISNULL(r.wait_type, N'-'),
                               N', cpu=', mon.fn_Duration(r.cpu_time / 1000), N', reads=', r.logical_reads,
                               N', host=', s.host_name, N', program=', s.program_name,
                               CASE WHEN r.percent_complete > 0 THEN CONCAT(N', ', CONVERT(decimal(5,1), r.percent_complete), N'% complete') END,
                               N' | SQL: ', SUBSTRING(t.text, r.statement_start_offset / 2 + 1,
                                   (CASE r.statement_end_offset WHEN -1 THEN DATALENGTH(t.text) ELSE r.statement_end_offset END
                                    - r.statement_start_offset) / 2 + 1)), 4000)
            FROM sys.dm_exec_requests AS r
            JOIN sys.dm_exec_sessions AS s ON s.session_id = r.session_id
            OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) AS t
            WHERE s.is_user_process = 1
              AND r.session_id <> @@SPID
              AND r.total_elapsed_time >= @lq_warn * 60000
              AND r.command NOT IN (N'WAITFOR', N'BACKUP DATABASE', N'BACKUP LOG', N'RESTORE DATABASE', N'RESTORE LOG')
              AND s.login_name NOT IN (N'rdsa', N'NT AUTHORITY\SYSTEM')
              AND ISNULL(s.program_name, N'') NOT LIKE N'%MON - Engine%'
              AND (@lq_ex_agent = 0 OR ISNULL(s.program_name, N'') NOT LIKE N'SQLAgent - TSQL JobStep%')
              AND ISNULL(r.wait_type, N'') NOT IN (N'SP_SERVER_DIAGNOSTICS_SLEEP', N'BROKER_RECEIVE_WAITFOR', N'WAITFOR');

            /* Open transactions: idle-in-transaction, or a multi-statement transaction older than its current request. */
            INSERT #Issue(issue_key, category, severity, is_event, database_name, title, detail)
            SELECT CONCAT(N'OPENTRAN:', x.session_id, N':', x.transaction_id), 'WORKLOAD',
                   CASE WHEN x.age_s >= @ot_crit * 60 THEN 'CRITICAL' ELSE 'WARNING' END, 0, x.dbname,
                   CONCAT(N'Open transaction ', mon.fn_Duration(x.age_s), N' - session ', x.session_id, N' (', x.login_name, N')',
                          CASE WHEN x.status = N'sleeping' THEN N' IDLE' END),
                   LEFT(CONCAT(N'Transaction "', x.tran_name, N'" began ', mon.fn_FmtLocal(x.begin_utc, @tz),
                               N'; log used ', CONVERT(decimal(19,1), x.log_bytes / 1048576.0), N' MB in ', ISNULL(x.dbname, N'?'),
                               N'; status=', x.status, N', host=', x.host_name, N', program=', x.program_name,
                               N'. Holds locks and prevents log truncation. | Last SQL: ', ISNULL(x.last_sql, N'')), 4000)
            FROM
            (
                SELECT st.session_id, at.transaction_id, at.name AS tran_name, s.status, s.login_name, s.host_name, s.program_name,
                       mon.fn_ServerToUtc(at.transaction_begin_time) AS begin_utc,
                       at.transaction_begin_time AS begin_local,
                       DATEDIFF(SECOND, at.transaction_begin_time, GETDATE()) AS age_s,
                       (SELECT SUM(dt.database_transaction_log_bytes_used) FROM sys.dm_tran_database_transactions AS dt
                        WHERE dt.transaction_id = at.transaction_id AND dt.database_id <> 32767) AS log_bytes,
                       (SELECT TOP (1) DB_NAME(dt.database_id) FROM sys.dm_tran_database_transactions AS dt
                        WHERE dt.transaction_id = at.transaction_id AND dt.database_id <> 32767 AND dt.database_id <> 2
                        ORDER BY dt.database_transaction_log_bytes_used DESC) AS dbname,
                       (SELECT LEFT(ib.event_info, 1500) FROM sys.dm_exec_input_buffer(st.session_id, NULL) AS ib) AS last_sql,
                       r.req_start
                FROM sys.dm_tran_session_transactions AS st
                JOIN sys.dm_tran_active_transactions AS at ON at.transaction_id = st.transaction_id
                JOIN sys.dm_exec_sessions AS s ON s.session_id = st.session_id
                OUTER APPLY (SELECT MIN(rq.start_time) AS req_start FROM sys.dm_exec_requests AS rq
                             WHERE rq.session_id = st.session_id) AS r
                WHERE s.is_user_process = 1
                  AND st.session_id <> @@SPID
                  AND s.login_name NOT IN (N'rdsa', N'NT AUTHORITY\SYSTEM')
                  AND ISNULL(s.program_name, N'') NOT LIKE N'SQLAgent - TSQL JobStep%'
                  AND at.transaction_begin_time < DATEADD(MINUTE, -@ot_warn, GETDATE())
            ) AS x
            WHERE x.req_start IS NULL                                  /* idle in transaction */
               OR x.req_start > DATEADD(SECOND, 60, x.begin_local);       /* multi-statement transaction */

            INSERT #Scope VALUES ('WORKLOAD');
        END TRY
        BEGIN CATCH
            INSERT #EvalError VALUES ('WORKLOAD', ERROR_MESSAGE());
        END CATCH;

        /* ======================= EVENTS: deadlocks, error log, logins, restarts, mail ======================= */
        BEGIN TRY
            INSERT #Issue(issue_key, category, severity, is_event, database_name, title, detail, event_utc)
            SELECT CONCAT(N'DEADLOCK:', CONVERT(varchar(64), d.deadlock_hash, 2)), 'DEADLOCK', @dl_sev, 1, d.database_name,
                   LEFT(CONCAT(N'Deadlock in ', ISNULL(d.database_name, N'?'), N' - victim ', ISNULL(d.victim_login, N'?'),
                               N' (', ISNULL(d.victim_app, N'?'), N')'), 400),
                   LEFT(CONCAT(N'Objects: ', ISNULL(d.objects, N'?'), N' | Victim SQL: ', ISNULL(d.victim_sql, N''),
                               N' | Survivor SQL: ', ISNULL(d.survivor_sql, N''), N' | XML in OPS.mon.Deadlock'), 4000),
                   d.event_utc
            FROM mon.Deadlock AS d
            WHERE d.event_utc >= DATEADD(HOUR, -@lookback, @now);

            DECLARE @dl_count int, @dl_top sysname;
            SELECT @dl_count = COUNT(*) FROM mon.Deadlock WHERE event_utc >= DATEADD(HOUR, -1, @now);
            IF @dl_count >= @dl_storm
            BEGIN
                SELECT TOP (1) @dl_top = database_name FROM mon.Deadlock
                WHERE event_utc >= DATEADD(HOUR, -1, @now)
                GROUP BY database_name ORDER BY COUNT(*) DESC;
                INSERT #Issue(issue_key, category, severity, is_event, title, detail)
                VALUES (N'DEADLOCK_STORM', 'DEADLOCK', 'CRITICAL', 0,
                        CONCAT(@dl_count, N' deadlocks in the last hour'),
                        CONCAT(N'Most affected database: ', ISNULL(@dl_top, N'?'),
                               N'. Review victim/survivor SQL in the digest or OPS.mon.Deadlock.'));
            END;

            INSERT #Issue(issue_key, category, severity, is_event, title, detail, event_utc)
            SELECT CONCAT(N'ERRLOG:', CONVERT(varchar(64), e.event_hash, 2)), 'ERRORLOG', e.severity, 1,
                   LEFT(CONCAT(N'SQL error log', CASE WHEN e.error_number IS NOT NULL THEN CONCAT(N' error ', e.error_number) END,
                               N': ', e.message), 160),
                   LEFT(CONCAT(N'Logged ', mon.fn_FmtLocal(e.log_utc, @tz), N' by ', ISNULL(e.process_info, N'?'), N': ', e.message), 4000),
                   e.log_utc
            FROM mon.ErrorLogEvent AS e
            WHERE e.log_utc >= DATEADD(HOUR, -@lookback, @now);

            DECLARE @lf_count int, @lf_top nvarchar(max);
            DECLARE @lf_since datetime2(0) = DATEADD(HOUR, DATEDIFF(HOUR, CONVERT(datetime2(0), '19000101'), @now) - 1, CONVERT(datetime2(0), '19000101'));
            SELECT @lf_count = SUM(failures) FROM mon.LoginFailure WHERE hour_utc >= @lf_since;
            IF @lf_count >= @login_warn
            BEGIN
                SET @lf_top = (SELECT TOP (3) CONCAT(x.login_name, N'@', x.client_address, N' x', SUM(x.failures),
                                                     N' (', MAX(x.reason), N'); ')
                               FROM mon.LoginFailure AS x WHERE x.hour_utc >= @lf_since
                               GROUP BY x.login_name, x.client_address ORDER BY SUM(x.failures) DESC
                               FOR XML PATH(''), TYPE).value('(./text())[1]', 'nvarchar(max)');
                INSERT #Issue(issue_key, category, severity, is_event, title, detail)
                VALUES (N'LOGINFAIL', 'SECURITY', 'WARNING', 0,
                        CONCAT(@lf_count, N' failed logins since ', mon.fn_FmtLocal(@lf_since, @tz)),
                        LEFT(CONCAT(N'Top sources: ', @lf_top), 4000));
            END;

            INSERT #Issue(issue_key, category, severity, is_event, title, detail, event_utc)
            SELECT TOP (1) CONCAT(N'RESTART:', CONVERT(nvarchar(16), p.sqlserver_start_utc, 126)), 'SERVER', 'WARNING', 1,
                   CONCAT(N'SQL Server restarted / failed over at ', mon.fn_FmtLocal(p.sqlserver_start_utc, @tz)),
                   N'Check the RDS event log (reboot, Multi-AZ failover, maintenance window, scaling).',
                   p.sqlserver_start_utc
            FROM mon.PerfSample AS p
            WHERE p.sqlserver_start_utc >= DATEADD(HOUR, -@lookback, @now)
            ORDER BY p.sample_utc DESC;

            /* Database Mail failures (RDS function first, standard view as fallback). */
            CREATE TABLE #Mail(mailitem_id int, sent_status nvarchar(20), send_request_utc datetime2(0), subject nvarchar(255), recipients nvarchar(max));
            BEGIN TRY
                INSERT #Mail EXEC sys.sp_executesql N'
                    SELECT mailitem_id, sent_status, mon.fn_ServerToUtc(send_request_date), LEFT(subject, 255), recipients
                    FROM msdb.dbo.rds_fn_sysmail_allitems()
                    WHERE send_request_date >= DATEADD(HOUR, -@h, GETDATE()) AND sent_status IN (N''failed'', N''unsent'');',
                    N'@h int', @h = @lookback;
            END TRY
            BEGIN CATCH
                BEGIN TRY
                    INSERT #Mail EXEC sys.sp_executesql N'
                        SELECT mailitem_id, sent_status, mon.fn_ServerToUtc(send_request_date), LEFT(subject, 255), recipients
                        FROM msdb.dbo.sysmail_allitems
                        WHERE send_request_date >= DATEADD(HOUR, -@h, GETDATE()) AND sent_status IN (N''failed'', N''unsent'');',
                        N'@h int', @h = @lookback;
                END TRY
                BEGIN CATCH
                    /* no access to mail status: ignored */
                END CATCH;
            END CATCH;

            INSERT #Issue(issue_key, category, severity, is_event, title, detail, event_utc)
            SELECT CONCAT(N'MAIL:', m.mailitem_id), 'SELF', 'WARNING', 1,
                   LEFT(CONCAT(N'Database Mail item ', m.mailitem_id, N' ', m.sent_status, N': ', m.subject), 400),
                   CONCAT(N'Requested ', mon.fn_FmtLocal(m.send_request_utc, @tz),
                          N'. Check msdb.dbo.rds_fn_sysmail_event_log() and the SES/SMTP account.'),
                   m.send_request_utc
            FROM #Mail AS m
            WHERE m.sent_status = N'failed'
               OR (m.sent_status = N'unsent' AND m.send_request_utc < DATEADD(MINUTE, -15, @now));

            IF EXISTS (SELECT 1 FROM #CompOk WHERE component_name = 'DEADLOCKS')
                INSERT #Scope VALUES ('DEADLOCK');
            IF EXISTS (SELECT 1 FROM #CompOk WHERE component_name = 'ERRORLOG')
                INSERT #Scope VALUES ('ERRORLOG'), ('SECURITY');
            INSERT #Scope VALUES ('SERVER');
        END TRY
        BEGIN CATCH
            INSERT #EvalError VALUES ('EVENTS', ERROR_MESSAGE());
        END CATCH;

        /* ======================= PERFORMANCE / STORAGE ======================= */
        BEGIN TRY
            INSERT #Issue(issue_key, category, severity, is_event, title, detail)
            SELECT N'CPU', 'PERF', CASE WHEN AVG(c.sql_cpu_pct * 1.0) >= @cpu_crit THEN 'CRITICAL' ELSE 'WARNING' END, 0,
                   CONCAT(N'High CPU: SQL Server averaged ', CONVERT(int, AVG(c.sql_cpu_pct * 1.0)), N'% over 15 minutes'),
                   CONCAT(N'Peak ', MAX(c.sql_cpu_pct), N'%, other processes avg ', CONVERT(int, AVG(c.other_cpu_pct * 1.0)),
                          N'%. Check top CPU queries in Query Store / sys.dm_exec_query_stats.')
            FROM mon.CpuSample AS c
            WHERE c.sample_utc >= DATEADD(MINUTE, -15, @now)
            HAVING COUNT(*) >= 5 AND AVG(c.sql_cpu_pct * 1.0) >= @cpu_warn;

            INSERT #Issue(issue_key, category, severity, is_event, title, detail)
            SELECT N'MEMGRANTS', 'PERF', 'WARNING', 0,
                   CONCAT(N'Memory grants pending (', MIN(p.memory_grants_pending), N'+) in consecutive samples'),
                   CONCAT(N'Queries are waiting for workspace memory (RESOURCE_SEMAPHORE). PLE now ',
                          MAX(CASE WHEN p.rn = 1 THEN p.ple_sec END), N' s.')
            FROM (SELECT TOP (2) ps.memory_grants_pending, ps.ple_sec, ROW_NUMBER() OVER (ORDER BY ps.sample_utc DESC) AS rn
                  FROM mon.PerfSample AS ps WHERE ps.sample_utc >= DATEADD(MINUTE, -15, @now)
                  ORDER BY ps.sample_utc DESC) AS p
            HAVING COUNT(*) = 2 AND MIN(p.memory_grants_pending) >= 1;

            INSERT #Issue(issue_key, category, severity, is_event, title, detail)
            SELECT TOP (1) N'TEMPDB', 'CAPACITY', 'WARNING', 0,
                   CONCAT(N'tempdb ', CONVERT(int, p.tempdb_used_mb * 100.0 / NULLIF(p.tempdb_size_mb, 0)), N'% used'),
                   CONCAT(N'Used ', CONVERT(decimal(19,1), p.tempdb_used_mb / 1024.0), N' GB of ', CONVERT(decimal(19,1), p.tempdb_size_mb / 1024.0),
                          N' GB; version store ', CONVERT(decimal(19,1), p.tempdb_version_store_mb / 1024.0), N' GB; user objects ',
                          CONVERT(decimal(19,1), p.tempdb_user_obj_mb / 1024.0), N' GB; internal ',
                          CONVERT(decimal(19,1), p.tempdb_internal_obj_mb / 1024.0), N' GB.')
            FROM mon.PerfSample AS p
            WHERE p.sample_utc >= DATEADD(MINUTE, -10, @now)
              AND p.tempdb_used_mb * 100.0 / NULLIF(p.tempdb_size_mb, 0) >= @tdb
            ORDER BY p.sample_utc DESC;

            ;WITH S AS
            (
                SELECT s.*, ROW_NUMBER() OVER (PARTITION BY s.volume_mount_point ORDER BY s.sample_utc DESC) AS rn
                FROM mon.StorageSample AS s WHERE s.sample_utc >= DATEADD(MINUTE, -30, @now)
            )
            INSERT #Issue(issue_key, category, severity, is_event, title, detail)
            SELECT CONCAT(N'STORAGE:', S.volume_mount_point), 'CAPACITY',
                   CASE WHEN S.available_bytes * 100.0 / NULLIF(S.total_bytes, 0) <= @st_crit THEN 'CRITICAL' ELSE 'WARNING' END, 0,
                   CONCAT(N'Low storage on ', S.volume_mount_point, N': ',
                          CONVERT(decimal(9,1), S.available_bytes * 100.0 / NULLIF(S.total_bytes, 0)), N'% free'),
                   CONCAT(CONVERT(decimal(19,1), S.available_bytes / 1073741824.0), N' GB free of ',
                          CONVERT(decimal(19,1), S.total_bytes / 1073741824.0), N' GB. RDS: enable storage autoscaling or modify allocated storage.')
            FROM S
            WHERE S.rn = 1 AND S.available_bytes * 100.0 / NULLIF(S.total_bytes, 0) < @st_warn;

            /* [5.10] I/O latency: ONE server-level issue, only for SUSTAINED storage pressure.
               An interval (two consecutive collect samples) is "under pressure" when any monitored file did at least
               io_pressure_min_ios reads (or writes) at io_latency_warn_ms or more per I/O. IOLAT opens when such
               intervals run back to back for io_pressure_minutes, and stays open io_pressure_hold_minutes after the
               last one (burst - pause - burst = one alert). Title / numbers update silently while it is open. */
            DECLARE @iop_min int  = ISNULL(mon.fn_SettingInt('io_pressure_minutes'), 5),
                    @iop_ios int  = ISNULL(mon.fn_SettingInt('io_pressure_min_ios'), 100),
                    @iop_hold int = ISNULL(mon.fn_SettingInt('io_pressure_hold_minutes'), 15);
            IF @iop_min < 1 SET @iop_min = 1;

            CREATE TABLE #IoF (t0 datetime2(0), t1 datetime2(0), database_id int, file_id int,
                               rd bigint, wr bigint, srd bigint, swr bigint, hot bit);
            ;WITH S AS (SELECT DISTINCT sample_utc FROM mon.FileStatsRecent
                        WHERE sample_utc >= DATEADD(MINUTE, -(@iop_hold + @iop_min + 30), @now)),
                  I AS (SELECT LAG(sample_utc) OVER (ORDER BY sample_utc) AS t0, sample_utc AS t1 FROM S)
            INSERT #IoF(t0, t1, database_id, file_id, rd, wr, srd, swr, hot)
            SELECT I.t0, I.t1, b.database_id, b.file_id, d.rd, d.wr, d.srd, d.swr,
                   CASE WHEN (d.rd >= @iop_ios AND d.srd >= CONVERT(bigint, @io_ms) * d.rd)
                          OR (d.wr >= @iop_ios AND d.swr >= CONVERT(bigint, @io_ms) * d.wr) THEN 1 ELSE 0 END
            FROM I
            JOIN mon.FileStatsRecent AS b ON b.sample_utc = I.t1
            JOIN mon.FileStatsRecent AS a ON a.sample_utc = I.t0 AND a.database_id = b.database_id AND a.file_id = b.file_id
            CROSS APPLY (SELECT b.num_reads - a.num_reads AS rd, b.num_writes - a.num_writes AS wr,
                                b.io_stall_read_ms - a.io_stall_read_ms AS srd, b.io_stall_write_ms - a.io_stall_write_ms AS swr) AS d
            WHERE I.t0 IS NOT NULL
              AND DATEDIFF(MINUTE, I.t0, I.t1) <= 20                           /* engine gap: not one interval */
              AND d.rd >= 0 AND d.wr >= 0                                       /* counters reset by a restart */
              AND mon.fn_IsCheckEnabled(N'IOLAT:SERVER', DB_NAME(b.database_id)) = 1
              AND NOT EXISTS (SELECT 1 FROM mon.vw_DatabaseCheckFlat AS f
                              WHERE f.database_name = DB_NAME(b.database_id) AND f.check_code = 'IOLAT' AND f.is_enabled = 0);

            ;WITH V AS (SELECT t0, t1, MAX(CONVERT(int, hot)) AS hot FROM #IoF GROUP BY t0, t1),
                  G AS (SELECT V.*, ROW_NUMBER() OVER (ORDER BY t1) - ROW_NUMBER() OVER (PARTITION BY hot ORDER BY t1) AS grp FROM V),
                  R AS (SELECT MIN(t0) AS p0, MAX(t1) AS p1 FROM G WHERE hot = 1 GROUP BY grp)
            SELECT TOP (1) R.p0, R.p1, CASE WHEN R.p1 = (SELECT MAX(t1) FROM V) THEN 1 ELSE 0 END AS ongoing
            INTO #IoRun
            FROM R
            WHERE DATEDIFF(SECOND, R.p0, R.p1) >= @iop_min * 60 - 30          /* sampling jitter */
              AND R.p1 >= DATEADD(MINUTE, -@iop_hold, @now)
            ORDER BY R.p1 DESC;

            IF EXISTS (SELECT 1 FROM #IoRun)
            BEGIN
                DECLARE @iop0 datetime2(0), @iop1 datetime2(0), @iop_on bit;
                SELECT @iop0 = p0, @iop1 = p1, @iop_on = ongoing FROM #IoRun;

                /* per file over the pressure window, worst first */
                SELECT TOP (5) DB_NAME(f.database_id) AS db, ISNULL(mf.name, CONCAT(N'file ', f.file_id)) AS lname, mf.type_desc,
                       SUM(f.rd) AS rd, SUM(f.wr) AS wr,
                       CONVERT(decimal(9,0), SUM(f.srd) * 1.0 / NULLIF(SUM(f.rd), 0)) AS rd_ms,
                       CONVERT(decimal(9,0), SUM(f.swr) * 1.0 / NULLIF(SUM(f.wr), 0)) AS wr_ms
                INTO #IoTop
                FROM #IoF AS f
                LEFT JOIN sys.master_files AS mf ON mf.database_id = f.database_id AND mf.file_id = f.file_id
                WHERE f.t0 >= @iop0 AND f.t1 <= @iop1
                GROUP BY f.database_id, f.file_id, mf.name, mf.type_desc
                HAVING MAX(CONVERT(int, f.hot)) = 1
                ORDER BY (SELECT MAX(x) FROM (VALUES (SUM(f.srd) * 1.0 / NULLIF(SUM(f.rd), 0)), (SUM(f.swr) * 1.0 / NULLIF(SUM(f.wr), 0))) AS m(x)) DESC;

                DECLARE @io_files nvarchar(2000) = N'', @io_dbs nvarchar(400) = N'', @io_rd decimal(9,0), @io_wr decimal(9,0);
                SELECT @io_rd = MAX(rd_ms), @io_wr = MAX(wr_ms) FROM #IoTop;
                SELECT @io_files = @io_files + CONCAT(CASE WHEN @io_files <> N'' THEN N'; ' ELSE N'' END,
                                                      t.db, N' (', t.lname, N', ', LOWER(ISNULL(t.type_desc, N'?')), N'): read ',
                                                      ISNULL(CONVERT(nvarchar(20), t.rd_ms), N'-'), N' ms x ', t.rd,
                                                      N', write ', ISNULL(CONVERT(nvarchar(20), t.wr_ms), N'-'), N' ms x ', t.wr)
                FROM #IoTop AS t ORDER BY t.db, t.lname;
                SELECT @io_dbs = @io_dbs + CONCAT(CASE WHEN @io_dbs <> N'' THEN N', ' ELSE N'' END, x.db)
                FROM (SELECT DISTINCT db FROM #IoTop) AS x ORDER BY x.db;

                INSERT #Issue(issue_key, category, severity, is_event, database_name, title, detail, first_seen)
                VALUES (N'IOLAT:SERVER', 'PERF', 'WARNING', 0,
                        (SELECT CASE WHEN COUNT(DISTINCT db) = 1 THEN MAX(db) END FROM #IoTop),
                        LEFT(CONCAT(N'Slow storage for ', mon.fn_Duration(DATEDIFF(SECOND, @iop0, @iop1)),
                                    CASE WHEN @iop_on = 1 THEN N' (still slow)' ELSE N' (recovered)' END,
                                    N': up to ', ISNULL(CONVERT(nvarchar(20), @io_rd), N'-'), N' ms read / ',
                                    ISNULL(CONVERT(nvarchar(20), @io_wr), N'-'), N' ms write - ', @io_dbs), 400),
                        LEFT(CONCAT(N'Disk reads or writes took ', @io_ms, N' ms or more per I/O (healthy: under 10-20 ms) from ',
                                    mon.fn_FmtLocal(@iop0, @tz), N' to ', mon.fn_FmtLocal(@iop1, @tz),
                                    CASE WHEN @iop_on = 1 THEN N' and it is still going on' ELSE N'' END,
                                    N'. Queries on these files wait for the disk. Slowest files: ', @io_files,
                                    N'. What to check: RDS CloudWatch ReadLatency / WriteLatency / DiskQueueDepth and the IOPS / throughput limit',
                                    N' of the volume (gp2 burst balance) for that time; heavy jobs running then (index rebuild, ETL load, backup). ',
                                    N'Limits: io_latency_warn_ms = ', @io_ms, N', io_pressure_minutes = ', @iop_min, N'.'), 4000),
                        @iop0);
                DROP TABLE #IoTop;
            END;
            DROP TABLE #IoRun; DROP TABLE #IoF;

            IF EXISTS (SELECT 1 FROM #CompOk WHERE component_name = 'PERF')
                INSERT #Scope VALUES ('PERF');

            /* ======================= TEMPDB VERSION STORE / AUTOGROWTH / RCSI [5.8] ======================= */
            DECLARE @vs_warn int = ISNULL(mon.fn_SettingInt('tempdb_vs_warn_pct'), 50),
                    @vs_crit int = ISNULL(mon.fn_SettingInt('tempdb_vs_crit_pct'), 75),
                    @tr_warn int = ISNULL(mon.fn_SettingInt('vs_tran_warn_minutes'), 30),
                    @tr_crit int = ISNULL(mon.fn_SettingInt('vs_tran_crit_minutes'), 120),
                    @gr_warn int = ISNULL(mon.fn_SettingInt('tempdb_growth_warn_per_hour'), 10);

            INSERT #Issue(issue_key, category, severity, is_event, title, detail)
            SELECT TOP (1) N'TEMPDBVS:SIZE', 'TEMPDB',
                   CASE WHEN t.version_store_mb * 100.0 / NULLIF(t.size_mb, 0) >= @vs_crit THEN 'CRITICAL' ELSE 'WARNING' END, 0,
                   CONCAT(N'tempdb version store ', CONVERT(int, t.version_store_mb * 100.0 / NULLIF(t.size_mb, 0)), N'% of tempdb (',
                          CONVERT(decimal(19,1), t.version_store_mb / 1024.0), N' GB)'),
                   CONCAT(N'tempdb ', CONVERT(decimal(19,1), t.size_mb / 1024.0), N' GB allocated, ', CONVERT(decimal(19,1), t.used_mb / 1024.0),
                          N' GB used; ', ISNULL(t.vs_active_tran, 0), N' versioning transaction(s), longest ', mon.fn_Duration(t.vs_longest_tran_s),
                          CASE WHEN t.vs_longest_session_id IS NOT NULL
                               THEN CONCAT(N' (session ', t.vs_longest_session_id, N', ', ISNULL(t.vs_longest_login, N'?'), N', db ', ISNULL(t.vs_longest_database, N'?'), N')') ELSE N'' END,
                          N'; ', ISNULL(t.rcsi_db_count, 0), N' RCSI database(s). Long transactions keep every version alive: find them in EXEC OPS.mon.usp_ShowTempdb.')
            FROM mon.TempdbSample AS t
            WHERE t.sample_utc >= DATEADD(MINUTE, -10, @now)
              AND t.version_store_mb * 100.0 / NULLIF(t.size_mb, 0) >= @vs_warn
            ORDER BY t.sample_utc DESC;

            INSERT #Issue(issue_key, category, severity, is_event, database_name, title, detail)
            SELECT TOP (1) N'TEMPDBVS:TRAN', 'TEMPDB',
                   CASE WHEN t.vs_longest_tran_s >= @tr_crit * 60 THEN 'CRITICAL' ELSE 'WARNING' END, 0, t.vs_longest_database,
                   CONCAT(N'Transaction holding the version store for ', mon.fn_Duration(t.vs_longest_tran_s), N' - session ',
                          t.vs_longest_session_id, N' (', ISNULL(t.vs_longest_login, N'?'), N')'),
                   CONCAT(N'Database ', ISNULL(t.vs_longest_database, N'?'), N', program ', ISNULL(t.vs_longest_program, N'?'),
                          N'. While it is open the version store cannot be cleaned up behind it (currently ',
                          CONVERT(decimal(19,1), t.version_store_mb / 1024.0), N' GB, ', ISNULL(t.vs_active_tran, 0),
                          N' versioning transactions). Check sys.dm_tran_active_snapshot_database_transactions; an idle session with an open transaction should be committed or killed by the owner.')
            FROM mon.TempdbSample AS t
            WHERE t.sample_utc >= DATEADD(MINUTE, -10, @now)
              AND t.vs_longest_tran_s >= @tr_warn * 60
            ORDER BY t.sample_utc DESC;

            INSERT #Issue(issue_key, category, severity, is_event, title, detail)
            SELECT N'TEMPDBGROWTH', 'TEMPDB', 'WARNING', 0,
                   CONCAT(N'tempdb autogrew ', COUNT(*), N' times in the last hour (+', CONVERT(decimal(19,1), SUM(g.growth_mb) / 1024.0), N' GB)'),
                   CONCAT(N'Files: ', STUFF((SELECT DISTINCT CONCAT(N', ', x.file_name) FROM mon.TempdbGrowthEvent AS x
                                               WHERE x.event_utc >= DATEADD(HOUR, -1, @now) FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), 1, 2, N''),
                          N'. Pre-size tempdb (equal data files) so growth happens off-peak, not during the workload.')
            FROM mon.TempdbGrowthEvent AS g
            WHERE g.event_utc >= DATEADD(HOUR, -1, @now)
            HAVING COUNT(*) >= @gr_warn;

            INSERT #Issue(issue_key, category, severity, is_event, database_name, title, detail, event_utc)
            SELECT CONCAT(N'RCSI:', c.database_name, N':', CONVERT(varchar(19), c.change_utc, 126)), 'TEMPDB', 'WARNING', 1, c.database_name,
                   CONCAT(N'READ COMMITTED SNAPSHOT switched ', CASE WHEN c.is_on = 1 THEN N'ON' ELSE N'OFF' END, N' for ', c.database_name),
                   CONCAT(N'Detected ', mon.fn_FmtLocal(c.change_utc, @tz), N'. The cutover is recorded in mon.RcsiCutover; see EXEC OPS.mon.usp_ShowTempdb for tempdb before and after it. ',
                          N'Wrong time? EXEC OPS.mon.usp_SetRcsiCutover @Database = N''', c.database_name, N''', @EnabledLocal = ''YYYY-MM-DD HH:MM'';'),
                   c.change_utc
            FROM mon.RcsiCutover AS c
            WHERE c.change_utc >= DATEADD(HOUR, -@lookback, @now);

            IF EXISTS (SELECT 1 FROM #CompOk WHERE component_name = 'TEMPDB')
                INSERT #Scope VALUES ('TEMPDB');
            IF EXISTS (SELECT 1 FROM #CompOk WHERE component_name = 'PERF')
               AND EXISTS (SELECT 1 FROM #CompOk WHERE component_name = 'DATABASE_STATE')
               AND NOT EXISTS (SELECT 1 FROM #EvalError WHERE check_name = 'DATABASE')
                INSERT #Scope VALUES ('CAPACITY');
        END TRY
        BEGIN CATCH
            INSERT #EvalError VALUES ('PERF', ERROR_MESSAGE());
        END CATCH;

        /* ======================= SELF-HEALTH ======================= */
        BEGIN TRY
            INSERT #Issue(issue_key, category, severity, is_event, title, detail)
            SELECT CONCAT(N'COMPONENT:', c.component_name), 'SELF', 'WARNING', 0,
                   CONCAT(N'Monitoring collector failing: ', c.component_name, N' (', c.consecutive_failures, N'x)'),
                   LEFT(CONCAT(N'Error ', ISNULL(CONVERT(nvarchar(20), c.last_error_number), N''), N': ',
                               ISNULL(c.last_error_message, N''), N'; last success ', ISNULL(mon.fn_FmtLocal(c.last_success_utc, @tz), N'never')), 4000)
            FROM mon.ComponentStatus AS c
            WHERE c.consecutive_failures >= 3 AND c.component_name NOT IN ('ENGINE_CYCLE');

            INSERT #Issue(issue_key, category, severity, is_event, title, detail)
            SELECT CONCAT(N'EVALFAIL:', e.check_name), 'SELF', 'WARNING', 0,
                   CONCAT(N'Issue check failed: ', e.check_name), LEFT(e.error_message, 4000)
            FROM #EvalError AS e
            WHERE NOT EXISTS (SELECT 1 FROM #Issue AS i WHERE i.issue_key = CONCAT(N'EVALFAIL:', e.check_name));

            INSERT #Scope VALUES ('SELF');
        END TRY
        BEGIN CATCH
            /* never fail the evaluation because of self-health reporting */
        END CATCH;
    END;

    /* =====================================================================
       MERGE the candidate set into the issue lifecycle.
       ===================================================================== */
    DECLARE @lock int;
    BEGIN TRY
        /* Engine (30 s / 5 min) and watchdog (hourly) may merge concurrently: serialize. */
        EXEC @lock = sys.sp_getapplock @Resource = N'mon_IssueMerge', @LockMode = 'Exclusive',
                                       @LockOwner = 'Session', @LockTimeout = 60000;
        IF @lock < 0 RAISERROR(N'Could not acquire mon_IssueMerge applock (%d).', 16, 1, @lock);

        /* Check matrix: drop candidates whose check is switched off (mon.DatabaseCheck / mon.ServerCheck)... */
        DELETE i FROM #Issue AS i WHERE mon.fn_IsCheckEnabled(i.issue_key, i.database_name) = 0;

        UPDATE i SET is_muted = 1
        FROM #Issue AS i
        WHERE EXISTS (SELECT 1 FROM mon.IssueMute AS m WHERE m.until_utc > @now AND i.issue_key LIKE m.key_pattern);

        DECLARE @chg TABLE(issue_id bigint, old_sev varchar(10), new_sev varchar(10));

        /* ...and close already-open issues of switched-off checks SILENTLY (no RESOLVED mail). */
        UPDATE t
           SET t.is_active = 0, t.resolved_utc = @now, t.close_type = 'DISABLED'
        OUTPUT inserted.issue_id, deleted.severity, 'E' INTO @chg(issue_id, old_sev, new_sev)
        FROM mon.Issue AS t
        WHERE t.is_active = 1 AND mon.fn_IsCheckEnabled(t.issue_key, t.database_name) = 0;

        INSERT mon.IssueChange(issue_id, change_type, old_severity, new_severity, change_utc, alert_status, alert_utc)
        SELECT c.issue_id, 'EXPIRED', c.old_sev, NULL, @now, 'SKIPPED', @now FROM @chg AS c;
        DELETE @chg;

        /* 1. Refresh still-present active issues. */
        UPDATE t
           SET t.last_seen_utc     = @now,
               t.title             = s.title,
               t.detail            = s.detail,
               t.ref_id            = s.ref_id,
               t.database_name     = s.database_name,
               t.category          = s.category,      /* [5.6.4] re-categorised checks move over (CHECKDB -> INTEGRITY) */
               t.is_muted          = s.is_muted,
               t.last_critical_utc = CASE WHEN s.severity = 'CRITICAL' THEN @now ELSE t.last_critical_utc END
        FROM mon.Issue AS t
        JOIN #Issue AS s ON s.issue_key = t.issue_key
        WHERE t.is_active = 1;

        /* 2. Severity changes: escalate at once, de-escalate only after the grace period. */
        UPDATE t
           SET t.severity = s.severity
        OUTPUT inserted.issue_id, deleted.severity, inserted.severity INTO @chg(issue_id, old_sev, new_sev)
        FROM mon.Issue AS t
        JOIN #Issue AS s ON s.issue_key = t.issue_key
        WHERE t.is_active = 1
          AND t.severity <> s.severity
          AND (s.severity = 'CRITICAL' OR t.last_critical_utc IS NULL
               OR t.last_critical_utc < DATEADD(MINUTE, -@grace, @now));

        INSERT mon.IssueChange(issue_id, change_type, old_severity, new_severity, change_utc)
        SELECT c.issue_id, CASE WHEN c.new_sev = 'CRITICAL' THEN 'ESCALATED' ELSE 'DEESCALATED' END,
               c.old_sev, c.new_sev, @now
        FROM @chg AS c;
        DELETE @chg;

        /* 3. New issues. */
        INSERT mon.Issue(issue_key, category, severity, is_event, database_name, title, detail, ref_id, event_utc,
                         first_seen_utc, last_seen_utc, last_critical_utc, is_active, is_muted)
        OUTPUT inserted.issue_id, NULL, inserted.severity INTO @chg(issue_id, old_sev, new_sev)
        SELECT s.issue_key, s.category, s.severity, s.is_event, s.database_name, s.title, s.detail, s.ref_id, s.event_utc,
               ISNULL(s.first_seen, @now), @now, CASE WHEN s.severity = 'CRITICAL' THEN @now END, 1, s.is_muted
        FROM #Issue AS s
        WHERE NOT EXISTS (SELECT 1 FROM mon.Issue AS t WHERE t.issue_key = s.issue_key AND t.is_active = 1)
          /* an event that already expired never re-opens */
          AND NOT (s.is_event = 1 AND EXISTS (SELECT 1 FROM mon.Issue AS t WHERE t.issue_key = s.issue_key));

        INSERT mon.IssueChange(issue_id, change_type, old_severity, new_severity, change_utc)
        SELECT c.issue_id, 'OPENED', NULL, c.new_sev, @now FROM @chg AS c;
        DELETE @chg;

        /* 4. Resolve (state) / expire (event) issues that disappeared - only for categories evaluated cleanly. */
        UPDATE t
           SET t.is_active = 0, t.resolved_utc = @now,
               t.close_type = CASE WHEN t.is_event = 1 THEN 'EXPIRED' ELSE 'RESOLVED' END
        OUTPUT inserted.issue_id, deleted.severity, CASE WHEN inserted.is_event = 1 THEN 'E' ELSE 'R' END
          INTO @chg(issue_id, old_sev, new_sev)
        FROM mon.Issue AS t
        WHERE t.is_active = 1
          AND t.category IN (SELECT category FROM #Scope)
          AND NOT EXISTS (SELECT 1 FROM #Issue AS s WHERE s.issue_key = t.issue_key)
          AND (t.is_event = 1
               OR t.category = 'BLOCKING'
               OR t.last_seen_utc <= DATEADD(MINUTE, -@grace, @now));

        INSERT mon.IssueChange(issue_id, change_type, old_severity, new_severity, change_utc)
        SELECT c.issue_id, CASE WHEN c.new_sev = 'E' THEN 'EXPIRED' ELSE 'RESOLVED' END, c.old_sev, NULL, @now
        FROM @chg AS c;

        /* Resolved blocking: stamp the final duration into the title. */
        UPDATE i
           SET i.resolved_utc = e.last_seen_utc,   /* close at the last blocked sample, not the next cycle */
               i.title = LEFT(CONCAT(N'Blocking ', mon.fn_Duration(DATEDIFF(SECOND, e.blocked_since_utc, e.last_seen_utc)),
                                     N' - session ', e.head_session_id, N' (', ISNULL(e.head_login, N'?'), N') blocked ',
                                     e.max_blocked_count, N' session(s)',
                                     CASE WHEN e.databases_affected IS NOT NULL THEN CONCAT(N' in ', e.databases_affected) END), 400)
        FROM mon.Issue AS i
        JOIN @chg AS c ON c.issue_id = i.issue_id
        JOIN mon.BlockingEpisode AS e ON e.episode_id = i.ref_id
        WHERE i.category = 'BLOCKING';

        /* Expired events are never mailed. */
        UPDATE mon.IssueChange SET alert_status = 'SKIPPED', alert_utc = @now
        WHERE alert_status IS NULL AND change_type = 'EXPIRED';

        EXEC sys.sp_releaseapplock @Resource = N'mon_IssueMerge', @LockOwner = 'Session';
        EXEC mon.usp_SetComponentStatus 'EVALUATE', 1, @started;
    END TRY
    BEGIN CATCH
        DECLARE @en int = ERROR_NUMBER(), @em nvarchar(2000) = ERROR_MESSAGE();
        IF APPLOCK_MODE('public', N'mon_IssueMerge', 'Session') <> 'NoLock'
            EXEC sys.sp_releaseapplock @Resource = N'mon_IssueMerge', @LockOwner = 'Session';
        EXEC mon.usp_SetComponentStatus 'EVALUATE', 0, @started, @en, @em;
    END CATCH;
END;
GO

/* =============================================================================
   SECTION 8b  -  BACKUP RETENTION / INVENTORY + CHECK MATRIX TOOLS   [rev 5.1]
   ============================================================================= */

/*
   Live retention per database and backup type.
   Evidence: msdb.backupset, RDS native task history (mon.RdsTask, ~36 days kept by AWS)
   and RDS automated log backups (mon.TlogBackup from rds_fn_list_tlog_backup_metadata).
   Per database/type the source with the most rows is used (avoids double counting a
   native backup that appears in both msdb and the RDS task list).
   NOTE: S3 lifecycle rules are invisible to T-SQL; "oldest" = oldest backup still recorded.
*/
CREATE OR ALTER VIEW mon.vw_BackupRetention
AS
/* [rev 5.5] performance rewrite: every source is read ONCE.
   - was: OUTER APPLY per database x type re-evaluated the whole CTE chain (36 x msdb scan)
   - was: scalar UDF mon.fn_ServerToUtc per msdb row (not inlineable) -> offset computed once
   - was: the source-selection CTE re-read all sources -> chosen with window functions in one pass */
WITH Z AS
(
    SELECT DATEPART(TZOFFSET, SYSDATETIMEOFFSET()) AS tz_off_min,
           CONVERT(datetime2(0), SYSUTCDATETIME()) AS now_utc,
           ISNULL((SELECT TRY_CONVERT(int, setting_value) FROM mon.Setting WHERE setting_name = 'backup_retention_target_days'), 7) AS def_target,
           (SELECT TRY_CONVERT(int, NULLIF(setting_value, N'')) FROM mon.Setting WHERE setting_name = 'backup_storage_retention_days') AS def_storage,
           ISNULL((SELECT TRY_CONVERT(int, setting_value) FROM mon.Setting WHERE setting_name = 'diff_backup_enabled'), 0) AS diff_on   /* [5.9] */
), Cfg AS
(
    SELECT c.database_name, c.monitored, c.full_backup,
           CONVERT(bit, CASE WHEN Z.diff_on = 1 THEN c.diff_backup ELSE 0 END) AS diff_backup,
           c.log_backup, c.backup_retention,
           ISNULL(c.retention_days, Z.def_target) AS target_days,
           /* declared lifecycle of files on storage (S3 rule / Ola @CleanupTime); NULL = not declared */
           COALESCE(c.storage_retention_days, Z.def_storage) AS storage_days,
           ISNULL(p.full_max_age_minutes, 1440) AS full_sla, ISNULL(p.log_max_age_minutes, 30) AS log_sla,
           s.recovery_model, ISNULL(s.is_present, 0) AS is_present, s.create_date_utc
    FROM mon.DatabaseCheck AS c
    CROSS JOIN Z
    LEFT JOIN mon.DatabasePolicy AS p ON p.database_name = c.database_name
    LEFT JOIN mon.DatabaseStatus AS s ON s.database_name = c.database_name
), Ev AS
(
    /* msdb history: one row per backup, files = media families (striped backups count every file) */
    SELECT b.database_name COLLATE DATABASE_DEFAULT AS database_name,
           CONVERT(varchar(4), CASE b.type WHEN 'D' THEN 'FULL' WHEN 'I' THEN 'DIFF' ELSE 'LOG' END) AS btype,
           CONVERT(varchar(20), 'MSDB') AS src,
           CONVERT(datetime2(0), DATEADD(MINUTE, -Z.tz_off_min, b.backup_finish_date)) AS t,
           CONVERT(bigint, COALESCE(b.compressed_backup_size, b.backup_size)) AS bytes,
           ISNULL(mf.n, 1) AS files, CONVERT(int, NULL) AS on_storage,
           CONVERT(numeric(25,0), b.first_lsn) AS first_lsn, CONVERT(numeric(25,0), b.last_lsn) AS last_lsn
    FROM msdb.dbo.backupset AS b
    CROSS JOIN Z
    LEFT JOIN (SELECT media_set_id, COUNT(*) AS n FROM msdb.dbo.backupmediafamily GROUP BY media_set_id) AS mf
           ON mf.media_set_id = b.media_set_id
    WHERE b.type IN ('D', 'I', 'L')
      AND NOT (b.type = 'L' AND b.is_copy_only = 1)        /* [5.12.1] copy-only log backups are not part of the chain */
      AND b.backup_finish_date >= DATEADD(DAY, -400, GETDATE())
    UNION ALL
    /* RDS native backup to S3 (task history kept ~36 days by AWS) */
    SELECT r.database_name, CASE WHEN r.task_type = N'BACKUP_DB' THEN 'FULL' ELSE 'DIFF' END, 'RDS_TASK',
           r.last_updated_utc, CONVERT(bigint, NULL), 1, CONVERT(int, NULL), CONVERT(numeric(25,0), NULL), CONVERT(numeric(25,0), NULL)
    FROM mon.RdsTask AS r
    WHERE r.lifecycle = N'SUCCESS' AND r.task_type IN (N'BACKUP_DB', N'BACKUP_DB_DIFFERENTIAL')
      AND r.database_name IS NOT NULL AND r.last_updated_utc IS NOT NULL
    UNION ALL
    /* RDS automated log backups: on_storage = RDS still lists the file (daily full scan) */
    SELECT t.database_name, 'LOG', 'RDS_TLOG', t.backup_file_time_utc, t.file_size_bytes, 1,
           CASE WHEN t.last_seen_utc >= DATEADD(HOUR, -26, Z.now_utc) THEN 1 ELSE 0 END,
           CONVERT(numeric(25,0), NULL), CONVERT(numeric(25,0), NULL)
    FROM mon.TlogBackup AS t
    CROSS JOIN Z
    WHERE t.backup_file_time_utc >= DATEADD(DAY, -35, Z.now_utc)
    UNION ALL
    /* Ola Hallengren DatabaseBackup (dbo.CommandLog) */
    SELECT o.database_name, o.backup_type, 'OLA', o.end_utc, CONVERT(bigint, NULL), ISNULL(o.file_count, 1), CONVERT(int, NULL),
           CONVERT(numeric(25,0), NULL), CONVERT(numeric(25,0), NULL)
    FROM mon.OlaCommand AS o
    WHERE o.backup_type IS NOT NULL AND ISNULL(o.error_number, 0) = 0 AND o.end_utc IS NOT NULL AND o.database_name IS NOT NULL
), LastFull AS
(
    /* [5.12.1] newest FULL from any source: a chain break before it is closed (history only) */
    SELECT Ev.database_name, MAX(Ev.t) AS last_full_utc FROM Ev WHERE Ev.btype = 'FULL' GROUP BY Ev.database_name
), Ranked AS
(
    /* per database/type keep only the source with the most rows (no double counting) - one pass */
    SELECT Ev.*, COUNT(*) OVER (PARTITION BY Ev.database_name, Ev.btype, Ev.src) AS n_src
    FROM Ev
), Picked AS
(
    SELECT R.*, DENSE_RANK() OVER (PARTITION BY R.database_name, R.btype ORDER BY R.n_src DESC, R.src) AS src_rank
    FROM Ranked AS R
), E0 AS
(
    SELECT P.database_name, P.btype, P.src, P.t, P.bytes, P.files, P.on_storage, P.first_lsn,
           LAG(P.t) OVER (PARTITION BY P.database_name, P.btype ORDER BY P.t) AS prev_t,
           LAG(P.last_lsn) OVER (PARTITION BY P.database_name, P.btype ORDER BY P.t) AS prev_last_lsn
    FROM Picked AS P
    WHERE P.src_rank = 1
), E AS
(
    /* per-row flags computed here, so the aggregates below reference inner columns only (Msg 8124) */
    SELECT E0.*,
           CASE WHEN k.storage_days IS NOT NULL AND E0.t >= DATEADD(DAY, -k.storage_days, Z.now_utc)
                THEN E0.files ELSE 0 END AS files_in_policy_row,
           CASE WHEN E0.btype <> 'DIFF' AND E0.prev_t IS NOT NULL
                 AND E0.t >= DATEADD(DAY, -k.target_days, Z.now_utc)
                 AND DATEDIFF(MINUTE, E0.prev_t, E0.t) > 1.25 * CASE E0.btype WHEN 'FULL' THEN k.full_sla ELSE k.log_sla END
                THEN 1 ELSE 0 END AS is_gap,
           CASE WHEN E0.t >= DATEADD(HOUR, -24, Z.now_utc) THEN E0.files ELSE 0 END AS files_24h_row,
           /* [5.12.1] real LOG chain break: this backup does not start where the previous one ended (LSN) */
           CASE WHEN E0.btype = 'LOG' AND E0.src = 'MSDB' AND E0.prev_last_lsn IS NOT NULL AND E0.first_lsn > E0.prev_last_lsn
                 AND E0.t >= DATEADD(DAY, -k.target_days, Z.now_utc) THEN 1 ELSE 0 END AS is_break,
           /* open = no FULL backup after the break started: point-in-time restore from the latest FULL is broken */
           CASE WHEN E0.btype = 'LOG' AND E0.src = 'MSDB' AND E0.prev_last_lsn IS NOT NULL AND E0.first_lsn > E0.prev_last_lsn
                 AND (lf.last_full_utc IS NULL OR lf.last_full_utc <= E0.prev_t) THEN 1 ELSE 0 END AS is_open_break
    FROM E0
    JOIN Cfg AS k ON k.database_name = E0.database_name
    LEFT JOIN LastFull AS lf ON lf.database_name = E0.database_name
    CROSS JOIN Z
), A AS
(
    /* aggregated ONCE for all databases and types */
    SELECT E.database_name, E.btype,
           MAX(E.src) AS source_name, COUNT(*) AS backup_count, MIN(E.t) AS oldest_utc, MAX(E.t) AS newest_utc,
           AVG(CONVERT(bigint, DATEDIFF(MINUTE, E.prev_t, E.t))) AS avg_interval_min,
           AVG(E.bytes) AS avg_bytes, SUM(E.bytes) AS total_bytes,
           SUM(E.files) AS files_total,
           SUM(E.files_24h_row) AS files_24h,
           SUM(CASE WHEN E.on_storage = 1 THEN E.files ELSE 0 END) AS files_listed,
           SUM(E.files_in_policy_row) AS files_in_policy,
           SUM(E.is_gap) AS gaps_raw,
           SUM(E.is_break) AS breaks_raw,
           SUM(E.is_open_break) AS open_breaks_raw
    FROM E
    GROUP BY E.database_name, E.btype
)
SELECT c.database_name, bt.btype AS backup_type,
       a.source_name, ISNULL(a.backup_count, 0) AS backup_count, a.oldest_utc, a.newest_utc,
       CONVERT(decimal(9,1), DATEDIFF(MINUTE, a.oldest_utc, Z.now_utc) / 1440.0) AS retention_days,
       c.target_days,
       /* [5.12.1] historical slow intervals inside the target window (> 1.25 x SLA, FULL and LOG): information only -
          the next backup closed them (a late LOG backup still contains every log record; a missed FULL is covered by the
          previous FULL + logs). An interval that is still open is the FULL / LOG SLA check's job. */
       CASE WHEN bt.btype = 'DIFF' THEN NULL ELSE a.gaps_raw END AS gaps,
       a.avg_interval_min, a.avg_bytes, a.total_bytes,
       ISNULL(a.files_total, 0) AS files_total, ISNULL(a.files_24h, 0) AS files_24h,
       CASE WHEN a.source_name = 'RDS_TLOG' THEN NULL ELSE c.storage_days END AS storage_days,   /* RDS log files follow RDS retention */
       CASE WHEN a.source_name = 'RDS_TLOG' THEN a.files_listed
            WHEN c.storage_days IS NOT NULL THEN a.files_in_policy END AS files_on_storage,
       CASE WHEN a.source_name = 'RDS_TLOG' THEN 'RDS list'
            WHEN c.storage_days IS NOT NULL THEN 'estimated'
            ELSE 'not declared' END AS storage_basis,
       CASE
           WHEN c.monitored = 0 OR c.backup_retention = 0 OR c.is_present = 0 THEN 'OFF'
           WHEN bt.btype = 'FULL' AND c.full_backup = 0 THEN 'OFF'
           WHEN bt.btype = 'DIFF' AND c.diff_backup = 0 THEN 'OFF'
           WHEN bt.btype = 'LOG'  AND (c.log_backup = 0 OR ISNULL(c.recovery_model, N'') <> N'FULL') THEN 'N/A'
           /* no DIFF rows at all = the database uses FULL (+LOG) only; DIFF age is covered by the DIFF check */
           WHEN bt.btype = 'DIFF' AND ISNULL(a.backup_count, 0) = 0 THEN 'N/A'
           WHEN ISNULL(a.backup_count, 0) = 0 THEN 'NONE'
           WHEN a.oldest_utc > DATEADD(DAY, -c.target_days, Z.now_utc)
                AND ISNULL(c.create_date_utc, '19000101') < DATEADD(DAY, -c.target_days, Z.now_utc) THEN 'SHORT'
           /* declared storage lifecycle deletes files before the required retention */
           WHEN c.storage_days IS NOT NULL AND c.storage_days < c.target_days AND ISNULL(a.source_name, '') <> 'RDS_TLOG' THEN 'POLICY'
           /* [5.12.1] GAPS = the LOG chain is broken (LSN) AFTER the newest FULL: take a FULL backup */
           WHEN bt.btype = 'LOG' AND a.open_breaks_raw > 0 THEN 'GAPS'
           ELSE 'OK'
       END AS status,
       CASE WHEN bt.btype = 'LOG' THEN ISNULL(a.breaks_raw, 0) END AS chain_breaks,
       CASE WHEN bt.btype = 'LOG' THEN ISNULL(a.open_breaks_raw, 0) END AS open_breaks,
       lf.last_full_utc
FROM Cfg AS c
CROSS JOIN Z
CROSS JOIN (VALUES ('FULL'), ('DIFF'), ('LOG')) AS bt(btype)
LEFT JOIN A AS a ON a.database_name = c.database_name AND a.btype = bt.btype
LEFT JOIN LastFull AS lf ON lf.database_name = c.database_name;
GO

/* Daily snapshot (called by the hourly job; idempotent per day). Also feeds RETENTION issues. */
CREATE OR ALTER PROCEDURE mon.usp_SnapshotBackupInventory
    @Force bit = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET LOCK_TIMEOUT 10000;
    SET DEADLOCK_PRIORITY LOW;
    DECLARE @today date = CONVERT(date, SYSUTCDATETIME()), @started datetime2(3) = SYSUTCDATETIME();
    BEGIN TRY
        IF @Force = 0 AND EXISTS (SELECT 1 FROM mon.BackupInventoryDaily WHERE snapshot_date = @today) RETURN;
        DELETE FROM mon.BackupInventoryDaily WHERE snapshot_date = @today;
        INSERT mon.BackupInventoryDaily(snapshot_date, database_name, backup_type, status, source_name, backup_count,
                                        oldest_utc, newest_utc, retention_days, target_days, gaps, avg_interval_min,
                                        avg_bytes, total_bytes, files_total, files_24h, files_on_storage,
                                        storage_days, storage_basis, chain_breaks, open_breaks, last_full_utc)
        SELECT @today, r.database_name, r.backup_type, r.status, r.source_name, r.backup_count,
               r.oldest_utc, r.newest_utc, r.retention_days, r.target_days, r.gaps, r.avg_interval_min,
               r.avg_bytes, r.total_bytes, r.files_total, r.files_24h, r.files_on_storage,
               r.storage_days, r.storage_basis, r.chain_breaks, r.open_breaks, r.last_full_utc
        FROM mon.vw_BackupRetention AS r;
        EXEC mon.usp_SetComponentStatus 'BACKUP_INVENTORY', 1, @started;
    END TRY
    BEGIN CATCH
        DECLARE @en int = ERROR_NUMBER(), @em nvarchar(2000) = ERROR_MESSAGE();
        EXEC mon.usp_SetComponentStatus 'BACKUP_INVENTORY', 0, @started, @en, @em;
    END CATCH;
END;
GO

/* [5.12.1] snapshots taken before 5.12.1 marked any slow interval as GAPS; only an open LOG chain break is GAPS now */
UPDATE mon.BackupInventoryDaily SET status = 'OK' WHERE status = 'GAPS' AND open_breaks IS NULL;
GO

/*
   Everything that is checked on this server, in one call (SSMS grid friendly):
     1) database matrix with check marks   2) server-level checks
     3) catalog: what each check does + which setting tunes it   4) last 50 changes (audit)
*/
CREATE OR ALTER PROCEDURE mon.usp_ShowChecks
    @Database sysname = N'%'
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @y nchar(1) = NCHAR(10004), @na nvarchar(3) = N'n/a', @def int = ISNULL(mon.fn_SettingInt('backup_retention_target_days'), 7),
            @diff_on int = ISNULL(mon.fn_SettingInt('diff_backup_enabled'), 0);   /* [5.9] */

    SELECT c.database_name AS [Database],
           ISNULL(s.recovery_model, N'?') AS [Recovery],
           CASE WHEN c.monitored = 1 THEN @y ELSE N'' END AS [Monitored],
           CASE WHEN c.monitored = 0 THEN N'-' WHEN c.full_backup = 1 THEN @y ELSE N'' END AS [Full],
           CASE WHEN c.monitored = 0 THEN N'-' WHEN @diff_on = 0 THEN N'off (global)' WHEN c.diff_backup = 1 THEN @y ELSE N'' END AS [Diff],
           CASE WHEN c.monitored = 0 THEN N'-' WHEN ISNULL(s.recovery_model, N'FULL') <> N'FULL' THEN @na
                WHEN c.log_backup = 1 THEN @y ELSE N'' END AS [Log],
           CASE WHEN c.monitored = 0 THEN N'-' WHEN c.backup_retention = 1 THEN @y ELSE N'' END AS [Retention],
           CONCAT(ISNULL(c.retention_days, @def), N'd', CASE WHEN c.retention_days IS NULL THEN N' (default)' END) AS [Retention target],
           CASE WHEN c.monitored = 0 THEN N'-' WHEN c.checkdb = 1 THEN @y ELSE N'' END AS [CHECKDB],
           CASE WHEN c.monitored = 0 THEN N'-' WHEN c.log_used = 1 THEN @y ELSE N'' END AS [Log used],
           CASE WHEN c.monitored = 0 THEN N'-' WHEN c.vlf_count = 1 THEN @y ELSE N'' END AS [VLF],
           CASE WHEN c.monitored = 0 THEN N'-' WHEN c.file_near_max = 1 THEN @y ELSE N'' END AS [File max],
           CASE WHEN c.monitored = 0 THEN N'-' WHEN c.config_drift = 1 THEN @y ELSE N'' END AS [Drift],
           CASE WHEN c.monitored = 0 THEN N'-' WHEN c.config_best_practice = 1 THEN @y ELSE N'' END AS [Config],
           CASE WHEN c.monitored = 0 THEN N'-' WHEN c.query_store = 1 THEN @y ELSE N'' END AS [Query Store],
           CASE WHEN c.monitored = 0 THEN N'-' WHEN c.blocking = 1 THEN @y ELSE N'' END AS [Blocking],
           CASE WHEN c.monitored = 0 THEN N'-' WHEN c.long_queries = 1 THEN @y ELSE N'' END AS [Long queries],
           CASE WHEN c.monitored = 0 THEN N'-' WHEN c.open_trans = 1 THEN @y ELSE N'' END AS [Open trans],
           CASE WHEN c.monitored = 0 THEN N'-' WHEN c.deadlocks = 1 THEN @y ELSE N'' END AS [Deadlocks],
           CASE WHEN c.monitored = 0 THEN N'-' WHEN c.io_latency = 1 THEN @y ELSE N'' END AS [I/O latency],
           CONCAT(p.full_max_age_minutes, N' / ', p.diff_max_age_minutes, N' / ', p.log_max_age_minutes, N' min') AS [SLA full/diff/log],
           c.notes AS [Notes],
           CASE WHEN ISNULL(s.is_present, 1) = 0 THEN N'DROPPED' ELSE N'' END AS [State],
           c.modified_utc AS [Modified UTC], c.modified_by AS [Modified by]
    FROM mon.DatabaseCheck AS c
    LEFT JOIN mon.DatabaseStatus AS s ON s.database_name = c.database_name
    LEFT JOIN mon.DatabasePolicy AS p ON p.database_name = c.database_name
    WHERE c.database_name LIKE @Database
    ORDER BY c.monitored DESC, c.database_name;

    SELECT s.check_code AS [Code], s.display_name AS [Server-level check],
           CASE WHEN s.is_enabled = 1 THEN @y ELSE N'' END AS [Enabled],
           k.description AS [What it checks], k.threshold_info AS [Tuned by], s.notes AS [Notes],
           s.modified_utc AS [Modified UTC], s.modified_by AS [Modified by]
    FROM mon.ServerCheck AS s
    JOIN mon.CheckCatalog AS k ON k.check_code = s.check_code
    ORDER BY k.sort_order;

    SELECT k.check_code AS [Code], k.scope AS [Scope], k.display_name AS [Check], k.column_name AS [DatabaseCheck column],
           k.description AS [What it checks], k.threshold_info AS [Tuned by], k.key_pattern AS [Issue key pattern]
    FROM mon.CheckCatalog AS k
    ORDER BY k.sort_order;

    SELECT TOP (50) l.changed_utc AS [Changed UTC], l.changed_by AS [By], l.host_name AS [Host], l.object_name AS [Object],
           l.item_name AS [Item], l.property_name AS [Property], l.old_value AS [Old], l.new_value AS [New]
    FROM mon.CheckChangeLog AS l
    ORDER BY l.change_log_id DESC;
END;
GO

/*
   Switch a check ON/OFF.
     @Database : exact name or LIKE pattern (N'%' = all databases). Ignored for server checks.
     @Check    : check code (FULL, LOG, LONGQ, CPU, ...), column name (long_queries), or 'ALL'
                 (= every database-level check except MONITORED).
   Examples:
     EXEC mon.usp_SetCheck @Database = N'DWH_Stage', @Check = 'LOG', @Enabled = 0;
     EXEC mon.usp_SetCheck @Database = N'%',         @Check = 'LONGQ', @Enabled = 0;
     EXEC mon.usp_SetCheck @Database = N'TestRestore', @Check = 'MONITORED', @Enabled = 0;
     EXEC mon.usp_SetCheck @Check = 'CPU', @Enabled = 0;                      -- server level
     EXEC mon.usp_SetCheck @Database = N'MioCore', @Check = 'RETENTION', @Enabled = 1, @RetentionDays = 14;
*/
CREATE OR ALTER PROCEDURE mon.usp_SetCheck
    @Database      sysname = N'%',
    @Check         varchar(40),
    @Enabled       bit,
    @RetentionDays int = NULL,
    @Notes         nvarchar(400) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @code varchar(20), @scope varchar(10), @col sysname, @sql nvarchar(max), @n int;

    IF @Check = 'ALL'
        SET @code = 'ALL';
    ELSE
        SELECT @code = c.check_code, @scope = c.scope, @col = c.column_name
        FROM mon.CheckCatalog AS c
        WHERE c.check_code = @Check OR c.column_name = @Check;
    /* exact name first (names may contain LIKE wildcards such as _ ) */
    IF EXISTS (SELECT 1 FROM mon.DatabaseCheck WHERE database_name = @Database)
        SET @Database = REPLACE(REPLACE(REPLACE(@Database, N'[', N'[[]'), N'_', N'[_]'), N'%', N'[%]');

    IF @code IS NULL
    BEGIN
        RAISERROR(N'Unknown check "%s". Valid codes: SELECT check_code, scope, display_name FROM OPS.mon.CheckCatalog;', 16, 1, @Check);
        RETURN;
    END;

    IF @scope = 'SERVER'
    BEGIN
        UPDATE mon.ServerCheck SET is_enabled = @Enabled, notes = COALESCE(@Notes, notes) WHERE check_code = @code;
        EXEC mon.usp_CloseDisabledIssues;
        SELECT check_code, display_name, is_enabled, notes, modified_utc, modified_by FROM mon.ServerCheck WHERE check_code = @code;
        RETURN;
    END;

    IF NOT EXISTS (SELECT 1 FROM mon.DatabaseCheck WHERE database_name LIKE @Database)
    BEGIN
        RAISERROR(N'No database in OPS.mon.DatabaseCheck matches "%s".', 16, 1, @Database);
        RETURN;
    END;

    IF @code = 'ALL'
        SET @sql = N'UPDATE mon.DatabaseCheck SET '
                 + STUFF((SELECT N', ' + QUOTENAME(c.column_name) + N' = @e'
                          FROM mon.CheckCatalog AS c
                          WHERE c.scope = 'DATABASE' AND c.column_name IS NOT NULL AND c.check_code <> 'MONITORED'
                          ORDER BY c.sort_order
                          FOR XML PATH(''), TYPE).value('(./text())[1]', 'nvarchar(max)'), 1, 2, N'')
                 + N' WHERE database_name LIKE @db;';
    ELSE
        SET @sql = N'UPDATE mon.DatabaseCheck SET ' + QUOTENAME(@col) + N' = @e WHERE database_name LIKE @db;';

    SELECT @n = COUNT(*) FROM mon.DatabaseCheck WHERE database_name LIKE @Database;
    EXEC sys.sp_executesql @sql, N'@e bit, @db sysname', @e = @Enabled, @db = @Database;

    IF @RetentionDays IS NOT NULL
        UPDATE mon.DatabaseCheck SET retention_days = NULLIF(@RetentionDays, 0) WHERE database_name LIKE @Database;
    IF @Notes IS NOT NULL
        UPDATE mon.DatabaseCheck SET notes = @Notes WHERE database_name LIKE @Database;

    DECLARE @closed int;
    EXEC mon.usp_CloseDisabledIssues @Closed = @closed OUTPUT;
    PRINT CONCAT(N'Updated ', @n, N' database(s). ', ISNULL(@closed, 0), N' open issue(s) of disabled checks closed now (silently); re-enabled checks are evaluated at the next 5-minute cycle.');
    EXEC mon.usp_ShowChecks @Database = @Database;
END;
GO

/* Retention grid for SSMS (live) - @Live = 0 reads today's snapshot (fast). */
CREATE OR ALTER PROCEDURE mon.usp_ShowBackupRetention
    @Database sysname = N'%',
    @Live     bit = 1
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @tz nvarchar(100) = ISNULL(mon.fn_Setting('display_time_zone'), N'Eastern Standard Time');

    /* [rev 5.3] the view scans msdb.backupset: evaluate it ONCE (it was evaluated twice) and
       read the totals from the daily snapshot when @Live = 0, so the fast path never touches msdb. */
    CREATE TABLE #R (database_name sysname, backup_type nvarchar(20), status nvarchar(20), backup_count bigint,
                     files_total bigint, files_24h bigint, files_on_storage bigint, storage_basis nvarchar(100),
                     total_bytes decimal(38,0), oldest_utc datetime2(3), newest_utc datetime2(3),
                     retention_days int, target_days int, gaps int, avg_interval_min bigint, avg_bytes decimal(38,0),
                     storage_days int, source_name nvarchar(40), chain_breaks int, open_breaks int, last_full_utc datetime2(0));
    IF @Live = 1
        INSERT #R
        SELECT r.database_name, r.backup_type, r.status, r.backup_count, r.files_total, r.files_24h, r.files_on_storage,
               r.storage_basis, r.total_bytes, r.oldest_utc, r.newest_utc, r.retention_days, r.target_days, r.gaps,
               r.avg_interval_min, r.avg_bytes, r.storage_days, r.source_name, r.chain_breaks, r.open_breaks, r.last_full_utc
        FROM mon.vw_BackupRetention AS r
        WHERE r.database_name LIKE @Database;
    ELSE
        INSERT #R (database_name, backup_type, status, backup_count, files_total, files_24h, files_on_storage,
                   storage_basis, total_bytes, oldest_utc, newest_utc)
        SELECT r.database_name, r.backup_type, r.status, r.backup_count, r.files_total, r.files_24h, r.files_on_storage,
               r.storage_basis, r.total_bytes, r.oldest_utc, r.newest_utc
        FROM mon.BackupInventoryDaily AS r
        WHERE r.snapshot_date = (SELECT MAX(snapshot_date) FROM mon.BackupInventoryDaily)
          AND r.database_name LIKE @Database;

    IF @Live = 1
        SELECT r.database_name AS [Database], r.backup_type AS [Type], r.status AS [Status], r.backup_count AS [Count],
               mon.fn_UtcToLocal(r.oldest_utc, @tz) AS [Oldest (local)], mon.fn_UtcToLocal(r.newest_utc, @tz) AS [Newest (local)],
               r.retention_days AS [Retention days], r.target_days AS [Target days],
               CASE WHEN r.open_breaks > 0 THEN CONCAT(r.open_breaks, N' OPEN chain break(s) - take a FULL backup')
                    WHEN r.chain_breaks > 0 THEN CONCAT(r.chain_breaks, N' old chain break(s), closed by FULL ',
                                                        CONVERT(varchar(16), mon.fn_UtcToLocal(r.last_full_utc, @tz), 120),
                                                        N' (no point-in-time restore inside the break)')
                    WHEN r.gaps > 0 THEN CONCAT(r.gaps, N' slow interval(s), history only')
                    ELSE N'' END AS [Gaps (history)],
               mon.fn_Duration(r.avg_interval_min * 60) AS [Avg interval],
               CONVERT(decimal(19,2), r.avg_bytes / 1073741824.0) AS [Avg GB], CONVERT(decimal(19,2), r.total_bytes / 1073741824.0) AS [Total GB],
               r.files_total AS [Files made], r.files_24h AS [Files 24h], r.files_on_storage AS [Files on storage],
               r.storage_basis AS [On-storage basis], r.storage_days AS [Storage policy days],
               r.source_name AS [Source]
        FROM #R AS r
        ORDER BY CASE r.status WHEN 'NONE' THEN 0 WHEN 'SHORT' THEN 1 WHEN 'POLICY' THEN 2 WHEN 'GAPS' THEN 3 WHEN 'OK' THEN 4 ELSE 5 END,
                 r.database_name, CASE r.backup_type WHEN 'FULL' THEN 1 WHEN 'DIFF' THEN 2 ELSE 3 END;
    ELSE
        SELECT r.snapshot_date AS [Snapshot], r.database_name AS [Database], r.backup_type AS [Type], r.status AS [Status],
               r.backup_count AS [Count], mon.fn_UtcToLocal(r.oldest_utc, @tz) AS [Oldest (local)],
               mon.fn_UtcToLocal(r.newest_utc, @tz) AS [Newest (local)], r.retention_days AS [Retention days],
               r.target_days AS [Target days], r.gaps AS [Gaps], CONVERT(decimal(19,2), r.total_bytes / 1073741824.0) AS [Total GB],
               r.files_total AS [Files made], r.files_24h AS [Files 24h], r.files_on_storage AS [Files on storage],
               r.storage_basis AS [On-storage basis], r.storage_days AS [Storage policy days],
               r.source_name AS [Source]
        FROM mon.BackupInventoryDaily AS r
        WHERE r.snapshot_date = (SELECT MAX(snapshot_date) FROM mon.BackupInventoryDaily)
          AND r.database_name LIKE @Database
        ORDER BY CASE r.status WHEN 'NONE' THEN 0 WHEN 'SHORT' THEN 1 WHEN 'GAPS' THEN 2 WHEN 'OK' THEN 3 ELSE 4 END,
                 r.database_name, r.backup_type;

    /* Totals per backup type: files made / still on storage / policy. */
    SELECT r.backup_type AS [Type], COUNT(*) AS [Databases], SUM(r.backup_count) AS [Backups recorded],
           SUM(r.files_total) AS [Files made], SUM(r.files_24h) AS [Files last 24h],
           SUM(r.files_on_storage) AS [Files on storage (known)],
           SUM(CASE WHEN r.storage_basis = 'not declared' THEN 1 ELSE 0 END) AS [DBs without declared storage policy],
           CONVERT(decimal(19,1), SUM(r.total_bytes) / 1073741824.0) AS [Total GB],
           MIN(r.oldest_utc) AS [Oldest UTC], MAX(r.newest_utc) AS [Newest UTC]
    FROM #R AS r
    WHERE r.status NOT IN ('OFF', 'N/A')
    GROUP BY r.backup_type
    ORDER BY CASE r.backup_type WHEN 'FULL' THEN 1 WHEN 'DIFF' THEN 2 ELSE 3 END;

    /* Trend: count and total size per day for the last 30 snapshots. */
    SELECT r.snapshot_date AS [Snapshot], r.backup_type AS [Type], SUM(r.backup_count) AS [Backups],
           SUM(r.files_on_storage) AS [Files on storage],
           CONVERT(decimal(19,1), SUM(r.total_bytes) / 1073741824.0) AS [Total GB],
           SUM(CASE WHEN r.status IN ('NONE', 'SHORT', 'GAPS', 'POLICY') THEN 1 ELSE 0 END) AS [Databases with problems]
    FROM mon.BackupInventoryDaily AS r
    WHERE r.snapshot_date >= DATEADD(DAY, -30, CONVERT(date, SYSUTCDATETIME()))
      AND r.database_name LIKE @Database
    GROUP BY r.snapshot_date, r.backup_type
    ORDER BY r.snapshot_date DESC, r.backup_type;
END;
GO

/* ---------- Datasets for the SSMS custom report (MON_Checks_and_Retention.rdl) ---------- */

CREATE OR ALTER PROCEDURE mon.usp_ReportChecks
AS
BEGIN
    SET NOCOUNT ON;
    /* Long format: one row per database x check; the report pivots it into a matrix. */
    SELECT c.database_name, k.check_code, k.display_name, k.sort_order,
           CASE WHEN k.check_code = 'MONITORED' THEN CASE WHEN c.monitored = 1 THEN 'ON' ELSE 'OFF' END
                WHEN c.monitored = 0 THEN 'NA'
                WHEN k.check_code = 'LOG' AND ISNULL(s.recovery_model, N'FULL') <> N'FULL' THEN 'NA'
                WHEN f.is_enabled = 1 THEN 'ON' ELSE 'OFF' END AS state,
           ISNULL(s.recovery_model, N'?') AS recovery_model, c.notes
    FROM mon.DatabaseCheck AS c
    CROSS JOIN mon.CheckCatalog AS k
    LEFT JOIN mon.vw_DatabaseCheckFlat AS f ON f.database_name = c.database_name AND f.check_code = k.check_code
    LEFT JOIN mon.DatabaseStatus AS s ON s.database_name = c.database_name
    WHERE k.scope = 'DATABASE'
    UNION ALL
    SELECT N'(server)', s.check_code, s.display_name, k.sort_order,
           CASE WHEN s.is_enabled = 1 THEN 'ON' ELSE 'OFF' END, N'', s.notes
    FROM mon.ServerCheck AS s JOIN mon.CheckCatalog AS k ON k.check_code = s.check_code;
END;
GO

CREATE OR ALTER PROCEDURE mon.usp_ReportRetention
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @tz nvarchar(100) = ISNULL(mon.fn_Setting('display_time_zone'), N'Eastern Standard Time');
    SELECT r.database_name, r.backup_type, r.status, r.backup_count,
           CONVERT(nvarchar(16), mon.fn_UtcToLocal(r.oldest_utc, @tz), 120) AS oldest_local,
           CONVERT(nvarchar(16), mon.fn_UtcToLocal(r.newest_utc, @tz), 120) AS newest_local,
           r.retention_days, r.target_days, ISNULL(r.gaps, 0) AS gaps,
           mon.fn_Duration(r.avg_interval_min * 60) AS avg_interval,
           CONVERT(decimal(19,2), r.avg_bytes / 1073741824.0) AS avg_gb,
           CONVERT(decimal(19,2), r.total_bytes / 1073741824.0) AS total_gb,
           r.source_name,
           CASE r.status WHEN 'NONE' THEN 0 WHEN 'SHORT' THEN 1 WHEN 'POLICY' THEN 2 WHEN 'GAPS' THEN 3 WHEN 'OK' THEN 4 ELSE 5 END AS sort_key,
           r.files_total, r.files_24h, r.files_on_storage, r.storage_basis, r.storage_days
    FROM mon.vw_BackupRetention AS r
    WHERE r.status <> 'OFF';
END;
GO

/* [5.10] IOLAT is one server-level issue now (IOLAT:SERVER). Close the old per-file issues (IOLAT:<db>:<file>)
   silently - they were not resolved, the check just changed shape - so the upgrade sends no RESOLVED mail. */
BEGIN TRY
    DECLARE @iochg TABLE(issue_id bigint, old_sev varchar(10));
    UPDATE t SET t.is_active = 0, t.resolved_utc = SYSUTCDATETIME(), t.close_type = 'DISABLED'
    OUTPUT inserted.issue_id, deleted.severity INTO @iochg(issue_id, old_sev)
    FROM mon.Issue AS t
    WHERE t.is_active = 1 AND t.issue_key LIKE N'IOLAT:%' AND t.issue_key <> N'IOLAT:SERVER';
    INSERT mon.IssueChange(issue_id, change_type, old_severity, new_severity, change_utc, alert_status, alert_utc)
    SELECT c.issue_id, 'EXPIRED', c.old_sev, NULL, SYSUTCDATETIME(), 'SKIPPED', SYSUTCDATETIME() FROM @iochg AS c;
    DECLARE @io_closed int = @@ROWCOUNT;
    IF @io_closed > 0 PRINT CONCAT(N'5.10: closed ', @io_closed, N' old per-file I/O latency issue(s) silently (IOLAT is one server-level issue now).');
END TRY
BEGIN CATCH
    PRINT CONCAT(N'5.10: old IOLAT issues not closed: ', ERROR_MESSAGE());
END CATCH;
GO

/* =============================================================================
   SECTION 9  -  EMAIL BUILDING BLOCKS
   ============================================================================= */

CREATE OR ALTER FUNCTION mon.fn_SevRank(@severity varchar(10))
RETURNS int
AS
BEGIN
    RETURN CASE @severity WHEN 'CRITICAL' THEN 2 WHEN 'WARNING' THEN 1 ELSE 0 END;
END;
GO

CREATE OR ALTER FUNCTION mon.fn_EmailShell
(
    @banner_color varchar(7),
    @eyebrow      nvarchar(200),
    @title        nvarchar(300),
    @subtitle     nvarchar(1000),
    @body_rows    nvarchar(max),
    @footer_html  nvarchar(max)
)
RETURNS nvarchar(max)
AS
BEGIN
    /* 1000px centered card; MSO conditional wrapper pins the width in Outlook desktop. */
    RETURN CONCAT(CONVERT(nvarchar(max), N'<!DOCTYPE html><html><head>'),
        N'<meta http-equiv="Content-Type" content="text/html; charset=utf-8">',
        N'<meta name="viewport" content="width=device-width, initial-scale=1">',
        N'<meta name="x-apple-disable-message-reformatting"><title>', mon.fn_HtmlEncode(@title), N'</title>',
        N'<style>td.c{padding:6px 8px;border-bottom:1px solid #E5E7EB;font-size:12px;line-height:16px;vertical-align:top;',
        N'color:#1F2937;font-family:Segoe UI,Arial,Helvetica,sans-serif}',
        N'th.h{padding:7px 8px;font-size:11px;font-weight:700;color:#FFFFFF;background:#1E3A5F;text-align:left;',
        N'text-transform:uppercase;letter-spacing:.4px;white-space:nowrap;font-family:Segoe UI,Arial,Helvetica,sans-serif}',
        N'code{font-family:Consolas,Menlo,monospace;font-size:11px;color:#374151}</style></head>',
        N'<body style="margin:0;padding:0;background:#F3F4F6;-webkit-text-size-adjust:100%">',
        N'<table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" bgcolor="#F3F4F6" style="background:#F3F4F6">',
        N'<tr><td align="center" style="padding:16px 8px">',
        N'<!--[if mso]><table role="presentation" width="1000" cellpadding="0" cellspacing="0" border="0"><tr><td><![endif]-->',
        N'<table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" bgcolor="#FFFFFF" ',
        N'style="max-width:1000px;background:#FFFFFF;border:1px solid #E5E7EB;font-family:Segoe UI,Arial,Helvetica,sans-serif;color:#1F2937">',
        N'<tr><td bgcolor="', @banner_color, N'" style="padding:18px 24px;background:', @banner_color, N';color:#FFFFFF">',
        N'<div style="font-size:11px;letter-spacing:1.2px;text-transform:uppercase;color:#FFFFFF">', mon.fn_HtmlEncode(@eyebrow), N'</div>',
        N'<div style="font-size:22px;line-height:28px;font-weight:700;color:#FFFFFF;margin-top:2px">', mon.fn_HtmlEncode(@title), N'</div>',
        N'<div style="font-size:12px;color:#FFFFFF;margin-top:4px">', @subtitle, N'</div>',
        N'</td></tr>',
        @body_rows,
        N'<tr><td style="padding:18px 24px 22px 24px;border-top:1px solid #E5E7EB;font-size:11px;line-height:16px;color:#6B7280">',
        @footer_html, N'</td></tr>',
        N'</table>',
        N'<!--[if mso]></td></tr></table><![endif]-->',
        N'</td></tr></table></body></html>');
END;
GO

CREATE OR ALTER FUNCTION mon.fn_Kpi(@value nvarchar(60), @label nvarchar(60), @sub nvarchar(100), @level varchar(4))
RETURNS nvarchar(max)
AS
BEGIN
    DECLARE @bg varchar(7) = CASE @level WHEN 'CRIT' THEN '#FEE2E2' WHEN 'WARN' THEN '#FEF3C7' WHEN 'OK' THEN '#F0FDF4' ELSE '#F9FAFB' END,
            @fg varchar(7) = CASE @level WHEN 'CRIT' THEN '#B91C1C' WHEN 'WARN' THEN '#B45309' WHEN 'OK' THEN '#15803D' ELSE '#111827' END;
    RETURN CONCAT(CONVERT(nvarchar(max), N'<td align="center" valign="top" bgcolor="'), @bg,
        N'" style="padding:10px 6px;background:', @bg, N';border:1px solid #FFFFFF">',
        N'<div style="font-size:22px;line-height:26px;font-weight:700;color:', @fg, N'">', mon.fn_HtmlEncode(@value), N'</div>',
        N'<div style="font-size:10px;line-height:13px;color:#374151;text-transform:uppercase;letter-spacing:.5px;font-weight:600">',
        mon.fn_HtmlEncode(@label), N'</div>',
        CASE WHEN @sub IS NOT NULL THEN CONCAT(N'<div style="font-size:10px;color:#6B7280">', mon.fn_HtmlEncode(@sub), N'</div>') END,
        N'</td>');
END;
GO

CREATE OR ALTER FUNCTION mon.fn_KpiRow(@cells nvarchar(max))
RETURNS nvarchar(max)
AS
BEGIN
    RETURN CONCAT(CONVERT(nvarchar(max), N'<tr><td style="padding:14px 24px 0 24px">'),
        N'<table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse;table-layout:fixed"><tr>',
        @cells, N'</tr></table></td></tr>');
END;
GO

CREATE OR ALTER FUNCTION mon.fn_BackupLevel(@status varchar(20))
RETURNS varchar(4)
AS
BEGIN
    RETURN CASE
        WHEN @status IN ('MISSING', 'OVERDUE', 'CHAIN_BROKEN', 'NOT_ONLINE', 'NOT_FOUND') THEN 'CRIT'
        WHEN @status IN ('NEVER', 'UNKNOWN') THEN 'WARN'
        ELSE NULL END;
END;
GO

CREATE OR ALTER FUNCTION mon.fn_BackupCell
(
    @status varchar(20), @finish_utc datetime2(0), @age_min int, @source varchar(20), @tz nvarchar(100)
)
RETURNS nvarchar(max)
AS
BEGIN
    IF @status = 'NOT_REQUIRED'  RETURN mon.fn_Small(N'n/a');
    IF @status = 'NOT_MONITORED' RETURN mon.fn_Pill(N'NOT MONITORED', 'MUTE');
    IF @status IN ('NOT_ONLINE', 'NOT_FOUND') RETURN mon.fn_Small(N'-');
    RETURN CONCAT(CONVERT(nvarchar(max), N''),
        CASE WHEN @status <> 'OK'
             THEN CONCAT(mon.fn_Pill(REPLACE(@status, '_', ' '),
                         CASE WHEN @status = 'PENDING' THEN 'INFO' WHEN @status = 'NEEDS_FULL' THEN 'NA'
                              ELSE ISNULL(mon.fn_BackupLevel(@status), 'WARN') END), N'<br>') END,
        CASE WHEN @finish_utc IS NOT NULL
             THEN CONCAT(mon.fn_Nw(CASE WHEN @age_min < -5   /* [5.7] a time ahead of the clock is a time-zone problem, not a fresh backup */
                                        THEN CONCAT(mon.fn_Pill(N'TIME AHEAD', 'WARN'), N' ', mon.fn_Duration(CONVERT(bigint, -@age_min) * 60))
                                        ELSE CONCAT(N'<b>', mon.fn_Duration(CONVERT(bigint, @age_min) * 60), N' ago</b>') END), N'<br>',
                         mon.fn_Small(mon.fn_Nw(CONCAT(mon.fn_FmtLocal(@finish_utc, @tz), N' &middot; ',
                                             REPLACE(REPLACE(REPLACE(ISNULL(@source, ''), 'DMV_LOG_STATS', 'dmv'),
                                                     'RDS_TASK', 'rds&nbsp;task'), 'RDS_TLOG', 'rds&nbsp;log')))))
             ELSE mon.fn_Small(N'never') END);
END;
GO

CREATE OR ALTER FUNCTION mon.fn_WaitHint(@wait nvarchar(60))
RETURNS nvarchar(200)
AS
BEGIN
    RETURN CASE
        WHEN @wait LIKE N'PAGEIOLATCH%'        THEN N'Reading data pages from storage: memory pressure or missing indexes / scans'
        WHEN @wait = N'WRITELOG'               THEN N'Transaction log write latency or chatty commits'
        WHEN @wait LIKE N'LCK[_]M[_]%'         THEN N'Lock waits: blocking (see blocking section)'
        WHEN @wait IN (N'CXPACKET', N'CXSYNC_PORT', N'CXSYNC_CONSUMER') THEN N'Parallelism: check MAXDOP / cost threshold'
        WHEN @wait = N'SOS_SCHEDULER_YIELD'    THEN N'CPU pressure / spinning scans'
        WHEN @wait = N'RESOURCE_SEMAPHORE'     THEN N'Queries waiting for memory grants'
        WHEN @wait = N'ASYNC_NETWORK_IO'       THEN N'Client not consuming results fast enough (RBAR app / network)'
        WHEN @wait LIKE N'PAGELATCH%'          THEN N'In-memory page contention (tempdb allocation or last-page insert)'
        WHEN @wait = N'THREADPOOL'             THEN N'Worker thread exhaustion - serious'
        WHEN @wait IN (N'HADR_SYNC_COMMIT', N'DBMIRROR_SEND') THEN N'Multi-AZ synchronous commit to the standby'
        WHEN @wait LIKE N'IO[_]COMPLETION'     THEN N'Non-data I/O (sort/hash spills, backups)'
        WHEN @wait = N'OLEDB'                  THEN N'Linked server / DMV calls'
        WHEN @wait LIKE N'PREEMPTIVE%'         THEN N'External OS calls'
        WHEN @wait = N'LATCH_EX' OR @wait = N'LATCH_SH' THEN N'Non-page latch contention'
        ELSE N'' END;
END;
GO

/* =============================================================================
   SECTION 10  -  IMMEDIATE ALERTS  (change-only)
   Mail is produced ONLY when there is at least one:
     - OPENED or ESCALATED issue at/above alert_min_severity (not muted)
     - RESOLVED issue that had been alerted
     - optional reminder (reminder_minutes > 0)
   Nothing new -> no mail. Failed sends stay pending and are retried.
   ============================================================================= */
CREATE OR ALTER PROCEDURE mon.usp_SendAlertsCore
    @PreviewOnly bit = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT OFF;

    /* [rev 5.3] never alert on a check that was just switched off */
    BEGIN TRY EXEC mon.usp_CloseDisabledIssues; END TRY BEGIN CATCH END CATCH;

    DECLARE @now datetime2(0) = SYSUTCDATETIME(), @started datetime2(3) = SYSUTCDATETIME();
    DECLARE @enabled bit       = ISNULL(mon.fn_SettingInt('send_immediate_alerts'), 1),
            @profile sysname   = mon.fn_Setting('mail_profile'),
            @recipients nvarchar(4000) = mon.fn_Setting('alert_recipients'),
            @server nvarchar(128) = ISNULL(mon.fn_Setting('server_label'), @@SERVERNAME),
            @tz nvarchar(100)  = ISNULL(mon.fn_Setting('display_time_zone'), N'Eastern Standard Time'),
            @min_rank int      = mon.fn_SevRank(ISNULL(mon.fn_Setting('alert_min_severity'), N'CRITICAL')),
            @on_resolve bit    = ISNULL(mon.fn_SettingInt('alert_on_resolve'), 1),
            @reminder int      = ISNULL(mon.fn_SettingInt('reminder_minutes'), 0),
            @suppress int      = ISNULL(mon.fn_SettingInt('realert_suppress_minutes'), 60),
            @brief bit         = CASE WHEN ISNULL(mon.fn_Setting('alert_style'), N'BRIEF') = N'FULL' THEN 0 ELSE 1 END,   /* [5.7.1] */
            @job_rem int       = ISNULL(mon.fn_SettingInt('jobfail_reminder_minutes'), 1440);                              /* [5.7.2] */

    /* High-water mark: only changes committed before this point are handled in this pass,
       so a change merged concurrently by another session is never marked SKIPPED unseen. */
    DECLARE @hwm bigint = ISNULL((SELECT MAX(change_id) FROM mon.IssueChange), 0);

    BEGIN TRY
        IF @PreviewOnly = 0
        BEGIN
            /* Outbox reconciliation: sp_send_dbmail only QUEUES mail. If Database Mail later reports
               the item as failed, re-open its changes so they are re-sent (once per failed item). */
            BEGIN TRY
                CREATE TABLE #FailedMail(mailitem_id int PRIMARY KEY);
                INSERT #FailedMail EXEC sys.sp_executesql N'
                    SELECT mailitem_id FROM msdb.dbo.rds_fn_sysmail_allitems()
                    WHERE sent_status = N''failed'' AND send_request_date >= DATEADD(DAY, -1, GETDATE());';
            END TRY
            BEGIN CATCH
                BEGIN TRY
                    INSERT #FailedMail EXEC sys.sp_executesql N'
                        SELECT mailitem_id FROM msdb.dbo.sysmail_allitems
                        WHERE sent_status = N''failed'' AND send_request_date >= DATEADD(DAY, -1, GETDATE());';
                END TRY
                BEGIN CATCH
                END CATCH;
            END CATCH;

            IF OBJECT_ID(N'tempdb..#FailedMail') IS NOT NULL
            BEGIN
                DECLARE @failed_nid TABLE(notification_id bigint PRIMARY KEY);
                UPDATE n SET send_ok = 0, error_message = N'Database Mail reported the item as failed; changes re-queued.'
                OUTPUT inserted.notification_id INTO @failed_nid
                FROM mon.Notification AS n
                JOIN #FailedMail AS f ON f.mailitem_id = n.mailitem_id
                WHERE n.notification_type = 'ALERT' AND n.send_ok = 1 AND n.created_utc >= DATEADD(DAY, -1, @now);

                UPDATE c SET alert_status = NULL, alert_utc = NULL, notification_id = NULL
                FROM mon.IssueChange AS c JOIN @failed_nid AS f ON f.notification_id = c.notification_id;
            END;

            IF @enabled = 0
            BEGIN
                UPDATE mon.IssueChange SET alert_status = 'SKIPPED', alert_utc = @now
                WHERE alert_status IS NULL AND change_id <= @hwm;
                RETURN;
            END;
            /* Never mail stale history (e.g. after a long mail outage) - the digest covers it. */
            UPDATE mon.IssueChange SET alert_status = 'SKIPPED', alert_utc = @now
            WHERE alert_status IS NULL AND change_id <= @hwm AND change_utc < DATEADD(HOUR, -24, @now);
        END;

        CREATE TABLE #A
        (
            change_id bigint NULL, issue_id bigint NOT NULL, kind varchar(12) NOT NULL,
            severity varchar(10) NOT NULL, change_utc datetime2(0) NOT NULL
        );

        INSERT #A(change_id, issue_id, kind, severity, change_utc)
        SELECT c.change_id, c.issue_id, c.change_type, ISNULL(c.new_severity, c.old_severity), c.change_utc
        FROM mon.IssueChange AS c
        JOIN mon.Issue AS i ON i.issue_id = c.issue_id
        WHERE c.alert_status IS NULL
          AND c.change_id <= @hwm
          AND i.is_muted = 0
          AND i.issue_key NOT LIKE N'MAIL:%'      /* never mail about mail failures (feedback loop) */
          AND (
                (c.change_type = 'OPENED' AND i.is_active = 1 AND mon.fn_SevRank(c.new_severity) >= @min_rank)
             OR (c.change_type = 'ESCALATED' AND i.is_active = 1 AND mon.fn_SevRank(c.new_severity) >= @min_rank
                 AND (i.alert_sent_utc IS NULL OR ISNULL(i.alert_severity, '') <> 'CRITICAL'
                      OR i.alert_sent_utc < DATEADD(MINUTE, -@suppress, @now)))
             OR (c.change_type = 'RESOLVED' AND @on_resolve = 1 AND i.alert_sent_utc IS NOT NULL)
              );

        IF @reminder > 0
            INSERT #A(change_id, issue_id, kind, severity, change_utc)
            SELECT NULL, i.issue_id, 'REMINDER', i.severity, @now
            FROM mon.Issue AS i
            WHERE i.is_active = 1 AND i.is_muted = 0 AND i.is_event = 0 AND i.severity = 'CRITICAL'
              AND i.ack_utc IS NULL                     /* [5.6] acknowledged = someone is on it: no reminders */
              AND i.alert_sent_utc IS NOT NULL
              AND COALESCE(i.last_reminder_utc, i.alert_sent_utc) < DATEADD(MINUTE, -@reminder, @now)
              AND NOT EXISTS (SELECT 1 FROM #A AS a WHERE a.issue_id = i.issue_id);

        /* [5.7.2] A failed job is not a one-off: keep mailing it (daily by default) until it succeeds, is disabled,
           or somebody takes it (usp_AckIssue) / mutes it. Independent of the generic reminder_minutes. */
        IF @job_rem > 0
            INSERT #A(change_id, issue_id, kind, severity, change_utc)
            SELECT NULL, i.issue_id, 'REMINDER', i.severity, @now
            FROM mon.Issue AS i
            WHERE i.is_active = 1 AND i.is_muted = 0 AND i.is_event = 0
              AND i.issue_key LIKE N'JOBFAIL:%'
              AND mon.fn_SevRank(i.severity) >= @min_rank
              AND i.ack_utc IS NULL
              AND i.alert_sent_utc IS NOT NULL
              AND COALESCE(i.last_reminder_utc, i.alert_sent_utc) < DATEADD(MINUTE, -@job_rem, @now)
              AND NOT EXISTS (SELECT 1 FROM #A AS a WHERE a.issue_id = i.issue_id);

        IF @PreviewOnly = 0
            UPDATE c SET alert_status = 'SKIPPED', alert_utc = @now
            FROM mon.IssueChange AS c
            WHERE c.alert_status IS NULL
              AND c.change_id <= @hwm
              AND NOT EXISTS (SELECT 1 FROM #A AS a WHERE a.change_id = c.change_id);

        IF NOT EXISTS (SELECT 1 FROM #A)
        BEGIN
            IF @PreviewOnly = 1 SELECT N'(no pending alert changes - no mail would be sent)' AS preview;
            RETURN;   /* <<< CHANGE-ONLY: nothing new, nothing sent */
        END;

        DECLARE @n_new int = (SELECT COUNT(*) FROM #A WHERE kind = 'OPENED'),
                @n_esc int = (SELECT COUNT(*) FROM #A WHERE kind = 'ESCALATED'),
                @n_res int = (SELECT COUNT(*) FROM #A WHERE kind = 'RESOLVED'),
                @n_rem int = (SELECT COUNT(*) FROM #A WHERE kind = 'REMINDER'),
                @total int = (SELECT COUNT(*) FROM #A);
        DECLARE @worst varchar(10) =
            CASE WHEN EXISTS (SELECT 1 FROM #A WHERE kind <> 'RESOLVED' AND severity = 'CRITICAL') THEN 'CRITICAL'
                 WHEN EXISTS (SELECT 1 FROM #A WHERE kind <> 'RESOLVED') THEN 'WARNING'
                 ELSE 'RESOLVED' END;
        DECLARE @top_title nvarchar(400) =
            (SELECT TOP (1) i.title FROM #A AS a JOIN mon.Issue AS i ON i.issue_id = a.issue_id
             ORDER BY CASE WHEN a.kind = 'RESOLVED' THEN 1 ELSE 0 END, mon.fn_SevRank(a.severity) DESC, a.change_utc DESC);
        DECLARE @active_crit int = (SELECT COUNT(*) FROM mon.Issue WHERE is_active = 1 AND severity = 'CRITICAL' AND is_muted = 0),
                @active_warn int = (SELECT COUNT(*) FROM mon.Issue WHERE is_active = 1 AND severity = 'WARNING' AND is_muted = 0);

        DECLARE @subject nvarchar(255) = LEFT(CONCAT(N'[', @server, N'] ',
                                              CASE WHEN @n_rem = @total THEN N'STILL OPEN' ELSE @worst END, N': ', @top_title,   /* [5.7.2] reminder-only mail */
                                              CASE WHEN @total > 1 THEN CONCAT(N' (+', @total - 1, N' more)') END), 255);

        DECLARE @rows_open nvarchar(max), @rows_res nvarchar(max), @rows_ctx nvarchar(max), @body_rows nvarchar(max) = N'';

        SET @rows_open =
        (
            SELECT CONCAT(N'<tr>',
                   mon.fn_Td(mon.fn_Pill(a.severity, mon.fn_SevLevel(a.severity)), mon.fn_SevLevel(a.severity)),
                   mon.fn_Td(mon.fn_Pill(CASE a.kind WHEN 'OPENED' THEN N'NEW' ELSE a.kind END, 'INFO'), NULL),
                   mon.fn_Td(mon.fn_HtmlEncode(i.category), NULL),
                   mon.fn_Td(CONCAT(N'<b>', mon.fn_HtmlEncode(i.title), N'</b><br>',
                                    mon.fn_Small(REPLACE(mon.fn_OneLine(i.detail, CASE WHEN @brief = 1 THEN 400 ELSE 1200 END), N' | ', N'<br>')),
                                    /* [5.13] what to do + where to get more data */
                                    CASE WHEN rb.first_step IS NOT NULL THEN CONCAT(N'<br>', mon.fn_Small(CONCAT(N'&#9654; Next step: ', mon.fn_HtmlEncode(rb.first_step)))) END,
                                    N'<br>', mon.fn_DiagnoseHtml(i.issue_key, i.database_name)), mon.fn_SevLevel(a.severity)),
                   mon.fn_Td(mon.fn_HtmlEncode(ISNULL(i.database_name, N'-')), NULL),
                   mon.fn_Td(CONCAT(mon.fn_Nw(mon.fn_FmtLocal(i.first_seen_utc, @tz)), N'<br>',
                                    mon.fn_Small(CONCAT(N'open ', mon.fn_Duration(DATEDIFF(SECOND, i.first_seen_utc, @now))))), NULL),
                   N'</tr>')
            FROM #A AS a JOIN mon.Issue AS i ON i.issue_id = a.issue_id
            OUTER APPLY (SELECT TOP (1) r.first_step FROM mon.CheckCatalog AS k JOIN mon.Runbook AS r ON r.check_code = k.check_code
                         WHERE k.key_pattern IS NOT NULL AND i.issue_key LIKE k.key_pattern
                         ORDER BY LEN(REPLACE(k.key_pattern, N'%', N'')) DESC) AS rb
            WHERE a.kind <> 'RESOLVED'
            ORDER BY mon.fn_SevRank(a.severity) DESC, a.change_utc DESC
            FOR XML PATH(''), TYPE
        ).value('(./text())[1]', 'nvarchar(max)');

        SET @rows_res =
        (
            SELECT CONCAT(N'<tr>',
                   mon.fn_Td(mon.fn_Pill(N'RESOLVED', 'OK'), 'OK'),
                   mon.fn_Td(mon.fn_HtmlEncode(i.category), NULL),
                   mon.fn_Td(CONCAT(N'<b>', mon.fn_HtmlEncode(i.title), N'</b>',
                                    CASE WHEN i.category = 'BLOCKING' AND e.episode_id IS NOT NULL
                                         THEN CONCAT(N'<br>', mon.fn_Small(CONCAT(N'Final: blocked ',
                                              mon.fn_Duration(DATEDIFF(SECOND, e.blocked_since_utc, e.last_seen_utc)),
                                              N', max ', e.max_blocked_count, N' blocked session(s), head ', e.head_session_id,
                                              N' (', mon.fn_HtmlEncode(ISNULL(e.head_login, N'?')), N')'))) END), NULL),
                   mon.fn_Td(mon.fn_HtmlEncode(ISNULL(i.database_name, N'-')), NULL),
                   mon.fn_Td(mon.fn_Duration(DATEDIFF(SECOND, i.first_seen_utc, i.resolved_utc)), NULL),
                   mon.fn_Td(mon.fn_Nw(mon.fn_FmtLocal(i.resolved_utc, @tz)), NULL),
                   N'</tr>')
            FROM #A AS a
            JOIN mon.Issue AS i ON i.issue_id = a.issue_id
            LEFT JOIN mon.BlockingEpisode AS e ON i.category = 'BLOCKING' AND e.episode_id = i.ref_id
            WHERE a.kind = 'RESOLVED'
            ORDER BY a.change_utc DESC
            FOR XML PATH(''), TYPE
        ).value('(./text())[1]', 'nvarchar(max)');

        IF @brief = 0
        SET @rows_ctx =
        (
            SELECT TOP (15) CONCAT(N'<tr>',
                   mon.fn_Td(mon.fn_Pill(i.severity, mon.fn_SevLevel(i.severity)), NULL),
                   mon.fn_Td(mon.fn_HtmlEncode(i.category), NULL),
                   mon.fn_Td(CONCAT(mon.fn_HtmlEncode(i.title), N'<br>', mon.fn_DiagnoseHtml(i.issue_key, i.database_name)), NULL),
                   mon.fn_Td(mon.fn_Duration(DATEDIFF(SECOND, i.first_seen_utc, @now)), NULL),
                   N'</tr>')
            FROM mon.Issue AS i
            WHERE i.is_active = 1 AND i.is_muted = 0
              AND NOT EXISTS (SELECT 1 FROM #A AS a WHERE a.issue_id = i.issue_id)
            ORDER BY mon.fn_SevRank(i.severity) DESC, i.first_seen_utc
            FOR XML PATH(''), TYPE
        ).value('(./text())[1]', 'nvarchar(max)');

        IF @rows_open IS NOT NULL
            SET @body_rows += mon.fn_Section(N'New / escalated', N'Opened or worsened since the last alert.',
                                             N'Severity|Change|Category|Issue|Database|First seen', @rows_open);
        IF @rows_res IS NOT NULL
            SET @body_rows += mon.fn_Section(N'Resolved', N'Previously alerted issues that cleared.',
                                             N'Status|Category|Issue|Database|Open for|Resolved', @rows_res);
        IF @rows_ctx IS NOT NULL
            SET @body_rows += mon.fn_Section(N'Still active (context)', N'Already alerted or below the alert threshold - no action from this mail.',
                                             N'Severity|Category|Issue|Open for', @rows_ctx);

        DECLARE @body nvarchar(max) = mon.fn_EmailShell(
            CASE @worst WHEN 'CRITICAL' THEN '#B91C1C' WHEN 'WARNING' THEN '#B45309' ELSE '#15803D' END,
            CONCAT(@server, N' - SQL Server alert'),
            CASE @worst WHEN 'RESOLVED' THEN N'Resolved' ELSE CONCAT(@worst, N' alert') END,
            CASE WHEN @brief = 1
                 THEN CONCAT(mon.fn_FmtLocal(@now, @tz), N' ', ISNULL(mon.fn_Setting('display_time_zone_label'), N'ET'),
                             CASE WHEN @total > 1 THEN CONCAT(N' &nbsp;|&nbsp; ', @total, N' changes') END)
                 ELSE CONCAT(@n_new, N' new &middot; ', @n_esc, N' escalated &middot; ', @n_res, N' resolved',
                   CASE WHEN @n_rem > 0 THEN CONCAT(N' &middot; ', @n_rem, N' reminder') END,
                   N' &nbsp;|&nbsp; now active: ', @active_crit, N' critical, ', @active_warn, N' warning',
                   N' &nbsp;|&nbsp; ', mon.fn_FmtLocal(@now, @tz), N' ', ISNULL(mon.fn_Setting('display_time_zone_label'), N'ET')) END,
            @body_rows,
            CASE WHEN @brief = 1
                 THEN CONCAT(N'Sent only when something changes. Details and all open issues: the daily report, or <code>SELECT * FROM OPS.mon.vw_ActiveIssues;</code> ',
                             N'&middot; OPS.mon on ', mon.fn_HtmlEncode(@@SERVERNAME), N'.')
                 ELSE CONCAT(N'<b>Change-only alerting.</b> You get mail only when an issue opens, escalates or resolves. ',
                   N'Mute a known issue: <code>EXEC OPS.mon.usp_MuteIssue @KeyPattern = N''&lt;key&gt;'', @Hours = 8, @Reason = N''...'';</code><br>',
                   N'Live view: <code>SELECT * FROM OPS.mon.vw_ActiveIssues;</code> &middot; blocking chains: <code>OPS.mon.vw_BlockingNow</code><br>',
                   N'Generated ', CONVERT(nvarchar(19), @now, 120), N' UTC by OPS.mon on ', mon.fn_HtmlEncode(@@SERVERNAME), N'.') END);

        IF @PreviewOnly = 1
        BEGIN
            SELECT @subject AS subject, @body AS html_body;
            RETURN;
        END;

        DECLARE @mailitem_id int, @nid bigint, @sent bit = 0,
                @importance varchar(6) = CASE WHEN @worst = 'CRITICAL' THEN 'High' ELSE 'Normal' END;
        BEGIN TRY
            EXEC msdb.dbo.sp_send_dbmail
                 @profile_name = @profile, @recipients = @recipients,
                 @subject = @subject, @body = @body, @body_format = 'HTML',
                 @importance = @importance,
                 @mailitem_id = @mailitem_id OUTPUT;
            SET @sent = 1;
        END TRY
        BEGIN CATCH
            DECLARE @em nvarchar(2000) = ERROR_MESSAGE(), @en int = ERROR_NUMBER();
            INSERT mon.Notification(notification_type, created_utc, subject, recipients, send_ok, error_message, change_count)
            VALUES ('ALERT', @now, @subject, @recipients, 0, @em, @total);
            EXEC mon.usp_SetComponentStatus 'ALERT_MAIL', 0, @started, @en, @em;
            /* changes stay pending -> retried next cycle */
        END CATCH;

        IF @sent = 1
        BEGIN
            /* Queued: bookkeeping must never cause a duplicate send, so each step is independent. */
            BEGIN TRY
                INSERT mon.Notification(notification_type, created_utc, subject, recipients, mailitem_id, send_ok,
                                        change_count, active_critical, active_warning, body_kb)
                VALUES ('ALERT', @now, @subject, @recipients, @mailitem_id, 1, @total, @active_crit, @active_warn, DATALENGTH(@body) / 2048);
                SET @nid = SCOPE_IDENTITY();
            END TRY
            BEGIN CATCH
                SET @nid = NULL;
            END CATCH;

            UPDATE c SET alert_status = 'SENT', alert_utc = @now, notification_id = @nid
            FROM mon.IssueChange AS c JOIN #A AS a ON a.change_id = c.change_id;

            UPDATE i SET alert_sent_utc = @now, alert_severity = i.severity
            FROM mon.Issue AS i JOIN #A AS a ON a.issue_id = i.issue_id
            WHERE a.kind IN ('OPENED', 'ESCALATED');

            UPDATE i SET last_reminder_utc = @now
            FROM mon.Issue AS i JOIN #A AS a ON a.issue_id = i.issue_id
            WHERE a.kind = 'REMINDER';

            EXEC mon.usp_SetComponentStatus 'ALERT_MAIL', 1, @started;
        END;
    END TRY
    BEGIN CATCH
        DECLARE @em2 nvarchar(2000) = ERROR_MESSAGE(), @en2 int = ERROR_NUMBER();
        EXEC mon.usp_SetComponentStatus 'ALERT_MAIL', 0, @started, @en2, @em2;
    END CATCH;
END;
GO

/* =============================================================================
   SECTION 11  -  DAILY DIGEST / WEEKLY HEARTBEAT  (change-only)
   Due from report_hour_local (DST aware) once per local day. Sent only if at
   least one issue OPENED / ESCALATED / DEESCALATED / RESOLVED since the last
   digest; otherwise logged as DIGEST_SKIPPED. On heartbeat_weekday a digest is
   sent even without changes. @Force = 1 sends now; @PreviewOnly = 1 returns HTML.
   ============================================================================= */
CREATE OR ALTER PROCEDURE mon.usp_SendDailyDigest
    @Force       bit = 0,
    @PreviewOnly bit = 0,
    @Scheduled   bit = 0      /* [5.6] called by usp_RunScheduledEmails at a scheduled hour: skip the once-a-day gate, keep change-only */
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT OFF;
    SET LOCK_TIMEOUT 10000;

    DECLARE @now datetime2(0) = SYSUTCDATETIME(), @started datetime2(3) = SYSUTCDATETIME();
    DECLARE @enabled bit       = ISNULL(mon.fn_SettingInt('send_daily_digest'), 1),
            @profile sysname   = mon.fn_Setting('mail_profile'),
            @recipients nvarchar(4000) = mon.fn_Setting('report_recipients'),
            @server nvarchar(128) = ISNULL(mon.fn_Setting('server_label'), @@SERVERNAME),
            @tz nvarchar(100)  = ISNULL(mon.fn_Setting('display_time_zone'), N'Eastern Standard Time'),
            @tzl nvarchar(20)  = ISNULL(mon.fn_Setting('display_time_zone_label'), N'ET'),
            @hour int          = ISNULL(mon.fn_SettingInt('report_hour_local'), 8),
            @hb_day int        = ISNULL(mon.fn_SettingInt('heartbeat_weekday'), 1),
            @cap int           = ISNULL(mon.fn_SettingInt('email_max_rows_per_section'), 40),
            @lookback int      = ISNULL(mon.fn_SettingInt('event_lookback_hours'), 24),
            @retention int     = ISNULL(mon.fn_SettingInt('history_retention_days'), 90),
            @blk_min int       = ISNULL(mon.fn_SettingInt('blocking_alert_minutes'), 10),
            @log_warn int      = ISNULL(mon.fn_SettingInt('log_used_warn_pct'), 80),
            @log_crit int      = ISNULL(mon.fn_SettingInt('log_used_crit_pct'), 90),
            @vlf int           = ISNULL(mon.fn_SettingInt('vlf_warn_count'), 1000),
            @io_ms int         = ISNULL(mon.fn_SettingInt('io_latency_warn_ms'), 50),
            @st_warn int       = ISNULL(mon.fn_SettingInt('storage_free_warn_pct'), 15),
            @st_crit int       = ISNULL(mon.fn_SettingInt('storage_free_crit_pct'), 10),
            @jd_factor decimal(9,2) = ISNULL(TRY_CONVERT(decimal(9,2), mon.fn_Setting('job_duration_factor')), 2.0),
            @jd_min int        = ISNULL(mon.fn_SettingInt('job_duration_min_minutes'), 15);

    DECLARE @local_now datetime2(0) = mon.fn_UtcToLocal(@now, @tz);
    DECLARE @today date = CONVERT(date, @local_now);
    DECLARE @iso_wd int = (DATEPART(WEEKDAY, @local_now) + @@DATEFIRST - 2) % 7 + 1;   /* 1 = Monday */
    DECLARE @since datetime2(0) = (SELECT MAX(created_utc) FROM mon.Notification
                                   WHERE notification_type IN ('DIGEST', 'HEARTBEAT') AND send_ok = 1);
    DECLARE @window_start datetime2(0) = DATEADD(HOUR, -@lookback, @now);
    /* change_id watermarks (not timestamps): a change merged while a digest is being built is never lost. */
    DECLARE @since_id bigint = (SELECT MAX(last_change_id) FROM mon.Notification
                                WHERE notification_type IN ('DIGEST', 'HEARTBEAT') AND send_ok = 1);
    DECLARE @hwm bigint = ISNULL((SELECT MAX(change_id) FROM mon.IssueChange), 0);
    IF @since_id IS NULL   /* first digest ever (or upgraded install): last 24 hours */
        SET @since_id = ISNULL((SELECT MAX(change_id) FROM mon.IssueChange WHERE change_utc <= DATEADD(HOUR, -24, @now)), 0);

    /* [rev 5.3] checks switched off since the last engine cycle must not appear in this digest */
    BEGIN TRY EXEC mon.usp_CloseDisabledIssues; END TRY BEGIN CATCH END CATCH;

    BEGIN TRY
        /* ---------------- due / change-only decision ---------------- */
        IF @Force = 0 AND @PreviewOnly = 0 AND @Scheduled = 0
        BEGIN
            IF @enabled = 0 RETURN;
            IF DATEPART(HOUR, @local_now) < @hour RETURN;
            IF EXISTS (SELECT 1 FROM mon.Notification
                       WHERE report_date_local = @today
                         AND ((notification_type IN ('DIGEST', 'HEARTBEAT') AND send_ok = 1)
                              OR notification_type = 'DIGEST_SKIPPED'))
                RETURN;
        END;

        DECLARE @ch_open int, @ch_res int, @ch_esc int, @ch_total int;
        SELECT @ch_open  = SUM(CASE WHEN change_type = 'OPENED' THEN 1 ELSE 0 END),
               @ch_res   = SUM(CASE WHEN change_type = 'RESOLVED' THEN 1 ELSE 0 END),
               @ch_esc   = SUM(CASE WHEN change_type IN ('ESCALATED', 'DEESCALATED') THEN 1 ELSE 0 END),
               @ch_total = COUNT(*)
        FROM mon.IssueChange
        WHERE change_id > @since_id AND change_id <= @hwm
          AND change_type <> 'EXPIRED';
        SELECT @ch_open = ISNULL(@ch_open, 0), @ch_res = ISNULL(@ch_res, 0), @ch_esc = ISNULL(@ch_esc, 0);

        DECLARE @is_hb_day bit = CASE WHEN @iso_wd = @hb_day THEN 1 ELSE 0 END;
        /* DBA changes to the check matrix / settings also count as a change worth a digest. */
        DECLARE @cfg_changes int = (SELECT COUNT(*) FROM mon.CheckChangeLog
                                    WHERE changed_utc > ISNULL(@since, DATEADD(HOUR, -24, @now)));
        SET @ch_total += @cfg_changes;

        IF @Force = 0 AND @PreviewOnly = 0 AND @ch_total = 0 AND @since IS NOT NULL AND @is_hb_day = 0
        BEGIN
            INSERT mon.Notification(notification_type, created_utc, report_date_local, change_count)
            VALUES ('DIGEST_SKIPPED', @now, @today, 0);     /* <<< CHANGE-ONLY: nothing changed, nothing sent */
            RETURN;
        END;

        DECLARE @kind varchar(20) = CASE WHEN @ch_total = 0 AND @since IS NOT NULL THEN 'HEARTBEAT' ELSE 'DIGEST' END;

        /* ---------------- KPIs ---------------- */
        DECLARE @db_total int, @db_online int, @bk_total int, @bk_ok int, @crit int, @warn int, @muted int,
                @blk_n int, @blk_max bigint, @dl_n int, @jf_n int, @cpu_avg int, @cpu_max int, @cpu_p95 int,
                @ple bigint, @grants_max int, @tdb_max decimal(19,1), @vs_max decimal(19,1), @skipped int;

        SELECT @db_total = COUNT(*), @db_online = SUM(CASE WHEN state_desc = N'ONLINE' THEN 1 ELSE 0 END)
        FROM mon.DatabaseStatus WHERE is_present = 1;

        SELECT @bk_total = COUNT(*),
               @bk_ok = SUM(CASE WHEN full_status IN ('OK', 'NOT_REQUIRED', 'PENDING')
                                  AND diff_status IN ('OK', 'NOT_REQUIRED', 'PENDING')
                                  AND log_status  IN ('OK', 'NOT_REQUIRED', 'PENDING') THEN 1 ELSE 0 END)
        FROM mon.vw_BackupHealth WHERE is_monitored = 1 AND is_present = 1;

        SELECT @crit  = SUM(CASE WHEN severity = 'CRITICAL' AND is_muted = 0 THEN 1 ELSE 0 END),
               @warn  = SUM(CASE WHEN severity = 'WARNING'  AND is_muted = 0 THEN 1 ELSE 0 END),
               @muted = SUM(CASE WHEN is_muted = 1 THEN 1 ELSE 0 END)
        FROM mon.Issue WHERE is_active = 1;

        SELECT @blk_n = SUM(CASE WHEN DATEDIFF(SECOND, blocked_since_utc, last_seen_utc) >= @blk_min * 60 THEN 1 ELSE 0 END),
               @blk_max = MAX(DATEDIFF(SECOND, blocked_since_utc, last_seen_utc))
        FROM mon.BlockingEpisode WHERE last_seen_utc >= @window_start;

        SELECT @dl_n = COUNT(*) FROM mon.Deadlock WHERE event_utc >= @window_start;
        SELECT @jf_n = COUNT(*) FROM mon.AgentFailure WHERE run_start_utc >= @window_start;
        SELECT @cpu_avg = AVG(sql_cpu_pct * 1), @cpu_max = MAX(sql_cpu_pct) FROM mon.CpuSample WHERE sample_utc >= @window_start;
        SELECT TOP (1) @cpu_p95 = CONVERT(int, PERCENTILE_CONT(0.95) WITHIN GROUP (ORDER BY sql_cpu_pct) OVER ())
        FROM mon.CpuSample WHERE sample_utc >= @window_start;
        SELECT TOP (1) @ple = ple_sec FROM mon.PerfSample ORDER BY sample_utc DESC;
        SELECT @grants_max = MAX(memory_grants_pending), @tdb_max = MAX(tempdb_used_mb) / 1024.0,
               @vs_max = MAX(tempdb_version_store_mb) / 1024.0
        FROM mon.PerfSample WHERE sample_utc >= @window_start;
        SELECT @skipped = COUNT(*) FROM mon.Notification
        WHERE notification_type = 'DIGEST_SKIPPED' AND created_utc > ISNULL(@since, '19000101');

        SELECT @crit = ISNULL(@crit, 0), @warn = ISNULL(@warn, 0), @muted = ISNULL(@muted, 0),
               @blk_n = ISNULL(@blk_n, 0), @bk_ok = ISNULL(@bk_ok, 0), @db_online = ISNULL(@db_online, 0);

        DECLARE @overall varchar(10) = CASE WHEN @crit > 0 THEN 'CRITICAL' WHEN @warn > 0 THEN 'WARNING' ELSE 'HEALTHY' END;

        DECLARE @body nvarchar(max) = N'', @rows nvarchar(max), @n int;

        /* ---------------- KPI tiles ---------------- */
        SET @body += mon.fn_KpiRow(CONCAT(CONVERT(nvarchar(max), N''),
            mon.fn_Kpi(CONCAT(@db_online, N'/', @db_total), N'Databases online', NULL, CASE WHEN @db_online < @db_total THEN 'CRIT' ELSE 'OK' END),
            mon.fn_Kpi(CONCAT(@bk_ok, N'/', @bk_total), N'Backups compliant', NULL, CASE WHEN @bk_ok < @bk_total THEN 'CRIT' ELSE 'OK' END),
            mon.fn_Kpi(CONVERT(nvarchar(10), @crit), N'Critical issues', CASE WHEN @muted > 0 THEN CONCAT(@muted, N' muted') END, CASE WHEN @crit > 0 THEN 'CRIT' ELSE 'OK' END),
            mon.fn_Kpi(CONVERT(nvarchar(10), @warn), N'Warnings', NULL, CASE WHEN @warn > 0 THEN 'WARN' ELSE 'OK' END),
            mon.fn_Kpi(CONVERT(nvarchar(10), @blk_n), CONCAT(N'Blocking > ', @blk_min, N'm'), CONCAT(N'max ', mon.fn_Duration(@blk_max)), CASE WHEN @blk_n > 0 THEN 'CRIT' ELSE 'OK' END),
            mon.fn_Kpi(CONVERT(nvarchar(10), @dl_n), N'Deadlocks', CONCAT(@lookback, N'h'), CASE WHEN @dl_n > 0 THEN 'WARN' ELSE 'OK' END),
            mon.fn_Kpi(CONVERT(nvarchar(10), @jf_n), N'Job failures', CONCAT(@lookback, N'h'), CASE WHEN @jf_n > 0 THEN 'CRIT' ELSE 'OK' END),
            mon.fn_Kpi(ISNULL(CONCAT(@cpu_avg, N'%'), N'-'), N'CPU avg', CONCAT(N'p95 ', ISNULL(CONVERT(nvarchar(5), @cpu_p95), N'-'), N'% / max ', ISNULL(CONVERT(nvarchar(5), @cpu_max), N'-'), N'%'),
                       CASE WHEN @cpu_p95 >= 90 THEN 'CRIT' WHEN @cpu_p95 >= 75 THEN 'WARN' ELSE NULL END)));

        /* ---------------- 1. What changed ---------------- */
        SELECT @n = COUNT(*) FROM mon.IssueChange
        WHERE change_id > @since_id AND change_id <= @hwm AND change_type <> 'EXPIRED';
        SET @rows =
        (
            SELECT TOP (@cap) CONCAT(N'<tr>',
                   mon.fn_Td(mon.fn_Nw(mon.fn_FmtLocal(c.change_utc, @tz)), NULL),
                   mon.fn_Td(mon.fn_Pill(c.change_type,
                             CASE c.change_type WHEN 'RESOLVED' THEN 'OK' WHEN 'DEESCALATED' THEN 'WARN'
                                                WHEN 'ESCALATED' THEN 'CRIT' ELSE mon.fn_SevLevel(c.new_severity) END), NULL),
                   mon.fn_Td(mon.fn_Pill(ISNULL(c.new_severity, c.old_severity), mon.fn_SevLevel(ISNULL(c.new_severity, c.old_severity))), NULL),
                   mon.fn_Td(mon.fn_HtmlEncode(i.category), NULL),
                   mon.fn_Td(CONCAT(mon.fn_HtmlEncode(i.title),
                                    CASE WHEN i.is_muted = 1 THEN CONCAT(N' ', mon.fn_Pill(N'MUTED', 'MUTE')) END,
                                    CASE WHEN i.is_active = 1 THEN CONCAT(N'<br>', mon.fn_DiagnoseHtml(i.issue_key, i.database_name)) END),
                             CASE WHEN c.change_type IN ('OPENED', 'ESCALATED') AND i.is_active = 1 THEN mon.fn_SevLevel(c.new_severity) END),
                   mon.fn_Td(CASE WHEN c.change_type = 'RESOLVED'
                                  THEN mon.fn_Nw(CONCAT(N'open ', mon.fn_Duration(DATEDIFF(SECOND, i.first_seen_utc, i.resolved_utc))))
                                  WHEN i.is_active = 1 THEN N'still&nbsp;open' ELSE N'closed' END, NULL),
                   N'</tr>')
            FROM mon.IssueChange AS c
            JOIN mon.Issue AS i ON i.issue_id = c.issue_id
            WHERE c.change_id > @since_id AND c.change_id <= @hwm AND c.change_type <> 'EXPIRED'
            ORDER BY c.change_utc DESC, c.change_id DESC
            FOR XML PATH(''), TYPE
        ).value('(./text())[1]', 'nvarchar(max)');
        SET @body += mon.fn_Section(N'What changed since the last report',
            CONCAT(ISNULL(CONCAT(N'Since ', mon.fn_FmtLocal(@since, @tz), N' ', @tzl), N'Last 24 hours'), N' &middot; ',
                   @ch_open, N' opened, ', @ch_res, N' resolved, ', @ch_esc, N' severity change(s)',
                   CASE WHEN @n > @cap THEN CONCAT(N' &middot; showing ', @cap, N' of ', @n, N' (see OPS.mon.vw_RecentChanges)') END),
            N'When|Change|Severity|Category|Issue|State',
            ISNULL(@rows, mon.fn_EmptyRow(6, N'No changes - everything is exactly as in the previous report.')));

        /* ---------------- 2. Active issues ---------------- */
        SELECT @n = COUNT(*) FROM mon.Issue WHERE is_active = 1;
        SET @rows =
        (
            SELECT TOP (@cap) CONCAT(N'<tr>',
                   mon.fn_Td(mon.fn_Pill(i.severity, CASE WHEN i.is_muted = 1 THEN 'MUTE' ELSE mon.fn_SevLevel(i.severity) END),
                             CASE WHEN i.is_muted = 0 THEN mon.fn_SevLevel(i.severity) END),
                   mon.fn_Td(mon.fn_HtmlEncode(i.category), NULL),
                   mon.fn_Td(CONCAT(N'<b>', mon.fn_HtmlEncode(i.title), N'</b>',
                                    CASE WHEN i.is_muted = 1 THEN CONCAT(N' ', mon.fn_Pill(N'MUTED', 'MUTE')) END,
                                    N'<br>', mon.fn_Small(REPLACE(mon.fn_OneLine(i.detail, 600), N' | ', N'<br>')),
                                    N'<br>', mon.fn_DiagnoseHtml(i.issue_key, i.database_name)),
                             CASE WHEN i.is_muted = 0 THEN mon.fn_SevLevel(i.severity) END),
                   mon.fn_Td(mon.fn_HtmlEncode(ISNULL(i.database_name, N'-')), NULL),
                   mon.fn_Td(CONCAT(mon.fn_Duration(DATEDIFF(SECOND, i.first_seen_utc, @now)), N'<br>',
                                    mon.fn_Small(CONCAT(N'since ', mon.fn_FmtLocal(i.first_seen_utc, @tz)))), NULL),
                   N'</tr>')
            FROM mon.Issue AS i
            WHERE i.is_active = 1
            ORDER BY i.is_muted, mon.fn_SevRank(i.severity) DESC, i.category, i.first_seen_utc
            FOR XML PATH(''), TYPE
        ).value('(./text())[1]', 'nvarchar(max)');
        SET @body += mon.fn_Section(N'Open issues',
            CONCAT(@crit, N' critical &middot; ', @warn, N' warning', CASE WHEN @muted > 0 THEN CONCAT(N' &middot; ', @muted, N' muted') END,
                   CASE WHEN @n > @cap THEN CONCAT(N' &middot; showing ', @cap, N' of ', @n, N' (OPS.mon.vw_ActiveIssues)') END),
            N'Severity|Category|Issue|Database|Open for',
            ISNULL(@rows, mon.fn_EmptyRow(5, N'No open issues.')));

        /* ---------------- 3. Database inventory & backups (every database) ---------------- */
        SELECT @n = COUNT(*) FROM mon.vw_BackupHealth;
        SET @rows =
        (
            SELECT TOP (250) CONCAT(N'<tr>',
                   mon.fn_Td(CONCAT(N'<b>', mon.fn_HtmlEncode(h.database_name), N'</b><br>',
                                    mon.fn_Small(mon.fn_Nw(CONCAT(ISNULL(h.recovery_model, N'?'), N' &middot; compat ', ISNULL(CONVERT(nvarchar(5), s.compatibility_level), N'?'))))),
                             NULL),
                   mon.fn_Td(CASE WHEN h.is_monitored = 0 THEN mon.fn_Pill(N'NOT MONITORED', 'MUTE')
                                  WHEN h.is_present = 0 THEN mon.fn_Pill(N'DROPPED', 'WARN')
                                  WHEN h.state_desc = N'ONLINE' AND ISNULL(s.user_access_desc, N'MULTI_USER') = N'MULTI_USER'
                                       THEN CONCAT(N'ONLINE', CASE WHEN s.is_read_only = 1 THEN mon.fn_Small(N'<br>read-only') END)
                                  ELSE mon.fn_Pill(CONCAT(h.state_desc, CASE WHEN s.user_access_desc <> N'MULTI_USER' THEN CONCAT(N' ', s.user_access_desc) END), 'CRIT') END,
                             CASE WHEN h.is_monitored = 1 AND (h.is_present = 0 OR h.state_desc <> N'ONLINE') THEN 'CRIT'
                                  WHEN s.user_access_desc = N'SINGLE_USER' THEN 'WARN' END),
                   mon.fn_Td(CONCAT(mon.fn_Nw(CONCAT(ISNULL(CONVERT(nvarchar(20), CONVERT(decimal(19,1), h.data_size_mb / 1024.0)), N'-'), N' / ',
                                    ISNULL(CONVERT(nvarchar(20), CONVERT(decimal(19,1), h.log_size_mb / 1024.0)), N'-'), N' GB')),
                                    CASE WHEN s.data_used_mb IS NOT NULL AND h.data_size_mb > 0
                                         THEN mon.fn_Small(CONCAT(N'<br>data ', CONVERT(int, s.data_used_mb * 100.0 / h.data_size_mb), N'% used')) END),
                             NULL),
                   mon.fn_Td(CONCAT(ISNULL(CONCAT(CONVERT(decimal(9,1), h.log_used_pct), N'%'), N'-'),
                                    CASE WHEN h.log_reuse_wait_desc NOT IN (N'NOTHING', N'LOG_BACKUP', N'CHECKPOINT')
                                         THEN mon.fn_Small(CONCAT(N'<br>', h.log_reuse_wait_desc)) END),
                             CASE WHEN h.log_used_pct >= @log_crit THEN 'CRIT' WHEN h.log_used_pct >= @log_warn THEN 'WARN' END),
                   mon.fn_Td(mon.fn_BackupCell(h.full_status, h.full_finish_utc, h.full_age_min, h.full_source, @tz), mon.fn_BackupLevel(h.full_status)),
                   mon.fn_Td(mon.fn_BackupCell(h.diff_status, h.effective_data_utc, h.diff_age_min,
                                               CASE WHEN h.effective_data_utc = h.diff_finish_utc THEN h.diff_source ELSE CONCAT(h.full_source, '/full') END, @tz),
                             mon.fn_BackupLevel(h.diff_status)),
                   mon.fn_Td(mon.fn_BackupCell(h.log_status, h.log_finish_utc, h.log_age_min, h.log_source, @tz), mon.fn_BackupLevel(h.log_status)),
                   mon.fn_Td(CONCAT(CONVERT(nvarchar(max), N''),
                                  CASE WHEN ISNULL(h.checkdb_last_error, 0) <> 0
                                       THEN CONCAT(mon.fn_Pill(CASE mon.fn_OlaOutcome(N'DBCC_CHECKDB', h.checkdb_last_error)
                                                                    WHEN 'CORRUPTION' THEN CONCAT(N'CORRUPTION FOUND ', h.checkdb_last_error)
                                                                    ELSE CONCAT(N'CHECKDB DID NOT COMPLETE ', h.checkdb_last_error) END, 'CRIT'), N'<br>') END,
                                  CASE h.checkdb_status
                                  WHEN 'OK'      THEN mon.fn_Nw(CASE WHEN h.checkdb_age_hours < 48 THEN CONCAT(h.checkdb_age_hours, N'h ago')
                                                                     ELSE CONCAT(h.checkdb_age_hours / 24, N'd ago') END)
                                  WHEN 'OVERDUE' THEN CONCAT(mon.fn_Pill(N'OVERDUE', 'WARN'), N'<br>', h.checkdb_age_hours / 24, N'd ago')
                                  WHEN 'NEVER'   THEN mon.fn_Pill(N'NEVER', 'WARN')
                                  WHEN 'PENDING' THEN mon.fn_Pill(N'PENDING', 'INFO')
                                  WHEN 'UNKNOWN' THEN mon.fn_Small(N'no source')
                                  ELSE mon.fn_Small(N'-') END,
                                  CASE WHEN h.last_checkdb_utc IS NOT NULL AND h.is_monitored = 1
                                       THEN mon.fn_Small((CONCAT(N'<br>', mon.fn_FmtLocal(h.last_checkdb_utc, @tz), N' &middot; ',
                                                 LOWER(ISNULL(h.checkdb_source, N'?')),
                                                 CASE WHEN h.checkdb_last_duration_s IS NOT NULL THEN CONCAT(N' &middot; ', mon.fn_Duration(h.checkdb_last_duration_s)) END))) END),
                             CASE WHEN ISNULL(h.checkdb_last_error, 0) <> 0 THEN 'CRIT'
                                  WHEN h.checkdb_status IN ('OVERDUE', 'NEVER') THEN 'WARN' END),
                   mon.fn_Td(ISNULL(CONVERT(nvarchar(10), h.vlf_total), N'-'), CASE WHEN h.vlf_total >= @vlf THEN 'WARN' END),
                   mon.fn_Td(CONCAT(CONVERT(nvarchar(max), N''),
                                    CASE WHEN s.is_auto_close_on = 1  THEN CONCAT(mon.fn_Pill(N'AUTO_CLOSE', 'WARN'), N' ') END,
                                    CASE WHEN s.is_auto_shrink_on = 1 THEN CONCAT(mon.fn_Pill(N'AUTO_SHRINK', 'WARN'), N' ') END,
                                    CASE WHEN s.page_verify <> N'CHECKSUM' THEN CONCAT(mon.fn_Pill(CONCAT(N'VERIFY ', s.page_verify), 'WARN'), N' ') END,
                                    CASE WHEN s.qs_desired_state = N'READ_WRITE' AND s.qs_actual_state = N'READ_ONLY' THEN CONCAT(mon.fn_Pill(N'QS READ_ONLY', 'WARN'), N' ') END,
                                    CASE WHEN s.pct_growth_files > 0 THEN CONCAT(mon.fn_Pill(N'% GROWTH', 'NA'), N' ') END,
                                    CASE WHEN dr.n > 0 THEN CONCAT(mon.fn_Pill(CONCAT(dr.n, N' DRIFT'), 'WARN'), N' ') END,
                                    CASE WHEN s.collection_error IS NOT NULL THEN mon.fn_Small(N'no access') END),
                             CASE WHEN s.is_auto_close_on = 1 OR s.is_auto_shrink_on = 1 OR s.page_verify <> N'CHECKSUM' OR dr.n > 0
                                       OR (s.qs_desired_state = N'READ_WRITE' AND s.qs_actual_state = N'READ_ONLY') THEN 'WARN' END),
                   N'</tr>')
            FROM mon.vw_BackupHealth AS h
            LEFT JOIN mon.DatabaseStatus AS s ON s.database_name = h.database_name
            OUTER APPLY (SELECT COUNT(*) AS n FROM mon.Issue AS x
                         WHERE x.is_active = 1 AND x.category = 'CONFIG' AND x.issue_key LIKE N'DRIFT:' + h.database_name + N':%') AS dr
            ORDER BY CASE WHEN COALESCE(mon.fn_BackupLevel(h.full_status), mon.fn_BackupLevel(h.diff_status),
                                        mon.fn_BackupLevel(h.log_status)) = 'CRIT' OR (h.is_monitored = 1 AND h.state_desc <> N'ONLINE') THEN 0
                          WHEN h.log_used_pct >= @log_warn OR h.checkdb_status IN ('OVERDUE', 'NEVER') THEN 1
                          WHEN h.is_monitored = 0 THEN 3 ELSE 2 END,
                     h.database_name
            FOR XML PATH(''), TYPE
        ).value('(./text())[1]', 'nvarchar(max)');
        SET @body += mon.fn_Section(N'Databases & backups - all user databases',
            N'Red = missing/overdue backup, broken log chain or database not online. Amber = needs attention. Sorted problems first. '
            + N'Age is measured to now; time shown is the backup finish (' + @tzl + N'). Source: msdb / rds task / rds log / dmv (sys.dm_db_log_stats).'
            + CASE WHEN @n > 250 THEN CONCAT(N' Showing 250 of ', @n, N' (OPS.mon.vw_BackupHealth).') ELSE N'' END,
            N'Database|State|Data / Log|Log used|Full|Diff (effective)|Log|CHECKDB|VLFs|Config',
            ISNULL(@rows, mon.fn_EmptyRow(10, N'No user databases found.')));

        /* ---------------- 3b. Backup files, storage & retention (fresh snapshot) ---------------- */
        IF @PreviewOnly = 0 EXEC mon.usp_SnapshotBackupInventory @Force = 1;      /* fresh numbers for the report */
        DECLARE @snap date = (SELECT MAX(snapshot_date) FROM mon.BackupInventoryDaily);
        DECLARE @ret_ok int, @ret_ok_bytes bigint;
        SELECT @n = SUM(CASE WHEN status IN ('NONE', 'SHORT', 'GAPS', 'POLICY') THEN 1 ELSE 0 END),
               @ret_ok = SUM(CASE WHEN status = 'OK' THEN 1 ELSE 0 END),
               @ret_ok_bytes = SUM(CASE WHEN status = 'OK' THEN total_bytes END)
        FROM mon.BackupInventoryDaily WHERE snapshot_date = @snap;

        /* Summary per backup type: files made / still on storage / declared policy / retention range. */
        SET @rows =
        (
            SELECT CONCAT(N'<tr>',
                   mon.fn_Td(mon.fn_Pill(x.backup_type, 'INFO'), NULL),
                   mon.fn_Td(CONVERT(nvarchar(10), x.dbs), NULL),
                   mon.fn_Td(CONCAT(N'<b>', FORMAT(x.files_24h, N'N0'), N'</b>'), CASE WHEN x.files_24h = 0 AND x.backup_type = 'LOG' THEN 'CRIT' END),
                   mon.fn_Td(FORMAT(x.files_total, N'N0'), NULL),
                   mon.fn_Td(CASE WHEN x.known_dbs = 0 THEN mon.fn_Small(N'unknown - declare policy')
                                  ELSE CONCAT(N'<b>', FORMAT(x.on_storage, N'N0'), N'</b>',
                                              mon.fn_Small(CONCAT(N'<br>', x.basis,
                                                   CASE WHEN x.known_dbs < x.dbs THEN CONCAT(N', ', x.dbs - x.known_dbs, N' DB unknown') END))) END,
                             CASE WHEN x.known_dbs < x.dbs THEN 'WARN' END),
                   mon.fn_Td(mon.fn_Nw(CASE WHEN x.min_pol IS NULL THEN N'not declared'
                                            WHEN x.min_pol = x.max_pol THEN CONCAT(x.min_pol, N' d')
                                            ELSE CONCAT(x.min_pol, N'-', x.max_pol, N' d') END),
                             CASE WHEN x.min_pol IS NULL THEN 'WARN' END),
                   mon.fn_Td(mon.fn_Nw(CONCAT(ISNULL(CONVERT(nvarchar(20), CONVERT(decimal(9,0), x.min_ret)), N'-'), N' - ',
                                              ISNULL(CONVERT(nvarchar(20), CONVERT(decimal(9,0), x.max_ret)), N'-'), N' d',
                                              mon.fn_Small(CONCAT(N' / target ', x.min_tgt, CASE WHEN x.max_tgt <> x.min_tgt THEN CONCAT(N'-', x.max_tgt) END, N' d')))),
                             CASE WHEN x.problems > 0 THEN 'WARN' END),
                   mon.fn_Td(mon.fn_Nw(CASE WHEN x.total_bytes IS NULL THEN N'-' ELSE CONCAT(FORMAT(x.total_bytes / 1073741824.0, N'N1'), N' GB') END), NULL),
                   mon.fn_Td(CASE WHEN x.problems = 0 THEN mon.fn_Pill(N'OK', 'OK')
                                  ELSE mon.fn_Pill(CONCAT(x.problems, N' ISSUE', CASE WHEN x.problems > 1 THEN N'S' END), 'CRIT') END, NULL),
                   N'</tr>')
            FROM
            (
                SELECT r.backup_type, COUNT(*) AS dbs, SUM(ISNULL(r.files_24h, 0)) AS files_24h, SUM(ISNULL(r.files_total, 0)) AS files_total,
                       SUM(ISNULL(r.files_on_storage, 0)) AS on_storage,
                       SUM(CASE WHEN r.files_on_storage IS NOT NULL THEN 1 ELSE 0 END) AS known_dbs,
                       CASE WHEN MAX(CASE WHEN r.storage_basis = 'RDS list' THEN 1 ELSE 0 END) = 1
                             AND MAX(CASE WHEN r.storage_basis = 'estimated' THEN 1 ELSE 0 END) = 1 THEN N'RDS list + estimated'
                            WHEN MAX(CASE WHEN r.storage_basis = 'RDS list' THEN 1 ELSE 0 END) = 1 THEN N'listed by RDS'
                            ELSE N'estimated from policy' END AS basis,
                       MIN(r.storage_days) AS min_pol, MAX(r.storage_days) AS max_pol,
                       MIN(r.retention_days) AS min_ret, MAX(r.retention_days) AS max_ret,
                       MIN(r.target_days) AS min_tgt, MAX(r.target_days) AS max_tgt,
                       SUM(r.total_bytes) AS total_bytes,
                       SUM(CASE WHEN r.status IN ('NONE', 'SHORT', 'GAPS', 'POLICY') THEN 1 ELSE 0 END) AS problems
                FROM mon.BackupInventoryDaily AS r
                WHERE r.snapshot_date = @snap AND r.status NOT IN ('OFF', 'N/A')
                GROUP BY r.backup_type
            ) AS x
            ORDER BY CASE x.backup_type WHEN 'FULL' THEN 1 WHEN 'DIFF' THEN 2 ELSE 3 END
            FOR XML PATH(''), TYPE
        ).value('(./text())[1]', 'nvarchar(max)');
        SET @body += mon.fn_Section(N'Backup files & storage',
            CONCAT(N'Files made = backup files written (striped backups count every file). On storage: LOG = files RDS still lists ',
                   N'(exact, rds_fn_list_tlog_backup_metadata); FULL/DIFF on S3 or disk = estimated from the DECLARED lifecycle ',
                   N'(setting backup_storage_retention_days or mon.DatabaseCheck.storage_retention_days), because S3 cannot be listed from T-SQL. ',
                   N'Retention = how far back backups are recorded vs target. Snapshot ', ISNULL(CONVERT(nvarchar(10), @snap, 120), N'-'), N'.'),
            N'Type|Databases|Files 24h|Files made (recorded)|Files on storage|Storage policy|Retention (min-max)|Total size|Status',
            ISNULL(@rows, mon.fn_EmptyRow(9, N'No backup inventory yet (snapshot is created by the hourly job).')));

        /* Full grid per database and type (problems first) - the layout approved in mockup 2. */
        SELECT @n = COUNT(*) FROM mon.BackupInventoryDaily WHERE snapshot_date = @snap AND status NOT IN ('OFF', 'N/A');
        SET @rows =
        (
            SELECT TOP (@cap * 3) CONCAT(N'<tr>',
                   mon.fn_Td(CONCAT(N'<b>', mon.fn_HtmlEncode(r.database_name), N'</b>'), NULL),
                   mon.fn_Td(mon.fn_Pill(r.backup_type, CASE r.backup_type WHEN 'FULL' THEN 'INFO' ELSE 'NA' END), NULL),
                   mon.fn_Td(CONCAT(N'<b>', FORMAT(r.backup_count, N'N0'), N'</b>',
                                    CASE WHEN r.status = 'GAPS' THEN mon.fn_Small(CONCAT(N'<br>', r.open_breaks, N' open chain break(s)'))
                                         WHEN r.chain_breaks > 0 THEN mon.fn_Small(CONCAT(N'<br>', r.chain_breaks, N' old break(s), closed by FULL'))
                                         WHEN r.gaps > 0 THEN mon.fn_Small(CONCAT(N'<br>', r.gaps, N' slow interval(s), history')) END),
                             CASE WHEN r.status = 'NONE' THEN 'CRIT' WHEN r.status = 'GAPS' THEN 'CRIT' END),
                   mon.fn_Td(CONCAT(FORMAT(ISNULL(r.files_total, 0), N'N0'),
                                    mon.fn_Small(CONCAT(N'<br>', FORMAT(ISNULL(r.files_24h, 0), N'N0'), N' in 24h'))), NULL),
                   mon.fn_Td(CASE WHEN r.files_on_storage IS NULL THEN mon.fn_Small(N'not declared')
                                  ELSE CONCAT(FORMAT(r.files_on_storage, N'N0'),
                                              mon.fn_Small(CONCAT(N'<br>', CASE r.storage_basis WHEN 'RDS list' THEN N'listed by RDS' ELSE N'est.' END,
                                                   CASE WHEN r.storage_days IS NOT NULL THEN CONCAT(N' &middot; ', r.storage_days, N' d policy') END))) END,
                             CASE WHEN r.status = 'POLICY' THEN 'CRIT' END),
                   mon.fn_Td(mon.fn_Nw(CASE WHEN r.oldest_utc IS NULL THEN N'-' ELSE mon.fn_FmtLocal(r.oldest_utc, @tz) END), NULL),
                   mon.fn_Td(mon.fn_Nw(CASE WHEN r.newest_utc IS NULL THEN N'-' ELSE mon.fn_FmtLocal(r.newest_utc, @tz) END), NULL),
                   mon.fn_Td(mon.fn_Nw(CONCAT(N'<b>', ISNULL(CONVERT(nvarchar(20), r.retention_days), N'-'), N' d</b>',
                                              mon.fn_Small(CONCAT(N' / ', r.target_days, N' d')))),
                             CASE WHEN r.status IN ('SHORT', 'NONE') THEN 'CRIT' END),
                   mon.fn_Td(mon.fn_Nw(CASE WHEN r.avg_interval_min IS NULL THEN N'-' ELSE mon.fn_Duration(CONVERT(bigint, r.avg_interval_min) * 60) END), NULL),
                   mon.fn_Td(mon.fn_Nw(CASE WHEN r.avg_bytes IS NULL THEN N'-' WHEN r.avg_bytes < 1073741824
                                            THEN CONCAT(FORMAT(r.avg_bytes / 1048576.0, N'N0'), N' MB')
                                            ELSE CONCAT(FORMAT(r.avg_bytes / 1073741824.0, N'N1'), N' GB') END), NULL),
                   mon.fn_Td(mon.fn_Nw(CASE WHEN r.total_bytes IS NULL THEN N'-' WHEN r.total_bytes >= 1099511627776
                                            THEN CONCAT(FORMAT(r.total_bytes / 1099511627776.0, N'N1'), N' TB')
                                            ELSE CONCAT(FORMAT(r.total_bytes / 1073741824.0, N'N1'), N' GB') END), NULL),
                   mon.fn_Td(mon.fn_Pill(CASE r.status WHEN 'SHORT' THEN N'< TARGET' WHEN 'POLICY' THEN N'POLICY < TARGET'
                                                       WHEN 'GAPS' THEN N'CHAIN BROKEN' ELSE r.status END,
                                         CASE r.status WHEN 'OK' THEN 'OK' ELSE 'CRIT' END), NULL),
                   N'</tr>')
            FROM mon.BackupInventoryDaily AS r
            WHERE r.snapshot_date = @snap AND r.status NOT IN ('OFF', 'N/A')
              AND (r.status <> 'OK' OR @n <= 24)      /* large servers: exceptions only (Gmail clips mail > ~102 KB) */
            ORDER BY CASE r.status WHEN 'NONE' THEN 0 WHEN 'SHORT' THEN 1 WHEN 'POLICY' THEN 2 WHEN 'GAPS' THEN 3 ELSE 4 END,
                     r.database_name, CASE r.backup_type WHEN 'FULL' THEN 1 WHEN 'DIFF' THEN 2 ELSE 3 END
            FOR XML PATH(''), TYPE
        ).value('(./text())[1]', 'nvarchar(max)');
        SET @body += mon.fn_Section(N'Backup retention & inventory - how many backups exist and how far back they go',
            CONCAT(N'Per database and backup type, problems first. Red = history shorter than target, no backups, or storage policy shorter than target; ',
                   N'CHAIN BROKEN = LOG backups do not connect (LSN) after the newest FULL: take a FULL backup. Older breaks and slow intervals are shown small, as history (nothing to fix). Target: mon.DatabaseCheck.retention_days (default ',
                   ISNULL(mon.fn_Setting('backup_retention_target_days'), N'7'), N' d). Sources: msdb, RDS native task status, ',
                   N'rds_fn_list_tlog_backup_metadata, Ola CommandLog. Full grid: EXEC OPS.mon.usp_ShowBackupRetention;',
                   CASE WHEN @n > 24 THEN CONCAT(N' More than 24 rows: only exceptions shown; ', ISNULL(@ret_ok, 0), N' rows are OK.') END),
            N'Database|Type|Backups|Files|On storage|Oldest|Newest|Retention|Interval|Avg size|Total size|Status',
            ISNULL(@rows, mon.fn_EmptyRow(12, N'No backup inventory yet (snapshot is created by the hourly job).')));

        /* ---------------- 4. Blocking episodes ---------------- */
        SET @rows =
        (
            SELECT TOP (@cap) CONCAT(N'<tr>',
                   mon.fn_Td(CONCAT(mon.fn_FmtLocal(e.blocked_since_utc, @tz),
                                    CASE WHEN e.is_open = 1 THEN CONCAT(N'<br>', mon.fn_Pill(N'ONGOING', 'CRIT')) END), NULL),
                   mon.fn_Td(CONCAT(N'<b>', mon.fn_Duration(DATEDIFF(SECOND, e.blocked_since_utc, e.last_seen_utc)), N'</b>'),
                             CASE WHEN DATEDIFF(SECOND, e.blocked_since_utc, e.last_seen_utc) >= @blk_min * 60 THEN 'CRIT'
                                  WHEN DATEDIFF(SECOND, e.blocked_since_utc, e.last_seen_utc) >= 300 THEN 'WARN' END),
                   mon.fn_Td(CONCAT(N'spid ', e.head_session_id, N' &middot; ', mon.fn_HtmlEncode(ISNULL(e.head_login, N'?')), N'<br>',
                                    mon.fn_Small(mon.fn_HtmlEncode(CONCAT(ISNULL(e.head_host, N'?'), N' / ', LEFT(ISNULL(e.head_program, N'?'), 60))))), NULL),
                   mon.fn_Td(CASE WHEN e.head_status = N'sleeping' AND ISNULL(e.head_open_tran_count, 0) > 0
                                  THEN mon.fn_Pill(N'IDLE IN TRAN', 'WARN')
                                  ELSE mon.fn_HtmlEncode(ISNULL(e.head_status, N'?')) END, NULL),
                   mon.fn_Td(CONVERT(nvarchar(10), e.max_blocked_count), NULL),
                   mon.fn_Td(CONCAT(mon.fn_HtmlEncode(ISNULL(e.top_wait_type, N'?')), N'<br>',
                                    mon.fn_Small(mon.fn_OneLine(e.top_wait_resource, 80))), NULL),
                   mon.fn_Td(CONCAT(mon.fn_Small(CONCAT(N'<b>head:</b> ', mon.fn_OneLine(COALESCE(e.head_input_buffer, e.head_sql), 300))),
                                    N'<br>', mon.fn_Small(CONCAT(N'<b>blocked:</b> ', mon.fn_OneLine(e.blocked_sql_sample, 200)))), NULL),
                   N'</tr>')
            FROM mon.BlockingEpisode AS e
            WHERE e.last_seen_utc >= @window_start
              AND DATEDIFF(SECOND, e.blocked_since_utc, e.last_seen_utc) >= 60
            ORDER BY DATEDIFF(SECOND, e.blocked_since_utc, e.last_seen_utc) DESC
            FOR XML PATH(''), TYPE
        ).value('(./text())[1]', 'nvarchar(max)');
        SET @body += mon.fn_Section(CONCAT(N'Blocking episodes - last ', @lookback, N'h'),
            CONCAT(N'Episodes of 1 minute or longer (sampled every 30 s). Red = reached the ', @blk_min,
                   N'-minute alert threshold. Chain details: OPS.mon.BlockingSample.'),
            N'Started|Duration|Head blocker|Head state|Blocked|Wait|SQL',
            ISNULL(@rows, mon.fn_EmptyRow(7, N'No blocking of 1 minute or longer.')));

        /* ---------------- 5. SQL Agent ---------------- */
        SET @rows =
        (
            SELECT TOP (@cap) CONCAT(N'<tr>',
                   mon.fn_Td(CONCAT(N'<b>', mon.fn_HtmlEncode(f.job_name), N'</b>'), 'CRIT'),
                   mon.fn_Td(CONCAT(mon.fn_Pill(CASE f.run_status WHEN 3 THEN N'CANCELLED' ELSE N'FAILED' END, 'CRIT'),
                                    CASE WHEN f.run_start_utc < @window_start THEN CONCAT(N'<br>', mon.fn_Pill(N'STILL FAILED', 'WARN')) END), NULL),
                   mon.fn_Td(mon.fn_HtmlEncode(CONCAT(ISNULL(CONVERT(nvarchar(5), f.failed_step_id), N'?'), N'. ', ISNULL(f.failed_step_name, N'(job outcome)'))), NULL),
                   mon.fn_Td(mon.fn_Nw(mon.fn_FmtLocal(f.run_start_utc, @tz)), NULL),
                   mon.fn_Td(mon.fn_Duration(f.duration_s), NULL),
                   mon.fn_Td(mon.fn_Small(mon.fn_OneLine(mon.fn_CleanAgentMessage(f.message), 500)), NULL),
                   N'</tr>')
            FROM mon.AgentFailure AS f
            WHERE NOT (f.job_name LIKE N'MON - Engine%' AND (f.run_status = 3 OR ISNULL(f.message, N'') LIKE N'%Error 2801%'))
              AND (f.run_start_utc >= @window_start
               /* older failure of a job whose last run is still failed (e.g. unscheduled job, nobody re-ran it) */
               OR (f.run_start_utc >= DATEADD(DAY, -ISNULL(NULLIF(mon.fn_SettingInt('job_failure_max_age_days'), 0), 36500), @now)
                   AND f.instance_id = (SELECT MAX(r.instance_id) FROM mon.AgentJobRun AS r WHERE r.job_id = f.job_id)))
            ORDER BY f.run_start_utc DESC
            FOR XML PATH(''), TYPE
        ).value('(./text())[1]', 'nvarchar(max)');
        SET @body += mon.fn_Section(CONCAT(N'SQL Agent failures - last ', @lookback, N'h + jobs still failed'),
            CONCAT(N'All jobs, with the step that actually failed. STILL FAILED = older failure and the job has not succeeded since',
                   CASE WHEN ISNULL(mon.fn_SettingInt('job_failure_max_age_days'), 0) > 0
                        THEN CONCAT(N' (up to ', mon.fn_Setting('job_failure_max_age_days'), N' days)') END, N'.'),
            N'Job|Outcome|Failed step|Started|Duration|Message',
            ISNULL(@rows, mon.fn_EmptyRow(6, N'No failed or cancelled jobs.')));

        SET @rows =
        (
            SELECT TOP (@cap) CONCAT(N'<tr>',
                   mon.fn_Td(CONCAT(N'<b>', mon.fn_HtmlEncode(j.job_name), N'</b>'), NULL),
                   mon.fn_Td(mon.fn_HtmlEncode(j.job_type), NULL),
                   mon.fn_Td(mon.fn_Pill(REPLACE(j.health_status, '_', ' '),
                                         CASE WHEN j.health_status = 'OK' THEN 'OK'
                                              WHEN j.health_status IN ('DISABLED', 'NOT_FOUND', 'NOT_MONITORED') THEN 'WARN' ELSE 'CRIT' END),
                             CASE WHEN j.health_status IN ('FAILED', 'OVERDUE', 'NEVER_SUCCEEDED') THEN 'CRIT'
                                  WHEN j.health_status IN ('DISABLED', 'NOT_FOUND') THEN 'WARN' END),
                   mon.fn_Td(CONCAT(CONVERT(decimal(9,1), j.max_hours_since_success), N'h'), NULL),
                   mon.fn_Td(CONCAT(mon.fn_FmtLocal(j.last_run_utc, @tz), N'<br>',
                                    mon.fn_Small(CASE j.last_run_status WHEN 1 THEN N'succeeded' WHEN 0 THEN N'failed'
                                                      WHEN 3 THEN N'cancelled' WHEN 2 THEN N'retry' ELSE N'-' END)), NULL),
                   mon.fn_Td(mon.fn_FmtLocal(j.last_success_utc, @tz), NULL),
                   mon.fn_Td(CONCAT(mon.fn_Duration(j.last_duration_s),
                                    mon.fn_Small(CONCAT(N'<br>median ', mon.fn_Duration(CONVERT(bigint, j.median_s))))),
                             CASE WHEN j.last_duration_s >= @jd_min * 60 AND j.last_duration_s > j.median_s * @jd_factor THEN 'WARN' END),
                   N'</tr>')
            FROM mon.vw_JobHealth AS j
            WHERE j.is_monitored = 1
            ORDER BY CASE WHEN j.health_status = 'OK' THEN 1 ELSE 0 END, j.job_name
            FOR XML PATH(''), TYPE
        ).value('(./text())[1]', 'nvarchar(max)');
        SET @body += mon.fn_Section(N'Maintenance jobs (Ola Hallengren / RDS native backup)',
            CONCAT(N'SLA = maximum hours since last success. Amber duration = last run took more than ', CONVERT(decimal(9,1), @jd_factor),
                   N'x its 30-day median. Add custom jobs to OPS.mon.JobPolicy.'),
            N'Job|Type|Health|SLA|Last run|Last success|Duration',
            ISNULL(@rows, mon.fn_EmptyRow(7, N'No maintenance jobs discovered.')));

        /* ---------------- 5b. Ola Hallengren CommandLog ---------------- */
        IF ISNULL(mon.fn_SettingInt('ola_enabled'), 0) = 1      /* [5.9] Ola monitoring is opt-in */
           AND (EXISTS (SELECT 1 FROM mon.OlaSource WHERE is_active = 1) OR EXISTS (SELECT 1 FROM mon.OlaCommand))
        BEGIN
            SET @rows =
            (
                SELECT CONCAT(N'<tr>',
                       mon.fn_Td(CONCAT(N'<b>', mon.fn_HtmlEncode(x.command_type), N'</b>'), NULL),
                       mon.fn_Td(FORMAT(x.cmds, N'N0'), NULL),
                       mon.fn_Td(CASE WHEN x.corrupt + x.failed + x.skipped = 0 THEN N'0'
                                      ELSE CONCAT(CASE WHEN x.corrupt > 0 THEN CONCAT(mon.fn_Pill(CONCAT(x.corrupt, N' CORRUPTION'), 'CRIT'), N' ') END,
                                                  CASE WHEN x.failed > 0 THEN CONCAT(mon.fn_Pill(CONCAT(x.failed, N' FAILED'), 'CRIT'), N' ') END,
                                                  CASE WHEN x.skipped > 0 THEN mon.fn_Pill(CONCAT(x.skipped, N' SKIPPED'), 'WARN') END) END,
                                 CASE WHEN x.corrupt + x.failed > 0 THEN 'CRIT' WHEN x.skipped > 0 THEN 'WARN' END),
                       mon.fn_Td(CASE WHEN x.running > 0 THEN CONCAT(x.running, N' running') ELSE N'-' END, NULL),
                       mon.fn_Td(CONVERT(nvarchar(10), x.dbs), NULL),
                       mon.fn_Td(mon.fn_Nw(mon.fn_Duration(x.total_s)), NULL),
                       mon.fn_Td(CONCAT(mon.fn_Nw(mon.fn_Duration(x.max_s)),
                                        mon.fn_Small(CONCAT(N'<br>', mon.fn_OneLine(x.longest_obj, 60)))), NULL),
                       mon.fn_Td(CASE WHEN x.files > 0 THEN FORMAT(x.files, N'N0') ELSE N'-' END, NULL),
                       mon.fn_Td(mon.fn_Nw(mon.fn_FmtLocal(x.last_start, @tz)), NULL),
                       N'</tr>')
                FROM
                (
                    SELECT o.command_type, COUNT(*) AS cmds,
                           SUM(CASE WHEN mon.fn_OlaOutcome(o.command_type, o.error_number) = 'CORRUPTION' THEN 1 ELSE 0 END) AS corrupt,
                           SUM(CASE WHEN mon.fn_OlaOutcome(o.command_type, o.error_number) = 'FAILED' THEN 1 ELSE 0 END) AS failed,
                           SUM(CASE WHEN mon.fn_OlaOutcome(o.command_type, o.error_number) = 'SKIPPED' THEN 1 ELSE 0 END) AS skipped,
                           SUM(CASE WHEN o.end_utc IS NULL THEN 1 ELSE 0 END) AS running,
                           COUNT(DISTINCT o.database_name) AS dbs,
                           SUM(CONVERT(bigint, o.duration_s)) AS total_s, MAX(o.duration_s) AS max_s,
                           SUM(ISNULL(o.file_count, 0)) AS files, MAX(o.start_utc) AS last_start,
                           (SELECT TOP (1) CONCAT(o2.database_name, CASE WHEN o2.object_name IS NOT NULL THEN CONCAT(N'.', o2.object_name) END,
                                                  CASE WHEN o2.index_name IS NOT NULL THEN CONCAT(N' / ', o2.index_name) END)
                            FROM mon.OlaCommand AS o2
                            WHERE o2.command_type = o.command_type AND o2.start_utc >= @window_start
                            ORDER BY o2.duration_s DESC) AS longest_obj
                    FROM mon.OlaCommand AS o
                    WHERE o.start_utc >= @window_start
                    GROUP BY o.command_type
                ) AS x
                ORDER BY x.corrupt DESC, x.failed DESC, x.skipped DESC, x.total_s DESC
                FOR XML PATH(''), TYPE
            ).value('(./text())[1]', 'nvarchar(max)');
            SET @body += mon.fn_Section(CONCAT(N'Ola Hallengren maintenance (CommandLog) - last ', @lookback, N'h'),
                CONCAT(N'Every command logged by DatabaseBackup / DatabaseIntegrityCheck / IndexOptimize in ',
                       ISNULL((SELECT TOP (1) CONCAT(database_name, N'.dbo.CommandLog') FROM mon.OlaSource WHERE is_active = 1 ORDER BY last_read_utc DESC), N'(not found)'),
                       N'. Details: EXEC OPS.mon.usp_ShowOlaLog;'),
                N'Command type|Commands|Problems|Unfinished|DBs|Total time|Longest|Backup files|Last start',
                ISNULL(@rows, mon.fn_EmptyRow(9, N'No Ola commands in the window.')));

            SET @rows =
            (
                SELECT TOP (@cap) CONCAT(N'<tr>',
                       mon.fn_Td(mon.fn_Nw(mon.fn_FmtLocal(o.start_utc, @tz)), 'CRIT'),
                       mon.fn_Td(CONCAT(N'<b>', mon.fn_HtmlEncode(ISNULL(o.database_name, N'?')), N'</b>',
                                        mon.fn_Small(CONCAT(N'<br>', mon.fn_HtmlEncode(CONCAT(o.object_name, CASE WHEN o.index_name IS NOT NULL THEN CONCAT(N' / ', o.index_name) END))))), NULL),
                       mon.fn_Td(CONCAT(mon.fn_HtmlEncode(o.command_type), N'<br>',
                                        mon.fn_Pill(CASE mon.fn_OlaOutcome(o.command_type, o.error_number)
                                                         WHEN 'CORRUPTION' THEN N'CORRUPTION FOUND' WHEN 'SKIPPED' THEN N'SKIPPED' ELSE N'FAILED' END,
                                                    CASE mon.fn_OlaOutcome(o.command_type, o.error_number) WHEN 'SKIPPED' THEN 'WARN' ELSE 'CRIT' END)), NULL),
                       mon.fn_Td(CONVERT(nvarchar(10), o.error_number), NULL),
                       mon.fn_Td(mon.fn_Small(mon.fn_OneLine(o.error_message, 400)), NULL),
                       N'</tr>')
                FROM mon.OlaCommand AS o
                WHERE o.start_utc >= @window_start AND ISNULL(o.error_number, 0) <> 0
                ORDER BY o.start_utc DESC
                FOR XML PATH(''), TYPE
            ).value('(./text())[1]', 'nvarchar(max)');
            IF @rows IS NOT NULL
                SET @body += mon.fn_Section(N'Ola Hallengren - commands with errors',
                    N'CORRUPTION FOUND = DBCC CHECKDB ran to the end and REPORTED damage (restore / repair needed, not an Ola problem). '
                    + N'SKIPPED = could not get a lock in time (1222) or deadlock victim (1205); the object is retried next run. FAILED = anything else.',
                    N'Start|Database / object|Command / outcome|Error|Message', @rows);
        END;

        /* ---------------- 6. Deadlocks ---------------- */
        SELECT @n = COUNT(*) FROM mon.Deadlock WHERE event_utc >= @window_start;
        SET @rows =
        (
            SELECT TOP (@cap) CONCAT(N'<tr>',
                   mon.fn_Td(mon.fn_Nw(mon.fn_FmtLocal(d.event_utc, @tz)), 'WARN'),
                   mon.fn_Td(mon.fn_HtmlEncode(ISNULL(d.database_name, N'?')), NULL),
                   mon.fn_Td(CONCAT(mon.fn_HtmlEncode(ISNULL(d.victim_login, N'?')), N'<br>',
                                    mon.fn_Small(mon.fn_HtmlEncode(CONCAT(ISNULL(d.victim_host, N'?'), N' / ', LEFT(ISNULL(d.victim_app, N'?'), 50))))), NULL),
                   mon.fn_Td(mon.fn_Small(mon.fn_OneLine(d.objects, 200)), NULL),
                   mon.fn_Td(CONCAT(mon.fn_Small(CONCAT(N'<b>victim:</b> ', mon.fn_OneLine(d.victim_sql, 250))), N'<br>',
                                    mon.fn_Small(CONCAT(N'<b>survivor:</b> ', mon.fn_OneLine(d.survivor_sql, 250)))), NULL),
                   N'</tr>')
            FROM mon.Deadlock AS d
            WHERE d.event_utc >= @window_start
            ORDER BY d.event_utc DESC
            FOR XML PATH(''), TYPE
        ).value('(./text())[1]', 'nvarchar(max)');
        SET @body += mon.fn_Section(CONCAT(N'Deadlocks - last ', @lookback, N'h'),
            CONCAT(N'From the system_health session. Full graphs (save as .xdl): SELECT deadlock_xml FROM OPS.mon.Deadlock.',
                   CASE WHEN @n > @cap THEN CONCAT(N' Showing ', @cap, N' of ', @n, N'.') END),
            N'Time|Database|Victim|Objects|Statements',
            ISNULL(@rows, mon.fn_EmptyRow(5, N'No deadlocks.')));

        /* ---------------- 7. Error log + failed logins ---------------- */
        SET @rows =
        (
            SELECT TOP (@cap) CONCAT(N'<tr>',
                   mon.fn_Td(mon.fn_Nw(mon.fn_FmtLocal(e.log_utc, @tz)), mon.fn_SevLevel(e.severity)),
                   mon.fn_Td(mon.fn_Pill(e.severity, mon.fn_SevLevel(e.severity)), NULL),
                   mon.fn_Td(ISNULL(CONVERT(nvarchar(10), e.error_number), N'-'), NULL),
                   mon.fn_Td(mon.fn_Small(mon.fn_OneLine(e.message, 500)), NULL),
                   N'</tr>')
            FROM mon.ErrorLogEvent AS e
            WHERE e.log_utc >= @window_start
            ORDER BY e.log_utc DESC
            FOR XML PATH(''), TYPE
        ).value('(./text())[1]', 'nvarchar(max)');
        SET @body += mon.fn_Section(CONCAT(N'SQL Server error log - last ', @lookback, N'h'),
            N'High-signal entries only: corruption (823/824/825), I/O stalls (833), log/file full (9002/1105), memory (701), '
            + N'schedulers (17883/17884), assertions/dumps, backup failures and severity 20+.',
            N'Time|Severity|Error|Message',
            ISNULL(@rows, mon.fn_EmptyRow(4, N'No high-signal error-log entries.')));

        SET @rows =
        (
            SELECT TOP (10) CONCAT(N'<tr>',
                   mon.fn_Td(mon.fn_HtmlEncode(x.login_name), NULL),
                   mon.fn_Td(mon.fn_HtmlEncode(x.client_address), NULL),
                   mon.fn_Td(mon.fn_Small(mon.fn_OneLine(x.reason, 160)), NULL),
                   mon.fn_Td(CONCAT(N'<b>', x.n, N'</b>'), CASE WHEN x.n >= 100 THEN 'WARN' END),
                   mon.fn_Td(mon.fn_FmtLocal(x.last_hour, @tz), NULL),
                   N'</tr>')
            FROM (SELECT l.login_name, l.client_address, MAX(l.reason) AS reason, SUM(l.failures) AS n, MAX(l.hour_utc) AS last_hour
                  FROM mon.LoginFailure AS l WHERE l.hour_utc >= @window_start
                  GROUP BY l.login_name, l.client_address) AS x
            ORDER BY x.n DESC
            FOR XML PATH(''), TYPE
        ).value('(./text())[1]', 'nvarchar(max)');
        SET @body += mon.fn_Section(CONCAT(N'Failed logins - last ', @lookback, N'h (top 10)'), NULL,
            N'Login|Client|Reason|Failures|Last hour',
            ISNULL(@rows, mon.fn_EmptyRow(5, N'No failed logins.')));

        /* ---------------- 8. Performance ---------------- */
        DECLARE @batch_rate bigint =
        (
            SELECT CASE WHEN MAX(p.batch_requests_total) >= MIN(p.batch_requests_total)
                             AND DATEDIFF(SECOND, MIN(p.sample_utc), MAX(p.sample_utc)) > 0
                        THEN (MAX(p.batch_requests_total) - MIN(p.batch_requests_total))
                             / DATEDIFF(SECOND, MIN(p.sample_utc), MAX(p.sample_utc)) END
            FROM mon.PerfSample AS p
            WHERE p.sample_utc >= @window_start
              AND p.sqlserver_start_utc = (SELECT TOP (1) sqlserver_start_utc FROM mon.PerfSample ORDER BY sample_utc DESC)
        );
        SET @body += CONCAT(N'<tr><td style="padding:22px 24px 0 24px"><div style="font-size:15px;font-weight:700;color:#0F172A">',
                            N'Performance - last ', @lookback, N'h</div></td></tr>');
        SET @body += mon.fn_KpiRow(CONCAT(CONVERT(nvarchar(max), N''),
            mon.fn_Kpi(ISNULL(CONVERT(nvarchar(20), @ple), N'-'), N'Page life exp. (s)', N'now', CASE WHEN @ple < 300 THEN 'WARN' END),
            mon.fn_Kpi(ISNULL(CONVERT(nvarchar(10), @grants_max), N'-'), N'Grants pending', N'max 24h', CASE WHEN @grants_max > 0 THEN 'WARN' END),
            mon.fn_Kpi(ISNULL(CONVERT(nvarchar(20), @tdb_max), N'-'), N'tempdb used GB', N'max 24h', NULL),
            mon.fn_Kpi(ISNULL(CONVERT(nvarchar(20), @vs_max), N'-'), N'Version store GB', N'max 24h', NULL),
            mon.fn_Kpi(ISNULL(CONVERT(nvarchar(20), @batch_rate), N'-'), N'Batch req/s', N'avg 24h', NULL)));

        /* Top waits over the window (cumulative snapshot delta, restart-safe). */
        DECLARE @w1 datetime2(0) = (SELECT MAX(snapshot_utc) FROM mon.WaitStatsSnapshot);
        DECLARE @w0 datetime2(0) = (SELECT MIN(snapshot_utc) FROM mon.WaitStatsSnapshot
                                    WHERE snapshot_utc >= DATEADD(MINUTE, -30, @window_start) AND snapshot_utc < @w1);
        IF EXISTS (SELECT 1 FROM mon.PerfSample WHERE sample_utc >= @w0 AND sqlserver_start_utc > @w0) SET @w0 = NULL;

        ;WITH W AS
        (
            SELECT b.wait_type,
                   CASE WHEN b.wait_ms >= ISNULL(a.wait_ms, 0) THEN b.wait_ms - ISNULL(a.wait_ms, 0) ELSE b.wait_ms END AS wait_ms,
                   CASE WHEN b.signal_ms >= ISNULL(a.signal_ms, 0) THEN b.signal_ms - ISNULL(a.signal_ms, 0) ELSE b.signal_ms END AS signal_ms,
                   CASE WHEN b.waiting_tasks >= ISNULL(a.waiting_tasks, 0) THEN b.waiting_tasks - ISNULL(a.waiting_tasks, 0) ELSE b.waiting_tasks END AS tasks
            FROM mon.WaitStatsSnapshot AS b
            LEFT JOIN mon.WaitStatsSnapshot AS a ON a.snapshot_utc = @w0 AND a.wait_type = b.wait_type
            WHERE b.snapshot_utc = @w1
        ), T AS
        (
            SELECT W.*, SUM(W.wait_ms) OVER () AS total_ms FROM W WHERE W.wait_ms > 0
        )
        SELECT @rows =
        (
            SELECT TOP (10) CONCAT(N'<tr>',
                   mon.fn_Td(CONCAT(N'<b>', mon.fn_HtmlEncode(T.wait_type), N'</b>'), NULL),
                   mon.fn_Td(mon.fn_Duration(T.wait_ms / 1000), NULL),
                   mon.fn_Td(CONCAT(CONVERT(decimal(5,1), T.wait_ms * 100.0 / NULLIF(T.total_ms, 0)), N'%'), NULL),
                   mon.fn_Td(CONVERT(nvarchar(20), CONVERT(decimal(19,1), T.wait_ms * 1.0 / NULLIF(T.tasks, 0))),
                             CASE WHEN T.wait_type LIKE N'PAGEIOLATCH%' AND T.wait_ms * 1.0 / NULLIF(T.tasks, 0) > 20 THEN 'WARN'
                                  WHEN T.wait_type = N'WRITELOG' AND T.wait_ms * 1.0 / NULLIF(T.tasks, 0) > 5 THEN 'WARN' END),
                   mon.fn_Td(CONCAT(CONVERT(decimal(5,1), T.signal_ms * 100.0 / NULLIF(T.wait_ms, 0)), N'%'),
                             CASE WHEN T.signal_ms * 100.0 / NULLIF(T.wait_ms, 0) > 25 AND T.wait_ms * 100.0 / NULLIF(T.total_ms, 0) > 5 THEN 'WARN' END),
                   mon.fn_Td(mon.fn_Small(mon.fn_HtmlEncode(mon.fn_WaitHint(T.wait_type))), NULL),
                   N'</tr>')
            FROM T
            ORDER BY T.wait_ms DESC
            FOR XML PATH(''), TYPE
        ).value('(./text())[1]', 'nvarchar(max)');
        SET @body += mon.fn_Section(N'Top waits',
            CONCAT(CASE WHEN @w0 IS NULL THEN N'Since SQL Server start (restart inside the window)'
                        ELSE CONCAT(N'From ', mon.fn_FmtLocal(@w0, @tz), N' to ', mon.fn_FmtLocal(@w1, @tz)) END,
                   N'. Benign waits filtered (OPS.mon.WaitTypeIgnore). Signal % &gt; 25 on a top wait suggests CPU pressure.'),
            N'Wait type|Wait time|% of total|Avg ms/wait|Signal %|What it usually means',
            ISNULL(@rows, mon.fn_EmptyRow(6, N'No wait statistics collected yet (hourly snapshots).')));

        /* I/O latency per file over the window. */
        DECLARE @f1 datetime2(0) = (SELECT MAX(snapshot_utc) FROM mon.FileStatsSnapshot);
        DECLARE @f0 datetime2(0) = (SELECT MIN(snapshot_utc) FROM mon.FileStatsSnapshot
                                    WHERE snapshot_utc >= DATEADD(MINUTE, -30, @window_start) AND snapshot_utc < @f1);
        IF EXISTS (SELECT 1 FROM mon.PerfSample WHERE sample_utc >= @f0 AND sqlserver_start_utc > @f0) SET @f0 = NULL;

        ;WITH F AS
        (
            SELECT b.database_name, b.logical_name, b.type_desc,
                   b.num_reads  - CASE WHEN b.num_reads  >= ISNULL(a.num_reads, 0)  THEN ISNULL(a.num_reads, 0)  ELSE 0 END AS rd,
                   b.num_writes - CASE WHEN b.num_writes >= ISNULL(a.num_writes, 0) THEN ISNULL(a.num_writes, 0) ELSE 0 END AS wr,
                   b.io_stall_read_ms  - CASE WHEN b.io_stall_read_ms  >= ISNULL(a.io_stall_read_ms, 0)  THEN ISNULL(a.io_stall_read_ms, 0)  ELSE 0 END AS rd_ms,
                   b.io_stall_write_ms - CASE WHEN b.io_stall_write_ms >= ISNULL(a.io_stall_write_ms, 0) THEN ISNULL(a.io_stall_write_ms, 0) ELSE 0 END AS wr_ms,
                   b.bytes_read    - CASE WHEN b.bytes_read    >= ISNULL(a.bytes_read, 0)    THEN ISNULL(a.bytes_read, 0)    ELSE 0 END AS rd_b,
                   b.bytes_written - CASE WHEN b.bytes_written >= ISNULL(a.bytes_written, 0) THEN ISNULL(a.bytes_written, 0) ELSE 0 END AS wr_b
            FROM mon.FileStatsSnapshot AS b
            LEFT JOIN mon.FileStatsSnapshot AS a ON a.snapshot_utc = @f0 AND a.database_id = b.database_id AND a.file_id = b.file_id
            WHERE b.snapshot_utc = @f1
        )
        SELECT @rows =
        (
            SELECT TOP (8) CONCAT(N'<tr>',
                   mon.fn_Td(CONCAT(N'<b>', mon.fn_HtmlEncode(ISNULL(F.database_name, N'?')), N'</b>'), NULL),
                   mon.fn_Td(CONCAT(mon.fn_HtmlEncode(ISNULL(F.logical_name, N'?')), mon.fn_Small(CONCAT(N'<br>', F.type_desc))), NULL),
                   mon.fn_Td(CONCAT(FORMAT(F.rd, N'N0'), mon.fn_Small(CONCAT(N'<br>', CONVERT(decimal(19,1), F.rd_b / 1073741824.0), N' GB'))), NULL),
                   mon.fn_Td(ISNULL(CONVERT(nvarchar(20), CONVERT(decimal(9,1), F.rd_ms * 1.0 / NULLIF(F.rd, 0))), N'-'),
                             CASE WHEN F.rd_ms * 1.0 / NULLIF(F.rd, 0) >= @io_ms THEN 'WARN' END),
                   mon.fn_Td(CONCAT(FORMAT(F.wr, N'N0'), mon.fn_Small(CONCAT(N'<br>', CONVERT(decimal(19,1), F.wr_b / 1073741824.0), N' GB'))), NULL),
                   mon.fn_Td(ISNULL(CONVERT(nvarchar(20), CONVERT(decimal(9,1), F.wr_ms * 1.0 / NULLIF(F.wr, 0))), N'-'),
                             CASE WHEN F.wr_ms * 1.0 / NULLIF(F.wr, 0) >= @io_ms THEN 'WARN' END),
                   N'</tr>')
            FROM F
            WHERE F.rd + F.wr > 0
            ORDER BY (F.rd_ms + F.wr_ms) DESC
            FOR XML PATH(''), TYPE
        ).value('(./text())[1]', 'nvarchar(max)');
        SET @body += mon.fn_Section(N'I/O by file (top 8 by total stall)',
            CONCAT(N'Average latency over the window. Amber &ge; ', @io_ms, N' ms. CloudWatch Read/WriteLatency and EBS burst balance are authoritative on RDS.'),
            N'Database|File|Reads|Avg read ms|Writes|Avg write ms',
            ISNULL(@rows, mon.fn_EmptyRow(6, N'No file statistics collected yet (hourly snapshots).')));

        /* ---------------- 9. Storage ---------------- */
        ;WITH S AS
        (
            SELECT s.*, ROW_NUMBER() OVER (PARTITION BY s.volume_mount_point ORDER BY s.sample_utc DESC) AS rn
            FROM mon.StorageSample AS s WHERE s.sample_utc >= DATEADD(HOUR, -2, @now)
        )
        SELECT @rows =
        (
            SELECT CONCAT(N'<tr>',
                   mon.fn_Td(mon.fn_HtmlEncode(S.volume_mount_point), NULL),
                   mon.fn_Td(CONVERT(nvarchar(20), CONVERT(decimal(19,1), S.total_bytes / 1073741824.0)), NULL),
                   mon.fn_Td(CONVERT(nvarchar(20), CONVERT(decimal(19,1), S.available_bytes / 1073741824.0)), NULL),
                   mon.fn_Td(CONCAT(CONVERT(decimal(9,1), S.available_bytes * 100.0 / NULLIF(S.total_bytes, 0)), N'%'),
                             CASE WHEN S.available_bytes * 100.0 / NULLIF(S.total_bytes, 0) <= @st_crit THEN 'CRIT'
                                  WHEN S.available_bytes * 100.0 / NULLIF(S.total_bytes, 0) < @st_warn THEN 'WARN' END),
                   N'</tr>')
            FROM S WHERE S.rn = 1
            ORDER BY S.volume_mount_point
            FOR XML PATH(''), TYPE
        ).value('(./text())[1]', 'nvarchar(max)');
        SET @body += mon.fn_Section(N'Storage (SQL-visible volumes)', NULL, N'Volume|Total GB|Free GB|Free %',
            ISNULL(@rows, mon.fn_EmptyRow(4, N'No storage samples.')));

        /* ---------------- 9b. Monitoring coverage (switched-off checks) + DBA change log ---------------- */
        SET @rows =
        (
            SELECT CONCAT(N'<tr>',
                   mon.fn_Td(CONCAT(N'<b>', mon.fn_HtmlEncode(x.item), N'</b>'), NULL),
                   mon.fn_Td(x.pills, CASE WHEN x.item_off = 1 THEN 'WARN' END),
                   mon.fn_Td(mon.fn_Small(mon.fn_HtmlEncode(ISNULL(x.notes, N''))), NULL),
                   N'</tr>')
            FROM
            (
                SELECT c.database_name AS item, c.notes, CASE WHEN c.monitored = 0 THEN 1 ELSE 0 END AS item_off,
                       CASE WHEN c.monitored = 0 THEN mon.fn_Pill(N'NOT MONITORED', 'MUTE')
                            ELSE (SELECT CONCAT(mon.fn_Pill(k.display_name, 'NA'), N' ')
                                  FROM mon.vw_DatabaseCheckFlat AS f
                                  JOIN mon.CheckCatalog AS k ON k.check_code = f.check_code
                                  WHERE f.database_name = c.database_name AND f.is_enabled = 0
                                  ORDER BY k.sort_order
                                  FOR XML PATH(''), TYPE).value('(./text())[1]', 'nvarchar(max)') END AS pills,
                       0 AS grp
                FROM mon.DatabaseCheck AS c
                WHERE c.monitored = 0 OR EXISTS (SELECT 1 FROM mon.vw_DatabaseCheckFlat AS f
                                                 WHERE f.database_name = c.database_name AND f.is_enabled = 0)
                UNION ALL
                SELECT N'(server)', NULL, 0,
                       (SELECT CONCAT(mon.fn_Pill(s2.display_name, 'NA'), N' ')
                        FROM mon.ServerCheck AS s2 JOIN mon.CheckCatalog AS k2 ON k2.check_code = s2.check_code
                        WHERE s2.is_enabled = 0 ORDER BY k2.sort_order
                        FOR XML PATH(''), TYPE).value('(./text())[1]', 'nvarchar(max)'), 1
                WHERE EXISTS (SELECT 1 FROM mon.ServerCheck WHERE is_enabled = 0)
            ) AS x
            ORDER BY x.grp, x.item
            FOR XML PATH(''), TYPE
        ).value('(./text())[1]', 'nvarchar(max)');
        SET @body += mon.fn_Section(N'Monitoring coverage - switched-off checks',
            CONCAT((SELECT COUNT(*) FROM mon.DatabaseCheck WHERE monitored = 1), N' databases monitored with ',
                   (SELECT COUNT(*) FROM mon.CheckCatalog WHERE scope = 'DATABASE' AND check_code <> 'MONITORED'),
                   N' database checks and ', (SELECT COUNT(*) FROM mon.ServerCheck WHERE is_enabled = 1), N' server checks enabled. ',
                   N'Only exceptions are listed. Full matrix: EXEC OPS.mon.usp_ShowChecks; edit: OPS.mon.DatabaseCheck (Edit Top 200 Rows) or EXEC OPS.mon.usp_SetCheck.'),
            N'Database|Checks switched OFF|Notes',
            ISNULL(@rows, mon.fn_EmptyRow(3, N'Every check is enabled for every database.')));

        SET @rows =
        (
            SELECT TOP (@cap) CONCAT(N'<tr>',
                   mon.fn_Td(mon.fn_Nw(mon.fn_FmtLocal(l.changed_utc, @tz)), NULL),
                   mon.fn_Td(mon.fn_HtmlEncode(CONCAT(l.changed_by, N' @ ', ISNULL(l.host_name, N'?'))), NULL),
                   mon.fn_Td(mon.fn_HtmlEncode(CONCAT(l.object_name, N' / ', l.item_name)), NULL),
                   mon.fn_Td(mon.fn_HtmlEncode(l.property_name), NULL),
                   mon.fn_Td(CONCAT(mon.fn_OneLine(ISNULL(l.old_value, N'NULL'), 200), N' &rarr; <b>',
                                    mon.fn_OneLine(ISNULL(l.new_value, N'NULL'), 200), N'</b>'),
                             CASE WHEN l.new_value = N'0' AND l.object_name IN ('DatabaseCheck', 'ServerCheck')
                                       AND l.property_name NOT IN (N'retention_days', N'notes') THEN 'WARN' END),
                   N'</tr>')
            FROM mon.CheckChangeLog AS l
            WHERE l.changed_utc > ISNULL(@since, DATEADD(HOUR, -24, @now))
            ORDER BY l.change_log_id DESC
            FOR XML PATH(''), TYPE
        ).value('(./text())[1]', 'nvarchar(max)');
        IF @rows IS NOT NULL
            SET @body += mon.fn_Section(N'Monitoring configuration changes since the last report',
                N'Audit of mon.DatabaseCheck, mon.ServerCheck, mon.Setting and mon.DatabasePolicy (OPS.mon.CheckChangeLog). Amber = a check was switched OFF.',
                N'When|Who|Object|Property|Old -> new', @rows);

        /* ---------------- 10. Monitor self-health ---------------- */
        SET @rows =
        (
            SELECT CONCAT(N'<tr>',
                   mon.fn_Td(mon.fn_HtmlEncode(c.component_name), NULL),
                   mon.fn_Td(mon.fn_FmtLocal(c.last_success_utc, @tz),
                             CASE WHEN c.consecutive_failures > 0 THEN 'WARN' END),
                   mon.fn_Td(ISNULL(CONVERT(nvarchar(20), c.last_duration_ms), N'-'), NULL),
                   mon.fn_Td(CONVERT(nvarchar(10), c.consecutive_failures), CASE WHEN c.consecutive_failures >= 3 THEN 'WARN' END),
                   mon.fn_Td(mon.fn_Small(mon.fn_OneLine(c.last_error_message, 300)), NULL),
                   N'</tr>')
            FROM mon.ComponentStatus AS c
            ORDER BY CASE WHEN c.consecutive_failures > 0 THEN 0 ELSE 1 END, c.component_name
            FOR XML PATH(''), TYPE
        ).value('(./text())[1]', 'nvarchar(max)');
        SET @body += mon.fn_Section(N'Monitor self-health',
            CONCAT(N'Engine: ', ISNULL((SELECT TOP (1) CONCAT(N'run ', engine_run_id, N' started ', mon.fn_FmtLocal(started_utc, @tz),
                                                             N', last beat ', mon.fn_FmtLocal(last_heartbeat_utc, @tz),
                                                             N', ', full_cycles, N' cycles')
                                        FROM mon.EngineRun ORDER BY engine_run_id DESC), N'never ran'),
                   N'. Alerts sent in window: ', (SELECT COUNT(*) FROM mon.Notification WHERE notification_type = 'ALERT' AND send_ok = 1 AND created_utc >= @window_start),
                   N'. Quiet days skipped since last digest: ', ISNULL(@skipped, 0), N'.'),
            N'Component|Last success|ms|Failures|Last error',
            ISNULL(@rows, mon.fn_EmptyRow(5, N'No component status yet.')));

        /* ---------------- assemble & send ---------------- */
        DECLARE @subtitle nvarchar(1000) = CONCAT(
            DATENAME(WEEKDAY, @local_now), N' ', CONVERT(nvarchar(16), @local_now, 120), N' ', @tzl, N' &nbsp;|&nbsp; ',
            CASE WHEN @kind = 'HEARTBEAT'
                 THEN CONCAT(N'No changes since ', mon.fn_FmtLocal(@since, @tz), N' &middot; weekly proof-of-life')
                 ELSE CONCAT(@ch_total, N' change(s) since ', ISNULL(mon.fn_FmtLocal(@since, @tz), N'first run')) END,
            N' &nbsp;|&nbsp; ', @crit, N' critical &middot; ', @warn, N' warning');

        DECLARE @subject nvarchar(255) = LEFT(CONCAT(N'[', @server, N'] ', @overall, N' | ',
            CASE WHEN @kind = 'HEARTBEAT' THEN N'Weekly heartbeat (no changes) ' ELSE N'Daily digest ' END,
            CONVERT(nvarchar(10), @today, 120), N' | ', @crit, N' crit, ', @warn, N' warn',
            CASE WHEN @kind = 'DIGEST' THEN CONCAT(N', +', @ch_open, N' opened, -', @ch_res, N' resolved') END), 255);

        DECLARE @html nvarchar(max) = mon.fn_EmailShell(
            CASE @overall WHEN 'CRITICAL' THEN '#B91C1C' WHEN 'WARNING' THEN '#B45309' ELSE '#15803D' END,
            CONCAT(@server, N' - SQL Server health'),
            CASE WHEN @kind = 'HEARTBEAT' THEN CONCAT(N'Weekly heartbeat - ', @overall)
                 ELSE CONCAT(N'Daily digest - ', @overall) END,
            @subtitle,
            @body,
            CONCAT(N'<b>Delivery:</b> ',
                   CASE WHEN NULLIF(mon.fn_Setting('full_report_hours_local'), N'') IS NULL
                        THEN CONCAT(N'this digest is sent once a day only when an issue opened, resolved or changed severity, plus a weekly heartbeat (ISO weekday ', @hb_day, N'). ')
                        ELSE CONCAT(N'this full report is scheduled at ', mon.fn_Setting('full_report_hours_local'), N':00 on ISO weekdays ',
                                    mon.fn_Setting('full_report_weekdays'), N'; a short summary goes out at ', ISNULL(NULLIF(mon.fn_Setting('summary_email_hours_local'), N''), N'-'), N':00. ') END,
                   N'Issue alerts are sent immediately and only when something changes.<br>',
                   N'<b>Default SLAs:</b> FULL ', mon.fn_Setting('full_max_age_minutes'), N'm, DIFF ', mon.fn_Setting('diff_max_age_minutes'),
                   N'm, LOG ', mon.fn_Setting('log_max_age_minutes'), N'm, CHECKDB ', mon.fn_Setting('checkdb_max_age_days'),
                   N'd (per-database overrides: OPS.mon.DatabasePolicy). Blocking alert ', @blk_min, N'm. All settings: OPS.mon.Setting.<br>',
                   N'<b>Commands:</b> <code>EXEC OPS.mon.usp_MuteIssue</code> &middot; <code>EXEC OPS.mon.usp_AcceptConfigBaseline</code> &middot; ',
                   N'<code>EXEC OPS.mon.usp_SendDailyDigest @Force = 1</code><br>',
                   N'CloudWatch remains authoritative for host CPU, FreeableMemory, FreeStorageSpace, IOPS/latency and Multi-AZ events. ',
                   N'History retention ', @retention, N' days. Generated ', CONVERT(nvarchar(19), @now, 120), N' UTC by OPS.mon on ',
                   mon.fn_HtmlEncode(@@SERVERNAME), N'.'));

        IF @PreviewOnly = 1
        BEGIN
            SELECT @subject AS subject, @html AS html_body, DATALENGTH(@html) / 2048 AS body_kb;
            RETURN;
        END;

        DECLARE @mailitem_id int,
                @importance varchar(6) = CASE WHEN @overall = 'CRITICAL' THEN 'High' ELSE 'Normal' END;
        BEGIN TRY
            EXEC msdb.dbo.sp_send_dbmail
                 @profile_name = @profile, @recipients = @recipients,
                 @subject = @subject, @body = @html, @body_format = 'HTML',
                 @importance = @importance,
                 @mailitem_id = @mailitem_id OUTPUT;

            INSERT mon.Notification(notification_type, created_utc, report_date_local, subject, recipients, mailitem_id,
                                    send_ok, change_count, active_critical, active_warning, body_kb, last_change_id)
            VALUES (@kind, @now, CASE WHEN @Force = 1 THEN NULL ELSE @today END, @subject, @recipients, @mailitem_id,
                    1, @ch_total, @crit, @warn, DATALENGTH(@html) / 2048, @hwm);
            EXEC mon.usp_SetComponentStatus 'DIGEST_MAIL', 1, @started;
        END TRY
        BEGIN CATCH
            DECLARE @em nvarchar(2000) = ERROR_MESSAGE(), @en int = ERROR_NUMBER();
            INSERT mon.Notification(notification_type, created_utc, report_date_local, subject, recipients, send_ok, error_message, change_count)
            VALUES (@kind, @now, @today, @subject, @recipients, 0, @em, @ch_total);   /* not final -> retried next hour */
            EXEC mon.usp_SetComponentStatus 'DIGEST_MAIL', 0, @started, @en, @em;
        END CATCH;
    END TRY
    BEGIN CATCH
        DECLARE @em2 nvarchar(2000) = ERROR_MESSAGE(), @en2 int = ERROR_NUMBER();
        EXEC mon.usp_SetComponentStatus 'DIGEST_MAIL', 0, @started, @en2, @em2;
        IF @PreviewOnly = 1 OR @Force = 1 THROW;
    END CATCH;
END;
GO

/* =============================================================================
   SECTION 12b  -  EMAIL SCHEDULE (SUMMARY / FULL REPORT) + ISSUE WORKFLOW   [rev 5.6]

   Three kinds of email:
     1. ISSUE ALERT   (mon.usp_SendAlerts, every engine cycle)   - change-only: sent ONLY when an issue
                      opens / escalates / resolves at or above alert_min_severity. Nothing changed = no email.
     2. SUMMARY       (mon.usp_SendSummary, scheduled)           - short: health KPIs + open issues list.
                      Hours: summary_email_hours_local, days: summary_email_weekdays.
     3. FULL REPORT   (mon.usp_SendDailyDigest, scheduled)       - everything that is monitored.
                      Hours: full_report_hours_local, days: full_report_weekdays,
                      full_report_change_only = 1 sends it only when something changed.
                      Empty full_report_hours_local = legacy mode (one change-only digest per day at report_hour_local).

   [5.7] daily_email_mode = AUTO (default since 5.7): ONE scheduled email per day at full_report_hours_local:
                      everything good (no open, unmuted issue) -> the SHORT summary ("all clear");
                      anything open                            -> the FULL report.
                      Nothing changed since the previous daily email -> no email at all (DIGEST_SKIPPED),
                      except a weekly proof-of-life on heartbeat_weekday (0 = never).
                      Failures / anomalies are never held for the daily email: usp_SendAlerts mails them
                      at the next 5-minute cycle (alert_min_severity), once per change.
                      daily_email_mode = SCHEDULE keeps the separate summary_* / full_report_* schedules.

   Issue workflow: OPEN -> ACKNOWLEDGED (usp_AckIssue: someone is on it, no more reminders)
                        -> RESOLVED automatically when the condition clears (or usp_ResolveIssue, manual;
                           re-opens at the next cycle if the condition still exists).
   ============================================================================= */

/* [5.7] one-time switch to the AUTO email policy (first install of 5.7 = daily_email_mode not there yet):
         daily email every day, brief when all good / full when not, nothing when nothing changed;
         WARNING and CRITICAL alerts mailed when they happen; no reminders for unchanged issues. */
IF OBJECT_ID(N'mon.Setting', N'U') IS NOT NULL
   AND NOT EXISTS (SELECT 1 FROM mon.Setting WHERE setting_name = 'daily_email_mode')
BEGIN
    UPDATE mon.Setting SET setting_value = N'1,2,3,4,5,6,7' WHERE setting_name = 'full_report_weekdays';
    UPDATE mon.Setting SET setting_value = N'8' WHERE setting_name = 'full_report_hours_local' AND NULLIF(LTRIM(setting_value), N'') IS NULL;
    UPDATE mon.Setting SET setting_value = N'WARNING' WHERE setting_name = 'alert_min_severity';
    UPDATE mon.Setting SET setting_value = N'0' WHERE setting_name = 'reminder_minutes';
    UPDATE mon.Setting SET setting_value = N'0' WHERE setting_name = 'job_failure_max_age_days' AND setting_value = N'7';  /* failed job stays open until it succeeds */
    PRINT N'5.7 email policy applied: one daily email (brief if all good, full if not, none if nothing changed); WARNING+CRITICAL alerts when they happen; no reminders.';
END;

INSERT mon.Setting(setting_name, setting_value, value_type, category, description)
SELECT v.n, v.v, v.t, v.c, v.d
FROM (VALUES
    ('daily_email_mode', N'AUTO', 'text', 'email',
     N'AUTO = one email a day at full_report_hours_local: short summary when everything is good, full report when an issue is open, nothing when nothing changed (weekly heartbeat_weekday still sends). SCHEDULE = separate summary_* and full_report_* schedules.'),
    ('rds_task_times_utc', N'AUTO', 'text', 'backup',
     N'Time zone of msdb.dbo.rds_task_status created_at / last_updated. AUTO = detected (a value ahead of the server clock means UTC); 1 = UTC; 0 = server local time.'),
    ('summary_email_hours_local', N'8', 'text', 'email',
     N'Local hours (comma list, 0-23) when the SHORT summary email is sent. Empty = no summary emails.'),
    ('summary_email_weekdays', N'1,2,3,4,5,6,7', 'text', 'email',
     N'ISO weekdays for the summary (1 = Monday ... 7 = Sunday).'),
    ('summary_recipients', N'', 'text', 'email',
     N'Recipients of the summary email. Empty = report_recipients.'),
    ('summary_max_issues', N'20', 'int', 'email',
     N'Maximum open issues listed in the summary email (most severe / oldest first).'),
    ('summary_skip_when_full', N'1', 'bit', 'email',
     N'1 = do not send the summary in an hour when the full report is sent anyway.'),
    ('full_report_hours_local', N'8', 'text', 'email',
     N'Local hours (comma list, 0-23) when the FULL report (every monitored item) is sent; in AUTO mode the hour of the one daily email. Empty = legacy: one change-only digest per day at report_hour_local.'),
    ('full_report_weekdays', N'1,2,3,4,5,6,7', 'text', 'email',
     N'ISO weekdays for the full report / AUTO daily email (1 = Monday ... 7 = Sunday). Default every day.'),
    ('full_report_change_only', N'0', 'bit', 'email',
     N'1 = the scheduled full report is skipped when nothing changed since the previous one; 0 = always sent.'),
    ('retention_perf_days', N'', 'text', 'issues',
     N'Days kept for performance samples (PerfSample, CpuSample, StorageSample, WaitStatsSnapshot, FileStatsSnapshot). Empty = history_retention_days.'),
    ('retention_backup_days', N'', 'text', 'issues',
     N'Days kept for backup evidence (TlogBackup, RdsTask, OlaCommand, BackupInventoryDaily). Empty = history_retention_days.'),
    ('retention_issue_days', N'', 'text', 'issues',
     N'Days kept for RESOLVED issues and their change history (open issues are never purged). Empty = history_retention_days.'),
    ('retention_email_days', N'', 'text', 'issues',
     N'Days kept for the email log (Notification) and engine runs. Empty = history_retention_days.'),
    ('retention_audit_days', N'', 'text', 'issues',
     N'Days kept for the monitoring-change audit (CheckChangeLog). Empty = 4 x history_retention_days.')
) AS v(n, v, t, c, d)
WHERE NOT EXISTS (SELECT 1 FROM mon.Setting AS s WHERE s.setting_name = v.n);
GO

/* Is @value in a comma separated list of integers? ('8, 17' contains 8; '08' = 8; empty list = false) */
CREATE OR ALTER FUNCTION mon.fn_InIntList(@list nvarchar(400), @value int)
RETURNS bit
AS
BEGIN
    DECLARE @s nvarchar(402) = REPLACE(REPLACE(ISNULL(@list, N''), N' ', N''), N';', N',') + N',',
            @p int, @tok nvarchar(20);
    WHILE LEN(@s) > 0
    BEGIN
        SET @p = CHARINDEX(N',', @s);
        SET @tok = LEFT(@s, @p - 1);
        SET @s = SUBSTRING(@s, @p + 1, 400);
        IF @tok <> N'' AND TRY_CONVERT(int, @tok) = @value RETURN 1;
    END;
    RETURN 0;
END;
GO

/* -----------------------------------------------------------------------------
   Issue workflow
   ----------------------------------------------------------------------------- */

/* "I am on it": marks open issues as acknowledged (shown in summary / full report, no reminders). */
CREATE OR ALTER PROCEDURE mon.usp_AckIssue
    @KeyPattern nvarchar(400),            /* issue_key or LIKE pattern, e.g. N'BACKUP:LOG:ops' or N'CHECKDB:%' */
    @Note       nvarchar(1000) = NULL,
    @Unack      bit = 0
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE mon.Issue
       SET ack_utc  = CASE WHEN @Unack = 1 THEN NULL ELSE SYSUTCDATETIME() END,
           ack_by   = CASE WHEN @Unack = 1 THEN NULL ELSE ORIGINAL_LOGIN() END,
           ack_note = CASE WHEN @Unack = 1 THEN NULL ELSE @Note END
     WHERE is_active = 1 AND issue_key LIKE @KeyPattern;
    PRINT CONCAT(@@ROWCOUNT, N' open issue(s) ', CASE WHEN @Unack = 1 THEN N'un-acknowledged.' ELSE N'acknowledged.' END);
    SELECT issue_id, severity, title, issue_key, workflow_state, ack_by, ack_utc, ack_note
    FROM mon.vw_ActiveIssues WHERE issue_key LIKE @KeyPattern;
END;
GO

/*
   Close open issues by hand after you fixed the cause (e.g. you took the FULL backup that restarts a
   broken log chain and do not want to wait for the next cycle). The engine re-checks every 5 minutes:
   if the condition still exists the issue RE-OPENS (and alerts again). To silence a condition you accept,
   use mon.usp_MuteIssue or switch the check off; to say "I am working on it", use mon.usp_AckIssue.
*/
CREATE OR ALTER PROCEDURE mon.usp_ResolveIssue
    @KeyPattern nvarchar(400),
    @Note       nvarchar(1000)
AS
BEGIN
    SET NOCOUNT ON;
    IF NULLIF(LTRIM(@Note), N'') IS NULL
    BEGIN
        RAISERROR(N'@Note is required: say what was done to resolve the issue.', 16, 1);
        RETURN;
    END;
    DECLARE @now datetime2(0) = SYSUTCDATETIME(), @lock int;
    DECLARE @c TABLE(issue_id bigint, old_sev varchar(10));

    EXEC @lock = sys.sp_getapplock @Resource = N'mon_IssueMerge', @LockMode = 'Exclusive',
                                   @LockOwner = 'Session', @LockTimeout = 30000;
    IF @lock < 0 BEGIN RAISERROR(N'Engine is busy, try again in a few seconds.', 16, 1); RETURN; END;
    BEGIN TRY
        UPDATE mon.Issue
           SET is_active = 0, resolved_utc = @now, close_type = 'MANUAL',
               resolved_by = ORIGINAL_LOGIN(), resolve_note = @Note
        OUTPUT inserted.issue_id, deleted.severity INTO @c(issue_id, old_sev)
        WHERE is_active = 1 AND issue_key LIKE @KeyPattern;

        INSERT mon.IssueChange(issue_id, change_type, old_severity, new_severity, change_utc, alert_status, alert_utc)
        SELECT issue_id, 'RESOLVED', old_sev, NULL, @now, 'SKIPPED', @now FROM @c;
    END TRY
    BEGIN CATCH
        EXEC sys.sp_releaseapplock @Resource = N'mon_IssueMerge', @LockOwner = 'Session';
        THROW;
    END CATCH;
    EXEC sys.sp_releaseapplock @Resource = N'mon_IssueMerge', @LockOwner = 'Session';

    DECLARE @n int = (SELECT COUNT(*) FROM @c);      /* PRINT does not accept a subquery (Msg 1046) */
    PRINT CONCAT(@n, N' issue(s) resolved manually. If the condition still exists they re-open within 5 minutes.');
    SELECT i.issue_id, i.severity, i.title, i.issue_key, i.resolved_by, i.resolved_utc, i.resolve_note
    FROM mon.Issue AS i JOIN @c AS c ON c.issue_id = i.issue_id;
END;
GO

/* KPI tile for the summary email */
CREATE OR ALTER FUNCTION mon.fn_SummaryTile(@label nvarchar(100), @value nvarchar(50), @level varchar(4))
RETURNS nvarchar(max)
AS
BEGIN
    DECLARE @fg varchar(7) = CASE @level WHEN 'CRIT' THEN '#DC2626' WHEN 'WARN' THEN '#D97706' ELSE '#16A34A' END;
    RETURN CONCAT(N'<td width="25%" style="padding:8px;border:1px solid #E5E7EB;text-align:center">',
                  N'<div style="font-size:22px;font-weight:700;color:', @fg, N'">', mon.fn_HtmlEncode(@value), N'</div>',
                  N'<div style="font-size:11px;color:#6B7280">', mon.fn_HtmlEncode(@label), N'</div></td>');
END;
GO

/* -----------------------------------------------------------------------------
   SUMMARY email: short, phone friendly. Health KPIs + every open issue that needs action.
     EXEC OPS.mon.usp_SendSummary @PreviewOnly = 1;   -- returns subject + html, sends nothing
     EXEC OPS.mon.usp_SendSummary;                    -- send now
   ----------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE mon.usp_SendSummary
    @PreviewOnly bit = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT OFF;
    BEGIN TRY EXEC mon.usp_CloseDisabledIssues; END TRY BEGIN CATCH END CATCH;

    DECLARE @now datetime2(0) = SYSUTCDATETIME(), @started datetime2(3) = SYSUTCDATETIME();
    DECLARE @profile sysname = mon.fn_Setting('mail_profile'),
            @recipients nvarchar(4000) = COALESCE(NULLIF(mon.fn_Setting('summary_recipients'), N''), mon.fn_Setting('report_recipients')),
            @server nvarchar(128) = ISNULL(mon.fn_Setting('server_label'), @@SERVERNAME),
            @tz nvarchar(100) = ISNULL(mon.fn_Setting('display_time_zone'), N'Eastern Standard Time'),
            @tzl nvarchar(20) = ISNULL(mon.fn_Setting('display_time_zone_label'), N'ET'),
            @max int = ISNULL(mon.fn_SettingInt('summary_max_issues'), 20);
    DECLARE @local_now datetime2(0) = mon.fn_UtcToLocal(@now, @tz);

    DECLARE @db_total int, @db_online int, @bk_total int, @bk_ok int,
            @crit int, @warn int, @muted int, @acked int, @new_crit int,
            @opened24 int, @resolved24 int, @mails24 int, @last_cycle datetime2(3), @overall varchar(10);

    SELECT @db_total = COUNT(*), @db_online = SUM(CASE WHEN state_desc = N'ONLINE' THEN 1 ELSE 0 END)
    FROM mon.DatabaseStatus WHERE is_present = 1;

    SELECT @bk_total = COUNT(*),
           @bk_ok = SUM(CASE WHEN full_status IN ('OK', 'NOT_REQUIRED', 'PENDING')
                              AND diff_status IN ('OK', 'NOT_REQUIRED', 'PENDING')
                              AND log_status  IN ('OK', 'NOT_REQUIRED', 'PENDING') THEN 1 ELSE 0 END)
    FROM mon.vw_BackupHealth WHERE is_monitored = 1 AND is_present = 1;

    SELECT @crit     = SUM(CASE WHEN severity = 'CRITICAL' AND is_muted = 0 THEN 1 ELSE 0 END),
           @warn     = SUM(CASE WHEN severity = 'WARNING'  AND is_muted = 0 THEN 1 ELSE 0 END),
           @muted    = SUM(CASE WHEN is_muted = 1 THEN 1 ELSE 0 END),
           @acked    = SUM(CASE WHEN is_muted = 0 AND ack_utc IS NOT NULL THEN 1 ELSE 0 END),
           @new_crit = SUM(CASE WHEN severity = 'CRITICAL' AND is_muted = 0 AND ack_utc IS NULL THEN 1 ELSE 0 END)
    FROM mon.Issue WHERE is_active = 1;

    SELECT @opened24   = SUM(CASE WHEN change_type = 'OPENED' THEN 1 ELSE 0 END),
           @resolved24 = SUM(CASE WHEN change_type = 'RESOLVED' THEN 1 ELSE 0 END)
    FROM mon.IssueChange WHERE change_utc >= DATEADD(HOUR, -24, @now);

    SELECT @mails24 = COUNT(*) FROM mon.Notification WHERE created_utc >= DATEADD(HOUR, -24, @now) AND send_ok = 1;
    SELECT @last_cycle = last_success_utc FROM mon.ComponentStatus WHERE component_name = 'ENGINE_CYCLE';

    SELECT @crit = ISNULL(@crit, 0), @warn = ISNULL(@warn, 0), @muted = ISNULL(@muted, 0), @acked = ISNULL(@acked, 0),
           @new_crit = ISNULL(@new_crit, 0), @opened24 = ISNULL(@opened24, 0), @resolved24 = ISNULL(@resolved24, 0),
           @bk_ok = ISNULL(@bk_ok, 0), @db_online = ISNULL(@db_online, 0);
    SET @overall = CASE WHEN @crit > 0 THEN 'CRITICAL' WHEN @warn > 0 THEN 'WARNING' ELSE 'OK' END;

    DECLARE @color varchar(7) = CASE @overall WHEN 'CRITICAL' THEN '#DC2626' WHEN 'WARNING' THEN '#D97706' ELSE '#16A34A' END;
    DECLARE @subject nvarchar(255) = CONCAT(N'[', @server, N'] Summary ', CONVERT(nvarchar(10), @local_now, 120), N' | ',
            CASE WHEN @overall = 'OK' THEN N'all clear'
                 ELSE CONCAT(@crit, N' critical, ', @warn, N' warning', CASE WHEN @new_crit > 0 THEN CONCAT(N' (', @new_crit, N' critical not acknowledged)') END) END);

    DECLARE @kpi nvarchar(max) = CONCAT(
        N'<table role="presentation" cellpadding="0" cellspacing="0" width="100%" style="border-collapse:collapse;margin:10px 0">',
        N'<tr>',
        mon.fn_SummaryTile(N'Critical', CONVERT(nvarchar(20), @crit), CASE WHEN @crit > 0 THEN 'CRIT' ELSE 'OK' END),
        mon.fn_SummaryTile(N'Warning', CONVERT(nvarchar(20), @warn), CASE WHEN @warn > 0 THEN 'WARN' ELSE 'OK' END),
        mon.fn_SummaryTile(N'Databases online', CONCAT(@db_online, N'/', @db_total), CASE WHEN @db_online < @db_total THEN 'CRIT' ELSE 'OK' END),
        mon.fn_SummaryTile(N'Backups OK', CONCAT(@bk_ok, N'/', @bk_total), CASE WHEN @bk_ok < @bk_total THEN 'WARN' ELSE 'OK' END),
        N'</tr></table>',
        N'<div style="font-size:12px;color:#374151;margin:4px 0 12px">',
        N'Last 24 h: <b>', @opened24, N'</b> opened &middot; <b>', @resolved24, N'</b> resolved &middot; ',
        @acked, N' acknowledged &middot; ', @muted, N' muted &middot; ', ISNULL(@mails24, 0), N' emails sent &middot; engine last cycle ',
        CASE WHEN @last_cycle IS NULL THEN N'<b style="color:#DC2626">never</b>'
             WHEN @last_cycle < DATEADD(MINUTE, -15, @now) THEN CONCAT(N'<b style="color:#DC2626">', mon.fn_Duration(DATEDIFF(SECOND, @last_cycle, @now)), N' ago</b>')
             ELSE CONCAT(mon.fn_Duration(DATEDIFF(SECOND, @last_cycle, @now)), N' ago') END,
        N'</div>');

    DECLARE @rows nvarchar(max) = N'';
    SELECT @rows = @rows + CONCAT(
        N'<tr style="border-bottom:1px solid #E5E7EB">',
        N'<td style="padding:6px 6px;vertical-align:top;white-space:nowrap">', mon.fn_Pill(i.severity, mon.fn_SevLevel(i.severity)), N'</td>',
        N'<td style="padding:6px 6px;vertical-align:top;font-size:12px"><b>', mon.fn_HtmlEncode(i.title), N'</b>',
        CASE WHEN i.detail IS NOT NULL THEN CONCAT(N'<br><span style="color:#6B7280">', mon.fn_OneLine(i.detail, 220), N'</span>') END,
        N'<br>', mon.fn_DiagnoseHtml(i.issue_key, i.database_name), N'</td>',
        N'<td style="padding:6px 6px;vertical-align:top;font-size:12px;white-space:nowrap">', mon.fn_Duration(DATEDIFF(SECOND, i.first_seen_utc, @now)), N'</td>',
        N'<td style="padding:6px 6px;vertical-align:top;font-size:11px">',
        CASE WHEN i.is_muted = 1 THEN mon.fn_Pill(N'MUTED', 'MUTE')
             WHEN i.ack_utc IS NOT NULL THEN CONCAT(mon.fn_Pill(N'ACK', 'INFO'), N'<br>', mon.fn_HtmlEncode(i.ack_by),
                                                    CASE WHEN i.ack_note IS NOT NULL THEN CONCAT(N': ', mon.fn_OneLine(i.ack_note, 80)) END)
             ELSE mon.fn_Pill(N'NEEDS ACTION', CASE WHEN i.severity = 'CRITICAL' THEN 'CRIT' ELSE 'WARN' END) END,
        N'</td></tr>')
    FROM (SELECT TOP (@max) * FROM mon.Issue
          WHERE is_active = 1
          ORDER BY is_muted, CASE severity WHEN 'CRITICAL' THEN 0 ELSE 1 END, CASE WHEN ack_utc IS NULL THEN 0 ELSE 1 END, first_seen_utc) AS i
    ORDER BY i.is_muted, CASE i.severity WHEN 'CRITICAL' THEN 0 ELSE 1 END, CASE WHEN i.ack_utc IS NULL THEN 0 ELSE 1 END, i.first_seen_utc;

    DECLARE @n_open int = (SELECT COUNT(*) FROM mon.Issue WHERE is_active = 1);
    DECLARE @issues nvarchar(max) = CASE
        WHEN @n_open = 0 THEN N'<div style="padding:14px;background:#F0FDF4;border:1px solid #BBF7D0;border-radius:6px;font-size:13px;color:#166534"><b>All clear.</b> Nothing needs attention.</div>'
        ELSE CONCAT(N'<div style="font-size:13px;font-weight:700;margin:6px 0">Open issues (', @n_open,
                    CASE WHEN @n_open > @max THEN CONCAT(N', first ', @max) END, N')</div>',
                    N'<table role="presentation" cellpadding="0" cellspacing="0" width="100%" style="border-collapse:collapse">',
                    N'<tr style="background:#F3F4F6;font-size:11px;color:#374151"><td style="padding:5px 6px">Severity</td><td style="padding:5px 6px">Issue</td><td style="padding:5px 6px">Open for</td><td style="padding:5px 6px">State</td></tr>',
                    @rows, N'</table>') END;

    DECLARE @html nvarchar(max) = CONCAT(
        N'<!DOCTYPE html><html><body style="margin:0;padding:0;background:#F9FAFB;font-family:Segoe UI,Arial,sans-serif">',
        N'<table role="presentation" cellpadding="0" cellspacing="0" width="100%" style="max-width:760px;margin:0 auto;background:#FFFFFF">',
        N'<tr><td style="background:', @color, N';color:#FFFFFF;padding:14px 16px">',
        N'<div style="font-size:18px;font-weight:700">', mon.fn_HtmlEncode(@server), N' &middot; ',
        CASE @overall WHEN 'OK' THEN N'All clear' ELSE @overall END, N'</div>',
        N'<div style="font-size:12px;opacity:.9">Summary &middot; ', CONVERT(nvarchar(16), @local_now, 120), N' ', @tzl, N'</div></td></tr>',
        N'<tr><td style="padding:10px 16px">', @kpi, @issues,
        N'<div style="margin-top:14px;font-size:11px;color:#6B7280;line-height:1.5">',
        N'<b>Work an issue:</b> <code>EXEC OPS.mon.usp_AckIssue @KeyPattern = N''&lt;key&gt;'', @Note = N''on it'';</code> &middot; ',
        N'after the fix it resolves automatically within 5 minutes (or <code>EXEC OPS.mon.usp_ResolveIssue @KeyPattern = N''&lt;key&gt;'', @Note = N''what was done'';</code>) &middot; ',
        N'known condition: <code>EXEC OPS.mon.usp_MuteIssue</code>.<br>',
        CASE WHEN ISNULL(mon.fn_Setting('daily_email_mode'), N'AUTO') = N'AUTO'
             THEN CONCAT(N'Failures and anomalies are emailed when they happen (once per change). One daily email at ',
                         ISNULL(NULLIF(mon.fn_Setting('full_report_hours_local'), N''), N'8'),
                         N':00 - this short one when everything is good, the full report when something is open, none when nothing changed. ')
             ELSE CONCAT(N'Issue alerts are sent only when something changes. Full report: hours ', ISNULL(NULLIF(mon.fn_Setting('full_report_hours_local'), N''), N'(daily digest)'),
                         N', weekdays ', ISNULL(mon.fn_Setting('full_report_weekdays'), N'-'), N'. ') END,
        N'Full report now: <code>EXEC OPS.mon.usp_SendDailyDigest @Force = 1;</code>',
        N'</div></td></tr></table></body></html>');

    IF @PreviewOnly = 1
    BEGIN
        SELECT @subject AS subject, @html AS html_body, DATALENGTH(@html) / 2048 AS body_kb;
        RETURN;
    END;

    DECLARE @mailitem_id int, @importance varchar(6) = CASE WHEN @new_crit > 0 THEN 'High' ELSE 'Normal' END;
    BEGIN TRY
        EXEC msdb.dbo.sp_send_dbmail
             @profile_name = @profile, @recipients = @recipients,
             @subject = @subject, @body = @html, @body_format = 'HTML',
             @importance = @importance, @mailitem_id = @mailitem_id OUTPUT;
        INSERT mon.Notification(notification_type, created_utc, report_date_local, subject, recipients, mailitem_id,
                                send_ok, active_critical, active_warning, body_kb)
        VALUES ('SUMMARY', @now, CONVERT(date, @local_now), @subject, @recipients, @mailitem_id, 1, @crit, @warn, DATALENGTH(@html) / 2048);
        EXEC mon.usp_SetComponentStatus 'SUMMARY_MAIL', 1, @started;
    END TRY
    BEGIN CATCH
        DECLARE @em nvarchar(2000) = ERROR_MESSAGE(), @en int = ERROR_NUMBER();
        INSERT mon.Notification(notification_type, created_utc, report_date_local, subject, recipients, send_ok, error_message)
        VALUES ('SUMMARY', @now, CONVERT(date, @local_now), @subject, @recipients, 0, @em);
        EXEC mon.usp_SetComponentStatus 'SUMMARY_MAIL', 0, @started, @en, @em;
    END CATCH;
END;
GO


/* -----------------------------------------------------------------------------
   Scheduler (called by the hourly job "MON - Digest & Watchdog" at :02).
   ----------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE mon.usp_RunScheduledEmails
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @now datetime2(0) = SYSUTCDATETIME(),
            @tz nvarchar(100) = ISNULL(mon.fn_Setting('display_time_zone'), N'Eastern Standard Time');
    DECLARE @local_now datetime2(0) = mon.fn_UtcToLocal(@now, @tz);
    DECLARE @hour int = DATEPART(HOUR, @local_now),
            @iso_wd int = (DATEPART(WEEKDAY, @local_now) + @@DATEFIRST - 2) % 7 + 1;   /* 1 = Monday */
    DECLARE @full_hours nvarchar(400) = mon.fn_Setting('full_report_hours_local'),
            @full_due bit = 0, @full_sent bit = 0;

    /* [5.7] AUTO: one email per day - brief when all good, full when something is open, none when nothing changed */
    IF ISNULL(mon.fn_Setting('daily_email_mode'), N'AUTO') = N'AUTO'
    BEGIN
        IF mon.fn_InIntList(ISNULL(NULLIF(LTRIM(@full_hours), N''), N'8'), @hour) = 0
           OR mon.fn_InIntList(ISNULL(mon.fn_Setting('full_report_weekdays'), N'1,2,3,4,5,6,7'), @iso_wd) = 0
           OR EXISTS (SELECT 1 FROM mon.Notification
                      WHERE notification_type IN ('DIGEST', 'HEARTBEAT', 'DIGEST_SKIPPED', 'SUMMARY')
                        AND created_utc >= DATEADD(MINUTE, -50, @now))
            RETURN;

        DECLARE @last_daily datetime2(0) = (SELECT MAX(created_utc) FROM mon.Notification
                                            WHERE notification_type IN ('DIGEST', 'HEARTBEAT', 'SUMMARY') AND send_ok = 1);
        DECLARE @changes int =
              (SELECT COUNT(*) FROM mon.IssueChange WHERE change_utc > ISNULL(@last_daily, '19000101') AND change_type <> 'EXPIRED')
            + (SELECT COUNT(*) FROM mon.CheckChangeLog WHERE changed_utc > ISNULL(@last_daily, '19000101'));
        DECLARE @open int = (SELECT COUNT(*) FROM mon.Issue WHERE is_active = 1 AND is_muted = 0);
        DECLARE @hb bit = CASE WHEN @iso_wd = ISNULL(mon.fn_SettingInt('heartbeat_weekday'), 1) THEN 1 ELSE 0 END;

        IF @changes = 0 AND @last_daily IS NOT NULL AND @hb = 0
        BEGIN
            INSERT mon.Notification(notification_type, created_utc, report_date_local, change_count)
            VALUES ('DIGEST_SKIPPED', @now, CONVERT(date, @local_now), 0);      /* nothing changed: no email */
            RETURN;
        END;

        IF @open = 0
            EXEC mon.usp_SendSummary;                       /* everything good: brief */
        ELSE
            EXEC mon.usp_SendDailyDigest @Force = 1;        /* something open: full report */
        RETURN;
    END;

    /* FULL REPORT */
    IF NULLIF(LTRIM(@full_hours), N'') IS NULL
    BEGIN
        EXEC mon.usp_SendDailyDigest;                 /* legacy: once a day at report_hour_local, change-only */
    END
    ELSE IF mon.fn_InIntList(@full_hours, @hour) = 1
        AND mon.fn_InIntList(ISNULL(mon.fn_Setting('full_report_weekdays'), N'1,2,3,4,5,6,7'), @iso_wd) = 1
        AND NOT EXISTS (SELECT 1 FROM mon.Notification
                        WHERE notification_type IN ('DIGEST', 'HEARTBEAT', 'DIGEST_SKIPPED')
                          AND created_utc >= DATEADD(MINUTE, -50, @now))
    BEGIN
        SET @full_due = 1;
        IF ISNULL(mon.fn_SettingInt('full_report_change_only'), 0) = 1
            EXEC mon.usp_SendDailyDigest @Scheduled = 1;    /* skipped (DIGEST_SKIPPED) when nothing changed */
        ELSE
            EXEC mon.usp_SendDailyDigest @Force = 1;
        IF EXISTS (SELECT 1 FROM mon.Notification WHERE notification_type IN ('DIGEST', 'HEARTBEAT')
                   AND send_ok = 1 AND created_utc >= DATEADD(MINUTE, -50, @now))
            SET @full_sent = 1;
    END;

    /* SUMMARY */
    IF mon.fn_InIntList(mon.fn_Setting('summary_email_hours_local'), @hour) = 1
       AND mon.fn_InIntList(ISNULL(mon.fn_Setting('summary_email_weekdays'), N'1,2,3,4,5,6,7'), @iso_wd) = 1
       AND NOT (@full_sent = 1 AND ISNULL(mon.fn_SettingInt('summary_skip_when_full'), 1) = 1)
       AND NOT EXISTS (SELECT 1 FROM mon.Notification
                       WHERE notification_type = 'SUMMARY' AND send_ok = 1 AND created_utc >= DATEADD(MINUTE, -50, @now))
        EXEC mon.usp_SendSummary;
END;
GO

/*
   How much data does the monitor keep, and for how long?
     EXEC OPS.mon.usp_ShowDataRetention;
*/
CREATE OR ALTER PROCEDURE mon.usp_ShowDataRetention
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @days int = ISNULL(mon.fn_SettingInt('history_retention_days'), 90);
    SELECT t.name AS [Table],
           r.area AS [Area],
           CASE WHEN r.setting_name IS NULL THEN N'kept (configuration / current state)'
                ELSE CONCAT(COALESCE(TRY_CONVERT(int, NULLIF(s.setting_value, N'')),
                                     CASE r.setting_name WHEN 'retention_audit_days' THEN 4 * @days
                                                         WHEN 'blocking_sample_retention_days' THEN 30
                                                         WHEN 'retention_tempdb_days' THEN 30
                                                         WHEN 'retention_tempdb_daily_days' THEN 400 ELSE @days END), N' days (', r.setting_name,
                            CASE WHEN NULLIF(s.setting_value, N'') IS NULL AND r.setting_name NOT IN ('history_retention_days', 'blocking_sample_retention_days', 'retention_tempdb_days', 'retention_tempdb_daily_days')
                                 THEN N' = default' ELSE N'' END, N')') END AS [Retention],
           SUM(CASE WHEN p.index_id IN (0, 1) THEN p.row_count ELSE 0 END) AS [Rows],
           CONVERT(decimal(19,1), SUM(p.reserved_page_count) * 8 / 1024.0) AS [Reserved MB]
    FROM sys.tables AS t
    JOIN sys.dm_db_partition_stats AS p ON p.object_id = t.object_id
    LEFT JOIN (VALUES
        (N'PerfSample', 'retention_perf_days', N'performance'), (N'CpuSample', 'retention_perf_days', N'performance'),
        (N'StorageSample', 'retention_perf_days', N'performance'), (N'WaitStatsSnapshot', 'retention_perf_days', N'performance'),
        (N'FileStatsSnapshot', 'retention_perf_days', N'performance'),
        (N'TempdbSample', 'retention_tempdb_days', N'tempdb'), (N'TempdbFileSample', 'retention_tempdb_days', N'tempdb'),
        (N'TempdbVersionStoreDb', 'retention_tempdb_days', N'tempdb'), (N'TempdbVersionGenerator', 'retention_tempdb_days', N'tempdb'),
        (N'TempdbTopConsumer', 'retention_tempdb_days', N'tempdb'), (N'TempdbGrowthEvent', 'retention_tempdb_daily_days', N'tempdb'),
        (N'TempdbDaily', 'retention_tempdb_daily_days', N'tempdb'),
        (N'TlogBackup', 'retention_backup_days', N'backups'), (N'RdsTask', 'retention_backup_days', N'backups'),
        (N'OlaCommand', 'retention_backup_days', N'backups'), (N'BackupInventoryDaily', 'retention_backup_days', N'backups'),
        (N'Issue', 'retention_issue_days', N'issues (resolved only)'), (N'IssueChange', 'retention_issue_days', N'issues (resolved only)'),
        (N'Notification', 'retention_email_days', N'email log'), (N'EngineRun', 'retention_email_days', N'engine runs'),
        (N'CheckChangeLog', 'retention_audit_days', N'audit'),
        (N'BlockingSample', 'blocking_sample_retention_days', N'blocking'), (N'BlockingEpisode', 'history_retention_days', N'blocking'),
        (N'AgentJobRun', 'history_retention_days', N'agent'), (N'AgentFailure', 'history_retention_days', N'agent'),
        (N'Deadlock', 'history_retention_days', N'events'), (N'ErrorLogEvent', 'history_retention_days', N'events'),
        (N'LoginFailure', 'history_retention_days', N'events'), (N'IssueMute', 'history_retention_days', N'mutes (expired)')
    ) AS r(table_name, setting_name, area) ON r.table_name = t.name
    LEFT JOIN mon.Setting AS s ON s.setting_name = r.setting_name
    WHERE SCHEMA_NAME(t.schema_id) = N'mon'
    GROUP BY t.name, r.area, r.setting_name, s.setting_value
    ORDER BY [Reserved MB] DESC, t.name;
END;
GO
/* =============================================================================
   SECTION 12c  -  DAILY "tempdb check" EMAIL   [rev 5.10]
   Runs daily (tempdb_report_hours_local, default 08:00 local) for yesterday and mails ONLY when something
   needs attention (tempdb_report_mode = issues; 'always' = every day):
     tempdb nearly full, big version store, long transaction holding row versions, file growths,
     one session using a large share, slow tempdb disk, tempdb log filling.
   Every finding says what happened / why it matters / what to do; details only for those findings.
     EXEC OPS.mon.usp_SendTempdbReport @PreviewOnly = 1;                -- yesterday, html only
     EXEC OPS.mon.usp_SendTempdbReport @Date = '2026-10-20', @Force = 1; -- send even if healthy
   ============================================================================= */
USE [OPS];
GO

CREATE OR ALTER FUNCTION mon.fn_FmtMb(@mb decimal(19,2))
RETURNS nvarchar(30)
AS
BEGIN
    RETURN CASE WHEN @mb IS NULL THEN N'-'
                WHEN ABS(@mb) >= 1048576 THEN CONCAT(CONVERT(decimal(19,2), @mb / 1048576.0), N' TB')
                WHEN ABS(@mb) >= 1024 THEN CONCAT(CONVERT(decimal(19,2), @mb / 1024.0), N' GB')
                WHEN ABS(@mb) >= 10 THEN CONCAT(CONVERT(int, ROUND(@mb, 0)), N' MB')
                ELSE CONCAT(CONVERT(decimal(9,1), @mb), N' MB') END;
END;
GO

/* Relative change as a colored badge. @bad_up = 1: growth is bad (tempdb used, version store); 0 = neutral (blue). */
CREATE OR ALTER FUNCTION mon.fn_DeltaPill(@new decimal(19,2), @old decimal(19,2), @bad_up bit)
RETURNS nvarchar(max)
AS
BEGIN
    IF @new IS NULL OR @old IS NULL RETURN mon.fn_Pill(N'n/a', 'NA');
    IF @old = 0 AND @new = 0 RETURN mon.fn_Pill(N'0%', 'NA');
    IF @old = 0 RETURN mon.fn_Pill(N'new', CASE WHEN @bad_up = 1 THEN 'WARN' ELSE 'INFO' END);
    DECLARE @pct decimal(9,1) = (@new - @old) * 100.0 / @old;
    DECLARE @txt nvarchar(20) = CONCAT(CASE WHEN @pct > 0 THEN N'+' ELSE N'' END, CONVERT(int, ROUND(@pct, 0)), N'%');
    IF ABS(@pct) < 5 RETURN mon.fn_Pill(@txt, 'NA');
    IF @bad_up = 0 RETURN mon.fn_Pill(@txt, 'INFO');
    RETURN mon.fn_Pill(@txt, CASE WHEN @pct >= 50 THEN 'CRIT' WHEN @pct >= 20 THEN 'WARN' WHEN @pct <= -20 THEN 'OK' ELSE 'NA' END);
END;
GO

/* Horizontal bar (0-100 %) that renders in Outlook: a two-cell table. */
CREATE OR ALTER FUNCTION mon.fn_Bar(@pct int, @color varchar(7), @label nvarchar(40))
RETURNS nvarchar(max)
AS
BEGIN
    IF @pct IS NULL SET @pct = 0;
    IF @pct < 0 SET @pct = 0;
    IF @pct > 100 SET @pct = 100;
    DECLARE @w int = CASE WHEN @pct = 0 THEN 1 ELSE @pct END;
    RETURN CONCAT(CONVERT(nvarchar(max), N'<table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse"><tr>'),
                  N'<td width="', @w, N'%" bgcolor="', @color, N'" style="background:', @color, N';height:12px;line-height:12px;font-size:1px">&nbsp;</td>',
                  N'<td width="', 100 - @w, N'%" style="font-size:11px;padding-left:6px;white-space:nowrap;color:#374151">', mon.fn_HtmlEncode(@label), N'</td>',
                  N'</tr></table>');
END;
GO

CREATE OR ALTER PROCEDURE mon.usp_SendTempdbReport
    @Date        date = NULL,          /* local day to report; default yesterday */
    @PreviewOnly bit  = 0,
    @Force       bit  = 0              /* 1 = send even when nothing needs attention */
AS
BEGIN
    /* [5.10] "tempdb check": one short mail, only when yesterday had something that needs attention
       (tempdb_report_mode = issues). Each finding says what happened, why it matters and what to do;
       details are shown only for the findings that need them. No baselines, no before/after RCSI. */
    SET NOCOUNT ON;
    SET XACT_ABORT OFF;

    DECLARE @now datetime2(0) = SYSUTCDATETIME(), @started datetime2(3) = SYSUTCDATETIME();
    DECLARE @profile sysname = mon.fn_Setting('mail_profile'),
            @recipients nvarchar(4000) = COALESCE(NULLIF(mon.fn_Setting('tempdb_report_recipients'), N''), mon.fn_Setting('report_recipients')),
            @server nvarchar(128) = ISNULL(mon.fn_Setting('server_label'), @@SERVERNAME),
            @tz nvarchar(100) = ISNULL(mon.fn_Setting('display_time_zone'), N'Eastern Standard Time'),
            @tzl nvarchar(20) = ISNULL(mon.fn_Setting('display_time_zone_label'), N'ET'),
            @mode nvarchar(20) = LOWER(ISNULL(NULLIF(LTRIM(RTRIM(mon.fn_Setting('tempdb_report_mode'))), N''), N'issues')),
            @used_warn int = ISNULL(mon.fn_SettingInt('tempdb_used_warn_pct'), 80),
            @vs_warn int = ISNULL(mon.fn_SettingInt('tempdb_vs_warn_pct'), 50),
            @vs_crit int = ISNULL(mon.fn_SettingInt('tempdb_vs_crit_pct'), 75),
            @tr_warn int = ISNULL(mon.fn_SettingInt('vs_tran_warn_minutes'), 30),
            @tr_crit int = ISNULL(mon.fn_SettingInt('vs_tran_crit_minutes'), 120),
            @lat_warn int = ISNULL(mon.fn_SettingInt('tempdb_latency_warn_ms'), 20),
            @sess_warn int = ISNULL(mon.fn_SettingInt('tempdb_session_warn_pct'), 50),
            @log_warn int = ISNULL(mon.fn_SettingInt('log_used_warn_pct'), 80);
    DECLARE @local_now datetime2(0) = mon.fn_UtcToLocal(@now, @tz);
    IF @Date IS NULL SET @Date = DATEADD(DAY, -1, CONVERT(date, @local_now));

    IF @Force = 0 AND @PreviewOnly = 0 AND ISNULL(mon.fn_SettingInt('tempdb_report_enabled'), 1) = 0 RETURN;

    DECLARE @d0 datetime2(0) = CONVERT(datetime2(0), (CONVERT(datetime2(0), @Date) AT TIME ZONE @tz) AT TIME ZONE 'UTC'),
            @d1 datetime2(0) = CONVERT(datetime2(0), (CONVERT(datetime2(0), DATEADD(DAY, 1, @Date)) AT TIME ZONE @tz) AT TIME ZONE 'UTC');

    BEGIN TRY EXEC mon.usp_SnapshotTempdbDaily; END TRY BEGIN CATCH END CATCH;
    IF NOT EXISTS (SELECT 1 FROM mon.TempdbDaily WHERE report_date = @Date)
       AND EXISTS (SELECT 1 FROM mon.TempdbSample WHERE sample_utc >= @d0 AND sample_utc < @d1)
    BEGIN
        BEGIN TRY EXEC mon.usp_SnapshotTempdbDaily @Date = @Date; END TRY BEGIN CATCH END CATCH;
    END;

    DECLARE @samples int, @size decimal(19,2), @used decimal(19,2), @vs decimal(19,2), @tran int, @growth int,
            @top decimal(19,2), @log decimal(9,2), @rd_ms decimal(9,2), @wr_ms decimal(9,2);
    SELECT @samples = samples, @size = size_max_mb, @used = used_max_mb, @vs = vs_max_mb, @tran = vs_tran_max_s,
           @growth = growth_events, @top = top_session_max_mb, @log = log_used_max_pct,
           @rd_ms = io_read_ms_avg, @wr_ms = io_write_ms_avg
    FROM mon.TempdbDaily WHERE report_date = @Date;

    IF ISNULL(@samples, 0) = 0
    BEGIN
        IF @PreviewOnly = 1
            SELECT CONCAT(N'[', @server, N'] tempdb check ', CONVERT(nvarchar(10), @Date, 120), N' | no samples') AS subject, N'' AS html_body, 0 AS body_kb;
        ELSE
            INSERT mon.Notification(notification_type, created_utc, report_date_local, change_count)
            VALUES ('TEMPDB_SKIPPED', @now, @Date, 0);
        RETURN;
    END;

    DECLARE @used_pct int = CONVERT(int, @used * 100.0 / NULLIF(@size, 0)),
            @vs_pct int   = CONVERT(int, @vs * 100.0 / NULLIF(@size, 0)),
            @top_pct int  = CONVERT(int, @top * 100.0 / NULLIF(@size, 0)),
            @lat decimal(9,1) = (SELECT MAX(x) FROM (VALUES (@rd_ms), (@wr_ms)) AS v(x)),
            @growth_mb decimal(19,2) = (SELECT SUM(growth_mb) FROM mon.TempdbGrowthEvent WHERE event_utc >= @d0 AND event_utc < @d1);

    /* longest versioning transaction of the day: who */
    DECLARE @tran_who nvarchar(400) = (
        SELECT TOP (1) CONCAT(N'session ', s.vs_longest_session_id, N' (', ISNULL(s.vs_longest_login, N'?'), N') in ', ISNULL(s.vs_longest_database, N'?'),
                              N', seen ', mon.fn_FmtLocal(s.sample_utc, @tz), N' ', @tzl)
        FROM mon.TempdbSample AS s WHERE s.sample_utc >= @d0 AND s.sample_utc < @d1 AND s.vs_longest_tran_s IS NOT NULL
        ORDER BY s.vs_longest_tran_s DESC);

    /* ---------------- findings ---------------- */
    CREATE TABLE #F (sort int PRIMARY KEY, code varchar(10), lvl varchar(4), short nvarchar(200), what nvarchar(1000), why nvarchar(1000), todo nvarchar(1000));

    IF @used_pct >= @used_warn
        INSERT #F VALUES (10, 'FULL', CASE WHEN @used_pct >= 95 THEN 'CRIT' ELSE 'WARN' END,
            CONCAT(N'tempdb ', @used_pct, N'% full'),
            CONCAT(N'tempdb was nearly full: at the peak ', mon.fn_FmtMb(@used), N' of ', mon.fn_FmtMb(@size), N' were in use (', @used_pct, N'%).'),
            N'When tempdb is full, queries that sort, hash, use #temp tables or row versions fail (error 1105 / 3958 / 9002).',
            N'See "Who used tempdb" below and tune the top statement (missing index, huge sort or hash, big #temp table), or give tempdb more space.');

    IF @vs_pct >= @vs_warn
        INSERT #F VALUES (20, 'VS', CASE WHEN @vs_pct >= @vs_crit THEN 'CRIT' ELSE 'WARN' END,
            CONCAT(N'row versions ', @vs_pct, N'% of tempdb'),
            CONCAT(N'Row versions (RCSI / snapshot isolation) took ', mon.fn_FmtMb(@vs), N' = ', @vs_pct, N'% of tempdb at the peak.'),
            N'With RCSI every UPDATE / DELETE keeps the old row in tempdb until the OLDEST open transaction ends. They are cleaned up automatically - unless a transaction stays open.',
            N'Check the longest transaction (next line) and the tables that produce the versions (below).');

    IF @tran >= @tr_warn * 60
        INSERT #F VALUES (30, 'TRAN', CASE WHEN @tran >= @tr_crit * 60 THEN 'CRIT' ELSE 'WARN' END,
            CONCAT(N'transaction open ', mon.fn_Duration(@tran)),
            CONCAT(N'A transaction stayed open for ', mon.fn_Duration(@tran), N' while row versioning was on', CASE WHEN @tran_who IS NOT NULL THEN CONCAT(N': ', @tran_who) END, N'.'),
            N'While it is open, no row version newer than its start can be removed, so tempdb keeps growing behind it.',
            N'Ask the application owner to commit sooner. "implicit_transaction" from a JDBC / ODBC driver usually means autocommit is off and the code never commits. The real-time "Open transaction" alert names the session.');

    IF @growth >= 1
        INSERT #F VALUES (40, 'GROWTH', 'WARN',
            CONCAT(N'tempdb grew ', @growth, N'x'),
            CONCAT(N'tempdb files had to grow ', @growth, N' time(s)', CASE WHEN @growth_mb > 0 THEN CONCAT(N' (+', mon.fn_FmtMb(@growth_mb), N')') END, N'.'),
            N'Growth means the pre-sized space ran out. Each growth pauses the queries that need space, and the extra size is lost at the next restart / failover.',
            N'Pre-size the tempdb files to at least the peak shown below, or reduce what filled it.');

    IF @top_pct >= @sess_warn
        INSERT #F VALUES (50, 'SESSION', 'WARN',
            CONCAT(N'one session used ', mon.fn_FmtMb(@top)),
            CONCAT(N'One session alone used ', mon.fn_FmtMb(@top), N' (', @top_pct, N'% of tempdb).'),
            N'A single big sort / hash spill or #temp table can fill tempdb for everybody.',
            N'The statement is listed under "Who used tempdb" below.');

    IF @lat >= @lat_warn
        INSERT #F VALUES (60, 'LATENCY', 'WARN',
            CONCAT(N'tempdb disk ', CONVERT(int, @lat), N' ms'),
            CONCAT(N'tempdb storage was slow: average read ', ISNULL(CONVERT(nvarchar(20), @rd_ms), N'-'), N' ms, write ', ISNULL(CONVERT(nvarchar(20), @wr_ms), N'-'), N' ms per I/O (healthy: under ', @lat_warn, N' ms).'),
            N'Everything that spills to tempdb (sorts, hashes, #temp tables, row versions) runs at disk speed.',
            N'Check RDS CloudWatch Read/WriteLatency, DiskQueueDepth and the volume IOPS / throughput limit; on instance classes with local NVMe storage tempdb can live there.');

    IF @log >= @log_warn
        INSERT #F VALUES (70, 'LOG', 'WARN',
            CONCAT(N'tempdb log ', CONVERT(int, @log), N'% full'),
            CONCAT(N'The tempdb transaction log was ', CONVERT(int, @log), N'% full at the peak.'),
            N'A long transaction that uses #temp tables keeps the tempdb log from being reused; when it is full tempdb work fails (9002).',
            N'Look for the long transaction above / in the open transaction alerts.');

    DECLARE @n int = (SELECT COUNT(*) FROM #F);
    IF @n = 0 AND @mode <> N'always' AND @Force = 0 AND @PreviewOnly = 0
    BEGIN
        INSERT mon.Notification(notification_type, created_utc, report_date_local, change_count)
        VALUES ('TEMPDB_SKIPPED', @now, @Date, 0);              /* healthy day: no mail */
        RETURN;
    END;

    DECLARE @level varchar(4) = CASE WHEN EXISTS (SELECT 1 FROM #F WHERE lvl = 'CRIT') THEN 'CRIT' WHEN @n > 0 THEN 'WARN' ELSE 'OK' END;
    DECLARE @color varchar(7) = CASE @level WHEN 'CRIT' THEN '#DC2626' WHEN 'WARN' THEN '#D97706' ELSE '#15803D' END;

    /* 1. what needs attention */
    /* [5.11.1] FOR XML PATH, not "SELECT @v = @v + ... ORDER BY <expression>": that form may keep only ONE row */
    DECLARE @f_rows nvarchar(max) = ISNULL((
        SELECT CONCAT(N'<tr>',
            mon.fn_Td(mon.fn_Pill(CASE f.lvl WHEN 'CRIT' THEN N'CRITICAL' ELSE N'WARNING' END, f.lvl), f.lvl),
            mon.fn_Td(CONCAT(N'<b>', mon.fn_HtmlEncode(f.what), N'</b>'), NULL),
            mon.fn_Td(mon.fn_HtmlEncode(f.why), NULL),
            mon.fn_Td(mon.fn_HtmlEncode(f.todo), NULL),
            N'</tr>')
        FROM #F AS f ORDER BY CASE f.lvl WHEN 'CRIT' THEN 0 ELSE 1 END, f.sort
        FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), N'');
    IF @f_rows = N'' SET @f_rows = mon.fn_EmptyRow(4, N'Nothing needs attention - tempdb was healthy all day.');

    /* 2. the day at a glance: peak value vs limit */
    DECLARE @g_rows nvarchar(max) = N'';
    SELECT @g_rows = @g_rows + CONCAT(N'<tr>',
        mon.fn_Td(mon.fn_HtmlEncode(g.metric), NULL),
        mon.fn_Td(mon.fn_Nw(CONCAT(N'<b>', g.val, N'</b>')), f.lvl),
        mon.fn_Td(mon.fn_Small(mon.fn_HtmlEncode(g.lim)), NULL),
        mon.fn_Td(mon.fn_Pill(CASE f.lvl WHEN 'CRIT' THEN N'CRITICAL' WHEN 'WARN' THEN N'CHECK' ELSE N'OK' END, ISNULL(f.lvl, 'OK')), NULL),
        N'</tr>')
    FROM (VALUES
        (1, 'FULL',    N'tempdb used (peak)', CONCAT(mon.fn_FmtMb(@used), N' of ', mon.fn_FmtMb(@size), N' (', ISNULL(@used_pct, 0), N'%)'), CONCAT(N'warn at ', @used_warn, N'%')),
        (2, 'VS',      N'Row versions (peak)', CONCAT(mon.fn_FmtMb(@vs), N' (', ISNULL(@vs_pct, 0), N'% of tempdb)'), CONCAT(N'warn at ', @vs_warn, N'%')),
        (3, 'TRAN',    N'Longest open transaction with row versioning', ISNULL(mon.fn_Duration(@tran), N'-'), CONCAT(N'warn at ', @tr_warn, N' min')),
        (4, 'SESSION', N'Biggest single session', CONCAT(mon.fn_FmtMb(@top), N' (', ISNULL(@top_pct, 0), N'%)'), CONCAT(N'warn at ', @sess_warn, N'% of tempdb')),
        (5, 'GROWTH',  N'tempdb file growths', CONVERT(nvarchar(20), ISNULL(@growth, 0)), N'should be 0 (pre-sized)'),
        (6, 'LATENCY', N'tempdb disk latency (avg read / write)', CONCAT(ISNULL(CONVERT(nvarchar(20), @rd_ms), N'-'), N' / ', ISNULL(CONVERT(nvarchar(20), @wr_ms), N'-'), N' ms'), CONCAT(N'warn at ', @lat_warn, N' ms')),
        (7, 'LOG',     N'tempdb log used (peak)', CONCAT(ISNULL(CONVERT(nvarchar(20), CONVERT(int, @log)), N'-'), N'%'), CONCAT(N'warn at ', @log_warn, N'%'))
    ) AS g(sort, code, metric, val, lim)
    LEFT JOIN #F AS f ON f.code = g.code
    ORDER BY g.sort;

    DECLARE @body nvarchar(max) = CONCAT(
        mon.fn_Section(N'What needs attention', N'Each line: what happened, why it matters, what to do.',
                       N'Level|What happened|Why it matters|What to do', @f_rows),
        mon.fn_Section(CONCAT(N'The day at a glance - ', CONVERT(nvarchar(10), @Date, 120)),
                       CONCAT(N'Peak values of the day (', @samples, N' samples every ', ISNULL(mon.fn_SettingInt('collect_interval_minutes'), 5), N' min).'),
                       N'What|Peak|Limit|Status', @g_rows));

    /* 3. details - only for the findings that need them */
    IF EXISTS (SELECT 1 FROM #F WHERE code IN ('VS', 'TRAN'))
    BEGIN
        DECLARE @vsdb_rows nvarchar(max) = N'';
        SELECT TOP (10) @vsdb_rows = @vsdb_rows + CONCAT(N'<tr>',
            mon.fn_Td(mon.fn_HtmlEncode(v.database_name), NULL),
            mon.fn_Td(mon.fn_Nw(CONCAT(N'<b>', mon.fn_FmtMb(v.vs_max), N'</b>')), NULL),
            mon.fn_Td(mon.fn_Nw(mon.fn_Duration(v.tran_max)), CASE WHEN v.tran_max >= @tr_crit * 60 THEN 'CRIT' WHEN v.tran_max >= @tr_warn * 60 THEN 'WARN' END),
            N'</tr>')
        FROM (SELECT database_name, MAX(reserved_mb) AS vs_max, MAX(longest_tran_s) AS tran_max
              FROM mon.TempdbVersionStoreDb WHERE sample_utc >= @d0 AND sample_utc < @d1 GROUP BY database_name) AS v
        WHERE v.vs_max > 0 OR v.tran_max > 0
        ORDER BY v.vs_max DESC;
        IF @vsdb_rows = N'' SET @vsdb_rows = mon.fn_EmptyRow(3, N'No per-database data for this day.');

        DECLARE @gen_rows nvarchar(max) = N'';
        SELECT TOP (10) @gen_rows = @gen_rows + CONCAT(N'<tr>',
            mon.fn_Td(mon.fn_HtmlEncode(g.database_name), NULL),
            mon.fn_Td(CONCAT(N'<code>', mon.fn_HtmlEncode(g.object_name), N'</code>'), NULL),
            mon.fn_Td(mon.fn_Nw(CONCAT(N'<b>', mon.fn_FmtMb(g.mx), N'</b>')), NULL),
            N'</tr>')
        FROM (SELECT database_name, object_name, MAX(version_mb) AS mx
              FROM mon.TempdbVersionGenerator WHERE sample_utc >= @d0 AND sample_utc < @d1
              GROUP BY database_name, object_name) AS g
        ORDER BY g.mx DESC;
        IF @gen_rows = N'' SET @gen_rows = mon.fn_EmptyRow(3, N'No table produced notable row versions on this day.');

        SET @body = CONCAT(@body,
            mon.fn_Section(N'Where the row versions came from', N'Per database: peak row versions and the longest open transaction.',
                           N'Database|Row versions (peak)|Longest transaction', @vsdb_rows),
            mon.fn_Section(N'Tables that changed the most rows', N'UPDATE / DELETE targets whose old rows filled the version store.',
                           N'Database|Table|Row versions (peak)', @gen_rows));
    END;

    IF EXISTS (SELECT 1 FROM #F WHERE code IN ('FULL', 'SESSION', 'GROWTH', 'LOG'))
    BEGIN
        DECLARE @top_rows nvarchar(max) = N'';
        SELECT TOP (10) @top_rows = @top_rows + CONCAT(N'<tr>',
            mon.fn_Td(CONCAT(mon.fn_HtmlEncode(ISNULL(c.login_name, N'?')), N'<br>', mon.fn_Small(CONCAT(mon.fn_HtmlEncode(ISNULL(c.host_name, N'')), N' &middot; ', mon.fn_HtmlEncode(LEFT(ISNULL(c.program_name, N''), 60))))), NULL),
            mon.fn_Td(mon.fn_HtmlEncode(ISNULL(c.database_name, N'')), NULL),
            mon.fn_Td(mon.fn_Nw(CONCAT(N'<b>', mon.fn_FmtMb(c.mx), N'</b>')), NULL),
            mon.fn_Td(mon.fn_Nw(mon.fn_FmtLocal(c.at_utc, @tz)), NULL),
            mon.fn_Td(CASE WHEN c.sql_text IS NULL THEN mon.fn_Small(N'(no statement captured)') ELSE CONCAT(N'<code>', mon.fn_OneLine(c.sql_text, 220), N'</code>') END, NULL),
            N'</tr>')
        FROM (SELECT login_name, host_name, program_name, database_name, query_hash,
                     MAX(total_mb) AS mx, MAX(sample_utc) AS at_utc, MAX(sql_text) AS sql_text
              FROM mon.TempdbTopConsumer WHERE sample_utc >= @d0 AND sample_utc < @d1
              GROUP BY login_name, host_name, program_name, database_name, query_hash) AS c
        ORDER BY c.mx DESC;
        IF @top_rows = N'' SET @top_rows = mon.fn_EmptyRow(5, N'No single session held a large amount of tempdb.');
        SET @body = CONCAT(@body,
            mon.fn_Section(N'Who used tempdb', N'Biggest tempdb users of the day (sorts, hashes, #temp tables), grouped by login / program / statement.',
                           N'Login / host / program|Database|tempdb (peak)|Last seen|Statement', @top_rows));
    END;

    IF EXISTS (SELECT 1 FROM #F WHERE code = 'GROWTH')
    BEGIN
        DECLARE @file_rows nvarchar(max) = N'', @last_sample datetime2(0) = (SELECT MAX(sample_utc) FROM mon.TempdbFileSample WHERE sample_utc < @d1);
        SELECT @file_rows = @file_rows + CONCAT(N'<tr>',
            mon.fn_Td(mon.fn_HtmlEncode(f.logical_name), NULL),
            mon.fn_Td(mon.fn_Nw(mon.fn_FmtMb(f.size_mb)), NULL),
            mon.fn_Td(mon.fn_HtmlEncode(f.growth_desc), NULL),
            mon.fn_Td(CASE WHEN g.n IS NULL THEN N'0' ELSE CONCAT(N'<b>', g.n, N'</b> (+', mon.fn_FmtMb(g.mb), N')') END, CASE WHEN g.n > 0 THEN 'WARN' END),
            N'</tr>')
        FROM mon.TempdbFileSample AS f
        LEFT JOIN (SELECT file_name, COUNT(*) AS n, SUM(growth_mb) AS mb FROM mon.TempdbGrowthEvent WHERE event_utc >= @d0 AND event_utc < @d1 GROUP BY file_name) AS g
               ON g.file_name = f.logical_name
        WHERE f.sample_utc = @last_sample
        ORDER BY f.type_desc DESC, f.file_id;
        IF @file_rows = N'' SET @file_rows = mon.fn_EmptyRow(4, N'No file sample for this day.');
        SET @body = CONCAT(@body,
            mon.fn_Section(N'tempdb files', N'Size now and growths on the reported day. Pre-size all data files equally to at least the peak above.',
                           N'File|Size|Growth setting|Growths', @file_rows));
    END;

    DECLARE @short nvarchar(400) = ISNULL(STUFF((
        SELECT N'; ' + f.short
        FROM #F AS f ORDER BY CASE f.lvl WHEN 'CRIT' THEN 0 ELSE 1 END, f.sort
        FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), 1, 2, N''), N'');
    DECLARE @subject nvarchar(255) = LEFT(CONCAT(N'[', @server, N'] tempdb ', CONVERT(nvarchar(10), @Date, 120), N': ',
        CASE WHEN @n = 0 THEN N'OK' ELSE @short END), 255);

    DECLARE @footer nvarchar(max) = CONCAT(
        N'<b>tempdb check</b> runs daily at ', ISNULL(NULLIF(mon.fn_Setting('tempdb_report_hours_local'), N''), N'8'), N':00 ', @tzl,
        CASE WHEN @mode = N'always' THEN N' and mails every day (tempdb_report_mode = always).'
             ELSE N' and mails only when something needs attention (tempdb_report_mode = issues; set it to ''always'' for a daily mail).' END,
        N' Limits: tempdb_used_warn_pct, tempdb_vs_warn_pct, vs_tran_warn_minutes, tempdb_session_warn_pct, tempdb_latency_warn_ms. ',
        N'Live problems (tempdb full, version store, autogrowth bursts) still come at once through the normal alert mail.<br>',
        N'SSMS details: <code>EXEC OPS.mon.usp_ShowTempdb;</code> &middot; re-send: <code>EXEC OPS.mon.usp_SendTempdbReport @Date = ''', CONVERT(nvarchar(10), @Date, 120), N''', @Force = 1;</code>');

    DECLARE @html nvarchar(max) = mon.fn_EmailShell(@color, CONCAT(@server, N' - tempdb check'),
        CASE WHEN @n = 0 THEN N'tempdb was healthy' WHEN @n = 1 THEN N'1 thing needs attention' ELSE CONCAT(@n, N' things need attention') END,
        CONCAT(N'Day ', CONVERT(nvarchar(10), @Date, 120), N' &middot; generated ', CONVERT(nvarchar(16), @local_now, 120), N' ', @tzl),
        @body, @footer);

    IF @PreviewOnly = 1
    BEGIN
        SELECT @subject AS subject, @html AS html_body, DATALENGTH(@html) / 2048 AS body_kb;
        RETURN;
    END;

    DECLARE @mailitem_id int;
    BEGIN TRY
        EXEC msdb.dbo.sp_send_dbmail
             @profile_name = @profile, @recipients = @recipients,
             @subject = @subject, @body = @html, @body_format = 'HTML',
             @importance = 'Normal', @mailitem_id = @mailitem_id OUTPUT;
        INSERT mon.Notification(notification_type, created_utc, report_date_local, subject, recipients, mailitem_id, send_ok, body_kb)
        VALUES ('TEMPDB_REPORT', @now, @Date, @subject, @recipients, @mailitem_id, 1, DATALENGTH(@html) / 2048);
        EXEC mon.usp_SetComponentStatus 'TEMPDB_MAIL', 1, @started;
    END TRY
    BEGIN CATCH
        DECLARE @em nvarchar(2000) = ERROR_MESSAGE(), @en int = ERROR_NUMBER();
        INSERT mon.Notification(notification_type, created_utc, report_date_local, subject, recipients, send_ok, error_message)
        VALUES ('TEMPDB_REPORT', @now, @Date, @subject, @recipients, 0, @em);
        EXEC mon.usp_SetComponentStatus 'TEMPDB_MAIL', 0, @started, @en, @em;
    END CATCH;
END;
GO

/* Scheduler: called by the hourly job (MON - Digest & Watchdog, :02). */
CREATE OR ALTER PROCEDURE mon.usp_RunTempdbReport
AS
BEGIN
    SET NOCOUNT ON;
    BEGIN TRY EXEC mon.usp_SnapshotTempdbDaily; END TRY BEGIN CATCH END CATCH;

    IF ISNULL(mon.fn_SettingInt('tempdb_report_enabled'), 1) = 0 RETURN;
    DECLARE @now datetime2(0) = SYSUTCDATETIME(),
            @tz nvarchar(100) = ISNULL(mon.fn_Setting('display_time_zone'), N'Eastern Standard Time');
    DECLARE @local_now datetime2(0) = mon.fn_UtcToLocal(@now, @tz);
    DECLARE @hour int = DATEPART(HOUR, @local_now),
            @iso_wd int = (DATEPART(WEEKDAY, @local_now) + @@DATEFIRST - 2) % 7 + 1,
            @yday date = DATEADD(DAY, -1, CONVERT(date, @local_now));

    IF mon.fn_InIntList(ISNULL(NULLIF(LTRIM(mon.fn_Setting('tempdb_report_hours_local')), N''), N'8'), @hour) = 0 RETURN;
    IF mon.fn_InIntList(ISNULL(mon.fn_Setting('tempdb_report_weekdays'), N'1,2,3,4,5,6,7'), @iso_wd) = 0 RETURN;
    IF EXISTS (SELECT 1 FROM mon.Notification
               WHERE notification_type IN ('TEMPDB_REPORT', 'TEMPDB_SKIPPED') AND report_date_local = @yday
                 AND (send_ok = 1 OR notification_type = 'TEMPDB_SKIPPED')) RETURN;   /* once per day */

    EXEC mon.usp_SendTempdbReport @Date = @yday;
END;
GO

/* Serialize alert sending (engine and watchdog run in different sessions). */
CREATE OR ALTER PROCEDURE mon.usp_SendAlerts
    @PreviewOnly bit = 0
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @lock int;
    EXEC @lock = sys.sp_getapplock @Resource = N'mon_SendAlerts', @LockMode = 'Exclusive',
                                   @LockOwner = 'Session', @LockTimeout = 60000;
    IF @lock < 0 RETURN;
    BEGIN TRY
        EXEC mon.usp_SendAlertsCore @PreviewOnly = @PreviewOnly;
    END TRY
    BEGIN CATCH
        /* core logs its own failures */
    END CATCH;
    EXEC sys.sp_releaseapplock @Resource = N'mon_SendAlerts', @LockOwner = 'Session';
END;
GO

/* =============================================================================
   SECTION 12  -  ENGINE LOOP, HOURLY RUNNER, PURGE, OPERATOR PROCEDURES
   ============================================================================= */

/*
   One Agent execution loops for engine_loop_minutes (default 55):
     every sample_interval_seconds  -> blocking sampler (+ fast BLOCKING evaluation/alert when needed)
     every collect_interval_minutes -> all collectors, full evaluation, change-only alert mail
   The job is scheduled every minute; SQL Agent does not start a job that is already
   running, so a crashed loop is restarted within ~1 minute and msdb job history
   receives ~24 rows per day instead of 1,440.
*/
CREATE OR ALTER PROCEDURE mon.usp_EngineLoop
    @MaxMinutes int = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT OFF;
    SET DEADLOCK_PRIORITY LOW;

    DECLARE @loop_min int  = ISNULL(@MaxMinutes, ISNULL(mon.fn_SettingInt('engine_loop_minutes'), 55)),
            @sample_s int  = ISNULL(mon.fn_SettingInt('sample_interval_seconds'), 30),
            @collect_m int = ISNULL(mon.fn_SettingInt('collect_interval_minutes'), 5),
            @elog_m int    = ISNULL(mon.fn_SettingInt('errorlog_interval_minutes'), 15);
    IF @sample_s < 10 SET @sample_s = 10;
    IF @sample_s > 300 SET @sample_s = 300;

    DECLARE @run_id bigint, @end_utc datetime2(3) = DATEADD(MINUTE, @loop_min, SYSUTCDATETIME()),
            @next_full datetime2(3) = '19000101', @next_elog datetime2(3) = '19000101',
            @iter int = 0, @cycles int = 0, @reason nvarchar(400) = N'loop window elapsed',
            @open int, @iter_start datetime2(3), @cycle_start datetime2(3), @read_elog bit,
            @sleep_ms int, @delay char(8);

    INSERT mon.EngineRun(started_utc, last_heartbeat_utc) VALUES (SYSUTCDATETIME(), SYSUTCDATETIME());
    SET @run_id = SCOPE_IDENTITY();

    WHILE SYSUTCDATETIME() < @end_utc
    BEGIN
        IF ISNULL(mon.fn_SettingInt('engine_enabled'), 1) = 0
        BEGIN
            SET @reason = N'engine_enabled = 0';
            BREAK;
        END;

        SET @iter += 1;
        SET @iter_start = SYSUTCDATETIME();
        SET @open = NULL;

        /* ---- every sample: blocking ---- */
        BEGIN TRY
            EXEC mon.usp_CaptureBlocking @OpenEpisodes = @open OUTPUT;
        END TRY
        BEGIN CATCH
            SET @open = NULL;
        END CATCH;

        IF SYSUTCDATETIME() >= @next_full
        BEGIN
            /* ---- every collect interval: full cycle ---- */
            SET @cycle_start = SYSUTCDATETIME();
            BEGIN TRY
                EXEC mon.usp_SyncPolicies;
                EXEC mon.usp_CollectDatabaseState;
                EXEC mon.usp_CollectBackups;
                EXEC mon.usp_CollectAgent;
                IF ISNULL(mon.fn_SettingInt('ola_enabled'), 0) = 1     /* [5.9] Ola monitoring is opt-in */
                    EXEC mon.usp_CollectOlaCommandLog;
                ELSE
                    DELETE mon.ComponentStatus WHERE component_name IN ('OLA_COMMANDLOG', 'OLA_DISCOVERY');
                SET @read_elog = CASE WHEN SYSUTCDATETIME() >= @next_elog THEN 1 ELSE 0 END;
                EXEC mon.usp_CollectEvents @ReadErrorLog = @read_elog;
                IF @read_elog = 1 SET @next_elog = DATEADD(MINUTE, @elog_m, SYSUTCDATETIME());
                EXEC mon.usp_CollectPerf;
                EXEC mon.usp_CollectTempdb;          /* [5.8] tempdb / version store / RCSI */
                EXEC mon.usp_CollectDdlEvents;       /* [5.12] DDL change tracking (logs its own errors) */
                EXEC mon.usp_EvaluateIssues @Scope = 'ALL';
                EXEC mon.usp_SendAlerts;
                EXEC mon.usp_SetComponentStatus 'ENGINE_CYCLE', 1, @cycle_start;
                SET @cycles += 1;
            END TRY
            BEGIN CATCH
                DECLARE @en int = ERROR_NUMBER(), @em nvarchar(2000) = ERROR_MESSAGE();
                EXEC mon.usp_SetComponentStatus 'ENGINE_CYCLE', 0, @cycle_start, @en, @em;
            END CATCH;
            SET @next_full = DATEADD(MINUTE, @collect_m, @cycle_start);
        END
        ELSE IF @open > 0 OR EXISTS (SELECT 1 FROM mon.Issue WHERE is_active = 1 AND category = 'BLOCKING')
        BEGIN
            /* ---- fast path: blocking may have crossed (or left) the threshold ---- */
            BEGIN TRY
                EXEC mon.usp_EvaluateIssues @Scope = 'BLOCKING';
                EXEC mon.usp_SendAlerts;
            END TRY
            BEGIN CATCH
                /* logged by the procedures */
            END CATCH;
        END;

        IF @@TRANCOUNT > 0 ROLLBACK;   /* defensive: nothing here opens transactions */

        UPDATE mon.EngineRun
           SET last_heartbeat_utc = SYSUTCDATETIME(), iterations = @iter, full_cycles = @cycles
         WHERE engine_run_id = @run_id;

        /* Sleep the remainder of the sample interval. */
        SET @sleep_ms = @sample_s * 1000 - DATEDIFF(MILLISECOND, @iter_start, SYSUTCDATETIME());
        IF @sleep_ms < 1000 SET @sleep_ms = 1000;
        IF DATEADD(MILLISECOND, @sleep_ms, SYSUTCDATETIME()) > @end_utc
            SET @sleep_ms = CASE WHEN DATEDIFF(MILLISECOND, SYSUTCDATETIME(), @end_utc) > 0
                                 THEN DATEDIFF(MILLISECOND, SYSUTCDATETIME(), @end_utc) ELSE 0 END;
        IF @sleep_ms > 0
        BEGIN
            SET @delay = CONVERT(char(8), DATEADD(SECOND, (@sleep_ms + 999) / 1000, CONVERT(time(0), '00:00:00')), 108);
            WAITFOR DELAY @delay;
        END;
    END;

    UPDATE mon.EngineRun
       SET ended_utc = SYSUTCDATETIME(), end_reason = @reason, iterations = @iter, full_cycles = @cycles
     WHERE engine_run_id = @run_id;
END;
GO

CREATE OR ALTER PROCEDURE mon.usp_Purge
AS
BEGIN
    SET NOCOUNT ON;
    SET DEADLOCK_PRIORITY LOW;
    SET LOCK_TIMEOUT 10000;

    DECLARE @days int = ISNULL(mon.fn_SettingInt('history_retention_days'), 90),
            @bdays int = ISNULL(mon.fn_SettingInt('blocking_sample_retention_days'), 30);
    /* [5.6] per-area retention; empty setting = history_retention_days */
    DECLARE @perf_days  int = ISNULL(TRY_CONVERT(int, NULLIF(mon.fn_Setting('retention_perf_days'), N'')), @days),
            @bk_days    int = ISNULL(TRY_CONVERT(int, NULLIF(mon.fn_Setting('retention_backup_days'), N'')), @days),
            @iss_days   int = ISNULL(TRY_CONVERT(int, NULLIF(mon.fn_Setting('retention_issue_days'), N'')), @days),
            @mail_days  int = ISNULL(TRY_CONVERT(int, NULLIF(mon.fn_Setting('retention_email_days'), N'')), @days),
            @audit_days int = ISNULL(TRY_CONVERT(int, NULLIF(mon.fn_Setting('retention_audit_days'), N'')), 4 * @days),
            @tdb_days   int = ISNULL(mon.fn_SettingInt('retention_tempdb_days'), 30),               /* [5.8] */
            @tdbd_days  int = ISNULL(mon.fn_SettingInt('retention_tempdb_daily_days'), 400);
    DECLARE @cut datetime2(0) = DATEADD(DAY, -@days, SYSUTCDATETIME()),
            @bcut datetime2(0) = DATEADD(DAY, -@bdays, SYSUTCDATETIME()),
            @pcut datetime2(0) = DATEADD(DAY, -@perf_days, SYSUTCDATETIME()),
            @kcut datetime2(0) = DATEADD(DAY, -@bk_days, SYSUTCDATETIME()),
            @icut datetime2(0) = DATEADD(DAY, -@iss_days, SYSUTCDATETIME()),
            @mcut datetime2(0) = DATEADD(DAY, -@mail_days, SYSUTCDATETIME()),
            @tcut datetime2(0) = DATEADD(DAY, -@tdb_days, SYSUTCDATETIME()),
            @tdcut datetime2(0) = DATEADD(DAY, -@tdbd_days, SYSUTCDATETIME()),
            @n int, @started datetime2(3) = SYSUTCDATETIME();

    BEGIN TRY
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (5000) FROM mon.BlockingSample    WHERE sample_utc < @bcut;       SET @n = @@ROWCOUNT; END;
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (5000) FROM mon.BlockingEpisode   WHERE is_open = 0 AND last_seen_utc < @cut; SET @n = @@ROWCOUNT; END;
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (5000) FROM mon.PerfSample        WHERE sample_utc < @pcut;        SET @n = @@ROWCOUNT; END;
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (5000) FROM mon.CpuSample         WHERE sample_utc < @pcut;        SET @n = @@ROWCOUNT; END;
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (5000) FROM mon.StorageSample     WHERE sample_utc < @pcut;        SET @n = @@ROWCOUNT; END;
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (5000) FROM mon.WaitStatsSnapshot WHERE snapshot_utc < @pcut;      SET @n = @@ROWCOUNT; END;
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (5000) FROM mon.FileStatsSnapshot WHERE snapshot_utc < @pcut;      SET @n = @@ROWCOUNT; END;
        /* [5.8] tempdb raw samples (retention_tempdb_days) and daily aggregates / growth events (retention_tempdb_daily_days) */
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (5000) FROM mon.TempdbTopConsumer     WHERE sample_utc < @tcut;        SET @n = @@ROWCOUNT; END;
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (5000) FROM mon.TempdbVersionGenerator WHERE sample_utc < @tcut;       SET @n = @@ROWCOUNT; END;
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (5000) FROM mon.TempdbVersionStoreDb  WHERE sample_utc < @tcut;        SET @n = @@ROWCOUNT; END;
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (5000) FROM mon.TempdbFileSample      WHERE sample_utc < @tcut;        SET @n = @@ROWCOUNT; END;
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (5000) FROM mon.TempdbSample          WHERE sample_utc < @tcut;        SET @n = @@ROWCOUNT; END;
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (5000) FROM mon.TempdbGrowthEvent     WHERE event_utc < @tdcut;        SET @n = @@ROWCOUNT; END;
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (5000) FROM mon.TempdbDaily           WHERE report_date < CONVERT(date, @tdcut); SET @n = @@ROWCOUNT; END;
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (5000) FROM mon.AgentJobRun       WHERE run_start_utc < @cut;     SET @n = @@ROWCOUNT; END;
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (5000) FROM mon.AgentFailure      WHERE run_start_utc < @cut;     SET @n = @@ROWCOUNT; END;
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (1000) FROM mon.Deadlock          WHERE event_utc < @cut;         SET @n = @@ROWCOUNT; END;
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (5000) FROM mon.ErrorLogEvent     WHERE log_utc < @cut;           SET @n = @@ROWCOUNT; END;
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (5000) FROM mon.LoginFailure      WHERE hour_utc < @cut;          SET @n = @@ROWCOUNT; END;
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (5000) FROM mon.RdsTask           WHERE last_collected_utc < @kcut; SET @n = @@ROWCOUNT; END;
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (5000) FROM mon.TlogBackup        WHERE backup_file_time_utc < @kcut; SET @n = @@ROWCOUNT; END;
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (5000) FROM mon.Notification      WHERE created_utc < @mcut;       SET @n = @@ROWCOUNT; END;
        /* [5.12] DDL history (retention_ddl_days, default 400) and self-heal log */
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (5000) FROM mon.DdlEvent WHERE event_utc < DATEADD(DAY, -ISNULL(mon.fn_SettingInt('retention_ddl_days'), 400), SYSUTCDATETIME()); SET @n = @@ROWCOUNT; END;
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (5000) FROM mon.SelfHealLog   WHERE action_utc < @mcut;        SET @n = @@ROWCOUNT; END;
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (5000) FROM mon.EngineRun         WHERE started_utc < @mcut;       SET @n = @@ROWCOUNT; END;
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (5000) FROM mon.IssueMute         WHERE until_utc < @cut;         SET @n = @@ROWCOUNT; END;
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (5000) FROM mon.OlaCommand        WHERE start_utc < @kcut;         SET @n = @@ROWCOUNT; END;
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (5000) FROM mon.BackupInventoryDaily WHERE snapshot_date < CONVERT(date, @kcut); SET @n = @@ROWCOUNT; END;
        /* audit of monitoring changes is kept 4x longer than operational history */
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (5000) FROM mon.CheckChangeLog    WHERE changed_utc < DATEADD(DAY, -@audit_days, SYSUTCDATETIME()); SET @n = @@ROWCOUNT; END;

        /* Closed issues and their change history. */
        SET @n = 1;
        WHILE @n > 0
        BEGIN
            DELETE TOP (5000) c
            FROM mon.IssueChange AS c
            JOIN mon.Issue AS i ON i.issue_id = c.issue_id
            WHERE i.is_active = 0 AND i.resolved_utc < @icut;
            SET @n = @@ROWCOUNT;
        END;
        SET @n = 1; WHILE @n > 0 BEGIN DELETE TOP (5000) FROM mon.Issue WHERE is_active = 0 AND resolved_utc < @icut; SET @n = @@ROWCOUNT; END;

        EXEC mon.usp_SetComponentStatus 'PURGE', 1, @started;
    END TRY
    BEGIN CATCH
        DECLARE @en int = ERROR_NUMBER(), @em nvarchar(2000) = ERROR_MESSAGE();
        EXEC mon.usp_SetComponentStatus 'PURGE', 0, @started, @en, @em;
    END CATCH;
END;
GO

/* Hourly: watchdog (dead-man switch for the engine), digest when due, purge. */
CREATE OR ALTER PROCEDURE mon.usp_RunHourly
AS
BEGIN
    SET NOCOUNT ON;
    BEGIN TRY EXEC mon.usp_SnapshotBackupInventory;            END TRY BEGIN CATCH END CATCH;
    BEGIN TRY EXEC mon.usp_SelfHeal @Fix = 1, @Quiet = 1;      END TRY BEGIN CATCH END CATCH;   /* [5.12] restart what stopped */
    BEGIN TRY EXEC mon.usp_EvaluateIssues @Scope = 'WATCHDOG'; END TRY BEGIN CATCH END CATCH;
    BEGIN TRY EXEC mon.usp_SendAlerts;                         END TRY BEGIN CATCH END CATCH;
    BEGIN TRY EXEC mon.usp_RunScheduledEmails;                 END TRY BEGIN CATCH END CATCH;   /* [5.6] summary + full report schedule */
    BEGIN TRY EXEC mon.usp_RunTempdbReport;                    END TRY BEGIN CATCH END CATCH;   /* [5.10] daily "tempdb check" - mails only when something needs attention */
    IF DATEPART(HOUR, SYSUTCDATETIME()) % 6 = 0
    BEGIN
        BEGIN TRY EXEC mon.usp_Purge; END TRY BEGIN CATCH END CATCH;
    END;
END;
GO

/* Mute (or unmute) issues by LIKE pattern on issue_key. Muted issues stay visible in the digest. */
CREATE OR ALTER PROCEDURE mon.usp_MuteIssue
    @KeyPattern nvarchar(400),
    @Hours      int = 8,
    @Reason     nvarchar(400) = N'(no reason given)',
    @Unmute     bit = 0
AS
BEGIN
    SET NOCOUNT ON;
    IF @Unmute = 1
        UPDATE mon.IssueMute SET until_utc = SYSUTCDATETIME() WHERE key_pattern = @KeyPattern AND until_utc > SYSUTCDATETIME();
    ELSE
        INSERT mon.IssueMute(key_pattern, until_utc, reason) VALUES (@KeyPattern, DATEADD(HOUR, @Hours, SYSUTCDATETIME()), @Reason);

    UPDATE i SET is_muted = CASE WHEN EXISTS (SELECT 1 FROM mon.IssueMute AS m
                                             WHERE m.until_utc > SYSUTCDATETIME() AND i.issue_key LIKE m.key_pattern) THEN 1 ELSE 0 END
    FROM mon.Issue AS i
    WHERE i.is_active = 1;

    SELECT issue_key, severity, title, is_muted FROM mon.Issue WHERE is_active = 1 AND issue_key LIKE @KeyPattern;
END;
GO

/* Accept the current configuration of a database (or all, @DatabaseName = NULL) as the new baseline. */
CREATE OR ALTER PROCEDURE mon.usp_AcceptConfigBaseline
    @DatabaseName sysname = NULL
AS
BEGIN
    SET NOCOUNT ON;
    DELETE FROM mon.DatabaseConfigBaseline WHERE @DatabaseName IS NULL OR database_name = @DatabaseName;
    EXEC mon.usp_CollectDatabaseState;   /* re-seeds the baseline from current values */
    SELECT * FROM mon.DatabaseConfigBaseline
    WHERE @DatabaseName IS NULL OR database_name = @DatabaseName
    ORDER BY database_name, property_name;
END;
GO

/* [5.12.1] Configuration drift: every watched database property, its accepted baseline and its current value.
   EXEC OPS.mon.usp_ShowConfigDrift;                 -- all databases, drift first
   EXEC OPS.mon.usp_ShowConfigDrift @OnlyDrift = 1;  -- only what changed */
CREATE OR ALTER PROCEDURE mon.usp_ShowConfigDrift
    @OnlyDrift bit = 0
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @tz nvarchar(100) = ISNULL(mon.fn_Setting('display_time_zone'), N'Eastern Standard Time');
    SELECT b.database_name, b.property_name, b.baseline_value, c.property_value AS current_value,
           CASE WHEN ISNULL(b.baseline_value, N'~') <> ISNULL(c.property_value, N'~') THEN 'DRIFT' ELSE 'OK' END AS status,
           CONVERT(varchar(16), mon.fn_UtcToLocal(b.accepted_utc, @tz), 120) AS baseline_accepted, b.accepted_by,
           CONVERT(varchar(16), mon.fn_UtcToLocal(i.first_seen_utc, @tz), 120) AS drift_seen,
           d.login_name AS last_alter_by, CONVERT(varchar(16), mon.fn_UtcToLocal(d.event_utc, @tz), 120) AS last_alter_at,
           d.sql_text AS last_alter_statement
    FROM mon.DatabaseConfigBaseline AS b
    JOIN mon.DatabaseStatus AS s ON s.database_name = b.database_name AND s.is_present = 1
    CROSS APPLY (SELECT CASE b.property_name
                            WHEN 'recovery_model'      THEN CONVERT(nvarchar(256), s.recovery_model)
                            WHEN 'compatibility_level' THEN CONVERT(nvarchar(256), s.compatibility_level)
                            WHEN 'owner_name'          THEN CONVERT(nvarchar(256), s.owner_name)
                            WHEN 'page_verify'         THEN CONVERT(nvarchar(256), s.page_verify)
                            WHEN 'auto_close'          THEN CONVERT(nvarchar(256), s.is_auto_close_on)
                            WHEN 'auto_shrink'         THEN CONVERT(nvarchar(256), s.is_auto_shrink_on)
                            WHEN 'read_only'           THEN CONVERT(nvarchar(256), s.is_read_only)
                            WHEN 'rcsi'                THEN CONVERT(nvarchar(256), s.is_rcsi_on)
                            WHEN 'snapshot_isolation'  THEN CONVERT(nvarchar(256), s.snapshot_isolation)
                            WHEN 'user_access'         THEN CONVERT(nvarchar(256), s.user_access_desc)
                        END AS property_value) AS c
    LEFT JOIN mon.Issue AS i ON i.issue_key = CONCAT(N'DRIFT:', b.database_name, N':', b.property_name) AND i.is_active = 1
    OUTER APPLY (SELECT TOP (1) e.login_name, e.event_utc, e.sql_text
                 FROM mon.DdlEvent AS e
                 WHERE e.object_type = N'DATABASE' AND e.action = 'ALTER'
                   AND (e.object_name = b.database_name OR e.database_name = b.database_name)
                 ORDER BY e.event_utc DESC) AS d
    WHERE @OnlyDrift = 0 OR ISNULL(b.baseline_value, N'~') <> ISNULL(c.property_value, N'~')
    ORDER BY CASE WHEN ISNULL(b.baseline_value, N'~') <> ISNULL(c.property_value, N'~') THEN 0 ELSE 1 END,
             b.database_name, b.property_name;
END;
GO

/* =============================================================================
   SECTION 13  -  SQL AGENT JOBS  (msdb; RDS-safe: only documented Agent procs)
   ============================================================================= */
USE [msdb];
GO

DECLARE @owner sysname = SUSER_SNAME(),
        @job sysname = N'MON - Engine',
        @cmd nvarchar(max) = N'SET QUOTED_IDENTIFIER ON; SET ANSI_NULLS ON; SET ANSI_PADDING ON; SET ANSI_WARNINGS ON;
SET ARITHABORT ON; SET CONCAT_NULL_YIELDS_NULL ON; SET NUMERIC_ROUNDABORT OFF;
EXEC mon.usp_EngineLoop;',
        @desc nvarchar(512) = N'OPS.mon engine: blocking sampler every 30 s; collectors (incl. tempdb / version store / RCSI), issue evaluation and change-only alert mail every 5 min. Loops ~55 min per execution; scheduled every minute (Agent skips starts while running).';

IF NOT EXISTS (SELECT 1 FROM dbo.sysjobs WHERE name = @job)
BEGIN
    EXEC dbo.sp_add_job @job_name = @job, @enabled = 1, @description = @desc, @owner_login_name = @owner;
    EXEC dbo.sp_add_jobstep @job_name = @job, @step_name = N'Run engine loop', @subsystem = N'TSQL',
         @database_name = N'OPS', @command = @cmd, @retry_attempts = 0;
    EXEC dbo.sp_add_jobserver @job_name = @job;
END
ELSE
BEGIN
    EXEC dbo.sp_update_job @job_name = @job, @enabled = 1, @description = @desc;
    BEGIN TRY
        EXEC dbo.sp_update_jobstep @job_name = @job, @step_id = 1, @step_name = N'Run engine loop',
             @subsystem = N'TSQL', @database_name = N'OPS', @command = @cmd, @retry_attempts = 0;
    END TRY
    BEGIN CATCH
        EXEC dbo.sp_add_jobstep @job_name = @job, @step_name = N'Run engine loop', @subsystem = N'TSQL',
             @database_name = N'OPS', @command = @cmd, @retry_attempts = 0;
    END CATCH;
END;

BEGIN TRY
    EXEC dbo.sp_update_jobschedule @job_name = @job, @name = N'MON - Every minute', @enabled = 1,
         @freq_type = 4, @freq_interval = 1, @freq_subday_type = 4, @freq_subday_interval = 1,
         @active_start_time = 000000;
END TRY
BEGIN CATCH
    EXEC dbo.sp_add_jobschedule @job_name = @job, @name = N'MON - Every minute', @enabled = 1,
         @freq_type = 4, @freq_interval = 1, @freq_subday_type = 4, @freq_subday_interval = 1,
         @active_start_time = 000000;
END CATCH;
GO

DECLARE @owner sysname = SUSER_SNAME(),
        @job sysname = N'MON - Digest & Watchdog',
        @cmd nvarchar(max) = N'SET QUOTED_IDENTIFIER ON; SET ANSI_NULLS ON; SET ANSI_PADDING ON; SET ANSI_WARNINGS ON;
SET ARITHABORT ON; SET CONCAT_NULL_YIELDS_NULL ON; SET NUMERIC_ROUNDABORT OFF;
EXEC mon.usp_RunHourly;',
        @desc nvarchar(512) = N'OPS.mon hourly: engine watchdog (alerts if MON - Engine stops), scheduled summary and full report emails (mon.Setting summary_* / full_report_*), daily tempdb check email when needed (tempdb_report_*), history purge every 6 h.';

IF NOT EXISTS (SELECT 1 FROM dbo.sysjobs WHERE name = @job)
BEGIN
    EXEC dbo.sp_add_job @job_name = @job, @enabled = 1, @description = @desc, @owner_login_name = @owner;
    EXEC dbo.sp_add_jobstep @job_name = @job, @step_name = N'Watchdog, digest, purge', @subsystem = N'TSQL',
         @database_name = N'OPS', @command = @cmd, @retry_attempts = 1, @retry_interval = 5;
    EXEC dbo.sp_add_jobserver @job_name = @job;
END
ELSE
BEGIN
    EXEC dbo.sp_update_job @job_name = @job, @enabled = 1, @description = @desc;
    BEGIN TRY
        EXEC dbo.sp_update_jobstep @job_name = @job, @step_id = 1, @step_name = N'Watchdog, digest, purge',
             @subsystem = N'TSQL', @database_name = N'OPS', @command = @cmd, @retry_attempts = 1, @retry_interval = 5;
    END TRY
    BEGIN CATCH
        EXEC dbo.sp_add_jobstep @job_name = @job, @step_name = N'Watchdog, digest, purge', @subsystem = N'TSQL',
             @database_name = N'OPS', @command = @cmd, @retry_attempts = 1, @retry_interval = 5;
    END CATCH;
END;

/* xx:02 every hour, so the 08:00 ET digest leaves at 08:02 after the 08:00 collection cycle. */
BEGIN TRY
    EXEC dbo.sp_update_jobschedule @job_name = @job, @name = N'MON - Hourly at :02', @enabled = 1,
         @freq_type = 4, @freq_interval = 1, @freq_subday_type = 8, @freq_subday_interval = 1,
         @active_start_time = 000200;
END TRY
BEGIN CATCH
    EXEC dbo.sp_add_jobschedule @job_name = @job, @name = N'MON - Hourly at :02', @enabled = 1,
         @freq_type = 4, @freq_interval = 1, @freq_subday_type = 8, @freq_subday_interval = 1,
         @active_start_time = 000200;
END CATCH;
GO

/* =============================================================================
   SECTION 14  -  INITIAL COLLECTION (no mail) + VALIDATION
   ============================================================================= */
USE [OPS];
GO

/* clean already-collected Agent messages of the 8153 warning noise */
UPDATE mon.AgentFailure SET message = mon.fn_CleanAgentMessage(message) WHERE message LIKE N'%Message 8153%';
UPDATE mon.AgentJobRun  SET message = mon.fn_CleanAgentMessage(message) WHERE message LIKE N'%Message 8153%';

EXEC mon.usp_SyncPolicies;
DECLARE @tc datetime2(3) = SYSUTCDATETIME();
EXEC mon.usp_CollectDatabaseState;
EXEC mon.usp_CollectBackups;
EXEC mon.usp_CollectAgent;
IF ISNULL(mon.fn_SettingInt('ola_enabled'), 0) = 1 EXEC mon.usp_CollectOlaCommandLog;   /* [5.9] opt-in */
ELSE DELETE mon.ComponentStatus WHERE component_name IN ('OLA_COMMANDLOG', 'OLA_DISCOVERY');
PRINT CONCAT(N'initial collection: databases / backups / agent ', DATEDIFF(MILLISECOND, @tc, SYSUTCDATETIME()) / 1000.0, N' s');
DECLARE @upgrade bit = CASE WHEN EXISTS (SELECT 1 FROM mon.ReleaseHistory WHERE status = 'COMPLETED') THEN 1 ELSE 0 END;
DECLARE @fresh bit = @upgrade ^ 1;   /* [5.11.1] EXEC takes a variable, not an expression (Msg 102) */
DECLARE @t0 datetime2(3) = SYSUTCDATETIME();
/* [5.11] upgrade: skip the full error-log read (the engine reads it within errorlog_interval_minutes) */
EXEC mon.usp_CollectEvents @ReadErrorLog = @fresh;
PRINT CONCAT(N'initial collection: events ', DATEDIFF(MILLISECOND, @t0, SYSUTCDATETIME()) / 1000.0, N' s'); SET @t0 = SYSUTCDATETIME();
EXEC mon.usp_CollectPerf;
EXEC mon.usp_CollectTempdb;
EXEC mon.usp_CaptureBlocking;
PRINT CONCAT(N'initial collection: perf / tempdb / blocking ', DATEDIFF(MILLISECOND, @t0, SYSUTCDATETIME()) / 1000.0, N' s'); SET @t0 = SYSUTCDATETIME();
/* [5.11] upgrade: the daily backup inventory already exists - no forced rebuild over msdb history */
EXEC mon.usp_SnapshotBackupInventory @Force = @fresh;
PRINT CONCAT(N'initial collection: backup inventory ', DATEDIFF(MILLISECOND, @t0, SYSUTCDATETIME()) / 1000.0, N' s'); SET @t0 = SYSUTCDATETIME();
EXEC mon.usp_EvaluateIssues @Scope = 'ALL';
PRINT CONCAT(N'initial collection: evaluate issues ', DATEDIFF(MILLISECOND, @t0, SYSUTCDATETIME()) / 1000.0, N' s');
EXEC mon.usp_SetComponentStatus 'ENGINE_CYCLE', 1, NULL;

/*
   Pre-existing problems found at install time are NOT mailed as alerts
   (they would otherwise all arrive in one burst while OPS.monitor is also running).
   They appear in the first digest. Comment this UPDATE out to receive them as an alert.
*/
UPDATE mon.IssueChange SET alert_status = 'SKIPPED', alert_utc = SYSUTCDATETIME()
WHERE alert_status IS NULL
  AND NOT EXISTS (SELECT 1 FROM mon.Notification WHERE notification_type = 'ALERT');
/* [5.11.1] last statement of this batch: the release gate fails the install when it is missing
   (a compile error skips the whole batch, and SSMS simply carries on with the next one) */
EXEC sys.sp_set_session_context @key = N'mon_initial_ok', @value = 1;
GO

/* ---- Validation result sets: review before forcing a test mail ---- */
SELECT component_name, last_success_utc, last_duration_ms, consecutive_failures, last_error_message
FROM mon.ComponentStatus ORDER BY consecutive_failures DESC, component_name;

SELECT severity, category, database_name, title, issue_key, is_muted
FROM mon.vw_ActiveIssues ORDER BY mon.fn_SevRank(severity) DESC, category, title;

SELECT database_name, state_desc, recovery_model, full_status, diff_status, log_status, checkdb_status,
       full_finish_utc, effective_data_utc, log_finish_utc, log_source, log_used_pct, vlf_total
FROM mon.vw_BackupHealth ORDER BY database_name;

SELECT job_name, job_type, health_status, last_run_utc, last_success_utc, last_duration_s, median_s
FROM mon.vw_JobHealth ORDER BY job_name;

SELECT setting_name, setting_value, category, description FROM mon.Setting ORDER BY category, setting_name;
GO

/* Everything that is checked on this server (4 result sets) and the backup retention grid. */
EXEC mon.usp_ShowChecks;
EXEC mon.usp_ShowBackupRetention @Live = 0;
EXEC mon.usp_ShowOlaLog @Hours = 168;
EXEC mon.usp_ShowTempdb @Days = 7;
GO

/*
================================================================================
 AFTER INSTALL - RUNBOOK
================================================================================
 1. Preview the digest HTML without sending (copy html_body into a .html file):
        EXEC OPS.mon.usp_SendDailyDigest @Force = 1, @PreviewOnly = 1;

 2. Send one test digest now:
        EXEC OPS.mon.usp_SendDailyDigest @Force = 1;

 3. Confirm RDS Database Mail delivery:
        SELECT TOP (20) * FROM msdb.dbo.rds_fn_sysmail_allitems() ORDER BY send_request_date DESC;
        SELECT TOP (50) * FROM msdb.dbo.rds_fn_sysmail_event_log() ORDER BY log_date DESC;

 4. Test blocking detection end-to-end (use a scratch database; set the alert to 2 minutes temporarily):
        UPDATE OPS.mon.Setting SET setting_value = N'2' WHERE setting_name = 'blocking_alert_minutes';
        -- Session A:  BEGIN TRAN; UPDATE dbo.T SET c = c WHERE id = 1;   (leave open)
        -- Session B:  SELECT * FROM dbo.T WHERE id = 1;                   (blocks)
        -- Within ~2.5 min: CRITICAL alert "Blocking 2m - session NN ... DIAGNOSIS: head blocker is IDLE ..."
        -- Session A:  ROLLBACK;  -> RESOLVED mail with final duration within ~30 s
        UPDATE OPS.mon.Setting SET setting_value = N'10' WHERE setting_name = 'blocking_alert_minutes';

 5. What is checked, per database (rev 5.1 check matrix; see MON_User_Guide for details)
        EXEC OPS.mon.usp_ShowChecks;                                             -- full matrix + audit
        EXEC OPS.mon.usp_SetCheck @Database = N'YourDb', @Check = 'DIFF', @Enabled = 0;      -- FULL + LOG only
        EXEC OPS.mon.usp_SetCheck @Database = N'YourDb', @Check = 'MONITORED', @Enabled = 0; -- ignore database
        EXEC OPS.mon.usp_SetCheck @Database = N'%', @Check = 'LONGQ', @Enabled = 0;         -- all databases
        EXEC OPS.mon.usp_SetCheck @Check = 'CPU', @Enabled = 0;                               -- server level
        EXEC OPS.mon.usp_SetCheck @Database = N'YourDb', @Check = 'RETENTION', @Enabled = 1, @RetentionDays = 14;
        -- or SSMS: Object Explorer > OPS > Tables > mon.DatabaseCheck > Edit Top 200 Rows
        -- SLA minutes stay in mon.DatabasePolicy:
        UPDATE OPS.mon.DatabasePolicy SET log_max_age_minutes = 15 WHERE database_name = N'YourDb';
        -- Weekly Ola job:
        UPDATE OPS.mon.JobPolicy SET max_hours_since_success = 192 WHERE job_name = N'IndexOptimize - USER_DATABASES';
        -- Custom job under SLA:
        INSERT OPS.mon.JobPolicy(job_id, job_name, job_type, max_hours_since_success, auto_discovered)
        SELECT job_id, name, 'CUSTOM', 24, 0 FROM msdb.dbo.sysjobs WHERE name = N'Your job';
        -- Alert on WARNING changes too (default: CRITICAL only; warnings go to the digest):
        UPDATE OPS.mon.Setting SET setting_value = N'WARNING' WHERE setting_name = 'alert_min_severity';
        -- Re-send still-open CRITICAL issues every 4 hours (default off = pure change-only):
        UPDATE OPS.mon.Setting SET setting_value = N'240' WHERE setting_name = 'reminder_minutes';

 6. Maintenance window: mute long queries / blocking during the nightly ETL for 3 hours:
        EXEC OPS.mon.usp_MuteIssue @KeyPattern = N'LONGQ:%',   @Hours = 3, @Reason = N'Nightly ETL';
        EXEC OPS.mon.usp_MuteIssue @KeyPattern = N'BLOCKING:%', @Hours = 3, @Reason = N'Nightly ETL';

 7. Stop / start the engine gracefully:
        UPDATE OPS.mon.Setting SET setting_value = N'0' WHERE setting_name = 'engine_enabled';   -- stops within 30 s
        UPDATE OPS.mon.Setting SET setting_value = N'1' WHERE setting_name = 'engine_enabled';   -- next minute

 8. tempdb (rev 5.10): the daily "tempdb check" mails only when something needs attention (tempdb_report_mode).
        EXEC OPS.mon.usp_SendTempdbReport @PreviewOnly = 1;                         -- html only
        EXEC OPS.mon.usp_SendTempdbReport @Force = 1;                               -- send now (yesterday)
        EXEC OPS.mon.usp_SetRcsiCutover @Database = N'YourDb', @EnabledLocal = '2026-10-20 22:00', @Note = N'CHG-1234';
        EXEC OPS.mon.usp_ShowTempdb;                                                -- now, cutovers, daily, by database, generators, consumers
        UPDATE OPS.mon.Setting SET setting_value = N'7' WHERE setting_name = 'tempdb_report_hours_local';   -- send at 07:00

 9. When satisfied, retire the previous version (optional, manual):
        EXEC msdb.dbo.sp_update_job @job_name = N'OPS - Backup and Maintenance Monitor',   @enabled = 0;
        EXEC msdb.dbo.sp_update_job @job_name = N'OPS - Daily Backup and Maintenance Report', @enabled = 0;

 UNINSTALL (rollback of this script):
        EXEC msdb.dbo.sp_delete_job @job_name = N'MON - Engine';
        EXEC msdb.dbo.sp_delete_job @job_name = N'MON - Digest & Watchdog';
        -- then drop every object in schema [mon] (views, procedures, functions, tables) and:
        -- DROP SCHEMA mon;
================================================================================
*/
/* =============================================================================
   SECTION 13b  -  SELF-HEALING  [5.12]
   mon.usp_SelfHeal checks the moving parts of OPS.mon and repairs what is safe to repair:
     * MON - Engine / MON - Digest & Watchdog job disabled      -> enabled again (unless engine_enabled = 0)
     * engine heartbeat stale (job not looping)                -> MON - Engine started
     * DDL capture session MON_DDL missing / stopped           -> re-created / started
     * Database Mail queue stopped                             -> sysmail_start_sp
   It only REPORTS what needs a person (failed install, engine paused on purpose, mail failures,
   collectors that keep failing). Runs every hour from MON - Digest & Watchdog; MON Editor calls it
   from the Doctor (@Fix = 0 = diagnose only). Every repair is written to mon.SelfHealLog.
   ============================================================================= */

IF OBJECT_ID(N'mon.SelfHealLog', N'U') IS NULL
BEGIN
    CREATE TABLE mon.SelfHealLog
    (
        self_heal_id  bigint         IDENTITY(1,1) NOT NULL CONSTRAINT PK_mon_SelfHealLog PRIMARY KEY,
        action_utc    datetime2(0)   NOT NULL CONSTRAINT DF_mon_SHL_Utc DEFAULT SYSUTCDATETIME(),
        check_name    varchar(40)    NOT NULL,
        action        nvarchar(400)  NOT NULL,
        succeeded     bit            NOT NULL,
        detail        nvarchar(2000) NULL,
        done_by       sysname        NOT NULL CONSTRAINT DF_mon_SHL_By DEFAULT ORIGINAL_LOGIN()
    );
END;
GO

CREATE OR ALTER PROCEDURE mon.usp_SelfHeal
    @Fix   bit = 1,          /* 0 = diagnose only */
    @Quiet bit = 0           /* 1 = no result set (watchdog) */
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT OFF;
    DECLARE @R TABLE (seq int IDENTITY(1,1), check_name varchar(40), status varchar(10), detail nvarchar(2000), hint nvarchar(1000));
    DECLARE @engine_on bit = ISNULL(mon.fn_SettingInt('engine_enabled'), 1),
            @stale int = ISNULL(mon.fn_SettingInt('collector_stale_minutes'), 15),
            @beat datetime2(3), @job sysname, @en tinyint, @running bit, @msg nvarchar(2000),
            @src varchar(10), @note nvarchar(400), @last_status varchar(20), @last_ver varchar(20);

    /* 1. the two Agent jobs */
    DECLARE j CURSOR LOCAL FAST_FORWARD FOR SELECT n FROM (VALUES (N'MON - Engine'), (N'MON - Digest & Watchdog')) AS v(n);
    OPEN j; FETCH NEXT FROM j INTO @job;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @en = NULL;
        SELECT @en = enabled FROM msdb.dbo.sysjobs WHERE name = @job;
        IF @en IS NULL
            INSERT @R(check_name, status, detail, hint) VALUES ('JOB', 'ERROR', CONCAT(@job, N' does not exist'), N'Run the installer (MON Editor: Doctor > Install / upgrade).');
        ELSE IF @en = 1
            INSERT @R(check_name, status, detail) VALUES ('JOB', 'OK', CONCAT(@job, N' enabled'));
        ELSE IF @engine_on = 0 AND @job = N'MON - Engine'
            INSERT @R(check_name, status, detail, hint) VALUES ('JOB', 'WARN', CONCAT(@job, N' disabled (engine paused: engine_enabled = 0)'), N'Resume the engine.');
        ELSE IF @Fix = 1
        BEGIN
            BEGIN TRY
                EXEC msdb.dbo.sp_update_job @job_name = @job, @enabled = 1;
                INSERT @R(check_name, status, detail) VALUES ('JOB', 'FIXED', CONCAT(@job, N' was disabled - enabled again'));
                INSERT mon.SelfHealLog(check_name, action, succeeded) VALUES ('JOB', CONCAT(N'enabled ', @job), 1);
            END TRY
            BEGIN CATCH
                SET @msg = ERROR_MESSAGE();
                INSERT @R(check_name, status, detail) VALUES ('JOB', 'ERROR', CONCAT(@job, N' disabled; enable failed: ', @msg));
                INSERT mon.SelfHealLog(check_name, action, succeeded, detail) VALUES ('JOB', CONCAT(N'enable ', @job), 0, @msg);
            END CATCH;
        END
        ELSE
            INSERT @R(check_name, status, detail, hint) VALUES ('JOB', 'ERROR', CONCAT(@job, N' is disabled'), N'Fix enables it.');
        FETCH NEXT FROM j INTO @job;
    END;
    CLOSE j; DEALLOCATE j;

    /* 2. engine heartbeat */
    SELECT TOP (1) @beat = last_heartbeat_utc FROM mon.EngineRun ORDER BY engine_run_id DESC;
    IF @engine_on = 0
        INSERT @R(check_name, status, detail, hint) VALUES ('ENGINE', 'WARN', N'Engine paused (engine_enabled = 0): no checks, no alerts.',
                   N'Resume it when the last install passed its self-test (MON Editor: Doctor > Resume engine).');
    ELSE IF @beat IS NOT NULL AND @beat >= DATEADD(MINUTE, -@stale, SYSUTCDATETIME())
        INSERT @R(check_name, status, detail) VALUES ('ENGINE', 'OK', CONCAT(N'heartbeat ', DATEDIFF(SECOND, @beat, SYSUTCDATETIME()), N' s ago'));
    ELSE
    BEGIN
        SET @running = CASE WHEN EXISTS (SELECT 1 FROM msdb.dbo.sysjobs AS jj JOIN msdb.dbo.sysjobactivity AS a ON a.job_id = jj.job_id
                                         WHERE jj.name = N'MON - Engine' AND a.start_execution_date >= DATEADD(HOUR, -2, GETDATE())
                                           AND a.stop_execution_date IS NULL) THEN 1 ELSE 0 END;
        IF @Fix = 1 AND @running = 0
        BEGIN
            BEGIN TRY
                EXEC msdb.dbo.sp_start_job @job_name = N'MON - Engine';
                INSERT @R(check_name, status, detail) VALUES ('ENGINE', 'FIXED', CONCAT(N'no heartbeat since ', ISNULL(CONVERT(varchar(19), @beat, 120), 'never'), N' UTC - MON - Engine started'));
                INSERT mon.SelfHealLog(check_name, action, succeeded) VALUES ('ENGINE', N'started MON - Engine (stale heartbeat)', 1);
            END TRY
            BEGIN CATCH
                SET @msg = ERROR_MESSAGE();
                INSERT @R(check_name, status, detail) VALUES ('ENGINE', 'ERROR', CONCAT(N'stale heartbeat; start failed: ', @msg));
                INSERT mon.SelfHealLog(check_name, action, succeeded, detail) VALUES ('ENGINE', N'start MON - Engine', 0, @msg);
            END CATCH;
        END
        ELSE
            INSERT @R(check_name, status, detail, hint) VALUES ('ENGINE', 'ERROR',
                   CONCAT(N'no heartbeat since ', ISNULL(CONVERT(varchar(19), @beat, 120), 'never'), N' UTC', CASE WHEN @running = 1 THEN N' although the job is running (blocked?)' ELSE N'' END),
                   N'Fix starts MON - Engine; check the job history if it keeps stopping.');
    END;

    /* 3. last install */
    SELECT TOP (1) @last_status = status, @last_ver = version FROM mon.ReleaseHistory ORDER BY release_id DESC;
    IF @last_status = 'FAILED'
        INSERT @R(check_name, status, detail, hint) VALUES ('INSTALL', 'ERROR', CONCAT(N'last install ', @last_ver, N' FAILED its self-test'),
                   N'See the self-test errors (MON Editor: Doctor); usually the Database Mail profile. Fix it and re-run the installer.');
    ELSE IF @last_status = 'INSTALLING'
        INSERT @R(check_name, status, detail) VALUES ('INSTALL', 'WARN', CONCAT(N'install ', @last_ver, N' is running or was interrupted'));
    ELSE
        INSERT @R(check_name, status, detail) VALUES ('INSTALL', 'OK', CONCAT(N'OPS.mon ', @last_ver, N' ', @last_status));

    /* 4. DDL capture */
    IF OBJECT_ID(N'mon.usp_EnsureDdlCapture', N'P') IS NOT NULL
    BEGIN
        DECLARE @was_running bit = CASE WHEN EXISTS (SELECT 1 FROM sys.dm_xe_sessions WHERE name = N'MON_DDL') THEN 1 ELSE 0 END;
        IF @Fix = 1
        BEGIN
            BEGIN TRY
                EXEC mon.usp_EnsureDdlCapture @Source = @src OUTPUT, @Note = @note OUTPUT;
            END TRY
            BEGIN CATCH
                SELECT @src = 'NONE', @note = ERROR_MESSAGE();
            END CATCH;
            IF @src = 'XE' AND @was_running = 0
            BEGIN
                INSERT @R(check_name, status, detail) VALUES ('DDL', 'FIXED', N'DDL session MON_DDL was not running - started');
                INSERT mon.SelfHealLog(check_name, action, succeeded) VALUES ('DDL', N'started XE session MON_DDL', 1);
            END
            ELSE
                INSERT @R(check_name, status, detail) VALUES ('DDL', CASE WHEN @src IN ('XE', 'TRACE', 'OFF') THEN 'OK' ELSE 'WARN' END,
                       CONCAT(N'DDL tracking: ', @src, CASE WHEN @note IS NOT NULL THEN CONCAT(N' - ', @note) ELSE N'' END));
        END
        ELSE
            INSERT @R(check_name, status, detail) VALUES ('DDL', CASE WHEN @was_running = 1 THEN 'OK' ELSE 'WARN' END,
                   CASE WHEN @was_running = 1 THEN N'DDL session MON_DDL running' ELSE N'DDL session MON_DDL not running (or default-trace mode)' END);
    END;

    /* 5. Database Mail queue + failures */
    BEGIN TRY
        DECLARE @mail TABLE (status nvarchar(20));
        INSERT @mail EXEC msdb.dbo.sysmail_help_status_sp;
        IF EXISTS (SELECT 1 FROM @mail WHERE status = N'STOPPED')
        BEGIN
            IF @Fix = 1
            BEGIN
                EXEC msdb.dbo.sysmail_start_sp;
                INSERT @R(check_name, status, detail) VALUES ('MAIL', 'FIXED', N'Database Mail was STOPPED - started');
                INSERT mon.SelfHealLog(check_name, action, succeeded) VALUES ('MAIL', N'sysmail_start_sp', 1);
            END
            ELSE
                INSERT @R(check_name, status, detail, hint) VALUES ('MAIL', 'ERROR', N'Database Mail is STOPPED', N'Fix starts it (sysmail_start_sp).');
        END
        ELSE
            INSERT @R(check_name, status, detail) VALUES ('MAIL', 'OK', N'Database Mail started');
    END TRY
    BEGIN CATCH
        INSERT @R(check_name, status, detail) VALUES ('MAIL', 'WARN', CONCAT(N'Database Mail status not readable: ', ERROR_MESSAGE()));
    END CATCH;
    BEGIN TRY
        DECLARE @failed int = (SELECT COUNT(*) FROM msdb.dbo.sysmail_faileditems WHERE send_request_date >= DATEADD(DAY, -1, GETDATE()));
        IF @failed > 0
            INSERT @R(check_name, status, detail, hint) VALUES ('MAIL', 'WARN', CONCAT(@failed, N' mail(s) failed in the last 24 h'),
                       N'msdb.dbo.sysmail_event_log has the SMTP error (credentials / server / port).');
    END TRY
    BEGIN CATCH
    END CATCH;

    /* 6. collectors that keep failing */
    INSERT @R(check_name, status, detail, hint)
    SELECT 'COLLECTOR', 'WARN', LEFT(CONCAT(component_name, N': ', consecutive_failures, N' failures - ', last_error_message), 2000),
           N'Usually permissions or a dropped object; the message says which.'
    FROM mon.ComponentStatus WHERE consecutive_failures >= 3;

    IF @Quiet = 0
        SELECT check_name, status, detail, hint FROM @R
        ORDER BY CASE status WHEN 'ERROR' THEN 0 WHEN 'FIXED' THEN 1 WHEN 'WARN' THEN 2 ELSE 3 END, seq;
END;
GO
/* =============================================================================
   SECTION 13d  -  DIAGNOSE  [5.13]
   One call for "tell me more" about any warning / failure - read-only, safe on production:
     EXEC OPS.mon.usp_Diagnose @IssueKey = N'BLOCKING:FrontOffice:254';   -- key from the mail / Issues tab
     EXEC OPS.mon.usp_Diagnose @Check = 'LOGUSED', @Database = N'PSA';     -- without an issue
   Result sets: 1. the issue and its runbook (first step, steps, fix template)  2..n. live data for that check.
   ============================================================================= */
CREATE OR ALTER PROCEDURE mon.usp_Diagnose
    @IssueKey nvarchar(400) = NULL,
    @Check    varchar(20)   = NULL,
    @Database sysname       = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET LOCK_TIMEOUT 5000;
    DECLARE @tz nvarchar(100) = ISNULL(mon.fn_Setting('display_time_zone'), N'Eastern Standard Time'),
            @sql nvarchar(max), @dbid int, @msg nvarchar(2000);

    IF @IssueKey IS NOT NULL
    BEGIN
        SELECT TOP (1) @Database = COALESCE(@Database, i.database_name)
        FROM mon.Issue AS i WHERE i.issue_key = @IssueKey ORDER BY i.is_active DESC, i.issue_id DESC;
        IF @Check IS NULL
            SELECT TOP (1) @Check = k.check_code FROM mon.CheckCatalog AS k
            WHERE k.key_pattern IS NOT NULL AND @IssueKey LIKE k.key_pattern
            ORDER BY LEN(REPLACE(k.key_pattern, N'%', N'')) DESC;
        IF @Check IS NULL AND @IssueKey LIKE N'BACKUP:FULL:%' SET @Check = 'FULL';
    END;
    SET @Check = UPPER(ISNULL(@Check, ''));
    SET @dbid = DB_ID(@Database);

    /* 1. issue + runbook */
    SELECT ISNULL(@Check, '') AS check_code, @Database AS database_name, i.severity, i.workflow_state, i.title, i.detail,
           CONVERT(varchar(16), mon.fn_UtcToLocal(i.first_seen_utc, @tz), 120) AS first_seen,
           r.title AS runbook, r.first_step, r.steps, r.guide AS how_to_resolve,
           REPLACE(REPLACE(ISNULL(r.fix_sql, N''), N'<db>', ISNULL(@Database, N'<db>')), N'<key>', ISNULL(@IssueKey, N'<key>')) AS fix_template
    FROM (SELECT 1 AS x) AS one
    LEFT JOIN mon.vw_ActiveIssues AS i ON i.issue_key = @IssueKey
    LEFT JOIN mon.Runbook AS r ON r.check_code = @Check;

    BEGIN TRY
        IF @Check IN ('FULL', 'DIFF', 'LOG', 'RETENTION')
        BEGIN
            SELECT TOP (40) b.database_name, CASE b.type WHEN 'D' THEN 'FULL' WHEN 'I' THEN 'DIFF' ELSE 'LOG' END AS backup_type,
                   b.backup_start_date, b.backup_finish_date, b.is_copy_only,
                   CONVERT(decimal(19,1), COALESCE(b.compressed_backup_size, b.backup_size) / 1048576.0) AS size_mb,
                   b.first_lsn, b.last_lsn, m.physical_device_name
            FROM msdb.dbo.backupset AS b
            LEFT JOIN msdb.dbo.backupmediafamily AS m ON m.media_set_id = b.media_set_id AND m.family_sequence_number = 1
            WHERE b.database_name = @Database
            ORDER BY b.backup_finish_date DESC;
            SELECT d.name, d.recovery_model_desc, d.log_reuse_wait_desc, d.state_desc,
                   DATABASEPROPERTYEX(d.name, 'LastGoodCheckDbTime') AS last_good_checkdb
            FROM sys.databases AS d WHERE d.name = @Database;
            BEGIN TRY
                EXEC msdb.dbo.rds_task_status @db_name = @Database;
            END TRY BEGIN CATCH END CATCH;
        END
        ELSE IF @Check = 'CHECKDB'
        BEGIN
            SELECT s.database_name, s.last_checkdb_utc, s.checkdb_source FROM mon.DatabaseStatus AS s WHERE s.database_name = @Database;
            SELECT TOP (20) o.database_name, o.command_type, o.start_utc, o.end_utc, o.error_number, o.error_message
            FROM mon.OlaCommand AS o WHERE o.database_name = @Database AND o.command_type = N'DBCC_CHECKDB'
            ORDER BY o.start_utc DESC;
        END
        ELSE IF @Check IN ('LOGUSED', 'VLF', 'FILEMAX')
        BEGIN
            SELECT d.name, d.recovery_model_desc, d.log_reuse_wait_desc FROM sys.databases AS d WHERE d.database_id = @dbid;
            SELECT f.name AS logical_name, f.type_desc, f.physical_name,
                   CONVERT(decimal(19,1), f.size * 8 / 1024.0) AS size_mb,
                   CASE f.max_size WHEN -1 THEN N'UNLIMITED' ELSE CONVERT(nvarchar(30), CONVERT(decimal(19,1), f.max_size * 8 / 1024.0)) END AS max_mb,
                   CASE WHEN f.is_percent_growth = 1 THEN CONCAT(f.growth, N' %') ELSE CONCAT(f.growth * 8 / 1024, N' MB') END AS growth
            FROM sys.master_files AS f WHERE f.database_id = @dbid;
            SET @sql = N'USE ' + QUOTENAME(@Database) + N';
                SELECT CONVERT(decimal(19,1), total_log_size_in_bytes / 1048576.0) AS log_mb,
                       CONVERT(decimal(9,1), used_log_space_in_percent) AS used_pct,
                       (SELECT COUNT(*) FROM sys.dm_db_log_info(DB_ID())) AS vlf_count,
                       (SELECT COUNT(*) FROM sys.dm_db_log_info(DB_ID()) WHERE vlf_active = 1) AS vlf_active
                FROM sys.dm_db_log_space_usage;';
            IF @dbid IS NOT NULL EXEC sys.sp_executesql @sql;
            SELECT TOP (10) st.session_id, at.transaction_begin_time, DATEDIFF(MINUTE, at.transaction_begin_time, GETDATE()) AS open_min,
                   s.login_name, s.host_name, s.program_name, s.status,
                   CONVERT(decimal(19,1), dt.database_transaction_log_bytes_used / 1048576.0) AS log_mb
            FROM sys.dm_tran_database_transactions AS dt
            JOIN sys.dm_tran_session_transactions AS st ON st.transaction_id = dt.transaction_id
            JOIN sys.dm_tran_active_transactions AS at ON at.transaction_id = dt.transaction_id
            JOIN sys.dm_exec_sessions AS s ON s.session_id = st.session_id
            WHERE dt.database_id = @dbid ORDER BY at.transaction_begin_time;
        END
        ELSE IF @Check IN ('BLOCKING', 'LONGQ', 'OPENTRAN')
        BEGIN
            ;WITH B AS (SELECT DISTINCT blocking_session_id AS sid FROM sys.dm_exec_requests WHERE blocking_session_id > 0)
            SELECT s.session_id,
                   CASE WHEN b.sid IS NOT NULL AND ISNULL(r.blocking_session_id, 0) = 0 THEN 'HEAD BLOCKER'
                        WHEN b.sid IS NOT NULL THEN 'BLOCKED + BLOCKING' ELSE 'BLOCKED' END AS role,
                   NULLIF(r.blocking_session_id, 0) AS blocked_by, DB_NAME(COALESCE(r.database_id, s.database_id)) AS database_name,
                   r.wait_type, r.wait_time / 1000 AS wait_s, s.status, s.open_transaction_count, s.login_name, s.host_name,
                   s.program_name, LEFT(COALESCE(t.text, t2.text), 1000) AS sql_text
            FROM sys.dm_exec_sessions AS s
            LEFT JOIN sys.dm_exec_requests AS r ON r.session_id = s.session_id
            LEFT JOIN B AS b ON b.sid = s.session_id
            LEFT JOIN sys.dm_exec_connections AS c ON c.session_id = s.session_id
            OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) AS t
            OUTER APPLY sys.dm_exec_sql_text(c.most_recent_sql_handle) AS t2
            WHERE b.sid IS NOT NULL OR r.blocking_session_id > 0;
            SELECT TOP (25) r.session_id, DB_NAME(r.database_id) AS database_name, r.status, r.command,
                   DATEDIFF(SECOND, r.start_time, GETDATE()) AS running_s, r.wait_type, r.cpu_time / 1000 AS cpu_s, r.logical_reads,
                   s.login_name, s.host_name, s.program_name, LEFT(t.text, 1000) AS sql_text
            FROM sys.dm_exec_requests AS r JOIN sys.dm_exec_sessions AS s ON s.session_id = r.session_id
            OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) AS t
            WHERE s.is_user_process = 1 AND r.session_id <> @@SPID AND (@dbid IS NULL OR r.database_id = @dbid)
            ORDER BY running_s DESC;
            SELECT TOP (25) st.session_id, DB_NAME(dt.database_id) AS database_name, at.transaction_begin_time,
                   DATEDIFF(MINUTE, at.transaction_begin_time, GETDATE()) AS open_min, s.status, s.login_name, s.host_name, s.program_name
            FROM sys.dm_tran_session_transactions AS st
            JOIN sys.dm_tran_active_transactions AS at ON at.transaction_id = st.transaction_id
            LEFT JOIN sys.dm_tran_database_transactions AS dt ON dt.transaction_id = st.transaction_id AND dt.database_id > 4
            JOIN sys.dm_exec_sessions AS s ON s.session_id = st.session_id
            WHERE st.session_id <> @@SPID ORDER BY at.transaction_begin_time;
            SELECT TOP (10) e.episode_id, e.blocked_since_utc, e.last_seen_utc, e.is_open, e.max_blocked_count, e.head_session_id,
                   e.head_login, e.head_host, e.head_program, e.head_database, e.top_wait_type, LEFT(e.head_sql, 1000) AS head_sql
            FROM mon.BlockingEpisode AS e ORDER BY e.blocked_since_utc DESC;
        END
        ELSE IF @Check IN ('DEADLOCK', 'DEADLOCK_STORM')
            SELECT TOP (20) d.event_utc, d.database_name, d.process_count, d.victim_login, d.victim_host, d.victim_app, d.objects,
                   d.victim_sql, d.survivor_sql, d.deadlock_xml
            FROM mon.Deadlock AS d ORDER BY d.event_utc DESC;
        ELSE IF @Check = 'IOLAT'
        BEGIN
            SELECT DB_NAME(v.database_id) AS database_name, f.name AS file_name, f.type_desc,
                   v.num_of_reads, CONVERT(decimal(12,1), v.io_stall_read_ms * 1.0 / NULLIF(v.num_of_reads, 0)) AS avg_read_ms,
                   v.num_of_writes, CONVERT(decimal(12,1), v.io_stall_write_ms * 1.0 / NULLIF(v.num_of_writes, 0)) AS avg_write_ms
            FROM sys.dm_io_virtual_file_stats(NULL, NULL) AS v
            JOIN sys.master_files AS f ON f.database_id = v.database_id AND f.file_id = v.file_id
            ORDER BY (v.io_stall_read_ms + v.io_stall_write_ms) DESC;
            SELECT TOP (15) qs.total_logical_reads + qs.total_logical_writes AS total_io, qs.execution_count,
                   DB_NAME(t.dbid) AS database_name,
                   LEFT(SUBSTRING(t.text, qs.statement_start_offset / 2 + 1,
                        (CASE qs.statement_end_offset WHEN -1 THEN DATALENGTH(t.text) ELSE qs.statement_end_offset END - qs.statement_start_offset) / 2 + 1), 1000) AS statement
            FROM sys.dm_exec_query_stats AS qs CROSS APPLY sys.dm_exec_sql_text(qs.sql_handle) AS t
            ORDER BY total_io DESC;
        END
        ELSE IF @Check IN ('CPU', 'MEMGRANTS')
        BEGIN
            SELECT TOP (60) c.sample_utc, c.sql_cpu_pct, c.other_cpu_pct FROM mon.CpuSample AS c ORDER BY c.sample_utc DESC;
            SELECT TOP (15) qs.total_worker_time / 1000 AS total_cpu_ms, qs.execution_count,
                   qs.total_worker_time / 1000 / NULLIF(qs.execution_count, 0) AS avg_cpu_ms, DB_NAME(t.dbid) AS database_name,
                   LEFT(SUBSTRING(t.text, qs.statement_start_offset / 2 + 1,
                        (CASE qs.statement_end_offset WHEN -1 THEN DATALENGTH(t.text) ELSE qs.statement_end_offset END - qs.statement_start_offset) / 2 + 1), 1000) AS statement
            FROM sys.dm_exec_query_stats AS qs CROSS APPLY sys.dm_exec_sql_text(qs.sql_handle) AS t
            ORDER BY qs.total_worker_time DESC;
            SELECT g.session_id, g.requested_memory_kb / 1024 AS requested_mb, g.granted_memory_kb / 1024 AS granted_mb,
                   g.wait_time_ms / 1000 AS wait_s, g.dop, DB_NAME(t.dbid) AS database_name, LEFT(t.text, 1000) AS sql_text
            FROM sys.dm_exec_query_memory_grants AS g OUTER APPLY sys.dm_exec_sql_text(g.sql_handle) AS t
            ORDER BY g.requested_memory_kb DESC;
        END
        ELSE IF @Check = 'TEMPDB'
        BEGIN
            SELECT CONVERT(decimal(12,1), SUM(u.unallocated_extent_page_count) * 8 / 1024.0) AS free_mb,
                   CONVERT(decimal(12,1), SUM(u.version_store_reserved_page_count) * 8 / 1024.0) AS version_store_mb,
                   CONVERT(decimal(12,1), SUM(u.user_object_reserved_page_count) * 8 / 1024.0) AS user_objects_mb,
                   CONVERT(decimal(12,1), SUM(u.internal_object_reserved_page_count) * 8 / 1024.0) AS internal_objects_mb
            FROM tempdb.sys.dm_db_file_space_usage AS u;
            SELECT TOP (15) su.session_id, s.login_name, s.host_name, s.program_name,
                   (su.user_objects_alloc_page_count - su.user_objects_dealloc_page_count) * 8 / 1024 AS user_mb,
                   (su.internal_objects_alloc_page_count - su.internal_objects_dealloc_page_count) * 8 / 1024 AS internal_mb
            FROM sys.dm_db_session_space_usage AS su JOIN sys.dm_exec_sessions AS s ON s.session_id = su.session_id
            WHERE su.session_id <> @@SPID
            ORDER BY (su.user_objects_alloc_page_count + su.internal_objects_alloc_page_count) DESC;
            SELECT DB_NAME(v.database_id) AS database_name, CONVERT(decimal(12,1), v.reserved_space_kb / 1024.0) AS version_store_mb
            FROM sys.dm_tran_version_store_space_usage AS v ORDER BY v.reserved_space_kb DESC;
        END
        ELSE IF @Check = 'STORAGE'
        BEGIN
            SELECT DISTINCT vs.volume_mount_point, CONVERT(decimal(19,1), vs.total_bytes / 1073741824.0) AS total_gb,
                   CONVERT(decimal(19,1), vs.available_bytes / 1073741824.0) AS free_gb,
                   CONVERT(decimal(5,1), 100.0 * vs.available_bytes / NULLIF(vs.total_bytes, 0)) AS free_pct
            FROM sys.master_files AS f CROSS APPLY sys.dm_os_volume_stats(f.database_id, f.file_id) AS vs;
            SELECT TOP (20) DB_NAME(f.database_id) AS database_name, f.name, f.type_desc, CONVERT(decimal(19,1), f.size * 8 / 1024.0) AS size_mb
            FROM sys.master_files AS f ORDER BY f.size DESC;
        END
        ELSE IF @Check IN ('AGENT_FAIL', 'JOB_SLA', 'JOB_LONG')
        BEGIN
            /* [5.13.3] running jobs right now: wait, blocker, head blocker, both statements */
            DECLARE @job uniqueidentifier = TRY_CONVERT(uniqueidentifier, SUBSTRING(@IssueKey, CHARINDEX(N':', @IssueKey + N':') + 1, 36));
            SELECT a.job_name, a.session_id, a.step_id, a.status, a.wait_type, a.wait_ms / 1000 AS wait_s, a.wait_resource,
                   a.blocking_session_id, a.head_blocker_session_id, a.head_login, a.head_host, a.head_program, a.head_status,
                   a.head_open_tran, a.head_sql, a.job_sql, a.start_time
            FROM mon.vw_AgentJobSessions AS a
            WHERE @job IS NULL OR a.job_id = @job
            ORDER BY CASE WHEN a.blocking_session_id IS NOT NULL THEN 0 ELSE 1 END, a.wait_ms DESC;
            IF @job IS NOT NULL
                SELECT s.step_id, s.step_name, s.subsystem, s.database_name, LEFT(s.command, 4000) AS command
                FROM msdb.dbo.sysjobsteps AS s WHERE s.job_id = @job ORDER BY s.step_id;
            SELECT TOP (30) j.name AS job_name, h.step_id, h.step_name, msdb.dbo.agent_datetime(h.run_date, h.run_time) AS run_at,
                   h.run_duration, CASE h.run_status WHEN 0 THEN 'FAILED' WHEN 1 THEN 'OK' WHEN 3 THEN 'CANCELLED' ELSE 'OTHER' END AS outcome,
                   LEFT(h.message, 2000) AS message
            FROM msdb.dbo.sysjobhistory AS h JOIN msdb.dbo.sysjobs AS j ON j.job_id = h.job_id
            WHERE h.run_status IN (0, 3) ORDER BY h.instance_id DESC;
            SELECT j.name AS job_name, j.enabled, MAX(msdb.dbo.agent_datetime(h.run_date, h.run_time)) AS last_run,
                   SUM(CASE WHEN h.run_status = 0 AND h.step_id = 0 THEN 1 ELSE 0 END) AS failures_in_history
            FROM msdb.dbo.sysjobs AS j LEFT JOIN msdb.dbo.sysjobhistory AS h ON h.job_id = j.job_id
            GROUP BY j.name, j.enabled ORDER BY j.name;
        END
        ELSE IF @Check = 'RDS_TASKS'
            EXEC msdb.dbo.rds_task_status;
        ELSE IF @Check IN ('ERRORLOG', 'RESTART', 'DB_STATE')
        BEGIN
            SELECT sqlserver_start_time FROM sys.dm_os_sys_info;
            SELECT name, state_desc, user_access_desc, is_read_only FROM sys.databases WHERE @dbid IS NULL OR database_id = @dbid;
            SELECT TOP (50) e.log_utc, e.severity, e.error_number, e.message FROM mon.ErrorLogEvent AS e ORDER BY e.log_utc DESC;
        END
        ELSE IF @Check = 'LOGIN_FAIL'
            SELECT f.login_name, f.client_address, f.reason, SUM(f.failures) AS failures, MAX(f.hour_utc) AS last_hour_utc
            FROM mon.LoginFailure AS f WHERE f.hour_utc >= DATEADD(DAY, -1, SYSUTCDATETIME())
            GROUP BY f.login_name, f.client_address, f.reason ORDER BY failures DESC;
        ELSE IF @Check = 'MAIL'
        BEGIN
            BEGIN TRY EXEC msdb.dbo.sysmail_help_status_sp; END TRY BEGIN CATCH END CATCH;
            SELECT TOP (30) l.log_date, l.event_type, l.mailitem_id, LEFT(l.description, 1000) AS description
            FROM msdb.dbo.sysmail_event_log AS l ORDER BY l.log_id DESC;
            SELECT TOP (20) i.mailitem_id, i.sent_status, i.send_request_date, i.recipients, i.subject
            FROM msdb.dbo.sysmail_allitems AS i WHERE i.sent_status <> 'sent' ORDER BY i.mailitem_id DESC;
        END
        ELSE IF @Check IN ('DRIFT', 'CONFIG')
        BEGIN
            EXEC mon.usp_ShowConfigDrift @OnlyDrift = 0;
            SELECT name, recovery_model_desc, compatibility_level, page_verify_option_desc, is_auto_close_on, is_auto_shrink_on,
                   is_read_committed_snapshot_on, snapshot_isolation_state_desc, user_access_desc, SUSER_SNAME(owner_sid) AS owner_name
            FROM sys.databases WHERE @dbid IS NULL OR database_id = @dbid;
        END
        ELSE IF @Check = 'QSTORE'
        BEGIN
            SET @sql = N'USE ' + QUOTENAME(@Database) + N'; SELECT actual_state_desc, desired_state_desc, readonly_reason,
                         current_storage_size_mb, max_storage_size_mb, stale_query_threshold_days FROM sys.database_query_store_options;';
            IF @dbid IS NOT NULL EXEC sys.sp_executesql @sql;
        END
        ELSE IF @Check = 'OLA_LOG'
            SELECT TOP (30) o.database_name, o.command_type, o.start_utc, o.end_utc, o.error_number, o.error_message
            FROM mon.OlaCommand AS o WHERE ISNULL(o.error_number, 0) <> 0 ORDER BY o.start_utc DESC;
        ELSE
            SELECT component_name, last_success_utc, consecutive_failures, last_error_message FROM mon.ComponentStatus
            ORDER BY consecutive_failures DESC, component_name;
    END TRY
    BEGIN CATCH
        SET @msg = ERROR_MESSAGE();
        SELECT N'Diagnosis query failed' AS note, @msg AS error_message;
    END CATCH;
END;
GO

/* =============================================================================
   SECTION 15  -  EMAIL STATISTICS + SELF-TEST + RELEASE GATE   [rev 5.4]
   ============================================================================= */
USE [OPS];
GO

/*
   How often does the monitor (and everything else on this server) send email?
     EXEC OPS.mon.usp_ShowEmailStats;              -- last 30 days
     EXEC OPS.mon.usp_ShowEmailStats @Days = 7;
   Result sets:
     1) MON emails per day: alerts / digests / heartbeats / skipped digests / failures / size
     2) MON emails per type over the period (count, per-day average, first / last)
     3) last 100 MON emails (subject, recipients, result)
     4) ALL Database Mail on this server per day, split MON vs other senders (legacy OPS.monitor, jobs, apps)
     5) ALL Database Mail on this server by subject (top 50) - who sends the most
*/
CREATE OR ALTER PROCEDURE mon.usp_ShowEmailStats
    @Days int = 30
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @tz nvarchar(100) = ISNULL(mon.fn_Setting('display_time_zone'), N'Eastern Standard Time');
    DECLARE @since datetime2(0) = DATEADD(DAY, -@Days, SYSUTCDATETIME());
    DECLARE @n_days decimal(9,2) = CASE WHEN @Days < 1 THEN 1 ELSE @Days END;

    /* 1) per day */
    SELECT CONVERT(date, mon.fn_UtcToLocal(n.created_utc, @tz)) AS [Day (local)],
           SUM(CASE WHEN n.send_ok = 1 THEN 1 ELSE 0 END)                                              AS [Emails sent],
           SUM(CASE WHEN n.notification_type = 'ALERT' AND n.send_ok = 1 THEN 1 ELSE 0 END)            AS [Alerts],
           SUM(CASE WHEN n.notification_type = 'DIGEST' AND n.send_ok = 1 THEN 1 ELSE 0 END)           AS [Digests],
           SUM(CASE WHEN n.notification_type = 'HEARTBEAT' AND n.send_ok = 1 THEN 1 ELSE 0 END)        AS [Heartbeats],
           SUM(CASE WHEN n.notification_type NOT IN ('ALERT', 'DIGEST', 'HEARTBEAT', 'DIGEST_SKIPPED')
                     AND n.send_ok = 1 THEN 1 ELSE 0 END)                                              AS [Other],
           SUM(CASE WHEN n.notification_type = 'DIGEST_SKIPPED' THEN 1 ELSE 0 END)                     AS [Digest skipped (no change)],
           SUM(CASE WHEN n.send_ok = 0 THEN 1 ELSE 0 END)                                              AS [Send failures],
           MAX(n.body_kb)                                                                              AS [Largest KB]
    FROM mon.Notification AS n
    WHERE n.created_utc >= @since
    GROUP BY CONVERT(date, mon.fn_UtcToLocal(n.created_utc, @tz))
    ORDER BY [Day (local)] DESC;

    /* 2) per type */
    SELECT n.notification_type AS [Type],
           SUM(CASE WHEN n.send_ok = 1 THEN 1 ELSE 0 END) AS [Sent],
           SUM(CASE WHEN n.send_ok = 0 THEN 1 ELSE 0 END) AS [Failed],
           COUNT(*) AS [Logged],
           CONVERT(decimal(9,2), COUNT(*) / @n_days) AS [Per day (avg)],
           mon.fn_UtcToLocal(MIN(n.created_utc), @tz) AS [First (local)],
           mon.fn_UtcToLocal(MAX(n.created_utc), @tz) AS [Last (local)]
    FROM mon.Notification AS n
    WHERE n.created_utc >= @since
    GROUP BY n.notification_type
    ORDER BY [Logged] DESC;

    /* 3) last 100 */
    SELECT TOP (100)
           mon.fn_UtcToLocal(n.created_utc, @tz) AS [Time (local)], n.notification_type AS [Type],
           CASE WHEN n.notification_type = 'DIGEST_SKIPPED' THEN 'not sent (no change)'
                WHEN n.send_ok = 1 THEN 'sent' WHEN n.send_ok = 0 THEN 'FAILED' ELSE '?' END AS [Result],
           n.subject AS [Subject], n.recipients AS [Recipients], n.change_count AS [Changes],
           n.active_critical AS [Open CRITICAL], n.active_warning AS [Open WARNING], n.body_kb AS [KB],
           n.mailitem_id AS [Mailitem id], n.error_message AS [Error]
    FROM mon.Notification AS n
    WHERE n.created_utc >= @since
    ORDER BY n.notification_id DESC;

    /* 4) + 5) every Database Mail item on the server (RDS function or msdb view) */
    CREATE TABLE #M (mailitem_id int, subject nvarchar(510), recipients nvarchar(max), sent_status nvarchar(20),
                     send_request_date datetime, sent_date datetime NULL);
    BEGIN TRY
        IF OBJECT_ID(N'msdb.dbo.rds_fn_sysmail_allitems') IS NOT NULL
            EXEC sys.sp_executesql N'INSERT #M SELECT mailitem_id, subject, recipients, CONVERT(nvarchar(20), sent_status), send_request_date, sent_date
                                      FROM msdb.dbo.rds_fn_sysmail_allitems() WHERE send_request_date >= DATEADD(DAY, -@d, GETDATE());',
                                   N'@d int', @d = @Days;
        ELSE
            EXEC sys.sp_executesql N'INSERT #M SELECT mailitem_id, subject, recipients, CONVERT(nvarchar(20), sent_status), send_request_date, sent_date
                                      FROM msdb.dbo.sysmail_allitems WHERE send_request_date >= DATEADD(DAY, -@d, GETDATE());',
                                   N'@d int', @d = @Days;
    END TRY
    BEGIN CATCH
        PRINT CONCAT(N'Database Mail history not readable: ', ERROR_MESSAGE());
    END CATCH;

    SELECT CONVERT(date, m.send_request_date) AS [Day (server time)],
           COUNT(*) AS [All mail items],
           SUM(CASE WHEN x.is_mon = 1 THEN 1 ELSE 0 END) AS [From MON],
           SUM(CASE WHEN x.is_mon = 0 THEN 1 ELSE 0 END) AS [From others (OPS.monitor rev 4, jobs, apps)],
           SUM(CASE WHEN m.sent_status = N'sent' THEN 1 ELSE 0 END) AS [Sent],
           SUM(CASE WHEN m.sent_status = N'failed' THEN 1 ELSE 0 END) AS [Failed],
           SUM(CASE WHEN m.sent_status IN (N'unsent', N'retrying') THEN 1 ELSE 0 END) AS [Unsent / retrying]
    FROM #M AS m
    CROSS APPLY (SELECT CASE WHEN EXISTS (SELECT 1 FROM mon.Notification AS n WHERE n.mailitem_id = m.mailitem_id)
                             THEN 1 ELSE 0 END AS is_mon) AS x
    GROUP BY CONVERT(date, m.send_request_date)
    ORDER BY [Day (server time)] DESC;

    SELECT TOP (50)
           CASE WHEN x.is_mon = 1 THEN 'MON' ELSE 'other' END AS [Sender],
           LEFT(m.subject, CASE WHEN CHARINDEX(N'|', m.subject) > 0 THEN CHARINDEX(N'|', m.subject) - 1 ELSE 80 END) AS [Subject (family)],
           COUNT(*) AS [Emails],
           CONVERT(decimal(9,2), COUNT(*) / @n_days) AS [Per day (avg)],
           SUM(CASE WHEN m.sent_status = N'failed' THEN 1 ELSE 0 END) AS [Failed],
           MAX(m.send_request_date) AS [Last (server time)],
           MAX(LEFT(m.recipients, 200)) AS [Recipients (sample)]
    FROM #M AS m
    CROSS APPLY (SELECT CASE WHEN EXISTS (SELECT 1 FROM mon.Notification AS n WHERE n.mailitem_id = m.mailitem_id)
                             THEN 1 ELSE 0 END AS is_mon) AS x
    GROUP BY CASE WHEN x.is_mon = 1 THEN 'MON' ELSE 'other' END,
             LEFT(m.subject, CASE WHEN CHARINDEX(N'|', m.subject) > 0 THEN CHARINDEX(N'|', m.subject) - 1 ELSE 80 END)
    ORDER BY [Emails] DESC;
END;
GO

/*
   Self-test: is the installed monitor complete and consistent?
     EXEC OPS.mon.usp_SelfTest;               -- safe any time (does not touch running code)
     EXEC OPS.mon.usp_SelfTest @Deep = 1;     -- also re-validates every procedure/function (installer uses this;
                                              -- run it only while the engine is paused, it recompiles modules)
   One row per check: OK / WARN / ERROR. Errors block the release gate.
*/
CREATE OR ALTER PROCEDURE mon.usp_SelfTest
    @Deep       bit = 0,
    @Since      datetime2(0) = NULL,      /* server time: objects created since then must all be in [mon] */
    @Quiet      bit = 0,
    @Print      bit = 0,                  /* [5.8] also PRINT every ERROR / WARN row (visible in the SSMS Messages tab) */
    @Errors     int = NULL OUTPUT,
    @Warnings   int = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    CREATE TABLE #T (seq int IDENTITY(1,1), check_name nvarchar(100), object_name nvarchar(300) NULL,
                     result varchar(5), detail nvarchar(2000) NULL);
    DECLARE @name nvarchar(300), @type char(2), @sql nvarchar(max);

    /* 1. Required core objects */
    INSERT #T(check_name, object_name, result, detail)
    SELECT N'Required object', r.n,
           CASE WHEN OBJECT_ID(r.n) IS NULL THEN 'ERROR' ELSE 'OK' END,
           CASE WHEN OBJECT_ID(r.n) IS NULL THEN N'missing - re-run the installer' END
    FROM (VALUES (N'mon.Setting'), (N'mon.DatabasePolicy'), (N'mon.DatabaseCheck'), (N'mon.ServerCheck'), (N'mon.CheckCatalog'),
                 (N'mon.CheckChangeLog'), (N'mon.Issue'), (N'mon.IssueChange'), (N'mon.IssueMute'), (N'mon.Notification'),
                 (N'mon.ComponentStatus'), (N'mon.EngineRun'), (N'mon.DatabaseStatus'), (N'mon.BackupStatus'),
                 (N'mon.BackupInventoryDaily'), (N'mon.OlaCommand'), (N'mon.OlaSource'), (N'mon.ReleaseHistory'),
                 (N'mon.vw_BackupHealth'), (N'mon.vw_BackupRetention'), (N'mon.vw_ActiveIssues'),
                 (N'mon.fn_IsCheckEnabled'), (N'mon.fn_Setting'), (N'mon.fn_SettingInt'),
                 (N'mon.usp_EngineLoop'), (N'mon.usp_RunHourly'), (N'mon.usp_EvaluateIssues'), (N'mon.usp_SendAlerts'),
                 (N'mon.usp_SendAlertsCore'), (N'mon.usp_SendDailyDigest'), (N'mon.usp_CloseDisabledIssues'),
                 (N'mon.usp_SetCheck'), (N'mon.usp_ShowChecks'), (N'mon.usp_ShowBackupRetention'),
                 (N'mon.usp_ShowOlaLog'), (N'mon.usp_ShowEmailStats'),
                 (N'mon.usp_SendSummary'), (N'mon.usp_RunScheduledEmails'), (N'mon.usp_AckIssue'), (N'mon.usp_ResolveIssue'), (N'mon.usp_ShowDataRetention'),
                 (N'mon.TempdbSample'), (N'mon.TempdbDaily'), (N'mon.RcsiCutover'), (N'mon.usp_CollectTempdb'), (N'mon.usp_SnapshotTempdbDaily'),
                 (N'mon.usp_SendTempdbReport'), (N'mon.usp_RunTempdbReport'), (N'mon.FileStatsRecent'), (N'mon.usp_SetRcsiCutover'), (N'mon.usp_ShowTempdb'),
                 (N'mon.DdlEvent'), (N'mon.usp_CollectDdlEvents'), (N'mon.usp_ShowDdlEvents'), (N'mon.usp_EnsureDdlCapture'), (N'mon.SelfHealLog'), (N'mon.usp_SelfHeal'), (N'mon.usp_ShowConfigDrift'),
                 (N'mon.usp_SaveDdlEvents'), (N'mon.usp_SnapshotObjects'), (N'mon.ObjectSnapshot'),
                 (N'mon.Runbook'), (N'mon.usp_Diagnose'), (N'mon.vw_AgentJobSessions')) AS r(n);

    /* 2. Every view in [mon] binds (cheap, no side effects) */
    DECLARE v CURSOR LOCAL FAST_FORWARD FOR
        SELECT QUOTENAME(s.name) + N'.' + QUOTENAME(o.name)
        FROM sys.objects AS o JOIN sys.schemas AS s ON s.schema_id = o.schema_id
        WHERE s.name = N'mon' AND o.type = 'V' ORDER BY o.name;
    OPEN v; FETCH NEXT FROM v INTO @name;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        BEGIN TRY
            SET @sql = N'SELECT TOP (0) * INTO #x FROM ' + @name + N';';
            EXEC sys.sp_executesql @sql;
            INSERT #T(check_name, object_name, result) VALUES (N'View binds', @name, 'OK');
        END TRY
        BEGIN CATCH
            INSERT #T(check_name, object_name, result, detail) VALUES (N'View binds', @name, 'ERROR', ERROR_MESSAGE());
        END CATCH;
        FETCH NEXT FROM v INTO @name;
    END;
    CLOSE v; DEALLOCATE v;

    /* 3. References to [mon] objects that do not exist */
    INSERT #T(check_name, object_name, result, detail)
    SELECT DISTINCT N'Broken reference', QUOTENAME(SCHEMA_NAME(o.schema_id)) + N'.' + QUOTENAME(o.name), 'ERROR',
           CONCAT(N'references missing object mon.', d.referenced_entity_name)
    FROM sys.sql_expression_dependencies AS d
    JOIN sys.objects AS o ON o.object_id = d.referencing_id
    WHERE SCHEMA_NAME(o.schema_id) = N'mon'
      AND d.referenced_schema_name = N'mon'
      AND d.referenced_database_name IS NULL
      AND d.referenced_id IS NULL
      AND d.referenced_entity_name NOT LIKE N'#%';

    /* 4. Deep: re-validate procedures / functions / triggers (column-level binding). Only while the engine is paused. */
    IF @Deep = 1
    BEGIN
        DECLARE m CURSOR LOCAL FAST_FORWARD FOR
            SELECT QUOTENAME(s.name) + N'.' + QUOTENAME(o.name), o.type
            FROM sys.objects AS o JOIN sys.schemas AS s ON s.schema_id = o.schema_id
            WHERE s.name = N'mon' AND o.type IN ('P', 'FN', 'IF', 'TF', 'TR')
              AND o.object_id <> @@PROCID
            ORDER BY CASE WHEN o.type IN ('FN', 'IF', 'TF') THEN 1 ELSE 2 END, o.name;
        OPEN m; FETCH NEXT FROM m INTO @name, @type;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            BEGIN TRY
                EXEC sys.sp_refreshsqlmodule @name = @name;
            END TRY
            BEGIN CATCH
                INSERT #T(check_name, object_name, result, detail) VALUES (N'Module compiles', @name, 'ERROR', ERROR_MESSAGE());
            END CATCH;
            FETCH NEXT FROM m INTO @name, @type;
        END;
        CLOSE m; DEALLOCATE m;
        IF NOT EXISTS (SELECT 1 FROM #T WHERE check_name = N'Module compiles')
            INSERT #T(check_name, object_name, result, detail)
            SELECT N'Module compiles', N'(all procedures / functions / triggers)', 'OK',
                   CONCAT(COUNT(*), N' modules validated')
            FROM sys.objects WHERE SCHEMA_NAME(schema_id) = N'mon' AND type IN ('P', 'FN', 'IF', 'TF', 'TR');
    END;

    /* 5. Nothing created outside [mon] by this release (OPS database) */
    IF @Since IS NOT NULL
        INSERT #T(check_name, object_name, result, detail)
        SELECT N'Created outside [mon]', QUOTENAME(SCHEMA_NAME(o.schema_id)) + N'.' + QUOTENAME(o.name), 'ERROR',
               CONCAT(o.type_desc, N' created ', CONVERT(varchar(19), o.create_date, 120))
        FROM sys.objects AS o
        WHERE o.create_date >= @Since AND o.is_ms_shipped = 0
          AND SCHEMA_NAME(o.schema_id) <> N'mon'
          AND o.parent_object_id = 0;
    IF NOT EXISTS (SELECT 1 FROM #T WHERE check_name = N'Created outside [mon]')
        INSERT #T(check_name, object_name, result, detail)
        VALUES (N'Created outside [mon]', N'OPS database', 'OK',
                CASE WHEN @Since IS NULL THEN N'not checked (no @Since)' ELSE N'no object outside schema mon' END);

    /* 6. SQL Agent jobs */
    BEGIN TRY
        INSERT #T(check_name, object_name, result, detail)
        SELECT N'Agent job', j.n,
               CASE WHEN sj.job_id IS NULL THEN 'ERROR' WHEN sj.enabled = 0 THEN 'WARN'
                    WHEN NOT EXISTS (SELECT 1 FROM msdb.dbo.sysjobschedules AS js
                                     JOIN msdb.dbo.sysschedules AS sc ON sc.schedule_id = js.schedule_id
                                     WHERE js.job_id = sj.job_id AND sc.enabled = 1) THEN 'ERROR'
                    ELSE 'OK' END,
               CASE WHEN sj.job_id IS NULL THEN N'job missing'
                    WHEN sj.enabled = 0 THEN N'job disabled'
                    WHEN NOT EXISTS (SELECT 1 FROM msdb.dbo.sysjobschedules AS js
                                     JOIN msdb.dbo.sysschedules AS sc ON sc.schedule_id = js.schedule_id
                                     WHERE js.job_id = sj.job_id AND sc.enabled = 1) THEN N'no enabled schedule' END
        FROM (VALUES (N'MON - Engine'), (N'MON - Digest & Watchdog')) AS j(n)
        LEFT JOIN msdb.dbo.sysjobs AS sj ON sj.name = j.n;
    END TRY
    BEGIN CATCH
        INSERT #T(check_name, object_name, result, detail) VALUES (N'Agent job', N'msdb', 'WARN', ERROR_MESSAGE());
    END CATCH;

    /* 7. Required settings */
    INSERT #T(check_name, object_name, result, detail)
    SELECT N'Setting', r.n,
           CASE WHEN NULLIF(LTRIM(s.setting_value), N'') IS NULL THEN 'ERROR' ELSE 'OK' END,
           CASE WHEN s.setting_name IS NULL THEN N'missing' WHEN NULLIF(LTRIM(s.setting_value), N'') IS NULL THEN N'empty' END
    FROM (VALUES (N'mail_profile'), (N'alert_recipients'), (N'report_recipients'), (N'display_time_zone'), (N'engine_enabled')) AS r(n)
    LEFT JOIN mon.Setting AS s ON s.setting_name = r.n;

    /* 8. Database Mail profile exists */
    BEGIN TRY
        DECLARE @profile sysname = mon.fn_Setting('mail_profile');
        IF EXISTS (SELECT 1 FROM msdb.dbo.sysmail_profile WHERE name = @profile)
            INSERT #T(check_name, object_name, result) VALUES (N'Database Mail profile', @profile, 'OK');
        ELSE
            INSERT #T(check_name, object_name, result, detail) VALUES (N'Database Mail profile', @profile, 'ERROR', N'profile not found in msdb.dbo.sysmail_profile');
    END TRY
    BEGIN CATCH
        INSERT #T(check_name, object_name, result, detail) VALUES (N'Database Mail profile', @profile, 'WARN', ERROR_MESSAGE());
    END CATCH;

    /* 9. Every catalog check has a matrix column / server row */
    INSERT #T(check_name, object_name, result, detail)
    SELECT N'Check catalog', c.check_code, 'ERROR',
           CASE WHEN c.scope = 'DATABASE' THEN CONCAT(N'column mon.DatabaseCheck.', c.column_name, N' missing')
                ELSE N'row missing in mon.ServerCheck' END
    FROM mon.CheckCatalog AS c
    WHERE (c.scope = 'DATABASE' AND c.column_name IS NOT NULL AND COL_LENGTH(N'mon.DatabaseCheck', c.column_name) IS NULL)
       OR (c.scope = 'SERVER' AND NOT EXISTS (SELECT 1 FROM mon.ServerCheck AS s WHERE s.check_code = c.check_code));
    IF NOT EXISTS (SELECT 1 FROM #T WHERE check_name = N'Check catalog')
        INSERT #T(check_name, object_name, result) VALUES (N'Check catalog', N'(all checks)', 'OK');

    /* 10. Collector health (informational) */
    INSERT #T(check_name, object_name, result, detail)
    SELECT N'Collector', c.component_name, 'WARN', LEFT(CONCAT(c.consecutive_failures, N' consecutive failures: ', c.last_error_message), 2000)
    FROM mon.ComponentStatus AS c
    WHERE c.consecutive_failures > 0;

    SELECT @Errors = SUM(CASE WHEN result = 'ERROR' THEN 1 ELSE 0 END),
           @Warnings = SUM(CASE WHEN result = 'WARN' THEN 1 ELSE 0 END)
    FROM #T;
    SELECT @Errors = ISNULL(@Errors, 0), @Warnings = ISNULL(@Warnings, 0);

    IF @Print = 1
    BEGIN
        DECLARE @line nvarchar(4000);
        DECLARE pr CURSOR LOCAL FAST_FORWARD FOR
            SELECT CONCAT(N'  ', result, N'  ', check_name, N' - ', ISNULL(object_name, N''), CASE WHEN detail IS NOT NULL THEN CONCAT(N': ', detail) ELSE N'' END)
            FROM #T WHERE result <> 'OK'
            ORDER BY CASE result WHEN 'ERROR' THEN 0 ELSE 1 END, seq;
        OPEN pr; FETCH NEXT FROM pr INTO @line;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            PRINT @line;
            FETCH NEXT FROM pr INTO @line;
        END;
        CLOSE pr; DEALLOCATE pr;
    END;

    IF @Quiet = 0
        SELECT result AS [Result], check_name AS [Check], object_name AS [Object], detail AS [Detail]
        FROM #T
        ORDER BY CASE result WHEN 'ERROR' THEN 0 WHEN 'WARN' THEN 1 ELSE 2 END, seq;
    ELSE
        SELECT result AS [Result], check_name AS [Check], object_name AS [Object], detail AS [Detail]
        FROM #T WHERE result <> 'OK'
        ORDER BY CASE result WHEN 'ERROR' THEN 0 ELSE 1 END, seq;
END;
GO

/* =============================================================================
   RELEASE GATE: self-test, then resume the engine only if everything is valid.
   ============================================================================= */
DECLARE @rid int, @since datetime2(0), @prev_engine nvarchar(20), @version varchar(20), @e int, @w int;
/* [5.6.3] this install's own row (set at the start of the script); fallback: newest INSTALLING row */
SET @rid = TRY_CONVERT(int, SESSION_CONTEXT(N'mon_release_id'));
IF @rid IS NULL OR NOT EXISTS (SELECT 1 FROM mon.ReleaseHistory WHERE release_id = @rid)
    SELECT TOP (1) @rid = release_id FROM mon.ReleaseHistory WHERE status = 'INSTALLING' ORDER BY release_id DESC;
SELECT @since = started_server_time, @prev_engine = prev_engine_enabled, @version = version
FROM mon.ReleaseHistory WHERE release_id = @rid;

PRINT N'Self-test (every ERROR / WARN row is also listed in the result set above):';
EXEC mon.usp_SelfTest @Deep = 1, @Since = @since, @Quiet = 1, @Print = 1, @Errors = @e OUTPUT, @Warnings = @w OUTPUT;

/* [5.11.1] a batch that failed to compile never ran: do not report such an install as passed */
IF ISNULL(TRY_CONVERT(int, SESSION_CONTEXT(N'mon_initial_ok')), 0) <> 1
BEGIN
    UPDATE mon.ReleaseHistory SET status = 'FAILED', finished_utc = SYSUTCDATETIME(), selftest_errors = @e, selftest_warnings = @w,
           notes = N'Initial-collection batch did not complete (see the Msg lines in the installer output). Engine left paused; fix and re-run the installer.'
    WHERE release_id = @rid;
    RAISERROR(N'MON %s install FAILED: the initial-collection batch did not complete (look for red Msg lines above). The engine stays PAUSED (engine_enabled = 0); fix the error and re-run the installer.', 16, 1, @version);
END
ELSE IF @e = 0
BEGIN
    UPDATE mon.Setting SET setting_value = ISNULL(@prev_engine, N'1') WHERE setting_name = 'engine_enabled';
    UPDATE mon.ReleaseHistory SET status = 'COMPLETED', finished_utc = SYSUTCDATETIME(), selftest_errors = @e, selftest_warnings = @w
    WHERE release_id = @rid;
    PRINT CONCAT(N'MON ', @version, N' installed: self-test passed (', @w, N' warning(s)). Engine resumed (engine_enabled = ',
                 ISNULL(@prev_engine, N'1'), N'); next run within 1 minute.');
END
ELSE
BEGIN
    UPDATE mon.ReleaseHistory SET status = 'FAILED', finished_utc = SYSUTCDATETIME(), selftest_errors = @e, selftest_warnings = @w,
           notes = N'Self-test failed: engine left paused. Fix the errors listed by EXEC OPS.mon.usp_SelfTest @Deep = 1; and re-run the installer.'
    WHERE release_id = @rid;
    RAISERROR(N'MON %s install FAILED the self-test (%d error(s)). The engine stays PAUSED (engine_enabled = 0) so the previous alerts are not replaced by a broken version. The ERROR rows are printed above in this Messages tab (and in the Results tab); fix them and re-run the installer. Typical on a new instance: Database Mail profile missing (UPDATE OPS.mon.Setting SET setting_value = N''<profile>'' WHERE setting_name = ''mail_profile'').', 16, 1, @version, @e);
END;
GO

SELECT TOP (10) release_id, version, status, started_utc, finished_utc, prev_version, installed_by, host_name,
       selftest_errors, selftest_warnings, notes
FROM mon.ReleaseHistory ORDER BY release_id DESC;
GO

SET NOEXEC OFF;   /* [5.11] the session is usable again even when a pre-flight check stopped the script */
GO
