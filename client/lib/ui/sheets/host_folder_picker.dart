import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/backend.dart';
import '../../data/models.dart';
import '../../data/remote_backend.dart';
import '../../state/app_controller.dart';
import '../widgets/common.dart';
import 'sheet.dart';

/// 选主机上的目录（项目目录、新项目的父目录、工作目录）。
///
/// * 本机直连的 Windows 客户端：用系统的目录选择器（看到的就是主机的磁盘）；
/// * 手机、远程电脑、演示模式：通过主机接口浏览主机上的文件夹（只列文件夹，不列文件）；
/// * 主机太旧不支持远程浏览：抛出 [BackendException]，提示手动输入路径。
///
/// 返回选中的绝对路径；取消返回 null。
Future<String?> pickHostFolder(
  BuildContext context, {
  String? initialPath,
  String title = '选择主机上的文件夹',
  String confirmLabel = '选择这个文件夹',
}) async {
  final app = AppScope.read(context);
  if (!app.isDemo && app.isLocalHost && Platform.isWindows) {
    return RemoteBackend.platform.invokeMethod<String>('pickDirectory');
  }
  if (!app.canBrowseHost) {
    throw const BackendException('主机版本较旧，不支持在这台设备上浏览主机的目录：请手动输入主机上的目录路径，或把主机升级到 1.2 以上');
  }
  return showHostFolderPicker(context, initialPath: initialPath, title: title, confirmLabel: confirmLabel);
}

/// [picked] 在 [root] 目录之内时，返回它相对 [root] 的路径（用 / 分隔，[root] 本身为空串）；否则返回 null。
/// Windows 路径不区分大小写，所以按不区分大小写比较。
String? relativeToRoot(String root, String picked) {
  String norm(String s) => s.replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '');
  final r = norm(root);
  final p = norm(picked);
  if (r.isEmpty) return null;
  if (p.toLowerCase() == r.toLowerCase()) return '';
  if (!p.toLowerCase().startsWith('${r.toLowerCase()}/')) return null;
  return p.substring(r.length + 1);
}

Future<String?> showHostFolderPicker(
  BuildContext context, {
  String? initialPath,
  String title = '选择主机上的文件夹',
  String confirmLabel = '选择这个文件夹',
}) =>
    showAdaptiveSheet<String>(
      context,
      maxWidth: 560,
      builder: (_) => HostFolderPicker(initialPath: initialPath, title: title, confirmLabel: confirmLabel),
    );

class HostFolderPicker extends StatefulWidget {
  const HostFolderPicker({super.key, this.initialPath, this.title = '选择主机上的文件夹', this.confirmLabel = '选择这个文件夹'});

  final String? initialPath;
  final String title;
  final String confirmLabel;

  @override
  State<HostFolderPicker> createState() => _HostFolderPickerState();
}

class _HostFolderPickerState extends State<HostFolderPicker> {
  /// 同一次运行里记住上次浏览到的位置，下次打开直接回到这里。
  static String? _lastPath;

  HostDirListing? _listing;
  bool _loading = false;
  bool _hidden = false;
  String? _error;
  int _seq = 0;

