import 'dart:typed_data';

export 'browser_support_native.dart'
    if (dart.library.js_interop) 'browser_support_web.dart';

typedef BrowserFile = ({
  String name,
  int size,
  Future<Uint8List> Function() read,
});
