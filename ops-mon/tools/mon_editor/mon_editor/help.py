"""[2.0] Help page: what OPS.mon watches, what every check / counter / setting means, what to do.

The page is built from static text (below) plus, when connected, the live mon.CheckCatalog and
mon.Setting rows of the server - so thresholds and descriptions always match the installed version.
"""
from __future__ import annotations

import html

from .db import ResultSet

# check code -> (what it measures, why it matters, what to do)
CHECK_GUIDE: dict[str, tuple[str, str, str]] = {
    "MONITORED": ("Master switch per database.", "OFF hides a database from every check.",
                  "Turn OFF for restore copies, scratch and decommissioned databases instead of muting their alerts."),
    "FULL": ("Age of the last FULL backup (msdb history + RDS native backup tasks) vs the SLA.",
             "No recent full backup = a long restore chain or no restore point at all.",
             "Check the backup job / RDS task, free space on the backup target, and the job history."),
    "DIFF": ("Age of the last DIFF (or FULL) backup vs the SLA. Global switch diff_backup_enabled.",
             "Bounds the number of log backups a restore has to replay.",
             "Leave OFF when your strategy is FULL + LOG only (RDS automated backups)."),
    "LOG": ("Age of the last LOG backup vs the SLA; broken log chain. FULL / BULK_LOGGED recovery only.",
            "Without log backups the log keeps growing and point-in-time restore is not possible.",
            "Run the log backup job; after a break in the chain take a FULL backup. SIMPLE databases show n/a."),
    "RETENTION": ("Days of backup history vs the target (per database override); LOG chain breaks.",
                  "You can only restore as far back as the oldest backup you still have. A LOG chain break (LSN) after "
                  "the newest FULL means no point-in-time restore until the next FULL (status GAPS, CRITICAL).",
                  "GAPS: take a FULL backup now. Slow intervals and breaks closed by a later FULL are shown as history "
                  "only - nothing to fix. SHORT / POLICY: fix the cleanup / lifecycle policy or lower the target on purpose."),
    "CHECKDB": ("Age of the last known good DBCC CHECKDB (DBCC DBINFO / Ola CommandLog).",
                "Corruption found late can be older than every backup you still have.",
                "Schedule CHECKDB at least weekly (Ola DatabaseIntegrityCheck); on RDS also check it ran without errors."),
    "LOGUSED": ("Transaction log used % with the log_reuse_wait reason.",
                "A full log stops every write in the database (error 9002).",
                "Act on the reason: LOG_BACKUP = run a log backup; ACTIVE_TRANSACTION = find the open transaction "
                "(Issues / OPENTRAN); REPLICATION / AVAILABILITY_REPLICA = the reader is behind."),
    "VLF": ("Number of virtual log files.", "Thousands of VLFs slow recovery, restores and log backups.",
            "Shrink the log in a quiet window and grow it back in large fixed steps (e.g. 8 GB), fix autogrowth."),
    "FILEMAX": ("Data / log file size vs its MAXSIZE.", "At MAXSIZE the file cannot grow: inserts fail.",
                "Raise MAXSIZE (or UNLIMITED) or add a file; on RDS check allocated storage too."),
    "DRIFT": ("Recovery model, compatibility level, owner, page verify, RCSI, read-only ... vs the accepted baseline.",
              "Unplanned configuration changes break backups, plans and security.",
              "If the change was intended: EXEC mon.usp_AcceptConfigBaseline; otherwise revert it. "
              "The DDL changes tab shows who changed it."),
    "CONFIG": ("AUTO_CLOSE / AUTO_SHRINK ON, PAGE_VERIFY not CHECKSUM.", "Known performance / corruption-detection problems.",
               "ALTER DATABASE ... SET AUTO_CLOSE OFF, AUTO_SHRINK OFF, PAGE_VERIFY CHECKSUM."),
    "QSTORE": ("Query Store switched itself to READ_ONLY (size limit).", "No new plans are captured - regressions go unseen.",
               "Raise MAX_STORAGE_SIZE_MB or lower retention, then SET QUERY_STORE (OPERATION_MODE = READ_WRITE)."),
    "BLOCKING": ("Blocking episode longer than blocking_alert_minutes (sampled every 30 s).",
                 "Users wait; long chains end in timeouts.",
                 "The alert names the head blocker (session, login, host, statement). Ask the owner, then KILL if needed. "
                 "Repeated chains: index the blocked query, shorten transactions, consider RCSI."),
    "LONGQ": ("Requests running longer than long_query_warn / crit minutes.", "Hold locks, memory and log space.",
              "Check the plan (sp_WhoIsActive @get_plans = 1); Agent job steps are excluded by default."),
    "OPENTRAN": ("Open transactions older than open_tran_warn / crit minutes (also idle 'sleeping' ones).",
                 "Block others, keep the log and the tempdb version store from being cleaned.",
                 "Find the session in the alert; often an application that forgot COMMIT. KILL rolls it back."),
    "DEADLOCK": ("Each deadlock from the system_health session.", "One transaction was rolled back (error 1205).",
                 "Look at the graph objects; consistent access order and covering indexes fix most."),
    "IOLAT": ("Average read or write latency of a database file >= io_latency_warn_ms, sustained io_pressure_minutes.",
              "Slow storage makes everything slow; on RDS usually IOPS / throughput limits or burst balance.",
              "Check CloudWatch (ReadLatency, WriteLatency, DiskQueueDepth, BurstBalance) and the workload at that time."),
    "DB_STATE": ("Database not ONLINE, SINGLE_USER, or dropped.", "Applications cannot connect.",
                 "RECOVERY_PENDING / SUSPECT: check the error log and storage before anything else."),
    "AGENT_FAIL": ("A SQL Agent job failed or was cancelled.", "ETL, backups and maintenance may not have run.",
                   "Open the job history; the alert shows the failing step. Re-mailed every jobfail_reminder_minutes until fixed."),
    "JOB_SLA": ("Maintenance / backup jobs: hours since the last success, disabled, missing.", "Silent maintenance gaps.",
                "Re-enable or re-create the job; Ola jobs only when ola_enabled = 1."),
    "JOB_LONG": ("Running job far longer than its 30-day median (job_duration_factor).", "Stuck or slowed jobs.",
                 "Check blocking and waits of the job's session."),
    "RDS_TASKS": ("RDS native backup / restore task failed, cancelled or stuck.", "Native .bak exports missing.",
                  "EXEC msdb.dbo.rds_task_status; check the S3 bucket / IAM role / KMS key."),
    "ERRORLOG": ("High-signal error log entries: 823/824/825 (I/O, corruption), 9002 (log full), 17883 (scheduler), severity 20+.",
                 "Usually the first sign of corruption or a crash.", "823/824: run CHECKDB now and check storage."),
    "LOGIN_FAIL": ("Failed logins per hour above failed_login_warn_per_hour.", "Wrong passwords after a rotation, or an attack.",
                   "The digest lists logins and client addresses. After a secret rotation update the application config."),
    "DEADLOCK_STORM": ("Many deadlocks in one hour.", "An application pattern is broken.", "See DEADLOCK."),
    "CPU": ("SQL Server CPU, 15-minute average.", "Everything queues behind CPU.",
            "Top CPU queries (Query Store / sys.dm_exec_query_stats); also check the RDS instance class."),
    "MEMGRANTS": ("Memory grants pending in consecutive samples.", "Queries wait for memory before they can even start.",
                  "Large sorts / hashes: fix estimates (statistics), add indexes, or add memory."),
    "TEMPDB": ("tempdb used % of allocated space.", "A full tempdb fails sorts, version store and #tables server-wide.",
               "The daily tempdb check mail names the consumer (session, version store, internal objects)."),
    "STORAGE": ("Free space of SQL-visible volumes.", "A full volume stops writes.",
                "Increase RDS allocated storage (or enable storage autoscaling) / clean up."),
    "RESTART": ("SQL Server restarted or failed over (Multi-AZ).", "Caches are cold; check why it restarted.",
                "RDS events in the console tell the reason (maintenance, failover, reboot)."),
    "MAIL": ("Database Mail items failed or stuck unsent.", "You may be missing alerts.",
             "msdb.dbo.sysmail_event_log has the SMTP error. Emails tab > Mail setup, Doctor > Fix."),
    "OLA_LOG": ("Failed commands in Ola Hallengren dbo.CommandLog.", "Backups / CHECKDB / index jobs partly failed.",
                "The Ola CommandLog tab lists every failed command with the error."),
}

