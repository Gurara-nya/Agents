import 'package:material_ui/material_ui.dart';

/// 原生行内灰字（Ghost Text）输入框控制器：
/// 重写 [buildTextSpan] 在光标/输入末尾像素级无缝拼接半透明灰字建议，
/// 彻底规避双层 Text 覆盖错位，并在中文输入法（IME）组字期间自动隐藏灰字。
class GhostTextEditingController extends TextEditingController {
  GhostTextEditingController({super.text});

  String _ghostText = '';
  double _ghostOpacity = 1.0;
  double _flashStrength = 0.0;
  int _flashStart = 0;
  int _flashEnd = 0;
  Color _ghostColor = const Color(0x889BA3B8);
  Color _flashColor = const Color(0x330A84FF);

  String get ghostText => _ghostText;

  void setGhost({required String text, required double opacity, Color? color}) {
    final nextColor = color ?? _ghostColor;
    if (_ghostText == text && (_ghostOpacity - opacity).abs() < 0.005 && _ghostColor == nextColor) return;
    _ghostText = text;
    _ghostOpacity = opacity.clamp(0.0, 1.0);
    _ghostColor = nextColor;
    notifyListeners();
  }

  void clearGhost() {
    if (_ghostText.isEmpty) return;
    _ghostText = '';
    notifyListeners();
  }

  /// 采纳补全后的柔和背景高亮闪动（仅渲染层，不改动文本值）。
  void setAcceptFlash({required int start, required int end, required double strength, Color? color}) {
    final nextStrength = strength.clamp(0.0, 1.0);
    final nextColor = color ?? _flashColor;
    if (_flashStart == start &&
        _flashEnd == end &&
        (_flashStrength - nextStrength).abs() < 0.005 &&
        _flashColor == nextColor) {
      return;
    }
    _flashStart = start;
    _flashEnd = end;
    _flashStrength = nextStrength;
    _flashColor = nextColor;
    notifyListeners();
  }

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    final baseSpan = super.buildTextSpan(context: context, style: style, withComposing: withComposing);
    final composingActive = withComposing && value.isComposingRangeValid && !value.composing.isCollapsed;

    // 1. 采纳后的短暂高亮闪动（仅在无组字时应用）
    final children = <InlineSpan>[];
    if (!composingActive && _flashStrength > 0.01 && _flashStart >= 0 && _flashEnd > _flashStart && _flashEnd <= text.length) {
      if (_flashStart > 0) {
        children.add(TextSpan(text: text.substring(0, _flashStart), style: style));
      }
      children.add(
        TextSpan(
          text: text.substring(_flashStart, _flashEnd),
          style: (style ?? const TextStyle()).copyWith(
            backgroundColor: _flashColor.withValues(alpha: _flashColor.a * _flashStrength),
          ),
        ),
      );
      if (_flashEnd < text.length) {
        children.add(TextSpan(text: text.substring(_flashEnd), style: style));
      }
    } else {
      children.add(baseSpan);
    }

    // 2. 仅在无 IME 组字、光标折叠在文本末尾时内联拼接行内灰字
    final sel = value.selection;
    final caretAtEnd = sel.isCollapsed && sel.baseOffset == text.length;
    if (!composingActive && caretAtEnd && _ghostText.isNotEmpty && _ghostOpacity > 0.01) {
      children.add(
        TextSpan(
          text: _ghostText,
          style: (style ?? const TextStyle()).copyWith(
            color: _ghostColor.withValues(alpha: _ghostColor.a * _ghostOpacity),
            fontStyle: FontStyle.normal,
          ),
        ),
      );
    }

    return TextSpan(style: style, children: children);
  }
}
