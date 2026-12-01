import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../data/remote_backend.dart';
import '../../state/app_controller.dart';
import '../widgets/common.dart';
import '../widgets/segmented_pill.dart';
import 'host_folder_picker.dart';
import 'project_sheet.dart';
import 'sheet.dart';

List<Json> _rows(Json data, String field) => (data[field] as List? ?? [])
    .map((v) => (v as Map).cast<String, Object?>())
    .toList();

enum _HostSection {
  runtimes('运行环境'),
  sessions('会话目录'),
  roles('圆桌角色');

  const _HostSection(this.label);
  final String label;
}

Future<void> showHostManagement(
  BuildContext context,
  AppController app, {
  String? member,
}) async {
  final remote = app.remote;
  if (remote == null) return;
  await showAdaptiveSheet<void>(
    context,
    maxWidth: 800,
    builder: (_) => _HostView(app: app, remote: remote, initialMember: member),
  );
}

class _HostView extends StatefulWidget {
  const _HostView({
    required this.app,
    required this.remote,
    this.initialMember,
  });
  final AppController app;
  final RemoteBackend remote;
  final String? initialMember;

  @override
  State<_HostView> createState() => _HostViewState();
}

class _HostViewState extends State<_HostView> {
  final search = TextEditingController();
  final folder = TextEditingController();
  List<Json> runtimes = [], sessions = [], history = [];
  List<String> models = [];
  String vendor = 'openai', member = 'astra';
  String? cursor, error;
  bool busy = false, archived = false;
  _HostSection section = _HostSection.runtimes;

  String? get room => widget.app.roomId;
  String get memberPath => 'rooms/$room/members/$member';

  @override
  void initState() {
    super.initState();
    member = widget.initialMember ?? widget.app.room?.memberIds.firstOrNull ?? 'astra';
    if (widget.initialMember != null) section = _HostSection.roles;
    unawaited(_work(() async {
      runtimes = _rows(await widget.remote.request('GET', 'host/runtimes'), 'runtimes');
      if (widget.initialMember != null) await _models();
    }));
  }

  @override
  void dispose() {
    search.dispose();
    folder.dispose();
    super.dispose();
  }

