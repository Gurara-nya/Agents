import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/theme.dart';
import '../../data/backend.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../widgets/common.dart';
import '../widgets/flow_loading.dart';
import '../widgets/segmented_pill.dart';

String _fmtBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
}

String _fmtMs(int ms) {
  if (ms < 1000) return '${ms}ms';
  final sec = ms / 1000;
  if (sec < 60) return '${sec.toStringAsFixed(1)}s';
  final min = sec ~/ 60;
  final rem = (sec % 60).round();
  return '${min}m ${rem}s';
}

// ===========================================================================
// 1. 主机运维（Health + Settings + Storage + Diagnostics）
// ===========================================================================

class HostOpsPane extends StatefulWidget {
  const HostOpsPane({super.key});

  @override
  State<HostOpsPane> createState() => _HostOpsPaneState();
}

class _HostOpsPaneState extends State<HostOpsPane> {
  HostHealth? _health;
  HostSettingsDoc? _settings;
  HostStorage? _storage;
  HostDiagnostics? _diag;
  bool _loading = true;
  bool _saving = false;
  String? _error;
  String? _notice;

  final _idleCtrl = TextEditingController();
  final _parallelCtrl = TextEditingController();
  final _budgetCtrl = TextEditingController();
  final _scribeBatchCtrl = TextEditingController();
  final _retDaysCtrl = TextEditingController();
  final _retTurnsCtrl = TextEditingController();
  final _orchVendorCtrl = TextEditingController();
  final _orchPlanModelCtrl = TextEditingController();
  final _orchRoutineModelCtrl = TextEditingController();
  final _orchPlanEffortCtrl = TextEditingController();
  final _orchRoutineEffortCtrl = TextEditingController();
  bool _readingDs = false;
  final _orchApproveWaitCtrl = TextEditingController();
  int _orchMaxActiveRuns = 1;
  WorktreeMode _orchDefaultWorktree = WorktreeMode.auto;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  @override
  void dispose() {
    _idleCtrl.dispose();
    _parallelCtrl.dispose();
    _budgetCtrl.dispose();
    _scribeBatchCtrl.dispose();
    _retDaysCtrl.dispose();
    _retTurnsCtrl.dispose();
    _orchVendorCtrl.dispose();
    _orchPlanModelCtrl.dispose();
    _orchRoutineModelCtrl.dispose();
    _orchPlanEffortCtrl.dispose();
    _orchRoutineEffortCtrl.dispose();
    _orchApproveWaitCtrl.dispose();
    super.dispose();
  }

  void _syncSettingsControllers(HostSettingsDoc s) {
    _idleCtrl.text = '${s.idleMinutes}';
    _parallelCtrl.text = '${s.maxParallel}';
    _budgetCtrl.text = '${s.contextBudgetTokens}';
    _scribeBatchCtrl.text = '${s.scribeBatchSeconds}';
    _retDaysCtrl.text = '${s.retentionDays}';
    _retTurnsCtrl.text = '${s.retentionTurns}';
    final oc = s.orchestrator ?? const OrchestratorConfig();
    _orchVendorCtrl.text = oc.vendor;
    _orchPlanModelCtrl.text = oc.planningModel;
    _orchRoutineModelCtrl.text = oc.routineModel;
    _orchPlanEffortCtrl.text = oc.planningEffort;
    _orchRoutineEffortCtrl.text = oc.routineEffort;
    _orchApproveWaitCtrl.text = '${oc.approvalWaitWarnMinutes}';
    _orchMaxActiveRuns = oc.maxActiveRunsPerRoom.clamp(1, 3);
    _orchDefaultWorktree = oc.defaultWorktreeMode;
  }

