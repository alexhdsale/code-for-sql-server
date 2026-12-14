"""SQL Server access for OPS.mon.

* Connection: pyodbc + Microsoft ODBC Driver 18/17 for SQL Server (newest installed is picked).
* MonRepository: every query / call the UI needs, all parameterized; column names in UPDATEs
  come from fixed whitelists, never from user input.
* Apply: one transaction, optimistic concurrency (the row must still look like it did when it
  was loaded), audited by the mon triggers (mon.CheckChangeLog), then mon.usp_CloseDisabledIssues.
"""
from __future__ import annotations

import datetime as _dt
import decimal
import re
import threading
from dataclasses import dataclass, field
from typing import Any, Callable, Iterable

from .aws_secrets import SecretProvider, SqlCredentials
from .config import AUTH_SECRET, AUTH_SQL, AUTH_WINDOWS, ServerProfile


class DbError(Exception):
    pass


MON_MISSING_HINTS = ("Invalid object name 'mon.", "mon.fn_Setting", "Cannot find either column \"mon\"", "Cannot open database")


# ----------------------------------------------------------------------------------------------
#  Result set
# ----------------------------------------------------------------------------------------------
@dataclass
class ResultSet:
    columns: list[str]
    rows: list[list[Any]]

    def dicts(self) -> list[dict]:
        return [dict(zip(self.columns, r)) for r in self.rows]

    def first(self) -> dict | None:
        return dict(zip(self.columns, self.rows[0])) if self.rows else None


def _fetch_all_sets(cursor) -> list[ResultSet]:
    sets: list[ResultSet] = []
    while True:
        if cursor.description:
            cols = [d[0] for d in cursor.description]
            sets.append(ResultSet(cols, [list(r) for r in cursor.fetchall()]))
        try:
            if not cursor.nextset():
                break
        except Exception:
            break
    return sets


# ----------------------------------------------------------------------------------------------
#  Connection
# ----------------------------------------------------------------------------------------------
def installed_odbc_drivers() -> list[str]:
    try:
        import pyodbc
    except ImportError:
        return []
    return list(pyodbc.drivers())


def pick_driver(preferred: str = "", available: Iterable[str] | None = None) -> str:
    avail = list(available if available is not None else installed_odbc_drivers())
    if preferred and preferred in avail:
        return preferred
    ranked = []
    for d in avail:
        m = re.match(r"ODBC Driver (\d+) for SQL Server", d)
        if m:
            ranked.append((int(m.group(1)), d))
    if ranked:
        return max(ranked)[1]
    if "SQL Server" in avail:
        return "SQL Server"          # very old built-in driver: works, but no TLS 1.2 on old Windows
    raise DbError("No SQL Server ODBC driver found. Install 'Microsoft ODBC Driver 18 for SQL Server' "
                  "(https://learn.microsoft.com/sql/connect/odbc/download-odbc-driver-for-sql-server).")


def _odbc_quote(v: str) -> str:
    """ODBC connection-string value quoting: {...} with } doubled (passwords may contain ; or })."""
    return "{" + str(v).replace("}", "}}") + "}"


def build_connection_string(profile: ServerProfile, creds: SqlCredentials | None, driver: str) -> str:
    host = (profile.host or (creds.host if creds else "")).strip()
    if not host:
        raise DbError("No server endpoint: fill in Host, or store 'host' in the secret.")
    port = profile.port or (creds.port if creds and creds.port else 1433)
    if "," in host:                     # user typed host,port
        server = host
    else:
        server = f"{host},{port}"
    database = profile.database or (creds.database if creds and creds.database else "") or "OPS"
    parts = [f"DRIVER={_odbc_quote(driver)}", f"SERVER=tcp:{server}", f"DATABASE={_odbc_quote(database)}",
             "APP=MON Editor", "Connection Timeout=15"]
    if driver != "SQL Server":
        parts.append("Encrypt=" + ("yes" if profile.encrypt else "no"))
        parts.append("TrustServerCertificate=" + ("yes" if profile.trust_server_certificate else "no"))
    if profile.auth == AUTH_WINDOWS:
        parts.append("Trusted_Connection=yes")
    else:
        if creds is None:
            raise DbError("No SQL login.")
        parts.append(f"UID={_odbc_quote(creds.username)}")
        parts.append(f"PWD={_odbc_quote(creds.password)}")
    return ";".join(parts) + ";"


class Connector:
    """Opens pyodbc connections for a profile; credentials resolved once and kept in memory only."""

    def __init__(self, profile: ServerProfile, secrets: SecretProvider | None = None,
                 typed_password: str | None = None, connect_fn: Callable | None = None,
                 drivers: Iterable[str] | None = None, login_timeout: int | None = None):
        self.profile = profile
        self.secrets = secrets or SecretProvider()
        self._typed_password = typed_password
        self._connect_fn = connect_fn
        self._drivers = drivers
        self._login_timeout = login_timeout
        self.creds: SqlCredentials | None = None
        self.driver = ""

    def resolve_credentials(self, force: bool = False) -> SqlCredentials | None:
        p = self.profile
        if p.auth == AUTH_WINDOWS:
            self.creds = None
        elif p.auth == AUTH_SQL:
            if not p.sql_user:
                raise DbError("Enter the SQL login name.")
            self.creds = SqlCredentials(p.sql_user, self._typed_password or "", source="typed SQL login")
        elif p.auth == AUTH_SECRET:
            self.creds = self.secrets.get(p.secret_id, p.aws_region, p.aws_profile, force=force)
        else:
            raise DbError(f"Unknown auth mode {p.auth!r}.")
        return self.creds

    def connect(self):
        if self.profile.auth != AUTH_WINDOWS and self.creds is None:
            self.resolve_credentials()
        self.driver = pick_driver(self.profile.odbc_driver, self._drivers)
        cs = build_connection_string(self.profile, self.creds, self.driver)
        connect = self._connect_fn
        if connect is None:
            try:
                import pyodbc
            except ImportError as exc:
                raise DbError(f"pyodbc is not available: {exc}") from None
            connect = pyodbc.connect
            if self._login_timeout:
                connect = lambda c, autocommit: pyodbc.connect(c, autocommit=autocommit, timeout=self._login_timeout)  # noqa: E731
        try:
            return connect(cs, autocommit=True)
        except Exception as exc:
            msg = str(exc)
            if self.profile.auth == AUTH_SECRET and ("18456" in msg or "Login failed" in msg):
                # the secret may have been rotated since it was cached
                self.secrets.invalidate(self.profile.secret_id)
                self.creds = None
                msg += "\n\nThe cached secret was dropped; Connect again re-reads it (rotation)."
            raise DbError(_clean_odbc_error(msg)) from None

    @property
    def login_name(self) -> str:
        if self.profile.auth == AUTH_WINDOWS:
            return "(Windows)"
        return self.creds.username if self.creds else ""


