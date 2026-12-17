import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';

import '../core/sha256.dart';
import 'backend.dart';
import 'relay.dart';
import '../core/platform.dart';

/// 去哪里检查更新：转发服务器上的 `/updates/v1/`，证书按指纹固定（和经转发连接主机时一样）。
@immutable
class UpdateSource {
  const UpdateSource({required this.server, required this.port, required this.fingerprint});
  final String server;
  final int port;
  final String fingerprint;

  Uri get base => relayOrigin(server, port).resolve('updates/v1/');
  String get label => '${server.contains(':') ? '[$server]' : server}:$port';

  @override
  bool operator ==(Object other) =>
      other is UpdateSource && other.server == server && other.port == port && other.fingerprint == fingerprint;
  @override
  int get hashCode => Object.hash(server, port, fingerprint);
}

/// 新版本里的一个安装包。
@immutable
class UpdateFile {
  const UpdateFile({
    required this.name,
    required this.platform,
    required this.kind,
    required this.size,
    required this.sha256,
    required this.url,
  });

  final String name;

  /// android / windows / linux。
  final String platform;

  /// apk / client-msi / zip / host-msi / deb / host-deb / tar。
  final String kind;
  final int size;
  final String sha256;
  final String url;

  factory UpdateFile.fromJson(Map<String, Object?> j) {
    final name = j['name']! as String;
    final platform = j['platform'] as String? ?? 'other';
    var kind = j['kind'] as String? ?? 'file';
    // Older relays classified every MSI as a host and every DEB as a client.
    if (platform == 'windows' && name.endsWith('-windows-x64.msi')) {
      if (name.startsWith('agents-client-')) kind = 'client-msi';
      if (name.startsWith('agents-host-')) kind = 'host-msi';
    } else if (platform == 'linux' && name.endsWith('_amd64.deb')) {
      if (name.startsWith('agents-client_')) kind = 'deb';
      if (name.startsWith('agents-host_')) kind = 'host-deb';
    }
    return UpdateFile(
      name: name,
      platform: platform,
      kind: kind,
      size: (j['size'] as num?)?.toInt() ?? 0,
      sha256: (j['sha256'] as String? ?? '').toLowerCase(),
      url: j['url'] as String? ?? 'files/$name',
    );
  }
}

/// 更新服务器上发布的最新版本。
@immutable
class UpdateInfo {
  const UpdateInfo({required this.version, this.notes = const [], this.published, this.files = const []});
  final String version;
  final List<String> notes;
  final DateTime? published;
  final List<UpdateFile> files;

  factory UpdateInfo.fromJson(Map<String, Object?> j) => UpdateInfo(
        version: j['version']! as String,
        notes: [for (final n in (j['notes'] as List? ?? const [])) '$n'],
        published: DateTime.tryParse(j['published'] as String? ?? ''),
        files: [
          for (final f in (j['files'] as List? ?? const []))
            if (f is Map && f['name'] is String) UpdateFile.fromJson(f.cast<String, Object?>()),
        ],
      );

  UpdateFile? file(String platform, String kind) =>
      files.where((f) => f.platform == platform && f.kind == kind).firstOrNull;
}

/// 比较版本号（1.12.0 > 1.11.3；`+构建号` 和 `-后缀` 不参与比较）。
int compareVersions(String a, String b) {
  List<int> parts(String v) {
    final core = v.trim().split(RegExp(r'[+-]')).first;
    final nums = [for (final p in core.split('.')) int.tryParse(p) ?? 0];
    while (nums.length < 3) {
      nums.add(0);
    }
    return nums;
  }

  final x = parts(a), y = parts(b);
  for (var i = 0; i < x.length && i < y.length; i++) {
    if (x[i] != y[i]) return x[i].compareTo(y[i]);
  }
  return x.length.compareTo(y.length);
}

BackendException _networkError(Object e) => switch (e) {
      HandshakeException() => const BackendException('更新服务器的证书和记住的不一致，已停止连接'),
      UntrustedRelayCertificate() => const BackendException('更新服务器的证书和记住的不一致，已停止连接'),
      TimeoutException() => const BackendException('连接更新服务器超时', unreachable: true),
      SocketException(:final message, :final osError) =>
        BackendException('连不上更新服务器：${osError?.message ?? message}', unreachable: true),
      HttpException(:final message) => BackendException('更新服务器出错：$message', unreachable: true),
      _ => BackendException('$e'),
    };

