import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/diagnostics.dart';
import '../data/backend.dart';
import '../data/events.dart';
import '../data/models.dart';
import 'process_parse.dart';

/// 计划里的一项（宿主把原生计划整理成 “[status] 内容” 的行）。
@immutable
class PlanItem {
  const PlanItem(this.text, this.status);
  final String text;

  /// completed / in_progress / pending / 其他原生取值。
  final String status;
  bool get done => status == 'completed' || status == 'done';
  bool get active => status == 'in_progress' || status == 'inProgress' || status == 'running';
}

/// 一个成员回合的执行过程：
/// * 0.6/0.7 优先消费 ProcessRef.summary 与 turn.process.updated.summary，折叠态与流程卡零额外 REST；
/// * 展开或进入完整过程页时按需读取概要、步骤、Unicode 码点游标续读（含 409 step_text_changed 重置）与去重文件证据。
class TurnProcess extends ChangeNotifier {
  TurnProcess({
    required this.backend,
    required this.roomId,
    required this.turnKey,
    ProcessSummary? initialSummary,
    this.capabilities = const HostCapabilities(),
  }) : summary = initialSummary {
    if (initialSummary != null) _revision = initialSummary.revision;
  }

  final RoomBackend backend;
  final String roomId;
  final String turnKey;
  final HostCapabilities capabilities;

  ProcessSummary? summary;
  ProcessPanel? panel;
  Object? error;
  List<ProcessStep> _steps = const [];
  List<ProcessStep>? _timeline;
  final _stepIndex = <String, int>{};
  List<ProcessStep> get steps => _steps;
  set steps(List<ProcessStep> next) {
    _steps = next;
    _timeline = null;
    _stepIndex.clear();
    for (final (i, step) in next.indexed) {
      _stepIndex[step.id] = i;
    }
  }

  ProcessStep? _step(String id) {
    final index = _stepIndex[id];
    return index == null ? null : _steps[index];
  }
  bool stepsLoaded = false;

  /// 已读取的步骤正文（多页时已拼接，保留 endOffset / textGeneration）。
  final Map<String, ProcessDetail> details = {};

  /// 0.7.0 去重后的回合文件证据与分页补丁缓存。
  TurnFilesPage? fileEvidence;
  bool filesLoading = false;
  final Map<String, TurnFilePatchPage> filePatches = {};
  final Set<String> filePatchLoading = {};
  final Set<String> filePatchFailed = {};

  bool _wantSteps = false;
  bool _wantFiles = false;
  bool _busy = false;
  bool _dirty = false;
  int _revision = -1;
  Timer? _refresh;
  Timer? _viewTimer;
  Json _viewPatch = {};
  bool _disposed = false;
  Future<void>? _filesInFlight;
  bool _filesDirty = false;
  final Set<String> _detailInFlight = {};

  bool get live => panel?.run.live ?? summary?.live ?? false;
  bool get expanded => panel != null && !panel!.view.collapsed;
  SourceMessageBrief? get sourceMessage => panel?.sourceMessage;

  /// 从消息 ProcessRef 或事件接收 0.6/0.7 摘要更新（不触发 REST）。
  void adoptSummary(ProcessSummary s, {bool notify = true}) {
    if (_disposed) return;
    if (identical(summary, s)) return;
    if (summary != null && s.revision > 0 && s.revision <= summary!.revision) return;
    summary = s;
    if (panel == null && !_wantSteps) {
      if (s.revision > _revision) _revision = s.revision;
    } else if (s.revision > _revision) {
      // 详情或步骤已加载时不要静默吞掉 revision，触发节流重拉保持 panel/steps 与最新摘要一致。
      _scheduleReload();
    }
    if (notify) _notify();
  }

  // ---------------------------------------------------------------------------
  // 读取
  // ---------------------------------------------------------------------------

  /// 卡片首次出现时调用：只读概要；进行中或已展开时再读步骤。
  Future<void> ensurePanel() async {
    if (panel != null || _busy) return;
    if (await _adoptCached()) return;
    await _reload();
  }

  /// 详情面板（或旧宿主上的流程卡片）：读取完整步骤与结构化文件清单。
  Future<void> ensureSteps() async {
    _wantSteps = true;
    if (stepsLoaded && panel != null) return;
    if (panel == null && !_busy && await _adoptCached()) return;
    await _reload();
  }