  @override
  void initState() {
    super.initState();
    final initial = widget.initialPath?.trim();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_open(initial != null && initial.isNotEmpty ? initial : _lastPath, fallback: true));
    });
  }

  Future<void> _open(String? path, {bool fallback = false}) async {
    final seq = ++_seq;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final listing = await AppScope.read(context).browseHostDirectories(path, hidden: _hidden);
      if (!mounted || seq != _seq) return;
      setState(() {
        _listing = listing;
        if (!listing.isRoots) _lastPath = listing.path;
      });
    } on Object catch (e) {
      if (!mounted || seq != _seq) return;
      final message = e is BackendException ? e.message : '$e';
      if (fallback && path != null && path.isNotEmpty) {
        // 记住的 / 填写的路径不存在了：回到常用位置，同时说明原因。
        _lastPath = null;
        await _open(null);
        if (mounted) setState(() => _error = '打不开 $path：$message');
        return;
      }
      setState(() => _error = message);
    } finally {
      if (mounted && seq == _seq) setState(() => _loading = false);
    }
  }

  List<(String, String)> _crumbs(HostDirListing l) {
    final p = l.path;
    if (p.isEmpty) return const [];
    final out = <(String, String)>[];
    if (p.length >= 2 && p[1] == ':') {
      final drive = '${p.substring(0, 2)}\\';
      out.add((p.substring(0, 2), drive));
      var acc = drive;
      for (final part in p.substring(math.min(3, p.length)).split(RegExp(r'[\\/]')).where((s) => s.isNotEmpty)) {
        acc = acc.endsWith('\\') ? '$acc$part' : '$acc\\$part';
        out.add((part, acc));
      }
    } else {
      out.add(('/', '/'));
      var acc = '';
      for (final part in p.split('/').where((s) => s.isNotEmpty)) {
        acc = '$acc/$part';
        out.add((part, acc));
      }
    }
    return out;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final l = _listing;
    final size = MediaQuery.sizeOf(context);
    final listHeight = math.max(220.0, math.min(size.height * 0.52, 440.0));
    final crumbs = l == null ? const <(String, String)>[] : _crumbs(l);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 14, 10, 6),
          child: Row(
            children: [
              Icon(Icons.dns_outlined, size: 20, color: c.accent),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(widget.title, style: context.textStyles.titleMedium),
                    Text('浏览的是主机电脑上的磁盘', style: TextStyle(fontSize: 12, color: c.textTertiary)),
                  ],
                ),
              ),
              IconAction(icon: Icons.close_rounded, tooltip: '取消', onTap: () => Navigator.of(context).maybePop()),
            ],
          ),
        ),
        // 面包屑：点任意一级直接跳过去。
        SizedBox(
          height: 36,
          child: ListView(
            scrollDirection: Axis.horizontal,
            reverse: true,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            children: [
              for (final (i, crumb) in crumbs.indexed.toList().reversed) ...[
                _Crumb(label: crumb.$1, current: i == crumbs.length - 1, onTap: () => _open(crumb.$2)),
                Icon(Icons.chevron_right_rounded, size: 16, color: c.textTertiary),
              ],
              _Crumb(label: '常用位置', icon: Icons.home_outlined, current: crumbs.isEmpty, onTap: () => _open(null)),
            ],
          ),
        ),
        Divider(height: 1, color: c.divider),
        SizedBox(height: listHeight, child: _body(context, l)),
        Divider(height: 1, color: c.divider),
        _footer(context, l),
      ],
    );
  }

  Widget _body(BuildContext context, HostDirListing? l) {
    final c = context.colors;
    if (l == null) {
      if (_error != null) return _ErrorView(message: _error!, onRetry: () => _open(null));
      return const Center(child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)));
    }
    final rows = <Widget>[
      if (_error != null)
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
          child: Text(_error!, style: TextStyle(fontSize: 12, color: c.danger)),
        ),
    ];
    if (l.isRoots) {
      Iterable<HostDirShortcut> of(Set<String> kinds) => l.shortcuts.where((s) => kinds.contains(s.kind));
      void section(String title, Iterable<HostDirShortcut> items) {
        if (items.isEmpty) return;
        rows.add(_SectionTitle(title));
        for (final s in items) {
          rows.add(_FolderRow(
            icon: switch (s.kind) {
              'home' => Icons.home_outlined,
              'projectsHome' => Icons.workspaces_outline,
              'project' => Icons.folder_special_outlined,
              'drive' => Icons.storage_rounded,
              _ => s.label == '桌面' ? Icons.desktop_windows_outlined : (s.label == '下载' ? Icons.download_outlined : Icons.folder_outlined),
            },
            title: s.label,
            subtitle: s.kind == 'drive' ? null : s.path,
            onTap: () => _open(s.path),
          ));
        }
      }

      section('常用位置', of({'home', 'folder', 'projectsHome'}));
      section('已打开的项目', of({'project'}));
      section('磁盘', of({'drive'}));
    } else {
      if (l.parent != null) {
        rows.add(_FolderRow(
          icon: Icons.arrow_upward_rounded,
          title: '上一级',
          subtitle: l.parent!.isEmpty ? '常用位置与磁盘' : l.parent,
          onTap: () => _open(l.parent!.isEmpty ? null : l.parent),
        ));
      }
      if (l.items.isEmpty) {
        rows.add(Padding(
          padding: const EdgeInsets.all(24),
          child: Center(child: Text('这里没有子文件夹', style: TextStyle(fontSize: 13, color: c.textTertiary))),
        ));
      }
      for (final e in l.items) {
        rows.add(_FolderRow(
          icon: e.git ? Icons.folder_special_outlined : Icons.folder_outlined,
          title: e.name,
          tags: [
            if (e.projectId != null) Tag('已打开', color: c.success),
            if (e.git && e.projectId == null) Tag('Git', color: c.accent),
          ],
          onTap: () => _open(e.path),
        ));
      }
      if (l.truncated) {
        rows.add(Padding(
          padding: const EdgeInsets.all(12),
          child: Text('子文件夹太多，只显示了前 1000 个。', style: TextStyle(fontSize: 12, color: c.textTertiary)),
        ));
      }
    }
    return Stack(
      children: [
        ListView(padding: const EdgeInsets.symmetric(vertical: 6), children: rows),
        if (_loading)
          const Positioned(top: 0, left: 0, right: 0, child: LinearProgressIndicator(minHeight: 2)),
      ],
    );
  }

  Widget _footer(BuildContext context, HostDirListing? l) {
    final c = context.colors;
    final roots = l == null || l.isRoots;
    final (String status, Color tone) = roots
        ? ('先从常用位置或磁盘进入一个文件夹', c.textTertiary)
        : l.projectId != null
            ? ('已经打开过的项目', c.success)
            : l.git
                ? ('Git 仓库 · 可以直接打开为项目', c.accent)
                : ('普通文件夹', c.textTertiary);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 12, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      roots ? '未选择' : l.path,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: monoStyle(context, size: 12, color: c.text),
                    ),
                    const SizedBox(height: 2),
                    Text(status, style: TextStyle(fontSize: 11.5, color: tone)),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              FilledButton(
                onPressed: roots ? null : () => Navigator.of(context).pop(l.path),
                child: Text(widget.confirmLabel),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Row(
            children: [
              SizedBox(
                height: 28,
                child: FittedBox(
                  child: Switch(
                    value: _hidden,
                    onChanged: (v) {
                      setState(() => _hidden = v);
                      unawaited(_open(_listing?.isRoots ?? true ? null : _listing!.path));
                    },
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Text('显示隐藏文件夹', style: TextStyle(fontSize: 12, color: c.textSecondary)),
            ],
          ),
        ],
      ),
    );
  }
}

