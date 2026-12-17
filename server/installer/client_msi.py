"""Per-user Windows desktop installer, independent of AgentsHost."""

import hashlib
import os
from pathlib import Path
import tempfile
import uuid

from .build_msi import add_program_files, add_sequences, database
from .wizard import add_progress_dialogs, dialog_factory

UPGRADE_CODE = "{ACCFEB5E-61D4-47F1-B364-B1BD3ECAA839}"
CLIENT_KEY = r"Software\AgentsWorkbench\AgentsClient"


def guid(name):
    return "{" + str(uuid.uuid5(uuid.UUID(UPGRADE_CODE), name)).upper() + "}"


def add_wizard(msi, db):
    page = dialog_factory(msi, db, "Agents")
    msi.add_data(db, "CheckBox", [("StartWhenDone", "1")])
    intro = page("OptionsDlg", "安装 Agents 客户端", "Apply", "Apply", "Cancel")
    intro.text("Intro", 18, 51, 354, 30, 3,
               "为当前 Windows 用户安装 Agents [ProductVersion]。安装完成后，从开始菜单打开 Agents，连接本机或远程电脑。")
    intro.text("Location", 18, 91, 354, 30, 3, "安装位置  [INSTALLFOLDER]")
    intro.text("Upgrade", 18, 128, 354, 42, 3,
               "升级前请从托盘退出 Agents。连接记录和配对会自动沿用。AgentsHost 可单独安装和管理。")
    apply = intro.pushbutton("Apply", 234, 197, 75, 18, 3, "[ApplyCaption]", "Cancel")
    apply.event("[REINSTALL]", "ALL", "Installed", 1)
    apply.event("EndDialog", "Return", "1", 2)
    intro.pushbutton("Cancel", 316, 197, 56, 18, 3, "取消", "Remove").event("EndDialog", "Exit")
    remove = intro.pushbutton("Remove", 18, 197, 62, 18, 3, "卸载…", "Apply")
    remove.condition("Hide", "NOT Installed")
    remove.event("NewDialog", "RemoveDlg", "Installed")

    confirm = page("RemoveDlg", "卸载 Agents 客户端", "Back", "Back", "Back")
    confirm.text("Info", 18, 57, 350, 68, 3,
                 "卸载将移除客户端和开始菜单快捷方式。个人设置、连接记录和设备配对将保留。")
    confirm.pushbutton("Back", 244, 197, 60, 18, 3, "返回", "Remove").event("NewDialog", "OptionsDlg")
    action = confirm.pushbutton("Remove", 312, 197, 60, 18, 3, "确认卸载", "Back")
    action.event("[REMOVE]", "ALL", "1", 1)
    action.event("EndDialog", "Return", "1", 2)
    add_progress_dialogs(msi, db, page, "Agents", "请右键任务栏托盘中的 Agents，选择「退出 Agents」，再点「重试」。")

    done = page("FinishDlg", "操作已完成", "Finish", "Finish", "Finish")
    done.text("Ready", 18, 52, 354, 58, 3,
              "从开始菜单打开 Agents。首次连接时，在目标电脑的 AgentsHost 获取 6 位配对码。"
              "在「设置 → 更新」可以下载安装新版本。").condition("Hide", 'REMOVE~="ALL"')
    done.text("Removed", 18, 52, 354, 50, 1, "Agents 客户端已卸载。").condition("Hide", 'NOT (REMOVE~="ALL")')
    done.checkbox("Launch", 18, 146, 354, 18, 3, "StartWhenDone", "现在打开 Agents", "Finish").condition(
        "Hide", 'REMOVE~="ALL"')
    finish = done.pushbutton("Finish", 312, 197, 60, 18, 3, "完成", "Launch")
    finish.event("DoAction", "StartClient", 'StartWhenDone AND NOT (REMOVE~="ALL")', 1)
    finish.event("EndDialog", "Return", "1", 2)
    for name, title, message in (
        ("CancelDlg", "已取消安装", "需要时可以重新打开安装包。"),
        ("ErrorDlg", "安装未完成", "请先从托盘退出 Agents，确认安装位置可写后重试。"),
    ):
        dialog = page(name, title, "Close", "Close", "Close")
        dialog.text("Details", 18, 60, 354, 65, 3, message)
        dialog.pushbutton("Close", 312, 197, 60, 18, 3, "关闭", "Close").event("EndDialog", "Return")
    msi.add_data(db, "ActionText", [
        ("InstallFiles", "正在安装客户端文件…", None),
        ("CreateShortcuts", "正在创建开始菜单快捷方式…", None),
        ("RemoveFiles", "正在移除旧文件…", None),
    ])


