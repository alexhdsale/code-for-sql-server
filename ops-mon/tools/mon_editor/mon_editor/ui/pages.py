"""[2.0] New MON Editor pages and dialogs: test emails, recipients, Database Mail setup, Doctor (self-fix),
install / upgrade, Deploy SQL, DDL changes, Help, Secret.

Every SQL / AWS call runs in a background task (run_task) so the window never freezes.
"""
from __future__ import annotations

import datetime as dt
from pathlib import Path

from PySide6.QtCore import Qt, QTimer
from PySide6.QtGui import QFont, QGuiApplication
from PySide6.QtWidgets import (QCheckBox, QComboBox, QDialog, QDialogButtonBox, QFileDialog, QFormLayout, QFrame,
                               QGridLayout, QHBoxLayout, QInputDialog, QLabel, QLineEdit, QListWidget, QListWidgetItem,
                               QMessageBox, QPlainTextEdit, QPushButton, QSpinBox, QSplitter, QTextBrowser, QVBoxLayout,
                               QWidget)

from .. import APP_NAME
from ..config import AUTH_SECRET, ServerProfile
from ..db import Connector, MonRepository, ResultSet, to_text
from ..features import (EMAIL_KIND, EMAIL_KINDS, RECIPIENT_SETTINGS, installer_text, installer_version,
                        invalid_recipients, join_recipients, parse_recipients, preview_from_sets, preview_note,
                        run_script, sample_email, set_new_server_label, ver_tuple)
from ..help import build_help_html
from .models import FilterProxy, ResultModel, run_task


def mono() -> QFont:
    f = QFont("Consolas")
    f.setStyleHint(QFont.Monospace)
    f.setPointSize(10)
    return f


def _table(model):
    from .app import make_table          # local import: app imports this module
    px = FilterProxy()
    px.setSourceModel(model)
    t = make_table(read_only=True)
    t.setModel(px)
    return t, px


def _fit(t, w=420):
    from .app import fit_columns
    fit_columns(t, w)


# ==============================================================================================
#  Emails: test buttons, preview, recipients, Database Mail setup
# ==============================================================================================
class PreviewDialog(QDialog):
    def __init__(self, subject: str, html_body: str, to: str, parent=None, can_send: bool = True):
        super().__init__(parent)
        self.setWindowTitle("MON - email preview")
        self.resize(980, 760)
        v = QVBoxLayout(self)
        f = QFormLayout()
        self.e_to = QLineEdit(to)
        self.e_to.setPlaceholderText("someone@company.com; other@company.com")
        f.addRow("To", self.e_to)
        self.e_subj = QLineEdit(subject)
        f.addRow("Subject", self.e_subj)
        v.addLayout(f)
        self.view = QTextBrowser()
        self.view.setOpenExternalLinks(True)
        self.view.setHtml(html_body)
        v.addWidget(self.view, 1)
        bb = QDialogButtonBox(QDialogButtonBox.Cancel)
        if can_send:
            b = bb.addButton("Send test", QDialogButtonBox.AcceptRole)
            b.setObjectName("Primary")
        v.addWidget(bb)
        bb.accepted.connect(self.accept)
        bb.rejected.connect(self.reject)


class RecipientsDialog(QDialog):
    def __init__(self, values: dict[str, str], parent=None):
        super().__init__(parent)
        self.setWindowTitle("MON - email recipients")
        self.resize(760, 520)
        self.edits: dict[str, QPlainTextEdit] = {}
        v = QVBoxLayout(self)
        hint = QLabel("One address per line (or separated by ;). Empty Summary / tempdb lists use the Daily report list. "
                      "Saved to mon.Setting at once and audited in the Change log.")
        hint.setWordWrap(True)
        hint.setObjectName("Muted")
        v.addWidget(hint)
        g = QGridLayout()
        for i, (name, label, tip) in enumerate(RECIPIENT_SETTINGS):
            if name not in values:
                continue
            lab = QLabel(f"<b>{label}</b><br><span style='color:gray'>{tip}</span>")
            lab.setWordWrap(True)
            e = QPlainTextEdit("\n".join(parse_recipients(values.get(name))))
            e.setFixedHeight(80)
            g.addWidget(lab, i, 0)
            g.addWidget(e, i, 1)
            self.edits[name] = e
        g.setColumnStretch(1, 1)
        v.addLayout(g)
        v.addStretch(1)
        bb = QDialogButtonBox(QDialogButtonBox.Save | QDialogButtonBox.Cancel)
        bb.accepted.connect(self._ok)
        bb.rejected.connect(self.reject)
        v.addWidget(bb)
        self.result_values: dict[str, str] = {}

    def _ok(self) -> None:
        out, bad = {}, []
        for name, e in self.edits.items():
            items = parse_recipients(e.toPlainText())
            bad += invalid_recipients(items)
            out[name] = join_recipients(items)
        if bad:
            QMessageBox.warning(self, APP_NAME, "Not valid email addresses:\n  " + "\n  ".join(bad))
            return
        if not out.get("alert_recipients") or not out.get("report_recipients"):
            QMessageBox.warning(self, APP_NAME, "Alerts and Daily report need at least one address.")
            return
        self.result_values = out
        self.accept()


