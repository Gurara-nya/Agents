import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../core/sha256.dart';
import 'backend.dart';

/// 经转发服务器（agents_relay.py）连接主机：服务器用自签证书，客户端按证书指纹核对，
/// 每个请求带上转发密钥（X-Relay-Key）。访问某台主机的地址是 `https://服务器:端口/h/<主机编号>/`。
const relayKeyHeader = 'X-Relay-Key';

/// 转发服务器上登记过的一台主机。
class RelayHost {
  const RelayHost({required this.id, required this.name, this.alias = '', this.version = '', this.online = false, this.lastSeen});

  final String id;
  final String alias;
  String get displayId => alias.isEmpty ? id : alias;
  final String name;
  final String version;
  final bool online;
  final DateTime? lastSeen;

  factory RelayHost.fromJson(Map<String, Object?> j) => RelayHost(
        id: j['id'] as String? ?? '',
        alias: j['hostAlias'] as String? ?? '',
        name: (j['name'] as String?)?.trim().isNotEmpty == true ? j['name'] as String : (j['id'] as String? ?? ''),
        version: j['version'] as String? ?? '',
        online: j['online'] == true,
        lastSeen: j['lastSeen'] is String ? DateTime.tryParse(j['lastSeen'] as String) : null,
      );
}

/// 第一次连接（或证书变了）时，服务器出示的证书指纹；用户核对后才信任。
class UntrustedRelayCertificate implements Exception {
  const UntrustedRelayCertificate(this.fingerprint, {this.pinned = ''});

  /// 这次看到的指纹。
  final String fingerprint;

  /// 之前记住的指纹（空表示第一次连接）。
  final String pinned;

  bool get changed => pinned.isNotEmpty;

  @override
  String toString() => changed ? '转发服务器的证书指纹变了' : '第一次连接这台转发服务器，需要核对证书指纹';
}

/// 只认 [fingerprint] 这一张证书的 HttpClient。系统根证书一律不信任，所以每次握手都要过指纹核对。
/// [seen] 收到服务器出示的指纹（核对前），用于第一次连接时展示给用户。
HttpClient pinnedHttpClient(String fingerprint, {void Function(String fingerprint)? seen}) {
  return HttpClient(context: SecurityContext(withTrustedRoots: false))
    ..connectionTimeout = const Duration(seconds: 8)
    ..badCertificateCallback = (cert, host, port) {
      final actual = fingerprintOf(cert.der);
      seen?.call(actual);
      return fingerprint.isNotEmpty && actual == fingerprint;
    };
}

/// 转发服务器的地址（不含主机编号）。
Uri relayOrigin(String server, int port) => Uri(scheme: 'https', host: server, port: port, path: '/');

/// 某台主机经转发服务器的地址，也是这台主机的设备令牌的保存键。
String relayHostUrl(String server, int port, String hostId) =>
    Uri(scheme: 'https', host: server, port: port, path: '/h/$hostId/').toString();

/// 从主机地址里拆出转发服务器和主机编号；不是经转发的地址时返回 null。
({String server, int port, String hostId})? parseRelayHostUrl(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || uri.scheme != 'https') return null;
  final match = RegExp(r'^/h/([a-z0-9]{6,32})/$').firstMatch(uri.path);
  if (match == null) return null;
  return (server: uri.host, port: uri.port, hostId: match.group(1)!);
}

/// 转发密钥在系统凭据里的保存键（和设备令牌放在一起）。
String relayKeyStorageKey(String server, int port) => 'relaykey:${relayOrigin(server, port)}';

/// 列出转发服务器上的主机（在线的在前）。
///
/// [fingerprint] 为空表示第一次连接：会抛出 [UntrustedRelayCertificate] 带上服务器的指纹，由用户核对后再带着它重试。
Future<List<RelayHost>> fetchRelayHosts({
  required String server,
  required int port,
  required String key,
  required String fingerprint,
}) => _queryRelay(server, port, key, fingerprint);

Future<RelayHost> resolveRelayCode({
  required String server,
  required int port,
  required String key,
  required String fingerprint,
  required String code,
}) async {
  final matches = await _queryRelay(server, port, key, fingerprint, code: code);
  return matches.single;
}

Future<List<RelayHost>> _queryRelay(String server, int port, String key, String fingerprint, {String? code}) async {
  String? seen;
  final client = pinnedHttpClient(fingerprint, seen: (f) => seen = f);
  final uri = relayOrigin(server, port).resolve(code == null ? 'relay/v1/hosts' : 'relay/v1/resolve');
  try {
    final req = await client.openUrl(code == null ? 'GET' : 'POST', uri).timeout(const Duration(seconds: 10));
    req.followRedirects = false;
    if (code != null) {
      req.contentLength = 0;
      req.headers.set('X-Relay-Pair-Code', code);
    }
    req.headers.set(relayKeyHeader, key);
    req.headers.set(HttpHeaders.acceptHeader, 'application/json');
    final res = await req.close().timeout(const Duration(seconds: 10));
    final text = await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 10));
    Object? body;
    try {
      body = jsonDecode(text);
    } on FormatException {
      body = null;
    }
    if (res.statusCode == HttpStatus.unauthorized) {
      throw const BackendException('转发密钥不对：和服务器上 agents_relay.py info 显示的密钥核对', status: 401, code: 'relay_key');
    }
    if (code != null) {
      if (body is Map && res.statusCode == HttpStatus.ok && body['id'] is String &&
          RegExp(r'^[a-z0-9]{6,32}$').hasMatch(body['id'] as String)) {
        return [RelayHost.fromJson(body.cast<String, Object?>())];
      }
      if (body is Map && body['error'] is String && body['code'] != 'route_not_found') {
        throw BackendException(body['error'] as String, status: res.statusCode, code: body['code'] as String?);
      }
      throw const BackendException('此转发服务器暂不支持按配对码连接，请清空配对码后查找主机');
    }
    if (res.statusCode != HttpStatus.ok || body is! Map || body['hosts'] is! List) {
      throw BackendException('这个地址不像 Agents 转发服务器（HTTP ${res.statusCode}）');
    }
    return [
      for (final h in body['hosts'] as List)
        if (h is Map) RelayHost.fromJson(h.cast<String, Object?>()),
    ].where((h) => h.id.isNotEmpty).toList();
  } on HandshakeException {
    final actual = seen;
    if (actual != null && actual != fingerprint) throw UntrustedRelayCertificate(actual, pinned: fingerprint);
    throw const BackendException('和转发服务器的 TLS 握手失败');
  } on SocketException catch (e) {
    throw BackendException('连不上转发服务器 ${uri.host}:${uri.port}：${e.osError?.message ?? e.message}');
  } on TimeoutException {
    throw BackendException('连接转发服务器 ${uri.host}:${uri.port} 超时：检查地址、端口和服务器防火墙');
  } finally {
    client.close(force: true);
  }
}
