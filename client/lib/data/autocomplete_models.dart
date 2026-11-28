import 'package:flutter/services.dart';

import 'models.dart';

/// 补全风格（与后端 `/api/v1/autocomplete/*` 契约一致）。
enum AutocompleteStyle {
  concise('concise', '极简', '3~12 字短词组，轻量无打扰'),
  balanced('balanced', '均衡', '6~22 字自然口语续写'),
  promptEnhance('prompt_enhance', '提示词增强', '15~45 字结构化可执行指令');

  const AutocompleteStyle(this.wire, this.label, this.description);
  final String wire;
  final String label;
  final String description;

  AutocompleteStyle get next => switch (this) {
        AutocompleteStyle.concise => AutocompleteStyle.balanced,
        AutocompleteStyle.balanced => AutocompleteStyle.promptEnhance,
        AutocompleteStyle.promptEnhance => AutocompleteStyle.concise,
      };

  static AutocompleteStyle fromWire(String? raw) => switch (raw) {
        'concise' => AutocompleteStyle.concise,
        'prompt_enhance' || 'detailed' => AutocompleteStyle.promptEnhance,
        _ => AutocompleteStyle.balanced,
      };
}

/// 补全服务商标识。
enum AutocompleteProviderId {
  openai('openai', 'OpenAI (GPT)'),
  gemini('gemini', 'Google Gemini'),
  openaiCompat('openai_compat', 'OpenAI 兼容'),
  ollama('ollama', '本地 Ollama');

  const AutocompleteProviderId(this.wire, this.label);
  final String wire;
  final String label;

  bool get requiresApiKey => this != AutocompleteProviderId.ollama;

  static AutocompleteProviderId fromWire(String? raw) => switch (raw) {
        'gemini' => AutocompleteProviderId.gemini,
        'openai_compat' => AutocompleteProviderId.openaiCompat,
        'ollama' => AutocompleteProviderId.ollama,
        _ => AutocompleteProviderId.openai,
      };
}

/// 推理深度（控制思考预算以降低补全延迟）。
enum AutocompleteReasoningEffort {
  auto('auto', '自动'),
  none('none', '关闭'),
  minimal('minimal', '极低'),
  low('low', '低'),
  medium('medium', '中');

  const AutocompleteReasoningEffort(this.wire, this.label);
  final String wire;
  final String label;

  static AutocompleteReasoningEffort fromWire(String? raw) => switch (raw) {
        'none' => AutocompleteReasoningEffort.none,
        'minimal' => AutocompleteReasoningEffort.minimal,
        'low' => AutocompleteReasoningEffort.low,
        'medium' => AutocompleteReasoningEffort.medium,
        _ => AutocompleteReasoningEffort.auto,
      };
}

class AutocompleteModelOption {
  const AutocompleteModelOption({
    required this.id,
    this.name = '',
    this.tag = '',
    this.desc = '',
  });

  final String id;
  final String name;
  final String tag;
  final String desc;

  String get displayName => name.isNotEmpty ? name : id;

  factory AutocompleteModelOption.fromJson(Json j) => AutocompleteModelOption(
        id: j['id'] as String? ?? '',
        name: j['name'] as String? ?? '',
        tag: j['tag'] as String? ?? '',
        desc: j['desc'] as String? ?? '',
      );
}

class AutocompleteCompatPreset {
  const AutocompleteCompatPreset({
    required this.id,
    required this.label,
    required this.baseUrl,
    this.docsUrl = '',
    this.models = const [],
  });

  final String id;
  final String label;
  final String baseUrl;
  final String docsUrl;
  final List<AutocompleteModelOption> models;

  factory AutocompleteCompatPreset.fromJson(String id, Json j) => AutocompleteCompatPreset(
        id: id,
        label: j['label'] as String? ?? id,
        baseUrl: j['baseUrl'] as String? ?? '',
        docsUrl: j['docsUrl'] as String? ?? '',
        models: [
          for (final m in (j['models'] as List? ?? const []))
            if (m is Map) AutocompleteModelOption.fromJson(m.cast<String, Object?>()),
        ],
      );
}

class AutocompleteProviderCatalog {
  const AutocompleteProviderCatalog({
    required this.id,
    required this.label,
    required this.defaultBaseUrl,
    required this.defaultModel,
    this.docsUrl = '',
    this.models = const [],
    this.presets = const {},
  });

