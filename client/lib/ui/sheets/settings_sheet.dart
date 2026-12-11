import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/system_bridge.dart';
import '../../core/theme.dart';
import '../../core/version.dart';
import '../../data/local_cache.dart';
import '../../state/app_controller.dart';
import '../../state/settings.dart';
import '../widgets/common.dart';
import '../widgets/page_reveal.dart';
import '../widgets/segmented_pill.dart';
import 'autocomplete_settings_pane.dart';
import 'host_ops_panes.dart';
import 'member_admin.dart' show confirmAction;
import 'sheet.dart';
import 'shortcuts_sheet.dart';
import 'update_pane.dart';
import 'whats_new_sheet.dart';
import '../widgets/toast.dart';
import '../widgets/fit_text.dart';

enum SettingsTab {
  general('常规'),
  autocomplete('输入补全'),
  stats('统计'),
  hostOps('主机状态'),
  usage('用量'),
  automations('自动化'),
  connection('连接'),
  update('更新');

  const SettingsTab(this.label);
  final String label;
}

Future<void> showSettingsSheet(BuildContext context, {SettingsTab initialTab = SettingsTab.general}) =>
    showAdaptiveSheet<void>(
      context,
      maxWidth: 740,
      builder: (_) => _SettingsBody(initialTab: initialTab),
    );

class _SettingsBody extends StatefulWidget {
  const _SettingsBody({required this.initialTab});
  final SettingsTab initialTab;

  @override
  State<_SettingsBody> createState() => _SettingsBodyState();
}

class _SettingsBodyState extends State<_SettingsBody> {
  late SettingsTab _tab = widget.initialTab;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final caps = app.capabilities;
    final visibleTabs = [
      SettingsTab.general,
      SettingsTab.autocomplete,
      SettingsTab.stats,
      if (app.isDemo || caps.hostHealth || caps.hostSettings || caps.hostStorage || caps.hostDiagnostics)
        SettingsTab.hostOps,
      if (app.isDemo || caps.hostUsage) SettingsTab.usage,
      if (app.isDemo || caps.hostAutomations || caps.runtimesAcpProfiles) SettingsTab.automations,
      SettingsTab.connection,
      SettingsTab.update,
    ];
    final activeTab = visibleTabs.contains(_tab) ? _tab : SettingsTab.general;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 14, 10),
          child: Row(
            children: [
              Text('设置', style: context.textStyles.titleLarge),
              const SizedBox(width: 12),
              Text(
                'Agents $kClientVersion',
                style: monoStyle(context, size: 11, color: c.textTertiary),
              ),
              const Spacer(),
              IconAction(
                icon: Icons.auto_awesome_outlined,
                tooltip: '本版新功能',
                onTap: () => showWhatsNewSheet(context),
              ),
              IconAction(
                icon: Icons.keyboard_outlined,
                tooltip: '键盘快捷键（Ctrl+/）',
                onTap: () => showShortcutsSheet(context),
              ),
              IconAction(icon: Icons.close_rounded, tooltip: '关闭', onTap: () => Navigator.of(context).maybePop()),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: LayoutBuilder(
            builder: (context, cons) {
              final pill = SegmentedPill<SettingsTab>(
                values: visibleTabs,
                selected: activeTab,
                label: (t) => t.label,
                onChanged: (t) => setState(() => _tab = t),
                height: 34,
              );
              // 手机宽度放不下全部页签时，每个页签保持能读全的宽度，整条横向滑动。
              final need = visibleTabs.length * 84.0;
              if (cons.maxWidth >= need) return pill;
              return SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: SizedBox(width: need, child: pill),
              );
            },
          ),
        ),
        const SizedBox(height: 10),
        Divider(height: 1, color: c.divider),
        Flexible(
          child: PageReveal(
            scene: activeTab,
            child: KeyedSubtree(
              key: ValueKey(activeTab),
              child: switch (activeTab) {
                SettingsTab.general => const SingleChildScrollView(
                    padding: EdgeInsets.fromLTRB(20, 14, 20, 20),
                    child: _GeneralTab(),
                  ),
                SettingsTab.autocomplete => const AutocompleteSettingsPane(),
                SettingsTab.stats => const SingleChildScrollView(
                    padding: EdgeInsets.fromLTRB(20, 14, 20, 20),
                    child: AutocompleteStatsPane(),
                  ),
                SettingsTab.hostOps => const HostOpsPane(),
                SettingsTab.usage => const UsagePane(),
                SettingsTab.automations => const AcpAndAutomationsPane(),
                SettingsTab.connection => SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
                    child: _ConnectionTab(app: app),
                  ),
                SettingsTab.update => const SingleChildScrollView(
                    padding: EdgeInsets.fromLTRB(20, 14, 20, 20),
                    child: UpdatePane(),
                  ),
              },
            ),
          ),
        ),
      ],
    );
  }
}

