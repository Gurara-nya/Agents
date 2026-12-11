import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../sheets/settings_sheet.dart';
import '../widgets/common.dart';
import '../widgets/orbit_loading.dart';
import '../widgets/segmented_pill.dart';

enum ModelEditScope { seat, profile }

String reasoningEffortLabel(String? effort) => switch (effort) {
      'highest' => '最高可用',
      null || '' => '跟随默认',
      'none' || 'off' => '关闭',
      'minimal' => '极简',
      'low' => '低',
      'medium' => '中',
      'high' => '高',
      'xhigh' => '超高',
      'max' => '最高',
      _ => effort,
    };

/// 可复用的模型 + 思考强度选择器（同时用于成员单页「模型」标签和新建/邀请成员）。
class ModelEffortPicker extends StatefulWidget {
  const ModelEffortPicker({
    super.key,
    required this.vendor,
    this.vendorLabel,
    required this.selectedModel,
    required this.onModelChanged,
    this.catalog,
    this.options,
    this.selectedEffort,
    this.onEffortChanged,
    this.showEffort = true,
    this.optionsError,
    this.refreshingCatalog = false,
    this.loadingOptions = false,
    this.onRefreshCatalog,
  });

  final Vendor vendor;
  final String? vendorLabel;
  final String selectedModel;
  final ValueChanged<String> onModelChanged;
  final ModelCatalog? catalog;
  final AgentOptions? options;
  final String? selectedEffort;
  final ValueChanged<String?>? onEffortChanged;
  final bool showEffort;
  final String? optionsError;
  final bool refreshingCatalog;
  final bool loadingOptions;
  final VoidCallback? onRefreshCatalog;

  @override
  State<ModelEffortPicker> createState() => _ModelEffortPickerState();
}

class _ModelEffortPickerState extends State<ModelEffortPicker> {
  final _customCtrl = TextEditingController();
  bool _showCustom = false;

  @override
  void dispose() {
    _customCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final cat = widget.catalog;
    final models = <String>{
      if (widget.selectedModel.isNotEmpty) widget.selectedModel,
      ...?cat?.models,
    }.toList();
    final opt = widget.options;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionLabel(
          '可选模型（${widget.vendorLabel ?? widget.vendor.label}）',
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (widget.onRefreshCatalog != null)
                TextButton.icon(
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: widget.refreshingCatalog ? null : widget.onRefreshCatalog,
                  icon: widget.refreshingCatalog
                      ? const SizedBox(width: 12, height: 12, child: OrbitSpinner())
                      : const Icon(Icons.refresh_rounded, size: 15),
                  label: const Text('刷新目录', style: TextStyle(fontSize: 11.5)),
                ),
              TextButton(
                style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                onPressed: () {
                  setState(() {
                    _showCustom = !_showCustom;
                    if (_showCustom) _customCtrl.text = widget.selectedModel;
                  });
                },
                child: Text(_showCustom ? '收起手动输入' : '手动填写', style: const TextStyle(fontSize: 11.5)),
              ),
            ],
          ),
        ),
        if (models.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Text('暂未读取到目录，可点右上角「刷新目录」或手动填写模型 ID。', style: TextStyle(fontSize: 12, color: c.textTertiary)),
          )
        else
          Wrap(
            spacing: 7,
            runSpacing: 7,
            children: [
              for (final id in models) _buildModelChip(context, id, cat?.displayNameOf(id) ?? id),
            ],
          ),
        if (_showCustom) ...[
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _customCtrl,
                  style: monoStyle(context, size: 12.5, color: c.text),
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: '输入精确模型 ID',
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                    contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                  ),
                  onSubmitted: (v) {
                    if (v.trim().isNotEmpty) widget.onModelChanged(v.trim());
                  },
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.tonal(
                onPressed: () {
                  final v = _customCtrl.text.trim();
                  if (v.isNotEmpty) widget.onModelChanged(v);
                },
                child: const Text('使用'),
              ),
            ],
          ),
        ],
        if (widget.showEffort) ...[
          const SizedBox(height: 14),
          Row(
            children: [
              Text('思考强度', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.text)),
              const SizedBox(width: 8),
              if (widget.loadingOptions)
                const SizedBox(width: 12, height: 12, child: OrbitSpinner())
              else if (opt?.defaultReasoningEffort != null)
                Text('默认：${reasoningEffortLabel(opt!.defaultReasoningEffort)}', style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
            ],
          ),
          const SizedBox(height: 8),
          if (opt == null && widget.loadingOptions)
            Text('正在读取该模型支持的思考强度…', style: TextStyle(fontSize: 12, color: c.textTertiary))
          else if (widget.optionsError != null)
            Text('模型选项读取失败：${widget.optionsError}。可用「刷新目录」重试。', style: TextStyle(fontSize: 12, color: c.warning))
          else if (opt == null || opt.reasoningEfforts.isEmpty)
            Text('当前模型无额外思考强度档位。', style: TextStyle(fontSize: 12, color: c.textTertiary))
          else
            Wrap(
              spacing: 7,
              runSpacing: 7,
              children: [
                for (final eff in <String?>[null, ...opt.reasoningEfforts])
                  ChoiceChip(
                    label: Text(reasoningEffortLabel(eff), style: const TextStyle(fontSize: 12)),
                    selected: widget.selectedEffort == eff,
                    onSelected: widget.onEffortChanged == null ? null : (_) => widget.onEffortChanged!(eff),
                    visualDensity: VisualDensity.compact,
                  ),
              ],
            ),
        ],
      ],
    );
  }

  Widget _buildModelChip(BuildContext context, String id, String label) {
    final c = context.colors;
    final selected = widget.selectedModel == id;
    return Pressable(
      onTap: () => widget.onModelChanged(id),
      pressScale: 0.96,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        decoration: BoxDecoration(
          color: selected ? c.accentSoft : (hi ? c.hover : c.cardHigh),
          borderRadius: BorderRadius.circular(11),
          border: Border.all(color: selected ? c.accent : c.paneBorder, width: selected ? 1.2 : 1),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (selected) ...[
                  Icon(Icons.check_circle_rounded, size: 13.5, color: c.accent),
                  const SizedBox(width: 5),
                ],
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    color: selected ? c.text : c.textSecondary,
                  ),
                ),
              ],
            ),
            if (label != id)
              Text(id, style: monoStyle(context, size: 10.5, color: c.textTertiary)),
          ],
        ),
      ),
    );
  }
}

