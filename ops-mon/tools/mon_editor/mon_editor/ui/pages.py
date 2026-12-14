"""[2.0] New MON Editor pages and dialogs: test emails, recipients, Database Mail setup, Doctor (self-fix),
install / upgrade, Deploy SQL, DDL changes, Help, Secret.

Every SQL / AWS call runs in a background task (run_task) so the window never freezes.
"""
from __future__ import annotations

import datetime as dt
from pathlib import Path

from PySide6.QtCore import Qt, QTimer
from PySide6.QtGui import QFont, QGuiApplication, QKeySequence, QShortcut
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
def make_resizable(dlg: QDialog, frac: float = 0.0) -> None:
    """[2.5] Every dialog gets maximize / minimize buttons, a size grip, F11 = full screen, double-click title = maximize.
    frac > 0 opens it at that share of the screen (big result windows)."""
    dlg.setWindowFlags(Qt.Window | Qt.WindowTitleHint | Qt.WindowSystemMenuHint | Qt.WindowMinimizeButtonHint
                       | Qt.WindowMaximizeButtonHint | Qt.WindowCloseButtonHint)
    dlg.setSizeGripEnabled(True)

    def toggle():
        if dlg.isFullScreen() or dlg.isMaximized():
            dlg.showNormal()
        else:
            dlg.showMaximized()
    dlg.toggle_full = toggle
    QShortcut(QKeySequence("F11"), dlg, activated=toggle)
    QShortcut(QKeySequence("Ctrl+M"), dlg, activated=toggle)
    if frac:
        scr = (dlg.screen() or QGuiApplication.primaryScreen()).availableGeometry()
        dlg.resize(max(dlg.width(), int(scr.width() * frac)), max(dlg.height(), int(scr.height() * frac)))


def add_full_button(dlg: QDialog, bb: QDialogButtonBox) -> None:
    b = bb.addButton("Maximize (F11)", QDialogButtonBox.ActionRole)
    b.clicked.connect(dlg.toggle_full)


class PreviewDialog(QDialog):
    def __init__(self, subject: str, html_body: str, to: str, parent=None, can_send: bool = True):
        super().__init__(parent)
        self.setWindowTitle("MON - email preview")
        self.resize(980, 760)
        make_resizable(self)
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
        make_resizable(self)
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
        make_resizable(self)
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
class SsmsOutput(QWidget):
    """[2.4] Results / Messages like SSMS: a grid per result set, and the Messages text (PRINT, rows affected,
    'Msg n, Level 16, State 1, Line n', Completion time)."""

    def __init__(self, win):
        super().__init__()
        from PySide6.QtWidgets import QTabWidget
        self.win = win
        v = QVBoxLayout(self)
        v.setContentsMargins(0, 0, 0, 0)
        self.tabs = QTabWidget()
        self.results = QWidget()
        self.rv = QVBoxLayout(self.results)
        self.rv.setContentsMargins(0, 0, 0, 0)
        self.messages = QPlainTextEdit()
        self.messages.setReadOnly(True)
        self.messages.setFont(mono())
        self.tabs.addTab(self.results, "Results")
        self.tabs.addTab(self.messages, "Messages")
        v.addWidget(self.tabs)

    def show_text(self, text: str) -> None:
        self.messages.setPlainText(text)
        self.tabs.setCurrentWidget(self.messages)

    def show_results(self, results) -> None:     # list of ScriptResult
        while self.rv.count():
            w = self.rv.takeAt(0).widget()
            if w:
                w.deleteLater()
        sp = QSplitter(Qt.Vertical)
        n = 0
        for r in results:
            for bo in r.batches:
                for rs in bo.sets:
                    if n >= 12:
                        break
                    m = ResultModel(self.win.p)
                    m.load(rs)
                    t, _ = _table(m)
                    _fit(t, 320)
                    sp.addWidget(t)
                    n += 1
        self.rv.addWidget(sp)
        multi = len(results) > 1
        text = "\n\n".join((f"----- {r.target} -----\n" if multi else "") + r.ssms_text() for r in results)
        self.messages.setPlainText(text)
        bad = any(not r.ok for r in results)
        self.tabs.setTabText(0, f"Results ({n})")
        self.tabs.setCurrentWidget(self.messages if bad or n == 0 else self.results)
        self.messages.verticalScrollBar().setValue(self.messages.verticalScrollBar().maximum())