  final AutocompleteProviderId id;
  final String label;
  final String defaultBaseUrl;
  final String defaultModel;
  final String docsUrl;
  final List<AutocompleteModelOption> models;
  final Map<String, AutocompleteCompatPreset> presets;

  factory AutocompleteProviderCatalog.fromJson(AutocompleteProviderId id, Json j) {
    final rawPresets = (j['presets'] as Map?)?.cast<String, Object?>() ?? const {};
    return AutocompleteProviderCatalog(
      id: id,
      label: j['label'] as String? ?? id.label,
      defaultBaseUrl: j['defaultBaseUrl'] as String? ?? '',
      defaultModel: j['defaultModel'] as String? ?? '',
      docsUrl: j['docsUrl'] as String? ?? '',
      models: [
        for (final m in (j['models'] as List? ?? const []))
          if (m is Map) AutocompleteModelOption.fromJson(m.cast<String, Object?>()),
      ],
      presets: {
        for (final e in rawPresets.entries)
          if (e.value is Map) e.key: AutocompleteCompatPreset.fromJson(e.key, (e.value as Map).cast<String, Object?>()),
      },
    );
  }
}

class AutocompleteCatalog {
  const AutocompleteCatalog({
    required this.providers,
    this.styles = AutocompleteStyle.values,
    this.reasoningEfforts = AutocompleteReasoningEffort.values,
  });

  final Map<AutocompleteProviderId, AutocompleteProviderCatalog> providers;
  final List<AutocompleteStyle> styles;
  final List<AutocompleteReasoningEffort> reasoningEfforts;

  AutocompleteProviderCatalog provider(AutocompleteProviderId id) => providers[id] ?? fallback.providers[id]!;

  factory AutocompleteCatalog.fromJson(Json j) {
    final rawProviders = (j['providers'] as Map?)?.cast<String, Object?>() ?? const {};
    final parsed = <AutocompleteProviderId, AutocompleteProviderCatalog>{};
    for (final pid in AutocompleteProviderId.values) {
      final entry = rawProviders[pid.wire];
      if (entry is Map) {
        parsed[pid] = AutocompleteProviderCatalog.fromJson(pid, entry.cast<String, Object?>());
      } else {
        parsed[pid] = fallback.providers[pid]!;
      }
    }
    return AutocompleteCatalog(
      providers: parsed,
      styles: [
        for (final s in (j['styles'] as List? ?? const [])) AutocompleteStyle.fromWire(s.toString()),
      ].isEmpty
          ? AutocompleteStyle.values
          : [for (final s in (j['styles'] as List)) AutocompleteStyle.fromWire(s.toString())],
      reasoningEfforts: [
        for (final r in (j['reasoningEfforts'] as List? ?? const [])) AutocompleteReasoningEffort.fromWire(r.toString()),
      ].isEmpty
          ? AutocompleteReasoningEffort.values
          : [for (final r in (j['reasoningEfforts'] as List)) AutocompleteReasoningEffort.fromWire(r.toString())],
    );
  }

