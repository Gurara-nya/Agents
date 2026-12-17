"""Build a per-user Windows Installer package using the Windows SDK in CPython 3.12."""

import ctypes
import hashlib
import uuid
from contextlib import contextmanager
from pathlib import Path

from .wizard import add_wizard

UPGRADE_CODE = "{B40513C5-72DB-49D0-857B-29DCD4A043C9}"
SETTINGS_KEY = r"Software\AgentsWorkbench\AgentsHost"
RUN_KEY = r"Software\Microsoft\Windows\CurrentVersion\Run"
# Relay settings asked by the wizard; kept in SETTINGS_KEY so upgrades show them again and the host reads them.
RELAY_VALUES = (
    ("RelayServer", "RELAYSERVER"),
    ("RelayPort", "RELAYPORT"),
    ("RelayKey", "RELAYKEY"),
    ("RelayName", "RELAYNAME"),
    ("RelayFingerprint", "RELAYFP"),
)


def guid(name):
    return "{" + str(uuid.uuid5(uuid.UUID(UPGRADE_CODE), name)).upper() + "}"


def chinese_database(path):
    # MSI string pools have their own code page, independent of the build PC's locale.
    archive = path.parent / "codepage.idt"
    archive.write_bytes(b"\r\n\r\n936\t_ForceCodepage\r\n")
    api = ctypes.windll.msi
    handle = ctypes.c_uint()
    result = api.MsiOpenDatabaseW(str(path), ctypes.c_void_p(1), ctypes.byref(handle))
    if result:
        raise ctypes.WinError(result)
    try:
        result = api.MsiDatabaseImportW(handle, str(path.parent), archive.name)
        if result:
            raise ctypes.WinError(result)
        result = api.MsiDatabaseCommit(handle)
        if result:
            raise ctypes.WinError(result)
    finally:
        api.MsiCloseHandle(handle)


def add_program_files(msi, db, folder, directories, components, *, product, feature, executable, exe_id, component_guid):
    cab = msi.CAB(product + ".cab")
    parents = {Path("."): "INSTALLFOLDER"}
    files = []
    for index, path in enumerate(sorted(folder.rglob("*")), 1):
        relative = path.relative_to(folder)
        identifier = hashlib.sha256(relative.as_posix().lower().encode()).hexdigest()[:24]
        filename = f"P{index:07X}|{path.name}"
        if path.is_dir():
            parents[relative] = "D" + identifier
            directories.append((parents[relative], parents[relative.parent], filename))
            continue
        file_id = exe_id if relative == Path(executable) else "F" + identifier
        component = "C" + identifier
        components.append(
            (
                component,
                component_guid("file/" + relative.as_posix()),
                parents[relative.parent],
                256,
                None,
                file_id,
            )
        )
        sequence, _ = cab.append(str(path), path.name, file_id)
        files.append(
            (
                file_id,
                component,
                filename,
                path.stat().st_size,
                None,
                None,
                512,
                sequence,
            )
        )
    if not any(f[0] == exe_id for f in files):
        raise ValueError(f"Missing {executable}")
    msi.add_data(db, "Directory", directories)
    msi.add_data(db, "Component", components)
    msi.add_data(db, "Feature", [(feature, None, product, None, 1, 1, "INSTALLFOLDER", 0)])
    msi.add_data(db, "FeatureComponents", [(feature, row[0]) for row in components])
    msi.add_data(db, "File", files)
    cab.commit(db)


