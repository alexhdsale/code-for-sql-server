"""SQL login from AWS Secrets Manager.

The app calls GetSecretValue directly with the user's own AWS identity (named profile,
IAM Identity Center / SSO, environment keys or an instance role) - no Lambda needed:
IAM decides who may read the secret, CloudTrail records every read, and the password
only ever lives in this process's memory.

Supported secret formats (SecretString):
  * RDS-managed master secret  {"username": "...", "password": "..."}
  * "Credentials for Amazon RDS database" secret
        {"username", "password", "engine", "host", "port", "dbInstanceIdentifier"}
  * any JSON with user/login/username + password/pwd keys (case-insensitive), optional host/port/dbname
"""
from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import threading
import time
from configparser import ConfigParser
from dataclasses import dataclass
from pathlib import Path


class SecretError(Exception):
    """Readable error for the UI (no stack trace needed)."""


class SsoLoginRequired(SecretError):
    """[1.2] The AWS SSO session of a profile expired (or was never started)."""

    def __init__(self, message: str, profile: str = ""):
        super().__init__(message)
        self.profile = profile


def _is_sso_expired(exc: Exception) -> bool:
    name = type(exc).__name__
    text = str(exc).lower()
    return (name in ("UnauthorizedSSOTokenError", "SSOTokenLoadError", "TokenRetrievalError", "SSOError")
            or ("sso" in text and ("token" in text or "expired" in text)))


_SSO_LOCK = threading.Lock()


def sso_login(profile: str, timeout: int = 300, runner=None) -> None:
    """[1.2] Start `aws sso login --profile X` and wait for it.

    The AWS CLI opens the browser at the IAM Identity Center page; when the browser is already
    signed in to the company IdP it only needs one click ("Allow"), no password. The CLI then
    caches a new token (and a refresh token) under ~/.aws/sso/cache, which boto3 picks up.
    Only one login runs at a time; a parallel caller waits for it and re-uses the result.
    """
    run = runner or subprocess.run
    aws = shutil.which("aws") or shutil.which("aws.exe") or shutil.which("aws.cmd")
    if runner is None and not aws:
        # [2.7] no AWS CLI on this PC (no admin rights to install it): MON Editor signs in by itself -
        # same browser page, token written to the AWS CLI cache.
        from .aws_accounts import profile_settings
        from .sso_device import login as device_login
        with _SSO_LOCK:
            device_login(profile_settings(profile), timeout=timeout)
        return
    cmd = [aws or "aws", "sso", "login"] + (["--profile", profile] if profile else [])
    kwargs = {"capture_output": True, "text": True, "timeout": timeout}
    if os.name == "nt":
        kwargs["creationflags"] = getattr(subprocess, "CREATE_NO_WINDOW", 0)
    with _SSO_LOCK:
        try:
            res = run(cmd, **kwargs)
        except subprocess.TimeoutExpired:
            raise SecretError(f"AWS sign-in for profile '{profile or 'default'}' was not completed within "
                              f"{timeout // 60} minutes (browser page not confirmed).") from None
        except OSError as exc:
            raise SecretError(f"Could not start the AWS CLI: {exc}") from None
    if getattr(res, "returncode", 0) != 0:
        out = ((getattr(res, "stderr", "") or "") + (getattr(res, "stdout", "") or "")).strip()
        raise SecretError(f"aws sso login --profile {profile} failed: {out[-400:] or 'no output'}")


@dataclass(frozen=True)
class SqlCredentials:
    username: str
    password: str
    host: str = ""
    port: int | None = None
    database: str = ""
    source: str = ""          # where the credentials came from (for the status bar, never the password)

    def __repr__(self) -> str:   # never leak the password into logs / tracebacks
        return f"SqlCredentials(username={self.username!r}, host={self.host!r}, source={self.source!r})"


