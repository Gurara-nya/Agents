import 'dart:async';

import 'package:flutter/foundation.dart';

import '../data/autocomplete_models.dart';
import '../data/backend.dart';
import '../data/models.dart';

/// 前端 Tab 输入补全控制器（严格前后端分离）：
/// - 不含任何大模型请求或提示词拼接逻辑，所有补全、模型拉取与统计均委托后端 `/api/v1/autocomplete/*`；
/// - 前端只负责：防抖节流、竞态版本号丢弃、灰字建议状态、逐词切分、动画/反馈状态与交互事件上报。
class AutocompleteController extends ChangeNotifier {
  RoomBackend? _backend;
  bool _disposed = false;

  bool supported = true;
  bool loaded = false;
  bool loadingConfig = false;
  bool predicting = false;
  String lastError = '';

  AutocompleteCatalog catalog = AutocompleteCatalog.fallback;
  AutocompleteSettings settings = const AutocompleteSettings();
  AutocompleteStats stats = const AutocompleteStats();

  /// 当前行内灰字建议（对应 [suggestionPrefix] 与 [suggestionRoomId]）。
  AutocompletePredictResult? current;
  String _suggestionPrefix = '';
  String? _suggestionRoomId;

  /// 会话级临时风格覆盖（Alt+M 快速切换时立即生效，同时异步持久化到后端）。
  AutocompleteStyle? _sessionStyle;

  Timer? _debounce;
  int _generation = 0;

  bool get enabled => supported && settings.enabled;
  String get suggestion => current?.completion ?? '';
  bool get hasSuggestion => suggestion.isNotEmpty;
  AutocompleteStyle get activeStyle => _sessionStyle ?? settings.style;
  String get activeModel => settings.activeProvider.model;

  void attach(RoomBackend backend) {
    _backend = backend;
    supported = true;
    loaded = false;
    lastError = '';
    clearSuggestion();
    unawaited(refreshAll());
  }

  void detach() {
    _debounce?.cancel();
    _debounce = null;
    _generation++;
    _backend = null;
    supported = true;
    loaded = false;
    loadingConfig = false;
    predicting = false;
    lastError = '';
    current = null;
    _suggestionPrefix = '';
    _suggestionRoomId = null;
    _sessionStyle = null;
    if (!_disposed) notifyListeners();
  }

  void applyRemoteSettings(AutocompleteSettings next) {
    settings = next;
    _sessionStyle = null;
    if (!next.enabled) clearSuggestion();
    if (!_disposed) notifyListeners();
  }

  Future<void> refreshAll() async {
    final b = _backend;
    if (b == null || _disposed) return;
    loadingConfig = true;
    notifyListeners();
    try {
      final results = await Future.wait([
        b.autocompleteCatalog(),
        b.autocompleteSettings(),
        b.autocompleteStats(),
      ]);
      if (_disposed || !identical(_backend, b)) return;
      catalog = results[0] as AutocompleteCatalog;
      settings = results[1] as AutocompleteSettings;
      stats = results[2] as AutocompleteStats;
      supported = true;
      loaded = true;
      lastError = '';
    } on BackendException catch (e) {
      if (_disposed || !identical(_backend, b)) return;
      if (e.status == 404 || e.status == 501) {
        supported = false;
        lastError = '';
      } else {
        lastError = e.message;
      }
    } on Object catch (e) {
      if (_disposed || !identical(_backend, b)) return;
      lastError = '$e';
    } finally {
      if (!_disposed && identical(_backend, b)) {
        loadingConfig = false;
        notifyListeners();
      }
    }
  }

  int _styleSeq = 0;

  Future<void> refreshStats() async {
    final b = _backend;
    if (b == null || !supported || _disposed) return;
    try {
      final next = await b.autocompleteStats();
      if (_disposed || !identical(_backend, b)) return;
      stats = next;
      notifyListeners();
    } on Object {
      // 统计刷新失败不影响主聊天
    }
  }