  Future<void> _load() async {
    if (!mounted) return;
    final app = AppScope.read(context);
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      await Future.wait([
        if (app.capabilities.hostHealth || app.isDemo)
          app.backend.hostHealth().then((v) {
            if (!mounted) return;
            _health = v;
            app.hostHealth.value = v;
          }),
        if (app.capabilities.hostSettings || app.isDemo)
          app.backend.hostSettings().then((s) {
            if (!mounted) return;
            _settings = s;
            _syncSettingsControllers(s);
            app.hostMaxActiveRunsPerRoom.value = _orchMaxActiveRuns;
          }),
        if (app.capabilities.hostStorage || app.isDemo)
          app.backend.hostStorage().then((v) {
            if (mounted) _storage = v;
          }),
        if (app.capabilities.hostDiagnostics || app.isDemo)
          app.backend.hostDiagnostics().then((v) {
            if (mounted) _diag = v;
          }),
      ]);
    } on Object catch (e) {
      if (mounted) _error = '$e';
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _useDeepSeek() async {
    if (_readingDs || _saving) return;
    final app = AppScope.read(context);
    setState(() { _readingDs = true; _error = null; });
    try {
      final catalog = await app.modelCatalog(Vendor.deepseek);
      final picked = catalog.models.where((m) => m == 'deepseek-v4-flash').firstOrNull ?? catalog.models.firstOrNull;
      if (picked == null) throw const BackendException('DeepSeek Harness 没有返回模型');
      final options = await app.agentOptions(Vendor.deepseek, picked);
      if (!mounted) return;
      _orchVendorCtrl.text = 'deepseek';
      _orchPlanModelCtrl.text = _orchRoutineModelCtrl.text = picked;
      _orchPlanEffortCtrl.text = options.defaultReasoningEffort ?? 'default';
      _orchRoutineEffortCtrl.text = options.reasoningEfforts.contains('low') ? 'low' : _orchPlanEffortCtrl.text;
    } on Object catch (e) {
      if (mounted) setState(() => _error = '读取 DS 配置失败：$e');
    } finally {
      if (mounted) setState(() => _readingDs = false);
    }
  }

  Future<void> _saveSettings() async {
    final s = _settings;
    if (s == null || _saving || _readingDs) return;
    final app = AppScope.read(context);
    int? parsePosInt(String raw, String label, {int min = 1}) {
      final v = int.tryParse(raw.trim());
      if (v == null || v < min) {
        setState(() {
          _error = '「$label」必须是不小于 $min 的整数';
          _notice = null;
        });
        return null;
      }
      return v;
    }

    final idle = parsePosInt(_idleCtrl.text, '空闲回收分钟');
    if (idle == null) return;
    final parallel = parsePosInt(_parallelCtrl.text, '最大并行数');
    if (parallel == null) return;
    final budget = parsePosInt(_budgetCtrl.text, '上下文预算 Token', min: 512);
    if (budget == null) return;
    final scribeBatch = parsePosInt(_scribeBatchCtrl.text, '书记员合批秒数');
    if (scribeBatch == null) return;
    final retDays = parsePosInt(_retDaysCtrl.text, '保留天数');
    if (retDays == null) return;
    final retTurns = parsePosInt(_retTurnsCtrl.text, '保留回合数');
    if (retTurns == null) return;
    int? approveWait;
    if (app.capabilities.orchestratorV1 || app.isDemo) {
      approveWait = parsePosInt(_orchApproveWaitCtrl.text, '审批等待告警分钟');
      if (approveWait == null) return;
    }

    setState(() {
      _saving = true;
      _error = null;
      _notice = null;
    });
    try {
      final patch = <String, Object?>{
        'idleMinutes': idle,
        'maxParallel': parallel,
        'contextBudgetTokens': budget,
        'scribeBatchSeconds': scribeBatch,
        'retentionDays': retDays,
        'retentionTurns': retTurns,
        if (app.capabilities.orchestratorV1 || app.isDemo)
          'orchestrator': {
            if (_orchVendorCtrl.text.trim().isNotEmpty) 'vendor': _orchVendorCtrl.text.trim(),
            if (_orchPlanModelCtrl.text.trim().isNotEmpty) 'planningModel': _orchPlanModelCtrl.text.trim(),
            if (_orchRoutineModelCtrl.text.trim().isNotEmpty) 'routineModel': _orchRoutineModelCtrl.text.trim(),
            if (_orchPlanEffortCtrl.text.trim().isNotEmpty) 'planningEffort': _orchPlanEffortCtrl.text.trim(),
            if (_orchRoutineEffortCtrl.text.trim().isNotEmpty) 'routineEffort': _orchRoutineEffortCtrl.text.trim(),
            'defaultWorktreeMode': _orchDefaultWorktree.name,
            'maxActiveRunsPerRoom': _orchMaxActiveRuns,
            'approvalWaitWarnMinutes': approveWait,
          },
      };
      final saved = await app.backend.patchHostSettings(patch, etag: s.etag);
      if (!mounted) return;
      _syncSettingsControllers(saved);
      if (saved.orchestrator != null) {
        app.hostMaxActiveRunsPerRoom.value = saved.orchestrator!.maxActiveRunsPerRoom;
      }
      setState(() {
        _settings = saved;
        _notice = '主机配置已保存（v${saved.revision}）';
      });
    } on BackendException catch (e) {
      if (mounted) setState(() => _error = e.conflict ? '主机配置已在别处更新（412），请先刷新。' : e.message);
    } on Object catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    if (_loading) {
      return const Padding(padding: EdgeInsets.all(40), child: FlowLoading('正在读取主机状态'));
    }
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SectionLabel(
            '主机健康与后台队列',
            trailing: IconAction(icon: Icons.refresh_rounded, tooltip: '刷新主机状态', onTap: _load),
          ),
          if (_health != null)
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: c.card,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: (_health!.isDegraded ? c.warning : c.success).withValues(alpha: 0.4)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        _health!.isDegraded ? Icons.warning_amber_rounded : Icons.check_circle_outline_rounded,
                        size: 16,
                        color: _health!.isDegraded ? c.warning : c.success,
                      ),
                      const SizedBox(width: 8),
                      Text(
                        _health!.isDegraded ? '存在降级组件（${_health!.degraded.length}）' : '所有后台服务运行正常',
                        style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.text),
                      ),
                      const Spacer(),
                      Tag('钩子异常 ${_health!.hookFailures}', color: _health!.hookFailures > 0 ? c.warning : c.textTertiary),
                    ],
                  ),
                  for (final d in _health!.degraded) ...[
                    const SizedBox(height: 6),
                    Text(
                      '• ${d.component}（失败 ${d.failures} 次）${d.lastError == null ? '' : '：${d.lastError}'}',
                      style: TextStyle(fontSize: 11.5, color: c.warning),
                    ),
                  ],
                ],
              ),
            ),
          if (_settings != null) ...[
            const SizedBox(height: 14),
            SectionLabel('主机运行参数（v${_settings!.revision}）'),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              children: [
                _NumField(label: '预热保留（分钟）', controller: _idleCtrl),
                _NumField(label: '最大并发席位', controller: _parallelCtrl),
                _NumField(label: '上下文预算 (tok)', controller: _budgetCtrl),
                _NumField(label: '书记员批处理（秒）', controller: _scribeBatchCtrl),
                _NumField(label: '过程保留天数（0=永久）', controller: _retDaysCtrl),
                _NumField(label: '过程保留回合（0=永久）', controller: _retTurnsCtrl),
              ],
            ),
            if (app.capabilities.orchestratorV1 || app.isDemo) ...[
              const SizedBox(height: 12),
              const SectionLabel('圆桌指挥者默认配置（双档模型与隔离策略）'),
              Wrap(
                spacing: 10,
                runSpacing: 10,
                children: [
                  if (app.capabilities.deepseekHarness)
                    TextButton.icon(onPressed: _readingDs || _saving ? null : _useDeepSeek,
                        icon: const Icon(Icons.tune_rounded), label: Text(_readingDs ? '正在读取 DS 模型…' : '使用 DeepSeek Harness')),
                  _NumField(label: '运行时标识', controller: _orchVendorCtrl, numeric: false),
                  _NumField(label: '规划/裁决档模型', controller: _orchPlanModelCtrl, numeric: false),
                  _NumField(label: '日常跟进档模型', controller: _orchRoutineModelCtrl, numeric: false),
                  _NumField(label: '规划思考强度', controller: _orchPlanEffortCtrl, numeric: false),
                  _NumField(label: '日常思考强度', controller: _orchRoutineEffortCtrl, numeric: false),
                  _NumField(label: '审批久等提醒（分钟）', controller: _orchApproveWaitCtrl),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text('默认并行写隔离：', style: TextStyle(fontSize: 12, color: c.textSecondary)),
                  for (final m in WorktreeMode.values)
                    ChoiceChip(
                      label: Text(m.shortLabel, style: const TextStyle(fontSize: 11.5)),
                      selected: _orchDefaultWorktree == m,
                      onSelected: (_) => setState(() => _orchDefaultWorktree = m),
                      visualDensity: VisualDensity.compact,
                    ),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text('每圆桌并发 Run 上限：', style: TextStyle(fontSize: 12, color: c.textSecondary)),
                  for (final n in const [1, 2, 3])
                    ChoiceChip(
                      label: Text(n == 1 ? '1（单任务推荐）' : '$n 个并发', style: const TextStyle(fontSize: 11.5)),
                      selected: _orchMaxActiveRuns == n,
                      onSelected: (_) => setState(() => _orchMaxActiveRuns = n),
                      visualDensity: VisualDensity.compact,
                    ),
                ],
              ),
            ],
            const SizedBox(height: 10),
            Align(
              alignment: Alignment.centerRight,
              child: FilledButton.icon(
                onPressed: _saving ? null : _saveSettings,
                icon: _saving
                    ? const SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 1.8, color: Colors.white))
                    : const Icon(Icons.save_outlined, size: 15),
                label: const Text('保存主机配置'),
              ),
            ),
          ],
          if (_storage != null) ...[
            const SizedBox(height: 14),
            const SectionLabel('数据存储体积'),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(color: c.card, borderRadius: BorderRadius.circular(12)),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text('数据库 ${_fmtBytes(_storage!.bytes)}', style: monoStyle(context, size: 12, weight: FontWeight.w600)),
                      const SizedBox(width: 10),
                      Text('WAL ${_fmtBytes(_storage!.walBytes)}', style: monoStyle(context, size: 11.5, color: c.textSecondary)),
                      const Spacer(),
                      Tag(_storage!.sizeSource, mono: true),
                    ],
                  ),
                  if (_storage!.tables.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final t in _storage!.tables.take(8))
                          Tag('${t['name']}: ${t['rows'] ?? '-'} 行', mono: true),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ],
          if (_diag != null) ...[
            const SizedBox(height: 14),
            SectionLabel(
              '宿主诊断摘要',
              trailing: TextButton.icon(
                onPressed: () async {
                  final text = '${app.buildDiagnosticsReport()}\n\n[Host Diagnostics]\n'
                      'host=${_diag!.hostName} ${_diag!.hostVersion} python=${_diag!.pythonVersion} platform=${_diag!.platform}\n'
                      'db=${_fmtBytes(_diag!.dbBytes)} attachments=${_fmtBytes(_diag!.attachmentsBytes)}\n'
                      'errors=${_diag!.recentErrors.length}';
                  await Clipboard.setData(ClipboardData(text: text));
                  if (context.mounted) {
                    ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(content: Text('已复制完整前后端诊断报告')));
                  }
                },
                icon: const Icon(Icons.copy_rounded, size: 15),
                label: const Text('复制完整诊断'),
              ),
            ),
            Container(
              padding: const EdgeInsets.all(11),
              decoration: BoxDecoration(color: c.card, borderRadius: BorderRadius.circular(12)),
              child: Text(
                '${_diag!.hostName} · ${_diag!.hostVersion} · Python ${_diag!.pythonVersion} · ${_diag!.platform}\n'
                '数据库 ${_fmtBytes(_diag!.dbBytes)} · 附件 ${_fmtBytes(_diag!.attachmentsBytes)} · 近期错误 ${_diag!.recentErrors.length} 条',
                style: monoStyle(context, size: 11.5, color: c.textSecondary),
              ),
            ),
          ],
          if (_error != null) ...[const SizedBox(height: 8), Text(_error!, style: TextStyle(fontSize: 12, color: c.danger))],
          if (_notice != null) ...[const SizedBox(height: 8), Text(_notice!, style: TextStyle(fontSize: 12, color: c.success))],
        ],
      ),
    );
  }
}

