"""MON Editor main window - same layout as the PowerShell MON Check Editor.

Connection bar  : Server | Login (AWS secret / SQL / Windows) | Trust certificate | Connect   (+ Profiles...)
Action bar      : Filter | Check selected | Uncheck selected | Discard changes | Refresh (F5) | APPLY (n)
Tabs            : Databases | Server checks | Settings | Backup retention | Ola CommandLog | Emails | Change log
                  + Issues | Overview (new in the Python version)
Status bar      : status text + legend  ON (green) / OFF (red) / n/a (grey) / ON * (orange frame = changed, not applied)
"""
from __future__ import annotations

import datetime as dt
import sys
from decimal import Decimal, InvalidOperation

from PySide6.QtCore import QByteArray, Qt, QTimer
from PySide6.QtGui import QAction, QColor, QIcon, QKeySequence, QPainter, QPixmap
from PySide6.QtWidgets import (QAbstractItemView, QApplication, QCheckBox, QComboBox, QDialog, QFrame, QGridLayout,
                               QHBoxLayout, QHeaderView, QInputDialog, QLabel, QLineEdit, QMainWindow, QMessageBox,
                               QPlainTextEdit, QPushButton, QSplitter, QTableView, QTabWidget, QVBoxLayout, QWidget)

from .. import APP_NAME, MIN_MON_VERSION, __version__
from ..aws_accounts import profile_settings, sync_accounts
from ..aws_secrets import SecretProvider, SsoLoginRequired, aws_profiles, sso_login
from ..config import (AUTH_MODES, AUTH_SECRET, AUTH_SQL, AppConfig, ServerProfile, load_config, merge_discovered,
                      save_config)
from ..discovery import discover_all
from ..db import DB_BIT_COLUMNS, EDITABLE, ChangeSet, Connector, MonRepository, ResultSet, to_text
from .connect_dialog import ConnectDialog
from .models import EditableModel, FilterProxy, PillDelegate, ResultModel, run_task
from .pages import AccountsDialog, FleetPage, RunbooksPage, DdlPage, DeployPage, DoctorPage, DriftPage, EmailTools, HelpPage, ReportsPage, SecretDialog
from ..db import DbError
from ..features import IMPORTANT_SETTINGS, installer_version, ver_tuple
from .theme import palette, stylesheet

# tab order = the PowerShell editor, then the two new pages
TABS = ["Databases", "Server checks", "Settings", "Backup retention", "Ola CommandLog", "Emails", "Change log",
        "Issues", "Overview", "Reports", "Runbooks", "Fleet", "Config drift", "DDL changes", "Deploy SQL", "Doctor", "Help"]
NEEDS_MON = {"Databases", "Server checks", "Settings", "Backup retention", "Ola CommandLog", "Emails", "Change log",
             "Issues", "Overview", "DDL changes", "Config drift"}
MON_MISSING = ("Invalid object name 'mon.", "mon.fn_Setting", "Cannot find either column \"mon\"")

DB_HEADERS = {"database_name": "Database", "recovery_model": "Recovery", "state": "State",
              "retention_days": "Retention target (d)", "storage_retention_days": "Storage policy (d)",
              "notes": "Notes", "last_checkdb": "Last good CHECKDB", "checkdb_source": "CHECKDB source",
              "modified_utc": "Modified (UTC)", "modified_by": "Modified by"}


def _no_login(profile: str) -> None:
    """Start-up search never opens a browser."""
    raise SsoLoginRequired("AWS sign-in expired (start-up search does not open the browser).", profile)


def _fmt_age(utc, now_utc) -> str:
    if utc is None or now_utc is None:
        return "never"
    secs = int((now_utc - utc).total_seconds())
    if secs < 90:
        return "just now" if secs < 0 else f"{secs}s ago"
    if secs < 5400:
        return f"{secs // 60} min ago"
    if secs < 172800:
        return f"{secs // 3600} h ago"
    return f"{secs // 86400} d ago"


def _bool_setting(v) -> bool:
    return str(v).strip() in ("1", "true", "True", "yes")


def _ver_tuple(v: str) -> tuple:
    out = []
    for part in (str(v).split() or ["0"])[0].split("."):
        try:
            out.append(int(part))
        except ValueError:
            out.append(0)
    return tuple(out + [0] * (3 - len(out)))


def app_icon(color: str = "#2563EB") -> QIcon:
    pm = QPixmap(64, 64)
    pm.fill(Qt.transparent)
    p = QPainter(pm)
    p.setRenderHint(QPainter.Antialiasing)
    p.setBrush(QColor(color))
    p.setPen(Qt.NoPen)
    p.drawRoundedRect(4, 4, 56, 56, 14, 14)
    p.setPen(QColor("#ffffff"))
    f = p.font()
    f.setBold(True)
    f.setPointSize(20)
    p.setFont(f)
    p.drawText(pm.rect(), Qt.AlignCenter, "M")
    p.end()
    return QIcon(pm)


def make_table(selection_rows: bool = True, read_only: bool = False) -> QTableView:
    t = QTableView()
    t.setAlternatingRowColors(True)
    t.setSortingEnabled(True)
    t.setWordWrap(False)
    t.verticalHeader().setVisible(False)
    t.verticalHeader().setDefaultSectionSize(28)
    t.horizontalHeader().setStretchLastSection(True)
    t.horizontalHeader().setHighlightSections(False)
    t.horizontalHeader().setSectionResizeMode(QHeaderView.Interactive)
    t.setSelectionBehavior(QAbstractItemView.SelectRows if selection_rows else QAbstractItemView.SelectItems)
    t.setSelectionMode(QAbstractItemView.ExtendedSelection)
    t.setEditTriggers(QAbstractItemView.NoEditTriggers if read_only else
                      (QAbstractItemView.DoubleClicked | QAbstractItemView.EditKeyPressed | QAbstractItemView.AnyKeyPressed))
    return t


def fit_columns(t: QTableView, max_width: int = 420) -> None:
    t.resizeColumnsToContents()
    h = t.horizontalHeader()
    for i in range(h.count()):
        if h.sectionSize(i) > max_width:
            h.resizeSection(i, max_width)


class ResultGrid(QWidget):
    """Section title + read-only filterable table (the PowerShell 'split grid' half)."""

    def __init__(self, title: str, p, parent=None):
        super().__init__(parent)
        v = QVBoxLayout(self)
        v.setContentsMargins(0, 0, 0, 0)
        v.setSpacing(2)
        self.title = QLabel(title)
        self.title.setObjectName("Section")
        v.addWidget(self.title)
        self.model = ResultModel(p)
        self.proxy = FilterProxy()
        self.proxy.setSourceModel(self.model)
        self.table = make_table(read_only=True)
        self.table.setModel(self.proxy)
        v.addWidget(self.table, 1)

    def load(self, rs: ResultSet | None) -> None:
        self.model.load(rs or ResultSet([], []))
        fit_columns(self.table, 380)


def split(orientation, *widgets) -> QSplitter:
    s = QSplitter(orientation)
    for w in widgets:
        s.addWidget(w)
    s.setHandleWidth(8)
    s.setChildrenCollapsible(False)
    return s


