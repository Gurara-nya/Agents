import 'dart:convert';
import 'dart:io';

import '../core/diagnostics.dart';

/// 零第三方依赖的本机偏好持久化（F4）：
/// 使用临时文件 + 原子替换写入 `%APPDATA%\Agents\prefs.json`（Windows）
/// 或 `$XDG_CONFIG_HOME/agents/prefs.json`（Linux）/ `~/Library/Application Support/Agents/prefs.json`（macOS）。
class PrefsStore {
  PrefsStore({File? file, bool? enabled})
      : _file = file ?? _defaultFile(),
        _enabled = enabled ?? (file != null || Platform.environment['FLUTTER_TEST'] != 'true');

  final File? _file;
  final bool _enabled;

  bool get enabled => _enabled && _file != null;
  String? get path => _file?.path;

  static File? _defaultFile() {
    try {
      if (Platform.isWindows) {
        final appData = Platform.environment['APPDATA'] ?? Platform.environment['LOCALAPPDATA'];
        if (appData == null || appData.isEmpty) return null;
        return File('$appData\\Agents\\prefs.json');
      }
      if (Platform.isMacOS) {
        final home = Platform.environment['HOME'];
        if (home == null || home.isEmpty) return null;
        return File('$home/Library/Application Support/Agents/prefs.json');
      }
      final xdg = Platform.environment['XDG_CONFIG_HOME'];
      final base = (xdg != null && xdg.isNotEmpty)
          ? xdg
          : (Platform.environment['HOME'] != null ? '${Platform.environment['HOME']}/.config' : null);
      if (base == null || base.isEmpty) return null;
      return File('$base/agents/prefs.json');
    } on Object catch (e) {
      DiagLog.record('prefs.path', e);
      return null;
    }
  }

  Map<String, Object?> readSync() {
    if (!enabled) return const {};
    final file = _file!;
    try {
      if (!file.existsSync()) return const {};
      final raw = file.readAsStringSync();
      if (raw.trim().isEmpty) return const {};
      final decoded = jsonDecode(raw);
      return decoded is Map ? decoded.cast<String, Object?>() : const {};
    } on Object catch (e) {
      DiagLog.record('prefs.read', e);
      return const {};
    }
  }

  Future<void> write(Map<String, Object?> data) async {
    if (!enabled) return;
    final file = _file!;
    try {
      final parent = file.parent;
      if (!parent.existsSync()) {
        await parent.create(recursive: true);
      }
      final tmp = File('${file.path}.tmp.$pid.${DateTime.now().microsecondsSinceEpoch}');
      final payload = const JsonEncoder.withIndent('  ').convert(data);
      await tmp.writeAsString(payload, flush: true);
      try {
        await tmp.rename(file.path);
      } on FileSystemException {
        if (file.existsSync()) await file.delete();
        await tmp.rename(file.path);
      }
    } on Object catch (e) {
      DiagLog.record('prefs.write', e);
    }
  }
}
