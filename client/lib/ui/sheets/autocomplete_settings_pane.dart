import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/autocomplete_models.dart';
import '../../data/backend.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../widgets/common.dart';
import '../widgets/segmented_pill.dart';
import 'sheet.dart';

/// 设置页 · Tab 输入补全配置面板（严格前后端分离：保存/拉取模型/测试连接均由后端完成）。
class AutocompleteSettingsPane extends StatefulWidget {
  const AutocompleteSettingsPane({super.key});

  @override
  State<AutocompleteSettingsPane> createState() => _AutocompleteSettingsPaneState();
}

class _AutocompleteSettingsPaneState extends State<AutocompleteSettingsPane> {
  late AutocompleteSettings _draft;
  bool _initialized = false;
  bool _dirty = false;
  bool _saving = false;
  bool _fetchingModels = false;
  bool _testing = false;
  int _fetchSeq = 0;
  int _testSeq = 0;
  bool _showAdvanced = false;
  bool _clearKeyPending = false;
  bool _obscureKey = true;

  String? _statusMsg;
  bool _statusIsError = false;
  AutocompleteTestResult? _testResult;
  List<AutocompleteModelOption> _fetchedModels = const [];
  String _modelFilter = '';

  final _apiKey = TextEditingController();
  final _baseUrl = TextEditingController();
  final _model = TextEditingController();
  final _proxyUrl = TextEditingController();
  final _customHint = TextEditingController();

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_initialized) return;
    _initialized = true;
    final ac = AppScope.read(context).autocomplete;
    _loadFromSettings(ac.settings);
    if (!ac.loaded && !ac.loadingConfig) {
      unawaited(ac.refreshAll().then((_) {
        if (mounted && !_dirty) {
          setState(() => _loadFromSettings(ac.settings));
        }
      }));
    }
  }

  @override
  void dispose() {
    _apiKey.dispose();
    _baseUrl.dispose();
    _model.dispose();
    _proxyUrl.dispose();
    _customHint.dispose();
    super.dispose();
  }

  void _loadFromSettings(AutocompleteSettings s) {
    _draft = s;
    _dirty = false;
    _clearKeyPending = false;
    _syncProviderControllers(s.provider);
    _proxyUrl.text = s.proxyUrl;
    _customHint.text = s.customPromptHint;
  }

  void _syncProviderControllers(AutocompleteProviderId pid) {
    final pCfg = _draft.providerConfig(pid);
    _apiKey.clear();
    _baseUrl.text = pCfg.baseUrl;
    _model.text = pCfg.model;
    _clearKeyPending = false;
    _fetchedModels = const [];
    _modelFilter = '';
    _testResult = null;
  }

  void _commitCurrentProviderEdits() {
    final pid = _draft.provider;
    final cur = _draft.providerConfig(pid);
    final updatedMap = Map<AutocompleteProviderId, AutocompleteProviderConfig>.of(_draft.providers);
    updatedMap[pid] = cur.copyWith(
      baseUrl: _baseUrl.text.trim(),
      model: _model.text.trim(),
    );
    _draft = _draft.copyWith(
      providers: updatedMap,
      proxyUrl: _proxyUrl.text.trim(),
      customPromptHint: _customHint.text.trim(),
    );
  }

  void _selectProvider(AutocompleteProviderId pid) {
    if (_draft.provider == pid) return;
    _commitCurrentProviderEdits();
    _fetchSeq++;
    _testSeq++;
    setState(() {
      _draft = _draft.copyWith(provider: pid);
      _syncProviderControllers(pid);
      _fetchingModels = false;
      _testing = false;
      _dirty = true;
      _statusMsg = null;
    });
  }

  void _applyCompatPreset(AutocompleteCompatPreset preset) {
    final cur = _draft.providerConfig(AutocompleteProviderId.openaiCompat);
    final nextModel = preset.models.isNotEmpty ? preset.models.first.id : cur.model;
    final updatedMap = Map<AutocompleteProviderId, AutocompleteProviderConfig>.of(_draft.providers);
    updatedMap[AutocompleteProviderId.openaiCompat] = cur.copyWith(
      preset: preset.id,
      baseUrl: preset.baseUrl.isNotEmpty ? preset.baseUrl : cur.baseUrl,
      model: nextModel,
    );
    setState(() {
      _draft = _draft.copyWith(providers: updatedMap);
      if (preset.baseUrl.isNotEmpty) _baseUrl.text = preset.baseUrl;
      _model.text = nextModel;
      _dirty = true;
      _statusMsg = null;
    });
  }

  Json _buildPatch({bool includeApiKey = true}) {
    _commitCurrentProviderEdits();
    final pid = _draft.provider;
    final pCfg = _draft.providerConfig(pid);
    final keyText = _apiKey.text.trim();
    final providerPatch = <String, Object?>{
      'baseUrl': pCfg.baseUrl,
      'model': pCfg.model,
      if (pid == AutocompleteProviderId.openaiCompat && pCfg.preset.isNotEmpty) 'preset': pCfg.preset,
      if (includeApiKey && _clearKeyPending) 'clearApiKey': true,
      if (includeApiKey && !_clearKeyPending && keyText.isNotEmpty) 'apiKey': keyText,
    };
    return {
      'enabled': _draft.enabled,
      'provider': _draft.provider.wire,
      'style': _draft.style.wire,
      'debounceMs': _draft.debounceMs,
      'minChars': _draft.minChars,
      'maxTokens': _draft.maxTokens,
      'temperature': _draft.temperature,
      'topP': _draft.topP,
      'reasoningEffort': _draft.reasoningEffort.wire,
      'timeoutSec': _draft.timeoutSec,
      'contextTurns': _draft.contextTurns,
      'includeWorkspaceFiles': _draft.includeWorkspaceFiles,
      'autoTriggerAfterAccept': _draft.autoTriggerAfterAccept,
      'customPromptHint': _draft.customPromptHint,
      'proxyUrl': _draft.proxyUrl,
      'providers': {pid.wire: providerPatch},
    };
  }

  Future<void> _save() async {
    if (_saving) return;
    final ac = AppScope.read(context).autocomplete;
    setState(() {
      _saving = true;
      _statusMsg = null;
    });
    try {
      final updated = await ac.saveSettings(_buildPatch());
      if (!mounted) return;
      setState(() {
        _loadFromSettings(updated);
        _statusMsg = '已保存到主机后端（v${updated.revision}）';
        _statusIsError = false;
      });
    } on BackendException catch (e) {
      if (!mounted) return;
      if (e.conflict) {
        await ac.refreshAll();
        if (!mounted) return;
        setState(() {
          _loadFromSettings(ac.settings);
          _statusMsg = '配置已被其他设备修改，已自动加载最新版，请重新确认后保存';
          _statusIsError = true;
        });
      } else {
        setState(() {
          _statusMsg = e.message;
          _statusIsError = true;
        });
      }
    } on Object catch (e) {
      if (!mounted) return;
      setState(() {
        _statusMsg = '保存失败：$e';
        _statusIsError = true;
      });
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _fetchModels() async {
    if (_fetchingModels) return;
    final ac = AppScope.read(context).autocomplete;
    final seq = ++_fetchSeq;
    final pid = _draft.provider;
    setState(() {
      _fetchingModels = true;
      _statusMsg = null;
    });
    try {
      final res = await ac.fetchModels(override: _buildPatch());
      if (!mounted || seq != _fetchSeq || _draft.provider != pid) return;
      setState(() {
        if (res.ok) {
          _fetchedModels = res.models;
          _statusMsg = '已从官方接口拉取 ${res.count} 个模型（${res.latencyMs} ms）';
          _statusIsError = false;
        } else {
          _statusMsg = res.error.isNotEmpty ? res.error : '拉取模型失败';
          _statusIsError = true;
        }
      });
    } on Object catch (e) {
      if (!mounted || seq != _fetchSeq || _draft.provider != pid) return;
      setState(() {
        _statusMsg = '拉取模型失败：$e';
        _statusIsError = true;
      });
    } finally {
      if (mounted && seq == _fetchSeq) setState(() => _fetchingModels = false);
    }
  }

  Future<void> _testConnection() async {
    if (_testing) return;
    final ac = AppScope.read(context).autocomplete;
    final seq = ++_testSeq;
    final pid = _draft.provider;
    setState(() {
      _testing = true;
      _testResult = null;
      _statusMsg = null;
    });
    try {
      final res = await ac.testConnection(override: _buildPatch());
      if (!mounted || seq != _testSeq || _draft.provider != pid) return;
      setState(() {
        _testResult = res;
        _statusIsError = !res.ok;
        _statusMsg = res.ok ? null : (res.error.isNotEmpty ? res.error : '连接测试失败');
      });
    } on Object catch (e) {
      if (!mounted || seq != _testSeq || _draft.provider != pid) return;
      setState(() {
        _statusMsg = '连接测试失败：$e';
        _statusIsError = true;
      });
    } finally {
      if (mounted && seq == _testSeq) setState(() => _testing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final ac = app.autocomplete;
    final c = context.colors;

    return ListenableBuilder(
      listenable: ac,
      builder: (context, _) {
        if (!ac.supported) {
          return Padding(
            padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
            child: _NoticeCard(
              icon: Icons.cloud_off_rounded,
              color: c.warning,
              title: '当前主机暂未开启输入补全',
              body: '前端已支持标准 /api/v1/autocomplete/* 契约，请升级 AgentsHost 后端或切换至演示模式体验。',
            ),
          );
        }

        final catalog = ac.catalog;
        final pid = _draft.provider;
        final pCat = catalog.provider(pid);
        final pCfg = _draft.providerConfig(pid);
        final activePreset = pid == AutocompleteProviderId.openaiCompat
            ? (pCat.presets[pCfg.preset] ?? pCat.presets.values.firstOrNull)
            : null;
        final recommendedModels = pid == AutocompleteProviderId.openaiCompat
            ? (activePreset?.models ?? pCat.models)
            : pCat.models;
        final displayModels = _fetchedModels.isNotEmpty ? _fetchedModels : recommendedModels;
        final filteredModels = _modelFilter.trim().isEmpty
            ? displayModels
            : displayModels
                .where((m) => m.id.toLowerCase().contains(_modelFilter.trim().toLowerCase()))
                .toList();

        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 14, 20, 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
            // 1. 总开关与状态摘要
            _SettingsCard(
              child: Row(
                children: [
                  Container(
                    width: 34,
                    height: 34,
                    decoration: BoxDecoration(
                      color: (_draft.enabled ? c.accent : c.textTertiary).withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(Icons.auto_awesome_rounded, size: 18, color: _draft.enabled ? c.accent : c.textTertiary),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Text('行内 Tab 智能补全', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: c.text)),
                            const SizedBox(width: 8),
                            Tag(
                              !_draft.enabled
                                  ? '已关闭'
                                  : (pCfg.hasApiKey || !pid.requiresApiKey ? '云端/模型就绪' : '本地启发式兜底'),
                              color: !_draft.enabled
                                  ? c.textTertiary
                                  : (pCfg.hasApiKey || !pid.requiresApiKey ? c.success : c.warning),
                              filled: true,
                            ),
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '由主机后端结合圆桌上下文生成续写，前端负责行内灰字、动画与按键采纳',
                          style: TextStyle(fontSize: 11.5, color: c.textSecondary),
                        ),
                      ],
                    ),
                  ),
                  Switch(
                    value: _draft.enabled,
                    onChanged: (v) => setState(() {
                      _draft = _draft.copyWith(enabled: v);
                      _dirty = true;
                    }),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),

            // 2. 服务商与模型
            const SectionLabel('补全后端服务商'),
            const SizedBox(height: 4),
            SegmentedPill<AutocompleteProviderId>(
              values: AutocompleteProviderId.values,
              selected: pid,
              label: (p) => switch (p) {
                AutocompleteProviderId.openai => 'OpenAI',
                AutocompleteProviderId.gemini => 'Gemini',
                AutocompleteProviderId.openaiCompat => '兼容 API',
                AutocompleteProviderId.ollama => 'Ollama',
              },
              onChanged: _selectProvider,
              height: 32,
            ),
            const SizedBox(height: 10),

            _SettingsCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (pid == AutocompleteProviderId.openaiCompat && pCat.presets.isNotEmpty) ...[
                    Text('常用兼容平台预设', style: TextStyle(fontSize: 11.5, color: c.textSecondary)),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final preset in pCat.presets.values)
                          _SelectableChip(
                            label: preset.label,
                            selected: pCfg.preset == preset.id,
                            onTap: () => _applyCompatPreset(preset),
                          ),
                      ],
                    ),
                    const SizedBox(height: 12),
                  ],

                  if (pid.requiresApiKey) ...[
                    Row(
                      children: [
                        Text('API Key', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: c.textSecondary)),
                        const SizedBox(width: 8),
                        if (pCfg.hasApiKey && !_clearKeyPending)
                          Tag('已存后端 ${pCfg.apiKeyMasked}', color: c.success, filled: true, mono: true)
                        else if (_clearKeyPending)
                          Tag('保存后将清空', color: c.danger, filled: true)
                        else
                          Tag('未配置（将自动使用本地启发式）', color: c.warning, filled: true),
                        const Spacer(),
                        if (pCfg.hasApiKey && !_clearKeyPending)
                          TextButton(
                            style: TextButton.styleFrom(
                              foregroundColor: c.danger,
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                              minimumSize: Size.zero,
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                            onPressed: () => setState(() {
                              _clearKeyPending = true;
                              _apiKey.clear();
                              _dirty = true;
                            }),
                            child: const Text('清除 Key', style: TextStyle(fontSize: 11.5)),
                          ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    _InputBox(
                      controller: _apiKey,
                      obscureText: _obscureKey,
                      hintText: pCfg.hasApiKey ? '留空保持后端已存 Key 不变，或粘贴新 Key 覆盖' : '粘贴 API Key（仅加密托管于主机后端）',
                      onChanged: (_) => setState(() {
                        _clearKeyPending = false;
                        _dirty = true;
                      }),
                      suffix: IconAction(
                        icon: _obscureKey ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                        size: 28,
                        iconSize: 15,
                        tooltip: _obscureKey ? '显示' : '隐藏',
                        onTap: () => setState(() => _obscureKey = !_obscureKey),
                      ),
                    ),
                    const SizedBox(height: 10),
                  ],

                  Text('接口地址（Base URL）', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: c.textSecondary)),
                  const SizedBox(height: 6),
                  _InputBox(
                    controller: _baseUrl,
                    mono: true,
                    hintText: pCat.defaultBaseUrl,
                    onChanged: (_) => setState(() => _dirty = true),
                  ),
                  const SizedBox(height: 10),

                  Row(
                    children: [
                      Text('模型名称', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: c.textSecondary)),
                      const Spacer(),
                      _GlassActionButton(
                        icon: Icons.cloud_download_outlined,
                        label: _fetchingModels ? '拉取中…' : '拉取官方模型列表',
                        compact: true,
                        busy: _fetchingModels,
                        onTap: _fetchingModels ? null : _fetchModels,
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  _InputBox(
                    controller: _model,
                    mono: true,
                    hintText: pCat.defaultModel,
                    onChanged: (_) => setState(() => _dirty = true),
                  ),
                  const SizedBox(height: 8),

                  if (_fetchedModels.length > 8) ...[
                    _InputBox(
                      hintText: '筛选已拉取的 ${_fetchedModels.length} 个模型…',
                      onChanged: (v) => setState(() => _modelFilter = v),
                      prefix: Icon(Icons.search_rounded, size: 15, color: c.textTertiary),
                    ),
                    const SizedBox(height: 8),
                  ],

                  if (filteredModels.isNotEmpty)
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 118),
                      child: SingleChildScrollView(
                        child: Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            for (final m in filteredModels.take(30))
                              _SelectableChip(
                                label: m.tag.isNotEmpty ? '${m.id} · ${m.tag}' : m.id,
                                tooltip: m.desc.isNotEmpty ? m.desc : m.id,
                                selected: _model.text.trim() == m.id,
                                mono: true,
                                onTap: () => setState(() {
                                  _model.text = m.id;
                                  _dirty = true;
                                }),
                              ),
                          ],
                        ),
                      ),
                    ),

                  const SizedBox(height: 12),
                  Row(
                    children: [
                      _GlassActionButton(
                        icon: Icons.bolt_rounded,
                        label: _testing ? '测试中…' : '测试连通与补全样例',
                        busy: _testing,
                        onTap: _testing ? null : _testConnection,
                      ),
                      const SizedBox(width: 8),
                      if (_testResult != null && _testResult!.ok)
                        Expanded(
                          child: Text(
                            '成功 · ${_testResult!.latencyMs} ms',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.success),
                          ),
                        ),
                    ],
                  ),

                  if (_testResult != null && _testResult!.ok) ...[
                    const SizedBox(height: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                      decoration: BoxDecoration(
                        color: c.success.withValues(alpha: 0.08),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: c.success.withValues(alpha: 0.25)),
                      ),
                      child: Text.rich(
                        TextSpan(
                          style: TextStyle(fontSize: 12.5, color: c.text),
                          children: [
                            const TextSpan(text: '样例预览：帮我检查一下这个函数的'),
                            TextSpan(
                              text: _testResult!.sample,
                              style: TextStyle(color: c.textSecondary.withValues(alpha: 0.85)),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),

            const SizedBox(height: 12),

            // 3. 补全风格与偏好
            const SectionLabel('补全风格'),
            const SizedBox(height: 4),
            SegmentedPill<AutocompleteStyle>(
              values: AutocompleteStyle.values,
              selected: _draft.style,
              label: (s) => s.label,
              onChanged: (s) => setState(() {
                _draft = _draft.copyWith(style: s);
                _dirty = true;
              }),
              height: 32,
            ),
            const SizedBox(height: 6),
            Text(_draft.style.description, style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
            const SizedBox(height: 8),
            _InputBox(
              controller: _customHint,
              hintText: '额外补全偏好（可选），例如：偏技术口语、优先使用中文术语',
              onChanged: (_) => setState(() => _dirty = true),
            ),

            const SizedBox(height: 12),

            // 4. 触发与生成参数（可展开）
            Pressable(
              onTap: () => setState(() => _showAdvanced = !_showAdvanced),
              builder: (context, hi, _) => Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: hi ? c.hover : Colors.transparent,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: c.paneBorder),
                ),
                child: Row(
                  children: [
                    Icon(Icons.tune_rounded, size: 15, color: c.textSecondary),
                    const SizedBox(width: 8),
                    Text('触发与生成参数', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.text)),
                    const SizedBox(width: 8),
                    Text(
                      '防抖 ${_draft.debounceMs}ms · 温度 ${_draft.temperature.toStringAsFixed(2)} · 上下文 ${_draft.contextTurns} 轮',
                      style: monoStyle(context, size: 10.5, color: c.textTertiary),
                    ),
                    const Spacer(),
                    Icon(_showAdvanced ? Icons.expand_less_rounded : Icons.expand_more_rounded, size: 18, color: c.textTertiary),
                  ],
                ),
              ),
            ),
            AnimatedSize(
              duration: Motion.medium,
              curve: Motion.emphasized,
              alignment: Alignment.topCenter,
              child: !_showAdvanced
                  ? const SizedBox(width: double.infinity)
                  : Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: _SettingsCard(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            _SliderRow(
                              label: '防抖延迟',
                              valueLabel: '${_draft.debounceMs} ms',
                              value: _draft.debounceMs.toDouble(),
                              min: 100,
                              max: 1000,
                              divisions: 18,
                              onChanged: (v) => setState(() {
                                _draft = _draft.copyWith(debounceMs: (v / 50).round() * 50);
                                _dirty = true;
                              }),
                            ),
                            _SliderRow(
                              label: '最少触发字符',
                              valueLabel: '${_draft.minChars} 字',
                              value: _draft.minChars.toDouble(),
                              min: 1,
                              max: 8,
                              divisions: 7,
                              onChanged: (v) => setState(() {
                                _draft = _draft.copyWith(minChars: v.round());
                                _dirty = true;
                              }),
                            ),
                            _SliderRow(
                              label: '最大生成 Token',
                              valueLabel: '${_draft.maxTokens}',
                              value: _draft.maxTokens.toDouble(),
                              min: 24,
                              max: 240,
                              divisions: 18,
                              onChanged: (v) => setState(() {
                                _draft = _draft.copyWith(maxTokens: (v / 12).round() * 12);
                                _dirty = true;
                              }),
                            ),
                            _SliderRow(
                              label: '温度 Temperature',
                              valueLabel: _draft.temperature.toStringAsFixed(2),
                              value: _draft.temperature,
                              min: 0.0,
                              max: 1.0,
                              divisions: 20,
                              onChanged: (v) => setState(() {
                                _draft = _draft.copyWith(temperature: double.parse(v.toStringAsFixed(2)));
                                _dirty = true;
                              }),
                            ),
                            _SliderRow(
                              label: 'Top-P',
                              valueLabel: _draft.topP.toStringAsFixed(2),
                              value: _draft.topP,
                              min: 0.1,
                              max: 1.0,
                              divisions: 18,
                              onChanged: (v) => setState(() {
                                _draft = _draft.copyWith(topP: double.parse(v.toStringAsFixed(2)));
                                _dirty = true;
                              }),
                            ),
                            _SliderRow(
                              label: '圆桌上下文轮数',
                              valueLabel: '${_draft.contextTurns} 轮',
                              value: _draft.contextTurns.toDouble(),
                              min: 0,
                              max: 16,
                              divisions: 16,
                              onChanged: (v) => setState(() {
                                _draft = _draft.copyWith(contextTurns: v.round());
                                _dirty = true;
                              }),
                            ),
                            _SliderRow(
                              label: '请求超时',
                              valueLabel: '${_draft.timeoutSec.toStringAsFixed(1)} s',
                              value: _draft.timeoutSec,
                              min: 3.0,
                              max: 20.0,
                              divisions: 34,
                              onChanged: (v) => setState(() {
                                _draft = _draft.copyWith(timeoutSec: double.parse(v.toStringAsFixed(1)));
                                _dirty = true;
                              }),
                            ),
                            const SizedBox(height: 6),
                            SheetRow(
                              label: '推理深度',
                              icon: Icons.psychology_outlined,
                              child: SizedBox(
                                width: 280,
                                child: SegmentedPill<AutocompleteReasoningEffort>(
                                  values: AutocompleteReasoningEffort.values,
                                  selected: _draft.reasoningEffort,
                                  label: (e) => e.label,
                                  onChanged: (e) => setState(() {
                                    _draft = _draft.copyWith(reasoningEffort: e);
                                    _dirty = true;
                                  }),
                                  height: 28,
                                ),
                              ),
                            ),
                            SheetRow(
                              label: '项目文件上下文',
                              icon: Icons.folder_open_rounded,
                              child: Switch(
                                value: _draft.includeWorkspaceFiles,
                                onChanged: (v) => setState(() {
                                  _draft = _draft.copyWith(includeWorkspaceFiles: v);
                                  _dirty = true;
                                }),
                              ),
                            ),
                            SheetRow(
                              label: '采纳后自动续推',
                              icon: Icons.fast_forward_rounded,
                              child: Switch(
                                value: _draft.autoTriggerAfterAccept,
                                onChanged: (v) => setState(() {
                                  _draft = _draft.copyWith(autoTriggerAfterAccept: v);
                                  _dirty = true;
                                }),
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text('网络代理（可选，如 http://127.0.0.1:7890）', style: TextStyle(fontSize: 11.5, color: c.textSecondary)),
                            const SizedBox(height: 4),
                            _InputBox(
                              controller: _proxyUrl,
                              mono: true,
                              hintText: '留空直连',
                              onChanged: (_) => setState(() => _dirty = true),
                            ),
                          ],
                        ),
                      ),
                    ),
            ),

            if (_statusMsg != null) ...[
              const SizedBox(height: 10),
              Text(
                _statusMsg!,
                style: TextStyle(fontSize: 12, color: _statusIsError ? c.danger : c.success),
              ),
            ],
                  ],
                ),
              ),
            ),
            Divider(height: 1, color: c.divider),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 10, 20, 14),
              child: Row(
                children: [
                  _GlassActionButton(
                    icon: Icons.refresh_rounded,
                    label: '重新加载',
                    onTap: _saving
                        ? null
                        : () async {
                            await ac.refreshAll();
                            if (mounted) setState(() => _loadFromSettings(ac.settings));
                          },
                  ),
                  const Spacer(),
                  if (_dirty)
                    Padding(
                      padding: const EdgeInsets.only(right: 10),
                      child: Text('有未保存修改', style: TextStyle(fontSize: 11.5, color: c.warning)),
                    ),
                  _GlassActionButton(
                    icon: Icons.check_rounded,
                    label: _saving ? '保存中…' : '保存补全配置',
                    primary: true,
                    busy: _saving,
                    onTap: _saving ? null : _save,
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

/// 设置页 · 补全使用统计仪表板。
class AutocompleteStatsPane extends StatefulWidget {
  const AutocompleteStatsPane({super.key});

  @override
  State<AutocompleteStatsPane> createState() => _AutocompleteStatsPaneState();
}

class _AutocompleteStatsPaneState extends State<AutocompleteStatsPane> {
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(AppScope.read(context).autocomplete.refreshStats());
    });
  }

  @override
  Widget build(BuildContext context) {
    final ac = AppScope.of(context).autocomplete;
    final c = context.colors;

    return ListenableBuilder(
      listenable: ac,
      builder: (context, _) {
        if (!ac.supported) {
          return _NoticeCard(
            icon: Icons.bar_chart_rounded,
            color: c.textTertiary,
            title: '暂无后端统计数据',
            body: '连接到支持 /api/v1/autocomplete/stats 的 AgentsHost 后，这里会展示实时预测效率与采纳率。',
          );
        }

        final s = ac.stats;
        final maxBy = s.byProvider.values.fold<int>(1, (a, b) => a > b ? a : b);

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            LayoutBuilder(
              builder: (context, cons) {
                final wide = cons.maxWidth >= 480;
                final tiles = [
                  _KpiTile(label: '采纳率', value: '${s.acceptRate.toStringAsFixed(1)}%', accent: c.accent),
                  _KpiTile(label: '平均延迟', value: s.avgLatencyMs > 0 ? '${s.avgLatencyMs} ms' : '—', accent: c.info),
                  _KpiTile(label: '节省字符', value: '${s.charsAccepted}', accent: c.success),
                  _KpiTile(label: '缓存命中', value: '${s.cacheHitRate.toStringAsFixed(1)}%', accent: c.warning),
                ];
                if (wide) {
                  return Row(
                    children: [
                      for (var i = 0; i < tiles.length; i++) ...[
                        if (i > 0) const SizedBox(width: 10),
                        Expanded(child: tiles[i]),
                      ],
                    ],
                  );
                }
                return Column(
                  children: [
                    Row(children: [Expanded(child: tiles[0]), const SizedBox(width: 10), Expanded(child: tiles[1])]),
                    const SizedBox(height: 10),
                    Row(children: [Expanded(child: tiles[2]), const SizedBox(width: 10), Expanded(child: tiles[3])]),
                  ],
                );
              },
            ),
            const SizedBox(height: 12),
            _SettingsCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text('交互细目', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.text)),
                  const SizedBox(height: 8),
                  _StatLine('总预测次数', '${s.predictions}（AI ${s.aiPredictions} · 缓存 ${s.cacheHits}）'),
                  _StatLine('完整采纳（Tab）', '${s.accepts}'),
                  _StatLine('逐词采纳（Ctrl+→）', '${s.partialAccepts}'),
                  _StatLine('跳过/取消（Esc）', '${s.dismisses}'),
                  _StatLine('关联发送消息', '${s.messagesSent}'),
                ],
              ),
            ),
            if (s.byProvider.isNotEmpty) ...[
              const SizedBox(height: 12),
              _SettingsCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text('各后端调用分布', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.text)),
                    const SizedBox(height: 10),
                    for (final entry in s.byProvider.entries) ...[
                      Row(
                        children: [
                          SizedBox(
                            width: 112,
                            child: Text(entry.key, style: monoStyle(context, size: 11.5, color: c.textSecondary)),
                          ),
                          Expanded(
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(4),
                              child: LinearProgressIndicator(
                                value: (entry.value / maxBy).clamp(0.05, 1.0),
                                minHeight: 7,
                                backgroundColor: c.hover,
                                color: c.accent,
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          SizedBox(
                            width: 34,
                            child: Text(
                              '${entry.value}',
                              textAlign: TextAlign.right,
                              style: monoStyle(context, size: 11.5, weight: FontWeight.w600),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                    ],
                  ],
                ),
              ),
            ],
            const SizedBox(height: 14),
            Row(
              children: [
                _GlassActionButton(
                  icon: Icons.refresh_rounded,
                  label: '刷新统计',
                  onTap: _busy
                      ? null
                      : () async {
                          setState(() => _busy = true);
                          try {
                            await ac.refreshStats();
                          } finally {
                            if (mounted) setState(() => _busy = false);
                          }
                        },
                ),
                const Spacer(),
                _GlassActionButton(
                  icon: Icons.restart_alt_rounded,
                  label: '重置统计',
                  danger: true,
                  onTap: _busy
                      ? null
                      : () async {
                          setState(() => _busy = true);
                          try {
                            await ac.resetStats();
                          } finally {
                            if (mounted) setState(() => _busy = false);
                          }
                        },
                ),
              ],
            ),
          ],
        );
      },
    );
  }
}

