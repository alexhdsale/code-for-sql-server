"""[2.0] Script runner, installer bundling, recipients, test emails, help."""
from mon_editor import features as F
from mon_editor.db import ResultSet
from mon_editor.help import build_help_html


def test_split_batches_like_ssms():
    script = ("SELECT 1;\nGO\n/* a comment\nGO\nstill comment */\nSELECT 'it''s\nGO\nin a string';\ngo 3\n"
              "-- GO in a line comment\nPRINT 'x'\n  GO  -- trailing\n\nGO\n")
    b = F.split_batches(script)
    assert [x[1] for x in b] == [1, 3, 1]
    assert b[0][0] == "SELECT 1;" and "still comment" in b[1][0] and "in a string" in b[1][0]
    assert b[2][0].strip().endswith("PRINT 'x'") and b[1][2] == 3


class Cur:
    def __init__(self, log, fail_on):
        self.log, self.fail_on, self.description, self.messages = log, fail_on, None, []

    def execute(self, sql):
        self.log.append(sql)
        self.messages = [("[01000] (0)", f"[Microsoft][ODBC Driver 18 for SQL Server][SQL Server]ran {len(self.log)}")]
        if self.fail_on and self.fail_on in sql:
            raise RuntimeError("[42000] [Microsoft][ODBC Driver 18 for SQL Server][SQL Server]Invalid column name 'x'. (207)")
        if "SELECT" in sql:
            self.description = [("n",)]

    def fetchall(self):
        return [(1,)]

    def nextset(self):
        self.description = None
        return False

    def close(self):
        pass


class Conn:
    def __init__(self, fail_on=None):
        self.log, self.fail_on, self.timeout = [], fail_on, 0

    def cursor(self):
        return Cur(self.log, self.fail_on)

    def close(self):
        pass


def test_run_script_messages_errors_and_stop():
    c = Conn(fail_on="BAD")
    r = F.run_script(c, "PRINT 1\nGO\nBAD\nGO\nSELECT 1\nGO", target="AB-PROD", stop_on_error=False)
    assert len(r.batches) == 3 and len(r.errors) == 1 and not r.ok
    assert r.batches[0].messages == ["ran 1"] and "Invalid column name" in r.errors[0].error
    assert r.last_sets()[0].rows == [[1]] and "AB-PROD" in r.text()
    c2 = Conn(fail_on="BAD")
    r2 = F.run_script(c2, "PRINT 1\nGO\nBAD\nGO\nSELECT 1\nGO", stop_on_error=True)
    assert len(r2.batches) == 2


def test_bundled_installer_label_and_version():
    text = F.installer_text()
    v = F.installer_version(text)
    assert F.ver_tuple(v) >= (5, 12, 0)
    out = F.set_new_server_label(text, "ENT-PROD")
    assert "DECLARE @NewServerLabel nvarchar(128) = N'ENT-PROD';" in out
    assert F.set_new_server_label("DECLARE @NewServerLabel nvarchar(128) = N'';", "O'Brien") == \
        "DECLARE @NewServerLabel nvarchar(128) = N'O''Brien';"


def test_recipients():
    items = F.parse_recipients("a@x.com; b@y.org,\nA@x.com  bad-address")
    assert items == ["a@x.com", "b@y.org", "bad-address"]
    assert F.invalid_recipients(items) == ["bad-address"]
    assert F.join_recipients(["a@x.com", "b@y.org"]) == "a@x.com;b@y.org"


def test_emails():
    for k in F.EMAIL_KINDS:
        if k.sample:
            subj, body = F.sample_email(k.sample, "AB-PROD")
            assert subj.startswith("[AB-PROD]") and "<html" in body
    rs = [ResultSet(["subject", "html_body", "body_kb"], [["S", "<b>x</b>", 1]])]
    assert F.preview_from_sets(rs) == ("S", "<b>x</b>")
    none = [ResultSet(["preview"], [["(no pending alert changes)"]])]
    assert F.preview_from_sets(none) is None and "no pending" in F.preview_note(none)


def test_help_has_every_check_and_live_settings():
    cat = ResultSet(["check_code", "scope", "display_name", "description", "threshold_info"],
                    [["BLOCKING", "DATABASE", "Blocking", "Blocking episode", "blocking_alert_minutes"]])
    sets = ResultSet(["setting_name", "setting_value", "category", "description"], [["blocking_alert_minutes", "10", "blocking", "x"]])
    h = build_help_html(cat, sets, "AB-PROD", "5.12.0")
    assert "head blocker" in h and "blocking_alert_minutes" in h and "IOLAT" in h and "AB-PROD" in h


def test_reports_build_from_fake_repo():
    from mon_editor.reports import REPORTS, build_report
    from tests.fake_repo import FakeRepo
    r = FakeRepo()
    for d in REPORTS:
        title, body = build_report(r, d.key, "MS-APP-PROD")
        assert title and "<" in body, d.key
    _, blk = build_report(r, "blocking", "MS-APP-PROD")
    assert "HEAD BLOCKER" in blk and "Head blockers" in blk
    _, dr = build_report(r, "drift", "MS-APP-PROD")
    assert "SIMPLE" in dr and "Properties drifted" in dr
