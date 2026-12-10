/// 历史连接：客户端记住的每一台主机（本机、经服务器转发的远程主机……）。
///
/// 这里只保存地址、名称和上次连接的信息；设备令牌按地址保存在系统凭据里
/// （Windows 凭据管理器、Android Keystore，其他平台为仅本人可读的文件），见 `DeviceTokens`。
library;

/// 客户端允许走明文 HTTP 的本机回环地址。
bool isLoopbackHost(String host) => const {'127.0.0.1', 'localhost', '::1'}.contains(host.toLowerCase());

/// 一条历史连接。
class SavedConnection {
  const SavedConnection({
    required this.url,
    this.name = '',
    this.hostName = '',
    this.hostVersion = '',
    this.lastUsed,
    this.relayFingerprint = '',
  });

  /// 规范化后的主机地址（带结尾斜杠），也是设备令牌的保存键。
  final String url;

  /// 用户起的名字，例如「家里电脑（经服务器）」。
  final String name;

  /// 上次连接时主机报告的电脑名和版本。
  final String hostName;
  final String hostVersion;
  final DateTime? lastUsed;

  /// 经转发服务器的连接：服务器证书指纹（转发密钥保存在系统凭据里）。直连时为空。
  final String relayFingerprint;

  Uri get uri => Uri.parse(url);
  bool get isLocal => isLoopbackHost(uri.host);
  bool get viaRelay => relayFingerprint.isNotEmpty;

  /// 经转发时的转发服务器「地址:端口」。
  String get relayAddress {
    final u = uri;
    return '${u.host.contains(':') ? '[${u.host}]' : u.host}:${u.port}';
  }

  /// 列表里显示的标题：有名字用名字，否则「这台电脑」或域名。
  String get title => name.isNotEmpty ? name : (isLocal ? '这台电脑' : uri.host);

  /// 省略默认端口的地址，例如 `agents.example.com`、`127.0.0.1:18820`。
  String get address => viaRelay ? '经 $relayAddress' : displayAddress(uri);

  SavedConnection copyWith({String? name, String? hostName, String? hostVersion, DateTime? lastUsed}) =>
      SavedConnection(
        url: url,
        name: name ?? this.name,
        hostName: hostName ?? this.hostName,
        hostVersion: hostVersion ?? this.hostVersion,
        lastUsed: lastUsed ?? this.lastUsed,
        relayFingerprint: relayFingerprint,
      );

  Map<String, Object?> toJson() => {
        'url': url,
        if (name.isNotEmpty) 'name': name,
        if (hostName.isNotEmpty) 'hostName': hostName,
        if (hostVersion.isNotEmpty) 'hostVersion': hostVersion,
        if (lastUsed != null) 'lastUsed': lastUsed!.toUtc().toIso8601String(),
        if (relayFingerprint.isNotEmpty) 'relayFingerprint': relayFingerprint,
      };

  static SavedConnection? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final url = raw['url'];
    if (url is! String || url.trim().isEmpty || Uri.tryParse(url.trim())?.host.isEmpty != false) return null;
    String text(String key) => raw[key] is String ? (raw[key] as String).trim() : '';
    return SavedConnection(
      url: url.trim(),
      name: text('name'),
      hostName: text('hostName'),
      hostVersion: text('hostVersion'),
      lastUsed: raw['lastUsed'] is String ? DateTime.tryParse(raw['lastUsed'] as String) : null,
      relayFingerprint: text('relayFingerprint'),
    );
  }
}

String displayAddress(Uri uri) {
  final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
  final defaultPort = uri.scheme == 'https' ? 443 : 80;
  final port = uri.hasPort && uri.port != defaultPort ? ':${uri.port}' : '';
  final path = uri.path == '/' || uri.path.isEmpty ? '' : uri.path.replaceFirst(RegExp(r'/$'), '');
  final scheme = uri.scheme == (isLoopbackHost(uri.host) ? 'http' : 'https') ? '' : '${uri.scheme}://';
  return '$scheme$host$port$path';
}

/// 连接表单里「地址」一栏的内容。可以只填域名或 IP，也可以直接粘贴完整网址。
class HostAddress {
  const HostAddress({required this.host, this.port, this.scheme, this.path = '/'});

  final String host;

  /// 地址里自带的端口（例如粘贴了 `https://a.example.com:8443`）。
  final int? port;

  /// 地址里写明的协议；没写时本机用 http，其他用 https。
  final String? scheme;
  final String path;

  bool get local => isLoopbackHost(host);
  String get effectiveScheme => scheme ?? (local ? 'http' : 'https');

  /// 没填端口时的默认值：本机 18820，远程 HTTPS 443。
  int get defaultPort => port ?? (local ? 18820 : (effectiveScheme == 'http' ? 80 : 443));

  /// 地址栏里规范后的写法（去掉端口，协议和默认推断一致时也去掉）。
  String get display {
    final h = host.contains(':') ? '[$host]' : host;
    final s = scheme != null && scheme != (local ? 'http' : 'https') ? '$scheme://' : '';
    return '$s$h${path == '/' ? '' : path.replaceFirst(RegExp(r'/$'), '')}';
  }

  /// 最终的主机地址；[portText] 是「端口」一栏，空着就用地址里的或默认端口。
  String? url(String portText) {
    final typed = portText.trim();
    final p = typed.isEmpty ? defaultPort : int.tryParse(typed);
    if (p == null || p < 1 || p > 65535) return null;
    final base = path.endsWith('/') ? path : '$path/';
    return Uri(scheme: effectiveScheme, host: host, port: p, path: base).toString();
  }

  /// 解析：`agents.example.com`、`203.0.113.8:8443`、`https://a.example.com/base`、`[::1]:18820`、`::1`。
  static HostAddress? parse(String raw) {
    var text = raw.trim();
    if (text.isEmpty) return null;
    String? scheme;
    final m = RegExp(r'^([A-Za-z][A-Za-z0-9+.-]*)://').firstMatch(text);
    if (m != null) {
      scheme = m.group(1)!.toLowerCase();
      if (scheme != 'http' && scheme != 'https') return null;
      text = text.substring(m.end);
    }
    var path = '/';
    final slash = text.indexOf('/');
    if (slash >= 0) {
      path = text.substring(slash).split(RegExp(r'[?#]')).first;
      text = text.substring(0, slash);
    }
    if (text.isEmpty || text.contains('@') || text.contains(RegExp(r'\s'))) return null;
    String host;
    int? port;
    if (text.startsWith('[')) {
      final end = text.indexOf(']');
      if (end < 0) return null;
      host = text.substring(1, end);
      final rest = text.substring(end + 1);
      if (rest.isNotEmpty) {
        if (!rest.startsWith(':')) return null;
        port = int.tryParse(rest.substring(1));
        if (port == null) return null;
      }
    } else if (':'.allMatches(text).length == 1) {
      final i = text.indexOf(':');
      host = text.substring(0, i);
      port = int.tryParse(text.substring(i + 1));
      if (port == null) return null;
    } else {
      host = text;
    }
    if (host.isEmpty || (port != null && (port < 1 || port > 65535))) return null;
    return HostAddress(host: host.toLowerCase(), port: port, scheme: scheme, path: path.isEmpty ? '/' : path);
  }
}
