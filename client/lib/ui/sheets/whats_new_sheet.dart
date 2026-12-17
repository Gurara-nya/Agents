import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/theme.dart';
import '../../core/version.dart';
import '../../state/app_controller.dart';
import '../widgets/common.dart';
import '../widgets/orbit_logo.dart';
import 'file_finder_sheet.dart';
import 'sheet.dart';
import 'shortcuts_sheet.dart';

/// 本版的新功能（升级后第一次进入工作区时自动展示一次，也可以从设置里打开）。
const whatsNew = <(IconData, String, String)>[
  (Icons.desktop_windows_outlined, '桌面客户端安装与更新', 'Windows 可单独安装客户端并从开始菜单启动。Ubuntu 可用软件安装器打开 DEB，或在更新页复制 APT 命令。'),
  (Icons.pin_outlined, '按配对码连接电脑', 'App 和网页首次验证转发密钥后，输入目标电脑的 6 位配对码即可连接。每台电脑可在主机设置中指定自己的 ID。'),
  (Icons.download_outlined, '直接下载主机更新', '主机设置会下载并校验 Windows MSI 或 Ubuntu DEB。Ubuntu 终端可运行 agents-host check-update --download。'),
  (Icons.schedule_rounded, '排队与插话', '点发送键旁的「排队」，选择正在工作的成员即可插话。未开始的消息可以撤回，撤回后可重新编辑文字。'),
  (Icons.delete_outline_rounded, '删除消息与答复', '在消息旁点删除，或长按成员答复。删除会同步到同一主机上的圆桌。撤回和删除需要 1.19 主机。'),
  (Icons.timeline_rounded, '跟随最新进度', '公开摘要和过程回复直接显示，长文单独滚动。上翻时暂停跟随，点击「跟随最新」回到底部。工具详情仍可按需展开。'),
  (Icons.history_rounded, '接着上次的工作', '重启时自动打开上次的项目和圆桌。在本次连接中切换圆桌会保留各自的草稿。'),
  (Icons.bolt_rounded, '全局 Ultra', '开启后同一主机上所有模型成员的新回合使用完全访问权限，跳过常规计划审批。关闭后恢复原配置。'),
  (Icons.forum_outlined, '点击卡片打开工作过程', '时间线和流程图里的成员卡片都可以打开完整工作过程。'),
  (Icons.open_in_new_rounded, '网页链接', '点击回复里的网页地址可从系统默认浏览器打开。'),
  (Icons.forum_outlined, '记住对话选择', '每张圆桌会恢复上次选中的席位。关闭输入框上方的「允许成员交流」后，选中的席位会独立作答。'),
  (Icons.bolt_outlined, '实时 Token 用量', '输入框上方显示本桌由模型回传的累计用量，Android 小窗和后台常驻通知会同步显示。'),
  (Icons.stop_circle_outlined, '一键停止', '本桌有运行中或排队的任务时才显示「全停」。'),
  (Icons.system_update_alt_rounded, 'Android 更新安装', '下载并校验安装包后，点「安装」打开系统确认页。首次使用时按提示允许 Agents 安装应用，返回后继续确认。'),
  (Icons.dns_outlined, '主机也能检查更新', '在 Windows 主机托盘选择「检查主机更新」，或在 Ubuntu 运行 agents-host check-update，查看适用于主机的发行版本。'),
  (Icons.auto_awesome_rounded, '新的加载动画', '读取圆桌、打开文件时，三颗成员色光球沿着倾斜的轨道追逐，经过前方时加速、绕到后方时放慢，和左上角的标志是同一套图形；按钮和状态行里的小转圈也换成了它。系统开了“减弱动效”时光球停在原位，只留缓慢的呼吸。'),
  (Icons.cloud_off_rounded, '连不上主机也能翻看', '主机关机或网络断了，照样能进入工作区查看本机缓存的圆桌、历史和文件，顶部提示“连不上主机”；后台自动重连，恢复后自动同步。'),
  (Icons.system_update_alt_rounded, '检查更新、一键升级', '设置 › 更新：从转发服务器检查新版本，下载时显示进度、可以断点续传并核对校验；安卓直接打开安装程序，Windows 解压后自动打开新版本。'),
  (Icons.notifications_active_outlined, '统一的提示', '操作结果、连接状态、审批请求和新版本提示都在窗口顶部同一个位置，外观和动画一致，不会被弹出的窗口挡住；同一句话不会重复堆叠。'),
  (Icons.offline_bolt_outlined, '打开过的内容存在本机', '打开过的圆桌、翻过的历史、回合过程和文件预览都存在这台设备上：再次打开先显示本机这份，同时向主机核对，没变就不重新下载。默认最多占 1 GB，可以在设置 › 连接里调整或清除。'),
  (Icons.speed_rounded, '更快、更流畅', '经转发服务器打开圆桌要下载的数据少了约九成，连接只需一次往返；成员工作时只读取有变化的步骤；滚动和没人操作时装饰动画停下，省电也不卡。'),
  (Icons.hub_outlined, '经转发服务器连回家里和公司的电脑', '几台电脑的主机可以共用一台转发服务器。连接页选「经转发服务器」，填服务器地址、端口和转发密钥，核对一次证书指纹，就能从在线主机列表里选要连的那台。'),
];

