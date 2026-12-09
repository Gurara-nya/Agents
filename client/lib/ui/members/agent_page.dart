import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/theme.dart';
import '../../data/backend.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../sheets/member_admin.dart';
import '../sheets/sheet.dart';
import '../widgets/common.dart';
import '../widgets/flow_loading.dart';
import '../widgets/member_avatar.dart';
import '../widgets/segmented_pill.dart';
import 'model_tab.dart';
import 'overview_tab.dart';
import 'permission_tab.dart';
import 'role_tab.dart';

enum AgentPageTab { overview, role, model, permission }

/// 统一成员单页（F1）：整合概况 / 角色 / 模型 / 权限（含审批规则），跨标签保留草稿，底部统一保存。
Future<void> showAgentPage(
  BuildContext context,
  String memberId, {
  String? roomId,
  AgentPageTab initialTab = AgentPageTab.overview,
}) {
  final targetRoom = roomId ?? AppScope.read(context).roomId;
  return showAdaptiveSheet<void>(
      context,
      maxWidth: 740,
      builder: (_) => _AgentPageBody(memberId: memberId, roomId: targetRoom, initialTab: initialTab),
    );
}

class _PendingChange {
  const _PendingChange({
    required this.tab,
    required this.label,
    required this.oldValue,
    required this.newValue,
    required this.effectNote,
  });

  final AgentPageTab tab;
  final String label;
  final String oldValue;
  final String newValue;
  final String effectNote;
}

class _ConflictRow {
  const _ConflictRow({required this.label, required this.yours, required this.remote});
  final String label;
  final String yours;
  final String remote;
}

class _AgentPageBody extends StatefulWidget {
  const _AgentPageBody({required this.memberId, this.roomId, required this.initialTab});
  final String memberId;
  final String? roomId;
  final AgentPageTab initialTab;

  @override
  State<_AgentPageBody> createState() => _AgentPageBodyState();
}

class _AgentPageBodyState extends State<_AgentPageBody> {
  late AgentPageTab _tab;
  bool _loading = true;
  bool _saving = false;
  bool _verifying = false;
  bool _removing = false;
  bool _pastOpen = false;
  List<PastSession>? _past;
  String? _error;
  String? _aliasError;

  // 远端基准快照
  MemberProfile? _baseProfile;
  AgentSettings? _baseSettings;
  ModelCatalog? _catalog;
  final _modelOptions = <(Vendor, String), AgentOptions>{};
  String? _optionsError;
  int _catalogSeq = 0;
  bool _refreshingCatalog = false;
  bool _loadingOptions = false;
  int _optionsSeq = 0;

  // 审批规则状态（即时保存）
  ApprovalRulesDoc? _rulesDoc;
  bool _rulesLoading = false;
  bool _rulesBusy = false;
  String? _rulesError;

  // 跨标签统一草稿（角色）
  final _nameCtrl = TextEditingController();
  final _descCtrl = TextEditingController();
  final _instCtrl = TextEditingController();
  String? _draftColor;
  List<String> _draftAliases = const [];

  // 跨标签统一草稿（模型）
  ModelEditScope _modelScope = ModelEditScope.seat;
  String _draftProfileModel = '';
  String _draftSeatModel = '';
  bool _draftFollowDefault = true;
  String? _draftEffort;

  // 跨标签统一草稿（权限与高级）
  String _draftPreset = 'autoRules';
  String _draftPlanGate = 'off';
  String _draftIsolation = 'shared';
  final _agentNameCtrl = TextEditingController();
  String? _draftApprovalsReviewer;

  AppController get app => AppScope.read(context);
  String get id => widget.memberId;
  String? get _roomId => widget.roomId;
  Room? get _room => _roomId == null ? null : app.roomById(_roomId!);
  bool get _isSystemSeat => id == scribeId || id == orchestratorId;
  bool get _inRoom => !_isSystemSeat && (_room?.memberIds.contains(id) ?? false);
  bool get _supportsAgentPage => app.capabilities.membersAgentPage;
  bool get _isKnownVendor => _baseProfile?.isKnownVendor ?? app.member(id)?.value.isKnownVendor ?? true;

  /// 人工席位没有模型、固定只读：只保留概况与角色两页。
  bool get _isManual => (_baseProfile?.vendor ?? app.member(id)?.value.vendor) == Vendor.manual;

  List<AgentPageTab> get _visibleTabs {
    if (_isSystemSeat) return const [AgentPageTab.overview, AgentPageTab.model];
    if (_isManual) return _inRoom ? const [AgentPageTab.overview, AgentPageTab.role] : const [AgentPageTab.role];
    if (_inRoom) return const [AgentPageTab.overview, AgentPageTab.role, AgentPageTab.model, AgentPageTab.permission];
    return const [AgentPageTab.role, AgentPageTab.model];
  }

  @override
  void initState() {
    super.initState();
    _tab = widget.initialTab;
    _nameCtrl.addListener(_onDraftTextChanged);
    _descCtrl.addListener(_onDraftTextChanged);
    _instCtrl.addListener(_onDraftTextChanged);
    _agentNameCtrl.addListener(_onDraftTextChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _initLoad());
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _descCtrl.dispose();
    _instCtrl.dispose();
    _agentNameCtrl.dispose();
    super.dispose();
  }

