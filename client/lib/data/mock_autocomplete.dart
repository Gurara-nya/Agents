import 'dart:math';

import 'autocomplete_models.dart';
import 'models.dart';

/// 演示模式下的本地模拟补全服务：严格实现与后端 `/api/v1/autocomplete/*` 一致的契约，
/// 让用户在离线 `--demo` 模式下也能完整体验行内灰字、动效、模型目录、参数调节与统计面板。
class MockAutocomplete {
  MockAutocomplete() : _since = DateTime.now().millisecondsSinceEpoch ~/ 1000;

  final int _since;
  int _rev = 1;
  final Map<AutocompleteProviderId, String> _keys = {};

  AutocompleteSettings _settings = const AutocompleteSettings(
    etag: '"ac-1"',
    revision: 1,
    enabled: true,
    provider: AutocompleteProviderId.openai,
    style: AutocompleteStyle.balanced,
  );

  int _predictions = 14;
  int _aiPredictions = 10;
  int _cacheHits = 3;
  int _accepts = 8;
  int _partialAccepts = 3;
  int _dismisses = 2;
  int _charsAccepted = 196;
  int _messagesSent = 6;
  int _totalLatencyMs = 2480;
  int _latencySamples = 10;
  final Map<String, int> _byProvider = {'openai': 8, 'gemini': 2};

  AutocompleteCatalog catalog() => AutocompleteCatalog.fallback;

  AutocompleteSettings settings() => _settings;

  AutocompleteSettings updateSettings(Json patch, {String? ifMatch}) {
    if (ifMatch != null && ifMatch.isNotEmpty && ifMatch != _settings.etag) {
      throw StateError('revision_conflict');
    }
    final nextProviders = Map<AutocompleteProviderId, AutocompleteProviderConfig>.of(_settings.providers);
    final rawProviders = patch['providers'];
    if (rawProviders is Map) {
      for (final pid in AutocompleteProviderId.values) {
        final sub = rawProviders[pid.wire];
        if (sub is! Map) continue;
        var cur = nextProviders[pid] ?? AutocompleteSettings.defaultProviders[pid]!;
        if (sub['clearApiKey'] == true) {
          _keys.remove(pid);
          cur = cur.copyWith(hasApiKey: pid == AutocompleteProviderId.ollama, apiKeyMasked: '');
        } else if (sub['apiKey'] is String && (sub['apiKey'] as String).trim().isNotEmpty) {
          final k = (sub['apiKey'] as String).trim();
          _keys[pid] = k;
          cur = cur.copyWith(hasApiKey: true, apiKeyMasked: _maskKey(k));
        }
        if (sub['baseUrl'] is String) cur = cur.copyWith(baseUrl: (sub['baseUrl'] as String).trim());
        if (sub['model'] is String) cur = cur.copyWith(model: (sub['model'] as String).trim());
        if (sub['preset'] is String) cur = cur.copyWith(preset: (sub['preset'] as String).trim());
        nextProviders[pid] = cur;
      }
    }

    _rev++;
    _settings = _settings.copyWith(
      etag: '"ac-$_rev"',
      revision: _rev,
      enabled: patch['enabled'] as bool? ?? _settings.enabled,
      provider: patch.containsKey('provider') ? AutocompleteProviderId.fromWire(patch['provider'] as String?) : null,
      style: patch.containsKey('style') ? AutocompleteStyle.fromWire(patch['style'] as String?) : null,
      debounceMs: (patch['debounceMs'] as num?)?.toInt().clamp(100, 1200),
      minChars: (patch['minChars'] as num?)?.toInt().clamp(1, 10),
      maxTokens: (patch['maxTokens'] as num?)?.toInt().clamp(24, 240),
      temperature: (patch['temperature'] as num?)?.toDouble().clamp(0.0, 1.2),
      topP: (patch['topP'] as num?)?.toDouble().clamp(0.1, 1.0),
      reasoningEffort: patch.containsKey('reasoningEffort')
          ? AutocompleteReasoningEffort.fromWire(patch['reasoningEffort'] as String?)
          : null,
      timeoutSec: (patch['timeoutSec'] as num?)?.toDouble().clamp(3.0, 20.0),
      contextTurns: (patch['contextTurns'] as num?)?.toInt().clamp(0, 16),
      includeWorkspaceFiles: patch['includeWorkspaceFiles'] as bool?,
      autoTriggerAfterAccept: patch['autoTriggerAfterAccept'] as bool?,
      customPromptHint: patch['customPromptHint'] as String?,
      proxyUrl: patch['proxyUrl'] as String?,
      providers: nextProviders,
    );
    return _settings;
  }