class _GeneralTab extends StatelessWidget {
  const _GeneralTab();

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final s = app.settings;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionLabel('外观与动效'),
        SheetRow(
          label: '主题',
          icon: Icons.palette_outlined,
          child: SizedBox(
            width: 220,
            child: SegmentedPill<ThemeMode>(
              values: const [ThemeMode.system, ThemeMode.dark, ThemeMode.light],
              selected: s.themeMode,
              label: (m) => switch (m) {
                ThemeMode.system => '跟随系统',
                ThemeMode.dark => '深色',
                ThemeMode.light => '浅色',
              },
              onChanged: (m) => s.update((x) => x.themeMode = m),
              height: 32,
            ),
          ),
        ),
        SheetRow(
          label: '默认视图',
          icon: Icons.account_tree_outlined,
          child: SizedBox(
            width: 260,
            child: SegmentedPill<ChatLayout>(
              values: const [ChatLayout.timeline, ChatLayout.flow, ChatLayout.orchestrator],
              selected: s.chatLayout,
              label: (l) => switch (l) {
                ChatLayout.timeline => '时间线',
                ChatLayout.flow => '流程图',
                ChatLayout.orchestrator => '指挥台',
              },
              onChanged: (l) => s.update((x) => x.chatLayout = l),
              height: 32,
            ),
          ),
        ),
        SheetRow(
          label: '减弱动效',
          icon: Icons.motion_photos_pause_outlined,
          child: Switch(value: s.reduceMotion, onChanged: (v) => s.update((x) => x.reduceMotion = v)),
        ),
        SheetRow(
          label: '显示旧版发送方式',
          icon: Icons.history_toggle_off_rounded,
          child: Tooltip(
            message: '在输入区「对话 / 讨论 / 指挥」旁边显示接力、看板协作两种旧方式',
            child: Switch(
              value: s.showLegacySendModes,
              onChanged: (v) => s.update((x) => x.showLegacySendModes = v),
            ),
          ),
        ),
        SheetRow(
          label: '毛玻璃',
          icon: Icons.blur_on_rounded,
          child: Switch(value: s.glass, onChanged: (v) => s.update((x) => x.glass = v)),
        ),
        SheetRow(
          label: '多人同时回复时减少模糊',
          icon: Icons.speed_rounded,
          child: Switch(
            value: s.adaptiveGlassOnStream,
            onChanged: s.glass ? (v) => s.update((x) => x.adaptiveGlassOnStream = v) : null,
          ),
        ),
        SheetRow(
          label: '补全动画',
          icon: Icons.auto_awesome_motion_rounded,
          child: Switch(
            value: s.autocompleteAnimations,
            onChanged: (v) => s.update((x) => x.autocompleteAnimations = v),
          ),
        ),
        if (Platform.isWindows || Platform.isLinux) ...[
          const SizedBox(height: 12),
          const SectionLabel('窗口与系统托盘'),
          SheetRow(
            label: '关闭时退至系统托盘',
            icon: Icons.move_to_inbox_outlined,
            child: Switch(
              value: s.closeToTray,
              onChanged: (v) => s.update((x) => x.closeToTray = v),
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              Platform.isLinux
                  ? '桌面支持系统托盘时，关闭窗口会隐藏至托盘并保持后台连接。通过托盘菜单可恢复窗口或退出。'
                  : '开启后点击右上角关闭按钮会最小化到 Windows 系统托盘并保持后台连接；左键托盘图标恢复窗口，右键可完全退出。',
              style: TextStyle(fontSize: 11.5, color: context.colors.textTertiary, height: 1.45),
            ),
          ),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton.icon(
                onPressed: () async {
                  final toasts = Toasts.of(context);
                  try {
                    await const MethodChannel(
                      'agents/window',
                    ).invokeMethod<void>('hideToTray');
                    if (context.mounted) Navigator.of(context).maybePop();
                  } on PlatformException {
                    toasts.show('当前桌面无法使用系统托盘');
                  } on MissingPluginException {
                    toasts.show('当前桌面无法使用系统托盘');
                  }
                },
                icon: const Icon(Icons.picture_in_picture_alt_outlined, size: 15),
                label: const Text('立即隐藏到托盘'),
              ),
              TextButton.icon(
                style: TextButton.styleFrom(foregroundColor: context.colors.danger),
                onPressed: () async {
                  await s.flush();
                  const MethodChannel('agents/window').invokeMethod<void>('quitApp').catchError((Object _) {});
                },
                icon: const Icon(Icons.power_settings_new_rounded, size: 16),
                label: const Text('完全退出 Agents'),
              ),
            ],
          ),
        ],
        const SizedBox(height: 12),
        _NotificationsSection(settings: s),
        const SizedBox(height: 12),
        const ShortcutEditorSection(),
      ],
    );
  }
}

