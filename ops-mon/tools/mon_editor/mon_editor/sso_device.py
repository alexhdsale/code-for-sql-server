"""[2.7] AWS IAM Identity Center (SSO) sign-in without the AWS CLI - for team members who cannot install it
(no admin rights). Same device-authorization flow as `aws sso login`: a browser page opens, you click Allow, and
the token is written to ~/.aws/sso/cache in the AWS CLI format, so boto3 / botocore and the AWS CLI both use it.
No password ever passes through MON Editor.
"""
from __future__ import annotations

import datetime as _dt
import hashlib
import json
import time
import webbrowser
from pathlib import Path

DEFAULT_SCOPES = ["sso:account:access"]


def cache_file(settings: dict) -> Path:
    """botocore names the cache file sha1(sso-session name), or sha1(start URL) for legacy profiles."""
    key = settings.get("sso_session") or settings.get("sso_start_url", "")
    return Path.home() / ".aws" / "sso" / "cache" / (hashlib.sha1(key.encode("utf-8")).hexdigest() + ".json")


def _iso(ts: _dt.datetime) -> str:
    return ts.astimezone(_dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def login(settings: dict, timeout: int = 300, client=None, open_browser=webbrowser.open, on_code=None,
          sleep=time.sleep, now=lambda: _dt.datetime.now(_dt.timezone.utc)) -> Path:
    """settings = aws_accounts.profile_settings(profile) (sso_start_url, sso_region, optional sso_session)."""
    from .aws_secrets import SecretError
    start_url = settings.get("sso_start_url", "")
    region = settings.get("sso_region") or settings.get("region") or "us-east-1"
    if not start_url:
        raise SecretError("This AWS profile has no sso_start_url - it is not an IAM Identity Center (SSO) profile.")
    if client is None:
        import boto3
        from botocore import UNSIGNED
        from botocore.config import Config
        client = boto3.session.Session().client("sso-oidc", region_name=region, config=Config(signature_version=UNSIGNED))
    scopes = [s.strip() for s in str(settings.get("sso_registration_scopes") or "").split(",") if s.strip()]
    reg_kw = {"clientName": "mon-editor", "clientType": "public"}
    if settings.get("sso_session"):
        reg_kw["scopes"] = scopes or DEFAULT_SCOPES
    reg = client.register_client(**reg_kw)
    auth = client.start_device_authorization(clientId=reg["clientId"], clientSecret=reg["clientSecret"], startUrl=start_url)
    url = auth.get("verificationUriComplete") or auth.get("verificationUri")
    if on_code:
        on_code(auth.get("userCode", ""), url)
    try:
        open_browser(url)
    except Exception:
        pass
    interval = int(auth.get("interval") or 5)
    deadline = now() + _dt.timedelta(seconds=min(timeout, int(auth.get("expiresIn") or timeout)))
    tok = None
    while now() < deadline:
        try:
            tok = client.create_token(grantType="urn:ietf:params:oauth:grant-type:device_code",
                                      deviceCode=auth["deviceCode"], clientId=reg["clientId"], clientSecret=reg["clientSecret"])
            break
        except Exception as exc:                  # AuthorizationPendingException / SlowDownException while waiting
            code = getattr(exc, "response", {}).get("Error", {}).get("Code", "") if hasattr(exc, "response") else type(exc).__name__
            if "SlowDown" in code:
                interval += 5
            elif "AuthorizationPending" not in code:
                raise SecretError(f"AWS sign-in failed: {exc}") from None
        sleep(interval)
    if not tok:
        raise SecretError(f"AWS sign-in was not confirmed in the browser within {timeout // 60} minutes.")
    data = {"startUrl": start_url, "region": region, "accessToken": tok["accessToken"],
            "expiresAt": _iso(now() + _dt.timedelta(seconds=int(tok.get("expiresIn") or 3600)))}
    if settings.get("sso_session"):              # what botocore needs to refresh the token by itself
        data.update({"clientId": reg["clientId"], "clientSecret": reg["clientSecret"],
                     "registrationExpiresAt": _iso(_dt.datetime.fromtimestamp(int(reg.get("clientSecretExpiresAt") or 0),
                                                                           _dt.timezone.utc))})
        if tok.get("refreshToken"):
            data["refreshToken"] = tok["refreshToken"]
    path = cache_file(settings)
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(data), encoding="utf-8")
    tmp.replace(path)
    return path