class MainWindow(QMainWindow):
    def __init__(self, cfg: AppConfig):
        super().__init__()
        self.cfg = cfg
        self.p = palette(cfg.theme)
        self.secrets = SecretProvider()
        self.repo: MonRepository | None = None
        self.profile: ServerProfile | None = None
        self.summary: dict = {}
        self.changes = ChangeSet()
        self.settings_rs = ResultSet([], [])
        self.catalog: dict[str, dict] = {}
        self.loaded: set[str] = set()
        self._tasks = []
        self.setWindowTitle(f"{APP_NAME} {__version__} - OPS.mon")
        self.setWindowIcon(app_icon())
        self.resize(1500, 900)
        if cfg.window_geometry:
            try:
                self.restoreGeometry(QByteArray.fromBase64(cfg.window_geometry.encode()))
            except Exception:
                pass
        self._build()
        self.apply_theme()
        self._fill_profiles()

    # ==========================================================================================
    #  Layout
    # ==========================================================================================
    def _bar(self) -> tuple[QFrame, QHBoxLayout]:
        f = QFrame()
        f.setObjectName("ToolBar")
        h = QHBoxLayout(f)
        h.setContentsMargins(10, 7, 10, 7)
        h.setSpacing(6)
        return f, h

    def _build(self) -> None:
        central = QWidget()
        v = QVBoxLayout(central)
        v.setContentsMargins(0, 0, 0, 0)
        v.setSpacing(0)

        # ---- connection bar ----
        top, t = self._bar()
        t.addWidget(QLabel("Server"))
        self.c_server = QComboBox()
        self.c_server.setEditable(True)
        self.c_server.setMinimumWidth(380)
        self.c_server.lineEdit().setPlaceholderText("saved profile, or ms-app-prod.xxxx.us-east-1.rds.amazonaws.com")
        self.c_server.currentIndexChanged.connect(self._profile_picked)
        t.addWidget(self.c_server, 3)
        t.addWidget(QLabel("Login"))
        self.c_auth = QComboBox()
        for k, label in AUTH_MODES.items():
            self.c_auth.addItem(label, k)
        self.c_auth.currentIndexChanged.connect(self._auth_changed)
        t.addWidget(self.c_auth)
        self.e_login = QLineEdit()
        self.e_login.setMinimumWidth(160)
        t.addWidget(self.e_login, 2)
        self.l_pwd = QLabel("Password")
        t.addWidget(self.l_pwd)
        self.e_pwd = QLineEdit()
        self.e_pwd.setEchoMode(QLineEdit.Password)
        self.e_pwd.setPlaceholderText("not saved")
        self.e_pwd.setMaximumWidth(170)
        self.e_pwd.returnPressed.connect(self.connect_server)
        t.addWidget(self.e_pwd)
        self.k_trust = QCheckBox("Trust server certificate")
        self.k_trust.setChecked(True)
        t.addWidget(self.k_trust)
        self.b_connect = QPushButton("Connect")
        self.b_connect.setObjectName("Primary")
        self.b_connect.clicked.connect(self.connect_server)
        t.addWidget(self.b_connect)
        b_prof = QPushButton("Profiles...")
        b_prof.setToolTip("Edit saved servers: endpoint, port, database, AWS profile / region, ODBC driver")
        b_prof.clicked.connect(self.open_profiles)
        t.addWidget(b_prof)
        self.b_aws = QPushButton("Connect with AWS ...")      # [2.7] sign in -> find -> connect / connection string
        self.b_aws.setObjectName("Primary")
        self.b_aws.setToolTip("For everyone on the team: sign in to AWS (browser, no AWS CLI needed), pick a SQL Server of "
                              "Production / Stage / QA, then Connect or copy its connection string. Logins come from "
                              "AWS Secrets Manager - nothing to type, nothing saved.")
        self.b_aws.clicked.connect(self.open_aws_connect)
        t.addWidget(self.b_aws)
        self.b_find = QPushButton("Find servers")
        self.b_find.setToolTip("Find every SQL Server (RDS) in your AWS accounts and its login secret; adds them to the "
                               "server list. No passwords are asked or saved.")
        self.b_find.clicked.connect(lambda: self.find_servers())
        t.addWidget(self.b_find)
        self.b_accounts = QPushButton("AWS accounts...")
        self.b_accounts.setToolTip("Production, Stage, QA, Dev ...: every AWS account your SSO sign-in can open. "
                                   "Find servers searches the ticked ones.")
        self.b_accounts.clicked.connect(self.open_accounts)
        t.addWidget(self.b_accounts)
        self.b_secret = QPushButton("Secret...")
        self.b_secret.setToolTip("Re-read this server's login from AWS Secrets Manager (after a rotation / expiry), "
                                 "see when it changed, copy the password for SSMS")
        self.b_secret.clicked.connect(self.open_secret)
        t.addWidget(self.b_secret)
        self.b_theme = QPushButton("◐")
        self.b_theme.setObjectName("Flat")
        self.b_theme.setToolTip("Light / dark theme")
        self.b_theme.clicked.connect(self.toggle_theme)
        t.addWidget(self.b_theme)
        v.addWidget(top)

        # ---- action bar ----
        bar, b = self._bar()
        b.addWidget(QLabel("Filter"))
        self.e_filter = QLineEdit()
        self.e_filter.setClearButtonEnabled(True)
        self.e_filter.setMaximumWidth(240)
        self.e_filter.textChanged.connect(self._apply_filter)
        b.addWidget(self.e_filter)
        b.addSpacing(10)
        self.b_on = QPushButton("Check selected")
        self.b_on.setToolTip("Set every selected badge to ON (select cells with the mouse, Shift / Ctrl for ranges)")
        self.b_on.clicked.connect(lambda: self._bulk(True))
        self.b_off = QPushButton("Uncheck selected")
        self.b_off.setToolTip("Set every selected badge to OFF")
        self.b_off.clicked.connect(lambda: self._bulk(False))
        self.b_discard = QPushButton("Discard changes")
        self.b_discard.clicked.connect(self.discard_changes)
        self.b_refresh = QPushButton("Refresh  (F5)")
        self.b_refresh.clicked.connect(lambda: self.refresh(force=True))
        self.b_apply = QPushButton("APPLY")
        self.b_apply.setObjectName("Primary")
        self.b_apply.setMinimumWidth(120)
        self.b_apply.setToolTip("Write all changes in one transaction (Ctrl+S). Disabled checks close their open issues immediately.")
        self.b_apply.clicked.connect(self.apply_changes)
        for w in (self.b_on, self.b_off, self.b_discard, self.b_refresh):
            b.addWidget(w)
        b.addSpacing(10)
        b.addWidget(self.b_apply)
        b.addStretch(1)
        self.b_upgrade = QPushButton("")
        self.b_upgrade.setObjectName("Primary")
        self.b_upgrade.setToolTip("The OPS.mon installer built into this MON Editor is newer than the server's: "
                                  "click to see both versions, the generated script, and deploy it")
        self.b_upgrade.clicked.connect(lambda: self.p_doctor.install())
        self.b_upgrade.hide()
        b.addWidget(self.b_upgrade)
        self.server_chip = QLabel("")
        self.server_chip.setObjectName("Chip")
        self.server_chip.hide()
        b.addWidget(self.server_chip)
        v.addWidget(bar)

        # ---- tabs ----
        host = QWidget()
        host.setObjectName("Page")
        hv = QVBoxLayout(host)
        hv.setContentsMargins(8, 8, 8, 4)
        self.tabs = QTabWidget()
        self.tabs.setDocumentMode(False)
        hv.addWidget(self.tabs)
        v.addWidget(host, 1)
        self.setCentralWidget(central)

        self._build_databases()
        self._build_server_checks()
        self._build_settings()
        self._build_retention()
        self._build_ola()
        self._build_emails()
        self._build_changelog()
        self._build_issues()
        self._build_overview()
        self.p_reports = ReportsPage(self)
        self._tab("Reports", self.p_reports)
        self.p_runbooks = RunbooksPage(self)
        self._tab("Runbooks", self.p_runbooks)
        self.p_fleet = FleetPage(self)
        self._tab("Fleet", self.p_fleet)
        self.p_drift = DriftPage(self)
        self._tab("Config drift", self.p_drift)
        self.p_ddl = DdlPage(self)
        self._tab("DDL changes", self.p_ddl)
        self.p_deploy = DeployPage(self)
        self._tab("Deploy SQL", self.p_deploy)
        self.p_doctor = DoctorPage(self)
        self._tab("Doctor", self.p_doctor)
        self.p_help = HelpPage(self)
        self._tab("Help", self.p_help)
        self.catalog_rs = ResultSet([], [])
        self.tabs.currentChanged.connect(self._tab_changed)

        # ---- status bar with legend ----
        sb = self.statusBar()
        self.status_text = QLabel("Not connected.")
        sb.addWidget(self.status_text, 1)
        self.legend = QLabel("")
        sb.addPermanentWidget(self.legend)
        self.b_version = QPushButton(f"MON Editor {__version__}")     # [2.7] version always visible; click = about / update
        self.b_version.setObjectName("Flat")
        self.b_version.setToolTip("Version of this MON Editor and of the OPS.mon installer inside it - click for details")
        self.b_version.clicked.connect(self.show_about)
        sb.addPermanentWidget(self.b_version)

        for keys, fn in (("F5", lambda: self.refresh(force=True)), ("Ctrl+S", self.apply_changes),
                         ("F9", lambda: self.p_deploy.deploy() if TABS[self.tabs.currentIndex()] == "Deploy SQL" else None),
                         ("F1", lambda: self.tabs.setCurrentIndex(TABS.index("Help")))):
            a = QAction(self)
            a.setShortcut(QKeySequence(keys))
            a.triggered.connect(fn)
            self.addAction(a)
        self._auth_changed()
        self._update_pending()

    def _tab(self, title: str, widget: QWidget) -> None:
        self.tabs.addTab(widget, title)

    # ---- Databases ----
    def _build_databases(self) -> None:
        w = QWidget()
        v = QVBoxLayout(w)
        v.setContentsMargins(6, 6, 6, 6)
        self.db_banner = QLabel("")
        self.db_banner.setObjectName("Banner")
        self.db_banner.setWordWrap(True)
        self.db_banner.hide()
        v.addWidget(self.db_banner)
        self.m_db = EditableModel("db", "database_name", EDITABLE["db"], DB_BIT_COLUMNS, self.changes, self.p,
                                  headers=dict(DB_HEADERS))
        self.m_db.changed.connect(self._update_pending)
        self.m_db.rejected.connect(self._reject_msg)
        self.m_db.row_readonly = self._db_state_override
        self.px_db = FilterProxy()
        self.px_db.setSourceModel(self.m_db)
        self.px_db.setFilterKeyColumn(0)
        self.t_db = make_table(selection_rows=False)
        self.t_db.setModel(self.px_db)
        self.t_db.setItemDelegate(PillDelegate(self.p, self.t_db))
        v.addWidget(self.t_db, 1)
        self._tab("Databases", w)

    # ---- Server checks ----
    def _build_server_checks(self) -> None:
        self.m_srv = EditableModel("server", "check_code", EDITABLE["server"], ["is_enabled"], self.changes, self.p,
                                   headers={"check_code": "Code", "display_name": "Check", "is_enabled": "Enabled",
                                            "threshold_info": "Tuned by", "modified_utc": "Modified (UTC)",
                                            "modified_by": "Modified by"})
        self.m_srv.changed.connect(self._update_pending)
        self.m_srv.row_readonly = self._server_row_override
        self.px_srv = FilterProxy()
        self.px_srv.setSourceModel(self.m_srv)
        self.t_srv = make_table(selection_rows=False)
        self.t_srv.setModel(self.px_srv)
        self.t_srv.setItemDelegate(PillDelegate(self.p, self.t_srv))
        self._tab("Server checks", self.t_srv)

    # ---- Settings ----
    def _build_settings(self) -> None:
        w = QWidget()
        v = QVBoxLayout(w)
        v.setContentsMargins(6, 6, 6, 6)
        row = QHBoxLayout()
        row.addWidget(QLabel("Category"))
        self.c_cat = QComboBox()
        self.c_cat.addItem("All categories", "")
        self.c_cat.currentIndexChanged.connect(self._apply_filter)
        row.addWidget(self.c_cat)
        hint = QLabel("Double-click a value to edit. Values are checked against their type (bit / int / decimal).")
        hint.setObjectName("Muted")
        row.addWidget(hint)
        row.addStretch(1)
        v.addLayout(row)
        self.m_set = EditableModel("settings", "setting_name", EDITABLE["settings"], [], self.changes, self.p,
                                   version_col=None,
                                   headers={"setting_name": "Setting", "setting_value": "Value", "value_type": "Type",
                                            "modified_utc": "Modified (UTC)", "modified_by": "Modified by"})
        self.m_set.changed.connect(self._update_pending)
        self.m_set.changed.connect(self._sync_global_switches)
        self.m_set.rejected.connect(self._reject_msg)
        self.m_set.validator = self._validate_setting
        self.px_set = FilterProxy()
        self.px_set.setSourceModel(self.m_set)
        self.t_set = make_table()
        self.t_set.setModel(self.px_set)
        v.addWidget(self.t_set, 1)
        self._tab("Settings", w)

    # ---- Backup retention (two grids, as in PowerShell) ----
    def _build_retention(self) -> None:
        w = QWidget()
        v = QVBoxLayout(w)
        v.setContentsMargins(6, 6, 6, 6)
        row = QHBoxLayout()
        self.k_live = QCheckBox("Live from msdb / RDS (slower; otherwise the daily snapshot)")
        row.addWidget(self.k_live)
        row.addStretch(1)
        v.addLayout(row)
        self.g_retsum = ResultGrid("Totals per backup type (files made / on storage / policy)", self.p)
        self.g_ret = ResultGrid("Per database and type (opens from the daily snapshot; F5 with 'Live' = live from msdb)", self.p)
        v.addWidget(split(Qt.Vertical, self.g_retsum, self.g_ret), 1)
        self._tab("Backup retention", w)

    # ---- Ola CommandLog (note + 2 x 2 grids) ----
    def _build_ola(self) -> None:
        w = QWidget()
        v = QVBoxLayout(w)
        v.setContentsMargins(6, 6, 6, 6)
        self.ola_note = QLabel("")
        self.ola_note.setObjectName("OlaNote")
        self.ola_note.setWordWrap(True)
        v.addWidget(self.ola_note)
        self.g_ola = ResultGrid("Commands per type (30 days)", self.p)
        self.g_olafail = ResultGrid("Commands with errors (CORRUPTION FOUND / FAILED / SKIPPED)", self.p)
        self.g_oladb = ResultGrid("Last successful CHECKDB / FULL / DIFF / LOG per database (all imported history)", self.p)
        self.g_olasrc = ResultGrid("Where dbo.CommandLog was found", self.p)
        v.addWidget(split(Qt.Horizontal, split(Qt.Vertical, self.g_ola, self.g_olafail),
                          split(Qt.Vertical, self.g_oladb, self.g_olasrc)), 1)
        self._tab("Ola CommandLog", w)

    # ---- Emails (2 x 2 grids) ----
    def _build_emails(self) -> None:
        self.g_mailday = ResultGrid("MON emails per day (alerts / digests / heartbeats / skipped / failures)", self.p)
        self.g_maillast = ResultGrid("Last 100 MON emails", self.p)
        self.g_mailsrv = ResultGrid("ALL Database Mail on this server per day: MON vs others", self.p)
        self.g_mailsubj = ResultGrid("Who sends the most (by subject, all senders)", self.p)
        grids = split(Qt.Horizontal, split(Qt.Vertical, self.g_mailday, self.g_maillast),
                      split(Qt.Vertical, self.g_mailsrv, self.g_mailsubj))
        w = QWidget()
        v = QVBoxLayout(w)
        v.setContentsMargins(6, 6, 6, 6)
        self.email_tools = EmailTools(self)
        v.addWidget(self.email_tools)
        v.addWidget(grids, 1)
        self._tab("Emails", w)

    def _build_changelog(self) -> None:
        self.g_log = ResultGrid("Every change to checks and settings (mon.CheckChangeLog, written by the server triggers)", self.p)
        self._tab("Change log", self.g_log)

    # ---- Issues ----
    def _build_issues(self) -> None:
        w = QWidget()
        v = QVBoxLayout(w)
        v.setContentsMargins(6, 6, 6, 6)
        row = QHBoxLayout()
        for text, fn in (("Diagnose / runbook", self._diagnose), ("Copy diagnose command", self._copy_diag), ("Acknowledge ...", self._ack), ("Un-acknowledge", self._unack),
                         ("Mute ...", self._mute), ("Resolve ...", self._resolve)):
            btn = QPushButton(text)
            btn.clicked.connect(fn)
            row.addWidget(btn)
        row.addStretch(1)
        v.addLayout(row)
        self.m_issues = ResultModel(self.p, {"issue_id": "ID", "workflow_state": "State", "database_name": "Database",
                                             "open_minutes": "Open (min)", "first_seen": "First seen",
                                             "last_seen": "Last seen", "ack_by": "Ack by", "ack_note": "Ack note",
                                             "issue_key": "Key", "is_event": "Event",
                                             "diagnose_command": "Diagnose (SSMS) - double-click = runbook",
                                             "check_code": "Runbook"})
        self.px_issues = FilterProxy()
        self.px_issues.setSourceModel(self.m_issues)
        self.t_issues = make_table(read_only=True)
        self.t_issues.setModel(self.px_issues)
        self.t_issues.selectionModel().selectionChanged.connect(self._issue_selected)
        self.t_issues.doubleClicked.connect(lambda _i: self._diagnose())       # [2.5] double-click = diagnose
        self.issue_detail = QPlainTextEdit()
        self.issue_detail.setReadOnly(True)
        self.issue_detail.setPlaceholderText("Select an issue to see its detail.")
        s = split(Qt.Vertical, self.t_issues, self.issue_detail)
        s.setSizes([520, 160])
        v.addWidget(s, 1)
        self._tab("Issues", w)

    # ---- Overview ----
    def _build_overview(self) -> None:
        w = QWidget()
        v = QVBoxLayout(w)
        v.setContentsMargins(10, 10, 10, 10)
        v.setSpacing(10)
        self.ov_header = QLabel("")
        self.ov_header.setWordWrap(True)
        v.addWidget(self.ov_header)
        grid = QGridLayout()
        grid.setSpacing(10)
        self.kpis = {}
        for i, (key, label) in enumerate((("crit", "Critical - needs action"), ("warn", "Warnings - needs action"),
                                         ("hand", "Acknowledged / muted"), ("dbs", "Databases monitored"),
                                         ("engine", "Engine"), ("alert", "Last alert email"))):
            card = QFrame()
            card.setObjectName("Card")
            cv = QVBoxLayout(card)
            cv.setContentsMargins(14, 10, 14, 10)
            lab = QLabel(label)
            lab.setObjectName("KpiLabel")
            val = QLabel("–")
            val.setObjectName("KpiValue")
            sub = QLabel("")
            sub.setObjectName("Muted")
            for x in (lab, val, sub):
                cv.addWidget(x)
            grid.addWidget(card, 0, i)
            self.kpis[key] = (val, sub)
        v.addLayout(grid)
        sw = QFrame()
        sw.setObjectName("Card")
        sv = QVBoxLayout(sw)
        sv.setContentsMargins(14, 10, 14, 10)
        h = QLabel("Simplified defaults (5.9) - global switches, staged like any change: press APPLY to save")
        h.setObjectName("H2")
        sv.addWidget(h)
        self.sw_diff = QCheckBox("DIFF backup check  (diff_backup_enabled)  - off = no DIFF alerts for any database")
        self.sw_ola = QCheckBox("Ola Hallengren monitoring  (ola_enabled)  - CommandLog collector, OLA_LOG check, Ola jobs in JOB_SLA")
        self.sw_diff.toggled.connect(lambda on: self._stage_global("diff_backup_enabled", on))
        self.sw_ola.toggled.connect(lambda on: self._stage_global("ola_enabled", on))
        sv.addWidget(self.sw_diff)
        sv.addWidget(self.sw_ola)
        v.addWidget(sw)
        self.g_comp = ResultGrid("Collector health", self.p)
        self.g_recent = ResultGrid("Issue changes - last 7 days", self.p)
        s = split(Qt.Horizontal, self.g_comp, self.g_recent)
        s.setSizes([550, 850])
        v.addWidget(s, 1)
        self._tab("Overview", w)

    # ==========================================================================================
    #  Theme / config
    # ==========================================================================================
    def apply_theme(self) -> None:
        self.p = palette(self.cfg.theme)
        QApplication.instance().setStyleSheet(stylesheet(self.p))
        for m in (self.m_db, self.m_srv, self.m_set, self.m_issues):
            m.set_palette(self.p)
        if hasattr(self, "p_doctor"):
            for m in (self.p_doctor.m, self.p_doctor.m_log, self.p_ddl.m, self.p_ddl.m_sum, self.p_deploy.m_res, self.p_drift.m):
                m.set_palette(self.p)
        for g in self._grids():
            g.model.set_palette(self.p)
        for t in (self.t_db, self.t_srv):
            t.itemDelegate().set_palette(self.p)
            t.viewport().update()
        chip = ("<span style='background:{c};color:#fff;border-radius:4px;padding:1px 8px;'><b>{t}</b></span> {cap}&nbsp;&nbsp;")
        self.legend.setText(chip.format(c=self.p.on, t="ON", cap="enabled")
                            + chip.format(c=self.p.off_red, t="OFF", cap="disabled")
                            + chip.format(c=self.p.na, t="n/a", cap="not defined / not applicable")
                            + chip.format(c=self.p.pending, t="ON *", cap="changed, not applied"))

    def _grids(self) -> list[ResultGrid]:
        return [self.g_retsum, self.g_ret, self.g_ola, self.g_olafail, self.g_oladb, self.g_olasrc, self.g_mailday,
                self.g_maillast, self.g_mailsrv, self.g_mailsubj, self.g_log, self.g_comp, self.g_recent]

    def toggle_theme(self) -> None:
        self.cfg.theme = "light" if self.cfg.theme == "dark" else "dark"
        self.apply_theme()
        self.save_config()

    def save_config(self) -> None:
        try:
            save_config(self.cfg)
        except OSError as exc:
            self.set_status(f"Could not save settings: {exc}")

    def open_aws_connect(self, auto: bool = False) -> None:
        from .aws_connect import AwsConnectDialog
        AwsConnectDialog(self, auto=auto).exec()

    def show_about(self) -> None:
        from .. import __version__
        from ..features import installer_version
        from ..team import DOWNLOAD_URL, find_team_file
        try:
            inst = installer_version()
        except Exception:
            inst = "?"
        mon = str(self.summary.get("mon_version") or "-") if getattr(self, "summary", None) else "-"
        team = find_team_file()
        QMessageBox.information(self, f"About {APP_NAME}", (
            f"<h3>{APP_NAME} {__version__}</h3>"
            f"<p>OPS.mon installer inside this exe: <b>{inst}</b><br>OPS.mon on the connected server: <b>{mon}</b><br>"
            f"Team file: {team or '(none)'}</p>"
            f"<p>Latest version for everyone: <a href='{DOWNLOAD_URL}'>MON-Editor.exe</a></p>"))
        self.check_update()

    def check_update(self) -> None:
        """[2.7] Newer MON Editor on GitHub? A button in the status bar downloads it (the running exe is not touched)."""
        from .. import __version__
        from ..team import is_newer, latest_release

        def done(rel):
            if getattr(self, "update_button", None) is not None:
                return
            if not rel or not is_newer(rel["version"], __version__) or rel["version"] == self.cfg.skip_update:
                return
            b = QPushButton(f"MON Editor {rel['version']} is available - download")
            b.setObjectName("Primary")
            b.setToolTip(f"You run {__version__}. Downloads MON-Editor.exe {rel['version']} (build {rel['build']}); close this "
                         "window and start the new exe. Your servers and settings stay (they are in %APPDATA%\\MON).")

            def go():
                from PySide6.QtCore import QUrl
                from PySide6.QtGui import QDesktopServices
                QDesktopServices.openUrl(QUrl(rel["download"]))
            b.clicked.connect(go)
            self.statusBar().addPermanentWidget(b)
            self.update_button = b
        self._tasks.append(run_task(latest_release, done, lambda e: None))

    def set_status(self, text: str) -> None:
        self.status_text.setText(text)

    def closeEvent(self, ev) -> None:
        if len(self.changes):
            r = QMessageBox.warning(self, APP_NAME, "You have changes that are not applied. Close anyway?",
                                    QMessageBox.Yes | QMessageBox.No)
            if r != QMessageBox.Yes:
                ev.ignore()
                return
        self.cfg.window_geometry = bytes(self.saveGeometry().toBase64()).decode()
        self.save_config()
        if self.repo:
            self.repo.close()
        ev.accept()

    # ==========================================================================================
    #  Connection bar
    # ==========================================================================================
    def _fill_profiles(self) -> None:
        self.c_server.blockSignals(True)
        self.c_server.clear()
        for p in self.cfg.profiles:
            self.c_server.addItem(f"{p.name}   [{p.environment}]" if p.environment else p.name, p.name)
        self.c_server.blockSignals(False)
        if self.cfg.last_profile and self.cfg.profile(self.cfg.last_profile):
            self.c_server.setCurrentIndex(self.c_server.findData(self.cfg.last_profile))
            self._profile_picked()
        elif not self.cfg.profiles:
            self.c_server.setEditText("")
        if hasattr(self, "p_deploy"):
            self.p_deploy.fill_targets()

    def _profile_picked(self) -> None:
        p = self.cfg.profile(self.c_server.currentData() or self.c_server.currentText())
        if not p:
            return
        self.c_auth.setCurrentIndex(max(0, self.c_auth.findData(p.auth)))
        self.e_login.setText(p.secret_id if p.auth == AUTH_SECRET else p.sql_user)
        self.k_trust.setChecked(p.trust_server_certificate)
        self.e_pwd.clear()
        self._auth_changed()

    def _auth_changed(self) -> None:
        a = self.c_auth.currentData()
        self.e_login.setEnabled(a != "windows")
        self.e_login.setPlaceholderText({AUTH_SECRET: "secret name or ARN (AWS Secrets Manager)",
                                         AUTH_SQL: "SQL login"}.get(a, ""))
        self.l_pwd.setVisible(a == AUTH_SQL)
        self.e_pwd.setVisible(a == AUTH_SQL)

    def _profile_from_bar(self) -> ServerProfile:
        text = self.c_server.currentText().strip()
        data = self.c_server.currentData() or ""
        if data and text.startswith(data + "   ["):
            text = data                                   # "[Stage]" suffix in the list
        base = self.cfg.profile(text) or self.cfg.profile(data)
        p = ServerProfile(**vars(base)) if base else ServerProfile(name=text or "Server", host=text)
        p.auth = self.c_auth.currentData()
        if p.auth == AUTH_SECRET:
            p.secret_id = self.e_login.text().strip()
        elif p.auth == AUTH_SQL:
            p.sql_user = self.e_login.text().strip()
        p.trust_server_certificate = self.k_trust.isChecked()
        return p

    def open_profiles(self) -> None:
        dlg = ConnectDialog(self.cfg, self.secrets, self)
        if dlg.exec() == QDialog.Accepted and dlg.result_repo:
            self._connected(dlg.result_profile, dlg.result_repo, dlg.result_summary or {})
        self._fill_profiles()

    def connect_server(self) -> None:
        if len(self.changes):
            r = QMessageBox.question(self, APP_NAME, f"Discard {len(self.changes)} change(s) that are not applied?")
            if r != QMessageBox.Yes:
                return
        p = self._profile_from_bar()
        if not p.host and p.auth != AUTH_SECRET:
            QMessageBox.information(self, APP_NAME, "Enter the server endpoint, or pick a saved profile (Profiles...).")
            return
        if p.auth == AUTH_SQL and not self.e_pwd.text():
            QMessageBox.information(self, APP_NAME, "Enter the password (it is not saved).")
            return
        pwd = self.e_pwd.text()
        self.b_connect.setEnabled(False)
        self._busy(True, f"Connecting to {p.host or p.name} ..."
                         + (" (if your AWS sign-in expired, a browser page opens: confirm it)" if p.auth == AUTH_SECRET else ""))
        secrets = self.secrets

        def work():
            return self._open(p, secrets, pwd)

        def done(res):
            self._busy(False)
            self.b_connect.setEnabled(True)
            repo, summary = res
            if self.cfg.profile(p.name):
                self.cfg.upsert(p)
            else:
                self.cfg.profiles.append(p)
            self.cfg.last_profile = p.name
            self.save_config()
            self._fill_profiles()
            self._connected(p, repo, summary)

        def fail(err):
            self._busy(False)
            self.b_connect.setEnabled(True)
            self.set_status("Connection failed.")
            QMessageBox.critical(self, "MON - connection failed", err)

        self._tasks.append(run_task(work, done, fail))

    def _show_upgrade(self, summary: dict) -> None:
        """[2.4] Upgrade / install button with both versions when the exe carries a newer OPS.mon."""
        new = installer_version()
        cur = str(summary.get("mon_version") or "")
        if not new:
            self.b_upgrade.hide()
        elif summary.get("not_installed"):
            self.b_upgrade.setText(f"Install OPS.mon {new}")
            self.b_upgrade.show()
        elif ver_tuple(cur) < ver_tuple(new):
            self.b_upgrade.setText(f"Upgrade OPS.mon {cur or '?'} \u2192 {new}")
            self.b_upgrade.show()
        else:
            self.b_upgrade.hide()

    @staticmethod
    def _open(p: ServerProfile, secrets, pwd: str | None = None) -> tuple:
        """Connect; [2.0] a server without OPS.mon (or without the OPS database) still connects, for the Doctor."""
        repo = MonRepository(Connector(p, secrets, typed_password=pwd))
        try:
            return repo, repo.summary()
        except DbError as exc:
            msg = str(exc)
            if any(t in msg for t in MON_MISSING):
                return repo, {"not_installed": True, **repo.probe()}
            if "Cannot open database" in msg:
                q = ServerProfile(**vars(p))
                q.database = "master"
                repo2 = MonRepository(Connector(q, secrets, typed_password=pwd))
                repo2.connector.creds = repo.connector.creds
                return repo2, {"not_installed": True, **repo2.probe()}
            raise

    def reconnect(self) -> None:
        if self.profile:
            idx = self.c_server.findData(self.profile.name)
            if idx >= 0:
                self.c_server.setCurrentIndex(idx)
            self.changes.clear()
            self.connect_server()

    def open_secret(self) -> None:
        p = self.profile if self.profile else self._profile_from_bar()
        if p.auth != AUTH_SECRET:
            p = self._profile_from_bar()
        SecretDialog(self, ServerProfile(**vars(p))).exec()

    def _connected(self, profile: ServerProfile, repo: MonRepository, summary: dict) -> None:
        if self.repo:
            self.repo.close()
        self.repo, self.profile, self.summary = repo, profile, summary
        self.changes.clear()
        self.loaded.clear()
        self._update_pending()
        self.p_deploy.fill_targets()
        self._show_upgrade(summary)
        if summary.get("not_installed"):
            self.server_chip.setText(f"{profile.name}  ·  {repo.connector.login_name}  ·  OPS.mon not installed")
            self.server_chip.show()
            self.setWindowTitle(f"{APP_NAME} {__version__} - {profile.name}")
            self.set_status(f"Connected to {profile.name}: OPS.mon is not installed yet - Doctor > Install / upgrade OPS.mon.")
            self.p_doctor.show_not_installed(summary)
            self.tabs.setCurrentIndex(TABS.index("Doctor"))
            return
        label = summary.get("server_label") or profile.name
        self._rename_to_label(profile, str(label))
        self.server_chip.setText(f"{label}  ·  {repo.connector.login_name}  ·  mon {summary.get('mon_version') or '?'}")
        self.server_chip.show()
        self.setWindowTitle(f"{APP_NAME} {__version__} - {label}")
        ver = str(summary.get("mon_version") or "0")
        src = repo.connector.creds.source if repo.connector.creds else "Windows"
        if _ver_tuple(ver) < _ver_tuple(MIN_MON_VERSION):
            self.set_status(f"Connected to {label} ({src}). OPS.mon {ver}: the global DIFF / Ola switches need {MIN_MON_VERSION}.")
        else:
            self.set_status(f"Connected to {label} as {repo.connector.login_name} ({src}).")
        self._load_editable()
        self.refresh(force=True)
        if getattr(self, "pending_diagnose", None):        # [2.5] opened from a mail link
            issue, self.pending_diagnose = self.pending_diagnose, None
            QTimer.singleShot(300, lambda: self.p_runbooks.diagnose_issue(issue))
        if self.cfg.auto_fix:
            QTimer.singleShot(800, lambda: self.p_doctor.run(fix=True, auto=True))
        else:
            QTimer.singleShot(800, lambda: self.p_doctor.run(fix=False, auto=True))

    def _rename_to_label(self, profile: ServerProfile, label: str) -> None:
        """[1.2] A server added by Find servers takes its OPS.mon server_label as its name."""
        saved = self.cfg.profile(profile.name)
        if not saved or not saved.discovered or not label or label == saved.name or self.cfg.profile(label):
            return
        if self.cfg.last_profile == saved.name:
            self.cfg.last_profile = label
        saved.name = profile.name = label
        self.save_config()
        self._fill_profiles()

    # ==========================================================================================
    #  [1.2] Find servers (AWS RDS + Secrets Manager)
    # ==========================================================================================
    def find_servers(self, silent: bool = False, on_done=None, allow_login: bool = False, on_result=None) -> None:
        sources = self.cfg.aws_sources()
        base = self._sso_base_profile()
        if not sources and not base:
            if silent:
                return
            profs = aws_profiles()
            if not profs:
                QMessageBox.information(self, APP_NAME, "No AWS profile on this PC yet. In cmd run:\n  aws configure sso\n"
                                        "(see the MON Editor README), then press Find servers again.")
                return
            prof, ok = QInputDialog.getItem(self, APP_NAME, "AWS profile (account) to search for SQL Servers:", profs, 0, False)
            if not ok:
                return
            sources = [(prof, "us-east-1")]
        # start-up search never opens a browser; a button press may (expired AWS sign-in)
        secrets = SecretProvider(auto_sso_login=False) if silent and not allow_login else self.secrets
        skip = {p.rds_instance for p in self.cfg.profiles if p.rds_instance and not p.discovered}
        self.b_find.setEnabled(False)
        if not silent:
            self._busy(True, f"Looking for SQL Servers in {len(sources)} AWS account(s) ... "
                             "(if your AWS sign-in expired, a browser page opens: confirm it)")
        else:
            self.set_status("Looking for new SQL Servers in your AWS accounts ...")

        def done(res):
            if not silent:
                self._busy(False)
            self.b_find.setEnabled(True)
            servers, errors = res["servers"], res["errors"]
            if res.get("accounts") is not None:
                self._store_accounts(res["accounts"])
            elif res.get("account_error") and not silent:
                errors = errors + [f"AWS accounts: {res['account_error']}"]
            added, updated = merge_discovered(self.cfg, servers, res["labels"])
            if added or updated:
                self.save_config()
                cur = self.c_server.currentData()
                self._fill_profiles()
                if cur and self.cfg.profile(cur):
                    self.c_server.setCurrentIndex(self.c_server.findData(cur))
            no_secret = [d.instance_id for d in servers if not d.ok]
            msg = (f"Found {len(servers)} SQL Server(s) in {len(res.get('sources') or sources)} AWS account(s): "
                   f"{len(added)} new, {len(updated)} updated"
                   + (f", {len(no_secret)} without a readable secret" if no_secret else "")
                   + (f"; {len(errors)} account(s) failed" if errors else "") + ".")
            self.set_status(msg)
            if not silent:
                lines = [msg]
                if added:
                    lines.append("\nAdded: " + ", ".join(added))
                if no_secret:
                    lines.append("\nNo secret found (ask for one, or add it in Profiles...): " + ", ".join(no_secret))
                if errors:
                    lines.append("\n" + "\n".join(errors))
                QMessageBox.information(self, "MON - Find servers", "\n".join(lines))
            if on_done:
                on_done()
            if on_result:
                on_result(res)

        def fail(err):
            if on_result:
                on_result({"servers": [], "errors": [err.splitlines()[0]], "sources": sources, "accounts": None})
            if not silent:
                self._busy(False)
                QMessageBox.warning(self, "MON - Find servers", err)
            self.b_find.setEnabled(True)
            self.set_status("Find servers: " + err.splitlines()[0])

        known = {a.get("account_id"): a for a in self.cfg.aws_accounts}

        def work():
            res = {"accounts": None, "account_error": ""}
            srcs = list(sources)
            if base:
                try:
                    accs = sync_accounts(base, login_fn=(_no_login if silent and not allow_login else sso_login))
                    res["accounts"] = accs
                    for a in accs:
                        a.enabled = bool(known.get(a.account_id, {}).get("enabled", a.enabled))
                        key = (a.profile, a.region)
                        if a.enabled and a.profile and key not in srcs:
                            srcs.append(key)
                except Exception as exc:          # accounts are a bonus: search the known ones anyway
                    res["account_error"] = str(exc).splitlines()[0]
            res.update(discover_all(srcs, secrets, skip_labels=skip))
            res["sources"] = srcs
            return res

        self._tasks.append(run_task(work, done, fail))

    def auto_discover(self) -> None:
        if self.cfg.auto_discover and (self.cfg.aws_sources() or self._sso_base_profile()):
            self.find_servers(silent=True)

    # ---- [2.2] AWS accounts (Production / Stage / QA ...) -------------------------------------------
    def _sso_base_profile(self) -> str:
        """An AWS profile with an IAM Identity Center sign-in: the one your servers use, else any SSO profile."""
        cands = [p.aws_profile for p in self.cfg.profiles if p.auth == AUTH_SECRET and p.aws_profile]
        cands += [a.get("profile") for a in self.cfg.aws_accounts if a.get("profile")]
        cands += aws_profiles()
        for c in cands:
            s = profile_settings(c)
            if s.get("sso_session") or s.get("sso_start_url"):
                return c
        return ""

    def _store_accounts(self, accounts) -> None:
        old = {a.get("account_id"): a for a in self.cfg.aws_accounts}
        new = []
        for a in accounts:
            d = a.to_dict()
            if a.account_id in old:
                d["enabled"] = bool(old[a.account_id].get("enabled", True))
            new.append(d)
        self.cfg.aws_accounts = new
        for p in self.cfg.profiles:                       # environment for servers found earlier
            if p.aws_profile and not p.environment:
                p.environment = self.cfg.environment_of(p.aws_profile)
        self.save_config()

    def open_accounts(self) -> None:
        dlg = AccountsDialog(self)
        if dlg.exec() == QDialog.Accepted and dlg.search_now:
            self.find_servers()

    # ==========================================================================================
    #  Loading
    # ==========================================================================================
    def _busy(self, on: bool, msg: str = "") -> None:
        if on:
            QApplication.setOverrideCursor(Qt.BusyCursor)
            if msg:
                self.set_status(msg)
        else:
            QApplication.restoreOverrideCursor()

    def _run(self, fn, done, msg: str = "Loading ...") -> None:
        if self.repo is None:
            return
        self._busy(True, msg)
        before = self.status_text.text()

        def ok(res):
            self._busy(False)
            done(res)
            if self.status_text.text() == msg:
                self.set_status(before if before != msg else f"Loaded {dt.datetime.now():%H:%M:%S}")

        def fail(err):
            self._busy(False)
            self.set_status("Load failed.")
            QMessageBox.critical(self, "MON - load failed", err)

        self._tasks.append(run_task(fn, ok, fail))
        self._tasks = self._tasks[-20:]

    def _load_editable(self) -> None:
        repo = self.repo
        if repo is None or self.summary.get("not_installed"):
            return

        def work():
            return repo.catalog(), repo.matrix(), repo.server_checks(), repo.settings(), repo.summary()

        def done(res):
            cat, mat, srv, sets, summ = res
            self.summary = summ
            self.catalog_rs = cat
            self.p_help.render(cat, sets)
            self.catalog = {r["column_name"]: r for r in cat.dicts() if r.get("column_name")}
            headers, tips = dict(DB_HEADERS), {}
            for col, r in self.catalog.items():
                headers[col] = r["display_name"]
                tips[col] = r["description"] + (f"\nTuned by: {r['threshold_info']}" if r.get("threshold_info") else "")
            self.m_db.headers, self.m_db.tooltips = headers, tips
            self.m_db.load(mat)
            self.m_srv.load(srv)
            self.settings_rs = sets
            self.m_set.load(sets)
            cats = sorted({str(r[sets.columns.index("category")]) for r in sets.rows}) if sets.rows else []
            self.c_cat.blockSignals(True)
            self.c_cat.clear()
            self.c_cat.addItem("All categories", "")
            self.c_cat.addItem("★ Important", "__important__")
            for c in cats:
                self.c_cat.addItem(c, c)
            self.c_cat.blockSignals(False)
            self._sync_global_switches()
            for t, w in ((self.t_db, 260), (self.t_srv, 520), (self.t_set, 560)):
                fit_columns(t, w)
            hdr = self.t_db.horizontalHeader()
            fm = hdr.fontMetrics()
            for i, col in enumerate(mat.columns):
                if col in DB_BIT_COLUMNS:
                    hdr.resizeSection(i, max(84, fm.horizontalAdvance(str(self.m_db.headerData(i, Qt.Horizontal))) + 34))
            self.t_db.setColumnWidth(0, 220)
            self.loaded |= {"Databases", "Server checks", "Settings"}
            dbs = len(mat.rows)
            off = sum(1 for r in mat.rows if not r[mat.columns.index("monitored")])
            self.set_status(f"Loaded {dbs} databases ({off} not monitored) from "
                            f"{summ.get('server_label') or ''} at {dt.datetime.now():%H:%M:%S}.")

        self._run(work, done, "Loading check matrix and settings ...")

    def refresh(self, force: bool = False) -> None:
        if self.repo is None:
            return
        tab = TABS[self.tabs.currentIndex()]
        if not force and tab in self.loaded:
            return
        repo = self.repo
        if self.summary.get("not_installed") and tab in NEEDS_MON:
            self.set_status("OPS.mon is not installed on this server - Doctor > Install / upgrade OPS.mon.")
            return
        if tab in ("Deploy SQL", "Help"):
            return
        if tab == "Runbooks":
            if tab not in self.loaded:
                self.p_runbooks.load()
                self.loaded.add(tab)
            return
        if tab == "Fleet":
            return
        if tab == "Reports":
            if force and self.p_reports.key:
                self.p_reports.show_report(self.p_reports.key)
            return
        if tab == "Config drift":
            self.p_drift.load()
            self.loaded.add(tab)
            return
        if tab == "Doctor":
            self.p_doctor.run(fix=False)
            self.loaded.add(tab)
            return
        if tab == "DDL changes":
            self.p_ddl.load()
            self.loaded.add(tab)
            return
        if tab in ("Databases", "Server checks", "Settings"):
            if force and len(self.changes):
                r = QMessageBox.question(self, APP_NAME, "Discard unsaved changes and reload?")
                if r != QMessageBox.Yes:
                    return
                self.changes.clear()
                self._update_pending()
            self._load_editable()
        elif tab == "Backup retention":
            live = self.k_live.isChecked()
            self._run(lambda: repo.backup_retention(live), self._fill_retention, "Reading backup retention ...")
        elif tab == "Ola CommandLog":
            self._run(lambda: repo.ola_log(720), self._fill_ola, "Reading Ola CommandLog ...")
        elif tab == "Emails":
            self._run(lambda: repo.email_stats(30), self._fill_emails, "Reading email statistics ...")
        elif tab == "Change log":
            self._run(repo.change_log, self.g_log.load)
        elif tab == "Issues":
            self._run(repo.issues, self._fill_issues)
        elif tab == "Overview":
            self._run(lambda: (repo.summary(), repo.components(), repo.recent_changes()), self._fill_overview)
        self.loaded.add(tab)

    def _tab_changed(self, i: int) -> None:
        if i >= 0:
            self._apply_filter()
            self.refresh(force=TABS[i] in ("Issues", "Overview", "Doctor"))

    @staticmethod
    def _nth(sets: list[ResultSet], i: int) -> ResultSet | None:
        return sets[i] if len(sets) > i else None

    def _fill_retention(self, sets: list[ResultSet]) -> None:
        # usp_ShowBackupRetention: [0] per database and type, [1] totals
        self.g_ret.load(self._nth(sets, 0))
        self.g_retsum.load(self._nth(sets, 1))

    def _fill_ola(self, sets: list[ResultSet]) -> None:
        self.g_ola.load(self._nth(sets, 0))
        self.g_olafail.load(self._nth(sets, 1))
        self.g_oladb.load(self._nth(sets, 2))
        self.g_olasrc.load(self._nth(sets, 3))
        ola_on = _bool_setting(self._setting_effective("ola_enabled") or "0")
        src = sets[3].rows if len(sets) > 3 else []
        if not ola_on:
            self.ola_note.setText("Ola Hallengren monitoring is OFF (setting ola_enabled = 0): nothing new is collected and no "
                                  "OLA_LOG alerts are sent. History below stays. Turn it on in Overview or Settings.")
        elif not src:
            self.ola_note.setText("No dbo.CommandLog found. Set setting ola_commandlog_database or install Ola with @LogToTable = 'Y'.")
        else:
            self.ola_note.setText("CommandLog read from: " + ", ".join(str(r[0]) for r in src if r and r[0]) +
                                  ". RDS native backups (DBMaintenance - Daily Backups) never appear here.")

    def _fill_emails(self, sets: list[ResultSet]) -> None:
        # usp_ShowEmailStats: [0] per day, [1] by type, [2] last messages, [3] all Database Mail per day, [4] by subject
        self.g_mailday.load(self._nth(sets, 0))
        self.g_maillast.load(self._nth(sets, 2))
        self.g_mailsrv.load(self._nth(sets, 3))
        self.g_mailsubj.load(self._nth(sets, 4))

    def _fill_issues(self, rs: ResultSet) -> None:
        self.m_issues.load(rs)
        fit_columns(self.t_issues, 520)
        self.issue_detail.clear()
        n = len(rs.rows)
        self.tabs.setTabText(TABS.index("Issues"), f"Issues ({n})" if n else "Issues")

    def _fill_overview(self, res) -> None:
        summ, comp, recent = res
        self.summary = summ
        now = summ.get("now_utc")

        def kpi(key, value, sub="", color=None):
            val, s = self.kpis[key]
            val.setText(str(value))
            val.setStyleSheet(f"color:{color};" if color else "")
            s.setText(sub)

        crit, warn = int(summ.get("open_critical") or 0), int(summ.get("open_warning") or 0)
        kpi("crit", crit, "open, not acknowledged", self.p.crit if crit else self.p.ok)
        kpi("warn", warn, "open, not acknowledged", self.p.warn if warn else self.p.ok)
        kpi("hand", int(summ.get("open_handled") or 0), "owner is on it")
        kpi("dbs", f"{summ.get('dbs_monitored', 0)}/{summ.get('dbs_total', 0)}", "in the check matrix")
        beat = summ.get("engine_heartbeat_utc")
        if not _bool_setting(summ.get("engine_enabled")):
            kpi("engine", "PAUSED", "engine_enabled = 0", self.p.warn)
        elif beat is None or now is None or (now - beat).total_seconds() > 900:
            kpi("engine", "STALE", f"heartbeat {_fmt_age(beat, now)}", self.p.crit)
        else:
            kpi("engine", "RUNNING", f"heartbeat {_fmt_age(beat, now)}", self.p.ok)
        kpi("alert", _fmt_age(summ.get("last_alert_utc"), now), "change-only alerts")
        fails = int(summ.get("failing_components") or 0)
        self.ov_header.setText(
            f"<b>{summ.get('server_label', '')}</b> ({summ.get('server_name', '')}) · OPS.mon {summ.get('mon_version') or '?'}"
            f" (last install: {summ.get('last_install') or '?'}) · SQL Server {summ.get('sql_version', '')} {summ.get('sql_edition', '')}"
            f" · times in {summ.get('time_zone', '')}"
            + (f" · <span style='color:{self.p.crit}'>{fails} collector(s) failing</span>" if fails else ""))
        self.g_comp.load(comp)
        self.g_recent.load(recent)
        self._sync_global_switches()

    # ==========================================================================================
    #  Filter
    # ==========================================================================================
    def _apply_filter(self) -> None:
        text = self.e_filter.text()
        tab = TABS[self.tabs.currentIndex()] if self.tabs.currentIndex() >= 0 else ""
        if tab == "Settings":
            cat = self.c_cat.currentData()
            if cat == "__important__":
                self.px_set.setFilterKeyColumn(self.m_set.column("setting_name"))
                self.px_set.setFilterRegularExpression("^(" + "|".join(IMPORTANT_SETTINGS) + ")$")
            elif cat:
                self.px_set.setFilterKeyColumn(self.m_set.column("category"))
                self.px_set.setFilterRegularExpression(f"^{cat}$")
            else:
                self.px_set.setFilterKeyColumn(-1)
                self.px_set.setFilterFixedString(text)
            return
        targets = {"Databases": [self.px_db], "Server checks": [self.px_srv], "Issues": [self.px_issues],
                   "DDL changes": self.p_ddl.proxies, "Doctor": [self.p_doctor.px], "Config drift": [self.p_drift.px],
                   "Fleet": [self.p_fleet.px]}.get(tab)
        if tab in ("Deploy SQL", "Help", "Reports", "Runbooks"):
            return
        if targets is None:
            targets = [g.proxy for g in self._grids() if self.tabs.currentWidget().isAncestorOf(g)]
        for px in targets:
            px.setFilterFixedString(text)

    # ==========================================================================================
    #  Global switches, n/a states, validation
    # ==========================================================================================
    def _setting_effective(self, name: str):
        ch = self.changes.pending("settings", name, "setting_value")
        if ch:
            return ch.new
        if self.settings_rs.rows:
            i_name = self.settings_rs.columns.index("setting_name")
            i_val = self.settings_rs.columns.index("setting_value")
            for r in self.settings_rs.rows:
                if r[i_name] == name:
                    return r[i_val]
        return None

    def _stage_global(self, name: str, on: bool) -> None:
        if not self.settings_rs.rows:
            return
        i_name = self.settings_rs.columns.index("setting_name")
        i_val = self.settings_rs.columns.index("setting_value")
        row = next((r for r in self.settings_rs.rows if r[i_name] == name), None)
        if row is None:
            QMessageBox.information(self, APP_NAME, f"Setting {name} does not exist on this server yet - install OPS.mon {MIN_MON_VERSION}.")
            self._sync_global_switches()
            return
        self.changes.stage("settings", name, "setting_value", row[i_val], "1" if on else "0")
        self.m_set.refresh_all()
        self._update_pending()
        self._sync_global_switches()

    def _sync_global_switches(self) -> None:
        diff, ola = self._setting_effective("diff_backup_enabled"), self._setting_effective("ola_enabled")
        for box, val in ((self.sw_diff, diff), (self.sw_ola, ola)):
            box.blockSignals(True)
            box.setEnabled(val is not None)
            box.setChecked(_bool_setting(val))
            box.blockSignals(False)
        diff_on = _bool_setting(diff) if diff is not None else True
        if diff_on:
            self.m_db.disabled_cols.pop("diff_backup", None)
        else:
            self.m_db.disabled_cols["diff_backup"] = ("n/a: the DIFF backup check is OFF for every database (setting "
                                                      "diff_backup_enabled = 0). Turn it on in Overview; then these badges "
                                                      "decide per database.")
        msgs = []
        if not diff_on:
            msgs.append("<b>Diff backup</b> is off for all databases (diff_backup_enabled = 0).")
        if ola is not None and not _bool_setting(ola):
            msgs.append("<b>Ola Hallengren</b> monitoring is off (ola_enabled = 0).")
        self.db_banner.setText("  ".join(msgs) + "  Change it on the Overview tab or in Settings.")
        self.db_banner.setVisible(bool(msgs))
        self.m_db.refresh_all()
        self.m_srv.refresh_all()

    def _db_state_override(self, row: dict, col: str):
        """Same rules as Get-FeatureState in the PowerShell editor -> grey 'n/a' badge, not clickable."""
        if col not in DB_BIT_COLUMNS or col == "monitored":
            return None
        if not row.get("monitored"):
            return "n/a: the database is not monitored (Monitored = OFF)."
        if str(row.get("state") or "") == "DROPPED":
            return "n/a: the database no longer exists."
        if col == "log_backup" and str(row.get("recovery_model") or "FULL") != "FULL":
            return f"n/a: recovery model {row.get('recovery_model')} has no log backups."
        return None

    def _server_row_override(self, row: dict, col: str):
        if col == "is_enabled" and row.get("check_code") == "OLA_LOG":
            ola = self._setting_effective("ola_enabled")
            if ola is not None and not _bool_setting(ola):
                return "n/a: overridden by ola_enabled = 0 (Ola Hallengren monitoring is off)."
        return None

    def _validate_setting(self, row: dict, col: str, value) -> str | None:
        t = (row.get("value_type") or "text").lower()
        v = "" if value is None else str(value).strip()
        name = row.get("setting_name")
        if t == "bit" and v not in ("0", "1"):
            return f"{name} is a bit setting: 0 or 1."
        if t == "int" and v != "":
            try:
                int(v)
            except ValueError:
                return f"{name} must be a whole number."
        if t == "decimal" and v != "":
            try:
                Decimal(v)
            except InvalidOperation:
                return f"{name} must be a number."
        return None

    def _reject_msg(self, msg: str) -> None:
        self.set_status(msg)
        QApplication.beep()

    # ==========================================================================================
    #  Pending changes / apply
    # ==========================================================================================
    def _update_pending(self) -> None:
        n = len(self.changes)
        self.b_apply.setEnabled(n > 0)
        self.b_discard.setEnabled(n > 0)
        self.b_apply.setText(f"APPLY ({n})" if n else "APPLY")

    def _bulk(self, value: bool) -> None:
        tab = TABS[self.tabs.currentIndex()]
        table, proxy, model = {"Databases": (self.t_db, self.px_db, self.m_db),
                               "Server checks": (self.t_srv, self.px_srv, self.m_srv)}.get(tab, (None, None, None))
        if table is None:
            self.set_status("Check / Uncheck selected works on the Databases and Server checks tabs.")
            return
        idx = [proxy.mapToSource(i) for i in table.selectionModel().selectedIndexes()]
        n = model.set_many(idx, value)
        self.set_status(f"{n} badge(s) set to {'ON' if value else 'OFF'} - not applied yet.")
        self._update_pending()

    def discard_changes(self) -> None:
        if not len(self.changes):
            return
        self.changes.clear()
        for m in (self.m_db, self.m_srv, self.m_set):
            m.refresh_all()
        self._sync_global_switches()
        self._update_pending()
        self.set_status("Changes discarded.")

    def apply_changes(self) -> None:
        if self.repo is None or not len(self.changes):
            if self.repo is not None:
                QMessageBox.information(self, "MON", "Nothing to apply.")
            return
        names = {col: r["display_name"] for col, r in self.catalog.items()}
        lines = []
        for c in sorted(self.changes.items.values(), key=lambda c: (c.tab, str(c.key), c.column))[:40]:
            what = names.get(c.column, c.column) if c.tab == "db" else (c.column if c.tab == "server" else "value")
            lines.append(f"{c.key:<24} {what:<26} {to_text(c.old) or '(empty)'} -> {to_text(c.new) or '(empty)'}")
        if len(self.changes) > 40:
            lines.append(f"... and {len(self.changes) - 40} more")
        label = self.summary.get("server_label") or (self.profile.name if self.profile else "")
        box = QMessageBox(QMessageBox.Question, "MON - confirm",
                          f"Apply {len(self.changes)} change(s) to {label}.{self.profile.database}?",
                          QMessageBox.Ok | QMessageBox.Cancel, self)
        box.setDetailedText("\n".join(lines))
        if box.exec() != QMessageBox.Ok:
            return
        repo, changes = self.repo, self.changes

        def done(res):
            self._busy(False)
            updated, closed = res
            self.changes.clear()
            self._update_pending()
            self.loaded.discard("Change log")
            self._load_editable()
            self.set_status(f"Applied {updated} row(s) at {dt.datetime.now():%H:%M:%S}. {closed} open issue(s) of disabled "
                            "checks closed now; re-enabled checks are evaluated at the next 5-minute cycle.")

        def fail(err):
            self._busy(False)
            QMessageBox.warning(self, "MON - conflict" if "changed by someone else" in err else "MON - error", err)

        self._busy(True, "Applying ...")
        self._tasks.append(run_task(lambda: repo.apply(changes), done, fail))

    # ==========================================================================================
    #  Issue workflow
    # ==========================================================================================
    def _selected_issue(self) -> dict | None:
        rows = self.t_issues.selectionModel().selectedRows()
        if not rows:
            QMessageBox.information(self, APP_NAME, "Select an issue first.")
            return None
        return self.m_issues.row_dict(self.px_issues.mapToSource(rows[0]).row())

    def _issue_selected(self) -> None:
        rows = self.t_issues.selectionModel().selectedRows()
        if not rows:
            return
        r = self.m_issues.row_dict(self.px_issues.mapToSource(rows[0]).row())
        from ..db import diagnose_command
        book = self.p_runbooks.book_for(r)
        txt = (f"{r.get('severity')} · {r.get('category')} · {r.get('database_name') or '(server)'} · {r.get('workflow_state')}\n"
               f"{r.get('title')}\n\n"
               f"SSMS:  {r.get('diagnose_command') or diagnose_command(r.get('issue_key'))}\n"
               + (f"Runbook {book.get('check_code')}: {book.get('first_step')}   (double-click the row = full runbook + live diagnosis)\n"
                  if book else "Double-click the row = runbook + live diagnosis\n")
               + f"\n{r.get('detail') or ''}\n\nKey: {r.get('issue_key')}   First seen: {r.get('first_seen')}   "
               f"Last seen: {r.get('last_seen')}")
        if r.get("ack_by"):
            txt += f"\nAcknowledged by {r.get('ack_by')}: {r.get('ack_note') or ''}"
        self.issue_detail.setPlainText(txt)

    def _issue_action(self, fn, ok_msg: str) -> None:
        def done(_):
            self.set_status(ok_msg)
            self.refresh(force=True)
        self._run(fn, done, "Saving ...")

    def _copy_diag(self) -> None:
        r = self._selected_issue()
        if r:
            from ..db import diagnose_command
            QApplication.clipboard().setText(diagnose_command(r["issue_key"]))
            self.set_status("Copied: EXEC OPS.mon.usp_Diagnose ... - paste it into SSMS.")

    def _diagnose(self) -> None:
        r = self._selected_issue()
        if r:
            self.p_runbooks.diagnose_issue(r)

    def _ack(self) -> None:
        r = self._selected_issue()
        if r:
            note, ok = QInputDialog.getText(self, "Acknowledge", f"{r['title']}\n\nNote (owner / ticket / plan):")
            if ok:
                self._issue_action(lambda: self.repo.ack_issue(r["issue_key"], note), "Acknowledged - no reminders while acknowledged.")

    def _unack(self) -> None:
        r = self._selected_issue()
        if r:
            self._issue_action(lambda: self.repo.ack_issue(r["issue_key"], "", unack=True), "Acknowledgement removed.")

    def _mute(self) -> None:
        r = self._selected_issue()
        if not r:
            return
        hours, ok = QInputDialog.getInt(self, "Mute", f"{r['title']}\n\nMute for how many hours?", 8, 1, 24 * 30)
        if ok:
            reason, ok = QInputDialog.getText(self, "Mute", "Reason:")
            if ok:
                self._issue_action(lambda: self.repo.mute_issue(r["issue_key"], hours, reason), f"Muted for {hours} h.")

    def _resolve(self) -> None:
        r = self._selected_issue()
        if r:
            note, ok = QInputDialog.getText(self, "Resolve", f"{r['title']}\n\nWhat was done to resolve it? (required)")
            if ok and note.strip():
                self._issue_action(lambda: self.repo.resolve_issue(r["issue_key"], note),
                                   "Resolved (re-opens at the next cycle if the condition still exists).")


