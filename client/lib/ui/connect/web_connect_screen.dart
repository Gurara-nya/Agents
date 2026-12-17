import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/theme.dart';
import '../../data/backend.dart';
import '../../data/remote_backend.dart';
import '../../state/app_controller.dart';
import '../widgets/common.dart';
import '../widgets/orbit_logo.dart';

class WebConnectScreen extends StatefulWidget {
  const WebConnectScreen({super.key});

  @override
  State<WebConnectScreen> createState() => _WebConnectScreenState();
}

class _WebConnectScreenState extends State<WebConnectScreen> {
  final _code = TextEditingController();
  final _key = TextEditingController();
  bool _connecting = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final app = AppScope.read(context);
      if (!app.trySavedDeviceAtStartup) return;
      app.trySavedDeviceAtStartup = false;
      _connect(restore: true);
    });
  }

  Future<void> _connect({bool restore = false}) async {
    if (_connecting) return;
    final code = _code.text.trim();
    if (!restore &&
        (code.isNotEmpty || _key.text.isNotEmpty) &&
        (code.length != 6 || _key.text.trim().isEmpty)) {
      setState(() => _error = '请输入转发密钥和 6 位数字配对码');
      return;
    }
    if (code.isNotEmpty) {
      FocusScope.of(context).unfocus();
      TextInput.finishAutofillContext(shouldSave: false);
    }
    final app = AppScope.read(context);
    setState(() {
      _connecting = true;
      _error = null;
    });
    try {
      await app.connect(
        RemoteBackend(
          baseUrl: Uri.base.resolve('/agent-host/').toString(),
          pairingCode: code.isEmpty ? null : code,
          relayKey: code.isEmpty ? null : _key.text.trim(),
          deviceName: 'Agents 网页 · ${app.settings.deviceName}',
        ),
      );
    } on BackendException catch (error) {
      if (mounted && !(restore && error.status == 401)) {
        setState(() => _error = error.message);
      }
    } on Object catch (error) {
      if (mounted) setState(() => _error = '连接失败 · $error');
    } finally {
      if (mounted) setState(() => _connecting = false);
    }
  }

  @override
  void dispose() {
    _code.dispose();
    _key.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: GlassPanel(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        const OrbitLogo(size: 32),
                        const SizedBox(width: 10),
                        Text('Agents', style: context.textStyles.headlineSmall),
                      ],
                    ),
                    const SizedBox(height: 18),
                    Text('连接到主机', style: context.textStyles.titleLarge),
                    const SizedBox(height: 6),
                    Text(
                      '首次使用时，输入现有转发密钥和电脑上 AgentsHost 托盘菜单显示的 6 位配对码。',
                      style: TextStyle(
                        fontSize: 13,
                        color: colors.textSecondary,
                        height: 1.5,
                      ),
                    ),
                    const SizedBox(height: 16),
                    TextField(
                      controller: _key,
                      enabled: !_connecting,
                      obscureText: true,
                      autocorrect: false,
                      textInputAction: TextInputAction.next,
                      decoration: const InputDecoration(labelText: '转发密钥'),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: _code,
                      enabled: !_connecting,
                      keyboardType: TextInputType.number,
                      textInputAction: TextInputAction.go,
                      autofillHints: const [AutofillHints.oneTimeCode],
                      inputFormatters: [
                        FilteringTextInputFormatter.digitsOnly,
                        LengthLimitingTextInputFormatter(6),
                      ],
                      decoration: InputDecoration(
                        labelText: '配对码',
                        errorText: _error,
                        errorMaxLines: 4,
                      ),
                      onSubmitted: (_) => _connect(),
                    ),
                    const SizedBox(height: 14),
                    FilledButton(
                      onPressed: _connecting ? null : () => _connect(),
                      child: Text(_connecting ? '正在连接…' : '连接主机'),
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
