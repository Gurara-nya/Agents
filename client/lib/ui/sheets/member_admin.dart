import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/backend.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../widgets/common.dart';
import '../widgets/member_avatar.dart';
import '../widgets/segmented_pill.dart';
import 'member_sheet.dart';
import 'sheet.dart';

/// 成员管理：邀请（已有角色 / 新建角色）、编辑角色档案、换工作目录、目录总览。
///
/// 所有操作经 [AppController] 调用宿主接口（演示模式同样可用）；ETag 冲突、需要新会话、
/// 成员忙碌、持有写锁、目录不存在等情况都有对应提示。

/// 档案颜色候选（#RRGGBB）。
const memberPalette = ['#6E5BF5', '#3977A9', '#26A0F0', '#2BA3B8', '#00B894', '#C08A1E', '#E8743B', '#E5486F'];

/// 宿主错误码 → 面向用户的说明。
String describeMemberError(Object e) {
  if (e is! BackendException) return '$e';
  return switch (e.code) {
    'member_busy' => '成员还有进行中或排队的任务，等它结束后再操作。',
    'workspace_locked' => '成员持有项目写锁，请先在会议桌里释放写锁。',
    'revision_conflict' => '配置刚被其他设备修改过，已更新到最新版本，请确认后再保存一次。',
    'directory_not_found' => '目录不存在，可以在目录选择器里新建。',
    'workspace_not_registered' => '这个目录不属于任何已登记的项目，请先在主机管理里接入项目。',
    'workspace_unavailable' => '项目路径已移动或不可用。',
    'member_in_use' => '还有圆桌在使用这个角色，先把它从这些圆桌移出再归档。',
    'invalid_member_id' => 'ID 需以小写字母开头，只能包含小写字母、数字、- 和 _，最多 48 位。',
    'system_member' => '内置成员和书记员不能执行这个操作。',
    'member_unavailable' => '这个角色已归档或不能参会。',
    'precondition_required' => '缺少版本信息，请重新打开后再试。',
    _ => e.message,
  };
}

// ===========================================================================
// 邀请成员
// ===========================================================================

Future<void> showInviteSheet(BuildContext context) => showAdaptiveSheet<void>(
      context,
      maxWidth: 560,
      builder: (_) => const _InviteBody(),
    );

class _InviteBody extends StatefulWidget {
  const _InviteBody();

  @override
  State<_InviteBody> createState() => _InviteBodyState();
}

class _InviteBodyState extends State<_InviteBody> {
  final _draft = ProfileDraftController();
  int _mode = 0;
  String? _picked;
  bool _showArchived = false;
  bool _loading = true;
  bool _busy = false;
  bool _pickDir = false;
  String? _error;
  String? _projectId;
  String _path = '';

  AppController get app => AppScope.read(context);

  @override
  void initState() {
    super.initState();
    _draft.addListener(_redraw);
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  @override
  void dispose() {
    _draft.removeListener(_redraw);
    _draft.dispose();
    super.dispose();
  }

  void _redraw() {
    if (mounted) setState(() {});
  }

  Future<void> _load() async {
    try {
      await app.loadProfiles();
      if (!mounted) return;
      final first = _candidates().firstOrNull;
      setState(() {
        _loading = false;
        _picked ??= first?.id;
        if (first == null) _mode = 1;
      });
    } on Object catch (e) {
      if (mounted) setState(() { _loading = false; _error = describeMemberError(e); });
    }
  }

  List<MemberProfile> _candidates() {
    final inRoom = app.room?.memberIds.toSet() ?? const <String>{};
    return [for (final p in app.profiles.value) if (!p.archived && p.id != scribeId && !inRoom.contains(p.id)) p];
  }

  bool get _valid => _mode == 0 ? _picked != null : _draft.valid;

  Future<void> _submit() async {
    if (!_valid || _busy) return;
    setState(() { _busy = true; _error = null; });
    final room = app.room;
    final target = _pickDir && (_projectId != (room?.projectId) || _path.isNotEmpty)
        ? WorkspaceTarget(projectId: _projectId, relativePath: _path)
        : null;
    try {
      final m = await app.inviteMember(
        memberId: _mode == 0 ? _picked : null,
        profile: _mode == 1 ? _draft.draft : null,
        workspace: target,
      );
      if (!mounted) return;
      final messenger = ScaffoldMessenger.maybeOf(context);
      Navigator.of(context).maybePop();
      messenger?.showSnackBar(SnackBar(content: Text('${m.name} 已加入「${room?.name ?? '本桌'}」')));
    } on Object catch (e) {
      if (mounted) setState(() { _busy = false; _error = describeMemberError(e); });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final room = app.room;
    return ValueListenableBuilder<List<MemberProfile>>(
      valueListenable: app.profiles,
      builder: (context, all, _) {
        final candidates = _candidates();
        final archived = [for (final p in all) if (p.archived) p];
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _SheetHeader(
              title: '邀请成员',
              subtitle: room == null ? null : '加入「${room.name}」 · 本桌全员可见',
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 2, 20, 10),
              child: SegmentedPill<int>(
                values: const [0, 1],
                selected: _mode,
                label: (v) => v == 0 ? '已有角色' : '新建角色',
                onChanged: (v) => setState(() { _mode = v; _error = null; }),
              ),
            ),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    AnimatedSize(
                      duration: Motion.medium,
                      curve: Motion.emphasized,
                      alignment: Alignment.topCenter,
                      child: _mode == 0
                          ? _ExistingList(
                              loading: _loading,
                              candidates: candidates,
                              archived: archived,
                              picked: _picked,
                              showArchived: _showArchived,
                              onPick: (id) => setState(() => _picked = id),
                              onToggleArchived: () => setState(() => _showArchived = !_showArchived),
                              onCreate: () => setState(() => _mode = 1),
                            )
                          : ProfileForm(controller: _draft, creating: true),
                    ),
                    const SizedBox(height: 16),
                    _FieldLabel('工作目录', trailing: _pickDir ? null : '默认为圆桌项目根目录'),
                    AnimatedSize(
                      duration: Motion.medium,
                      curve: Motion.emphasized,
                      alignment: Alignment.topCenter,
                      child: _pickDir
                          ? DirectoryPicker(
                              initialProjectId: room?.projectId,
                              initialPath: '',
                              onChanged: (pid, path) => setState(() { _projectId = pid; _path = path; }),
                            )
                          : _DefaultDirRow(onChange: () => setState(() => _pickDir = true)),
                    ),
                    if (_error != null) ...[const SizedBox(height: 12), ErrorNote(_error!)],
                  ],
                ),
              ),
            ),
            _SheetFooter(
              children: [
                TextButton(onPressed: () => Navigator.of(context).maybePop(), child: const Text('取消')),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: _valid && !_busy ? _submit : null,
                  child: _busy ? _Spinner(color: c.textTertiary) : Text(_mode == 0 ? '邀请加入' : '创建并邀请'),
                ),
              ],
            ),
          ],
        );
      },
    );
  }
}

class _DefaultDirRow extends StatelessWidget {
  const _DefaultDirRow({required this.onChange});
  final VoidCallback onChange;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final project = app.project;
    return _Well(
      child: Row(
        children: [
          Icon(Icons.folder_rounded, size: 17, color: c.textTertiary),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              project?.path ?? '圆桌项目',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: monoStyle(context, size: 12, color: c.textSecondary),
            ),
          ),
          TextButton(onPressed: onChange, child: const Text('选择子目录…')),
        ],
      ),
    );
  }
}

/// 已有角色列表：未在本桌的角色可选；已归档的可以恢复；每行可编辑档案。
class _ExistingList extends StatelessWidget {
  const _ExistingList({
    required this.loading,
    required this.candidates,
    required this.archived,
    required this.picked,
    required this.showArchived,
    required this.onPick,
    required this.onToggleArchived,
    required this.onCreate,
  });

  final bool loading;
  final List<MemberProfile> candidates;
  final List<MemberProfile> archived;
  final String? picked;
  final bool showArchived;
  final ValueChanged<String> onPick;
  final VoidCallback onToggleArchived;
  final VoidCallback onCreate;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    if (loading) {
      return const Padding(padding: EdgeInsets.symmetric(vertical: 28), child: Center(child: _Spinner()));
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (candidates.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 18),
            child: Column(
              children: [
                Text('主机上的角色都已在本桌', style: TextStyle(fontSize: 13, color: c.textSecondary)),
                const SizedBox(height: 6),
                TextButton(onPressed: onCreate, child: const Text('新建一个角色')),
              ],
            ),
          ),
        for (final p in candidates)
          _ProfileRow(
            profile: p,
            selected: p.id == picked,
            onTap: () => onPick(p.id),
          ),
        if (archived.isNotEmpty) ...[
          const SizedBox(height: 6),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: onToggleArchived,
              icon: Icon(showArchived ? Icons.expand_less_rounded : Icons.expand_more_rounded, size: 18),
              label: Text('已归档 ${archived.length} 个'),
            ),
          ),
          if (showArchived)
            for (final p in archived) _ProfileRow(profile: p, archivedRow: true),
        ],
      ],
    );
  }
}

class _ProfileRow extends StatefulWidget {
  const _ProfileRow({required this.profile, this.selected = false, this.onTap, this.archivedRow = false});
  final MemberProfile profile;
  final bool selected;
  final VoidCallback? onTap;
  final bool archivedRow;

  @override
  State<_ProfileRow> createState() => _ProfileRowState();
}

class _ProfileRowState extends State<_ProfileRow> {
  bool _busy = false;