def main(argv: list[str] | None = None) -> int:
    argv = argv if argv is not None else sys.argv
    QApplication.setHighDpiScaleFactorRoundingPolicy(Qt.HighDpiScaleFactorRoundingPolicy.PassThrough)
    app = QApplication(argv)
    app.setApplicationName(APP_NAME)
    app.setOrganizationName("OPS.mon")
    app.setStyle("Fusion")
    app.setWindowIcon(app_icon())
    cfg = load_config()
    team_msg = ""
    try:                                                  # [2.7] team file next to the exe / %APPDATA%\MON / MON_TEAM_CONFIG
        from ..team import auto_import
        tpath, tres = auto_import(cfg)
        if tres is not None:
            save_config(cfg)
            team_msg = (f"Team file {tpath.name}: {len(tres['added'])} server(s) added, {len(tres['updated'])} updated, "
                        f"{tres['aws_profiles']} AWS profile(s) created.")
    except Exception as exc:                              # a broken team file must never stop the editor
        team_msg = f"Team file not imported: {exc}"
    from ..links import find_link, match_profile, register_protocol
    register_protocol()                                   # [2.5] monedit:// links in OPS.mon mails
    link = find_link(argv)
    w = MainWindow(cfg)
    w.show()
    if link:
        prof = match_profile(cfg, link.server)
        if prof:
            cfg.last_profile = prof.name
            w.pending_diagnose = {"issue_key": link.key, "database_name": link.database}
            w._fill_profiles()
        else:
            QTimer.singleShot(500, lambda: QMessageBox.information(
                w, APP_NAME, f"Server '{link.server}' is not in your server list yet: press Find servers, then click the "
                             f"link again.\n\nIssue: {link.key}"))
    QTimer.singleShot(0, lambda: w.set_status(team_msg or "Not connected. Pick a server and press Connect (Find servers adds all of them)."))
    QTimer.singleShot(3000, w.check_update)               # [2.7] tell the team when a newer exe is released
    last = cfg.profile(cfg.last_profile) if cfg.last_profile else None
    if not cfg.profiles and not link and (cfg.aws_accounts or w._sso_base_profile()):
        # [2.7.1] first start of a team member (team file / AWS setup script ran, no servers yet):
        # open Connect with AWS and run it - sign in (browser: Allow) -> find servers -> pick -> Connect
        QTimer.singleShot(800, lambda: w.open_aws_connect(auto=True))
    else:
        QTimer.singleShot(1500, w.auto_discover)
    if last and (last.auth != AUTH_SQL or link):
        QTimer.singleShot(400, w.connect_server)          # [2.0] reconnect to the last server on start
    return app.exec()