  /// 回合已经结束、版本也对得上：本机缓存的概要（和步骤）就是最新的，不用再问主机。
  bool get _settled {
    final p = panel;
    return p != null && !p.run.live && p.run.revision >= (summary?.revision ?? 0);
  }

  /// 先用本机缓存显示概要。已结束且版本对得上时直接用缓存（需要步骤时步骤也从缓存读），返回 true；
  /// 否则返回 false，由调用方照常向主机读取。滚动聊天记录时，每张过程卡片就不必各发一个请求。
  Future<bool> _adoptCached() async {
    final ProcessPanel? cached;
    try {
      cached = await backend.cachedProcessPanel(roomId, turnKey);
    } on Object catch (e) {
      DiagLog.record('process.cache', e);
      return false;
    }
    if (cached == null || _disposed || panel != null) return panel != null && _settled;
    panel = _viewPatch.isEmpty ? cached : cached.withView(cached.view.merge(_viewPatch));
    final s = cached.summary;
    if (s != null && (summary == null || s.revision >= summary!.revision)) summary = s;
    if (!_settled) {
      _notify();
      return false;
    }
    if (cached.run.revision > _revision) _revision = cached.run.revision;
    if (expanded) _wantSteps = true;
    if (_wantSteps && !stepsLoaded && !await _cachedSteps()) {
      _notify();
      return false;
    }
    _notify();
    return true;
  }

  /// 已结束回合的全部步骤都在本机缓存里（条数和概要一致、每步都已结束）时直接用。
  Future<bool> _cachedSteps() async {
    final p = panel;
    if (p == null) return false;
    final fileFmt = capabilities.fileEvidence ? 'structured' : null;
    final all = <ProcessStep>[];
    int? offset = 0;
    var total = -1;
    try {
      while (offset != null) {
        final page = await backend.cachedProcessSteps(roomId, turnKey, offset: offset, limit: 200, fileFormat: fileFmt);
        if (page == null || _disposed) return false;
        all.addAll(page.items);
        total = page.total;
        if (page.nextOffset != null && page.nextOffset! <= offset) return false;
        offset = page.nextOffset;
      }
    } on Object catch (e) {
      DiagLog.record('process.cacheSteps', e);
      return false;
    }
    if (all.length != total || (p.stepCount > 0 && all.length != p.stepCount) || all.any((s) => s.status.isLive)) return false;
    steps = all;
    stepsLoaded = true;
    _loadedLive = false;
    unawaited(_loadInlineDetails(all).then((_) => _notify(), onError: (Object e) => DiagLog.record('process.details', e)));
    return true;
  }

  /// 详情面板打开“文件”页时：0.7 优先走 /process/files 去重接口，否则读取变更步骤正文拆分。
  void ensureFileDetails() {
    if (capabilities.fileEvidence) {
      unawaited(loadFiles());
      return;
    }
    for (final s in steps) {
      final a = s.group == 'changes' || (s.group == 'tools' && actionOf(s)?.kind == ActionKind.edit);
      if (a) ensureDetail(s);
    }
  }

  /// 0.7.0 拉取去重后的回合文件证据列表（/process/files）。
  Future<void> loadFiles({bool force = false}) async {
    if (_disposed || !capabilities.fileEvidence) return;
    _wantFiles = true;
    if (fileEvidence != null && !force && !filesLoading) return;
    if (_filesInFlight != null) {
      if (force) _filesDirty = true;
      await _filesInFlight;
      return;
    }
    final completer = Completer<void>();
    _filesInFlight = completer.future;
    filesLoading = true;
    try {
      do {
        _filesDirty = false;
        final all = <TurnFileEvidence>[];
        int? offset = 0;
        TurnFilesPage? first;
        while (offset != null) {
          final page = await backend.processFiles(roomId, turnKey, offset: offset, limit: 100);
          if (_disposed) return;
          first ??= page;
          all.addAll(page.items);
          offset = page.nextOffset;
        }
        if (first != null) {
          final prevVersions = {
            for (final item in fileEvidence?.items ?? const <TurnFileEvidence>[]) item.id: item.patchVersion,
          };
          for (final item in all) {
            final oldVer = prevVersions[item.id];
            if (oldVer != null && oldVer != item.patchVersion) {
              filePatches.remove(item.id);
              filePatchFailed.remove(item.id);
            }
          }
          fileEvidence = TurnFilesPage(
            items: all,
            changedCount: first.changedCount,
            readCount: first.readCount,
            proposedCount: first.proposedCount,
            total: first.total,
            offset: 0,
          );
        }
      } while (_filesDirty && !_disposed);
    } on BackendException {
      // 宿主尚未启用或临时失败时，界面自动回退到步骤推导的 files。
    } on Object {
      // 忽略网络瞬断，保持已有回退数据。
    } finally {
      filesLoading = false;
      _filesInFlight = null;
      if (!completer.isCompleted) completer.complete();
      _notify();
    }
  }