  void _onDraftTextChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _initLoad() async {
    if (!mounted) return;
    if (!_visibleTabs.contains(_tab)) {
      _tab = _visibleTabs.first;
    }
    if (_isSystemSeat) {
      setState(() => _loading = false);
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    final a = app;
    final rid = _roomId;
    final inRoom = _inRoom && rid != null;
    try {
      final profileFuture = a.fetchProfile(id);
      Future<AgentSettings?> settingsFuture = Future.value(null);
      Object? settingsError;
      if (inRoom) {
        settingsFuture = a.loadAgentSettings(id, rid).then<AgentSettings?>((s) => s, onError: (Object e) {
          settingsError = e;
          return null;
        });
        unawaited(a.refreshWorkspace(id, rid).then((_) {}, onError: (_) {}));
        unawaited(_loadRules());
      }
      final profile = await profileFuture;
      final settings = await settingsFuture;
      if (!mounted) return;
      if (settingsError != null && _supportsAgentPage) throw settingsError!;
      _baseProfile = profile;
      _baseSettings = settings;
      _syncDraftFromBase(profile: profile, settings: settings);
      setState(() => _loading = false);
      if (profile.vendor == Vendor.manual) {
        // 人工席位没有模型目录和运行选项可读。
      } else if (profile.isKnownVendor) {
        unawaited(_loadCatalog(profile.vendor, refresh: false));
        final optModel = inRoom ? _activeDraftSeatModel() : _draftProfileModel;
        if (optModel.isNotEmpty) unawaited(_loadOptions(profile.vendor, optModel));
      } else if (profile.isCustomAcp && (a.capabilities.runtimesAcpProfiles || a.isDemo)) {
        unawaited(_loadAcpCatalog(profile));
        unawaited(_loadOptions(profile.vendor, inRoom ? _activeDraftSeatModel() : _draftProfileModel));
      }
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = describeMemberError(e);
        });
      }
    }
  }

  Future<void> _loadAcpCatalog(MemberProfile profile) async {
    if (!mounted) return;
    try {
      final profiles = await app.backend.listAcpProfiles();
      if (!mounted) return;
      final match = profiles.where((p) => p.effectiveVendor == profile.vendorId).firstOrNull;
      if (match != null && match.models.isNotEmpty) {
        setState(() => _catalog = ModelCatalog(vendor: profile.vendor, models: match.models));
      }
    } on Object {
      // 忽略自定义 ACP 模型目录读取失败，用户仍可手动填写。
    }
  }

  void _syncDraftFromBase({MemberProfile? profile, AgentSettings? settings}) {
    if (profile != null) {
      _nameCtrl.text = profile.name;
      _descCtrl.text = profile.description;
      _instCtrl.text = profile.instructions ?? '';
      _draftColor = profile.color;
      _draftAliases = List<String>.of(profile.aliases);
      _draftProfileModel = profile.model;
    }
    if (settings != null) {
      _draftFollowDefault = _supportsAgentPage ? settings.followsProfileDefault : false;
      _draftSeatModel = settings.model.isNotEmpty ? settings.model : _draftProfileModel;
      _draftEffort = settings.reasoningEffort;
      _draftPreset = settings.effectivePermissionPreset;
      _draftPlanGate = settings.planGate;
      _draftIsolation = settings.isolation;
      _agentNameCtrl.text = settings.agentName ?? '';
      _draftApprovalsReviewer = settings.approvalsReviewer;
    }
    _aliasError = null;
  }

  String _activeDraftSeatModel() => _draftFollowDefault ? _draftProfileModel : _draftSeatModel;

  Future<void> _loadCatalog(Vendor vendor, {required bool refresh}) async {
    if (!mounted || !_isKnownVendor) return;
    final seq = ++_catalogSeq;
    setState(() => _refreshingCatalog = true);
    try {
      final cat = await app.modelCatalog(vendor, refresh: refresh);
      if (mounted && seq == _catalogSeq) setState(() => _catalog = cat);
    } on Object {
      // 忽略目录加载失败，用户仍可手动填写模型 ID。
    } finally {
      if (mounted && seq == _catalogSeq) setState(() => _refreshingCatalog = false);
    }
  }

  Future<void> _loadOptions(Vendor vendor, String model, {bool refresh = false}) async {
    if (!mounted || model.isEmpty) return;
    final seq = ++_optionsSeq;
    setState(() { _loadingOptions = true; _optionsError = null; });
    try {
      final opt = await app.agentOptions(vendor, model, refresh: refresh, vendorId: _baseProfile?.vendorId);
      if (!mounted || seq != _optionsSeq) return;
      setState(() {
        _modelOptions[(vendor, model)] = opt;
        if (model == _activeDraftSeatModel() && model != _baseSettings?.model &&
            _draftEffort != null && !opt.reasoningEfforts.contains(_draftEffort)) {
          _draftEffort = null;
        }
      });
    } on Object catch (e) {
      if (mounted && seq == _optionsSeq) setState(() => _optionsError = describeMemberError(e));
    } finally {
      if (mounted && seq == _optionsSeq) setState(() => _loadingOptions = false);
    }
  }

  Future<void> _loadRules() async {
    if (!mounted) return;
    final rid = _roomId;
    if (rid == null || !_inRoom || (!app.capabilities.approvalsRules && !app.isDemo)) return;
    setState(() {
      _rulesLoading = true;
      _rulesError = null;
    });
    try {
      final doc = await app.getApprovalRules(rid, id);
      if (mounted) {
        setState(() {
          _rulesDoc = doc;
          _rulesLoading = false;
        });
      }
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _rulesError = describeMemberError(e);
          _rulesLoading = false;
        });
      }
    }
  }

  Future<bool> _saveRules(List<ApprovalRule> next) async {
    if (!mounted) return false;
    final doc = _rulesDoc;
    final rid = _roomId;
    if (doc == null || rid == null || _rulesBusy) return false;
    setState(() {
      _rulesBusy = true;
      _rulesError = null;
    });
    final a = app;
    try {
      final saved = await a.putApprovalRules(rid, id, next, etag: doc.etag);
      if (mounted) {
        setState(() {
          _rulesDoc = saved;
          _rulesBusy = false;
        });
      }
      return true;
    } on BackendException catch (e) {
      if (e.conflict && mounted) await _loadRules();
      if (mounted) {
        setState(() {
          _rulesBusy = false;
          _rulesError = e.conflict ? '审批规则已在别处更新，已刷新最新版本，请重新操作。' : e.message;
        });
      }
      return false;
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _rulesBusy = false;
          _rulesError = '$e';
        });
      }
      return false;
    }
  }

  // -------------------------------------------------------------------------
  // 统一草稿差异计算
  // -------------------------------------------------------------------------

  List<_PendingChange> _computeChanges() {
    if (_isSystemSeat) return const [];
    final changes = <_PendingChange>[];
    final p = _baseProfile;
    final s = _baseSettings;
    final rid = _roomId;
    final hasSession = _room?.sessions[id] != null || (rid != null && app.workspaceOf(rid, id)?.bound == true);
    final runtimeEffect = hasSession ? '需重启实例' : '下一轮生效';

    if (p != null) {
      if (_nameCtrl.text.trim() != p.name) {
        changes.add(_PendingChange(
          tab: AgentPageTab.role,
          label: '名称',
          oldValue: p.name,
          newValue: _nameCtrl.text.trim(),
          effectNote: '下一轮生效',
        ));
      }
      if (_draftColor != p.color) {
        changes.add(_PendingChange(
          tab: AgentPageTab.role,
          label: '标识色',
          oldValue: p.color ?? '默认',
          newValue: _draftColor ?? '默认',
          effectNote: '立即生效',
        ));
      }
      if (!listEquals(_draftAliases, p.aliases)) {
        changes.add(_PendingChange(
          tab: AgentPageTab.role,
          label: '别名',
          oldValue: p.aliases.isEmpty ? '无' : p.aliases.join('、'),
          newValue: _draftAliases.isEmpty ? '无' : _draftAliases.join('、'),
          effectNote: '立即生效',
        ));
      }
      if (_descCtrl.text.trim() != p.description) {
        changes.add(_PendingChange(
          tab: AgentPageTab.role,
          label: '职责说明',
          oldValue: p.description.isEmpty ? '空' : _clip(p.description),
          newValue: _descCtrl.text.trim().isEmpty ? '空' : _clip(_descCtrl.text.trim()),
          effectNote: '下一轮生效',
        ));
      }
      final baseInst = p.instructions ?? '';
      if (_instCtrl.text.trim() != baseInst) {
        changes.add(_PendingChange(
          tab: AgentPageTab.role,
          label: '每轮指令',
          oldValue: baseInst.isEmpty ? '空' : _clip(baseInst),
          newValue: _instCtrl.text.trim().isEmpty ? '空' : _clip(_instCtrl.text.trim()),
          effectNote: '下一轮生效',
        ));
      }
      if (_draftProfileModel.trim().isNotEmpty && _draftProfileModel.trim() != p.model) {
        changes.add(_PendingChange(
          tab: AgentPageTab.model,
          label: '角色默认模型（所有圆桌）',
          oldValue: p.model,
          newValue: _draftProfileModel.trim(),
          effectNote: '下一轮生效',
        ));
      }
    }

    if (_inRoom && s != null) {
      final baseFollow = _supportsAgentPage ? s.followsProfileDefault : false;
      final baseModel = s.model;
      final wantModelChanged = _supportsAgentPage
          ? (_draftFollowDefault != baseFollow || (!_draftFollowDefault && _draftSeatModel != baseModel))
          : (_draftSeatModel.isNotEmpty && _draftSeatModel != baseModel);
      if (wantModelChanged) {
        changes.add(_PendingChange(
          tab: AgentPageTab.model,
          label: '本桌模型',
          oldValue: baseFollow ? '跟随默认 ($baseModel)' : baseModel,
          newValue: _draftFollowDefault ? '跟随默认 ($_draftProfileModel)' : _draftSeatModel,
          effectNote: runtimeEffect,
        ));
      }
      if (_draftEffort != s.reasoningEffort) {
        changes.add(_PendingChange(
          tab: AgentPageTab.model,
          label: '思考强度',
          oldValue: reasoningEffortLabel(s.reasoningEffort),
          newValue: reasoningEffortLabel(_draftEffort),
          effectNote: runtimeEffect,
        ));
      }
      if (_draftPreset != s.effectivePermissionPreset) {
        changes.add(_PendingChange(
          tab: AgentPageTab.permission,
          label: '本桌权限档位',
          oldValue: permissionPresetLabel(s.effectivePermissionPreset),
          newValue: permissionPresetLabel(_draftPreset),
          effectNote: runtimeEffect,
        ));
      }
      if (_draftPlanGate != s.planGate) {
        changes.add(_PendingChange(
          tab: AgentPageTab.permission,
          label: '计划先审',
          oldValue: _planGateLabel(s.planGate),
          newValue: _planGateLabel(_draftPlanGate),
          effectNote: '下一轮生效',
        ));
      }
      if (_draftIsolation != s.isolation) {
        changes.add(_PendingChange(
          tab: AgentPageTab.permission,
          label: '工作区隔离',
          oldValue: s.isolation == 'worktree' ? '独立 Worktree' : '共享目录',
          newValue: _draftIsolation == 'worktree' ? '独立 Worktree' : '共享目录',
          effectNote: runtimeEffect,
        ));
      }
      final knownVendor = p?.isKnownVendor ?? s.isKnownVendor;
      if (knownVendor && s.vendor == Vendor.google && _agentNameCtrl.text.trim() != (s.agentName ?? '')) {
        changes.add(_PendingChange(
          tab: AgentPageTab.permission,
          label: 'Agy Agent 名称',
          oldValue: (s.agentName ?? '').isEmpty ? '默认' : s.agentName!,
          newValue: _agentNameCtrl.text.trim().isEmpty ? '默认' : _agentNameCtrl.text.trim(),
          effectNote: runtimeEffect,
        ));
      }
      if (knownVendor && s.vendor == Vendor.openai && (_draftApprovalsReviewer ?? 'user') != (s.approvalsReviewer ?? 'user')) {
        changes.add(_PendingChange(
          tab: AgentPageTab.permission,
          label: '审批复核人',
          oldValue: s.approvalsReviewer ?? 'user',
          newValue: _draftApprovalsReviewer ?? 'user',
          effectNote: runtimeEffect,
        ));
      }
    }

    return changes;
  }

  static String _clip(String s) => s.length > 26 ? '${s.substring(0, 26)}…' : s;
  static String _planGateLabel(String v) => switch (v) { 'major' => '大改动先审', 'always' => '每次先审', _ => '关闭' };

  Json _buildProfilePatch(MemberProfile p) => {
        if (_nameCtrl.text.trim() != p.name) 'name': _nameCtrl.text.trim(),
        if (_draftColor != p.color) 'color': _draftColor,
        if (!listEquals(_draftAliases, p.aliases)) 'aliases': _draftAliases,
        if (_descCtrl.text.trim() != p.description) 'description': _descCtrl.text.trim(),
        if (_instCtrl.text.trim() != (p.instructions ?? '')) 'instructions': _instCtrl.text.trim(),
        if (_draftProfileModel.trim().isNotEmpty && _draftProfileModel.trim() != p.model) 'model': _draftProfileModel.trim(),
      };

  Json _buildSeatPatch(AgentSettings s) {
    final patch = <String, Object?>{};
    final baseFollow = _supportsAgentPage ? s.followsProfileDefault : false;
    final baseModel = s.model;
    if (_supportsAgentPage) {
      if (_draftFollowDefault && !baseFollow) {
        patch['model'] = null;
      } else if (!_draftFollowDefault && (baseFollow || _draftSeatModel != baseModel)) {
        patch['model'] = _draftSeatModel;
      }
    } else if (_draftSeatModel.isNotEmpty && _draftSeatModel != baseModel) {
      patch['model'] = _draftSeatModel;
    }
    if (_draftEffort != s.reasoningEffort) {
      patch['reasoningEffort'] = _draftEffort;
    }
    if (_draftPreset != s.effectivePermissionPreset) {
      if (_supportsAgentPage) {
        patch['permissionPreset'] = _draftPreset;
      } else {
        patch.addAll(AgentSettings.legacyPatchForPreset(_draftPreset, s.vendor));
      }
    }
    if (_draftPlanGate != s.planGate) patch['planGate'] = _draftPlanGate;
    if (_draftIsolation != s.isolation) patch['isolation'] = _draftIsolation;
    final knownVendor = _baseProfile?.isKnownVendor ?? s.isKnownVendor;
    if (knownVendor && s.vendor == Vendor.google && _agentNameCtrl.text.trim() != (s.agentName ?? '')) {
      patch['agentName'] = _agentNameCtrl.text.trim().isEmpty ? null : _agentNameCtrl.text.trim();
    }
    if (knownVendor && s.vendor == Vendor.openai && (_draftApprovalsReviewer ?? 'user') != (s.approvalsReviewer ?? 'user')) {
      patch['approvalsReviewer'] = _draftApprovalsReviewer ?? 'user';
    }
    return patch;
  }

  // -------------------------------------------------------------------------
  // 统一保存、差异确认与 412 冲突并排对比
  // -------------------------------------------------------------------------

  Future<void> _onSavePressed() async {
    final changes = _computeChanges();
    if (changes.isEmpty || _saving) return;
    if (_nameCtrl.text.trim().isEmpty) {
      setState(() {
        _tab = AgentPageTab.role;
        _error = '成员名称不能为空';
      });
      return;
    }

    // 若新选了「完全访问」，先做高风险二次确认。
    if (_inRoom && _draftPreset == 'fullAccess' && _baseSettings?.effectivePermissionPreset != 'fullAccess') {
      final dangerOk = await confirmAction(
        context,
        title: '确认开启「完全访问」？',
        body: '完全访问允许成员越过本桌工作目录访问整个系统，执行命令、改文件也不再逐项询问你，风险较高。确认要为 ${_nameCtrl.text.trim()} 开启吗？',
        action: '确认开启完全访问',
        danger: true,
      );
      if (!dangerOk || !mounted) return;
    }

    // 弹出改动摘要确认框（旧值 → 新值 + 需重启实例 / 下一轮生效）。
    final confirmed = await _showChangesSummaryDialog(changes);
    if (!confirmed || !mounted) return;

    await _executeSave();
  }

  Future<bool> _showChangesSummaryDialog(List<_PendingChange> changes) async {
    final c = context.colors;
    final res = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('确认保存成员配置'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('本次将保存以下 ${changes.length} 项改动：', style: TextStyle(fontSize: 12.5, color: c.textSecondary)),
                const SizedBox(height: 10),
                for (final ch in changes)
                  Container(
                    margin: const EdgeInsets.only(bottom: 7),
                    padding: const EdgeInsets.all(9),
                    decoration: BoxDecoration(
                      color: c.codeBg,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: c.paneBorder),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(ch.label, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.text)),
                            ),
                            Tag(
                              ch.effectNote,
                              color: ch.effectNote == '需重启实例' ? c.warning : c.info,
                              filled: true,
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '${ch.oldValue}  →  ${ch.newValue}',
                          style: TextStyle(fontSize: 11.5, color: c.textSecondary),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('返回修改')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('确认保存')),
        ],
      ),
    );
    return res == true;
  }

  Future<void> _executeSave() async {
    if (!mounted) return;
    setState(() {
      _saving = true;
      _error = null;
      _aliasError = null;
    });
    final a = app;
    final rid = _roomId;
    final inRoom = _inRoom && rid != null;
    try {
      final baseP = _baseProfile;
      final baseS = _baseSettings;
      var profileModelChanged = false;
      if (baseP != null) {
        final pPatch = _buildProfilePatch(baseP);
        if (pPatch.isNotEmpty) {
          profileModelChanged = pPatch.containsKey('model');
          final savedP = await a.updateProfile(baseP, pPatch);
          _baseProfile = savedP;
        }
      }
      if (inRoom && baseS != null) {
        final sPatch = _buildSeatPatch(baseS);
        if (sPatch.isNotEmpty) {
          // 角色默认改变时先刷新最新 ETag（遵循 AGENT_PAGE.md）。
          var targetEtag = baseS.etag;
          if (profileModelChanged) {
            final refreshed = await a.loadAgentSettings(id, rid);
            _baseSettings = refreshed;
            targetEtag = refreshed.etag;
          }
          final savedS = await a.updateAgentSettings(id, sPatch, etag: targetEtag, rid: rid);
          _baseSettings = savedS;
        } else if (profileModelChanged) {
          _baseSettings = await a.loadAgentSettings(id, rid);
        }
      }
      if (!mounted) return;
      _syncDraftFromBase(profile: _baseProfile, settings: _baseSettings);
      setState(() => _saving = false);
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(content: Text('成员配置已保存')));
    } on BackendException catch (e) {
      if (!mounted) return;
      if (e.code == 'alias_conflict') {
        final conflictId = e.details['memberId']?.toString();
        final conflictName = e.details['memberName']?.toString() ??
            (conflictId != null && conflictId.isNotEmpty ? a.nameOf(conflictId) : '其他成员');
        final alias = e.details['alias']?.toString() ?? '';
        setState(() {
          _saving = false;
          _tab = AgentPageTab.role;
          _aliasError = alias.isNotEmpty
              ? '别名「$alias」与 $conflictName 的名字冲突'
              : e.message;
        });
        return;
      }
      if (e.conflict) {
        setState(() => _saving = false);
        await _handleRevisionConflict();
        return;
      }
      setState(() {
        _saving = false;
        _error = describeMemberError(e);
      });
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = describeMemberError(e);
        });
      }
    }
  }

  /// 412 revision_conflict：保留用户草稿，拉取远端最新快照做并排对比，让用户决定覆盖或采纳远端值。
  Future<void> _handleRevisionConflict() async {
    if (!mounted) return;
    final a = app;
    final rid = _roomId;
    final inRoom = _inRoom && rid != null;
    MemberProfile? freshP;
    AgentSettings? freshS;
    try {
      freshP = await a.fetchProfile(id);
      if (inRoom) freshS = await a.loadAgentSettings(id, rid);
    } on Object catch (e) {
      if (mounted) setState(() => _error = '配置已在别处修改（412），刷新失败：${describeMemberError(e)}');
      return;
    }
    if (!mounted) return;

    final rows = <_ConflictRow>[];
    if (_nameCtrl.text.trim() != freshP.name) rows.add(_ConflictRow(label: '名称', yours: _nameCtrl.text.trim(), remote: freshP.name));
    if (!listEquals(_draftAliases, freshP.aliases)) {
      rows.add(_ConflictRow(label: '别名', yours: _draftAliases.join('、'), remote: freshP.aliases.join('、')));
    }
    if (_draftProfileModel != freshP.model) {
      rows.add(_ConflictRow(label: '默认模型', yours: _draftProfileModel, remote: freshP.model));
    }
    if (_descCtrl.text.trim() != freshP.description) {
      rows.add(_ConflictRow(label: '职责说明', yours: _clip(_descCtrl.text.trim()), remote: _clip(freshP.description)));
    }
    if (freshS != null) {
      if (_draftSeatModel != freshS.model) {
        rows.add(_ConflictRow(label: '本桌模型', yours: _draftFollowDefault ? '跟随默认' : _draftSeatModel, remote: freshS.model));
      }
      if (_draftPreset != freshS.effectivePermissionPreset) {
        rows.add(_ConflictRow(
          label: '权限档位',
          yours: permissionPresetLabel(_draftPreset),
          remote: permissionPresetLabel(freshS.effectivePermissionPreset),
        ));
      }
    }

    final c = context.colors;
    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('配置已在其他设备更新（412 冲突）'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 500),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('你的草稿已完整保留。请对比远端最新值并选择处理方式：', style: TextStyle(fontSize: 12.5, color: c.textSecondary)),
                const SizedBox(height: 10),
                if (rows.isEmpty)
                  Text('远端版本号已更新，但关键字段与你的草稿无直接冲突。', style: TextStyle(fontSize: 12, color: c.textSecondary))
                else
                  for (final r in rows)
                    Container(
                      margin: const EdgeInsets.only(bottom: 7),
                      padding: const EdgeInsets.all(9),
                      decoration: BoxDecoration(
                        color: c.codeBg,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: c.warning.withValues(alpha: 0.4)),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(r.label, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.text)),
                          const SizedBox(height: 4),
                          Row(
                            children: [
                              Expanded(child: Text('你的草稿：${r.yours.isEmpty ? '空' : r.yours}', style: TextStyle(fontSize: 11.5, color: c.accent))),
                              const SizedBox(width: 8),
                              Expanded(child: Text('远端最新：${r.remote.isEmpty ? '空' : r.remote}', style: TextStyle(fontSize: 11.5, color: c.warning))),
                            ],
                          ),
                        ],
                      ),
                    ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, 'remote'), child: const Text('采纳远端值')),
          FilledButton(onPressed: () => Navigator.pop(ctx, 'overwrite'), child: const Text('保留我的草稿并重试保存')),
        ],
      ),
    );

    if (!mounted) return;
    _baseProfile = freshP;
    _baseSettings = freshS ?? _baseSettings;
    if (choice == 'remote') {
      _syncDraftFromBase(profile: _baseProfile, settings: _baseSettings);
      setState(() {});
    } else if (choice == 'overwrite') {
      await _executeSave();
    } else {
      // 用户关闭弹窗时仍保留草稿，并更新基准版本号方便再次确认保存。
      setState(() {});
    }
  }

  // -------------------------------------------------------------------------
  // 概况与角色独立动作
  // -------------------------------------------------------------------------

  Future<void> _verifyWorkspace() async {
    final rid = _roomId;
    if (rid == null) return;
    setState(() {
      _verifying = true;
      _error = null;
    });
    try {
      await app.verifyWorkspace(id, rid);
    } on Object catch (e) {
      if (mounted) setState(() => _error = describeMemberError(e));
    } finally {
      if (mounted) setState(() => _verifying = false);
    }
  }

  Future<void> _togglePast() async {
    setState(() => _pastOpen = !_pastOpen);
    if (!_pastOpen || _past != null) return;
    final rid = _roomId;
    if (rid == null) return;
    try {
      final list = await app.pastSessions(id, rid);
      if (mounted) setState(() => _past = list);
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _past = const [];
          _error = describeMemberError(e);
        });
      }
    }
  }

  Future<void> _restorePastSession(PastSession session) async {
    final rid = _roomId;
    if (rid == null) return;
    setState(() => _error = null);
    final a = app;
    try {
      await a.restorePastSession(id, session.sessionId, rid);
      final refreshed = await a.pastSessions(id, rid);
      if (mounted) {
        setState(() => _past = refreshed);
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(content: Text('已恢复会话 ${shortId(session.sessionId, keep: 16)}')),
        );
      }
    } on Object catch (e) {
      if (mounted) setState(() => _error = describeMemberError(e));
    }
  }

  Future<void> _steerMember(Member m) async {
    final rid = _roomId;
    if (rid == null) return;
    final a = app;
    final text = await showDialog<String>(
      context: context,
      builder: (_) => _SteerDialog(memberName: m.name),
    );
    if (text == null || text.isEmpty || !mounted) return;
    try {
      final receipt = await a.steerMember(rid, m.id, turnKey: m.turnKey ?? 'active', text: text);
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('${m.name}：${receipt.label}')));
      }
    } on Object catch (e) {
      if (mounted) setState(() => _error = describeMemberError(e));
    }
  }

  Future<void> _cancelTurn() async {
    setState(() => _error = null);
    try {
      await app.cancelTurn(id, roomId: _roomId);
    } on Object catch (e) {
      if (mounted) setState(() => _error = describeMemberError(e));
    }
  }

  Future<void> _removeFromRoom(Member m) async {
    final room = _room;
    if (room == null) return;
    final a = app;
    final ok = await confirmAction(
      context,
      title: '把 ${m.name} 移出「${room.name}」？',
      body: '公开消息和历史回合都会保留。${m.name} 以后重新加入本桌时，可以续接原来的会话。',
      action: '移出',
      danger: true,
    );
    if (!ok || !mounted) return;
    setState(() {
      _removing = true;
      _error = null;
    });
    try {
      await a.removeMember(id, room.id);
      if (!mounted) return;
      final messenger = ScaffoldMessenger.maybeOf(context);
      Navigator.of(context).maybePop();
      messenger?.showSnackBar(SnackBar(content: Text('${m.name} 已移出「${room.name}」')));
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _removing = false;
          _error = describeMemberError(e);
        });
      }
    }
  }

  Future<void> _archiveProfile() async {
    final base = _baseProfile;
    if (base == null) return;
    final ok = await confirmAction(
      context,
      title: '归档「${base.name}」？',
      body: '归档后它不再出现在邀请列表里，历史消息和回合仍可追溯；随时可以在“已归档”里恢复。',
      action: '归档',
      danger: true,
    );
    if (!ok || !mounted) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await app.updateProfile(base, {'archived': true});
      if (mounted) Navigator.of(context).maybePop();
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = describeMemberError(e);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final memberNotifier = app.member(id);
    final listenables = <Listenable>[
      ?memberNotifier,
      app.roomsTick,
      app.workspacesTick,
      app.scribe,
      app.hostMaxActiveRunsPerRoom,
    ];
    final maxH = math.min(720.0, MediaQuery.sizeOf(context).height * 0.88);

    return ListenableBuilder(
      listenable: Listenable.merge(listenables),
      builder: (context, _) {
        final m = memberNotifier?.value;
        final room = _room;
        final ws = (_inRoom && room != null) ? app.workspaceOf(room.id, id) : null;
        final liveSettings = (_inRoom && room != null) ? (app.agentSettingsOf(room.id, id) ?? _baseSettings) : _baseSettings;
        final displayName = _isSystemSeat
            ? (id == orchestratorId ? '指挥者' : '书记员')
            : (_baseProfile?.name ?? m?.name ?? app.nameOf(id));
        final displayDesc = _isSystemSeat
            ? (id == orchestratorId ? '系统成员 · 负责分工、跟进与验收' : '系统成员 · 自动记录会议纪要')
            : (_baseProfile?.description.isNotEmpty == true ? _baseProfile!.description : (m?.description ?? ''));
        final vendor = _baseProfile?.vendor ?? m?.vendor ?? Vendor.openai;
        final isKnownVendor = _baseProfile?.isKnownVendor ?? m?.isKnownVendor ?? true;
        final vendorLabel = _baseProfile?.vendorLabel ?? m?.vendorLabel ?? vendor.label;
        final changes = _computeChanges();
        final dirtyTabs = {for (final ch in changes) ch.tab};
        final tabs = _visibleTabs;
        final activeTab = tabs.contains(_tab) ? _tab : tabs.first;

        return ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxH),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 顶部成员头
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 12, 10),
                child: Row(
                  children: [
                    MemberAvatar(
                      memberId: id,
                      name: displayName,
                      size: 46,
                      status: m?.status,
                      queued: m?.queued ?? 0,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  displayName,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: context.textStyles.titleLarge?.copyWith(fontWeight: FontWeight.w700),
                                ),
                              ),
                              if (!_isSystemSeat) ...[
                                const SizedBox(width: 8),
                                Tag(vendorLabel, color: c.accent),
                              ],
                            ],
                          ),
                          if (displayDesc.isNotEmpty)
                            Text(
                              displayDesc,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 12, color: c.textSecondary),
                            ),
                        ],
                      ),
                    ),
                    IconAction(
                      icon: Icons.close_rounded,
                      tooltip: '关闭',
                      onTap: () => Navigator.of(context).maybePop(),
                    ),
                  ],
                ),
              ),
              // 顶部 4 标签切换（带未保存圆点）
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
                child: SegmentedPill<AgentPageTab>(
                  values: tabs,
                  selected: activeTab,
                  height: 34,
                  label: (t) {
                    final base = switch (t) {
                      AgentPageTab.overview => '概况',
                      AgentPageTab.role => '角色',
                      AgentPageTab.model => '模型',
                      AgentPageTab.permission => '权限',
                    };
                    return dirtyTabs.contains(t) ? '$base ●' : base;
                  },
                  onChanged: (t) => setState(() => _tab = t),
                ),
              ),
              Divider(height: 1, color: c.divider),

              // 主内容区
              Flexible(
                child: _loading
                    ? const Padding(
                        padding: EdgeInsets.symmetric(vertical: 64),
                        child: FlowLoading('正在读取成员配置'),
                      )
                    : SingleChildScrollView(
                        padding: const EdgeInsets.fromLTRB(20, 14, 20, 16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (_error != null) ...[
                              ErrorNote(_error!),
                              const SizedBox(height: 12),
                            ],
                            switch (activeTab) {
                              AgentPageTab.overview => OverviewTab(
                                  memberId: id,
                                  member: m,
                                  inRoom: _inRoom,
                                  room: room,
                                  workspace: ws,
                                  settings: liveSettings,
                                  verifying: _verifying,
                                  removing: _removing,
                                  pastOpen: _pastOpen,
                                  past: _past,
                                  onJumpModel: () => setState(() => _tab = AgentPageTab.model),
                                  onJumpPermission: () => setState(() => _tab = AgentPageTab.permission),
                                  onVerifyWorkspace: _verifyWorkspace,
                                  onChangeWorkspace: () => showWorkspaceEditor(context, id, roomId: _roomId),
                                  onTogglePast: _togglePast,
                                  onRestorePast: (app.capabilities.workspacesRestoreSession || app.isDemo)
                                      ? _restorePastSession
                                      : null,
                                  onSteer: m == null ? () {} : () => _steerMember(m),
                                  onCancelTurn: _cancelTurn,
                                  onRemoveFromRoom: m == null ? () {} : () => _removeFromRoom(m),
                                ),
                              AgentPageTab.role => _baseProfile == null
                                  ? Text('正在读取角色档案…', style: TextStyle(fontSize: 12.5, color: c.textTertiary))
                                  : RoleTab(
                                      profile: _baseProfile!,
                                      nameCtrl: _nameCtrl,
                                      descCtrl: _descCtrl,
                                      instCtrl: _instCtrl,
                                      color: _draftColor,
                                      aliases: _draftAliases,
                                      aliasError: _aliasError,
                                      busy: _saving,
                                      onColorChanged: (v) => setState(() => _draftColor = v),
                                      onAliasesChanged: (v) => setState(() {
                                        _draftAliases = v;
                                        _aliasError = null;
                                      }),
                                      onArchive: _archiveProfile,
                                    ),
                              AgentPageTab.model => ModelTab(
                                  memberId: id,
                                  inRoom: _inRoom,
                                  vendor: vendor,
                                  vendorLabel: vendorLabel,
                                  isCustomAcp: !isKnownVendor,
                                  scope: _inRoom ? _modelScope : ModelEditScope.profile,
                                  onScopeChanged: (sc) {
                                    setState(() => _modelScope = sc);
                                    final targetM = sc == ModelEditScope.seat ? _activeDraftSeatModel() : _draftProfileModel;
                                    unawaited(_loadOptions(vendor, targetM));
                                  },
                                  supportsAgentPage: _supportsAgentPage,
                                  profileDefaultModel: _draftProfileModel,
                                  seatModel: _draftSeatModel,
                                  followDefault: _draftFollowDefault,
                                  verified: liveSettings?.modelVerified ?? m?.modelVerified ?? false,
                                  selectedEffort: _draftEffort,
                                  catalog: _catalog,
                                  options: _modelOptions[(vendor, _inRoom && _modelScope == ModelEditScope.seat ? _activeDraftSeatModel() : _draftProfileModel)],
                                  optionsError: _optionsError,
                                  refreshingCatalog: _refreshingCatalog,
                                  loadingOptions: _loadingOptions,
                                  onSelectModel: (picked) {
                                    setState(() {
                                      if (!_inRoom || _modelScope == ModelEditScope.profile) {
                                        _draftProfileModel = picked;
                                        if (_draftFollowDefault) _draftSeatModel = picked;
                                      } else {
                                        _draftFollowDefault = false;
                                        _draftSeatModel = picked;
                                      }
                                    });
                                    unawaited(_loadOptions(vendor, picked));
                                  },
                                  onRestoreFollowDefault: () {
                                    setState(() {
                                      _draftFollowDefault = true;
                                      _draftSeatModel = _draftProfileModel;
                                    });
                                    unawaited(_loadOptions(vendor, _draftProfileModel));
                                  },
                                  onEffortChanged: (eff) => setState(() => _draftEffort = eff),
                                  onRefreshCatalog: isKnownVendor ? () async {
                                    await _loadCatalog(vendor, refresh: true);
                                    if (mounted) await _loadOptions(vendor, _inRoom && _modelScope == ModelEditScope.seat ? _activeDraftSeatModel() : _draftProfileModel, refresh: true);
                                  } : null,
                                ),
                              AgentPageTab.permission => PermissionTab(
                                  vendor: vendor,
                                  isCustomAcp: !isKnownVendor,
                                  model: _activeDraftSeatModel(),
                                  settings: liveSettings,
                                  options: _modelOptions[(vendor, _activeDraftSeatModel())],
                                  supportsAgentPage: _supportsAgentPage,
                                  selectedPreset: _draftPreset,
                                  planGate: _draftPlanGate,
                                  isolation: _draftIsolation,
                                  agentNameCtrl: _agentNameCtrl,
                                  approvalsReviewer: _draftApprovalsReviewer,
                                  rulesDoc: _rulesDoc,
                                  rulesLoading: _rulesLoading,
                                  rulesBusy: _rulesBusy,
                                  rulesError: _rulesError,
                                  onPresetChanged: (p) => setState(() => _draftPreset = p),
                                  onPlanGateChanged: (v) => setState(() => _draftPlanGate = v),
                                  onIsolationChanged: (v) => setState(() => _draftIsolation = v),
                                  onApprovalsReviewerChanged: (v) => setState(() => _draftApprovalsReviewer = v),
                                  onSaveRules: _saveRules,
                                  onRefreshRules: () => unawaited(_loadRules()),
                                ),
                            },
                          ],
                        ),
                      ),
              ),

              // 固定底部保存栏（非系统席位展示统一待保存改动数 + 保存）
              if (!_isSystemSeat) ...[
                Divider(height: 1, color: c.divider),
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 10, 20, 12),
                  child: Row(
                    children: [
                      if (changes.isNotEmpty) ...[
                        Tag('待保存改动 ${changes.length} 项', color: c.accent, filled: true),
                        const SizedBox(width: 8),
                        TextButton(
                          onPressed: _saving
                              ? null
                              : () {
                                  _syncDraftFromBase(profile: _baseProfile, settings: _baseSettings);
                                  setState(() => _error = null);
                                },
                          child: const Text('重置'),
                        ),
                      ] else
                        Text('暂无未保存改动', style: TextStyle(fontSize: 12, color: c.textTertiary)),
                      const Spacer(),
                      TextButton(
                        onPressed: _saving ? null : () => Navigator.of(context).maybePop(),
                        child: const Text('关闭'),
                      ),
                      const SizedBox(width: 8),
                      FilledButton.icon(
                        onPressed: (changes.isEmpty || _saving) ? null : _onSavePressed,
                        icon: _saving
                            ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 1.8, color: Colors.white))
                            : const Icon(Icons.save_outlined, size: 16),
                        label: const Text('保存'),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

class _SteerDialog extends StatefulWidget {
  const _SteerDialog({required this.memberName});
  final String memberName;

  @override
  State<_SteerDialog> createState() => _SteerDialogState();
}

class _SteerDialogState extends State<_SteerDialog> {
  final _ctrl = TextEditingController();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text('插话给 ${widget.memberName}'),
      content: TextField(
        controller: _ctrl,
        autofocus: true,
        minLines: 2,
        maxLines: 4,
        decoration: const InputDecoration(hintText: '输入补充方向或纠偏提示，热注入当前回合…'),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(onPressed: () => Navigator.pop(context, _ctrl.text.trim()), child: const Text('发送插话')),
      ],
    );
  }
}