class _NumField extends StatelessWidget {
  const _NumField({required this.label, required this.controller, this.numeric = true});
  final String label;
  final TextEditingController controller;
  final bool numeric;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return SizedBox(
      width: numeric ? 190 : 210,
      child: TextField(
        controller: controller,
        keyboardType: numeric ? TextInputType.number : TextInputType.text,
        style: monoStyle(context, size: 12, color: c.text),
        decoration: InputDecoration(
          isDense: true,
          labelText: label,
          labelStyle: TextStyle(fontSize: 11.5, color: c.textSecondary),
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
        ),
      ),
    );
  }
}

// ===========================================================================
// 2. 用量与账户限额（F19 / B30）
// ===========================================================================

class UsagePane extends StatefulWidget {
  const UsagePane({super.key});

  @override
  State<UsagePane> createState() => _UsagePaneState();
}

class _UsagePaneState extends State<UsagePane> {
  UsageReport? _report;
  bool _loading = true;
  bool _onlyCurrentRoom = false;
  int _seq = 0;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    if (!mounted) return;
    final app = AppScope.read(context);
    final seq = ++_seq;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final res = await app.backend.usageReport(roomId: _onlyCurrentRoom ? app.roomId : null);
      if (mounted && seq == _seq) setState(() => _report = res);
    } on Object catch (e) {
      if (mounted && seq == _seq) setState(() => _error = '$e');
    } finally {
      if (mounted && seq == _seq) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final r = _report;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              SizedBox(
                width: 180,
                child: SegmentedPill<bool>(
                  values: const [false, true],
                  selected: _onlyCurrentRoom,
                  height: 30,
                  label: (v) => v ? '当前圆桌' : '全主机',
                  onChanged: (v) {
                    setState(() => _onlyCurrentRoom = v);
                    unawaited(_load());
                  },
                ),
              ),
              const Spacer(),
              IconAction(icon: Icons.refresh_rounded, tooltip: '刷新用量', onTap: _loading ? null : _load),
            ],
          ),
          const SizedBox(height: 12),
          if (_loading)
            const Padding(padding: EdgeInsets.all(32), child: FlowLoading('正在读取用量'))
          else if (_error != null)
            Text(_error!, style: TextStyle(fontSize: 12, color: c.danger))
          else if (r != null) ...[
            Wrap(
              spacing: 10,
              runSpacing: 10,
              children: [
                _KpiTile(label: '总 Token', value: '${r.totalTokens}', color: c.accent),
                _KpiTile(label: '总回合数', value: '${r.totalTurns}', color: c.info),
                _KpiTile(label: '累计耗时', value: _fmtMs(r.totalDurationMs), color: c.success),
                _KpiTile(label: '限额状态', value: r.limitsStatus, color: r.limitsStatus == 'ok' ? c.success : c.textSecondary),
              ],
            ),
            if (r.rateLimits != null && r.rateLimits!.isNotEmpty) ...[
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(11),
                decoration: BoxDecoration(color: c.card, borderRadius: BorderRadius.circular(12)),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text('账户限额快照', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.text)),
                        const Spacer(),
                        if (r.checkedAt != null)
                          Text('核对于 ${clockLabel(r.checkedAt!)}', style: TextStyle(fontSize: 11, color: c.textTertiary)),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        for (final e in r.rateLimits!.entries) Tag('${e.key}: ${e.value}', mono: true),
                      ],
                    ),
                  ],
                ),
              ),
            ],
            if (r.byRun.isNotEmpty) ...[
              const SizedBox(height: 14),
              SectionLabel('按指挥运行归因（${r.byRun.length}）'),
              for (final br in r.byRun)
                Container(
                  margin: const EdgeInsets.only(bottom: 6),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(color: c.card, borderRadius: BorderRadius.circular(11)),
                  child: Row(
                    children: [
                      Icon(Icons.hub_outlined, size: 15, color: c.accent),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              (br['title'] ?? br['runId'] ?? '').toString(),
                              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.text),
                            ),
                            Text(
                              '成员 ${br['turns'] ?? 0} 轮 · 指挥唤醒 ${br['conductorTurns'] ?? 0} 次 · ${_fmtMs((br['durationMs'] as num?)?.toInt() ?? 0)}',
                              style: monoStyle(context, size: 11, color: c.textSecondary),
                            ),
                          ],
                        ),
                      ),
                      Tag(
                        '${((br['totalTokens'] as num?)?.toInt() ?? 0) ~/ 1000}k tok',
                        mono: true,
                        color: c.accent,
                      ),
                    ],
                  ),
                ),
            ],
            const SizedBox(height: 14),
            SectionLabel('按圆桌 / 成员 / 模型明细（${r.groups.length}）'),
            if (r.groups.isEmpty)
              Text('暂无用量记录。', style: TextStyle(fontSize: 12, color: c.textTertiary))
            else
              for (final g in r.groups)
                Container(
                  margin: const EdgeInsets.only(bottom: 7),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(color: c.card, borderRadius: BorderRadius.circular(11)),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Text(app.nameOf(g.memberId), style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.text)),
                          const SizedBox(width: 6),
                          Tag(g.model, mono: true),
                          const Spacer(),
                          Text(g.day, style: monoStyle(context, size: 11, color: c.textTertiary)),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '${g.turns} 回合（实测 ${g.measuredTurns}） · 输入 ${g.inputTokens}（缓存 ${g.cachedInputTokens}） · '
                        '输出 ${g.outputTokens}${g.reasoningOutputTokens > 0 ? '（含推理 ${g.reasoningOutputTokens}）' : ''} · ${_fmtMs(g.durationMs)}',
                        style: monoStyle(context, size: 11, color: c.textSecondary),
                      ),
                    ],
                  ),
                ),
          ],
        ],
      ),
    );
  }
}