  Future<void> _restore() async {
    final app = AppScope.read(context);
    setState(() => _busy = true);
    try {
      await app.updateProfile(widget.profile, {'archived': false});
    } on Object catch (e) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(describeMemberError(e))));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final p = widget.profile;
    final style = memberStyleFromProfile(p);
    return Pressable(
      onTap: widget.archivedRow ? null : widget.onTap,
      pressScale: 0.99,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        margin: const EdgeInsets.only(bottom: 4),
        padding: const EdgeInsets.fromLTRB(10, 9, 6, 9),
        decoration: BoxDecoration(
          color: widget.selected
              ? c.accent.withValues(alpha: c.isDark ? 0.12 : 0.08)
              : (hi && !widget.archivedRow ? c.hover : Colors.transparent),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            Opacity(opacity: widget.archivedRow ? 0.5 : 1, child: StyleAvatar(style: style, size: 34)),
            const SizedBox(width: 11),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          p.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w500,
                            color: widget.archivedRow ? c.textSecondary : c.text,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        '${p.vendor == Vendor.openai ? 'Codex' : 'Agy'} · ${p.model}',
                        style: monoStyle(context, size: 10.5, color: c.textTertiary),
                      ),
                    ],
                  ),
                  if (p.description.isNotEmpty)
                    Text(
                      p.description,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: c.textSecondary, height: 1.4),
                    ),
                ],
              ),
            ),
            if (widget.archivedRow)
              TextButton(onPressed: _busy ? null : _restore, child: _busy ? const _Spinner() : const Text('恢复'))
            else ...[
              IconAction(
                icon: Icons.edit_outlined,
                size: 28,
                iconSize: 15,
                tooltip: '编辑角色',
                onTap: () => showProfileEditor(context, p.id),
              ),
              const SizedBox(width: 2),
              AnimatedOpacity(
                duration: Motion.fast,
                opacity: widget.selected ? 1 : 0,
                child: Icon(Icons.check_circle_rounded, size: 20, color: c.accent),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

// ===========================================================================
// 角色档案表单
// ===========================================================================

/// 档案表单的输入状态；新建与编辑共用。
class ProfileDraftController extends ChangeNotifier {
  ProfileDraftController([MemberProfile? p]) {
    load(p);
    for (final t in [name, id, model, description, instructions]) {
      t.addListener(notifyListeners);
    }
  }

  final name = TextEditingController();
  final id = TextEditingController();
  final model = TextEditingController();
  final description = TextEditingController();
  final instructions = TextEditingController();
  Vendor vendor = Vendor.openai;
  String? color;

  void load(MemberProfile? p) {
    name.text = p?.name ?? '';
    model.text = p?.model ?? '';
    description.text = p?.description ?? '';
    instructions.text = p?.instructions ?? '';
    vendor = p?.vendor ?? Vendor.openai;
    color = p?.color;
    notifyListeners();
  }

  void setVendor(Vendor v) {
    if (v == vendor) return;
    vendor = v;
    model.clear();
    notifyListeners();
  }

  void setColor(String? v) {
    color = v;
    notifyListeners();
  }

  static final _idPattern = RegExp(r'^[a-z][a-z0-9_-]{0,47}$');
  static const _reserved = {'user', 'system', 'all', 'host', 'scribe'};

  String? get idError {
    final v = id.text.trim();
    if (v.isEmpty) return null;
    if (!_idPattern.hasMatch(v)) return '以小写字母开头，只含小写字母、数字、- 和 _';
    if (_reserved.contains(v)) return '这个 ID 由系统保留';
    return null;
  }

  bool get valid =>
      name.text.trim().isNotEmpty &&
      !name.text.contains('\n') &&
      model.text.trim().isNotEmpty &&
      idError == null;

  ProfileDraft get draft => ProfileDraft(
        id: id.text.trim().isEmpty ? null : id.text.trim(),
        name: name.text,
        vendor: vendor,
        vendorId: customVendorId,
        model: model.text,
        description: description.text,
        instructions: instructions.text,
        color: color,
      );

  /// 0.8 B31：可选的自定义 ACP 运行时 ID（例如 `acp:claude-acp`）。
  String? customVendorId;

  void setCustomVendor(String? vendorId, {String? defaultModel}) {
    customVendorId = vendorId;
    if (defaultModel != null && defaultModel.isNotEmpty) {
      model.text = defaultModel;
    }
    notifyListeners();
  }

  @override
  void dispose() {
    for (final t in [name, id, model, description, instructions]) {
      t.dispose();
    }
    super.dispose();
  }
}

/// 档案外观：档案颜色优先，其次内置配色。
MemberStyle memberStyleFromProfile(MemberProfile p) {
  final base = parseHexColor(p.color);
  if (base != null) return memberStyleFromColor(base, _glyph(p.id, p.name));
  return memberStyle(p.id, name: p.name);
}

String _glyph(String id, String name) {
  const fixed = {'astra': 'A', 'sol': 'S', 'carbon': 'C'};
  final t = name.trim();
  return fixed[id] ?? (t.isEmpty ? '?' : String.fromCharCode(t.runes.first).toUpperCase());
}

/// 新建 / 编辑角色的表单：名称、运行时、默认模型、职责说明、每轮指令、颜色。
class ProfileForm extends StatefulWidget {
  const ProfileForm({super.key, required this.controller, required this.creating, this.profileId});
  final ProfileDraftController controller;
  final bool creating;

  /// 编辑时的角色 ID（用于预览配色）。
  final String? profileId;

  @override
  State<ProfileForm> createState() => _ProfileFormState();
}

class _ProfileFormState extends State<ProfileForm> {
  bool _showId = false;
  List<AcpProfile> _acpProfiles = const [];

  ProfileDraftController get d => widget.controller;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !widget.creating) return;
      final app = AppScope.read(context);
      if (app.capabilities.runtimesAcpProfiles || app.isDemo) {
        app.backend.listAcpProfiles().then((list) {
          if (mounted) setState(() => _acpProfiles = list.where((p) => p.enabled).toList());
        }, onError: (Object _) {});
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return ListenableBuilder(
      listenable: d,
      builder: (context, _) {
        final previewName = d.name.text.trim().isEmpty ? '新角色' : d.name.text.trim();
        final base = parseHexColor(d.color);
        final previewId = widget.profileId ?? (d.id.text.trim().isEmpty ? 'new-member' : d.id.text.trim());
        final style = base != null
            ? memberStyleFromColor(base, _glyph(previewId, previewName))
            : (widget.profileId != null
                ? memberStyle(widget.profileId!, name: previewName)
                : MemberStyle(memberStyle('preview:$previewName').gradient, _glyph(previewId, previewName)));
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                StyleAvatar(style: style, size: 44),
                const SizedBox(width: 12),
                Expanded(
                  child: _TextWell(
                    label: '名称',
                    controller: d.name,
                    hint: '例如：后端审阅员',
                    maxLength: 80,
                    autofocus: widget.creating,
                  ),
                ),
              ],
            ),
            if (widget.creating)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: () => setState(() => _showId = !_showId),
                  child: Text(_showId ? '使用自动生成的 ID' : '自定义 ID（可选）'),
                ),
              ),
            if (widget.creating && _showId)
              _TextWell(
                label: 'ID',
                controller: d.id,
                hint: 'backend-review',
                mono: true,
                maxLength: 48,
                error: d.idError,
                help: '发消息、分派任务时使用；创建后不能修改',
              ),
            const SizedBox(height: 12),
            _FieldLabel('运行时', trailing: widget.creating ? null : '创建后不能更改'),
            IgnorePointer(
              ignoring: !widget.creating,
              child: Opacity(
                opacity: widget.creating ? 1 : 0.6,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SegmentedPill<Vendor>(
                      values: Vendor.values,
                      selected: d.vendor,
                      label: (v) => v == Vendor.openai ? 'Codex（OpenAI）' : 'Agy（Google）',
                      onChanged: (v) {
                        d.setCustomVendor(null);
                        d.setVendor(v);
                      },
                    ),
                    if (widget.creating && _acpProfiles.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (final p in _acpProfiles)
                            Pressable(
                              onTap: () => d.setCustomVendor(
                                d.customVendorId == p.effectiveVendor ? null : p.effectiveVendor,
                                defaultModel: p.models.firstOrNull,
                              ),
                              builder: (context, hi, _) {
                                final on = d.customVendorId == p.effectiveVendor;
                                return Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                                  decoration: BoxDecoration(
                                    color: on ? c.accent : (hi ? c.hover : c.card),
                                    borderRadius: BorderRadius.circular(14),
                                    border: Border.all(color: on ? c.accent : c.paneBorder),
                                  ),
                                  child: Text(
                                    'ACP · ${p.name}',
                                    style: TextStyle(fontSize: 11.5, color: on ? Colors.white : c.text),
                                  ),
                                );
                              },
                            ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            ModelField(controller: d.model, vendor: d.vendor, autofill: widget.creating),
            const SizedBox(height: 12),
            _TextWell(
              label: '职责说明',
              controller: d.description,
              hint: '一句话说明它负责什么，显示在成员卡上',
              maxLength: 500,
              maxLines: 2,
            ),
            const SizedBox(height: 12),
            _TextWell(
              label: '每轮指令',
              controller: d.instructions,
              hint: '每次投递都会附带，例如：引用具体接口与测试结果，列出仍待核对的事项。',
              maxLength: 8000,
              maxLines: 6,
              minLines: 3,
            ),
            const SizedBox(height: 12),
            const _FieldLabel('颜色'),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                _Swatch(
                  color: null,
                  selected: d.color == null,
                  tooltip: widget.profileId != null && const {'astra', 'sol', 'carbon'}.contains(widget.profileId)
                      ? '内置配色'
                      : '自动配色',
                  onTap: () => d.setColor(null),
                ),
                for (final hex in memberPalette)
                  _Swatch(
                    color: parseHexColor(hex),
                    selected: d.color?.toUpperCase() == hex,
                    tooltip: hex,
                    onTap: () => d.setColor(hex),
                  ),
              ],
            ),
            if (!widget.creating) ...[
              const SizedBox(height: 10),
              Text(
                '修改从下一轮起生效；已有会话保持其绑定的模型，换模型请在成员详情里“切换模型”。',
                style: TextStyle(fontSize: 11.5, height: 1.5, color: c.textTertiary),
              ),
            ],
          ],
        );
      },
    );
  }
}

