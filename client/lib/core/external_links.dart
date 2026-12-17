import 'dart:io' show Process;

import 'package:flutter/services.dart';

import 'browser_support.dart';
import 'platform.dart';

Uri? externalWebUri(String raw) {
  if (RegExp(r'[\x00-\x1F\x7F]').hasMatch(raw)) return null;
  final uri = Uri.tryParse(raw.trim());
  if (uri == null ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty) {
    return null;
  }
  return uri;
}

Future<bool> openExternalLink(Uri uri) async {
  final address = externalWebUri(uri.toString());
  if (address == null) return false;
  try {
    if (NativePlatform.isWeb) {
      openBrowserLink(address);
      return true;
    }
    if (hasNativeBridge) {
      return await const MethodChannel(
            'agents/window',
          ).invokeMethod<bool>('openUrl', {'url': address.toString()}) ??
          false;
    }
    final result = await Process.run(
      NativePlatform.isMacOS ? 'open' : 'xdg-open',
      [address.toString()],
    );
    return result.exitCode == 0;
  } on Object {
    return false;
  }
}
