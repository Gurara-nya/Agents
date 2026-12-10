import 'package:material_ui/material_ui.dart';

import '../../state/app_controller.dart';
import '../../state/update_controller.dart';
import '../sheets/settings_sheet.dart';
import '../widgets/toast.dart';

/// 自动检查发现新版本时提示一次（每个版本只提示一次），点「查看」打开设置 › 更新。
class UpdateNotice extends StatefulWidget {
  const UpdateNotice({super.key, required this.child});
  final Widget child;

  @override
  State<UpdateNotice> createState() => _UpdateNoticeState();
}

class _UpdateNoticeState extends State<UpdateNotice> {
  UpdateController? _updates;
  final Set<String> _told = {};

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final updates = AppScope.read(context).updates;
    if (!identical(updates, _updates)) {
      _updates?.removeListener(_sync);
      _updates = updates..addListener(_sync);
      WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
    }
  }

  @override
  void dispose() {
    _updates?.removeListener(_sync);
    super.dispose();
  }

  void _sync() {
    final u = _updates;
    if (!mounted || u == null || u.stage != UpdateStage.available || !u.hasNewer) return;
    final version = u.latest!.version;
    if (!_told.add(version)) return;
    Toasts.of(context).show(
      '发现新版本 $version',
      kind: ToastKind.info,
      detail: u.latest!.notes.take(2).join('；'),
      actionLabel: '查看',
      onAction: () {
        if (mounted) showSettingsSheet(context, initialTab: SettingsTab.update);
      },
    );
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
