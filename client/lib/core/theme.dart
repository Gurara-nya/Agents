
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'platform.dart';

/// 设计令牌（v2 · Liquid Glass × macOS）。
///
/// 原则：界面本身保持中性灰，系统蓝只用于“可操作 / 已选中”，
/// 成员颜色只用于身份。玻璃材质的底色、高光边与阴影也集中在这里。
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
    required this.glassRim,
    required this.selection,
    required this.bubble,
    required this.bubbleText,
    required this.shadow,
    this.ultra = 0,
  });

  final bool isDark;

  /// 窗口“壁纸”底色。
  final Color bg;
  final Color bgDeep;

  /// 玻璃底色（叠在模糊后的背景上）。
  final Color pane;

  /// 关闭毛玻璃时的实色面板。
  final Color paneSolid;
  final Color paneBorder;

  /// 内容卡片（消息、面板里的分组）。
  final Color card;
  final Color cardHigh;
  final Color hover;
  final Color divider;
  final Color text;
  final Color textSecondary;
  final Color textTertiary;

  /// 系统强调色：只用于可操作和选中状态。
  final Color accent;
  final Color accentSoft;
  final Color success;
  final Color warning;
  final Color danger;
  final Color info;
  final Color codeBg;

  /// 玻璃上沿的镜面高光。
  final Color glassRim;

  /// 侧栏 / 列表的选中底色。
  final Color selection;

  /// 用户气泡。
  final Color bubble;
  final Color bubbleText;
  final Color shadow;
  final double ultra;

  static const dark = AppColors(
    isDark: true,
    bg: Color(0xFF0D0F13),
    bgDeep: Color(0xFF07080A),
    pane: Color(0x8A1A1C21),
    paneSolid: Color(0xFF16181C),
    paneBorder: Color(0x12FFFFFF),
    card: Color(0x0BFFFFFF),
    cardHigh: Color(0xFF24272D),
    hover: Color(0x0CFFFFFF),
    divider: Color(0x0FFFFFFF),
    text: Color(0xFFECEDF0),
    textSecondary: Color(0xFF9EA1A9),
    textTertiary: Color(0xFF686C75),
    accent: Color(0xFF0A84FF),
    accentSoft: Color(0x2E0A84FF),
    success: Color(0xFF30D158),
    warning: Color(0xFFFF9F0A),
    danger: Color(0xFFFF453A),
    info: Color(0xFF64D2FF),
    codeBg: Color(0xFF111317),
    glassRim: Color(0x38FFFFFF),
    selection: Color(0x17FFFFFF),
    bubble: Color(0xFF0A84FF),
    bubbleText: Color(0xFFFFFFFF),
    shadow: Color(0x66000000),
  );

  static const light = AppColors(
    isDark: false,
    bg: Color(0xFFEDEFF3),
    bgDeep: Color(0xFFE1E4EA),
    pane: Color(0xA8FFFFFF),
    paneSolid: Color(0xFFF8F8FA),
    paneBorder: Color(0x0F000000),
    card: Color(0x80FFFFFF),
    cardHigh: Color(0xFFFFFFFF),
    hover: Color(0x09000000),
    divider: Color(0x0F000000),
    text: Color(0xFF1D1D1F),
    textSecondary: Color(0xFF6E6E73),
    textTertiary: Color(0xFFA1A1A6),
    accent: Color(0xFF007AFF),
    accentSoft: Color(0x1F007AFF),
    success: Color(0xFF34C759),
    warning: Color(0xFFFF9500),
    danger: Color(0xFFFF3B30),
    info: Color(0xFF32ADE6),
    codeBg: Color(0xFFF3F4F6),
    glassRim: Color(0xCCFFFFFF),
    selection: Color(0x0F000000),
    bubble: Color(0xFF007AFF),
    bubbleText: Color(0xFFFFFFFF),
    shadow: Color(0x241D2433),
  );

  @override
  AppColors copyWith({Color? accent, bool enableUltra = false}) {
    final hue = isDark ? const Color(0xFFB6A2FF) : const Color(0xFF6541C4);
    final base = isDark ? const Color(0xFF301B54) : const Color(0xFFCEBBFF);
    Color tint(Color color, double amount) => enableUltra ? Color.lerp(color, base, amount)! : color;
    return AppColors(
        ultra: enableUltra ? 1 : ultra,
        isDark: isDark,
        bg: tint(bg, .26),
        bgDeep: tint(bgDeep, .16),
        pane: tint(pane, .18),
        paneSolid: tint(paneSolid, .16),
        paneBorder: enableUltra ? hue.withValues(alpha: .18) : paneBorder,
        card: card,
        cardHigh: tint(cardHigh, .10),
        hover: hover,
        divider: divider,
        text: text,
        textSecondary: textSecondary,
        textTertiary: textTertiary,
        accent: accent ?? (enableUltra ? hue : this.accent),
        accentSoft: enableUltra ? hue.withValues(alpha: isDark ? .16 : .11) : accentSoft,
        success: success,
        warning: warning,
        danger: danger,
        info: info,
        codeBg: codeBg,
        glassRim: enableUltra ? hue.withValues(alpha: .40) : glassRim,
        selection: enableUltra ? hue.withValues(alpha: .12) : selection,
        bubble: enableUltra ? const Color(0xFF6947CE) : bubble,
        bubbleText: bubbleText,
        shadow: shadow,
      );
  }

  @override
  AppColors lerp(ThemeExtension<AppColors>? other, double t) {
    if (other is! AppColors) return this;
    Color l(Color a, Color b) => Color.lerp(a, b, t)!;
    return AppColors(
      ultra: ultra + (other.ultra - ultra) * t,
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
      glassRim: l(glassRim, other.glassRim),
      selection: l(selection, other.selection),
      bubble: l(bubble, other.bubble),
      bubbleText: l(bubbleText, other.bubbleText),
      shadow: l(shadow, other.shadow),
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

const _astra = MemberStyle([Color(0xFFB59CFF), Color(0xFF6E5BF5)], 'A', lightInk: Color(0xFF5B49E0));
const _sol = MemberStyle([Color(0xFFFFC069), Color(0xFFFF7D4D)], 'S', lightInk: Color(0xFFC85A12));
const _carbon = MemberStyle([Color(0xFF4FE3C8), Color(0xFF26A0F0)], 'C', lightInk: Color(0xFF0B8577));
const _user = MemberStyle([Color(0xFFE8EBF2), Color(0xFFA3ACBF)], '你', lightInk: Color(0xFF3A4556));
const _scribe = MemberStyle([Color(0xFF8FD3FF), Color(0xFF5B8DEF)], '记', lightInk: Color(0xFF2F68C9));
const _orchestrator = MemberStyle([Color(0xFF7B9DFF), Color(0xFF3BE6C4)], '指', lightInk: Color(0xFF2B63D9));
const _system = MemberStyle([Color(0xFF8A93A8), Color(0xFF5B6377)], '·', lightInk: Color(0xFF5B6377));
const _extra = [
  MemberStyle([Color(0xFFFF8FB1), Color(0xFFE5486F)], ''),
  MemberStyle([Color(0xFF9BE15D), Color(0xFF00B894)], ''),
  MemberStyle([Color(0xFF7FD3FF), Color(0xFF6C63FF)], ''),
];

/// 宿主档案提供成员名称和可选颜色，内置配色沿用成员身份。
final _looks = <String, MemberStyle>{};


Color? parseHexColor(String? v) {
  if (v == null || !RegExp(r'^#[0-9a-fA-F]{6}$').hasMatch(v)) return null;
  return Color(0xFF000000 | int.parse(v.substring(1), radix: 16));
}

String hexOf(Color c) => '#${(c.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';

String _glyphOf(String name) {
  final t = name.trim();
  if (t.isEmpty) return '?';
  return String.fromCharCode(t.runes.first).toUpperCase();
}

/// 由一个档案颜色派生成员的渐变、深色主题主色与浅色主题文字色。
MemberStyle memberStyleFromColor(Color base, String glyph) {
  final hsl = HSLColor.fromColor(base);
  final light = hsl.withLightness((hsl.lightness + 0.14).clamp(0.0, 0.8)).toColor();
  final deep = hsl.withLightness((hsl.lightness - 0.04).clamp(0.14, 1.0)).toColor();
  final ink = hsl.withLightness((hsl.lightness - 0.12).clamp(0.2, 0.48)).toColor();
  return MemberStyle([light, deep], glyph, lightInk: ink);
}

/// 登记（或更新）成员外观。AppController 在读到成员或档案时调用。
void registerMemberLook(String id, {required String name, String? color, bool builtin = false}) {
  final base = parseHexColor(color);
  _looks.remove(id);
  final fallback = memberStyle(id);
  final glyph = _glyphOf(name);
  _looks[id] = base != null
      ? memberStyleFromColor(base, glyph)
      : MemberStyle(fallback.gradient, glyph, lightInk: fallback.ink(false));
}

MemberStyle memberStyle(String id, {String? name}) {
  final look = _looks[id];
  if (look != null) return look;
  switch (id) {
    case 'astra':
      return _astra;
    case 'sol':
      return _sol;
    case 'carbon':
      return _carbon;
    case 'user':
      return _user;
    case 'scribe':
      return _scribe;
    case 'orchestrator':
      return _orchestrator;
    case 'system':
      return _system;
  }
  final base = _extra[id.hashCode.abs() % _extra.length];
  final glyph = (name ?? id).isEmpty ? '?' : (name ?? id).substring(0, 1).toUpperCase();
  return MemberStyle(base.gradient, glyph);
}

/// 品牌渐变：三位成员的颜色串在一起（只用于标志和少量装饰）。
const brandGradient = [Color(0xFFB59CFF), Color(0xFF4FE3C8), Color(0xFFFFC069)];

/// 浅色界面上的成员色：同一组颜色调深一些，小号光球在白底上也看得清（加载动画用）。
const brandGradientOnLight = [Color(0xFF6E5BF5), Color(0xFF1C9FD8), Color(0xFFF2862E)];

/// 圆角体系：外层面板与内层元素同心（外圆角 = 内圆角 + 内边距）。
abstract final class Radii {
  static const double window = 24;
  static const double panel = 22;
  static const double card = 16;
  static const double row = 10;
  static const double control = 9;
}

abstract final class AppFonts {
  static String? get family {
    if (kIsWeb) return null;
    if (NativePlatform.isWindows) return 'Noto Sans SC';
    return null;
  }

  static const fallback = <String>[
    'Microsoft YaHei UI',
    'Segoe UI Variable Text',
    'Segoe UI',
    'Microsoft YaHei',
    'PingFang SC',
    'Hiragino Sans GB',
    'Noto Sans CJK SC',
    'Noto Sans SC',
    'Roboto',
  ];

  static String get mono {
    if (kIsWeb) return 'monospace';
    if (NativePlatform.isWindows) return 'Cascadia Mono';
    if (NativePlatform.isMacOS || NativePlatform.isIOS) return 'Menlo';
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
    splashFactory: NoSplash.splashFactory,
    highlightColor: Colors.transparent,
    hoverColor: c.hover,
    extensions: [c],
  );
  final t = base.textTheme;
  TextStyle? s(TextStyle? x, double size, FontWeight w, Color color, {double? height, double? spacing}) =>
      x?.copyWith(fontSize: size, fontWeight: w, color: color, height: height, letterSpacing: spacing);
  return base.copyWith(
    textTheme: t.copyWith(
      displaySmall: s(t.displaySmall, 34, FontWeight.w600, c.text, spacing: -0.8, height: 1.12),
      headlineSmall: s(t.headlineSmall, 21, FontWeight.w500, c.text, spacing: -0.3),
      titleLarge: s(t.titleLarge, 18, FontWeight.w500, c.text, spacing: -0.2),
      titleMedium: s(t.titleMedium, 14.5, FontWeight.w500, c.text),
      titleSmall: s(t.titleSmall, 13, FontWeight.w500, c.text),
      bodyLarge: s(t.bodyLarge, 14.5, FontWeight.w400, c.text, height: 1.6),
      bodyMedium: s(t.bodyMedium, 13.5, FontWeight.w400, c.text, height: 1.6),
      bodySmall: s(t.bodySmall, 12, FontWeight.w400, c.textSecondary, height: 1.5),
      labelLarge: s(t.labelLarge, 13, FontWeight.w500, c.text),
      labelMedium: s(t.labelMedium, 12, FontWeight.w400, c.textSecondary),
      labelSmall: s(t.labelSmall, 11, FontWeight.w500, c.textTertiary, spacing: 0.2),
    ),
    dividerTheme: DividerThemeData(color: c.divider, thickness: 1, space: 1),
    tooltipTheme: TooltipThemeData(
      waitDuration: const Duration(milliseconds: 500),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: c.isDark ? const Color(0xF22A2D35) : const Color(0xF2FFFFFF),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: c.paneBorder),
        boxShadow: [BoxShadow(color: c.shadow.withValues(alpha: 0.25), blurRadius: 12, offset: const Offset(0, 4))],
      ),
      textStyle: TextStyle(color: c.text, fontSize: 12, height: 1.4),
    ),
    scrollbarTheme: ScrollbarThemeData(
      thumbColor: WidgetStatePropertyAll(c.textTertiary.withValues(alpha: 0.32)),
      thickness: const WidgetStatePropertyAll(5),
      radius: const Radius.circular(8),
      crossAxisMargin: 2,
    ),
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: c.accent,
      selectionColor: c.accent.withValues(alpha: 0.3),
      selectionHandleColor: c.accent,
    ),
    switchTheme: SwitchThemeData(
      trackOutlineColor: const WidgetStatePropertyAll(Colors.transparent),
      thumbColor: const WidgetStatePropertyAll(Colors.white),
      trackColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected) ? c.success : c.hover.withValues(alpha: 0.16),
      ),
    ),
    menuTheme: MenuThemeData(
      style: MenuStyle(
        backgroundColor: WidgetStatePropertyAll(c.isDark ? const Color(0xF5262930) : const Color(0xF7FFFFFF)),
        surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
        elevation: const WidgetStatePropertyAll(12),
        shadowColor: WidgetStatePropertyAll(c.shadow),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(borderRadius: BorderRadius.circular(12), side: BorderSide(color: c.paneBorder)),
        ),
        padding: const WidgetStatePropertyAll(EdgeInsets.all(5)),
      ),
    ),
    menuButtonTheme: MenuButtonThemeData(
      style: ButtonStyle(
        shape: WidgetStatePropertyAll(RoundedRectangleBorder(borderRadius: BorderRadius.circular(7))),
        backgroundColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.hovered) || states.contains(WidgetState.focused)
              ? c.accent
              : Colors.transparent,
        ),
        foregroundColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.hovered) || states.contains(WidgetState.focused) ? Colors.white : c.text,
        ),
        iconColor: WidgetStateProperty.resolveWith(
          (states) =>
              states.contains(WidgetState.hovered) || states.contains(WidgetState.focused) ? Colors.white : c.textSecondary,
        ),
        textStyle: WidgetStatePropertyAll(
          TextStyle(fontSize: 13, fontFamily: AppFonts.family, fontFamilyFallback: AppFonts.fallback),
        ),
        minimumSize: const WidgetStatePropertyAll(Size(180, 30)),
        padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 10)),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: c.isDark ? const Color(0xFF1F2228) : const Color(0xFFFAFAFC),
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20), side: BorderSide(color: c.paneBorder)),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: c.accent,
        foregroundColor: Colors.white,
        shape: const StadiumBorder(),
        textStyle: TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w600,
          fontFamily: AppFonts.family,
          fontFamilyFallback: AppFonts.fallback,
        ),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: c.text,
        side: BorderSide(color: c.paneBorder),
        shape: const StadiumBorder(),
        textStyle: TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w500,
          fontFamily: AppFonts.family,
          fontFamilyFallback: AppFonts.fallback,
        ),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: c.accent,
        shape: const StadiumBorder(),
        textStyle: TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w500,
          fontFamily: AppFonts.family,
          fontFamilyFallback: AppFonts.fallback,
        ),
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: c.isDark ? const Color(0xF22A2D35) : const Color(0xF21D1D1F),
      contentTextStyle: TextStyle(
        color: Colors.white,
        fontSize: 13,
        fontFamily: AppFonts.family,
        fontFamilyFallback: AppFonts.fallback,
      ),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      elevation: 0,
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