class _Swatch extends StatelessWidget {
  const _Swatch({required this.color, required this.selected, required this.onTap, this.tooltip});
  final Color? color;
  final bool selected;
  final VoidCallback onTap;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Pressable(
      onTap: onTap,
      tooltip: tooltip,
      pressScale: 0.88,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        width: 28,
        height: 28,
        padding: const EdgeInsets.all(3),
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: selected ? c.text : (hi ? c.textTertiary : Colors.transparent), width: 1.6),
        ),
        child: Container(
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: color,
            gradient: color == null ? const SweepGradient(colors: [...brandGradient, Color(0xFFB59CFF)]) : null,
          ),
          child: color == null ? Icon(Icons.auto_awesome_rounded, size: 11, color: Colors.white.withValues(alpha: 0.9)) : null,
        ),
      ),
    );
  }
}

/// 默认模型：可直接输入，也可从运行时目录里选；刷新会向官方运行时查询。
class ModelField extends StatefulWidget {
  const ModelField({super.key, required this.controller, required this.vendor, this.autofill = false});
  final TextEditingController controller;
  final Vendor vendor;
  final bool autofill;

  @override
  State<ModelField> createState() => _ModelFieldState();
}

class _ModelFieldState extends State<ModelField> {
  ModelCatalog? _catalog;
  bool _loading = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  @override
  void didUpdateWidget(ModelField old) {
    super.didUpdateWidget(old);
    if (old.vendor != widget.vendor) _load();
  }

  Future<void> _load({bool refresh = false}) async {
    final vendor = widget.vendor;
    setState(() { _loading = true; _error = null; });
    try {
      final cat = await AppScope.read(context).modelCatalog(vendor, refresh: refresh);
      if (!mounted || vendor != widget.vendor) return;
      setState(() => _catalog = cat);
      if (widget.autofill && widget.controller.text.trim().isEmpty && cat.models.isNotEmpty) {
        widget.controller.text = cat.models.first;
      }
    } on Object catch (e) {
      if (mounted) setState(() => _error = describeMemberError(e));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final cat = _catalog;
    final note = _error ??
        (cat == null
            ? null
            : cat.native
                ? '运行时目录 · ${cat.checkedAt == null ? '' : relativeLabel(cat.checkedAt!)}核对'
                : '只列出已配置的型号；刷新可向运行时查询。模型是否可用以实际回合为准。');
    return _TextWell(
      label: '默认模型',
      controller: widget.controller,
      hint: widget.vendor == Vendor.openai ? 'gpt-6.2-sol' : 'gemini-4-carbon',
      mono: true,
      maxLength: 160,
      help: note,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          MenuAnchor(
            alignmentOffset: const Offset(-180, 4),
            menuChildren: [
              if (cat == null || cat.models.isEmpty)
                const MenuItemButton(onPressed: null, child: Text('目录为空，可直接输入'))
              else
                for (final m in cat.models)
                  MenuItemButton(
                    onPressed: () => widget.controller.text = m,
                    leadingIcon: Icon(
                      widget.controller.text.trim() == m ? Icons.check_rounded : Icons.memory_rounded,
                      size: 15,
                    ),
                    child: Text(m, style: monoStyle(context, size: 12)),
                  ),
            ],
            builder: (context, menu, _) => IconAction(
              icon: Icons.unfold_more_rounded,
              size: 26,
              iconSize: 15,
              tooltip: '从运行时目录选择',
              onTap: () => menu.isOpen ? menu.close() : menu.open(),
            ),
          ),
          _loading
              ? SizedBox(width: 26, height: 26, child: Center(child: _Spinner(color: c.textTertiary)))
              : IconAction(
                  icon: Icons.refresh_rounded,
                  size: 26,
                  iconSize: 15,
                  tooltip: '向运行时查询模型目录',
                  onTap: () => _load(refresh: true),
                ),
        ],
      ),
    );
  }
}

// ===========================================================================
// 编辑角色档案
// ===========================================================================

Future<void> showProfileEditor(BuildContext context, String memberId) => showAdaptiveSheet<void>(
      context,
      maxWidth: 540,
      builder: (_) => _ProfileEditor(memberId: memberId),
    );

class _ProfileEditor extends StatefulWidget {
  const _ProfileEditor({required this.memberId});
  final String memberId;

  @override
  State<_ProfileEditor> createState() => _ProfileEditorState();
}

class _ProfileEditorState extends State<_ProfileEditor> {
  final _draft = ProfileDraftController();
  MemberProfile? _base;
  bool _busy = false;
  String? _error;
  String? _notice;

  AppController get app => AppScope.read(context);

  @override
  void initState() {
    super.initState();
    _draft.addListener(_redraw);
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  @override
  void dispose() {
    _draft.removeListener(_redraw);
    _draft.dispose();
    super.dispose();
  }

  void _redraw() {
    if (mounted) setState(() {});
  }

  Future<void> _load() async {
    try {
      final p = await app.fetchProfile(widget.memberId);
      if (!mounted) return;
      _draft.load(p);
      setState(() => _base = p);
    } on Object catch (e) {
      if (mounted) setState(() => _error = describeMemberError(e));
    }
  }

  Future<void> _save() async {
    final base = _base;
    if (base == null || !_draft.valid || _busy) return;
    final patch = _draft.draft.patchFrom(base);
    if (patch.isEmpty) {
      Navigator.of(context).maybePop();
      return;
    }
    setState(() { _busy = true; _error = null; _notice = null; });
    try {
      await app.updateProfile(base, patch);
      if (mounted) Navigator.of(context).maybePop();
    } on BackendException catch (e) {
      if (!mounted) return;
      if (e.conflict) {
        // 保留正在编辑的内容，只换成最新版本作为基准；用户确认后再保存一次。
        try {
          final fresh = await app.fetchProfile(widget.memberId);
          if (mounted) setState(() => _base = fresh);
        } on Object {
          // 读取失败时保留原基准，下次保存仍会提示冲突。
        }
        if (mounted) setState(() { _busy = false; _notice = describeMemberError(e); });
        return;
      }
      setState(() { _busy = false; _error = describeMemberError(e); });
    }
  }

  Future<void> _archive() async {
    final base = _base;
    if (base == null) return;
    final ok = await confirmAction(
      context,
      title: '归档「${base.name}」？',
      body: '归档后它不再出现在邀请列表里，历史消息和回合仍可追溯；随时可以在“已归档”里恢复。',
      action: '归档',
      danger: true,
    );
    if (!ok || !mounted) return;
    setState(() { _busy = true; _error = null; });
    try {
      await app.updateProfile(base, {'archived': true});
      if (mounted) Navigator.of(context).maybePop();
    } on Object catch (e) {
      if (mounted) setState(() { _busy = false; _error = describeMemberError(e); });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final base = _base;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SheetHeader(
          title: base == null ? '编辑角色' : '编辑「${base.name}」',
          subtitle: base == null ? null : '${base.id} · 第 ${base.revision} 版${base.builtin ? ' · 内置成员' : ''}',
        ),
        Flexible(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
            child: base == null
                ? (_error != null
                    ? ErrorNote(_error!)
                    : const Padding(padding: EdgeInsets.symmetric(vertical: 40), child: Center(child: _Spinner())))
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      ProfileForm(controller: _draft, creating: false, profileId: base.id),
                      if (_notice != null) ...[const SizedBox(height: 12), ErrorNote(_notice!, warning: true)],
                      if (_error != null) ...[const SizedBox(height: 12), ErrorNote(_error!)],
                    ],
                  ),
          ),
        ),
        _SheetFooter(
          children: [
            if (base != null && !base.builtin)
              TextButton(
                onPressed: _busy ? null : _archive,
                style: TextButton.styleFrom(foregroundColor: c.danger),
                child: const Text('归档角色'),
              ),
            const Spacer(),
            TextButton(onPressed: () => Navigator.of(context).maybePop(), child: const Text('取消')),
            const SizedBox(width: 8),
            FilledButton(
              onPressed: base != null && _draft.valid && !_busy ? _save : null,
              child: _busy ? _Spinner(color: c.textTertiary) : const Text('保存'),
            ),
          ],
        ),
      ],
    );
  }
}

// ===========================================================================
// 工作目录：选择器与换目录
// ===========================================================================

/// 在主机上浏览已登记项目的目录（经中转连接时同样可用）。当前浏览到的目录就是选中的目录。
class DirectoryPicker extends StatefulWidget {
  const DirectoryPicker({super.key, this.initialProjectId, this.initialPath = '', required this.onChanged});
  final String? initialProjectId;
  final String initialPath;
  final void Function(String projectId, String path) onChanged;

  @override
  State<DirectoryPicker> createState() => _DirectoryPickerState();
}

class _DirectoryPickerState extends State<DirectoryPicker> {
  String? _pid;
  String _path = '';
  DirListing? _listing;
  bool _loading = false;
  String? _error;
  bool _creating = false;
  final _newName = TextEditingController();

  AppController get app => AppScope.read(context);
  Project? get _project => app.projects.where((p) => p.id == _pid).firstOrNull;