  /// 0.7.0 按需分页加载单个文件的统一 diff，并处理 409 turn_file_changed。
  Future<void> loadFilePatch(TurnFileEvidence file, {bool more = false}) async {
    if (_disposed || file.patchLength == 0 || filePatchLoading.contains(file.id)) return;
    filePatchLoading.add(file.id);
    filePatchFailed.remove(file.id);
    _notify();
    try {
      await _fetchFilePatch(file, more: more, allowRetry: true);
    } on Object {
      filePatchFailed.add(file.id);
    } finally {
      filePatchLoading.remove(file.id);
      _notify();
    }
  }

  Future<void> _fetchFilePatch(TurnFileEvidence file, {required bool more, required bool allowRetry}) async {
    final prev = more ? filePatches[file.id] : null;
    final offset = prev?.nextOffset ?? 0;
    try {
      final page = await backend.processFilePatch(
        roomId,
        turnKey,
        file.id,
        offset: offset,
        limit: 16384,
        version: file.patchVersion,
      );
      if (_disposed) return;
      filePatches[file.id] = prev == null
          ? page
          : TurnFilePatchPage(
              file: page.file,
              text: prev.text + page.text,
              offset: 0,
              endOffset: page.endOffset,
              total: page.total,
              nextOffset: page.nextOffset,
            );
    } on BackendException catch (e) {
      if (allowRetry && e.status == 409 && e.code == 'turn_file_changed') {
        filePatches.remove(file.id);
        await loadFiles(force: true);
        final refreshed = fileEvidence?.items.where((x) => x.id == file.id).firstOrNull;
        if (refreshed != null && !_disposed) {
          await _fetchFilePatch(refreshed, more: false, allowRetry: false);
          return;
        }
      }
      rethrow;
    }
  }

  // Do not restart this timer for each token. A busy stream may never go
  // quiet long enough for a trailing debounce to fire.
  void _scheduleReload() {
    _refresh ??= Timer(const Duration(milliseconds: 220), () {
      _refresh = null;
      if (!_disposed) unawaited(_reload());
    });
  }

  Future<void> _reload() async {
    if (_disposed) return;
    if (_busy) {
      _dirty = true;
      return;
    }
    _busy = true;
    try {
      do {
        _dirty = false;
        final p = await backend.processPanel(roomId, turnKey);
        if (_disposed) return;
        // 本地刚改过、尚未写回的折叠偏好优先。
        panel = _viewPatch.isEmpty ? p : p.withView(p.view.merge(_viewPatch));
        if (p.summary != null && p.summary!.revision >= (summary?.revision ?? 0)) summary = p.summary;
        _revision = p.run.revision;
        error = null;
        if (expanded || p.run.live) _wantSteps = true;
        if (_wantSteps) await _loadSteps();
        if (_wantFiles && capabilities.fileEvidence) unawaited(loadFiles(force: true));
        _notify();
      } while (_dirty && !_disposed);
    } on Object catch (e) {
      if (_disposed) return;
      error = e;
      _notify();
    } finally {
      _busy = false;
    }
  }

  /// 上次读步骤以后，事件报告过变化的步骤（进行中的回合只重读从最早变化处开始的尾部）。
  final _changedSteps = <String>{};
  bool _changesUnknown = false;

  /// 上次读到的步骤属于进行中的回合（回合结束后整份重读一次，确保和主机完全一致）。
  bool _loadedLive = false;