_USER_KEYS = ("username", "user", "login", "userid", "user_name", "uid")
_PASS_KEYS = ("password", "pwd", "pass", "secret")
_HOST_KEYS = ("host", "hostname", "server", "endpoint", "address")
_PORT_KEYS = ("port",)
_DB_KEYS = ("dbname", "database", "db")


def parse_secret_string(secret_string: str, source: str = "") -> SqlCredentials:
    try:
        data = json.loads(secret_string)
    except ValueError:
        raise SecretError("The secret is not JSON. Expected {\"username\": \"...\", \"password\": \"...\"}.") from None
    if not isinstance(data, dict):
        raise SecretError("The secret JSON must be an object with username and password.")
    low = {str(k).lower(): v for k, v in data.items()}

    def pick(keys):
        for k in keys:
            v = low.get(k)
            if v not in (None, ""):
                return v
        return None

    user, pwd = pick(_USER_KEYS), pick(_PASS_KEYS)
    if not user or pwd is None:
        raise SecretError("The secret has no username/password keys "
                          f"(found: {', '.join(sorted(low)) or 'nothing'}).")
    port = pick(_PORT_KEYS)
    try:
        port = int(port) if port is not None else None
    except (TypeError, ValueError):
        port = None
    return SqlCredentials(username=str(user), password=str(pwd), host=str(pick(_HOST_KEYS) or ""),
                          port=port, database=str(pick(_DB_KEYS) or ""), source=source)


def _session(profile: str, region: str):
    try:
        import boto3
    except ImportError:  # pragma: no cover - packaged app always has boto3
        raise SecretError("boto3 is not installed (pip install boto3).") from None
    try:
        return boto3.Session(profile_name=profile or None, region_name=region or None)
    except Exception as exc:  # botocore.exceptions.ProfileNotFound and friends
        raise SecretError(f"AWS profile '{profile}': {exc}") from None


def _friendly(exc: Exception, secret_id: str, profile: str) -> SecretError:
    name = type(exc).__name__
    code = ""
    resp = getattr(exc, "response", None)
    if isinstance(resp, dict):
        code = resp.get("Error", {}).get("Code", "")
    prof = profile or "default"
    login = f"aws sso login --profile {prof}" if profile else "aws sso login"
    text = str(exc).lower()
    if _is_sso_expired(exc):
        return SsoLoginRequired(f"Your AWS SSO session for profile '{prof}' has expired or was never started. Run:\n  {login}\nthen connect again.",
                                profile)
    if name == "NoCredentialsError":
        return SecretError(f"No AWS credentials found for profile '{prof}'. Configure the profile (aws configure sso) or run:\n  {login}")
    if code == "ResourceNotFoundException":
        return SecretError(f"Secret '{secret_id}' was not found in this account / region. Check the name or ARN and the region.")
    if code in ("AccessDeniedException", "AccessDenied"):
        return SecretError(f"AWS denied secretsmanager:GetSecretValue on '{secret_id}' for profile '{prof}'. "
                           "Ask for the IAM policy in tools/mon_editor/aws/iam_policy_read_mon_secret.json "
                           "(plus kms:Decrypt if the secret uses a customer-managed key).")
    if code in ("ExpiredTokenException", "UnrecognizedClientException", "InvalidClientTokenId"):
        return SecretError(f"The AWS credentials for profile '{prof}' are expired or invalid. Run:\n  {login}")
    if code == "DecryptionFailure":
        return SecretError(f"AWS could not decrypt '{secret_id}': kms:Decrypt on the secret's KMS key is missing.")
    if name in ("EndpointConnectionError", "ConnectTimeoutError", "ConnectionClosedError"):
        return SecretError(f"Cannot reach the AWS Secrets Manager endpoint ({exc}). Check VPN / proxy / region.")
    return SecretError(f"Reading secret '{secret_id}' failed: {name}: {exc}")