  Future<AutocompleteSettings> saveSettings(Json patch, {bool useEtag = true, int? styleSeq}) async {
    final b = _backend;
    if (b == null) throw const BackendException('尚未连接到主机');
    final updated = await b.updateAutocompleteSettings(
      patch,
      ifMatch: useEtag && settings.etag.isNotEmpty ? settings.etag : null,
    );
    if (_disposed || !identical(_backend, b)) return updated;
    if (styleSeq != null && styleSeq != _styleSeq) return updated;
    settings = updated;
    if (styleSeq == null || styleSeq == _styleSeq) _sessionStyle = null;
    if (!updated.enabled) clearSuggestion();
    lastError = '';
    notifyListeners();
    return updated;
  }

  Future<AutocompleteModelsResult> fetchModels({Json? override}) async {
    final b = _backend;
    if (b == null) throw const BackendException('尚未连接到主机');
    return b.autocompleteModels(override: override);
  }

  Future<AutocompleteTestResult> testConnection({Json? override}) async {
    final b = _backend;
    if (b == null) throw const BackendException('尚未连接到主机');
    return b.autocompleteTest(override: override);
  }

  Future<void> resetStats() async {
    final b = _backend;
    if (b == null || !supported || _disposed) return;
    final next = await b.resetAutocompleteStats();
    if (_disposed || !identical(_backend, b)) return;
    stats = next;
    notifyListeners();
  }

  /// 快速切换补全风格（Alt+M），立即生效并异步同步到后端。
  Future<AutocompleteStyle> cycleStyle() async {
    final next = activeStyle.next;
    final seq = ++_styleSeq;
    _sessionStyle = next;
    clearSuggestion();
    if (!_disposed) notifyListeners();
    if (_backend != null && supported) {
      unawaited(saveSettings({'style': next.wire}, useEtag: false, styleSeq: seq).then((_) {}, onError: (Object _) {}));
    }
    return next;
  }

  /// 输入变更时调用：自动处理已输入前缀命中残余建议、防抖与竞态取消。
  void onDraftChanged({
    required String roomId,
    required String prefix,
    String suffix = '',
    SendMode? mode,
    List<String> recipients = const [],
    String? replyToId,
    bool composing = false,
    bool caretAtEnd = true,
    bool mentionOpen = false,
    bool force = false,
  }) {
    _debounce?.cancel();
    _debounce = null;

    if (!enabled || _backend == null || composing || !caretAtEnd || mentionOpen) {
      _generation++;
      if (predicting || current != null) {
        predicting = false;
        current = null;
        _suggestionPrefix = '';
        notifyListeners();
      }
      return;
    }

    final trimmedLen = prefix.trim().length;
    if (prefix.isEmpty || (!force && trimmedLen < settings.minChars)) {
      _generation++;
      if (predicting || current != null || lastError.isNotEmpty) {
        predicting = false;
        current = null;
        _suggestionPrefix = '';
        lastError = '';
        notifyListeners();
      }
      return;
    }

    // 如果用户顺着当前灰字继续手打，无缝裁切前端重叠部分，避免闪烁。
    if (!force &&
        current != null &&
        _suggestionRoomId == roomId &&
        prefix.startsWith(_suggestionPrefix) &&
        prefix.length > _suggestionPrefix.length) {
      final typedDelta = prefix.substring(_suggestionPrefix.length);
      if (current!.completion.startsWith(typedDelta)) {
        final rest = current!.completion.substring(typedDelta.length);
        _suggestionPrefix = prefix;
        if (rest.isNotEmpty) {
          current = AutocompletePredictResult(
            completion: rest,
            mode: current!.mode,
            provider: current!.provider,
            model: current!.model,
            style: current!.style,
            latencyMs: current!.latencyMs,
            fromCache: true,
            contextTurns: current!.contextTurns,
          );
          notifyListeners();
          return;
        }
        current = null;
      } else {
        current = null;
      }
    } else if (force || prefix != _suggestionPrefix || _suggestionRoomId != roomId) {
      current = null;
    }

    final gen = ++_generation;
    final delay = force ? Duration.zero : Duration(milliseconds: settings.debounceMs);
    if (force) {
      unawaited(_runPredict(
        gen: gen,
        roomId: roomId,
        prefix: prefix,
        suffix: suffix,
        mode: mode,
        recipients: recipients,
        replyToId: replyToId,
        forceFresh: true,
      ));
    } else {
      predicting = false;
      notifyListeners();
      _debounce = Timer(delay, () {
        unawaited(_runPredict(
          gen: gen,
          roomId: roomId,
          prefix: prefix,
          suffix: suffix,
          mode: mode,
          recipients: recipients,
          replyToId: replyToId,
          forceFresh: false,
        ));
      });
    }
  }

