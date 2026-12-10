"""Relay settings the MSI installer stores per user, and the host's write-back of later changes.

The installer wizard asks for the relay server, port, key, this computer's display name and the
relay certificate fingerprint, and writes them under HKCU. The host applies them once per distinct
installer configuration; when the user later edits them on the settings page the host writes the
new values back, so the next upgrade shows (and keeps) what is actually in use.
"""

import os

KEY = r"Software\AgentsWorkbench\AgentsHost"
FIELDS = (
    ("RelayEnabled", "enabled"),
    ("RelayServer", "server"),
    ("RelayPort", "port"),
    ("RelayKey", "key"),
    ("RelayName", "name"),
    ("RelayFingerprint", "fingerprint"),
)


def _normalize(raw):
    if not raw:
        return None
    values = {}
    for _, field in FIELDS:
        if field not in raw:
            continue
        value = str(raw[field]).strip()
        if field == "port":
            values[field] = int(value) if value.isdigit() else 18900
        elif field == "enabled":
            values[field] = value not in ("0", "false", "False", "")
        else:
            values[field] = value
    return values or None


def read():
    if os.name != "nt":
        return None
    import winreg

    raw = {}
    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, KEY) as key:
            for name, field in FIELDS:
                try:
                    raw[field] = winreg.QueryValueEx(key, name)[0]
                except FileNotFoundError:
                    pass
    except FileNotFoundError:
        return None
    return _normalize(raw)


def write(cfg):
    if os.name != "nt":
        return None
    import winreg

    with winreg.CreateKey(winreg.HKEY_CURRENT_USER, KEY) as key:
        for name, field in FIELDS:
            value = cfg.get(field)
            if field == "enabled":
                value = "1" if value else "0"
            winreg.SetValueEx(key, name, 0, winreg.REG_SZ, str(value if value is not None else ""))
    return read()