/// 通知与悬浮窗：系统通知（安卓、Windows、Linux），后台保持连接与画中画悬浮窗（安卓）。
class _NotificationsSection extends StatefulWidget {
  const _NotificationsSection({required this.settings});
  final AppSettings settings;

  @override
  State<_NotificationsSection> createState() => _NotificationsSectionState();
}

class _NotificationsSectionState extends State<_NotificationsSection> {
  bool? _allowed;

  bool get _android => defaultTargetPlatform == TargetPlatform.android;

  @override
  void initState() {
    super.initState();
    if (_android) _refresh();
  }

  Future<void> _refresh() async {
    final ok = await SystemBridge.instance.notificationsAllowed();
    if (mounted) setState(() => _allowed = ok);
  }

  Widget _hint(BuildContext context, String text) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Text(text, style: TextStyle(fontSize: 11.5, color: context.colors.textTertiary, height: 1.45)),
      );

  @override
  Widget build(BuildContext context) {
    final s = widget.settings;
    final c = context.colors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionLabel('通知与悬浮窗'),
        SheetRow(
          label: '系统通知',
          icon: Icons.notifications_active_outlined,
          child: Switch(value: s.systemNotifications, onChanged: (v) => s.update((x) => x.systemNotifications = v)),
        ),
        _hint(
          context,
          _android
              ? '应用在后台时，成员请求审批、向你提问、都忙完了会发系统通知；审批通知上可以直接「允许一次」或「拒绝」。'
              : '窗口没有焦点或缩到托盘时，成员请求审批、向你提问、都忙完了会发系统通知，点通知回到对应圆桌。',
        ),
        if (_android && _allowed == false)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              children: [
                Icon(Icons.notifications_off_outlined, size: 16, color: c.warning),
                const SizedBox(width: 6),
                Expanded(child: Text('系统还没有允许 Agents 发通知', style: TextStyle(fontSize: 12, color: c.warning))),
                TextButton(
                  onPressed: () async {
                    final ok = await SystemBridge.instance.requestNotificationPermission();
                    // 拒绝过两次后系统不再弹授权框：直接打开本应用的通知设置页。
                    if (!ok) await SystemBridge.instance.openNotificationSettings();
                    await _refresh();
                  },
                  child: const Text('去允许'),
                ),
              ],
            ),
          ),
        if (_android) ...[
          SheetRow(
            label: '后台保持连接',
            icon: Icons.sync_rounded,
            child: Switch(
              value: s.keepAliveInBackground,
              onChanged: (v) => s.update((x) => x.keepAliveInBackground = v),
            ),
          ),
          _hint(
            context,
            '应用在后台时用一条常驻通知保持与主机的连接，否则系统几分钟后会冻结应用、收不到提醒。'
            '如果仍然收不到，在系统设置里允许 Agents 在后台运行（vivo：设置 › 电池 › 后台耗电管理 › Agents › 允许后台高耗电）。',
          ),
          SheetRow(
            label: '成员工作时显示悬浮窗',
            icon: Icons.picture_in_picture_alt_outlined,
            child: Switch(value: s.floatingWindow, onChanged: (v) => s.update((x) => x.floatingWindow = v)),
          ),
          _hint(context, '成员在工作、或有事等你处理时离开应用，会自动缩成画中画小窗显示进度；点小窗回到应用。'),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              onPressed: () async {
                Navigator.of(context).maybePop();
                await SystemBridge.instance.enterPip();
              },
              icon: const Icon(Icons.picture_in_picture_alt_outlined, size: 15),
              label: const Text('现在缩成悬浮窗'),
            ),
          ),
        ],
      ],
    );
  }
}

