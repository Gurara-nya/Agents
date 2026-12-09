import 'package:material_ui/material_ui.dart';

/// 全应用统一的操作反馈（提示条）：同一种外观、按结果着色的图标、桌面上不再横跨整个窗口。
///
/// 两种用法：
/// * `showToast(context, '已复制')`；
/// * 已经拿着 `ScaffoldMessengerState` 时：`messenger?.showSnackBar(toastBar('已保存'))`。
///
/// 不指定 [ToastKind] 时按文案判断：失败 / 无法 / 错误类为错误，上限 / 请先类为提醒，“已…”为成功。
enum ToastKind { info, success, warning, error }

abstract final class Toasts {
  /// 应用窗口宽度，由 MaterialApp.builder 每帧更新；宽屏时提示条收窄居中。
  static double viewportWidth = 0;

  static const double _wideWidth = 460;

  static ToastKind guess(String message) {
    final m = message.trim();
    if (RegExp(r'失败|无法|错误|出错|异常|不存在|未找到|找不到|不支持|被拒绝|已拒绝').hasMatch(m)) return ToastKind.error;
    if (RegExp(r'超过|最多|上限|请先|暂不|不能|未能|稍后').hasMatch(m)) return ToastKind.warning;
    if (m.startsWith('已') || m.contains('成功') || m.contains('完成')) return ToastKind.success;
    return ToastKind.info;
  }

  static IconData icon(ToastKind kind) => switch (kind) {
        ToastKind.success => Icons.check_circle_rounded,
        ToastKind.warning => Icons.warning_amber_rounded,
        ToastKind.error => Icons.error_rounded,
        ToastKind.info => Icons.info_rounded,
      };

  static Color tint(ToastKind kind) => switch (kind) {
        ToastKind.success => const Color(0xFF34D399),
        ToastKind.warning => const Color(0xFFFFB547),
        ToastKind.error => const Color(0xFFFF6B61),
        ToastKind.info => const Color(0xFF64B5FF),
      };
}

/// 统一样式的 SnackBar。
SnackBar toastBar(
  String message, {
  ToastKind? kind,
  Duration? duration,
  SnackBarAction? action,
  String? detail,
}) {
  final k = kind ?? Toasts.guess(message);
  final wide = Toasts.viewportWidth >= 720;
  return SnackBar(
    behavior: SnackBarBehavior.floating,
    width: wide ? Toasts._wideWidth : null,
    duration: duration ?? (k == ToastKind.error ? const Duration(seconds: 5) : const Duration(milliseconds: 2600)),
    action: action,
    padding: const EdgeInsetsDirectional.fromSTEB(14, 10, 10, 10),
    content: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child: Icon(Toasts.icon(k), size: 17, color: Toasts.tint(k)),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(message, maxLines: 4, overflow: TextOverflow.ellipsis, style: const TextStyle(height: 1.4)),
              if (detail != null && detail.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(detail,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12, height: 1.35, color: Color(0xCCFFFFFF))),
                ),
            ],
          ),
        ),
      ],
    ),
  );
}

/// 在 [context] 所在的提示条通道上显示一条反馈；同一时间只保留最新一条。
void showToast(
  BuildContext context,
  String message, {
  ToastKind? kind,
  Duration? duration,
  String? actionLabel,
  VoidCallback? onAction,
  String? detail,
}) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return;
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(toastBar(
      message,
      kind: kind,
      duration: duration,
      detail: detail,
      action: actionLabel == null || onAction == null ? null : SnackBarAction(label: actionLabel, onPressed: onAction),
    ));
}
