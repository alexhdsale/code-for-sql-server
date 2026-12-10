"""[2.0] Non-UI logic behind the new MON Editor pages (unit tested without SQL Server):

* T-SQL script runner: splits on GO like SSMS, runs batch by batch, collects PRINT / RAISERROR
  messages, result sets and errors (Deploy SQL page, Install / upgrade OPS.mon).
* The OPS.mon installer bundled in the exe (+ setting the new-server label, reading its version).
* Test emails: the real OPS.mon emails rendered with @PreviewOnly = 1, plus sample alerts.
* Recipients parsing / validation.
"""
from __future__ import annotations

import datetime as _dt
import html
import re
import sys
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable

from .db import ResultSet, _clean_odbc_error

# ----------------------------------------------------------------------------------------------
#  GO splitting
# ----------------------------------------------------------------------------------------------
_GO = re.compile(r"^[ \t]*GO(?:[ \t]+(\d+))?[ \t]*(?:--.*)?$", re.IGNORECASE)


def split_batches(script: str) -> list[tuple[str, int, int]]:
    """Split a script on GO lines (outside comments / strings) like SSMS.
    Returns [(batch_text, repeat_count, first_line_number)]; empty batches are dropped."""
    batches: list[tuple[str, int, int]] = []
    cur: list[str] = []
    start = 1
    in_block = 0          # /* */ nesting depth
    in_str = False        # inside '...'
    for no, line in enumerate(script.splitlines(), 1):
        if in_block == 0 and not in_str:
            m = _GO.match(line)
            if m:
                text = "\n".join(cur)
                if text.strip():
                    batches.append((text, int(m.group(1) or 1), start))
                cur, start = [], no + 1
                continue
        cur.append(line)
        i, n = 0, len(line)
        while i < n:
            two = line[i:i + 2]
            if in_str:
                if line[i] == "'":
                    if i + 1 < n and line[i + 1] == "'":
                        i += 2
                        continue
                    in_str = False
            elif in_block:
                if two == "/*":
                    in_block += 1
                    i += 1
                elif two == "*/":
                    in_block -= 1
                    i += 1
            else:
                if two == "--":
                    break
                if two == "/*":
                    in_block += 1
                    i += 1
                elif line[i] == "'":
                    in_str = True
            i += 1
    text = "\n".join(cur)
    if text.strip():
        batches.append((text, 1, start))
    return batches


# ----------------------------------------------------------------------------------------------
#  Script runner
# ----------------------------------------------------------------------------------------------
@dataclass
class BatchOutcome:
    line: int
    ok: bool
    messages: list[str] = field(default_factory=list)
    error: str = ""
    sets: list[ResultSet] = field(default_factory=list)
    seconds: float = 0.0
    error_number: int = 0
    rowcounts: list[int] = field(default_factory=list)
    lines: list[str] = field(default_factory=list)     # [2.4] SSMS "Messages" lines in order


@dataclass
class ScriptResult:
    target: str
    batches: list[BatchOutcome] = field(default_factory=list)
    connect_error: str = ""
    seconds: float = 0.0

    @property
    def errors(self) -> list[BatchOutcome]:
        return [b for b in self.batches if not b.ok]

    @property
    def ok(self) -> bool:
        return not self.connect_error and not self.errors

    def last_sets(self) -> list[ResultSet]:
        for b in reversed(self.batches):
            if b.sets:
                return b.sets
        return []

    def ssms_text(self, completed: str | None = None) -> str:
        """[2.4] The Messages tab as SSMS shows it: PRINT lines, '(n rows affected)', 'Msg n, Level 16, State 1, Line n',
        'Commands completed successfully.' / 'Completion time: ...'."""
        if self.connect_error:
            return f"Cannot connect to {self.target}.\n{self.connect_error}"
        out: list[str] = []
        for b in self.batches:
            out.extend(b.lines)
        if not any(not b.ok for b in self.batches) and not any(b.lines for b in self.batches):
            out.append("Commands completed successfully.")
        out.append("")
        out.append(f"Completion time: {completed or _dt.datetime.now().astimezone().isoformat(timespec='microseconds')}")
        return "\n".join(out)

    def text(self) -> str:
        out = [f"===== {self.target} ====="]
        if self.connect_error:
            out.append(f"CONNECT FAILED: {self.connect_error}")
            return "\n".join(out)
        for b in self.batches:
            out.extend(b.messages)
            for rs in b.sets:
                out.append(f"({len(rs.rows)} row(s): {', '.join(rs.columns[:8])}{' ...' if len(rs.columns) > 8 else ''})")
            if b.error:
                out.append(f"Msg (batch starting at line {b.line}): {b.error}")
        out.append(f"----- {len(self.batches)} batch(es), {len(self.errors)} error(s), {self.seconds:.1f} s -----")
        return "\n".join(out)