  AutocompleteModelsResult listModels({Json? override}) {
    final pid = override?['provider'] is String
        ? AutocompleteProviderId.fromWire(override!['provider'] as String)
        : _settings.provider;
    final cat = AutocompleteCatalog.fallback.provider(pid);
    final list = pid == AutocompleteProviderId.openaiCompat
        ? [for (final p in cat.presets.values) ...p.models]
        : cat.models;
    return AutocompleteModelsResult(
      ok: true,
      provider: pid.wire,
      endpoint: '${cat.defaultBaseUrl}/models',
      count: list.length,
      models: list,
      latencyMs: 145,
    );
  }

  AutocompleteTestResult testConnection({Json? override}) {
    final pid = override?['provider'] is String
        ? AutocompleteProviderId.fromWire(override!['provider'] as String)
        : _settings.provider;
    final pCfg = _settings.providerConfig(pid);
    return AutocompleteTestResult(
      ok: true,
      provider: pid.wire,
      model: pCfg.model,
      latencyMs: 186,
      sample: '边界条件、幂等去重和超时回退逻辑',
    );
  }

  AutocompletePredictResult predict(
    AutocompletePredictRequest request, {
    List<String> artifactPaths = const [],
    String roomGoal = '',
  }) {
    if (!_settings.enabled) {
      return AutocompletePredictResult(mode: 'disabled', provider: _settings.provider.wire, style: _settings.style);
    }
    final prefix = request.prefix;
    if (!request.forceFresh && prefix.trim().length < _settings.minChars) {
      return AutocompletePredictResult(mode: 'idle', provider: _settings.provider.wire, style: _settings.style);
    }

    final style = request.style ?? _settings.style;
    final comp = _synthesizeCompletion(prefix, style, artifactPaths, roomGoal, request.mode);
    final hasKey = _settings.activeProvider.hasApiKey || !_settings.provider.requiresApiKey;
    final latency = hasKey ? 140 + (prefix.length % 90) : 18;

    if (comp.isNotEmpty) {
      _predictions++;
      if (hasKey) {
        _aiPredictions++;
        _totalLatencyMs += latency;
        _latencySamples++;
        _byProvider[_settings.provider.wire] = (_byProvider[_settings.provider.wire] ?? 0) + 1;
      }
    }

    return AutocompletePredictResult(
      completion: comp,
      mode: hasKey ? 'ai' : 'local_fallback',
      provider: _settings.provider.wire,
      model: hasKey ? _settings.activeProvider.model : 'local-heuristic',
      style: style,
      latencyMs: latency,
      fromCache: false,
      contextTurns: min(_settings.contextTurns, 6),
    );
  }

  AutocompleteStats stats() {
    final totalAccepts = _accepts + _partialAccepts;
    final avgLat = _latencySamples > 0 ? (_totalLatencyMs / _latencySamples).round() : 0;
    final acceptRate = _predictions > 0 ? double.parse(((totalAccepts / _predictions) * 100).clamp(0, 100).toStringAsFixed(1)) : 0.0;
    final cacheRate = _predictions > 0 ? double.parse(((_cacheHits / _predictions) * 100).clamp(0, 100).toStringAsFixed(1)) : 0.0;
    return AutocompleteStats(
      predictions: _predictions,
      aiPredictions: _aiPredictions,
      cacheHits: _cacheHits,
      accepts: _accepts,
      partialAccepts: _partialAccepts,
      dismisses: _dismisses,
      totalAccepts: totalAccepts,
      charsAccepted: _charsAccepted,
      messagesSent: _messagesSent,
      avgLatencyMs: avgLat,
      acceptRate: acceptRate,
      cacheHitRate: cacheRate,
      byProvider: Map.unmodifiable(_byProvider),
      since: _since,
    );
  }

  AutocompleteStats recordEvent(String event, {int chars = 0}) {
    final n = chars.clamp(0, 10000);
    switch (event) {
      case 'accept':
        _accepts++;
        _charsAccepted += n;
      case 'partial_accept':
        _partialAccepts++;
        _charsAccepted += n;
      case 'dismiss':
        _dismisses++;
      case 'send':
        _messagesSent++;
    }
    return stats();
  }

