"""Colors + Qt style sheet (dark and light)."""
from __future__ import annotations

from dataclasses import dataclass


@dataclass(frozen=True)
class Palette:
    name: str
    bg: str
    surface: str
    surface2: str
    border: str
    text: str
    muted: str
    accent: str
    accent_text: str
    ok: str
    ok_bg: str
    warn: str
    warn_bg: str
    crit: str
    crit_bg: str
    pending: str
    pending_bg: str
    off: str
    sidebar: str
    sidebar_sel: str
    on: str = "#16A34A"           # PowerShell editor badge colours
    off_red: str = "#DC2626"
    na: str = "#9CA3AF"
    select_frame: str = "#2563EB"
    header_bg: str = "#1E3A5F"
    header_fg: str = "#FFFFFF"
    panel: str = "#F3F4F6"


DARK = Palette(
    name="dark", bg="#0f1419", surface="#171d24", surface2="#1f2730", border="#2b3540",
    text="#e6edf3", muted="#8b98a5", accent="#4f8cff", accent_text="#ffffff",
    ok="#3fb950", ok_bg="#12261a", warn="#d29922", warn_bg="#2b2111", crit="#f85149", crit_bg="#2d1416",
    pending="#f0883e", pending_bg="#3a2614", off="#4b5563", sidebar="#0b1015", sidebar_sel="#1c2a3d",
    header_bg="#1f2730", header_fg="#e6edf3", panel="#171d24",
)
LIGHT = Palette(
    name="light", bg="#ffffff", surface="#ffffff", surface2="#f9fafb", border="#d1d5db",
    text="#1f2937", muted="#6b7280", accent="#2563eb", accent_text="#ffffff",
    ok="#16a34a", ok_bg="#e7f7ec", warn="#b7791f", warn_bg="#fdf4de", crit="#dc2626", crit_bg="#fde8e8",
    pending="#f59e0b", pending_bg="#fff3b0", off="#c3cad3", sidebar="#1b2635", sidebar_sel="#dbeafe",
)


def palette(name: str) -> Palette:
    return LIGHT if name == "light" else DARK


