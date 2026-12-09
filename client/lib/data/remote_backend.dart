import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/services.dart';

import '../core/diagnostics.dart';
import '../core/platform.dart';

import 'autocomplete_models.dart';
import 'backend.dart';
import 'events.dart';
import 'models.dart';

const _backgroundJsonBytes = 64 * 1024;

Json _asJson(Json value) => value;

T _parsePayload<T>(Uint8List bytes, T Function(Json) parse) {
  final decoded = const Utf8Decoder().fuse(const JsonDecoder()).convert(bytes);
  return parse(decoded is Map ? decoded.cast<String, Object?>() : {'data': decoded});
}

Future<T> _parseLargePayload<T>(Uint8List bytes, T Function(Json) parse) =>
    Isolate.run(() => _parsePayload(bytes, parse), debugName: 'Agents HTTP JSON');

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
  if (data.length < _backgroundJsonBytes) return _decodeFrame(data);
  return Isolate.run(() => _decodeFrame(data), debugName: 'Agents WebSocket JSON');
}

/// 本机或已配置中转的主机连接。
///
/// * REST：`{base}/api/v1/...`，请求头 `Authorization: Bearer <deviceToken>`。
/// * 事件：`{base}/api/v1/stream?cursor=<seq>` WebSocket，断线后指数退避重连，带上最后的 seq 续传。
///
/// 端点与载荷见 docs/API.md。本机与经中转的客户端使用相同的会话层。
class RemoteBackend implements RoomBackend {
  RemoteBackend({required String baseUrl, this.pairingCode, required this.deviceName, this.token})
      : base = _normalize(baseUrl);

  final Uri base;
  final String? pairingCode;
  final String deviceName;

  /// Windows Credential Manager 按主机保存的设备配对凭据。
  String? token;

  /// 当 0.8 宿主支持 `messageEvents.live` 时，WebSocket 优先使用 live 实时增量模式。
  bool useLiveMessageEvents = false;
  bool _partialHandoff = false;
  bool _snapshotTimeline = false;