/// 读最新版本清单。
Future<UpdateInfo> fetchLatestUpdate(UpdateSource source) async {
  final client = pinnedHttpClient(source.fingerprint)..connectionTimeout = const Duration(seconds: 10);
  try {
    final req = await client.getUrl(source.base.resolve('latest.json'));
    final res = await req.close().timeout(const Duration(seconds: 20));
    final body = await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 20));
    if (res.statusCode == 404) throw const BackendException('更新服务器上还没有发布任何版本', status: 404);
    if (res.statusCode != 200) throw BackendException('更新服务器返回 ${res.statusCode}', status: res.statusCode);
    final json = jsonDecode(body);
    if (json is! Map || json['version'] is! String) throw const BackendException('更新服务器返回的版本清单格式不对');
    return UpdateInfo.fromJson(json.cast<String, Object?>());
  } on BackendException {
    rethrow;
  } on Object catch (e) {
    throw _networkError(e);
  } finally {
    client.close(force: true);
  }
}

/// 文件的 SHA-256（后台 isolate 里边读边算）。
Future<String> sha256OfFile(File file) => Isolate.run(() async {
      final hash = Sha256();
      await for (final chunk in file.openRead()) {
        hash.add(chunk);
      }
      return hexOf(hash.close());
    });

/// 取消下载。
class DownloadCancel {
  bool cancelled = false;
}

/// 下载安装包到 [dir]：支持断点续传（`.part` 文件），下载完核对 SHA-256，不对就删掉重来。
/// 同一个版本已经下载并核对过时直接返回。
Future<File> downloadUpdate(
  UpdateSource source,
  UpdateFile file,
  Directory dir, {
  void Function(int received, int total)? onProgress,
  DownloadCancel? cancel,
  Directory? legacyDirectory,
}) async {
  if (file.name.isEmpty || file.name == '.' || file.name == '..' ||
      file.name.contains(RegExp(r'[\\/:\x00-\x1f]'))) {
    throw const BackendException('更新清单中的安装包文件名无效');
  }
  await dir.create(recursive: true);
  final target = File('${dir.path}${NativePlatform.pathSeparator}${file.name}');
  Future<bool> matches(File candidate) async =>
      await candidate.exists() && await candidate.length() == file.size && await sha256OfFile(candidate) == file.sha256;
  if (await matches(target)) {
    onProgress?.call(file.size, file.size);
    return target;
  }
  // Older Android builds used Dart's temporary directory (usually code_cache).
  if (legacyDirectory != null && legacyDirectory.path != dir.path && !await target.exists()) {
    final previous = File('${legacyDirectory.path}${NativePlatform.pathSeparator}${file.name}');
    try {
      if (await matches(previous)) {
        await previous.rename(target.path);
        onProgress?.call(file.size, file.size);
        return target;
      }
    } on FileSystemException {
      // Android may evict a cache file at any point. Continue with a normal download.
    }
  }
  final part = File('${target.path}.part');
  var have = await part.exists() ? await part.length() : 0;
  if (have >= file.size) {
    await part.delete();
    have = 0;
  }
  final client = pinnedHttpClient(source.fingerprint)..connectionTimeout = const Duration(seconds: 10);
  IOSink? sink;
  try {
    final req = await client.getUrl(source.base.resolve(file.url));
    if (have > 0) req.headers.set(HttpHeaders.rangeHeader, 'bytes=$have-');
    final res = await req.close().timeout(const Duration(seconds: 30));
    if (res.statusCode == HttpStatus.ok) {
      have = 0;
    } else if (res.statusCode != HttpStatus.partialContent) {
      await res.drain<void>();
      throw BackendException('下载失败：更新服务器返回 ${res.statusCode}', status: res.statusCode);
    }
    sink = part.openWrite(mode: have > 0 ? FileMode.append : FileMode.write);
    var received = have;
    onProgress?.call(received, file.size);
    await for (final chunk in res.timeout(const Duration(seconds: 60))) {
      if (cancel?.cancelled ?? false) throw const BackendException('已取消下载');
      sink.add(chunk);
      received += chunk.length;
      onProgress?.call(received, file.size);
    }
    await sink.close();
    sink = null;
  } on BackendException {
    rethrow;
  } on Object catch (e) {
    throw _networkError(e);
  } finally {
    await sink?.close();
    client.close(force: true);
  }
  if (await sha256OfFile(part) != file.sha256) {
    await part.delete();
    throw const BackendException('下载的安装包校验不通过（可能传输出错），请重试');
  }
  if (await target.exists()) await target.delete();
  return part.rename(target.path);
}