class InstallDialog(QDialog):
    """Install / upgrade OPS.mon from the installer built into the exe; the server label is put into the script."""

    def __init__(self, win, label: str, installed: str = "", parent=None):
        super().__init__(parent or win)
        self.win = win
        self.setWindowTitle("MON - install / upgrade OPS.mon")
        self.resize(1100, 760)
        make_resizable(self, 0.85)
        v = QVBoxLayout(self)
        try:
            self.script = installer_text()
        except FileNotFoundError as exc:
            self.script = ""
            v.addWidget(QLabel(str(exc)))
        bundled = installer_version(self.script) if self.script else "?"
        server = win.profile.name if win.profile else "?"
        if not installed:
            verdict, color = "not installed - install", "#2563eb"
        elif ver_tuple(installed) < ver_tuple(bundled):
            verdict, color = "upgrade available", "#b7791f"
        elif ver_tuple(installed) == ver_tuple(bundled):
            verdict, color = "up to date (re-running is safe)", "#16a34a"
        else:
            verdict, color = "server is NEWER than this MON Editor - download the latest exe", "#dc2626"
        head = QLabel(f"<table cellpadding='4'><tr><td>Server</td><td><b>{server}</b></td></tr>"
                      f"<tr><td>Installed</td><td><b>{installed or '-'}</b></td></tr>"
                      f"<tr><td>New (in this MON Editor)</td><td><b>OPS.mon {bundled}</b></td></tr>"
                      f"<tr><td></td><td><b style='color:{color}'>{verdict}</b></td></tr></table>"
                      "Re-runnable: an existing server label, mail profile, recipients and every check / setting you changed are kept.")
        head.setWordWrap(True)
        v.addWidget(head)
        f = QFormLayout()
        self.e_label = QLineEdit(label)
        self.e_label.setPlaceholderText("e.g. ENT-PROD - used in every mail subject (only for a server without a label)")
        self.e_label.textChanged.connect(self._preview)
        f.addRow("@NewServerLabel", self.e_label)
        v.addLayout(f)
        self.preview = QPlainTextEdit()
        self.preview.setReadOnly(True)
        self.preview.setFont(mono())
        self.preview.setMaximumHeight(150)
        v.addWidget(self.preview)
        self.out = SsmsOutput(win)
        v.addWidget(self.out, 1)
        bb = QDialogButtonBox(QDialogButtonBox.Close)
        add_full_button(self, bb)
        self.b_preview = bb.addButton("Hide script preview", QDialogButtonBox.ActionRole)
        self.b_preview.clicked.connect(self._toggle_preview)
        b_save = bb.addButton("Save script ...", QDialogButtonBox.ActionRole)
        b_save.clicked.connect(self.save)
        self.b_run = bb.addButton("Install / upgrade now", QDialogButtonBox.ActionRole)
        self.b_run.setObjectName("Primary")
        self.b_run.setEnabled(bool(self.script))
        self.b_run.clicked.connect(self.run)
        bb.rejected.connect(self.reject)
        v.addWidget(bb)
        self.succeeded = False
        self._preview()

    def _toggle_preview(self) -> None:
        vis = not self.preview.isVisible()
        self.preview.setVisible(vis)
        self.b_preview.setText("Hide script preview" if vis else "Show script preview")

    def _script(self) -> str:
        return set_new_server_label(self.script, self.e_label.text().strip()) if self.script else ""

    def _preview(self) -> None:
        if not self.script:
            return
        lines = self._script().splitlines()
        self.preview.setPlainText("\n".join(lines[:12]) + f"\n... ({len(lines):,} lines, generated for this server)")

    def save(self) -> None:
        if not self.script:
            return
        name = f"MON_Install_{installer_version(self.script)}_{self.e_label.text().strip() or 'server'}.sql"
        fn, _ = QFileDialog.getSaveFileName(self, "Save installer", name, "SQL (*.sql)")
        if fn:
            Path(fn).write_text(self._script(), encoding="utf-8")
            self.win.set_status(f"Saved {fn} - open it in SSMS and press F5 to run it there.")

    def run(self) -> None:
        label = self.e_label.text().strip()
        if not label:
            QMessageBox.information(self, APP_NAME, "Enter the server label (it is only used when the server has none yet).")
            return
        script = self._script()
        prof = ServerProfile(**vars(self.win.profile))
        prof.database = "master"            # the installer creates OPS when it is missing
        secrets, name = self.win.secrets, prof.name
        self.b_run.setEnabled(False)
        self.out.show_text(f"Executing MON_Install.sql on {name} ... (1-3 minutes; the engine pauses until the self-test passes)")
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
            self.out.show_results([res])
            failed = any("FAILED the self-test" in (b.error or "") for b in res.batches)
            self.succeeded = not res.connect_error and not failed and not res.errors
            if failed:
                QMessageBox.warning(self, APP_NAME, "The install finished but its self-test failed - see the Msg lines.\n\n"
                                    "Most common on a new server: the Database Mail profile. Emails > Mail setup, then run again.")
            elif res.errors:
                QMessageBox.warning(self, APP_NAME, f"{len(res.errors)} batch(es) reported errors - see Messages.")
            else:
                self.win.set_status(f"OPS.mon installed on {name}. Close this window to reconnect.")

        def fail(e):
            self.win._busy(False)
            self.b_run.setEnabled(True)
            self.out.show_text(f"Cannot connect to {name}.\n{e}")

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
        self.output = SsmsOutput(win)
        self.m_res = ResultModel(win.p)          # kept for the theme switch
        right = QSplitter(Qt.Vertical)
        right.addWidget(self.editor)
        right.addWidget(self.output)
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
        self.output.show_text(f"Executing on {len(profiles)} server(s) in database {db} ...")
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
            self.output.show_results(results)
            ok = sum(1 for r in results if r.ok)
            self.win.set_status(f"Deploy finished: {ok}/{len(results)} server(s) without errors.")
            self._log(names, db, results)

        def fail(e):
            self.win._busy(False)
            self.b_run.setEnabled(True)
            self.output.show_text("FAILED: " + e)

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
        make_resizable(self)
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
        make_resizable(self)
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


