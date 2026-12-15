"""[2.7] Share MON Editor with the team.

mon_team.json = the server list + the AWS sign-in settings (IAM Identity Center start URL, region, role, accounts).
No passwords, no tokens, no SQL logins: servers connect with the AWS Secrets Manager secret NAME, and every person signs
in to AWS with their own account. Put the file next to MON-Editor.exe on a share / Teams / OneDrive folder, or in
%APPDATA%\\MON, or point MON_TEAM_CONFIG at it - MON Editor imports it at start (only when it changed) and creates the AWS
profiles on that PC, so a new team member needs: the exe, the team file, Connect.

Keep the team file inside the company (it names servers and secrets); it does not belong in a public repository.
"""
from __future__ import annotations

import datetime as _dt
import hashlib
import json
import os
import re
import sys
from dataclasses import asdict
from pathlib import Path

from .config import AUTH_SECRET, AppConfig, ServerProfile, config_path

TEAM_FILE = "mon_team.json"
TEAM_FORMAT = "mon-team-1"
TEAM_SESSION = "mon-team"
RELEASES_API = "https://api.github.com/repos/alexhdsale/code-for-sql-server/releases/latest"
DOWNLOAD_URL = "https://github.com/alexhdsale/code-for-sql-server/releases/latest/download/MON-Editor.exe"
_PRIVATE = ("sql_user", "discovered")           # never shared


# ---------------------------------------------------------------------------------------------
#  where the team file is
# ---------------------------------------------------------------------------------------------
def candidate_paths() -> list[Path]:
    out: list[Path] = []
    env = os.environ.get("MON_TEAM_CONFIG", "").strip()
    if env:
        p = Path(env)
        out.append(p / TEAM_FILE if p.is_dir() else p)
    if getattr(sys, "frozen", False):
        out.append(Path(sys.executable).resolve().parent / TEAM_FILE)
    out.append(config_path().parent / TEAM_FILE)
    return out


def find_team_file() -> Path | None:
    for p in candidate_paths():
        try:
            if p.is_file():
                return p
        except OSError:
            continue
    return None


