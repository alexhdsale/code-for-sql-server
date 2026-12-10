"""[1.2] "Find servers": every SQL Server the user's AWS identities can see, with its login secret.

Runs in a worker thread; the result is merged into the config on the UI thread (config.merge_discovered).
"""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor

from .aws_secrets import DiscoveredServer, SecretError, SecretProvider, discover_sql_servers
from .config import AUTH_SECRET, ServerProfile
from .db import Connector

LABEL_SQL = "SELECT CONVERT(nvarchar(128), setting_value) FROM mon.Setting WHERE setting_name = N'server_label';"


def read_label(d: DiscoveredServer, secrets: SecretProvider, timeout: int = 8, connect_fn=None) -> str | None:
    """OPS.mon server_label of one server, or None (OPS.mon not installed / not reachable)."""
    p = ServerProfile(name=d.instance_id, host=d.host, port=d.port, database="OPS", auth=AUTH_SECRET,
                      secret_id=d.secret_id, aws_region=d.aws_region, aws_profile=d.aws_profile)
    try:
        conn = Connector(p, secrets, connect_fn=connect_fn, login_timeout=timeout).connect()
    except Exception:
        return None
    try:
        cur = conn.cursor()
        cur.execute(LABEL_SQL)
        row = cur.fetchone()
        return str(row[0]).strip() if row and row[0] else None
    except Exception:
        return None
    finally:
        try:
            conn.close()
        except Exception:
            pass


def discover_all(sources: list[tuple[str, str]], secrets: SecretProvider, read_labels: bool = True,
                 skip_labels: set[str] | None = None, label_fn=None) -> dict:
    """sources = [(aws_profile, region)]. Returns {servers, labels, errors}; never raises for one bad account."""
    servers: list[DiscoveredServer] = []
    errors: list[str] = []
    for prof, region in sources:
        try:
            servers.extend(discover_sql_servers(prof, region, secrets))
        except SecretError as exc:
            errors.append(f"{prof or 'default'} / {region}: {exc}")
    labels: dict[str, str] = {}
    if read_labels:
        todo = [d for d in servers if d.ok and d.instance_id not in (skip_labels or set())]
        fn = label_fn or (lambda d: read_label(d, secrets))
        with ThreadPoolExecutor(max_workers=6) as ex:
            for d, label in zip(todo, ex.map(fn, todo)):
                if label:
                    labels[d.instance_id] = label
    return {"servers": servers, "labels": labels, "errors": errors}
