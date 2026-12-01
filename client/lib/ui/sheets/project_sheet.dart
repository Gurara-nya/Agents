import 'dart:io' show Platform;

import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/backend.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../widgets/common.dart';
import '../widgets/segmented_pill.dart';
import 'host_folder_picker.dart';
import 'sheet.dart';

enum ProjectSheetTab {
  open('打开项目'),
  create('新建项目');

  const ProjectSheetTab(this.label);
  final String label;
}

/// 打开已有项目 / 新建并初始化 Git 项目的统一自适应毛玻璃弹层。
Future<Project?> showProjectSheet(
  BuildContext context, {
  ProjectSheetTab initialTab = ProjectSheetTab.open,
}) =>
    showAdaptiveSheet<Project>(
      context,
      maxWidth: 620,
      builder: (_) => _ProjectSheetBody(initialTab: initialTab),
    );

class _ProjectSheetBody extends StatefulWidget {
  const _ProjectSheetBody({required this.initialTab});
  final ProjectSheetTab initialTab;

  @override
  State<_ProjectSheetBody> createState() => _ProjectSheetBodyState();
}

class _ProjectSheetBodyState extends State<_ProjectSheetBody> {
  late ProjectSheetTab _tab = widget.initialTab;
  final _openPathCtrl = TextEditingController();
  final _openNameCtrl = TextEditingController();

  final _createNameCtrl = TextEditingController();
  final _createParentCtrl = TextEditingController();
  final _createFullPathCtrl = TextEditingController();
  final _branchCtrl = TextEditingController();

  bool _customFullPath = false;
  bool _allowNonEmpty = false;
  bool _busy = false;
  bool _picking = false;
  String? _error;
  bool _initializedDefaults = false;

