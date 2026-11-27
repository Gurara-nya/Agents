import 'package:material_ui/material_ui.dart';

import '../../core/theme.dart';
import '../../state/app_controller.dart';
import '../widgets/common.dart';
import '../widgets/segmented_pill.dart';
import 'sheet.dart';

Future<void> showSettingsSheet(BuildContext context) =>
    showAdaptiveSheet<void>(context, builder: (_) => const _SettingsBody());

class _SettingsBody extends StatelessWidget {
  const _SettingsBody();

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final s = app.settings;
    final c = context.colors;
    final host = app.host;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text('设置', style: context.textStyles.titleLarge),
              const Spacer(),
              IconAction(icon: Icons.close_rounded, tooltip: '关闭', onTap: () => Navigator.of(context).maybePop()),
            ],
          ),
          const SizedBox(height: 14),
          const SectionLabel('外观'),
          SheetRow(
            label: '主题',
            icon: Icons.palette_outlined,
            child: SizedBox(
              width: 220,
              child: SegmentedPill<ThemeMode>(
                values: const [ThemeMode.system, ThemeMode.dark, ThemeMode.light],
                selected: s.themeMode,
                label: (m) => switch (m) { ThemeMode.system => '跟随系统', ThemeMode.dark => '深色', ThemeMode.light => '浅色' },
                onChanged: (m) => s.update((x) => x.themeMode = m),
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
          const SizedBox(height: 12),
          const SectionLabel('连接'),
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
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: Text(
                  'Agents 0.1.0 · 接口为占位实现，契约见 docs/API.md',
                  style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                ),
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
        ],
      ),
    );
  }
}