  Future<void> _loadSteps() async {
    final fileFmt = capabilities.fileEvidence ? 'structured' : null;
    final live = panel?.run.live ?? false;
    // 步骤按首次出现排序、只会追加：进行中时从最早变化的那一步往后重读，前面没变的不再重传。
    var start = 0;
    if (stepsLoaded && live && _loadedLive && !_changesUnknown) {
      start = steps.length;
      for (final id in _changedSteps) {
        final i = _stepIndex[id];
        if (i != null && i < start) start = i;
      }
    }
    _changedSteps.clear();
    _changesUnknown = false;
    final tail = <ProcessStep>[];
    int? offset = start;
    while (offset != null) {
      final page = await backend.processSteps(
        roomId,
        turnKey,
        offset: offset,
        limit: 200,
        fileFormat: fileFmt,
      );
      if (_disposed) return;
      tail.addAll(page.items);
      if (page.nextOffset != null && page.nextOffset! <= offset) {
        throw const BackendException('工作过程分页游标没有前进');
      }
      offset = page.nextOffset;
    }
    var all = start == 0 ? tail : [...steps.take(start), ...tail];
    if (start > 0 && all.map((x) => x.id).toSet().length != all.length) {
      // 顺序和预期不一致（不该发生）：整份重读。
      _changesUnknown = true;
      return _loadSteps();
    }
    steps = all;
    stepsLoaded = true;
    _loadedLive = live;
    for (final s in tail) {
      final known = details[s.id];
      if (known == null) continue;
      if (!s.hasText || (isInline(s) && (_replaced(s, known) || _completePreview(s)))) {
        details.remove(s.id);
        _detailLoads.remove(s.id);
        failedDetails.remove(s.id);
      }
    }
    // 步骤先显示出来，正文随后并行补齐（经转发时逐条串行要等很久）。
    _notify();
    await _loadInlineDetails(tail);
    // 已展开的长输出：按后端返回的 Unicode 码点游标（endOffset/resumeOffset）续读新增部分。
    await _inParallel([
      for (final id in details.keys.toList())
        if (_step(id) case final s? when !isInline(s))
          if (_replaced(s, details[id]!))
            () => _fetchDetail(id, reset: true)
          else if (s.detailLength > details[id]!.resumeOffset && details[id]!.nextOffset == null)
            () => _fetchDetail(id),
    ]);
  }

  static bool _completePreview(ProcessStep s) =>
      s.preview != null && s.preview!.runes.length >= s.detailLength;

  static bool _replaced(ProcessStep s, ProcessDetail previous) =>
      (s.textGeneration != null && s.textGeneration != previous.textGeneration) || s.detailLength < previous.total;

  /// Preserve the user's paging position. Only append to a verified generation.
  Future<void> _loadInlineDetails(List<ProcessStep> all) => _inParallel([
        for (final s in all)
          if (isInline(s) && s.hasText && !_completePreview(s))
            if (details[s.id] case final known
                when known == null || _replaced(s, known) ||
                    (known.nextOffset == null && known.total < s.detailLength) ||
                    (s.kind == 'plan' && s.textGeneration == null))
              () => _readDetail(s.id, more: known != null && capabilities.detailGeneration &&
                  known.total < s.detailLength && !_replaced(s, known)),
      ]);

  /// 最多 [width] 个请求同时进行。
  static Future<void> _inParallel(List<Future<void> Function()> jobs, {int width = 4}) async {
    if (jobs.isEmpty) return;
    var next = 0;
    Future<void> worker() async {
      while (next < jobs.length) {
        await jobs[next++]();
      }
    }

    await Future.wait([for (var i = 0; i < width && i < jobs.length; i++) worker()]);
  }

  /// 读取（或续读）步骤正文。
  Future<void> loadDetail(String stepId, {bool more = false}) async {
    await _readDetail(stepId, more: more);
    _notify();
  }

  Future<void> _readDetail(String stepId, {required bool more}) async {
    if (_disposed || _detailInFlight.contains(stepId)) return;
    failedDetails.remove(stepId);
    try {
      await _fetchDetail(stepId, reset: !more && details.containsKey(stepId));
    } on Object catch (e) {
      error = e;
      failedDetails.add(stepId);
    }
  }

  /// 读取失败的步骤详情（界面给出重试）。
  final failedDetails = <String>{};
  final _detailLoads = <String>{};