_NUM = re.compile(r"\((\d+)\)\s*(?:\(SQL\w+\))?\s*$")


def _native(raw: str) -> int:
    m = _NUM.search(raw.strip())
    return int(m.group(1)) if m else 0


def _messages(cur) -> list[str]:
    out = []
    for m in getattr(cur, "messages", None) or []:
        txt = m[1] if isinstance(m, (tuple, list)) and len(m) > 1 else str(m)
        txt = _clean_odbc_error(str(txt))
        if txt:
            out.append(txt)
    return out


def run_script(conn, script: str, target: str = "", stop_on_error: bool = False, timeout: int = 3600,
               on_progress: Callable[[str], None] | None = None) -> ScriptResult:
    """Run a GO-separated script on one open pyodbc connection (autocommit), like SSMS does."""
    res = ScriptResult(target)
    t0 = time.time()
    try:
        conn.timeout = timeout
    except Exception:
        pass
    batches = split_batches(script)
    for i, (sql, repeat, line) in enumerate(batches, 1):
        for _ in range(repeat):
            b = BatchOutcome(line, True)
            tb = time.time()
            cur = conn.cursor()

            def take_msgs():
                m = _messages(cur)
                b.messages.extend(m)
                b.lines.extend(m)

            def take_rows():
                rc = getattr(cur, "rowcount", -1)
                if isinstance(rc, int) and rc >= 0 and not cur.description:
                    b.rowcounts.append(rc)
                    b.lines.append(f"({rc} row{'s' if rc != 1 else ''} affected)")

            def take_error(exc):
                raw = str(exc)
                b.ok, b.error, b.error_number = False, _clean_odbc_error(raw), _native(raw)
                b.lines.append(f"Msg {b.error_number or 50000}, Level 16, State 1, Line {line}")
                b.lines.append(b.error)

            try:
                cur.execute(sql)
                while True:
                    take_msgs()
                    if cur.description:
                        cols = [d[0] for d in cur.description]
                        rows = [list(r) for r in cur.fetchall()]
                        b.sets.append(ResultSet(cols, rows))
                        b.lines.append(f"({len(rows)} row{'s' if len(rows) != 1 else ''} affected)")
                    else:
                        take_rows()
                    try:
                        if not cur.nextset():
                            break
                    except Exception as exc:        # error raised after an earlier result / message
                        take_msgs()
                        take_error(exc)
                        break
            except Exception as exc:
                take_msgs()
                take_error(exc)
            finally:
                try:
                    cur.close()
                except Exception:
                    pass
            b.seconds = time.time() - tb
            res.batches.append(b)
            if on_progress:
                on_progress(f"{target}: batch {i}/{len(batches)}" + ("" if b.ok else " - error"))
            if not b.ok and stop_on_error:
                res.seconds = time.time() - t0
                return res
    res.seconds = time.time() - t0
    return res