def file_hash(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()[:16]


# ---------------------------------------------------------------------------------------------
#  export
# ---------------------------------------------------------------------------------------------
def build_team(cfg: AppConfig, aws_path: Path | None = None) -> dict:
    from .aws_accounts import profile_settings
    servers, sso = [], {}
    for p in cfg.profiles:
        d = {k: v for k, v in asdict(p).items() if k not in _PRIVATE}
        if p.auth == AUTH_SECRET and p.aws_profile:
            s = profile_settings(p.aws_profile, aws_path)
            if s.get("sso_account_id"):
                d["aws_account_id"], d["aws_role"] = s.get("sso_account_id"), s.get("sso_role_name", "")
            if s.get("sso_start_url") and not sso:
                sso = {"start_url": s.get("sso_start_url"), "sso_region": s.get("sso_region") or s.get("region") or "us-east-1",
                       "region": s.get("region") or "us-east-1", "role": s.get("sso_role_name", ""),
                       "scopes": s.get("sso_registration_scopes", "sso:account:access")}
        servers.append(d)
    if not sso:                                          # no server uses SSO yet: any SSO profile of the accounts list
        for a in cfg.aws_accounts:
            s = profile_settings(a.get("profile", ""), aws_path) if a.get("profile") else {}
            if s.get("sso_start_url"):
                sso = {"start_url": s["sso_start_url"], "sso_region": s.get("sso_region") or "us-east-1",
                       "region": s.get("region") or "us-east-1", "role": s.get("sso_role_name", ""),
                       "scopes": s.get("sso_registration_scopes", "sso:account:access")}
                break
    accounts = [{"account_id": a.get("account_id"), "account_name": a.get("account_name"), "role": a.get("role"),
                 "region": a.get("region") or "us-east-1", "enabled": bool(a.get("enabled", True))}
                for a in cfg.aws_accounts if a.get("account_id")]
    return {"format": TEAM_FORMAT, "exported_utc": _dt.datetime.now(_dt.timezone.utc).strftime("%Y-%m-%d %H:%M"),
            "note": "MON Editor team file - server list and AWS sign-in settings. No passwords. Keep it inside the company.",
            "aws_sso": sso, "aws_accounts": accounts, "servers": servers}


def export_team(cfg: AppConfig, path: Path, aws_path: Path | None = None) -> dict:
    data = build_team(cfg, aws_path)
    Path(path).write_text(json.dumps(data, indent=2), encoding="utf-8")
    return data


# ---------------------------------------------------------------------------------------------
#  import
# ---------------------------------------------------------------------------------------------
def _local_profiles(aws_path: Path | None) -> dict[tuple[str, str], str]:
    from .aws_accounts import _read, config_file
    cp = _read(aws_path or config_file())
    out = {}
    for sec in cp.sections():
        if sec.startswith("profile ") and cp[sec].get("sso_account_id"):
            out.setdefault((cp[sec].get("sso_account_id"), cp[sec].get("sso_role_name", "")), sec[len("profile "):])
    return out


def _has_sso_for(start_url: str, aws_path: Path | None) -> str:
    """Name of an existing sso-session (or '' for legacy profiles) already pointing at this start URL; None if none."""
    from .aws_accounts import _read, config_file
    cp = _read(aws_path or config_file())
    for sec in cp.sections():
        if sec.startswith("sso-session ") and cp[sec].get("sso_start_url", "").rstrip("/") == start_url.rstrip("/"):
            return sec[len("sso-session "):]
    for sec in cp.sections():
        if cp[sec].get("sso_start_url", "").rstrip("/") == start_url.rstrip("/"):
            return ""
    return None


def _ensure_aws(data: dict, aws_path: Path | None) -> int:
    """Write the sso-session and one profile per account the team uses. Never changes existing lines."""
    from .aws_accounts import AwsAccount, config_file, ensure_profiles
    sso = data.get("aws_sso") or {}
    if not sso.get("start_url"):
        return 0
    path = aws_path or config_file()
    session = _has_sso_for(sso["start_url"], path)
    if session is None:
        session = TEAM_SESSION
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("a", encoding="utf-8") as f:
            f.write(f"\n[sso-session {session}]\nsso_start_url = {sso['start_url']}\nsso_region = {sso.get('sso_region', 'us-east-1')}\n"
                    f"sso_registration_scopes = {sso.get('scopes') or 'sso:account:access'}\n# added by MON Editor (team file)\n")
    base = {"sso_session": session} if session else {"sso_start_url": sso["start_url"], "sso_region": sso.get("sso_region")}
    wanted: dict[tuple[str, str], AwsAccount] = {}
    for a in data.get("aws_accounts") or []:
        if a.get("account_id") and (a.get("role") or sso.get("role")):
            role = a.get("role") or sso.get("role")
            wanted[(a["account_id"], role)] = AwsAccount(a["account_id"], a.get("account_name", ""), [role], role)
    for s in data.get("servers") or []:
        if s.get("aws_account_id") and (s.get("aws_role") or sso.get("role")):
            role = s.get("aws_role") or sso.get("role")
            wanted.setdefault((s["aws_account_id"], role), AwsAccount(s["aws_account_id"], "", [role], role))
    accs = list(wanted.values())
    ensure_profiles(accs, base, sso.get("role", ""), sso.get("region") or "us-east-1", path)
    return sum(1 for a in accs if a.created)


def apply_team(cfg: AppConfig, data: dict, aws_path: Path | None = None) -> dict:
    """Merge a team file into this PC's settings: adds servers and AWS profiles, fills empty fields, never removes or
    overwrites what the person changed. Returns {added, updated, aws_profiles}."""
    if not isinstance(data, dict) or data.get("format") != TEAM_FORMAT:
        raise ValueError("Not a MON Editor team file (format mon-team-1).")
    created = _ensure_aws(data, aws_path)
    local = _local_profiles(aws_path)
    added, updated = [], []
    for s in data.get("servers") or []:
        if not isinstance(s, dict) or not s.get("name"):
            continue
        acc, role = s.get("aws_account_id"), s.get("aws_role") or (data.get("aws_sso") or {}).get("role", "")
        p = ServerProfile.from_dict(s)
        if acc and (acc, role) in local:
            p.aws_profile = local[(acc, role)]
        same = next((x for x in cfg.profiles if x.name.lower() == p.name.lower()
                     or (p.rds_instance and x.rds_instance and x.rds_instance.lower() == p.rds_instance.lower())
                     or (p.host and x.host and x.host.lower() == p.host.lower())), None)
        if same is None:
            cfg.profiles.append(p)
            added.append(p.name)
            continue
        changed = False
        for f in ("host", "secret_id", "aws_profile", "rds_instance", "environment"):
            if not getattr(same, f) and getattr(p, f):
                setattr(same, f, getattr(p, f))
                changed = True
        if same.aws_profile and acc and (acc, role) in local and same.aws_profile not in local.values():
            same.aws_profile = local[(acc, role)]          # exporter's profile name does not exist on this PC
            changed = True
        if changed:
            updated.append(same.name)
    known = {a.get("account_id") for a in cfg.aws_accounts}
    for a in data.get("aws_accounts") or []:
        if a.get("account_id") and a["account_id"] not in known:
            role = a.get("role") or (data.get("aws_sso") or {}).get("role", "")
            cfg.aws_accounts.append({"account_id": a["account_id"], "account_name": a.get("account_name", ""), "role": role,
                                     "profile": local.get((a["account_id"], role), ""), "region": a.get("region") or "us-east-1",
                                     "enabled": bool(a.get("enabled", True))})
    return {"added": added, "updated": updated, "aws_profiles": created}


def auto_import(cfg: AppConfig, aws_path: Path | None = None) -> tuple[Path | None, dict | None]:
    """At start: import the team file when it exists and changed since the last import on this PC."""
    path = find_team_file()
    if not path:
        return None, None
    h = file_hash(path)
    if h == cfg.team_hash:
        return path, None
    res = apply_team(cfg, json.loads(path.read_text(encoding="utf-8")), aws_path)
    cfg.team_hash = h
    cfg.team_file = str(path)
    return path, res


# ---------------------------------------------------------------------------------------------
#  updates
# ---------------------------------------------------------------------------------------------
def _ver(v: str) -> tuple:
    return tuple(int(x) for x in re.findall(r"\d+", v)[:3]) or (0,)


def latest_release(timeout: float = 4.0, opener=None) -> dict | None:
    """{'version': '2.7.0', 'build': 50, 'url': page, 'download': exe url} of the newest GitHub release, or None."""
    import urllib.request
    req = urllib.request.Request(RELEASES_API, headers={"Accept": "application/vnd.github+json", "User-Agent": "mon-editor"})
    try:
        with (opener or urllib.request.urlopen)(req, timeout=timeout) as r:
            d = json.loads(r.read().decode("utf-8"))
    except Exception:
        return None
    m = re.search(r"(\d+\.\d+\.\d+)(?:\D+(\d+))?", str(d.get("name") or d.get("tag_name") or ""))
    if not m:
        return None
    exe = next((a.get("browser_download_url") for a in d.get("assets") or [] if str(a.get("name", "")).lower().endswith(".exe")),
               DOWNLOAD_URL)
    return {"version": m.group(1), "build": int(m.group(2) or 0), "url": d.get("html_url", ""), "download": exe}


def is_newer(latest: str, current: str) -> bool:
    return _ver(latest) > _ver(current)