def _clean_odbc_error(msg: str) -> str:
    msg = re.sub(r"\[Microsoft\]\[ODBC Driver \d+ for SQL Server\](\[SQL Server\])?", "", msg)
    msg = re.sub(r"\(\d+\) \(SQL\w+\)", "", msg)
    return msg.strip(" ('\")")


# ----------------------------------------------------------------------------------------------
#  Pending changes (pure Python - unit tested without a database)
# ----------------------------------------------------------------------------------------------
TABLES = {
    "db": {"table": "mon.DatabaseCheck", "key": "database_name", "version": "modified_utc"},
    "server": {"table": "mon.ServerCheck", "key": "check_code", "version": "modified_utc"},
    "settings": {"table": "mon.Setting", "key": "setting_name", "version": None},   # concurrency on old value
}
DB_BIT_COLUMNS = ["monitored", "full_backup", "diff_backup", "log_backup", "backup_retention", "checkdb",
                  "log_used", "vlf_count", "file_near_max", "config_drift", "config_best_practice",
                  "query_store", "blocking", "long_queries", "open_trans", "deadlocks", "io_latency"]
EDITABLE = {
    "db": DB_BIT_COLUMNS + ["retention_days", "storage_retention_days", "notes"],
    "server": ["is_enabled", "notes"],
    "settings": ["setting_value"],
}


@dataclass
class Change:
    tab: str
    key: str
    column: str
    old: Any
    new: Any
    version: Any = None          # modified_utc as loaded (optimistic concurrency)


@dataclass
class ChangeSet:
    items: dict[tuple, Change] = field(default_factory=dict)

    def stage(self, tab: str, key: str, column: str, old: Any, new: Any, version: Any = None) -> None:
        if column not in EDITABLE.get(tab, []):
            raise DbError(f"{tab}.{column} is not editable.")
        k = (tab, key, column)
        if k in self.items:
            old = self.items[k].old
            version = self.items[k].version
        if _same(old, new):
            self.items.pop(k, None)
        else:
            self.items[k] = Change(tab, key, column, old, new, version)

    def pending(self, tab: str, key: str, column: str) -> Change | None:
        return self.items.get((tab, key, column))

    def clear(self) -> None:
        self.items.clear()

    def __len__(self) -> int:
        return len(self.items)

    def by_row(self) -> dict[tuple, list[Change]]:
        rows: dict[tuple, list[Change]] = {}
        for c in self.items.values():
            rows.setdefault((c.tab, c.key), []).append(c)
        return rows


def _same(a: Any, b: Any) -> bool:
    if a is None or b is None:
        return a is None and b is None
    if isinstance(a, bool) or isinstance(b, bool):
        return bool(a) == bool(b)
    return str(a) == str(b)


def build_update(tab: str, key: str, changes: list[Change]) -> tuple[str, list[Any]]:
    """UPDATE statement + params for one row. Column names only from the EDITABLE whitelist."""
    meta = TABLES[tab]
    cols = [c for c in changes if c.column in EDITABLE[tab]]
    if not cols:
        raise DbError("nothing to update")
    sets = ", ".join(f"[{c.column}] = ?" for c in cols)
    keep_empty = tab == "settings"          # setting_value is NOT NULL: '' stays ''
    params: list[Any] = [_param(c.new, keep_empty) for c in cols]
    where = f"[{meta['key']}] = ?"
    params.append(key)
    if meta["version"]:
        where += f" AND [{meta['version']}] = ?"
        params.append(cols[0].version)
    else:   # settings: the value must be unchanged since load
        where += " AND [setting_value] = ?"
        params.append(_param(cols[0].old, True))
    return f"UPDATE {meta['table']} SET {sets} WHERE {where};", params


def _param(v: Any, keep_empty: bool = False) -> Any:
    if isinstance(v, bool):
        return 1 if v else 0
    if isinstance(v, str) and v.strip() == "" and not keep_empty:
        return None                     # empty notes / retention days = NULL (use the default)
    return v


# ----------------------------------------------------------------------------------------------
#  Repository
# ----------------------------------------------------------------------------------------------
SQL_SUMMARY = r"""
SET NOCOUNT ON;
DECLARE @tz nvarchar(100) = ISNULL(mon.fn_Setting('display_time_zone'), N'Eastern Standard Time');
SELECT
    @@SERVERNAME AS server_name,
    ISNULL(mon.fn_Setting('server_label'), @@SERVERNAME) AS server_label,
    (SELECT TOP (1) version FROM mon.ReleaseHistory WHERE status = 'COMPLETED' ORDER BY release_id DESC) AS mon_version,
    (SELECT TOP (1) CONCAT(version, N' ', status) FROM mon.ReleaseHistory ORDER BY release_id DESC) AS last_install,
    mon.fn_Setting('engine_enabled') AS engine_enabled,
    mon.fn_Setting('diff_backup_enabled') AS diff_backup_enabled,
    mon.fn_Setting('ola_enabled') AS ola_enabled,
    (SELECT TOP (1) last_heartbeat_utc FROM mon.EngineRun ORDER BY engine_run_id DESC) AS engine_heartbeat_utc,
    (SELECT TOP (1) last_success_utc FROM mon.ComponentStatus WHERE component_name = 'ENGINE_CYCLE') AS last_cycle_utc,
    (SELECT COUNT(*) FROM mon.vw_ActiveIssues WHERE severity = 'CRITICAL' AND workflow_state = 'NEW') AS open_critical,
    (SELECT COUNT(*) FROM mon.vw_ActiveIssues WHERE severity = 'WARNING'  AND workflow_state = 'NEW') AS open_warning,
    (SELECT COUNT(*) FROM mon.vw_ActiveIssues WHERE workflow_state <> 'NEW') AS open_handled,
    (SELECT COUNT(*) FROM mon.DatabaseCheck WHERE monitored = 1) AS dbs_monitored,
    (SELECT COUNT(*) FROM mon.DatabaseCheck) AS dbs_total,
    (SELECT COUNT(*) FROM mon.ComponentStatus WHERE consecutive_failures > 0) AS failing_components,
    (SELECT MAX(alert_utc) FROM mon.IssueChange WHERE alert_status = 'SENT') AS last_alert_utc,
    SYSUTCDATETIME() AS now_utc,
    @tz AS time_zone,
    ORIGINAL_LOGIN() AS login_name,
    CONVERT(nvarchar(128), SERVERPROPERTY('ProductVersion')) AS sql_version,
    CONVERT(nvarchar(128), SERVERPROPERTY('Edition')) AS sql_edition;
"""

