"""[2.7] Connect with AWS: sign in -> accounts -> find servers -> connection string / connect."""
import os

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

from PySide6.QtCore import Qt  # noqa: E402
from PySide6.QtGui import QGuiApplication  # noqa: E402

from mon_editor.aws_accounts import AwsAccount  # noqa: E402
from mon_editor.aws_secrets import DiscoveredServer, SqlCredentials  # noqa: E402
from mon_editor.ui import aws_connect  # noqa: E402
from tests.test_gui import make_window, pump, qapp, shot  # noqa: E402,F401


def test_connection_string_formats_and_mask():
    odbc = aws_connect.connection_string("ODBC", "h.rds.amazonaws.com", 1433, "OPS", "opsmon", "p;w}d", "ODBC Driver 18 for SQL Server")
    assert odbc.startswith("DRIVER={ODBC Driver 18 for SQL Server};SERVER=tcp:h.rds.amazonaws.com,1433;")
    assert "PWD={p;w}}d}" in odbc and "p;w}d" not in aws_connect.masked(odbc, "p;w}d")
    ado = aws_connect.connection_string("ADO.NET / SSMS", "h", 1433, "OPS", "u", "a'b", "")
    assert "Password='a''b'" in ado and "TrustServerCertificate=True" in ado
    assert aws_connect.connection_string("sqlcmd", "h", 1433, "OPS", "u", "x", "") == 'sqlcmd -S tcp:h,1433 -d OPS -U u -P "x" -N -C'


def test_ensure_sso_profile(tmp_path):
    p = tmp_path / "config"
    name = aws_connect.ensure_sso_profile("https://corp.awsapps.com/start", "us-east-1", p)
    txt = p.read_text()
    assert name == "mon-sso" and "[sso-session mon-team]" in txt and "[profile mon-sso]" in txt
    assert aws_connect.ensure_sso_profile("https://corp.awsapps.com/start", "us-east-1", p) == "mon-sso"
    assert p.read_text().count("[sso-session") == 1


def test_dialog_flow(qapp, monkeypatch):
    w = make_window(qapp)
    w.cfg.aws_accounts = []
    monkeypatch.setattr(aws_connect, "sso_profiles", lambda: ["AdministratorAccess-111"])
    monkeypatch.setattr("mon_editor.aws_accounts.sync_accounts", lambda base, login_fn=None: [
        AwsAccount("111", "Production", ["Admin"], "Admin", "Admin-111"),
        AwsAccount("222", "Stage", ["Admin"], "Admin", "Admin-222")])
    stg = DiscoveredServer("ms-app-stg", "stg.x.rds.amazonaws.com", 1433, "stg/sql/opsmon", "Admin-222", "us-east-1")
    monkeypatch.setattr("mon_editor.discovery.discover_all",
                        lambda srcs, secrets: {"servers": [stg], "labels": {"ms-app-stg": "MS-APP-STG"}, "errors": []})
    monkeypatch.setattr(w.secrets, "get", lambda sid, region, profile="", force=False:
                        SqlCredentials("opsmon", "S3cret!", "stg.x.rds.amazonaws.com", 1433))
    connected = []
    monkeypatch.setattr(w, "connect_server", lambda: connected.append(w.c_server.currentData()))
    dlg = aws_connect.AwsConnectDialog(w)
    dlg.show()
    dlg.sign_in()
    pump(qapp, 0.6)
    assert dlg.accounts.count() == 2
    assert {a["account_name"] for a in w.cfg.aws_accounts} == {"Production", "Stage"}
    dlg.accounts.item(0).setCheckState(Qt.Unchecked)
    dlg.find()
    pump(qapp, 0.6)
    assert dlg.table.rowCount() == 1 and dlg.table.item(0, 0).text() == "MS-APP-STG"
    dlg.table.selectRow(0)
    pump(qapp, 0.6)
    shown = dlg.cs.toPlainText()
    assert "stg.x.rds.amazonaws.com,1433" in shown and "S3cret!" not in shown and "********" in shown
    dlg.copy(False)
    assert "S3cret!" not in QGuiApplication.clipboard().text()
    shot(dlg, qapp, "editor_aws_connect.png")
    dlg.connect_now()
    pump(qapp, 0.4)
    p = w.cfg.profile("MS-APP-STG")
    assert p and p.secret_id == "stg/sql/opsmon" and p.aws_profile == "Admin-222" and p.environment == "Stage"
    assert connected == ["MS-APP-STG"]
    assert w.b_version.text().startswith("MON Editor ")
    w.close()


def test_first_start_runs_by_itself(qapp, monkeypatch):
    w = make_window(qapp)
    w.cfg.aws_accounts = []
    monkeypatch.setattr(aws_connect, "sso_profiles", lambda: ["DBA-Access-111"])
    monkeypatch.setattr("mon_editor.aws_accounts.sync_accounts", lambda base, login_fn=None: [
        AwsAccount("111", "Production", ["DBA-Access"], "DBA-Access", "DBA-Access-111")])
    found = []
    monkeypatch.setattr("mon_editor.discovery.discover_all",
                        lambda srcs, secrets: found.append(srcs) or {"servers": [], "labels": {}, "errors": []})
    dlg = aws_connect.AwsConnectDialog(w, auto=True)
    dlg.show()
    pump(qapp, 1.5)
    assert found == [[("DBA-Access-111", "us-east-1")]]          # signed in and searched without a click
    dlg.close()
    w.close()
