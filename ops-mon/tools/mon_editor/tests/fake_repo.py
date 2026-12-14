"""In-memory stand-in for MonRepository: realistic sample data for GUI tests and screenshots."""
import datetime as dt

from mon_editor.aws_secrets import SqlCredentials
from mon_editor.db import DB_BIT_COLUMNS, ChangeSet, ResultSet

NOW = dt.datetime(2026, 11, 30, 15, 40, 0)


class FakeConnector:
    login_name = "opsmon_admin"
    creds = SqlCredentials("opsmon_admin", "x", source="AWS Secrets Manager: prod/sql/opsmon (us-east-1)")


DBS = [("FrontOffice", "FULL"), ("MIO_DataHub", "FULL"), ("MIO_HR_REP", "FULL"), ("MIO_PARTY", "FULL"),
       ("Offerings", "FULL"), ("Offerings_bkp", "SIMPLE"), ("OPS", "SIMPLE"), ("PSA", "FULL"), ("SSO", "FULL")]


class FakeRepo:
    def __init__(self, diff="0", ola="0"):
        self.connector = FakeConnector()
        self.settings_values = {"diff_backup_enabled": diff, "ola_enabled": ola}
        self.applied: list = []
        self.sent: list = []
        self.healed: list = []

    def close(self):
        pass

    def summary(self):
        return {"server_name": "EC2AMAZ-JUGG48S", "server_label": "MS-APP-PROD", "mon_version": "5.9.0",
                "last_install": "5.9.0 COMPLETED", "engine_enabled": "1",
                "diff_backup_enabled": self.settings_values["diff_backup_enabled"],
                "ola_enabled": self.settings_values["ola_enabled"],
                "engine_heartbeat_utc": NOW - dt.timedelta(seconds=40), "last_cycle_utc": NOW - dt.timedelta(minutes=3),
                "open_critical": 1, "open_warning": 2, "open_handled": 1, "dbs_monitored": 8, "dbs_total": 9,
                "failing_components": 0, "last_alert_utc": NOW - dt.timedelta(hours=5), "now_utc": NOW,
                "time_zone": "Eastern Standard Time", "login_name": "opsmon_admin",
                "sql_version": "16.0.4155.4", "sql_edition": "Standard Edition (64-bit)"}

    def components(self):
        rows = [[c, NOW - dt.timedelta(minutes=m), NOW - dt.timedelta(minutes=m), ms, 0, None]
                for c, m, ms in [("AGENT", 3, 412), ("BACKUPS", 3, 1880), ("BLOCKING", 0, 35), ("DATABASE_STATE", 3, 2210),
                                 ("ENGINE_CYCLE", 3, 9805), ("EVENTS", 3, 640), ("PERF", 3, 905), ("TEMPDB", 3, 1530)]]
        return ResultSet(["component_name", "last_success_utc", "last_attempt_utc", "last_duration_ms",
                          "consecutive_failures", "last_error_message"], rows)

    def recent_changes(self):
        return ResultSet(["changed", "change_type", "severity", "category", "database_name", "title", "alert_status"], [
            ["2026-11-30 09:16", "OPENED", "CRITICAL", "BLOCKING", "FrontOffice", "Blocking 1h 00m - session 254 (sql_ms_admin) blocking 5 session(s)", "SENT"],
            ["2026-11-30 08:02", "RESOLVED", "WARNING", "TEMPDB", "MIO_PARTY", "Transaction holding the version store for 1h 00m - session 209", "SENT"],
            ["2026-11-30 07:30", "OPENED", "WARNING", "WORKLOAD", "FrontOffice", "Long-running request 34m - session 132 in FrontOffice", "SENT"],
            ["2026-11-29 22:05", "OPENED", "WARNING", "AGENT", None, "Agent job failed: SSO - nightly load", "SENT"],
            ["2026-11-29 08:00", "EXPIRED", "CRITICAL", "BACKUP", "MIO_DataHub", "DIFF backup OVERDUE: MIO_DataHub (closed: check disabled)", "SKIPPED"],
        ])

    def catalog(self):
        names = {"monitored": "Monitored", "full_backup": "Full backup", "diff_backup": "Diff backup", "log_backup": "Log backup",
                 "backup_retention": "Backup retention", "checkdb": "CHECKDB", "log_used": "Log used %", "vlf_count": "VLF count",
                 "file_near_max": "File near MAXSIZE", "config_drift": "Config drift", "config_best_practice": "Best-practice config",
                 "query_store": "Query Store", "blocking": "Blocking", "long_queries": "Long queries", "open_trans": "Open transactions",
                 "deadlocks": "Deadlocks", "io_latency": "I/O latency"}
        rows = [[c.upper()[:10], "DATABASE", c, names[c], f"{names[c]} check.", None, i * 10] for i, c in enumerate(DB_BIT_COLUMNS)]
        return ResultSet(["check_code", "scope", "column_name", "display_name", "description", "threshold_info", "sort_order"], rows)

    def matrix(self):
        cols = ["database_name", "recovery_model", "state"] + DB_BIT_COLUMNS + [
            "retention_days", "storage_retention_days", "notes", "last_checkdb", "modified_utc", "modified_by"]
        rows = []
        for i, (db, rm) in enumerate(DBS):
            bits = [True] * len(DB_BIT_COLUMNS)
            bits[DB_BIT_COLUMNS.index("diff_backup")] = db in ("FrontOffice", "SSO")
            bits[DB_BIT_COLUMNS.index("checkdb")] = False
            if db == "Offerings_bkp":
                bits[0] = False
            if rm == "SIMPLE":
                bits[DB_BIT_COLUMNS.index("log_backup")] = False
            rows.append([db, rm, "ONLINE"] + bits + [None if i % 3 else 14, None, "restore copy" if db == "Offerings_bkp" else None,
                         "2026-11-23 02:10" if i % 2 else None, NOW - dt.timedelta(days=i), "opsmon_admin"])
        return ResultSet(cols, rows)

    def server_checks(self):
        data = [("DB_STATE", "Database state", True), ("AGENT_FAIL", "Agent job failures", True),
                ("JOB_SLA", "Maintenance job SLA", True), ("JOB_LONG", "Job duration anomaly", True),
                ("RDS_TASKS", "RDS native tasks", True), ("OLA_LOG", "Ola CommandLog errors", True),
                ("ERRORLOG", "SQL error log", True), ("LOGIN_FAIL", "Failed logins", False),
                ("CPU", "CPU", True), ("TEMPDB", "tempdb", True), ("TEMPDB_VS", "Version store", True),
                ("STORAGE", "Storage", True), ("MAIL", "Database Mail", True)]
        rows = [[c, n, e, f"{n} - instance level.", None, None, NOW, "opsmon_admin"] for c, n, e in data]
        return ResultSet(["check_code", "display_name", "is_enabled", "description", "threshold_info", "notes",
                          "modified_utc", "modified_by"], rows)

    def settings(self):
        s = [("server_label", "MS-APP-PROD", "text", "identity", "Display name used in subjects and headers."),
             ("alert_recipients", "dba@example.com", "text", "identity", "Recipients of immediate alert mail."),
             ("diff_backup_enabled", self.settings_values["diff_backup_enabled"], "bit", "backup", "[5.9] Global switch for the DIFF backup check."),
             ("diff_max_age_minutes", "360", "int", "backup", "Default DIFF SLA for new databases."),
             ("full_max_age_minutes", "1440", "int", "backup", "Default FULL SLA."),
             ("ola_enabled", self.settings_values["ola_enabled"], "bit", "ola", "[5.9] Global switch for Ola Hallengren monitoring."),
             ("blocking_alert_minutes", "10", "int", "blocking", "Blocking episode duration that raises a CRITICAL alert."),
             ("cpu_warn_pct", "85", "int", "perf", "Average SQL CPU over the last 15 minutes -> WARNING."),
             ("job_duration_factor", "2.0", "decimal", "jobs", "Running job elapsed > factor x 30-day median."),
             ("engine_enabled", "1", "bit", "engine", "Master switch for the engine.")]
        return ResultSet(["setting_name", "setting_value", "value_type", "category", "description", "modified_utc", "modified_by"],
                         [[a, b, c, d, e, NOW, "opsmon_admin"] for a, b, c, d, e in s])

    def issues(self):
        cols = ["issue_id", "severity", "workflow_state", "category", "database_name", "title", "detail", "issue_key",
                "open_minutes", "first_seen", "last_seen", "ack_by", "ack_note", "is_event"]
        rows = [
            [4211, "CRITICAL", "NEW", "BLOCKING", "FrontOffice", "Blocking 1h 00m - session 254 (sql_ms_admin) blocking 5 session(s) in FrontOffice",
             "Wait: LCK_M_X on APPLICATION: SSO_CALCULATED_HURDLES. Head SQL: exec sp_getapplock ... exec PROC_LOAD_SSO_TABLES_AWS",
             "BLOCKING:FrontOffice:254", 61, "2026-11-30 09:16", "2026-11-30 10:16", None, None, False],
            [4209, "WARNING", "NEW", "WORKLOAD", "FrontOffice", "Long-running request 34m - session 132 (sql_ms_admin) in FrontOffice",
             "command=EXECUTE, status=suspended, wait=LCK_M_X; SQL: xp_userlock", "LONGQ:FrontOffice:132", 34, "2026-11-30 09:43", "2026-11-30 10:16", None, None, False],
            [4198, "WARNING", "NEW", "AGENT", None, "Agent job failed: SSO - nightly load", "Step 2 failed: timeout expired.",
             "JOBFAIL:6f1c", 740, "2026-11-29 22:05", "2026-11-30 10:16", None, None, True],
            [4150, "WARNING", "ACKNOWLEDGED", "CAPACITY", "PSA", "Transaction log 84% used (LOG_BACKUP)", "log_reuse_wait = LOG_BACKUP",
             "LOGUSED:PSA", 1300, "2026-11-29 12:40", "2026-11-30 10:16", "alexey", "storage request INC-2211", False],
        ]
        from mon_editor.db import diagnose_command      # [2.6] like SQL_ISSUES_RB: command after title, check_code after key
        cols = cols[:6] + ["diagnose_command"] + cols[6:8] + ["check_code"] + cols[8:]
        rows = [r[:6] + [diagnose_command(r[7])] + r[6:8] + [str(r[7]).split(":")[0].replace("JOBFAIL", "AGENT_FAIL")] + r[8:]
                for r in rows]
        return ResultSet(cols, rows)

    def change_log(self):
        return ResultSet(["changed", "changed_by", "host_name", "object_name", "item_name", "property_name", "old_value", "new_value"], [
            ["2026-11-30 10:02:11", "opsmon_admin", "ALEXI9", "Setting", "diff_backup_enabled", "setting_value", "1", "0"],
            ["2026-11-29 16:20:40", "opsmon_admin", "ALEXI9", "DatabaseCheck", "Offerings_bkp", "monitored", "1", "0"],
        ])

    def backup_retention(self, live=False):
        return [ResultSet(["Database", "Type", "Status", "Backups", "Oldest", "Newest", "Days kept", "Target"], [
            ["FrontOffice", "FULL", "OK", 8, "2026-11-23 01:02", "2026-11-30 01:03", 7.0, 7],
            ["FrontOffice", "LOG", "OK", 672, "2026-11-23 00:15", "2026-11-30 10:15", 7.4, 7],
            ["FrontOffice", "DIFF", "OFF", 0, None, None, None, None],
            ["PSA", "FULL", "SHORT", 4, "2026-11-26 01:00", "2026-11-30 01:01", 4.0, 7]]),
            ResultSet(["Status", "Count"], [["OK", 21], ["SHORT", 1], ["OFF", 9]])]

    def email_stats(self, days=30):
        return [ResultSet(["Day (local)", "Sent", "Alerts", "Digests"], [["2026-11-30", 4, 3, 1], ["2026-11-29", 6, 5, 1]])]

    def ola_log(self, hours=720):
        return [ResultSet(["Command type", "Runs", "Failed"], [])]

    def apply(self, changes: ChangeSet):
        self.applied.append(dict(changes.items))
        for c in changes.items.values():
            if c.tab == "settings" and c.key in self.settings_values:
                self.settings_values[c.key] = c.new
        return len(changes.by_row()), 1

    def ack_issue(self, *a, **k): pass
    def resolve_issue(self, *a, **k): pass
    def mute_issue(self, *a, **k): pass

    # -- [2.0] -------------------------------------------------------------------------------------
    def probe(self):
        return {"database_name": "OPS", "server_name": "EC2AMAZ-JUGG48S", "login_name": "opsmon_admin", "has_ops_db": 1,
                "has_release": 1, "has_setting": 1, "installed": True, "mon_version": "5.11.3", "last_version": "5.11.3",
                "last_status": "COMPLETED"}

    def self_heal(self, fix):
        self.healed.append(fix)
        return ResultSet(["check_name", "status", "detail", "hint"], [
            ["JOB", "FIXED" if fix else "ERROR", "MON - Engine was disabled - enabled again" if fix else "MON - Engine is disabled", None],
            ["ENGINE", "OK", "heartbeat 12 s ago", None],
            ["MAIL", "OK", "Database Mail started", None]])

    def self_heal_log(self):
        return ResultSet(["when", "check_name", "action", "succeeded"], [["2026-11-30 10:02:00", "JOB", "enabled MON - Engine", True]])

    def self_test(self):
        return ResultSet(["check_name", "object_name", "result", "detail"], [["Required object", "mon.Setting", "OK", None]])

    def resume_engine(self):
        self.settings_values["engine_enabled"] = "1"

    def ddl_events(self, hours=168, database="", login=""):
        return [ResultSet(["when", "action", "object_type", "database_name", "object_name", "login_name", "host_name",
                           "app_name", "sql_text", "source"], [
            ["2026-11-30 09:12:01", "ALTER", "PROCEDURE", "FrontOffice", "dbo.usp_LoadOrders", "CORP\\jsmith", "DEV-PC-17",
             "Microsoft SQL Server Management Studio", "ALTER PROCEDURE dbo.usp_LoadOrders AS ...", "XE"],
            ["2026-11-30 08:40:44", "CREATE", "INDEX", "MIO_PARTY", "IX_Party_Name", "deploy_svc", "BUILD-01", "SqlPackage",
             "CREATE INDEX IX_Party_Name ON dbo.Party(Name)", "XE"],
            ["2026-11-29 18:02:10", "DROP", "TABLE", "MARKET_DW", "dbo.tmp_import", "etl_user", "ETL-02", "SSIS", "DROP TABLE dbo.tmp_import", "XE"]]),
            ResultSet(["database_name", "login_name", "changes"], [["FrontOffice", "CORP\\jsmith", 1]])]

    def ddl_status(self):
        return {"mode": "AUTO", "xe_running": 1, "last_24h": 2, "consecutive_failures": 0}

    def email_preview(self, sql):
        if "usp_SendAlertsCore" in sql:
            return [ResultSet(["preview"], [["(no pending alert changes - no mail would be sent)"]])]
        return [ResultSet(["subject", "html_body", "body_kb"], [["[MS-APP-PROD] Daily report", "<html><b>report</b></html>", 3]])]

    def send_mail(self, subject, html_body, recipients):
        self.sent.append((subject, recipients))
        return {"mailitem_id": 77, "profile_name": "Notifications"}

    def mail_item(self, mid):
        return {"mailitem_id": mid, "sent_status": "sent", "sent_date": NOW, "recipients": "dba@example.com", "last_log": None}

    def set_settings(self, values):
        self.settings_values.update(values)
        return len(values)

    def mail_profiles(self):
        return ResultSet(["profile_name", "account_name", "email_address", "servername", "port", "enable_ssl", "username"],
                         [["Notifications", "Notifications", "sql@example.com", "email-smtp.us-east-1.amazonaws.com", 587, True, "AKIA..."]])

    def mail_xps(self):
        return 1

    # -- [2.1] -------------------------------------------------------------------------------------
    def config_drift(self, only_drift=False):
        rows = [["FrontOffice", "recovery_model", "FULL", "SIMPLE", "DRIFT", "2026-10-01 08:00", "opsmon_admin",
                 "2026-11-30 07:05", "CORP\\jsmith", "2026-11-30 07:01", "ALTER DATABASE FrontOffice SET RECOVERY SIMPLE"],
                ["PSA", "page_verify", "CHECKSUM", "CHECKSUM", "OK", "2026-10-01 08:00", "opsmon_admin", None, None, None, None]]
        if only_drift:
            rows = [r for r in rows if r[4] == "DRIFT"]
        return ResultSet(["database_name", "property_name", "baseline_value", "current_value", "status", "baseline_accepted",
                          "accepted_by", "drift_seen", "last_alter_by", "last_alter_at", "last_alter_statement"], rows)

    def accept_baseline(self, database):
        self.accepted = getattr(self, "accepted", []) + [database]

    def live_blocking(self):
        return ResultSet(["session_id", "role", "blocked_by", "database_name", "wait_type", "wait_s", "status", "running_s",
                          "open_tran", "login_name", "host_name", "program_name", "sql_text"], [
            [254, "HEAD BLOCKER", None, "FrontOffice", None, None, "sleeping", 900, 1, "app_user", "WEB-03", ".Net SqlClient", "UPDATE dbo.Orders ..."],
            [301, "BLOCKED", 254, "FrontOffice", "LCK_M_S", 312, "suspended", 312, 0, "report_user", "BI-01", "SSRS", "SELECT ... FROM dbo.Orders"]])

    def live_activity(self):
        return ResultSet(["session_id", "database_name", "status", "running_s", "sql_text"], [[132, "MARKET_DW", "running", 2040, "EXEC dbo.load"]])

    # -- [2.3] -------------------------------------------------------------------------------------
    def window_data(self, hours):
        return {"changes": ResultSet(["when", "change", "severity", "category", "database", "title"],
                                     [["2026-11-30 09:16", "OPENED", "CRITICAL", "BLOCKING", "FrontOffice", "Blocking 14m"],
                                      ["2026-11-30 08:02", "RESOLVED", "WARNING", "TEMPDB", "MIO_PARTY", "Version store"]]),
                "blocking": ResultSet(["started", "state", "duration"], [["2026-11-30 09:02", "ended", "14 min"]]),
                "jobs": ResultSet(["started", "job"], []), "deadlocks": ResultSet(["when"], []),
                "errorlog": ResultSet(["when"], []),
                "cpu": ResultSet(["avg SQL CPU %", "peak SQL CPU %", "peak at", "peak other CPU %", "samples"], [[22, 71, "2026-11-30 09:10", 3, 72]]),
                "logins": ResultSet(["login"], []), "ddl": ResultSet(["when"], [])}

    def now_data(self):
        b = self.live_blocking()
        return {"blocking": b, "requests": self.live_activity(), "open_tran": ResultSet(["session"], [[254]]),
                "tempdb": ResultSet(["free MB"], [[51200]]), "waits": ResultSet(["wait", "tasks"], [["LCK_M_S", 1]]),
                "cpu": ResultSet(["SQL CPU % (15 min avg)", "peak %"], [[18, 40]])}

    # -- [2.4] -------------------------------------------------------------------------------------
    def runbooks(self):
        return ResultSet(["check_code", "title", "first_step", "steps", "fix_sql"],
                         [["BLOCKING", "Blocking", "Find the head blocker.", "1. EXEC OPS.mon.usp_Diagnose ...", "KILL <head_session_id>;"],
                          ["LOGUSED", "Transaction log almost full", "Find log_reuse_wait.", "1. ...", "ALTER DATABASE ..."]])

    def diagnose(self, issue_key="", check="", database=""):
        self.diagnosed = (issue_key, check, database)
        return [ResultSet(["check_code", "database_name", "title", "first_step", "fix_template"],
                          [["BLOCKING", database or "FrontOffice", "Blocking 14m", "Find the head blocker.", "KILL 254;"]]),
                self.live_blocking()]