COUNTERS: list[tuple[str, str]] = [
    ("Log used %", "Percent of the transaction log in use (sys.dm_db_log_space_usage). Grows until a log backup "
                   "(FULL recovery) or a checkpoint (SIMPLE) frees space - log_reuse_wait_desc says what it waits for."),
    ("log_reuse_wait", "NOTHING = fine; LOG_BACKUP = needs a log backup; ACTIVE_TRANSACTION = an open transaction; "
                       "CHECKPOINT; REPLICATION; AVAILABILITY_REPLICA; ACTIVE_BACKUP_OR_RESTORE."),
    ("VLF count", "Virtual log files inside the log (sys.dm_db_log_info). Many small growths = many VLFs."),
    ("I/O latency (ms per I/O)", "io_stall_read_ms / num_of_reads (and writes) between two samples of "
                                 "sys.dm_io_virtual_file_stats. Under 10 ms is good, 20-50 ms noticeable, 200+ ms = pressure."),
    ("CPU %", "SQL Server process CPU from the scheduler monitor ring buffer, averaged over 15 minutes."),
    ("Memory grants pending", "Requests waiting for a workspace memory grant (sys.dm_exec_query_memory_grants)."),
    ("Blocking episode", "A chain with the same head blocker seen in consecutive 30-second samples; duration = first to last sample."),
    ("Version store", "Row versions in tempdb for RCSI / snapshot / online index / triggers. Cleaned only after the "
                      "oldest transaction that may need them ends - a long open transaction makes it grow."),
    ("Heartbeat", "MON - Engine writes a heartbeat every sample (30 s). Stale heartbeat = the engine is not running."),
    ("Issue states", "NEW (not acknowledged) -> ACKNOWLEDGED (owner on it, no reminders) / MUTED (silenced for N hours) "
                     "-> RESOLVED (condition gone for resolve_grace_minutes) or EXPIRED (events older than event_lookback_hours)."),
    ("Change-only alerts", "A mail is sent only when an issue opens, escalates or resolves - never for the same state twice "
                           "(except reminders you switch on)."),
]

