import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../widgets/common.dart';
import '../widgets/orbit_loading.dart';
import '../widgets/token_count.dart';

/// Only the capsule participates in composer layout. The details track its
/// edge in the overlay, including during keyboard and sidebar transitions.
class TokenCapsule extends StatefulWidget {
  const TokenCapsule({super.key, required this.roomId, required this.dense});
  final String roomId;
  final bool dense;

  @override
  State<TokenCapsule> createState() => _TokenCapsuleState();
}

class _TokenCapsuleState extends State<TokenCapsule> with SingleTickerProviderStateMixin {
  final _portal = OverlayPortalController();
  late final _motion = AnimationController(vsync: this, duration: Motion.medium);
  late final _ease = _motion.drive(CurveTween(curve: Motion.emphasized));
  bool _open = false;

  bool _escape(KeyEvent e) {
    if (!_open || e is! KeyDownEvent || e.logicalKey != LogicalKeyboardKey.escape) return false;
    _toggle();
    return true;
  }

  void _toggle() {
    setState(() => _open = !_open);
    final reduced = VisualPrefs.reduced(context);
    if (_open) {
      HardwareKeyboard.instance.addHandler(_escape);
      _portal.show();
      if (reduced) {
        _motion.value = 1;
      } else {
        _motion.forward();
      }
    } else {
      HardwareKeyboard.instance.removeHandler(_escape);
      if (reduced) {
        _motion.value = 0;
        _portal.hide();
      } else {
        _motion.reverse().then((_) {
          if (mounted && !_open) _portal.hide();
        });
      }
    }
  }