class _ConnectionTab extends StatelessWidget {
  const _ConnectionTab({required this.app});
  final AppController app;

  @override
  Widget build(BuildContext context) {
    final s = app.settings;
    final c = context.colors;
    final host = app.host;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionLabel('主机连接'),
        SheetRow(
          label: '状态',
          icon: Icons.podcasts_rounded,
          child: ValueListenableBuilder<int?>(
            valueListenable: app.latency,
            builder: (context, ms, _) => Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                PulseDot(color: ms == null ? c.warning : c.success, size: 7),
                Text(
                  app.isDemo ? '演示模式 · ${ms ?? '-'} ms' : '已连接 · ${ms ?? '-'} ms',
                  style: TextStyle(fontSize: 12.5, color: c.text),
                ),
              ],
            ),
          ),
        ),
        if (!app.isDemo && (s.connectionFor(s.serverUrl)?.name.isNotEmpty ?? false))
          SheetRow(
            label: '连接',
            icon: Icons.bookmark_border_rounded,
            child: FitText(s.connectionFor(s.serverUrl)!.name, style: TextStyle(fontSize: 12.5, color: c.text)),
          ),
        SheetRow(
          label: '服务地址',
          icon: Icons.link_rounded,
          child: FitText(app.isDemo ? '本地模拟' : (s.serverUrl.isEmpty ? '-' : s.serverUrl), style: monoStyle(context, size: 12)),
        ),
        SheetRow(
          label: '主机',
          icon: Icons.dns_outlined,
          child: Text('${host?.name ?? '-'} · ${host?.version ?? ''}', style: TextStyle(fontSize: 12.5, color: c.text)),
        ),
        if (host != null && host.runtimes.isNotEmpty)
          SheetRow(
            label: '原生后端',
            icon: Icons.hub_outlined,
            child: Wrap(
              alignment: WrapAlignment.end,
              spacing: 6,
              runSpacing: 6,
              children: [for (final r in host.runtimes) Tag(r, mono: true)],
            ),
          ),
        SheetRow(
          label: '本机名称',
          icon: Icons.devices_rounded,
          child: Text(s.deviceName, style: TextStyle(fontSize: 12.5, color: c.text)),
        ),
        const _CacheRow(),
        const SizedBox(height: 18),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            OutlinedButton.icon(
              onPressed: () async {
                final report = app.buildDiagnosticsReport();
                await Clipboard.setData(ClipboardData(text: report));
                if (context.mounted) {
                  Toasts.of(context).show('已复制诊断信息到剪贴板');
                }
              },
              icon: const Icon(Icons.bug_report_outlined, size: 16),
              label: const Text('复制诊断信息'),
            ),
            if (!app.isDemo)
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(foregroundColor: c.danger),
                onPressed: () async {
                  final ok = await confirmAction(
                    context,
                    title: '忘记此设备？',
                    body: '将解除本机在当前主机上的设备配对，并清除本地保存的设备令牌和这台主机的本机缓存，下次需要重新输入配对码。',
                    action: '忘记并断开',
                    danger: true,
                  );
                  if (!ok || !context.mounted) return;
                  Navigator.of(context).maybePop();
                  await app.forgetDevice();
                },
                icon: const Icon(Icons.phonelink_erase_rounded, size: 16),
                label: const Text('忘记此设备'),
              ),
            TextButton.icon(
              style: TextButton.styleFrom(foregroundColor: c.danger),
              onPressed: () {
                Navigator.of(context).maybePop();
                app.disconnect();
              },
              icon: const Icon(Icons.logout_rounded, size: 18),
              label: Text(app.isDemo ? '断开连接' : '断开 · 切换主机'),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Text(
          [
            'Agents $kClientVersion',
            Platform.isWindows
                ? 'Windows 客户端'
                : Platform.isAndroid
                    ? 'Android 客户端'
                    : Platform.isLinux
                        ? 'Linux 客户端'
                        : Platform.isMacOS
                            ? 'macOS 客户端'
                            : '客户端',
            if (app.host?.version != null && app.host!.version.isNotEmpty) '主机 ${app.host!.version}',
            if (app.isDemo) '演示模式',
          ].join(' · '),
          style: TextStyle(fontSize: 11.5, color: c.textTertiary),
        ),
      ],
    );
  }
}