# ==============================================================================================
#  [2.4] Runbooks + Diagnose: what to do, live data for any warning / failure
# ==============================================================================================
class RunbooksPage(QWidget):
    def __init__(self, win):
        super().__init__()
        from PySide6.QtWidgets import QTabWidget
        self.win = win
        self.books: dict[str, dict] = {}
        v = QVBoxLayout(self)
        v.setContentsMargins(6, 6, 6, 6)
        top = QHBoxLayout()
        top.addWidget(QLabel("Issue key"))
        self.e_key = QLineEdit()
        self.e_key.setPlaceholderText("from the alert mail or the Issues tab, e.g. BLOCKING:FrontOffice:254 (optional)")
        top.addWidget(self.e_key, 2)
        top.addWidget(QLabel("Database"))
        self.e_db = QLineEdit()
        self.e_db.setMaximumWidth(200)
        top.addWidget(self.e_db)
        self.b_run = QPushButton("Run diagnosis")
        self.b_run.setObjectName("Primary")
        self.b_run.setToolTip("EXEC OPS.mon.usp_Diagnose - read-only, safe on production")
        self.b_run.clicked.connect(self.run)
        top.addWidget(self.b_run)
        b_html = QPushButton("Save / email result ...")
        b_html.clicked.connect(self.export)
        top.addWidget(b_html)
        v.addLayout(top)
        self.list = QListWidget()
        self.list.setMaximumWidth(300)
        self.list.currentItemChanged.connect(self._picked)
        self.book = QTextBrowser()
        self.fix = QPlainTextEdit()
        self.fix.setFont(mono())
        self.fix.setPlaceholderText("Fix template (never run automatically)")
        b_deploy = QPushButton("Open fix in Deploy SQL")
        b_deploy.setToolTip("Copies the template to the Deploy SQL tab - review, replace <...>, then deploy")
        b_deploy.clicked.connect(self.to_deploy)
        right_top = QWidget()
        rt = QVBoxLayout(right_top)
        rt.setContentsMargins(0, 0, 0, 0)
        rt.addWidget(self.book, 5)
        rt.addWidget(self.fix, 1)
        rt.addWidget(b_deploy)
        self.results = QTabWidget()
        right = QSplitter(Qt.Vertical)
        right.addWidget(right_top)
        right.addWidget(self.results)
        right.setSizes([600, 260])      # [2.6] the runbook + guide gets most of the height
        s = QSplitter(Qt.Horizontal)
        s.addWidget(self.list)
        s.addWidget(right)
        s.setSizes([260, 1200])
        v.addWidget(s, 1)
        self.last_sets: list[ResultSet] = []
        self.override: tuple[str, str] = ("", "")      # (check, fix template filled for the diagnosed issue)
        self.issue: dict | None = None                 # [2.6] the issue being diagnosed
        self._load_local()

    def _load_local(self) -> None:
        from ..help import CHECK_GUIDE
        from ..runbook_guides import GUIDES
        self.books = {k: {"check_code": k, "title": k, "first_step": todo, "steps": f"{what}\n\nWhy: {why}\n\nWhat to do: {todo}",
                          "fix_sql": "", "guide": GUIDES.get(k, "")} for k, (what, why, todo) in CHECK_GUIDE.items()}
        for k, g in GUIDES.items():
            self.books.setdefault(k, {"check_code": k, "title": k, "first_step": "", "steps": "", "fix_sql": "", "guide": g})
        self._fill()

    # [2.6] issue key -> check code when the server did not say (older OPS.mon)
    PREFIX = (("BACKUP:FULL", "FULL"), ("BACKUP:DIFF", "DIFF"), ("BACKUP:LOG", "LOG"), ("RETENTION", "RETENTION"),
              ("RDSTASK", "RDS_TASKS"), ("ERRLOG", "ERRORLOG"), ("JOBFAIL", "AGENT_FAIL"), ("JOBLONG", "JOB_LONG"),
              ("JOBSLA", "JOB_SLA"), ("BLOCKING", "BLOCKING"), ("DEADLOCK", "DEADLOCK"), ("LONGQ", "LONGQ"),
              ("OPENTRAN", "OPENTRAN"), ("LOGUSED", "LOGUSED"), ("VLF", "VLF"), ("TEMPDB", "TEMPDB"), ("CHECKDB", "CHECKDB"),
              ("CPU", "CPU"), ("MEMGRANT", "MEMGRANTS"), ("IOLAT", "IOLAT"), ("MAIL", "MAIL"), ("OLA", "OLA_LOG"),
              ("LOGINFAIL", "LOGIN_FAIL"), ("RESTART", "RESTART"), ("STORAGE", "STORAGE"), ("DRIFT", "DRIFT"),
              ("QSTORE", "QSTORE"), ("FILEMAX", "FILEMAX"), ("DBSTATE", "DB_STATE"), ("CONFIG", "CONFIG"))

    def check_of(self, issue: dict) -> str:
        code = str(issue.get("check_code") or "")
        if code:
            return code
        key = str(issue.get("issue_key") or "").upper().replace("_", "")
        for p, c in self.PREFIX:
            if key.startswith(p.replace("_", "")):
                return c
        return ""

    def book_for(self, issue: dict) -> dict:
        return self.books.get(self.check_of(issue), {})

    def load(self) -> None:
        repo = self.win.repo
        if repo is None or self.win.summary.get("not_installed"):
            return

        def done(rs):
            if rs.rows:
                self.books = {r["check_code"]: r for r in rs.dicts()}
                self._fill()

        self.win._tasks.append(run_task(repo.runbooks, done, lambda e: None))     # older OPS.mon: local help stays

    def _fill(self) -> None:
        cur = self.list.currentItem().data(Qt.UserRole) if self.list.currentItem() else None
        self.list.clear()
        for k, b in sorted(self.books.items()):
            it = QListWidgetItem(f"{k}  -  {b.get('title')}")
            it.setData(Qt.UserRole, k)
            self.list.addItem(it)
            if k == cur:
                self.list.setCurrentItem(it)

    def _picked(self, it, _prev=None) -> None:
        if not it:
            return
        b = self.books.get(it.data(Qt.UserRole), {})
        self.book.setHtml(self.book_html(b, self.issue if self.issue and self.check_of(self.issue) == b.get("check_code") else None))
        code = it.data(Qt.UserRole)
        self.fix.setPlainText(self.override[1] if self.override[0] == code and self.override[1] else str(b.get("fix_sql") or ""))

    def select_check(self, code: str) -> None:
        for i in range(self.list.count()):
            if self.list.item(i).data(Qt.UserRole) == code:
                self.list.setCurrentRow(i)
                return

    def book_html(self, b: dict, issue: dict | None = None) -> str:
        """[2.6] Runbook page: the issue + its SSMS command, first step, steps, and the detailed how-to-resolve guide."""
        import html as _h
        from ..db import diagnose_command
        from ..runbook_guides import GUIDES

        def esc(x):
            return _h.escape(str(x or "")).replace("\n", "<br>")
        out = []
        if issue:
            out.append(f"<div style='background:#fff7ed;border-left:4px solid #dc2626;padding:6px 10px;margin-bottom:8px'>"
                       f"<b>{esc(issue.get('severity'))} - {esc(issue.get('title'))}</b><br>"
                       f"<span style='color:#555'>{esc(issue.get('database_name') or '(server)')} · key {esc(issue.get('issue_key'))}</span><br>"
                       f"SSMS: <code>{esc(issue.get('diagnose_command') or diagnose_command(issue.get('issue_key')))}</code></div>")
        if not b:
            out.append("<p>No runbook for this check yet - the live diagnosis below still shows the data.</p>")
            return "".join(out)
        out.append(f"<h2>{esc(b.get('check_code'))} - {esc(b.get('title'))}</h2>")
        if b.get("first_step"):
            out.append(f"<p><b>First step:</b> {esc(b.get('first_step'))}</p>")
        if b.get("steps"):
            out.append(f"<h3>Steps</h3><p>{esc(b.get('steps'))}</p>")
        guide = b.get("guide") or GUIDES.get(str(b.get("check_code")), "")
        if guide:
            g = esc(guide)
            for head in ("USUAL CAUSES", "BEST FIX", "PREVENT IT", "DON&#x27;T", "DON'T"):
                g = g.replace(head, f"<b style='color:#1e3a5f'>{head}</b>")
            out.append(f"<h3>How to resolve it well</h3><p>{g}</p>")
        return "".join(out)

    def diagnose_issue(self, issue: dict) -> None:
        """[2.6] Double-click in Issues / mail link: open this runbook at once, then run the live diagnosis."""
        self.issue = dict(issue)
        code = self.check_of(issue)
        if code:
            self.select_check(code)
        self.book.setHtml(self.book_html(self.books.get(code, {}), self.issue))
        self.e_key.setText(str(issue.get("issue_key") or ""))
        self.e_db.setText(str(issue.get("database_name") or ""))
        self.win.tabs.setCurrentIndex(self.win.tabs.indexOf(self))
        self.run()

    def run(self) -> None:
        repo = self.win.repo
        if repo is None:
            return
        key, db = self.e_key.text().strip(), self.e_db.text().strip()
        if not self.issue or str(self.issue.get("issue_key") or "") != key:
            self.issue = {"issue_key": key, "database_name": db} if key else None
        check = "" if key else (self.list.currentItem().data(Qt.UserRole) if self.list.currentItem() else "")
        self.b_run.setEnabled(False)
        self.win.set_status("Diagnosing ...")

        def done(sets):
            self.b_run.setEnabled(True)
            self.last_sets = sets
            self.results.clear()
            for i, rs in enumerate(sets):
                if i == 0 and rs.rows:
                    first = rs.dicts()[0]
                    code = str(first.get("check_code") or "")
                    self.override = (code, str(first.get("fix_template") or ""))
                    if code:
                        self.select_check(code)
                    if first.get("fix_template"):
                        self.fix.setPlainText(str(first.get("fix_template")))
                m = ResultModel(self.win.p)
                m.load(rs)
                t, _ = _table(m)
                _fit(t, 360)
                self.results.addTab(t, "Issue + runbook" if i == 0 else f"Data {i}  ({len(rs.rows)})")
            self.win.set_status(f"Diagnosis: {len(sets)} result set(s).")

        def fail(e):
            self.b_run.setEnabled(True)
            if "usp_Diagnose" in e:
                QMessageBox.information(self, APP_NAME, "This server has OPS.mon older than 5.13 - Doctor > Install / upgrade.")
            else:
                QMessageBox.warning(self, "MON - diagnose", e)

        self.win._tasks.append(run_task(lambda: repo.diagnose(key, check, db), done, fail))

    def to_deploy(self) -> None:
        self.win.p_deploy.editor.setPlainText(self.fix.toPlainText())
        self.win.tabs.setCurrentIndex(self.win.tabs.indexOf(self.win.p_deploy))
        self.win.set_status("Fix template in Deploy SQL - replace <...>, tick the server, Deploy.")

    def export(self) -> None:
        if not self.last_sets:
            return
        from ..reports import page, table
        body = "".join(f"<h3>{'Issue + runbook' if i == 0 else f'Data {i}'}</h3>" + table(rs, empty="(no rows)")
                       for i, rs in enumerate(self.last_sets))
        label = str(self.win.summary.get("server_label") or "")
        title = f"Diagnosis {self.e_key.text().strip() or (self.list.currentItem().data(Qt.UserRole) if self.list.currentItem() else '')}"
        html_doc = page(title, label, body)
        to = str(self.win._setting_effective("report_recipients") or "")
        dlg = PreviewDialog(f"[{label}] {title}", html_doc, to, self)
        if dlg.exec() == QDialog.Accepted:
            self.win.email_tools.send(dlg.e_subj.text(), html_doc, dlg.e_to.text(), test=False)