/// 快捷键录入器行（纯前端交互快捷键）。
class ShortcutEditorSection extends StatefulWidget {
  const ShortcutEditorSection({super.key});

  @override
  State<ShortcutEditorSection> createState() => _ShortcutEditorSectionState();
}

class _ShortcutEditorSectionState extends State<ShortcutEditorSection> {
  String? _recording;
  final FocusNode _captureFocus = FocusNode();

  @override
  void dispose() {
    _captureFocus.dispose();
    super.dispose();
  }

  void _startRecord(String id) {
    setState(() => _recording = id);
    _captureFocus.requestFocus();
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent e) {
    if (_recording == null || e is! KeyDownEvent) return KeyEventResult.ignored;
    if (e.logicalKey == LogicalKeyboardKey.escape) {
      setState(() => _recording = null);
      return KeyEventResult.handled;
    }
    final binding = ShortcutBinding.fromKeyEvent(e);
    if (binding == null) return KeyEventResult.handled;
    final settings = AppScope.read(context).settings;
    final cur = settings.autocompleteShortcuts;
    final next = switch (_recording) {
      'acceptAll' => cur.copyWith(acceptAll: binding),
      'acceptWord' => cur.copyWith(acceptWord: binding),
      'refreshPredict' => cur.copyWith(refreshPredict: binding),
      'cycleStyle' => cur.copyWith(cycleStyle: binding),
      'openSettings' => cur.copyWith(openSettings: binding),
      _ => cur,
    };
    settings.update((s) => s.autocompleteShortcuts = next);
    setState(() => _recording = null);
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context).settings;
    final sc = s.autocompleteShortcuts;
    final c = context.colors;

