import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/decor_ticker.dart';
import '../../core/diagnostics.dart';
import '../../core/format.dart';
import '../../core/motion.dart';
import '../../core/platform.dart';
import '../../core/theme.dart';
import '../../data/backend.dart';
import '../../data/device_tokens.dart';
import '../../data/local_cache.dart';
import '../../data/mock_backend.dart';
import '../../data/relay.dart';
import '../../data/remote_backend.dart';
import '../../state/app_controller.dart';
import '../../state/connections.dart';
import '../sheets/member_admin.dart' show confirmAction;
import '../widgets/common.dart';
import '../widgets/fit_text.dart';
import '../widgets/orbit_loading.dart';
import '../widgets/glass.dart';
import '../widgets/orbit_logo.dart';
import '../widgets/segmented_pill.dart';

/// 要连接的主机：直连地址，或经转发服务器（带转发密钥和证书指纹）。
class ConnectTarget {
  const ConnectTarget({required this.url, this.code = '', this.label, this.relayKey, this.relayPin});
  final String url;
  final String code;

  /// 历史连接里的名字；null 表示沿用原名。
  final String? label;
  final String? relayKey;
  final String? relayPin;
}

typedef RelayHostLister = Future<List<RelayHost>> Function({
  required String server,
  required int port,
  required String key,
  required String fingerprint,
});

typedef RelayCodeResolver = Future<RelayHost> Function({
  required String server,
  required int port,
  required String key,
  required String fingerprint,
  required String code,
});

enum _Mode { direct, relay }

/// 首次启动：连接主机并配对，从历史连接一键登录，或直接进入演示模式。
/// 主机可以直连（本机或 HTTPS 地址），也可以经转发服务器（agents_relay.py）从在线主机列表里选。
class ConnectScreen extends StatefulWidget {
  static const stepDwell = Duration(milliseconds: 700);
  static const exitDuration = Duration(milliseconds: 300);
  const ConnectScreen({
    super.key,
    this.createDemoBackend = MockBackend.new,
    this.onDemoConnected,
    this.createRemoteBackend,
    this.listRelayHosts = fetchRelayHosts,
    this.resolveCode = resolveRelayCode,
  });
  final RoomBackend Function() createDemoBackend;
  final Future<void> Function()? onDemoConnected;

  /// 测试可替换真实连接。
  final RoomBackend Function(ConnectTarget target)? createRemoteBackend;

  /// 列出转发服务器上的主机（测试可替换）。
  final RelayHostLister listRelayHosts;
  final RelayCodeResolver resolveCode;

  @override
  State<ConnectScreen> createState() => _ConnectScreenState();
}

class _ConnectScreenState extends State<ConnectScreen> with TickerProviderStateMixin {
  final _name = TextEditingController();
  final _address = TextEditingController();
  final _port = TextEditingController();
  final _code = TextEditingController();
  final _relayServer = TextEditingController();
  final _relayPort = TextEditingController();
  final _relayKey = TextEditingController();
  final _addressFocus = FocusNode();
  final _relayFocus = FocusNode();
  final _codeFocus = FocusNode();
  late final AnimationController _shake = AnimationController(vsync: this, duration: const Duration(milliseconds: 520));
  late final _exit = AnimationController(vsync: this, duration: ConnectScreen.exitDuration);
  final List<ConnectStep> _done = [];
  ConnectStep? _step;
  bool _busy = false;
  bool _demo = false;
  String? _error;
  int _availableStep = -1;
  Timer? _stepTimer;
  bool _holdingStep = false;
  Completer<void>? _presentation;

  bool _ready = false;
  bool _formOpen = false;
  _Mode _mode = _Mode.direct;

  /// 正在编辑或重新配对的历史连接；连接成功且地址变了时，旧条目会被替换。
  String? _editingUrl;

  /// 正在从历史连接里登录的那一条。
  String? _connectingUrl;

  /// 本机保存了设备令牌（可以直接登录）的地址。
  Set<String> _paired = {};

  // 经转发服务器：查到的主机、核对过的证书指纹、选中的主机。
  bool _keyVisible = false;
  bool _savedRelay = false;
  bool _finding = false;
  List<RelayHost>? _relayHosts;
  String _relayPin = '';
  String? _relayOrigin;
  String? _pickedHost;
  Set<String> _pairedRelay = {};