  static const fallback = AutocompleteCatalog(
    providers: {
      AutocompleteProviderId.openai: AutocompleteProviderCatalog(
        id: AutocompleteProviderId.openai,
        label: 'OpenAI (GPT)',
        docsUrl: 'https://platform.openai.com/docs/models',
        defaultBaseUrl: 'https://api.openai.com/v1',
        defaultModel: 'gpt-5.4-mini',
        models: [
          AutocompleteModelOption(id: 'gpt-5.4-mini', tag: '极速强推', desc: '关闭推理延迟极低，中英文续写自然'),
          AutocompleteModelOption(id: 'gpt-5.4-nano', tag: '超低成本', desc: '轻量极速，支持 reasoning_effort=none'),
          AutocompleteModelOption(id: 'gpt-5-mini', tag: '均衡', desc: 'GPT-5 均衡版'),
          AutocompleteModelOption(id: 'gpt-4.1-mini', tag: '经典稳定', desc: '非推理模型，稳定可靠'),
          AutocompleteModelOption(id: 'gpt-4o-mini', tag: '经典兼容', desc: '广泛兼容、成本低'),
        ],
      ),
      AutocompleteProviderId.gemini: AutocompleteProviderCatalog(
        id: AutocompleteProviderId.gemini,
        label: 'Google Gemini API',
        docsUrl: 'https://ai.google.dev/gemini-api/docs/models',
        defaultBaseUrl: 'https://generativelanguage.googleapis.com/v1beta',
        defaultModel: 'gemini-2.5-flash-lite',
        models: [
          AutocompleteModelOption(id: 'gemini-2.5-flash-lite', tag: '极速推荐', desc: '延迟极低，适合实时灰字续写'),
          AutocompleteModelOption(id: 'gemini-2.5-flash', tag: '均衡推荐', desc: '语义更强，自动关思考提速'),
          AutocompleteModelOption(id: 'gemini-2.0-flash-lite', tag: '轻量兼容', desc: '稳定轻量版本'),
          AutocompleteModelOption(id: 'gemini-2.0-flash', tag: '经典快速', desc: '通用快速版本'),
        ],
      ),
      AutocompleteProviderId.openaiCompat: AutocompleteProviderCatalog(
        id: AutocompleteProviderId.openaiCompat,
        label: 'OpenAI 兼容 API',
        docsUrl: 'https://platform.openai.com/docs/api-reference/models/list',
        defaultBaseUrl: 'https://api.deepseek.com/v1',
        defaultModel: 'deepseek-chat',
        presets: {
          'deepseek': AutocompleteCompatPreset(
            id: 'deepseek',
            label: 'DeepSeek',
            baseUrl: 'https://api.deepseek.com/v1',
            docsUrl: 'https://api-docs.deepseek.com/quick_start/pricing',
            models: [AutocompleteModelOption(id: 'deepseek-chat', tag: '推荐', desc: 'DeepSeek-V3 快速补全模型')],
          ),
          'siliconflow': AutocompleteCompatPreset(
            id: 'siliconflow',
            label: '硅基流动',
            baseUrl: 'https://api.siliconflow.cn/v1',
            docsUrl: 'https://cloud.siliconflow.cn/models',
            models: [
              AutocompleteModelOption(id: 'Qwen/Qwen2.5-7B-Instruct', tag: '极速推荐', desc: '响应快、低成本'),
              AutocompleteModelOption(id: 'Qwen/Qwen3-8B', tag: '新款轻量', desc: 'Qwen3 系列轻量高效'),
              AutocompleteModelOption(id: 'deepseek-ai/DeepSeek-V3', tag: '强语义', desc: '复杂上下文续写更准'),
            ],
          ),
          'aliyun': AutocompleteCompatPreset(
            id: 'aliyun',
            label: '阿里云百炼',
            baseUrl: 'https://dashscope.aliyuncs.com/compatible-mode/v1',
            docsUrl: 'https://help.aliyun.com/zh/model-studio/models',
            models: [
              AutocompleteModelOption(id: 'qwen-turbo-latest', tag: '极速推荐', desc: '通义千问低延迟首选'),
              AutocompleteModelOption(id: 'qwen-flash', tag: '超快', desc: '高频短补全高性价比'),
              AutocompleteModelOption(id: 'qwen-plus-latest', tag: '均衡', desc: '语义更细腻'),
            ],
          ),
          'openrouter': AutocompleteCompatPreset(
            id: 'openrouter',
            label: 'OpenRouter',
            baseUrl: 'https://openrouter.ai/api/v1',
            docsUrl: 'https://openrouter.ai/models',
            models: [
              AutocompleteModelOption(id: 'openai/gpt-5.4-mini', tag: 'GPT 极速', desc: 'OpenAI GPT-5.4 Mini'),
              AutocompleteModelOption(id: 'google/gemini-2.5-flash-lite', tag: 'Gemini 极速', desc: 'Gemini Flash-Lite'),
              AutocompleteModelOption(id: 'deepseek/deepseek-chat-v3-0324', tag: 'DeepSeek', desc: 'DeepSeek V3'),
            ],
          ),
          'groq': AutocompleteCompatPreset(
            id: 'groq',
            label: 'Groq',
            baseUrl: 'https://api.groq.com/openai/v1',
            docsUrl: 'https://console.groq.com/docs/models',
            models: [
              AutocompleteModelOption(id: 'llama-3.1-8b-instant', tag: '超快', desc: '毫秒级推理速度'),
              AutocompleteModelOption(id: 'qwen/qwen3-32b', tag: '中英均衡', desc: '中文表现优秀'),
            ],
          ),
          'custom': AutocompleteCompatPreset(
            id: 'custom',
            label: '自定义',
            baseUrl: '',
            docsUrl: 'https://platform.openai.com/docs/models',
            models: [
              AutocompleteModelOption(id: 'gpt-5.4-mini', tag: 'GPT', desc: '标准 OpenAI 模型名'),
              AutocompleteModelOption(id: 'deepseek-chat', tag: 'DeepSeek', desc: 'DeepSeek 标准模型名'),
            ],
          ),
        },
      ),
      AutocompleteProviderId.ollama: AutocompleteProviderCatalog(
        id: AutocompleteProviderId.ollama,
        label: '本地 Ollama',
        docsUrl: 'https://ollama.com/library',
        defaultBaseUrl: 'http://127.0.0.1:11434',
        defaultModel: 'qwen2.5:1.5b',
        models: [
          AutocompleteModelOption(id: 'qwen2.5:1.5b', tag: '极速推荐', desc: '极低显存占用，实时响应'),
          AutocompleteModelOption(id: 'qwen2.5-coder:1.5b', tag: '代码向', desc: '适合开发技术词续写'),
          AutocompleteModelOption(id: 'qwen3:1.7b', tag: '新款轻量', desc: 'Qwen3 小尺寸模型'),
          AutocompleteModelOption(id: 'gemma3:1b', tag: '超轻量', desc: '纯 CPU 也能流畅跑'),
        ],
      ),
    },
  );
}