def build(folder, target, version):
    if (folder / "AgentsHost").exists() or (folder / "AgentsHost.exe").exists():
        raise ValueError("Package the standalone client before adding the bundled host")
    properties = [("SecureCustomProperties", "OLDERPRODUCT;NEWERPRODUCT;INSTALLFOLDER;CLIENTMENU")]
    with database(target, "Agents", guid("product/" + version), version, UPGRADE_CODE, properties) as (msi, db):
        directories = [
            ("TARGETDIR", None, "SourceDir"),
            ("LocalAppDataFolder", "TARGETDIR", "."),
            ("ProgramsDir", "LocalAppDataFolder", "Programs"),
            ("INSTALLFOLDER", "ProgramsDir", "AGENTS~2|AgentsClient"),
            ("ProgramMenuFolder", "TARGETDIR", "."),
            ("CLIENTMENU", "ProgramMenuFolder", "."),
        ]
        components = [("StartMenu", guid("menu"), "INSTALLFOLDER", 256 + 4, None, "ClientLocation")]
        add_program_files(msi, db, folder, directories, components, product="Agents", feature="Client",
                          executable="agents_client.exe", exe_id="ClientExe", component_guid=guid)
        msi.add_data(db, "Registry", [
            ("ClientLocation", 1, CLIENT_KEY, "InstallLocation", "[INSTALLFOLDER]", "StartMenu"),
        ])
        msi.add_data(db, "Shortcut", [
            ("AgentsClient", "CLIENTMENU", "Agents", "StartMenu", "[#ClientExe]", None,
             "连接本机或远程 AgentsHost", None, "Agents.ico", 0, 1, "INSTALLFOLDER"),
        ])
        msi.add_data(db, "Upgrade", [
            (UPGRADE_CODE, None, version, None, 0, None, "OLDERPRODUCT"),
            (UPGRADE_CODE, version, None, None, 2, None, "NEWERPRODUCT"),
        ])
        msi.add_data(db, "LaunchCondition", [
            ("Installed OR (VersionNT64 AND NOT ALLUSERS)", "请为当前用户安装 Windows x64 客户端。"),
            ("Installed OR NOT NEWERPRODUCT", "已安装更高版本的 Agents 客户端。"),
        ])
        msi.add_data(db, "CustomAction", [
            ("MaintenanceCaption", 51, "ApplyCaption", "修复"),
            ("RepairInstalled", 51, "REINSTALL", "ALL"),
            ("StartClient", 18 + 192, "ClientExe", None),
        ])
        add_sequences(msi, db, [("FindRelatedProducts", None, 200)], ui_steps=[], execute_steps=[])
        add_wizard(msi, db)


def publish(folder: Path, dist: Path, version: str):
    name = f"agents-client-{version}-windows-x64.msi"
    with tempfile.TemporaryDirectory(dir=dist, prefix=".client-msi-") as temp:
        package = Path(temp) / name
        build(folder, package, version)
        with package.open("rb") as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
        checksum = package.with_suffix(".msi.sha256")
        checksum.write_text(f"{digest}  {name}\n", encoding="ascii", newline="\n")
        os.replace(package, dist / name)
        os.replace(checksum, dist / checksum.name)
    print(dist / name, flush=True)