  /// 步骤展开着却还没有全文时调用（包括宿主默认展开的步骤）：每个步骤只自动读一次，
  /// 之后的增量由 [_loadSteps] 追加，失败后等用户点重试。
  void ensureDetail(ProcessStep s) {
    if (_disposed || !s.hasText || details.containsKey(s.id) || !_detailLoads.add(s.id)) return;
    unawaited(loadDetail(s.id));
  }

  /// The progress tab loads step headers separately and can stay open without
  /// a process panel. Fetch only the newly appended text when its preview fills.
  void ensureProgressText(ProcessStep step) {
    if (_disposed || failedDetails.contains(step.id) || _detailInFlight.contains(step.id)) return;
    final known = details[step.id];
    if (known == null) {
      ensureDetail(step);
    } else if (_replaced(step, known) || (known.nextOffset == null && known.total < step.detailLength)) {
      unawaited(loadDetail(step.id, more: capabilities.detailGeneration && !_replaced(step, known)));
    }
  }

  Future<void> _fetchDetail(String stepId, {bool reset = false, bool allowResetRetry = true}) async {
    if (_disposed || !_detailInFlight.add(stepId)) return;
    try {
      final prev = reset ? null : details[stepId];
      final stepMeta = _step(stepId);
      // F7：超长非内联终端输出首次打开时用 tail=4096 快速展示末尾内容，减少一次性传输体积。
      final useTail = prev == null &&
          !reset &&
          stepMeta != null &&
          !isInline(stepMeta) &&
          stepMeta.detailLength > 16384;
      final offset = prev == null ? 0 : prev.resumeOffset;
      final gen = prev != null && capabilities.detailGeneration ? prev.textGeneration : null;
      try {
        // 已结束的步骤正文不会再变：本机缓存里有完整的一份就直接用。
        ProcessDetail? d;
        if (prev == null && !useTail && stepMeta != null && !stepMeta.status.isLive && _settled) {
          final cached = await backend.cachedProcessDetail(roomId, turnKey, stepId, offset: 0, limit: 16384);
          if (cached != null && cached.nextOffset == null && cached.total == stepMeta.detailLength &&
              !_replaced(stepMeta, cached)) {
            d = cached;
          }
        }
        d ??= await backend.processDetail(
          roomId,
          turnKey,
          stepId,
          offset: offset,
          limit: 16384,
          generation: gen,
          tail: useTail ? 4096 : null,
        );
        if (_disposed) return;
        details[stepId] = prev == null
            ? d
            : ProcessDetail(
                step: d.step,
                text: prev.text + d.text,
                offset: prev.offset,
                endOffset: d.endOffset ?? (offset + d.text.runes.length),
                total: d.total,
                nextOffset: d.nextOffset,
                textGeneration: d.textGeneration,
              );
      } on BackendException catch (e) {
        if (allowResetRetry && e.status == 409 && e.code == 'step_text_changed') {
          details.remove(stepId);
          _detailInFlight.remove(stepId);
          await _fetchDetail(stepId, reset: true, allowResetRetry: false);
          return;
        }
        rethrow;
      }
    } finally {
      _detailInFlight.remove(stepId);
    }
  }

  void onUpdated(ProcessUpdated e) {
    if (_disposed) return;
    if (e.revision > 0 && e.revision <= _revision) return;
    if (e.changed.isEmpty || e.overflow) _changesUnknown = true;
    for (final c in e.changed) {
      if (c['stepId'] case final String id) _changedSteps.add(id);
    }
    if (e.summary != null) {
      summary = e.summary;
      if (panel == null && !_wantSteps) {
        _revision = e.revision > 0 ? e.revision : summary!.revision;
        _notify();
        return;
      }
    }
    if (panel == null && !_wantSteps) return; // 卡片还没出现过，出现时再读
    _scheduleReload();
  }

  // ---------------------------------------------------------------------------
  // 折叠（true 表示折叠；本地立即生效，合并后写回宿主）
  // ---------------------------------------------------------------------------

  void setExpanded(bool open) {
    final p = panel;
    if (p == null) return;
    _apply({'collapsed': !open});
    if (open && !stepsLoaded) {
      _wantSteps = true;
      unawaited(_reload());
    }
  }

  /// 计划、公开进度默认展开（这是“中途输出”）；其余分组默认折叠。
  bool groupOpen(String group) {
    final explicit = panel?.view.groups[group];
    if (explicit != null) return !explicit;
    if (group == 'approvals') return steps.any((s) => s.group == 'approvals' && s.status.isLive);
    return group == 'plan' || group == 'progress' || group == 'usage';
  }

