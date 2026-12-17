import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agents_client/data/backend.dart';
import 'package:agents_client/data/events.dart';
import 'package:agents_client/data/mock_backend.dart';
import 'package:agents_client/data/models.dart';
import 'package:agents_client/data/remote_backend.dart';
import 'package:agents_client/state/room_controller.dart';
import 'package:flutter_test/flutter_test.dart';

class _DelayedHost extends MockBackend {
  final requests = <SendMessageRequest>[];
  final responses = <Completer<SendReceipt>>[];

  @override
  Future<SendReceipt> sendMessage(SendMessageRequest request) {
    requests.add(request);
    final response = Completer<SendReceipt>();
    responses.add(response);
    return response.future;
  }
}

void main() {
  test('撤回和删除使用不同的宿主请求并正确解析部分取消回执', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final paths = <String>[];
    server.listen((request) async {
      paths.add('${request.method} ${request.uri.path}');
      await request.drain<void>();
      request.response.write(jsonEncode(request.method == 'POST'
          ? {'removedIds': [], 'cancelled': ['astra']}
          : {'removedIds': ['m'], 'cancelled': []}));
      await request.response.close();
    });
    final host = RemoteBackend(baseUrl: 'http://127.0.0.1:${server.port}', deviceName: 'test');
    addTearDown(() async {
      await host.close();
      await server.close(force: true);
    });
    expect((await host.removeMessage('r', 'm', recall: true)).cancelled, ['astra']);
    expect((await host.removeMessage('r', 'm', recall: false)).removedIds, ['m']);
    expect(paths, ['POST /api/v1/rooms/r/messages/m/recall', 'DELETE /api/v1/rooms/r/messages/m']);
  });

  test('旧版主机的 id 回执可用，错配的编号不能确认消息', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var requests = 0;
    server.listen((request) async {
      final data = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
      final id = data['clientMessageId'];
      final body = switch (requests++) {
        0 => {'id': id},
        1 => {'id': id, 'message': {'id': id, 'roomId': 'r', 'authorId': 7}},
        _ => {'id': 'different'},
      };
      request.response
        ..statusCode = 202
        ..write(jsonEncode(body));
      await request.response.close();
    });
    final host = RemoteBackend(baseUrl: 'http://127.0.0.1:${server.port}', deviceName: 'test');
    addTearDown(() async {
      await host.close();
      await server.close(force: true);
    });
    const send = SendMessageRequest(clientMessageId: 'same', roomId: 'r', mode: SendMode.group, body: '消息');
    final ack = await host.sendMessage(send);
    expect(ack.id, 'same');
    expect(ack.message, isNull);
    expect((await host.sendMessage(send)).message, isNull);
    await expectLater(host.sendMessage(send), throwsA(isA<BackendException>()));
    expect(requests, 3);
  });

  test('实时帧无法解析时重拉快照，从快照游标继续接收', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final cursors = <String?>[];
    server.listen((request) async {
      if (request.uri.path.endsWith('/bootstrap')) {
        request.response.write(jsonEncode({'cursor': 7}));
        await request.response.close();
        return;
      }
      cursors.add(request.uri.queryParameters['cursor']);
      final ws = await WebSocketTransformer.upgrade(request);
      ws.listen((_) {});
      ws.add(cursors.length == 1 ? '{' : jsonEncode({
        'seq': 8, 'type': 'message.delta', 'data': {'roomId': 'r', 'messageId': 'm', 'text': '好'},
      }));
    });
    final host = RemoteBackend(baseUrl: 'http://127.0.0.1:${server.port}', deviceName: 'test');
    addTearDown(() async {
      await host.close();
      await server.close(force: true);
    });
    final frames = host.events.take(2).toList().timeout(const Duration(seconds: 8));
    host.startEvents();
    final events = await frames;
    expect(events.first, isA<HostReset>());
    expect((events.last as MessageDelta).text, '好');
    expect(cursors, ['0', '7']);
  });

  test('丢失回执后同一草稿带原引用和编号重试，确认后相同正文可以再次发送', () async {
    final host = _DelayedHost();
    final room = RoomController(roomId: 'r', backend: host)..loading = false;
    addTearDown(room.dispose);
    addTearDown(host.close);
    final quote = Message(id: 'quote', roomId: 'r', authorId: 'sol', createdAt: DateTime.utc(2026));
    room.replyTo.value = quote;
    Future<void> send() => room.send(body: '继续', mode: SendMode.group, recipients: []);
    final failed = expectLater(send(), throwsA(isA<BackendException>()));
    host.responses.first.completeError(const BackendException('连接中断'));
    await failed;
    final id = host.requests.first.clientMessageId;
    expect(room.byId(id)!.value.state, MessageState.uncertain);
    expect(room.replyTo.value, quote);

    final retry = send();
    expect(host.requests.last.toJson(), host.requests.first.toJson());
    final committed = Message(id: id, roomId: 'r', authorId: userId, replyToId: 'quote',
        createdAt: DateTime.utc(2026), body: '继续', roundId: 'quote', revision: 2);
    host.responses.last.complete(SendReceipt(id: id, message: committed));
    await retry;
    expect(room.count, 1);
    expect(room.byId(id)!.value, same(committed));
    expect(room.replyTo.value, isNull);

    room.replyTo.value = quote;
    final again = send();
    final next = host.requests.last.clientMessageId;
    expect(next, isNot(id));
    host.responses.last.complete(SendReceipt(id: next));
    await again;
    expect(room.count, 2);
  });

  test('较晚的 HTTP 回执和网络错误都保留实时通道已经确认的消息', () async {
    final host = _DelayedHost();
    final room = RoomController(roomId: 'r', backend: host)..loading = false;
    addTearDown(room.dispose);
    addTearDown(host.close);
    for (final httpFailed in [false, true]) {
      final sending = room.send(body: '任务', mode: SendMode.group, recipients: []);
      final id = host.requests.last.clientMessageId;
      final message = Message(id: id, roomId: 'r', authorId: userId,
          createdAt: DateTime.utc(2026), body: '任务', revision: 3);
      room.apply(MessageCreated(message));
      if (httpFailed) {
        host.responses.last.completeError(const BackendException('读取回执超时'));
      } else {
        host.responses.last.complete(SendReceipt(id: id, message: message.copyWith(revision: 1)));
      }
      await sending;
      expect(room.byId(id)!.value, same(message));
    }
  });
}
