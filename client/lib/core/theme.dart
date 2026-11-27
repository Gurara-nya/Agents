import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

/// 设计令牌：所有颜色从这里取，深浅两套主题各一份。
@immutable
class AppColors extends ThemeExtension<AppColors> {
  const AppColors({
    required this.isDark,
    required this.bg,
    required this.bgDeep,
    required this.pane,
    required this.paneSolid,
    required this.paneBorder,
    required this.card,
    required this.cardHigh,
    required this.hover,
    required this.divider,
    required this.text,
    required this.textSecondary,
    required this.textTertiary,
    required this.accent,
    required this.accentSoft,
    required this.success,
    required this.warning,
    required this.danger,
    required this.info,
    required this.codeBg,
  });

  final bool isDark;
  final Color bg;
  final Color bgDeep;
  final Color pane;
  final Color paneSolid;
  final Color paneBorder;
  final Color card;
  final Color cardHigh;
  final Color hover;
  final Color divider;
  final Color text;
  final Color textSecondary;
  final Color textTertiary;
  final Color accent;
  final Color accentSoft;
  final Color success;
  final Color warning;
  final Color danger;
  final Color info;
  final Color codeBg;

  static const dark = AppColors(
    isDark: true,
    bg: Color(0xFF07090E),
    bgDeep: Color(0xFF040509),
    pane: Color(0xB80E1119),
    paneSolid: Color(0xF00E1119),
    paneBorder: Color(0x14FFFFFF),
    card: Color(0xE6141822),
    cardHigh: Color(0xFF1B202C),
    hover: Color(0x0FFFFFFF),
    divider: Color(0x12FFFFFF),
    text: Color(0xFFE8EBF4),
    textSecondary: Color(0xFFA0A7BB),
    textTertiary: Color(0xFF6A7186),
    accent: Color(0xFF8D93FF),
    accentSoft: Color(0x268D93FF),
    success: Color(0xFF3DDC97),
    warning: Color(0xFFFFB547),
    danger: Color(0xFFFF5D7A),
    info: Color(0xFF5AB8FF),
    codeBg: Color(0xFF0B0E15),
  );

  static const light = AppColors(
    isDark: false,
    bg: Color(0xFFF2F3F8),
    bgDeep: Color(0xFFE6E8F0),
    pane: Color(0xC7FFFFFF),
    paneSolid: Color(0xF7FFFFFF),
    paneBorder: Color(0x17101828),
    card: Color(0xF2FFFFFF),
    cardHigh: Color(0xFFF5F6FA),
    hover: Color(0x0B101828),
    divider: Color(0x12101828),
    text: Color(0xFF12151E),
    textSecondary: Color(0xFF576074),
    textTertiary: Color(0xFF8B92A5),
    accent: Color(0xFF5B5FEF),
    accentSoft: Color(0x1F5B5FEF),
    success: Color(0xFF12A26B),
    warning: Color(0xFFD48806),
    danger: Color(0xFFE5395B),
    info: Color(0xFF2E8BEA),
    codeBg: Color(0xFFF4F5F9),
  );

  @override
  AppColors copyWith({Color? accent}) => AppColors(
        isDark: isDark,
        bg: bg,
        bgDeep: bgDeep,
        pane: pane,
        paneSolid: paneSolid,
        paneBorder: paneBorder,
        card: card,
        cardHigh: cardHigh,
        hover: hover,
        divider: divider,
        text: text,
        textSecondary: textSecondary,
        textTertiary: textTertiary,
        accent: accent ?? this.accent,
        accentSoft: accentSoft,
        success: success,
        warning: warning,
        danger: danger,
        info: info,
        codeBg: codeBg,
      );

