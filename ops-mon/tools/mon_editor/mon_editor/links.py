"""[2.5] monedit:// links in OPS.mon mails: "Diagnose + runbook" opens MON Editor on that server and runs the diagnosis.

monedit://diagnose?server=<server label>&key=<issue key>&db=<database>
The handler is registered for the current Windows user only (HKCU\\Software\\Classes\\monedit) - no admin rights.
"""
from __future__ import annotations

import os
import sys
from dataclasses import dataclass
from urllib.parse import parse_qs, unquote, urlparse

SCHEME = "monedit"


@dataclass
class DiagnoseLink:
    server: str
    key: str
    database: str = ""


def parse_link(arg: str) -> DiagnoseLink | None:
    if not arg or not arg.lower().startswith(SCHEME + ":"):
        return None
    u = urlparse(arg)
    q = parse_qs(u.query)
    action = (u.netloc or u.path.strip("/")).lower()
    if action != "diagnose":
        return None
    get = lambda k: unquote(q.get(k, [""])[0]).strip()   # noqa: E731
    if not get("key"):
        return None
    return DiagnoseLink(get("server"), get("key"), get("db"))


def find_link(argv: list[str]) -> DiagnoseLink | None:
    for a in argv[1:]:
        link = parse_link(a)
        if link:
            return link
    return None


def register_protocol(exe: str | None = None) -> bool:
    """Point monedit:// at this exe (frozen build on Windows only). Safe to call on every start."""
    if os.name != "nt":
        return False
    exe = exe or (sys.executable if getattr(sys, "frozen", False) else "")
    if not exe:
        return False
    try:
        import winreg
        base = r"Software\Classes\monedit"
        with winreg.CreateKey(winreg.HKEY_CURRENT_USER, base) as k:
            winreg.SetValueEx(k, None, 0, winreg.REG_SZ, "URL:MON Editor diagnose link")
            winreg.SetValueEx(k, "URL Protocol", 0, winreg.REG_SZ, "")
        with winreg.CreateKey(winreg.HKEY_CURRENT_USER, base + r"\DefaultIcon") as k:
            winreg.SetValueEx(k, None, 0, winreg.REG_SZ, f'"{exe}",0')
        with winreg.CreateKey(winreg.HKEY_CURRENT_USER, base + r"\shell\open\command") as k:
            winreg.SetValueEx(k, None, 0, winreg.REG_SZ, f'"{exe}" "%1"')
        return True
    except OSError:
        return False


def match_profile(cfg, server: str):
    """Saved server for a link: same name, or name ignoring case / an '(instance)' suffix."""
    if not server:
        return None
    s = server.strip().lower()
    for p in cfg.profiles:
        if p.name.lower() == s:
            return p
    for p in cfg.profiles:
        if p.name.lower().split(" (")[0] == s or (p.rds_instance and p.rds_instance.lower() == s):
            return p
    return None