class MailSetupDialog(QDialog):
    """Create the Database Mail account + profile OPS.mon uses (new server), or pick an existing profile."""

    def __init__(self, win, parent=None):
        super().__init__(parent or win)
        self.win = win
        self.setWindowTitle("MON - Database Mail setup")
        self.resize(900, 640)
        v = QVBoxLayout(self)
        self.info = QLabel("Reading Database Mail ...")
        self.info.setWordWrap(True)
        v.addWidget(self.info)
        self.m_prof = ResultModel(win.p)
        self.t_prof, self.px_prof = _table(self.m_prof)
        self.t_prof.setMaximumHeight(170)
        v.addWidget(self.t_prof)
        row = QHBoxLayout()
        self.b_use = QPushButton("Use selected profile for OPS.mon")
        self.b_use.clicked.connect(self._use_selected)
        row.addWidget(self.b_use)
        row.addStretch(1)
        row.addWidget(QLabel("Copy SMTP settings from"))
        self.c_copy = QComboBox()
        self.c_copy.addItem("(choose a server)", "")
        for p in win.cfg.profiles:
            if not win.profile or p.name != win.profile.name:
                self.c_copy.addItem(p.name, p.name)
        row.addWidget(self.c_copy)
        b_copy = QPushButton("Copy")
        b_copy.clicked.connect(self._copy_from)
        row.addWidget(b_copy)
        v.addLayout(row)

        box = QFrame()
        box.setObjectName("Card")
        f = QFormLayout(box)
        self.e_profile = QLineEdit("Notifications")
        self.e_email = QLineEdit()
        self.e_display = QLineEdit(str(win.summary.get("server_label") or (win.profile.name if win.profile else "")))
        self.e_reply = QLineEdit()
        self.e_server = QLineEdit()
        self.e_server.setPlaceholderText("email-smtp.us-east-1.amazonaws.com")
        self.s_port = QSpinBox()
        self.s_port.setRange(1, 65535)
        self.s_port.setValue(587)
        self.k_ssl = QCheckBox("SSL / TLS")
        self.k_ssl.setChecked(True)
        self.e_user = QLineEdit()
        self.e_pwd = QLineEdit()
        self.e_pwd.setEchoMode(QLineEdit.Password)
        self.e_pwd.setPlaceholderText("SMTP password - stored by Database Mail only, never by MON Editor")
        for lab, w in (("Profile name", self.e_profile), ("From address", self.e_email), ("Display name", self.e_display),
                       ("Reply-to", self.e_reply), ("SMTP server", self.e_server), ("Port", self.s_port), ("", self.k_ssl),
                       ("SMTP user", self.e_user), ("SMTP password", self.e_pwd)):
            f.addRow(lab, w)
        v.addWidget(box)
        bb = QDialogButtonBox(QDialogButtonBox.Close)
        b_create = bb.addButton("Create profile + set it for OPS.mon", QDialogButtonBox.ActionRole)
        b_create.setObjectName("Primary")
        b_create.clicked.connect(self._create)
        bb.rejected.connect(self.reject)
        v.addWidget(bb)
        self._load()

    def _load(self) -> None:
        repo = self.win.repo

        def work():
            return repo.mail_profiles(), repo.mail_xps(), self.win._setting_effective("mail_profile")

        def done(res):
            rs, xps, cur = res
            self.m_prof.load(rs)
            _fit(self.t_prof, 260)
            msg = [f"OPS.mon uses profile <b>{cur or '(not set)'}</b>."]
            names = {str(r[0]) for r in rs.rows} if rs.rows else set()
            if cur and cur not in names:
                msg.append("<span style='color:#dc2626'>That profile does not exist on this server.</span> "
                           "Pick an existing one below, or create it.")
            if xps == 0:
                msg.append("<span style='color:#dc2626'>Database Mail XPs is OFF.</span> On RDS set "
                           "<i>database mail xps = 1</i> in the instance's parameter group first (no reboot needed).")
            self.info.setText(" ".join(msg))

        self.win._tasks.append(run_task(work, done, lambda e: self.info.setText("Could not read Database Mail: " + e)))

    def _use_selected(self) -> None:
        rows = self.t_prof.selectionModel().selectedRows()
        if not rows:
            QMessageBox.information(self, APP_NAME, "Select a profile in the list.")
            return
        name = str(self.m_prof.row_dict(self.px_prof.mapToSource(rows[0]).row()).get("profile_name") or "")
        if not name:
            return
        repo = self.win.repo
        self.win._tasks.append(run_task(lambda: repo.set_settings({"mail_profile": name}),
                                        lambda _: (self.win.set_status(f"mail_profile = {name}"), self._load()),
                                        lambda e: QMessageBox.warning(self, APP_NAME, e)))

    def _copy_from(self) -> None:
        name = self.c_copy.currentData()
        prof = self.win.cfg.profile(name) if name else None
        if not prof:
            return
        secrets = self.win.secrets

        def work():
            r = MonRepository(Connector(prof, secrets, login_timeout=15))
            try:
                return r.mail_profiles()
            finally:
                r.close()

        def done(rs):
            rows = [r for r in rs.dicts() if r.get("servername")]
            if not rows:
                QMessageBox.information(self, APP_NAME, f"{name} has no SMTP account to copy.")
                return
            r = rows[0]
            self.e_profile.setText(str(r.get("profile_name") or "Notifications"))
            self.e_email.setText(str(r.get("email_address") or ""))
            self.e_reply.setText(str(r.get("replyto_address") or ""))
            self.e_server.setText(str(r.get("servername") or ""))
            self.s_port.setValue(int(r.get("port") or 587))
            self.k_ssl.setChecked(bool(r.get("enable_ssl")))
            self.e_user.setText(str(r.get("username") or ""))
            self.e_pwd.setFocus()
            self.win.set_status(f"SMTP settings copied from {name}. Type the SMTP password (Database Mail never reveals it).")

        self.win._tasks.append(run_task(work, done, lambda e: QMessageBox.warning(self, APP_NAME, e)))

    def _create(self) -> None:
        need = [(self.e_profile, "profile name"), (self.e_email, "from address"), (self.e_server, "SMTP server")]
        miss = [n for w, n in need if not w.text().strip()]
        if miss:
            QMessageBox.information(self, APP_NAME, "Fill in: " + ", ".join(miss))
            return
        if invalid_recipients([self.e_email.text().strip()]):
            QMessageBox.information(self, APP_NAME, "The from address is not a valid email address.")
            return
        repo = self.win.repo
        args = (self.e_profile.text().strip(), self.e_email.text().strip(), self.e_display.text().strip(),
                self.e_reply.text().strip(), self.e_server.text().strip(), self.s_port.value(), self.k_ssl.isChecked(),
                self.e_user.text().strip(), self.e_pwd.text())

        def done(_):
            self.e_pwd.clear()
            self.win.set_status(f"Database Mail profile {args[0]} ready and set for OPS.mon. Send a delivery test next.")
            QMessageBox.information(self, APP_NAME, f"Profile {args[0]} is ready.\n\nNext: Emails > Delivery test, then "
                                    "Doctor > re-run the installer if the last install failed on the mail profile.")
            self._load()

        self.win._tasks.append(run_task(lambda: repo.create_mail_profile(*args), done,
                                        lambda e: QMessageBox.warning(self, "MON - Database Mail", e)))