  AutocompleteStats resetStats() {
    _predictions = 0;
    _aiPredictions = 0;
    _cacheHits = 0;
    _accepts = 0;
    _partialAccepts = 0;
    _dismisses = 0;
    _charsAccepted = 0;
    _messagesSent = 0;
    _totalLatencyMs = 0;
    _latencySamples = 0;
    _byProvider.clear();
    return stats();
  }

  String _synthesizeCompletion(
    String prefix,
    AutocompleteStyle style,
    List<String> artifactPaths,
    String roomGoal,
    SendMode? sendMode,
  ) {
    final trimmed = prefix.trimRight();
    final pathToken = RegExp(r'([A-Za-z0-9_./\\-]{2,})$').firstMatch(prefix)?.group(1);
    if (pathToken != null) {
      final low = pathToken.toLowerCase();
      for (final p in artifactPaths) {
        final base = p.split('/').last;
        if (base.toLowerCase().startsWith(low) && base.length > pathToken.length) {
          return base.substring(pathToken.length);
        }
        if (p.toLowerCase().startsWith(low) && p.length > pathToken.length) {
          return p.substring(pathToken.length);
        }
      }
    }

    final phrases = <(String, String, String, String)>[
      ('帮我', '检查一下当前补丁的边界条件', '检查一下当前补丁的边界条件并核对测试覆盖', '检查一下当前补丁的边界条件、异常回退与单元测试覆盖，并把结论同步到会议桌跟踪面板'),
      ('请帮我', '复核一下这个方案', '复核一下这个重试方案有没有漏掉丢回执场景', '复核一下这个重试方案在写入前断网与写入后丢回执两种边界下是否严格幂等'),
      ('把', '测试跑一遍看看', '刚才的改动和双场景单测跑一遍并贴出结果', '刚才的改动整理成清晰的提交说明，补跑全部单测并更新会议桌纪要'),
      ('顺便', '补一下边界单测', '补一下连续超时 30s 退避上限的回归测试', '顺便检查有没有竞态或并发写锁冲突，并把边界测试一起补齐'),
      ('能不', '能顺便看下日志', '能顺便复核一下断网重连时的台账去重逻辑', '能顺便对比一下两种方案的吞吐和内存开销，给出明确推荐结论'),
      ('总结', '一下当前进展', '一下本轮圆桌共识和剩下的待办项', '一下本轮圆桌已达成的结论、待审批项与下一步分工，并对齐写入双轨纪要'),
      ('检查', '一下这个改动', '一下 src/sync/retry.py 里的退避上限处理', '一下 src/sync/retry.py 与 tests/test_retry.py 的边界条件，确保全部用例通过'),
      ('Please ', 'review the retry patch', 'review the retry patch and verify idempotency tests', 'review the retry patch, check edge cases for lost acks, and report test results to the board'),
      ('Can you ', 'verify this change?', 'verify this change against both disconnect scenarios?', 'verify this change against disconnect-before-write and lost-ack scenarios and summarize findings?'),
    ];
    for (final (key, concise, balanced, enhance) in phrases) {
      if (trimmed.endsWith(key)) {
        return switch (style) {
          AutocompleteStyle.concise => concise,
          AutocompleteStyle.balanced => balanced,
          AutocompleteStyle.promptEnhance => enhance,
        };
      }
    }

    if (sendMode == SendMode.discuss) {
      return switch (style) {
        AutocompleteStyle.concise => '，重点对齐边界风险',
        AutocompleteStyle.balanced => '，先各自给出方案优缺点再收敛一致结论',
        AutocompleteStyle.promptEnhance => '，请各位先分别指出潜在风险与取舍，两轮内收敛成可执行方案并写入双轨纪要',
      };
    }

    if (roomGoal.contains('重试') || artifactPaths.any((p) => p.contains('retry'))) {
      return switch (style) {
        AutocompleteStyle.concise => '，顺便核对幂等台账',
        AutocompleteStyle.balanced => '，重点确认断网与丢回执场景不会重复写入',
        AutocompleteStyle.promptEnhance => '，重点核对 WriteLedger 去重逻辑、退避上限以及双场景单测结果并同步到跟踪面板',
      };
    }

    return switch (style) {
      AutocompleteStyle.concise => '并补充验证结果',
      AutocompleteStyle.balanced => '并把关键结论和改动同步到会议桌',
      AutocompleteStyle.promptEnhance => '，给出具体改动点、潜在边界风险以及可直接执行的验收步骤',
    };
  }

  static String _maskKey(String k) => k.length <= 8 ? '*' * k.length : '${k.substring(0, 4)}...${k.substring(k.length - 4)}';
}
