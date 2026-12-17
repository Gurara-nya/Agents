import 'dart:typed_data';

import 'browser_support.dart';

String? readBrowserPrefs() => null;
void writeBrowserPrefs(String json) {}
Future<List<BrowserFile>> pickBrowserFiles(int limit) async => const [];
void saveBrowserFile(String filename, Uint8List bytes) {}
void openBrowserLink(Uri uri) {}
