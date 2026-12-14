"""GUI smoke test (offscreen Qt) with the in-memory FakeRepo. Optionally writes screenshots:
    MON_SHOTS=/path python -m pytest tests/test_gui.py
"""
import os
import time

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

import pytest
from PySide6.QtCore import Qt, QThreadPool
from PySide6.QtWidgets import QApplication

from mon_editor.config import AppConfig, ServerProfile
from mon_editor.ui import app as appmod
from mon_editor.ui.models import ROLE_DISABLED
from tests.fake_repo import FakeRepo


@pytest.fixture(scope="module")
def qapp():
    a = QApplication.instance() or QApplication([])
    a.setStyle("Fusion")
    return a


def pump(qapp, secs=0.4):
    end = time.time() + secs
    while time.time() < end:
        QThreadPool.globalInstance().waitForDone(50)
        qapp.processEvents()


def make_window(qapp, theme="light", repo=None):
    cfg = AppConfig(theme=theme, profiles=[ServerProfile(name="MS-APP-PROD", host="ms-app-prod.abc.us-east-1.rds.amazonaws.com",
                                                         secret_id="prod/sql/opsmon")], last_profile="MS-APP-PROD")
    w = appmod.MainWindow(cfg)
    w.save_config = lambda: None
    repo = repo or FakeRepo()
    w.resize(1500, 900)
    w.show()
    w._connected(cfg.profiles[0], repo, repo.summary())
    pump(qapp)
    return w


def shot(w, qapp, name):
    out = os.environ.get("MON_SHOTS")
    if out:
        pump(qapp, 0.3)
        w.grab().save(os.path.join(out, name))


def goto(w, qapp, tab):
    w.tabs.setCurrentIndex(appmod.TABS.index(tab))
    pump(qapp)


def test_tabs_match_powershell_editor(qapp):
    w = make_window(qapp)
    titles = [w.tabs.tabText(i).split(" (")[0] for i in range(w.tabs.count())]
    assert titles[:7] == ["Databases", "Server checks", "Settings", "Backup retention", "Ola CommandLog", "Emails", "Change log"]
    assert w.tabs.currentIndex() == 0 and w.m_db.rowCount() == 9
    assert w.b_apply.text() == "APPLY" and not w.b_apply.isEnabled()
    assert w.c_server.currentText() == "MS-APP-PROD" and w.e_login.text() == "prod/sql/opsmon"
    assert "ON" in w.legend.text() and "n/a" in w.legend.text()
    w.close()


def test_matrix_states_bulk_and_global_switch(qapp):
    w = make_window(qapp)
    m = w.m_db
    diff = m.column("diff_backup")
    assert w.db_banner.isVisible()
    assert m.data(m.index(0, diff), ROLE_DISABLED)                  # DIFF off globally -> n/a
    assert not m.setData(m.index(0, diff), False)
    r_bkp = next(i for i in range(m.rowCount()) if m.key(i) == "Offerings_bkp")   # monitored = 0 -> n/a
    assert m.data(m.index(r_bkp, m.column("full_backup")), ROLE_DISABLED)
    r_ops = next(i for i in range(m.rowCount()) if m.key(i) == "OPS")             # SIMPLE -> log n/a
    assert "recovery model" in m.data(m.index(r_ops, m.column("log_backup")), ROLE_DISABLED)
    assert not m.data(m.index(r_ops, m.column("full_backup")), ROLE_DISABLED)
    shot(w, qapp, "editor_databases.png")

    # Uncheck selected: select full_backup of first three rows
    full = m.column("full_backup")
    sel = w.t_db.selectionModel()
    for r in range(3):
        sel.select(w.px_db.mapFromSource(m.index(r, full)), sel.SelectionFlag.Select)
    w._bulk(False)
    assert len(w.changes) == 3 and w.b_apply.text() == "APPLY (3)"
    shot(w, qapp, "editor_databases_pending.png")

    # global DIFF switch -> DIFF badges become real
    goto(w, qapp, "Overview")
    w.sw_diff.setChecked(True)
    pump(qapp)
    assert "diff_backup" not in m.disabled_cols and m.setData(m.index(0, diff), False)
    shot(w, qapp, "editor_overview.png")
    w.discard_changes()
    assert len(w.changes) == 0 and not w.sw_diff.isChecked()
    w.close()