  void setGroupOpen(String group, bool open) => _apply({
        'groups': {group: !open},
      });

  bool stepOpen(ProcessStep s) => !(panel?.view.steps[s.id] ?? s.defaultCollapsed);

  void setStepOpen(ProcessStep s, bool open) {
    _apply({
      'steps': {s.id: !open},
    });
    if (open) ensureDetail(s);
  }

  void _apply(Json patch) {
    final p = panel;
    if (p == null) return;
    panel = p.withView(p.view.merge(patch));
    _viewPatch = {
      if (patch.containsKey('collapsed') || _viewPatch.containsKey('collapsed'))
        'collapsed': patch['collapsed'] ?? _viewPatch['collapsed'],
      'groups': {...?(_viewPatch['groups'] as Map?), ...?(patch['groups'] as Map?)},
      'steps': {...?(_viewPatch['steps'] as Map?), ...?(patch['steps'] as Map?)},
    };
    _viewTimer?.cancel();
    _viewTimer = Timer(const Duration(milliseconds: 450), () {
      final body = {
        for (final e in _viewPatch.entries)
          if (e.value is! Map || (e.value as Map).isNotEmpty) e.key: e.value,
      };
      _viewPatch = {};
      if (body.isNotEmpty) {
        unawaited(backend.setProcessView(roomId, turnKey, body).then((_) {}, onError: (Object err) {
          DiagLog.record('process.setView', err);
        }));
      }
    });
    _notify();
  }

  // ---------------------------------------------------------------------------
  // 派生
  // ---------------------------------------------------------------------------

  static bool isInline(ProcessStep s) =>
      s.kind == 'plan' || s.kind == 'narration' || s.kind == 'summary' || s.kind == 'toolProgress';

  String? textOf(String stepId) {
    final full = details[stepId]?.text;
    if (full != null) return full;
    final stepPreview = _step(stepId)?.preview;
    if (stepPreview != null) return stepPreview;
    if (stepId == '_summary_narration') return summary?.latestNarration;
    if (summary?.current?.stepId == stepId && summary?.current?.preview != null) return summary!.current!.preview;
    return summary?.recentSteps.where((r) => r.stepId == stepId).firstOrNull?.preview;
  }

  List<ProcessStep> stepsOf(String group) => [for (final s in steps) if (s.group == group) s];

  /// 按发生时间排列的步骤（不含用量；运行类只保留失败、换模型和整理上下文）。
  List<ProcessStep> get timeline => _timeline ??= _orderedSteps();

  List<ProcessStep> _orderedSteps() {
    final list = [
      for (final s in steps)
        if (s.group != 'usage' &&
            (s.group != 'run' || s.status.isBad || s.kind == 'modelChange' || s.kind == 'compaction'))
          s,
    ];
    list.sort((a, b) {
      final ta = a.startedAt ?? a.updatedAt, tb = b.startedAt ?? b.updatedAt;
      if (ta != null && tb != null) {
        final cmp = ta.compareTo(tb);
        if (cmp != 0) return cmp;
      } else if (ta != null || tb != null) {
        return ta == null ? 1 : -1;
      }
      return _stepIndex[a.id]!.compareTo(_stepIndex[b.id]!);
    });
    return List.unmodifiable(list);
  }

  /// 最近几步：流程卡片上显示。优先步骤列表，未加载时回退 summary.recentSteps。
  List<ProcessStep> recent([int count = 4]) {
    if (stepsLoaded) {
      final t = [for (final s in timeline) if (s.kind != 'activity') s];
      final list = t.isEmpty ? timeline : t;
      return list.length <= count ? list : list.sublist(list.length - count);
    }
    final rs = summary?.recentSteps ?? const <ProcessRecentStep>[];
    if (rs.isEmpty) return const [];
    final mapped = [
      for (final r in rs)
        ProcessStep(
          id: r.stepId,
          group: r.group,
          kind: r.kind,
          title: r.title,
          status: r.status,
          startedAt: r.at,
          updatedAt: r.updatedAt,
          preview: r.preview ?? r.detail,
          hasText: (r.preview ?? r.detail)?.isNotEmpty ?? false,
          attributes: {
            if (r.toolKind != null) 'toolKind': r.toolKind,
            if (r.server != null) 'server': r.server,
            if (r.tool != null) 'tool': r.tool,
            if (r.detail != null) 'inputSummary': r.detail,
          },
        ),
    ];
    return mapped.length <= count ? mapped : mapped.sublist(mapped.length - count);
  }

