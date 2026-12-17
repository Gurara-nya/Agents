import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:flutter/services.dart';

import '../core/diagnostics.dart';
import '../core/platform.dart';

import 'autocomplete_models.dart';
import 'backend.dart';
import 'device_tokens.dart';
import 'events.dart';
import 'local_cache.dart';
import 'models.dart';
import 'relay.dart';
import 'remote_transport.dart';
import 'updates.dart';

const _backgroundJsonBytes = 64 * 1024;

Json _asJson(Json value) => value;

T _parsePayload<T>(Uint8List bytes, T Function(Json) parse, [int? cursor]) {
  final decoded = const Utf8Decoder().fuse(const JsonDecoder()).convert(bytes);
  if (cursor != null && decoded is Map && decoded.containsKey('cursor')) decoded['cursor'] = cursor;
  return parse(decoded is Map ? decoded.cast<String, Object?>() : {'data': decoded});
}

/// 大的正文放到后台 isolate 里解析，界面线程不卡。
Future<T> _parseBytes<T>(Uint8List bytes, T Function(Json) parse, [int? cursor]) async =>
    !NativePlatform.isWeb && bytes.length >= _backgroundJsonBytes
    ? await Isolate.run(() => _parsePayload(bytes, parse, cursor), debugName: 'Agents HTTP JSON')
    : _parsePayload(bytes, parse, cursor);

/// 主机给 GET 正文的内容摘要；带着它再问，没变时主机回 304、不重传正文（主机 1.11 起）。
const _contentHashHeader = 'x-content-hash';
const _ifContentHashHeader = 'X-If-Content-Hash';

/// 全局事件游标不计入摘要，单独放在这个头里。
const _cursorHeader = 'x-cursor';

typedef _SocketFrame = ({int? seq, bool resync, BackendEvent? event, String? error});

_SocketFrame? _decodeFrame(String text) {
  try {
    final raw = jsonDecode(text);
    if (raw is! Map) return null;
    final frame = raw.cast<String, Object?>();
    final resync = frame['type'] == 'resync';
    return (seq: (frame['seq'] as num?)?.toInt(), resync: resync, event: resync ? null : BackendEvent.fromJson(frame), error: null);
  } on Object catch (e) {
    return (seq: null, resync: true, event: null, error: e.runtimeType.toString());
  }
}

FutureOr<_SocketFrame?> _readFrame(dynamic data) {
  if (data is! String) return null;
  if (NativePlatform.isWeb || data.length < _backgroundJsonBytes) return _decodeFrame(data);
  return Isolate.run(() => _decodeFrame(data), debugName: 'Agents WebSocket JSON');
}

/// 本机或已配置中转的主机连接。
///
/// * REST：`{base}/api/v1/...`，请求头 `Authorization: Bearer <deviceToken>`。
/// * 事件：`{base}/api/v1/stream?cursor=<seq>` WebSocket，断线后指数退避重连，带上最后的 seq 续传。
///
/// 端点与载荷见 docs/API.md。本机与经中转的客户端使用相同的会话层。
class RemoteBackend implements RoomBackend {
  RemoteBackend({
    required String baseUrl,
    this.pairingCode,
    required this.deviceName,
    this.token,
    this.label,
    String? relayKey,
    this.relayPin,
  }) : _base = _normalize(baseUrl), _relayKey = relayKey;

  Uri _base;
  Uri get base => _base;
  final String? pairingCode;
  final String deviceName;

  /// 这条连接在历史连接里的名字；null 表示沿用已有的名字。
  final String? label;

  /// 经转发服务器连接时：转发密钥和服务器证书指纹（只认这张证书）。
  String? _relayKey;
  String? get relayKey => _relayKey;
  final String? relayPin;
  bool get viaRelay => !NativePlatform.isWeb && relayKey != null;

  /// Windows Credential Manager 按主机保存的设备配对凭据。
  String? token;

  /// 当 0.8 宿主支持 `messageEvents.live` 时，WebSocket 优先使用 live 实时增量模式。
  bool useLiveMessageEvents = false;
  bool _partialHandoff = false;
  bool _snapshotTimeline = false;

  late final RemoteTransport _transport = RemoteTransport(relayPin);

  /// 打开过的圆桌、过程和文件预览的本机缓存（按主机分开）。
  late final LocalCache? _cache = LocalCache.forHost(_identity);

  Map<String, String> get _authHeaders => {
    if (!NativePlatform.isWeb && token != null) 'Authorization': 'Bearer $token',
    if (!NativePlatform.isWeb && relayKey != null) relayKeyHeader: relayKey!,
  };

  final _events = StreamController<BackendEvent>.broadcast();
  RemoteSocket? _ws;
  int _cursor = 0;
  int _attempt = 0;
  bool _closed = false;
  bool _rebasing = false;
  Timer? _retry;
  Json? _bootstrap;
  List<ApprovalRequest> initialApprovals=const [];
  static const platform = MethodChannel('agents/window');
  String get _identity => base.toString();
  static Future<bool> hasSavedDevice(String baseUrl) => DeviceTokens.has(_normalize(baseUrl).toString());

  /// 规范化主机地址（与设备令牌、历史连接使用同一个键）；格式不对时抛出 [BackendException]。
  static Uri normalize(String baseUrl) => _normalize(baseUrl);
  void startEvents() {
    if (_ws == null && !(_retry?.isActive ?? false)) unawaited(_openStream());
  }
  Future<Json> request(String method, String path, [Object? body]) => _send(method, 'api/v1/$path', body);
  Future<String> exportMinutes(String room) async => (await request('GET','rooms/$room/minutes/export'))['text'] as String;
  Future<Json> bootstrap() => _cachedGet('api/v1/bootstrap', _asJson);

  /// 离线查看：连不上主机，读写都只用本机缓存（写操作直接报“现在连不上主机”，不等网络超时）。
  bool offline = false;

  /// 用本机缓存的群列表进入离线查看；没有缓存时返回 null。
  Future<HostInfo?> connectOffline() async {
    final boot = await _peek('api/v1/bootstrap', _asJson);
    if (boot == null || boot['cursor'] is! num) return null;
    offline = true;
    _adoptBootstrap(boot);
    _bootCapabilities ??= await _peek('api/v1/capabilities', HostCapabilities.fromJson);
    final hostJson = boot['host'];
    return hostJson is Map ? HostInfo.fromJson(hostJson.cast<String, Object?>()) : HostInfo(name: label ?? base.host, version: '');
  }

  /// 离线查看时试着重新连上主机；成功时返回最新的群列表（调用方据此刷新界面），连不上时抛出。
  Future<Json> goOnline() async {
    if (token == null) {
      try {
        token = await DeviceTokens.load(_identity);
      } on Object catch (e) {
        DiagLog.record('device.tokens.load', e);
      }
    }
    if (token == null) throw const BackendException('这台设备还没有和主机配对', status: 401);
    final wasOffline = offline;
    offline = false;
    try {
      final reply = await _exchange('GET', 'api/v1/bootstrap', null, null, timeout: const Duration(seconds: 15));
      final boot = await _store('api/v1/bootstrap', reply, _asJson);
      _adoptBootstrap(boot);
      startEvents();
      return boot;
    } on Object {
      offline = wasOffline;
      rethrow;
    }
  }
  Future<Uri> mediaViewUrl(String viewLink) async {
    if (viaRelay) {
      throw const BackendException('经转发服务器连接时，外部播放器打不开这个文件：请先下载到本机再打开');
    }
    final link = Uri.tryParse(viewLink);
    if (link == null || link.hasAuthority || link.hasScheme || !RegExp(
      r'^/api/v1/(projects/[^/]+/files|rooms/[^/]+/(?:attachments|artifacts)/[^/]+)/view-link$',
    ).hasMatch(link.path)) {
      throw const BackendException('主机没有提供此文件的播放入口');
    }
    final result = await _send('POST', link.toString().substring(1));
    final ticket = result['url'];
    if (ticket is! String || !RegExp(r'^/api/v1/views/[A-Za-z0-9_-]+$').hasMatch(ticket)) {
      throw const BackendException('主机返回的播放地址无效');
    }
    return base.resolve(ticket.substring(1));
  }
  Future<void> roomCancel(String room, String member,String? turnKey) async { await request('POST','rooms/$room/members/$member/cancel-turn',{'turnKey':turnKey}); }
  Future<GitState> lockWriter(String project,String room,String? member) async =>
      GitState.fromJson(await request('POST','projects/$project/git/lock',{'roomId':room,'memberId':member}));


  static Uri _normalize(String raw) {
    var s = raw.trim();
    if (!s.contains('://')) s = 'https://$s';
    if (!s.endsWith('/')) s = '$s/';
    final uri = Uri.tryParse(s);
    if (uri == null || uri.host.isEmpty) throw const BackendException('服务地址格式不正确');
    if (!['http','https'].contains(uri.scheme) || uri.userInfo.isNotEmpty ||
        (uri.scheme == 'http' && !['127.0.0.1','localhost','::1'].contains(uri.host))) {
      throw BackendException(isIOS
          ? 'iPhone 请使用 HTTPS 地址，或选择经转发服务器连接'
          : isPhone
          ? '手机上请填 https:// 开头的地址；用数据线连接电脑时保持 http://127.0.0.1:18820'
          : '请使用本机回环地址或 HTTPS 主机');
    }
    return uri;
  }

  @override
  bool get isDemo => false;

  @override
  Stream<BackendEvent> get events => _events.stream;

