"""Qt table models, the ON/OFF pill delegate and a small background-task helper."""
from __future__ import annotations

import traceback
from typing import Any, Callable

from PySide6.QtCore import (QAbstractTableModel, QEvent, QModelIndex, QObject, QRectF, QRunnable,
                            QSortFilterProxyModel, Qt, QThreadPool, Signal)
from PySide6.QtGui import QBrush, QColor, QFont, QPainter, QPen
from PySide6.QtWidgets import QStyle, QStyledItemDelegate, QStyleOptionViewItem

from ..db import ChangeSet, ResultSet, to_text
from .theme import Palette

ROLE_RAW = Qt.UserRole + 1
ROLE_BIT = Qt.UserRole + 2          # True / False / None for bit columns
ROLE_PENDING = Qt.UserRole + 3
ROLE_DISABLED = Qt.UserRole + 4     # reason string when a bit cell is overridden by a global switch


# ----------------------------------------------------------------------------------------------
#  Background tasks (keep the UI responsive while SQL / AWS calls run)
# ----------------------------------------------------------------------------------------------
class _TaskSignals(QObject):
    done = Signal(object)
    failed = Signal(str)


class Task(QRunnable):
    def __init__(self, fn: Callable[[], Any]):
        super().__init__()
        self.fn = fn
        self.signals = _TaskSignals()
        self.setAutoDelete(True)

    def run(self) -> None:
        try:
            res = self.fn()
        except Exception as exc:  # surfaced in the UI
            msg = str(exc) or type(exc).__name__
            if not getattr(exc, "__module__", "").startswith("mon_editor"):
                msg = f"{type(exc).__name__}: {msg}"
                traceback.print_exc()
            self.signals.failed.emit(msg)
        else:
            self.signals.done.emit(res)


def run_task(fn: Callable[[], Any], on_done: Callable[[Any], None], on_fail: Callable[[str], None]) -> Task:
    t = Task(fn)
    t.signals.done.connect(on_done)
    t.signals.failed.connect(on_fail)
    QThreadPool.globalInstance().start(t)
    return t


# ----------------------------------------------------------------------------------------------
#  Read-only result set model with status coloring
# ----------------------------------------------------------------------------------------------
STATUS_WORDS_CRIT = {"CRITICAL", "FAILED", "OVERDUE", "MISSING", "CORRUPTION", "NONE", "NEVER_SUCCEEDED", "NOT_FOUND", "ERROR"}
STATUS_WORDS_WARN = {"WARNING", "GAPS", "SHORT", "DISABLED", "SKIPPED", "WARN", "PENDING", "STILL OPEN"}
STATUS_WORDS_OK = {"OK", "RESOLVED", "SENT", "COMPLETED", "ACKNOWLEDGED"}


