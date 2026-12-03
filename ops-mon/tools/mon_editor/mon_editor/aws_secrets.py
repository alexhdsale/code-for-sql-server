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
import time
from configparser import ConfigParser
from dataclasses import dataclass
from pathlib import Path


class SecretError(Exception):
    """Readable error for the UI (no stack trace needed)."""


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
    if name in ("UnauthorizedSSOTokenError", "SSOTokenLoadError", "TokenRetrievalError") or ("sso" in text and "token" in text):
        return SecretError(f"Your AWS SSO session for profile '{prof}' has expired or was never started. Run:\n  {login}\nthen connect again.")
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

    def __init__(self, ttl_seconds: int = 900, session_factory=None):
        self._ttl = ttl_seconds
        self._cache: dict[tuple, tuple[float, SqlCredentials]] = {}
        self._session_factory = session_factory or _session

    def get(self, secret_id: str, region: str, profile: str = "", force: bool = False) -> SqlCredentials:
        secret_id = (secret_id or "").strip()
        if not secret_id:
            raise SecretError("Enter the secret name or ARN.")
        key = (secret_id, region or "", profile or "")
        hit = self._cache.get(key)
        if hit and not force and time.monotonic() - hit[0] < self._ttl:
            return hit[1]
        session = self._session_factory(profile, region)
        try:
            client = session.client("secretsmanager", region_name=region or None)
            resp = client.get_secret_value(SecretId=secret_id)
        except SecretError:
            raise
        except Exception as exc:
            raise _friendly(exc, secret_id, profile) from None
        if "SecretString" not in resp or resp["SecretString"] is None:
            raise SecretError(f"Secret '{secret_id}' is binary; store the login as JSON text.")
        creds = parse_secret_string(resp["SecretString"],
                                    source=f"AWS Secrets Manager: {resp.get('Name', secret_id)} ({region or 'default region'})")
        self._cache[key] = (time.monotonic(), creds)
        return creds

    def invalidate(self, secret_id: str | None = None) -> None:
        if secret_id is None:
            self._cache.clear()
        else:
            self._cache = {k: v for k, v in self._cache.items() if k[0] != secret_id}

    def list_secrets(self, region: str, profile: str = "", name_filter: str = "") -> list[dict]:
        """Names + descriptions only (never values) - used by the 'Browse...' picker."""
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
                                "owner": (s.get("OwningService") or "")})
                tok = resp.get("NextToken")
                if not tok or len(out) >= 500:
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
