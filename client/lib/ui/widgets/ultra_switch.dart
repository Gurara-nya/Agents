import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../state/app_controller.dart';
import '../sheets/sheet.dart';
import 'common.dart';
import 'toast.dart';

const _description = '全主机模型成员的新回合将获得完全访问权限，跳过常规计划审批。GPT 优先使用 Max，Agy 和 DSH 使用最高档。关闭后恢复各成员设置。';

/// A single pass after the host confirms Ultra. The conversation, selection
/// and input field stay in their own layers and never move with the effect.
class UltraActivation extends StatefulWidget {
  const UltraActivation({super.key, required this.enabled});
  final bool enabled;

  @override
  State<UltraActivation> createState() => _UltraActivationState();
}

class _UltraActivationState extends State<UltraActivation> with SingleTickerProviderStateMixin {
  late final _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1080),
    reverseDuration: Motion.medium,
  );
  bool _reduced = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduced = VisualPrefs.reduced(context) || MediaQuery.disableAnimationsOf(context);
    if (_reduced) _pulse.value = widget.enabled ? 1 : 0;
  }

  @override
  void didUpdateWidget(UltraActivation oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.enabled == widget.enabled) return;
    if (_reduced) {
      _pulse.value = widget.enabled ? 1 : 0;
    } else if (widget.enabled) {
      _pulse.forward();
    } else if (_pulse.isAnimating) {
      _pulse.reverse();
    } else {
      _pulse.reset();
    }
  }

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: RepaintBoundary(
      child: CustomPaint(key: const ValueKey('ultra-activation'), painter: _UltraWave(_pulse, context.colors.isDark)),
    ),
  );

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }
}

class _UltraWave extends CustomPainter {
  _UltraWave(this.pulse, this.dark) : super(repaint: pulse);
  final Animation<double> pulse;
  final bool dark;
  static const _colors = [Color(0xFF31E7D2), Color(0xFF5984FF), Color(0xFFAF72FF), Color(0xFFFF78B7)];

  @override
  void paint(Canvas canvas, Size size) {
    final t = pulse.value;
    if (t <= 0 || t >= 1 || size.isEmpty) return;
    final area = Offset.zero & size;
    final origin = Offset(size.width * (size.width < 700 ? .50 : .16), size.height * .93);
    final span = (area.topRight - origin).distance;
    final progress = Curves.easeOutCubic.transform(t);
    final envelope = math.sin(math.pi * t);
    final wave = Paint()..style = PaintingStyle.stroke;
    final shader = SweepGradient(
      colors: [
        for (final color in [..._colors, _colors.first]) color.withValues(alpha: envelope * (dark ? .76 : .58)),
      ],
      transform: GradientRotation(t * 1.7),
    ).createShader(Rect.fromCircle(center: origin, radius: span));
    wave.shader = shader;
    canvas.save();
    canvas.clipRect(area);
    final front = span * progress * 1.05;
    final glow = Rect.fromCircle(center: origin, radius: front * 1.06);
    canvas.drawCircle(
      origin,
      glow.width / 2,
      Paint()
        ..shader = RadialGradient(
          colors: [
            _colors[0].withValues(alpha: 0),
            _colors[1].withValues(alpha: .09 * envelope),
            _colors[2].withValues(alpha: .16 * envelope),
            _colors[3].withValues(alpha: 0),
          ],
          stops: const [.69, .86, .94, 1],
        ).createShader(glow),
    );
    for (var i = 0; i < 3; i++) {
      final radius = span * progress * (1.05 - i * .055);
      wave.strokeWidth = i == 0 ? 2 : .7;
      canvas.drawCircle(origin, radius, wave);
    }
    final streak = Paint()..strokeCap = StrokeCap.round;
    final count = size.width < 700 ? 30 : 54;
    for (var i = 0; i < count; i++) {
      final angle = math.pi * (1.02 + i / count) + t * .08;
      final speed = .48 + (i * 37 % 41) / 60;
      final direction = Offset(math.cos(angle), math.sin(angle));
      final head = origin + direction * (progress * span * speed);
      streak
        ..color = _colors[i % 4].withValues(alpha: envelope * (.36 + (i % 5) / 10))
        ..strokeWidth = .8 + i % 3 * .5;
      canvas.drawLine(head - direction * ((6 + i % 9 * 4) * (1 - t)), head, streak);
      if (i.isEven) canvas.drawCircle(head, 1.5 * envelope, streak);
    }
    canvas.drawRRect(
      RRect.fromRectAndRadius(area.deflate(1.5), const Radius.circular(14)),
      wave..strokeWidth = 2.5 * envelope,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_UltraWave oldDelegate) => dark != oldDelegate.dark || pulse != oldDelegate.pulse;
}

class UltraSwitch extends StatefulWidget {
  const UltraSwitch({super.key, this.menu = false});