  void _showAvailableSteps() {
    if (!mounted || !_busy || _holdingStep) return;
    final next = _done.length + (_step == null ? 0 : 1);
    if (next > _availableStep) return;
    _holdingStep = true;
    final gate = _presentation;
    setState(() {
      if (_step != null) _done.add(_step!);
      _step = next < ConnectStep.values.length ? ConnectStep.values[next] : null;
    });
    // Count each dwell from the frame that actually displayed this step.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || gate != _presentation) return;
      _stepTimer = Timer(ConnectScreen.stepDwell, () {
        _stepTimer = null;
        if (_step != null) {
          _holdingStep = false;
          _showAvailableSteps();
          return;
        }
        if (VisualPrefs.reduced(context)) {
          _stepTimer = Timer(ConnectScreen.exitDuration, () => _finishAfterFrame(gate));
        } else {
          _exit.forward(from: 0).whenCompleteOrCancel(() {
            if (mounted && gate == _presentation) _finishAfterFrame(gate);
          });
        }
      });
    });
  }

  void _finishAfterFrame(Completer<void>? gate) {
    WidgetsBinding.instance.endOfFrame.then((_) {
      if (mounted && gate == _presentation) _finishPresentation();
    });
  }

  void _finishPresentation() {
    _stepTimer?.cancel();
    _stepTimer = null;
    _holdingStep = false;
    _presentation?.complete();
    _presentation = null;
  }

  @override
  void initState() {
    super.initState();
    _addressFocus.addListener(() {
      if (!_addressFocus.hasFocus) _tidyAddress();
    });
    _relayFocus.addListener(() {
      if (!_relayFocus.hasFocus) _tidyRelayAddress();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final app = AppScope.read(context);
      if (app.startDemoAtStartup) {
        app.startDemoAtStartup = false;
        final play = widget.onDemoConnected;
        await _connectDemo();
        if (app.connected && app.isDemo && play != null) unawaited(play());
        return;
      }
      if (!app.trySavedDeviceAtStartup || app.phase != ConnectionPhase.disconnected) return;
      app.trySavedDeviceAtStartup = false;
      try {
        final url = app.settings.serverUrl;
        final saved = await RemoteBackend.hasSavedDevice(url);
        if (!mounted || !saved || _busy || app.phase != ConnectionPhase.disconnected) return;
        final entry = app.settings.connectionFor(RemoteBackend.normalize(url).toString());
        if (entry != null && entry.viaRelay) {
          final key = await _storedRelayKey(entry);
          if (key != null && mounted) {
            await _connectUrl(entry.url, code: '', label: null, relayKey: key, relayPin: entry.relayFingerprint);
          }
        } else if (entry == null || !entry.viaRelay) {
          await _connectUrl(url, code: '', label: null);
        }
      } on Object {
        /* The connection form remains available on a new device. */
      }
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_ready) return;
    _ready = true;
    final settings = AppScope.read(context).settings;
    final known = settings.connectionFor(settings.serverUrl);
    if (settings.connections.isEmpty || known == null) {
      _formOpen = true;
      _fill(settings.serverUrl, name: known?.name ?? '');
    }
    unawaited(_loadPaired());
  }

  @override
  void dispose() {
    _finishPresentation();
    for (final c in [_name, _address, _port, _code, _relayServer, _relayPort, _relayKey]) {
      c.dispose();
    }
    _addressFocus.dispose();
    _relayFocus.dispose();
    _codeFocus.dispose();
    _shake.dispose();
    _exit.dispose();
    super.dispose();
  }

  Future<void> _loadPaired() async {
    final settings = AppScope.read(context).settings;
    final found = <String>{};
    for (final c in List.of(settings.connections)) {
      if (await DeviceTokens.has(c.url)) found.add(c.url);
    }
    if (mounted) setState(() => _paired = found);
  }

  Future<String?> _storedRelayKey(SavedConnection entry) async {
    final parsed = parseRelayHostUrl(entry.url);
    if (parsed == null) return null;
    try {
      final key = await DeviceTokens.load(relayKeyStorageKey(parsed.server, parsed.port));
      return key == null || key.isEmpty ? null : key;
    } on Object catch (e) {
      DiagLog.record('relay.key.load', e);
      return null;
    }
  }

  /// 把一个主机地址拆进表单的「地址」「端口」两栏。
  void _fill(String url, {String name = ''}) {
    Uri? uri;
    try {
      uri = RemoteBackend.normalize(url);
    } on Object {
      uri = Uri.tryParse(url.trim());
    }
    if (uri == null || uri.host.isEmpty) {
      _address.text = url.trim();
      _port.clear();
    } else {
      _address.text = HostAddress(host: uri.host, scheme: uri.scheme, path: uri.path).display;
      _port.text = '${uri.port}';
    }
    _name.text = name;
    _code.clear();
  }

  /// 地址栏失去焦点时：粘贴的完整网址里的端口挪到「端口」一栏，协议是默认推断的就去掉。
  void _tidyAddress() {
    final parsed = HostAddress.parse(_address.text);
    if (parsed == null || !mounted) return;
    setState(() {
      if (parsed.port != null) _port.text = '${parsed.port}';
      if (parsed.display != _address.text.trim()) _address.text = parsed.display;
    });
  }

  void _tidyRelayAddress() {
    final parsed = HostAddress.parse(_relayServer.text);
    if (parsed == null || !mounted) return;
    final host = parsed.host.contains(':') ? '[${parsed.host}]' : parsed.host;
    setState(() {
      if (parsed.port != null) _relayPort.text = '${parsed.port}';
      if (host != _relayServer.text.trim()) _relayServer.text = host;
    });
  }

  String? _formUrl() => HostAddress.parse(_address.text)?.url(_port.text);

  ({String server, int port})? _relayTarget() {
    final parsed = HostAddress.parse(_relayServer.text);
    if (parsed == null) return null;
    final typed = _relayPort.text.trim();
    final port = typed.isEmpty ? (parsed.port ?? 18900) : int.tryParse(typed);
    if (port == null || port < 1 || port > 65535) return null;
    return (server: parsed.host, port: port);
  }

  /// 以前核对过的这台转发服务器的证书指纹（历史连接里记着）。
  String _knownPin(String server, int port) {
    final origin = relayOrigin(server, port).toString();
    for (final c in AppScope.read(context).settings.connections) {
      final parsed = c.viaRelay ? parseRelayHostUrl(c.url) : null;
      if (parsed != null && relayOrigin(parsed.server, parsed.port).toString() == origin) return c.relayFingerprint;
    }
    return '';
  }

  void _relayChanged() {
    if (_relayHosts == null && _pickedHost == null) return;
    setState(() {
      _relayHosts = null;
      _pickedHost = null;
    });
  }

  /// 新建经转发的连接时，带上最近用过的转发服务器（地址、端口和密钥）。
  Future<void> _prefillRelay() async {
    if (_relayServer.text.trim().isNotEmpty) return;
    final settings = AppScope.read(context).settings;
    final last = settings.connections.where((c) => c.viaRelay).firstOrNull;
    final parsed = last == null ? null : parseRelayHostUrl(last.url);
    if (last == null || parsed == null) {
      _relayPort.text = '18900';
      return;
    }
    _relayServer.text = parsed.server.contains(':') ? '[${parsed.server}]' : parsed.server;
    _relayPort.text = '${parsed.port}';
    final key = await _storedRelayKey(last);
    if (!mounted || key == null || _relayKey.text.isNotEmpty || _editingUrl != null ||
        _relayTarget() != (server: parsed.server, port: parsed.port)) {
      return;
    }
    setState(() {
      _relayKey.text = key;
      _savedRelay = true;
    });
  }

  void _openForm({String? edit, bool focusCode = false}) {
    final settings = AppScope.read(context).settings;
    final entry = edit == null ? null : settings.connectionFor(edit);
    final relay = entry != null && entry.viaRelay ? parseRelayHostUrl(entry.url) : null;
    setState(() {
      _formOpen = true;
      _editingUrl = edit;
      _error = null;
      _code.clear();
      if (entry != null && relay != null) {
        _mode = _Mode.relay;
        _savedRelay = false;
        _relayServer.text = relay.server.contains(':') ? '[${relay.server}]' : relay.server;
        _relayPort.text = '${relay.port}';
        _relayPin = entry.relayFingerprint;
        _relayOrigin = '${relay.server}:${relay.port}';
        _relayHosts = [RelayHost(id: relay.hostId, name: entry.title, online: true, version: entry.hostVersion)];
        _pickedHost = relay.hostId;
        _pairedRelay = {};
        _name.text = entry.name;
      } else if (entry != null) {
        _mode = _Mode.direct;
        _fill(edit!, name: entry.name);
      } else {
        if (settings.connections.firstOrNull?.viaRelay == true) _mode = _Mode.relay;
        _name.clear();
        _address.clear();
        _port.clear();
        _relayHosts = null;
        _pickedHost = null;
      }
    });
    if (entry != null && relay != null) {
      unawaited(_storedRelayKey(entry).then((key) {
        if (key != null && mounted) setState(() => _relayKey.text = key);
      }));
    } else if (entry == null && _mode == _Mode.relay) {
      unawaited(_prefillRelay());
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (focusCode) {
        _codeFocus.requestFocus();
      } else {
        (_mode == _Mode.relay ? (_savedRelay ? _codeFocus : _relayFocus) : _addressFocus).requestFocus();
      }
    });
  }

  void _closeForm() => setState(() {
        _formOpen = false;
        _editingUrl = null;
        _error = null;
      });

  void _switchMode(_Mode mode) {
    if (mode == _mode) return;
    setState(() {
      _mode = mode;
      _error = null;
    });
    if (mode == _Mode.relay) unawaited(_prefillRelay());
  }

  Future<void> _connectDemo() => _run(widget.createDemoBackend(), demo: true);

  Future<void> _connectForm() async {
    if (_busy) return;
    if (_mode == _Mode.relay) {
      if (_pickedHost == null) {
        final code = _code.text.trim();
        if (code.isNotEmpty && code.length != 6) {
          _fail('请输入 6 位数字配对码');
          return;
        }
        await _findHosts(code: code);
      } else {
        await _connectPicked();
      }
      return;
    }
    _tidyAddress();
    final url = _formUrl();
    if (url == null) {
      _fail(_address.text.trim().isEmpty ? '请填写主机地址' : '地址或端口不对：例如 agents.example.com 和 443，或 127.0.0.1 和 18820');
      return;
    }
    final previous = _editingUrl;
    final identity = await _connectUrl(url, code: _code.text.trim(), label: _name.text.trim());
    await _replaceEdited(previous, identity);
  }

  /// 编辑后换了地址：用新条目替换旧的，旧地址的登录凭据也一起清掉。
  Future<void> _replaceEdited(String? previous, String? identity) async {
    if (identity == null || previous == null || previous == identity) return;
    AppScope.read(context).settings.forgetConnection(previous);
    try {
      await DeviceTokens.forget(previous);
    } on Object catch (e) {
      DiagLog.record('device.tokens.forget', e);
    }
  }

  Future<void> _findHosts({String code = ''}) async {
    if (_finding || _busy) return;
    _tidyRelayAddress();
    final target = _relayTarget();
    final key = _relayKey.text.trim();
    if (target == null) {
      _fail('转发服务器地址或端口不对：例如 203.0.113.8 和 18900');
      return;
    }
    if (key.isEmpty) {
      _fail('请填写转发密钥：转发服务器上 agents_relay.py info 显示的那一串');
      return;
    }
    final origin = '${target.server}:${target.port}';
    var pin = _relayOrigin == origin && _relayPin.isNotEmpty ? _relayPin : _knownPin(target.server, target.port);
    setState(() {
      _finding = true;
      _error = null;
    });
    Future<List<RelayHost>> query() async {
      if (code.isEmpty) {
        return widget.listRelayHosts(server: target.server, port: target.port, key: key, fingerprint: pin);
      }
      final match = await widget.resolveCode(
        server: target.server, port: target.port, key: key, fingerprint: pin, code: code,
      );
      return [match];
    }
    try {
      List<RelayHost> hosts;
      try {
        hosts = await query();
      } on UntrustedRelayCertificate catch (e) {
        if (!mounted) return;
        final trusted = await _confirmFingerprint(e, origin);
        if (!trusted) return;
        pin = e.fingerprint;
        hosts = await query();
      }
      final paired = <String>{};
      for (final h in hosts) {
        if (await DeviceTokens.has(relayHostUrl(target.server, target.port, h.id))) paired.add(h.id);
      }
      try {
        await DeviceTokens.save(relayKeyStorageKey(target.server, target.port), key);
      } on Object catch (e) {
        DiagLog.record('relay.key.save', e);
      }
      if (!mounted || !_formOpen || _mode != _Mode.relay) return;
      if (code.isNotEmpty) {
        final match = hosts.single;
        _relayPin = pin;
        _relayOrigin = origin;
        await _connectUrl(
          relayHostUrl(target.server, target.port, match.id),
          code: code, label: match.name, relayKey: key, relayPin: pin,
        );
        return;
      }
      setState(() {
        _relayHosts = hosts;
        _relayPin = pin;
        _relayOrigin = origin;
        _pairedRelay = paired;
        if (_pickedHost != null && !hosts.any((h) => h.id == _pickedHost)) _pickedHost = null;
        if (hosts.isEmpty) {
          _error = '这台转发服务器上还没有主机：在电脑上的 AgentsHost「主机设置」或安装向导里填写它并开启转发。';
        }
      });
    } on UntrustedRelayCertificate catch (e) {
      _fail('转发服务器的证书和刚才核对的不一致（${e.fingerprint.substring(0, 23)}…）');
    } on BackendException catch (e) {
      if (mounted && e.code == 'relay_key') setState(() => _savedRelay = false);
      _fail(e.message);
    } finally {
      if (mounted) setState(() => _finding = false);
    }
  }

  Future<bool> _confirmFingerprint(UntrustedRelayCertificate e, String origin) async {
    final c = context.colors;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(e.changed ? '转发服务器的证书变了' : '第一次连接这台转发服务器'),
        content: SizedBox(
          width: 400,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                e.changed
                    ? '$origin 出示的证书和以前记住的不一样。只有服务器重装过、换了证书时才应该继续；否则可能有人在冒充它。'
                    : '请和服务器上 agents_relay.py info 显示的「证书指纹」核对，一致再信任。以后这台设备只认这张证书。',
                style: TextStyle(fontSize: 13, height: 1.6, color: c.textSecondary),
              ),
              const SizedBox(height: 12),
              Text('证书指纹（SHA-256）', style: TextStyle(fontSize: 12, color: c.textTertiary)),
              const SizedBox(height: 4),
              SelectableText(e.fingerprint, key: const ValueKey('connect.relay.fingerprint'), style: monoStyle(context, size: 12.5)),
              if (e.changed) ...[
                const SizedBox(height: 10),
                Text('以前记住的', style: TextStyle(fontSize: 12, color: c.textTertiary)),
                const SizedBox(height: 4),
                SelectableText(e.pinned, style: monoStyle(context, size: 12).copyWith(color: c.textTertiary)),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
            key: const ValueKey('connect.relay.trust'),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(e.changed ? '仍然信任新证书' : '一致，信任'),
          ),
        ],
      ),
    );
    return ok ?? false;
  }

  void _pickHost(RelayHost host) {
    if (_busy || !host.online) return;
    if (_pairedRelay.contains(host.id) && _editingUrl == null) {
      setState(() => _pickedHost = host.id);
      unawaited(_connectPicked());
      return;
    }
    setState(() {
      _pickedHost = host.id;
      _error = null;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _codeFocus.requestFocus();
    });
  }

  Future<void> _connectPicked() async {
    final target = _relayTarget();
    final id = _pickedHost;
    if (target == null || id == null) return;
    final host = _relayHosts?.where((h) => h.id == id).firstOrNull;
    final typed = _name.text.trim();
    final label = typed.isNotEmpty ? typed : (host?.name ?? '');
    final previous = _editingUrl;
    final identity = await _connectUrl(
      relayHostUrl(target.server, target.port, id),
      code: _code.text.trim(),
      label: label,
      relayKey: _relayKey.text.trim(),
      relayPin: _relayPin,
    );
    await _replaceEdited(previous, identity);
  }

  /// 连接成功时返回规范化后的地址。
  Future<String?> _connectUrl(
    String url, {
    required String code,
    required String? label,
    String? relayKey,
    String? relayPin,
  }) async {
    if (_busy) return null;
    final app = AppScope.read(context);
    final String identity;
    final RoomBackend backend;
    try {
      identity = RemoteBackend.normalize(url).toString();
      final target = ConnectTarget(url: identity, code: code, label: label, relayKey: relayKey, relayPin: relayPin);
      backend = widget.createRemoteBackend?.call(target) ??
          RemoteBackend(
            baseUrl: identity,
            pairingCode: code,
            deviceName: app.settings.deviceName,
            label: label,
            relayKey: relayKey,
            relayPin: relayPin,
          );
    } on BackendException catch (e) {
      _fail(e.message);
      return null;
    }
    app.settings.update((s) => s.serverUrl = identity);
    _connectingUrl = identity;
    final ok = await _run(backend, demo: false, identity: identity, code: code, label: label, viaRelay: relayKey != null);
    return ok ? identity : null;
  }

  Future<bool> _run(
    RoomBackend backend, {
    required bool demo,
    String? identity,
    String code = '',
    String? label,
    bool viaRelay = false,
  }) async {
    if (_busy) return false;
    final app = AppScope.read(context);
    setState(() {
      _busy = true;
      _demo = demo;
      _error = null;
      _done.clear();
      _step = null;
      _availableStep = -1;
      _exit.value = 0;
      _presentation = Completer<void>();
    });
    try {
      await app.connect(
        backend,
        onStep: (s) {
          if (!mounted) return;
          _availableStep = s.index;
          _showAvailableSteps();
        },
        beforeEnteringWorkspace: () {
          _availableStep = ConnectStep.values.length;
          _showAvailableSteps();
          return _presentation?.future ?? Future<void>.value();
        },
      );
      return app.connected;
    } on Object catch (e) {
      // 已配对的主机连不上（不是配对码或转发密钥的问题），而这台设备上有它的缓存：进入离线查看。
      if (!demo && code.isEmpty && backend is RemoteBackend && e is BackendException && e.unreachable) {
        final offline = RemoteBackend(
          baseUrl: backend.base.toString(),
          deviceName: backend.deviceName,
          label: backend.label,
          relayKey: backend.relayKey,
          relayPin: backend.relayPin,
        );
        if (await app.connectOffline(offline)) {
          _finishPresentation();
          if (mounted) {
            setState(() {
              _busy = false;
              _step = null;
            });
          }
          return true;
        }
      }
      var message = e is BackendException ? e.message : '$e';
      final settings = app.settings;
      final relayKeyWrong = e is BackendException && e.code == 'relay_key';
      if (identity != null && relayKeyWrong && mounted) {
        // 转发密钥不对：打开这条连接的转发表单，让用户改密钥。
        final entry = settings.connectionFor(identity);
        if (entry != null) {
          _openForm(edit: identity);
        } else {
          setState(() => _formOpen = true);
        }
      } else if (identity != null &&
          e is BackendException &&
          (e.status == 401 || e.message.contains('配对码')) &&
          e.code != 'relay_key') {
        // 没有可用的登录凭据：打开这条连接的表单，光标放在配对码上。
        if (code.isEmpty && e.status == 401) {
          message = '这台设备在主机上的配对已失效（可能在「主机设置」里被移除了）。请重新获取配对码。';
        }
        if (mounted) {
          final entry = settings.connectionFor(identity);
          if (entry != null) {
            _openForm(edit: identity, focusCode: true);
          } else {
            setState(() {
              _formOpen = true;
              if (!viaRelay && _formUrl() != identity) _fill(identity, name: label ?? '');
            });
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) _codeFocus.requestFocus();
            });
          }
          setState(() {
            _paired.remove(identity);
            final relay = parseRelayHostUrl(identity);
            if (relay != null) _pairedRelay.remove(relay.hostId);
          });
        }
      }
      _fail(message);
      return false;
    } finally {
      _connectingUrl = null;
    }
  }

  void _fail(String message) {
    if (!mounted) return;
    _finishPresentation();
    setState(() {
      _busy = false;
      _error = message;
      _step = null;
    });
    if (!VisualPrefs.reduced(context)) _shake.forward(from: 0);
  }

  void _cancel() {
    unawaited(AppScope.read(context).disconnect());
    _finishPresentation();
    _exit.reset();
    setState(() {
      _busy = false;
      _step = null;
      _error = null;
    });
  }

  Future<void> _openSaved(SavedConnection c) async {
    if (_busy) return;
    if (!_paired.contains(c.url)) {
      _openForm(edit: c.url, focusCode: true);
      setState(() => _error = '第一次连接「${c.title}」需要配对码：在主机电脑的 AgentsHost 托盘图标或「主机设置」里获取。');
      return;
    }
    if (!c.viaRelay) {
      await _connectUrl(c.url, code: '', label: null);
      return;
    }
    final key = await _storedRelayKey(c);
    if (!mounted) return;
    if (key == null) {
      _openForm(edit: c.url);
      setState(() => _error = '这台设备上没有保存这台转发服务器的密钥，请重新填写转发密钥。');
      return;
    }
    await _connectUrl(c.url, code: '', label: null, relayKey: key, relayPin: c.relayFingerprint);
  }

  Future<void> _rename(SavedConnection c) async {
    final name = await showDialog<String>(
      context: context,
      builder: (_) => _RenameDialog(initial: c.name, hint: c.isLocal ? '这台电脑' : c.uri.host),
    );
    if (name == null || !mounted) return;
    AppScope.read(context).settings.renameConnection(c.url, name);
    setState(() {});
  }

  Future<void> _remove(SavedConnection c) async {
    final ok = await confirmAction(
      context,
      title: '删除这条连接？',
      body: '「${c.title}」会从历史连接里删掉，这台设备为它保存的登录凭据和本机缓存的聊天、文件也一并清除。'
          '主机上的配对记录不受影响，需要时可在主机的「主机设置」里移除。',
      action: '删除',
      danger: true,
    );
    if (!ok || !mounted) return;
    final settings = AppScope.read(context).settings;
    settings.forgetConnection(c.url);
    try {
      await LocalCache.forgetHost(c.url);
      await DeviceTokens.forget(c.url);
      final relay = c.viaRelay ? parseRelayHostUrl(c.url) : null;
      if (relay != null) {
        final origin = relayOrigin(relay.server, relay.port).toString();
        final stillUsed = settings.connections.any((other) {
          final r = other.viaRelay ? parseRelayHostUrl(other.url) : null;
          return r != null && relayOrigin(r.server, r.port).toString() == origin;
        });
        if (!stillUsed) await DeviceTokens.forget(relayKeyStorageKey(relay.server, relay.port));
      }
    } on Object catch (e) {
      DiagLog.record('device.tokens.forget', e);
    }
    if (!mounted) return;
    setState(() {
      _paired.remove(c.url);
      if (_editingUrl == c.url) _editingUrl = null;
      if (settings.connections.isEmpty) {
        _formOpen = true;
        _fill(settings.serverUrl);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final page = Scaffold(
      backgroundColor: Colors.transparent,
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, cons) {
            final wide = cons.maxWidth >= 900;
            final card = AnimatedBuilder(
              animation: _shake,
              builder: (context, child) => Transform.translate(
                offset: Offset(math.sin(_shake.value * math.pi * 6) * 10 * (1 - _shake.value), 0),
                child: child,
              ),
              child: _card(context),
            );
            if (wide) {
              return SingleChildScrollView(
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: cons.maxHeight),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 20),
                    child: Row(
                      children: [
                        Expanded(child: Center(child: _hero(context, big: true))),
                        Padding(
                          padding: const EdgeInsets.only(right: 72),
                          child: SizedBox(
                            width: 440,
                            child: GlassEntrance(delay: const Duration(milliseconds: 120), child: card),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            }
            return Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 24, 20, 24),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 440),
                  child: Column(
                    children: [
                      _hero(context, big: false),
                      const SizedBox(height: 28),
                      GlassEntrance(delay: const Duration(milliseconds: 120), child: card),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
    return Stack(fit: StackFit.expand, children: [
      page,
      IgnorePointer(child: AnimatedBuilder(animation: _exit, builder: (context, _) {
        if (_exit.isDismissed) return const SizedBox.shrink();
        return ColoredBox(color: context.colors.bg.withValues(alpha: Curves.easeInOut.transform(_exit.value)));
      })),
    ]);
  }

  Widget _hero(BuildContext context, {required bool big}) {
    final c = context.colors;
    return FadeSlideIn(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: big ? CrossAxisAlignment.start : CrossAxisAlignment.center,
        children: [
          OrbitLogo(size: big ? 128 : 96),
          SizedBox(height: big ? 28 : 18),
          GradientText(
            'Agents',
            style: context.textStyles.displaySmall?.copyWith(
              fontSize: big ? 52 : 40,
              fontWeight: FontWeight.w600,
              color: Colors.white,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            '多 AI 项目群 · 让圆桌成员在同一个项目中协作',
            textAlign: big ? TextAlign.start : TextAlign.center,
            style: TextStyle(fontSize: big ? 16 : 14, color: c.textSecondary),
          ),
          SizedBox(height: big ? 36 : 22),
          const FittedBox(fit: BoxFit.scaleDown, child: _ArchitectureStrip()),
        ],
      ),
    );
  }

  Widget _card(BuildContext context) {
    final c = context.colors;
    final settings = AppScope.read(context).settings;
    final relayStep = _mode == _Mode.relay && _pickedHost == null;
    return GlassPanel(
      radius: 26,
      wallpaperOnly: true,
      padding: const EdgeInsets.fromLTRB(24, 24, 24, 20),
      child: ListenableBuilder(
        listenable: settings,
        builder: (context, _) {
          final saved = settings.connections;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('连接到主机', style: context.textStyles.headlineSmall),
              const SizedBox(height: 6),
              Text(
                isIOS
                    ? '主机运行在电脑上。iPhone 可选择「经转发服务器」，或直连已配置 HTTPS 的主机。'
                        '请在电脑上的 AgentsHost 托盘菜单或「主机设置」获取配对码。'
                    : isPhone
                    ? '主机运行在电脑上。用数据线时在电脑上运行 adb reverse tcp:18820 tcp:18820，地址填 127.0.0.1；'
                        '在外面时选「经转发服务器」，首次验证转发密钥后，输入电脑上的配对码即可连接。'
                        '配对码在电脑上 AgentsHost 的托盘菜单或「主机设置」里获取。'
                    : '第一次连接：右键主机电脑任务栏右下角的 AgentsHost 图标，选「获取配对码」，把 6 位数字填在下面。'
                        '主机在别的电脑上时选「经转发服务器」。连过的主机都记在「历史连接」里，以后点一下直接登录。',
                style: TextStyle(fontSize: 12.5, height: 1.6, color: c.textSecondary),
              ),
              const SizedBox(height: 18),
              if (saved.isNotEmpty) ...[
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '历史连接',
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.textSecondary),
                      ),
                    ),
                    if (!_formOpen || _editingUrl != null)
                      TextButton.icon(
                        key: const ValueKey('connect.new'),
                        onPressed: _busy ? null : () => _openForm(),
                        icon: const Icon(Icons.add_rounded, size: 16),
                        label: const Text('新连接'),
                      ),
                  ],
                ),
                const SizedBox(height: 4),
                for (final entry in saved)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: _SavedTile(
                      key: ValueKey('connect.saved.${entry.url}'),
                      connection: entry,
                      paired: _paired.contains(entry.url),
                      connecting: _busy && _connectingUrl == entry.url,
                      selected: _formOpen && _editingUrl == entry.url,
                      enabled: !_busy,
                      onTap: () => unawaited(_openSaved(entry)),
                      onAction: (action) {
                        switch (action) {
                          case 'connect':
                            unawaited(_openSaved(entry));
                          case 'rename':
                            unawaited(_rename(entry));
                          case 'edit':
                            _openForm(edit: entry.url, focusCode: !_paired.contains(entry.url));
                          case 'remove':
                            unawaited(_remove(entry));
                        }
                      },
                    ),
                  ),
              ],
              AnimatedSize(
                duration: Motion.medium,
                curve: Motion.emphasized,
                alignment: Alignment.topCenter,
                child: _formOpen ? _form(context, hasSaved: saved.isNotEmpty) : const SizedBox(width: double.infinity),
              ),
              AnimatedSize(
                duration: Motion.medium,
                curve: Motion.emphasized,
                child: _error == null
                    ? const SizedBox(width: double.infinity)
                    : Padding(
                        padding: const EdgeInsets.only(top: 12),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Icon(Icons.error_outline_rounded, size: 16, color: c.danger),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(_error!, style: TextStyle(fontSize: 12.5, color: c.danger, height: 1.45)),
                            ),
                          ],
                        ),
                      ),
              ),
              AnimatedSize(
                duration: Motion.medium,
                curve: Motion.emphasized,
                child: !_busy
                    ? const SizedBox(width: double.infinity)
                    : Padding(
                        padding: const EdgeInsets.only(top: 16),
                        child: Column(mainAxisSize: MainAxisSize.min, children: [
                          Row(children: [
                            const Expanded(child: OrbitLoading('正在连接主机', showLabel: false)),
                            TextButton(onPressed: _cancel, child: const Text('取消连接')),
                          ]),
                          _Steps(done: _done, current: _step),
                        ]),
                      ),
              ),
              if (_formOpen) ...[
                const SizedBox(height: 20),
                _PrimaryButton(
                  key: const ValueKey('connect.submit'),
                  label: _busy && !_demo
                      ? '正在连接…'
                      : _finding
                          ? '正在查找主机…'
                          : relayStep
                              ? (_code.text.isNotEmpty ? '按配对码连接' : _relayHosts == null ? '查找主机' : '刷新主机列表')
                              : '连接',
                  busy: (_busy && !_demo) || _finding,
                  onTap: _busy || _finding ? null : _connectForm,
                ),
              ],
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(child: Divider(color: c.divider)),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    child: Text('或', style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
                  ),
                  Expanded(child: Divider(color: c.divider)),
                ],
              ),
              const SizedBox(height: 10),
              Pressable(
                onTap: _busy ? null : _connectDemo,
                builder: (context, hi, _) => AnimatedContainer(
                  duration: Motion.fast,
                  height: 44,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: hi ? c.hover : Colors.transparent,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: c.paneBorder),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_busy && _demo)
                        SizedBox(width: 16, height: 16, child: OrbitSpinner())
                      else
                        Icon(Icons.auto_awesome_rounded, size: 17, color: c.accent),
                      const SizedBox(width: 8),
                      Text(
                        '进入演示模式',
                        style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500, color: c.text),
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        child: FitText('不用安装主机，先看看怎么用', style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _form(BuildContext context, {required bool hasSaved}) {
    final c = context.colors;
    return Padding(
      padding: EdgeInsets.only(top: hasSaved ? 6 : 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (hasSaved)
            Row(
              children: [
                Expanded(
                  child: Text(
                    _editingUrl != null ? '编辑或重新配对' : '新连接',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.textSecondary),
                  ),
                ),
                TextButton(onPressed: _busy ? null : _closeForm, child: const Text('收起')),
              ],
            ),
          if (_editingUrl == null) ...[
            Align(
              alignment: Alignment.centerLeft,
              child: SegmentedPill<_Mode>(
                key: const ValueKey('connect.mode'),
                values: _Mode.values,
                selected: _mode,
                label: (m) => m == _Mode.direct ? '直接连接' : '经转发服务器',
                icon: (m) => m == _Mode.direct ? Icons.link_rounded : Icons.hub_outlined,
                onChanged: (m) {
                  if (!_busy && !_finding) _switchMode(m);
                },
              ),
            ),
            const SizedBox(height: 14),
          ],
          if (_mode == _Mode.direct) _directForm(context) else _relayForm(context),
        ],
      ),
    );
  }

  Widget _nameField() => _Field(
        fieldKey: const ValueKey('connect.name'),
        controller: _name,
        label: '名称（可选，方便在历史连接里认出它）',
        hint: isPhone ? '例如：家里电脑' : '例如：这台电脑、家里台式机',
        icon: Icons.label_outline_rounded,
        enabled: !_busy,
        maxLength: 40,
      );

  Widget _codeField({String? pairedHint}) => _Field(
        fieldKey: const ValueKey('connect.code'),
        controller: _code,
        focusNode: _codeFocus,
        label: '配对码',
        hint: pairedHint ?? '第一次连接时填写，5 分钟内有效',
        icon: Icons.pin_outlined,
        enabled: !_busy && !_finding,
        mono: true,
        keyboardType: TextInputType.number,
        onChanged: _mode == _Mode.relay && _pickedHost == null ? (_) => setState(() {}) : null,
        inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(6)],
        onSubmitted: (_) => _connectForm(),
      );

  Widget _directForm(BuildContext context) {
    final c = context.colors;
    final parsed = HostAddress.parse(_address.text);
    final url = _formUrl();
    final preview = _address.text.trim().isEmpty
        ? (isPhone ? '数据线连接填 127.0.0.1；在外面请用「经转发服务器」' : '主机就在这台电脑上时填 127.0.0.1')
        : url == null
            ? '地址或端口格式不对'
            : '将连接 $url';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _nameField(),
        const SizedBox(height: 12),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: _Field(
                fieldKey: const ValueKey('connect.address'),
                controller: _address,
                focusNode: _addressFocus,
                label: '主机地址',
                hint: '127.0.0.1 或 agents.example.com',
                icon: Icons.link_rounded,
                enabled: !_busy,
                mono: true,
                keyboardType: TextInputType.url,
                onChanged: (_) => setState(() {}),
              ),
            ),
            const SizedBox(width: 10),
            SizedBox(
              width: 104,
              child: _Field(
                fieldKey: const ValueKey('connect.port'),
                controller: _port,
                label: '端口',
                hint: '${parsed?.defaultPort ?? 18820}',
                enabled: !_busy,
                mono: true,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(5)],
                onChanged: (_) => setState(() {}),
              ),
            ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 6, 4, 0),
          child: FitText(
            preview,
            key: const ValueKey('connect.preview'),
            style: (url == null && _address.text.trim().isNotEmpty)
                ? TextStyle(fontSize: 11.5, color: c.danger)
                : monoStyle(context, size: 11.5).copyWith(color: c.textTertiary),
          ),
        ),
        const SizedBox(height: 12),
        _codeField(
          pairedHint: _editingUrl != null && _paired.contains(_editingUrl) ? '已配对，不用填；要重新配对时再填' : null,
        ),
      ],
    );
  }

  Widget _relayForm(BuildContext context) {
    final c = context.colors;
    final hosts = _relayHosts;
    final picked = _pickedHost;
    final editing = _editingUrl != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_savedRelay && !editing)
          Row(children: [
            Icon(Icons.verified_user_outlined, size: 16, color: c.success),
            const SizedBox(width: 8),
            Expanded(child: FitText('${_relayServer.text}:${_relayPort.text}', style: monoStyle(context, size: 13))),
            TextButton(
              onPressed: _busy || _finding ? null : () => setState(() => _savedRelay = false),
              child: const Text('修改服务器'),
            ),
          ])
        else ...[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: _Field(
                  fieldKey: const ValueKey('connect.relay.server'),
                  controller: _relayServer,
                  focusNode: _relayFocus,
                  label: '转发服务器地址',
                  hint: '服务器公网 IP',
                  icon: Icons.hub_outlined,
                  enabled: !_busy && !_finding && !editing,
                  mono: true,
                  keyboardType: TextInputType.url,
                  onChanged: (_) => _relayChanged(),
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: 104,
                child: _Field(
                  fieldKey: const ValueKey('connect.relay.port'),
                  controller: _relayPort,
                  label: '端口',
                  hint: '18900',
                  enabled: !_busy && !_finding && !editing,
                  mono: true,
                  keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(5)],
                  onChanged: (_) => _relayChanged(),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          _Field(
            fieldKey: const ValueKey('connect.relay.key'),
            controller: _relayKey,
            label: '转发密钥',
            hint: '服务器上 agents_relay.py info 显示的密钥',
            icon: Icons.key_rounded,
            enabled: !_busy && !_finding,
            mono: true,
            obscure: !_keyVisible,
            onChanged: (_) => _relayChanged(),
            onSubmitted: (_) => _connectForm(),
            suffix: IconButton(
              tooltip: _keyVisible ? '隐藏密钥' : '显示密钥',
              icon: Icon(_keyVisible ? Icons.visibility_off_outlined : Icons.visibility_outlined, size: 18),
              onPressed: () => setState(() => _keyVisible = !_keyVisible),
            ),
          ),
        ],
        if (picked == null && hosts == null) ...[
          const SizedBox(height: 12),
          _codeField(pairedHint: '填 6 位码自动连接，留空查找主机'),
        ],
        if (_relayPin.isNotEmpty && hosts != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 6, 4, 0),
            child: Row(children: [
              Icon(Icons.verified_user_outlined, size: 13, color: c.success),
              const SizedBox(width: 4),
              Expanded(
                child: FitText(
                  '证书已核对 ${_relayPin.substring(0, 23)}…',
                  style: monoStyle(context, size: 11).copyWith(color: c.textTertiary),
                ),
              ),
            ]),
          ),
        if (hosts != null && hosts.isNotEmpty) ...[
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: Text(
                  editing ? '主机' : '选择主机（${hosts.where((h) => h.online).length} 台在线）',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.textSecondary),
                ),
              ),
              if (!editing) ...[
                TextButton(
                  onPressed: _busy || _finding ? null : () => setState(() {
                    _pickedHost = null;
                    _relayHosts = null;
                    _code.clear();
                    _error = null;
                  }),
                  child: const Text('按码连接'),
                ),
                TextButton(
                  onPressed: _busy || _finding ? null : _findHosts,
                  child: const Text('刷新'),
                ),
              ],
            ],
          ),
          const SizedBox(height: 4),
          for (final host in hosts)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: _RelayHostTile(
                key: ValueKey('connect.relay.host.${host.id}'),
                host: host,
                picked: picked == host.id,
                paired: _pairedRelay.contains(host.id),
                enabled: !_busy && !_finding && host.online && !editing,
                onTap: () => _pickHost(host),
              ),
            ),
        ],
        if (picked != null) ...[
          const SizedBox(height: 10),
          _nameField(),
          const SizedBox(height: 12),
          _codeField(
            pairedHint: _pairedRelay.contains(picked) || (editing && _paired.contains(_editingUrl))
                ? '已配对，不用填；要重新配对时再填'
                : null,
          ),
        ],
      ],
    );
  }
}