    Widget row(String id, String label, ShortcutBinding binding) {
      final active = _recording == id;
      return SheetRow(
        label: label,
        icon: Icons.keyboard_outlined,
        child: Pressable(
          onTap: () => _startRecord(id),
          builder: (context, hi, _) => AnimatedContainer(
            duration: Motion.fast,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(
              color: active ? c.accentSoft : (hi ? c.hover : c.cardHigh),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: active ? c.accent : c.paneBorder),
            ),
            child: Text(
              active ? '请按组合键…（Esc 取消）' : binding.display,
              style: monoStyle(context, size: 11.5, color: active ? c.accent : c.text, weight: FontWeight.w600),
            ),
          ),
        ),
      );
    }

    return Focus(
      focusNode: _captureFocus,
      onKeyEvent: _handleKey,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Expanded(child: SectionLabel('输入补全快捷键（点击后按下新组合键）')),
              _GlassActionButton(
                icon: Icons.restart_alt_rounded,
                label: '恢复默认',
                compact: true,
                onTap: () {
                  setState(() => _recording = null);
                  s.resetAutocompleteShortcuts();
                },
              ),
            ],
          ),
          row('acceptAll', '整段采纳', sc.acceptAll),
          row('acceptWord', '逐词采纳', sc.acceptWord),
          row('refreshPredict', '立即刷新预测', sc.refreshPredict),
          row('cycleStyle', '切换补全风格', sc.cycleStyle),
          row('openSettings', '打开补全设置', sc.openSettings),
        ],
      ),
    );
  }
}

