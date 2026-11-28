import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../state/app_controller.dart';
import '../../state/settings.dart';
import '../widgets/common.dart';
import '../widgets/segmented_pill.dart';
import 'autocomplete_settings_pane.dart';
import 'host_ops_panes.dart';
import 'member_admin.dart' show confirmAction;
import 'sheet.dart';

enum SettingsTab {
  general('常规'),
  autocomplete('Tab 补全'),
  stats('统计'),
  hostOps('主机运维'),
  usage('用量'),
  automations('ACP/自动'),
  connection('连接');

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
                'Agents 0.3.0',
                style: monoStyle(context, size: 11, color: c.textTertiary),
              ),
              const Spacer(),
              IconAction(icon: Icons.close_rounded, tooltip: '关闭', onTap: () => Navigator.of(context).maybePop()),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: SegmentedPill<SettingsTab>(
            values: visibleTabs,
            selected: activeTab,
            label: (t) => t.label,
            onChanged: (t) => setState(() => _tab = t),
            height: 34,
          ),
        ),
        const SizedBox(height: 10),
        Divider(height: 1, color: c.divider),
        Flexible(
          child: AnimatedSwitcher(
            duration: Motion.medium,
            switchInCurve: Motion.emphasizedDecel,
            switchOutCurve: Curves.easeIn,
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
          label: '聊天视图',
          icon: Icons.account_tree_outlined,
          child: SizedBox(
            width: 220,
            child: SegmentedPill<ChatLayout>(
              values: const [ChatLayout.timeline, ChatLayout.flow],
              selected: s.chatLayout,
              label: (l) => switch (l) {
                ChatLayout.timeline => '对话视图',
                ChatLayout.flow => '流程视图',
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
          label: '毛玻璃',
          icon: Icons.blur_on_rounded,
          child: Switch(value: s.glass, onChanged: (v) => s.update((x) => x.glass = v)),
        ),
        SheetRow(
          label: '多路流式降模糊',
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
        const SizedBox(height: 12),
        const ShortcutEditorSection(),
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
        SheetRow(
          label: '服务地址',
          icon: Icons.link_rounded,
          child: Text(
            app.isDemo ? '本地模拟' : (s.serverUrl.isEmpty ? '-' : s.serverUrl),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: monoStyle(context, size: 12),
          ),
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
                  ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                    const SnackBar(content: Text('已复制诊断信息到剪贴板')),
                  );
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
                    body: '将解除本机在当前主机上的设备配对并清除本地保存的设备令牌，下次需要重新输入配对码。',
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
              label: const Text('断开连接'),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Text(
          'Agents 0.3.0 · 独立 Windows 客户端（支持 Windows 宿主 0.8 协作平台）',
          style: TextStyle(fontSize: 11.5, color: c.textTertiary),
        ),
      ],
    );
  }
}