SQL_COMPONENTS = r"""
SET NOCOUNT ON;
SELECT component_name, last_success_utc, last_attempt_utc, last_duration_ms, consecutive_failures, last_error_message
FROM mon.ComponentStatus
ORDER BY CASE WHEN consecutive_failures > 0 THEN 0 ELSE 1 END, component_name;
"""

SQL_CATALOG = r"""
SET NOCOUNT ON;
SELECT check_code, scope, column_name, display_name, description, threshold_info, sort_order
FROM mon.CheckCatalog ORDER BY sort_order;
"""

SQL_MATRIX = r"""
SET NOCOUNT ON;
DECLARE @tz nvarchar(100) = ISNULL(mon.fn_Setting('display_time_zone'), N'Eastern Standard Time');
SELECT c.database_name,
       ISNULL(s.recovery_model, N'?') AS recovery_model,
       CASE WHEN ISNULL(s.is_present, 1) = 0 THEN N'DROPPED' ELSE ISNULL(s.state_desc, N'?') END AS state,
       {bits},
       c.retention_days, c.storage_retention_days, c.notes,
       CONVERT(varchar(16), mon.fn_UtcToLocal(ck.last_utc, @tz), 120) AS last_checkdb,
       LOWER(ck.src) AS checkdb_source,
       c.modified_utc, c.modified_by
FROM mon.DatabaseCheck AS c
LEFT JOIN mon.DatabaseStatus AS s ON s.database_name = c.database_name
OUTER APPLY (SELECT MAX(o.end_utc) AS last_ok_utc FROM mon.OlaCommand AS o
             WHERE o.database_name = c.database_name AND o.command_type = N'DBCC_CHECKDB'
               AND ISNULL(o.error_number, 0) = 0 AND o.end_utc IS NOT NULL) AS oc
CROSS APPLY (SELECT CASE WHEN oc.last_ok_utc > ISNULL(s.last_checkdb_utc, '19000101') THEN oc.last_ok_utc ELSE s.last_checkdb_utc END AS last_utc,
                    CASE WHEN oc.last_ok_utc > ISNULL(s.last_checkdb_utc, '19000101') THEN 'OLA' ELSE s.checkdb_source END AS src) AS ck
ORDER BY c.database_name;
""".replace("{bits}", ", ".join(f"c.[{c}]" for c in DB_BIT_COLUMNS))

SQL_SERVER_CHECKS = r"""
SET NOCOUNT ON;
SELECT s.check_code, s.display_name, s.is_enabled, k.description, k.threshold_info, s.notes, s.modified_utc, s.modified_by
FROM mon.ServerCheck AS s JOIN mon.CheckCatalog AS k ON k.check_code = s.check_code
ORDER BY k.sort_order;
"""

SQL_SETTINGS = r"""
SET NOCOUNT ON;
SELECT setting_name, setting_value, value_type, category, description, modified_utc, modified_by
FROM mon.Setting ORDER BY category, setting_name;
"""

SQL_ISSUES = r"""
SET NOCOUNT ON;
DECLARE @tz nvarchar(100) = ISNULL(mon.fn_Setting('display_time_zone'), N'Eastern Standard Time');
SELECT issue_id, severity, workflow_state, category, database_name, title, detail, issue_key,
       open_minutes, CONVERT(varchar(16), mon.fn_UtcToLocal(first_seen_utc, @tz), 120) AS first_seen,
       CONVERT(varchar(16), mon.fn_UtcToLocal(last_seen_utc, @tz), 120) AS last_seen,
       ack_by, ack_note, is_event
FROM mon.vw_ActiveIssues
ORDER BY CASE severity WHEN 'CRITICAL' THEN 0 WHEN 'WARNING' THEN 1 ELSE 2 END,
         CASE workflow_state WHEN 'NEW' THEN 0 ELSE 1 END, first_seen_utc;
"""

# [2.6] + check_code (runbook) and the ready-to-paste usp_Diagnose command per issue
SQL_ISSUES_RB = r"""
SET NOCOUNT ON;
DECLARE @tz nvarchar(100) = ISNULL(mon.fn_Setting('display_time_zone'), N'Eastern Standard Time');
SELECT i.issue_id, i.severity, i.workflow_state, i.category, i.database_name, i.title,
       CONCAT(N'EXEC OPS.mon.usp_Diagnose @IssueKey = N', NCHAR(39), REPLACE(i.issue_key, NCHAR(39), NCHAR(39) + NCHAR(39)),
              NCHAR(39), N';') AS diagnose_command,
       i.detail, i.issue_key, k.check_code,
       i.open_minutes, CONVERT(varchar(16), mon.fn_UtcToLocal(i.first_seen_utc, @tz), 120) AS first_seen,
       CONVERT(varchar(16), mon.fn_UtcToLocal(i.last_seen_utc, @tz), 120) AS last_seen,
       i.ack_by, i.ack_note, i.is_event
FROM mon.vw_ActiveIssues AS i
OUTER APPLY (SELECT TOP (1) c.check_code FROM mon.CheckCatalog AS c
             WHERE c.key_pattern IS NOT NULL AND i.issue_key LIKE c.key_pattern
             ORDER BY LEN(REPLACE(c.key_pattern, N'%', N'')) DESC) AS k
ORDER BY CASE i.severity WHEN 'CRITICAL' THEN 0 WHEN 'WARNING' THEN 1 ELSE 2 END,
         CASE i.workflow_state WHEN 'NEW' THEN 0 ELSE 1 END, i.first_seen_utc;
"""


def diagnose_command(issue_key) -> str:
    """[2.6] The SSMS command for one issue (quotes doubled)."""
    return "EXEC OPS.mon.usp_Diagnose @IssueKey = N'" + str(issue_key or "").replace("'", "''") + "';"


SQL_RECENT = r"""
SET NOCOUNT ON;
DECLARE @tz nvarchar(100) = ISNULL(mon.fn_Setting('display_time_zone'), N'Eastern Standard Time');
SELECT TOP (300) CONVERT(varchar(16), mon.fn_UtcToLocal(change_utc, @tz), 120) AS changed, change_type,
       ISNULL(new_severity, old_severity) AS severity, category, database_name, title, alert_status
FROM mon.vw_RecentChanges ORDER BY change_utc DESC;
"""

