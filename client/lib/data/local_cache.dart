import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../core/diagnostics.dart';
import '../core/sha256.dart';
import '../core/platform.dart';

/// 本机缓存里的一条：主机原样返回的正文，加上主机给的内容摘要（下次带着它去问“变了没有”）。
@immutable
class CacheEntry {
  const CacheEntry(this.body, this.hash);
  final Uint8List body;
  final String? hash;
}

/// 打开过的圆桌、历史消息、回合过程和文件预览存在本机：下次先显示本机这份，再向主机核对有没有变化。
///
/// * 每台主机一个目录（按连接地址区分）。条目是主机原样返回的 JSON 正文和它的内容摘要。
/// * 位置：Windows `%LOCALAPPDATA%\Agents\cache`；Android 应用私有目录 `files/agents/cache`；
///   macOS `~/Library/Caches/Agents`；Linux `$XDG_CACHE_HOME/agents`（默认 `~/.cache/agents`）。
/// * 全部主机合计超过 [maxBytes]（默认 1 GB，设置里可改）时，先删最久没用过的条目。
/// * 删除历史连接、解除配对或主机拒绝这台设备时，这台主机的缓存整个删掉。
class LocalCache {
  LocalCache._(this._dir);

  /// 全部主机合计的上限，默认 1 GB（设置里可改）。调小时立刻按新上限清理。
  static int get maxBytes => _maxBytes;
  static int _maxBytes = 1024 * 1024 * 1024;
  static set maxBytes(int value) {
    if (value == _maxBytes || value <= 0) return;
    final shrink = value < _maxBytes;
    _maxBytes = value;
    if (shrink) unawaited(trim());
  }
  static const _magic = [0x41, 0x47, 0x43, 0x31]; // AGC1

  /// 测试用的缓存根目录；设置后才会在测试里读写缓存。
  @visibleForTesting
  static Directory? debugRoot;

  final Directory _dir;
  final Map<String, Future<void>> _writing = {};

  static Directory? get _root {
    final debug = debugRoot;
    if (debug != null) return debug;
    if (NativePlatform.isWeb || NativePlatform.environment['FLUTTER_TEST'] == 'true') return null;
    try {
      final env = NativePlatform.environment;
      if (NativePlatform.isWindows) {
        final local = env['LOCALAPPDATA'] ?? env['APPDATA'];
        return local == null || local.isEmpty ? null : Directory('$local\\Agents\\cache');
      }
      if (NativePlatform.isAndroid) {
        final data = Directory.systemTemp.parent;
        return data.path.contains('/data/') ? Directory('${data.path}/files/agents/cache') : null;
      }
      if (NativePlatform.isIOS) {
        return Directory('${Directory.systemTemp.parent.path}/Library/Caches/Agents');
      }
      final home = env['HOME'];
      if (NativePlatform.isMacOS) return home == null || home.isEmpty ? null : Directory('$home/Library/Caches/Agents');
      final xdg = env['XDG_CACHE_HOME'];
      if (xdg != null && xdg.isNotEmpty) return Directory('$xdg/agents');
      return home == null || home.isEmpty ? null : Directory('$home/.cache/agents');
    } on Object catch (e) {
      DiagLog.record('cache.path', e);
      return null;
    }
  }

  static String _hex(List<int> bytes, int length) =>
      bytes.take(length).map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  static Directory? _hostDir(String identity) {
    final root = _root;
    return root == null ? null : Directory('${root.path}${NativePlatform.pathSeparator}${_hex(sha256(utf8.encode(identity)), 12)}');
  }

  /// 这台主机的缓存；平台没有可写的缓存目录时返回 null（照常联网，只是不缓存）。
  static LocalCache? forHost(String identity) {
    final dir = _hostDir(identity);
    return dir == null ? null : LocalCache._(dir);
  }

  File _file(String key) => File('${_dir.path}${NativePlatform.pathSeparator}${_hex(sha256(utf8.encode(key)), 16)}');

  Future<CacheEntry?> read(String key) async {
    final file = _file(key);
    try {
      final bytes = await file.readAsBytes();
      final entry = _decode(bytes, key);
      if (entry == null) {
        unawaited(_delete(file));
        return null;
      }
      // 按最近使用时间淘汰：读到的条目算“刚用过”。
      unawaited(file.setLastModified(DateTime.now()).catchError((Object _) {}));
      return entry;
    } on PathNotFoundException {
      return null;
    } on FileSystemException catch (e) {
      DiagLog.record('cache.read', e);
      return null;
    }
  }