# ==============================================================================================
#  [2.4] Fleet: every saved server at a glance
# ==============================================================================================
class FleetPage(QWidget):
    def __init__(self, win):
        super().__init__()
        self.win = win
        v = QVBoxLayout(self)
        v.setContentsMargins(6, 6, 6, 6)
        row = QHBoxLayout()
        self.b_go = QPushButton("Check all servers")
        self.b_go.setObjectName("Primary")
        self.b_go.clicked.connect(self.run)
        row.addWidget(self.b_go)
        self.b_up = QPushButton("Upgrade selected servers")
        self.b_up.setToolTip("Run the OPS.mon installer built into this exe on the selected servers, one after another "
                             "(label = server name when a server has none yet)")
        self.b_up.clicked.connect(self.upgrade_selected)
        row.addWidget(self.b_up)
        self.cb_aws = QCheckBox("Search AWS accounts first (Prod / Stage / QA ...)")
        self.cb_aws.setChecked(True)
        self.cb_aws.setToolTip("Before checking, look in every AWS account of your sign-in for SQL Servers (RDS + Secrets "
                               "Manager) and add new ones. If the AWS sign-in expired, a browser page opens: confirm it.")
        row.addWidget(self.cb_aws)
        hint = QLabel("One row per server: open critical / warning issues, engine, OPS.mon version (and the newer one in "
                      "this exe), heartbeat. Servers found in AWS without a secret and accounts that failed are listed too. "
                      "Double-click a row to connect.")
        hint.setObjectName("Muted")
        row.addWidget(hint, 1)
        v.addLayout(row)
        self.m = ResultModel(win.p)
        self.t, self.px = _table(self.m)
        self.t.doubleClicked.connect(self._open)
        v.addWidget(self.t, 1)

    def run(self) -> None:
        win = self.win
        if self.cb_aws.isChecked() and (win.cfg.aws_sources() or win._sso_base_profile()):
            self.b_go.setEnabled(False)
            win.set_status("Fleet: looking for SQL Servers in every AWS account (Prod / Stage / QA ...) ...")
            win.find_servers(silent=True, allow_login=True, on_result=self._check)
        else:
            self._check(None)

    @staticmethod
    def aws_rows(res, cfg) -> list[list]:
        """[2.5] Rows for what AWS showed but the server list cannot check: no secret found, failed accounts, empty accounts."""
        if not res:
            return []
        rows = []
        known = {(p.rds_instance or "").lower() for p in cfg.profiles}
        for d in res.get("servers") or []:
            if not d.ok and d.instance_id.lower() not in known:
                rows.append([d.instance_id, cfg.environment_of(d.aws_profile) or d.aws_profile, "NO SECRET", None, None,
                             None, "", None, None, f"found in AWS ({d.aws_profile} / {d.aws_region}) but no login secret: "
                             f"{d.note or 'add one in Profiles...'}"])
        for e in res.get("errors") or []:
            rows.append(["(AWS account)", e.split(" / ")[0], "AWS ERROR", None, None, None, "", None, None, e[:300]])
        found = {(d.aws_profile, d.aws_region) for d in res.get("servers") or []}
        failed = {e.split(":")[0] for e in res.get("errors") or []}
        for prof, region in res.get("sources") or []:
            if (prof, region) not in found and f"{prof or 'default'} / {region}" not in failed:
                rows.append(["(AWS account)", cfg.environment_of(prof) or prof, "NO SQL SERVERS", None, None, None, "",
                             None, None, f"{prof} / {region}: no SQL Server RDS instance or SQL secret visible to this role "
                             "(other region? EC2-hosted? role without rds:DescribeDBInstances / secretsmanager:ListSecrets?)"])
        return rows

    def _check(self, res) -> None:
        from concurrent.futures import ThreadPoolExecutor
        extra = self.aws_rows(res, self.win.cfg)
        profiles = [ServerProfile(**vars(p)) for p in self.win.cfg.profiles]
        if not profiles and not extra:
            self.b_go.setEnabled(True)
            return
        secrets = self.win.secrets
        new = installer_version()
        self.b_go.setEnabled(False)
        self.win.set_status(f"Checking {len(profiles)} server(s) ...")

        def one(p):
            from ..db import MON_MISSING_HINTS
            r = None
            try:
                r = MonRepository(Connector(p, secrets, login_timeout=10))
                s = r.summary()
                now, beat = s.get("now_utc"), s.get("engine_heartbeat_utc")
                age = int((now - beat).total_seconds() // 60) if now and beat else None
                state = "CRITICAL" if s.get("open_critical") else ("WARNING" if s.get("open_warning") else "OK")
                if str(s.get("engine_enabled")) != "1" or age is None or age > 15:
                    state = "ENGINE " + ("PAUSED" if str(s.get("engine_enabled")) != "1" else "STALE")
                cur = str(s.get("mon_version") or "")
                return [p.name, p.environment, state, s.get("open_critical"), s.get("open_warning"), cur,
                        new if new and ver_tuple(cur) < ver_tuple(new) else "", f"{age} min ago" if age is not None else "never",
                        s.get("dbs_monitored"), ""]
            except Exception as exc:
                msg = str(exc)
                st = "NOT INSTALLED" if any(h in msg for h in MON_MISSING_HINTS) else "ERROR"
                return [p.name, p.environment, st, None, None, None, new if st == "NOT INSTALLED" else "", None, None,
                        msg.splitlines()[0][:200]]
            finally:
                if r is not None:
                    r.close()

        def work():
            with ThreadPoolExecutor(max_workers=6) as ex:
                return list(ex.map(one, profiles)) + extra

        def done(rows):
            self.b_go.setEnabled(True)
            order = {"CRITICAL": 0, "ERROR": 1, "ENGINE STALE": 2, "ENGINE PAUSED": 3, "WARNING": 4, "NOT INSTALLED": 5,
                     "AWS ERROR": 6, "NO SECRET": 7, "NO SQL SERVERS": 8, "OK": 9}
            rows.sort(key=lambda r: (order.get(str(r[2]), 9), str(r[0])))
            self.m.load(ResultSet(["server", "account", "status", "critical", "warning", "ops_mon", "upgrade_to", "heartbeat",
                                   "dbs_monitored", "error"], rows))
            _fit(self.t, 420)
            bad = sum(1 for r in rows if r[2] not in ("OK",))
            self.win.set_status(f"Fleet: {len(rows)} server(s), {bad} need attention.")

        self.win._tasks.append(run_task(work, done, lambda e: (self.b_go.setEnabled(True), QMessageBox.warning(self, APP_NAME, e))))

    def upgrade_selected(self) -> None:
        rows = self.t.selectionModel().selectedRows()
        names = [str(self.m.row_dict(self.px.mapToSource(r).row()).get("server")) for r in rows]
        profs = [self.win.cfg.profile(n) for n in names if self.win.cfg.profile(n)]
        if not profs:
            QMessageBox.information(self, APP_NAME, "Select the servers (rows) to upgrade - Check all servers first.")
            return
        try:
            base = installer_text()
        except FileNotFoundError as exc:
            QMessageBox.information(self, APP_NAME, str(exc))
            return
        if QMessageBox.question(self, "MON - upgrade", f"Install / upgrade OPS.mon {installer_version(base)} on:\n  "
                                + "\n  ".join(p.name for p in profs) + "\n\nOne after another; existing labels and settings are kept.") \
                != QMessageBox.Yes:
            return
        secrets = self.win.secrets
        dlg = QDialog(self)
        dlg.setWindowTitle("MON - upgrade servers")
        dlg.resize(1100, 720)
        make_resizable(dlg, 0.85)
        lay = QVBoxLayout(dlg)
        out = SsmsOutput(self.win)
        lay.addWidget(out)
        fb = QDialogButtonBox(QDialogButtonBox.Close)
        add_full_button(dlg, fb)
        fb.rejected.connect(dlg.close)
        lay.addWidget(fb)
        out.show_text(f"Executing MON_Install.sql on {len(profs)} server(s) ...")
        dlg.show()
        jobs = []
        for p in profs:
            q = ServerProfile(**vars(p))
            q.database = "master"
            jobs.append((q, set_new_server_label(base, p.name)))

        def work():
            from ..features import ScriptResult
            res = []
            for q, script in jobs:
                try:
                    conn = Connector(q, secrets, login_timeout=20).connect()
                except Exception as exc:
                    res.append(ScriptResult(q.name, connect_error=str(exc)))
                    continue
                try:
                    res.append(run_script(conn, script, target=q.name))
                finally:
                    conn.close()
            return res

        def done(res):
            out.show_results(res)
            ok = sum(1 for r in res if r.ok)
            self.win.set_status(f"Upgrade: {ok}/{len(res)} server(s) without errors. Check all servers to see the new versions.")

        self.win._tasks.append(run_task(work, done, lambda e: out.show_text("FAILED: " + e)))

    def _open(self, idx) -> None:
        name = self.m.row_dict(self.px.mapToSource(idx).row()).get("server")
        i = self.win.c_server.findData(name)
        if i >= 0:
            self.win.c_server.setCurrentIndex(i)
            self.win.connect_server()