class _Field extends StatelessWidget {
  const _Field({
    required this.controller,
    required this.label,
    required this.hint,
    this.icon,
    this.enabled = true,
    this.mono = false,
    this.obscure = false,
    this.onSubmitted,
    this.onChanged,
    this.focusNode,
    this.fieldKey,
    this.keyboardType,
    this.inputFormatters,
    this.maxLength,
    this.suffix,
  });

  final TextEditingController controller;
  final String label;
  final String hint;
  final IconData? icon;
  final bool enabled;
  final bool mono;
  final bool obscure;
  final ValueChanged<String>? onSubmitted;
  final ValueChanged<String>? onChanged;
  final FocusNode? focusNode;
  final Key? fieldKey;
  final TextInputType? keyboardType;
  final List<TextInputFormatter>? inputFormatters;
  final int? maxLength;
  final Widget? suffix;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final border = OutlineInputBorder(
      borderRadius: BorderRadius.circular(14),
      borderSide: BorderSide(color: c.paneBorder),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        FitText(
          label,
          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: c.textSecondary),
        ),
        const SizedBox(height: 6),
        TextField(
          key: fieldKey,
          controller: controller,
          focusNode: focusNode,
          enabled: enabled,
          obscureText: obscure,
          onSubmitted: onSubmitted,
          onChanged: onChanged,
          keyboardType: keyboardType,
          inputFormatters: [
            ...?inputFormatters,
            if (maxLength != null) LengthLimitingTextInputFormatter(maxLength),
          ],
          autocorrect: false,
          enableSuggestions: !mono && !obscure,
          style: mono ? monoStyle(context, size: 13.5) : TextStyle(fontSize: 14, color: c.text),
          decoration: InputDecoration(
            isDense: true,
            prefixIcon: icon == null ? null : Icon(icon, size: 18, color: c.textTertiary),
            suffixIcon: suffix,
            hintText: hint,
            hintStyle: TextStyle(fontSize: 13, color: c.textTertiary),
            filled: true,
            fillColor: c.isDark ? Colors.white.withValues(alpha: 0.035) : Colors.black.withValues(alpha: 0.03),
            contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 13),
            enabledBorder: border,
            disabledBorder: border,
            focusedBorder: border.copyWith(borderSide: BorderSide(color: c.accent, width: 1.4)),
          ),
        ),
      ],
    );
  }
}

