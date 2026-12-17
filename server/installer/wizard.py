"""Chinese Windows Installer dialogs. Quiet deployment uses the same MSI properties."""


def dialog_factory(msi, db, product):
    msi.add_data(
        db,
        "TextStyle",
        [
            ("Body", "Microsoft YaHei UI", 9, 0x30251E, 0),
            ("Heading", "Microsoft YaHei UI", 14, 0x604016, 1),
        ],
    )

    def page(name, title, first, default, cancel, *, modal=True):
        dlg = msi.Dialog(
            db,
            name,
            50,
            50,
            390,
            224,
            3 if modal else 1,
            product + " · 安装向导",
            first,
            default,
            cancel,
        )
        dlg.text("Heading", 18, 12, 354, 24, 3, "{\\Heading}" + title)
        dlg.line("TopLine", 18, 40, 354, 1)
        dlg.line("BottomLine", 0, 188, 390, 1)
        return dlg

    return page


def add_wizard(msi, db):
    page = dialog_factory(msi, db, "AgentsHost")
    msi.add_data(db, "CheckBox", [("LoginChoice", "1"), ("StartWhenDone", "1")])
    options = page("OptionsDlg", "安装 AgentsHost 主机", "Port", "Apply", "Cancel")
    options.text(
        "Intro",
        18,
        49,
        354,
        24,
        3,
        "为当前 Windows 用户安装 AgentsHost [ProductVersion]。它是 Agents 客户端要连接的本机主机，负责调度各位 AI 成员。",
    )
    options.text("PortLabel", 18, 81, 80, 13, 3, "连接端口")
    options.control("Port", "Edit", 103, 77, 60, 18, 3, "HOSTPORT", "{5}", "Login", None)
    options.text("Address", 174, 81, 194, 16, 3, "一般保持 18820，被占用时再换")
    options.checkbox(
        "Login",
        18,
        103,
        345,
        18,
        3,
        "LoginChoice",
        "每次登录 Windows 时自动启动主机（推荐）",
        "Apply",
    )
    options.text("Location", 18, 129, 354, 14, 3, "程序目录  [INSTALLFOLDER]")
    options.text("Data", 18, 146, 354, 14, 3, "工作数据  [LocalAppDataFolder]AgentsHost")
    options.text("Retention", 18, 164, 354, 16, 3, "升级和卸载时保留圆桌、附件和设备配对。")
    forward = options.pushbutton("Apply", 241, 197, 68, 18, 3, "下一步", "Cancel")
    forward.condition("Disable", "NOT (HOSTPORT >= 1 AND HOSTPORT <= 65535)")
    forward.condition("Enable", "HOSTPORT >= 1 AND HOSTPORT <= 65535")
    forward.event("NewDialog", "RelayDlg", "HOSTPORT >= 1 AND HOSTPORT <= 65535", 1)
    options.pushbutton("Cancel", 316, 197, 56, 18, 3, "取消", "Remove").event("EndDialog", "Exit")

    # Optional: several computers share the user's own relay server (agents_relay.py on Linux).
    relay = page("RelayDlg", "通过转发服务器远程访问（可选）", "Server", "Apply", "Cancel")
    relay.text(
        "Intro",
        18,
        46,
        354,
        30,
        3,
        "几台电脑共用一台转发服务器时填写；不填就只在这台电脑上用，以后也能在「主机设置」里填。"
        "服务器上运行 agents_relay.py info 可以看到端口、转发密钥和证书指纹。",
    )
    relay.text("ServerLabel", 18, 82, 70, 13, 3, "服务器地址")
    relay.control("Server", "Edit", 92, 78, 150, 16, 3, "RELAYSERVER", "{253}", "RelayPort", None)
    relay.text("PortLabel", 252, 82, 28, 13, 3, "端口")
    relay.control("RelayPort", "Edit", 282, 78, 62, 16, 3, "RELAYPORT", "{5}", "Key", None)
    relay.text("KeyLabel", 18, 102, 70, 13, 3, "转发密钥")
    relay.control("Key", "Edit", 92, 98, 252, 16, 3 | 0x200000, "RELAYKEY", "{200}", "RelayName", None)
    relay.text("NameLabel", 18, 122, 70, 13, 3, "本机名称")
    relay.control("RelayName", "Edit", 92, 118, 252, 16, 3, "RELAYNAME", "{60}", "Fingerprint", None)
    relay.text("FpLabel", 18, 142, 70, 13, 3, "证书指纹")
    relay.control("Fingerprint", "Edit", 92, 138, 252, 16, 3, "RELAYFP", "{100}", "Back", None)
    relay.text(
        "FpHint",
        92,
        157,
        280,
        26,
        3,
        "本机名称会显示在客户端的主机列表里。证书指纹可以不填：第一次连上时记住，之后在「主机设置」里核对。",
    )
    relay.pushbutton("Back", 172, 197, 62, 18, 3, "上一步", "Apply").event("NewDialog", "OptionsDlg")
    apply = relay.pushbutton("Apply", 241, 197, 68, 18, 3, "[ApplyCaption]", "Cancel")
    ready = "NOT RELAYSERVER OR (RELAYKEY AND RELAYPORT >= 1 AND RELAYPORT <= 65535)"
    apply.condition("Disable", f"NOT ({ready})")
    apply.condition("Enable", ready)
    apply.event("[AUTOSTART]", "1", "LoginChoice", 1)
    apply.event("[AUTOSTART]", "0", "NOT LoginChoice", 2)
    apply.event("[REINSTALL]", "ALL", "Installed", 3)
    apply.event("EndDialog", "Return", ready, 4)
    relay.pushbutton("Cancel", 316, 197, 56, 18, 3, "取消", "Server").event("EndDialog", "Exit")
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

    add_progress_dialogs(
        msi, db, page, "AgentsHost",
        "如果列表里有 AgentsHost：等成员的回复结束，右键任务栏右下角的 AgentsHost 图标，选「停止主机」，再点「重试」。",
    )

    done = page("FinishDlg", "操作已完成", "Finish", "Finish", "Finish")
    done.text(
        "Ready",
        18,
        53,
        354,
        66,
        3,
        "主机地址  http://127.0.0.1:[HOSTPORT]\n\n"
        "接下来：\n"
        "1. 打开 Agents 客户端，主机地址填上面这个。\n"
        "2. 右键任务栏右下角的 AgentsHost 图标，选「获取配对码」。\n"
        "3. 把 6 位配对码填进客户端（5 分钟内有效）。",
    ).condition("Hide", 'REMOVE~="ALL"')
    done.text(
        "Menu",
        18,
        126,
        354,
        23,
        3,
        "以后从开始菜单 → AgentsHost 启动主机；连不上时打开「环境诊断」看原因。",
    ).condition("Hide", 'REMOVE~="ALL" OR RELAYSERVER')
    done.text(
        "RelayInfo",
        18,
        122,
        354,
        30,
        3,
        "转发服务器 [RELAYSERVER]:[RELAYPORT]：主机启动后自动连上，客户端在主机列表里选「[RELAYNAME]」。"
        "连接状态在开始菜单 → AgentsHost → 主机设置。",
    ).condition("Hide", 'REMOVE~="ALL" OR NOT RELAYSERVER')
    done.checkbox(
        "Launch",
        18,
        156,
        354,
        18,
        3,
        "StartWhenDone",
        "现在启动主机并检查连接",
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
        ("CancelDlg", "已取消", "没有做任何改动。需要时可以重新打开安装包。"),
        (
            "ErrorDlg",
            "操作未完成",
            (
                "常见原因是旧的主机还在运行：请右键任务栏右下角的 AgentsHost 图标，选「停止主机」，"
                "再重新打开安装包。想看详细原因，可以用安装包旁边的 Install-AgentsHost.ps1 安装，它会记录完整日志。"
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
            ("InstallFiles", "正在复制主机程序和自带的运行环境…", None),
            ("CreateShortcuts", "正在创建开始菜单入口…", None),
            ("WriteRegistryValues", "正在保存本机设置…", None),
            ("RemoveFiles", "正在移除已安装的文件…", None),
        ],
    )


def add_progress_dialogs(msi, db, page, product, busy_message):
    busy = page("FilesInUse", "请先关闭占用程序文件的应用", "Retry", "Retry", "Cancel")
    busy.text(
        "Info",
        18,
        54,
        354,
        44,
        3,
        busy_message,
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
        product + " · Windows Installer",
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

    progress = page("ProgressDlg", "正在安装 " + product, "Cancel", "Cancel", "Cancel", modal=False)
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
        "中止后，这次还没完成的安装会被撤销，电脑恢复到安装前的状态。",
    )
    cancel.pushbutton("Back", 233, 197, 68, 18, 3, "继续安装", "Stop").event("EndDialog", "Return")
    cancel.pushbutton("Stop", 310, 197, 62, 18, 3, "中止", "Back").event("EndDialog", "Exit")