  final HttpClient _http = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  final _events = StreamController<BackendEvent>.broadcast();
  WebSocket? _ws;
  int _cursor = 0;
  int _attempt = 0;
  bool _closed = false;
  bool _rebasing = false;
  Timer? _retry;
  Json? _bootstrap;
  List<ApprovalRequest> initialApprovals=const [];
  static const platform = MethodChannel('agents/window');
  String get _identity => base.toString();
  static Future<bool> hasSavedDevice(String baseUrl) async {
    if (!hasNativeBridge) return false;
    final host=_normalize(baseUrl).toString();
    return (await platform.invokeMethod<String>('loadDeviceToken',{'host':host}))?.isNotEmpty == true;
  }
  void startEvents() => unawaited(_openStream());
  Future<Json> request(String method, String path, [Object? body]) => _send(method, 'api/v1/$path', body);
  Future<String> exportMinutes(String room) async => (await request('GET','rooms/$room/minutes/export'))['text'] as String;
  Future<Json> bootstrap() => request('GET','bootstrap');
  Future<Uri> mediaViewUrl(String viewLink) async {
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
      throw BackendException(isPhone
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
    if (token == null && hasNativeBridge && (pairingCode?.isEmpty ?? true)) {
      token = await platform.invokeMethod<String>('loadDeviceToken', {'host':_identity});
    }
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
    _bootstrap = await bootstrap();
    _cursor = (_bootstrap!['cursor'] as num).toInt();
    initialApprovals=_list(_bootstrap!['approvals']).map(ApprovalRequest.fromJson).toList();
    if (hasNativeBridge && pairingCode?.isNotEmpty == true) {
      await platform.invokeMethod<void>('saveDeviceToken',{'host':_identity,'token':token});
    }
    return host;
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _retry?.cancel();
    _http.close(force: true);
    await _ws?.close(WebSocketStatus.normalClosure);
    await _events.close();
  }

  @override
  Future<HostCapabilities> capabilities() async {
    try {
      final caps = HostCapabilities.fromJson(await _send('GET', 'api/v1/capabilities'));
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
    await _send('GET', 'api/v1/device');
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

  @override
  Future<RoomSnapshot> loadRoom(String roomId, {bool bounded = false}) async {
    final q = bounded ? 'limit=80&shape=v2' : 'limit=80';
    final timeline = bounded && _snapshotTimeline ? '&include=timeline' : '';
    return _readJson('GET', 'api/v1/rooms/${_e(roomId)}?$q$timeline', RoomSnapshot.fromJson);
  }

  @override
  Future<void> forgetDevice() async {
    try {
      await _send('DELETE', 'api/v1/device');
    } on Object {
      // 即使主机已断开，也要清理本地设备令牌。
    } finally {
      token = null;
      if (hasNativeBridge) {
        try {
          await platform.invokeMethod<void>('forgetDeviceToken', {'host': _identity});
        } on Object {
          // 忽略凭据清理异常。
        }
      }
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
    return MessagesPage.fromJson(await _send('GET', 'api/v1/rooms/${_e(roomId)}/messages?$q'));
  }

  @override
  Future<RoundsPage> listRounds(String roomId, {String? before, int limit = 30}) async {
    final q = Uri(queryParameters: {'limit': '$limit', 'before': ?before}).query;
    return RoundsPage.fromJson(await _send('GET', 'api/v1/rooms/${_e(roomId)}/rounds?$q'));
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
      final req = await _http.openUrl('POST', uri);
      req.headers.set(HttpHeaders.acceptHeader, 'application/json');
      req.headers.contentType = ContentType.binary;
      if (token != null) req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      req.add(bytes);
      final res = await req.close().timeout(const Duration(seconds: 90));
      final text = await res.timeout(const Duration(seconds: 90)).transform(utf8.decoder).join();
      if (res.statusCode >= 400) throw await _responseError(res, text, 'POST');
      final decoded = jsonDecode(text) as Map;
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
    final q = Uri(queryParameters: {'page': '$page', 'offset': '$offset', 'limit': '$limit', if (line != null) 'line': '$line'}).query;
    return FilePreviewData.fromJson(
      await _send('GET', 'api/v1/rooms/${_e(roomId)}/attachments/${_e(attachmentId)}/preview?$q'),
    );
  }

  @override
  Future<Uint8List> renderAttachment(String roomId, String attachmentId, {int page = 0, int edge = 1024}) async {
    final q = Uri(queryParameters: {'page': '$page', 'edge': '$edge'}).query;
    final (bytes, _) = await _sendBytes('GET', 'api/v1/rooms/${_e(roomId)}/attachments/${_e(attachmentId)}/render?$q');
    return bytes;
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
  Future<ProcessPanel> processPanel(String roomId, String turnKey) async =>
      ProcessPanel.fromJson(await _send('GET', _process(roomId, turnKey)));

  @override
  Future<ProcessStepPage> processSteps(
    String roomId,
    String turnKey, {
    String? group,
    int offset = 0,
    int limit = 200,
    String? fileFormat,
  }) async {
    final q = Uri(queryParameters: {
      'offset': '$offset',
      'limit': '$limit',
      'group': ?group,
      'fileFormat': ?fileFormat,
    }).query;
    return ProcessStepPage.fromJson(await _send('GET', '${_process(roomId, turnKey)}/steps?$q'));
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
    final q = Uri(queryParameters: {
      if (tail != null) 'tail': '$tail' else ...{'offset': '$offset', 'limit': '$limit'},
      if (generation != null) 'generation': '$generation',
    }).query;
    return ProcessDetail.fromJson(await _send(
      'GET',
      '${_process(roomId, turnKey)}/steps/${Uri.encodeComponent(stepId)}?$q',
    ));
  }

  @override
  Future<TurnFilesPage> processFiles(String roomId, String turnKey, {int offset = 0, int limit = 50}) async {
    final q = Uri(queryParameters: {'offset': '$offset', 'limit': '$limit'}).query;
    return TurnFilesPage.fromJson(await _send('GET', '${_process(roomId, turnKey)}/files?$q'));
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
    return TurnFilePatchPage.fromJson(await _send(
      'GET',
      '${_process(roomId, turnKey)}/files/${Uri.encodeComponent(fileId)}?$q',
    ));
  }

  @override
  Future<RoundFlowGraph> roundFlow(String roomId, String roundId, {int limit = 100, String? after}) async {
    final q = Uri(queryParameters: {'limit': '$limit', 'after': ?after}).query;
    return RoundFlowGraph.fromJson(await _send(
      'GET',
      'api/v1/rooms/${Uri.encodeComponent(roomId)}/rounds/${Uri.encodeComponent(roundId)}/flow?$q',
    ));
  }

  @override
  Future<ProcessView> setProcessView(String roomId, String turnKey, Json patch) async =>
      ProcessView.fromJson(await _send('PATCH', '${_process(roomId, turnKey)}/view', patch));

  @override
  Future<void> relayControl(String roomId, RelayCommand command) =>
      _send('POST', 'api/v1/rooms/${Uri.encodeComponent(roomId)}/relay', {'command': command.name});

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
    final q = Uri(queryParameters: {'path': path, 'page': '$page', 'offset': '$offset', 'limit': '$limit', if (line != null) 'line': '$line'}).query;
    return FilePreviewData.fromJson(await _send('GET', 'api/v1/projects/${_e(projectId)}/files/preview?$q'));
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
    final q = Uri(queryParameters: {'page': '$page', 'offset': '$offset', 'limit': '$limit', if (line != null) 'line': '$line'}).query;
    return FilePreviewData.fromJson(await _send('GET', 'api/v1/rooms/${_e(roomId)}/artifacts/${_e(artifactId)}/preview?$q'));
  }

  @override
  Future<Uint8List> renderProjectFile(String projectId, String path, {int page = 0, int edge = 1024}) async {
    final q = Uri(queryParameters: {'path': path, 'page': '$page', 'edge': '$edge'}).query;
    final (bytes, _) = await _sendBytes('GET', 'api/v1/projects/${_e(projectId)}/files/render?$q');
    return bytes;
  }

  @override
  Future<Uint8List> renderArtifact(String roomId, String artifactId, {int page = 0, int edge = 1024}) async {
    final q = Uri(queryParameters: {'page': '$page', 'edge': '$edge'}).query;
    final (bytes, _) = await _sendBytes('GET', 'api/v1/rooms/${_e(roomId)}/artifacts/${_e(artifactId)}/render?$q');
    return bytes;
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
  Future<BackendException> _responseError(HttpClientResponse res, String text, String method) async {
    final status = res.statusCode;
    final headerRequestId = res.headers.value('x-request-id');
    if (status == HttpStatus.unauthorized && token != null && hasNativeBridge) {
      try {
        await platform.invokeMethod<void>('forgetDeviceToken', {'host': _identity});
      } on Object catch (e) {
        DiagLog.record('device.forgetToken', e);
      }
    }
    try {
      final j = jsonDecode(text);
      if (j is Map && j['error'] is String) {
        return BackendException(
          j['error'] as String,
          status: status,
          code: j['code'] is String ? j['code'] as String : null,
          requestId: j['requestId'] is String ? j['requestId'] as String : headerRequestId,
          details: j['details'] is Map ? (j['details'] as Map).cast<String, Object?>() : const {},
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
    final uri = base.resolve(path);
    try {
      final req = await _http.openUrl(method, uri);
      req.headers.set(HttpHeaders.acceptHeader, 'application/json');
      if (token != null) req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      headers?.forEach(req.headers.set);
      if (body != null) {
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode(body));
      }
      final res = await req.close().timeout(const Duration(seconds: 90));
      final buffer = await res.timeout(const Duration(seconds: 90))
          .fold<BytesBuilder>(BytesBuilder(copy: false), (acc, chunk) => acc..add(chunk));
      final bytes = buffer.takeBytes();
      if (res.statusCode >= 400) {
        throw await _responseError(res, utf8.decode(bytes, allowMalformed: true), method);
      }
      if (bytes.isEmpty) return parse(const {});
      if (res.headers.contentType?.mimeType == 'text/markdown') return parse({'text': utf8.decode(bytes)});
      if (bytes.length >= _backgroundJsonBytes) return await _parseLargePayload(bytes, parse);
      final value = _parsePayload<T>(bytes, parse);
      return value;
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

  Future<(Uint8List bytes, String? filename)> _sendBytes(String method, String path) async {
    final uri = base.resolve(path);
    try {
      final req = await _http.openUrl(method, uri);
      if (token != null) req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      final res = await req.close().timeout(const Duration(seconds: 90));
      final chunks = await res.timeout(const Duration(seconds: 90))
          .fold<BytesBuilder>(BytesBuilder(copy: false), (acc, chunk) => acc..add(chunk));
      final data = chunks.takeBytes();
      if (res.statusCode >= 400) {
        throw await _responseError(res, utf8.decode(data, allowMalformed: true), method);
      }
      String? filename;
      final cd = res.headers.value('content-disposition');
      if (cd != null) {
        final star = RegExp(r"filename\*=UTF-8''([^;\s]+)", caseSensitive: false).firstMatch(cd);
        final plain = RegExp(r'filename="([^"]+)"', caseSensitive: false).firstMatch(cd);
        if (star != null) {
          filename = Uri.decodeComponent(star.group(1)!);
        } else if (plain != null) {
          filename = plain.group(1);
        }
      }
      return (data, filename);
    } on BackendException {
      rethrow;
    } on TimeoutException {
      throw BackendException('请求超时：$method ${uri.path}');
    } on SocketException catch (e) {
      throw BackendException('连不上 ${uri.host}：${e.osError?.message ?? e.message}');
    } on HandshakeException {
      throw const BackendException('TLS 握手失败：请检查中转服务器证书');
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
      final ws = await WebSocket.connect(wsUri.toString(), headers: {'Authorization': 'Bearer $token'});
      if (_closed) { await ws.close(); return; }
      ws.pingInterval = const Duration(seconds: 20);
      _ws = ws;
      _attempt = 0;
      // asyncMap preserves wire order while a large terminal message is decoded.
      ws.asyncMap(_readFrame).listen(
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

  Future<void> _rebase(WebSocket ws) async {
    if (_rebasing || _closed) return;
    _rebasing = true;
    try {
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