class _KpiTile extends StatelessWidget {
  const _KpiTile({required this.label, required this.value, required this.color});
  final String label;
  final String value;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      width: 142,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.28)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: TextStyle(fontSize: 11, color: c.textTertiary)),
          const SizedBox(height: 4),
          Text(value, maxLines: 1, overflow: TextOverflow.ellipsis, style: monoStyle(context, size: 14, weight: FontWeight.w600, color: color)),
        ],
      ),
    );
  }
}

// ===========================================================================
// 3. 通用 ACP 运行时与定时自动化 / 主动观察（F19 / B31 & B32）
// ===========================================================================

class AcpAndAutomationsPane extends StatefulWidget {
  const AcpAndAutomationsPane({super.key});

  @override
  State<AcpAndAutomationsPane> createState() => _AcpAndAutomationsPaneState();
}

class _AcpAndAutomationsPaneState extends State<AcpAndAutomationsPane> {
  List<AcpProfile> _profiles = const [];
  List<AutomationRule> _automations = const [];
  ProactiveConfig? _proactive;
  List<ProactiveSuggestion> _suggestions = const [];
  bool _loading = true;
  bool _mutating = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    if (!mounted) return;
    final app = AppScope.read(context);
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      if (app.capabilities.runtimesAcpProfiles || app.isDemo) {
        final nextProfiles = await app.backend.listAcpProfiles();
        if (!mounted) return;
        _profiles = nextProfiles;
      }
      if (app.capabilities.hostAutomations || app.isDemo) {
        final nextAutos = await app.backend.listAutomations();
        if (!mounted) return;
        _automations = nextAutos;
        final rid = app.roomId;
        if (rid != null) {
          final nextPro = await app.backend.getProactive(rid);
          final nextSug = await app.backend.listSuggestions(rid);
          if (!mounted) return;
          _proactive = nextPro;
          _suggestions = nextSug;
        }
      }
    } on Object catch (e) {
      if (mounted) _error = '$e';
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _runMutation(Future<void> Function() action) async {
    if (_mutating) return;
    setState(() {
      _mutating = true;
      _error = null;
    });
    try {
      await action();
      if (mounted) await _load();
    } on Object catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _mutating = false);
    }
  }

  Future<void> _toggleAcp(AppController app, AcpProfile p, bool enable) => _runMutation(
        () => app.backend.updateAcpProfile(
          p.id,
          {'enabled': enable, 'termsAcknowledged': enable ? true : p.termsAcknowledged},
          etag: p.etag,
        ),
      );

  Future<void> _createAcpDialog(BuildContext context, AppController app) async {
    final payload = await showDialog<Json>(
      context: context,
      builder: (_) => const _CreateAcpDialog(),
    );
    if (payload == null || !mounted) return;
    await _runMutation(() => app.backend.createAcpProfile(payload));
  }

  Future<void> _createAutomationDialog(BuildContext context, AppController app) async {
    final rid = app.roomId;
    if (rid == null) return;
    final recipients = app.room?.memberIds.take(1).toList() ?? const <String>[];
    final allowObserve = app.capabilities.orchestratorMultiRun || app.isDemo;
    final payload = await showDialog<Json>(
      context: context,
      builder: (_) => _CreateAutomationDialog(
        roomId: rid,
        recipients: recipients,
        allowObserveMode: allowObserve,
      ),
    );
    if (payload == null || !mounted) return;
    await _runMutation(() => app.backend.createAutomation(payload));
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    if (_loading) {
      return const Padding(padding: EdgeInsets.all(40), child: FlowLoading('正在读取运行时配置'));
    }
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (app.capabilities.hostAutomations || app.isDemo) ...[
            SectionLabel(
              '定时自动化',
              trailing: TextButton.icon(
                onPressed: app.roomId == null ? null : () => _createAutomationDialog(context, app),
                icon: const Icon(Icons.add_rounded, size: 16),
                label: const Text('新建定时任务'),
              ),
            ),
            if (_automations.isEmpty)
              Text('暂无定时任务。', style: TextStyle(fontSize: 12, color: c.textTertiary))
            else
              for (final a in _automations)
                Container(
                  margin: const EdgeInsets.only(bottom: 7),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(color: c.card, borderRadius: BorderRadius.circular(11)),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(a.name, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.text)),
                            const SizedBox(height: 2),
                            Text(
                              '周 ${a.weekdays.join(',')} · ${a.time} (${a.timezone}) · ${a.prompt}',
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 11.5, color: c.textSecondary),
                            ),
                          ],
                        ),
                      ),
                      Switch(
                        value: a.enabled,
                        onChanged: _mutating
                            ? null
                            : (v) => _runMutation(() => app.backend.updateAutomation(a.id, {'enabled': v}, etag: a.etag)),
                      ),
                      IconAction(
                        icon: Icons.delete_outline_rounded,
                        tooltip: '删除',
                        onTap: _mutating
                            ? null
                            : () => _runMutation(() => app.backend.deleteAutomation(a.id, etag: a.etag)),
                      ),
                    ],
                  ),
                ),
            if (_proactive != null && app.roomId != null) ...[
              const SizedBox(height: 12),
              const SectionLabel('本圆桌主动观察模式'),
              SegmentedPill<String>(
                values: const ['off', 'observe', 'auto'],
                selected: _proactive!.mode,
                height: 32,
                label: (m) => switch (m) {
                  'observe' => '仅观察建议',
                  'auto' => '自动触发',
                  _ => '关闭',
                },
                onChanged: (m) async {
                  try {
                    final next = await app.backend.setProactive(app.roomId!, m, etag: _proactive!.etag);
                    if (mounted) setState(() => _proactive = next);
                  } on Object catch (e) {
                    if (mounted) setState(() => _error = '$e');
                  }
                },
              ),
              if (_suggestions.isNotEmpty) ...[
                const SizedBox(height: 8),
                for (final s in _suggestions)
                  Container(
                    margin: const EdgeInsets.only(bottom: 6),
                    padding: const EdgeInsets.all(9),
                    decoration: BoxDecoration(color: c.card, borderRadius: BorderRadius.circular(10)),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(s.reason, style: TextStyle(fontSize: 12, color: c.textSecondary)),
                        ),
                        if (s.reviewed)
                          Tag('已复核', color: c.success)
                        else
                          TextButton(
                            onPressed: _mutating || app.roomId == null
                                ? null
                                : () => _runMutation(() => app.backend.reviewSuggestion(app.roomId!, s.id)),
                            child: const Text('标记已复核'),
                          ),
                      ],
                    ),
                  ),
              ],
            ],
            const SizedBox(height: 16),
          ],
          if (app.capabilities.runtimesAcpProfiles || app.isDemo) ...[
            SectionLabel(
              '通用 ACP 运行时档案',
              trailing: TextButton.icon(
                onPressed: () => _createAcpDialog(context, app),
                icon: const Icon(Icons.add_rounded, size: 16),
                label: const Text('注册 ACP'),
              ),
            ),
            if (_profiles.isEmpty)
              Text('暂无自定义 ACP 运行时。注册并确认条款启用后，可在新建角色中选择。', style: TextStyle(fontSize: 12, color: c.textTertiary))
            else
              for (final p in _profiles)
                Container(
                  margin: const EdgeInsets.only(bottom: 8),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(color: c.card, borderRadius: BorderRadius.circular(11)),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Text(p.name, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.text)),
                                const SizedBox(width: 6),
                                Tag(p.effectiveVendor, mono: true),
                              ],
                            ),
                            const SizedBox(height: 3),
                            Text(p.executable, maxLines: 1, overflow: TextOverflow.ellipsis, style: monoStyle(context, size: 11, color: c.textTertiary)),
                            if (p.loginInstructions.isNotEmpty)
                              Text(p.loginInstructions, style: TextStyle(fontSize: 11, color: c.textSecondary)),
                          ],
                        ),
                      ),
                      Switch(
                        value: p.enabled,
                        onChanged: _mutating ? null : (v) => _toggleAcp(app, p, v),
                      ),
                    ],
                  ),
                ),
          ],
          if (_error != null) ...[const SizedBox(height: 8), Text(_error!, style: TextStyle(fontSize: 12, color: c.danger))],
        ],
      ),
    );
  }
}