SQL_CHANGELOG = r"""
SET NOCOUNT ON;
DECLARE @tz nvarchar(100) = ISNULL(mon.fn_Setting('display_time_zone'), N'Eastern Standard Time');
SELECT TOP (1000) CONVERT(varchar(19), mon.fn_UtcToLocal(changed_utc, @tz), 120) AS changed, changed_by, host_name,
       object_name, item_name, property_name, old_value, new_value
FROM mon.CheckChangeLog ORDER BY change_log_id DESC;
"""


class MonRepository:
    def __init__(self, connector: Connector):
        self.connector = connector
        self._conn = None
        # One ODBC connection, many UI worker threads: SQL Server (no MARS) allows one active
        # result set per connection -> HY000 "Connection is busy with results for another command".
        # Every statement runs under this lock, so tabs that load at the same time simply queue.
        self._lock = threading.RLock()

    # -- plumbing ------------------------------------------------------------------------------
    def _connection(self):
        if self._conn is None:
            self._conn = self.connector.connect()
        return self._conn

    def close(self) -> None:
        with self._lock:
            self._close()

    def _close(self) -> None:
        if self._conn is not None:
            try:
                self._conn.close()
            except Exception:
                pass
            self._conn = None

    def run(self, sql: str, params: Iterable[Any] = (), timeout: int = 120) -> list[ResultSet]:
        with self._lock:
            return self._run(sql, params, timeout)

    def _run(self, sql: str, params: Iterable[Any], timeout: int) -> list[ResultSet]:
        for attempt in (1, 2):
            conn = self._connection()
            try:
                cur = conn.cursor()
                try:
                    if hasattr(conn, "timeout"):
                        conn.timeout = timeout
                except Exception:
                    pass
                cur.execute(sql, list(params))
                sets = _fetch_all_sets(cur)
                cur.close()
                return sets
            except DbError:
                raise
            except Exception as exc:
                msg = str(exc)
                broken = any(t in msg for t in ("08S01", "08001", "Communication link failure", "TCP Provider"))
                self._close()
                if broken and attempt == 1:
                    continue                      # reconnect once (VPN blip / RDS failover)
                raise DbError(_clean_odbc_error(msg)) from None
        raise DbError("unreachable")

    def one(self, sql: str, params: Iterable[Any] = ()) -> ResultSet:
        sets = self.run(sql, params)
        return sets[0] if sets else ResultSet([], [])

    # -- reads ---------------------------------------------------------------------------------
    def summary(self) -> dict:
        return self.one(SQL_SUMMARY).first() or {}

    def components(self) -> ResultSet:
        return self.one(SQL_COMPONENTS)

    def catalog(self) -> ResultSet:
        return self.one(SQL_CATALOG)

    def matrix(self) -> ResultSet:
        return self.one(SQL_MATRIX)

    def server_checks(self) -> ResultSet:
        return self.one(SQL_SERVER_CHECKS)

    def settings(self) -> ResultSet:
        return self.one(SQL_SETTINGS)

    def issues(self) -> ResultSet:
        try:
            return self.one(SQL_ISSUES_RB)
        except Exception:                                  # older OPS.mon without mon.CheckCatalog
            rs = self.one(SQL_ISSUES)
            i = rs.columns.index("title") + 1
            k = rs.columns.index("issue_key")
            return ResultSet(rs.columns[:i] + ["diagnose_command"] + rs.columns[i:],
                             [list(r[:i]) + [diagnose_command(r[k])] + list(r[i:]) for r in rs.rows])

    def recent_changes(self) -> ResultSet:
        return self.one(SQL_RECENT)

    def change_log(self) -> ResultSet:
        return self.one(SQL_CHANGELOG)

    def backup_retention(self, live: bool = False) -> list[ResultSet]:
        return self.run("SET NOCOUNT ON; EXEC mon.usp_ShowBackupRetention @Live = ?;", [1 if live else 0], timeout=300)

    def email_stats(self, days: int = 30) -> list[ResultSet]:
        return self.run("SET NOCOUNT ON; EXEC mon.usp_ShowEmailStats @Days = ?;", [int(days)], timeout=300)

    def ola_log(self, hours: int = 720) -> list[ResultSet]:
        return self.run("SET NOCOUNT ON; EXEC mon.usp_ShowOlaLog @Hours = ?;", [int(hours)], timeout=300)

    # -- issue workflow ------------------------------------------------------------------------
    def ack_issue(self, issue_key: str, note: str, unack: bool = False) -> None:
        self.run("SET NOCOUNT ON; EXEC mon.usp_AckIssue @KeyPattern = ?, @Note = ?, @Unack = ?;",
                 [_escape_like(issue_key), note or None, 1 if unack else 0])

    def resolve_issue(self, issue_key: str, note: str) -> None:
        if not (note or "").strip():
            raise DbError("A note is required: say what was done to resolve the issue.")
        self.run("SET NOCOUNT ON; EXEC mon.usp_ResolveIssue @KeyPattern = ?, @Note = ?;", [_escape_like(issue_key), note])

    def mute_issue(self, issue_key: str, hours: int, reason: str) -> None:
        self.run("SET NOCOUNT ON; EXEC mon.usp_MuteIssue @KeyPattern = ?, @Hours = ?, @Reason = ?;",
                 [_escape_like(issue_key), int(hours), reason or "(no reason given)"])

    # -- apply ---------------------------------------------------------------------------------
    def apply(self, changes: ChangeSet) -> tuple[int, int]:
        """Returns (rows_updated, issues_closed). Raises ConflictError (nothing saved) on concurrency conflict."""
        if not len(changes):
            return 0, 0
        with self._lock:
            return self._apply(changes)

    def _apply(self, changes: ChangeSet) -> tuple[int, int]:
        conn = self._connection()
        conflicts: list[str] = []
        updated = 0
        conn.autocommit = False
        try:
            cur = conn.cursor()
            for (tab, key), row_changes in sorted(changes.by_row().items(), key=lambda kv: (kv[0][0], str(kv[0][1]))):
                sql, params = build_update(tab, key, row_changes)
                cur.execute(sql, params)
                if cur.rowcount == 0:
                    conflicts.append(f"{TABLES[tab]['table']}: {key}")
                else:
                    updated += 1
            if conflicts:
                conn.rollback()
                raise ConflictError(conflicts)
            conn.commit()
        except ConflictError:
            raise
        except Exception as exc:
            try:
                conn.rollback()
            except Exception:
                pass
            raise DbError("Apply failed, nothing was saved: " + _clean_odbc_error(str(exc))) from None
        finally:
            try:
                conn.autocommit = True
            except Exception:
                pass
        closed = 0
        try:   # short lock wait: if the engine is merging right now it closes them itself within seconds
            rs = self.one("SET NOCOUNT ON; DECLARE @n int; EXEC mon.usp_CloseDisabledIssues @Closed = @n OUTPUT, "
                          "@LockTimeoutMs = 3000; SELECT ISNULL(@n, 0) AS closed;")
            closed = int(rs.rows[0][0]) if rs.rows else 0
        except DbError:
            pass
        return updated, closed


    # -- [2.0] probe / doctor --------------------------------------------------------------------
    def probe(self) -> dict:
        """What is on this server - works without OPS.mon (and even without the OPS database)."""
        r = self.one(SQL_PROBE).first() or {}
        r["installed"] = bool(r.get("has_release") and r.get("has_setting"))
        if r.get("has_release"):
            last = self.one("SET NOCOUNT ON; SELECT TOP (1) version, status FROM mon.ReleaseHistory ORDER BY release_id DESC;").first() or {}
            ok = self.one("SET NOCOUNT ON; SELECT TOP (1) version FROM mon.ReleaseHistory WHERE status = 'COMPLETED' "
                          "ORDER BY release_id DESC;").first() or {}
            r["last_version"], r["last_status"] = last.get("version"), last.get("status")
            r["mon_version"] = ok.get("version")
        return r

    def self_heal(self, fix: bool) -> ResultSet:
        return self.one("SET NOCOUNT ON; EXEC mon.usp_SelfHeal @Fix = ?;", [1 if fix else 0])

    def self_test(self) -> ResultSet:
        sets = self.run("SET NOCOUNT ON; EXEC mon.usp_SelfTest;", timeout=300)
        return sets[-1] if sets else ResultSet([], [])

    def self_heal_log(self) -> ResultSet:
        return self.one("SET NOCOUNT ON; DECLARE @tz nvarchar(100) = ISNULL(mon.fn_Setting('display_time_zone'), N'Eastern Standard Time'); "
                        "SELECT TOP (200) CONVERT(varchar(19), mon.fn_UtcToLocal(action_utc, @tz), 120) AS [when], check_name, action, "
                        "succeeded, detail, done_by FROM mon.SelfHealLog ORDER BY self_heal_id DESC;")

    def resume_engine(self) -> None:
        self.run("SET NOCOUNT ON; UPDATE mon.Setting SET setting_value = N'1', modified_utc = SYSUTCDATETIME(), "
                 "modified_by = ORIGINAL_LOGIN() WHERE setting_name = 'engine_enabled'; "
                 "BEGIN TRY EXEC msdb.dbo.sp_update_job @job_name = N'MON - Engine', @enabled = 1; END TRY BEGIN CATCH END CATCH; "
                 "BEGIN TRY EXEC msdb.dbo.sp_start_job @job_name = N'MON - Engine'; END TRY BEGIN CATCH END CATCH;")

    def set_settings(self, values: dict[str, str]) -> int:
        """Direct update of existing settings (audited by the mon.Setting trigger)."""
        n = 0
        with self._lock:
            for name, value in values.items():
                sets = self._run("SET NOCOUNT ON; UPDATE mon.Setting SET setting_value = ?, modified_utc = SYSUTCDATETIME(), "
                                 "modified_by = ORIGINAL_LOGIN() WHERE setting_name = ?; SELECT @@ROWCOUNT AS n;",
                                 [value, name], 60)
                n += int(sets[-1].rows[0][0]) if sets and sets[-1].rows else 0
        return n

    # -- [2.0] DDL changes -----------------------------------------------------------------------
    def ddl_events(self, hours: int = 168, database: str = "", login: str = "") -> list[ResultSet]:
        return self.run("SET NOCOUNT ON; EXEC mon.usp_ShowDdlEvents @Hours = ?, @Database = ?, @Login = ?;",
                        [int(hours), database or None, (login.replace("*", "%") if login else None)], timeout=300)

    def ddl_status(self) -> dict:
        return self.one(SQL_DDL_STATUS).first() or {}

    # -- [2.0] email -----------------------------------------------------------------------------
    def email_preview(self, sql: str) -> list[ResultSet]:
        return self.run(sql, timeout=300)

    def send_mail(self, subject: str, html_body: str, recipients: str) -> dict:
        sets = self.run(SQL_SEND_MAIL, [recipients, subject[:255], html_body], timeout=120)
        return sets[-1].first() if sets else {}

    def mail_item(self, mailitem_id: int) -> dict:
        sets = self.run(SQL_MAIL_ITEM, [int(mailitem_id), int(mailitem_id)])
        return sets[0].first() if sets and sets[0].rows else {}

    def mail_profiles(self) -> ResultSet:
        try:
            return self.one(SQL_MAIL_ACCOUNTS)
        except DbError:
            return self.one("SET NOCOUNT ON; EXEC msdb.dbo.sysmail_help_principalprofile_sp;")

    def mail_xps(self) -> int | None:
        r = self.one("SET NOCOUNT ON; SELECT CONVERT(int, value_in_use) AS v FROM sys.configurations WHERE name = 'Database Mail XPs';").first()
        return None if not r else r.get("v")

    def create_mail_profile(self, profile: str, email: str, display: str, replyto: str, server: str, port: int,
                            ssl: bool, username: str, password: str) -> None:
        self.run(SQL_CREATE_MAIL, [profile, email, display, replyto or None, server, int(port), 1 if ssl else 0,
                                   username or None, password or None, profile, profile, profile, profile, profile])


    # -- [2.1] config drift / live reports ----------------------------------------------------------
    def config_drift(self, only_drift: bool = False) -> ResultSet:
        return self.one("SET NOCOUNT ON; EXEC mon.usp_ShowConfigDrift @OnlyDrift = ?;", [1 if only_drift else 0])

    def accept_baseline(self, database: str) -> None:
        self.run("SET NOCOUNT ON; EXEC mon.usp_AcceptConfigBaseline @DatabaseName = ?;", [database], timeout=300)

    def live_blocking(self) -> ResultSet:
        return self.one(SQL_LIVE_BLOCKING)

    def live_activity(self) -> ResultSet:
        return self.one(SQL_LIVE_ACTIVITY)


    # -- [2.3] time-window / current-activity emails --------------------------------------------------
    def window_data(self, hours: int) -> dict:
        names = ["changes", "blocking", "jobs", "deadlocks", "errorlog", "cpu", "logins", "ddl"]
        sets = self.run(SQL_WINDOW, [int(hours)], timeout=300)
        return dict(zip(names, sets))

    def now_data(self) -> dict:
        names = ["blocking", "requests", "open_tran", "tempdb", "waits", "cpu"]
        sets = self.run(SQL_NOW, timeout=120)
        return dict(zip(names, sets))


    # -- [2.4] runbooks / diagnose ------------------------------------------------------------------
    def runbooks(self) -> ResultSet:
        try:
            return self.one("SET NOCOUNT ON; SELECT check_code, title, first_step, steps, fix_sql, guide FROM mon.Runbook "
                            "ORDER BY check_code;")
        except Exception:                                  # OPS.mon 5.13.0 / 5.13.1: no guide column yet
            return self.one("SET NOCOUNT ON; SELECT check_code, title, first_step, steps, fix_sql FROM mon.Runbook "
                            "ORDER BY check_code;")

    def diagnose(self, issue_key: str = "", check: str = "", database: str = "") -> list[ResultSet]:
        return self.run("SET NOCOUNT ON; EXEC mon.usp_Diagnose @IssueKey = ?, @Check = ?, @Database = ?;",
                        [issue_key or None, check or None, database or None], timeout=300)