class SecretProvider:
    """Reads and caches (in memory only, short TTL) SQL credentials from Secrets Manager."""

    def __init__(self, ttl_seconds: int = 900, session_factory=None, auto_sso_login: bool = True, login_fn=None):
        self._ttl = ttl_seconds
        self._cache: dict[tuple, tuple[float, SqlCredentials]] = {}
        self._session_factory = session_factory or _session
        self.auto_sso_login = auto_sso_login      # [1.2] expired SSO -> run `aws sso login` once, then retry
        self._login_fn = login_fn or sso_login
        self._last_login: dict[str, float] = {}

    def _with_sso_retry(self, fn, profile: str):
        """Run fn(); if the SSO session expired, sign in once (browser) and run it again."""
        try:
            return fn()
        except SsoLoginRequired:
            if not self.auto_sso_login:
                raise
            # never loop: one automatic sign-in per profile per 2 minutes
            if time.monotonic() - self._last_login.get(profile or "", -1e9) < 120:
                raise
            self._last_login[profile or ""] = time.monotonic()
            self._login_fn(profile)
            return fn()

    def get(self, secret_id: str, region: str, profile: str = "", force: bool = False) -> SqlCredentials:
        secret_id = (secret_id or "").strip()
        if not secret_id:
            raise SecretError("Enter the secret name or ARN.")
        key = (secret_id, region or "", profile or "")
        hit = self._cache.get(key)
        if hit and not force and time.monotonic() - hit[0] < self._ttl:
            return hit[1]

        def read():
            session = self._session_factory(profile, region)
            try:
                client = session.client("secretsmanager", region_name=region or None)
                return client.get_secret_value(SecretId=secret_id)
            except SecretError:
                raise
            except Exception as exc:
                raise _friendly(exc, secret_id, profile) from None

        resp = self._with_sso_retry(read, profile)
        if "SecretString" not in resp or resp["SecretString"] is None:
            raise SecretError(f"Secret '{secret_id}' is binary; store the login as JSON text.")
        creds = parse_secret_string(resp["SecretString"],
                                    source=f"AWS Secrets Manager: {resp.get('Name', secret_id)} ({region or 'default region'})")
        self._cache[key] = (time.monotonic(), creds)
        return creds

    def describe(self, secret_id: str, region: str, profile: str = "") -> dict:
        """[2.0] Metadata of a secret (never its value): rotation, last changed / accessed, KMS key, ARN."""
        secret_id = (secret_id or "").strip()
        if not secret_id:
            raise SecretError("Enter the secret name or ARN.")

        def read():
            session = self._session_factory(profile, region)
            try:
                client = session.client("secretsmanager", region_name=region or None)
                return client.describe_secret(SecretId=secret_id)
            except SecretError:
                raise
            except Exception as exc:
                raise _friendly(exc, secret_id, profile) from None

        r = self._with_sso_retry(read, profile)
        keep = ("Name", "ARN", "Description", "KmsKeyId", "RotationEnabled", "RotationLambdaARN", "LastRotatedDate",
                "LastChangedDate", "LastAccessedDate", "NextRotationDate", "CreatedDate", "OwningService", "PrimaryRegion")
        out = {k: r.get(k) for k in keep if r.get(k) not in (None, "")}
        rules = r.get("RotationRules") or {}
        if rules:
            out["RotationRules"] = ", ".join(f"{k}={v}" for k, v in rules.items())
        return out

    def invalidate(self, secret_id: str | None = None) -> None:
        if secret_id is None:
            self._cache.clear()
        else:
            self._cache = {k: v for k, v in self._cache.items() if k[0] != secret_id}

    def list_secrets(self, region: str, profile: str = "", name_filter: str = "") -> list[dict]:
        """Names + descriptions only (never values) - used by the 'Browse...' picker."""
        return self._with_sso_retry(lambda: self._list_secrets(region, profile, name_filter), profile)

    def _list_secrets(self, region: str, profile: str = "", name_filter: str = "") -> list[dict]:
        session = self._session_factory(profile, region)
        out: list[dict] = []
        try:
            client = session.client("secretsmanager", region_name=region or None)
            kwargs = {"MaxResults": 100}
            if name_filter:
                kwargs["Filters"] = [{"Key": "all", "Values": [name_filter]}]
            while True:
                resp = client.list_secrets(**kwargs)
                for s in resp.get("SecretList", []):
                    out.append({"name": s.get("Name", ""), "arn": s.get("ARN", ""),
                                "description": s.get("Description", "") or "",
                                "owner": (s.get("OwningService") or ""),
                                "tags": {t.get("Key", ""): t.get("Value", "") for t in (s.get("Tags") or [])}})
                tok = resp.get("NextToken")
                if not tok or len(out) >= 2000:
                    break
                kwargs["NextToken"] = tok
        except Exception as exc:
            raise _friendly(exc, "(list)", profile) from None
        return sorted(out, key=lambda s: s["name"].lower())