  Future<void> _work(Future<void> Function() fn) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await fn();
    } on Object catch (e) {
      error = e.toString();
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _inventory({bool more = false}) async {
    final uri = Uri(
      path: 'host/sessions',
      queryParameters: {
        'vendor': vendor,
        'q': search.text.trim(),
        if (archived && vendor == 'openai') 'archived': 'true',
        if (more && cursor != null) 'cursor': cursor!,
      },
    );
    final data = await widget.remote.request('GET', uri.toString());
    sessions = [if (more) ...sessions, ..._rows(data, 'sessions')];
    cursor = data['nextCursor'] as String?;
  }

  Future<void> _models() async {
    if (room == null) return;
    final data = await widget.remote.request('GET', '$memberPath/models');
    models = (data['models'] as List? ?? const []).map((e) => '$e').toSet().toList();
  }

  Future<void> _register() async {
    final path = folder.text.trim();
    if (path.isEmpty) return;
    await widget.app.openProject(path);
    if (!mounted) return;
    Navigator.pop(context);
  }

  Future<void> _attach(Json s) async {
    final allowed = (widget.app.room?.memberIds ?? []).where((id) {
      final m = widget.app.member(id)?.value;
      return m != null && (m.vendorId ?? m.vendor.name) == s['vendor'];
    }).toList();
    if (allowed.isEmpty) throw StateError('先在当前项目创建含该厂商成员的圆桌');
    String selected = allowed.first;
    final ok = await showAdaptiveSheet<bool>(
      context,
      maxWidth: 460,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, redraw) {
          final c = ctx.colors;
          return Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('移交原生会话', style: ctx.textStyles.titleMedium),
                const SizedBox(height: 8),
                Text(s['title']?.toString() ?? '未命名会话', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500, color: c.text)),
                const SizedBox(height: 3),
                Text(s['cwd']?.toString() ?? '', style: monoStyle(ctx, size: 11, color: c.textTertiary)),
                const SizedBox(height: 12),
                Text(
                  '在原端结束操作后确认移交。接入前的原话由你选取后公开。',
                  style: TextStyle(fontSize: 12, color: c.textSecondary, height: 1.45),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final id in allowed)
                      _OptionPill(
                        label: widget.app.nameOf(id),
                        selected: selected == id,
                        onTap: () => redraw(() => selected = id),
                      ),
                  ],
                ),
                const SizedBox(height: 18),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('返回')),
                    const SizedBox(width: 8),
                    FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('原端已结束，移交')),
                  ],
                ),
              ],
            ),
          );
        },
      ),
    );
    if (ok != true || room == null) return;
    await widget.remote.request(
      'POST',
      'rooms/$room/members/$selected/attach',
      {'sessionId': s['id'], 'released': true},
    );
    member = selected;
    models = [];
    history = [];
    section = _HostSection.roles;
  }

  Future<void> _action(String op) async {
    await widget.remote.request('POST', '$memberPath/$op');
    runtimes = _rows(await widget.remote.request('GET', 'host/runtimes'), 'runtimes');
  }

  @override
  Widget build(BuildContext context) {
    final app = widget.app;
    final c = context.colors;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 14, 12),
          child: Row(
            children: [
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: c.accent.withValues(alpha: c.isDark ? 0.18 : 0.12),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(Icons.dns_rounded, size: 18, color: c.accent),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('主机管理', style: context.textStyles.titleLarge),
                    Text(
                      app.host?.version ?? 'AgentsHost',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: monoStyle(context, size: 11, color: c.textTertiary),
                    ),
                  ],
                ),
              ),
              Pressable(
                onTap: () async {
                  Navigator.pop(context);
                  await showProjectSheet(context, initialTab: ProjectSheetTab.create);
                },
                pressScale: 0.96,
                builder: (context, hi, _) => AnimatedContainer(
                  duration: Motion.fast,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: hi ? c.accent.withValues(alpha: 0.2) : c.accent.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(9),
                    border: Border.all(color: c.accent.withValues(alpha: 0.35)),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.create_new_folder_outlined, size: 14, color: c.accent),
                      const SizedBox(width: 5),
                      Text('打开 / 新建项目', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: c.accent)),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 8),
              IconAction(icon: Icons.close_rounded, tooltip: '关闭', onTap: () => Navigator.pop(context)),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: SegmentedPill<_HostSection>(
            values: _HostSection.values,
            selected: section,
            label: (s) => s.label,
            onChanged: (s) {
              if (busy) return;
              setState(() => section = s);
              if (s == _HostSection.sessions && sessions.isEmpty) unawaited(_work(_inventory));
            },
            height: 34,
          ),
        ),
        const SizedBox(height: 10),
        AnimatedContainer(
          duration: Motion.fast,
          height: busy ? 2 : 1,
          child: busy ? const LinearProgressIndicator(minHeight: 2) : Divider(height: 1, color: c.divider),
        ),
        if (error != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 10, 20, 0),
            child: Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: c.danger.withValues(alpha: c.isDark ? 0.16 : 0.1),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: c.danger.withValues(alpha: 0.35)),
              ),
              child: SelectableText(error!, style: TextStyle(fontSize: 12, color: c.danger)),
            ),
          ),
        Flexible(
          child: AnimatedSwitcher(
            duration: Motion.medium,
            switchInCurve: Motion.emphasizedDecel,
            child: ListView(
              key: ValueKey(section),
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
              shrinkWrap: true,
              children: switch (section) {
                _HostSection.runtimes => _buildRuntimes(context),
                _HostSection.sessions => _buildSessions(context),
                _HostSection.roles => _buildRoles(context, app),
              },
            ),
          ),
        ),
      ],
    );
  }

  List<Widget> _buildRuntimes(BuildContext context) {
    final c = context.colors;
    return [
      const SectionLabel('已检测运行时'),
      const SizedBox(height: 6),
      for (final rt in runtimes)
        Container(
          margin: const EdgeInsets.only(bottom: 8),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: c.card,
            borderRadius: BorderRadius.circular(13),
            border: Border.all(color: c.paneBorder),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                Icons.memory_rounded,
                size: 18,
                color: rt['version'] != null ? c.success : c.warning,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          '${rt['name']}',
                          style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: c.text),
                        ),
                        const SizedBox(width: 8),
                        Tag(
                          rt['version']?.toString() ?? '不可用',
                          color: rt['version'] != null ? c.success : c.warning,
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    SelectableText(
                      '${rt['path'] ?? rt['error'] ?? ''}\n${_rows(rt, 'instances').map((i) => "${i['memberId']} · PID ${i['pid']}").join('     ')}'
                          .trim(),
                      style: monoStyle(context, size: 11, color: c.textTertiary),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      const SizedBox(height: 12),
      const SectionLabel('快速接入本机项目'),
      const SizedBox(height: 6),
      Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: c.card,
          borderRadius: BorderRadius.circular(13),
          border: Border.all(color: c.paneBorder),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: folder,
                    style: monoStyle(context, size: 12.5, color: c.text),
                    decoration: InputDecoration(
                      hintText: '输入或选择主机项目目录',
                      isDense: true,
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                IconAction(
                  icon: Icons.folder_open_rounded,
                  tooltip: '选择目录',
                  onTap: busy
                      ? null
                      : () => _work(() async {
                            final typed = folder.text.trim();
                            final path = await pickHostFolder(
                              context,
                              initialPath: typed.isEmpty ? null : typed,
                              title: '选择要打开的项目目录',
                            );
                            if (path != null) folder.text = path;
                          }),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                FilledButton(
                  onPressed: busy ? null : () => _work(_register),
                  child: const Text('打开项目'),
                ),
                const SizedBox(width: 10),
                OutlinedButton.icon(
                  onPressed: busy
                      ? null
                      : () async {
                          Navigator.pop(context);
                          await showProjectSheet(context, initialTab: ProjectSheetTab.create);
                        },
                  icon: const Icon(Icons.create_new_folder_outlined, size: 16),
                  label: const Text('新建 Git 项目…'),
                ),
              ],
            ),
          ],
        ),
      ),
    ];
  }

  List<Widget> _buildSessions(BuildContext context) {
    final c = context.colors;
    return [
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final v in ['openai', 'google'])
            _OptionPill(
              label: v == 'openai' ? 'Codex' : 'Agy',
              selected: v == vendor,
              onTap: busy
                  ? null
                  : () {
                      vendor = v;
                      cursor = null;
                      unawaited(_work(_inventory));
                    },
            ),
          if (vendor == 'openai')
            _OptionPill(
              label: '含已归档',
              selected: archived,
              onTap: busy
                  ? null
                  : () {
                      archived = !archived;
                      unawaited(_work(_inventory));
                    },
            ),
        ],
      ),
      const SizedBox(height: 10),
      TextField(
        controller: search,
        onSubmitted: (_) => _work(_inventory),
        style: TextStyle(fontSize: 13, color: c.text),
        decoration: InputDecoration(
          hintText: '搜索会话标题或路径…',
          isDense: true,
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
          suffixIcon: IconButton(
            tooltip: '搜索',
            icon: const Icon(Icons.search_rounded, size: 18),
            onPressed: busy ? null : () => _work(_inventory),
          ),
        ),
      ),
      const SizedBox(height: 10),
      for (final s in sessions)
        Container(
          margin: const EdgeInsets.only(bottom: 8),
          padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
          decoration: BoxDecoration(
            color: c.card,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: c.paneBorder),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      (s['title'] ?? s['id']).toString(),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: c.text),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '${s['cwd']}\n${s['id']} · ${switch (s['state']) {
                        'managed' => '本服务托管',
                        'running' => '外部运行中',
                        _ => '外部状态未知',
                      }}',
                      style: monoStyle(context, size: 10.5, color: c.textTertiary),
                    ),
                  ],
                ),
              ),
              if (s['state'] == 'unknown' && room != null)
                TextButton(
                  onPressed: busy ? null : () => _work(() => _attach(s)),
                  child: const Text('移交'),
                ),
            ],
          ),
        ),
      if (sessions.isEmpty && !busy)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 20),
          child: Center(child: Text('没有匹配的会话', style: TextStyle(fontSize: 12.5, color: c.textTertiary))),
        ),
      if (cursor != null)
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
            onPressed: busy ? null : () => _work(() => _inventory(more: true)),
            child: const Text('加载下一页'),
          ),
        ),
    ];
  }

  List<Widget> _buildRoles(BuildContext context, AppController app) {
    final c = context.colors;
    if (room == null) {
      return [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 24),
          child: Center(child: Text('请先在项目下创建专题圆桌', style: TextStyle(fontSize: 13, color: c.textTertiary))),
        ),
      ];
    }
    return [
      Text(app.room?.name ?? '', style: context.textStyles.titleMedium),
      const SizedBox(height: 10),
      Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          for (final id in [...?app.room?.memberIds, 'scribe'])
            _OptionPill(
              label: app.nameOf(id),
              selected: member == id,
              onTap: busy
                  ? null
                  : () => setState(() {
                        member = id;
                        models = [];
                        history = [];
                      }),
            ),
        ],
      ),
      const SizedBox(height: 12),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final (op, label) in [('start', '启动实例'), ('stop', '停止实例'), ('restart', '重启实例')])
            OutlinedButton(onPressed: busy ? null : () => _work(() => _action(op)), child: Text(label)),
          OutlinedButton(onPressed: busy ? null : () => _work(_models), child: const Text('选择模型')),
          if (member != 'scribe')
            OutlinedButton(
              onPressed: busy
                  ? null
                  : () => _work(() async {
                        history = _rows(await widget.remote.request('GET', '$memberPath/history'), 'entries');
                      }),
              child: const Text('查看原生历史'),
            ),
        ],
      ),
      if (models.isNotEmpty) ...[
        const SizedBox(height: 12),
        DropdownButton<String>(
          hint: const Text('选择运行时提供的模型'),
          isExpanded: true,
          items: [for (final m in models) DropdownMenuItem(value: m, child: Text(m))],
          onChanged: busy
              ? null
              : (m) => _work(() async {
                    await widget.remote.request('POST', '$memberPath/model', {'model': m});
                    models = [];
                  }),
        ),
      ],
      const SizedBox(height: 10),
      for (final h in history)
        Container(
          margin: const EdgeInsets.only(bottom: 8),
          padding: const EdgeInsets.all(11),
          decoration: BoxDecoration(
            color: c.card,
            borderRadius: BorderRadius.circular(11),
            border: Border.all(color: c.paneBorder),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(h['role'].toString(), style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.accent)),
                    const SizedBox(height: 3),
                    SelectableText(h['text'].toString(), style: TextStyle(fontSize: 12.5, color: c.text)),
                  ],
                ),
              ),
              TextButton(
                onPressed: busy
                    ? null
                    : () => _work(() async {
                          await widget.remote.request('POST', '$memberPath/quote', {'index': h['index'], 'hash': h['hash']});
                        }),
                child: const Text('引用到桌上'),
              ),
            ],
          ),
        ),
    ];
  }
}

class _OptionPill extends StatelessWidget {
  const _OptionPill({required this.label, required this.selected, required this.onTap});
  final String label;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Pressable(
      onTap: onTap,
      enabled: onTap != null,
      pressScale: 0.96,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
        decoration: BoxDecoration(
          color: selected ? c.accent.withValues(alpha: 0.16) : (hi ? c.hover : c.card),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: selected ? c.accent.withValues(alpha: 0.5) : c.paneBorder),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            color: selected ? c.accent : c.textSecondary,
          ),
        ),
      ),
    );
  }
}
