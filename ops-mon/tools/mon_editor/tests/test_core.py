"""Unit tests that need no SQL Server and no real AWS account (moto mocks Secrets Manager)."""
import datetime as dt
import json

import boto3
import pytest
from moto import mock_aws

from mon_editor.aws_secrets import SecretError, SecretProvider, parse_secret_string
from mon_editor.config import AUTH_SECRET, AUTH_SQL, AUTH_WINDOWS, AppConfig, ServerProfile, load_config, save_config
from mon_editor.db import (ChangeSet, ConflictError, Connector, DbError, MonRepository, _escape_like,
                           build_connection_string, build_update, pick_driver)
from mon_editor.aws_secrets import SqlCredentials

REGION = "us-east-1"


# ------------------------------------------------------------------ secrets
def test_parse_rds_managed_secret():
    c = parse_secret_string(json.dumps({"username": "admin", "password": "p;a}ss"}))
    assert (c.username, c.password, c.host, c.port) == ("admin", "p;a}ss", "", None)
    assert "p;a}ss" not in repr(c)


def test_parse_rds_credentials_secret_with_host():
    c = parse_secret_string(json.dumps({"username": "dba", "password": "x", "engine": "sqlserver",
                                        "host": "ms-app-prod.abc.us-east-1.rds.amazonaws.com", "port": "1433",
                                        "dbInstanceIdentifier": "ms-app-prod"}))
    assert c.host.startswith("ms-app-prod.") and c.port == 1433


@pytest.mark.parametrize("bad", ["not json", json.dumps(["a"]), json.dumps({"user": "x"})])
def test_parse_bad_secrets(bad):
    with pytest.raises(SecretError):
        parse_secret_string(bad)


@mock_aws
def test_provider_reads_caches_and_lists():
    sm = boto3.client("secretsmanager", region_name=REGION)
    sm.create_secret(Name="prod/sql/opsmon", SecretString=json.dumps({"username": "opsmon", "password": "s3cret"}))
    sm.create_secret(Name="other/app", SecretString="{}")
    prov = SecretProvider(session_factory=lambda profile, region: boto3.Session(region_name=region))
    c1 = prov.get("prod/sql/opsmon", REGION)
    assert c1.username == "opsmon" and c1.password == "s3cret" and "prod/sql/opsmon" in c1.source
    # rotate: cached value is returned until forced / invalidated
    sm.put_secret_value(SecretId="prod/sql/opsmon", SecretString=json.dumps({"username": "opsmon", "password": "new"}))
    assert prov.get("prod/sql/opsmon", REGION).password == "s3cret"
    assert prov.get("prod/sql/opsmon", REGION, force=True).password == "new"
    names = [s["name"] for s in prov.list_secrets(REGION)]
    assert names == ["other/app", "prod/sql/opsmon"]


@mock_aws
def test_provider_missing_secret_is_friendly():
    prov = SecretProvider(session_factory=lambda profile, region: boto3.Session(region_name=region))
    with pytest.raises(SecretError) as e:
        prov.get("does/not/exist", REGION)
    assert "was not found" in str(e.value)


def test_provider_empty_id():
    with pytest.raises(SecretError):
        SecretProvider().get("", REGION)


# ------------------------------------------------------------------ config
def test_config_roundtrip_never_stores_password(tmp_path):
    cfg = AppConfig(profiles=[ServerProfile(name="PROD", host="h", secret_id="s", auth=AUTH_SECRET)], theme="light")
    f = tmp_path / "c.json"
    save_config(cfg, f)
    raw = f.read_text()
    assert "password" not in raw.lower() and "pwd" not in raw.lower()
    back = load_config(f)
    assert back.profiles[0].name == "PROD" and back.theme == "light"


# ------------------------------------------------------------------ connection string
def test_connection_string_quotes_password_and_uses_secret_host():
    p = ServerProfile(host="", port=1433, database="OPS", auth=AUTH_SECRET, encrypt=True, trust_server_certificate=True)
    creds = SqlCredentials("dba", "a;b}c", host="srv.rds.amazonaws.com", port=1444)
    cs = build_connection_string(p, creds, "ODBC Driver 18 for SQL Server")
    assert "SERVER=tcp:srv.rds.amazonaws.com,1433" in cs        # profile port wins (1433 is set)
    assert "PWD={a;b}}c}" in cs and "UID={dba}" in cs
    assert "Encrypt=yes" in cs and "TrustServerCertificate=yes" in cs


def test_connection_string_windows_and_missing_host():
    p = ServerProfile(host="x", auth=AUTH_WINDOWS)
    assert "Trusted_Connection=yes" in build_connection_string(p, None, "ODBC Driver 17 for SQL Server")
    with pytest.raises(DbError):
        build_connection_string(ServerProfile(host="", auth=AUTH_SQL), SqlCredentials("u", "p"), "x")


