"""[2.1] Live reports: the real OPS.mon mails rendered now, plus live pages built from the server
(blocking chains, activity, open issues, backup retention, config drift, DDL changes, health).

build_report(repo, key, label) -> (title, html). Pure functions over the repository API, unit tested
with the fake repository.
"""
from __future__ import annotations

import datetime as _dt
import html
from dataclasses import dataclass

from .db import ResultSet, to_text
from .features import EMAIL_KIND, preview_from_sets, preview_note

CRIT_WORDS = {"CRITICAL", "ERROR", "FAILED", "DRIFT", "HEAD BLOCKER", "NONE", "SHORT", "GAPS", "POLICY"}
WARN_WORDS = {"WARNING", "WARN", "BLOCKED", "BLOCKED + BLOCKING", "ACKNOWLEDGED"}
OK_WORDS = {"OK", "COMPLETED", "FIXED", "RUNNING"}


@dataclass
class ReportDef:
    key: str
    label: str
    tip: str
    live: bool = False          # sensible to auto-refresh


REPORTS = [
    ReportDef("digest", "Daily report (full)", "The full daily report exactly as it would be mailed now."),
    ReportDef("summary", "Daily summary", "The short daily summary as it would be mailed now."),
    ReportDef("tempdb", "tempdb check", "Yesterday's tempdb check (forced)."),
    ReportDef("alerts", "Pending alerts", "The alert mail the engine would send at its next cycle."),
    ReportDef("blocking", "Blocking now", "Live blocking chains: head blockers first, what they run, who waits.", live=True),
    ReportDef("activity", "Activity now", "Running requests now: duration, waits, CPU, reads, memory grant.", live=True),
    ReportDef("issues", "Open issues", "Every open issue with state, age and detail.", live=True),
    ReportDef("retention", "Backup retention", "Live from msdb / RDS: history depth, chain breaks, files per database and type."),
    ReportDef("drift", "Config drift", "Database settings that differ from the accepted baseline, and who altered the database."),
    ReportDef("ddl", "DDL changes (24 h)", "Who created / altered / dropped what in the last 24 hours."),
    ReportDef("health", "Server health", "Engine, jobs, collectors, KPIs.", live=True),
]
REPORT = {r.key: r for r in REPORTS}


def _esc(v) -> str:
    return html.escape(to_text(v))


def _cell_style(v) -> str:
    t = str(v or "").upper()
    if t in CRIT_WORDS:
        return "color:#dc2626;font-weight:700"
    if t in WARN_WORDS:
        return "color:#b7791f;font-weight:700"
    if t in OK_WORDS:
        return "color:#16a34a;font-weight:700"
    return ""


def table(rs: ResultSet | None, headers: dict | None = None, empty: str = "Nothing to show.", max_rows: int = 500) -> str:
    if rs is None or not rs.columns:
        return f"<p style='color:#6b7280'>{_esc(empty)}</p>"
    if not rs.rows:
        return f"<p style='color:#16a34a'><b>{_esc(empty)}</b></p>"
    headers = headers or {}
    h = ["<table cellspacing='0' cellpadding='5' style='border-collapse:collapse;width:100%;font-size:9pt'>",
         "<tr style='background:#1e3a5f;color:#ffffff'>"]
    h += [f"<th align='left'>{_esc(headers.get(c, c))}</th>" for c in rs.columns]
    h.append("</tr>")
    for i, r in enumerate(rs.rows[:max_rows]):
        bg = "#f9fafb" if i % 2 else "#ffffff"
        h.append(f"<tr style='background:{bg}'>")
        for v in r:
            h.append(f"<td style='border-bottom:1px solid #e5e7eb;{_cell_style(v)}'>{_esc(v)}</td>")
        h.append("</tr>")
    h.append("</table>")
    if len(rs.rows) > max_rows:
        h.append(f"<p style='color:#6b7280'>... {len(rs.rows) - max_rows} more rows.</p>")
    return "".join(h)


def page(title: str, label: str, body: str, note: str = "") -> str:
    now = _dt.datetime.now()
    return ("<html><body style='font-family:Segoe UI,Arial,sans-serif;font-size:10pt;color:#1f2937'>"
            f"<h2 style='margin:0 0 2px 0'>{_esc(label)} - {_esc(title)}</h2>"
            f"<p style='color:#6b7280;margin:0 0 10px 0'>Live from the server at {now:%Y-%m-%d %H:%M:%S}"
            f"{' · ' + _esc(note) if note else ''}</p>{body}</body></html>")


def _kpis(pairs: list[tuple[str, object, str]]) -> str:
    cells = "".join(f"<td style='padding:8px 14px;border:1px solid #e5e7eb'><div style='color:#6b7280;font-size:8pt'>"
                    f"{_esc(k)}</div><div style='font-size:15pt;font-weight:700;color:{c or '#1f2937'}'>{_esc(v)}</div></td>"
                    for k, v, c in pairs)
    return f"<table cellspacing='0' style='border-collapse:collapse;margin-bottom:10px'><tr>{cells}</tr></table>"


