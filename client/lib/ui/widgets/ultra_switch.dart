import 'package:material_ui/material_ui.dart';

import '../../core/theme.dart';
import '../../state/app_controller.dart';
import 'toast.dart';

class UltraSwitch extends StatefulWidget {
  const UltraSwitch({super.key, this.menu = false});

  final bool menu;

  @override
  State<UltraSwitch> createState() => _UltraSwitchState();
}

class _UltraSwitchState extends State<UltraSwitch> {
  bool _saving = false;

  Future<void> _set(AppController app, bool enabled) async {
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
    const label = 'Ultra';
    const description = '用于主机上的新回合。GPT 优先使用 Max，Agy 和 DSH 使用最高档，成员可完全访问。';
    final c = context.colors;
    return ListenableBuilder(
      listenable: Listenable.merge([app.hostSettingsDoc, app.offline]),
      builder: (context, _) {
        final settings = app.hostSettingsDoc.value;
        final enabled = settings?.ultraMode ?? false;
        final available = settings != null && !_saving && !app.offline.value;
        if (widget.menu) {
          return MenuItemButton(
            leadingIcon: Icon(enabled ? Icons.check_rounded : Icons.bolt_outlined, size: 16),
            onPressed: available ? () => _set(app, !enabled) : null,
            child: Text('$label ${enabled ? '已开启' : '已关闭'}'),
          );
        }
        return Tooltip(
          message: description,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(label, style: TextStyle(fontSize: 12, color: enabled ? c.accent : c.textSecondary)),
              Semantics(
                label: '全局 Ultra',
                child: SizedBox(
                  height: 32,
                  child: Transform.scale(
                    scale: 0.8,
                    child: Switch(value: enabled, onChanged: available ? (v) => _set(app, v) : null),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