  @override
  void initState() {
    super.initState();
    _pid = widget.initialProjectId;
    _path = widget.initialPath;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _pid ??= app.projectId ?? app.projects.firstOrNull?.id;
      _open(_path);
    });
  }

  @override
  void dispose() {
    _newName.dispose();
    super.dispose();
  }

  Future<void> _open(String path) async {
    final pid = _pid;
    if (pid == null) return;
    setState(() { _loading = true; _error = null; });
    try {
      final l = await app.listDirectory(pid, path, type: 'directory');
      if (!mounted || pid != _pid) return;
      setState(() {
        _listing = l;
        _path = l.path;
      });
      widget.onChanged(pid, l.path);
    } on Object catch (e) {
      if (mounted) setState(() => _error = describeMemberError(e));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _selectProject(String id) {
    if (id == _pid) return;
    setState(() {
      _pid = id;
      _path = '';
      _listing = null;
    });
    _open('');
  }

  Future<void> _create() async {
    final pid = _pid;
    final name = _newName.text.trim();
    if (pid == null || name.isEmpty) return;
    if (name.contains(RegExp(r'[\\/:*?"<>|]')) || name == '.' || name == '..') {
      setState(() => _error = '文件夹名不能包含 \\ / : * ? " < > |');
      return;
    }
    try {
      final created = await app.makeDirectory(pid, _path.isEmpty ? name : '$_path/$name');
      if (!mounted) return;
      _newName.clear();
      setState(() => _creating = false);
      await _open(created);
    } on Object catch (e) {
      if (mounted) setState(() => _error = describeMemberError(e));
    }
  }

  String _absolute() {
    final root = _project?.path ?? '';
    return _path.isEmpty ? root : '$root\\${_path.replaceAll('/', '\\')}';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final project = _project;
    final segments = _path.isEmpty ? const <String>[] : _path.split('/');
    final dirs = [
      for (final e in _listing?.items ?? const <DirEntry>[])
        if (e.isDirectory && !e.name.startsWith('.')) e,
    ];
    return _Well(
      padding: const EdgeInsets.fromLTRB(6, 6, 6, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 项目 + 面包屑
          Row(
            children: [
              MenuAnchor(
                alignmentOffset: const Offset(0, 4),
                menuChildren: [
                  for (final p in app.projects)
                    MenuItemButton(
                      onPressed: () => _selectProject(p.id),
                      leadingIcon: Icon(p.id == _pid ? Icons.check_rounded : Icons.folder_outlined, size: 15),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(p.name, style: const TextStyle(fontWeight: FontWeight.w500)),
                            Text(p.path, style: monoStyle(context, size: 10.5, color: c.textTertiary)),
                          ],
                        ),
                      ),
                    ),
                ],
                builder: (context, menu, _) => Pressable(
                  onTap: () => menu.isOpen ? menu.close() : menu.open(),
                  tooltip: '切换项目',
                  builder: (context, hi, _) => AnimatedContainer(
                    duration: Motion.fast,
                    height: 28,
                    padding: const EdgeInsets.fromLTRB(8, 0, 4, 0),
                    decoration: BoxDecoration(
                      color: hi ? c.hover : Colors.transparent,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.inventory_2_outlined, size: 15, color: c.textSecondary),
                        const SizedBox(width: 6),
                        Text(project?.name ?? '选择项目', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: c.text)),
                        Icon(Icons.expand_more_rounded, size: 16, color: c.textTertiary),
                      ],
                    ),
                  ),
                ),
              ),
              Expanded(
                child: LayoutBuilder(
                  builder: (context, box) => SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    reverse: true,
                    child: ConstrainedBox(
                      constraints: BoxConstraints(minWidth: box.maxWidth),
                      child: Row(
                        children: [
                          for (var i = 0; i < segments.length; i++) ...[
                            Icon(Icons.chevron_right_rounded, size: 15, color: c.textTertiary),
                            _Crumb(
                              label: segments[i],
                              current: i == segments.length - 1,
                              onTap: () => _open(segments.take(i + 1).join('/')),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              IconAction(
                icon: Icons.create_new_folder_outlined,
                size: 28,
                iconSize: 16,
                tooltip: '在这里新建文件夹',
                onTap: _pid == null ? null : () => setState(() => _creating = !_creating),
              ),
            ],
          ),
          if (_creating)
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 6, 4, 2),
              child: Row(
                children: [
                  Expanded(
                    child: _TextWell(controller: _newName, hint: '新文件夹名', autofocus: true, onSubmitted: (_) => _create()),
                  ),
                  const SizedBox(width: 6),
                  TextButton(onPressed: _create, child: const Text('创建')),
                ],
              ),
            ),
          const SizedBox(height: 4),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 196),
            child: _loading && _listing == null
                ? const Padding(padding: EdgeInsets.symmetric(vertical: 20), child: Center(child: _Spinner()))
                : ListView(
                    shrinkWrap: true,
                    padding: EdgeInsets.zero,
                    children: [
                      if (_path.isNotEmpty)
                        _DirRow(
                          icon: Icons.subdirectory_arrow_left_rounded,
                          label: '上一级',
                          onTap: () => _open(segments.take(segments.length - 1).join('/')),
                        ),
                      for (final e in dirs) _DirRow(icon: Icons.folder_rounded, label: e.name, onTap: () => _open(e.path)),
                      if (dirs.isEmpty && !_loading)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(10, 8, 10, 6),
                          child: Text('没有子目录', style: TextStyle(fontSize: 12, color: c.textTertiary)),
                        ),
                    ],
                  ),
          ),
          if (_error != null) Padding(padding: const EdgeInsets.fromLTRB(4, 6, 4, 0), child: ErrorNote(_error!)),
          const SizedBox(height: 6),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: Row(
              children: [
                Icon(Icons.subdirectory_arrow_right_rounded, size: 14, color: c.accent),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    _absolute(),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: monoStyle(context, size: 11.5, color: c.text),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _Crumb extends StatelessWidget {
  const _Crumb({required this.label, required this.current, required this.onTap});
  final String label;
  final bool current;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Pressable(
      onTap: current ? null : onTap,
      builder: (context, hi, _) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
        decoration: BoxDecoration(color: hi ? c.hover : Colors.transparent, borderRadius: BorderRadius.circular(6)),
        child: Text(
          label,
          style: monoStyle(context, size: 11.5, color: current ? c.text : c.textSecondary, weight: current ? FontWeight.w600 : null),
        ),
      ),
    );
  }
}

class _DirRow extends StatelessWidget {
  const _DirRow({required this.icon, required this.label, required this.onTap});
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Pressable(
      onTap: onTap,
      pressScale: 0.99,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        height: 30,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        decoration: BoxDecoration(color: hi ? c.hover : Colors.transparent, borderRadius: BorderRadius.circular(8)),
        child: Row(
          children: [
            Icon(icon, size: 16, color: icon == Icons.folder_rounded ? c.accent.withValues(alpha: 0.85) : c.textTertiary),
            const SizedBox(width: 8),
            Expanded(
              child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12.5, color: c.text)),
            ),
            if (icon == Icons.folder_rounded) Icon(Icons.chevron_right_rounded, size: 16, color: c.textTertiary),
          ],
        ),
      ),
    );
  }
}

Future<void> showWorkspaceEditor(BuildContext context, String memberId) => showAdaptiveSheet<void>(
      context,
      maxWidth: 540,
      builder: (_) => _WorkspaceEditor(memberId: memberId),
    );

class _WorkspaceEditor extends StatefulWidget {
  const _WorkspaceEditor({required this.memberId});
  final String memberId;

  @override
  State<_WorkspaceEditor> createState() => _WorkspaceEditorState();
}

class _WorkspaceEditorState extends State<_WorkspaceEditor> {
  MemberWorkspace? _ws;
  String? _pid;
  String _path = '';
  bool _busy = false;
  String? _error;

  AppController get app => AppScope.read(context);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    try {
      final w = await app.refreshWorkspace(widget.memberId);
      if (mounted) setState(() { _ws = w; _pid = w.projectId; _path = w.relativePath; });
    } on Object catch (e) {
      if (mounted) setState(() => _error = describeMemberError(e));
    }
  }

  bool get _changed => _ws != null && (_pid != _ws!.projectId || _path != _ws!.relativePath);

  Future<void> _save({bool? newSession}) async {
    final ws = _ws;
    if (ws == null || !_changed || _busy) return;
    setState(() { _busy = true; _error = null; });
    final name = app.nameOf(widget.memberId);
    try {
      await app.setWorkspace(
        widget.memberId,
        WorkspaceTarget(projectId: _pid, relativePath: _path),
        newSession: newSession ?? ws.bound,
      );
      if (!mounted) return;
      final messenger = ScaffoldMessenger.maybeOf(context);
      Navigator.of(context).maybePop();
      messenger?.showSnackBar(SnackBar(content: Text('$name 的工作目录已更新，下一轮在新目录启动')));
    } on BackendException catch (e) {
      if (!mounted) return;
      if (e.code == 'session_rebind_required' && newSession != true) {
        setState(() => _busy = false);
        final ok = await confirmAction(
          context,
          title: '在新目录开启新会话？',
          body: '$name 在原目录已有原生会话${e.details['sessionId'] == null ? '' : '（${shortId('${e.details['sessionId']}', keep: 14)}）'}。'
              '换目录会在新目录开启新会话，旧会话保留在“历史会话”里，可以追溯但不再续接。',
          action: '开启新会话并切换',
        );
        if (ok && mounted) await _save(newSession: true);
        return;
      }
      if (e.conflict) {
        final fresh = app.workspaceOf(app.roomId ?? '', widget.memberId);
        setState(() => _ws = fresh ?? _ws);
      }
      setState(() { _busy = false; _error = describeMemberError(e); });
    } on Object catch (e) {
      if (mounted) setState(() { _busy = false; _error = describeMemberError(e); });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final ws = _ws;
    final name = app.nameOf(widget.memberId);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SheetHeader(
          title: '$name 的工作目录',
          subtitle: ws?.roomName == null ? null : '「${ws!.roomName}」 · 每张圆桌各自独立',
          leading: MemberAvatar(memberId: widget.memberId, size: 34, ring: false),
        ),
        Flexible(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
            child: ws == null
                ? (_error != null
                    ? ErrorNote(_error!)
                    : const Padding(padding: EdgeInsets.symmetric(vertical: 40), child: Center(child: _Spinner())))
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const _FieldLabel('现在'),
                      WorkspaceSummary(workspace: ws),
                      const SizedBox(height: 16),
                      const _FieldLabel('换到'),
                      DirectoryPicker(
                        initialProjectId: ws.projectId,
                        initialPath: ws.relativePath,
                        onChanged: (pid, path) => setState(() { _pid = pid; _path = path; }),
                      ),
                      if (ws.bound && _changed) ...[
                        const SizedBox(height: 12),
                        ErrorNote(
                          '$name 在当前目录有原生会话。换目录会在新目录开启新会话；'
                          '旧会话保留在“历史会话”里，可以追溯但不再续接。',
                          warning: true,
                          icon: Icons.info_outline_rounded,
                        ),
                      ],
                      if (_error != null) ...[const SizedBox(height: 12), ErrorNote(_error!)],
                    ],
                  ),
          ),
        ),
        _SheetFooter(
          children: [
            TextButton(onPressed: () => Navigator.of(context).maybePop(), child: const Text('取消')),
            const SizedBox(width: 8),
            FilledButton(
              onPressed: _changed && !_busy ? _save : null,
              child: _busy
                  ? _Spinner(color: c.textTertiary)
                  : Text(ws != null && ws.bound && _changed ? '开启新会话并切换' : '保存'),
            ),
          ],
        ),
      ],
    );
  }
}

