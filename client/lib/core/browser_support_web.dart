import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

import 'browser_support.dart';

const _prefsKey = 'agents.preferences';

String? readBrowserPrefs() => web.window.localStorage.getItem(_prefsKey);
void writeBrowserPrefs(String json) =>
    web.window.localStorage.setItem(_prefsKey, json);

Future<List<BrowserFile>> pickBrowserFiles(int limit) {
  final result = Completer<List<BrowserFile>>();
  final input = web.HTMLInputElement()
    ..type = 'file'
    ..multiple = limit > 1
    ..style.display = 'none';
  void finish(List<BrowserFile> files) {
    if (result.isCompleted) return;
    input.remove();
    result.complete(files);
  }

  input.onchange = ((web.Event event) {
    final selected = input.files;
    finish([
      if (selected != null)
        for (var i = 0; i < selected.length && i < limit; i++)
          if (selected.item(i) case final file?)
            (
              name: file.name,
              size: file.size,
              read: () async =>
                  (await file.arrayBuffer().toDart).toDart.asUint8List(),
            ),
    ]);
  }).toJS;
  input.oncancel = ((web.Event event) => finish(const [])).toJS;
  web.document.body?.appendChild(input);
  input.click();
  return result.future;
}

void saveBrowserFile(String filename, Uint8List bytes) {
  final url = web.URL.createObjectURL(
    web.Blob(
      [bytes.toJS].toJS,
      web.BlobPropertyBag(type: 'application/octet-stream'),
    ),
  );
  final link = web.HTMLAnchorElement()
    ..href = url
    ..download = filename;
  web.document.body?.appendChild(link);
  link.click();
  link.remove();
  Timer(const Duration(seconds: 10), () => web.URL.revokeObjectURL(url));
}

void openBrowserLink(Uri uri) {
  final link = web.HTMLAnchorElement()
    ..href = uri.toString()
    ..target = '_blank'
    ..rel = 'noopener noreferrer';
  web.document.body?.appendChild(link);
  link.click();
  link.remove();
}