class EmailTools(QFrame):
    """Row of 'test email' buttons above the Emails statistics."""

    def __init__(self, win):
        super().__init__()
        self.win = win
        self.setObjectName("Card")
        v = QVBoxLayout(self)
        v.setContentsMargins(10, 8, 10, 8)
        top = QHBoxLayout()
        t = QLabel("Test emails")
        t.setObjectName("H2")
        top.addWidget(t)
        top.addSpacing(12)
        top.addWidget(QLabel("To"))
        self.e_to = QLineEdit()
        self.e_to.setPlaceholderText("your address (empty = the list the real mail goes to)")
        self.e_to.setMinimumWidth(300)
        top.addWidget(self.e_to, 1)
        self.k_preview = QCheckBox("Preview first")
        self.k_preview.setChecked(True)
        top.addWidget(self.k_preview)
        b_rec = QPushButton("Recipients...")
        b_rec.setToolTip("Who gets alerts, daily report, summary and tempdb mails")
        b_rec.clicked.connect(self.edit_recipients)
        top.addWidget(b_rec)
        b_mail = QPushButton("Mail setup...")
        b_mail.setToolTip("Database Mail profile: pick an existing one or create it (copy SMTP settings from another server)")
        b_mail.clicked.connect(lambda: MailSetupDialog(win).exec())
        top.addWidget(b_mail)
        v.addLayout(top)
        grid = QGridLayout()
        grid.setSpacing(6)
        self.buttons = {}
        for i, k in enumerate(EMAIL_KINDS):
            b = QPushButton(k.label)
            b.setToolTip(k.tip)
            b.clicked.connect(lambda _=False, key=k.key: self.test(key))
            grid.addWidget(b, i // 6, i % 6)
            self.buttons[k.key] = b
        v.addLayout(grid)
        # [2.3] reports of a recent time window / right now (not "since the last daily report")
        now_row = QHBoxLayout()
        t2 = QLabel("Recent / now")
        t2.setObjectName("H2")
        now_row.addWidget(t2)
        now_row.addSpacing(8)
        now_row.addWidget(QLabel("Window"))
        self.c_hours = QComboBox()
        for h in (1, 3, 6, 12, 24):
            self.c_hours.addItem(f"last {h} h", h)
        self.c_hours.setCurrentIndex(2)
        now_row.addWidget(self.c_hours)
        for key, text, tip in (("window", "What happened in the window", "Issue changes, blocking, job failures, deadlocks, error log, "
                                "CPU, failed logins and DDL changes of the chosen hours only."),
                               ("now", "Current activity", "Blocking chains, running requests, open transactions, tempdb, "
                                "waits and CPU right now (live DMVs)."),
                               ("both", "Window + current activity", "Both in one mail.")):
            b = QPushButton(text)
            b.setToolTip(tip)
            b.clicked.connect(lambda _=False, k=key: self.recent(k))
            now_row.addWidget(b)
        now_row.addStretch(1)
        v.addLayout(now_row)
        self.status = QLabel("")
        self.status.setObjectName("Muted")
        self.status.setWordWrap(True)
        v.addWidget(self.status)

    def recent(self, key: str) -> None:
        from ..reports import build_report
        if self.win.repo is None:
            QMessageBox.information(self, APP_NAME, "Connect to a server first.")
            return
        repo, label, hours = self.win.repo, self._label(), self.c_hours.currentData()
        self.status.setText("Building ...")

        def done(res):
            subject, body = res
            to = self.e_to.text().strip() or str(self.win._setting_effective("report_recipients") or "")
            if self.k_preview.isChecked():
                dlg = PreviewDialog(subject, body, to, self)
                if dlg.exec() != QDialog.Accepted:
                    self.status.setText("Not sent.")
                    return
                to, subject = dlg.e_to.text(), dlg.e_subj.text()
            self.send(subject, body, to, test=False)

        self.win._tasks.append(run_task(lambda: build_report(repo, key, label, hours), done,
                                        lambda e: (self.status.setText("Failed: " + e.splitlines()[0]),
                                                   QMessageBox.warning(self, "MON - report", e))))

    # -- helpers --------------------------------------------------------------------------------
    def _label(self) -> str:
        return str(self.win.summary.get("server_label") or (self.win.profile.name if self.win.profile else "SERVER"))

    def _default_to(self, kind) -> str:
        typed = self.e_to.text().strip()
        if typed:
            return typed
        val = self.win._setting_effective(kind.recipients_setting) or ""
        if not str(val).strip():
            val = self.win._setting_effective("report_recipients") or ""
        return str(val)

    def test(self, key: str) -> None:
        if self.win.repo is None:
            QMessageBox.information(self, APP_NAME, "Connect to a server first.")
            return
        kind = EMAIL_KIND[key]
        repo, label = self.win.repo, self._label()
        self.status.setText(f"Rendering '{kind.label}' ...")

        def work():
            if kind.preview_sql:
                sets = repo.email_preview(kind.preview_sql)
                got = preview_from_sets(sets)
                if got is None:
                    return None, preview_note(sets) or "Nothing to send right now."
                return got, ""
            return sample_email(kind.sample, label), ""

        def done(res):
            got, note = res
            if got is None:
                self.status.setText(f"{kind.label}: {note}")
                QMessageBox.information(self, APP_NAME, f"{kind.label}: {note}\n\nUse a 'Sample' button to test the alert format.")
                return
            subject, body = got
            to = self._default_to(kind)
            if self.k_preview.isChecked():
                dlg = PreviewDialog(subject, body, to, self)
                if dlg.exec() != QDialog.Accepted:
                    self.status.setText("Not sent.")
                    return
                to, subject = dlg.e_to.text(), dlg.e_subj.text()
            self.send(subject, body, to)

        self.win._tasks.append(run_task(work, done, lambda e: (self.status.setText("Failed: " + e.splitlines()[0]),
                                                                QMessageBox.warning(self, "MON - test email", e))))

    def send(self, subject: str, body: str, to: str, test: bool = True) -> None:
        items = parse_recipients(to)
        bad = invalid_recipients(items)
        if not items or bad:
            QMessageBox.warning(self, APP_NAME, "Recipients are missing or not valid: " + ", ".join(bad or ["(empty)"]))
            return
        if test and not subject.startswith("[TEST]"):
            subject = "[TEST] " + subject
        repo = self.win.repo
        self.status.setText(f"Sending to {', '.join(items)} ...")

        def done(r):
            mid = r.get("mailitem_id")
            self.status.setText(f"Queued as mail item {mid} (profile {r.get('profile_name')}). Waiting for Database Mail ...")
            self._poll(mid, 0)

        self.win._tasks.append(run_task(lambda: repo.send_mail(subject, body, join_recipients(items)), done,
                                        lambda e: (self.status.setText("Send failed."),
                                                   QMessageBox.warning(self, "MON - send failed",
                                                                       e + "\n\nTip: Emails > Mail setup checks the Database Mail profile."))))

    def _poll(self, mid, n: int) -> None:
        if mid is None or self.win.repo is None:
            return
        repo = self.win.repo

        def done(r):
            st = str(r.get("sent_status") or "unsent")
            if st == "sent":
                self.status.setText(f"Mail item {mid}: SENT at {to_text(r.get('sent_date'))} to {r.get('recipients')}.")
            elif st == "failed":
                self.status.setText(f"Mail item {mid}: FAILED - {r.get('last_log') or 'see msdb.dbo.sysmail_event_log'}")
            elif n < 12:
                QTimer.singleShot(2500, lambda: self._poll(mid, n + 1))
            else:
                self.status.setText(f"Mail item {mid}: still {st} after 30 s - Database Mail may be stopped (Doctor > Fix).")

        self.win._tasks.append(run_task(lambda: repo.mail_item(mid), done, lambda e: None))

    def edit_recipients(self) -> None:
        if self.win.repo is None:
            return
        values = {n: str(self.win._setting_effective(n) or "") for n, _, _ in RECIPIENT_SETTINGS
                  if self.win._setting_effective(n) is not None}
        dlg = RecipientsDialog(values, self)
        if dlg.exec() != QDialog.Accepted:
            return
        changed = {k: v for k, v in dlg.result_values.items() if v != values.get(k)}
        if not changed:
            return
        repo = self.win.repo

        def done(n):
            self.win.set_status(f"Recipients saved ({n} setting(s)).")
            self.win._load_editable()

        self.win._tasks.append(run_task(lambda: repo.set_settings(changed), done,
                                        lambda e: QMessageBox.warning(self, APP_NAME, e)))


# ==============================================================================================
#  Install / upgrade OPS.mon from the exe
# ==============================================================================================
class InstallDialog(QDialog):
    def __init__(self, win, label: str, installed: str = "", parent=None):
        super().__init__(parent or win)
        self.win = win
        self.setWindowTitle("MON - install / upgrade OPS.mon")
        self.resize(980, 700)
        v = QVBoxLayout(self)
        try:
            self.script = installer_text()
        except FileNotFoundError as exc:
            self.script = ""
            v.addWidget(QLabel(str(exc)))
        bundled = installer_version(self.script) if self.script else "?"
        head = QLabel(f"Installer in this MON Editor: <b>OPS.mon {bundled}</b>. On this server: "
                      f"<b>{installed or 'not installed'}</b>. The script is re-runnable: an existing server label, mail "
                      "profile, recipients and every check / setting you changed are kept.")
        head.setWordWrap(True)
        v.addWidget(head)
        f = QFormLayout()
        self.e_label = QLineEdit(label)
        self.e_label.setPlaceholderText("e.g. ENT-PROD - used in every mail subject")
        f.addRow("Server label (new server only)", self.e_label)
        v.addLayout(f)
        self.out = QPlainTextEdit()
        self.out.setReadOnly(True)
        self.out.setFont(mono())
        v.addWidget(self.out, 1)
        bb = QDialogButtonBox(QDialogButtonBox.Close)
        self.b_run = bb.addButton("Install / upgrade now", QDialogButtonBox.ActionRole)
        self.b_run.setObjectName("Primary")
        self.b_run.setEnabled(bool(self.script))
        self.b_run.clicked.connect(self.run)
        bb.rejected.connect(self.reject)
        v.addWidget(bb)
        self.succeeded = False

    def run(self) -> None:
        label = self.e_label.text().strip()
        if not label:
            QMessageBox.information(self, APP_NAME, "Enter the server label (it is only used when the server has none yet).")
            return
        script = set_new_server_label(self.script, label)
        prof = ServerProfile(**vars(self.win.profile))
        prof.database = "master"            # the installer creates OPS when it is missing
        secrets, name = self.win.secrets, prof.name
        self.b_run.setEnabled(False)
        self.out.setPlainText(f"Installing on {name} ... (1-3 minutes; the engine pauses until the self-test passes)\n")
        self.win._busy(True, f"Installing OPS.mon on {name} ...")

        def work():
            conn = Connector(prof, secrets).connect()
            try:
                return run_script(conn, script, target=name, stop_on_error=False)
            finally:
                conn.close()

        def done(res):
            self.win._busy(False)
            self.b_run.setEnabled(True)
            self.out.setPlainText(res.text())
            self.out.verticalScrollBar().setValue(self.out.verticalScrollBar().maximum())
            failed = any("FAILED the self-test" in (b.error or "") for b in res.batches)
            self.succeeded = not res.connect_error and not failed and not res.errors
            if failed:
                QMessageBox.warning(self, APP_NAME, "The install finished but its self-test failed - see the ERROR lines.\n\n"
                                    "Most common on a new server: the Database Mail profile. Emails > Mail setup, then run again.")
            elif res.errors:
                QMessageBox.warning(self, APP_NAME, f"{len(res.errors)} batch(es) reported errors - see the output.")
            else:
                self.win.set_status(f"OPS.mon installed on {name}. Reconnecting ...")

        def fail(e):
            self.win._busy(False)
            self.b_run.setEnabled(True)
            self.out.appendPlainText("\nFAILED: " + e)

        self.win._tasks.append(run_task(work, done, fail))


# ==============================================================================================
#  Doctor: diagnose + fix (also automatic on connect)
# ==============================================================================================
class DoctorPage(QWidget):
    def __init__(self, win):
        super().__init__()
        self.win = win
        v = QVBoxLayout(self)
        v.setContentsMargins(6, 6, 6, 6)
        self.banner = QLabel("")
        self.banner.setObjectName("Banner")
        self.banner.setWordWrap(True)
        self.banner.hide()
        v.addWidget(self.banner)
        row = QHBoxLayout()
        self.b_check = QPushButton("Check again")
        self.b_check.clicked.connect(lambda: self.run(fix=False))
        self.b_fix = QPushButton("Fix all")
        self.b_fix.setObjectName("Primary")
        self.b_fix.setToolTip("Enable disabled MON jobs, start a stopped engine, restart DDL capture and Database Mail")
        self.b_fix.clicked.connect(lambda: self.run(fix=True))
        self.b_install = QPushButton("Install / upgrade OPS.mon ...")
        self.b_install.clicked.connect(self.install)
        self.b_resume = QPushButton("Resume engine")
        self.b_resume.setToolTip("engine_enabled = 1 and start MON - Engine (use after the cause of a pause is fixed)")
        self.b_resume.clicked.connect(self.resume)
        self.b_mail = QPushButton("Mail setup ...")
        self.b_mail.clicked.connect(lambda: MailSetupDialog(self.win).exec())
        self.b_test = QPushButton("Run self-test")
        self.b_test.clicked.connect(self.self_test)
        self.k_auto = QCheckBox("Fix automatically on connect")
        self.k_auto.setChecked(bool(getattr(win.cfg, "auto_fix", True)))
        self.k_auto.toggled.connect(self._auto_toggled)
        for b in (self.b_check, self.b_fix, self.b_install, self.b_resume, self.b_mail, self.b_test):
            row.addWidget(b)
        row.addStretch(1)
        row.addWidget(self.k_auto)
        v.addLayout(row)
        self.m = ResultModel(win.p, {"check_name": "Check", "status": "Status", "detail": "Detail", "hint": "What to do"})
        self.t, self.px = _table(self.m)
        self.m_log = ResultModel(win.p)
        self.t_log, _ = _table(self.m_log)
        lw = QWidget()
        lv = QVBoxLayout(lw)
        lv.setContentsMargins(0, 0, 0, 0)
        lt = QLabel("Repairs done automatically (mon.SelfHealLog) / self-test")
        lt.setObjectName("Section")
        lv.addWidget(lt)
        lv.addWidget(self.t_log)
        s = QSplitter(Qt.Vertical)
        s.addWidget(self.t)
        s.addWidget(lw)
        s.setSizes([420, 260])
        v.addWidget(s, 1)
        self.probe: dict = {}

    def _auto_toggled(self, on: bool) -> None:
        self.win.cfg.auto_fix = on
        self.win.save_config()

    def show_not_installed(self, probe: dict) -> None:
        self.probe = probe
        where = "the OPS database does not exist" if not probe.get("has_ops_db") else "schema mon is missing in OPS"
        bundled = installer_version()
        self.banner.setText(f"<b>OPS.mon is not installed on this server</b> ({where}). Press <b>Install / upgrade OPS.mon</b>: "
                            f"MON Editor carries installer {bundled}. Check the Database Mail profile first (Mail setup).")
        self.banner.show()
        rows = [["CONNECT", "OK", f"Signed in as {probe.get('login_name')} to {probe.get('server_name')}", None],
                ["INSTALL", "ERROR", "OPS.mon not installed", "Install / upgrade OPS.mon ..."]]
        self.m.load(ResultSet(["check_name", "status", "detail", "hint"], rows))
        _fit(self.t, 560)
        for b in (self.b_check, self.b_fix, self.b_resume, self.b_test):
            b.setEnabled(False)

    def run(self, fix: bool = False, auto: bool = False) -> None:
        repo = self.win.repo
        if repo is None or self.win.summary.get("not_installed"):
            return
        for b in (self.b_check, self.b_fix, self.b_resume, self.b_test):
            b.setEnabled(True)
        self.banner.hide()
        bundled = installer_version()

        def work():
            probe = repo.probe()
            try:
                rs = repo.self_heal(fix)
            except Exception as exc:          # older OPS.mon without usp_SelfHeal
                rs = ResultSet(["check_name", "status", "detail", "hint"],
                               [["SELF_HEAL", "WARN", f"not available: {exc}", "Upgrade OPS.mon (Install / upgrade)"]])
            try:
                log = repo.self_heal_log()
            except Exception:
                log = ResultSet([], [])
            return probe, rs, log

        def done(res):
            probe, rs, log = res
            self.probe = probe
            rows = [list(r) for r in rs.rows]
            cur = probe.get("mon_version") or ""
            if bundled and ver_tuple(cur) < ver_tuple(bundled):
                rows.insert(0, ["VERSION", "WARN", f"OPS.mon {cur or '?'} installed, {bundled} available in MON Editor",
                                "Install / upgrade OPS.mon (keeps all settings)"])
            self.m.load(ResultSet(list(rs.columns) or ["check_name", "status", "detail", "hint"], rows))
            _fit(self.t, 560)
            self.m_log.load(log)
            _fit(self.t_log, 420)
            fixed = [r[2] for r in rows if r[1] == "FIXED"]
            errs = [r for r in rows if r[1] == "ERROR"]
            if fixed:
                self.win.set_status("Doctor fixed: " + "; ".join(str(x) for x in fixed))
            elif auto and errs:
                self.win.set_status(f"Doctor: {len(errs)} problem(s) need you - see the Doctor tab.")
            elif not auto:
                self.win.set_status("Doctor: " + ("all good." if not errs else f"{len(errs)} problem(s)."))
            n = len(errs) + sum(1 for r in rows if r[1] == "WARN")
            self.win.tabs.setTabText(self.win.tabs.indexOf(self), f"Doctor ({n})" if n else "Doctor")

        self.win._tasks.append(run_task(work, done, lambda e: None if auto else QMessageBox.warning(self, "MON - Doctor", e)))

    def install(self) -> None:
        if self.win.profile is None:
            QMessageBox.information(self, APP_NAME, "Connect to a server first (a failed check still connects).")
            return
        label = str(self.win.summary.get("server_label") or "") or self.win.profile.name
        dlg = InstallDialog(self.win, label, str(self.probe.get("mon_version") or self.win.summary.get("mon_version") or ""))
        dlg.exec()
        if dlg.succeeded:
            self.win.reconnect()

    def resume(self) -> None:
        repo = self.win.repo
        if repo is None:
            return
        self.win._tasks.append(run_task(repo.resume_engine, lambda _: (self.win.set_status("Engine resumed."), self.run()),
                                        lambda e: QMessageBox.warning(self, APP_NAME, e)))

    def self_test(self) -> None:
        repo = self.win.repo
        if repo is None:
            return

        def done(rs):
            self.m_log.load(rs)
            _fit(self.t_log, 420)
            bad = [r for r in rs.dicts() if str(r.get("result")) in ("ERROR", "WARN")]
            self.win.set_status(f"Self-test: {len(rs.rows)} checks, {len(bad)} ERROR / WARN.")

        self.win._tasks.append(run_task(repo.self_test, done, lambda e: QMessageBox.warning(self, APP_NAME, e)))


# ==============================================================================================
#  Deploy SQL on one or many servers
# ==============================================================================================
class DeployPage(QWidget):
    def __init__(self, win):
        super().__init__()
        self.win = win
        v = QVBoxLayout(self)
        v.setContentsMargins(6, 6, 6, 6)
        row = QHBoxLayout()
        b_open = QPushButton("Open .sql ...")
        b_open.clicked.connect(self.open_file)
        b_save = QPushButton("Save ...")
        b_save.clicked.connect(self.save_file)
        b_inst = QPushButton("Load OPS.mon installer")
        b_inst.setToolTip("Put the bundled MON_Install.sql in the editor (deploy / upgrade OPS.mon on many servers)")
        b_inst.clicked.connect(self.load_installer)
        row.addWidget(b_open)
        row.addWidget(b_save)
        row.addWidget(b_inst)
        row.addSpacing(16)
        row.addWidget(QLabel("Database"))
        self.e_db = QLineEdit("OPS")
        self.e_db.setMaximumWidth(160)
        self.e_db.setToolTip("Database the script starts in (a USE inside the script still works)")
        row.addWidget(self.e_db)
        self.k_stop = QCheckBox("Stop at first error")
        self.k_stop.setChecked(True)
        row.addWidget(self.k_stop)
        row.addStretch(1)
        self.b_run = QPushButton("Deploy  (F9)")
        self.b_run.setObjectName("Primary")
        self.b_run.clicked.connect(self.deploy)
        row.addWidget(self.b_run)
        v.addLayout(row)

        left = QWidget()
        lv = QVBoxLayout(left)
        lv.setContentsMargins(0, 0, 0, 0)
        lt = QLabel("Target servers")
        lt.setObjectName("Section")
        lv.addWidget(lt)
        self.targets = QListWidget()
        lv.addWidget(self.targets, 1)
        rb = QHBoxLayout()
        for text, fn in (("All", lambda: self._check_all(True)), ("None", lambda: self._check_all(False))):
            b = QPushButton(text)
            b.clicked.connect(fn)
            rb.addWidget(b)
        lv.addLayout(rb)

        self.editor = QPlainTextEdit()
        self.editor.setFont(mono())
        self.editor.setPlaceholderText("-- T-SQL; GO separates batches like in SSMS\nSELECT @@SERVERNAME, SYSUTCDATETIME();")
        self.out = QPlainTextEdit()
        self.out.setReadOnly(True)
        self.out.setFont(mono())
        self.m_res = ResultModel(win.p)
        self.t_res, _ = _table(self.m_res)
        right = QSplitter(Qt.Vertical)
        right.addWidget(self.editor)
        bottom = QSplitter(Qt.Horizontal)
        bottom.addWidget(self.out)
        bottom.addWidget(self.t_res)
        right.addWidget(bottom)
        right.setSizes([420, 300])
        s = QSplitter(Qt.Horizontal)
        s.addWidget(left)
        s.addWidget(right)
        s.setSizes([240, 1200])
        v.addWidget(s, 1)
        self.fill_targets()

    def fill_targets(self) -> None:
        cur = self.win.profile.name if self.win.profile else None
        checked = {self.targets.item(i).text() for i in range(self.targets.count())
                   if self.targets.item(i).checkState() == Qt.Checked}
        self.targets.clear()
        for p in self.win.cfg.profiles:
            it = QListWidgetItem(p.name)
            it.setFlags(it.flags() | Qt.ItemIsUserCheckable)
            it.setCheckState(Qt.Checked if (p.name in checked or (not checked and p.name == cur)) else Qt.Unchecked)
            self.targets.addItem(it)

    def _check_all(self, on: bool) -> None:
        for i in range(self.targets.count()):
            self.targets.item(i).setCheckState(Qt.Checked if on else Qt.Unchecked)

    def open_file(self) -> None:
        fn, _ = QFileDialog.getOpenFileName(self, "Open SQL script", "", "SQL (*.sql);;All files (*)")
        if fn:
            self.editor.setPlainText(Path(fn).read_text(encoding="utf-8-sig", errors="replace"))

    def save_file(self) -> None:
        fn, _ = QFileDialog.getSaveFileName(self, "Save SQL script", "script.sql", "SQL (*.sql)")
        if fn:
            Path(fn).write_text(self.editor.toPlainText(), encoding="utf-8")

    def load_installer(self) -> None:
        try:
            self.editor.setPlainText(installer_text())
        except FileNotFoundError as exc:
            QMessageBox.information(self, APP_NAME, str(exc))
            return
        self.e_db.setText("master")
        self.k_stop.setChecked(False)
        self.win.set_status("Installer loaded. Set @NewServerLabel (line 9) only for servers without OPS.mon; existing labels are kept.")

    def deploy(self) -> None:
        script = self.editor.toPlainText()
        if not script.strip():
            return
        names = [self.targets.item(i).text() for i in range(self.targets.count())
                 if self.targets.item(i).checkState() == Qt.Checked]
        if not names:
            QMessageBox.information(self, APP_NAME, "Tick at least one target server.")
            return
        r = QMessageBox.question(self, "MON - deploy", f"Run this script ({len(script.splitlines())} lines) on "
                                 f"{len(names)} server(s)?\n\n  " + "\n  ".join(names))
        if r != QMessageBox.Yes:
            return
        db = self.e_db.text().strip() or "master"
        stop = self.k_stop.isChecked()
        secrets = self.win.secrets
        profiles = []
        for n in names:
            p = self.win.cfg.profile(n)
            if p:
                q = ServerProfile(**vars(p))
                q.database = db
                profiles.append(q)
        self.out.setPlainText(f"Deploying to {len(profiles)} server(s) in database {db} ...\n")
        self.b_run.setEnabled(False)
        self.win._busy(True, "Deploying ...")

        def work():
            results = []
            for p in profiles:
                try:
                    conn = Connector(p, secrets, login_timeout=20).connect()
                except Exception as exc:
                    from ..features import ScriptResult
                    results.append(ScriptResult(p.name, connect_error=str(exc)))
                    continue
                try:
                    results.append(run_script(conn, script, target=p.name, stop_on_error=stop))
                finally:
                    conn.close()
            return results

        def done(results):
            self.win._busy(False)
            self.b_run.setEnabled(True)
            self.out.setPlainText("\n\n".join(r.text() for r in results))
            last = next((r.last_sets() for r in reversed(results) if r.last_sets()), [])
            self.m_res.load(last[0] if last else ResultSet([], []))
            _fit(self.t_res, 300)
            ok = sum(1 for r in results if r.ok)
            self.win.set_status(f"Deploy finished: {ok}/{len(results)} server(s) without errors.")
            self._log(names, db, results)

        def fail(e):
            self.win._busy(False)
            self.b_run.setEnabled(True)
            self.out.appendPlainText("FAILED: " + e)

        self.win._tasks.append(run_task(work, done, fail))

    def _log(self, names, db, results) -> None:
        """Local deploy log next to the config (the DDL changes tab shows the server side)."""
        try:
            from ..config import config_path
            log = config_path().parent / "deploy-log.txt"
            with log.open("a", encoding="utf-8") as f:
                f.write(f"\n#### {dt.datetime.now():%Y-%m-%d %H:%M:%S} database {db}\n")
                for r in results:
                    f.write(r.text() + "\n")
        except OSError:
            pass


# ==============================================================================================
#  DDL changes
# ==============================================================================================
class DdlPage(QWidget):
    def __init__(self, win):
        super().__init__()
        self.win = win
        v = QVBoxLayout(self)
        v.setContentsMargins(6, 6, 6, 6)
        row = QHBoxLayout()
        row.addWidget(QLabel("Period"))
        self.c_hours = QComboBox()
        for text, h in (("Last 24 hours", 24), ("Last 7 days", 168), ("Last 30 days", 720), ("Last 90 days", 2160),
                        ("Last 400 days", 9600)):
            self.c_hours.addItem(text, h)
        self.c_hours.setCurrentIndex(1)
        row.addWidget(self.c_hours)
        row.addWidget(QLabel("Database"))
        self.e_db = QLineEdit()
        self.e_db.setPlaceholderText("all")
        self.e_db.setMaximumWidth(180)
        row.addWidget(self.e_db)
        row.addWidget(QLabel("Login"))
        self.e_login = QLineEdit()
        self.e_login.setPlaceholderText("all (wildcard *)")
        self.e_login.setMaximumWidth(180)
        row.addWidget(self.e_login)
        b = QPushButton("Show")
        b.setObjectName("Primary")
        b.clicked.connect(self.load)
        row.addWidget(b)
        self.e_db.returnPressed.connect(self.load)
        self.e_login.returnPressed.connect(self.load)
        row.addStretch(1)
        self.state = QLabel("")
        self.state.setObjectName("Chip")
        row.addWidget(self.state)
        v.addLayout(row)
        self.m = ResultModel(win.p, {"when": "When", "action": "Action", "object_type": "Type", "database_name": "Database",
                                     "object_name": "Object", "login_name": "Who", "host_name": "From host",
                                     "app_name": "Application", "sql_text": "Statement", "source": "Source"})
        self.t, self.px = _table(self.m)
        self.t.selectionModel().selectionChanged.connect(self._selected)
        self.m_sum = ResultModel(win.p)
        self.t_sum, self.px_sum = _table(self.m_sum)
        self.detail = QPlainTextEdit()
        self.detail.setReadOnly(True)
        self.detail.setFont(mono())
        self.detail.setPlaceholderText("Select a change to see the full statement.")
        bottom = QSplitter(Qt.Horizontal)
        bottom.addWidget(self.detail)
        bottom.addWidget(self.t_sum)
        bottom.setSizes([800, 600])
        s = QSplitter(Qt.Vertical)
        s.addWidget(self.t)
        s.addWidget(bottom)
        s.setSizes([520, 220])
        v.addWidget(s, 1)
        self.proxies = [self.px, self.px_sum]

    def load(self) -> None:
        repo = self.win.repo
        if repo is None:
            return
        hours, db, login = self.c_hours.currentData(), self.e_db.text().strip(), self.e_login.text().strip()

        def work():
            return repo.ddl_events(hours, db, login), repo.ddl_status()

        def done(res):
            sets, st = res
            self.m.load(sets[0] if sets else ResultSet([], []))
            _fit(self.t, 300)
            self.m_sum.load(sets[1] if len(sets) > 1 else ResultSet([], []))
            _fit(self.t_sum, 240)
            mode = str(st.get("mode") or "AUTO")
            msg = str(st.get("last_error_message") or "")
            if not st.get("consecutive_failures") and msg.startswith("sources:"):
                srcs = msg.split("|")[0].replace("sources:", "").strip().replace(" ", ", ")
                txt, name = f"Sources: {srcs} · {st.get('last_24h') or 0} change(s) in 24 h", "ChipOk"
                self.state.setToolTip(msg)
            elif st.get("xe_running"):
                txt, name = f"Capturing: Extended Events · {st.get('last_24h') or 0} change(s) in 24 h", "ChipOk"
            elif st.get("consecutive_failures"):
                txt, name = f"Not capturing: {str(st.get('last_error_message') or '')[:90]}", "ChipCrit"
            elif mode.upper() == "OFF":
                txt, name = "DDL tracking is OFF (ddl_capture)", "ChipWarn"
            else:
                txt, name = f"Capturing: default trace · {st.get('last_24h') or 0} change(s) in 24 h", "ChipOk"
            self.state.setText(txt)
            self.state.setObjectName(name)
            self.state.style().unpolish(self.state)
            self.state.style().polish(self.state)

        def fail(e):
            if "usp_ShowDdlEvents" in e or "DdlEvent" in e:
                self.state.setText("Needs OPS.mon 5.12 - Doctor > Install / upgrade")
                self.m.load(ResultSet([], []))
            else:
                QMessageBox.warning(self, "MON - DDL changes", e)

        self.win._tasks.append(run_task(work, done, fail))

    def _selected(self) -> None:
        rows = self.t.selectionModel().selectedRows()
        if rows:
            r = self.m.row_dict(self.px.mapToSource(rows[0]).row())
            self.detail.setPlainText(f"-- {r.get('when')}  {r.get('action')} {r.get('object_type') or ''} "
                                     f"{r.get('database_name') or ''}.{r.get('object_name') or ''}\n"
                                     f"-- by {r.get('login_name')} from {r.get('host_name')} ({r.get('app_name')})\n\n"
                                     f"{r.get('sql_text') or '(statement not captured by the default trace)'}")


# ==============================================================================================
#  Help
# ==============================================================================================
class HelpPage(QTextBrowser):
    def __init__(self, win):
        super().__init__()
        self.win = win
        self.setOpenExternalLinks(True)
        self.render()

    def render(self, catalog: ResultSet | None = None, settings: ResultSet | None = None) -> None:
        s = self.win.summary or {}
        self.setHtml(build_help_html(catalog, settings, str(s.get("server_label") or ""), str(s.get("mon_version") or ""),
                                     self.win.p.accent))


# ==============================================================================================
#  Secret
# ==============================================================================================
class SecretDialog(QDialog):
    """Re-read the server's login from AWS Secrets Manager (rotation / expiry), show its metadata, copy the password."""

    def __init__(self, win, profile: ServerProfile, parent=None):
        super().__init__(parent or win)
        self.win, self.profile = win, profile
        self.setWindowTitle(f"MON - secret for {profile.name}")
        self.resize(760, 520)
        v = QVBoxLayout(self)
        head = QLabel(f"<b>{profile.secret_id or '(no secret)'}</b> · AWS profile {profile.aws_profile or 'default'} · "
                      f"{profile.aws_region or 'default region'}")
        head.setWordWrap(True)
        v.addWidget(head)
        self.info = QTextBrowser()
        v.addWidget(self.info, 1)
        row = QHBoxLayout()
        self.b_read = QPushButton("Re-read from AWS now")
        self.b_read.setObjectName("Primary")
        self.b_read.clicked.connect(self.read)
        self.b_copy = QPushButton("Copy password (clears in 30 s)")
        self.b_copy.setEnabled(False)
        self.b_copy.clicked.connect(self.copy_pwd)
        self.b_reconnect = QPushButton("Reconnect with it")
        self.b_reconnect.setEnabled(False)
        self.b_reconnect.clicked.connect(self._reconnect)
        b_change = QPushButton("Use another secret ...")
        b_change.clicked.connect(self.change)
        for b in (self.b_read, self.b_copy, self.b_reconnect, b_change):
            row.addWidget(b)
        row.addStretch(1)
        close = QPushButton("Close")
        close.clicked.connect(self.reject)
        row.addWidget(close)
        v.addLayout(row)
        self._creds = None
        self.read()

    def read(self) -> None:
        p, secrets = self.profile, self.win.secrets
        if not p.secret_id:
            self.info.setHtml("This server does not use AWS Secrets Manager. <i>Use another secret</i> to switch it.")
            return
        self.info.setHtml("Reading from AWS Secrets Manager ... (if your AWS sign-in expired, a browser page opens: confirm it)")
        self.b_read.setEnabled(False)

        def work():
            secrets.invalidate(p.secret_id)
            creds = secrets.get(p.secret_id, p.aws_region, p.aws_profile, force=True)
            try:
                meta = secrets.describe(p.secret_id, p.aws_region, p.aws_profile)
            except Exception as exc:
                meta = {"(metadata)": f"not readable: {exc}"}
            return creds, meta

        def done(res):
            self.b_read.setEnabled(True)
            creds, meta = res
            self._creds = creds
            rows = [("Login", creds.username), ("Host", creds.host or "(not in the secret)"), ("Port", creds.port or 1433),
                    ("Read at", f"{dt.datetime.now():%Y-%m-%d %H:%M:%S} (fresh, cache cleared)")]
            rows += [(k, to_text(v)) for k, v in meta.items()]
            if meta.get("RotationEnabled"):
                rows.append(("Note", "Rotation is ON: after a rotation MON Editor re-reads the secret by itself on the "
                                     "next login failure; this button forces it now."))
            self.info.setHtml("<table cellpadding='4'>" + "".join(
                f"<tr><td><b>{k}</b></td><td>{v}</td></tr>" for k, v in rows) + "</table>")
            self.b_copy.setEnabled(True)
            self.b_reconnect.setEnabled(True)
            self.win.set_status(f"Secret {p.secret_id} re-read from AWS.")

        def fail(e):
            self.b_read.setEnabled(True)
            self.info.setHtml(f"<span style='color:#dc2626'>{e}</span>")

        self.win._tasks.append(run_task(work, done, fail))

    def copy_pwd(self) -> None:
        if not self._creds:
            return
        cb = QGuiApplication.clipboard()
        cb.setText(self._creds.password)
        pwd = self._creds.password
        QTimer.singleShot(30000, lambda: cb.clear() if cb.text() == pwd else None)
        self.win.set_status("Password copied - the clipboard is cleared in 30 seconds.")

    def change(self) -> None:
        name, ok = QInputDialog.getText(self, APP_NAME, "Secret name or ARN:", text=self.profile.secret_id)
        if ok and name.strip():
            self.profile.secret_id = name.strip()
            saved = self.win.cfg.profile(self.profile.name)
            if saved:
                saved.secret_id = name.strip()
                saved.auth = AUTH_SECRET
                self.win.save_config()
            self.read()

    def _reconnect(self) -> None:
        self.accept()
        self.win.reconnect()


# ==============================================================================================
#  [2.1] Reports: real mails + live pages, auto-refresh, save / open / email
# ==============================================================================================
class ReportsPage(QWidget):
    def __init__(self, win):
        super().__init__()
        from ..reports import REPORTS
        self.win = win
        self.key = ""
        self.title = ""
        self.html = ""
        v = QVBoxLayout(self)
        v.setContentsMargins(6, 6, 6, 6)
        grid = QGridLayout()
        grid.setSpacing(6)
        self.buttons = {}
        for i, r in enumerate(REPORTS):
            b = QPushButton(r.label)
            b.setToolTip(r.tip)
            b.setCheckable(True)
            b.clicked.connect(lambda _=False, k=r.key: self.show_report(k))
            grid.addWidget(b, i // 6, i % 6)
            self.buttons[r.key] = b
        v.addLayout(grid)
        row = QHBoxLayout()
        self.b_refresh = QPushButton("Refresh")
        self.b_refresh.clicked.connect(lambda: self.show_report(self.key) if self.key else None)
        row.addWidget(self.b_refresh)
        row.addWidget(QLabel("Auto-refresh"))
        self.c_auto = QComboBox()
        for text, secs in (("off", 0), ("every 15 s", 15), ("every 30 s", 30), ("every 60 s", 60), ("every 5 min", 300)):
            self.c_auto.addItem(text, secs)
        self.c_auto.currentIndexChanged.connect(self._auto_changed)
        row.addWidget(self.c_auto)
        row.addStretch(1)
        self.stamp = QLabel("Pick a report.")
        self.stamp.setObjectName("Muted")
        row.addWidget(self.stamp)
        for text, fn in (("Save HTML ...", self.save), ("Open in browser", self.open_browser), ("Email it ...", self.email)):
            b = QPushButton(text)
            b.clicked.connect(fn)
            row.addWidget(b)
        v.addLayout(row)
        self.view = QTextBrowser()
        self.view.setOpenExternalLinks(True)
        v.addWidget(self.view, 1)
        self.timer = QTimer(self)
        self.timer.timeout.connect(lambda: self.show_report(self.key, quiet=True) if self.key and self.isVisible() else None)
        self._busy = False

    def _auto_changed(self) -> None:
        secs = self.c_auto.currentData()
        self.timer.stop()
        if secs:
            self.timer.start(secs * 1000)

    def _label(self) -> str:
        return str(self.win.summary.get("server_label") or (self.win.profile.name if self.win.profile else ""))

    def show_report(self, key: str, quiet: bool = False) -> None:
        from ..reports import build_report
        for k, b in self.buttons.items():
            b.setChecked(k == key)
        repo = self.win.repo
        if repo is None or self._busy:
            return
        if self.win.summary.get("not_installed"):
            self.view.setHtml("<p>OPS.mon is not installed on this server - Doctor &gt; Install / upgrade OPS.mon.</p>")
            return
        self.key, self._busy = key, True
        if not quiet:
            self.stamp.setText("Building ...")
        label = self._label()

        def done(res):
            self._busy = False
            self.title, self.html = res
            pos = self.view.verticalScrollBar().value()
            self.view.setHtml(self.html)
            if quiet:
                self.view.verticalScrollBar().setValue(pos)
            self.stamp.setText(f"{self.title} · {dt.datetime.now():%H:%M:%S}")

        def fail(e):
            self._busy = False
            self.stamp.setText("Failed.")
            if not quiet:
                self.view.setHtml(f"<p style='color:#dc2626'>{e}</p>")

        self.win._tasks.append(run_task(lambda: build_report(repo, key, label), done, fail))

    def save(self) -> None:
        if not self.html:
            return
        name = f"{self._label()}_{self.key}_{dt.datetime.now():%Y%m%d_%H%M}.html".replace(" ", "_")
        fn, _ = QFileDialog.getSaveFileName(self, "Save report", name, "HTML (*.html)")
        if fn:
            Path(fn).write_text(self.html, encoding="utf-8")
            self.win.set_status(f"Saved {fn}")

    def open_browser(self) -> None:
        if not self.html:
            return
        import tempfile
        import webbrowser
        f = Path(tempfile.gettempdir()) / f"mon_report_{self.key}.html"
        f.write_text(self.html, encoding="utf-8")
        webbrowser.open(f.as_uri())

    def email(self) -> None:
        if not self.html:
            return
        to = self.win._setting_effective("report_recipients") or ""
        dlg = PreviewDialog(f"[{self._label()}] {self.title}", self.html, str(to), self)
        if dlg.exec() == QDialog.Accepted:
            self.win.email_tools.send(dlg.e_subj.text(), self.html, dlg.e_to.text(), test=False)


# ==============================================================================================
#  [2.1] Config drift: baseline vs current, accept intended changes
# ==============================================================================================
class DriftPage(QWidget):
    def __init__(self, win):
        super().__init__()
        self.win = win
        v = QVBoxLayout(self)
        v.setContentsMargins(6, 6, 6, 6)
        info = QLabel("<b>Config drift</b> = a watched database setting (recovery model, compatibility level, owner, page "
                      "verify, auto close / shrink, read only, RCSI, snapshot isolation, user access) is no longer what was "
                      "accepted as its baseline. The first value seen is accepted automatically. Intended change: select the "
                      "rows and <b>Accept</b> - the current values become the new baseline and the DRIFT issues close. "
                      "Unintended: revert it; <i>Last ALTER by</i> shows who changed the database (DDL tracking).")
        info.setWordWrap(True)
        info.setObjectName("Muted")
        v.addWidget(info)
        row = QHBoxLayout()
        self.k_only = QCheckBox("Only drift")
        self.k_only.setChecked(True)
        self.k_only.toggled.connect(self.load)
        row.addWidget(self.k_only)
        b_acc = QPushButton("Accept selected database(s) as baseline")
        b_acc.setObjectName("Primary")
        b_acc.clicked.connect(self.accept_selected)
        row.addWidget(b_acc)
        row.addStretch(1)
        self.count = QLabel("")
        self.count.setObjectName("Chip")
        row.addWidget(self.count)
        v.addLayout(row)
        self.m = ResultModel(win.p, {"database_name": "Database", "property_name": "Property", "baseline_value": "Baseline",
                                     "current_value": "Now", "status": "Status", "baseline_accepted": "Baseline accepted",
                                     "accepted_by": "Accepted by", "drift_seen": "Drift seen", "last_alter_by": "Last ALTER by",
                                     "last_alter_at": "Last ALTER at", "last_alter_statement": "Statement"})
        self.t, self.px = _table(self.m)
        v.addWidget(self.t, 1)

    def load(self) -> None:
        repo = self.win.repo
        if repo is None:
            return

        def done(rs):
            self.m.load(rs)
            _fit(self.t, 360)
            n = sum(1 for r in rs.dicts() if r.get("status") == "DRIFT")
            self.count.setText(f"{n} drifted" if n else "no drift")
            self.win.tabs.setTabText(self.win.tabs.indexOf(self), f"Config drift ({n})" if n else "Config drift")

        def fail(e):
            if "usp_ShowConfigDrift" in e:
                self.count.setText("Needs OPS.mon 5.12.1 - Doctor > Install / upgrade")
            else:
                QMessageBox.warning(self, "MON - config drift", e)

        only = self.k_only.isChecked()
        self.win._tasks.append(run_task(lambda: repo.config_drift(only), done, fail))

    def accept_selected(self) -> None:
        rows = self.t.selectionModel().selectedRows()
        dbs = sorted({str(self.m.row_dict(self.px.mapToSource(r).row()).get("database_name")) for r in rows})
        if not dbs:
            QMessageBox.information(self, APP_NAME, "Select the drifted rows of the database(s) to accept.")
            return
        if QMessageBox.question(self, APP_NAME, "Accept the CURRENT settings as the new baseline for:\n  " + "\n  ".join(dbs)
                                + "\n\nTheir DRIFT issues close at the next engine cycle.") != QMessageBox.Yes:
            return
        repo = self.win.repo

        def work():
            for d in dbs:
                repo.accept_baseline(d)

        self.win._tasks.append(run_task(work, lambda _: (self.win.set_status(f"Baseline accepted for {', '.join(dbs)}."), self.load()),
                                        lambda e: QMessageBox.warning(self, APP_NAME, e)))


# ==============================================================================================
#  [2.2] AWS accounts of the SSO sign-in (Production / Stage / QA ...)
# ==============================================================================================
class AccountsDialog(QDialog):
    def __init__(self, win):
        super().__init__(win)
        self.win = win
        self.search_now = False
        self.setWindowTitle("MON - AWS accounts")
        self.resize(820, 460)
        v = QVBoxLayout(self)
        info = QLabel("Every AWS account your IAM Identity Center sign-in can open. MON Editor adds an AWS profile for each "
                      "(no 'aws configure sso' per account) and <b>Find servers</b> searches the ticked accounts for SQL "
                      "Servers and their secrets. Servers show their account, e.g. <i>[Stage]</i>. No password is asked.")
        info.setWordWrap(True)
        v.addWidget(info)
        self.list = QListWidget()
        v.addWidget(self.list, 1)
        self.status = QLabel("")
        self.status.setObjectName("Muted")
        self.status.setWordWrap(True)
        v.addWidget(self.status)
        row = QHBoxLayout()
        self.b_sync = QPushButton("Read accounts from AWS")
        self.b_sync.clicked.connect(self.sync)
        row.addWidget(self.b_sync)
        row.addStretch(1)
        b_save = QPushButton("Save")
        b_save.clicked.connect(lambda: self._save(False))
        b_find = QPushButton("Save + Find servers")
        b_find.setObjectName("Primary")
        b_find.clicked.connect(lambda: self._save(True))
        cancel = QPushButton("Cancel")
        cancel.clicked.connect(self.reject)
        for b in (b_save, b_find, cancel):
            row.addWidget(b)
        v.addLayout(row)
        self._fill(win.cfg.aws_accounts)
        if not win.cfg.aws_accounts:
            QTimer.singleShot(100, self.sync)

    def _fill(self, accounts: list[dict]) -> None:
        self.list.clear()
        for a in accounts:
            it = QListWidgetItem(f"{a.get('account_name')}   ·   {a.get('account_id')}   ·   role {a.get('role') or '-'}"
                                 f"   ·   profile {a.get('profile') or '-'}")
            it.setData(Qt.UserRole, a.get("account_id"))
            it.setFlags(it.flags() | Qt.ItemIsUserCheckable)
            it.setCheckState(Qt.Checked if a.get("enabled", True) and a.get("profile") else Qt.Unchecked)
            self.list.addItem(it)
        if accounts:
            self.status.setText(f"{len(accounts)} account(s).")

    def sync(self) -> None:
        from ..aws_accounts import sync_accounts
        base = self.win._sso_base_profile()
        if not base:
            self.status.setText("No AWS SSO profile on this PC yet: run 'aws configure sso' once for any account "
                                "(see the README), then press Read accounts.")
            return
        self.b_sync.setEnabled(False)
        self.status.setText(f"Reading your AWS accounts with profile {base} ... (if the sign-in expired a browser page "
                            "opens: Allow)")

        def done(accs):
            self.b_sync.setEnabled(True)
            self.win._store_accounts(accs)
            self._fill(self.win.cfg.aws_accounts)
            made = [a.profile for a in accs if a.created]
            self.status.setText(f"{len(accs)} account(s) found." + (f" Profiles added to ~/.aws/config: {', '.join(made)}." if made else ""))

        def fail(e):
            self.b_sync.setEnabled(True)
            self.status.setText("Could not read the accounts: " + e)

        self.win._tasks.append(run_task(lambda: sync_accounts(base), done, fail))

    def _save(self, find: bool) -> None:
        on = {self.list.item(i).data(Qt.UserRole): self.list.item(i).checkState() == Qt.Checked
              for i in range(self.list.count())}
        for a in self.win.cfg.aws_accounts:
            if a.get("account_id") in on:
                a["enabled"] = on[a["account_id"]]
        self.win.save_config()
        self.search_now = find
        self.accept()