// ===========================================================================
// 工作目录摘要（成员详情、目录总览、换目录共用）
// ===========================================================================

/// 一个工作目录：路径、来源、与配置是否一致、写锁、可用性。
class WorkspaceSummary extends StatelessWidget {
  const WorkspaceSummary({super.key, required this.workspace, this.dense = false});
  final MemberWorkspace workspace;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final w = workspace;
    final mismatch = w.matchesConfigured == false;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Tooltip(
          message: w.shownCwd,
          child: Text(
            w.shownCwd,
            maxLines: dense ? 1 : 2,
            overflow: TextOverflow.ellipsis,
            style: monoStyle(context, size: dense ? 11.5 : 12, color: w.available ? c.text : c.danger),
          ),
        ),
        const SizedBox(height: 5),
        Wrap(
          spacing: 6,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            WorkspaceStateTag(workspace: w),
            Tag(w.displaySource.label, color: c.textTertiary),
            if (w.readOnly) Tag('只读', color: c.textTertiary, icon: Icons.visibility_outlined),
            if (w.writable)
              (context.dependOnInheritedWidgetOfExactType<AppScope>()?.notifier?.sharedWrites ?? false)
                  ? Tag('可写', color: c.success, icon: Icons.edit_outlined)
                  : Tag('持有写锁', color: c.warning, filled: true, icon: Icons.edit_rounded),
            if (!dense && w.assigned) Tag(w.locationLabel, color: c.textSecondary, mono: true),
          ],
        ),
        if (mismatch && !dense) ...[
          const SizedBox(height: 6),
          Text.rich(
            TextSpan(children: [
              TextSpan(text: '配置为 ', style: TextStyle(color: c.textTertiary)),
              TextSpan(text: w.configuredCwd, style: monoStyle(context, size: 11, color: c.textSecondary)),
              TextSpan(text: '；下一次启动按配置目录运行。', style: TextStyle(color: c.textTertiary)),
            ]),
            style: const TextStyle(fontSize: 11.5, height: 1.5),
          ),
        ],
        if (!w.available && !dense) ...[
          const SizedBox(height: 6),
          Text('目录不可用：项目已移动或子目录不存在，请重新选择。', style: TextStyle(fontSize: 11.5, color: c.danger)),
        ],
      ],
    );
  }
}

/// 与配置是否一致：一致 / 不一致 / 未核对 / 目录不可用。
class WorkspaceStateTag extends StatelessWidget {
  const WorkspaceStateTag({super.key, required this.workspace});
  final MemberWorkspace workspace;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final w = workspace;
    if (!w.available) return Tag('不可用', color: c.danger, filled: true, icon: Icons.error_outline_rounded);
    return switch (w.matchesConfigured) {
      true => Tag(
          w.checkedAt == null ? '与配置一致' : '与配置一致 · ${relativeLabel(w.checkedAt!)}',
          color: c.success,
          icon: Icons.verified_rounded,
        ),
      false => Tag('与配置不一致', color: c.warning, filled: true, icon: Icons.warning_amber_rounded),
      null => Tag(w.readOnly ? '宿主目录' : '未核对', color: c.textTertiary, icon: Icons.help_outline_rounded),
    };
  }
}

// ===========================================================================
// 成员与工作目录总览
// ===========================================================================

Future<void> showWorkspacesOverview(BuildContext context) => showAdaptiveSheet<void>(
      context,
      maxWidth: 760,
      builder: (_) => const _Overview(),
    );

class _Overview extends StatefulWidget {
  const _Overview();

  @override
  State<_Overview> createState() => _OverviewState();
}

class _OverviewState extends State<_Overview> {
  bool _loading = true;
  bool _verifying = false;
  String? _error;
  final _checking = <String>{};

  AppController get app => AppScope.read(context);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    setState(() { _loading = true; _error = null; });
    try {
      await app.loadWorkspaces();
    } on Object catch (e) {
      if (mounted) setState(() => _error = describeMemberError(e));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _verify(String memberId) async {
    setState(() => _checking.add(memberId));
    try {
      await app.verifyWorkspace(memberId);
    } on Object catch (e) {
      if (mounted) setState(() => _error = describeMemberError(e));
    } finally {
      if (mounted) setState(() => _checking.remove(memberId));
    }
  }

  Future<void> _verifyAll() async {
    final rid = app.roomId;
    if (rid == null) return;
    setState(() { _verifying = true; _error = null; });
    try {
      await app.verifyAllWorkspaces(rid);
    } on Object catch (e) {
      if (mounted) setState(() => _error = describeMemberError(e));
    } finally {
      if (mounted) setState(() => _verifying = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final room = app.room;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SheetHeader(
          title: '成员与工作目录',
          subtitle: room == null ? null : '「${room.name}」 · 谁在哪个目录工作',
          actions: [
            IconAction(icon: Icons.refresh_rounded, tooltip: '刷新', onTap: _loading ? null : _load),
          ],
        ),
        Flexible(
          child: ValueListenableBuilder<int>(
            valueListenable: app.workspacesTick,
            builder: (context, _, _) {
              final rid = app.roomId;
              final order = [...?room?.memberIds, scribeId];
              final rows = rid == null
                  ? const <MemberWorkspace>[]
                  : [for (final id in order) ?app.workspaceOf(rid, id)];
              if (_loading && rows.isEmpty) {
                return const Padding(padding: EdgeInsets.symmetric(vertical: 48), child: Center(child: _Spinner()));
              }
              return ListView(
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(14, 2, 14, 8),
                children: [
                  for (final w in rows)
                    _OverviewRow(
                      workspace: w,
                      checking: _checking.contains(w.memberId),
                      onVerify: w.bound ? () => _verify(w.memberId) : null,
                      onEdit: w.memberId == scribeId ? null : () => showWorkspaceEditor(context, w.memberId),
                      onOpen: w.memberId == scribeId ? null : () => showMemberSheet(context, w.memberId),
                    ),
                  if (_error != null) Padding(padding: const EdgeInsets.fromLTRB(6, 8, 6, 0), child: ErrorNote(_error!)),
                ],
              );
            },
          ),
        ),
        _SheetFooter(
          children: [
            TextButton.icon(
              onPressed: _verifying ? null : _verifyAll,
              icon: _verifying ? const _Spinner() : const Icon(Icons.fact_check_outlined, size: 17),
              label: const Text('全部核对'),
            ),
            const Spacer(),
            Text('核对按原生会话 ID 只读读取实际目录', style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
            const SizedBox(width: 12),
            FilledButton.icon(
              onPressed: () => showInviteSheet(context),
              icon: const Icon(Icons.person_add_alt_rounded, size: 17),
              label: const Text('邀请成员'),
            ),
          ],
        ),
      ],
    );
  }
}

class _OverviewRow extends StatelessWidget {
  const _OverviewRow({
    required this.workspace,
    required this.checking,
    this.onVerify,
    this.onEdit,
    this.onOpen,
  });

  final MemberWorkspace workspace;
  final bool checking;
  final VoidCallback? onVerify;
  final VoidCallback? onEdit;
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final w = workspace;
    final scribe = w.memberId == scribeId;
    final compact = MediaQuery.sizeOf(context).width < 720;
    final who = Pressable(
      onTap: onOpen,
      tooltip: onOpen == null ? null : '查看成员详情',
      builder: (context, hi, _) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          MemberAvatar(memberId: w.memberId, size: 30, ring: false),
          const SizedBox(width: 10),
          Flexible(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  scribe ? '轻量书记员' : app.nameOf(w.memberId),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                    color: c.text,
                    decoration: hi ? TextDecoration.underline : null,
                  ),
                ),
                Text(
                  scribe ? '只读 · 圆桌项目根目录' : (w.assigned ? '指定目录' : '圆桌项目根目录'),
                  style: TextStyle(fontSize: 11, color: c.textTertiary),
                ),
              ],
            ),
          ),
        ],
      ),
    );
    final actions = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (onVerify != null)
          checking
              ? const SizedBox(width: 30, height: 30, child: Center(child: _Spinner()))
              : IconAction(icon: Icons.fact_check_outlined, size: 30, iconSize: 16, tooltip: '核对实际目录', onTap: onVerify),
        if (onEdit != null)
          IconAction(icon: Icons.drive_file_move_outline, size: 30, iconSize: 16, tooltip: '更换目录', onTap: onEdit),
      ],
    );
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.fromLTRB(10, 10, 6, 10),
      decoration: BoxDecoration(color: c.card, borderRadius: BorderRadius.circular(14)),
      child: compact
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(children: [Expanded(child: who), actions]),
                const SizedBox(height: 8),
                WorkspaceSummary(workspace: w, dense: true),
              ],
            )
          : Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                SizedBox(width: 170, child: who),
                const SizedBox(width: 10),
                Expanded(child: WorkspaceSummary(workspace: w, dense: true)),
                const SizedBox(width: 6),
                actions,
              ],
            ),
    );
  }
}

// ===========================================================================
// 小组件
// ===========================================================================

