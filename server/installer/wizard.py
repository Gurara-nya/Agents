"""Chinese Windows Installer dialogs. Quiet deployment uses the same MSI properties."""


def add_wizard(msi, db):
    msi.add_data(
        db,
        "TextStyle",
        [
            ("Body", "Microsoft YaHei UI", 9, 0x30251E, 0),
            ("Heading", "Microsoft YaHei UI", 14, 0x604016, 1),
        ],
    )
    msi.add_data(db, "CheckBox", [("LoginChoice", "1"), ("StartWhenDone", "1")])

    def page(name, title, first, default, cancel, *, modal=True):
        dlg = msi.Dialog(
            db,
            name,
            50,
            50,
            390,
            224,
            3 if modal else 1,
            "AgentsHost · 安装向导",
            first,
            default,
            cancel,
        )
        dlg.text("Heading", 18, 12, 354, 24, 3, "{\\Heading}" + title)
        dlg.line("TopLine", 18, 40, 354, 1)
        dlg.line("BottomLine", 0, 188, 390, 1)
        return dlg

    options = page("OptionsDlg", "配置本机后端", "Port", "Apply", "Cancel")
    options.text(
        "Intro",
        18,
        49,
        354,
        24,
        3,
        "为当前 Windows 用户安装 AgentsHost [ProductVersion]。客户端和宿主在这台电脑上连接。",
    )
    options.text("PortLabel", 18, 81, 80, 13, 3, "本机连接端口")
    options.control("Port", "Edit", 103, 77, 60, 18, 3, "HOSTPORT", "{5}", "Login", None)
    options.text("Address", 174, 81, 194, 16, 3, "1–65535，默认 18820")
    options.checkbox(
        "Login",
        18,
        103,
        345,
        18,
        3,
        "LoginChoice",
        "每次登录 Windows 时自动启动后端",
        "Apply",
    )
    options.text("Location", 18, 129, 354, 14, 3, "程序目录  [INSTALLFOLDER]")
    options.text("Data", 18, 146, 354, 14, 3, "工作数据  [LocalAppDataFolder]AgentsHost")
    options.text("Retention", 18, 164, 354, 16, 3, "升级和卸载时保留圆桌、附件和设备配对。")
    apply = options.pushbutton("Apply", 241, 197, 68, 18, 3, "[ApplyCaption]", "Cancel")
    apply.condition("Disable", "NOT (HOSTPORT >= 1 AND HOSTPORT <= 65535)")
    apply.condition("Enable", "HOSTPORT >= 1 AND HOSTPORT <= 65535")
    apply.event("[AUTOSTART]", "1", "LoginChoice", 1)
    apply.event("[AUTOSTART]", "0", "NOT LoginChoice", 2)
    apply.event("[REINSTALL]", "ALL", "Installed", 3)
    apply.event("EndDialog", "Return", "HOSTPORT >= 1 AND HOSTPORT <= 65535", 4)
    options.pushbutton("Cancel", 316, 197, 56, 18, 3, "取消", "Remove").event("EndDialog", "Exit")
    remove = options.pushbutton("Remove", 18, 197, 55, 18, 3, "卸载…", "Port")
    remove.condition("Hide", "NOT Installed")
    remove.event("NewDialog", "RemoveDlg", "Installed")

    remove_page = page("RemoveDlg", "卸载 AgentsHost", "Back", "Back", "Back")
    remove_page.text(
        "Details",
        18,
        60,
        350,
        70,
        3,
        "程序、开始菜单快捷方式和本安装包设置的登录启动项将被移除。\n\n"
        "圆桌记录、附件和配对设备保存在 [LocalAppDataFolder]AgentsHost。",
    )
    remove_page.pushbutton("Back", 244, 197, 60, 18, 3, "返回", "Remove").event("NewDialog", "OptionsDlg")
    confirm = remove_page.pushbutton("Remove", 312, 197, 60, 18, 3, "确认卸载", "Back")
    confirm.event("[REMOVE]", "ALL", "1", 1)
    confirm.event("EndDialog", "Return", "1", 2)

    busy = page("FilesInUse", "请先关闭占用程序文件的应用", "Retry", "Retry", "Cancel")
    busy.text(
        "Info",
        18,
        54,
        354,
        44,
        3,
        "如果列表中出现 AgentsHost，请等待当前任务完成，从通知区域选择「停止宿主」，然后重试。",
    )
    busy.control("List", "ListBox", 18, 98, 354, 78, 3, "FileInUseProcess", None, None, None)
    busy.pushbutton("Retry", 246, 197, 58, 18, 3, "重试", "Cancel").event("EndDialog", "Retry")
    busy.pushbutton("Cancel", 312, 197, 60, 18, 3, "取消", "Retry").event("EndDialog", "Exit")

    error = msi.Dialog(
        db,
        "SystemErrorDlg",
        50,
        50,
        340,
        130,
        65539,
        "AgentsHost · Windows Installer",
        "ErrorText",
        None,
        None,
    )
    error.text("ErrorText", 16, 12, 308, 84, 3, "")
    for button, value, label in (
        ("O", "Ok", "确定"),
        ("C", "Cancel", "取消"),
        ("A", "Abort", "中止"),
        ("R", "Retry", "重试"),
        ("I", "Ignore", "忽略"),
        ("Y", "Yes", "是"),
        ("N", "No", "否"),
    ):
        error.pushbutton(button, 135, 102, 62, 18, 3, label, None).event("EndDialog", "Error" + value)

    progress = page("ProgressDlg", "正在更新本机安装", "Cancel", "Cancel", "Cancel", modal=False)
    progress.text("Action", 18, 68, 354, 22, 3, "正在准备文件…").mapping("ActionText", "Text")
    bar = progress.control("Bar", "ProgressBar", 18, 98, 354, 12, 1, None, None, None, None)
    bar.mapping("SetProgress", "Progress")
    progress.pushbutton("Cancel", 316, 197, 56, 18, 3, "取消", "Cancel").event(
        "SpawnDialog", "ConfirmCancelDlg"
    )
    cancel = page("ConfirmCancelDlg", "中止本次操作？", "Back", "Back", "Back")
    cancel.text(
        "Info",
        18,
        66,
        352,
        40,
        3,
        "中止后，Windows Installer 会撤销本次尚未完成的安装操作。",
    )
    cancel.pushbutton("Back", 233, 197, 68, 18, 3, "继续安装", "Stop").event("EndDialog", "Return")
    cancel.pushbutton("Stop", 310, 197, 62, 18, 3, "中止", "Back").event("EndDialog", "Exit")

    done = page("FinishDlg", "操作已完成", "Finish", "Finish", "Finish")
    done.text(
        "Ready",
        18,
        53,
        354,
        66,
        3,
        "连接地址  http://127.0.0.1:[HOSTPORT]\n\n"
        "启动后，在 Windows 通知区域右键 AgentsHost，选择「获取配对码」。"
        "在客户端填入地址和六位码，配对码五分钟内有效。",
    ).condition("Hide", 'REMOVE~="ALL"')
    done.text(
        "Menu",
        18,
        126,
        354,
        23,
        3,
        "以后可从开始菜单的 AgentsHost 文件夹启动后端或查看环境诊断。",
    ).condition("Hide", 'REMOVE~="ALL"')
    done.checkbox(
        "Launch",
        18,
        156,
        354,
        18,
        3,
        "StartWhenDone",
        "现在启动后端并检查连接",
        "Finish",
    ).condition("Hide", 'REMOVE~="ALL"')
    removed = done.text(
        "Removed",
        18,
        61,
        354,
        54,
        1,
        "AgentsHost 已卸载。工作数据保存在 [LocalAppDataFolder]AgentsHost。",
    )
    removed.condition("Hide", 'NOT (REMOVE~="ALL")')
    finish = done.pushbutton("Finish", 312, 197, 60, 18, 3, "完成", "Launch")
    finish.event("DoAction", "StartHost", 'StartWhenDone AND NOT (REMOVE~="ALL")', 1)
    finish.event("EndDialog", "Return", "1", 2)

    for name, title, message in (
        ("CancelDlg", "操作已取消", "可以随时重新打开安装包。"),
        (
            "ErrorDlg",
            "操作未完成",
            (
                "请先从通知区域停止正在升级的宿主，再重新打开安装包。"
                "如需详细原因，请使用部署脚本记录 Windows Installer 日志。"
            ),
        ),
    ):
        dlg = page(name, title, "Close", "Close", "Close")
        dlg.text("Details", 18, 60, 354, 65, 3, message)
        dlg.pushbutton("Close", 312, 197, 60, 18, 3, "关闭", "Close").event("EndDialog", "Return")
    msi.add_data(
        db,
        "ActionText",
        [
            ("InstallFiles", "正在复制后端和自带的运行环境…", None),
            ("CreateShortcuts", "正在创建开始菜单入口…", None),
            ("WriteRegistryValues", "正在保存本机设置…", None),
            ("RemoveFiles", "正在移除已安装的文件…", None),
        ],
    )