  @override
  void dispose() {
    if (_open) HardwareKeyboard.instance.removeHandler(_escape);
    _motion.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final reduce = VisualPrefs.reduced(context);
    return PopScope(
      canPop: !_open,
      onPopInvokedWithResult: (popped, _) {
        if (!popped && _open) _toggle();
      },
      child: TextFieldTapRegion(
        child: TapRegion(
          groupId: this,
          onTapOutside: (_) {
            if (_open) _toggle();
          },
          child: OverlayPortal.overlayChildLayoutBuilder(
            controller: _portal,
            overlayChildBuilder: (context, info) {
              final anchor = MatrixUtils.transformRect(info.childPaintTransform, Offset.zero & info.childSize);
              final size = info.overlaySize;
              final safe = MediaQuery.paddingOf(context);
              final width = math.min(332.0, math.max(0.0, size.width - safe.horizontal - 20));
              final left = (anchor.right - width).clamp(
                safe.left + 10,
                math.max(safe.left + 10, size.width - safe.right - 10 - width),
              );
              final topSpace = anchor.top - safe.top - 18;
              final small = topSpace < 145;
              return Positioned(
                left: left.toDouble(),
                width: width,
                bottom: small ? MediaQuery.viewInsetsOf(context).bottom + 8 : size.height - anchor.top + 8,
                child: TextFieldTapRegion(
                  child: TapRegion(
                    groupId: this,
                    child: FadeTransition(
                      opacity: _ease,
                      child: ScaleTransition(
                        alignment: Alignment.bottomRight,
                        scale: _ease.drive(Tween(begin: .88, end: 1.0)),
                        child: Material(
                          color: Colors.transparent,
                          child: ConstrainedBox(
                            constraints: BoxConstraints(
                              maxHeight: small
                                  ? math.max(0.0, size.height - MediaQuery.viewInsetsOf(context).bottom - safe.top - 18)
                                  : topSpace,
                            ),
                            child: GlassPanel(
                              radius: 21,
                              color: c.paneSolid.withValues(alpha: VisualPrefs.glassOf(context) ? .94 : 1),
                              elevation: 1.3,
                              child: _UsagePanel(app: app, roomId: widget.roomId, onClose: _toggle),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              );
            },
            child: Pressable(
              tooltip: _open ? '收起 Token 统计' : '查看 Token 统计',
              onTap: _toggle,
              builder: (context, hi, _) => AnimatedContainer(
                duration: reduce ? Duration.zero : Motion.fast,
                height: 34,
                padding: EdgeInsets.symmetric(horizontal: widget.dense ? 8 : 11),
                decoration: BoxDecoration(
                  color: Color.alphaBlend(c.accent.withValues(alpha: hi || _open ? .13 : .04), c.paneSolid),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: _open ? c.accent.withValues(alpha: .6) : c.paneBorder),
                  boxShadow: [
                    BoxShadow(color: c.shadow.withValues(alpha: .12), blurRadius: 10, offset: const Offset(0, 3)),
                  ],
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (!widget.dense) ...[
                      Icon(Icons.equalizer_rounded, size: 17, color: c.accent),
                      const SizedBox(width: 6),
                    ],
                    Flexible(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: TokenCount(
                          value: app.roomTokens,
                          reduceMotion: reduce,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: c.text,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    RotationTransition(
                      turns: _ease.drive(Tween(begin: 0.0, end: .5)),
                      child: Icon(Icons.keyboard_arrow_up_rounded, size: 15, color: c.textSecondary),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _UsagePanel extends StatefulWidget {
  const _UsagePanel({required this.app, required this.roomId, required this.onClose});
  final AppController app;
  final String roomId;
  final VoidCallback onClose;

  @override
  State<_UsagePanel> createState() => _UsagePanelState();
}

class _UsagePanelState extends State<_UsagePanel> {
  UsageReport? _report;
  bool _loading = false, _failed = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    widget.app.roomTokens.addListener(_changed);
    _refresh();
  }

  void _changed() {
    // The host also checks provider limits on a usage report. Coalesce bursts.
    _timer ??= Timer(const Duration(seconds: 2), () {
      _timer = null;
      if (_loading) {
        _changed();
      } else {
        _refresh();
      }
    });
  }

  Future<void> _refresh() async {
    final app = widget.app;
    if (_loading || !app.capabilities.hostUsage || app.offline.value) return;
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final report = await app.backend.usageReport(roomId: widget.roomId);
      if (mounted) setState(() => _report = report);
    } on Object {
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  void dispose() {
    widget.app.roomTokens.removeListener(_changed);
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final app = widget.app;
    final report = _report;
    final sub = TextStyle(fontSize: 11.5, color: c.textSecondary);
    return SingleChildScrollView(
      primary: false,
      padding: const EdgeInsets.fromLTRB(17, 12, 17, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(child: Text('本桌用量', style: context.textStyles.titleMedium)),
              if (_loading)
                const SizedBox(width: 28, child: Center(child: OrbitSpinner(size: 14)))
              else if (app.capabilities.hostUsage)
                IconAction(icon: Icons.refresh_rounded, tooltip: '刷新用量', size: 28, iconSize: 17, onTap: _refresh),
              IconAction(icon: Icons.close_rounded, tooltip: '关闭统计', size: 28, iconSize: 17, onTap: widget.onClose),
            ],
          ),
          AnimatedSize(
            duration: VisualPrefs.reduced(context) ? Duration.zero : Motion.medium,
            curve: Motion.emphasized,
            alignment: Alignment.bottomCenter,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (report != null) _Breakdown(report: report, roomId: widget.roomId),
                if (!app.capabilities.hostUsage || app.offline.value || _failed || (report == null && _loading))
                  Padding(
                    padding: const EdgeInsets.only(top: 10),
                    child: Text(
                      app.offline.value
                          ? '离线时无法更新明细'
                          : !app.capabilities.hostUsage
                          ? '此主机仅提供累计用量'
                          : _failed
                          ? '明细更新失败，请点击刷新'
                          : '正在读取成员用量…',
                      style: sub,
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

class _Breakdown extends StatelessWidget {
  const _Breakdown({required this.report, required this.roomId});
  final UsageReport report;
  final String roomId;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final groups = report.groups.where((g) => g.roomId == roomId);
    int sum(int Function(UsageGroup g) value) => groups.fold(0, (n, g) => n + value(g));
    final measured = sum((g) => g.measuredTurns);
    final sub = TextStyle(color: c.textSecondary, fontSize: 11.5);
    if (measured == 0) {
      return Padding(
        padding: const EdgeInsets.only(top: 12),
        child: Text('暂无模型回传的 Token 计数', style: sub),
      );
    }
    final input = sum((g) => g.inputTokens), output = sum((g) => g.outputTokens), total = sum((g) => g.totalTokens);
    final members = <String, int>{};
    for (final g in groups.where((g) => g.measuredTurns > 0)) {
      members.update(g.memberId, (n) => n + g.totalTokens, ifAbsent: () => g.totalTokens);
    }
    final ordered = members.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
    final secondary = c.isDark ? const Color(0xFF50D7C6) : const Color(0xFF038779);
    Widget metric(String label, int count, String part, int portion, Color color) => Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.circle, size: 7, color: color),
              const SizedBox(width: 5),
              Text(label, style: sub),
            ],
          ),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(formatTokenCount(count), style: context.textStyles.titleLarge),
          ),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text('$part  ${formatTokenCount(portion)}', style: sub),
          ),
        ],
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 5),
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          children: [
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                children: [
                  Text(
                    formatTokenCount(total),
                    style: TextStyle(fontSize: 27, fontWeight: FontWeight.w600, color: c.text, letterSpacing: -.7),
                  ),
                  const SizedBox(width: 6),
                  Text('Token', style: sub),
                ],
              ),
            ),
            Text('$measured / ${sum((g) => g.turns)} 回合已统计', style: sub),
          ],
        ),
        const SizedBox(height: 10),
        ClipRRect(
          borderRadius: BorderRadius.circular(5),
          child: SizedBox(
            height: 6,
            child: ColoredBox(
              color: input + output == 0 ? c.divider : secondary,
              child: Align(
                alignment: Alignment.centerLeft,
                child: AnimatedFractionallySizedBox(
                  duration: VisualPrefs.reduced(context) ? Duration.zero : Motion.medium,
                  curve: Motion.emphasized,
                  widthFactor: input + output == 0 ? 0 : input / (input + output),
                  child: ColoredBox(color: c.accent, child: const SizedBox.expand()),
                ),
              ),
            ),
          ),
        ),
        const SizedBox(height: 12),
        if (input + output > 0)
          Row(
            children: [
              metric('输入', input, '其中缓存', sum((g) => g.cachedInputTokens), c.accent),
              const SizedBox(width: 12),
              metric('输出', output, '其中推理', sum((g) => g.reasoningOutputTokens), secondary),
            ],
          )
        else
          Text('模型仅回传了总量', style: sub),
        const SizedBox(height: 14),
        const Divider(),
        const SizedBox(height: 10),
        Text('成员用量', style: sub),
        for (final member in ordered)
          Padding(
            padding: const EdgeInsets.only(top: 7),
            child: Row(
              children: [
                Icon(Icons.circle, size: 8, color: memberStyle(member.key).ink(c.isDark)),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    app.nameOf(member.key),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.textStyles.bodySmall,
                  ),
                ),
                Text(
                  formatTokenCount(member.value),
                  style: TextStyle(color: c.text, fontSize: 12, fontWeight: FontWeight.w600),
                ),
                SizedBox(
                  width: 50,
                  child: Text(
                    total == 0 ? '—' : '${(member.value * 100 / total).toStringAsFixed(0)}%',
                    textAlign: TextAlign.right,
                    style: sub,
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}