class _Crumb extends StatelessWidget {
  const _Crumb({required this.label, required this.onTap, this.icon, this.current = false});
  final String label;
  final IconData? icon;
  final bool current;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Center(
      child: Pressable(
        onTap: onTap,
        builder: (context, hi, _) => AnimatedContainer(
          duration: Motion.fast,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: current ? c.selection : (hi ? c.hover : Colors.transparent),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[Icon(icon, size: 14, color: current ? c.accent : c.textSecondary), const SizedBox(width: 4)],
              Text(
                label,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: current ? FontWeight.w600 : FontWeight.w400,
                  color: current ? c.text : c.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(18, 10, 18, 4),
        child: Text(text, style: context.textStyles.labelSmall),
      );
}

class _FolderRow extends StatelessWidget {
  const _FolderRow({required this.icon, required this.title, required this.onTap, this.subtitle, this.tags = const []});
  final IconData icon;
  final String title;
  final String? subtitle;
  final List<Widget> tags;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Pressable(
      onTap: onTap,
      pressScale: 0.99,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        margin: const EdgeInsets.symmetric(horizontal: 8),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
        decoration: BoxDecoration(color: hi ? c.hover : Colors.transparent, borderRadius: BorderRadius.circular(10)),
        child: Row(
          children: [
            Icon(icon, size: 19, color: c.textSecondary),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13.5, color: c.text)),
                  if (subtitle != null)
                    Text(
                      subtitle!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: monoStyle(context, size: 11, color: c.textTertiary),
                    ),
                ],
              ),
            ),
            for (final t in tags) ...[const SizedBox(width: 6), t],
            const SizedBox(width: 4),
            Icon(Icons.chevron_right_rounded, size: 18, color: c.textTertiary),
          ],
        ),
      ),
    );
  }
}

class _ErrorView extends StatelessWidget {
  const _ErrorView({required this.message, required this.onRetry});
  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.folder_off_outlined, size: 28, color: c.textTertiary),
            const SizedBox(height: 8),
            Text(message, textAlign: TextAlign.center, style: TextStyle(fontSize: 13, color: c.textSecondary)),
            const SizedBox(height: 10),
            OutlinedButton(onPressed: onRetry, child: const Text('回到常用位置')),
          ],
        ),
      ),
    );
  }
}