SQL_WINDOW = r"""
SET NOCOUNT ON;
DECLARE @h int = ?;
DECLARE @tz nvarchar(100) = ISNULL(mon.fn_Setting('display_time_zone'), N'Eastern Standard Time'),
        @since datetime2(0) = DATEADD(HOUR, -@h, SYSUTCDATETIME());
SELECT CONVERT(varchar(16), mon.fn_UtcToLocal(c.change_utc, @tz), 120) AS [when], c.change_type AS [change],
       ISNULL(c.new_severity, c.old_severity) AS severity, i.category, i.database_name AS [database], i.title
FROM mon.IssueChange AS c JOIN mon.Issue AS i ON i.issue_id = c.issue_id
WHERE c.change_utc >= @since ORDER BY c.change_utc DESC;
SELECT CONVERT(varchar(16), mon.fn_UtcToLocal(e.blocked_since_utc, @tz), 120) AS [started],
       CASE WHEN e.is_open = 1 THEN 'OPEN' ELSE 'ended' END AS [state],
       CONCAT(DATEDIFF(SECOND, e.blocked_since_utc, ISNULL(e.ended_utc, e.last_seen_utc)) / 60, N' min') AS duration,
       e.max_blocked_count AS [max blocked], e.head_session_id AS [head session], e.head_login AS [head login],
       e.head_host AS [host], e.head_program AS [program], e.head_database AS [database], e.top_wait_type AS [wait],
       LEFT(e.head_sql, 300) AS [head statement]
FROM mon.BlockingEpisode AS e WHERE e.last_seen_utc >= @since ORDER BY e.blocked_since_utc DESC;
SELECT CONVERT(varchar(16), mon.fn_UtcToLocal(f.run_start_utc, @tz), 120) AS [started], f.job_name AS job,
       f.failed_step_name AS [step], CONCAT(f.duration_s / 60, N' min') AS duration, LEFT(f.message, 400) AS message
FROM mon.AgentFailure AS f WHERE f.run_start_utc >= @since ORDER BY f.run_start_utc DESC;
SELECT CONVERT(varchar(16), mon.fn_UtcToLocal(d.event_utc, @tz), 120) AS [when], d.database_name AS [database],
       d.process_count AS processes, d.victim_login AS [victim login], d.victim_app AS [victim app], d.objects,
       LEFT(d.victim_sql, 300) AS [victim statement]
FROM mon.Deadlock AS d WHERE d.event_utc >= @since ORDER BY d.event_utc DESC;
SELECT CONVERT(varchar(16), mon.fn_UtcToLocal(l.log_utc, @tz), 120) AS [when], l.severity, l.error_number AS [error],
       LEFT(l.message, 500) AS message
FROM mon.ErrorLogEvent AS l WHERE l.log_utc >= @since ORDER BY l.log_utc DESC;
SELECT CONVERT(int, AVG(CONVERT(int, c.sql_cpu_pct))) AS [avg SQL CPU %], MAX(c.sql_cpu_pct) AS [peak SQL CPU %],
       (SELECT TOP (1) CONVERT(varchar(16), mon.fn_UtcToLocal(x.sample_utc, @tz), 120) FROM mon.CpuSample AS x
        WHERE x.sample_utc >= @since ORDER BY x.sql_cpu_pct DESC, x.sample_utc DESC) AS [peak at],
       MAX(c.other_cpu_pct) AS [peak other CPU %], COUNT(*) AS samples
FROM mon.CpuSample AS c WHERE c.sample_utc >= @since;
SELECT f.login_name AS [login], f.client_address AS [client], f.reason, SUM(f.failures) AS failures
FROM mon.LoginFailure AS f WHERE f.hour_utc >= DATEADD(HOUR, -1, @since)
GROUP BY f.login_name, f.client_address, f.reason ORDER BY failures DESC;
IF OBJECT_ID(N'mon.DdlEvent', N'U') IS NOT NULL
    EXEC sys.sp_executesql N'SELECT CONVERT(varchar(16), mon.fn_UtcToLocal(e.event_utc, @tz), 120) AS [when], e.action,
           e.object_type AS [type], e.database_name AS [database], e.object_name AS [object], e.login_name AS [who],
           e.host_name AS [host], e.source FROM mon.DdlEvent AS e WHERE e.event_utc >= @since ORDER BY e.event_utc DESC;',
         N'@tz nvarchar(100), @since datetime2(0)', @tz = @tz, @since = @since;
ELSE
    SELECT CAST(NULL AS varchar(16)) AS [when] WHERE 1 = 0;
"""