def aws_profiles() -> list[str]:
    """Profile names from ~/.aws/config and ~/.aws/credentials (for the profile drop-down)."""
    names: set[str] = set()
    home = Path.home() / ".aws"
    for fname, prefix in (("config", "profile "), ("credentials", "")):
        cp = ConfigParser()
        try:
            cp.read(home / fname, encoding="utf-8")
        except Exception:
            continue
        for sec in cp.sections():
            if fname == "config":
                if sec == "default":
                    names.add("default")
                elif sec.startswith(prefix):
                    names.add(sec[len(prefix):].strip())
            else:
                names.add(sec.strip())
    return sorted(n for n in names if n)


# ==============================================================================================
#  [1.2] Discovery: every SQL Server instance this AWS identity can see, with its secret
# ==============================================================================================
@dataclass
class DiscoveredServer:
    instance_id: str          # RDS DBInstanceIdentifier (or the secret's dbInstanceIdentifier)
    host: str
    port: int
    secret_id: str            # secret name (never the value)
    aws_profile: str
    aws_region: str
    engine: str = ""
    note: str = ""            # how the secret was matched, or why none was found

    @property
    def ok(self) -> bool:
        return bool(self.secret_id)


_ENV_SUFFIX = re.compile(r"[-_](prod|prd|production|stg|stage|staging|dev|qa|uat|test)$", re.I)
_SQLISH = re.compile(r"(mssql|sqlserver|sql-server|sql_server|rds|sql|\bdb)", re.I)


def _stem(instance_id: str) -> str:
    return _ENV_SUFFIX.sub("", instance_id.lower())


def _secret_value(client, secret_id: str) -> dict | None:
    try:
        resp = client.get_secret_value(SecretId=secret_id)
        data = json.loads(resp.get("SecretString") or "null")
        return {str(k).lower(): v for k, v in data.items()} if isinstance(data, dict) else None
    except Exception:
        return None


def _matches(v: dict | None, instance_id: str, host: str) -> bool:
    if not v:
        return False
    if str(v.get("dbinstanceidentifier", "")).lower() == instance_id.lower():
        return True
    h = str(v.get("host", "")).lower()
    return bool(host) and h == host.lower()


def _contradicts(v: dict | None, instance_id: str, host: str) -> bool:
    """The secret names another server (different host or dbInstanceIdentifier)."""
    if not v:
        return False
    vid, vh = str(v.get("dbinstanceidentifier", "")).lower(), str(v.get("host", "")).lower()
    return bool((vid and vid != instance_id.lower()) or (vh and host and vh != host.lower()))


