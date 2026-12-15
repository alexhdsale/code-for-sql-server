"""Server profiles and UI preferences.

Stored in %APPDATA%\\MON\\mon_editor.json (Windows) or ~/.config/mon/mon_editor.json.
Passwords are NEVER written: SQL logins come from AWS Secrets Manager at connect time,
or are typed in and kept in memory only.
"""
from __future__ import annotations

import json
import os
from dataclasses import asdict, dataclass, field
from pathlib import Path

AUTH_SECRET = "aws_secret"      # SQL login read from AWS Secrets Manager (recommended)
AUTH_SQL = "sql"                # SQL login typed in (not saved)
AUTH_WINDOWS = "windows"        # Windows integrated / Kerberos (self-managed AD on RDS)
AUTH_MODES = {
    AUTH_SECRET: "AWS Secrets Manager",
    AUTH_SQL: "SQL login (typed)",
    AUTH_WINDOWS: "Windows integrated",
}


@dataclass
class ServerProfile:
    name: str = "New server"
    host: str = ""                      # RDS endpoint; empty + secret with 'host' = taken from the secret
    port: int = 1433
    database: str = "OPS"
    auth: str = AUTH_SECRET
    secret_id: str = ""                 # name or ARN, e.g. rds!db-1234... or prod/sql/ops-mon
    aws_region: str = "us-east-1"
    aws_profile: str = ""               # empty = default credential chain (env, SSO cache, instance role)
    sql_user: str = ""                  # only for AUTH_SQL (password is never stored)
    encrypt: bool = True
    trust_server_certificate: bool = True   # RDS certs are signed by the RDS CA, usually not in the Windows store
    odbc_driver: str = ""               # empty = newest installed "ODBC Driver nn for SQL Server"
    rds_instance: str = ""              # [1.2] RDS DBInstanceIdentifier (set by "Find servers")
    discovered: bool = False            # [1.2] added by "Find servers": renamed to its OPS.mon server_label
    environment: str = ""               # [2.2] AWS account name (Production / Stage / QA ...) shown next to the name

    @staticmethod
    def from_dict(d: dict) -> "ServerProfile":
        known = {k: d[k] for k in ServerProfile.__dataclass_fields__ if k in d}
        p = ServerProfile(**known)
        try:
            p.port = int(p.port or 1433)
        except (TypeError, ValueError):
            p.port = 1433
        if p.auth not in AUTH_MODES:
            p.auth = AUTH_SECRET
        return p


@dataclass
class AppConfig:
    profiles: list[ServerProfile] = field(default_factory=list)
    last_profile: str = ""
    theme: str = "light"                # light (as the PowerShell editor) | dark
    window_geometry: str = ""
    auto_discover: bool = True          # [1.2] look for new SQL Servers in the known AWS accounts at start-up
    auto_fix: bool = True               # [2.0] Doctor repairs stopped jobs / engine / DDL capture / mail on connect
    aws_accounts: list = field(default_factory=list)   # [2.2] AWS accounts from the SSO sign-in (dicts, see aws_accounts.py)
    team_hash: str = ""                 # [2.7] team file (mon_team.json) last imported on this PC
    team_file: str = ""
    skip_update: str = ""               # [2.7] "don't remind me" for this release version

    def aws_sources(self) -> list[tuple[str, str]]:
        """[1.2] Distinct (AWS profile, region) pairs of the Secrets Manager profiles = accounts to search."""
        seen: list[tuple[str, str]] = []
        for p in self.profiles:
            if p.auth == AUTH_SECRET:
                key = (p.aws_profile or "", p.aws_region or "us-east-1")
                if key not in seen:
                    seen.append(key)
        for a in self.aws_accounts:               # [2.2] every enabled account of the SSO sign-in
            if a.get("enabled", True) and a.get("profile"):
                key = (a["profile"], a.get("region") or "us-east-1")
                if key not in seen:
                    seen.append(key)
        return seen

    def environment_of(self, aws_profile: str) -> str:
        a = next((a for a in self.aws_accounts if a.get("profile") == aws_profile), None)
        return str(a.get("account_name") or "") if a else ""

    def profile(self, name: str) -> ServerProfile | None:
        return next((p for p in self.profiles if p.name == name), None)

    def upsert(self, profile: ServerProfile, old_name: str | None = None) -> None:
        key = old_name or profile.name
        for i, p in enumerate(self.profiles):
            if p.name == key:
                self.profiles[i] = profile
                return
        self.profiles.append(profile)

    def remove(self, name: str) -> None:
        self.profiles = [p for p in self.profiles if p.name != name]