class AutocompleteProviderConfig {
  const AutocompleteProviderConfig({
    required this.baseUrl,
    required this.model,
    this.preset = '',
    this.hasApiKey = false,
    this.apiKeyMasked = '',
  });

  final String baseUrl;
  final String model;
  final String preset;
  final bool hasApiKey;
  final String apiKeyMasked;

  AutocompleteProviderConfig copyWith({
    String? baseUrl,
    String? model,
    String? preset,
    bool? hasApiKey,
    String? apiKeyMasked,
  }) =>
      AutocompleteProviderConfig(
        baseUrl: baseUrl ?? this.baseUrl,
        model: model ?? this.model,
        preset: preset ?? this.preset,
        hasApiKey: hasApiKey ?? this.hasApiKey,
        apiKeyMasked: apiKeyMasked ?? this.apiKeyMasked,
      );

  factory AutocompleteProviderConfig.fromJson(Json j, {String defaultBaseUrl = '', String defaultModel = ''}) =>
      AutocompleteProviderConfig(
        baseUrl: j['baseUrl'] as String? ?? defaultBaseUrl,
        model: j['model'] as String? ?? defaultModel,
        preset: j['preset'] as String? ?? '',
        hasApiKey: j['hasApiKey'] as bool? ?? false,
        apiKeyMasked: j['apiKeyMasked'] as String? ?? '',
      );
}

/// 后端保存的脱敏补全配置（API Key 仅由后端安全托管，前端只收脱敏状态）。
class AutocompleteSettings {
  const AutocompleteSettings({
    this.etag = '',
    this.revision = 0,
    this.enabled = true,
    this.provider = AutocompleteProviderId.openai,
    this.style = AutocompleteStyle.balanced,
    this.debounceMs = 260,
    this.minChars = 2,
    this.maxTokens = 96,
    this.temperature = 0.25,
    this.topP = 1.0,
    this.reasoningEffort = AutocompleteReasoningEffort.auto,
    this.timeoutSec = 8.5,
    this.contextTurns = 6,
    this.includeWorkspaceFiles = true,
    this.autoTriggerAfterAccept = true,
    this.customPromptHint = '',
    this.proxyUrl = '',
    this.providers = defaultProviders,
  });

  final String etag;
  final int revision;
  final bool enabled;
  final AutocompleteProviderId provider;
  final AutocompleteStyle style;
  final int debounceMs;
  final int minChars;
  final int maxTokens;
  final double temperature;
  final double topP;
  final AutocompleteReasoningEffort reasoningEffort;
  final double timeoutSec;
  final int contextTurns;
  final bool includeWorkspaceFiles;
  final bool autoTriggerAfterAccept;
  final String customPromptHint;
  final String proxyUrl;
  final Map<AutocompleteProviderId, AutocompleteProviderConfig> providers;

  AutocompleteProviderConfig providerConfig(AutocompleteProviderId id) => providers[id] ?? defaultProviders[id]!;
  AutocompleteProviderConfig get activeProvider => providerConfig(provider);

