import 'dart:convert';
import 'dart:io';

import '../core/diagnostics.dart';

/// 零第三方依赖的本机偏好持久化（F4）：
/// 使用临时文件 + 原子替换写入 `%APPDATA%\Agents\prefs.json`（Windows）
/// 或 `$XDG_CONFIG_HOME/agents/prefs.json`（Linux）/ `~/Library/Application Support/Agents/prefs.json`（macOS）/
/// 应用私有目录下的 `files/agents/prefs.json`（Android）。
class PrefsStore {
  PrefsStore({File? file, bool? enabled})
      : _file = file ?? _defaultFile(),
        _enabled = enabled ?? (file != null || Platform.environment['FLUTTER_TEST'] != 'true');

  final File? _file;
  final bool _enabled;
  Future<void> _writeQueue = Future<void>.value();

  bool get enabled => _enabled && _file != null;
  String? get path => _file?.path;

  static File? _defaultFile() {
    try {
      if (Platform.isWindows) {
        final appData = Platform.environment['APPDATA'] ?? Platform.environment['LOCALAPPDATA'];
        if (appData == null || appData.isEmpty) return null;
        return File('$appData\\Agents\\prefs.json');
      }
      if (Platform.isAndroid) {
        // 应用私有目录（/data/user/<用户>/<包名>）；系统临时目录就在它下面。
        final data = Directory.systemTemp.parent;
        if (!data.path.contains('/data/')) return null;
        return File('${data.path}/files/agents/prefs.json');
      }
      if (Platform.isIOS) {
        return File('${Directory.systemTemp.parent.path}/Library/Application Support/Agents/prefs.json');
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

  Future<void> write(Map<String, Object?> data) {
    if (!enabled) return Future<void>.value();
    final snapshot = Map<String, Object?>.of(data);
    final next = _writeQueue.then((_) => _writeSerial(snapshot));
    _writeQueue = next.catchError((Object _) {});
    return next;
  }

  Future<void> _writeSerial(Map<String, Object?> data) async {
    final file = _file!;
    File? tmp;
    try {
      final parent = file.parent;
      if (!parent.existsSync()) {
        await parent.create(recursive: true);
      }
      tmp = File('${file.path}.tmp.$pid.${DateTime.now().microsecondsSinceEpoch}');
      final payload = const JsonEncoder.withIndent('  ').convert(data);
      await tmp.writeAsString(payload, flush: true);
      try {
        await tmp.rename(file.path);
      } on FileSystemException {
        if (file.existsSync()) await file.delete();
        await tmp.rename(file.path);
      }
      tmp = null;
    } on Object catch (e) {
      DiagLog.record('prefs.write', e);
      if (tmp != null) {
        try {
          if (tmp.existsSync()) await tmp.delete();
        } on Object {
          // 忽略残留临时文件清理失败
        }
      }
    }
  }
}