SQL_NOW = r"""
SET NOCOUNT ON;
WITH B AS (SELECT DISTINCT blocking_session_id AS sid FROM sys.dm_exec_requests WHERE blocking_session_id > 0)
SELECT s.session_id AS [session],
       CASE WHEN b.sid IS NOT NULL AND ISNULL(r.blocking_session_id, 0) = 0 THEN 'HEAD BLOCKER'
            WHEN b.sid IS NOT NULL THEN 'BLOCKED + BLOCKING' ELSE 'BLOCKED' END AS role,
       NULLIF(r.blocking_session_id, 0) AS [blocked by], DB_NAME(COALESCE(r.database_id, s.database_id)) AS [database],
       r.wait_type AS [wait], CONVERT(int, r.wait_time / 1000) AS [wait s], s.login_name AS [login], s.host_name AS [host],
       s.program_name AS [program], LEFT(COALESCE(t.text, t2.text), 400) AS [statement]
FROM sys.dm_exec_sessions AS s
LEFT JOIN sys.dm_exec_requests AS r ON r.session_id = s.session_id
LEFT JOIN B AS b ON b.sid = s.session_id
LEFT JOIN sys.dm_exec_connections AS c ON c.session_id = s.session_id
OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) AS t
OUTER APPLY sys.dm_exec_sql_text(c.most_recent_sql_handle) AS t2
WHERE b.sid IS NOT NULL OR r.blocking_session_id > 0
ORDER BY CASE WHEN b.sid IS NOT NULL AND ISNULL(r.blocking_session_id, 0) = 0 THEN 0 ELSE 1 END, [wait s] DESC;
SELECT TOP (25) r.session_id AS [session], DB_NAME(r.database_id) AS [database], r.status, r.command,
       DATEDIFF(SECOND, r.start_time, GETDATE()) AS [running s], r.wait_type AS [wait], r.cpu_time / 1000 AS [cpu s],
       r.logical_reads AS reads, CONVERT(decimal(12,1), r.granted_query_memory * 8 / 1024.0) AS [grant MB],
       s.login_name AS [login], s.host_name AS [host], s.program_name AS [program], LEFT(t.text, 300) AS [statement]
FROM sys.dm_exec_requests AS r JOIN sys.dm_exec_sessions AS s ON s.session_id = r.session_id
OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) AS t
WHERE s.is_user_process = 1 AND r.session_id <> @@SPID
ORDER BY [running s] DESC;
SELECT TOP (25) st.session_id AS [session], DB_NAME(dt.database_id) AS [database],
       DATEDIFF(SECOND, at.transaction_begin_time, GETDATE()) / 60 AS [open min], s.status, s.login_name AS [login],
       s.host_name AS [host], s.program_name AS [program],
       CONVERT(decimal(12,1), dt.database_transaction_log_bytes_used / 1048576.0) AS [log MB]
FROM sys.dm_tran_session_transactions AS st
JOIN sys.dm_tran_active_transactions AS at ON at.transaction_id = st.transaction_id
LEFT JOIN sys.dm_tran_database_transactions AS dt ON dt.transaction_id = st.transaction_id AND dt.database_id > 4
JOIN sys.dm_exec_sessions AS s ON s.session_id = st.session_id
WHERE st.session_id <> @@SPID AND at.transaction_begin_time < DATEADD(MINUTE, -1, GETDATE())
ORDER BY at.transaction_begin_time;
SELECT CONVERT(decimal(12,1), SUM(u.unallocated_extent_page_count) * 8 / 1024.0) AS [free MB],
       CONVERT(decimal(12,1), SUM(u.version_store_reserved_page_count) * 8 / 1024.0) AS [version store MB],
       CONVERT(decimal(12,1), SUM(u.user_object_reserved_page_count) * 8 / 1024.0) AS [user objects MB],
       CONVERT(decimal(12,1), SUM(u.internal_object_reserved_page_count) * 8 / 1024.0) AS [internal objects MB]
FROM tempdb.sys.dm_db_file_space_usage AS u;
SELECT TOP (10) w.wait_type AS [wait], COUNT(*) AS tasks, MAX(w.wait_duration_ms) / 1000 AS [longest s]
FROM sys.dm_os_waiting_tasks AS w JOIN sys.dm_exec_sessions AS s ON s.session_id = w.session_id AND s.is_user_process = 1
GROUP BY w.wait_type ORDER BY tasks DESC;
SELECT CONVERT(int, AVG(CONVERT(int, c.sql_cpu_pct))) AS [SQL CPU % (15 min avg)], MAX(c.sql_cpu_pct) AS [peak %]
FROM mon.CpuSample AS c WHERE c.sample_utc >= DATEADD(MINUTE, -15, SYSUTCDATETIME());
"""