def test_other_tabs_load(qapp):
    w = make_window(qapp)
    goto(w, qapp, "Server checks")
    r = next(i for i in range(w.m_srv.rowCount()) if w.m_srv.key(i) == "OLA_LOG")
    assert w.m_srv.data(w.m_srv.index(r, w.m_srv.column("is_enabled")), ROLE_DISABLED)
    shot(w, qapp, "editor_server_checks.png")
    goto(w, qapp, "Settings")
    i_val = w.m_set.column("setting_value")
    r = next(i for i in range(w.m_set.rowCount()) if w.m_set.key(i) == "cpu_warn_pct")
    assert not w.m_set.setData(w.m_set.index(r, i_val), "lots")
    assert w.m_set.setData(w.m_set.index(r, i_val), "90")
    shot(w, qapp, "editor_settings.png")
    goto(w, qapp, "Backup retention")
    assert w.g_ret.model.rowCount() == 4 and w.g_retsum.model.rowCount() == 3
    shot(w, qapp, "editor_retention.png")
    goto(w, qapp, "Ola CommandLog")
    assert "OFF" in w.ola_note.text()
    goto(w, qapp, "Emails")
    assert w.g_mailday.model.rowCount() == 2
    goto(w, qapp, "Change log")
    assert w.g_log.model.rowCount() == 2
    goto(w, qapp, "Issues")
    assert w.m_issues.rowCount() == 4
    w.t_issues.selectRow(0)
    pump(qapp)
    assert "SSO_CALCULATED_HURDLES" in w.issue_detail.toPlainText()
    shot(w, qapp, "editor_issues.png")
    w.changes.clear()
    w.close()


def test_dark_theme_renders(qapp):
    w = make_window(qapp, theme="dark")
    shot(w, qapp, "editor_databases_dark.png")
    w.close()


def test_connect_dialog_renders(qapp):
    from mon_editor.aws_secrets import SecretProvider
    from mon_editor.ui.connect_dialog import ConnectDialog
    cfg = AppConfig(profiles=[ServerProfile(name="MS-APP-PROD", host="ms-app-prod.abc.us-east-1.rds.amazonaws.com",
                                            secret_id="prod/sql/opsmon", aws_profile="mio-dba")], last_profile="MS-APP-PROD")
    d = ConnectDialog(cfg, SecretProvider())
    d.show()
    pump(qapp, 0.3)
    assert d.e_secret.text() == "prod/sql/opsmon" and d.w_secret.isVisible()
    d.close()


def test_connect_flow_reads_secret_then_reports_missing_driver(qapp, monkeypatch):
    """Dialog end to end: secret from (mocked) Secrets Manager -> ODBC connect -> readable driver error."""
    import json
    import boto3
    from moto import mock_aws
    from mon_editor.aws_secrets import SecretProvider
    from mon_editor.ui.connect_dialog import ConnectDialog
    for k, v in {"AWS_ACCESS_KEY_ID": "test", "AWS_SECRET_ACCESS_KEY": "test", "AWS_DEFAULT_REGION": "us-east-1"}.items():
        monkeypatch.setenv(k, v)
    with mock_aws():
        boto3.client("secretsmanager", region_name="us-east-1").create_secret(
            Name="prod/sql/opsmon",
            SecretString=json.dumps({"username": "opsmon_editor", "password": "pw", "host": "ms-app-prod.abc.rds.amazonaws.com", "port": 1433}))
        cfg = AppConfig(profiles=[ServerProfile(name="PROD", host="", secret_id="prod/sql/opsmon", aws_region="us-east-1")],
                        last_profile="PROD")
        d = ConnectDialog(cfg, SecretProvider())
        d.show()
        pump(qapp, 0.2)
        d._test_secret()
        pump(qapp, 1.5)
        assert "OK - login 'opsmon_editor'" in d.status.text() and "ms-app-prod.abc" in d.status.text()
        monkeypatch.setattr("mon_editor.db.installed_odbc_drivers", lambda: [])
        d._connect()
        pump(qapp, 1.5)
        assert "ODBC driver" in d.status.text() and d.result_repo is None
        d.close()


def test_find_servers_adds_all_prod_servers_without_prompts(qapp, monkeypatch):
    """[1.2] Find servers (silent start-up run): new servers appear in the Server list, the user's profile stays."""
    from mon_editor.aws_secrets import DiscoveredServer as D
    seen = {}

    def fake_discover_all(sources, secrets, skip_labels=None):
        seen["sources"], seen["auto_login"] = sources, secrets.auto_sso_login
        return {"servers": [D("rds-inv-ms-mssql-prod", "ms.rds.amazonaws.com", 1433, "prod/sql/opsmon", "", "us-east-1"),
                            D("rds-ab-mssql-prod", "ab.rds.amazonaws.com", 1433, "/prod/ab", "", "us-east-1"),
                            D("rds-cs-mssql-prod", "cs.rds.amazonaws.com", 1433, "/prod/cs", "", "us-east-1")],
                "labels": {"rds-ab-mssql-prod": "AB-PROD"}, "errors": []}

    monkeypatch.setattr(appmod, "discover_all", fake_discover_all)
    w = make_window(qapp)
    pump(qapp, 1.2)                                     # let the automatic Doctor finish first
    w.find_servers(silent=True)
    pump(qapp, 0.6)
    items = [w.c_server.itemText(i) for i in range(w.c_server.count())]
    assert items == ["AB-PROD", "MS-APP-PROD", "RDS-CS-MSSQL-PROD"]
    assert seen["auto_login"] is False                  # start-up search never opens a browser
    assert "2 new" in w.status_text.text()
    w.close()