class ResultModel(QAbstractTableModel):
    def __init__(self, palette: Palette, headers: dict[str, str] | None = None, parent=None):
        super().__init__(parent)
        self.p = palette
        self.rs = ResultSet([], [])
        self.headers = headers or {}
        self.status_cols: set[str] = {"severity", "status", "health_status", "workflow_state", "alert_status",
                                      "Status", "Result", "result", "Outcome", "outcome", "change_type", "Health"}

    def set_palette(self, p: Palette) -> None:
        self.p = p
        if self.rowCount():
            self.dataChanged.emit(self.index(0, 0), self.index(self.rowCount() - 1, self.columnCount() - 1))

    def load(self, rs: ResultSet) -> None:
        self.beginResetModel()
        self.rs = rs
        self.endResetModel()

    def rowCount(self, parent=QModelIndex()) -> int:
        return 0 if parent.isValid() else len(self.rs.rows)

    def columnCount(self, parent=QModelIndex()) -> int:
        return 0 if parent.isValid() else len(self.rs.columns)

    def headerData(self, section, orientation, role=Qt.DisplayRole):
        if role == Qt.DisplayRole and orientation == Qt.Horizontal and section < len(self.rs.columns):
            c = self.rs.columns[section]
            return self.headers.get(c, c.replace("_", " ").strip().capitalize() if c.islower() else c)
        return None

    def row_dict(self, row: int) -> dict:
        return dict(zip(self.rs.columns, self.rs.rows[row]))

    def data(self, index, role=Qt.DisplayRole):
        if not index.isValid():
            return None
        v = self.rs.rows[index.row()][index.column()]
        col = self.rs.columns[index.column()]
        if role == Qt.DisplayRole:
            t = to_text(v)
            return t if len(t) < 400 else t[:400] + " ..."
        if role == ROLE_RAW:
            return v
        if role == Qt.ToolTipRole:
            t = to_text(v)
            return t if len(t) > 40 else None
        if col in self.status_cols and isinstance(v, str):
            u = v.strip().upper()
            fg, bg = None, None
            if u in STATUS_WORDS_CRIT or u.startswith("CRIT"):
                fg, bg = self.p.crit, self.p.crit_bg
            elif u in STATUS_WORDS_WARN:
                fg, bg = self.p.warn, self.p.warn_bg
            elif u in STATUS_WORDS_OK:
                fg, bg = self.p.ok, self.p.ok_bg
            if role == Qt.ForegroundRole and fg:
                return QBrush(QColor(fg))
            if role == Qt.BackgroundRole and bg:
                return QBrush(QColor(bg))
            if role == Qt.FontRole and fg:
                f = QFont()
                f.setBold(True)
                return f
        if role == Qt.TextAlignmentRole and isinstance(v, (int, float)) and not isinstance(v, bool):
            return int(Qt.AlignRight | Qt.AlignVCenter)
        return None