SQL_LIVE_BLOCKING = r"""
SET NOCOUNT ON;
WITH B AS (SELECT DISTINCT blocking_session_id AS sid FROM sys.dm_exec_requests WHERE blocking_session_id > 0)
SELECT s.session_id,
       CASE WHEN b.sid IS NOT NULL AND ISNULL(r.blocking_session_id, 0) = 0 THEN 'HEAD BLOCKER'
            WHEN b.sid IS NOT NULL THEN 'BLOCKED + BLOCKING' ELSE 'BLOCKED' END AS role,
       NULLIF(r.blocking_session_id, 0) AS blocked_by,
       DB_NAME(COALESCE(r.database_id, s.database_id)) AS database_name,
       r.wait_type, CONVERT(int, r.wait_time / 1000) AS wait_s, s.status,
       DATEDIFF(SECOND, COALESCE(r.start_time, s.last_request_start_time), GETDATE()) AS running_s,
       s.open_transaction_count AS open_tran, s.login_name, s.host_name, s.program_name,
       LEFT(COALESCE(t.text, t2.text), 600) AS sql_text
FROM sys.dm_exec_sessions AS s
LEFT JOIN sys.dm_exec_requests AS r ON r.session_id = s.session_id
LEFT JOIN B AS b ON b.sid = s.session_id
LEFT JOIN sys.dm_exec_connections AS c ON c.session_id = s.session_id
OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) AS t
OUTER APPLY sys.dm_exec_sql_text(c.most_recent_sql_handle) AS t2
WHERE b.sid IS NOT NULL OR r.blocking_session_id > 0
ORDER BY CASE WHEN b.sid IS NOT NULL AND ISNULL(r.blocking_session_id, 0) = 0 THEN 0 ELSE 1 END, wait_s DESC;
"""

SQL_LIVE_ACTIVITY = r"""
SET NOCOUNT ON;
SELECT TOP (50) r.session_id, DB_NAME(r.database_id) AS database_name, r.status, r.command,
       DATEDIFF(SECOND, r.start_time, GETDATE()) AS running_s, r.wait_type, CONVERT(int, r.wait_time / 1000) AS wait_s,
       NULLIF(r.blocking_session_id, 0) AS blocked_by, r.cpu_time / 1000 AS cpu_s, r.logical_reads,
       CONVERT(decimal(12,1), r.granted_query_memory * 8 / 1024.0) AS grant_mb, s.login_name, s.host_name, s.program_name,
       LEFT(t.text, 400) AS sql_text
FROM sys.dm_exec_requests AS r
JOIN sys.dm_exec_sessions AS s ON s.session_id = r.session_id
OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) AS t
WHERE s.is_user_process = 1 AND r.session_id <> @@SPID
ORDER BY running_s DESC;
"""