def payload(msi, db, folder):
    directories = [
        ("TARGETDIR", None, "SourceDir"),
        ("LocalAppDataFolder", "TARGETDIR", "."),
        ("ProgramsDir", "LocalAppDataFolder", "Programs"),
        ("INSTALLFOLDER", "ProgramsDir", "AGENTS~1|AgentsHost"),
        ("ProgramMenuFolder", "TARGETDIR", "."),
        ("HOSTMENU", "ProgramMenuFolder", "AGENTS~1|AgentsHost"),
    ]
    components = [
        ("Settings", guid("settings"), "INSTALLFOLDER", 256 + 4, None, "SavedPort"),
        (
            "Login",
            guid("login"),
            "INSTALLFOLDER",
            256 + 4 + 64,
            'AUTOSTART="1"',
            "LoginEntry",
        ),
    ]
    add_program_files(msi, db, folder, directories, components, product="AgentsHost", feature="Host",
                      executable="AgentsHost.exe", exe_id="HostExe", component_guid=guid)
    msi.add_data(
        db,
        "Registry",
        [
            ("SavedPort", 1, SETTINGS_KEY, "Port", "[HOSTPORT]", "Settings"),
            ("SavedRelayEnabled", 1, SETTINGS_KEY, "RelayEnabled", "[RELAYENABLED]", "Settings"),
            ("SavedRelayServer", 1, SETTINGS_KEY, "RelayServer", "[RELAYSERVER]", "Settings"),
            ("SavedRelayPort", 1, SETTINGS_KEY, "RelayPort", "[RELAYPORT]", "Settings"),
            ("SavedRelayKey", 1, SETTINGS_KEY, "RelayKey", "[RELAYKEY]", "Settings"),
            ("SavedRelayName", 1, SETTINGS_KEY, "RelayName", "[RELAYNAME]", "Settings"),
            ("SavedRelayFingerprint", 1, SETTINGS_KEY, "RelayFingerprint", "[RELAYFP]", "Settings"),
            (
                "LoginEntry",
                1,
                RUN_KEY,
                "AgentsHostBackend",
                '"[#HostExe]" serve --port [HOSTPORT]',
                "Login",
            ),
        ],
    )
    shortcuts = (
        ("StartHost", "Start|启动 AgentsHost", "[#HostExe]", "start --port [HOSTPORT]", "启动主机并显示连接地址和配对步骤"),
        ("HostSettings", "Settings|主机设置", "[#HostExe]", "settings --port [HOSTPORT]", "远程访问（经你的服务器转发）、配对码和已配对设备"),
        ("DiagnoseHost", "Diagnose|环境诊断", "[#HostExe]", "diagnose --port [HOSTPORT]", "连不上或成员不回答时，查看原因和解决办法"),
        ("Guide", "Guide|使用指南", "[INSTALLFOLDER]QUICKSTART.txt", None, "第一次连接、安装 AI 工具和升级的说明"),
    )
    msi.add_data(db, "Shortcut", [
        (key, "HOSTMENU", name, "Settings", target, args, description, None, "Agents.ico", 0, 1, "INSTALLFOLDER")
        for key, name, target, args, description in shortcuts
    ])
    msi.add_data(db, "RemoveFile", [("CleanMenu", "Settings", None, "HOSTMENU", 2)])


