import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../core/diagnostics.dart';
import '../core/version.dart';
import '../data/backend.dart';
import '../data/relay.dart';
import '../data/remote_backend.dart';
import '../data/updates.dart';
import 'settings.dart';
import '../core/platform.dart';

enum UpdateStage { idle, checking, upToDate, available, downloading, downloaded, failed }

/// 检查更新与安装：版本清单和安装包放在转发服务器上。
///
/// 更新服务器按顺序找：设置里手动填的 → 当前主机告诉的（主机连着转发服务器时）→
/// 正经转发服务器连着的这一台 → 历史连接里的转发服务器。证书都按指纹固定。
///
/// * 安卓：下载 APK，交给系统安装程序（第一次需要允许“安装未知应用”）；
/// * Windows：优先安装客户端 MSI，旧来源可供便携版使用 ZIP。
/// * Ubuntu：交给软件安装器，并提供相同文件的 APT 命令。
class UpdateController extends ChangeNotifier {
  UpdateController({required this.settings, required this.backend, this.platform});

  final AppSettings settings;
  final RoomBackend? Function() backend;

  /// 测试用：当作哪个平台（android / windows / linux）。
  final String? platform;

  static const _channel = MethodChannel('agents/window');
  static const checkEvery = Duration(hours: 12);

  UpdateStage stage = UpdateStage.idle;
  UpdateInfo? latest;
  UpdateSource? checkedFrom;
  String? error;
  int received = 0;
  int total = 0;
  File? downloaded;
  UpdateFile? downloading;
  DateTime? lastCheck;
  DownloadCancel? _cancel;
  Timer? _timer;
  bool _disposed = false;
  bool openingInstaller = false;

  String get _platform => platform ?? NativePlatform.operatingSystem;

  bool get installed {
    final exe = NativePlatform.resolvedExecutable;
    if (_platform == 'windows') {
      final local = NativePlatform.environment['LOCALAPPDATA'];
      return local != null && exe.toLowerCase() == '$local\\Programs\\AgentsClient\\agents_client.exe'.toLowerCase();
    }
    return _platform == 'linux' && exe == '/opt/agents/agents_client';
  }

  String? get installationLabel => switch (_platform) {
        'windows' => installed ? 'Windows 安装版 · MSI' : 'Windows 便携版',
        'linux' => installed ? 'Ubuntu 安装版 · DEB' : 'Linux 便携版',
        _ => null,
      };

  bool get canInstallCurrent => !installed && latest != null && compareVersions(latest!.version, kClientVersion) == 0 &&
      (package?.kind == 'client-msi' || package?.kind == 'deb');

  String? get aptCommand {
    final path = downloaded?.absolute.path;
    if (path == null || !{'deb', 'host-deb'}.contains(downloading?.kind)) return null;
    final quoted = path.replaceAll("'", "'\"'\"'");
    return "sudo apt install '$quoted'";
  }

  /// 这台设备的客户端安装包。
  UpdateFile? get package => switch (_platform) {
        'android' => latest?.file('android', 'apk'),
        'windows' => latest?.file('windows', 'client-msi') ?? (installed ? null : latest?.file('windows', 'zip')),
        'linux' => latest?.file('linux', 'deb') ?? (installed ? null : latest?.file('linux', 'tar')),
        _ => null,
      };

  UpdateFile? get hostPackage => switch (_platform) {
        'windows' => latest?.file('windows', 'host-msi'),
        'linux' => latest?.file('linux', 'host-deb'),
        _ => null,
      };

  bool get hasNewer => latest != null && compareVersions(latest!.version, kClientVersion) > 0;
  double get progress => total <= 0 ? 0 : (received / total).clamp(0.0, 1.0);

