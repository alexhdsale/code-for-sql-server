"""[2.7] "Connect with AWS": the 3-step way in for anyone on the team - no AWS CLI, no admin rights, no typing of endpoints.

  1. Sign in to AWS (IAM Identity Center): an existing SSO profile on this PC, or just the start URL
     (https://<company>.awsapps.com/start) - a browser page asks you to Allow; MON Editor writes the AWS profiles.
  2. Find SQL Servers in the ticked accounts (Production / Stage / QA ...) with their Secrets Manager login.
  3. Pick a server: Connect (saved to your server list), or copy its connection string (ODBC / ADO.NET / sqlcmd),
     with the password hidden - or, deliberately, with it (the clipboard is cleared after 60 seconds).
"""
from __future__ import annotations

import re

from PySide6.QtCore import Qt, QTimer
from PySide6.QtGui import QGuiApplication
from PySide6.QtWidgets import (QComboBox, QDialog, QHBoxLayout, QLabel, QLineEdit, QListWidget, QListWidgetItem,
                               QMessageBox, QPlainTextEdit, QPushButton, QSplitter, QTableWidget, QTableWidgetItem,
                               QVBoxLayout, QWidget)

from ..config import AUTH_SECRET, ServerProfile
from .models import run_task

FORMATS = ("ODBC", "ADO.NET / SSMS", "sqlcmd")
SSO_PROFILE = "mon-sso"
MASK = "********"


def sso_profiles() -> list[str]:
    from ..aws_accounts import profile_settings
    from ..aws_secrets import aws_profiles
    out = []
    for p in aws_profiles():
        s = profile_settings(p)
        if s.get("sso_session") or s.get("sso_start_url"):
            out.append(p)
    return out


def ensure_sso_profile(start_url: str, sso_region: str, aws_path=None) -> str:
    """Write an sso-session + a base profile for a start URL (when this PC has none for it). Returns the profile name."""
    from ..aws_accounts import _read, config_file
    from ..team import TEAM_SESSION, _has_sso_for
    path = aws_path or config_file()
    session = _has_sso_for(start_url, path)
    cp = _read(path)
    lines = []
    if session is None:
        session = TEAM_SESSION
        lines.append(f"\n[sso-session {session}]\nsso_start_url = {start_url}\nsso_region = {sso_region}\n"
                     "sso_registration_scopes = sso:account:access\n# added by MON Editor (Connect with AWS)")
    for sec in cp.sections():                     # an existing profile of that sign-in is a good base
        if sec.startswith("profile ") and (cp[sec].get("sso_session") == session and session
                                           or cp[sec].get("sso_start_url", "").rstrip("/") == start_url.rstrip("/")):
            if not lines:
                return sec[len("profile "):]
    if not cp.has_section(f"profile {SSO_PROFILE}"):
        lines.append(f"\n[profile {SSO_PROFILE}]\n" + (f"sso_session = {session}\n" if session else
                                                        f"sso_start_url = {start_url}\nsso_region = {sso_region}\n")
                     + f"region = {sso_region}\n# added by MON Editor (Connect with AWS)")
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
    return SSO_PROFILE


def connection_string(fmt: str, host: str, port: int, database: str, user: str, password: str, driver: str = "",
                      trust: bool = True) -> str:
    def odbc(v):
        return "{" + str(v).replace("}", "}}") + "}"
    if fmt == "ADO.NET / SSMS":
        pw = password.replace("'", "''")
        return (f"Server=tcp:{host},{port};Database={database};User ID={user};Password='{pw}';Encrypt=True;"
                f"TrustServerCertificate={'True' if trust else 'False'};Application Name=MON Editor;")
    if fmt == "sqlcmd":
        pw = password.replace('"', '""')
        return f'sqlcmd -S tcp:{host},{port} -d {database} -U {user} -P "{pw}" -N -C'
    return (f"DRIVER={odbc(driver or 'ODBC Driver 18 for SQL Server')};SERVER=tcp:{host},{port};DATABASE={odbc(database)};"
            f"UID={odbc(user)};PWD={odbc(password)};Encrypt=yes;TrustServerCertificate={'yes' if trust else 'no'};")


def masked(text: str, password: str) -> str:
    return text.replace(password, MASK) if password else text