/// 弹层标题：标题、副标题、右侧操作与关闭。
class _SheetHeader extends StatelessWidget {
  const _SheetHeader({required this.title, this.subtitle, this.leading, this.actions = const []});
  final String title;
  final String? subtitle;
  final Widget? leading;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 16, 12, 10),
      child: Row(
        children: [
          if (leading != null) ...[leading!, const SizedBox(width: 12)],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: context.textStyles.titleMedium),
                if (subtitle != null)
                  Text(
                    subtitle!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: c.textTertiary, height: 1.4),
                  ),
              ],
            ),
          ),
          ...actions,
          IconAction(icon: Icons.close_rounded, tooltip: '关闭', onTap: () => Navigator.of(context).maybePop()),
        ],
      ),
    );
  }
}

class _SheetFooter extends StatelessWidget {
  const _SheetFooter({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
      decoration: BoxDecoration(border: Border(top: BorderSide(color: c.divider))),
      child: Row(mainAxisAlignment: MainAxisAlignment.end, children: children),
    );
  }
}

class _FieldLabel extends StatelessWidget {
  const _FieldLabel(this.text, {this.trailing});
  final String text;
  final String? trailing;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.only(left: 2, bottom: 6),
      child: Row(
        children: [
          Text(text, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: c.textSecondary)),
          if (trailing != null) ...[
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                trailing!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11.5, color: c.textTertiary),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 浅底容器（表单分组、目录选择器）。
class _Well extends StatelessWidget {
  const _Well({required this.child, this.padding = const EdgeInsets.fromLTRB(10, 4, 4, 4)});
  final Widget child;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: c.isDark ? Colors.white.withValues(alpha: 0.04) : Colors.black.withValues(alpha: 0.035),
        borderRadius: BorderRadius.circular(12),
      ),
      child: child,
    );
  }
}

/// 文本输入：标签 + 浅底输入框，聚焦时出现强调色细环。
class _TextWell extends StatefulWidget {
  const _TextWell({
    required this.controller,
    this.label,
    this.hint,
    this.help,
    this.error,
    this.maxLines = 1,
    this.minLines,
    this.maxLength,
    this.mono = false,
    this.autofocus = false,
    this.trailing,
    this.onSubmitted,
  });

  final TextEditingController controller;
  final String? label;
  final String? hint;
  final String? help;
  final String? error;
  final int maxLines;
  final int? minLines;
  final int? maxLength;
  final bool mono;
  final bool autofocus;
  final Widget? trailing;
  final ValueChanged<String>? onSubmitted;

  @override
  State<_TextWell> createState() => _TextWellState();
}

class _TextWellState extends State<_TextWell> {
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    _focus.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final style = widget.mono ? monoStyle(context, size: 12.5, color: c.text) : TextStyle(fontSize: 13, color: c.text, height: 1.45);
    final error = widget.error;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.label != null) _FieldLabel(widget.label!),
        AnimatedContainer(
          duration: Motion.fast,
          padding: EdgeInsets.fromLTRB(10, 2, widget.trailing == null ? 10 : 4, 2),
          decoration: BoxDecoration(
            color: c.isDark ? Colors.white.withValues(alpha: 0.045) : Colors.black.withValues(alpha: 0.035),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: error != null
                  ? c.danger.withValues(alpha: 0.6)
                  : (_focus.hasFocus ? c.accent.withValues(alpha: 0.7) : Colors.transparent),
              width: 1.2,
            ),
          ),
          child: Row(
            crossAxisAlignment: widget.maxLines > 1 ? CrossAxisAlignment.start : CrossAxisAlignment.center,
            children: [
              Expanded(
                child: TextField(
                  controller: widget.controller,
                  focusNode: _focus,
                  autofocus: widget.autofocus,
                  maxLines: widget.maxLines,
                  minLines: widget.minLines,
                  maxLength: widget.maxLength,
                  onSubmitted: widget.onSubmitted,
                  style: style,
                  cursorColor: c.accent,
                  decoration: InputDecoration(
                    isDense: true,
                    border: InputBorder.none,
                    counterText: '',
                    contentPadding: const EdgeInsets.symmetric(vertical: 8),
                    hintText: widget.hint,
                    hintStyle: style.copyWith(color: c.textTertiary),
                  ),
                ),
              ),
              ?widget.trailing,
            ],
          ),
        ),
        if (error != null || widget.help != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 4, 4, 0),
            child: Text(
              error ?? widget.help!,
              style: TextStyle(fontSize: 11.5, height: 1.4, color: error != null ? c.danger : c.textTertiary),
            ),
          ),
      ],
    );
  }
}

/// 错误或提醒：浅色底 + 图标。
class ErrorNote extends StatelessWidget {
  const ErrorNote(this.text, {super.key, this.warning = false, this.icon});
  final String text;
  final bool warning;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final tone = warning ? c.warning : c.danger;
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      decoration: BoxDecoration(color: tone.withValues(alpha: 0.1), borderRadius: BorderRadius.circular(10)),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(icon ?? (warning ? Icons.warning_amber_rounded : Icons.error_outline_rounded), size: 15, color: tone),
          ),
          const SizedBox(width: 8),
          Expanded(child: Text(text, style: TextStyle(fontSize: 12, height: 1.5, color: c.text))),
        ],
      ),
    );
  }
}

/// 按指定外观画头像（预览档案颜色时用，不读成员状态）。
class StyleAvatar extends StatelessWidget {
  const StyleAvatar({super.key, required this.style, this.size = 36});
  final MemberStyle style;
  final double size;

  @override
  Widget build(BuildContext context) {
    return AnimatedContainer(
      duration: Motion.medium,
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: style.gradient),
        boxShadow: [BoxShadow(color: style.solid.withValues(alpha: 0.22), blurRadius: size * 0.3)],
      ),
      child: Text(
        style.glyph,
        style: TextStyle(
          color: Colors.white,
          fontSize: size * 0.44,
          fontWeight: FontWeight.w600,
          height: 1,
          shadows: [Shadow(color: Colors.black.withValues(alpha: 0.25), blurRadius: 4)],
        ),
      ),
    );
  }
}

class _Spinner extends StatelessWidget {
  const _Spinner({this.color});
  final Color? color;

  @override
  Widget build(BuildContext context) => SizedBox(
        width: 15,
        height: 15,
        child: CircularProgressIndicator(strokeWidth: 1.8, color: color ?? context.colors.textTertiary),
      );
}

/// 确认框：危险操作用红色按钮。
Future<bool> confirmAction(
  BuildContext context, {
  required String title,
  required String body,
  required String action,
  bool danger = false,
}) async {
  final c = context.colors;
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title, style: ctx.textStyles.titleMedium),
      content: SizedBox(width: 380, child: Text(body, style: TextStyle(fontSize: 13, height: 1.6, color: c.textSecondary))),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
        FilledButton(
          style: danger ? FilledButton.styleFrom(backgroundColor: c.danger, foregroundColor: Colors.white) : null,
          onPressed: () => Navigator.pop(ctx, true),
          child: Text(action),
        ),
      ],
    ),
  );
  return ok ?? false;
}

// ===========================================================================
// 运行设置：模型、思考强度、权限、审批策略 / Agy 模式
// ===========================================================================

const accessLabels = {
  'inherit': '跟随写锁',
  'read-only': '只读',
  'workspace-write': '可写工作区',
  'danger-full-access': '完全访问',
};
const approvalLabels = {'untrusted': '不信任时询问', 'on-request': '按需询问', 'never': '从不询问'};
const reviewerLabels = {'user': '我来审批', 'auto_review': '自动审阅'};
const agyModeLabels = {
  'default': '默认',
  'accept-edits': '自动批准编辑',
  'auto': '自动模式',
  'plan': '只规划',
};
const agyModeDescriptions = {
  'default': '写入文件与执行命令前逐项询问确认',
  'accept-edits': '文件编辑自动批准，执行终端命令前仍询问',
  'auto': '常规安全操作自动放行，高风险操作询问确认',
  'plan': '仅分析与制定方案，不直接修改文件或执行写操作',
};

String accessLabel(String mode, {bool sharedWrites = false}) {
  if (mode == 'inherit' && sharedWrites) return '默认（可写工作区）';
  return accessLabels[mode] ?? mode;
}

/// 运行设置的一行摘要：“gemini-4-carbon · 思考 medium · 可写工作区 · 模式 自动模式 · Turbo 极速”。
String agentSettingsLine(AgentSettings s, {bool sharedWrites = false}) => [
      s.model,
      if (s.reasoningEffort != null) '思考 ${s.reasoningEffort}',
      accessLabel(s.accessMode, sharedWrites: sharedWrites),
      if (s.vendor == Vendor.openai && s.approvalPolicy != null) approvalLabels[s.approvalPolicy] ?? s.approvalPolicy!,
      if (s.vendor == Vendor.google && s.agyMode != null) '模式 ${agyModeLabels[s.agyMode] ?? s.agyMode}',
      if (s.vendor == Vendor.google && (s.effectiveAgyTurbo || s.agyTurbo)) 'Turbo 极速',
      if (s.vendor == Vendor.google && s.agentName != null && s.agentName!.isNotEmpty) 'Agent ${s.agentName}',
    ].join(' · ');

Future<void> showAgentSettingsSheet(BuildContext context, String memberId) => showAdaptiveSheet<void>(
      context,
      maxWidth: 580,
      builder: (_) => _AgentSettingsEditor(memberId: memberId),
    );

class _AgentSettingsEditor extends StatefulWidget {
  const _AgentSettingsEditor({required this.memberId});
  final String memberId;

  @override
  State<_AgentSettingsEditor> createState() => _AgentSettingsEditorState();
}

class _AgentSettingsEditorState extends State<_AgentSettingsEditor> {
  AgentSettings? _base;
  ModelCatalog? _catalog;
  AgentOptions? _options;
  bool _loadingOptions = false;
  bool _refreshing = false;
  bool _busy = false;
  String? _error;

  String? _model;
  String? _effort;
  String _access = 'inherit';
  String? _approval;
  String? _reviewer;
  String? _agyMode;
  bool _agyTurbo = false;
  String _planGate = 'off';
  String _isolation = 'shared';
  final _agentNameCtrl = TextEditingController();