  static const defaultProviders = <AutocompleteProviderId, AutocompleteProviderConfig>{
    AutocompleteProviderId.openai: AutocompleteProviderConfig(
      baseUrl: 'https://api.openai.com/v1',
      model: 'gpt-5.4-mini',
    ),
    AutocompleteProviderId.gemini: AutocompleteProviderConfig(
      baseUrl: 'https://generativelanguage.googleapis.com/v1beta',
      model: 'gemini-2.5-flash-lite',
    ),
    AutocompleteProviderId.openaiCompat: AutocompleteProviderConfig(
      preset: 'deepseek',
      baseUrl: 'https://api.deepseek.com/v1',
      model: 'deepseek-chat',
    ),
    AutocompleteProviderId.ollama: AutocompleteProviderConfig(
      baseUrl: 'http://127.0.0.1:11434',
      model: 'qwen2.5:1.5b',
      hasApiKey: true,
    ),
  };

  AutocompleteSettings copyWith({
    String? etag,
    int? revision,
    bool? enabled,
    AutocompleteProviderId? provider,
    AutocompleteStyle? style,
    int? debounceMs,
    int? minChars,
    int? maxTokens,
    double? temperature,
    double? topP,
    AutocompleteReasoningEffort? reasoningEffort,
    double? timeoutSec,
    int? contextTurns,
    bool? includeWorkspaceFiles,
    bool? autoTriggerAfterAccept,
    String? customPromptHint,
    String? proxyUrl,
    Map<AutocompleteProviderId, AutocompleteProviderConfig>? providers,
  }) =>
      AutocompleteSettings(
        etag: etag ?? this.etag,
        revision: revision ?? this.revision,
        enabled: enabled ?? this.enabled,
        provider: provider ?? this.provider,
        style: style ?? this.style,
        debounceMs: debounceMs ?? this.debounceMs,
        minChars: minChars ?? this.minChars,
        maxTokens: maxTokens ?? this.maxTokens,
        temperature: temperature ?? this.temperature,
        topP: topP ?? this.topP,
        reasoningEffort: reasoningEffort ?? this.reasoningEffort,
        timeoutSec: timeoutSec ?? this.timeoutSec,
        contextTurns: contextTurns ?? this.contextTurns,
        includeWorkspaceFiles: includeWorkspaceFiles ?? this.includeWorkspaceFiles,
        autoTriggerAfterAccept: autoTriggerAfterAccept ?? this.autoTriggerAfterAccept,
        customPromptHint: customPromptHint ?? this.customPromptHint,
        proxyUrl: proxyUrl ?? this.proxyUrl,
        providers: providers ?? this.providers,
      );

  factory AutocompleteSettings.fromJson(Json j) {
    final rawProviders = (j['providers'] as Map?)?.cast<String, Object?>() ?? const {};
    final parsedProviders = <AutocompleteProviderId, AutocompleteProviderConfig>{};
    for (final pid in AutocompleteProviderId.values) {
      final def = defaultProviders[pid]!;
      final raw = rawProviders[pid.wire];
      parsedProviders[pid] = raw is Map
          ? AutocompleteProviderConfig.fromJson(
              raw.cast<String, Object?>(),
              defaultBaseUrl: def.baseUrl,
              defaultModel: def.model,
            )
          : def;
    }
    return AutocompleteSettings(
      etag: j['etag'] as String? ?? '',
      revision: (j['revision'] as num?)?.toInt() ?? 0,
      enabled: j['enabled'] as bool? ?? true,
      provider: AutocompleteProviderId.fromWire(j['provider'] as String?),
      style: AutocompleteStyle.fromWire(j['style'] as String?),
      debounceMs: ((j['debounceMs'] as num?)?.toInt() ?? 260).clamp(100, 1200),
      minChars: ((j['minChars'] as num?)?.toInt() ?? 2).clamp(1, 10),
      maxTokens: ((j['maxTokens'] as num?)?.toInt() ?? 96).clamp(24, 240),
      temperature: ((j['temperature'] as num?)?.toDouble() ?? 0.25).clamp(0.0, 1.2),
      topP: ((j['topP'] as num?)?.toDouble() ?? 1.0).clamp(0.1, 1.0),
      reasoningEffort: AutocompleteReasoningEffort.fromWire(j['reasoningEffort'] as String?),
      timeoutSec: ((j['timeoutSec'] as num?)?.toDouble() ?? 8.5).clamp(3.0, 20.0),
      contextTurns: ((j['contextTurns'] as num?)?.toInt() ?? 6).clamp(0, 16),
      includeWorkspaceFiles: j['includeWorkspaceFiles'] as bool? ?? true,
      autoTriggerAfterAccept: j['autoTriggerAfterAccept'] as bool? ?? true,
      customPromptHint: j['customPromptHint'] as String? ?? '',
      proxyUrl: j['proxyUrl'] as String? ?? '',
      providers: parsedProviders,
    );
  }
}

