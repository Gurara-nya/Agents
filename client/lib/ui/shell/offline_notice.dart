import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/theme.dart';
import '../../state/app_controller.dart';
import '../widgets/toast.dart';

/// 离线查看时，在统一的提示层里常驻一条“连不上主机”（带「重试」），恢复连接后换成“已重新连上”。
class OfflineNotice extends StatefulWidget {
  const OfflineNotice({super.key, required this.child});
  final Widget child;

  @override
  State<OfflineNotice> createState() => _OfflineNoticeState();
}

class _OfflineNoticeState extends State<OfflineNotice> {
  AppController? _app;
  ToastSink? _toasts;
  ToastHandle? _handle;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _toasts = Toasts.of(context);
    final app = AppScope.read(context);
    if (!identical(app, _app)) {
      _app?.offline.removeListener(_sync);
      _app = app;
      app.offline.addListener(_sync);
      WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
    }
  }

  @override
  void dispose() {
    _handle?.close();
    _app?.offline.removeListener(_sync);
    super.dispose();
  }

  void _sync() {
    if (!mounted) return;
    final app = _app!;
    final toasts = _toasts ?? Toasts.of(context);
    if (app.offline.value && _handle == null) {
      _handle = toasts.custom('offline', (context) => _OfflineCard(app: app));
    } else if (!app.offline.value && _handle != null) {
      _handle!.close();
      _handle = null;
      if (app.connected) toasts.show('已重新连上主机', kind: ToastKind.success);
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class _OfflineCard extends StatefulWidget {
  const _OfflineCard({required this.app});
  final AppController app;

  @override
  State<_OfflineCard> createState() => _OfflineCardState();
}

class _OfflineCardState extends State<_OfflineCard> {
  bool _trying = false;

  Future<void> _retry() async {
    setState(() => _trying = true);
    final ok = await widget.app.reconnectNow();
    if (!mounted) return;
    setState(() => _trying = false);
    if (!ok) Toasts.of(context).show('还是连不上主机，稍后会自动重试', kind: ToastKind.warning);
  }

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).extension<AppColors>() ?? AppColors.dark;
    return Material(
      type: MaterialType.transparency,
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(8, 2, 0, 2),
        child: Row(
          children: [
            Icon(Icons.cloud_off_rounded, size: 18, color: c.warning),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('连不上主机', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500, color: c.text, height: 1.35)),
                  Text(
                    '显示的是这台设备上缓存的内容，只能查看；恢复后自动同步',
                    style: TextStyle(fontSize: 12, color: c.textSecondary, height: 1.35),
                  ),
                ],
              ),
            ),
            TextButton(
              key: const ValueKey('offline.retry'),
              onPressed: _trying ? null : _retry,
              child: _trying
                  ? SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 1.8, color: c.accent))
                  : const Text('重试'),
            ),
          ],
        ),
      ),
    );
  }
}