  @override
  AppColors lerp(ThemeExtension<AppColors>? other, double t) {
    if (other is! AppColors) return this;
    Color l(Color a, Color b) => Color.lerp(a, b, t)!;
    return AppColors(
      isDark: t < 0.5 ? isDark : other.isDark,
      bg: l(bg, other.bg),
      bgDeep: l(bgDeep, other.bgDeep),
      pane: l(pane, other.pane),
      paneSolid: l(paneSolid, other.paneSolid),
      paneBorder: l(paneBorder, other.paneBorder),
      card: l(card, other.card),
      cardHigh: l(cardHigh, other.cardHigh),
      hover: l(hover, other.hover),
      divider: l(divider, other.divider),
      text: l(text, other.text),
      textSecondary: l(textSecondary, other.textSecondary),
      textTertiary: l(textTertiary, other.textTertiary),
      accent: l(accent, other.accent),
      accentSoft: l(accentSoft, other.accentSoft),
      success: l(success, other.success),
      warning: l(warning, other.warning),
      danger: l(danger, other.danger),
      info: l(info, other.info),
      codeBg: l(codeBg, other.codeBg),
    );
  }
}

/// 每位成员的视觉身份：渐变、主色、浅色主题文字色和头像字形。
@immutable
class MemberStyle {
  const MemberStyle(this.gradient, this.glyph, {Color? lightInk}) : _lightInk = lightInk;
  final List<Color> gradient;
  final String glyph;
  final Color? _lightInk;
  Color get solid => gradient.first;
  Color get deep => gradient.last;
  Color ink(bool isDark) => isDark ? solid : (_lightInk ?? deep);
}

const _astra = MemberStyle([Color(0xFFB09BFF), Color(0xFF6366F1)], 'A', lightInk: Color(0xFF5B5FEF));
const _sol = MemberStyle([Color(0xFFFFC56B), Color(0xFFFF7A59)], 'S', lightInk: Color(0xFFD45D18));
const _carbon = MemberStyle([Color(0xFF3BE6C4), Color(0xFF2D9CFF)], 'C', lightInk: Color(0xFF0E8A7E));
const _user = MemberStyle([Color(0xFFE6EAF2), Color(0xFF9AA4BA)], '你', lightInk: Color(0xFF364152));
const _system = MemberStyle([Color(0xFF8A93A8), Color(0xFF5B6377)], '·', lightInk: Color(0xFF5B6377));
const _extra = [
  MemberStyle([Color(0xFFFF8FB1), Color(0xFFE5486F)], ''),
  MemberStyle([Color(0xFF9BE15D), Color(0xFF00B894)], ''),
  MemberStyle([Color(0xFF7FD3FF), Color(0xFF6C63FF)], ''),
];

MemberStyle memberStyle(String id, {String? name}) {
  switch (id) {
    case 'astra':
      return _astra;
    case 'sol':
      return _sol;
    case 'carbon':
      return _carbon;
    case 'user':
      return _user;
    case 'system':
      return _system;
  }
  final base = _extra[id.hashCode.abs() % _extra.length];
  final glyph = (name ?? id).isEmpty ? '?' : (name ?? id).substring(0, 1).toUpperCase();
  return MemberStyle(base.gradient, glyph);
}

/// 品牌渐变：三位成员的颜色串在一起。
const brandGradient = [Color(0xFFB09BFF), Color(0xFF3BE6C4), Color(0xFFFFC56B)];

abstract final class AppFonts {
  static String? get family {
    if (kIsWeb) return null;
    if (Platform.isWindows) return 'Microsoft YaHei UI';
    return null;
  }

  static const fallback = <String>[
    'Segoe UI',
    'Microsoft YaHei UI',
    'Microsoft YaHei',
    'PingFang SC',
    'Hiragino Sans GB',
    'Noto Sans CJK SC',
    'Noto Sans SC',
    'Roboto',
  ];

  static String get mono {
    if (kIsWeb) return 'monospace';
    if (Platform.isWindows) return 'Cascadia Mono';
    if (Platform.isMacOS || Platform.isIOS) return 'Menlo';
    return 'monospace';
  }

  static const monoFallback = <String>[
    'Consolas',
    'Menlo',
    'Roboto Mono',
    'monospace',
    'Microsoft YaHei UI',
    'PingFang SC',
    'Noto Sans CJK SC',
  ];
}

