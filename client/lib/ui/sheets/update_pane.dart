import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/theme.dart';
import '../../core/version.dart';
import '../../state/app_controller.dart';
import '../../state/update_controller.dart';
import '../widgets/common.dart';
import '../widgets/toast.dart';
import 'sheet.dart';

/// 设置 › 更新：当前版本、更新服务器、自动检查，以及检查 → 下载 → 安装。
class UpdatePane extends StatefulWidget {
  const UpdatePane({super.key});

  @override
  State<UpdatePane> createState() => _UpdatePaneState();
}

class _UpdatePaneState extends State<UpdatePane> {
  late final _server = TextEditingController(text: AppScope.read(context).settings.updateServer);
  late final _fingerprint = TextEditingController(text: AppScope.read(context).settings.updateFingerprint);
  bool _manual = false;

  @override
  void initState() {
    super.initState();
    final u = AppScope.read(context).updates;
    if (u.stage == UpdateStage.idle) unawaited(u.check());
  }

  @override
  void dispose() {
    _server.dispose();
    _fingerprint.dispose();
    super.dispose();
  }

  Future<void> _install(UpdateController u) async {
    final toasts = Toasts.of(context);
    final message = await u.install();
    toasts.show(message);
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final s = app.settings;
    final u = app.updates;
    final c = context.colors;
    return ListenableBuilder(
      listenable: u,
      builder: (context, _) {
        final source = u.source;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const SectionLabel('版本与更新'),
            SheetRow(
              label: '当前版本',
              icon: Icons.verified_outlined,
              child: Text('Agents $kClientVersion', style: TextStyle(fontSize: 12.5, color: c.text)),
            ),
            if (u.installationLabel case final label?)
              SheetRow(
                label: '安装方式',
                icon: Icons.desktop_windows_outlined,
                child: Text(label, style: TextStyle(fontSize: 12.5, color: c.text)),
              ),
            SheetRow(
              label: '更新服务器',
              icon: Icons.cloud_download_outlined,
              child: Text(
                source?.label ?? '还不知道（经转发服务器连过一次主机后自动知道）',
                style: monoStyle(context, size: 12, color: source == null ? c.textTertiary : c.text),
              ),
            ),
            SheetRow(
              label: '自动检查更新',
              icon: Icons.update_rounded,
              child: Switch(
                value: s.autoCheckUpdates,
                onChanged: (v) {
                  s.update((x) => x.autoCheckUpdates = v);
                  u.start();
                },
              ),
            ),
            const SizedBox(height: 12),
            _StatusCard(controller: u, onInstall: () => _install(u)),
            const SizedBox(height: 14),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: () => setState(() => _manual = !_manual),
                icon: Icon(_manual ? Icons.expand_less_rounded : Icons.expand_more_rounded, size: 18),
                label: const Text('手动指定更新服务器'),
              ),
            ),
            if (_manual) ...[
              TextField(
                key: const ValueKey('update.server'),
                controller: _server,
                decoration: const InputDecoration(labelText: '地址:端口', hintText: '转发服务器的地址和端口，例如 203.0.113.8:18900'),
              ),
              const SizedBox(height: 8),
              TextField(
                key: const ValueKey('update.fingerprint'),
                controller: _fingerprint,
                style: monoStyle(context, size: 12),
                decoration: const InputDecoration(labelText: '证书指纹（SHA-256）', hintText: '转发服务器上运行 agents_relay.py info 可以看到'),
              ),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerRight,
                child: FilledButton(
                  onPressed: () {
                    s.update((x) {
                      x.updateServer = _server.text.trim();
                      x.updateFingerprint = _fingerprint.text.trim().toUpperCase();
                    });
                    unawaited(u.check());
                  },
                  child: const Text('保存并检查'),
                ),
              ),
            ],
          ],
        );
      },
    );
  }
}

class _StatusCard extends StatelessWidget {
  const _StatusCard({required this.controller, required this.onInstall});
  final UpdateController controller;
  final VoidCallback onInstall;

