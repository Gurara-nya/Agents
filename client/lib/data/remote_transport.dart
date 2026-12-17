import 'dart:typed_data';

import 'remote_transport_native.dart'
    if (dart.library.js_interop) 'remote_transport_browser.dart'
    as platform;

typedef RemoteResponse = ({
  int status,
  Uint8List bytes,
  Map<String, String> headers,
});
typedef RemoteSocket = ({
  Stream<dynamic> messages,
  Future<void> Function() close,
});

abstract interface class RemoteTransport {
  factory RemoteTransport(String? fingerprint) =>
      platform.createTransport(fingerprint);

  Future<RemoteResponse> request(
    String method,
    Uri uri,
    Map<String, String> headers,
    Uint8List? body,
    Duration timeout,
  );

  Future<RemoteSocket> openStream(Uri uri, Map<String, String> headers);

  void close();
}