/// 本机缓存：打开过的圆桌、历史消息、回合过程和文件预览存在这台设备上，下次打开先显示本机这份，
/// 连不上主机时也能进去翻看。可以设上限（默认 1 GB），超过时先删最久没用过的。
class _CacheRow extends StatefulWidget {
  const _CacheRow();

  @override
  State<_CacheRow> createState() => _CacheRowState();
}

class _CacheRowState extends State<_CacheRow> {
  int? _bytes;
  bool _clearing = false;

  @override
  void initState() {
    super.initState();
    unawaited(_measure());
  }

  Future<void> _measure() async {
    final bytes = await LocalCache.totalBytes();
    if (mounted) setState(() => _bytes = bytes);
  }

  Future<void> _clear() async {
    final toasts = Toasts.of(context);
    setState(() => _clearing = true);
    await LocalCache.clearAll();
    if (!mounted) return;
    setState(() => _clearing = false);
    await _measure();
    toasts.show('已清除本机缓存');
  }

  static String _limit(int mb) => mb >= 1024 ? '${mb ~/ 1024} GB' : '$mb MB';

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = AppScope.of(context).settings;
    final bytes = _bytes;
    return SheetRow(
      label: '本机缓存',
      icon: Icons.offline_bolt_outlined,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            bytes == null ? '…' : '已用 ${formatBytes(bytes)}',
            style: TextStyle(fontSize: 12.5, color: c.text),
          ),
          const SizedBox(width: 10),
          PopupMenuButton<int>(
            key: const ValueKey('settings.cacheLimit'),
            tooltip: '缓存上限',
            initialValue: s.cacheLimitMB,
            onSelected: (mb) {
              s.update((x) => x.cacheLimitMB = mb);
              unawaited(Future<void>.delayed(const Duration(milliseconds: 300), _measure));
            },
            itemBuilder: (context) => [
              for (final mb in AppSettings.cacheLimitChoicesMB)
                PopupMenuItem(value: mb, child: Text('上限 ${_limit(mb)}${mb == AppSettings.defaultCacheLimitMB ? '（默认）' : ''}')),
            ],
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('上限 ${_limit(s.cacheLimitMB)}', style: TextStyle(fontSize: 12.5, color: c.accent)),
                  Icon(Icons.arrow_drop_down_rounded, size: 18, color: c.accent),
                ],
              ),
            ),
          ),
          const SizedBox(width: 2),
          TextButton(
            onPressed: _clearing || bytes == null || bytes == 0 ? null : _clear,
            child: const Text('清除'),
          ),
        ],
      ),
    );
  }
}
