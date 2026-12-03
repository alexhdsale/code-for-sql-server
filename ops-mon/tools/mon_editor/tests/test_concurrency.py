"""Regression (1.1.1): tabs load in parallel worker threads on ONE ODBC connection. Without MARS SQL Server
allows one active result set -> HY000 'Connection is busy with results for another command'.
MonRepository must serialize statements."""
import threading
import time
from concurrent.futures import ThreadPoolExecutor

from mon_editor.db import MonRepository


class BusyConn:
    """Behaves like a non-MARS ODBC connection: a second execute while one is running fails."""
    def __init__(self):
        self.active = 0
        self.guard = threading.Lock()
        self.autocommit = True
        self.max_seen = 0

    def cursor(self):
        return BusyCursor(self)

    def close(self):
        pass


class BusyCursor:
    def __init__(self, conn):
        self.conn = conn
        self.description = None
        self._rows = []

    def execute(self, sql, params):
        with self.conn.guard:
            if self.conn.active:
                raise Exception("('HY000', '[HY000] [Microsoft][ODBC Driver 18 for SQL Server]"
                                "Connection is busy with results for another command (0)')")
            self.conn.active += 1
            self.conn.max_seen = max(self.conn.max_seen, self.conn.active)
        time.sleep(0.02)
        self.description = [("n",)]
        self._rows = [(1,)]
        return self

    def fetchall(self):
        rows, self._rows = self._rows, []
        return rows

    def nextset(self):
        return False

    def close(self):
        with self.conn.guard:
            self.conn.active -= 1


class FakeConnector:
    def __init__(self):
        self.conn = BusyConn()

    def connect(self):
        return self.conn


def test_parallel_loads_share_one_connection_without_busy_error():
    c = FakeConnector()
    repo = MonRepository(c)
    with ThreadPoolExecutor(max_workers=9) as ex:          # 9 tabs refreshing at once
        results = list(ex.map(lambda i: repo.one("SELECT 1 AS n;").rows[0][0], range(27)))
    assert results == [1] * 27
    assert c.conn.max_seen == 1