def build_report(repo, key: str, label: str) -> tuple[str, str]:
    d = REPORT[key]
    if key in ("digest", "summary", "tempdb", "alerts"):
        sets = repo.email_preview(EMAIL_KIND[key].preview_sql)
        got = preview_from_sets(sets)
        if got is None:
            return d.label, page(d.label, label, f"<p><b>{_esc(preview_note(sets) or 'Nothing to send right now.')}</b></p>")
        return got[0], got[1]

    if key == "blocking":
        rs = repo.live_blocking()
        heads = sum(1 for r in rs.rows if r and str(r[1]) == "HEAD BLOCKER")
        waiting = sum(1 for r in rs.rows if r and str(r[1]).startswith("BLOCKED"))
        longest = max([int(r[5] or 0) for r in rs.rows if r and r[5] is not None] or [0])
        body = _kpis([("Head blockers", heads, "#dc2626" if heads else "#16a34a"),
                      ("Sessions waiting", waiting, "#b7791f" if waiting else "#16a34a"),
                      ("Longest wait", f"{longest // 60}m {longest % 60}s" if longest else "-", None)])
        body += table(rs, {"session_id": "Session", "role": "Role", "blocked_by": "Blocked by", "database_name": "Database",
                           "wait_type": "Wait", "wait_s": "Wait (s)", "running_s": "Running (s)", "open_tran": "Open tran",
                           "login_name": "Login", "host_name": "Host", "program_name": "Program", "sql_text": "Statement"},
                      empty="No blocking right now.")
        try:
            iss = repo.issues()
            blk = ResultSet(iss.columns, [r for r in iss.rows if "BLOCKING" in str(r[iss.columns.index("category")] if "category" in iss.columns else "")])
            body += "<h3>Open BLOCKING issues (sampled every 30 s by the engine)</h3>" + table(
                _pick(blk, ["severity", "workflow_state", "database_name", "title", "first_seen", "last_seen"]), empty="None.")
        except Exception:
            pass
        return d.label, page(d.label, label, body, "head blockers first; KILL only after talking to the owner")

    if key == "activity":
        rs = repo.live_activity()
        return d.label, page(d.label, label, table(rs, empty="No user requests running."), "top 50 by duration")

    if key == "issues":
        rs = repo.issues()
        crit = sum(1 for r in rs.dicts() if r.get("severity") == "CRITICAL")
        warn = sum(1 for r in rs.dicts() if r.get("severity") == "WARNING")
        body = _kpis([("Critical", crit, "#dc2626" if crit else "#16a34a"), ("Warning", warn, "#b7791f" if warn else "#16a34a"),
                      ("Total open", len(rs.rows), None)])
        body += table(_pick(rs, ["severity", "workflow_state", "category", "database_name", "title", "open_minutes",
                                 "first_seen", "last_seen", "ack_by", "detail"]), empty="No open issues.")
        return d.label, page(d.label, label, body)

    if key == "retention":
        sets = repo.backup_retention(True)
        body = "<h3>Totals per backup type</h3>" + table(sets[1] if len(sets) > 1 else None)
        body += "<h3>Per database and type (problems first)</h3>" + table(sets[0] if sets else None)
        return d.label, page(d.label, label, body, "GAPS = LOG chain broken after the newest FULL; history columns are information only")

    if key == "drift":
        rs = repo.config_drift(False)
        drift = ResultSet(rs.columns, [r for r in rs.rows if "status" in rs.columns and r[rs.columns.index("status")] == "DRIFT"])
        body = _kpis([("Properties drifted", len(drift.rows), "#b7791f" if drift.rows else "#16a34a"),
                      ("Watched properties", len(rs.rows), None)])
        body += "<h3>Drift</h3>" + table(drift, empty="No drift: every database matches its accepted baseline.")
        body += ("<p style='color:#6b7280'>Watched: recovery model, compatibility level, owner, page verify, auto close, "
                 "auto shrink, read only, RCSI, snapshot isolation, user access. Intended change: Config drift tab > Accept.</p>")
        return d.label, page(d.label, label, body)

    if key == "ddl":
        sets = repo.ddl_events(24, "", "")
        body = "<h3>Who changed most</h3>" + table(sets[1] if len(sets) > 1 else None, empty="No changes.")
        body += "<h3>Every change</h3>" + table(sets[0] if sets else None, empty="No DDL changes in the last 24 hours.")
        return d.label, page(d.label, label, body)

    if key == "health":
        s = repo.summary()
        comp = repo.components()
        body = _kpis([("Critical", s.get("open_critical", 0), "#dc2626" if s.get("open_critical") else "#16a34a"),
                      ("Warning", s.get("open_warning", 0), "#b7791f" if s.get("open_warning") else "#16a34a"),
                      ("Engine", "ON" if str(s.get("engine_enabled")) == "1" else "PAUSED", None),
                      ("DBs monitored", f"{s.get('dbs_monitored', 0)}/{s.get('dbs_total', 0)}", None),
                      ("OPS.mon", s.get("mon_version") or "?", None)])
        body += "<h3>Collectors</h3>" + table(comp)
        return d.label, page(d.label, label, body, f"SQL Server {s.get('sql_version', '')} {s.get('sql_edition', '')}")
    raise KeyError(key)


def _pick(rs: ResultSet, cols: list[str]) -> ResultSet:
    keep = [c for c in cols if c in rs.columns]
    idx = [rs.columns.index(c) for c in keep]
    return ResultSet(keep, [[r[i] for i in idx] for r in rs.rows])