def config_path() -> Path:
    base = os.environ.get("APPDATA")
    if base:
        return Path(base) / "MON" / "mon_editor.json"
    return Path.home() / ".config" / "mon" / "mon_editor.json"


def load_config(path: Path | None = None) -> AppConfig:
    path = path or config_path()
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return AppConfig()
    cfg = AppConfig(
        profiles=[ServerProfile.from_dict(p) for p in raw.get("profiles", []) if isinstance(p, dict)],
        last_profile=str(raw.get("last_profile", "")),
        theme=raw.get("theme") if raw.get("theme") in ("dark", "light") else "light",
        window_geometry=str(raw.get("window_geometry", "")),
        auto_discover=bool(raw.get("auto_discover", True)),
        auto_fix=bool(raw.get("auto_fix", True)),
        aws_accounts=[a for a in raw.get("aws_accounts", []) if isinstance(a, dict)],
        team_hash=str(raw.get("team_hash", "")),
        team_file=str(raw.get("team_file", "")),
        skip_update=str(raw.get("skip_update", "")),
    )
    return cfg


def save_config(cfg: AppConfig, path: Path | None = None) -> None:
    path = path or config_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    data = {
        "profiles": [asdict(p) for p in cfg.profiles],
        "last_profile": cfg.last_profile,
        "theme": cfg.theme,
        "window_geometry": cfg.window_geometry,
        "auto_discover": cfg.auto_discover,
        "auto_fix": cfg.auto_fix,
        "aws_accounts": cfg.aws_accounts,
        "team_hash": cfg.team_hash,
        "team_file": cfg.team_file,
        "skip_update": cfg.skip_update,
    }
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(data, indent=2), encoding="utf-8")
    tmp.replace(path)


def merge_discovered(cfg: AppConfig, servers, labels: dict | None = None) -> tuple[list[str], list[str]]:
    """[1.2] Add / update profiles from "Find servers" (aws_secrets.DiscoveredServer). Never deletes a profile.

    An existing profile is the same server when its RDS instance, endpoint or secret matches; it keeps its
    name and settings and only gains what is missing. New servers are named after their OPS.mon server_label
    (labels: instance_id -> label) or, without OPS.mon, after the RDS instance in capitals.
    Returns (added names, updated names).
    """
    labels = labels or {}
    added: list[str] = []
    updated: list[str] = []
    for d in servers:
        if not getattr(d, "secret_id", ""):
            continue
        same = None
        for p in cfg.profiles:
            if ((p.rds_instance and p.rds_instance.lower() == d.instance_id.lower())
                    or (p.host and d.host and p.host.lower() == d.host.lower())
                    or (p.auth == AUTH_SECRET and p.secret_id == d.secret_id
                        and (p.aws_profile or "") == (d.aws_profile or ""))):
                same = p
                break
        if same:
            before = (same.rds_instance, same.secret_id, same.host)
            same.rds_instance = same.rds_instance or d.instance_id
            same.environment = same.environment or cfg.environment_of(d.aws_profile)
            if same.auth == AUTH_SECRET and not same.secret_id:
                same.secret_id = d.secret_id
            if same.discovered:
                same.secret_id, same.port = d.secret_id, d.port or same.port
                if not same.host:
                    same.host = d.host
                label = labels.get(d.instance_id)
                if label and label != same.name and not cfg.profile(label):
                    if cfg.last_profile == same.name:
                        cfg.last_profile = label
                    same.name = label
            if (same.rds_instance, same.secret_id, same.host) != before:
                updated.append(same.name)
            continue
        name = labels.get(d.instance_id) or d.instance_id.upper()
        if cfg.profile(name):
            name = f"{name} ({d.instance_id})"
        cfg.profiles.append(ServerProfile(name=name, host=d.host, port=d.port or 1433, database="OPS",
                                          auth=AUTH_SECRET, secret_id=d.secret_id, aws_region=d.aws_region,
                                          aws_profile=d.aws_profile, rds_instance=d.instance_id, discovered=True,
                                          environment=cfg.environment_of(d.aws_profile)))
        added.append(name)
    cfg.profiles.sort(key=lambda p: p.name.lower())
    return added, updated