  Future<void> _runPredict({
    required int gen,
    required String roomId,
    required String prefix,
    required String suffix,
    required SendMode? mode,
    required List<String> recipients,
    required String? replyToId,
    required bool forceFresh,
  }) async {
    final b = _backend;
    if (_disposed || b == null || gen != _generation || !enabled) return;
    predicting = true;
    lastError = '';
    notifyListeners();
    try {
      final res = await b.predictAutocomplete(
        AutocompletePredictRequest(
          roomId: roomId,
          prefix: prefix,
          suffix: suffix,
          mode: mode,
          recipients: recipients,
          replyToId: replyToId,
          forceFresh: forceFresh,
          style: activeStyle,
        ),
      );
      if (_disposed || gen != _generation) return;
      predicting = false;
      if (res.isError) {
        current = null;
        lastError = res.error;
      } else if (res.hasCompletion) {
        current = res;
        _suggestionPrefix = prefix;
        _suggestionRoomId = roomId;
        lastError = '';
      } else {
        current = null;
        lastError = '';
      }
      notifyListeners();
    } on BackendException catch (e) {
      if (_disposed || gen != _generation) return;
      predicting = false;
      current = null;
      if (e.status == 404 || e.status == 501) {
        supported = false;
        lastError = '';
      } else {
        lastError = e.message;
      }
      notifyListeners();
    } on Object catch (e) {
      if (_disposed || gen != _generation) return;
      predicting = false;
      current = null;
      lastError = '$e';
      notifyListeners();
    }
  }

  /// 整段采纳当前灰字，返回应插入的文本并上报统计。
  String acceptAll(String roomId) {
    final text = suggestion;
    if (text.isEmpty) return '';
    _debounce?.cancel();
    _generation++;
    current = null;
    _suggestionPrefix = '';
    predicting = false;
    notifyListeners();
    _reportEvent('accept', chars: text.length, roomId: roomId);
    return text;
  }

  /// 逐词/逐短语采纳当前灰字，返回应插入的片段，剩余灰字继续保留在输入框末尾。
  String acceptWord(String roomId, String currentPrefix) {
    final full = suggestion;
    if (full.isEmpty) return '';
    final chunk = takeNextWordChunk(full);
    if (chunk.isEmpty) return '';
    final rest = full.substring(chunk.length);
    if (rest.isEmpty) {
      return acceptAll(roomId);
    }
    _suggestionPrefix = currentPrefix + chunk;
    _suggestionRoomId = roomId;
    current = AutocompletePredictResult(
      completion: rest,
      mode: current!.mode,
      provider: current!.provider,
      model: current!.model,
      style: current!.style,
      latencyMs: current!.latencyMs,
      fromCache: true,
      contextTurns: current!.contextTurns,
    );
    notifyListeners();
    _reportEvent('partial_accept', chars: chunk.length, roomId: roomId);
    return chunk;
  }

  void dismiss({String? roomId, bool report = true}) {
    final had = hasSuggestion;
    _debounce?.cancel();
    _debounce = null;
    _generation++;
    predicting = false;
    current = null;
    _suggestionPrefix = '';
    lastError = '';
    if (!_disposed) notifyListeners();
    if (had && report) _reportEvent('dismiss', chars: 0, roomId: roomId);
  }

  void clearSuggestion() {
    dismiss(report: false);
  }

  void reportMessageSent(String roomId) {
    clearSuggestion();
    _reportEvent('send', chars: 0, roomId: roomId);
  }

  void _reportEvent(String event, {required int chars, String? roomId}) {
    final b = _backend;
    if (b == null || !supported || _disposed) return;
    unawaited(
      b.recordAutocompleteEvent(event, chars: chars, roomId: roomId).then(
        (updated) {
          if (!_disposed && identical(_backend, b)) {
            stats = updated;
            notifyListeners();
          }
        },
        onError: (Object _) {},
      ),
    );
  }

  @override
  void dispose() {
    _disposed = true;
    _debounce?.cancel();
    _debounce = null;
    super.dispose();
  }
}
