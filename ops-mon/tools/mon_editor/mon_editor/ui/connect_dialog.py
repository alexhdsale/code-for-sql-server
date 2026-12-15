"""Connect dialog: saved server profiles + AWS Secrets Manager / SQL / Windows login."""
from __future__ import annotations

import copy

from PySide6.QtCore import Qt
from PySide6.QtWidgets import (QCheckBox, QComboBox, QDialog, QFormLayout, QFrame, QHBoxLayout, QInputDialog,
                               QLabel, QLineEdit, QListWidget, QListWidgetItem, QMessageBox, QPushButton,
                               QSpinBox, QVBoxLayout, QWidget)

from ..aws_secrets import SecretProvider, aws_profiles
from ..config import AUTH_MODES, AUTH_SECRET, AUTH_SQL, AppConfig, ServerProfile
from ..db import Connector, MonRepository, installed_odbc_drivers
from .models import run_task

REGIONS = ["us-east-1", "us-east-2", "us-west-1", "us-west-2", "ca-central-1", "eu-west-1", "eu-central-1",
           "eu-west-2", "ap-southeast-1", "ap-southeast-2", "ap-northeast-1", "ap-south-1", "sa-east-1"]


class ConnectDialog(QDialog):
    """Returns (profile, MonRepository, summary) in self.result_* after a successful Connect."""

    def __init__(self, cfg: AppConfig, secrets: SecretProvider, parent=None):
        super().__init__(parent)
        self.setWindowTitle("Connect to OPS.mon")
        self.setMinimumSize(880, 560)
        self.cfg = cfg
        self.secrets = secrets
        self.result_profile: ServerProfile | None = None
        self.result_repo: MonRepository | None = None
        self.result_summary: dict | None = None
        self._busy = False
        self._editing_name: str | None = None
        self._task = None

        root = QHBoxLayout(self)
        root.setContentsMargins(0, 0, 0, 0)
        root.setSpacing(0)

        # ---- left: profiles ----
        left = QFrame()
        left.setObjectName("Card")
        left.setFixedWidth(270)
        lv = QVBoxLayout(left)
        lv.setContentsMargins(14, 16, 14, 14)
        t = QLabel("Servers")
        t.setObjectName("H2")
        lv.addWidget(t)
        self.list = QListWidget()
        self.list.currentItemChanged.connect(self._on_select)
        lv.addWidget(self.list, 1)
        row = QHBoxLayout()
        b_new = QPushButton("+ New")
        b_new.clicked.connect(self._new_profile)
        b_dup = QPushButton("Copy")
        b_dup.clicked.connect(self._dup_profile)
        b_del = QPushButton("Delete")
        b_del.setObjectName("Danger")
        b_del.clicked.connect(self._del_profile)
        for b in (b_new, b_dup, b_del):
            row.addWidget(b)
        lv.addLayout(row)
        b_find = QPushButton("Find all servers in AWS")
        b_find.setToolTip("Adds every SQL Server (RDS) of your AWS accounts with its login secret - no passwords.")
        b_find.clicked.connect(self._find_servers)
        lv.addWidget(b_find)
        team = QHBoxLayout()                       # [2.7] share the server list with the team
        b_exp = QPushButton("Share with team ...")
        b_exp.setToolTip("Save mon_team.json: every server here + the AWS sign-in settings (no passwords). Put it next to "
                         "MON-Editor.exe on a shared folder - team members get all servers at start.")
        b_exp.clicked.connect(self._export_team)
        b_imp = QPushButton("Import team file ...")
        b_imp.clicked.connect(self._import_team)
        team.addWidget(b_exp)
        team.addWidget(b_imp)
        lv.addLayout(team)
        root.addWidget(left)

        # ---- right: form ----
        right = QWidget()
        right.setObjectName("Page")
        rv = QVBoxLayout(right)
        rv.setContentsMargins(24, 18, 24, 18)
        h = QLabel("Server profile")
        h.setObjectName("H1")
        rv.addWidget(h)
        sub = QLabel("Passwords are never saved. With AWS Secrets Manager the login is read at connect time "
                     "with your own AWS identity (SSO / profile) and kept in memory only.")
        sub.setObjectName("Muted")
        sub.setWordWrap(True)
        rv.addWidget(sub)

        form = QFormLayout()
        form.setLabelAlignment(Qt.AlignRight)
        form.setHorizontalSpacing(14)
        form.setVerticalSpacing(8)
        self.e_name = QLineEdit()
        self.e_host = QLineEdit()
        self.e_host.setPlaceholderText("ms-app-prod.xxxxxxxx.us-east-1.rds.amazonaws.com  (empty = 'host' from the secret)")
        self.e_port = QSpinBox()
        self.e_port.setRange(1, 65535)
        self.e_port.setValue(1433)
        self.e_db = QLineEdit("OPS")
        hp = QHBoxLayout()
        hp.addWidget(self.e_host, 1)
        hp.addWidget(QLabel("Port"))
        hp.addWidget(self.e_port)
        form.addRow("Name", self.e_name)
        form.addRow("Endpoint", hp)
        form.addRow("Database", self.e_db)

        self.c_auth = QComboBox()
        for k, v in AUTH_MODES.items():
            self.c_auth.addItem(v, k)
        self.c_auth.currentIndexChanged.connect(self._auth_changed)
        form.addRow("Login", self.c_auth)

        # secret block
        self.w_secret = QWidget()
        sf = QFormLayout(self.w_secret)
        sf.setContentsMargins(0, 0, 0, 0)
        sf.setLabelAlignment(Qt.AlignRight)
        self.e_secret = QLineEdit()
        self.e_secret.setPlaceholderText("secret name or ARN, e.g. rds!db-1a2b... or prod/sql/opsmon")
        b_browse = QPushButton("Browse...")
        b_browse.clicked.connect(self._browse_secrets)
        sr = QHBoxLayout()
        sr.addWidget(self.e_secret, 1)
        sr.addWidget(b_browse)
        self.c_profile = QComboBox()
        self.c_profile.setEditable(True)
        self.c_profile.addItem("")
        self.c_profile.addItems(aws_profiles())
        self.c_profile.lineEdit().setPlaceholderText("(default credential chain)")
        self.c_region = QComboBox()
        self.c_region.setEditable(True)
        self.c_region.addItems(REGIONS)
        b_test = QPushButton("Test secret")
        b_test.clicked.connect(self._test_secret)
        pr = QHBoxLayout()
        pr.addWidget(self.c_profile, 1)
        pr.addWidget(QLabel("Region"))
        pr.addWidget(self.c_region)
        pr.addWidget(b_test)
        sf.addRow("Secret", sr)
        sf.addRow("AWS profile", pr)
        form.addRow(self.w_secret)

        # sql block
        self.w_sql = QWidget()
        qf = QFormLayout(self.w_sql)
        qf.setContentsMargins(0, 0, 0, 0)
        qf.setLabelAlignment(Qt.AlignRight)
        self.e_user = QLineEdit()
        self.e_pwd = QLineEdit()
        self.e_pwd.setEchoMode(QLineEdit.Password)
        self.e_pwd.setPlaceholderText("not saved")
        qf.addRow("SQL login", self.e_user)
        qf.addRow("Password", self.e_pwd)
        form.addRow(self.w_sql)

        self.k_encrypt = QCheckBox("Encrypt connection (TLS)")
        self.k_trust = QCheckBox("Trust server certificate (RDS CA not in the Windows store)")
        self.c_driver = QComboBox()
        self.c_driver.addItem("(newest installed)", "")
        for d in installed_odbc_drivers():
            if "SQL Server" in d:
                self.c_driver.addItem(d, d)
        form.addRow("", self.k_encrypt)
        form.addRow("", self.k_trust)
        form.addRow("ODBC driver", self.c_driver)
        rv.addLayout(form)

        self.status = QLabel("")
        self.status.setObjectName("Muted")
        self.status.setWordWrap(True)
        self.status.setTextInteractionFlags(Qt.TextSelectableByMouse)
        rv.addWidget(self.status)
        rv.addStretch(1)

        btns = QHBoxLayout()
        btns.addStretch(1)
        b_save = QPushButton("Save profile")
        b_save.clicked.connect(self._save_profile)
        self.b_connect = QPushButton("Connect")
        self.b_connect.setObjectName("Primary")
        self.b_connect.setDefault(True)
        self.b_connect.clicked.connect(self._connect)
        b_cancel = QPushButton("Cancel")
        b_cancel.clicked.connect(self.reject)
        for b in (b_save, b_cancel, self.b_connect):
            btns.addWidget(b)
        rv.addLayout(btns)
        root.addWidget(right, 1)

        self._reload_list(cfg.last_profile)
        if not cfg.profiles:
            self._fill(ServerProfile(name="MS-APP-PROD"))

    # ---- profile list ----
    def _reload_list(self, select: str = "") -> None:
        self.list.blockSignals(True)
        self.list.clear()
        for p in self.cfg.profiles:
            it = QListWidgetItem(p.name)
            it.setToolTip(f"{p.host or '(host from secret)'}  -  {AUTH_MODES.get(p.auth, p.auth)}")
            self.list.addItem(it)
        self.list.blockSignals(False)
        names = [p.name for p in self.cfg.profiles]
        if names:
            self.list.setCurrentRow(names.index(select) if select in names else 0)

    def _on_select(self, cur, _prev=None) -> None:
        if cur is None:
            return
        p = self.cfg.profile(cur.text())
        if p:
            self._fill(p)

    def _fill(self, p: ServerProfile) -> None:
        self._editing_name = p.name if self.cfg.profile(p.name) else None
        self.e_name.setText(p.name)
        self.e_host.setText(p.host)
        self.e_port.setValue(int(p.port or 1433))
        self.e_db.setText(p.database or "OPS")
        self.c_auth.setCurrentIndex(max(0, self.c_auth.findData(p.auth)))
        self.e_secret.setText(p.secret_id)
        self.c_profile.setCurrentText(p.aws_profile)
        self.c_region.setCurrentText(p.aws_region or "us-east-1")
        self.e_user.setText(p.sql_user)
        self.e_pwd.clear()
        self.k_encrypt.setChecked(p.encrypt)
        self.k_trust.setChecked(p.trust_server_certificate)
        self.c_driver.setCurrentIndex(max(0, self.c_driver.findData(p.odbc_driver)))
        self._auth_changed()
        self.status.setText("")

    def _collect(self) -> ServerProfile:
        return ServerProfile(
            name=self.e_name.text().strip() or "Server",
            host=self.e_host.text().strip(),
            port=self.e_port.value(),
            database=self.e_db.text().strip() or "OPS",
            auth=self.c_auth.currentData(),
            secret_id=self.e_secret.text().strip(),
            aws_region=self.c_region.currentText().strip(),
            aws_profile=self.c_profile.currentText().strip(),
            sql_user=self.e_user.text().strip(),
            encrypt=self.k_encrypt.isChecked(),
            trust_server_certificate=self.k_trust.isChecked(),
            odbc_driver=self.c_driver.currentData() or "",
        )

    def _auth_changed(self) -> None:
        a = self.c_auth.currentData()
        self.w_secret.setVisible(a == AUTH_SECRET)
        self.w_sql.setVisible(a == AUTH_SQL)

    def _new_profile(self) -> None:
        self.list.clearSelection()
        self._fill(ServerProfile(name="New server"))
        self._editing_name = None
        self.e_name.setFocus()
        self.e_name.selectAll()

    def _dup_profile(self) -> None:
        p = copy.copy(self._collect())
        p.name = p.name + " (copy)"
        self._fill(p)
        self._editing_name = None

    def _del_profile(self) -> None:
        it = self.list.currentItem()
        if not it:
            return
        if QMessageBox.question(self, "Delete profile", f"Delete the saved profile '{it.text()}'?") == QMessageBox.Yes:
            self.cfg.remove(it.text())
            self.parent_save()
            self._reload_list()

    def _save_profile(self) -> ServerProfile:
        p = self._collect()
        other = self.cfg.profile(p.name)
        if other and p.name != self._editing_name:
            self.cfg.remove(p.name)
        self.cfg.upsert(p, self._editing_name)
        self._editing_name = p.name
        self.cfg.last_profile = p.name
        self.parent_save()
        self._reload_list(p.name)
        self.status.setText(f"Saved profile '{p.name}'.")
        return p

    def parent_save(self) -> None:
        cb = getattr(self.parent(), "save_config", None)
        if callable(cb):
            cb()

    def _export_team(self) -> None:
        from PySide6.QtWidgets import QFileDialog, QMessageBox
        from ..team import TEAM_FILE, export_team
        path, _ = QFileDialog.getSaveFileName(self, "Share with team", TEAM_FILE, "MON team file (*.json)")
        if not path:
            return
        try:
            d = export_team(self.cfg, path)
        except Exception as exc:
            QMessageBox.warning(self, "MON - team file", str(exc))
            return
        QMessageBox.information(self, "MON - team file", (
            f"Saved {len(d['servers'])} server(s)" + (", AWS sign-in settings" if d.get("aws_sso") else "")
            + f" to\n{path}\n\nNo passwords or tokens are in it. Put it next to MON-Editor.exe on a shared folder "
              "(or send it; team members use Import team file once). Keep it inside the company."))

    def _import_team(self) -> None:
        import json
        from PySide6.QtWidgets import QFileDialog, QMessageBox
        from ..team import apply_team, file_hash
        from pathlib import Path
        path, _ = QFileDialog.getOpenFileName(self, "Import team file", "", "MON team file (*.json)")
        if not path:
            return
        try:
            res = apply_team(self.cfg, json.loads(Path(path).read_text(encoding="utf-8")))
            self.cfg.team_hash, self.cfg.team_file = file_hash(Path(path)), path
        except Exception as exc:
            QMessageBox.warning(self, "MON - team file", str(exc))
            return
        cb = getattr(self.parent(), "save_config", None)
        if callable(cb):
            cb()
        self._reload_list(self.e_name.text().strip())
        QMessageBox.information(self, "MON - team file",
                                f"{len(res['added'])} server(s) added, {len(res['updated'])} updated, "
                                f"{res['aws_profiles']} AWS profile(s) created.\n\nPick a server and Connect - the first time a "
                                "browser page asks you to allow the AWS sign-in.")

    def _find_servers(self) -> None:
        win = self.parent()
        if not hasattr(win, "find_servers"):
            return
        if not self.cfg.aws_sources():
            p = self._collect()
            if p.auth == AUTH_SECRET and (p.aws_profile or p.secret_id):
                self._save_profile()          # its AWS profile / region becomes the account to search
        self.status.setText("Looking for SQL Servers in your AWS accounts ...")
        win.find_servers(on_done=lambda: (self._reload_list(self.e_name.text().strip()), self.status.setText("")))

    # ---- AWS ----
    def _browse_secrets(self) -> None:
        region, prof = self.c_region.currentText().strip(), self.c_profile.currentText().strip()
        self._set_busy(True, f"Listing secrets in {region} ...")

        def done(items):
            self._set_busy(False, "")
            if not items:
                self.status.setText("No secrets visible to this AWS identity in this region.")
                return
            labels = [f"{s['name']}   {('[' + s['owner'] + ']') if s['owner'] else ''}  {s['description'][:60]}" for s in items]
            choice, ok = QInputDialog.getItem(self, "AWS Secrets Manager", "Secret (names only, values are not read):",
                                              labels, 0, False)
            if ok and choice:
                self.e_secret.setText(items[labels.index(choice)]["name"])

        self._task = run_task(lambda: self.secrets.list_secrets(region, prof), done, self._fail)

    def _test_secret(self) -> None:
        p = self._collect()
        self._set_busy(True, "Reading the secret ...")

        def done(creds):
            self._set_busy(False, "")
            host = f", host {creds.host}" if creds.host else ""
            self.status.setText(f"OK - login '{creds.username}'{host}. Source: {creds.source}")

        self._task = run_task(lambda: self.secrets.get(p.secret_id, p.aws_region, p.aws_profile, force=True), done, self._fail)

    # ---- connect ----
    def _connect(self) -> None:
        p = self._collect()
        if p.auth == AUTH_SQL and not self.e_pwd.text():
            self.status.setText("Enter the password (it is not saved).")
            return
        pwd = self.e_pwd.text()
        self._set_busy(True, f"Connecting to {p.host or '(host from secret)'} ..."
                       + (" If your AWS sign-in expired, a browser page opens: confirm it." if p.auth == AUTH_SECRET else ""))

        def work():
            conn = Connector(p, self.secrets, typed_password=pwd)
            repo = MonRepository(conn)
            summary = repo.summary()
            return repo, summary

        def done(res):
            repo, summary = res
            self._set_busy(False, "")
            self.result_profile, self.result_repo, self.result_summary = p, repo, summary
            if self.cfg.profile(p.name) or self._editing_name:
                self.cfg.upsert(p, self._editing_name)
            else:
                self.cfg.profiles.append(p)
            self.cfg.last_profile = p.name
            self.parent_save()
            self.accept()

        self._task = run_task(work, done, self._fail)

    def _fail(self, msg: str) -> None:
        self._set_busy(False, "")
        hint = ""
        if "Invalid object name 'mon." in msg or "fn_Setting" in msg:
            hint = "\n\nOPS.mon is not installed in this database (or the login cannot see schema mon)."
        self.status.setText("<span style='color:#f85149'>" + _html(msg + hint) + "</span>")

    def _set_busy(self, busy: bool, text: str) -> None:
        self._busy = busy
        self.b_connect.setEnabled(not busy)
        self.setCursor(Qt.WaitCursor if busy else Qt.ArrowCursor)
        if text:
            self.status.setText(text)


def _html(s: str) -> str:
    return (s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace("\n", "<br>"))