  static CacheEntry? _decode(Uint8List bytes, String key) {
    if (bytes.length < 8) return null;
    for (var i = 0; i < 4; i++) {
      if (bytes[i] != _magic[i]) return null;
    }
    final metaLength = ByteData.sublistView(bytes, 4, 8).getUint32(0);
    if (8 + metaLength > bytes.length) return null;
    try {
      final meta = jsonDecode(utf8.decode(Uint8List.sublistView(bytes, 8, 8 + metaLength))) as Map;
      if (meta['k'] != key) return null; // 摘要撞车或别的条目：当作没有
      return CacheEntry(Uint8List.sublistView(bytes, 8 + metaLength), meta['h'] as String?);
    } on Object {
      return null;
    }
  }

  /// 写入（同一个键的写入按顺序进行，先写临时文件再改名，写到一半断电也不会留下坏条目）。
  Future<void> write(String key, List<int> body, {String? hash}) {
    final file = _file(key);
    final previous = _writing[file.path] ?? Future<void>.value();
    final next = previous.then((_) => _write(file, key, body, hash));
    _writing[file.path] = next;
    return next.whenComplete(() {
      if (identical(_writing[file.path], next)) _writing.remove(file.path);
    });
  }

  Future<void> _write(File file, String key, List<int> body, String? hash) async {
    final meta = utf8.encode(jsonEncode({'k': key, 'h': ?hash}));
    final header = Uint8List(8)
      ..setRange(0, 4, _magic)
      ..buffer.asByteData().setUint32(4, meta.length);
    final tmp = File('${file.path}.$pid.${DateTime.now().microsecondsSinceEpoch}.tmp');
    try {
      await _dir.create(recursive: true);
      final sink = tmp.openWrite();
      sink
        ..add(header)
        ..add(meta)
        ..add(body);
      await sink.close();
      try {
        await tmp.rename(file.path);
      } on FileSystemException {
        await _delete(file);
        await tmp.rename(file.path);
      }
      _Budget.added(8 + meta.length + body.length);
    } on Object catch (e) {
      DiagLog.record('cache.write', e);
      await _delete(tmp);
    }
  }

  Future<void> remove(String key) => _delete(_file(key));

  static Future<void> _delete(File file) async {
    try {
      await file.delete();
    } on Object {
      // 已经不在了
    }
  }

  /// 删除一台主机的全部缓存。
  static Future<void> forgetHost(String identity) async {
    final dir = _hostDir(identity);
    if (dir == null) return;
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } on Object catch (e) {
      DiagLog.record('cache.forget', e);
    }
    _Budget.reset();
  }

  /// 全部主机的缓存合计占用（字节）。
  static Future<int> totalBytes() async {
    final root = _root;
    if (root == null) return 0;
    var total = 0;
    try {
      await for (final f in root.list(recursive: true, followLinks: false)) {
        if (f is File) total += (await f.stat()).size;
      }
    } on Object {
      // 目录还不存在
    }
    return total;
  }

  static Future<void> clearAll() async {
    final root = _root;
    if (root == null) return;
    try {
      if (await root.exists()) await root.delete(recursive: true);
    } on Object catch (e) {
      DiagLog.record('cache.clear', e);
    }
    _Budget.reset();
  }

  /// 超过上限时删到 80%，最久没用的先删。
  @visibleForTesting
  static Future<void> trim({int? limit}) async {
    final max = limit ?? _maxBytes;
    final root = _root;
    if (root == null) return;
    final files = <(File, FileStat)>[];
    try {
      await for (final f in root.list(recursive: true, followLinks: false)) {
        if (f is File) files.add((f, await f.stat()));
      }
    } on Object {
      return;
    }
    var total = files.fold<int>(0, (a, f) => a + f.$2.size);
    _Budget.known(total);
    if (total <= max) return;
    files.sort((a, b) => a.$2.modified.compareTo(b.$2.modified));
    for (final (file, stat) in files) {
      if (total <= max * 0.8) break;
      await _delete(file);
      total -= stat.size;
    }
    _Budget.known(total);
  }
}

/// 粗略记账：启动后第一次写入时盘点一次，之后累加；估计超限时再真正盘点并清理。
abstract final class _Budget {
  static int? _total;
  static bool _trimming = false;

  static void known(int total) => _total = total;
  static void reset() => _total = null;

  static void added(int bytes) {
    final total = _total;
    if (total == null) {
      _total = 0;
      unawaited(_check());
      return;
    }
    _total = total + bytes;
    if (_total! > LocalCache.maxBytes) unawaited(_check());
  }

  static Future<void> _check() async {
    if (_trimming) return;
    _trimming = true;
    try {
      await LocalCache.trim();
    } finally {
      _trimming = false;
    }
  }
}