/// 成员单页「模型」标签：支持「仅本桌」与「作为默认（所有圆桌）」切换、跟随默认状态与恢复跟随。
class ModelTab extends StatelessWidget {
  const ModelTab({
    super.key,
    required this.memberId,
    required this.inRoom,
    required this.vendor,
    this.vendorLabel,
    this.isCustomAcp = false,
    required this.scope,
    required this.onScopeChanged,
    required this.supportsAgentPage,
    required this.profileDefaultModel,
    required this.seatModel,
    required this.followDefault,
    required this.verified,
    required this.selectedEffort,
    required this.catalog,
    required this.options,
    required this.refreshingCatalog,
    required this.loadingOptions,
    required this.onSelectModel,
    required this.onRestoreFollowDefault,
    required this.onEffortChanged,
    this.optionsError,
    this.onRefreshCatalog,
  });

  final String memberId;
  final bool inRoom;
  final Vendor vendor;
  final String? vendorLabel;
  final bool isCustomAcp;
  final ModelEditScope scope;
  final ValueChanged<ModelEditScope> onScopeChanged;
  final bool supportsAgentPage;
  final String profileDefaultModel;
  final String seatModel;
  final bool followDefault;
  final bool verified;
  final String? selectedEffort;
  final ModelCatalog? catalog;
  final AgentOptions? options;
  final bool refreshingCatalog;
  final bool loadingOptions;
  final ValueChanged<String> onSelectModel;
  final VoidCallback onRestoreFollowDefault;
  final ValueChanged<String?> onEffortChanged;
  final String? optionsError;
  final VoidCallback? onRefreshCatalog;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;

    if (memberId == orchestratorId) {
      return _SystemModelPane(
        title: '指挥者双档模型',
        subtitle: '指挥者由主机统一配置「规划/裁决档」与「日常跟进档」两档模型，所有圆桌默认沿用主机设置。',
        rows: [
          ('当前并发上限', '每圆桌最多 ${app.hostMaxActiveRunsPerRoom.value} 个活跃运行'),
        ],
        actionLabel: '前往主机设置修改指挥者模型',
        onOpenHostSettings: () {
          Navigator.of(context).maybePop();
          showSettingsSheet(context, initialTab: SettingsTab.hostOps);
        },
      );
    }

    if (memberId == scribeId) {
      final scribe = app.scribe.value;
      return _SystemModelPane(
        title: '轻量书记员模型',
        subtitle: '书记员固定只读维护双轨纪要，使用的轻量模型在主机设置中统一配置。',
        rows: [
          ('当前模型', scribe.model.isEmpty ? '默认轻量模型' : scribe.model),
        ],
        actionLabel: '前往主机设置查看',
        onOpenHostSettings: () {
          Navigator.of(context).maybePop();
          showSettingsSheet(context, initialTab: SettingsTab.hostOps);
        },
      );
    }