class _SettingsCard extends StatelessWidget {
  const _SettingsCard({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: c.paneBorder),
      ),
      child: child,
    );
  }
}

class _NoticeCard extends StatelessWidget {
  const _NoticeCard({required this.icon, required this.color, required this.title, required this.body});
  final IconData icon;
  final Color color;
  final String title;
  final String body;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: color.withValues(alpha: 0.28)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 20, color: color),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: c.text)),
                const SizedBox(height: 4),
                Text(body, style: TextStyle(fontSize: 12, height: 1.5, color: c.textSecondary)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _InputBox extends StatelessWidget {
  const _InputBox({
    this.controller,
    this.hintText,
    this.obscureText = false,
    this.mono = false,
    this.onChanged,
    this.prefix,
    this.suffix,
  });

  final TextEditingController? controller;
  final String? hintText;
  final bool obscureText;
  final bool mono;
  final ValueChanged<String>? onChanged;
  final Widget? prefix;
  final Widget? suffix;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      height: 36,
      padding: EdgeInsets.fromLTRB(prefix != null ? 8 : 11, 0, suffix != null ? 4 : 11, 0),
      decoration: BoxDecoration(
        color: c.isDark ? Colors.black.withValues(alpha: 0.22) : Colors.black.withValues(alpha: 0.035),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: c.paneBorder),
      ),
      child: Row(
        children: [
          if (prefix != null) ...[prefix!, const SizedBox(width: 6)],
          Expanded(
            child: TextField(
              controller: controller,
              obscureText: obscureText,
              onChanged: onChanged,
              style: mono ? monoStyle(context, size: 12.5) : TextStyle(fontSize: 12.5, color: c.text),
              decoration: InputDecoration(
                isDense: true,
                border: InputBorder.none,
                hintText: hintText,
                hintStyle: TextStyle(fontSize: 12, color: c.textTertiary),
              ),
            ),
          ),
          ?suffix,
        ],
      ),
    );
  }
}