class _CreateAcpDialog extends StatefulWidget {
  const _CreateAcpDialog();

  @override
  State<_CreateAcpDialog> createState() => _CreateAcpDialogState();
}

class _CreateAcpDialogState extends State<_CreateAcpDialog> {
  final _idCtrl = TextEditingController();
  final _nameCtrl = TextEditingController();
  final _exeCtrl = TextEditingController();
  final _argsCtrl = TextEditingController(text: '--stdio');
  final _modelsCtrl = TextEditingController();

  @override
  void dispose() {
    _idCtrl.dispose();
    _nameCtrl.dispose();
    _exeCtrl.dispose();
    _argsCtrl.dispose();
    _modelsCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final id = _idCtrl.text.trim();
    Navigator.pop<Json>(context, {
      'id': id,
      'name': _nameCtrl.text.trim().isEmpty ? id : _nameCtrl.text.trim(),
      'executable': _exeCtrl.text.trim(),
      'args': _argsCtrl.text.split(RegExp(r'\s+')).where((s) => s.isNotEmpty).toList(),
      'models': _modelsCtrl.text.split(RegExp(r'[,，]')).map((s) => s.trim()).where((s) => s.isNotEmpty).toList(),
      'enabled': false,
      'termsAcknowledged': false,
    });
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('注册通用 ACP 运行时'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(controller: _idCtrl, decoration: const InputDecoration(labelText: '档案 ID（如 claude-acp）', isDense: true)),
            const SizedBox(height: 8),
            TextField(controller: _nameCtrl, decoration: const InputDecoration(labelText: '显示名称', isDense: true)),
            const SizedBox(height: 8),
            TextField(controller: _exeCtrl, decoration: const InputDecoration(labelText: '本机可执行文件绝对路径', isDense: true)),
            const SizedBox(height: 8),
            TextField(controller: _argsCtrl, decoration: const InputDecoration(labelText: '启动参数（空格分隔）', isDense: true)),
            const SizedBox(height: 8),
            TextField(controller: _modelsCtrl, decoration: const InputDecoration(labelText: '可用模型（逗号分隔）', isDense: true)),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(onPressed: _submit, child: const Text('注册（默认停用）')),
      ],
    );
  }
}