ThemeData buildTheme(AppColors c) {
  final brightness = c.isDark ? Brightness.dark : Brightness.light;
  final scheme = ColorScheme.fromSeed(
    seedColor: c.accent,
    brightness: brightness,
    primary: c.accent,
    surface: c.cardHigh,
    error: c.danger,
  );
  final base = ThemeData(
    brightness: brightness,
    colorScheme: scheme,
    fontFamily: AppFonts.family,
    fontFamilyFallback: AppFonts.fallback,
    scaffoldBackgroundColor: Colors.transparent,
    canvasColor: c.paneSolid,
    extensions: [c],
  );
  final t = base.textTheme;
  TextStyle? s(TextStyle? x, double size, FontWeight w, Color color, {double? height, double? spacing}) =>
      x?.copyWith(fontSize: size, fontWeight: w, color: color, height: height, letterSpacing: spacing);
  return base.copyWith(
    textTheme: t.copyWith(
      displaySmall: s(t.displaySmall, 34, FontWeight.w700, c.text, spacing: -0.6, height: 1.15),
      headlineSmall: s(t.headlineSmall, 22, FontWeight.w700, c.text, spacing: -0.3),
      titleLarge: s(t.titleLarge, 18, FontWeight.w600, c.text, spacing: -0.2),
      titleMedium: s(t.titleMedium, 15, FontWeight.w600, c.text),
      titleSmall: s(t.titleSmall, 13, FontWeight.w600, c.text),
      bodyLarge: s(t.bodyLarge, 15, FontWeight.w400, c.text, height: 1.55),
      bodyMedium: s(t.bodyMedium, 14, FontWeight.w400, c.text, height: 1.55),
      bodySmall: s(t.bodySmall, 12.5, FontWeight.w400, c.textSecondary, height: 1.45),
      labelLarge: s(t.labelLarge, 13.5, FontWeight.w600, c.text),
      labelMedium: s(t.labelMedium, 12, FontWeight.w500, c.textSecondary),
      labelSmall: s(t.labelSmall, 11, FontWeight.w600, c.textTertiary, spacing: 0.3),
    ),
    dividerTheme: DividerThemeData(color: c.divider, thickness: 1, space: 1),
    tooltipTheme: TooltipThemeData(
      waitDuration: const Duration(milliseconds: 450),
      decoration: BoxDecoration(
        color: c.isDark ? const Color(0xF2202533) : const Color(0xF21B1F2A),
        borderRadius: BorderRadius.circular(8),
      ),
      textStyle: const TextStyle(color: Colors.white, fontSize: 12),
    ),
    scrollbarTheme: ScrollbarThemeData(
      thumbColor: WidgetStatePropertyAll(c.textTertiary.withValues(alpha: 0.35)),
      thickness: const WidgetStatePropertyAll(6),
      radius: const Radius.circular(8),
    ),
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: c.accent,
      selectionColor: c.accent.withValues(alpha: 0.32),
      selectionHandleColor: c.accent,
    ),
    switchTheme: SwitchThemeData(
      trackOutlineColor: const WidgetStatePropertyAll(Colors.transparent),
      thumbColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected) ? Colors.white : c.textSecondary,
      ),
      trackColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected) ? c.accent : c.hover,
      ),
    ),
    menuTheme: MenuThemeData(
      style: MenuStyle(
        backgroundColor: WidgetStatePropertyAll(c.cardHigh),
        surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(borderRadius: BorderRadius.circular(14), side: BorderSide(color: c.paneBorder)),
        ),
        padding: const WidgetStatePropertyAll(EdgeInsets.all(6)),
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: c.isDark ? const Color(0xFF232838) : const Color(0xFF1B1F2A),
      contentTextStyle: const TextStyle(color: Colors.white, fontSize: 13),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
    ),
  );
}

extension AppThemeContext on BuildContext {
  AppColors get colors => Theme.of(this).extension<AppColors>()!;
  TextTheme get textStyles => Theme.of(this).textTheme;
}

TextStyle monoStyle(BuildContext context, {double size = 12.5, Color? color, FontWeight? weight}) => TextStyle(
      fontFamily: AppFonts.mono,
      fontFamilyFallback: AppFonts.monoFallback,
      fontSize: size,
      height: 1.55,
      color: color ?? context.colors.text,
      fontWeight: weight,
    );