class _SelectableChip extends StatelessWidget {
  const _SelectableChip({
    required this.label,
    required this.selected,
    required this.onTap,
    this.mono = false,
    this.tooltip,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final bool mono;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Pressable(
      onTap: onTap,
      tooltip: tooltip,
      pressScale: 0.95,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
        decoration: BoxDecoration(
          color: selected ? c.accentSoft : (hi ? c.hover : Colors.transparent),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: selected ? c.accent.withValues(alpha: 0.55) : c.paneBorder),
        ),
        child: Text(
          label,
          style: mono
              ? monoStyle(context, size: 11, color: selected ? c.accent : c.textSecondary, weight: selected ? FontWeight.w600 : FontWeight.w500)
              : TextStyle(fontSize: 11.5, color: selected ? c.accent : c.textSecondary, fontWeight: selected ? FontWeight.w600 : FontWeight.w500),
        ),
      ),
    );
  }
}

class _SliderRow extends StatelessWidget {
  const _SliderRow({
    required this.label,
    required this.valueLabel,
    required this.value,
    required this.min,
    required this.max,
    required this.divisions,
    required this.onChanged,
  });

  final String label;
  final String valueLabel;
  final double value;
  final double min;
  final double max;
  final int divisions;
  final ValueChanged<double> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          SizedBox(width: 112, child: Text(label, style: TextStyle(fontSize: 12, color: c.textSecondary))),
          Expanded(
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 3,
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
              ),
              child: Slider(
                value: value.clamp(min, max),
                min: min,
                max: max,
                divisions: divisions,
                onChanged: onChanged,
              ),
            ),
          ),
          SizedBox(
            width: 58,
            child: Text(valueLabel, textAlign: TextAlign.right, style: monoStyle(context, size: 11.5, color: c.text)),
          ),
        ],
      ),
    );
  }
}