  /// 去哪里检查更新；还不知道时为 null。
  UpdateSource? get source {
    final manual = settings.updateServer.trim();
    final pin = settings.updateFingerprint.trim();
    if (manual.isNotEmpty && pin.isNotEmpty) {
      final m = RegExp(r'^\[?([^\]]+?)\]?(?::(\d+))?$').firstMatch(manual);
      if (m != null) return UpdateSource(server: m.group(1)!, port: int.tryParse(m.group(2) ?? '') ?? 18900, fingerprint: pin);
    }
    final b = backend();
    if (b is RemoteBackend) {
      final hint = b.updateHint;
      if (hint != null) return hint;
      final relay = b.viaRelay && b.relayPin != null ? parseRelayHostUrl(b.base.toString()) : null;
      if (relay != null) return UpdateSource(server: relay.server, port: relay.port, fingerprint: b.relayPin!);
    }
    for (final c in settings.connections) {
      final relay = c.viaRelay ? parseRelayHostUrl(c.url) : null;
      if (relay != null) return UpdateSource(server: relay.server, port: relay.port, fingerprint: c.relayFingerprint);
    }
    return null;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// 打开应用后自动检查（设置里可以关掉），之后每 12 小时一次。
  void start() {
    _timer?.cancel();
    if (!settings.autoCheckUpdates) return;
    _timer = Timer(const Duration(seconds: 8), () {
      unawaited(check(quiet: true));
      _timer = Timer.periodic(checkEvery, (_) => unawaited(check(quiet: true)));
    });
  }

  /// 检查有没有新版本。[quiet] 为 true 时（自动检查）出错不显示。
  Future<void> check({bool quiet = false}) async {
    if (stage == UpdateStage.checking || stage == UpdateStage.downloading) return;
    final src = source;
    if (src == null) {
      if (!quiet) {
        stage = UpdateStage.failed;
        error = '还不知道去哪里检查更新：经转发服务器连过一次主机，或在下面填写更新服务器';
        _notify();
      }
      return;
    }
    final before = stage;
    stage = UpdateStage.checking;
    error = null;
    _notify();
    try {
      final info = await fetchLatestUpdate(src);
      if (_disposed) return;
      latest = info;
      checkedFrom = src;
      lastCheck = DateTime.now();
      final same = downloaded != null && downloading?.name == package?.name && downloading?.sha256 == package?.sha256;
      stage = !hasNewer && !canInstallCurrent
          ? UpdateStage.upToDate
          : same
              ? UpdateStage.downloaded
              : UpdateStage.available;
    } on BackendException catch (e) {
      DiagLog.record('update.check', e);
      if (_disposed) return;
      if (quiet) {
        stage = before == UpdateStage.checking ? UpdateStage.idle : before;
      } else {
        stage = UpdateStage.failed;
        error = e.message;
      }
    }
    _notify();
  }

  Future<Directory> _downloadDir() async {
    if (_platform == 'android') {
      final path = await _channel.invokeMethod<String>('getUpdateDirectory');
      if (path == null || path.isEmpty) throw const BackendException('无法取得 Android 更新目录');
      return Directory(path);
    }
    final env = NativePlatform.environment;
    if (NativePlatform.isWindows) {
      final local = env['LOCALAPPDATA'] ?? env['APPDATA'] ?? Directory.systemTemp.path;
      return Directory('$local\\Agents\\updates');
    }
    if (NativePlatform.isLinux) {
      try {
        final result = await Process.run('xdg-user-dir', ['DOWNLOAD']);
        final location = result.stdout.toString().trim();
        if (result.exitCode == 0 && location.startsWith('/')) return Directory(location);
      } on ProcessException {
        // Minimal desktops can omit xdg-user-dirs.
      }
    }
    final userDir = env['HOME'];
    return userDir == null ? Directory('${Directory.systemTemp.path}/agents-updates') : Directory('$userDir/Downloads');
  }

  /// [host] 为 true 时下载本平台的主机安装包。
  Future<void> download({bool host = false}) async {
    final src = checkedFrom ?? source;
    final file = host ? hostPackage : package;
    if (src == null || file == null || stage == UpdateStage.downloading) return;
    _cancel = DownloadCancel();
    downloaded = null;
    downloading = file;
    received = 0;
    total = file.size;
    stage = UpdateStage.downloading;
    error = null;
    _notify();
    var lastTick = DateTime.now();
    try {
      final result = await downloadUpdate(
        src,
        file,
        await _downloadDir(),
        legacyDirectory: NativePlatform.isAndroid ? Directory('${Directory.systemTemp.path}/updates') : null,
        cancel: _cancel,
        onProgress: (got, all) {
          received = got;
          total = all;
          final now = DateTime.now();
          // 进度条每秒刷新几次就够了，不必每个数据块都重建界面。
          if (now.difference(lastTick) > const Duration(milliseconds: 120) || got >= all) {
            lastTick = now;
            _notify();
          }
        },
      );
      if (_disposed) return;
      downloaded = result;
      stage = UpdateStage.downloaded;
    } on Object catch (e) {
      DiagLog.record('update.download', e);
      if (_disposed) return;
      stage = _cancel?.cancelled == true ? UpdateStage.available : UpdateStage.failed;
      error = _cancel?.cancelled == true ? null : switch (e) {
        BackendException() => e.message,
        PlatformException() => e.message ?? '无法取得 Android 更新目录',
        _ => '保存安装包失败：$e',
      };
    } finally {
      _cancel = null;
    }
    _notify();
  }

  void cancelDownload() => _cancel?.cancelled = true;

  /// 安装下载好的安装包。返回给用户看的一句话；需要退出应用时（Windows 打开新版本）会自己退出。
  Future<String> install() async {
    final file = downloaded;
    final what = downloading;
    if (file == null || what == null) return '还没有下载安装包';
    try {
      switch (what.kind) {
        case 'apk':
          if (openingInstaller) return '正在打开系统安装程序';
          openingInstaller = true;
          _notify();
          try {
            final r = await _channel.invokeMethod<String>('installApk', {'path': file.path, 'sha256': what.sha256});
            return switch (r) {
              'installing' => '已打开系统安装程序',
              'settings' => '请允许 Agents「安装未知应用」，返回后会自动打开系统安装程序',
              _ => '系统安装程序未返回启动状态，请重试',
            };
          } on PlatformException catch (e) {
            DiagLog.record('update.install', e);
            if (e.code == 'missing_apk' || e.code == 'invalid_digest') {
              downloaded = null;
              stage = UpdateStage.available;
            }
            return e.message ?? '安装失败（${e.code}）';
          } finally {
            openingInstaller = false;
            _notify();
          }
        case 'client-msi':
        case 'host-msi':
        case 'deb':
        case 'host-deb':
          return await _installDesktop(file, what);
        case 'zip':
          return await _installWindowsZip(file, latest?.version ?? 'new');
        default:
          await Process.start(NativePlatform.isMacOS ? 'open' : 'xdg-open', [file.parent.path], mode: ProcessStartMode.detached);
          return '安装包在 ${file.path}';
      }
    } on Object catch (e) {
      DiagLog.record('update.install', e);
      return '安装失败：$e';
    }
  }

  Future<String> _installDesktop(File file, UpdateFile package) async {
    if (openingInstaller) return '正在打开安装程序';
    openingInstaller = true;
    _notify();
    try {
      if (!await file.exists() || await file.length() != package.size || await sha256OfFile(file) != package.sha256) {
        downloaded = null;
        stage = UpdateStage.available;
        return '安装包已移动或校验失败，请重新下载';
      }
      if (package.platform == 'windows') {
        await Process.start('msiexec.exe', ['/i', file.path], mode: ProcessStartMode.detached);
        if (package.kind == 'client-msi') {
          await _channel.invokeMethod<void>('quitApp');
          return '正在退出客户端，安装完成后可以重新打开 Agents';
        }
        return '已打开主机安装向导，请在主机空闲时从托盘停止 AgentsHost 再安装';
      }
      try {
        final result = await Process.run('xdg-open', [file.path]).timeout(const Duration(seconds: 4));
        if (result.exitCode != 0) return '请复制下方 APT 命令，在终端中安装';
      } on ProcessException {
        return '请复制下方 APT 命令，在终端中安装';
      } on TimeoutException {
        // Some desktop launchers wait for the installer window to close.
      }
      return '已请求打开安装包，安装完成后重新启动对应程序';
    } finally {
      openingInstaller = false;
      _notify();
    }
  }

  /// Windows 一体包：解压到当前文件夹旁边的「Agents-版本号」，退出后由一个隐藏的 PowerShell 打开新版本。
  /// 设置、配对和本机缓存都不在程序文件夹里，新版本直接沿用。
  Future<String> _installWindowsZip(File zip, String version) async {
    final current = File(NativePlatform.resolvedExecutable).parent;
    final dest = Directory('${current.parent.path}\\Agents-$version');
    if (dest.path.toLowerCase() == current.path.toLowerCase()) return '已经是这个版本';
    if (await dest.exists()) await dest.delete(recursive: true);
    await dest.create(recursive: true);
    final unpack = await Process.run('tar', ['-xf', zip.path, '-C', dest.path]);
    final exe = File('${dest.path}\\agents_client.exe');
    if (unpack.exitCode != 0 || !await exe.exists()) {
      throw BackendException('解压失败：${unpack.stderr}'.trim());
    }
    String quote(String s) => "'${s.replaceAll("'", "''")}'";
    final script = 'Wait-Process -Id $pid -Timeout 30 -ErrorAction SilentlyContinue; '
        'Start-Process -FilePath ${quote(exe.path)} -WorkingDirectory ${quote(dest.path)}';
    await Process.start(
      'powershell',
      ['-NoProfile', '-WindowStyle', 'Hidden', '-Command', script],
      mode: ProcessStartMode.detached,
    );
    unawaited(Future<void>.delayed(const Duration(milliseconds: 600), () {
      _channel.invokeMethod<void>('quitApp').catchError((Object _) {});
    }));
    return '新版本在 ${dest.path}，马上重新打开';
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _cancel?.cancelled = true;
    super.dispose();
  }
}