  AppController get app => AppScope.read(context);

  @override
  void initState() {
    super.initState();
    _agentNameCtrl.addListener(_onFieldChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  void _onFieldChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _agentNameCtrl.removeListener(_onFieldChanged);
    _agentNameCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final s = await app.loadAgentSettings(widget.memberId);
      if (!mounted) return;
      setState(() {
        _base = s;
        _model = s.model;
        _effort = s.reasoningEffort;
        _access = s.accessMode;
        _approval = s.approvalPolicy;
        _reviewer = s.approvalsReviewer;
        _agyMode = s.agyMode;
        _agyTurbo = s.agyTurbo;
        _planGate = s.planGate;
        _isolation = s.isolation;
        _agentNameCtrl.text = s.agentName ?? '';
      });
      await Future.wait([_loadCatalog(), _loadOptions(s.model)]);
    } on Object catch (e) {
      if (mounted) setState(() => _error = describeMemberError(e));
    }
  }

  Future<void> _loadCatalog({bool refresh = false}) async {
    final s = _base;
    if (s == null) return;
    setState(() => _refreshing = refresh);
    try {
      final cat = await app.modelCatalog(s.vendor, refresh: refresh);
      if (mounted) setState(() => _catalog = cat);
    } on Object catch (e) {
      if (mounted) setState(() => _error = describeMemberError(e));
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  Future<void> _loadOptions(String model, {bool refresh = false}) async {
    final s = _base;
    if (s == null) return;
    setState(() => _loadingOptions = true);
    try {
      final o = await app.agentOptions(s.vendor, model, refresh: refresh);
      if (!mounted || model != _model) return;
      setState(() {
        _options = o;
        // 换模型后不再支持的选项回到默认。
        if (_effort != null && !o.reasoningEfforts.contains(_effort)) _effort = null;
        if (_approval != null && o.approvalPolicies.isNotEmpty && !o.approvalPolicies.contains(_approval)) _approval = null;
        if (_agyMode != null && o.agyModes.isNotEmpty && !o.agyModes.contains(_agyMode)) _agyMode = null;
      });
    } on Object catch (e) {
      if (mounted) setState(() => _error = describeMemberError(e));
    } finally {
      if (mounted) setState(() => _loadingOptions = false);
    }
  }

  Json get _patch {
    final s = _base;
    if (s == null) return const {};
    final nextAgentName = _agentNameCtrl.text.trim();
    final baseAgentName = (s.agentName ?? '').trim();
    return {
      if (_model != s.model) 'model': _model,
      if (_effort != s.reasoningEffort) 'reasoningEffort': _effort,
      if (_access != s.accessMode) 'accessMode': _access,
      if (s.vendor == Vendor.openai && _approval != s.approvalPolicy) 'approvalPolicy': _approval,
      if (s.vendor == Vendor.openai && _reviewer != s.approvalsReviewer) 'approvalsReviewer': _reviewer,
      if (s.vendor == Vendor.google && _agyMode != s.agyMode) 'agyMode': _agyMode,
      if (s.vendor == Vendor.google && _agyTurbo != s.agyTurbo) 'agyTurbo': _agyTurbo,
      if (s.vendor == Vendor.google && nextAgentName != baseAgentName)
        'agentName': nextAgentName.isEmpty ? null : nextAgentName,
      if (_planGate != s.planGate) 'planGate': _planGate,
      if (_isolation != s.isolation) 'isolation': _isolation,
    };
  }

  Future<void> _apply() async {
    final patch = _patch;
    if (patch.isEmpty || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final name = app.nameOf(widget.memberId);
    try {
      await app.updateAgentSettings(widget.memberId, patch);
      if (!mounted) return;
      final messenger = ScaffoldMessenger.maybeOf(context);
      Navigator.of(context).maybePop();
      messenger?.showSnackBar(SnackBar(content: Text('$name 的运行设置已应用，下一轮按新设置运行')));
    } on BackendException catch (e) {
      if (!mounted) return;
      if (e.conflict) {
        final fresh = app.agentSettingsOf(app.roomId ?? '', widget.memberId);
        if (fresh != null) setState(() => _base = fresh);
      }
      final message = switch (e.code) {
        'unsupported_setting' => '当前模型不支持这个选项${e.details['field'] == null ? '' : '（${e.details['field']}）'}。',
        'unsupported_model' => '这个模型不在运行时目录里，刷新目录后再选。',
        'invalid_agent_name' => 'Antigravity Agent 名称格式不正确（仅允许字母、数字及 _ . -）。',
        _ => describeMemberError(e),
      };
      setState(() {
        _busy = false;
        _error = message;
      });
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = describeMemberError(e);
        });
      }
    }
  }