  static final _badWinChars = RegExp(r'[<>:"/\\|?*]');

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_initializedDefaults) {
      _initializedDefaults = true;
      final app = AppScope.read(context);
      final home = app.capabilities.projectsHome;
      if (home != null && home.isNotEmpty) {
        _createParentCtrl.text = home;
      }
      _branchCtrl.text = app.capabilities.defaultBranch;
    }
  }

  @override
  void dispose() {
    _openPathCtrl.dispose();
    _openNameCtrl.dispose();
    _createNameCtrl.dispose();
    _createParentCtrl.dispose();
    _createFullPathCtrl.dispose();
    _branchCtrl.dispose();
    super.dispose();
  }

  String _joinPath(String parent, String name) {
    final p = parent.trim().replaceAll(RegExp(r'[\\/]+$'), '');
    final n = name.trim();
    if (p.isEmpty) return n;
    if (n.isEmpty) return p;
    final sep = p.contains('\\') || Platform.isWindows ? '\\' : '/';
    return '$p$sep$n';
  }

  String get _resolvedCreatePath {
    if (_customFullPath) return _createFullPathCtrl.text.trim();
    final name = _createNameCtrl.text.trim();
    final parent = _createParentCtrl.text.trim();
    if (parent.isEmpty) return name;
    return _joinPath(parent, name);
  }

  String? get _createNameError {
    final name = _createNameCtrl.text.trim();
    if (name.isEmpty) return null;
    if (name == '.' || name == '..' || _badWinChars.hasMatch(name)) {
      return '项目名称不能包含路径分隔符或特殊字符（<>:"/\\|?*）';
    }
    return null;
  }

  Future<void> _pickFolder(TextEditingController target) async {
    if (_picking || _busy) return;
    setState(() {
      _picking = true;
      _error = null;
    });
    try {
      // 手机、远程电脑浏览的是主机的磁盘；本机直连的 Windows 客户端用系统目录选择器。
      final typed = target.text.trim();
      final picked = await pickHostFolder(
        context,
        initialPath: typed.isEmpty ? null : typed,
        title: identical(target, _openPathCtrl) ? '选择要打开的项目目录' : '选择新项目放在哪里',
      );
      if (picked != null && picked.trim().isNotEmpty && mounted) {
        setState(() => target.text = picked.trim());
      }
    } on BackendException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } on Object catch (e) {
      if (mounted) setState(() => _error = '无法选择目录：$e');
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  Future<void> _submitOpen() async {
    if (_busy) return;
    final app = AppScope.read(context);
    final path = _openPathCtrl.text.trim();
    if (path.isEmpty) {
      setState(() => _error = '请先选择或输入项目目录路径');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final project = await app.openProject(
        path,
        name: _openNameCtrl.text.trim().isEmpty ? null : _openNameCtrl.text.trim(),
      );
      if (!mounted) return;
      Navigator.of(context).pop(project);
    } on BackendException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } on Object catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _submitCreate() async {
    if (_busy) return;
    final app = AppScope.read(context);
    final name = _createNameCtrl.text.trim();
    final fullPath = _resolvedCreatePath;
    if (_createNameError != null) {
      setState(() => _error = _createNameError);
      return;
    }
    if (!_customFullPath && name.isEmpty) {
      setState(() => _error = '请填写新项目名称');
      return;
    }
    if (_customFullPath && fullPath.isEmpty) {
      setState(() => _error = '请填写完整的项目目标目录路径');
      return;
    }
    final defaultHome = (app.capabilities.projectsHome ?? '').trim().replaceAll(RegExp(r'[\\/]+$'), '');
    final parentTrim = _createParentCtrl.text.trim().replaceAll(RegExp(r'[\\/]+$'), '');
    final useDefaultParent = !_customFullPath && (parentTrim.isEmpty || parentTrim.toLowerCase() == defaultHome.toLowerCase());
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final res = await app.initProject(
        name: name.isEmpty ? null : name,
        path: useDefaultParent ? null : fullPath,
        initialBranch: _branchCtrl.text.trim().isEmpty ? 'main' : _branchCtrl.text.trim(),
        allowNonEmpty: _allowNonEmpty,
      );
      if (!mounted) return;
      Navigator.of(context).pop(res.project);
    } on BackendException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } on Object catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final isCreate = _tab == ProjectSheetTab.create;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 14, 12),
          child: Row(
            children: [
              AnimatedContainer(
                duration: Motion.medium,
                curve: Motion.emphasized,
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(11),
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: isCreate
                        ? [c.success, Color.lerp(c.success, c.accent, 0.55)!]
                        : [c.accent, Color.lerp(c.accent, const Color(0xFF5E5CE6), 0.55)!],
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: (isCreate ? c.success : c.accent).withValues(alpha: 0.32),
                      blurRadius: 12,
                      offset: const Offset(0, 3),
                    ),
                  ],
                ),
                child: AnimatedSwitcher(
                  duration: Motion.fast,
                  transitionBuilder: (child, anim) => ScaleTransition(scale: anim, child: FadeTransition(opacity: anim, child: child)),
                  child: Icon(
                    isCreate ? Icons.create_new_folder_rounded : Icons.folder_open_rounded,
                    key: ValueKey(_tab),
                    size: 19,
                    color: Colors.white,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(isCreate ? '新建项目' : '打开项目', style: context.textStyles.titleLarge),
                    const SizedBox(height: 1),
                    Text(
                      app.isDemo
                          ? '演示模式 · 完整体验项目切换与新建流程'
                          : '主机：${app.host?.name ?? '本机'} · 共享 Git 工作副本',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                    ),
                  ],
                ),
              ),
              IconAction(icon: Icons.close_rounded, tooltip: '关闭', onTap: () => Navigator.of(context).maybePop()),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: SegmentedPill<ProjectSheetTab>(
            values: ProjectSheetTab.values,
            selected: _tab,
            label: (t) => t.label,
            onChanged: (t) => setState(() {
              _tab = t;
              _error = null;
            }),
            height: 36,
          ),
        ),
        const SizedBox(height: 12),
        Divider(height: 1, color: c.divider),
        Flexible(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 14, 20, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                AnimatedSize(
                  duration: Motion.medium,
                  curve: Motion.emphasized,
                  alignment: Alignment.topCenter,
                  child: _error == null
                      ? const SizedBox.shrink()
                      : Padding(
                          padding: const EdgeInsets.only(bottom: 12),
                          child: _ErrorBanner(message: _error!),
                        ),
                ),
                AnimatedSize(
                  duration: Motion.medium,
                  curve: Motion.emphasized,
                  alignment: Alignment.topCenter,
                  child: AnimatedSwitcher(
                    duration: Motion.medium,
                    switchInCurve: Motion.emphasizedDecel,
                    switchOutCurve: Curves.easeIn,
                    transitionBuilder: (child, anim) {
                      final offset = Tween<Offset>(
                        begin: Offset(isCreate ? 0.04 : -0.04, 0),
                        end: Offset.zero,
                      ).animate(anim);
                      return FadeTransition(
                        opacity: anim,
                        child: SlideTransition(position: offset, child: child),
                      );
                    },
                    child: KeyedSubtree(
                      key: ValueKey(_tab),
                      child: isCreate ? _buildCreateTab(context, app) : _buildOpenTab(context, app),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        Divider(height: 1, color: c.divider),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 14),
          child: Row(
            children: [
              if (isCreate && !app.capabilities.projectInit && !app.isDemo)
                Expanded(
                  child: Text(
                    '当前主机未声明 project.init，提交时将尝试兼容调用',
                    style: TextStyle(fontSize: 11.5, color: c.warning),
                  ),
                )
              else
                const Spacer(),
              _SheetSecondaryButton(
                label: '取消',
                onTap: _busy ? null : () => Navigator.of(context).maybePop(),
              ),
              const SizedBox(width: 10),
              _SheetPrimaryButton(
                label: isCreate ? '创建并进入项目' : '打开项目',
                icon: isCreate ? Icons.rocket_launch_rounded : Icons.folder_open_rounded,
                busy: _busy,
                accent: isCreate ? c.success : c.accent,
                onTap: _busy ? null : (isCreate ? _submitCreate : _submitOpen),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildOpenTab(BuildContext context, AppController app) {
    final c = context.colors;
    final typed = _openPathCtrl.text.trim();
    final typedNorm = typed.replaceAll('\\', '/').toLowerCase();
    final matched = typed.isEmpty
        ? null
        : app.projects.where((p) => p.path.replaceAll('\\', '/').toLowerCase() == typedNorm).firstOrNull;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        const SectionLabel('打开主机目录'),
        const SizedBox(height: 6),
        _GlassSectionCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: _StyledField(
                      controller: _openPathCtrl,
                      hint: r'例如：D:\Projects\my-repo 或点击右侧选择目录',
                      mono: true,
                      autofocus: widget.initialTab == ProjectSheetTab.open,
                      onChanged: (_) => setState(() => _error = null),
                      onSubmitted: (_) => _submitOpen(),
                    ),
                  ),
                  const SizedBox(width: 8),
                  _PickerButton(
                    busy: _picking,
                    label: '选择目录',
                    onTap: _busy ? null : () => _pickFolder(_openPathCtrl),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              _StyledField(
                controller: _openNameCtrl,
                hint: '自定义显示名称（可选，默认取文件夹名）',
                onChanged: (_) => setState(() {}),
                onSubmitted: (_) => _submitOpen(),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Icon(
                    matched != null ? Icons.check_circle_outline_rounded : Icons.info_outline_rounded,
                    size: 14,
                    color: matched != null ? c.success : c.textTertiary,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      matched != null
                          ? '该项目「${matched.name}」已在主机登记，点击“打开项目”立即切换'
                          : '支持任意本机 Git 项目或工作目录；接入后多个专题圆桌共用同一份代码库',
                      style: TextStyle(fontSize: 11.5, color: matched != null ? c.success : c.textTertiary),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        if (app.projects.isNotEmpty) ...[
          const SizedBox(height: 16),
          SectionLabel('已接入项目 (${app.projects.length})'),
          const SizedBox(height: 6),
          for (final p in app.projects)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: _ProjectQuickTile(
                project: p,
                active: p.id == app.projectId,
                onTap: () {
                  app.selectProject(p.id);
                  Navigator.of(context).pop(p);
                },
              ),
            ),
        ],
      ],
    );
  }

  Widget _buildCreateTab(BuildContext context, AppController app) {
    final c = context.colors;
    final nameErr = _createNameError;
    final previewPath = _resolvedCreatePath;
    final curBranch = _branchCtrl.text.trim();
    const quickBranches = ['main', 'master'];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        const SectionLabel('项目基本信息'),
        const SizedBox(height: 6),
        _GlassSectionCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('项目名称', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: c.textSecondary)),
              const SizedBox(height: 6),
              _StyledField(
                controller: _createNameCtrl,
                hint: '例如：paper-workbench / sync-engine',
                autofocus: widget.initialTab == ProjectSheetTab.create,
                onChanged: (_) => setState(() => _error = null),
                onSubmitted: (_) => _submitCreate(),
              ),
              if (nameErr != null)
                Padding(
                  padding: const EdgeInsets.only(top: 5),
                  child: Text(nameErr, style: TextStyle(fontSize: 11.5, color: c.danger)),
                ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Text(
                    _customFullPath ? '完整目标目录' : '存放父目录',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: c.textSecondary),
                  ),
                  const Spacer(),
                  Pressable(
                    onTap: () => setState(() {
                      _customFullPath = !_customFullPath;
                      if (_customFullPath && _createFullPathCtrl.text.trim().isEmpty) {
                        _createFullPathCtrl.text = _joinPath(_createParentCtrl.text, _createNameCtrl.text);
                      }
                    }),
                    child: Text(
                      _customFullPath ? '切换为父目录 + 名称' : '改为直接指定完整路径',
                      style: TextStyle(fontSize: 11.5, color: c.accent, fontWeight: FontWeight.w500),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: _StyledField(
                      controller: _customFullPath ? _createFullPathCtrl : _createParentCtrl,
                      hint: _customFullPath
                          ? r'例如：D:\Projects\my-new-project'
                          : (app.capabilities.projectsHome ?? r'主机默认项目根目录'),
                      mono: true,
                      onChanged: (_) => setState(() => _error = null),
                    ),
                  ),
                  const SizedBox(width: 8),
                  _PickerButton(
                    busy: _picking,
                    label: '浏览',
                    onTap: _busy ? null : () => _pickFolder(_customFullPath ? _createFullPathCtrl : _createParentCtrl),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              // 实时目标路径预览卡片
              AnimatedContainer(
                duration: Motion.medium,
                curve: Motion.emphasized,
                padding: const EdgeInsets.fromLTRB(11, 9, 11, 9),
                decoration: BoxDecoration(
                  color: c.accent.withValues(alpha: c.isDark ? 0.1 : 0.06),
                  borderRadius: BorderRadius.circular(11),
                  border: Border.all(color: c.accent.withValues(alpha: 0.25)),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 1),
                      child: Icon(Icons.subdirectory_arrow_right_rounded, size: 15, color: c.accent),
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('将创建并初始化目录', style: TextStyle(fontSize: 11, color: c.textTertiary)),
                          const SizedBox(height: 2),
                          Text(
                            previewPath.isEmpty ? '填写项目名称后在此实时预览完整路径' : previewPath,
                            style: monoStyle(
                              context,
                              size: 11.5,
                              color: previewPath.isEmpty ? c.textTertiary : c.text,
                              weight: FontWeight.w500,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        const SectionLabel('Git 初始化选项'),
        const SizedBox(height: 6),
        _GlassSectionCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Text('初始分支', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: c.textSecondary)),
                  const SizedBox(width: 10),
                  for (final b in quickBranches) ...[
                    _BranchChip(
                      label: b,
                      selected: curBranch == b,
                      onTap: () => setState(() => _branchCtrl.text = b),
                    ),
                    const SizedBox(width: 6),
                  ],
                  const Spacer(),
                  SizedBox(
                    width: 120,
                    child: _StyledField(
                      controller: _branchCtrl,
                      hint: 'main',
                      mono: true,
                      dense: true,
                      onChanged: (_) => setState(() {}),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Divider(height: 1, color: c.divider),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('允许在非空目录原地初始化', style: TextStyle(fontSize: 12.5, color: c.text)),
                        const SizedBox(height: 2),
                        Text(
                          '若目标目录已有文件但尚无 Git 仓库，开启后将原地创建 .git（不覆盖已有文件）',
                          style: TextStyle(fontSize: 11, color: c.textTertiary),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 10),
                  Switch(
                    value: _allowNonEmpty,
                    onChanged: _busy ? null : (v) => setState(() => _allowNonEmpty = v),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _ProjectQuickTile extends StatelessWidget {
  const _ProjectQuickTile({required this.project, required this.active, required this.onTap});
  final Project project;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Pressable(
      onTap: onTap,
      pressScale: 0.99,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
        decoration: BoxDecoration(
          color: active
              ? c.accent.withValues(alpha: c.isDark ? 0.14 : 0.08)
              : (hi ? c.hover : c.card),
          borderRadius: BorderRadius.circular(13),
          border: Border.all(color: active ? c.accent.withValues(alpha: 0.45) : c.paneBorder),
        ),
        child: Row(
          children: [
            Container(
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                color: (active ? c.accent : c.textTertiary).withValues(alpha: c.isDark ? 0.2 : 0.12),
                borderRadius: BorderRadius.circular(9),
              ),
              child: Icon(
                active ? Icons.folder_rounded : Icons.folder_outlined,
                size: 17,
                color: active ? c.accent : c.textSecondary,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          project.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: c.text),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Tag(project.git.branch, color: c.accent, icon: Icons.account_tree_outlined),
                      if (project.git.dirtyCount > 0) ...[
                        const SizedBox(width: 5),
                        Tag('${project.git.dirtyCount} 改动', color: c.warning),
                      ],
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(
                    '${project.path}  ·  ${project.rooms.length} 个圆桌',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: monoStyle(context, size: 10.5, color: c.textTertiary),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            if (active)
              Tag('当前', color: c.success, icon: Icons.check_rounded)
            else
              Icon(Icons.chevron_right_rounded, size: 18, color: hi ? c.text : c.textTertiary),
          ],
        ),
      ),
    );
  }
}

class _GlassSectionCard extends StatelessWidget {
  const _GlassSectionCard({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: c.paneBorder),
      ),
      child: child,
    );
  }
}

class _StyledField extends StatelessWidget {
  const _StyledField({
    required this.controller,
    required this.hint,
    this.mono = false,
    this.autofocus = false,
    this.dense = false,
    this.onChanged,
    this.onSubmitted,
  });

  final TextEditingController controller;
  final String hint;
  final bool mono;
  final bool autofocus;
  final bool dense;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return TextField(
      controller: controller,
      autofocus: autofocus,
      onChanged: onChanged,
      onSubmitted: onSubmitted,
      style: mono ? monoStyle(context, size: dense ? 12 : 12.5, color: c.text) : TextStyle(fontSize: 13, color: c.text),
      decoration: InputDecoration(
        hintText: hint,
        hintStyle: TextStyle(fontSize: dense ? 11.5 : 12, color: c.textTertiary),
        filled: true,
        fillColor: c.isDark ? Colors.white.withValues(alpha: 0.04) : Colors.black.withValues(alpha: 0.03),
        isDense: true,
        contentPadding: EdgeInsets.symmetric(horizontal: 11, vertical: dense ? 8 : 10),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: c.paneBorder),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: c.paneBorder),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: c.accent, width: 1.4),
        ),
      ),
    );
  }
}

class _PickerButton extends StatelessWidget {
  const _PickerButton({required this.label, required this.busy, required this.onTap});
  final String label;
  final bool busy;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Pressable(
      onTap: onTap,
      enabled: onTap != null && !busy,
      pressScale: 0.96,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        height: 38,
        padding: const EdgeInsets.symmetric(horizontal: 11),
        decoration: BoxDecoration(
          color: hi ? c.hover : c.isDark ? Colors.white.withValues(alpha: 0.06) : Colors.black.withValues(alpha: 0.04),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: hi ? c.accent.withValues(alpha: 0.45) : c.paneBorder),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (busy)
              SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 1.6, color: c.accent))
            else
              Icon(Icons.folder_open_rounded, size: 15, color: c.accent),
            const SizedBox(width: 6),
            Text(label, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: c.text)),
          ],
        ),
      ),
    );
  }
}