    final editingSeat = inRoom && scope == ModelEditScope.seat;
    final activeModel = editingSeat ? (followDefault ? profileDefaultModel : seatModel) : profileDefaultModel;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (inRoom) ...[
          Row(
            children: [
              Text('修改范围', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.text)),
              const SizedBox(width: 10),
              Expanded(
                child: SegmentedPill<ModelEditScope>(
                  values: const [ModelEditScope.seat, ModelEditScope.profile],
                  selected: scope,
                  label: (s) => s == ModelEditScope.seat ? '仅本桌' : '作为默认（所有圆桌）',
                  height: 32,
                  onChanged: onScopeChanged,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
        ] else
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Row(
              children: [
                Tag('所有圆桌共用', color: c.info, filled: true, icon: Icons.public_rounded),
                const SizedBox(width: 8),
                Text('当前正在修改该角色的默认模型', style: TextStyle(fontSize: 12, color: c.textSecondary)),
              ],
            ),
          ),
        // 继承与验证状态条
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: c.cardHigh,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: c.paneBorder),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    editingSeat && !followDefault ? Icons.push_pin_outlined : Icons.link_rounded,
                    size: 16,
                    color: c.accent,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      !inRoom
                          ? '角色默认模型：$profileDefaultModel'
                          : (supportsAgentPage
                              ? (followDefault
                                  ? '本桌跟随默认：$profileDefaultModel'
                                  : '本桌单独使用 $seatModel（角色默认：$profileDefaultModel）')
                              : '本桌模型：$seatModel'),
                      style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.text),
                    ),
                  ),
                  verified
                      ? Tag('已验证', color: c.success, filled: true, icon: Icons.verified_rounded)
                      : Tag('待首轮验证', color: c.warning, filled: true),
                ],
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      !supportsAgentPage && inRoom
                          ? '需要宿主升级才能跟随默认（当前为旧宿主兼容模式）'
                          : (editingSeat
                              ? (followDefault
                                  ? '修改角色默认后，本桌会在下次启动时同步切换。点选任意模型可转为本桌单独指定。'
                                  : '本桌已单独指定模型，不会随角色默认模型一起变动。')
                              : '修改后将成为该角色在所有圆桌的默认模型；本桌单独指定过的席位不受影响。'),
                      style: TextStyle(fontSize: 11.5, color: c.textSecondary, height: 1.4),
                    ),
                  ),
                  if (inRoom && supportsAgentPage && !followDefault) ...[
                    const SizedBox(width: 8),
                    OutlinedButton(
                      style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
                      onPressed: onRestoreFollowDefault,
                      child: const Text('恢复跟随默认', style: TextStyle(fontSize: 11.5)),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        ModelEffortPicker(
          vendor: vendor,
          vendorLabel: vendorLabel,
          selectedModel: activeModel,
          catalog: catalog,
          options: options,
          selectedEffort: selectedEffort,
          optionsError: optionsError,
          showEffort: editingSeat && !isCustomAcp,
          refreshingCatalog: refreshingCatalog,
          loadingOptions: loadingOptions,
          onModelChanged: onSelectModel,
          onEffortChanged: onEffortChanged,
          onRefreshCatalog: onRefreshCatalog,
        ),
      ],
    );
  }
}

class _SystemModelPane extends StatelessWidget {
  const _SystemModelPane({
    required this.title,
    required this.subtitle,
    required this.rows,
    required this.actionLabel,
    required this.onOpenHostSettings,
  });

  final String title;
  final String subtitle;
  final List<(String, String)> rows;
  final String actionLabel;
  final VoidCallback onOpenHostSettings;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: c.cardHigh,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: c.paneBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: c.text)),
          const SizedBox(height: 6),
          Text(subtitle, style: TextStyle(fontSize: 12, color: c.textSecondary, height: 1.5)),
          const SizedBox(height: 12),
          for (final (k, v) in rows)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Row(
                children: [
                  Text(k, style: TextStyle(fontSize: 12, color: c.textTertiary)),
                  const Spacer(),
                  Text(v, style: monoStyle(context, size: 12, color: c.text)),
                ],
              ),
            ),
          const SizedBox(height: 10),
          FilledButton.tonalIcon(
            onPressed: onOpenHostSettings,
            icon: const Icon(Icons.tune_rounded, size: 16),
            label: Text(actionLabel),
          ),
        ],
      ),
    );
  }
}
