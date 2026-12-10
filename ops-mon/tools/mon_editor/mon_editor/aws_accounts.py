"""[2.2] Every AWS account your IAM Identity Center (SSO) sign-in can open - Production, Stage, QA, Dev ... -
without `aws configure sso` per account.

sync_accounts(base_profile):
  1. reads the SSO access token of the profile you already use (botocore token provider, or the CLI cache),
     running `aws sso login` once when it expired (browser: Allow);
  2. lists the accounts and roles of that sign-in (sso:ListAccounts / ListAccountRoles - the same calls the
     AWS access portal makes);
  3. adds a profile per account to ~/.aws/config (same style as the CLI: <Role>-<AccountId>, same
     sso-session), picking the same role name as your base profile when the account has it.
Nothing secret is written: profiles only name the account and role; credentials stay in the AWS CLI cache.
"""
from __future__ import annotations

import datetime as _dt
import glob
import json
import os
import shutil
from configparser import ConfigParser
from dataclasses import dataclass, field
from pathlib import Path

from .aws_secrets import SecretError, SsoLoginRequired, _is_sso_expired, sso_login


@dataclass
class AwsAccount:
    account_id: str
    account_name: str
    roles: list[str] = field(default_factory=list)
    role: str = ""                 # the role MON Editor uses
    profile: str = ""              # ~/.aws/config profile name
    region: str = "us-east-1"
    enabled: bool = True
    created: bool = False          # profile written by this sync

    def to_dict(self) -> dict:
        return {"account_id": self.account_id, "account_name": self.account_name, "role": self.role,
                "profile": self.profile, "region": self.region, "enabled": self.enabled}

    @staticmethod
    def from_dict(d: dict) -> "AwsAccount":
        return AwsAccount(str(d.get("account_id", "")), str(d.get("account_name", "")), [], str(d.get("role", "")),
                          str(d.get("profile", "")), str(d.get("region", "us-east-1")), bool(d.get("enabled", True)))


def config_file() -> Path:
    return Path(os.environ.get("AWS_CONFIG_FILE") or (Path.home() / ".aws" / "config"))


def _read(path: Path) -> ConfigParser:
    cp = ConfigParser(interpolation=None)
    try:
        cp.read(path, encoding="utf-8")
    except Exception:
        pass
    return cp


def profile_settings(profile: str, path: Path | None = None) -> dict:
    cp = _read(path or config_file())
    sec = "default" if profile in ("", "default") else f"profile {profile}"
    out = dict(cp[sec]) if cp.has_section(sec) else {}
    sess = out.get("sso_session")
    if sess and cp.has_section(f"sso-session {sess}"):
        for k, v in cp[f"sso-session {sess}"].items():
            out.setdefault(k, v)
    return out


def pick_role(roles: list[str], preferred: str) -> str:
    if not roles:
        return ""
    if preferred in roles:
        return preferred
    for key in ("dba", "admin", "poweruser", "readonly", "read"):
        for r in roles:
            if key in r.lower():
                return r
    return sorted(roles)[0]


# ---------------------------------------------------------------------------------------------
#  token
# ---------------------------------------------------------------------------------------------
def _token_from_botocore(profile: str) -> str | None:
    import botocore.session
    from botocore.tokens import SSOTokenProvider
    bs = botocore.session.Session(profile=profile or None)
    tok = SSOTokenProvider(bs).load_token()
    return tok.get_frozen_token().token if tok else None


def _token_from_cache(start_url: str) -> str | None:
    """Legacy profiles (sso_start_url in the profile): newest unexpired token in ~/.aws/sso/cache."""
    best = None
    for f in glob.glob(str(Path.home() / ".aws" / "sso" / "cache" / "*.json")):
        try:
            d = json.loads(Path(f).read_text(encoding="utf-8"))
        except Exception:
            continue
        if d.get("startUrl", "").rstrip("/") != start_url.rstrip("/") or not d.get("accessToken"):
            continue
        try:
            exp = _dt.datetime.fromisoformat(str(d.get("expiresAt", "")).replace("Z", "+00:00"))
        except ValueError:
            continue
        if exp > _dt.datetime.now(_dt.timezone.utc) and (best is None or exp > best[0]):
            best = (exp, d["accessToken"])
    return best[1] if best else None


def sso_token(profile: str, settings: dict | None = None) -> str:
    s = settings if settings is not None else profile_settings(profile)
    try:
        tok = _token_from_botocore(profile) if s.get("sso_session") else _token_from_cache(s.get("sso_start_url", ""))
    except Exception as exc:
        if _is_sso_expired(exc):
            raise SsoLoginRequired(f"AWS SSO sign-in for '{profile}' expired.", profile) from None
        raise SecretError(f"Reading the AWS SSO token of '{profile}' failed: {exc}") from None
    if not tok:
        raise SsoLoginRequired(f"AWS SSO sign-in for '{profile}' expired or never started.", profile)
    return tok