class AutocompletePredictRequest {
  const AutocompletePredictRequest({
    required this.prefix,
    this.suffix = '',
    this.roomId,
    this.mode,
    this.recipients = const [],
    this.replyToId,
    this.forceFresh = false,
    this.style,
  });

  final String prefix;
  final String suffix;
  final String? roomId;
  final SendMode? mode;
  final List<String> recipients;
  final String? replyToId;
  final bool forceFresh;
  final AutocompleteStyle? style;

  Json toJson() => {
        'roomId': ?roomId,
        'prefix': prefix,
        'suffix': suffix,
        'mode': ?mode?.name,
        'recipients': recipients,
        'replyToId': ?replyToId,
        'forceFresh': forceFresh,
        'style': ?style?.wire,
      };
}

class AutocompletePredictResult {
  const AutocompletePredictResult({
    this.completion = '',
    this.mode = 'idle',
    this.provider = 'openai',
    this.model = '',
    this.style = AutocompleteStyle.balanced,
    this.latencyMs = 0,
    this.fromCache = false,
    this.contextTurns = 0,
    this.error = '',
  });

  final String completion;
  final String mode; // ai | local_fallback | disabled | idle | error
  final String provider;
  final String model;
  final AutocompleteStyle style;
  final int latencyMs;
  final bool fromCache;
  final int contextTurns;
  final String error;

  bool get hasCompletion => completion.isNotEmpty;
  bool get isError => mode == 'error' && error.isNotEmpty;
  bool get isFallback => mode == 'local_fallback';

  factory AutocompletePredictResult.fromJson(Json j) => AutocompletePredictResult(
        completion: j['completion'] as String? ?? '',
        mode: j['mode'] as String? ?? 'idle',
        provider: j['provider'] as String? ?? 'openai',
        model: j['model'] as String? ?? '',
        style: AutocompleteStyle.fromWire(j['style'] as String?),
        latencyMs: (j['latencyMs'] as num?)?.toInt() ?? 0,
        fromCache: j['fromCache'] as bool? ?? false,
        contextTurns: (j['contextTurns'] as num?)?.toInt() ?? 0,
        error: j['error'] as String? ?? '',
      );
}

class AutocompleteModelsResult {
  const AutocompleteModelsResult({
    required this.ok,
    this.provider = '',
    this.endpoint = '',
    this.count = 0,
    this.models = const [],
    this.latencyMs = 0,
    this.error = '',
  });

  final bool ok;
  final String provider;
  final String endpoint;
  final int count;
  final List<AutocompleteModelOption> models;
  final int latencyMs;
  final String error;

  factory AutocompleteModelsResult.fromJson(Json j) => AutocompleteModelsResult(
        ok: j['ok'] as bool? ?? false,
        provider: j['provider'] as String? ?? '',
        endpoint: j['endpoint'] as String? ?? '',
        count: (j['count'] as num?)?.toInt() ?? 0,
        models: [
          for (final m in (j['models'] as List? ?? const []))
            if (m is Map) AutocompleteModelOption.fromJson(m.cast<String, Object?>()),
        ],
        latencyMs: (j['latencyMs'] as num?)?.toInt() ?? 0,
        error: j['error'] as String? ?? '',
      );
}

class AutocompleteTestResult {
  const AutocompleteTestResult({
    required this.ok,
    this.provider = '',
    this.model = '',
    this.latencyMs = 0,
    this.sample = '',
    this.error = '',
  });

  final bool ok;
  final String provider;
  final String model;
  final int latencyMs;
  final String sample;
  final String error;

  factory AutocompleteTestResult.fromJson(Json j) => AutocompleteTestResult(
        ok: j['ok'] as bool? ?? false,
        provider: j['provider'] as String? ?? '',
        model: j['model'] as String? ?? '',
        latencyMs: (j['latencyMs'] as num?)?.toInt() ?? 0,
        sample: j['sample'] as String? ?? '',
        error: j['error'] as String? ?? '',
      );
}