EMAILS: list[tuple[str, str]] = [
    ("Alert", "Immediate, change-only: opened / escalated / resolved issues at or above alert_min_severity. To alert_recipients."),
    ("Daily report (full)", "Everything open, what changed since the last report, backups, jobs, capacity. To report_recipients."),
    ("Daily summary", "Short all-good mail when nothing is open (daily_email_mode = AUTO). To summary_recipients."),
    ("tempdb check", "Only when yesterday had a tempdb finding that needs attention. To tempdb_report_recipients."),
    ("Heartbeat", "Weekly proof of life on heartbeat_weekday even when nothing changed."),
]


def _esc(v) -> str:
    return html.escape("" if v is None else str(v))


def build_help_html(catalog: ResultSet | None = None, settings: ResultSet | None = None, label: str = "",
                    version: str = "", accent: str = "#2563eb") -> str:
    h = ["<html><body style='font-family:Segoe UI,Arial,sans-serif;font-size:10pt'>",
         f"<h1 style='color:{accent}'>OPS.mon - what is monitored and what to do</h1>"]
    if label:
        h.append(f"<p>Connected to <b>{_esc(label)}</b>, OPS.mon {_esc(version)} - thresholds below are this server's live values.</p>")
    h.append("<p><b>How it works.</b> The SQL Agent job <i>MON - Engine</i> loops all the time: every 30 s it samples "
             "blocking, every 5 min it runs all collectors, evaluates every check into <i>issues</i> and mails only what "
             "changed. <i>MON - Digest &amp; Watchdog</i> runs hourly: daily report / summary, tempdb check, purge, "
             "self-healing (restarts what stopped) and the dead-man switch for the engine. Everything lives in database "
             "OPS, schema mon.</p>")
    h.append("<p><b>Contents:</b> <a href='#checks'>Checks</a> · <a href='#counters'>Counters</a> · "
             "<a href='#emails'>Emails</a> · <a href='#settings'>Settings</a> · <a href='#editor'>Editor</a></p>")

    h.append("<a name='checks'></a><h2>Checks</h2><table border='1' cellspacing='0' cellpadding='4' width='100%'>"
             "<tr style='background:#1e3a5f;color:#fff'><th>Check</th><th>Scope</th><th>What it measures</th>"
             "<th>Why it matters</th><th>What to do</th><th>Tuned by</th></tr>")
    rows = catalog.dicts() if catalog and catalog.rows else []
    seen = set()
    for r in rows:
        code = str(r.get("check_code") or "")
        seen.add(code)
        what, why, todo = CHECK_GUIDE.get(code, (r.get("description") or "", "", ""))
        h.append(f"<tr><td><b>{_esc(r.get('display_name'))}</b><br><span style='color:#6b7280'>{_esc(code)}</span></td>"
                 f"<td>{_esc(r.get('scope'))}</td><td>{_esc(r.get('description') or what)}</td><td>{_esc(why)}</td>"
                 f"<td>{_esc(todo)}</td><td>{_esc(r.get('threshold_info'))}</td></tr>")
    for code, (what, why, todo) in CHECK_GUIDE.items():
        if code not in seen:
            h.append(f"<tr><td><b>{_esc(code)}</b></td><td></td><td>{_esc(what)}</td><td>{_esc(why)}</td><td>{_esc(todo)}</td><td></td></tr>")
    h.append("</table>")

    h.append("<a name='counters'></a><h2>Counters and terms</h2><table border='1' cellspacing='0' cellpadding='4' width='100%'>")
    for k, v in COUNTERS:
        h.append(f"<tr><td width='22%'><b>{_esc(k)}</b></td><td>{_esc(v)}</td></tr>")
    h.append("</table>")

    h.append("<a name='emails'></a><h2>Emails</h2><table border='1' cellspacing='0' cellpadding='4' width='100%'>")
    for k, v in EMAILS:
        h.append(f"<tr><td width='22%'><b>{_esc(k)}</b></td><td>{_esc(v)}</td></tr>")
    h.append("</table><p>Emails tab: <i>Preview</i> shows any of them as it would be sent now; <i>Send test</i> mails it "
             "with [TEST] in the subject to the address you choose; <i>Recipients</i> edits the lists; "
             "<i>Mail setup</i> creates the Database Mail profile on a new server.</p>")

    h.append("<a name='settings'></a><h2>Settings</h2>")
    srows = settings.dicts() if settings and settings.rows else []
    if not srows:
        h.append("<p>Connect to a server to see its settings with their current values.</p>")
    else:
        h.append("<table border='1' cellspacing='0' cellpadding='4' width='100%'><tr style='background:#1e3a5f;color:#fff'>"
                 "<th>Category</th><th>Setting</th><th>Value</th><th>Meaning</th></tr>")
        for r in sorted(srows, key=lambda r: (str(r.get("category")), str(r.get("setting_name")))):
            h.append(f"<tr><td>{_esc(r.get('category'))}</td><td><b>{_esc(r.get('setting_name'))}</b></td>"
                     f"<td>{_esc(r.get('setting_value'))}</td><td>{_esc(r.get('description'))}</td></tr>")
        h.append("</table>")

    h.append("<a name='editor'></a><h2>MON Editor</h2><ul>"
             "<li><b>Find servers</b> - every SQL Server RDS instance and its secret; AWS sign-in opens a browser page when expired.</li>"
             "<li><b>Secret...</b> - re-read the login from Secrets Manager after a rotation, see when it changed, copy the password for SSMS.</li>"
             "<li><b>Doctor</b> - checks the jobs, engine, last install, DDL capture and Database Mail; <i>Fix all</i> repairs them. "
             "Runs automatically on every connect. Install / upgrade OPS.mon from the exe (the installer is built in).</li>"
             "<li><b>DDL changes</b> - who created / altered / dropped what, where and when, with the statement. Sources "
             "(setting ddl_sources, AUTO = all that exist): MON's XE session, other running XE sessions with object events, "
             "SQL Server Audit files, the default trace (also logins, users, roles, GRANT / DENY / REVOKE), the error log "
             "(database options) and a schema snapshot of sys.objects every 15 min (works with no permissions at all, but "
             "cannot tell who). The Source column says where each row came from; one change is stored once.</li>"
             "<li><b>Runbooks</b> - a runbook per check and Run diagnosis (EXEC OPS.mon.usp_Diagnose); Issues tab &gt; Diagnose / runbook "
             "opens it for the selected issue; Open fix in Deploy SQL copies the fix template (never run automatically).</li>"
             "<li><b>Fleet</b> - every saved server at a glance; double-click connects.</li>"
             "<li><b>Deploy SQL</b> - run a script (GO batches, like SSMS) on one or many servers, results per server.</li>"
             "<li><b>Settings</b> - pick <i>Important</i> in Category for the settings you change most; APPLY saves (audited in Change log).</li>"
             "</ul></body></html>")
    return "".join(h)