# ----------------------------------------------------------------------------------------------
#  Bundled installer
# ----------------------------------------------------------------------------------------------
def installer_path() -> Path | None:
    """MON_Install.sql shipped inside the exe (PyInstaller) or, from source, the repo's install folder."""
    here = Path(__file__).resolve().parent
    cands = [here / "sql" / "MON_Install.sql"]
    base = getattr(sys, "_MEIPASS", None)
    if base:
        cands.insert(0, Path(base) / "mon_editor" / "sql" / "MON_Install.sql")
    cands.append(here.parent.parent.parent / "install" / "MON_Install.sql")     # ops-mon/install
    for c in cands:
        if c.is_file():
            return c
    return None


def installer_text() -> str:
    p = installer_path()
    if p is None:
        raise FileNotFoundError("MON_Install.sql is not bundled in this build.")
    return p.read_text(encoding="utf-8-sig")


_VER = re.compile(r"DECLARE @version varchar\(20\) = '([0-9.]+)';")


def installer_version(text: str | None = None) -> str:
    try:
        m = _VER.search(text if text is not None else installer_text())
    except FileNotFoundError:
        return ""
    return m.group(1) if m else ""


_LABEL = re.compile(r"^(DECLARE @NewServerLabel nvarchar\(128\) = N')(.*?)(';)", re.MULTILINE)


def set_new_server_label(text: str, label: str) -> str:
    """Fill @NewServerLabel (used only on a server that has no label yet; an existing label is kept)."""
    label = (label or "").strip().replace("'", "''")
    new, n = _LABEL.subn(lambda m: m.group(1) + label + m.group(3), text, count=1)
    if n != 1:
        raise ValueError("@NewServerLabel line not found in the installer.")
    return new


def ver_tuple(v: str) -> tuple:
    out = []
    for part in (str(v or "0").split() or ["0"])[0].split("."):
        try:
            out.append(int(part))
        except ValueError:
            out.append(0)
    return tuple(out + [0] * (3 - len(out)))


# ----------------------------------------------------------------------------------------------
#  Recipients
# ----------------------------------------------------------------------------------------------
_EMAIL = re.compile(r"^[^@\s;,<>]+@[^@\s;,<>]+\.[A-Za-z]{2,}$")
RECIPIENT_SETTINGS = [
    ("alert_recipients", "Alerts", "Immediate alert mail (CRITICAL / WARNING changes, RESOLVED)"),
    ("report_recipients", "Daily report", "Daily digest / full report / weekly heartbeat"),
    ("summary_recipients", "Summary", "Short daily summary (empty = Daily report list)"),
    ("tempdb_report_recipients", "tempdb check", "Daily tempdb check mail (empty = Daily report list)"),
]


def parse_recipients(value: str | None) -> list[str]:
    seen, out = set(), []
    for part in re.split(r"[;,\s]+", value or ""):
        p = part.strip()
        if p and p.lower() not in seen:
            seen.add(p.lower())
            out.append(p)
    return out


def invalid_recipients(items: list[str]) -> list[str]:
    return [x for x in items if not _EMAIL.match(x)]


def join_recipients(items: list[str]) -> str:
    return ";".join(parse_recipients(";".join(items)))


# ----------------------------------------------------------------------------------------------
#  Test emails
# ----------------------------------------------------------------------------------------------
@dataclass
class EmailKind:
    key: str
    label: str
    tip: str
    preview_sql: str | None = None       # real OPS.mon email (@PreviewOnly = 1)
    sample: str | None = None            # sample alert type when no real content
    recipients_setting: str = "report_recipients"


