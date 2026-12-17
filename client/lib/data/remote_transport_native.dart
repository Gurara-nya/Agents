import 'dart:io';
import 'dart:typed_data';

import 'relay.dart';
import 'remote_transport.dart';

RemoteTransport createTransport(String? fingerprint) =>
    _NativeTransport(fingerprint);

class _NativeTransport implements RemoteTransport {
  _NativeTransport(String? fingerprint)
    : _http =
          (fingerprint == null
                ? (HttpClient()..connectionTimeout = const Duration(seconds: 8))
                : pinnedHttpClient(fingerprint))
            ..idleTimeout = const Duration(seconds: 90);

  final HttpClient _http;

  @override
  Future<RemoteResponse> request(
    String method,
    Uri uri,
    Map<String, String> headers,
    Uint8List? body,
    Duration timeout,
  ) async {
    final request = await _http.openUrl(method, uri);
    headers.forEach(request.headers.set);
    if (body != null) request.add(body);
    final response = await request.close().timeout(timeout);
    final bytes = await response
        .timeout(timeout)
        .fold<BytesBuilder>(
          BytesBuilder(copy: false),
          (buffer, chunk) => buffer..add(chunk),
        );
    final responseHeaders = <String, String>{};
    response.headers.forEach(
      (name, values) => responseHeaders[name.toLowerCase()] = values.join(', '),
    );
    return (
      status: response.statusCode,
      bytes: bytes.takeBytes(),
      headers: responseHeaders,
    );
  }

  @override
  Future<RemoteSocket> openStream(Uri uri, Map<String, String> headers) async {
    final socket = await WebSocket.connect(
      uri.toString(),
      headers: headers,
      customClient: _http,
    );
    socket.pingInterval = const Duration(seconds: 20);
    return (
      messages: socket,
      close: () async {
        await socket.close(WebSocketStatus.normalClosure);
      },
    );
  }

  @override
  void close() => _http.close(force: true);
}