def stylesheet(p: Palette) -> str:
    side_text = "#c9d4e0"
    return f"""
* {{ font-family: "Segoe UI", "Inter", "Helvetica Neue", Arial, sans-serif; font-size: 10pt; }}
QMainWindow, QDialog, QWidget#Page {{ background: {p.bg}; color: {p.text}; }}
QWidget {{ color: {p.text}; }}
QLabel#Muted {{ color: {p.muted}; }}
QLabel#H1 {{ font-size: 17pt; font-weight: 600; }}
QLabel#H2 {{ font-size: 12pt; font-weight: 600; }}
QLabel#Chip {{ background: {p.surface2}; border: 1px solid {p.border}; border-radius: 10px; padding: 2px 10px; color: {p.muted}; }}
QLabel#ChipOk {{ background: {p.ok_bg}; border: 1px solid {p.ok}; border-radius: 10px; padding: 2px 10px; color: {p.ok}; font-weight: 600; }}
QLabel#ChipWarn {{ background: {p.warn_bg}; border: 1px solid {p.warn}; border-radius: 10px; padding: 2px 10px; color: {p.warn}; font-weight: 600; }}
QLabel#ChipCrit {{ background: {p.crit_bg}; border: 1px solid {p.crit}; border-radius: 10px; padding: 2px 10px; color: {p.crit}; font-weight: 600; }}
QLabel#Banner {{ background: {p.warn_bg}; border: 1px solid {p.warn}; border-radius: 8px; padding: 8px 12px; color: {p.text}; }}

QFrame#Card {{ background: {p.surface}; border: 1px solid {p.border}; border-radius: 12px; }}
QLabel#KpiValue {{ font-size: 24pt; font-weight: 600; }}
QLabel#KpiLabel {{ color: {p.muted}; font-size: 9pt; text-transform: uppercase; letter-spacing: 1px; }}

QFrame#TopBar {{ background: {p.surface}; border-bottom: 1px solid {p.border}; }}
QListWidget#Nav {{ background: {p.sidebar}; border: none; color: {side_text}; padding-top: 8px; outline: 0; }}
QListWidget#Nav::item {{ padding: 10px 16px; margin: 2px 8px; border-radius: 8px; }}
QListWidget#Nav::item:selected {{ background: {p.sidebar_sel}; color: #ffffff; }}
QListWidget#Nav::item:hover {{ background: {p.sidebar_sel}; }}
QLabel#Brand {{ color: #ffffff; font-size: 13pt; font-weight: 700; padding: 14px 18px 4px 18px; background: {p.sidebar}; }}
QLabel#BrandSub {{ color: {side_text}; font-size: 8.5pt; padding: 0 18px 10px 18px; background: {p.sidebar}; }}

QPushButton {{ background: {p.surface2}; border: 1px solid {p.border}; border-radius: 8px; padding: 6px 14px; }}
QPushButton:hover {{ border-color: {p.accent}; }}
QPushButton:disabled {{ color: {p.muted}; }}
QPushButton#Primary {{ background: {p.accent}; color: {p.accent_text}; border: 1px solid {p.accent}; font-weight: 600; }}
QPushButton#Primary:disabled {{ background: {p.surface2}; color: {p.muted}; border-color: {p.border}; }}
QPushButton#Danger {{ color: {p.crit}; }}
QPushButton#Flat {{ background: transparent; border: none; color: {p.muted}; padding: 4px 8px; }}
QPushButton#Flat:hover {{ color: {p.text}; }}

QLineEdit, QComboBox, QSpinBox, QPlainTextEdit, QTextEdit {{
    background: {p.surface}; border: 1px solid {p.border}; border-radius: 6px; padding: 5px 8px;
    selection-background-color: {p.accent}; }}
QLineEdit:focus, QComboBox:focus, QSpinBox:focus, QPlainTextEdit:focus {{ border-color: {p.accent}; }}
QComboBox QAbstractItemView {{ background: {p.surface}; border: 1px solid {p.border}; selection-background-color: {p.accent}; }}
QCheckBox {{ spacing: 8px; }}

QTableView {{ background: {p.surface}; alternate-background-color: {p.surface2}; border: 1px solid {p.border};
             border-radius: 10px; gridline-color: {p.border}; selection-background-color: {p.sidebar_sel};
             selection-color: {p.text}; }}
QTableView::item {{ padding: 4px 6px; }}
QHeaderView::section {{ background: {p.header_bg}; color: {p.header_fg}; border: none; border-right: 1px solid {p.border};
                       padding: 6px 8px; font-weight: 600; }}
QTableCornerButton::section {{ background: {p.header_bg}; border: none; }}
QTabWidget::pane {{ border: 1px solid {p.border}; border-radius: 0; top: -1px; background: {p.surface}; }}
QTabBar::tab {{ background: {p.panel}; color: {p.muted}; padding: 8px 16px; border: 1px solid {p.border};
               border-bottom: none; margin-right: 2px; border-top-left-radius: 6px; border-top-right-radius: 6px; }}
QTabBar::tab:selected {{ background: {p.surface}; color: {p.text}; font-weight: 600; border-top: 3px solid {p.accent}; }}
QFrame#ToolBar {{ background: {p.panel}; border-bottom: 1px solid {p.border}; }}
QLabel#Section {{ font-weight: 600; padding: 4px 2px; }}
QLabel#OlaNote {{ color: #b45309; padding: 4px 2px; }}
QScrollBar:vertical {{ background: transparent; width: 10px; margin: 2px; }}
QScrollBar::handle:vertical {{ background: {p.border}; border-radius: 4px; min-height: 30px; }}
QScrollBar:horizontal {{ background: transparent; height: 10px; margin: 2px; }}
QScrollBar::handle:horizontal {{ background: {p.border}; border-radius: 4px; min-width: 30px; }}
QScrollBar::add-line, QScrollBar::sub-line {{ width: 0; height: 0; }}
QStatusBar {{ background: {p.surface}; border-top: 1px solid {p.border}; color: {p.muted}; }}
QToolTip {{ background: {p.surface2}; color: {p.text}; border: 1px solid {p.border}; padding: 6px; }}
QSplitter::handle {{ background: {p.border}; }}
"""