class AutocompleteStats {
  const AutocompleteStats({
    this.predictions = 0,
    this.aiPredictions = 0,
    this.cacheHits = 0,
    this.accepts = 0,
    this.partialAccepts = 0,
    this.dismisses = 0,
    this.totalAccepts = 0,
    this.charsAccepted = 0,
    this.messagesSent = 0,
    this.avgLatencyMs = 0,
    this.acceptRate = 0.0,
    this.cacheHitRate = 0.0,
    this.byProvider = const {},
    this.since = 0,
  });

  final int predictions;
  final int aiPredictions;
  final int cacheHits;
  final int accepts;
  final int partialAccepts;
  final int dismisses;
  final int totalAccepts;
  final int charsAccepted;
  final int messagesSent;
  final int avgLatencyMs;
  final double acceptRate;
  final double cacheHitRate;
  final Map<String, int> byProvider;
  final int since;

  factory AutocompleteStats.fromJson(Json j) {
    final rawBy = (j['byProvider'] as Map?) ?? const {};
    return AutocompleteStats(
      predictions: (j['predictions'] as num?)?.toInt() ?? 0,
      aiPredictions: (j['aiPredictions'] as num?)?.toInt() ?? 0,
      cacheHits: (j['cacheHits'] as num?)?.toInt() ?? 0,
      accepts: (j['accepts'] as num?)?.toInt() ?? 0,
      partialAccepts: (j['partialAccepts'] as num?)?.toInt() ?? 0,
      dismisses: (j['dismisses'] as num?)?.toInt() ?? 0,
      totalAccepts: (j['totalAccepts'] as num?)?.toInt() ?? 0,
      charsAccepted: (j['charsAccepted'] as num?)?.toInt() ?? 0,
      messagesSent: (j['messagesSent'] as num?)?.toInt() ?? 0,
      avgLatencyMs: (j['avgLatencyMs'] as num?)?.toInt() ?? 0,
      acceptRate: (j['acceptRate'] as num?)?.toDouble() ?? 0.0,
      cacheHitRate: (j['cacheHitRate'] as num?)?.toDouble() ?? 0.0,
      byProvider: {for (final e in rawBy.entries) e.key.toString(): (e.value as num?)?.toInt() ?? 0},
      since: (j['since'] as num?)?.toInt() ?? 0,
    );
  }
}

/// 纯前端快捷键组合（仅在客户端解析键盘事件，不依赖后端）。
class ShortcutBinding {
  const ShortcutBinding({
    required this.keyLabel,
    this.ctrl = false,
    this.alt = false,
    this.shift = false,
  });

  final String keyLabel; // 例如 Tab / ArrowRight / Space / M / ,
  final bool ctrl;
  final bool alt;
  final bool shift;

  String get display {
    final parts = <String>[
      if (ctrl) 'Ctrl',
      if (alt) 'Alt',
      if (shift) 'Shift',
      switch (keyLabel) {
        'ArrowRight' => '→',
        'ArrowLeft' => '←',
        'ArrowUp' => '↑',
        'ArrowDown' => '↓',
        'Space' => 'Space',
        _ => keyLabel,
      },
    ];
    return parts.join('+');
  }

  String get wire {
    final parts = <String>[
      if (ctrl) 'Ctrl',
      if (alt) 'Alt',
      if (shift) 'Shift',
      keyLabel,
    ];
    return parts.join('+');
  }

  static ShortcutBinding? fromWire(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final parts = raw.split('+').map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
    if (parts.isEmpty) return null;
    var ctrl = false, alt = false, shift = false;
    String? key;
    for (final p in parts) {
      switch (p.toLowerCase()) {
        case 'ctrl' || 'control':
          ctrl = true;
        case 'alt':
          alt = true;
        case 'shift':
          shift = true;
        default:
          key = p;
      }
    }
    if (key == null || key.isEmpty) return null;
    return ShortcutBinding(keyLabel: key, ctrl: ctrl, alt: alt, shift: shift);
  }

  bool matches(KeyDownEvent event) {
    final hw = HardwareKeyboard.instance;
    if (hw.isControlPressed != ctrl) return false;
    if (hw.isAltPressed != alt) return false;
    if (hw.isShiftPressed != shift) return false;
    return _logicalKeyMatches(event.logicalKey, keyLabel);
  }