class _KpiTile extends StatelessWidget {
  const _KpiTile({required this.label, required this.value, required this.accent});
  final String label;
  final String value;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: c.paneBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: TextStyle(fontSize: 11, color: c.textTertiary)),
          const SizedBox(height: 4),
          Text(value, style: monoStyle(context, size: 18, weight: FontWeight.w700, color: accent)),
        ],
      ),
    );
  }
}

class _GlassActionButton extends StatelessWidget {
  const _GlassActionButton({
    required this.icon,
    required this.label,
    required this.onTap,
    this.primary = false,
    this.danger = false,
    this.compact = false,
    this.busy = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  final bool primary;
  final bool danger;
  final bool compact;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final fg = primary
        ? Colors.white
        : (danger ? c.danger : (compact ? c.accent : c.text));
    return Pressable(
      onTap: onTap,
      pressScale: 0.96,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        padding: EdgeInsets.symmetric(horizontal: compact ? 8 : 12, vertical: compact ? 4 : 7),
        decoration: BoxDecoration(
          color: primary
              ? (hi ? Color.lerp(c.accent, Colors.white, 0.12) : c.accent)
              : (danger
                  ? c.danger.withValues(alpha: hi ? 0.16 : 0.08)
                  : (hi ? c.hover : (compact ? Colors.transparent : c.cardHigh))),
          borderRadius: BorderRadius.circular(compact ? 8 : 10),
          border: Border.all(
            color: primary
                ? Colors.transparent
                : (danger ? c.danger.withValues(alpha: 0.3) : (compact ? Colors.transparent : c.paneBorder)),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (busy)
              SizedBox(
                width: compact ? 12 : 14,
                height: compact ? 12 : 14,
                child: CircularProgressIndicator(strokeWidth: 1.8, color: fg),
              )
            else
              Icon(icon, size: compact ? 14 : 15, color: fg),
            const SizedBox(width: 5),
            Text(
              label,
              style: TextStyle(
                fontSize: compact ? 11.5 : 12.5,
                fontWeight: primary ? FontWeight.w600 : FontWeight.w400,
                color: fg,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _StatLine extends StatelessWidget {
  const _StatLine(this.label, this.value);
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Text(label, style: TextStyle(fontSize: 12, color: c.textSecondary)),
          const Spacer(),
          Text(value, style: monoStyle(context, size: 12, color: c.text)),
        ],
      ),
    );
  }
}
