import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/backend.dart';
import '../../data/relay.dart';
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
  final _origin = Uri.base.resolve('/agent-host/');
  bool _connecting = true;
  bool _trusted = false;
  bool _multiHost = true;
  String? _error;
  RelayHost? _selected;
  List<RelayHost>? _hosts;
  final _paired = <String>{};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _session();
    });
  }

  Future<void> _session({bool list = false}) async {
    final app = AppScope.read(context);
    final restore = !list && app.trySavedDeviceAtStartup;
    app.trySavedDeviceAtStartup = false;
    final gateway = RemoteBackend(baseUrl: _origin.toString(), deviceName: app.settings.deviceName);
    setState(() {
      _connecting = true;
      _error = null;
    });
    try {
      final info = await gateway.request(
        list ? 'POST' : 'GET',
        'web/session',
        list ? {'relayKey': _key.text.trim()} : null,
      );
      if (!mounted) return;
      if (list) {
        final entries = (info['hosts'] as List).whereType<Map>().map((h) => h.cast<String, Object?>()).toList();
        _paired
          ..clear()
          ..addAll(entries.where((h) => h['paired'] == true).map((h) => h['id'] as String));
        _hosts = entries.map(RelayHost.fromJson).toList();
        _trusted = true;
        _key.clear();
      } else {
        _trusted = info['trusted'] == true;
        _multiHost = info['multiHost'] == true;
        final last = info['lastHost'];
        if (restore && last is String) {
          await _connect(restoreId: _multiHost ? last : '');
        }
      }
    } on BackendException catch (error) {
      _showError(error);
    } on Object {
      _error = '无法读取连接信息，请稍后再试';
    } finally {
      await gateway.close();
      if (mounted) setState(() => _connecting = false);
    }
  }

  void _showError(BackendException error) {
    if (error.code == 'relay_key') _trusted = false;
    _error = error.message;
  }

  Future<void> _connect({String? restoreId}) async {
    final code = restoreId == null ? _code.text.trim() : '';
    if (restoreId == null && (code.length != 6 || (!_trusted && _key.text.trim().isEmpty))) {
      setState(() => _error = _trusted ? '请输入 6 位数字配对码' : '请输入转发密钥和 6 位数字配对码');
      return;
    }
    FocusScope.of(context).unfocus();
    TextInput.finishAutofillContext(shouldSave: false);
    final app = AppScope.read(context);
    final id = restoreId ?? _selected?.id ?? '';
    final url = id.isEmpty ? _origin : _origin.resolve('h/$id/');
    setState(() {
      _connecting = true;
      _error = null;
    });
    try {
      await app.connect(
        RemoteBackend(
          baseUrl: url.toString(),
          pairingCode: code.isEmpty ? null : code,
          relayKey: _trusted || code.isEmpty ? null : _key.text.trim(),
          deviceName: 'Agents 网页 · ${app.settings.deviceName}',
        ),
      );
    } on BackendException catch (error) {
      if (!mounted) return;
      if (restoreId != null && error.status == 401) {
        _paired.remove(restoreId);
        _error = '配对已失效，请在电脑上重新获取配对码';
      } else {
        _showError(error);
      }
    } on Object {
      if (mounted) _error = '无法连接主机，请检查网络后重试';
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
    final selected = _selected;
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
                child: AnimatedSize(
                  duration: Motion.medium,
                  alignment: Alignment.topCenter,
                  curve: Motion.emphasized,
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
                      Text(selected == null ? '连接到主机' : '连接 ${selected.name}', style: context.textStyles.titleLarge),
                      const SizedBox(height: 6),
                      Text(
                        '在目标电脑的 AgentsHost 中获取配对码。Ubuntu 可运行 agents-host pair。',
                        style: TextStyle(fontSize: 13, color: colors.textSecondary, height: 1.5),
                      ),
                      const SizedBox(height: 16),
                      if (!_trusted) ...[
                        TextField(
                          controller: _key,
                          enabled: !_connecting,
                          obscureText: true,
                          autocorrect: false,
                          enableSuggestions: false,
                          textInputAction: TextInputAction.next,
                          decoration: const InputDecoration(labelText: '转发密钥', hintText: '在这个浏览器首次连接时填写'),
                        ),
                        const SizedBox(height: 10),
                      ],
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
                          hintText: selected == null && _multiHost ? '输入 6 位数字，自动匹配电脑' : '6 位数字',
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
                      if (_multiHost)
                        TextButton(
                          onPressed: _connecting ? null : () {
                            if (_hosts != null || selected != null) {
                              setState(() {
                                _hosts = null;
                                _selected = null;
                                _error = null;
                              });
                            } else {
                              _session(list: true);
                            }
                          },
                          child: Text(_hosts == null && selected == null ? '选择已配对或旧版主机' : '返回自动匹配'),
                        ),
                      if (_hosts?.isEmpty == true) const Text('还没有已登记的主机'),
                      for (final host in _hosts ?? const <RelayHost>[])
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          enabled: !_connecting && host.online,
                          title: Text(host.name, overflow: TextOverflow.ellipsis),
                          subtitle: Text(host.displayId),
                          trailing: Text(!host.online ? '离线' : _paired.contains(host.id) ? '已配对' : '选择'),
                          onTap: () {
                            if (_paired.contains(host.id)) {
                              _connect(restoreId: host.id);
                            } else {
                              setState(() {
                                _selected = host;
                                _hosts = null;
                                _error = null;
                              });
                            }
                          },
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