/// 历史连接里的一条：点一下直接登录（已配对时），右侧菜单可重命名、编辑或删除。
class _SavedTile extends StatelessWidget {
  const _SavedTile({
    super.key,
    required this.connection,
    required this.paired,
    required this.connecting,
    required this.selected,
    required this.enabled,
    required this.onTap,
    required this.onAction,
  });

  final SavedConnection connection;
  final bool paired;
  final bool connecting;
  final bool selected;
  final bool enabled;
  final VoidCallback onTap;
  final ValueChanged<String> onAction;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final entry = connection;
    final details = [
      entry.address,
      if (entry.hostName.isNotEmpty) entry.hostName,
      if (entry.lastUsed != null) relativeLabel(entry.lastUsed!),
    ].join(' · ');
    return Pressable(
      onTap: enabled ? onTap : null,
      pressScale: 0.985,
      tooltip: paired ? '直接登录 ${entry.url}' : '需要配对码 · ${entry.url}',
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        padding: const EdgeInsets.fromLTRB(12, 10, 4, 10),
        decoration: BoxDecoration(
          color: hi || selected ? c.hover : (c.isDark ? Colors.white.withValues(alpha: 0.025) : Colors.white.withValues(alpha: 0.5)),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: selected ? c.accent.withValues(alpha: 0.7) : c.paneBorder),
        ),
        child: Row(
          children: [
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: c.card,
                borderRadius: BorderRadius.circular(11),
                border: Border.all(color: c.paneBorder),
              ),
              child: connecting
                  ? Padding(
                      padding: const EdgeInsets.all(9),
                      child: OrbitSpinner(),
                    )
                  : Icon(
                      entry.viaRelay
                          ? Icons.hub_outlined
                          : entry.isLocal
                              ? Icons.computer_rounded
                              : Icons.cloud_outlined,
                      size: 18,
                      color: c.text,
                    ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: FitText(
                          entry.title,
                          style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: c.text),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Tag(paired ? '已配对' : '需配对码', color: paired ? c.success : c.warning, filled: true),
                    ],
                  ),
                  const SizedBox(height: 2),
                  FitText(details, style: monoStyle(context, size: 11.5).copyWith(color: c.textTertiary)),
                ],
              ),
            ),
            PopupMenuButton<String>(
              tooltip: '更多',
              enabled: enabled,
              icon: Icon(Icons.more_vert_rounded, size: 18, color: c.textTertiary),
              onSelected: onAction,
              itemBuilder: (_) => [
                PopupMenuItem(value: 'connect', child: Text(paired ? '直接登录' : '填配对码连接')),
                const PopupMenuItem(value: 'rename', child: Text('重命名')),
                const PopupMenuItem(value: 'edit', child: Text('编辑或重新配对')),
                const PopupMenuItem(value: 'remove', child: Text('删除')),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 转发服务器上的一台主机：在线的可以选，已配对的点一下直接登录。
class _RelayHostTile extends StatelessWidget {
  const _RelayHostTile({
    super.key,
    required this.host,
    required this.picked,
    required this.paired,
    required this.enabled,
    required this.onTap,
  });

  final RelayHost host;
  final bool picked;
  final bool paired;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final status = host.online
        ? ['在线', if (host.version.isNotEmpty) 'AgentsHost ${host.version}'].join(' · ')
        : '离线${host.lastSeen != null ? ' · ${relativeLabel(host.lastSeen!)}在线' : ''}';
    return Pressable(
      onTap: enabled ? onTap : null,
      pressScale: 0.985,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        padding: const EdgeInsets.fromLTRB(12, 9, 12, 9),
        decoration: BoxDecoration(
          color: hi || picked ? c.hover : Colors.transparent,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: picked ? c.accent.withValues(alpha: 0.7) : c.paneBorder),
        ),
        child: Opacity(
          opacity: host.online ? 1 : 0.55,
          child: Row(
            children: [
              Icon(Icons.computer_rounded, size: 18, color: host.online ? c.text : c.textTertiary),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    FitText(host.name, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: c.text)),
                    FitText(
                      '${host.displayId} · $status',
                      style: TextStyle(fontSize: 11.5, color: host.online ? c.success : c.textTertiary),
                    ),
                  ],
                ),
              ),
              if (paired)
                Tag('已配对', color: c.success, filled: true)
              else if (picked)
                Icon(Icons.check_circle_rounded, size: 18, color: c.accent),
            ],
          ),
        ),
      ),
    );
  }
}

