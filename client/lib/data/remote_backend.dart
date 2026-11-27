import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'backend.dart';
import 'events.dart';
import 'models.dart';

/// 经中转服务器连接主机群服务的实现（接口占位，尚未与真实服务联调）。
///
/// * REST：`{base}/api/v1/...`，请求头 `Authorization: Bearer <deviceToken>`。
/// * 事件：`{base}/api/v1/stream?cursor=<seq>` WebSocket，断线后指数退避重连，带上最后的 seq 续传。
///
/// 端点与载荷见 docs/API.md。服务端未实现前，[connect] 会在健康检查一步失败并在连接页提示。
class RemoteBackend implements RoomBackend {
  RemoteBackend({required String baseUrl, this.pairingCode, required this.deviceName, this.token})
      : base = _normalize(baseUrl);

  final Uri base;
  final String? pairingCode;
  final String deviceName;

  /// 设备令牌。首次配对后由服务端签发；TODO: 用系统安全存储（DPAPI / Keychain / Keystore）保存。
  String? token;

  final HttpClient _http = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  final _events = StreamController<BackendEvent>.broadcast();
  WebSocket? _ws;
  int _cursor = 0;
  int _attempt = 0;
  bool _closed = false;
  Timer? _retry;

  static Uri _normalize(String raw) {
    var s = raw.trim();
    if (!s.contains('://')) s = 'https://$s';
    if (!s.endsWith('/')) s = '$s/';
    final uri = Uri.tryParse(s);
    if (uri == null || uri.host.isEmpty) throw const BackendException('服务地址格式不正确');
    return uri;
  }

  @override
  bool get isDemo => false;

  @override
  Stream<BackendEvent> get events => _events.stream;

  @override
  Future<HostInfo> connect({void Function(ConnectStep step)? onStep}) async {
    onStep?.call(ConnectStep.resolve);
    try {
      await InternetAddress.lookup(base.host).timeout(const Duration(seconds: 6));
    } on Object {
      throw BackendException('无法解析 ${base.host}');
    }

    onStep?.call(ConnectStep.handshake);
    final health = await _send('GET', 'api/v1/health');
    final host = HostInfo.fromJson(health);
    if (host.protocol != 1) throw BackendException('主机协议版本 ${host.protocol} 与客户端不兼容');

    onStep?.call(ConnectStep.pair);
    if (token == null) {
      if (pairingCode == null || pairingCode!.isEmpty) throw const BackendException('首次连接需要主机上显示的配对码');
      final paired = await _send('POST', 'api/v1/pair', {
        'code': pairingCode,
        'deviceName': deviceName,
        'platform': Platform.operatingSystem,
      });
      token = paired['deviceToken'] as String?;
      if (token == null) throw const BackendException('配对失败：服务端没有返回设备令牌');
    }

    onStep?.call(ConnectStep.sync);
    unawaited(_openStream());
    return host;
  }

  @override
  Future<void> close() async {
    _closed = true;
    _retry?.cancel();
    await _ws?.close(WebSocketStatus.normalClosure);
    _http.close(force: true);
    await _events.close();
  }

  @override
  Future<int> ping() async {
    final watch = Stopwatch()..start();
    await _send('GET', 'api/v1/health');
    return watch.elapsedMilliseconds;
  }

  @override
  Future<List<Member>> listMembers() async {
    final j = await _send('GET', 'api/v1/members');
    return _list(j['members']).map(Member.fromJson).toList();
  }

  @override
  Future<List<Project>> listProjects() async {
    final j = await _send('GET', 'api/v1/projects');
    return _list(j['projects']).map(Project.fromJson).toList();
  }

  @override
  Future<RoomSnapshot> loadRoom(String roomId) async =>
      RoomSnapshot.fromJson(await _send('GET', 'api/v1/rooms/${Uri.encodeComponent(roomId)}?limit=80'));

