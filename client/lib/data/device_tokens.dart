import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../core/diagnostics.dart';
import '../core/platform.dart';

/// 设备令牌按主机地址保存，历史连接靠它「直接登录」。
///
/// * Windows：系统凭据管理器（原生通道 `agents/window`）。
/// * Android 和 iOS：使用系统 Keystore 或 Keychain，仅限本机（同一通道）。
/// * Linux / macOS：用户配置目录下的 `device-tokens.json`，权限 600（只有本人可读写）。
abstract final class DeviceTokens {
  static const _channel = MethodChannel('agents/window');

  /// 测试用的内存存储；设置后不再碰原生通道和文件。
  @visibleForTesting
  static Map<String, String>? debugMemory;

  static Future<String?> load(String host) async {
    final memory = debugMemory;
    if (memory != null) return memory[host];
    if (hasNativeBridge) {
      final value = await _channel.invokeMethod<String>('loadDeviceToken', {'host': host});
      return value == null || value.isEmpty ? null : value;
    }
    return (await _FileTokens.read())[host];
  }

  static Future<bool> has(String host) async {
    try {
      return (await load(host))?.isNotEmpty == true;
    } on Object catch (e) {
      DiagLog.record('device.tokens.load', e);
      return false;
    }
  }

  static Future<void> save(String host, String token) async {
    final memory = debugMemory;
    if (memory != null) {
      memory[host] = token;
      return;
    }
    if (hasNativeBridge) {
      await _channel.invokeMethod<void>('saveDeviceToken', {'host': host, 'token': token});
      return;
    }
    await _FileTokens.write((await _FileTokens.read())..[host] = token);
  }

  static Future<void> forget(String host) async {
    final memory = debugMemory;
    if (memory != null) {
      memory.remove(host);
      return;
    }
    if (hasNativeBridge) {
      await _channel.invokeMethod<void>('forgetDeviceToken', {'host': host});
      return;
    }
    final all = await _FileTokens.read();
    if (all.remove(host) != null) await _FileTokens.write(all);
  }
}

/// 没有原生凭据通道的平台：配置目录里的小文件，写入前先收紧权限再原子替换。
abstract final class _FileTokens {
  static File? get _file {
    if (NativePlatform.environment['FLUTTER_TEST'] == 'true') return null;
    final home = NativePlatform.environment['HOME'];
    if (NativePlatform.isMacOS) {
      return home == null || home.isEmpty ? null : File('$home/Library/Application Support/Agents/device-tokens.json');
    }
    final xdg = NativePlatform.environment['XDG_CONFIG_HOME'];
    final base = xdg != null && xdg.isNotEmpty ? xdg : (home != null && home.isNotEmpty ? '$home/.config' : null);
    return base == null ? null : File('$base/agents/device-tokens.json');
  }

  static Future<Map<String, String>> read() async {
    final file = _file;
    if (file == null) return {};
    try {
      if (!await file.exists()) return {};
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return {};
      return {
        for (final e in decoded.entries)
          if (e.key is String && e.value is String) e.key as String: e.value as String,
      };
    } on Object catch (e) {
      DiagLog.record('device.tokens.read', e);
      return {};
    }
  }

  static Future<void> write(Map<String, String> tokens) async {
    final file = _file;
    if (file == null) return;
    await file.parent.create(recursive: true);
    final staged = File('${file.path}.tmp.$pid');
    await staged.writeAsString('');
    if (!NativePlatform.isWindows) await Process.run('chmod', ['600', staged.path]);
    await staged.writeAsString(jsonEncode(tokens), flush: true);
    await staged.rename(file.path);
  }
}