class _RenameDialog extends StatefulWidget {
  const _RenameDialog({required this.initial, required this.hint});
  final String initial;
  final String hint;

  @override
  State<_RenameDialog> createState() => _RenameDialogState();
}

class _RenameDialogState extends State<_RenameDialog> {
  late final _text = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('重命名连接'),
      content: TextField(
        controller: _text,
        autofocus: true,
        inputFormatters: [LengthLimitingTextInputFormatter(40)],
        decoration: InputDecoration(hintText: widget.hint, helperText: '留空则显示「${widget.hint}」'),
        onSubmitted: (v) => Navigator.of(context).pop(v),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('取消')),
        FilledButton(onPressed: () => Navigator.of(context).pop(_text.text), child: const Text('保存')),
      ],
    );
  }
}

class _PrimaryButton extends StatelessWidget {
  const _PrimaryButton({super.key, required this.label, required this.busy, required this.onTap});
  final String label;
  final bool busy;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Pressable(
      onTap: onTap,
      pressScale: 0.97,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.medium,
        height: 46,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(14),
          gradient: const LinearGradient(colors: [Color(0xFF9A8CFF), Color(0xFF6366F1), Color(0xFF2D9CFF)]),
          boxShadow: [
            BoxShadow(
              color: const Color(0xFF6366F1).withValues(alpha: hi ? 0.55 : 0.35),
              blurRadius: hi ? 26 : 16,
              offset: const Offset(0, 8),
            ),
          ],
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            AnimatedSwitcher(
              duration: Motion.medium,
              child: busy
                  ? const SizedBox(
                      key: ValueKey('busy'),
                      width: 16,
                      height: 16,
                      child: OrbitSpinner(color: Colors.white),
                    )
                  : const Icon(Icons.bolt_rounded, key: ValueKey('idle'), size: 18, color: Colors.white),
            ),
            const SizedBox(width: 8),
            Text(
              label,
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: Colors.white),
            ),
          ],
        ),
      ),
    );
  }
}