  final bool menu;

  @override
  State<UltraSwitch> createState() => _UltraSwitchState();
}

class _UltraSwitchState extends State<UltraSwitch> {
  bool _saving = false;

  Future<void> _set(AppController app, bool enabled) async {
    if (_saving || app.offline.value || app.hostSettingsDoc.value == null) return;
    setState(() => _saving = true);
    try {
      await app.setUltraMode(enabled);
    } on Object catch (error) {
      if (mounted) Toasts.of(context).show('Ultra 设置失败：$error');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    if (!app.capabilities.hostUltraMode) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: Listenable.merge([app.hostSettingsDoc, app.offline]),
      builder: (context, _) {
        final settings = app.hostSettingsDoc.value;
        final enabled = settings?.ultraMode ?? false;
        final available = settings != null && !_saving && !app.offline.value;
        if (widget.menu) {
          return MenuItemButton(
            leadingIcon: Icon(enabled ? Icons.bolt_rounded : Icons.bolt_outlined, size: 16),
            onPressed: () => showAdaptiveSheet<void>(
              context,
              maxWidth: 390,
              builder: (ctx) => SingleChildScrollView(
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(child: Text('全局 Ultra', style: ctx.textStyles.titleLarge)),
                        IconAction(icon: Icons.close_rounded, tooltip: '关闭', onTap: () => Navigator.pop(ctx)),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Text(_description, style: ctx.textStyles.bodyMedium),
                    const SizedBox(height: 18),
                    const UltraSwitch(),
                  ],
                ),
              ),
            ),
            child: Text('Ultra ${enabled ? '已开启' : '已关闭'}'),
          );
        }
        return _UnlockSlider(
          enabled: enabled,
          available: available,
          saving: _saving,
          onCommit: (value) => _set(app, value),
        );
      },
    );
  }
}

class _UnlockSlider extends StatefulWidget {
  const _UnlockSlider({required this.enabled, required this.available, required this.saving, required this.onCommit});
  final bool enabled, available, saving;
  final ValueChanged<bool> onCommit;

  @override
  State<_UnlockSlider> createState() => _UnlockSliderState();
}

class _UnlockSliderState extends State<_UnlockSlider> with SingleTickerProviderStateMixin {
  late final _position = AnimationController(vsync: this, value: widget.enabled ? 1 : 0);
  bool _focused = false;
  bool _dragging = false;

  void _settle(bool enabled) {
    _dragging = false;
    _position.animateTo(
      enabled ? 1 : 0,
      duration: VisualPrefs.reduced(context) ? Duration.zero : Motion.medium,
      curve: Motion.emphasized,
    );
  }

  void _commit() {
    if (!widget.available) return;
    _settle(!widget.enabled);
    widget.onCommit(!widget.enabled);
  }

  @override
  void didUpdateWidget(_UnlockSlider old) {
    super.didUpdateWidget(old);
    // Follow other devices and the authoritative response, including failed saves.
    if (old.enabled != widget.enabled || (old.saving && !widget.saving) || (!widget.available && !widget.saving)) {
      _settle(widget.enabled);
    }
  }