EMAIL_KINDS = [
    EmailKind("digest", "Daily report (full)", "The full daily report as it would be sent now.",
              "SET NOCOUNT ON; EXEC mon.usp_SendDailyDigest @Force = 1, @PreviewOnly = 1;"),
    EmailKind("summary", "Daily summary (short)", "The short all-good summary as it would be sent now.",
              "SET NOCOUNT ON; EXEC mon.usp_SendSummary @PreviewOnly = 1;", recipients_setting="summary_recipients"),
    EmailKind("tempdb", "tempdb check", "Yesterday's tempdb check mail (forced, even when all is fine).",
              "SET NOCOUNT ON; EXEC mon.usp_SendTempdbReport @PreviewOnly = 1, @Force = 1;",
              recipients_setting="tempdb_report_recipients"),
    EmailKind("alerts", "Pending alerts", "The alert mail the engine would send right now (pending changes only).",
              "SET NOCOUNT ON; EXEC mon.usp_SendAlertsCore @PreviewOnly = 1;", recipients_setting="alert_recipients"),
    EmailKind("blocking", "Sample: blocking", "Sample CRITICAL blocking alert (format test).", sample="blocking",
              recipients_setting="alert_recipients"),
    EmailKind("backup", "Sample: backup overdue", "Sample CRITICAL backup alert.", sample="backup",
              recipients_setting="alert_recipients"),
    EmailKind("jobfail", "Sample: job failed", "Sample Agent job failure alert.", sample="jobfail",
              recipients_setting="alert_recipients"),
    EmailKind("io", "Sample: I/O pressure", "Sample storage I/O pressure alert.", sample="io",
              recipients_setting="alert_recipients"),
    EmailKind("disk", "Sample: disk space", "Sample low free space alert.", sample="disk",
              recipients_setting="alert_recipients"),
    EmailKind("resolved", "Sample: resolved", "Sample RESOLVED mail.", sample="resolved",
              recipients_setting="alert_recipients"),
    EmailKind("ping", "Delivery test", "One-line mail: proves Database Mail, the profile and the recipients work.",
              sample="ping", recipients_setting="alert_recipients"),
]
EMAIL_KIND = {k.key: k for k in EMAIL_KINDS}

_SAMPLES = {
    "blocking": ("CRITICAL", "BLOCKING", "FrontOffice", "Blocking 14m - session 254 (app_user) blocking 6 session(s)",
                 "Head blocker: session 254, login app_user, host APP-WEB-03, program .Net SqlClient, open transaction 15m, "
                 "last statement UPDATE dbo.Orders SET ... Waits: LCK_M_X. Kill only after checking with the owner: KILL 254;"),
    "backup": ("CRITICAL", "BACKUP", "MIO_PARTY", "LOG backup OVERDUE: MIO_PARTY - last 2h 10m ago (SLA 30m)",
               "Last LOG backup 2h 10m ago, SLA 30 minutes. Check the RDS backup task / the log backup job; log will keep growing."),
    "jobfail": ("WARNING", "AGENT", None, "Agent job failed: Nightly ETL load (step 3: Load facts)",
                "Step 3 'Load facts' failed after 12m: Msg 2627 Violation of PRIMARY KEY constraint. Re-run after the data fix."),
    "io": ("WARNING", "PERF", "MARKET_DW", "Storage I/O pressure: write latency 240 ms for 7 minutes (MARKET_DW_log.ldf)",
           "Average write latency 240 ms/IO (limit 200) for 7 minutes on MARKET_DW_log.ldf, 18,400 writes. "
           "Check RDS storage throughput (IOPS / burst balance) and the workload running now."),
    "disk": ("CRITICAL", "STORAGE", None, "Storage D:\\ 8% free (limit 10%)",
             "Volume D:\\ has 41 GB free of 512 GB. Largest growth last 24 h: MIO_LOAD (+18 GB). Increase allocated storage or clean up."),
    "resolved": ("RESOLVED", "BLOCKING", "FrontOffice", "RESOLVED: Blocking - session 254 (lasted 22m)",
                 "The blocking chain cleared at the last sample. Total duration 22 minutes, 6 sessions waited."),
}