def sequences(msi, db, version):
    msi.add_data(
        db,
        "Upgrade",
        [
            (UPGRADE_CODE, None, version, None, 0, None, "OLDERPRODUCT"),
            (UPGRADE_CODE, version, None, None, 2, None, "NEWERPRODUCT"),
        ],
    )
    msi.add_data(
        db,
        "RegLocator",
        [
            ("PortLookup", 1, SETTINGS_KEY, "Port", 18),
            ("LoginLookup", 1, RUN_KEY, "AgentsHostBackend", 18),
        ]
        + [(f"{name}Lookup", 1, SETTINGS_KEY, name, 18) for name, _ in RELAY_VALUES],
    )
    msi.add_data(
        db,
        "AppSearch",
        [("SAVEDPORT", "PortLookup"), ("SAVEDLOGIN", "LoginLookup")]
        + [(f"SAVED{prop}", f"{name}Lookup") for name, prop in RELAY_VALUES],
    )
    msi.add_data(
        db,
        "CustomAction",
        [
            ("ReadPort", 51, "HOSTPORT", "[SAVEDPORT]"),
            ("DefaultPort", 51, "HOSTPORT", "18820"),
            ("ReadLogin", 51, "AUTOSTART", "1"),
            ("DefaultLogin", 51, "AUTOSTART", "0"),
            ("CheckLogin", 51, "LoginChoice", "1"),
            ("MaintenanceCaption", 51, "ApplyCaption", "保存并修复"),
            ("RepairInstalled", 51, "REINSTALL", "ALL"),
            ("StartHost", 18 + 192, "HostExe", "start --port [HOSTPORT]"),
            ("DefaultRelayPort", 51, "RELAYPORT", "18900"),
            ("DefaultRelayName", 51, "RELAYNAME", "[ComputerName]"),
            ("RelayOn", 51, "RELAYENABLED", "1"),
            ("RelayOff", 51, "RELAYENABLED", "0"),
        ]
        + [(f"Read{prop}", 51, prop, f"[SAVED{prop}]") for _, prop in RELAY_VALUES],
    )
    msi.add_data(
        db,
        "LaunchCondition",
        [
            (
                "Installed OR (VersionNT64 AND NOT ALLUSERS)",
                "请使用 Windows x64，并为当前用户安装。",
            ),
            (
                "Installed OR NOT NEWERPRODUCT",
                "这台电脑已经安装了更高版本的 AgentsHost。",
            ),
            (
                'REMOVE="ALL" OR (HOSTPORT >= 1 AND HOSTPORT <= 65535)',
                "端口必须是 1 至 65535 的整数。",
            ),
            (
                'REMOVE="ALL" OR AUTOSTART="0" OR AUTOSTART="1"',
                "AUTOSTART 请填写 0 或 1。",
            ),
            (
                'REMOVE="ALL" OR NOT RELAYSERVER OR RELAYKEY',
                "填写了转发服务器（RELAYSERVER）时也要填写转发密钥（RELAYKEY）。",
            ),
            (
                'REMOVE="ALL" OR NOT RELAYSERVER OR (RELAYPORT >= 1 AND RELAYPORT <= 65535)',
                "转发端口（RELAYPORT）必须是 1 至 65535 的整数。",
            ),
        ],
    )
    common = [
        ("FindRelatedProducts", None, 200),
        ("AppSearch", None, 400),
        ("ReadPort", "NOT HOSTPORT AND SAVEDPORT", 401),
        ("DefaultPort", "NOT HOSTPORT", 402),
        ("ReadLogin", "NOT AUTOSTART AND SAVEDLOGIN", 403),
        ("DefaultLogin", "NOT AUTOSTART", 404),
    ]
    common += [(f"Read{prop}", f"NOT {prop} AND SAVED{prop}", 405 + i) for i, (_, prop) in enumerate(RELAY_VALUES)]
    common += [
        ("DefaultRelayPort", "NOT RELAYPORT", 407 + len(RELAY_VALUES)),
        ("DefaultRelayName", "NOT RELAYNAME", 408 + len(RELAY_VALUES)),
    ]
    add_sequences(
        msi, db, common,
        ui_steps=[("CheckLogin", 'AUTOSTART="1"', 1005)],
        execute_steps=[("RelayOn", "RELAYSERVER AND RELAYKEY", 430),
                       ("RelayOff", "NOT (RELAYSERVER AND RELAYKEY)", 431)],
    )