def test_pick_driver():
    assert pick_driver("", ["SQL Server", "ODBC Driver 17 for SQL Server", "ODBC Driver 18 for SQL Server"]) == \
        "ODBC Driver 18 for SQL Server"
    assert pick_driver("ODBC Driver 17 for SQL Server", ["ODBC Driver 17 for SQL Server", "ODBC Driver 18 for SQL Server"]) == \
        "ODBC Driver 17 for SQL Server"
    with pytest.raises(DbError):
        pick_driver("", [])


# ------------------------------------------------------------------ change set / SQL
V = dt.datetime(2026, 11, 30, 12, 0, 0)


def test_changeset_stage_and_revert():
    cs = ChangeSet()
    cs.stage("db", "OPS", "diff_backup", False, True, V)
    assert len(cs) == 1
    cs.stage("db", "OPS", "diff_backup", True, False, V)       # back to the original -> gone
    assert len(cs) == 0
    with pytest.raises(DbError):
        cs.stage("db", "OPS", "database_name", "a", "b")       # not editable


def test_build_update_db_uses_whitelist_and_version():
    cs = ChangeSet()
    cs.stage("db", "Front]Office", "diff_backup", False, True, V)
    cs.stage("db", "Front]Office", "notes", None, "", V)
    sql, params = build_update("db", "Front]Office", cs.by_row()[("db", "Front]Office")])
    assert sql.startswith("UPDATE mon.DatabaseCheck SET [diff_backup] = ?") or "[diff_backup] = ?" in sql
    assert sql.endswith("WHERE [database_name] = ? AND [modified_utc] = ?;")
    assert params[-2:] == ["Front]Office", V]
    assert 1 in params


def test_build_update_settings_keeps_empty_string_and_checks_old_value():
    cs = ChangeSet()
    cs.stage("settings", "summary_recipients", "setting_value", "a@x.com", "", None)
    sql, params = build_update("settings", "summary_recipients", cs.by_row()[("settings", "summary_recipients")])
    assert sql == "UPDATE mon.Setting SET [setting_value] = ? WHERE [setting_name] = ? AND [setting_value] = ?;"
    assert params == ["", "summary_recipients", "a@x.com"]


def test_escape_like():
    assert _escape_like("BACKUP:LOG:my_db[1]%") == "BACKUP:LOG:my[_]db[[]1][%]"


# ------------------------------------------------------------------ apply with a fake DB-API connection
class FakeCursor:
    def __init__(self, conn):
        self.conn, self.rowcount, self.description = conn, 0, None
        self._rows = []

    def execute(self, sql, params=()):
        self.conn.log.append((sql, list(params)))
        if sql.startswith("UPDATE"):
            key = params[-2]
            self.rowcount = 0 if key in self.conn.conflict_keys else 1
            self.description = None
        elif "usp_CloseDisabledIssues" in sql:
            self.description = [("closed",)]
            self._rows = [(3,)]

    def fetchall(self):
        r, self._rows = self._rows, []
        return r

    def nextset(self):
        return False

    def close(self):
        pass


class FakeConn:
    def __init__(self, conflict_keys=()):
        self.log, self.conflict_keys, self.autocommit = [], set(conflict_keys), True
        self.committed = self.rolled_back = False

    def cursor(self):
        return FakeCursor(self)

    def commit(self):
        self.committed = True

    def rollback(self):
        self.rolled_back = True

    def close(self):
        pass


def _repo(conn):
    connector = Connector(ServerProfile(host="h", auth=AUTH_WINDOWS), connect_fn=lambda cs, autocommit: conn,
                          drivers=["ODBC Driver 18 for SQL Server"])
    return MonRepository(connector)


def test_apply_commits_and_closes_disabled_issues():
    conn = FakeConn()
    cs = ChangeSet()
    cs.stage("db", "A", "full_backup", True, False, V)
    cs.stage("server", "CPU", "is_enabled", True, False, V)
    cs.stage("settings", "ola_enabled", "setting_value", "0", "1", None)
    updated, closed = _repo(conn).apply(cs)
    assert (updated, closed) == (3, 3) and conn.committed and not conn.rolled_back and conn.autocommit is True


def test_apply_conflict_rolls_back_everything():
    conn = FakeConn(conflict_keys={"B"})
    cs = ChangeSet()
    cs.stage("db", "A", "full_backup", True, False, V)
    cs.stage("db", "B", "full_backup", True, False, V)
    with pytest.raises(ConflictError) as e:
        _repo(conn).apply(cs)
    assert conn.rolled_back and not conn.committed and "mon.DatabaseCheck: B" in str(e.value)