# ----------------------------------------------------------------------------------------------
#  Editable model bound to a ChangeSet (check matrix, server checks, settings)
# ----------------------------------------------------------------------------------------------
class EditableModel(QAbstractTableModel):
    changed = Signal()
    rejected = Signal(str)

    def __init__(self, tab: str, key_col: str, editable: list[str], bit_cols: list[str],
                 changes: ChangeSet, palette: Palette, version_col: str | None = "modified_utc",
                 headers: dict[str, str] | None = None, tooltips: dict[str, str] | None = None, parent=None):
        super().__init__(parent)
        self.tab, self.key_col, self.editable, self.bit_cols = tab, key_col, editable, set(bit_cols)
        self.changes, self.p, self.version_col = changes, palette, version_col
        self.headers = headers or {}
        self.tooltips = tooltips or {}
        self.disabled_cols: dict[str, str] = {}          # column -> reason (global switch off)
        self.row_readonly: Callable[[dict, str], str | None] = lambda row, col: None
        self.validator: Callable[[dict, str, Any], str | None] = lambda row, col, value: None
        self.rs = ResultSet([], [])
        self._key_idx = 0
        self._ver_idx = None

    def set_palette(self, p: Palette) -> None:
        self.p = p
        self.refresh_all()

    def load(self, rs: ResultSet) -> None:
        self.beginResetModel()
        self.rs = rs
        self._key_idx = rs.columns.index(self.key_col) if self.key_col in rs.columns else 0
        self._ver_idx = rs.columns.index(self.version_col) if self.version_col and self.version_col in rs.columns else None
        self.endResetModel()

    def refresh_all(self) -> None:
        if self.rowCount() and self.columnCount():
            self.dataChanged.emit(self.index(0, 0), self.index(self.rowCount() - 1, self.columnCount() - 1))

    def rowCount(self, parent=QModelIndex()) -> int:
        return 0 if parent.isValid() else len(self.rs.rows)

    def columnCount(self, parent=QModelIndex()) -> int:
        return 0 if parent.isValid() else len(self.rs.columns)

    def column(self, name: str) -> int:
        return self.rs.columns.index(name) if name in self.rs.columns else -1

    def key(self, row: int) -> str:
        return str(self.rs.rows[row][self._key_idx])

    def row_dict(self, row: int) -> dict:
        d = dict(zip(self.rs.columns, self.rs.rows[row]))
        for col in self.rs.columns:
            ch = self.changes.pending(self.tab, self.key(row), col)
            if ch:
                d[col] = ch.new
        return d

    def headerData(self, section, orientation, role=Qt.DisplayRole):
        if orientation != Qt.Horizontal or section >= len(self.rs.columns):
            return None
        c = self.rs.columns[section]
        if role == Qt.DisplayRole:
            return self.headers.get(c, c.replace("_", " ").capitalize())
        if role == Qt.ToolTipRole:
            tip = self.tooltips.get(c)
            if c in self.disabled_cols:
                tip = (tip + "\n\n" if tip else "") + self.disabled_cols[c]
            return tip
        return None

    def _value(self, row: int, col_idx: int):
        col = self.rs.columns[col_idx]
        ch = self.changes.pending(self.tab, self.key(row), col)
        return (ch.new, ch) if ch else (self.rs.rows[row][col_idx], None)

    def data(self, index, role=Qt.DisplayRole):
        if not index.isValid():
            return None
        col = self.rs.columns[index.column()]
        v, ch = self._value(index.row(), index.column())
        if role == ROLE_BIT:
            return None if col not in self.bit_cols or v is None else bool(v)
        if role == ROLE_PENDING:
            return ch is not None
        if role == ROLE_DISABLED:
            if col in self.disabled_cols:
                return self.disabled_cols[col]
            return self.row_readonly(self.row_dict(index.row()), col)
        if role == ROLE_RAW:
            return v
        if role in (Qt.DisplayRole, Qt.EditRole):
            if col in self.bit_cols:
                return None
            return to_text(v) if role == Qt.DisplayRole else ("" if v is None else str(v))
        if role == Qt.BackgroundRole and ch is not None and col not in self.bit_cols:
            return QBrush(QColor(self.p.pending_bg))
        if role == Qt.ForegroundRole:
            if col not in self.editable:
                return QBrush(QColor(self.p.muted)) if col not in (self.key_col,) else None
        if role == Qt.FontRole and col == self.key_col:
            f = QFont()
            f.setBold(True)
            return f
        if role == Qt.ToolTipRole:
            if ch is not None:
                return f"Changed (not applied): {to_text(ch.old) or '(empty)'}  ->  {to_text(ch.new) or '(empty)'}"
            reason = self.data(index, ROLE_DISABLED)
            if reason:
                return reason
            t = to_text(v)
            return t if len(t) > 40 else self.tooltips.get(col)
        return None

    def flags(self, index):
        if not index.isValid():
            return Qt.NoItemFlags
        f = Qt.ItemIsEnabled | Qt.ItemIsSelectable
        col = self.rs.columns[index.column()]
        if col in self.editable and col not in self.bit_cols and not self.data(index, ROLE_DISABLED):
            f |= Qt.ItemIsEditable
        return f

    def setData(self, index, value, role=Qt.EditRole):
        if not index.isValid() or role != Qt.EditRole:
            return False
        col = self.rs.columns[index.column()]
        if col not in self.editable or self.data(index, ROLE_DISABLED):
            return False
        row = index.row()
        orig = self.rs.rows[row][index.column()]
        if col in self.bit_cols:
            value = bool(value)
        elif isinstance(value, str):
            value = value.strip() if self.tab != "settings" else value
            if self.tab != "settings" and value == "":
                value = None
            elif col in ("retention_days", "storage_retention_days") and value is not None:
                try:
                    value = int(value)
                except ValueError:
                    self.rejected.emit(f"{col}: whole number of days, or empty for the default.")
                    return False
        err = self.validator(dict(zip(self.rs.columns, self.rs.rows[row])), col, value)
        if err:
            self.rejected.emit(err)
            return False
        version = self.rs.rows[row][self._ver_idx] if self._ver_idx is not None else None
        self.changes.stage(self.tab, self.key(row), col, orig, value, version)
        self.dataChanged.emit(index, index)
        self.changed.emit()
        return True

    def set_many(self, indexes: list[QModelIndex], value: bool) -> int:
        n = 0
        for ix in indexes:
            col = self.rs.columns[ix.column()]
            if col in self.bit_cols and col in self.editable and not self.data(ix, ROLE_DISABLED):
                if self.data(ix, ROLE_BIT) is not None and self.data(ix, ROLE_BIT) != value:
                    self.setData(ix, value)
                    n += 1
        return n