def discover_sql_servers(profile: str, region: str, provider: "SecretProvider | None" = None,
                         session_factory=None) -> list[DiscoveredServer]:
    """List the SQL Server instances (RDS) of one AWS account / region and find each one's login secret.

    1. rds:DescribeDBInstances (engine sqlserver-*). Without that permission: step 3 only.
    2. Per instance: the RDS-managed master secret, else a secret whose name or description contains the
       instance name (CDK style: rds-inv-ms-mssql-prod <-> /prod/cf-secretrds-rds-inv-ms-mssql-dbsecret);
       several candidates are told apart by the secret's dbInstanceIdentifier / host.
    3. Secrets that look like SQL logins (engine sqlserver/mssql, or port 1433 on *.rds.amazonaws.com) for any
       instance not found yet (and for everything when step 1 is not allowed).
    Values are read only to match and are not kept; only the secret NAME is returned.
    """
    provider = provider or SecretProvider(session_factory=session_factory)
    sf = session_factory or provider._session_factory

    def run():
        session = sf(profile, region)
        try:
            sm = session.client("secretsmanager", region_name=region or None)
        except Exception as exc:
            raise _friendly(exc, "(discovery)", profile) from None
        instances, rds_note = [], ""
        try:
            rds = session.client("rds", region_name=region or None)
            for page in rds.get_paginator("describe_db_instances").paginate():
                for d in page.get("DBInstances", []):
                    if str(d.get("Engine", "")).lower().startswith("sqlserver"):
                        ep = d.get("Endpoint") or {}
                        instances.append({"id": d.get("DBInstanceIdentifier", ""), "host": ep.get("Address", ""),
                                          "port": int(ep.get("Port") or 1433), "engine": d.get("Engine", ""),
                                          "master": (d.get("MasterUserSecret") or {}).get("SecretArn", "")})
        except Exception as exc:
            if _is_sso_expired(exc):
                raise _friendly(exc, "(discovery)", profile) from None
            instances, rds_note = None, f"RDS list not allowed ({type(exc).__name__}); found through Secrets Manager only"
        secrets = provider._list_secrets(region, profile)
        out: list[DiscoveredServer] = []
        used: set[str] = set()
        cache: dict[str, dict | None] = {}

        def value(name):
            if name not in cache:
                cache[name] = _secret_value(sm, name)
            return cache[name]

        for inst in instances or []:
            iid, host = inst["id"], inst["host"]
            found, how = "", ""
            if inst["master"]:
                found = next((s["name"] for s in secrets if s["arn"] == inst["master"]), inst["master"])
                how = "RDS-managed master secret"
            if not found:
                stem = _stem(iid)
                cands = [s for s in secrets if s["name"] not in used and
                         (iid.lower() in (s["name"] + " " + s["description"]).lower()
                          or stem in (s["name"] + " " + s["description"]).lower())]
                hit = next((s for s in cands if _matches(value(s["name"]), iid, host)), None)
                if hit:
                    found, how = hit["name"], "secret host / dbInstanceIdentifier"
                elif len(cands) == 1 and not _contradicts(value(cands[0]["name"]), iid, host):
                    found, how = cands[0]["name"], "secret name matches the instance"
            if not found:
                for s in secrets:
                    if s["name"] in used or not _SQLISH.search(s["name"] + " " + s["description"]):
                        continue
                    if _matches(value(s["name"]), iid, host):
                        found, how = s["name"], "secret host / dbInstanceIdentifier"
                        break
            if found:
                used.add(found)
            out.append(DiscoveredServer(iid, host, inst["port"], found, profile, region, inst["engine"],
                                        how or "no readable secret for this instance"))
        if instances is None:
            for s in secrets:
                if not _SQLISH.search(s["name"] + " " + s["description"]):
                    continue
                v = value(s["name"])
                if not v or not v.get("host") or not (v.get("username") or v.get("user")):
                    continue
                eng = str(v.get("engine", "")).lower()
                port = int(v.get("port") or 1433) if str(v.get("port") or "1433").isdigit() else 1433
                if "sqlserver" in eng or "mssql" in eng or (not eng and port == 1433 and ".rds.amazonaws.com" in str(v["host"])):
                    iid = str(v.get("dbinstanceidentifier") or str(v["host"]).split(".")[0])
                    out.append(DiscoveredServer(iid, str(v["host"]), port, s["name"], profile, region, eng, rds_note))
        cache.clear()
        return sorted(out, key=lambda d: d.instance_id.lower())

    return provider._with_sso_retry(run, profile)