class _CreateAutomationDialog extends StatefulWidget {
  const _CreateAutomationDialog({
    required this.roomId,
    required this.recipients,
    required this.allowObserveMode,
  });

  final String roomId;
  final List<String> recipients;
  final bool allowObserveMode;

  @override
  State<_CreateAutomationDialog> createState() => _CreateAutomationDialogState();
}

class _CreateAutomationDialogState extends State<_CreateAutomationDialog> {
  final _nameCtrl = TextEditingController();
  final _promptCtrl = TextEditingController();
  final _timeCtrl = TextEditingController(text: '17:30');
  final _weekdays = <int>{1, 2, 3, 4, 5};
  late String _autoMode;

  @override
  void initState() {
    super.initState();
    _autoMode = widget.allowObserveMode ? 'orchestrate_observe' : 'direct';
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _promptCtrl.dispose();
    _timeCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final prompt = _promptCtrl.text.trim();
    if (prompt.isEmpty) return;
    Navigator.pop<Json>(context, {
      'name': _nameCtrl.text.trim().isEmpty ? '定时巡检' : _nameCtrl.text.trim(),
      'roomId': widget.roomId,
      'prompt': prompt,
      'mode': _autoMode,
      'recipients': _autoMode == 'orchestrate_observe' ? const <String>[] : widget.recipients,
      'timezone': 'Asia/Shanghai',
      'weekdays': _weekdays.isEmpty ? [5] : (_weekdays.toList()..sort()),
      'time': _timeCtrl.text.trim(),
      'enabled': true,
    });
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('新建定时自动化'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(controller: _nameCtrl, decoration: const InputDecoration(labelText: '任务名称', isDense: true)),
            const SizedBox(height: 8),
            if (widget.allowObserveMode) ...[
              Wrap(
                spacing: 6,
                children: [
                  ChoiceChip(
                    label: const Text('指挥只读观察（推荐）', style: TextStyle(fontSize: 11.5)),
                    selected: _autoMode == 'orchestrate_observe',
                    onSelected: (_) => setState(() => _autoMode = 'orchestrate_observe'),
                  ),
                  ChoiceChip(
                    label: const Text('单成员点名', style: TextStyle(fontSize: 11.5)),
                    selected: _autoMode == 'direct',
                    onSelected: (_) => setState(() => _autoMode = 'direct'),
                  ),
                ],
              ),
              const SizedBox(height: 8),
            ],
            TextField(controller: _timeCtrl, decoration: const InputDecoration(labelText: '触发时间 (HH:MM)', isDense: true)),
            const SizedBox(height: 8),
            Wrap(
              spacing: 4,
              children: [
                for (var d = 1; d <= 7; d++)
                  FilterChip(
                    label: Text('周${'一二三四五六日'[d - 1]}'),
                    selected: _weekdays.contains(d),
                    onSelected: (v) => setState(() => v ? _weekdays.add(d) : _weekdays.remove(d)),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _promptCtrl,
              minLines: 2,
              maxLines: 4,
              decoration: InputDecoration(
                labelText: _autoMode == 'orchestrate_observe' ? '只读观察巡检目标' : '自动发送的指令正文',
                isDense: true,
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(onPressed: _submit, child: const Text('创建')),
      ],
    );
  }
}