class AwsConnectDialog(QDialog):
    def __init__(self, win, auto: bool = False):
        super().__init__(win)
        from .pages import make_resizable
        self.auto = auto                   # [2.7.1] first start: sign in + find servers without clicks
        self.win = win
        self.servers = []                  # DiscoveredServer
        self.labels: dict[str, str] = {}
        self.creds = None                  # SqlCredentials of the selected server (memory only)
        self.setWindowTitle("MON - Connect with AWS")
        self.resize(1180, 720)
        make_resizable(self, 0.8)
        v = QVBoxLayout(self)
        info = QLabel("<b>1</b> Sign in to AWS &nbsp;→&nbsp; <b>2</b> Find SQL Servers &nbsp;→&nbsp; <b>3</b> Connect, or copy the "
                      "connection string. Logins come from AWS Secrets Manager; no password is typed or saved.")
        info.setWordWrap(True)
        v.addWidget(info)

        # ---- step 1 ----
        r1 = QHBoxLayout()
        r1.addWidget(QLabel("AWS sign-in"))
        self.c_sso = QComboBox()
        self.c_sso.setMinimumWidth(260)
        r1.addWidget(self.c_sso)
        r1.addWidget(QLabel("or start URL"))
        self.e_url = QLineEdit()
        self.e_url.setPlaceholderText("https://<company>.awsapps.com/start  (AWS access portal - ask any team member)")
        r1.addWidget(self.e_url, 2)
        self.e_region = QLineEdit("us-east-1")
        self.e_region.setMaximumWidth(110)
        self.e_region.setToolTip("Region of IAM Identity Center (sso_region)")
        r1.addWidget(self.e_region)
        self.b_sign = QPushButton("1. Sign in + list accounts")
        self.b_sign.setObjectName("Primary")
        self.b_sign.clicked.connect(self.sign_in)
        r1.addWidget(self.b_sign)
        v.addLayout(r1)

        # ---- step 2 ----
        mid = QSplitter(Qt.Horizontal)
        left = QWidget()
        lv = QVBoxLayout(left)
        lv.setContentsMargins(0, 0, 0, 0)
        lv.addWidget(QLabel("AWS accounts (tick where to look)"))
        self.accounts = QListWidget()
        lv.addWidget(self.accounts, 1)
        self.b_find = QPushButton("2. Find SQL Servers")
        self.b_find.setObjectName("Primary")
        self.b_find.clicked.connect(self.find)
        lv.addWidget(self.b_find)
        mid.addWidget(left)
        right = QWidget()
        rv = QVBoxLayout(right)
        rv.setContentsMargins(0, 0, 0, 0)
        self.e_filter = QLineEdit()
        self.e_filter.setPlaceholderText("filter servers ...")
        self.e_filter.textChanged.connect(self._filter)
        rv.addWidget(self.e_filter)
        self.table = QTableWidget(0, 7)
        self.table.setHorizontalHeaderLabels(["Server", "Account", "Endpoint", "Port", "Login secret", "OPS.mon label", "Note"])
        self.table.setSelectionBehavior(QTableWidget.SelectRows)
        self.table.setSelectionMode(QTableWidget.SingleSelection)
        self.table.setEditTriggers(QTableWidget.NoEditTriggers)
        self.table.horizontalHeader().setStretchLastSection(True)
        self.table.itemSelectionChanged.connect(self._picked)
        self.table.doubleClicked.connect(lambda _i: self.connect_now())
        rv.addWidget(self.table, 1)
        mid.addWidget(right)
        mid.setSizes([300, 880])
        v.addWidget(mid, 1)

        # ---- step 3 ----
        r3 = QHBoxLayout()
        r3.addWidget(QLabel("3. Connection string"))
        self.c_fmt = QComboBox()
        self.c_fmt.addItems(FORMATS)
        self.c_fmt.currentIndexChanged.connect(self._show)
        r3.addWidget(self.c_fmt)
        self.e_db = QLineEdit("OPS")
        self.e_db.setMaximumWidth(140)
        self.e_db.setToolTip("Database in the connection string")
        self.e_db.textChanged.connect(self._show)
        r3.addWidget(QLabel("Database"))
        r3.addWidget(self.e_db)
        r3.addStretch(1)
        self.b_copy = QPushButton("Copy (password hidden)")
        self.b_copy.clicked.connect(lambda: self.copy(False))
        self.b_copy_pw = QPushButton("Copy with password ...")
        self.b_copy_pw.setToolTip("Puts the real password on the clipboard for 60 seconds (then it is cleared)")
        self.b_copy_pw.clicked.connect(lambda: self.copy(True))
        self.b_conn = QPushButton("Connect")
        self.b_conn.setObjectName("Primary")
        self.b_conn.clicked.connect(self.connect_now)
        for b in (self.b_copy, self.b_copy_pw, self.b_conn):
            b.setEnabled(False)
            r3.addWidget(b)
        v.addLayout(r3)
        self.cs = QPlainTextEdit()
        self.cs.setReadOnly(True)
        self.cs.setMaximumHeight(70)
        v.addWidget(self.cs)
        self.status = QLabel("")
        self.status.setObjectName("Muted")
        self.status.setWordWrap(True)
        v.addWidget(self.status)
        self._load_start()
        if auto:
            QTimer.singleShot(300, self._auto_start)

    def _auto_start(self) -> None:
        if self.c_sso.currentData():
            self.status.setText("First start: signing in to AWS and looking for your SQL Servers ...")
            self.sign_in()
        elif self.accounts.count():
            self.auto = False
            self.find()

    # ---------------------------------------------------------------------------------------------
    def _load_start(self) -> None:
        profs = sso_profiles()
        self.c_sso.addItem("(new sign-in: start URL)", "")
        for p in profs:
            self.c_sso.addItem(p, p)
        base = self.win._sso_base_profile() if hasattr(self.win, "_sso_base_profile") else ""
        if base and self.c_sso.findData(base) >= 0:
            self.c_sso.setCurrentIndex(self.c_sso.findData(base))
        elif profs:
            self.c_sso.setCurrentIndex(1)
        self._fill_accounts(self.win.cfg.aws_accounts)
        self.status.setText("Accounts from your last sign-in are listed - press 2 to search them, or 1 to sign in again."
                            if self.win.cfg.aws_accounts else
                            "Pick your AWS sign-in (or paste the AWS access portal URL) and press 1.")

    def _fill_accounts(self, accounts: list[dict]) -> None:
        self.accounts.clear()
        for a in accounts:
            it = QListWidgetItem(f"{a.get('account_name') or a.get('account_id')}  ({a.get('account_id')}, {a.get('role') or '?'})")
            it.setData(Qt.UserRole, a)
            it.setFlags(it.flags() | Qt.ItemIsUserCheckable)
            it.setCheckState(Qt.Checked if a.get("enabled", True) and a.get("profile") else Qt.Unchecked)
            self.accounts.addItem(it)

    def _busy(self, on: bool, text: str = "") -> None:
        for b in (self.b_sign, self.b_find):
            b.setEnabled(not on)
        if text:
            self.status.setText(text)

    def sign_in(self) -> None:
        from ..aws_accounts import sync_accounts
        from ..aws_secrets import sso_login
        base = self.c_sso.currentData() or ""
        url = self.e_url.text().strip()
        if url:
            if not re.match(r"^https://\S+", url):
                QMessageBox.information(self, "MON - AWS", "The start URL looks like https://<company>.awsapps.com/start")
                return
            base = ensure_sso_profile(url, self.e_region.text().strip() or "us-east-1")
        if not base:
            QMessageBox.information(self, "MON - AWS", "Paste the AWS access portal URL (https://<company>.awsapps.com/start) - "
                                                       "it is the page you open to sign in to AWS. Any team member has it.")
            return
        self._busy(True, "Signing in to AWS ... a browser page opens: confirm the code and press Allow.")

        def done(accs):
            self._busy(False)
            self.win._store_accounts(accs)
            self._fill_accounts(self.win.cfg.aws_accounts)
            self.status.setText(f"{len(accs)} AWS account(s). Untick the ones you do not need, then press 2.")
            if self.auto:                  # [2.7.1] go straight on to the servers
                self.auto = False
                self.find()

        def fail(e):
            self._busy(False)
            self.status.setText("AWS sign-in failed: " + e.splitlines()[0])
            QMessageBox.warning(self, "MON - AWS sign-in", e)

        self.win._tasks.append(run_task(lambda: sync_accounts(base, login_fn=sso_login), done, fail))

    def _checked_sources(self) -> list[tuple[str, str]]:
        out = []
        for i in range(self.accounts.count()):
            it = self.accounts.item(i)
            a = it.data(Qt.UserRole)
            a["enabled"] = it.checkState() == Qt.Checked
            if a["enabled"] and a.get("profile"):
                out.append((a["profile"], a.get("region") or "us-east-1"))
        return out

    def find(self) -> None:
        from ..discovery import discover_all
        srcs = self._checked_sources()
        self.win.save_config()
        if not srcs:
            QMessageBox.information(self, "MON - AWS", "Tick at least one AWS account (press 1 to sign in first).")
            return
        secrets = self.win.secrets
        self._busy(True, f"Looking for SQL Servers in {len(srcs)} account(s) ...")

        def done(res):
            self._busy(False)
            self.servers, self.labels = res["servers"], res["labels"]
            self._fill_table()
            err = res.get("errors") or []
            self.status.setText(f"{len(self.servers)} SQL Server(s) found" + (f"; {len(err)} account(s) failed: "
                                + "; ".join(e[:160] for e in err) if err else ".") + " Pick one.")

        def fail(e):
            self._busy(False)
            QMessageBox.warning(self, "MON - Find servers", e)

        self.win._tasks.append(run_task(lambda: discover_all(srcs, secrets), done, fail))

    def _fill_table(self) -> None:
        self.table.setRowCount(0)
        for d in sorted(self.servers, key=lambda x: (self.win.cfg.environment_of(x.aws_profile), x.instance_id)):
            r = self.table.rowCount()
            self.table.insertRow(r)
            vals = [self.labels.get(d.instance_id) or d.instance_id.upper(), self.win.cfg.environment_of(d.aws_profile)
                    or d.aws_profile, d.host, str(d.port), d.secret_id or "(no secret found)", self.labels.get(d.instance_id, ""),
                    d.note]
            for c, val in enumerate(vals):
                it = QTableWidgetItem(str(val or ""))
                it.setData(Qt.UserRole, d)
                self.table.setItem(r, c, it)
        self.table.resizeColumnsToContents()
        self._filter(self.e_filter.text())

    def _filter(self, text: str) -> None:
        t = text.lower().strip()
        for r in range(self.table.rowCount()):
            row = " ".join(self.table.item(r, c).text().lower() for c in range(self.table.columnCount()) if self.table.item(r, c))
            self.table.setRowHidden(r, bool(t) and t not in row)

    def selected(self):
        rows = self.table.selectionModel().selectedRows()
        return self.table.item(rows[0].row(), 0).data(Qt.UserRole) if rows else None

    def _picked(self) -> None:
        d = self.selected()
        self.creds = None
        for b in (self.b_copy, self.b_copy_pw, self.b_conn):
            b.setEnabled(False)
        self.cs.clear()
        if not d:
            return
        if not d.secret_id:
            self.cs.setPlainText(f"No login secret found for {d.instance_id} ({d.note or 'ask for one'}).")
            return
        secrets = self.win.secrets
        self.status.setText(f"Reading the login of {d.instance_id} from AWS Secrets Manager ...")

        def done(creds):
            if self.selected() is not d:
                return
            self.creds = creds
            for b in (self.b_copy, self.b_copy_pw, self.b_conn):
                b.setEnabled(True)
            self._show()
            self.status.setText(f"Login {creds.username} from secret {d.secret_id}. Connect, or copy the connection string.")

        def fail(e):
            self.status.setText("Could not read the secret: " + e.splitlines()[0])

        self.win._tasks.append(run_task(lambda: secrets.get(d.secret_id, d.aws_region, d.aws_profile), done, fail))

    def _text(self, with_password: bool) -> str:
        d, c = self.selected(), self.creds
        if not d or not c:
            return ""
        from ..db import pick_driver
        try:
            driver = pick_driver("")
        except Exception:
            driver = "ODBC Driver 18 for SQL Server"
        txt = connection_string(self.c_fmt.currentText(), d.host or c.host, d.port or c.port or 1433,
                                self.e_db.text().strip() or "OPS", c.username, c.password, driver)
        return txt if with_password else masked(txt, c.password)

    def _show(self) -> None:
        self.cs.setPlainText(self._text(False))

    def copy(self, with_password: bool) -> None:
        if with_password and QMessageBox.question(
                self, "MON - copy with password",
                "Copy the connection string WITH the real password?\n\nIt stays on the clipboard for 60 seconds. "
                "Do not paste it into mail, chat or files.") != QMessageBox.Yes:
            return
        txt = self._text(with_password)
        cb = QGuiApplication.clipboard()
        cb.setText(txt)
        if with_password:
            QTimer.singleShot(60000, lambda: cb.text() == txt and cb.clear())
        self.status.setText("Copied" + (" - clipboard is cleared in 60 seconds." if with_password else " (password hidden)."))

    def connect_now(self) -> None:
        d = self.selected()
        if not d or not d.secret_id:
            return
        cfg = self.win.cfg
        name = self.labels.get(d.instance_id) or d.instance_id.upper()
        same = next((p for p in cfg.profiles if p.rds_instance and p.rds_instance.lower() == d.instance_id.lower()), None)
        if same is None:
            same = ServerProfile(name=name if not cfg.profile(name) else f"{name} ({d.aws_profile})", host=d.host, port=d.port,
                                 auth=AUTH_SECRET, secret_id=d.secret_id, aws_profile=d.aws_profile, aws_region=d.aws_region,
                                 rds_instance=d.instance_id, discovered=True,
                                 environment=cfg.environment_of(d.aws_profile))
            cfg.profiles.append(same)
        else:
            same.host, same.secret_id, same.aws_profile = same.host or d.host, same.secret_id or d.secret_id, same.aws_profile or d.aws_profile
        cfg.last_profile = same.name
        self.win.save_config()
        self.win._fill_profiles()
        i = self.win.c_server.findData(same.name)
        if i >= 0:
            self.win.c_server.setCurrentIndex(i)
        self.accept()
        QTimer.singleShot(100, self.win.connect_server)