  @override
  Widget build(BuildContext context) {
    final u = controller;
    final c = context.colors;
    final latest = u.latest;
    final pkg = u.package;
    Widget line(IconData icon, Color color, String text) => Row(
          children: [
            Icon(icon, size: 18, color: color),
            const SizedBox(width: 8),
            Expanded(child: Text(text, style: TextStyle(fontSize: 13.5, color: c.text, fontWeight: FontWeight.w500))),
          ],
        );
    final children = <Widget>[
      switch (u.stage) {
        UpdateStage.idle || UpdateStage.upToDate => line(
            Icons.check_circle_rounded,
            c.success,
            u.stage == UpdateStage.upToDate ? '已是最新版本' : '还没有检查过',
          ),
        UpdateStage.checking => line(Icons.sync_rounded, c.accent, '正在检查…'),
        UpdateStage.available => u.canInstallCurrent
            ? line(Icons.desktop_windows_outlined, c.accent, '当前版本可安装到系统，沿用已有设置和配对')
            : line(Icons.new_releases_rounded, c.accent, '发现新版本 ${latest?.version}'),
        UpdateStage.downloading => line(Icons.downloading_rounded, c.accent, '正在下载 ${u.downloading?.name ?? ''}'),
        UpdateStage.downloaded => line(Icons.download_done_rounded, c.success, '已校验 ${u.downloading?.name}'),
        UpdateStage.failed => line(Icons.error_outline_rounded, c.danger, u.error ?? '检查更新失败'),
      },
      if (u.stage == UpdateStage.downloading) ...[
        const SizedBox(height: 10),
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: LinearProgressIndicator(value: u.total > 0 ? u.progress : null, minHeight: 6),
        ),
        const SizedBox(height: 6),
        Text(
          '${formatBytes(u.received)} / ${formatBytes(u.total)}',
          style: TextStyle(fontSize: 12, color: c.textSecondary),
        ),
      ],
      if (latest != null && u.hasNewer && latest.notes.isNotEmpty) ...[
        const SizedBox(height: 10),
        for (final n in latest.notes)
          Padding(
            padding: const EdgeInsets.only(bottom: 3),
            child: Text('· $n', style: TextStyle(fontSize: 12.5, height: 1.45, color: c.textSecondary)),
          ),
      ],
      const SizedBox(height: 12),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          if (u.stage != UpdateStage.downloading)
            OutlinedButton.icon(
              key: const ValueKey('update.check'),
              onPressed: u.stage == UpdateStage.checking || u.openingInstaller ? null : () => unawaited(u.check()),
              icon: const Icon(Icons.refresh_rounded, size: 16),
              label: const Text('检查更新'),
            ),
          if (u.stage == UpdateStage.available && pkg != null)
            FilledButton.icon(
              key: const ValueKey('update.download'),
              onPressed: () => unawaited(u.download()),
              icon: const Icon(Icons.download_rounded, size: 16),
              label: Text(switch (pkg.kind) {
                'client-msi' => '下载客户端 MSI（${formatBytes(pkg.size)}）',
                'deb' => '下载客户端 DEB（${formatBytes(pkg.size)}）',
                _ => '下载（${formatBytes(pkg.size)}）',
              }),
            ),
          if (u.stage == UpdateStage.downloading)
            OutlinedButton(onPressed: u.cancelDownload, child: const Text('取消下载')),
          if (u.stage == UpdateStage.downloaded)
            FilledButton.icon(
              key: const ValueKey('update.install'),
              onPressed: u.openingInstaller ? null : onInstall,
              icon: const Icon(Icons.system_update_alt_rounded, size: 16),
              label: Text(u.openingInstaller ? '正在打开…' : switch (u.downloading?.kind) {
                'client-msi' => '退出客户端并安装',
                'host-msi' => '打开主机安装向导',
                'deb' || 'host-deb' => '打开软件安装器',
                'zip' => '安装并重新打开',
                'tar' => '打开下载目录',
                _ => '安装',
              }),
            ),
          if (u.hasNewer && u.hostPackage != null && !u.openingInstaller &&
              u.stage != UpdateStage.downloading && u.stage != UpdateStage.checking &&
              !(u.stage == UpdateStage.downloaded && u.downloading == u.hostPackage))
            TextButton.icon(
              onPressed: () => unawaited(u.download(host: true)),
              icon: const Icon(Icons.dns_outlined, size: 16),
              label: Text('下载 AgentsHost（${formatBytes(u.hostPackage!.size)}）'),
            ),
        ],
      ),
      if (u.stage == UpdateStage.downloaded && u.aptCommand != null) ...[
        const SizedBox(height: 12),
        Text('也可以在终端安装', style: TextStyle(fontSize: 12.5, color: c.textSecondary)),
        const SizedBox(height: 6),
        SelectableText(u.aptCommand!, style: monoStyle(context, size: 12)),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: u.aptCommand!));
              if (context.mounted) Toasts.of(context).show('已复制 APT 安装命令');
            },
            icon: const Icon(Icons.copy_rounded, size: 16),
            label: const Text('复制安装命令'),
          ),
        ),
      ],
      if (u.hasNewer && pkg == null && u.stage == UpdateStage.available)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text('这个版本没有提供本平台的安装包', style: TextStyle(fontSize: 12, color: c.textTertiary)),
        ),
    ];
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: c.paneBorder),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: children),
    );
  }
}