# ---------------------------------------------------------------------------------------------
#  accounts
# ---------------------------------------------------------------------------------------------
def _sso_client(region: str):
    import boto3
    from botocore import UNSIGNED
    from botocore.config import Config
    return boto3.session.Session().client("sso", region_name=region, config=Config(signature_version=UNSIGNED))


def list_accounts(token: str, region: str, client=None) -> list[AwsAccount]:
    c = client or _sso_client(region)
    accounts: list[AwsAccount] = []
    kw: dict = {"accessToken": token, "maxResults": 100}
    while True:
        r = c.list_accounts(**kw)
        for a in r.get("accountList", []):
            accounts.append(AwsAccount(str(a.get("accountId")), str(a.get("accountName") or a.get("accountId"))))
        if not r.get("nextToken"):
            break
        kw["nextToken"] = r["nextToken"]
    for acc in accounts:
        kw = {"accessToken": token, "accountId": acc.account_id, "maxResults": 100}
        while True:
            r = c.list_account_roles(**kw)
            acc.roles += [str(x.get("roleName")) for x in r.get("roleList", [])]
            if not r.get("nextToken"):
                break
            kw["nextToken"] = r["nextToken"]
    return sorted(accounts, key=lambda a: a.account_name.lower())


def ensure_profiles(accounts: list[AwsAccount], base: dict, preferred_role: str, region: str,
                    path: Path | None = None) -> None:
    """Find or append one profile per account (never changes or removes existing lines)."""
    path = path or config_file()
    cp = _read(path)
    existing: dict[tuple[str, str], str] = {}
    for sec in cp.sections():
        if sec.startswith("profile "):
            d = cp[sec]
            if d.get("sso_account_id") and d.get("sso_role_name"):
                existing[(d.get("sso_account_id"), d.get("sso_role_name"))] = sec[len("profile "):]
    lines: list[str] = []
    for a in accounts:
        a.role = a.role or pick_role(a.roles, preferred_role)
        a.region = region
        if not a.role:
            a.enabled = False
            continue
        prof = existing.get((a.account_id, a.role))
        if prof:
            a.profile = prof
            continue
        a.profile = f"{a.role}-{a.account_id}"
        if cp.has_section(f"profile {a.profile}"):
            continue
        a.created = True
        lines.append(f"\n[profile {a.profile}]")
        if base.get("sso_session"):
            lines.append(f"sso_session = {base['sso_session']}")
        else:
            lines.append(f"sso_start_url = {base.get('sso_start_url', '')}")
            lines.append(f"sso_region = {base.get('sso_region', region)}")
        lines += [f"sso_account_id = {a.account_id}", f"sso_role_name = {a.role}", f"region = {region}",
                  "# added by MON Editor (AWS accounts)"]
    if lines:
        path.parent.mkdir(parents=True, exist_ok=True)
        if path.exists():
            bak = path.with_name(path.name + ".mon-backup")
            if not bak.exists():
                shutil.copy2(path, bak)
        with path.open("a", encoding="utf-8") as f:
            f.write("\n".join(lines) + "\n")


def sync_accounts(base_profile: str, login_fn=sso_login, token_fn=None, client=None,
                  path: Path | None = None) -> list[AwsAccount]:
    """All accounts / roles of the base profile's SSO sign-in, with a ready ~/.aws/config profile each."""
    base = profile_settings(base_profile, path)
    if not (base.get("sso_session") or base.get("sso_start_url")):
        raise SecretError(f"AWS profile '{base_profile}' is not an IAM Identity Center (SSO) profile - "
                          "run 'aws configure sso' once for any account, then try again.")
    sso_region = base.get("sso_region") or base.get("region") or "us-east-1"
    region = base.get("region") or "us-east-1"
    get = token_fn or (lambda: sso_token(base_profile, base))
    try:
        token = get()
    except SsoLoginRequired:
        login_fn(base_profile)
        token = get()
    try:
        accounts = list_accounts(token, sso_region, client)
    except Exception as exc:
        if _is_sso_expired(exc) or "Unauthorized" in type(exc).__name__:
            login_fn(base_profile)
            accounts = list_accounts(get(), sso_region, client)
        else:
            raise SecretError(f"Listing your AWS accounts failed: {exc}") from None
    ensure_profiles(accounts, base, base.get("sso_role_name", ""), region, path)
    return accounts