Future<void> showWhatsNewSheet(BuildContext context) =>
    showAdaptiveSheet<void>(context, maxWidth: 620, builder: (_) => const WhatsNewSheet());

/// 升级后第一次进入工作区：展示一次新功能并记下版本。全新安装只记版本，不打扰。
void maybeShowWhatsNew(BuildContext context) {
  final app = AppScope.read(context);
  final s = app.settings;
  if (!s.persistent || s.lastSeenVersion == kClientVersion) return;
  final upgraded = s.hadPrefs;
  s.update((x) => x.lastSeenVersion = kClientVersion);
  if (!upgraded) return;
  unawaited(showWhatsNewSheet(context));
}

class WhatsNewSheet extends StatelessWidget {
  const WhatsNewSheet({super.key});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 18, 12, 6),
          child: Row(children: [
            const OrbitLogo(size: 30),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('Agents $kClientVersion 新功能', style: context.textStyles.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
                const SizedBox(height: 2),
                Text('历史连接、远程访问与连接页改进', style: TextStyle(fontSize: 12, color: c.textSecondary)),
              ]),
            ),
            IconAction(icon: Icons.close_rounded, tooltip: '关闭', onTap: () => Navigator.maybePop(context)),
          ]),
        ),
        Flexible(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: Column(children: [
              for (final (icon, title, body) in whatsNew)
                Container(
                  margin: const EdgeInsets.only(bottom: 8),
                  padding: const EdgeInsets.fromLTRB(12, 11, 14, 11),
                  decoration: BoxDecoration(color: c.card, borderRadius: BorderRadius.circular(Radii.card)),
                  child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Container(
                      width: 30,
                      height: 30,
                      decoration: BoxDecoration(color: c.accentSoft, borderRadius: BorderRadius.circular(9)),
                      child: Icon(icon, size: 17, color: c.accent),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(title, style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: c.text)),
                        const SizedBox(height: 3),
                        Text(body, style: TextStyle(fontSize: 12.5, height: 1.5, color: c.textSecondary)),
                      ]),
                    ),
                  ]),
                ),
            ]),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
          child: Wrap(
            alignment: WrapAlignment.end,
            spacing: 8,
            runSpacing: 8,
            children: [
              TextButton.icon(
                onPressed: () {
                  // 弹层关闭后它自己的 context 就失效了：在导航器的 overlay 上打开下一个。
                  final host = Navigator.of(context).overlay?.context;
                  Navigator.maybePop(context);
                  if (host != null) unawaited(showShortcutsSheet(host));
                },
                icon: const Icon(Icons.keyboard_outlined, size: 16),
                label: const Text('查看快捷键'),
              ),
              if (AppScope.read(context).connected)
                OutlinedButton.icon(
                  onPressed: () {
                    final host = Navigator.of(context).overlay?.context;
                    Navigator.maybePop(context);
                    if (host != null) unawaited(showFileFinder(host));
                  },
                  icon: const Icon(Icons.folder_copy_outlined, size: 16),
                  label: const Text('试试项目文件'),
                ),
              FilledButton(onPressed: () => Navigator.maybePop(context), child: const Text('开始使用')),
            ],
          ),
        ),
      ],
    );
  }
}