class _BranchChip extends StatelessWidget {
  const _BranchChip({required this.label, required this.selected, required this.onTap});
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Pressable(
      onTap: onTap,
      pressScale: 0.95,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
        decoration: BoxDecoration(
          color: selected ? c.accent.withValues(alpha: 0.16) : (hi ? c.hover : Colors.transparent),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: selected ? c.accent.withValues(alpha: 0.5) : c.paneBorder),
        ),
        child: Text(
          label,
          style: monoStyle(context, size: 11.5, color: selected ? c.accent : c.textSecondary, weight: selected ? FontWeight.w600 : FontWeight.w400),
        ),
      ),
    );
  }
}

class _ErrorBanner extends StatelessWidget {
  const _ErrorBanner({required this.message});
  final String message;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 9, 12, 9),
      decoration: BoxDecoration(
        color: c.danger.withValues(alpha: c.isDark ? 0.16 : 0.1),
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: c.danger.withValues(alpha: 0.4)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.error_outline_rounded, size: 16, color: c.danger),
          const SizedBox(width: 8),
          Expanded(
            child: SelectableText(message, style: TextStyle(fontSize: 12, color: c.danger, height: 1.4)),
          ),
        ],
      ),
    );
  }
}

class _SheetPrimaryButton extends StatelessWidget {
  const _SheetPrimaryButton({
    required this.label,
    required this.icon,
    required this.busy,
    required this.accent,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final bool busy;
  final Color accent;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Pressable(
      onTap: onTap,
      enabled: onTap != null && !busy,
      pressScale: 0.96,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        height: 36,
        padding: const EdgeInsets.symmetric(horizontal: 15),
        decoration: BoxDecoration(
          color: onTap == null ? accent.withValues(alpha: 0.45) : (hi ? accent.withValues(alpha: 0.9) : accent),
          borderRadius: BorderRadius.circular(10),
          boxShadow: onTap != null
              ? [BoxShadow(color: accent.withValues(alpha: hi ? 0.35 : 0.22), blurRadius: 10, offset: const Offset(0, 2))]
              : null,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (busy)
              const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 1.8, color: Colors.white))
            else
              Icon(icon, size: 15, color: Colors.white),
            const SizedBox(width: 7),
            Text(label, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: Colors.white)),
          ],
        ),
      ),
    );
  }
}

class _SheetSecondaryButton extends StatelessWidget {
  const _SheetSecondaryButton({required this.label, required this.onTap});
  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Pressable(
      onTap: onTap,
      enabled: onTap != null,
      pressScale: 0.97,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        height: 36,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        decoration: BoxDecoration(
          color: hi ? c.hover : Colors.transparent,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: c.paneBorder),
        ),
        child: Center(
          child: Text(label, style: TextStyle(fontSize: 12.5, color: c.textSecondary, fontWeight: FontWeight.w500)),
        ),
      ),
    );
  }
}
