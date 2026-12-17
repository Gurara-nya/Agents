import 'dart:async';
import 'dart:typed_data';

import 'package:http/browser_client.dart';
import 'package:http/http.dart' as http;
import 'package:web_socket_channel/web_socket_channel.dart';

import 'backend.dart';
import 'remote_transport.dart';

RemoteTransport createTransport(String? fingerprint) => _BrowserTransport();

class _BrowserTransport implements RemoteTransport {
  final _http = BrowserClient();
  bool _closed = false;

  void _requireSameOrigin(Uri uri) {
    if (uri.origin != Uri.base.origin) {
      throw const BackendException('请从本网页的入口连接主机');
    }
  }

  @override
  Future<RemoteResponse> request(
    String method,
    Uri uri,
    Map<String, String> headers,
    Uint8List? body,
    Duration timeout,
  ) async {
    _requireSameOrigin(uri);
    final cancelled = Completer<void>();
    final request =
        http.AbortableRequest(method, uri, abortTrigger: cancelled.future)
          ..followRedirects = false
          ..headers.addAll(headers);
    if (body != null) request.bodyBytes = body;
    try {
      final response = await _http
          .send(request)
          .then(http.Response.fromStream)
          .timeout(timeout);
      return (
        status: response.statusCode,
        bytes: response.bodyBytes,
        headers: response.headers,
      );
    } on TimeoutException {
      cancelled.complete();
      rethrow;
    } on http.ClientException {
      throw const BackendException('网页暂时连不上 Agents 服务', unreachable: true);
    }
  }

  @override
  Future<RemoteSocket> openStream(Uri uri, Map<String, String> headers) async {
    _requireSameOrigin(
      uri.replace(scheme: uri.scheme == 'wss' ? 'https' : 'http'),
    );
    if (_closed) throw const BackendException('连接已关闭');
    final socket = WebSocketChannel.connect(uri);
    try {
      await socket.ready.timeout(const Duration(seconds: 10));
    } on Object {
      unawaited(socket.sink.close());
      rethrow;
    }
    return (
      messages: socket.stream,
      close: () async {
        await socket.sink.close();
      },
    );
  }

  @override
  void close() {
    _closed = true;
    _http.close();
  }
}