class FilterProxy(QSortFilterProxyModel):
    def __init__(self, parent=None):
        super().__init__(parent)
        self.setFilterCaseSensitivity(Qt.CaseInsensitive)
        self.setFilterKeyColumn(-1)
        self.setSortRole(ROLE_RAW)

    def lessThan(self, left, right):
        a, b = left.data(ROLE_RAW), right.data(ROLE_RAW)
        if a is None:
            return b is not None
        if b is None:
            return False
        try:
            return a < b
        except TypeError:
            return str(a) < str(b)


# ----------------------------------------------------------------------------------------------
#  ON/OFF pill delegate
# ----------------------------------------------------------------------------------------------
class PillDelegate(QStyledItemDelegate):
    def __init__(self, palette: Palette, parent=None):
        super().__init__(parent)
        self.p = palette

    def set_palette(self, p: Palette) -> None:
        self.p = p

    def paint(self, painter: QPainter, option: QStyleOptionViewItem, index) -> None:
        bit = index.data(ROLE_BIT)
        if bit is None:                      # text / number cell: normal painting
            super().paint(painter, option, index)
            return
        painter.save()
        painter.setRenderHint(QPainter.Antialiasing)
        selected = bool(option.state & QStyle.State_Selected)
        disabled = index.data(ROLE_DISABLED)
        pending = index.data(ROLE_PENDING)
        w, h = 56, 20
        r = QRectF(option.rect.center().x() - w / 2, option.rect.center().y() - h / 2, w, h)
        # same states as the PowerShell editor: GREEN = ON, RED = OFF, GREY = n/a, ORANGE frame = changed
        if disabled:
            fill, text = QColor(self.p.na), "n/a"
        elif bit:
            fill, text = QColor(self.p.on), "ON"
        else:
            fill, text = QColor(self.p.off_red), "OFF"
        fg = QColor("#ffffff")
        pen = QPen(QColor(self.p.pending), 2.5) if pending else QPen(fill, 1)
        painter.setPen(pen)
        painter.setBrush(fill)
        painter.drawRoundedRect(r, 5, 5)
        if selected:
            painter.setPen(QPen(QColor(self.p.select_frame), 1.5))
            painter.setBrush(Qt.NoBrush)
            painter.drawRect(QRectF(option.rect).adjusted(1, 1, -2, -2))
        f = QFont(option.font)
        f.setPointSizeF(max(7.0, f.pointSizeF() - 1.5))
        f.setBold(True)
        painter.setFont(f)
        painter.setPen(fg)
        painter.drawText(r, Qt.AlignCenter, text + (" *" if pending else ""))
        painter.restore()

    def editorEvent(self, event, model, option, index) -> bool:
        if index.data(ROLE_BIT) is None or index.data(ROLE_DISABLED):
            return False
        if event.type() == QEvent.MouseButtonRelease and event.button() == Qt.LeftButton:
            return model.setData(index, not bool(index.data(ROLE_BIT)), Qt.EditRole)
        if event.type() == QEvent.KeyPress and event.key() in (Qt.Key_Space, Qt.Key_Return):
            return model.setData(index, not bool(index.data(ROLE_BIT)), Qt.EditRole)
        return False