  static ShortcutBinding? fromKeyEvent(KeyDownEvent event) {
    final k = event.logicalKey;
    if (k == LogicalKeyboardKey.controlLeft ||
        k == LogicalKeyboardKey.controlRight ||
        k == LogicalKeyboardKey.altLeft ||
        k == LogicalKeyboardKey.altRight ||
        k == LogicalKeyboardKey.shiftLeft ||
        k == LogicalKeyboardKey.shiftRight ||
        k == LogicalKeyboardKey.metaLeft ||
        k == LogicalKeyboardKey.metaRight) {
      return null;
    }
    final label = _labelForKey(k);
    if (label == null) return null;
    final hw = HardwareKeyboard.instance;
    return ShortcutBinding(
      keyLabel: label,
      ctrl: hw.isControlPressed,
      alt: hw.isAltPressed,
      shift: hw.isShiftPressed,
    );
  }

  static String? _labelForKey(LogicalKeyboardKey k) {
    if (k == LogicalKeyboardKey.tab) return 'Tab';
    if (k == LogicalKeyboardKey.arrowRight) return 'ArrowRight';
    if (k == LogicalKeyboardKey.arrowLeft) return 'ArrowLeft';
    if (k == LogicalKeyboardKey.arrowUp) return 'ArrowUp';
    if (k == LogicalKeyboardKey.arrowDown) return 'ArrowDown';
    if (k == LogicalKeyboardKey.space) return 'Space';
    if (k == LogicalKeyboardKey.comma) return ',';
    if (k == LogicalKeyboardKey.period) return '.';
    if (k == LogicalKeyboardKey.slash) return '/';
    final raw = k.keyLabel;
    if (raw.length == 1) return raw.toUpperCase();
    return null;
  }

  static bool _logicalKeyMatches(LogicalKeyboardKey k, String label) {
    return switch (label) {
      'Tab' => k == LogicalKeyboardKey.tab,
      'ArrowRight' => k == LogicalKeyboardKey.arrowRight,
      'ArrowLeft' => k == LogicalKeyboardKey.arrowLeft,
      'ArrowUp' => k == LogicalKeyboardKey.arrowUp,
      'ArrowDown' => k == LogicalKeyboardKey.arrowDown,
      'Space' => k == LogicalKeyboardKey.space,
      ',' => k == LogicalKeyboardKey.comma,
      '.' => k == LogicalKeyboardKey.period,
      '/' => k == LogicalKeyboardKey.slash,
      _ => k.keyLabel.toUpperCase() == label.toUpperCase(),
    };
  }
}

class AutocompleteShortcuts {
  const AutocompleteShortcuts({
    this.acceptAll = const ShortcutBinding(keyLabel: 'Tab'),
    this.acceptWord = const ShortcutBinding(keyLabel: 'ArrowRight', ctrl: true),
    this.refreshPredict = const ShortcutBinding(keyLabel: 'Space', alt: true),
    this.cycleStyle = const ShortcutBinding(keyLabel: 'M', alt: true),
    this.openSettings = const ShortcutBinding(keyLabel: ',', ctrl: true),
  });

  final ShortcutBinding acceptAll;
  final ShortcutBinding acceptWord;
  final ShortcutBinding refreshPredict;
  final ShortcutBinding cycleStyle;
  final ShortcutBinding openSettings;

  AutocompleteShortcuts copyWith({
    ShortcutBinding? acceptAll,
    ShortcutBinding? acceptWord,
    ShortcutBinding? refreshPredict,
    ShortcutBinding? cycleStyle,
    ShortcutBinding? openSettings,
  }) =>
      AutocompleteShortcuts(
        acceptAll: acceptAll ?? this.acceptAll,
        acceptWord: acceptWord ?? this.acceptWord,
        refreshPredict: refreshPredict ?? this.refreshPredict,
        cycleStyle: cycleStyle ?? this.cycleStyle,
        openSettings: openSettings ?? this.openSettings,
      );
}

/// 中英文智能逐词/逐短语切分（供 Ctrl+→ 部分采纳使用）。
String takeNextWordChunk(String text) {
  if (text.isEmpty) return '';
  final m = RegExp(
    r'^(\s*[\u4e00-\u9fff]{1,4}|\s*[A-Za-z0-9_./-]+\s*|\s*[^\sA-Za-z0-9_\u4e00-\u9fff]+\s*|\s+)',
  ).firstMatch(text);
  if (m != null && m.end > 0) return text.substring(0, m.end);
  return text.substring(0, 1);
}
