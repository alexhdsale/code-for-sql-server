from mon_editor.links import find_link, match_profile, parse_link


class _P:
    def __init__(self, name, rds=""):
        self.name, self.rds_instance = name, rds


class _C:
    profiles = [_P("ENT-PROD"), _P("APS-PROD (aps-rds)", "aps-rds-mssql-prod")]


def test_parse_link():
    link = parse_link("monedit://diagnose?server=ENT-PROD&key=BLOCKING%7Csales&db=sales")
    assert link.server == "ENT-PROD" and link.key == "BLOCKING|sales" and link.database == "sales"
    assert parse_link("monedit://other?key=x") is None
    assert parse_link("monedit://diagnose?server=x") is None
    assert parse_link("C:/x.exe") is None


def test_find_and_match():
    link = find_link(["exe", "--x", "monedit://diagnose/?server=aps-prod&key=K"])
    assert link and link.key == "K"
    assert match_profile(_C, "ent-prod").name == "ENT-PROD"
    assert match_profile(_C, "APS-PROD").name.startswith("APS-PROD")
    assert match_profile(_C, "aps-rds-mssql-prod").name.startswith("APS-PROD")
    assert match_profile(_C, "nope") is None


def test_dialogs_maximizable(qtbot=None):
    from PySide6.QtCore import Qt
    from PySide6.QtWidgets import QApplication, QDialog
    from mon_editor.ui.pages import make_resizable
    QApplication.instance() or QApplication([])
    d = QDialog()
    make_resizable(d, 0.5)
    assert d.windowFlags() & Qt.WindowMaximizeButtonHint
    assert d.isSizeGripEnabled()


def test_fleet_aws_rows():
    from mon_editor.aws_secrets import DiscoveredServer
    from mon_editor.config import AppConfig
    from mon_editor.ui.pages import FleetPage
    cfg = AppConfig()
    cfg.aws_accounts = [{"account_id": "1", "account_name": "Stage", "profile": "Admin-1", "region": "us-east-1"}]
    res = {"servers": [DiscoveredServer("app-stg", "h", 1433, "", "Admin-1", "us-east-1", note="no match")],
           "errors": ["Admin-2 / us-east-1: AccessDenied"],
           "sources": [("Admin-1", "us-east-1"), ("Admin-2", "us-east-1"), ("Admin-3", "us-west-2")]}
    rows = FleetPage.aws_rows(res, cfg)
    st = {r[2]: r for r in rows}
    assert st["NO SECRET"][0] == "app-stg" and st["NO SECRET"][1] == "Stage"
    assert "AccessDenied" in st["AWS ERROR"][9]
    assert "Admin-3" in st["NO SQL SERVERS"][9]


def test_guides_in_sync_and_complete():
    import pathlib
    here = pathlib.Path(__file__).resolve().parents[1]
    a = (here / "mon_editor" / "runbook_guides.py").read_text(encoding="utf-8")
    b = (here.parents[1] / "build" / "runbook_guides.py").read_text(encoding="utf-8")
    assert a == b, "copy build/runbook_guides.py to mon_editor/runbook_guides.py"
    from mon_editor.runbook_guides import GUIDES
    for code in ("BLOCKING", "RDS_TASKS", "ERRORLOG", "JOB_LONG", "LOG", "AGENT_FAIL", "TEMPDB"):
        assert "BEST FIX" in GUIDES[code]


def test_diagnose_command_quotes():
    from mon_editor.db import diagnose_command
    assert diagnose_command("ERRLOG:it's") == "EXEC OPS.mon.usp_Diagnose @IssueKey = N'ERRLOG:it''s';"