  @override
  Future<HostInfo> connect({void Function(ConnectStep step)? onStep}) async {
    if (NativePlatform.isWeb) return _connectBrowser(onStep);
    onStep?.call(ConnectStep.resolve);
    try {
      await InternetAddress.lookup(base.host).timeout(const Duration(seconds: 6));
    } on Object {
      throw BackendException('无法解析 ${base.host}');
    }

    final pairing = pairingCode?.isNotEmpty == true;
    if (token == null && !pairing) {
      try {
        token = await DeviceTokens.load(_identity);
      } on Object catch (e) {
        DiagLog.record('device.tokens.load', e);
      }
    }
    if (token != null && !pairing) {
      // 已配对：一次请求拿到主机信息、能力和群列表（主机 1.11 起），经转发时省掉两趟跨洋往返。
      onStep?.call(ConnectStep.handshake);
      final boot = await bootstrap();
      final hostJson = boot['host'];
      final host = HostInfo.fromJson(hostJson is Map ? hostJson.cast<String, Object?>() : await _send('GET', 'api/v1/health'));
      if (host.protocol != 1) throw BackendException('主机协议版本 ${host.protocol} 与客户端不兼容');
      onStep?.call(ConnectStep.pair);
      onStep?.call(ConnectStep.sync);
      _adoptBootstrap(boot);
      return host;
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
        'platform': NativePlatform.operatingSystem,
      });
      token = paired['deviceToken'] as String?;
      if (token == null) throw const BackendException('配对失败：服务端没有返回设备令牌');
    }

    onStep?.call(ConnectStep.sync);
    _adoptBootstrap(await bootstrap());
    if (pairing) {
      await DeviceTokens.save(_identity, token!);
    }
    return host;
  }

  Future<HostInfo> _connectBrowser(void Function(ConnectStep step)? onStep) async {
    onStep?.call(ConnectStep.handshake);
    if (pairingCode?.isNotEmpty == true) {
      onStep?.call(ConnectStep.pair);
      final key = _relayKey;
      _relayKey = null;
      final receipt = await _send('POST', 'api/v1/pair', {
        'code': pairingCode,
        'deviceName': deviceName,
        'platform': 'web',
        'relayKey': key,
      });
      // Keep REST, file tickets and WebSockets on this tab's paired host.
      final id = receipt['hostId'];
      if (id is String && RegExp(r'^[a-z0-9]{6,32}$').hasMatch(id)) {
        _base = base.resolve('/agent-host/h/$id/');
      }
    }
    final boot = await bootstrap();
    final host = HostInfo.fromJson((boot['host'] as Map).cast<String, Object?>());
    if (host.protocol != 1) throw BackendException('主机协议版本 ${host.protocol} 与客户端不兼容');
    // 浏览器会自动携带网关签发的 HttpOnly 凭据。
    token = 'browser';
    onStep?.call(ConnectStep.sync);
    _adoptBootstrap(boot);
    return host;
  }

  void _adoptBootstrap(Json boot) {
    _bootstrap = boot;
    _cursor = (boot['cursor'] as num).toInt();
    initialApprovals = _list(boot['approvals']).map(ApprovalRequest.fromJson).toList();
    final caps = boot['capabilities'];
    _bootCapabilities = caps is Map ? HostCapabilities.fromJson(caps.cast<String, Object?>()) : null;
    final updates = boot['updates'];
    updateHint = updates is Map && updates['server'] is String && updates['fingerprint'] is String
        ? UpdateSource(
            server: updates['server'] as String,
            port: (updates['port'] as num?)?.toInt() ?? 18900,
            fingerprint: updates['fingerprint'] as String,
          )
        : null;
  }

  /// 这台主机连着的转发服务器：客户端去那里检查更新（主机 1.12 起）。
  UpdateSource? updateHint;

  /// 连接时随群列表一起拿到的能力声明（主机 1.11 起）；第一次 [capabilities] 直接用它。
  HostCapabilities? _bootCapabilities;

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _retry?.cancel();
    _transport.close();
    await _ws?.close();
    await _events.close();
  }

  @override
  Future<HostCapabilities> capabilities() async {
    try {
      final known = _bootCapabilities;
      _bootCapabilities = null;
      final caps = known ?? await _cachedGet<HostCapabilities>('api/v1/capabilities', HostCapabilities.fromJson);
      _partialHandoff = caps.has('members.partialHandoff');
      _snapshotTimeline = caps.has('snapshot.timeline');
      return caps;
    } on BackendException {
      return const HostCapabilities();
    }
  }

  @override
  Future<int> ping() async {
    final watch = Stopwatch()..start();
    // 心跳要快：网络断了 10 秒内就能发现，不必等 90 秒的读取超时。
    await _exchange('GET', 'api/v1/device', null, null, timeout: const Duration(seconds: 10));
    return watch.elapsedMilliseconds;
  }

  @override
  Future<List<Member>> listMembers() async {
    final j = _bootstrap ?? await _send('GET', 'api/v1/members');
    return _list(j['members']).map(Member.fromJson).toList();
  }

  @override
  Future<List<Project>> listProjects() async {
    final j = _bootstrap ?? await _send('GET', 'api/v1/projects');
    _bootstrap=null;
    return _list(j['projects']).map(Project.fromJson).toList();
  }

  String _roomPath(String roomId, bool bounded) {
    final q = bounded ? 'limit=80&shape=v2' : 'limit=80';
    final timeline = bounded && _snapshotTimeline ? '&include=timeline' : '';
    return 'api/v1/rooms/${_e(roomId)}?$q$timeline';
  }

  // Pagination keys are unbounded. Rotate this room's cache namespace after
  // removal so even a late response cannot restore an older snapshot.
  final _historyEpochs = <String, Future<String>>{};
  String _epochKey(String roomId) => 'history-epoch/${_e(roomId)}';

  Future<String> _historyKey(String path) async {
    if (_cache == null || !path.startsWith('api/v1/rooms/')) return path;
    final tail = path.substring('api/v1/rooms/'.length).split('?').first.split('/');
    if (tail.length > 1 && !const {'messages', 'rounds'}.contains(tail[1])) return path;
    final id = Uri.decodeComponent(tail.first);
    final epoch = await _historyEpochs.putIfAbsent(id, () async {
      final entry = await _cache.read(_epochKey(id));
      return entry == null ? '' : utf8.decode(entry.body, allowMalformed: true);
    });
    return epoch.isEmpty ? path : '$epoch:$path';
  }

  Future<void> _invalidateHistory(String roomId) async {
    final epoch = DateTime.now().microsecondsSinceEpoch.toString();
    _historyEpochs[roomId] = Future.value(epoch);
    await _cache?.write(_epochKey(roomId), utf8.encode(epoch));
  }

  @override
  Future<RoomSnapshot> loadRoom(String roomId, {bool bounded = false}) =>
      _cachedGet(_roomPath(roomId, bounded), RoomSnapshot.fromJson);

  @override
  Future<RoomSnapshot?> cachedRoom(String roomId, {bool bounded = false}) =>
      _peek(_roomPath(roomId, bounded), RoomSnapshot.fromJson);

  @override
  Future<void> forgetDevice() async {
    try {
      await _send('DELETE', 'api/v1/device');
    } on Object {
      // 即使主机已断开，也要清理本地设备令牌。
    } finally {
      token = null;
      if (!NativePlatform.isWeb) {
        try {
          await DeviceTokens.forget(_identity);
        } on Object {
          // 忽略凭据清理异常。
        }
      }
      await LocalCache.forgetHost(_identity);
    }
  }

  @override
  Future<Message> getMessage(String roomId, String messageId) async =>
      Message.fromJson(await _send('GET', 'api/v1/rooms/${_e(roomId)}/messages/${_e(messageId)}'));

  @override
  Future<MessagesPage> listMessages(
    String roomId, {
    List<String>? authorIds,
    String? kind,
    String? roundId,
    String? before,
    String? after,
    String? around,
    int limit = 80,
    bool includeRoots = false,
  }) async {
    final q = Uri(queryParameters: {
      'limit': '$limit',
      if (authorIds != null && authorIds.isNotEmpty) 'authorId': authorIds.join(','),
      'kind': ?kind,
      'roundId': ?roundId,
      'before': ?before,
      'after': ?after,
      'around': ?around,
      if (includeRoots) 'includeRoots': 'true',
    }).query;
    return _cachedGet('api/v1/rooms/${_e(roomId)}/messages?$q', MessagesPage.fromJson);
  }

  @override
  Future<MessagesPage?> cachedMessages(String roomId, {String? before, int limit = 80}) {
    final q = Uri(queryParameters: {'limit': '$limit', 'before': ?before}).query;
    return _peek('api/v1/rooms/${_e(roomId)}/messages?$q', MessagesPage.fromJson);
  }

  @override
  Future<RoundsPage> listRounds(String roomId, {String? before, int limit = 30}) async {
    final q = Uri(queryParameters: {'limit': '$limit', 'before': ?before}).query;
    return _cachedGet('api/v1/rooms/${_e(roomId)}/rounds?$q', RoundsPage.fromJson);
  }

  @override
  Future<RoomViewPrefs> getRoomView(String roomId) async =>
      RoomViewPrefs.fromJson(await _send('GET', 'api/v1/rooms/${_e(roomId)}/view'));

  @override
  Future<RoomViewPrefs> patchRoomView(String roomId, Json patch) async =>
      RoomViewPrefs.fromJson(await _send('PATCH', 'api/v1/rooms/${_e(roomId)}/view', patch));

  @override
  Future<SearchResult> searchRoom(
    String roomId,
    String query, {
    List<String> scopes = const ['messages', 'process'],
    List<String>? authorIds,
    int limit = 20,
  }) async {
    final q = Uri(queryParameters: {
      'q': query,
      'scope': scopes.join(','),
      'limit': '$limit',
      if (authorIds != null && authorIds.isNotEmpty) 'authorId': authorIds.join(','),
    }).query;
    return SearchResult.fromJson(await _send('GET', 'api/v1/rooms/${_e(roomId)}/search?$q'));
  }

  @override
  Future<AttachmentMeta> uploadAttachment(String roomId, String filename, Uint8List bytes) async {
    final q = Uri(queryParameters: {'name': filename}).query;
    final uri = base.resolve('api/v1/rooms/${_e(roomId)}/attachments?$q');
    try {
      final reply = await _requestBytes(
        'POST', uri, {'Content-Type': 'application/octet-stream'}, bytes, const Duration(seconds: 90),
      );
      final decoded = jsonDecode(utf8.decode(reply.bytes)) as Map;
      return AttachmentMeta.fromJson(decoded.cast<String, Object?>());
    } on BackendException {
      rethrow;
    } on Object catch (e) {
      throw BackendException('上传附件失败：$e');
    }
  }

  @override
  Future<AttachmentMeta> getAttachment(String roomId, String attachmentId) async =>
      AttachmentMeta.fromJson(await _send('GET', 'api/v1/rooms/${_e(roomId)}/attachments/${_e(attachmentId)}'));

  @override
  Future<void> deleteAttachment(String roomId, String attachmentId) =>
      _send('DELETE', 'api/v1/rooms/${_e(roomId)}/attachments/${_e(attachmentId)}');

  @override
  Future<FilePreviewData> previewAttachment(
    String roomId,
    String attachmentId, {
    int page = 0,
    int offset = 0,
    int limit = 40,
    int? line,
  }) async {
    return _preview(FilePreviewRequest.attachment(roomId, attachmentId, page: page, offset: offset, limit: limit, line: line));
  }

  @override
  Future<Uint8List> renderAttachment(String roomId, String attachmentId, {int page = 0, int edge = 1024}) async {
    final q = Uri(queryParameters: {'page': '$page', 'edge': '$edge'}).query;
    // 附件内容不会变（attachments.immutable）：渲染图按地址缓存，不用再核对。
    return _cachedBytes('api/v1/rooms/${_e(roomId)}/attachments/${_e(attachmentId)}/render?$q', version: 'immutable');
  }

  @override
  Future<(Uint8List bytes, String filename)> downloadAttachment(String roomId, String attachmentId) async {
    final (bytes, name) = await _sendBytes(
      'GET',
      'api/v1/rooms/${_e(roomId)}/attachments/${_e(attachmentId)}/content?disposition=attachment',
    );
    return (bytes, name ?? '$attachmentId.bin');
  }

  @override
  Future<Project> openProject(String path, {String? name}) async => Project.fromJson(
        await _send('POST', 'api/v1/projects', {
          'path': path,
          if (name != null && name.trim().isNotEmpty) 'name': name.trim(),
        }),
      );

  @override
  Future<({Project project, bool initialized})> initProject({
    String? name,
    String? path,
    String initialBranch = 'main',
    bool allowNonEmpty = false,
  }) async {
    final j = await _send('POST', 'api/v1/projects/init', {
      if (name != null && name.trim().isNotEmpty) 'name': name.trim(),
      if (path != null && path.trim().isNotEmpty) 'path': path.trim(),
      'initialBranch': initialBranch.trim().isEmpty ? 'main' : initialBranch.trim(),
      'allowNonEmpty': allowNonEmpty,
    });
    final projectMap = (j['project'] as Map? ?? j).cast<String, Object?>();
    return (
      project: Project.fromJson(projectMap),
      initialized: j['initialized'] as bool? ?? true,
    );
  }

  @override
  Future<Room> createRoom(String projectId, {required String name, required List<String> memberIds, String goal = ''}) async =>
      Room.fromJson(await _send('POST', 'api/v1/projects/${Uri.encodeComponent(projectId)}/rooms', {
        'name': name,
        'memberIds': memberIds,
        'goal': goal,
      }));

  @override
  Future<BoardSnapshot> upsertBoardItem(
    String roomId, {
    String? id,
    required String title,
    required BoardItemStatus status,
    String? ownerId,
    String summary = '',
    int? expectedVersion,
    List<String>? dependsOn,
    List<String>? paths,
    AcceptanceSpec? acceptance,
  }) async {
    final accWire = acceptance?.toWire();
    final j = await _send('POST', 'api/v1/rooms/${Uri.encodeComponent(roomId)}/board/items', {
      'id': ?id,
      'title': title,
      'status': status.name,
      'ownerId': ?ownerId,
      'summary': summary,
      'updatedBy': userId,
      'expectedVersion': ?expectedVersion,
      'dependsOn': ?dependsOn,
      'paths': ?paths,
      'acceptance': ?accWire,
    });
    return BoardSnapshot.fromJson((j['board'] as Map? ?? j).cast<String, Object?>());
  }

  @override
  Future<BoardSnapshot> setBoardFocus(
    String roomId, {
    String? goal,
    String? focusItemId,
    int? expectedVersion,
  }) async {
    final path = expectedVersion != null
        ? 'api/v1/rooms/${Uri.encodeComponent(roomId)}/board/focus'
        : 'api/v1/rooms/${Uri.encodeComponent(roomId)}/board';
    return BoardSnapshot.fromJson(await _send('PATCH', path, {
      'goal': ?goal,
      'focusItemId': focusItemId,
      if (expectedVersion != null) 'expectedVersion': expectedVersion else 'actorId': userId,
    }));
  }

  @override
  Future<MinutesPage> listMinutes(String roomId, {String? before, int limit = 50}) async {
    final q = Uri(queryParameters: {'limit': '$limit', 'before': ?before}).query;
    return MinutesPage.fromJson(await _send('GET', 'api/v1/rooms/${_e(roomId)}/minutes?$q'));
  }

  @override
  Future<ArtifactsPage> listArtifacts(String roomId, {int offset = 0, int limit = 50}) async {
    final q = Uri(queryParameters: {'offset': '$offset', 'limit': '$limit'}).query;
    return ArtifactsPage.fromJson(await _send('GET', 'api/v1/rooms/${_e(roomId)}/artifacts?$q'));
  }

  @override
  Future<Artifact> getArtifact(String roomId, String artifactId) async =>
      Artifact.fromJson(await _send('GET', 'api/v1/rooms/${_e(roomId)}/artifacts/${_e(artifactId)}'));

  @override
  Future<ApprovalsPage> listApprovals(String roomId, {String? state, String? before, int limit = 40}) async {
    final q = Uri(queryParameters: {'limit': '$limit', 'state': ?state, 'before': ?before}).query;
    return ApprovalsPage.fromJson(await _send('GET', 'api/v1/rooms/${_e(roomId)}/approvals?$q'));
  }

  @override
  Future<ApprovalRequest> getApproval(String roomId, String approvalId) async =>
      ApprovalRequest.fromJson(await _send('GET', 'api/v1/rooms/${_e(roomId)}/approvals/${_e(approvalId)}'));

  @override
  Future<MinuteEntry> appendUserMinute(
    String roomId, {
    required String title,
    required List<String> bullets,
    MinuteKind kind = MinuteKind.decision,
    bool triggerScribe = true,
  }) async {
    final j = await _send('POST', 'api/v1/rooms/${Uri.encodeComponent(roomId)}/minutes', {
      'track': MinuteTrack.user.name,
      'kind': kind.name,
      'title': title,
      'bullets': bullets,
      'triggerScribe': triggerScribe,
    });
    return MinuteEntry.fromJson((j['entry'] as Map? ?? j).cast<String, Object?>());
  }

  @override
  Future<GitState> setGitWriteLock(String projectId, String? memberId) async =>
      GitState.fromJson(await _send('POST', 'api/v1/projects/${Uri.encodeComponent(projectId)}/git/lock', {
        'memberId': memberId,
      }));

  @override
  Future<SendReceipt> sendMessage(SendMessageRequest request) async {
    final path = 'api/v1/rooms/${_e(request.roomId)}/messages';
    final body = request.toJson();
    Json response;
    try {
      response = await _send('POST', path, body);
    } on BackendException catch (e) {
      if (e.status != null) rethrow;
      response = await _send('POST', path, body);
    }
    final id = response['id'];
    if (id is! String || id != request.clientMessageId) {
      throw const BackendException('主机未确认这条消息的编号');
    }
    final message = response['message'];
    final run = response['run'];
    return SendReceipt(
      id: id,
      message: message is Map && message['id'] == id && message['roomId'] == request.roomId
          ? _receiptPart(message, Message.fromJson)
          : null,
      run: run is Map && run['id'] is String && run['roomId'] == request.roomId
          ? _receiptPart(run, RunSummary.fromJson)
          : null,
    );
  }

  // A valid id confirms acceptance even if an optional preview uses an unfamiliar shape.
  static T? _receiptPart<T>(Map data, T Function(Json) decode) {
    try {
      return decode(data.cast<String, Object?>());
    } on TypeError catch (e) {
      DiagLog.record('send.receipt', e);
    } on FormatException catch (e) {
      DiagLog.record('send.receipt', e);
    }
    return null;
  }

  String _process(String roomId, String turnKey) =>
      'api/v1/rooms/${Uri.encodeComponent(roomId)}/turns/${Uri.encodeComponent(turnKey)}/process';

  @override
  Future<ProcessPanel> processPanel(String roomId, String turnKey) => _cachedGet(_process(roomId, turnKey), ProcessPanel.fromJson);

  @override
  Future<ProcessPanel?> cachedProcessPanel(String roomId, String turnKey) =>
      _peek(_process(roomId, turnKey), ProcessPanel.fromJson);

  String _stepsPath(String roomId, String turnKey, String? group, int offset, int limit, String? fileFormat) {
    final q = Uri(queryParameters: {
      'offset': '$offset',
      'limit': '$limit',
      'group': ?group,
      'fileFormat': ?fileFormat,
    }).query;
    return '${_process(roomId, turnKey)}/steps?$q';
  }

  String _detailPath(String roomId, String turnKey, String stepId, int offset, int limit, int? generation, int? tail) {
    final q = Uri(queryParameters: {
      if (tail != null) 'tail': '$tail' else ...{'offset': '$offset', 'limit': '$limit'},
      if (generation != null) 'generation': '$generation',
    }).query;
    return '${_process(roomId, turnKey)}/steps/${Uri.encodeComponent(stepId)}?$q';
  }

  @override
  Future<ProcessStepPage?> cachedProcessSteps(String roomId, String turnKey, {int offset = 0, int limit = 200, String? fileFormat}) =>
      _peek(_stepsPath(roomId, turnKey, null, offset, limit, fileFormat), ProcessStepPage.fromJson);

  @override
  Future<ProcessDetail?> cachedProcessDetail(
    String roomId,
    String turnKey,
    String stepId, {
    int offset = 0,
    int limit = 4096,
    int? generation,
  }) =>
      _peek(_detailPath(roomId, turnKey, stepId, offset, limit, generation, null), ProcessDetail.fromJson);

  @override
  Future<ProcessStepPage> processSteps(
    String roomId,
    String turnKey, {
    String? group,
    int offset = 0,
    int limit = 200,
    String? fileFormat,
  }) async {
    return _cachedGet(_stepsPath(roomId, turnKey, group, offset, limit, fileFormat), ProcessStepPage.fromJson);
  }

  @override
  Future<ProcessDetail> processDetail(
    String roomId,
    String turnKey,
    String stepId, {
    int offset = 0,
    int limit = 4096,
    int? generation,
    int? tail,
  }) async {
    return _cachedGet(_detailPath(roomId, turnKey, stepId, offset, limit, generation, tail), ProcessDetail.fromJson);
  }

  @override
  Future<TurnFilesPage> processFiles(String roomId, String turnKey, {int offset = 0, int limit = 50}) async {
    final q = Uri(queryParameters: {'offset': '$offset', 'limit': '$limit'}).query;
    return _cachedGet('${_process(roomId, turnKey)}/files?$q', TurnFilesPage.fromJson);
  }

  @override
  Future<TurnFilePatchPage> processFilePatch(
    String roomId,
    String turnKey,
    String fileId, {
    int offset = 0,
    int limit = 4096,
    int? version,
  }) async {
    final q = Uri(queryParameters: {
      'offset': '$offset',
      'limit': '$limit',
      if (version != null) 'version': '$version',
    }).query;
    return _cachedGet('${_process(roomId, turnKey)}/files/${Uri.encodeComponent(fileId)}?$q', TurnFilePatchPage.fromJson);
  }

  @override
  Future<RoundFlowGraph> roundFlow(String roomId, String roundId, {int limit = 100, String? after}) async {
    final q = Uri(queryParameters: {'limit': '$limit', 'after': ?after}).query;
    return _cachedGet(
      'api/v1/rooms/${Uri.encodeComponent(roomId)}/rounds/${Uri.encodeComponent(roundId)}/flow?$q',
      RoundFlowGraph.fromJson,
    );
  }

  @override
  Future<ProcessView> setProcessView(String roomId, String turnKey, Json patch) async {
    final view = ProcessView.fromJson(await _send('PATCH', '${_process(roomId, turnKey)}/view', patch));
    // 本机缓存的过程概要里还是旧的折叠偏好：删掉，下次从主机读。
    await _cache?.remove(_process(roomId, turnKey));
    return view;
  }

  @override
  Future<void> relayControl(String roomId, RelayCommand command) =>
      _send('POST', 'api/v1/rooms/${Uri.encodeComponent(roomId)}/relay', {'command': command.name});

  @override
  Future<void> stopRoom(String roomId) async {
    await _send('POST', 'api/v1/rooms/${_e(roomId)}/stop-all', const {});
  }

  @override
  Future<MessageRemoval> removeMessage(String roomId, String messageId, {required bool recall}) async {
    final path = 'api/v1/rooms/${_e(roomId)}/messages/${_e(messageId)}';
    final receipt = MessageRemoval.fromJson(
      recall ? await _send('POST', '$path/recall', const {}) : await _send('DELETE', path),
    );
    if (receipt.removedIds.isNotEmpty) await _invalidateHistory(roomId);
    return receipt;
  }

  @override
  Future<int?> roomTokens(String roomId) async {
    final data = await _send('GET', 'api/v1/rooms/${_e(roomId)}/token-usage');
    if ((data['measuredTurns'] as num?)?.toInt() == 0) return null;
    return (data['totalTokens'] as num?)?.toInt();
  }

  bool get isLoopback => const {'127.0.0.1', 'localhost', '::1'}.contains(base.host.toLowerCase());

  @override
  Future<void> cancelTurn(String memberId, {String? roomId, String? turnKey}) {
    if (roomId != null) return roomCancel(roomId, memberId, turnKey);
    return _send('POST', 'api/v1/members/${Uri.encodeComponent(memberId)}/cancel-turn', {
      'turnKey': ?turnKey,
    });
  }

  @override
  Future<FilePreviewData> previewProjectFile(
    String projectId,
    String path, {
    int page = 0,
    int offset = 0,
    int limit = 40,
    int? line,
  }) async {
    return _preview(FilePreviewRequest.projectFile(projectId, path, page: page, offset: offset, limit: limit, line: line));
  }

  @override
  Future<FilePreviewData> previewArtifact(
    String roomId,
    String artifactId, {
    int page = 0,
    int offset = 0,
    int limit = 40,
    int? line,
  }) async {
    return _preview(FilePreviewRequest.artifact(roomId, artifactId, page: page, offset: offset, limit: limit, line: line));
  }

  /// 预览给出的文件版本（etag），按文件记住：渲染图按“地址 + 版本”缓存，文件改了版本就变，自然读新的。
  final _fileVersions = <String, String>{};

  static String _fileKey(FilePreviewRequest r) => r.projectId != null
      ? 'p:${r.projectId}:${r.path}'
      : r.artifactId != null
          ? 'a:${r.roomId}:${r.artifactId}'
          : 'u:${r.roomId}:${r.attachmentId}';

  String _previewPath(FilePreviewRequest r) {
    final q = Uri(queryParameters: {
      'path': ?r.path,
      'page': '${r.page}',
      'offset': '${r.offset}',
      'limit': '${r.limit}',
      if (r.line != null) 'line': '${r.line}',
    }).query;
    if (r.projectId != null) return 'api/v1/projects/${_e(r.projectId!)}/files/preview?$q';
    if (r.artifactId != null) return 'api/v1/rooms/${_e(r.roomId!)}/artifacts/${_e(r.artifactId!)}/preview?$q';
    return 'api/v1/rooms/${_e(r.roomId!)}/attachments/${_e(r.attachmentId!)}/preview?$q';
  }

  Future<FilePreviewData> _preview(FilePreviewRequest r) async {
    final data = await _cachedGet(_previewPath(r), FilePreviewData.fromJson);
    if (data.etag.isNotEmpty) _fileVersions[_fileKey(r)] = data.etag;
    return data;
  }

  @override
  Future<FilePreviewData?> cachedPreview(FilePreviewRequest request) async {
    final data = await _peek(_previewPath(request), FilePreviewData.fromJson);
    if (data != null && data.etag.isNotEmpty) _fileVersions.putIfAbsent(_fileKey(request), () => data.etag);
    return data;
  }

  /// 二进制（图片、PDF 页面）缓存：只在知道版本时用（版本不同就是不同的键），否则照常联网。
  Future<Uint8List> _cachedBytes(String path, {String? version}) async {
    final cache = _cache;
    final key = version == null ? null : '$path#$version';
    if (cache != null && key != null) {
      final hit = await cache.read(key);
      if (hit != null) return hit.body;
    }
    final (bytes, _) = await _sendBytes('GET', path);
    if (cache != null && key != null && bytes.isNotEmpty) unawaited(cache.write(key, bytes));
    return bytes;
  }

  @override
  Future<Uint8List> renderProjectFile(String projectId, String path, {int page = 0, int edge = 1024}) async {
    final q = Uri(queryParameters: {'path': path, 'page': '$page', 'edge': '$edge'}).query;
    return _cachedBytes('api/v1/projects/${_e(projectId)}/files/render?$q',
        version: _fileVersions[_fileKey(FilePreviewRequest.projectFile(projectId, path))]);
  }

  @override
  Future<Uint8List> renderArtifact(String roomId, String artifactId, {int page = 0, int edge = 1024}) async {
    final q = Uri(queryParameters: {'page': '$page', 'edge': '$edge'}).query;
    return _cachedBytes('api/v1/rooms/${_e(roomId)}/artifacts/${_e(artifactId)}/render?$q',
        version: _fileVersions[_fileKey(FilePreviewRequest.artifact(roomId, artifactId))]);
  }

  @override
  Future<(Uint8List bytes, String filename)> downloadProjectFile(String projectId, String path) async {
    final q = Uri(queryParameters: {'path': path, 'disposition': 'attachment'}).query;
    final (bytes, name) = await _sendBytes('GET', 'api/v1/projects/${_e(projectId)}/files/content?$q');
    return (bytes, name ?? path.split(RegExp(r'[\\/]')).last);
  }

  @override
  Future<(Uint8List bytes, String filename)> downloadArtifact(String roomId, String artifactId) async {
    final (bytes, name) = await _sendBytes(
      'GET',
      'api/v1/rooms/${_e(roomId)}/artifacts/${_e(artifactId)}/content?disposition=attachment',
    );
    return (bytes, name ?? '$artifactId.txt');
  }

  @override
  Future<String> revealProjectFile(String projectId, String path) async {
    final j = await _send('POST', 'api/v1/projects/${_e(projectId)}/files/reveal', {'path': path});
    return j['absolutePath'] as String? ?? path;
  }

  @override
  Future<String> revealArtifact(String roomId, String artifactId) async {
    final j = await _send('POST', 'api/v1/rooms/${_e(roomId)}/artifacts/${_e(artifactId)}/reveal', const {});
    return j['absolutePath'] as String? ?? artifactId;
  }

  @override
  Future<void> resolveApproval(String approvalId, String optionId, {List<String>? prefix}) =>
      _send('POST', 'api/v1/approvals/${Uri.encodeComponent(approvalId)}/resolve', {
        'optionId': optionId,
        if (prefix != null && prefix.isNotEmpty) 'prefix': prefix,
      });

  @override
  Future<ApprovalRulesDoc> getApprovalRules(String roomId, String memberId) async =>
      ApprovalRulesDoc.fromJson(await _send('GET', '${_seat(roomId, memberId)}/approval-rules'));

  @override
  Future<ApprovalRulesDoc> putApprovalRules(
    String roomId,
    String memberId,
    List<ApprovalRule> rules, {
    required String etag,
  }) async =>
      ApprovalRulesDoc.fromJson(
        await _send(
          'PUT',
          '${_seat(roomId, memberId)}/approval-rules',
          {'rules': [for (final r in rules) r.toJson()]},
          {'If-Match': etag},
        ),
      );

  @override
  Future<QuestionRequest> answerQuestion(String questionId, {Json? answers, bool cancel = false}) async =>
      QuestionRequest.fromJson(
        await _send('POST', 'api/v1/questions/${_e(questionId)}/answer', {
          if (cancel) 'cancel': true else 'answers': answers ?? const {},
        }),
      );

  @override
  Future<void> markRead(String roomId) =>
      _send('POST', 'api/v1/rooms/${Uri.encodeComponent(roomId)}/read', {'cursor': _cursor});

  // -------------------------------------------------------------------------
  // 成员档案、圆桌名单与工作目录
  // -------------------------------------------------------------------------

  static String _e(String v) => Uri.encodeComponent(v);
  String _seat(String roomId, String memberId) => 'api/v1/rooms/${_e(roomId)}/members/${_e(memberId)}';

  @override
  Future<List<MemberProfile>> listProfiles({bool includeArchived = false}) async {
    final j = await _send('GET', 'api/v1/members${includeArchived ? '?includeArchived=true' : ''}');
    return _list(j['members']).map(MemberProfile.fromJson).toList();
  }

  @override
  Future<MemberProfile> getProfile(String memberId) async =>
      MemberProfile.fromJson(await _send('GET', 'api/v1/members/${_e(memberId)}'));

  @override
  Future<MemberProfile> createProfile(ProfileDraft draft) async =>
      MemberProfile.fromJson(await _send('POST', 'api/v1/members', draft.toCreateJson()));

  @override
  Future<MemberProfile> updateProfile(String memberId, Json patch, {required String etag}) async =>
      MemberProfile.fromJson(await _send('PATCH', 'api/v1/members/${_e(memberId)}', patch, {'If-Match': etag}));

  @override
  Future<ModelCatalog> modelCatalog(Vendor vendor, {bool refresh = false}) async => ModelCatalog.fromJson(
        await _send(refresh ? 'POST' : 'GET', 'api/v1/host/runtimes/${vendor.name}/models${refresh ? '/refresh' : ''}'),
      );

  @override
  Future<Member> inviteMember(String roomId, {String? memberId, ProfileDraft? profile, WorkspaceTarget? workspace}) async =>
      Member.fromJson(await _send('POST', 'api/v1/rooms/${_e(roomId)}/members', {
        'memberId': ?memberId,
        if (profile != null) 'profile': profile.toCreateJson(),
        if (workspace != null) 'workspace': workspace.toJson(),
      }));

  @override
  Future<void> removeMember(String roomId, String memberId, {required String etag}) =>
      _send('DELETE', _seat(roomId, memberId), null, {'If-Match': etag});

  @override
  Future<List<MemberWorkspace>> roomWorkspaces(String roomId) async =>
      _list((await _send('GET', 'api/v1/rooms/${_e(roomId)}/workspaces'))['items']).map(MemberWorkspace.fromJson).toList();

  @override
  Future<MemberWorkspace> memberWorkspace(String roomId, String memberId) async =>
      MemberWorkspace.fromJson(await _send('GET', '${_seat(roomId, memberId)}/workspace'));

  @override
  Future<MemberWorkspace> setWorkspace(
    String roomId,
    String memberId,
    WorkspaceTarget target, {
    required String etag,
    bool newSession = false,
  }) async =>
      MemberWorkspace.fromJson(await _send(
        'PUT',
        '${_seat(roomId, memberId)}/workspace',
        {...target.toJson(), if (newSession) 'newSession': true},
        {'If-Match': etag},
      ));

  @override
  Future<MemberWorkspace> verifyWorkspace(String roomId, String memberId) async =>
      MemberWorkspace.fromJson(await _send('POST', '${_seat(roomId, memberId)}/workspace/verify'));

  @override
  Future<List<MemberWorkspace>> verifyRoomWorkspaces(String roomId) async =>
      _list((await _send('POST', 'api/v1/rooms/${_e(roomId)}/workspaces/verify', const {}))['items'])
          .map(MemberWorkspace.fromJson)
          .toList();

  @override
  Future<List<PastSession>> pastSessions(String roomId, String memberId) async =>
      _list((await _send('GET', '${_seat(roomId, memberId)}/past-sessions'))['items']).map(PastSession.fromJson).toList();

  @override
  Future<MemberWorkspace> restorePastSession(
    String roomId,
    String memberId,
    String sessionId, {
    required String etag,
  }) async =>
      MemberWorkspace.fromJson(
        await _send(
          'POST',
          '${_seat(roomId, memberId)}/past-sessions/${_e(sessionId)}/restore',
          const {},
          {'If-Match': etag},
        ),
      );

  @override
  Future<DirListing> listDirectory(String projectId, String path,
      {int offset = 0, int limit = 200, String? type, String? query}) async {
    final q = Uri(queryParameters: {
      'path': path,
      'offset': '$offset',
      'limit': '${limit.clamp(1, 500)}',
      'type': ?type,
      if (query != null && query.isNotEmpty) 'q': query,
    }).query;
    return DirListing.fromJson(await _send('GET', 'api/v1/projects/${_e(projectId)}/files?$q'));
  }

  @override
  Future<FileSearchResult> searchProjectFiles(String projectId, String query,
      {String? path, String? type, int limit = 50}) async {
    final q = Uri(queryParameters: {
      'q': query,
      'limit': '${limit.clamp(1, 200)}',
      if (path != null && path.isNotEmpty) 'path': path,
      'type': ?type,
    }).query;
    return FileSearchResult.fromJson(await _send('GET', 'api/v1/projects/${_e(projectId)}/files/search?$q'));
  }

  @override
  Future<String> makeDirectory(String projectId, String path) async =>
      (await _send('POST', 'api/v1/projects/${_e(projectId)}/files/directories', {'path': path}))['path'] as String? ?? path;

  @override
  Future<HostDirListing> browseHostDirectories(String? path, {bool hidden = false}) async {
    final q = Uri(queryParameters: {
      if (path != null && path.isNotEmpty) 'path': path,
      if (hidden) 'hidden': 'true',
    }).query;
    return HostDirListing.fromJson(await _send('GET', q.isEmpty ? 'api/v1/host/directories' : 'api/v1/host/directories?$q'));
  }

  @override
  Future<AgentSettings> agentSettings(String roomId, String memberId) async =>
      AgentSettings.fromJson(await _send('GET', '${_seat(roomId, memberId)}/settings'));

  @override
  Future<AgentSettings> updateAgentSettings(String roomId, String memberId, Json patch, {required String etag}) async =>
      AgentSettings.fromJson(await _send('PATCH', '${_seat(roomId, memberId)}/settings', patch, {'If-Match': etag}));

  @override
  Future<AgentOptions> agentOptions(Vendor vendor, String model, {bool refresh = false, String? vendorId}) async => AgentOptions.fromJson(
        await _send('GET', 'api/v1/host/runtimes/${_e(vendorId ?? vendor.name)}/models/${_e(model)}/options${refresh ? '?refresh=true' : ''}'),
      );

  // -------------------------------------------------------------------------
  // Tab 输入补全（/api/v1/autocomplete/*）
  // -------------------------------------------------------------------------

  @override
  Future<AutocompleteCatalog> autocompleteCatalog() async =>
      AutocompleteCatalog.fromJson(await _send('GET', 'api/v1/autocomplete/catalog'));

  @override
  Future<AutocompleteSettings> autocompleteSettings() async =>
      AutocompleteSettings.fromJson(await _send('GET', 'api/v1/autocomplete/settings'));

  @override
  Future<AutocompleteSettings> updateAutocompleteSettings(Json patch, {String? ifMatch}) async =>
      AutocompleteSettings.fromJson(
        await _send(
          'PATCH',
          'api/v1/autocomplete/settings',
          patch,
          ifMatch != null && ifMatch.isNotEmpty ? {'If-Match': ifMatch} : null,
        ),
      );

  @override
  Future<AutocompleteModelsResult> autocompleteModels({Json? override}) async => AutocompleteModelsResult.fromJson(
        await _send('POST', 'api/v1/autocomplete/models', {'override': ?override}),
      );

  @override
  Future<AutocompleteTestResult> autocompleteTest({Json? override}) async => AutocompleteTestResult.fromJson(
        await _send('POST', 'api/v1/autocomplete/test', {'override': ?override}),
      );

  @override
  Future<AutocompletePredictResult> predictAutocomplete(AutocompletePredictRequest request) async =>
      AutocompletePredictResult.fromJson(await _send('POST', 'api/v1/autocomplete/predict', request.toJson()));

  @override
  Future<AutocompleteStats> autocompleteStats() async =>
      AutocompleteStats.fromJson(await _send('GET', 'api/v1/autocomplete/stats'));

  @override
  Future<AutocompleteStats> recordAutocompleteEvent(String event, {int chars = 0, String? roomId}) async =>
      AutocompleteStats.fromJson(
        await _send('POST', 'api/v1/autocomplete/events', {
          'event': event,
          'chars': chars,
          'roomId': ?roomId,
        }),
      );

  @override
  Future<AutocompleteStats> resetAutocompleteStats() async =>
      AutocompleteStats.fromJson(await _send('POST', 'api/v1/autocomplete/stats/reset', const {}));

  // -------------------------------------------------------------------------
  // Windows 宿主 0.8 协作与平台管理能力
  // -------------------------------------------------------------------------

  @override
  Future<AttentionFeed> getAttention({String? roomId}) async {
    final q = roomId != null && roomId.isNotEmpty ? '?${Uri(queryParameters: {'roomId': roomId}).query}' : '';
    return AttentionFeed.fromJson(await _send('GET', 'api/v1/attention$q'));
  }

  @override
  Future<void> ackAttention(String roomId, String attentionId) async {
    await _send('POST', 'api/v1/rooms/${_e(roomId)}/attention/${_e(attentionId)}/ack', const {});
  }

  @override
  Future<TurnContext> turnContext(String roomId, String turnKey) async =>
      TurnContext.fromJson(await _send('GET', 'api/v1/rooms/${_e(roomId)}/turns/${_e(turnKey)}/context'));

  @override
  Future<ManualReply> submitManualReply(
    String roomId,
    String memberId, {
    required String turnKey,
    required String body,
    bool dryRun = false,
    bool deliver = true,
    List<String>? handoffTo,
    String? handoffNote,
    CallIntent? handoffIntent,
    Json? report,
  }) async {
    final path = '${_seat(roomId, memberId)}/manual-reply';
    final override = handoffTo != null || handoffIntent != null || handoffNote != null;
    if (override && handoffTo == null && !_partialHandoff) {
      final parsed = ManualReply.fromJson(await _send('POST', path, {'turnKey': turnKey, 'body': body, 'dryRun': true}));
      handoffTo = parsed.to;
    }
    return ManualReply.fromJson(
        await _send('POST', path, {
          'turnKey': turnKey,
          'body': body,
          if (dryRun) 'dryRun': true,
          if (!deliver) 'deliver': false,
          if (override) 'handoff': {'to': ?handoffTo, 'note': ?handoffNote, 'intent': ?handoffIntent?.name},
          'report': ?report,
        }),
      );
  }

  @override
  Future<SteerReceipt> steerMember(
    String roomId,
    String memberId, {
    required String turnKey,
    required String text,
    String? clientMessageId,
  }) async =>
      SteerReceipt.fromJson(
        await _send('POST', '${_seat(roomId, memberId)}/steer', {
          'turnKey': turnKey,
          'text': text,
          if (clientMessageId != null && clientMessageId.isNotEmpty) 'clientMessageId': clientMessageId,
        }),
      );

  @override
  Future<List<WorkPlan>> listPlans(String roomId) async {
    final j = await _send('GET', 'api/v1/rooms/${_e(roomId)}/plans');
    return _list(j['items']).map(WorkPlan.fromJson).toList();
  }

  @override
  Future<WorkPlan> resolvePlan(
    String planId, {
    required String decision,
    Object? comments,
    int? expectedVersion,
  }) async =>
      WorkPlan.fromJson(
        await _send('POST', 'api/v1/plans/${_e(planId)}/resolve', {
          'decision': decision,
          'comments': ?comments,
          'expectedVersion': ?expectedVersion,
        }),
      );

  @override
  Future<List<CodeReview>> listReviews(String roomId) async {
    final j = await _send('GET', 'api/v1/rooms/${_e(roomId)}/reviews');
    return _list(j['items']).map(CodeReview.fromJson).toList();
  }

  @override
  Future<CodeReview> startReview(
    String roomId, {
    required String reviewerId,
    required Object target,
    List<String> focus = const [],
  }) async =>
      CodeReview.fromJson(
        await _send('POST', 'api/v1/rooms/${_e(roomId)}/reviews', {
          'reviewerId': reviewerId,
          'target': target,
          if (focus.isNotEmpty) 'focus': focus,
        }),
      );

  @override
  Future<CodeReview> getReview(String roomId, String reviewId) async =>
      CodeReview.fromJson(await _send('GET', 'api/v1/rooms/${_e(roomId)}/reviews/${_e(reviewId)}'));

  @override
  Future<List<ReviewComment>> listArtifactComments(String roomId, String artifactId) async {
    final j = await _send('GET', 'api/v1/rooms/${_e(roomId)}/artifacts/${_e(artifactId)}/comments');
    return _list(j['items']).map(ReviewComment.fromJson).toList();
  }

  @override
  Future<ReviewComment> postArtifactComment(String roomId, String artifactId, ReviewComment comment) async =>
      ReviewComment.fromJson(
        await _send('POST', 'api/v1/rooms/${_e(roomId)}/artifacts/${_e(artifactId)}/comments', comment.toPostJson()),
      );

  @override
  Future<void> forwardReviewComments(String roomId, String reviewId, List<String> commentIds) async {
    await _send('POST', 'api/v1/rooms/${_e(roomId)}/reviews/${_e(reviewId)}/forward', {
      'commentIds': commentIds,
    });
  }

  @override
  Future<ForkReceipt> forkRoom(
    String roomId, {
    required String fromMessageId,
    required String name,
    String? clientRequestId,
  }) async =>
      ForkReceipt.fromJson(
        await _send('POST', 'api/v1/rooms/${_e(roomId)}/fork', {
          'fromMessageId': fromMessageId,
          'name': name,
          if (clientRequestId != null && clientRequestId.isNotEmpty) 'clientRequestId': clientRequestId,
        }),
      );

  @override
  Future<WorktreeMerge> previewWorktreeMerge(String roomId, String memberId) async =>
      WorktreeMerge.fromJson(await _send('GET', '${_seat(roomId, memberId)}/merge'));

  @override
  Future<WorktreeMerge> mergeWorktree(String roomId, String memberId, {String action = 'merge'}) async =>
      WorktreeMerge.fromJson(await _send('POST', '${_seat(roomId, memberId)}/merge', {'action': action}));

  @override
  Future<RoomMemory> getRoomMemory(String roomId) async =>
      RoomMemory.fromJson(await _send('GET', 'api/v1/rooms/${_e(roomId)}/memory'));

  @override
  Future<RoomMemory> putRoomMemory(String roomId, {required String markdown, required String etag}) async =>
      RoomMemory.fromJson(
        await _send(
          'PUT',
          'api/v1/rooms/${_e(roomId)}/memory',
          {'markdown': markdown},
          etag.isNotEmpty ? {'If-Match': etag} : null,
        ),
      );

  @override
  Future<List<MemoryProposal>> listMemoryProposals(String roomId) async {
    final j = await _send('GET', 'api/v1/rooms/${_e(roomId)}/memory/proposals');
    return _list(j['items']).map(MemoryProposal.fromJson).toList();
  }

  @override
  Future<void> resolveMemoryProposal(String roomId, String proposalId, {required String decision}) async {
    await _send('POST', 'api/v1/rooms/${_e(roomId)}/memory/proposals/${_e(proposalId)}/resolve', {
      'decision': decision,
    });
  }

  @override
  Future<List<WarmSeatResult>> warmRoom(String roomId, {List<String>? memberIds}) async {
    final j = await _send('POST', 'api/v1/rooms/${_e(roomId)}/warm', {
      if (memberIds != null && memberIds.isNotEmpty) 'memberIds': memberIds,
    });
    final list = _list(j['results'] ?? j['items'] ?? j['seats']);
    return list.map(WarmSeatResult.fromJson).toList();
  }

  @override
  Future<HostDiagnostics> hostDiagnostics() async =>
      HostDiagnostics.fromJson(await _send('GET', 'api/v1/host/diagnostics'));

  @override
  Future<HostHealth> hostHealth() async => HostHealth.fromJson(await _send('GET', 'api/v1/host/health'));

  @override
  Future<HostSettingsDoc> hostSettings() async => HostSettingsDoc.fromJson(await _send('GET', 'api/v1/host/settings'));

  @override
  Future<HostSettingsDoc> patchHostSettings(Json patch, {required String etag}) async => HostSettingsDoc.fromJson(
        await _send('PATCH', 'api/v1/host/settings', patch, etag.isNotEmpty ? {'If-Match': etag} : null),
      );

  @override
  Future<HostStorage> hostStorage() async => HostStorage.fromJson(await _send('GET', 'api/v1/host/storage'));

  @override
  Future<UsageReport> usageReport({String? roomId, String? runId, String? from, String? to}) async {
    final q = Uri(queryParameters: {'roomId': ?roomId, 'runId': ?runId, 'from': ?from, 'to': ?to}).query;
    return UsageReport.fromJson(await _send('GET', 'api/v1/usage${q.isEmpty ? '' : '?$q'}'));
  }

  @override
  Future<List<AcpProfile>> listAcpProfiles() async {
    final j = await _send('GET', 'api/v1/host/acp-profiles');
    return _list(j['items']).map(AcpProfile.fromJson).toList();
  }

  @override
  Future<AcpProfile> createAcpProfile(Json body) async =>
      AcpProfile.fromJson(await _send('POST', 'api/v1/host/acp-profiles', body));

  @override
  Future<AcpProfile> updateAcpProfile(String id, Json body, {required String etag}) async => AcpProfile.fromJson(
        await _send('PATCH', 'api/v1/host/acp-profiles/${_e(id)}', body, etag.isNotEmpty ? {'If-Match': etag} : null),
      );

  @override
  Future<void> deleteAcpProfile(String id, {required String etag}) async {
    await _send('DELETE', 'api/v1/host/acp-profiles/${_e(id)}', null, etag.isNotEmpty ? {'If-Match': etag} : null);
  }

  @override
  Future<List<AutomationRule>> listAutomations() async {
    final j = await _send('GET', 'api/v1/automations');
    return _list(j['items']).map(AutomationRule.fromJson).toList();
  }

  @override
  Future<AutomationRule> createAutomation(Json body) async =>
      AutomationRule.fromJson(await _send('POST', 'api/v1/automations', body));

  @override
  Future<AutomationRule> updateAutomation(String id, Json body, {required String etag}) async => AutomationRule.fromJson(
        await _send('PATCH', 'api/v1/automations/${_e(id)}', body, etag.isNotEmpty ? {'If-Match': etag} : null),
      );

  @override
  Future<void> deleteAutomation(String id, {required String etag}) async {
    await _send('DELETE', 'api/v1/automations/${_e(id)}', null, etag.isNotEmpty ? {'If-Match': etag} : null);
  }

  @override
  Future<ProactiveConfig> getProactive(String roomId) async =>
      ProactiveConfig.fromJson(await _send('GET', 'api/v1/rooms/${_e(roomId)}/proactive'));

  @override
  Future<ProactiveConfig> setProactive(String roomId, String mode, {required String etag}) async =>
      ProactiveConfig.fromJson(
        await _send(
          'PUT',
          'api/v1/rooms/${_e(roomId)}/proactive',
          {'mode': mode},
          etag.isNotEmpty ? {'If-Match': etag} : null,
        ),
      );

  @override
  Future<List<ProactiveSuggestion>> listSuggestions(String roomId) async {
    final j = await _send('GET', 'api/v1/rooms/${_e(roomId)}/suggestions');
    return _list(j['items']).map(ProactiveSuggestion.fromJson).toList();
  }

  @override
  Future<ProactiveSuggestion> reviewSuggestion(String roomId, String suggestionId) async =>
      ProactiveSuggestion.fromJson(
        await _send('POST', 'api/v1/rooms/${_e(roomId)}/suggestions/${_e(suggestionId)}/review', const {}),
      );

  // -------------------------------------------------------------------------
  // Windows 宿主 0.9 圆桌指挥者（Orchestrator · 全三期 API）
  // -------------------------------------------------------------------------

  @override
  Future<RunsPage> listRuns(String roomId, {String state = 'all', int limit = 30, String? before}) async {
    final q = Uri(queryParameters: {
      'state': state,
      'limit': '$limit',
      'before': ?before,
    }).query;
    final j = await _send('GET', 'api/v1/rooms/${_e(roomId)}/runs?$q');
    return RunsPage(
      runs: _list(j['runs'] ?? j['items']).map(RunSummary.fromJson).toList(),
      nextBefore: j['nextBefore'] as String?,
    );
  }

  @override
  Future<OrchestratorRun> getRun(String roomId, String runId) async =>
      OrchestratorRun.fromJson(await _send('GET', 'api/v1/rooms/${_e(roomId)}/runs/${_e(runId)}'));

  @override
  Future<RunLogsPage> listRunLogs(String roomId, String runId, {int limit = 100, int? beforeSeq, String? kind}) async {
    final q = Uri(queryParameters: {
      'limit': '$limit',
      if (beforeSeq != null) 'beforeSeq': '$beforeSeq',
      'kind': ?kind,
    }).query;
    final j = await _send('GET', 'api/v1/rooms/${_e(roomId)}/runs/${_e(runId)}/logs?$q');
    return RunLogsPage(
      logs: _list(j['logs'] ?? j['items']).map(RunLogEntry.fromJson).toList()..sort((a, b) => a.seq.compareTo(b.seq)),
      nextBeforeSeq: (j['nextBeforeSeq'] as num?)?.toInt(),
    );
  }

  @override
  Future<RunUsageReport> getRunUsage(String roomId, String runId) async =>
      RunUsageReport.fromJson(await _send('GET', 'api/v1/rooms/${_e(roomId)}/runs/${_e(runId)}/usage'));

  @override
  Future<OrchestratorRun> confirmRun(
    String roomId,
    String runId, {
    required String etag,
    Map<String, String>? answers,
    List<String>? checkIds,
    List<Json>? approvedCheckGrants,
    WorktreeMode? worktreeMode,
  }) async =>
      OrchestratorRun.fromJson(
        await _send(
          'POST',
          'api/v1/rooms/${_e(roomId)}/runs/${_e(runId)}/confirm',
          {
            'answers': ?answers,
            'checkIds': ?checkIds,
            'approvedCheckGrants': ?approvedCheckGrants,
            if (worktreeMode != null) 'worktreeMode': worktreeMode.name,
          },
          etag.isNotEmpty ? {'If-Match': etag} : null,
        ),
      );

  @override
  Future<OrchestratorRun> pauseRun(String roomId, String runId, {required String etag, String? reason}) async =>
      OrchestratorRun.fromJson(
        await _send(
          'POST',
          'api/v1/rooms/${_e(roomId)}/runs/${_e(runId)}/pause',
          {'reason': ?reason},
          etag.isNotEmpty ? {'If-Match': etag} : null,
        ),
      );

  @override
  Future<OrchestratorRun> resumeRun(String roomId, String runId, {required String etag}) async =>
      OrchestratorRun.fromJson(
        await _send(
          'POST',
          'api/v1/rooms/${_e(roomId)}/runs/${_e(runId)}/resume',
          const {},
          etag.isNotEmpty ? {'If-Match': etag} : null,
        ),
      );

  @override
  Future<OrchestratorRun> stopRun(
    String roomId,
    String runId, {
    required String etag,
    String? reason,
    bool cancelActiveTurns = true,
  }) async =>
      OrchestratorRun.fromJson(
        await _send(
          'POST',
          'api/v1/rooms/${_e(roomId)}/runs/${_e(runId)}/stop',
          {'reason': ?reason, 'cancelActiveTurns': cancelActiveTurns},
          etag.isNotEmpty ? {'If-Match': etag} : null,
        ),
      );

  @override
  Future<OrchestratorRun> patchRunPlan(
    String roomId,
    String runId, {
    required String planEtag,
    required List<PlanPatchOp> ops,
    String? note,
  }) async =>
      OrchestratorRun.fromJson(
        await _send(
          'PATCH',
          'api/v1/rooms/${_e(roomId)}/runs/${_e(runId)}/plan',
          {
            'ops': [for (final op in ops) op.toJson()],
            'note': ?note,
          },
          planEtag.isNotEmpty ? {'If-Match': planEtag} : null,
        ),
      );

  @override
  Future<({OrchestratorRun run, OrchestratorTaskRun task})> runTaskAction(
    String roomId,
    String runId,
    String taskId, {
    required String etag,
    required String action,
    required int iteration,
    int? attempt,
    String? ownerId,
    String? instruction,
    String? reason,
  }) async {
    final j = await _send(
      'POST',
      'api/v1/rooms/${_e(roomId)}/runs/${_e(runId)}/tasks/${_e(taskId)}/action',
      {
        'action': action,
        'iteration': iteration,
        'attempt': ?attempt,
        'ownerId': ?ownerId,
        'instruction': ?instruction,
        'reason': ?reason,
      },
      etag.isNotEmpty ? {'If-Match': etag} : null,
    );
    return (
      run: OrchestratorRun.fromJson((j['run'] as Map? ?? j).cast<String, Object?>()),
      task: OrchestratorTaskRun.fromJson((j['task'] as Map? ?? const {}).cast<String, Object?>()),
    );
  }

  @override
  Future<({OrchestratorRun run, RunUserItem item})> answerRunUserItem(
    String roomId,
    String runId, {
    required String etag,
    required String userItemId,
    String? text,
    String? option,
    bool? approve,
    int? extendTurns,
    int? extendMinutes,
    int? extendIterations,
  }) async {
    final j = await _send(
      'POST',
      'api/v1/rooms/${_e(roomId)}/runs/${_e(runId)}/answers',
      {
        'userItemId': userItemId,
        'text': ?text,
        'option': ?option,
        'approve': ?approve,
        'extendTurns': ?extendTurns,
        'extendMinutes': ?extendMinutes,
        'extendIterations': ?extendIterations,
      },
      etag.isNotEmpty ? {'If-Match': etag} : null,
    );
    return (
      run: OrchestratorRun.fromJson((j['run'] as Map? ?? j).cast<String, Object?>()),
      item: RunUserItem.fromJson((j['item'] as Map? ?? const {}).cast<String, Object?>()),
    );
  }

  @override
  Future<RunWorktreeMergeReceipt> mergeRunWorktrees(
    String roomId,
    String runId, {
    required String etag,
    String action = 'preview',
    String target = 'integration',
    String? memberId,
  }) async =>
      RunWorktreeMergeReceipt.fromJson(
        await _send(
          'POST',
          'api/v1/rooms/${_e(roomId)}/runs/${_e(runId)}/worktrees/merge',
          {
            'action': action,
            'target': target,
            'memberId': ?memberId,
          },
          etag.isNotEmpty ? {'If-Match': etag} : null,
        ),
      );

  @override
  Future<OrchestratorRun> syncRunToMemory(
    String roomId,
    String runId, {
    required String etag,
    String mode = 'propose',
    String? markdown,
  }) async {
    final j = await _send(
      'POST',
      'api/v1/rooms/${_e(roomId)}/runs/${_e(runId)}/sync-memory',
      {'mode': mode, 'markdown': ?markdown},
      etag.isNotEmpty ? {'If-Match': etag} : null,
    );
    return OrchestratorRun.fromJson((j['run'] as Map? ?? j).cast<String, Object?>());
  }

  @override
  Future<RoomOrchestratorSettings> getRoomOrchestratorSettings(String roomId) async =>
      RoomOrchestratorSettings.fromJson(await _send('GET', 'api/v1/rooms/${_e(roomId)}/orchestrator/settings'));

  @override
  Future<RoomOrchestratorSettings> patchRoomOrchestratorSettings(
    String roomId,
    Json patch, {
    required String etag,
  }) async =>
      RoomOrchestratorSettings.fromJson(
        await _send(
          'PATCH',
          'api/v1/rooms/${_e(roomId)}/orchestrator/settings',
          patch,
          etag.isNotEmpty ? {'If-Match': etag} : null,
        ),
      );

  @override
  Future<OrchestratorHabits> getOrchestratorHabits({String? roomId}) async => OrchestratorHabits.fromJson(
        await _send(
          'GET',
          roomId == null ? 'api/v1/orchestrator/habits' : 'api/v1/rooms/${_e(roomId)}/orchestrator/habits',
        ),
      );

  @override
  Future<OrchestratorHabits> putOrchestratorHabits(
    String markdown, {
    String? roomId,
    required String etag,
  }) async =>
      OrchestratorHabits.fromJson(
        await _send(
          'PUT',
          roomId == null ? 'api/v1/orchestrator/habits' : 'api/v1/rooms/${_e(roomId)}/orchestrator/habits',
          {'markdown': markdown},
          etag.isNotEmpty ? {'If-Match': etag} : null,
        ),
      );

  @override
  Future<List<HabitSuggestion>> listHabitSuggestions({String? roomId, String state = 'pending'}) async {
    final q = Uri(queryParameters: {'roomId': ?roomId, 'state': state}).query;
    final j = await _send('GET', 'api/v1/orchestrator/habits/suggestions?$q');
    return _list(j['suggestions'] ?? j['items']).map(HabitSuggestion.fromJson).toList();
  }

  @override
  Future<HabitSuggestion> resolveHabitSuggestion(
    String suggestionId, {
    required String decision,
    String? scope,
  }) async =>
      HabitSuggestion.fromJson(
        await _send(
          'POST',
          'api/v1/orchestrator/habits/suggestions/${_e(suggestionId)}/resolve',
          {'decision': decision, 'scope': ?scope},
        ),
      );

  @override
  Future<List<OrchestratorTemplate>> listOrchestratorTemplates({String? roomId}) async {
    final q = Uri(queryParameters: {'roomId': ?roomId}).query;
    final j = await _send('GET', 'api/v1/orchestrator/templates${q.isEmpty ? '' : '?$q'}');
    return _list(j['templates'] ?? j['items']).map(OrchestratorTemplate.fromJson).toList();
  }

  @override
  Future<OrchestratorTemplate> createOrchestratorTemplate({
    required String name,
    String description = '',
    String? sourceRunId,
    String? roomId,
    List<String> tags = const [],
    Json? planSkeleton,
  }) async =>
      OrchestratorTemplate.fromJson(
        await _send('POST', 'api/v1/orchestrator/templates', {
          'name': name,
          'description': description,
          'sourceRunId': ?sourceRunId,
          'roomId': ?roomId,
          'tags': tags,
          'planSkeleton': ?planSkeleton,
        }),
      );

  @override
  Future<OrchestratorTemplate> updateOrchestratorTemplate(
    String templateId,
    Json patch, {
    required String etag,
  }) async =>
      OrchestratorTemplate.fromJson(
        await _send(
          'PATCH',
          'api/v1/orchestrator/templates/${_e(templateId)}',
          patch,
          etag.isNotEmpty ? {'If-Match': etag} : null,
        ),
      );

  @override
  Future<void> deleteOrchestratorTemplate(String templateId, {required String etag}) async {
    await _send(
      'DELETE',
      'api/v1/orchestrator/templates/${_e(templateId)}',
      null,
      etag.isNotEmpty ? {'If-Match': etag} : null,
    );
  }

  // -------------------------------------------------------------------------

  /// 宿主错误体为 {error, code, requestId, details}；解析失败时保留原文。
  Future<BackendException> _responseError(RemoteResponse response, String text, String method) async {
    final status = response.status;
    final headerRequestId = response.headers['x-request-id'];
    // 转发服务器拒绝的是转发密钥，不是这台设备在主机上的配对：那时不能清掉设备令牌。
    if (!NativePlatform.isWeb && status == HttpStatus.unauthorized && token != null && !text.contains('"relay_key"')) {
      try {
        await DeviceTokens.forget(_identity);
      } on Object catch (e) {
        DiagLog.record('device.forgetToken', e);
      }
      // 主机不再认这台设备：本机缓存的聊天和文件也一起删掉。
      await LocalCache.forgetHost(_identity);
    }
    try {
      final j = jsonDecode(text);
      if (j is Map && j['error'] is String) {
        final code = j['code'] is String ? j['code'] as String : null;
        return BackendException(
          j['error'] as String,
          status: status,
          code: code,
          requestId: j['requestId'] is String ? j['requestId'] as String : headerRequestId,
          details: j['details'] is Map ? (j['details'] as Map).cast<String, Object?>() : const {},
          // 转发服务器在，但那台电脑的主机不在线。
          unreachable: code == 'host_offline' || code == 'host_busy',
        );
      }
    } on FormatException {
      // 不是 JSON，按原文报错。
    }
    return BackendException(
      '主机返回 $status：${text.isEmpty ? method : text}',
      status: status,
      requestId: headerRequestId,
    );
  }

  static List<Json> _list(Object? v) =>
      v is List ? v.whereType<Map>().map((e) => e.cast<String, Object?>()).toList() : const [];

  Future<Json> _send(String method, String path, [Object? body, Map<String, String>? headers]) =>
      _readJson(method, path, _asJson, body, headers);

  Future<T> _readJson<T>(String method, String path, T Function(Json) parse,
      [Object? body, Map<String, String>? headers]) async {
    final reply = await _exchange(method, path, body, headers);
    return _decode(reply.bytes, reply.headers, parse);
  }

  Future<T> _decode<T>(Uint8List bytes, Map<String, String>? headers, T Function(Json) parse, [int? cursor]) async {
    try {
      if (bytes.isEmpty) return parse(const {});
      if (headers?['content-type']?.split(';').first == 'text/markdown') return parse({'text': utf8.decode(bytes)});
      return await _parseBytes(bytes, parse, cursor);
    } on FormatException {
      throw const BackendException('主机返回的不是 JSON');
    }
  }

  /// 带本机缓存的 GET：带着上次的内容摘要去问，没变就用本机那份（主机回 304，不重传正文）；
  /// 变了就用新的，并存进缓存。
  Future<T> _cachedGet<T>(String path, T Function(Json) parse) async {
    final cache = _cache;
    final key = await _historyKey(path);
    final entry = cache == null ? null : await cache.read(key);
    if (offline) {
      // 离线查看：有缓存就直接用，不等网络超时。
      if (entry != null) return _decode(entry.body, null, parse);
      throw const BackendException('现在连不上主机，这部分内容还没有缓存在这台设备上', unreachable: true);
    }
    final hash = entry?.hash;
    final reply = await _exchange('GET', path, null, hash == null ? null : {_ifContentHashHeader: hash});
    if (reply.status == HttpStatus.notModified) {
      if (entry != null) {
        try {
          return await _decode(entry.body, null, parse, int.tryParse(reply.headers[_cursorHeader] ?? ''));
        } on Object catch (e) {
          DiagLog.record('cache.parse', e);
          await cache?.remove(key);
        }
      }
      final fresh = await _exchange('GET', path, null, null);
      return _store(key, fresh, parse);
    }
    return _store(key, reply, parse);
  }

  Future<T> _store<T>(String path, RemoteResponse reply, T Function(Json) parse) async {
    final value = await _decode(reply.bytes, reply.headers, parse);
    if (reply.status == HttpStatus.ok && reply.bytes.isNotEmpty) {
      unawaited(_cache?.write(path, reply.bytes, hash: reply.headers[_contentHashHeader]));
    }
    return value;
  }

  /// 只看本机缓存，不联网：上次同样的请求主机返回了什么。没有缓存或解析不了时返回 null。
  Future<T?> _peek<T>(String path, T Function(Json) parse) async {
    final cache = _cache;
    if (cache == null || _closed) return null;
    final key = await _historyKey(path);
    final entry = await cache.read(key);
    if (entry == null) return null;
    try {
      return await _parseBytes(entry.body, parse);
    } on Object catch (e) {
      DiagLog.record('cache.parse', e);
      await cache.remove(key);
      return null;
    }
  }

  Future<RemoteResponse> _exchange(String method, String path, Object? body, Map<String, String>? headers,
      {Duration timeout = const Duration(seconds: 90)}) async {
    final uri = base.resolve(path);
    if (offline) throw const BackendException('现在连不上主机，恢复连接后再试', unreachable: true);
    try {
      return await _requestBytes(
        method,
        uri,
        {...?headers, if (body != null) 'Content-Type': 'application/json; charset=utf-8'},
        body == null ? null : utf8.encode(jsonEncode(body)),
        timeout,
      );
    } on BackendException {
      rethrow;
    } on TimeoutException {
      throw BackendException('请求超时：$method ${uri.path}', unreachable: true);
    } on SocketException catch (e) {
      throw BackendException('连不上 ${uri.host}：${e.osError?.message ?? e.message}', unreachable: true);
    } on HandshakeException {
      throw BackendException(viaRelay
          ? '转发服务器的证书和记住的不一致：在连接页删除这条连接后重新添加并核对证书指纹'
          : 'TLS 握手失败：请检查主机的 HTTPS 证书');
    } on HttpException catch (e) {
      throw BackendException('HTTP 错误：${e.message}', unreachable: true);
    }
  }

  Future<RemoteResponse> _requestBytes(
    String method, Uri uri, Map<String, String> headers, Uint8List? body, Duration timeout,
  ) async {
    final response = await _transport.request(
      method, uri, {'Accept': 'application/json', ..._authHeaders, ...headers}, body, timeout,
    );
    if (response.status >= 400) {
      throw await _responseError(response, utf8.decode(response.bytes, allowMalformed: true), method);
    }
    return response;
  }

  Future<(Uint8List bytes, String? filename)> _sendBytes(String method, String path) async {
    final uri = base.resolve(path);
    if (offline) throw const BackendException('现在连不上主机，恢复连接后再试', unreachable: true);
    try {
      final response = await _requestBytes(method, uri, const {}, null, const Duration(seconds: 90));
      String? filename;
      final cd = response.headers['content-disposition'];
      if (cd != null) {
        final star = RegExp(r"filename\*=UTF-8''([^;\s]+)", caseSensitive: false).firstMatch(cd);
        final plain = RegExp(r'filename="([^"]+)"', caseSensitive: false).firstMatch(cd);
        if (star != null) {
          filename = Uri.decodeComponent(star.group(1)!);
        } else if (plain != null) {
          filename = plain.group(1);
        }
      }
      return (response.bytes, filename);
    } on BackendException {
      rethrow;
    } on TimeoutException {
      throw BackendException('请求超时：$method ${uri.path}');
    } on SocketException catch (e) {
      throw BackendException('连不上 ${uri.host}：${e.osError?.message ?? e.message}');
    } on HandshakeException {
      throw BackendException(viaRelay
          ? '转发服务器的证书和记住的不一致：在连接页删除这条连接后重新添加并核对证书指纹'
          : 'TLS 握手失败：请检查主机的 HTTPS 证书');
    } on HttpException catch (e) {
      throw BackendException('HTTP 错误：${e.message}');
    }
  }

  Future<void> _openStream() async {
    if (_closed) return;
    final wsUri = base.replace(
      scheme: base.scheme == 'https' ? 'wss' : 'ws',
      path: '${base.path}api/v1/stream',
      queryParameters: {'cursor': '$_cursor', 'messageEvents': useLiveMessageEvents ? 'live' : 'patch'},
    );
    try {
      final ws = await _transport.openStream(wsUri, _authHeaders);
      if (_closed) { await ws.close(); return; }
      _ws = ws;
      _attempt = 0;
      // asyncMap preserves wire order while a large terminal message is decoded.
      ws.messages.asyncMap(_readFrame).listen(
        (frame) {
          if (frame == null || _rebasing || _closed || _ws != ws) return;
          if (frame.resync) {
            if (frame.error case final error?) DiagLog.record('ws.frame', error);
            unawaited(_rebase(ws));
            return;
          }
          final seq = frame.seq ?? _cursor;
          if (seq <= _cursor) return;
          _cursor = seq;
          if (frame.event case final event?) {
            if (event is MessagePatched && event.meta?['removed'] != null) {
              unawaited(_invalidateHistory(event.roomId));
            }
            BackendEvent.sequences[event] = seq;
            _events.add(event);
          }
        },
        onDone: _scheduleReconnect,
        onError: (Object _) => _scheduleReconnect(),
        cancelOnError: true,
      );
    } on Object {
      _scheduleReconnect();
    }
  }

  Future<void> _rebase(RemoteSocket ws) async {
    if (_rebasing || _closed) return;
    _rebasing = true;
    try {
      // 主机刚刚通过事件流回话：网络是通的，不再按离线处理。
      offline = false;
      final state=await bootstrap();
      if (_closed) return;
      _cursor=(state['cursor'] as num).toInt();
      _events.add(HostReset(state));
    } on Object catch (e) { DiagLog.record('ws.resync', e); }
    finally { await ws.close(); _rebasing=false; _scheduleReconnect(); }
  }

  void _scheduleReconnect() {
    if (_closed || _rebasing) return;
    _attempt++;
    final ms = min(30000, 400 * pow(2, min(_attempt, 7)).toInt());
    _retry?.cancel();
    _retry = Timer(Duration(milliseconds: ms), _openStream);
  }
}
