"""[2.2] AWS accounts of the SSO sign-in -> one profile per account, Find servers searches them."""
import pytest

from mon_editor import aws_accounts as A
from mon_editor.aws_secrets import SsoLoginRequired
from mon_editor.config import AppConfig, ServerProfile, merge_discovered
from mon_editor.aws_secrets import DiscoveredServer

BASE = """[profile DBA-Access-783288634465]
sso_session = mio
sso_account_id = 783288634465
sso_role_name = DBA-Access
region = us-east-1

[sso-session mio]
sso_start_url = https://d-90676934b5.awsapps.com/start
sso_region = us-east-1
sso_registration_scopes = sso:account:access
"""


class FakeSSO:
    def __init__(self):
        self.calls = 0

    def list_accounts(self, accessToken, maxResults, nextToken=None):
        assert accessToken == "tok"
        return {"accountList": [{"accountId": "783288634465", "accountName": "Production"},
                                {"accountId": "924463960297", "accountName": "Stage"},
                                {"accountId": "631940645723", "accountName": "QA"}]}

    def list_account_roles(self, accessToken, accountId, maxResults, nextToken=None):
        roles = {"631940645723": ["ReadOnly", "DBA-Access"], "924463960297": ["DBA-Access"], "783288634465": ["DBA-Access"]}
        return {"roleList": [{"roleName": r} for r in roles[accountId]]}


def test_sync_writes_one_profile_per_new_account(tmp_path):
    cfgf = tmp_path / "config"
    cfgf.write_text(BASE)
    accs = A.sync_accounts("DBA-Access-783288634465", token_fn=lambda: "tok", client=FakeSSO(), path=cfgf)
    by = {a.account_name: a for a in accs}
    assert by["Production"].profile == "DBA-Access-783288634465" and not by["Production"].created
    assert by["Stage"].profile == "DBA-Access-924463960297" and by["Stage"].created
    assert by["QA"].role == "DBA-Access"                       # same role as the base profile preferred
    text = cfgf.read_text()
    assert "[profile DBA-Access-631940645723]" in text and "sso_session = mio" in text
    assert (tmp_path / "config.mon-backup").exists()
    # second sync adds nothing
    A.sync_accounts("DBA-Access-783288634465", token_fn=lambda: "tok", client=FakeSSO(), path=cfgf)
    assert cfgf.read_text().count("[profile DBA-Access-631940645723]") == 1


def test_sync_signs_in_once_when_expired(tmp_path):
    cfgf = tmp_path / "config"
    cfgf.write_text(BASE)
    state = {"n": 0, "login": 0}

    def tok():
        state["n"] += 1
        if state["n"] == 1:
            raise SsoLoginRequired("expired", "DBA-Access-783288634465")
        return "tok"

    A.sync_accounts("DBA-Access-783288634465", login_fn=lambda p: state.__setitem__("login", state["login"] + 1),
                    token_fn=tok, client=FakeSSO(), path=cfgf)
    assert state["login"] == 1


def test_non_sso_profile_is_explained(tmp_path):
    cfgf = tmp_path / "config"
    cfgf.write_text("[profile keys]\nregion = us-east-1\n")
    with pytest.raises(Exception, match="aws configure sso"):
        A.sync_accounts("keys", token_fn=lambda: "tok", client=FakeSSO(), path=cfgf)


def test_sources_and_environment():
    cfg = AppConfig(profiles=[ServerProfile(name="MS-APP-PROD", secret_id="s", aws_profile="DBA-Access-783288634465")],
                    aws_accounts=[{"account_id": "924463960297", "account_name": "Stage", "profile": "DBA-Access-924463960297",
                                   "region": "us-east-1", "enabled": True},
                                  {"account_id": "1", "account_name": "Dev", "profile": "DBA-Access-1", "enabled": False}])
    assert cfg.aws_sources() == [("DBA-Access-783288634465", "us-east-1"), ("DBA-Access-924463960297", "us-east-1")]
    added, _ = merge_discovered(cfg, [DiscoveredServer("rds-ab-mssql-stg", "ab.stg", 1433, "/stg/ab", "DBA-Access-924463960297", "us-east-1")])
    assert cfg.profile(added[0]).environment == "Stage"