  @override
  void dispose() {
    _position.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final enabled = widget.enabled;
    final available = widget.available;
    final label = widget.saving
        ? '正在同步…'
        : enabled
        ? 'Ultra 已开启'
        : '滑动解锁 Ultra';
    const spectrum = [Color(0xFF4F82FC), Color(0xFF7850E4), Color(0xFFB63B96)];
    return Semantics(
      label: '全局 Ultra',
      hint: _description,
      toggled: enabled,
      enabled: available,
      onTap: available ? _commit : null,
      child: Tooltip(
        message: enabled ? '向左滑动关闭。$_description' : '向右滑动开启。$_description',
        child: FocusableActionDetector(
          enabled: available,
          onShowFocusHighlight: (v) => setState(() => _focused = v),
          actions: {
            ActivateIntent: CallbackAction<ActivateIntent>(
              onInvoke: (_) {
                _commit();
                return null;
              },
            ),
          },
          child: AnimatedOpacity(
            duration: VisualPrefs.reduced(context) ? Duration.zero : Motion.fast,
            opacity: available || widget.saving ? 1 : .52,
            child: SizedBox(
              height: 46,
              child: LayoutBuilder(
                builder: (context, constraints) {
                  const diameter = 36.0;
                  final travel = (constraints.maxWidth - diameter - 10).clamp(1.0, double.infinity);
                  return AnimatedBuilder(
                    animation: _position,
                    builder: (context, _) {
                      final t = _position.value;
                      final track = c.isDark ? const Color(0xFF242631) : const Color(0xFFE7E9F3);
                      final ink = Color.lerp(c.text, Colors.white, t)!;
                      return DecoratedBox(
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(25),
                          gradient: LinearGradient(
                            colors: [for (final color in spectrum) Color.lerp(track, color, t)!],
                          ),
                          border: Border.all(
                            color: _focused ? c.accent : Color.lerp(c.paneBorder, Colors.white38, t)!,
                            width: 1.2,
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: spectrum[1].withValues(alpha: .24 * t),
                              blurRadius: 18,
                              offset: const Offset(0, 4),
                            ),
                          ],
                        ),
                        child: Stack(
                          alignment: Alignment.center,
                          children: [
                            Positioned(
                              left: 45,
                              right: 45,
                              child: Opacity(
                                opacity: ((t - .5).abs() * 3 - .5).clamp(0.0, 1.0),
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: AnimatedSwitcher(
                                    duration: VisualPrefs.reduced(context) ? Duration.zero : Motion.fast,
                                    child: Text(
                                      label,
                                      key: ValueKey(label),
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w600,
                                        letterSpacing: .4,
                                        color: ink,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            Positioned(
                              right: 14,
                              child: Opacity(
                                opacity: 1 - t,
                                child: Icon(
                                  Icons.keyboard_double_arrow_right_rounded,
                                  size: 18,
                                  color: c.textSecondary,
                                ),
                              ),
                            ),
                            Positioned(
                              left: 14,
                              child: Opacity(
                                opacity: t,
                                child: const Icon(
                                  Icons.keyboard_double_arrow_left_rounded,
                                  size: 18,
                                  color: Colors.white70,
                                ),
                              ),
                            ),
                            Positioned(
                              left: 5 + travel * t,
                              width: diameter,
                              height: diameter,
                              child: MouseRegion(
                                cursor: available ? SystemMouseCursors.grab : SystemMouseCursors.basic,
                                child: GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  dragStartBehavior: DragStartBehavior.down,
                                  onHorizontalDragStart: !available
                                      ? null
                                      : (_) {
                                          _position.stop();
                                          _dragging = true;
                                        },
                                  onHorizontalDragUpdate: !available
                                      ? null
                                      : (d) {
                                          if (_dragging) _position.value += d.delta.dx / travel;
                                        },
                                  onHorizontalDragEnd: !available
                                      ? null
                                      : (_) {
                                          if (!_dragging) return;
                                          if (enabled ? _position.value < .22 : _position.value > .78) {
                                            _commit();
                                          } else {
                                            _settle(enabled);
                                          }
                                        },
                                  onHorizontalDragCancel: () => _settle(widget.enabled),
                                  child: DecoratedBox(
                                    key: const ValueKey('ultra-thumb'),
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: Color.lerp(
                                        c.isDark ? const Color(0xFF454A60) : Colors.white,
                                        Colors.white,
                                        t,
                                      ),
                                      boxShadow: [
                                        BoxShadow(
                                          color: c.shadow.withValues(alpha: .18),
                                          blurRadius: 7,
                                          offset: const Offset(0, 2),
                                        ),
                                      ],
                                    ),
                                    child: Icon(
                                      enabled ? Icons.bolt_rounded : Icons.lock_outline_rounded,
                                      size: enabled ? 23 : 17,
                                      color: Color.lerp(
                                        c.isDark ? const Color(0xFFD8CAFF) : spectrum[1],
                                        spectrum[1],
                                        t,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}