  String _agyModeHint(AgentOptions o, String? mode) {
    final key = mode ?? o.defaultAgyMode ?? 'default';
    final detail = o.modeDetailOf(key);
    final local = agyModeDescriptions[key];
    if (local != null) return local;
    if (detail?.description != null && detail!.description!.isNotEmpty) return detail.description!;
    return '使用运行时默认权限模式';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = _base;
    final o = _options;
    final name = app.nameOf(widget.memberId);
    final isScribe = widget.memberId == scribeId;
    final isReadOnly = isScribe || _access == 'read-only';
    final models = {
      ...?_catalog?.models,
      if (s != null) s.model,
    }.toList();
    final appliedSummary = s?.applied == null
        ? null
        : [
            if (s!.applied!['model'] != null) '${s.applied!['model']}',
            if (s.applied!['reasoningEffort'] != null) '思考 ${s.applied!['reasoningEffort']}',
            if (s.applied!['agyMode'] != null) '模式 ${agyModeLabels[s.applied!['agyMode']] ?? s.applied!['agyMode']}',
            if (s.applied!['agyTurbo'] == true) 'Turbo 开启',
          ].join(' · ');

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SheetHeader(
          title: '$name 的运行设置',
          subtitle: s == null ? null : '「${app.room?.name ?? ''}」 · ${s.vendor.runtime} · 第 ${s.revision} 版',
          leading: MemberAvatar(memberId: widget.memberId, size: 34, ring: false),
        ),
        Flexible(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
            child: s == null
                ? (_error != null
                    ? ErrorNote(_error!)
                    : const Padding(padding: EdgeInsets.symmetric(vertical: 40), child: Center(child: _Spinner())))
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (appliedSummary != null && appliedSummary.isNotEmpty) ...[
                        Container(
                          margin: const EdgeInsets.only(bottom: 12),
                          padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
                          decoration: BoxDecoration(
                            color: c.success.withValues(alpha: c.isDark ? 0.12 : 0.08),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: c.success.withValues(alpha: 0.28)),
                          ),
                          child: Row(
                            children: [
                              Icon(Icons.check_circle_outline_rounded, size: 15, color: c.success),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  '运行中实例已应用：$appliedSummary',
                                  style: monoStyle(context, size: 11.5, color: c.text),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                      _FieldLabel('模型', trailing: _catalog == null ? null : (_catalog!.native ? '运行时目录' : '只列出已配置的型号')),
                      _Well(
                        padding: const EdgeInsets.fromLTRB(4, 4, 4, 4),
                        child: Column(
                          children: [
                            for (final m in models)
                              _OptionRow(
                                label: _catalog?.displayNameOf(m) ?? (m == o?.model ? o?.modelName : null) ?? m,
                                subtitle: (_catalog?.displayNameOf(m) != null || (m == o?.model && o?.modelName != null && o?.modelName != m))
                                    ? m
                                    : null,
                                mono: _catalog?.displayNameOf(m) == null && !(m == o?.model && o?.modelName != null && o?.modelName != m),
                                selected: _model == m,
                                note: m == s.model ? '当前' : null,
                                onTap: () {
                                  setState(() => _model = m);
                                  _loadOptions(m);
                                },
                              ),
                            Align(
                              alignment: Alignment.centerLeft,
                              child: TextButton.icon(
                                onPressed: _refreshing
                                    ? null
                                    : () async {
                                        await _loadCatalog(refresh: true);
                                        if (_model != null) await _loadOptions(_model!, refresh: true);
                                      },
                                icon: _refreshing ? const _Spinner() : const Icon(Icons.refresh_rounded, size: 16),
                                label: const Text('向运行时刷新模型与能力'),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 14),
                      if (_loadingOptions && o == null)
                        const Padding(padding: EdgeInsets.all(12), child: Center(child: _Spinner()))
                      else if (o != null) ...[
                        if (o.reasoningEfforts.isNotEmpty) ...[
                          _FieldLabel('思考强度', trailing: o.defaultReasoningEffort == null ? null : '默认 ${o.defaultReasoningEffort}'),
                          _Choices(
                            values: [null, ...o.reasoningEfforts],
                            selected: _effort,
                            label: (v) => v ?? '默认',
                            onChanged: (v) => setState(() => _effort = v),
                          ),
                          const SizedBox(height: 14),
                        ],
                        _FieldLabel(
                          '权限',
                          trailing: app.sharedWrites
                              ? '实际生效：${accessLabel(s.effective['accessMode'] as String? ?? 'workspace-write', sharedWrites: true)}'
                              : (s.writeLockHeld ? '持有写锁' : '未持有写锁时按只读运行'),
                        ),
                        _Choices(
                          values: o.accessModes,
                          selected: _access,
                          label: (v) => accessLabel(v!, sharedWrites: app.sharedWrites),
                          onChanged: (v) => setState(() {
                            _access = v ?? 'inherit';
                            if (_access == 'read-only') _agyTurbo = false;
                          }),
                        ),
                        if (_access == 'danger-full-access') ...[
                          const SizedBox(height: 8),
                          const ErrorNote('完全访问不受工作区限制，可以读写项目以外的文件并联网，只在确实需要时开启。', warning: true),
                        ],
                        const SizedBox(height: 14),
                        if (!isScribe && (app.capabilities.plansGate || app.isDemo)) ...[
                          const _FieldLabel('计划先审（Plan Gate）', trailing: '写前只读先出方案'),
                          _Choices(
                            values: const ['off', 'onWrite', 'always'],
                            selected: _planGate,
                            label: (v) => switch (v) {
                              'onWrite' => '写操作前先审',
                              'always' => '每轮先审',
                              _ => '关闭',
                            },
                            onChanged: (v) => setState(() => _planGate = v ?? 'off'),
                          ),
                          const SizedBox(height: 14),
                        ],
                        if (!isScribe && (app.capabilities.workspacesWorktree || app.isDemo)) ...[
                          const _FieldLabel('工作目录隔离', trailing: 'Git Worktree'),
                          _Choices(
                            values: const ['shared', 'worktree'],
                            selected: _isolation,
                            label: (v) => v == 'worktree' ? '独立 Worktree 分支' : '共享主工作区',
                            onChanged: (v) => setState(() => _isolation = v ?? 'shared'),
                          ),
                          if (_isolation == 'worktree') ...[
                            const SizedBox(height: 6),
                            Text(
                              '开启后该席位将在独立 Git 分支与隔离目录中修改文件，完成后可在成员详情页预检并合并回主工作区。',
                              style: TextStyle(fontSize: 11, color: c.textTertiary, height: 1.4),
                            ),
                          ],
                          const SizedBox(height: 14),
                        ],
                        if (s.vendor == Vendor.openai && o.approvalPolicies.isNotEmpty) ...[
                          const _FieldLabel('命令审批'),
                          _Choices(
                            values: [null, ...o.approvalPolicies],
                            selected: _approval,
                            label: (v) => v == null ? '默认' : approvalLabels[v] ?? v,
                            onChanged: (v) => setState(() => _approval = v),
                          ),
                          if (o.approvalsReviewers.isNotEmpty) ...[
                            const SizedBox(height: 10),
                            _Choices(
                              values: [null, ...o.approvalsReviewers],
                              selected: _reviewer,
                              label: (v) => v == null ? '审批人：默认' : reviewerLabels[v] ?? v,
                              onChanged: (v) => setState(() => _reviewer = v),
                            ),
                          ],
                          const SizedBox(height: 14),
                        ],
                        if (s.vendor == Vendor.google) ...[
                          if (o.agyModes.isNotEmpty) ...[
                            _FieldLabel(
                              'Agy 执行模式',
                              trailing: o.defaultAgyMode == null
                                  ? null
                                  : '运行时默认 ${agyModeLabels[o.defaultAgyMode] ?? o.defaultAgyMode}',
                            ),
                            _Choices(
                              values: [null, ...o.agyModes],
                              selected: _agyMode,
                              label: (v) => v == null
                                  ? '跟随默认'
                                  : (agyModeLabels[v] ?? o.modeDetailOf(v)?.name ?? v),
                              onChanged: (v) => setState(() => _agyMode = v),
                            ),
                            Padding(
                              padding: const EdgeInsets.fromLTRB(2, 6, 2, 0),
                              child: Text(
                                _agyModeHint(o, _agyMode),
                                style: TextStyle(fontSize: 11.5, color: c.textTertiary, height: 1.4),
                              ),
                            ),
                            const SizedBox(height: 14),
                          ],
                          if (o.supportsTurbo || app.capabilities.agyTurbo) ...[
                            const _FieldLabel('Turbo 极速模式', trailing: '--dangerously-skip-permissions'),
                            AnimatedContainer(
                              duration: Motion.fast,
                              padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
                              decoration: BoxDecoration(
                                color: _agyTurbo && !isReadOnly
                                    ? c.warning.withValues(alpha: c.isDark ? 0.14 : 0.09)
                                    : c.card,
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(
                                  color: _agyTurbo && !isReadOnly
                                      ? c.warning.withValues(alpha: 0.45)
                                      : c.paneBorder,
                                ),
                              ),
                              child: Row(
                                children: [
                                  Container(
                                    width: 30,
                                    height: 30,
                                    decoration: BoxDecoration(
                                      color: (_agyTurbo && !isReadOnly ? c.warning : c.accent).withValues(alpha: 0.15),
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                    child: Icon(
                                      Icons.bolt_rounded,
                                      size: 17,
                                      color: _agyTurbo && !isReadOnly ? c.warning : c.accent,
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Row(
                                          children: [
                                            Text(
                                              '自动放行全部工具与命令权限',
                                              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.text),
                                            ),
                                            if (_agyTurbo && !isReadOnly) ...[
                                              const SizedBox(width: 6),
                                              Tag('已启用', color: c.warning),
                                            ],
                                          ],
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          isScribe
                                              ? '轻量书记员保持只读，不支持开启 Turbo'
                                              : isReadOnly
                                                  ? '当前为只读权限，切换到可写工作区后可启用 Turbo'
                                                  : '启动 Agy 时启用 --dangerously-skip-permissions，减少中途弹窗打断',
                                          style: TextStyle(fontSize: 11, color: c.textTertiary, height: 1.35),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Switch(
                                    value: _agyTurbo && !isReadOnly,
                                    onChanged: isReadOnly ? null : (v) => setState(() => _agyTurbo = v),
                                  ),
                                ],
                              ),
                            ),
                            if (_agyTurbo && !isReadOnly) ...[
                              const SizedBox(height: 8),
                              const ErrorNote(
                                'Turbo 模式会自动批准该成员发起的所有文件修改与终端命令请求，请在可信项目目录中开启。',
                                warning: true,
                              ),
                            ],
                            const SizedBox(height: 14),
                          ],
                          if (o.supportsAgentName) ...[
                            const _FieldLabel('指定 Antigravity Agent（可选）', trailing: '--agent'),
                            _TextWell(
                              controller: _agentNameCtrl,
                              hint: '留空使用默认 Agy Agent，例如 code-reviewer',
                              mono: true,
                            ),
                            const SizedBox(height: 14),
                          ],
                          if (o.extraConfigOptions.isNotEmpty) ...[
                            const _FieldLabel('运行时附加能力'),
                            _Well(
                              padding: const EdgeInsets.all(10),
                              child: Wrap(
                                spacing: 6,
                                runSpacing: 6,
                                children: [
                                  for (final ex in o.extraConfigOptions)
                                    Tag(
                                      '${ex.name}: ${ex.currentValue ?? '默认'}',
                                      color: c.textSecondary,
                                    ),
                                ],
                              ),
                            ),
                            const SizedBox(height: 14),
                          ],
                        ],
                      ],
                      if (!app.sharedWrites && s.restrictedByWriteLock)
                        const Padding(
                          padding: EdgeInsets.only(bottom: 10),
                          child: ErrorNote('要求可写，但成员没有持有项目写锁：实际按只读运行。需要写入时先在会议桌申请写锁。', warning: true),
                        ),
                      Text(
                        '应用后，宿主会重启这位成员的实例并保留原生会话，下一轮按新设置运行；换模型后需要一轮完整作答来验证。',
                        style: TextStyle(fontSize: 11.5, height: 1.5, color: c.textTertiary),
                      ),
                      if (_error != null) ...[const SizedBox(height: 10), ErrorNote(_error!)],
                    ],
                  ),
          ),
        ),
        _SheetFooter(
          children: [
            TextButton(onPressed: () => Navigator.of(context).maybePop(), child: const Text('取消')),
            const SizedBox(width: 8),
            FilledButton(
              onPressed: s != null && _patch.isNotEmpty && !_busy && !_loadingOptions ? _apply : null,
              child: _busy ? _Spinner(color: c.textTertiary) : const Text('应用'),
            ),
          ],
        ),
      ],
    );
  }
}

class _OptionRow extends StatelessWidget {
  const _OptionRow({
    required this.label,
    required this.selected,
    required this.onTap,
    this.subtitle,
    this.note,
    this.mono = false,
  });
  final String label;
  final String? subtitle;
  final bool selected;
  final VoidCallback onTap;
  final String? note;
  final bool mono;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Pressable(
      onTap: onTap,
      pressScale: 0.995,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        constraints: BoxConstraints(minHeight: subtitle == null ? 34 : 42),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: selected ? c.accent.withValues(alpha: c.isDark ? 0.14 : 0.09) : (hi ? c.hover : Colors.transparent),
          borderRadius: BorderRadius.circular(9),
        ),
        child: Row(
          children: [
            Icon(
              selected ? Icons.radio_button_checked_rounded : Icons.radio_button_unchecked_rounded,
              size: 16,
              color: selected ? c.accent : c.textTertiary,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: mono
                        ? monoStyle(context, size: 12.5, color: c.text)
                        : TextStyle(fontSize: 13, fontWeight: selected ? FontWeight.w600 : FontWeight.w500, color: c.text),
                  ),
                  if (subtitle != null)
                    Text(
                      subtitle!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: monoStyle(context, size: 10.5, color: c.textTertiary),
                    ),
                ],
              ),
            ),
            if (note != null) Tag(note!, color: c.textTertiary),
          ],
        ),
      ),
    );
  }
}

/// 一组互斥选项（可包含 null 表示“默认”）。
class _Choices extends StatelessWidget {
  const _Choices({required this.values, required this.selected, required this.label, required this.onChanged});
  final List<String?> values;
  final String? selected;
  final String Function(String? v) label;
  final ValueChanged<String?> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        for (final v in values)
          Pressable(
            onTap: () => onChanged(v),
            pressScale: 0.95,
            builder: (context, hi, _) {
              final on = v == selected;
              return AnimatedContainer(
                duration: Motion.fast,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  color: on
                      ? c.accent
                      : (hi ? c.hover : (c.isDark ? Colors.white.withValues(alpha: 0.05) : Colors.black.withValues(alpha: 0.04))),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Text(
                  label(v),
                  style: TextStyle(fontSize: 12.5, fontWeight: on ? FontWeight.w600 : FontWeight.w400, color: on ? Colors.white : c.text),
                ),
              );
            },
          ),
      ],
    );
  }
}