class _Steps extends StatelessWidget {
  const _Steps({required this.done, required this.current});
  final List<ConnectStep> done;
  final ConnectStep? current;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Column(
      children: [
        for (final s in ConnectStep.values)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 3),
            child: Row(
              children: [
                SizedBox(
                  width: 18,
                  height: 18,
                  child: AnimatedSwitcher(
                    duration: Motion.medium,
                    transitionBuilder: (child, a) => ScaleTransition(
                      scale: CurvedAnimation(parent: a, curve: Motion.spring),
                      child: child,
                    ),
                    child: done.contains(s)
                        ? Icon(Icons.check_circle_rounded, key: const ValueKey('done'), size: 18, color: c.success)
                        : current == s
                        ? Padding(
                            key: const ValueKey('run'),
                            padding: const EdgeInsets.all(2),
                            child: OrbitSpinner(),
                          )
                        : Icon(Icons.circle_outlined, key: const ValueKey('wait'), size: 16, color: c.textTertiary),
                  ),
                ),
                const SizedBox(width: 10),
                AnimatedDefaultTextStyle(
                  duration: Motion.medium,
                  style: TextStyle(
                    fontFamily: AppFonts.family,
                    fontFamilyFallback: AppFonts.fallback,
                    fontSize: 12.5,
                    color: done.contains(s) || current == s ? c.text : c.textTertiary,
                    fontWeight: current == s ? FontWeight.w500 : FontWeight.w400,
                  ),
                  child: Text(s.label),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

/// 主机 → 本地服务 → 这台设备，连线上有光点流动。
class _ArchitectureStrip extends StatefulWidget {
  const _ArchitectureStrip();

  @override
  State<_ArchitectureStrip> createState() => _ArchitectureStripState();
}

class _ArchitectureStripState extends State<_ArchitectureStrip> with DecorTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 1800));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (VisualPrefs.reduced(context)) {
      _c.stop();
    } else if (!_c.isAnimating) {
      _c.repeat();
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    Widget node(IconData icon, String title, String sub) => Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 44,
          height: 44,
          decoration: BoxDecoration(
            color: c.card,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: c.paneBorder),
          ),
          child: Icon(icon, size: 20, color: c.text),
        ),
        const SizedBox(height: 6),
        Text(
          title,
          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: c.text),
        ),
        Text(sub, style: TextStyle(fontSize: 10.5, color: c.textTertiary)),
      ],
    );
    Widget link(int i) => SizedBox(
      width: 64,
      height: 44,
      child: AnimatedBuilder(
        animation: _c,
        builder: (context, _) => CustomPaint(painter: _LinkPainter((_c.value + i * 0.5) % 1.0, c.divider)),
      ),
    );
    // 窄屏时整体等比缩小，三步说明永远完整显示。
    return FittedBox(
      fit: BoxFit.scaleDown,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (isPhone) ...[
            node(Icons.computer_rounded, '① 电脑运行主机', '运行 AgentsHost'),
            link(0),
            node(Icons.cable_rounded, '② 连到电脑', '数据线或 HTTPS'),
            link(1),
            node(Icons.pin_rounded, '③ 填配对码', '右键托盘图标'),
          ] else ...[
            node(Icons.download_rounded, '① 安装主机', '运行 AgentsHost'),
            link(0),
            node(Icons.pin_rounded, '② 获取配对码', '右键托盘图标'),
            link(1),
            node(Icons.forum_rounded, '③ 开始协作', '在这里连接'),
          ],
        ],
      ),
    );
  }
}

class _LinkPainter extends CustomPainter {
  _LinkPainter(this.t, this.track);
  final double t;
  final Color track;

  @override
  void paint(Canvas canvas, Size size) {
    final y = 22.0;
    final p = Paint()
      ..color = track
      ..strokeWidth = 1.5;
    for (var x = 6.0; x < size.width - 6; x += 7) {
      canvas.drawLine(Offset(x, y), Offset(x + 3, y), p);
    }
    for (var k = 0; k < 2; k++) {
      final tt = (t + k * 0.5) % 1.0;
      final x = 6 + (size.width - 12) * tt;
      final color = Color.lerp(brandGradient[0], brandGradient[1], tt)!;
      final fade = math.sin(tt * math.pi);
      canvas.drawCircle(
        Offset(x, y),
        5,
        Paint()
          ..color = color.withValues(alpha: 0.4 * fade)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4),
      );
      canvas.drawCircle(Offset(x, y), 2.2, Paint()..color = color.withValues(alpha: fade));
    }
  }

  @override
  bool shouldRepaint(_LinkPainter old) => old.t != t || old.track != track;
}