def test_v2_tabs_email_doctor_ddl_deploy_help(qapp, monkeypatch):
    """[2.0] new pages work end to end against the fake repository."""
    from mon_editor.ui import pages
    w = make_window(qapp)
    titles = [w.tabs.tabText(i).split(" (")[0] for i in range(w.tabs.count())]
    assert titles[-4:] == ["DDL changes", "Deploy SQL", "Doctor", "Help"]
    pump(qapp, 1.2)                                    # auto Doctor on connect (auto_fix)
    assert w.repo.healed and w.repo.healed[0] is True
    assert "Doctor fixed" in w.status_text.text()

    # test emails: sample alert, sent without preview, polled to SENT
    goto(w, qapp, "Emails")
    w.email_tools.k_preview.setChecked(False)
    w.email_tools.e_to.setText("me@example.com")
    w.email_tools.test("blocking")
    pump(qapp, 0.8)
    subj, to = w.repo.sent[-1]
    assert subj.startswith("[TEST] [MS-APP-PROD] CRITICAL") and to == "me@example.com"
    assert "SENT" in w.email_tools.status.text()
    w.email_tools.test("digest")
    pump(qapp, 0.8)
    assert w.repo.sent[-1][0] == "[TEST] [MS-APP-PROD] Daily report"
    shot(w, qapp, "editor_emails.png")

    goto(w, qapp, "DDL changes")
    pump(qapp, 0.5)
    assert w.p_ddl.m.rowCount() == 3 and "Extended Events" in w.p_ddl.state.text()
    w.p_ddl.t.selectRow(0)
    pump(qapp)
    assert "ALTER PROCEDURE" in w.p_ddl.detail.toPlainText()
    shot(w, qapp, "editor_ddl.png")

    goto(w, qapp, "Doctor")
    pump(qapp, 0.5)
    assert w.p_doctor.m.rowCount() >= 3
    shot(w, qapp, "editor_doctor.png")

    goto(w, qapp, "Settings")
    w.c_cat.setCurrentIndex(w.c_cat.findData("__important__"))
    pump(qapp)
    assert 0 < w.px_set.rowCount() < w.m_set.rowCount()

    goto(w, qapp, "Help")
    assert "head blocker" in w.p_help.toHtml()

    # deploy: two targets, fake connections
    goto(w, qapp, "Deploy SQL")
    w.cfg.profiles.append(ServerProfile(name="AB-PROD", host="ab", secret_id="/prod/ab"))
    w.p_deploy.fill_targets()
    w.p_deploy._check_all(True)
    from tests.test_features import Conn
    monkeypatch.setattr(pages.Connector, "connect", lambda self: Conn())
    monkeypatch.setattr(pages.QMessageBox, "question", lambda *a, **k: pages.QMessageBox.Yes)
    monkeypatch.setattr(pages.DeployPage, "_log", lambda *a, **k: None)
    w.p_deploy.editor.setPlainText("SELECT @@SERVERNAME\nGO\nPRINT 'done'")
    w.p_deploy.deploy()
    pump(qapp, 0.8)
    out = w.p_deploy.output.messages.toPlainText()
    assert "----- MS-APP-PROD -----" in out and "----- AB-PROD -----" in out and "2/2" in w.status_text.text()
    assert "(1 row affected)" in out and "Completion time:" in out
    shot(w, qapp, "editor_deploy.png")
    w.close()


def test_not_installed_server_opens_doctor(qapp):
    w = make_window(qapp)
    repo = FakeRepo()
    probe = {**repo.probe(), "installed": False, "has_release": 0, "has_setting": 0}
    w._connected(w.cfg.profiles[0], repo, {"not_installed": True, **probe})
    pump(qapp)
    assert appmod.TABS[w.tabs.currentIndex()] == "Doctor"
    assert "not installed" in w.p_doctor.banner.text() and w.p_doctor.b_install.isEnabled()
    goto(w, qapp, "Databases")
    assert "not installed" in w.status_text.text()
    w.close()


