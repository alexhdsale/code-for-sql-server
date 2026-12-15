"""[2.7] Team file (share servers + AWS sign-in settings), built-in AWS SSO sign-in, update check."""
import io
import json

import pytest

from mon_editor import team
from mon_editor.config import AppConfig, ServerProfile
from mon_editor.sso_device import cache_file, login

EXPORTER_AWS = """[sso-session corp]
sso_start_url = https://corp.awsapps.com/start
sso_region = us-east-1
sso_registration_scopes = sso:account:access

[profile AdministratorAccess-111111111111]
sso_session = corp
sso_account_id = 111111111111
sso_role_name = AdministratorAccess
region = us-east-1

[profile stage-admin]
sso_session = corp
sso_account_id = 222222222222
sso_role_name = AdministratorAccess
region = us-east-1
"""


def exporter_cfg():
    cfg = AppConfig()
    cfg.profiles = [ServerProfile(name="MS-APP-PROD", host="prod.x.rds.amazonaws.com", secret_id="prod/sql/opsmon",
                                  aws_profile="AdministratorAccess-111111111111", rds_instance="ms-app-prod", sql_user="me"),
                    ServerProfile(name="MS-APP-STG", secret_id="stg/sql/opsmon", aws_profile="stage-admin",
                                  rds_instance="ms-app-stg", environment="Stage")]
    cfg.aws_accounts = [{"account_id": "111111111111", "account_name": "Production", "role": "AdministratorAccess",
                         "profile": "AdministratorAccess-111111111111", "region": "us-east-1", "enabled": True},
                        {"account_id": "222222222222", "account_name": "Stage", "role": "AdministratorAccess",
                         "profile": "stage-admin", "region": "us-east-1", "enabled": True}]
    return cfg


def test_export_has_no_secrets_and_import_builds_aws_profiles(tmp_path):
    src = tmp_path / "exporter_config"
    src.write_text(EXPORTER_AWS)
    data = team.build_team(exporter_cfg(), src)
    text = json.dumps(data["servers"])
    assert data["format"] == team.TEAM_FORMAT and len(data["servers"]) == 2
    assert "sql_user" not in text and "password" not in text.lower()
    assert data["aws_sso"]["start_url"] == "https://corp.awsapps.com/start"
    assert data["servers"][1]["aws_account_id"] == "222222222222"

    # a new team member: empty AWS config, empty server list
    dst = tmp_path / "member_config"
    cfg = AppConfig()
    res = team.apply_team(cfg, data, dst)
    assert sorted(res["added"]) == ["MS-APP-PROD", "MS-APP-STG"] and res["aws_profiles"] == 2
    aws = dst.read_text()
    assert "[sso-session mon-team]" in aws and "sso_start_url = https://corp.awsapps.com/start" in aws
    assert "[profile AdministratorAccess-222222222222]" in aws
    stg = cfg.profile("MS-APP-STG")
    assert stg.aws_profile == "AdministratorAccess-222222222222"      # remapped: 'stage-admin' does not exist here
    assert stg.secret_id == "stg/sql/opsmon" and stg.sql_user == ""
    assert {a["account_name"] for a in cfg.aws_accounts} == {"Production", "Stage"}

    # importing again changes nothing and never duplicates
    res2 = team.apply_team(cfg, data, dst)
    assert res2 == {"added": [], "updated": [], "aws_profiles": 0}
    assert dst.read_text().count("[sso-session mon-team]") == 1 and len(cfg.profiles) == 2


def test_import_keeps_local_changes_and_existing_sso(tmp_path):
    dst = tmp_path / "member_config"
    dst.write_text(EXPORTER_AWS)                           # member already has the same sign-in
    cfg = AppConfig()
    cfg.profiles = [ServerProfile(name="MS-APP-PROD", secret_id="my/own/secret", aws_profile="AdministratorAccess-111111111111")]
    data = team.build_team(exporter_cfg(), dst)
    res = team.apply_team(cfg, data, dst)
    assert res["added"] == ["MS-APP-STG"] and "mon-team" not in dst.read_text()
    assert cfg.profile("MS-APP-PROD").secret_id == "my/own/secret"           # never overwritten
    assert cfg.profile("MS-APP-STG").aws_profile == "stage-admin"            # existing local profile used


def test_auto_import_only_when_changed(tmp_path, monkeypatch):
    f = tmp_path / team.TEAM_FILE
    f.write_text(json.dumps(team.build_team(exporter_cfg(), tmp_path / "none")))
    monkeypatch.setenv("MON_TEAM_CONFIG", str(tmp_path))
    cfg = AppConfig()
    p, res = team.auto_import(cfg, tmp_path / "aws_config")
    assert p == f and len(res["added"]) == 2 and cfg.team_hash
    cfg.profiles = [x for x in cfg.profiles if x.name != "MS-APP-STG"]        # the person deleted one
    p, res = team.auto_import(cfg, tmp_path / "aws_config")
    assert res is None and cfg.profile("MS-APP-STG") is None                   # not re-added until the file changes


def test_bad_team_file():
    with pytest.raises(ValueError):
        team.apply_team(AppConfig(), {"servers": []})


def test_update_check():
    class R(io.BytesIO):
        def __enter__(self):
            return self

        def __exit__(self, *a):
            return False
    body = {"name": "MON Editor 2.7.0 (build 52)", "html_url": "https://github.com/x/releases/tag/v",
            "assets": [{"name": "MON-Editor.exe", "browser_download_url": "https://github.com/x/MON-Editor.exe"}]}
    rel = team.latest_release(opener=lambda req, timeout: R(json.dumps(body).encode()))
    assert rel == {"version": "2.7.0", "build": 52, "url": "https://github.com/x/releases/tag/v",
                   "download": "https://github.com/x/MON-Editor.exe"}
    assert team.is_newer("2.7.0", "2.6.1") and not team.is_newer("2.6.1", "2.6.1")

    def boom(req, timeout):
        raise OSError("offline")
    assert team.latest_release(opener=boom) is None


def test_builtin_sso_login_writes_cli_cache(tmp_path, monkeypatch):
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.setenv("USERPROFILE", str(tmp_path))

    class Pending(Exception):
        response = {"Error": {"Code": "AuthorizationPendingException"}}

    class Oidc:
        calls = 0

        def register_client(self, **kw):
            assert kw["scopes"] == ["sso:account:access"]
            return {"clientId": "cid", "clientSecret": "csec", "clientSecretExpiresAt": 1900000000}

        def start_device_authorization(self, **kw):
            return {"deviceCode": "dev", "userCode": "ABCD-EFGH", "verificationUriComplete": "https://device?code=x",
                    "interval": 1, "expiresIn": 600}

        def create_token(self, **kw):
            Oidc.calls += 1
            if Oidc.calls < 3:
                raise Pending()
            return {"accessToken": "tok", "expiresIn": 28800, "refreshToken": "ref"}
    opened, codes = [], []
    settings = {"sso_session": "corp", "sso_start_url": "https://corp.awsapps.com/start", "sso_region": "us-east-1"}
    path = login(settings, client=Oidc(), open_browser=opened.append, on_code=lambda c, u: codes.append(c), sleep=lambda s: None)
    assert path == cache_file(settings) and opened == ["https://device?code=x"] and codes == ["ABCD-EFGH"]
    d = json.loads(path.read_text())
    assert d["accessToken"] == "tok" and d["refreshToken"] == "ref" and d["clientId"] == "cid"
    assert d["expiresAt"].endswith("Z") and d["startUrl"] == "https://corp.awsapps.com/start"