SQL_PROBE = r"""
SET NOCOUNT ON;
SELECT DB_NAME() AS database_name, @@SERVERNAME AS server_name, ORIGINAL_LOGIN() AS login_name,
       CASE WHEN DB_ID(N'OPS') IS NULL THEN 0 ELSE 1 END AS has_ops_db,
       CASE WHEN OBJECT_ID(N'mon.ReleaseHistory', N'U') IS NULL THEN 0 ELSE 1 END AS has_release,
       CASE WHEN OBJECT_ID(N'mon.fn_Setting') IS NULL THEN 0 ELSE 1 END AS has_setting,
       CONVERT(nvarchar(128), SERVERPROPERTY('ProductVersion')) AS sql_version,
       CONVERT(nvarchar(128), SERVERPROPERTY('Edition')) AS sql_edition,
       SYSUTCDATETIME() AS now_utc;
"""

SQL_DDL_STATUS = r"""
SET NOCOUNT ON;
SELECT (SELECT setting_value FROM mon.Setting WHERE setting_name = 'ddl_capture') AS mode,
       CASE WHEN EXISTS (SELECT 1 FROM sys.dm_xe_sessions WHERE name = N'MON_DDL') THEN 1 ELSE 0 END AS xe_running,
       c.last_success_utc, c.consecutive_failures, c.last_error_message,
       (SELECT COUNT(*) FROM mon.DdlEvent WHERE event_utc >= DATEADD(DAY, -1, SYSUTCDATETIME())) AS last_24h,
       (SELECT TOP (1) source FROM mon.DdlEvent ORDER BY ddl_event_id DESC) AS source
FROM (SELECT 1 AS x) AS one
LEFT JOIN mon.ComponentStatus AS c ON c.component_name = 'DDL_CAPTURE';
"""

SQL_SEND_MAIL = r"""
SET NOCOUNT ON;
DECLARE @id int, @p sysname = mon.fn_Setting('mail_profile'), @r nvarchar(max) = ?, @s nvarchar(255) = ?, @b nvarchar(max) = ?;
EXEC msdb.dbo.sp_send_dbmail @profile_name = @p, @recipients = @r, @subject = @s, @body = @b, @body_format = 'HTML',
     @mailitem_id = @id OUTPUT;
SELECT @id AS mailitem_id, @p AS profile_name;
"""

SQL_MAIL_ITEM = r"""
SET NOCOUNT ON;
SELECT i.mailitem_id, i.sent_status, i.sent_date, i.recipients,
       (SELECT TOP (1) l.description FROM msdb.dbo.sysmail_event_log AS l WHERE l.mailitem_id = ? ORDER BY l.log_id DESC) AS last_log
FROM msdb.dbo.sysmail_allitems AS i WHERE i.mailitem_id = ?;
"""

SQL_MAIL_ACCOUNTS = r"""
SET NOCOUNT ON;
SELECT p.name AS profile_name, a.name AS account_name, a.email_address, a.display_name, a.replyto_address,
       s.servername, s.port, s.enable_ssl, s.username
FROM msdb.dbo.sysmail_profile AS p
LEFT JOIN msdb.dbo.sysmail_profileaccount AS pa ON pa.profile_id = p.profile_id
LEFT JOIN msdb.dbo.sysmail_account AS a ON a.account_id = pa.account_id
LEFT JOIN msdb.dbo.sysmail_server AS s ON s.account_id = a.account_id
ORDER BY p.name, pa.sequence_number;
"""

SQL_CREATE_MAIL = r"""
SET NOCOUNT ON;
DECLARE @profile sysname = ?, @email nvarchar(128) = ?, @display nvarchar(128) = ?, @reply nvarchar(128) = ?,
        @server sysname = ?, @port int = ?, @ssl bit = ?, @user nvarchar(128) = ?, @pwd nvarchar(128) = ?;
IF NOT EXISTS (SELECT 1 FROM msdb.dbo.sysmail_account WHERE name = @profile)
    EXEC msdb.dbo.sysmail_add_account_sp @account_name = @profile, @email_address = @email, @display_name = @display,
         @replyto_address = @reply, @mailserver_name = @server, @port = @port, @enable_ssl = @ssl,
         @username = @user, @password = @pwd;
IF NOT EXISTS (SELECT 1 FROM msdb.dbo.sysmail_profile WHERE name = ?)
    EXEC msdb.dbo.sysmail_add_profile_sp @profile_name = @profile;
IF NOT EXISTS (SELECT 1 FROM msdb.dbo.sysmail_profileaccount AS pa
               JOIN msdb.dbo.sysmail_profile AS p ON p.profile_id = pa.profile_id
               JOIN msdb.dbo.sysmail_account AS a ON a.account_id = pa.account_id
               WHERE p.name = ? AND a.name = ?)
    EXEC msdb.dbo.sysmail_add_profileaccount_sp @profile_name = @profile, @account_name = @profile, @sequence_number = 1;
IF NOT EXISTS (SELECT 1 FROM msdb.dbo.sysmail_principalprofile AS pp JOIN msdb.dbo.sysmail_profile AS p ON p.profile_id = pp.profile_id
               WHERE p.name = ? AND pp.principal_sid = 0x00)
    EXEC msdb.dbo.sysmail_add_principalprofile_sp @profile_name = @profile, @principal_name = N'public', @is_default = 0;
IF OBJECT_ID(N'mon.Setting', N'U') IS NOT NULL
    UPDATE mon.Setting SET setting_value = ?, modified_utc = SYSUTCDATETIME(), modified_by = ORIGINAL_LOGIN()
    WHERE setting_name = 'mail_profile';
"""


class ConflictError(DbError):
    def __init__(self, rows: list[str]):
        self.rows = rows
        super().__init__("Nothing was saved: these rows were changed by someone else since you loaded them:\n  "
                         + "\n  ".join(rows) + "\nRefresh and apply again.")


def _escape_like(key: str) -> str:
    """Exact-match an issue key through the procs' LIKE @KeyPattern."""
    return re.sub(r"([\[%_])", r"[\1]", key)


def to_text(v: Any) -> str:
    if v is None:
        return ""
    if isinstance(v, bool):
        return "yes" if v else "no"
    if isinstance(v, _dt.datetime):
        return v.strftime("%Y-%m-%d %H:%M")
    if isinstance(v, decimal.Decimal):
        return format(v.normalize(), "f") if v == v.to_integral() else str(v)
    return str(v)