def test_reports_and_config_drift_tabs(qapp, monkeypatch):
    from mon_editor.ui import pages
    w = make_window(qapp)
    pump(qapp, 1.0)
    goto(w, qapp, "Reports")
    w.p_reports.show_report("blocking")
    pump(qapp, 0.6)
    assert "HEAD BLOCKER" in w.p_reports.view.toHtml() and "Blocking now" in w.p_reports.stamp.text()
    w.p_reports.c_auto.setCurrentIndex(1)
    assert w.p_reports.timer.isActive()
    w.p_reports.show_report("digest")
    pump(qapp, 0.6)
    assert "report" in w.p_reports.view.toHtml()
    shot(w, qapp, "editor_reports.png")
    goto(w, qapp, "Config drift")
    pump(qapp, 0.5)
    assert w.p_drift.m.rowCount() == 1 and "1 drifted" in w.p_drift.count.text()
    w.p_drift.t.selectRow(0)
    monkeypatch.setattr(pages.QMessageBox, "question", lambda *a, **k: pages.QMessageBox.Yes)
    w.p_drift.accept_selected()
    pump(qapp, 0.6)
    assert w.repo.accepted == ["FrontOffice"]
    shot(w, qapp, "editor_drift.png")
    w.p_reports.timer.stop()
    w.close()


def test_recent_window_and_current_activity_emails(qapp):
    w = make_window(qapp)
    pump(qapp, 1.0)
    goto(w, qapp, "Emails")
    t = w.email_tools
    t.k_preview.setChecked(False)
    t.e_to.setText("me@example.com")
    t.recent("window")
    pump(qapp, 0.8)
    subj = w.repo.sent[-1][0]
    assert subj.startswith("[MS-APP-PROD] Last 6 hours: 1 opened, 1 resolved") and "[TEST]" not in subj
    t.recent("now")
    pump(qapp, 0.8)
    assert "Current activity: 1 head blocker" in w.repo.sent[-1][0]
    t.recent("both")
    pump(qapp, 0.8)
    assert "current activity" in w.repo.sent[-1][0]
    w.close()


def test_diagnose_from_issues_and_fleet(qapp, monkeypatch):
    from mon_editor.ui import pages
    w = make_window(qapp)
    pump(qapp, 1.0)
    goto(w, qapp, "Issues")
    w.t_issues.selectRow(0)
    pump(qapp)
    assert "SSMS:  EXEC OPS.mon.usp_Diagnose @IssueKey = N'BLOCKING:FrontOffice:254';" in w.issue_detail.toPlainText()
    cols = [w.m_issues.headerData(i, Qt.Horizontal) for i in range(w.m_issues.columnCount())]
    assert any(str(c).startswith("Diagnose (SSMS)") for c in cols)
    w._diagnose()
    pump(qapp, 0.8)
    assert appmod.TABS[w.tabs.currentIndex()] == "Runbooks"
    assert w.repo.diagnosed[0] == "BLOCKING:FrontOffice:254"
    assert w.p_runbooks.results.count() == 2 and w.p_runbooks.fix.toPlainText() == "KILL 254;"
    html = w.p_runbooks.book.toPlainText()
    assert "EXEC OPS.mon.usp_Diagnose @IssueKey = N'BLOCKING:FrontOffice:254';" in html
    assert "How to resolve it well" in html and "sp_getapplock" in html
    assert w.p_runbooks.list.currentItem().data(Qt.UserRole) == "BLOCKING"
    shot(w, qapp, "editor_runbooks.png")
    w.p_runbooks.to_deploy()
    assert w.p_deploy.editor.toPlainText() == "KILL 254;"
    # fleet: every saved server, one fails to connect
    w.cfg.profiles.append(ServerProfile(name="AB-PROD", host="ab", secret_id="/prod/ab"))

    class R(FakeRepo):
        def __init__(self, connector):
            super().__init__()
            if connector.profile.name == "AB-PROD":
                raise RuntimeError("Login timeout expired")
    monkeypatch.setattr(pages, "MonRepository", R)
    goto(w, qapp, "Fleet")
    w.p_fleet.cb_aws.setChecked(False)
    w.p_fleet.run()
    pump(qapp, 1.0)
    rows = [w.p_fleet.m.row_dict(i) for i in range(w.p_fleet.m.rowCount())]
    assert {r["server"]: r["status"] for r in rows} == {"AB-PROD": "ERROR", "MS-APP-PROD": "CRITICAL"}
    shot(w, qapp, "editor_fleet.png")
    w.close()


def test_upgrade_button_shows_both_versions(qapp):
    from mon_editor.features import installer_version
    w = make_window(qapp)                      # fake server runs 5.9.0
    assert w.b_upgrade.isVisible() and w.b_upgrade.text() == f"Upgrade OPS.mon 5.9.0 → {installer_version()}"
    s = dict(w.summary, mon_version=installer_version())
    w._show_upgrade(s)
    assert not w.b_upgrade.isVisible()
    w._show_upgrade({"not_installed": True})
    assert w.b_upgrade.text().startswith("Install OPS.mon")
    from mon_editor.ui.pages import InstallDialog
    d = InstallDialog(w, "ENT-PROD", "5.9.0")
    assert "N'ENT-PROD';" in d.preview.toPlainText() and "upgrade available" in d.findChildren(appmod.QLabel)[0].text()
    d.close()
    w.close()