def sample_email(kind: str, label: str, now: _dt.datetime | None = None) -> tuple[str, str]:
    """(subject, html) for a sample alert, in the OPS.mon alert style, clearly marked as a TEST."""
    now = now or _dt.datetime.now()
    esc = html.escape
    if kind == "ping":
        subj = f"[{label}] MON delivery test"
        body = (f"<html><body style='font-family:Segoe UI,Arial,sans-serif;font-size:13px'>"
                f"<p>This is a <b>delivery test</b> from MON Editor for <b>{esc(label)}</b> at {now:%Y-%m-%d %H:%M}.</p>"
                f"<p>Database Mail, the profile and this recipient list work. No action needed.</p></body></html>")
        return subj, body
    sev, cat, db, title, detail = _SAMPLES[kind]
    color = {"CRITICAL": "#dc2626", "WARNING": "#b7791f", "RESOLVED": "#16a34a"}[sev]
    subj = f"[{label}] {sev}: {title}"
    body = (
        "<html><body style='margin:0;font-family:Segoe UI,Arial,sans-serif;font-size:13px;color:#1f2937'>"
        "<table width='100%' cellpadding='0' cellspacing='0'><tr><td style='padding:16px'>"
        f"<div style='background:#fff7ed;border:1px solid #f59e0b;border-radius:6px;padding:8px 12px;margin-bottom:12px'>"
        f"<b>TEST</b> - sample alert sent from MON Editor to check the format and delivery. Nothing is wrong.</div>"
        f"<div style='font-size:16px;font-weight:600'>{esc(label)} - {sev.lower()} change</div>"
        f"<table cellpadding='6' cellspacing='0' style='border-collapse:collapse;margin-top:10px;width:100%'>"
        f"<tr style='background:#1e3a5f;color:#fff'><th align='left'>Severity</th><th align='left'>Check</th>"
        f"<th align='left'>Database</th><th align='left'>What</th></tr>"
        f"<tr style='border-bottom:1px solid #e5e7eb'><td style='color:{color};font-weight:700'>{sev}</td><td>{cat}</td>"
        f"<td>{esc(db or '(server)')}</td><td>{esc(title)}</td></tr></table>"
        f"<p style='margin-top:12px'>{esc(detail)}</p>"
        f"<p style='color:#6b7280;font-size:11px'>Generated {now:%Y-%m-%d %H:%M} by MON Editor (test). "
        "Acknowledge / mute / resolve real issues on the Issues tab.</p>"
        "</td></tr></table></body></html>")
    return subj, body


def preview_from_sets(sets: list[ResultSet]) -> tuple[str, str] | None:
    """subject / html_body from a @PreviewOnly = 1 call; None when the proc said there is nothing to send."""
    for rs in sets:
        cols = [c.lower() for c in rs.columns]
        if "subject" in cols and rs.rows:
            r = rs.rows[0]
            body = r[cols.index("html_body")] if "html_body" in cols else ""
            if not body:
                return None
            return str(r[cols.index("subject")] or ""), str(body)
    return None


def preview_note(sets: list[ResultSet]) -> str:
    for rs in sets:
        if rs.rows and rs.columns and rs.columns[0].lower() == "preview":
            return str(rs.rows[0][0])
    return ""


# ----------------------------------------------------------------------------------------------
#  Important settings (Settings page quick filter)
# ----------------------------------------------------------------------------------------------
IMPORTANT_SETTINGS = [
    "server_label", "mail_profile", "alert_recipients", "report_recipients", "summary_recipients",
    "engine_enabled", "send_immediate_alerts", "alert_min_severity", "daily_email_mode", "full_report_hours_local",
    "blocking_alert_minutes", "long_query_warn_minutes", "long_query_crit_minutes", "log_used_warn_pct",
    "log_used_crit_pct", "storage_free_warn_pct", "storage_free_crit_pct", "io_latency_warn_ms", "io_pressure_minutes",
    "cpu_warn_pct", "cpu_crit_pct", "diff_backup_enabled", "ola_enabled", "log_max_age_minutes", "full_max_age_minutes",
    "checkdb_max_age_days", "ddl_capture", "display_time_zone",
]


def any_value(v: Any) -> str:
    return "" if v is None else str(v)