  @override
  Future<void> sendMessage(SendMessageRequest request) =>
      _send('POST', 'api/v1/rooms/${Uri.encodeComponent(request.roomId)}/messages', request.toJson());

  @override
  Future<void> relayControl(String roomId, RelayCommand command) =>
      _send('POST', 'api/v1/rooms/${Uri.encodeComponent(roomId)}/relay', {'command': command.name});

  @override
  Future<void> cancelTurn(String memberId) =>
      _send('POST', 'api/v1/members/${Uri.encodeComponent(memberId)}/cancel-turn');

  @override
  Future<void> resolveApproval(String approvalId, String optionId) =>
      _send('POST', 'api/v1/approvals/${Uri.encodeComponent(approvalId)}/resolve', {'optionId': optionId});

  @override
  Future<void> markRead(String roomId) =>
      _send('POST', 'api/v1/rooms/${Uri.encodeComponent(roomId)}/read', {'cursor': _cursor});

  // -------------------------------------------------------------------------

  static List<Json> _list(Object? v) =>
      v is List ? v.whereType<Map>().map((e) => e.cast<String, Object?>()).toList() : const [];

  Future<Json> _send(String method, String path, [Object? body]) async {
    final uri = base.resolve(path);
    try {
      final req = await _http.openUrl(method, uri);
      req.headers.set(HttpHeaders.acceptHeader, 'application/json');
      if (token != null) req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      if (body != null) {
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode(body));
      }
      final res = await req.close().timeout(const Duration(seconds: 15));
      final text = await res.transform(utf8.decoder).join();
      if (res.statusCode == 401) throw const BackendException('设备令牌失效，请重新配对', status: 401);
      if (res.statusCode >= 400) {
        throw BackendException('主机返回 ${res.statusCode}：${text.isEmpty ? method : text}', status: res.statusCode);
      }
      if (text.isEmpty) return const {};
      final decoded = jsonDecode(text);
      return decoded is Map ? decoded.cast<String, Object?>() : {'data': decoded};
    } on BackendException {
      rethrow;
    } on TimeoutException {
      throw BackendException('请求超时：$method ${uri.path}');
    } on SocketException catch (e) {
      throw BackendException('连不上 ${uri.host}：${e.osError?.message ?? e.message}');
    } on HandshakeException {
      throw BackendException('TLS 握手失败：请检查中转服务器证书');
    } on HttpException catch (e) {
      throw BackendException('HTTP 错误：${e.message}');
    } on FormatException {
      throw const BackendException('主机返回的不是 JSON');
    }
  }

  Future<void> _openStream() async {
    if (_closed) return;
    final wsUri = base.replace(
      scheme: base.scheme == 'https' ? 'wss' : 'ws',
      path: '${base.path}api/v1/stream',
      queryParameters: {'cursor': '$_cursor'},
    );
    try {
      final ws = await WebSocket.connect(wsUri.toString(), headers: {'Authorization': 'Bearer $token'});
      ws.pingInterval = const Duration(seconds: 20);
      _ws = ws;
      _attempt = 0;
      ws.listen(
        (data) {
          if (data is! String) return;
          final frame = jsonDecode(data);
          if (frame is! Map) return;
          final json = frame.cast<String, Object?>();
          _cursor = (json['seq'] as num?)?.toInt() ?? _cursor;
          final e = BackendEvent.fromJson(json);
          if (e != null && !_events.isClosed) _events.add(e);
        },
        onDone: _scheduleReconnect,
        onError: (Object _) => _scheduleReconnect(),
        cancelOnError: true,
      );
    } on Object {
      _scheduleReconnect();
    }
  }

  void _scheduleReconnect() {
    if (_closed) return;
    _attempt++;
    final ms = min(30000, 400 * pow(2, min(_attempt, 7)).toInt());
    _retry?.cancel();
    _retry = Timer(Duration(milliseconds: ms), _openStream);
  }
}