  TurnUsage get usage {
    if (stepsLoaded) return usageOf(steps);
    final s = summary;
    if (s != null && s.usage.isNotEmpty) return TurnUsage.fromSummary(s.usage);
    return const TurnUsage();
  }

  /// 本回合读过、改过的文件（变更正文未读取时只有路径）。
  List<FileTouch> get files => filesOf(steps, textOf);

  /// 改动的文件数：优先 0.7 去重文件清单；其次步骤解析；再其次 summary.counts。
  int get changedFileCount {
    if (fileEvidence != null) return fileEvidence!.changedCount;
    if (stepsLoaded) {
      final parsed = files.where((f) => f.changed).length;
      if (parsed > 0) return parsed;
      var n = 0;
      for (final s in steps) {
        if (s.group != 'changes') continue;
        final rawFiles = s.attributes['files'];
        final count = rawFiles is num
            ? rawFiles.toInt()
            : (rawFiles is List ? rawFiles.length : ((s.attributes['fileCount'] as num?)?.toInt() ?? 1));
        n += count > 0 ? count : 1;
      }
      return n;
    }
    final c = summary?.counts;
    if (c == null) return 0;
    return c.filesChanged > 0 ? c.filesChanged : c.changes;
  }

  /// 执行过的命令与圆桌工具（按时间）。
  List<(ProcessStep, StepAction)> get actions => [
        for (final s in timeline)
          if (actionOf(s) case final a?) (s, a),
      ];

  /// 正在进行的最新一步（优先审批与工具；未拉步骤时回退 summary.current）。
  ProcessStep? get current {
    if (stepsLoaded) {
      ProcessStep? best;
      for (final s in steps) {
        if (!s.status.isLive || s.group == 'run' || s.group == 'usage') continue;
        if (best == null || s.group == 'approvals' || (s.group == 'tools' && best.group != 'approvals')) best = s;
      }
      return best;
    }
    final cur = summary?.current;
    if (cur == null || !cur.status.isLive) return null;
    return ProcessStep(
      id: cur.stepId,
      group: cur.group,
      kind: cur.kind,
      title: cur.title,
      status: cur.status,
      startedAt: cur.at,
      updatedAt: cur.updatedAt,
      preview: cur.preview ?? cur.detail,
      hasText: (cur.preview ?? cur.detail)?.isNotEmpty ?? false,
      attributes: {
        if (cur.toolKind != null) 'toolKind': cur.toolKind,
        if (cur.server != null) 'server': cur.server,
        if (cur.tool != null) 'tool': cur.tool,
        if (cur.detail != null) 'inputSummary': cur.detail,
      },
    );
  }

  /// 最新一段公开进度（中途输出）。
  ProcessStep? get latestNarration {
    for (final s in steps.reversed) {
      if ((s.kind == 'narration' || s.kind == 'summary') && (textOf(s.id)?.trim().isNotEmpty ?? false)) return s;
    }
    final text = summary?.latestNarration?.trim();
    if (text != null && text.isNotEmpty) {
      return ProcessStep(
        id: '_summary_narration',
        group: 'progress',
        kind: 'narration',
        title: '公开进度',
        status: live ? StepStatus.running : StepStatus.done,
        preview: text,
        hasText: true,
      );
    }
    return null;
  }

  List<PlanItem> get plan {
    final s = steps.where((x) => x.kind == 'plan').lastOrNull;
    if (s == null) return const [];
    return parsePlan(textOf(s.id) ?? '');
  }

  static final _planLine = RegExp(r'^\[([^\]]+)\]\s*(.*)$');

  static List<PlanItem> parsePlan(String text) => [
        for (final line in text.split('\n'))
          if (_planLine.firstMatch(line.trim()) case final m?) PlanItem(m.group(2)!, m.group(1)!.trim()),
      ];

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _refresh?.cancel();
    _viewTimer?.cancel();
    super.dispose();
  }
}