def add_sequences(msi, db, common, *, ui_steps, execute_steps):
    common += [
        ("LaunchConditions", None, 420),
        ("CostInitialize", None, 800),
        ("FileCost", None, 900),
        ("CostFinalize", None, 1000),
    ]
    msi.add_data(
        db,
        "InstallUISequence",
        common + ui_steps
        + [
            ("MaintenanceCaption", "Installed", 1006),
            ("OptionsDlg", "NOT REMOVE AND NOT REINSTALL AND UILevel=5", 1100),
            ("ProgressDlg", None, 1250),
            ("ExecuteAction", None, 1300),
            ("FinishDlg", None, -1),
            ("CancelDlg", None, -2),
            ("ErrorDlg", None, -3),
        ],
    )
    actions = [
        ("InstallValidate", 1400),
        ("InstallInitialize", 1500),
        ("RemoveExistingProducts", 1510),
        ("ProcessComponents", 1600),
        ("UnpublishFeatures", 1800),
        ("RemoveRegistryValues", 2600),
        ("RemoveShortcuts", 3200),
        ("RemoveFiles", 3500),
        ("InstallFiles", 4000),
        ("CreateShortcuts", 4500),
        ("WriteRegistryValues", 5000),
        ("RegisterUser", 6000),
        ("RegisterProduct", 6100),
        ("PublishFeatures", 6300),
        ("PublishProduct", 6400),
        ("InstallFinalize", 6600),
    ]
    msi.add_data(
        db,
        "InstallExecuteSequence",
        common + execute_steps
        + [("RepairInstalled", "Installed AND NOT REMOVE AND NOT REINSTALL", 425)]
        + [(name, None, pos) for name, pos in actions],
    )


@contextmanager
def database(target, product, product_code, version, upgrade_code, properties):
    try:
        import msilib as msi
        from msilib import schema
    except ImportError as exc:
        raise SystemExit("Use Windows x64 CPython 3.12 to build the MSI.") from exc
    if not msi.Win64:
        raise SystemExit("The MSI requires a 64-bit x86 Python builder.")
    path = target
    db = msi.init_database(
        str(path),
        schema,
        product,
        product_code,
        version,
        "Agents Workbench",
    )
    db.Close()
    chinese_database(path)
    db = msi.OpenDatabase(str(path), msi.MSIDBOPEN_TRANSACT)
    try:
        summary = db.GetSummaryInformation(10)
        for key, value in (
            (msi.PID_CODEPAGE, 936),
            (msi.PID_TEMPLATE, "x64;2052"),
            (msi.PID_PAGECOUNT, 500),
            (msi.PID_WORDCOUNT, 10),
        ):
            summary.SetProperty(key, value)
        summary.Persist()
        view = db.OpenView("UPDATE `Property` SET `Value`='2052' WHERE `Property`='ProductLanguage'")
        view.Execute(None)
        view.Close()
        icon = Path(__file__).resolve().parents[2] / "client/windows/runner/resources/app_icon.ico"
        msi.add_data(db, "Icon", [("Agents.ico", msi.Binary(str(icon)))])
        msi.add_data(
            db,
            "Property",
            [
                ("ARPPRODUCTICON", "Agents.ico"),
                ("UpgradeCode", upgrade_code),
                ("ARPNOMODIFY", "1"),
                *properties,
                ("MSIRESTARTMANAGERCONTROL", "DisableShutdown"),
                ("DefaultUIFont", "Body"),
                ("ErrorDialog", "SystemErrorDlg"),
                ("StartWhenDone", "1"),
                ("ApplyCaption", "安装"),
                ("REINSTALLMODE", "amus"),
            ],
        )
        yield msi, db
        db.Commit()
    finally:
        db.Close()


def build(folder, target, version):
    properties = [
        ("SecureCustomProperties",
         "OLDERPRODUCT;NEWERPRODUCT;HOSTPORT;AUTOSTART;INSTALLFOLDER;HOSTMENU;"
         "RELAYSERVER;RELAYPORT;RELAYKEY;RELAYNAME;RELAYFP;RELAYENABLED"),
        ("MsiHiddenProperties", "RELAYKEY;SAVEDRELAYKEY"),
    ]
    with database(target, "AgentsHost", guid("product/" + version), version, UPGRADE_CODE, properties) as (msi, db):
        payload(msi, db, folder)
        sequences(msi, db, version)
        add_wizard(msi, db)
