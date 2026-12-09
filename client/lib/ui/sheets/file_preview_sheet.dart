import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/file_links.dart';
import '../../core/motion.dart';
import '../../core/platform.dart';
import '../../core/theme.dart';
import '../../data/backend.dart';
import '../../data/models.dart';
import '../../data/remote_backend.dart';
import '../../state/app_controller.dart';
import '../context/diff_view.dart';
import '../widgets/common.dart';
import '../widgets/flow_loading.dart';
import '../widgets/markdown_text.dart';
import 'sheet.dart';

/// 文件预览目标：支持项目内文件（含 TurnFileEvidence）、圆桌产物（Artifact）、消息附件（Attachment）及仅本机外部文件。
@immutable
class PreviewTarget {
  const PreviewTarget.projectFile({
    required String this.projectId,
    required String this.path,
    String? title,
    this.localPath,
    this.line,
    this.initialPage = 0,
  })  : roomId = null,
        artifactId = null,
        attachmentId = null,
        title = title ?? path;

  const PreviewTarget.artifact({
    required String this.roomId,
    required String this.artifactId,
    required this.title,
    this.path,
    this.localPath,
    this.line,
    this.initialPage = 0,
  })  : projectId = null,
        attachmentId = null;

  const PreviewTarget.attachment({
    required String this.roomId,
    required String this.attachmentId,
    required this.title,
    this.line,
    this.initialPage = 0,
  })  : projectId = null,
        artifactId = null,
        path = title,
        localPath = null;

  const PreviewTarget.localFile({
    required String this.localPath,
    String? title,
    this.line,
    this.initialPage = 0,
  })  : projectId = null,
        roomId = null,
        artifactId = null,
        attachmentId = null,
        path = localPath,
        title = title ?? localPath;

  static PreviewTarget? fromResolved(ResolvedFileRef r, {int? line, int initialPage = 0}) {
    if (r.hasAttachment) {
      return PreviewTarget.attachment(roomId: r.roomId!, attachmentId: r.attachmentId!, title: r.label, line: line, initialPage: initialPage);
    }
    if (r.hasProjectFile) {
      return PreviewTarget.projectFile(
        projectId: r.projectId!,
        path: r.relativePath!,
        line: line,
        initialPage: initialPage,
        title: r.label,
        localPath: r.localAbsolutePath,
      );
    }
    if (r.hasArtifact) {
      return PreviewTarget.artifact(
        roomId: r.roomId!,
        artifactId: r.artifactId!,
        line: line,
        initialPage: initialPage,
        title: r.label,
        path: r.displayPath,
        localPath: r.localAbsolutePath,
      );
    }
    if (r.hasLocalPath) {
      return PreviewTarget.localFile(localPath: r.localAbsolutePath!, title: r.label, line: line);
    }
    return null;
  }

  final String? projectId;
  final String? roomId;
  final String? artifactId;
  final String? attachmentId;
  final String? path;
  final String? localPath;
  final String title;
  final int? line;
  final int initialPage;

  bool get isArtifact => artifactId != null;
  bool get isAttachment => attachmentId != null;
  bool get isProjectFile => projectId != null && path != null && !isArtifact && !isAttachment;
  bool get isLocalOnly => !isArtifact && !isAttachment && !isProjectFile && localPath != null;
  bool readableOn(AppController app) => !isLocalOnly || (!isPhone && app.isLocalHost);
}

Future<void> showFilePreviewSheet(BuildContext context, PreviewTarget target, {PreviewTarget? fallback}) {
  if (MediaQuery.sizeOf(context).width < 720) {
    return Navigator.of(context).push<void>(MaterialPageRoute(
      builder: (ctx) => Scaffold(
        backgroundColor: ctx.colors.paneSolid,
        body: SafeArea(child: FilePreviewSheet(target: target, fallback: fallback)),
      ),
    ));
  }
  return showAdaptiveSheet<void>(context, maxWidth: 960, builder: (_) => FilePreviewSheet(target: target, fallback: fallback));
}

/// 在发送给 `/projects/{pid}/files/...` 前兜底归一化路径，确保永远不会传入 Windows 绝对路径或反斜杠。
PreviewTarget _normalizeTarget(AppController app, PreviewTarget target) {
  if (target.isArtifact || target.isAttachment || target.isLocalOnly) return target;
  final raw = target.path ?? '';
  final rel = normalizeRelativePosix(raw);
  if (rel != null && target.projectId != null) {
    if (rel == raw) return target;
    return PreviewTarget.projectFile(
      projectId: target.projectId!,
      path: rel,
      line: target.line,
      initialPage: target.initialPage,
      title: target.title,
      localPath: target.localPath,
    );
  }
  final resolved = resolveFileRef(
    app,
    rawPath: raw,
    label: target.title,
    preferredProjectId: target.projectId,
  );
  return PreviewTarget.fromResolved(resolved, line: target.line, initialPage: target.initialPage) ?? target;
}

String? _deriveLocalAbsPath(AppController app, PreviewTarget target) {
  if (target.localPath != null && target.localPath!.isNotEmpty) return target.localPath;
  if (target.isProjectFile && target.projectId != null && target.path != null) {
    final proj = app.projects.where((p) => p.id == target.projectId).firstOrNull;
    if (proj != null && proj.path.isNotEmpty) {
      return joinLocalNativePath(proj.path, target.path!);
    }
  }
  if (target.path != null && isAbsoluteFilePath(target.path!)) {
    return Platform.isWindows ? target.path!.replaceAll('/', r'\') : target.path!;
  }
  return null;
}

/// 一键下载并弹出 Windows 另存为对话框（无原生壳或测试环境回退到 Downloads 目录）。
Future<void> downloadPreviewTarget(BuildContext context, PreviewTarget rawTarget) async {
  final app = AppScope.read(context);
  final target = _normalizeTarget(app, rawTarget);
  final messenger = ScaffoldMessenger.maybeOf(context);
  try {
    final Uint8List bytes;
    final String filename;
    if (target.isLocalOnly) {
      if (!app.isLocalHost || isPhone) {
        messenger?.showSnackBar(const SnackBar(content: Text('此路径不在已登记项目内，远程连接无法直接读取')));
        return;
      }
      final f = File(target.localPath!);
      if (!f.existsSync()) {
        messenger?.showSnackBar(SnackBar(content: Text('本地文件不存在：${target.localPath}')));
        return;
      }
      bytes = await f.readAsBytes();
      filename = f.path.split(RegExp(r'[\\/]')).last;
    } else if (target.isAttachment) {
      final res = await app.backend.downloadAttachment(target.roomId!, target.attachmentId!);
      bytes = res.$1;
      filename = res.$2;
    } else if (target.isArtifact) {
      final res = await app.backend.downloadArtifact(target.roomId!, target.artifactId!);
      bytes = res.$1;
      filename = res.$2;
    } else {
      final res = await app.backend.downloadProjectFile(target.projectId!, target.path!);
      bytes = res.$1;
      filename = res.$2;
    }
    if (Platform.isAndroid) {
      // 系统“另存为”：用户选位置，原生侧把内容写进去；取消时返回 null。
      final saved = await RemoteBackend.platform.invokeMethod<String>('saveBytes', {'filename': filename, 'bytes': bytes});
      if (saved != null) messenger?.showSnackBar(SnackBar(content: Text('已保存：$saved')));
      return;
    }
    String? destPath;
    if (Platform.isWindows) {
      try {
        destPath = await RemoteBackend.platform.invokeMethod<String>('saveFile', {'filename': filename});
        if (destPath == null) return; // 用户取消保存
      } on MissingPluginException {
        destPath = null;
      } on PlatformException {
        destPath = null;
      }
    }
    if (destPath == null) {
      final home = Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'] ?? Directory.systemTemp.path;
      final dir = Directory('$home${Platform.pathSeparator}Downloads');
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final safeName = filename.replaceAll(RegExp(r'[<>:"/\\|?*]'), '_');
      destPath = '${dir.path}${Platform.pathSeparator}$safeName';
    }
    final file = File(destPath);
    await file.writeAsBytes(bytes, flush: true);
    messenger?.showSnackBar(
      SnackBar(
        content: Text('已保存到 ${file.path}'),
        action: Platform.isWindows
            ? SnackBarAction(
                label: '打开位置',
                onPressed: () {
                  unawaited(RemoteBackend.platform
                      .invokeMethod<void>('revealLocalPath', {'path': file.path})
                      .catchError((Object _) {}));
                },
              )
            : null,
      ),
    );
  } on Object catch (e) {
    messenger?.showSnackBar(SnackBar(content: Text('下载失败：$e')));
  }
}

/// 仅本机直连时定位高亮文件：优先走后端 `files.revealLocal`，旧宿主或项目外本机路径回退 Windows 资源管理器。
Future<void> revealPreviewTarget(BuildContext context, PreviewTarget rawTarget) async {
  final app = AppScope.read(context);
  final target = _normalizeTarget(app, rawTarget);
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (!app.canRevealLocalFiles || target.isAttachment) {
    messenger?.showSnackBar(SnackBar(
      content: Text(target.isAttachment ? '消息附件托管在主机附件库中，请使用「下载」保存到本地' : '远程连接不支持直接打开宿主文件位置，请使用「下载」'),
    ));
    return;
  }
  try {
    final useServer = !target.isLocalOnly &&
        (app.isDemo || (app.capabilities.revealLocal && (app.capabilities.localClient ?? true)));
    if (useServer) {
      final absPath = target.isArtifact
          ? await app.backend.revealArtifact(target.roomId!, target.artifactId!)
          : await app.backend.revealProjectFile(target.projectId!, target.path!);
      if (app.isDemo) {
        messenger?.showSnackBar(SnackBar(content: Text('演示模式模拟打开位置：$absPath')));
      } else {
        messenger?.showSnackBar(SnackBar(content: Text('已在资源管理器中定位：$absPath')));
      }
      return;
    }
    final abs = _deriveLocalAbsPath(app, target);
    if (abs == null || !Platform.isWindows) {
      messenger?.showSnackBar(const SnackBar(content: Text('无法确定本地文件路径，请先升级/重启本机宿主或改用「下载」')));
      return;
    }
    final native = abs.replaceAll('/', r'\');
    if (!File(native).existsSync() && !Directory(native).existsSync()) {
      messenger?.showSnackBar(SnackBar(content: Text('本机未找到文件：$native')));
      return;
    }
    try {
      await RemoteBackend.platform.invokeMethod<void>('revealLocalPath', {'path': native});
    } on MissingPluginException {
      await Process.start('explorer.exe', [Directory(native).existsSync() ? native : '/select,$native'], runInShell: false);
    }
    messenger?.showSnackBar(SnackBar(content: Text('已在资源管理器中定位：$native')));
  } on Object catch (e) {
    messenger?.showSnackBar(SnackBar(content: Text('打开所在位置失败：$e')));
  }
}

/// 文件右键菜单：预览、下载/另存为、仅本机打开所在位置、复制路径与文件名。
Future<void> showFileContextMenu(
  BuildContext context,
  Offset globalPosition, {
  required ResolvedFileRef ref,
  PreviewTarget? target,
}) async {
  final app = AppScope.read(context);
  final effectiveTarget = target ?? PreviewTarget.fromResolved(ref);
  final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
  final rect = RelativeRect.fromRect(Rect.fromLTWH(globalPosition.dx, globalPosition.dy, 1, 1), Offset.zero & overlay.size);
  final canReveal = app.canRevealLocalFiles && (effectiveTarget != null || ref.hasLocalPath);
  final visual = fileVisualOf(ref.fileName);
  final c = context.colors;

  final choice = await showMenu<String>(
    context: context,
    position: rect,
    color: c.paneSolid,
    elevation: 10,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(12),
      side: BorderSide(color: c.paneBorder),
    ),
    items: [
      if (effectiveTarget != null)
        PopupMenuItem<String>(
          value: 'preview',
          height: 36,
          child: Row(
            children: [
              Icon(visual.icon, size: 15, color: visual.color(c.isDark)),
              const SizedBox(width: 9),
              const Text('预览文件', style: TextStyle(fontSize: 13)),
            ],
          ),
        ),
      if (effectiveTarget?.readableOn(app) == true)
        const PopupMenuItem<String>(
          value: 'download',
          height: 36,
          child: Row(
            children: [
              Icon(Icons.download_rounded, size: 15),
              SizedBox(width: 9),
              Text('下载 / 另存为', style: TextStyle(fontSize: 13)),
            ],
          ),
        ),
      if (canReveal)
        const PopupMenuItem<String>(
          value: 'reveal',
          height: 36,
          child: Row(
            children: [
              Icon(Icons.folder_open_rounded, size: 15),
              SizedBox(width: 9),
              Text('打开所在位置', style: TextStyle(fontSize: 13)),
            ],
          ),
        ),
      const PopupMenuDivider(height: 6),
      const PopupMenuItem<String>(
        value: 'copy_path',
        height: 34,
        child: Row(
          children: [
            Icon(Icons.content_copy_rounded, size: 14),
            SizedBox(width: 9),
            Text('复制路径', style: TextStyle(fontSize: 12.5)),
          ],
        ),
      ),
      const PopupMenuItem<String>(
        value: 'copy_name',
        height: 34,
        child: Row(
          children: [
            Icon(Icons.badge_outlined, size: 14),
            SizedBox(width: 9),
            Text('复制文件名', style: TextStyle(fontSize: 12.5)),
          ],
        ),
      ),
    ],
  );
  if (!context.mounted || choice == null) return;
  switch (choice) {
    case 'preview':
      if (effectiveTarget != null) unawaited(showFilePreviewSheet(context, effectiveTarget));
    case 'download':
      if (effectiveTarget != null) unawaited(downloadPreviewTarget(context, effectiveTarget));
    case 'reveal':
      if (effectiveTarget != null) unawaited(revealPreviewTarget(context, effectiveTarget));
    case 'copy_path':
      await Clipboard.setData(ClipboardData(text: ref.localAbsolutePath ?? ref.rawPath));
      if (context.mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(content: Text('已复制文件路径'), duration: Duration(milliseconds: 1400)));
      }
    case 'copy_name':
      await Clipboard.setData(ClipboardData(text: ref.fileName));
      if (context.mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(content: Text('已复制文件名'), duration: Duration(milliseconds: 1400)));
      }
  }
}

/// 常见文件预览弹层：支持代码/文本/Diff、Markdown 渲染切换、图片/PDF 栅格预览、表格/Excel/Word/PPT/ZIP，以及下载与本机定位。
class FilePreviewSheet extends StatefulWidget {
  const FilePreviewSheet({super.key, required this.target, this.fallback});
  final PreviewTarget target;
  final PreviewTarget? fallback;

  @override
  State<FilePreviewSheet> createState() => _FilePreviewSheetState();
}

class _FilePreviewSheetState extends State<FilePreviewSheet> {
  late PreviewTarget _target = widget.target;
  FilePreviewData? _data;
  Uint8List? _raster;
  final _rasterCache = <(String, int, int), Uint8List>{};
  bool _loading = true;
  bool _loadingMore = false;
  bool _loadingRaster = false;
  bool _rawMarkdown = false;
  bool _pdfTextMode = false;
  int _page = 0;
  int _loadSeq = 0;
  int _rasterSeq = 0;
  String? _error;
  String? _moreError;
  String? _rasterError;
  int? _citationLine;
  bool _downloading = false;
  bool _openingMedia = false;

  @override
  void initState() {
    super.initState();
    _page = _target.initialPage;
    _citationLine = _target.line;
    _rawMarkdown = _citationLine != null;
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load({int? page, int offset = 0, bool append = false}) async {
    if (!mounted || (append && (_loadingMore || _data?.nextOffset != offset))) return;
    final app = AppScope.read(context);
    final p = page ?? _page;
    final seq = append ? _loadSeq : ++_loadSeq;
    if (!append) _rasterSeq++;
    setState(() {
      _moreError = null;
      if (append) {
        _loadingMore = true;
      } else {
        _loading = true;
        _loadingMore = false;
        _error = null;
        _rasterError = null;
        _raster = null;
        _loadingRaster = false;
      }
      _page = p;
    });
    try {
      final t = _normalizeTarget(app, _target);
      if (t.isLocalOnly) {
        await _loadLocalFile(app, t, seq);
        return;
      }
      final line = append ? null : _citationLine;
      final res = t.isAttachment
          ? await app.backend.previewAttachment(t.roomId!, t.attachmentId!, page: p, offset: offset, limit: 80, line: line)
          : t.isArtifact
              ? await app.backend.previewArtifact(t.roomId!, t.artifactId!, page: p, offset: offset, limit: 80, line: line)
              : await app.backend.previewProjectFile(t.projectId!, t.path!, page: p, offset: offset, limit: 80, line: line);
      if (!mounted || seq != _loadSeq) return;
      if (append && _data != null) {
        if (_data!.etag.isNotEmpty && res.etag != _data!.etag) {
          await _load();
          return;
        }
        setState(() {
          _data = FilePreviewData(
            name: res.name,
            kind: res.kind,
            mime: res.mime,
            size: res.size,
            etag: res.etag,
            text: (_data!.text ?? '') + (res.text ?? ''),
            encoding: res.encoding ?? _data!.encoding,
            language: res.language ?? _data!.language,
            offset: _data!.offset,
            startLine: _data!.startLine,
            nextOffset: res.nextOffset,
            total: res.total ?? _data!.total,
            truncated: res.truncated,
            downloadOnly: res.downloadOnly,
            page: res.page,
            pages: res.pages,
            width: res.width,
            height: res.height,
            format: res.format,
            sheet: res.sheet,
            sheets: res.sheets,
            rows: [..._data!.rows, ...res.rows],
            blocks: [..._data!.blocks, ...res.blocks],
            paragraphs: [..._data!.paragraphs, ...res.paragraphs],
            entries: [..._data!.entries, ...res.entries],
            links: res.links,
          );
          _loadingMore = false;
        });
      } else {
        setState(() {
          _data = res;
          _loading = false;
        });
        if (res.canRenderRaster && !_pdfTextMode) {
          unawaited(_loadRaster(p));
        }
      }
    } on Object catch (e) {
      if (!mounted || seq != _loadSeq) return;
      if (!append && e is BackendException && e.status == 404 && widget.fallback != null && _target != widget.fallback) {
        _target = widget.fallback!;
        await _load(page: p);
        return;
      }
      setState(() {
        if (append) {
          _moreError = '$e';
        } else {
          _error = '$e';
        }
        _loading = false;
        _loadingMore = false;
      });
    }
  }

  /// 本机直连且文件不在已登记项目内时，直接读取本机磁盘预览（文本/Markdown/源码/图片，其余提供定位与另存为）。
  Future<void> _loadLocalFile(AppController app, PreviewTarget t, int seq) async {
    if (!app.isLocalHost || isPhone) {
      setState(() {
        _error = '这个路径位于主机已登记项目之外。可以把文件作为圆桌附件发送，或在主机上登记它所在的项目。';
        _loading = false;
      });
      return;
    }
    final native = t.localPath!.replaceAll('/', Platform.pathSeparator);
    final file = File(native);
    if (!file.existsSync()) {
      setState(() {
        _error = '本机未找到该文件：$native';
        _loading = false;
      });
      return;
    }
    final name = native.split(RegExp(r'[\\/]')).last;
    final visual = fileVisualOf(name);
    final len = await file.length();
    if (!mounted || seq != _loadSeq) return;
    if (visual.category == 'image' && len <= 20 * 1024 * 1024) {
      final bytes = await file.readAsBytes();
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _data = FilePreviewData(name: name, kind: 'image', mime: 'image/*', size: len);
        _raster = bytes;
        _loading = false;
      });
      return;
    }
    if (const {'markdown', 'code', 'text', 'diff', 'table'}.contains(visual.category) && len <= 2 * 1024 * 1024) {
      final raw = await file.readAsBytes();
      final decoded = utf8.decode(raw, allowMalformed: true);
      final clipped = decoded.length > 65536;
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _data = FilePreviewData(
          name: name,
          kind: visual.category == 'table' ? 'text' : visual.category,
          mime: 'text/plain',
          size: len,
          encoding: 'utf-8',
          text: clipped ? decoded.substring(0, 65536) : decoded,
          truncated: clipped,
        );
        _loading = false;
      });
      return;
    }
    if (!mounted || seq != _loadSeq) return;
    setState(() {
      _data = FilePreviewData(name: name, kind: visual.category, mime: 'application/octet-stream', size: len, downloadOnly: true);
      _loading = false;
    });
  }

  Future<void> _loadRaster(int page, {bool refresh = false}) async {
    if (!mounted) return;
    final app = AppScope.read(context);
    final rSeq = ++_rasterSeq;
    final edge = (MediaQuery.sizeOf(context).width * MediaQuery.devicePixelRatioOf(context)).round().clamp(640, 1600);
    final key = (_data?.etag ?? '', page, edge);
    final cached = _rasterCache.remove(key);
    if (cached != null && !refresh) {
      _rasterCache[key] = cached;
      setState(() { _raster = cached; _loadingRaster = false; _rasterError = null; });
      return;
    }
    setState(() { _loadingRaster = true; _rasterError = null; });
    try {
      final t = _normalizeTarget(app, _target);
      if (t.isLocalOnly) {
        if (mounted && rSeq == _rasterSeq) setState(() => _loadingRaster = false);
        return;
      }
      final bytes = t.isAttachment
          ? await app.backend.renderAttachment(t.roomId!, t.attachmentId!, page: page, edge: edge)
          : t.isArtifact
              ? await app.backend.renderArtifact(t.roomId!, t.artifactId!, page: page, edge: edge)
              : await app.backend.renderProjectFile(t.projectId!, t.path!, page: page, edge: edge);
      if (!mounted || rSeq != _rasterSeq) return;
      if (key.$1.isNotEmpty) {
        _rasterCache[key] = bytes;
        if (_rasterCache.length > 3) _rasterCache.remove(_rasterCache.keys.first);
      }
      setState(() {
        _raster = bytes;
        _loadingRaster = false;
      });
    } on Object catch (e) {
      if (mounted && rSeq == _rasterSeq) setState(() { _loadingRaster = false; _rasterError = '$e'; });
    }
  }

  Future<void> _download() async {
    if (_downloading) return;
    setState(() => _downloading = true);
    try {
      await downloadPreviewTarget(context, _target);
    } finally {
      if (mounted) setState(() => _downloading = false);
    }
  }

  Future<void> _openMedia(RemoteBackend host, String link) async {
    if (_openingMedia) return;
    setState(() => _openingMedia = true);
    try {
      final uri = await host.mediaViewUrl(link);
      if (!mounted || AppScope.read(context).remote != host) return;
      final opened = await RemoteBackend.platform.invokeMethod<bool>('openUrl', {'url': uri.toString()});
      if (opened != true) throw const FormatException('手机上没有可用的播放器或浏览器');
    } on Object catch (e) {
      if (mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('播放失败：$e')));
    } finally {
      if (mounted) setState(() => _openingMedia = false);
    }
  }

  static String _fmtBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  static String _kindLabel(String kind) => switch (kind) {
        'image' => '图片',
        'pdf' => 'PDF',
        'document' => 'Word 文档',
        'workbook' => 'Excel 表格',
        'slides' => '幻灯片',
        'archive' => '压缩包',
        'table' => '数据表',
        'markdown' => 'Markdown',
        'code' => '源码',
        'diff' => '差异补丁',
        'text' => '文本',
        'audio' => '音频',
        'video' => '视频',
        _ => '文件',
      };

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final d = _data;
    final visual = fileVisualOf(d?.name.isNotEmpty == true ? d!.name : (_target.path ?? _target.title));
    final compact = MediaQuery.sizeOf(context).width < 720;
    final actions = <({String label, IconData icon, VoidCallback? run})>[
      if (d?.kind == 'markdown')
        (label: _rawMarkdown ? '渲染视图' : '源码', icon: Icons.code_rounded,
          run: () => setState(() => _rawMarkdown = !_rawMarkdown)),
      if (d?.kind == 'pdf')
        (label: _pdfTextMode ? '页面预览' : '提取文本', icon: _pdfTextMode ? Icons.image_outlined : Icons.notes_rounded,
          run: () {
            setState(() => _pdfTextMode = !_pdfTextMode);
            if (!_pdfTextMode && _raster == null) unawaited(_loadRaster(_page));
          }),
      if (d?.text?.isNotEmpty == true)
        (label: '复制', icon: Icons.content_copy_rounded, run: () {
          Clipboard.setData(ClipboardData(text: d!.text!));
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(content: Text('已复制预览内容')));
        }),
      if (_target.readableOn(app))
        (label: _downloading ? '正在下载…' : '下载', icon: Icons.download_rounded, run: _downloading ? null : _download),
      if (compact && _target.path != null)
        (label: '复制路径', icon: Icons.link_rounded, run: () => Clipboard.setData(ClipboardData(text: _target.path!))),
      if (app.canRevealLocalFiles)
        (label: '打开所在位置', icon: Icons.folder_open_rounded, run: () => revealPreviewTarget(context, _target)),
    ];
    return SizedBox(
      height: compact ? double.infinity : MediaQuery.sizeOf(context).height * 0.84 - 24,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(compact ? 8 : 20, 10, 8, 8),
            child: Row(children: [
              if (compact)
                IconButton(icon: const Icon(Icons.arrow_back_rounded), tooltip: '关闭',
                    onPressed: () => Navigator.maybePop(context))
              else
                Icon(visual.icon, size: 20, color: visual.color(c.isDark)),
              const SizedBox(width: 8),
              Expanded(child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(d?.name.isNotEmpty == true ? d!.name : _target.title,
                      maxLines: 2, overflow: TextOverflow.ellipsis,
                      style: monoStyle(context, size: 14, weight: FontWeight.w600, color: c.text)),
                  if (d != null)
                    Text([_kindLabel(d.kind), if (d.size > 0) _fmtBytes(d.size),
                        if (d.encoding != null) d.encoding!,
                        if (d.width != null && d.height != null) '${d.width}×${d.height}'].join(' · '),
                        maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11, color: c.textSecondary)),
                  if (!compact && _target.path != null && _target.path != d?.name)
                    Text(_target.path!, maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: monoStyle(context, size: 11, color: c.textTertiary)),
                ],
              )),
              if (compact)
                PopupMenuButton<int>(
                  tooltip: '文件操作', icon: const Icon(Icons.more_vert_rounded),
                  onSelected: (index) => actions[index].run?.call(),
                  itemBuilder: (_) => [for (final (i, action) in actions.indexed)
                    PopupMenuItem(value: i, enabled: action.run != null,
                      child: Row(children: [Icon(action.icon, size: 18), const SizedBox(width: 12), Text(action.label)]))],
                )
              else ...[
                for (final action in actions) Padding(padding: const EdgeInsets.only(left: 6),
                    child: _ActionPill(icon: action.icon, label: action.label, onTap: action.run)),
                IconAction(icon: Icons.close_rounded, tooltip: '关闭', onTap: () => Navigator.maybePop(context)),
              ],
            ]),
          ),
          Divider(height: 1, color: c.divider),
          Expanded(child: _buildBody(context, d)),
        ],
      ),
    );
  }

  Widget _buildBody(BuildContext context, FilePreviewData? d) {
    final c = context.colors;
    if (_loading) {
      return const FlowLoading('正在读取文件');
    }
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.error_outline_rounded, size: 34, color: c.warning),
              const SizedBox(height: 10),
              Text('无法加载预览', style: context.textStyles.titleSmall),
              const SizedBox(height: 6),
              Text(_error!, textAlign: TextAlign.center, style: TextStyle(fontSize: 12.5, color: c.textSecondary)),
              const SizedBox(height: 14),
              Wrap(
                spacing: 10,
                children: [
                  _ActionPill(icon: Icons.refresh_rounded, label: '重试', onTap: () => _load()),
                  if (_page > 0) _ActionPill(icon: Icons.first_page_rounded, label: '查看第一页', onTap: () => _load(page: 0)),
                  if (_target.readableOn(AppScope.read(context))) _ActionPill(
                    icon: Icons.download_rounded,
                    label: '下载原文件',
                    accent: true,
                    onTap: _downloading ? null : _download,
                  ),
                  if (AppScope.of(context).canRevealLocalFiles)
                    _ActionPill(
                      icon: Icons.folder_open_rounded,
                      label: '打开所在位置',
                      onTap: () => revealPreviewTarget(context, _target),
                    ),
                ],
              ),
            ],
          ),
        ),
      );
    }
    if (d == null) return const SizedBox.shrink();

    // 图片 / PDF 栅格预览
    if (d.kind == 'image' || (d.kind == 'pdf' && !_pdfTextMode)) {
      return Column(
        children: [
          if (d.pages != null && d.pages! > 1) _pager(context, d.pages!),
          Expanded(
            child: _loadingRaster
                ? const FlowLoading('正在加载页面图像')
                : _raster != null
                    ? InteractiveViewer(
                        minScale: 0.4,
                        maxScale: 4.0,
                        child: Center(
                          child: Padding(
                            padding: const EdgeInsets.all(16),
                            child: Image.memory(_raster!, fit: BoxFit.contain,
                              errorBuilder: (_, _, _) => TextButton.icon(
                                onPressed: () => _loadRaster(_page, refresh: true),
                                icon: const Icon(Icons.refresh_rounded), label: const Text('图像无法解码，重新加载'),
                              )),
                          ),
                        ),
                      )
                    : Center(child: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
                        Text(_rasterError ?? '没有页面图像', textAlign: TextAlign.center),
                        TextButton.icon(onPressed: () => _loadRaster(_page), icon: const Icon(Icons.refresh_rounded), label: const Text('重新加载图像')),
                        TextButton(onPressed: _downloading ? null : _download, child: const Text('下载原文件')),
                      ]))),
          ),
        ],
      );
    }

    // 仅下载 / 音视频
    final host = AppScope.read(context).remote;
    final link = d.links['view-link'];
    if (Platform.isAndroid && host != null && link != null && (d.kind == 'audio' || d.kind == 'video')) {
      return Center(child: Wrap(spacing: 12, alignment: WrapAlignment.center, children: [
        FilledButton.icon(onPressed: _openingMedia ? null : () => _openMedia(host, link),
            icon: const Icon(Icons.play_arrow_rounded), label: Text(_openingMedia ? '正在打开…' : '在线播放')),
        TextButton(onPressed: _downloading ? null : _download, child: const Text('下载原文件')),
      ]));
    }
    if (d.downloadOnly || d.kind == 'audio' || d.kind == 'video' || d.kind == 'binary') {
      return _downloadFallback(
        context,
        d.kind == 'audio' || d.kind == 'video'
            ? '音视频文件建议使用本机播放器打开或下载查看。'
            : '此二进制文件暂不提供文本预览，请直接下载原文件。',
      );
    }

    // Diff 补丁
    if (d.kind == 'diff' && _citationLine == null && (d.text?.isNotEmpty ?? false)) {
      return SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DiffView(diff: d.text!),
            if (d.nextOffset != null) _loadMoreBar(d.nextOffset!),
          ],
        ),
      );
    }

    // Markdown
    if (d.kind == 'markdown' && !_rawMarkdown && d.text != null) {
      final app = AppScope.read(context);
      final target = _normalizeTarget(app, _target);
      final filePath = _deriveLocalAbsPath(app, target)?.replaceAll(r'\', '/');
      final slash = filePath?.lastIndexOf('/') ?? -1;
      final directory = slash < 0 ? null : filePath!.substring(0, slash + 1);
      return MarkdownText(d.text!, fontSize: 13.5, projectId: target.projectId, cwd: directory, scrollable: true,
          footer: d.nextOffset == null ? null : _loadMoreBar(d.nextOffset!));
    }

    // CSV / TSV / Excel 表格
    if (d.kind == 'table' || d.kind == 'workbook') {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (d.sheets.length > 1)
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
              child: Row(
                children: [
                  for (var i = 0; i < d.sheets.length; i++)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: _ActionPill(
                        icon: Icons.table_chart_outlined,
                        label: d.sheets[i],
                        accent: i == _page,
                        onTap: () => _load(page: i, offset: 0),
                      ),
                    ),
                ],
              ),
            ),
          Expanded(
            child: LayoutBuilder(builder: (context, box) {
              final columns = d.rows.fold<int>(0, (n, row) => row.length > n ? row.length : n);
              if (columns == 0) return Center(child: Text('表格为空', style: TextStyle(color: c.textTertiary)));
              final widths = List<double>.filled(columns, 84);
              final charWidth = MediaQuery.textScalerOf(context).scale(12) * .72;
              for (final row in d.rows.take(12)) {
                for (var col = 0; col < row.length; col++) {
                  final estimate = 20 + charWidth * row[col].length;
                  if (estimate > widths[col]) widths[col] = estimate.clamp(84.0, 240.0);
                }
              }
              final measured = widths.fold<double>(0, (a, b) => a + b);
              final extra = ((box.maxWidth - 28 - measured) / columns).clamp(0.0, double.infinity);
              final layout = {for (var col = 0; col < columns; col++) col: FixedColumnWidth(widths[col] + extra)};
              return SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: SizedBox(width: measured + extra * columns, height: box.maxHeight,
                  child: SelectionArea(child: ListView.builder(
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    itemCount: d.rows.length,
                    itemBuilder: (context, r) => Table(
                      columnWidths: layout,
                      border: TableBorder.all(color: c.divider, width: .7),
                      children: [TableRow(
                        decoration: r == 0 ? BoxDecoration(color: c.hover) : null,
                        children: [for (var col = 0; col < columns; col++)
                          Padding(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                            child: Text(col < d.rows[r].length ? d.rows[r][col] : '',
                                style: monoStyle(context, size: 12, color: c.text,
                                    weight: r == 0 ? FontWeight.w600 : FontWeight.normal))),
                        ],
                      )],
                    ),
                  )),
                ),
              );
            }),
          ),
          if (d.nextOffset != null) Padding(padding: const EdgeInsets.fromLTRB(14, 0, 14, 8),
              child: _loadMoreBar(d.nextOffset!)),
        ],
      );
    }

    // Word 文档
    if (d.kind == 'document') {
      return ListView(
        padding: const EdgeInsets.fromLTRB(22, 16, 22, 24),
        children: [
          for (final b in d.blocks)
            if (b['type'] == 'tableRow' && b['cells'] is List)
              Container(
                margin: const EdgeInsets.only(bottom: 4),
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(color: c.codeBg, borderRadius: BorderRadius.circular(8)),
                child: Text(
                  (b['cells'] as List).join('  |  '),
                  style: monoStyle(context, size: 12, color: c.textSecondary),
                ),
              )
            else
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: SelectableText('${b['text'] ?? ''}', style: TextStyle(fontSize: 13.5, height: 1.65, color: c.text)),
              ),
          if (d.nextOffset != null) _loadMoreBar(d.nextOffset!),
        ],
      );
    }

    // PPT 幻灯片
    if (d.kind == 'slides') {
      return Column(
        children: [
          if (d.pages != null && d.pages! > 1) _pager(context, d.pages!),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(22, 16, 22, 24),
              children: [
                for (final para in d.paragraphs)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: SelectableText(para, style: TextStyle(fontSize: 14, height: 1.65, color: c.text)),
                  ),
              ],
            ),
          ),
        ],
      );
    }

    // ZIP 压缩包
    if (d.kind == 'archive') {
      return ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
        children: [
          for (final e in d.entries)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                children: [
                  Icon(
                    e['directory'] == true ? Icons.folder_outlined : Icons.insert_drive_file_outlined,
                    size: 15,
                    color: c.textTertiary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '${e['name'] ?? ''}',
                      style: monoStyle(context, size: 12, color: c.text),
                    ),
                  ),
                  if (e['directory'] != true)
                    Text(
                      _fmtBytes((e['size'] as num?)?.toInt() ?? 0),
                      style: monoStyle(context, size: 11, color: c.textTertiary),
                    ),
                ],
              ),
            ),
          if (d.nextOffset != null) _loadMoreBar(d.nextOffset!),
        ],
      );
    }

    // 默认：代码 / 文本 / PDF 提取文本（带行号）
    final text = d.text ?? '';
    final lines = text.split('\n');
    final cited = _citationLine;
    final jump = cited != null && cited >= d.startLine && cited < d.startLine + lines.length;
    final first = jump ? cited - d.startLine : 0;
    return Column(
      children: [
        if (cited != null)
          Padding(padding: const EdgeInsets.symmetric(horizontal: 14), child: Row(children: [
            Expanded(child: Text(jump ? '引用第 $cited 行' : '当前预览未包含第 $cited 行', style: TextStyle(color: c.textSecondary))),
            TextButton(onPressed: () { _citationLine = null; _load(); }, child: const Text('从头阅读')),
          ])),
        if (d.kind == 'pdf' && d.pages != null && d.pages! > 1) _pager(context, d.pages!),
        Expanded(
          child: Container(
            margin: const EdgeInsets.all(14),
            decoration: BoxDecoration(color: c.codeBg, borderRadius: BorderRadius.circular(12)),
            child: SelectionArea(
              child: ListView.builder(
                padding: const EdgeInsets.fromLTRB(10, 12, 12, 16),
                itemCount: lines.length - first + (d.nextOffset != null || d.truncated ? 1 : 0),
                itemBuilder: (context, index) {
                  final i = first + index;
                  if (i == lines.length) {
                    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      if (d.nextOffset != null) _loadMoreBar(d.nextOffset!),
                      if (d.truncated) Padding(
                        padding: const EdgeInsets.only(top: 10),
                        child: Text('文件较大，可下载原文件查看完整内容。', style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
                      ),
                    ]);
                  }
                  final number = d.startLine + i;
                  final content = lines[i].endsWith('\r') ? lines[i].substring(0, lines[i].length - 1) : lines[i];
                  return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    SelectionContainer.disabled(child: SizedBox(
                      width: 12.0 + 8.0 * (d.startLine + lines.length - 1).toString().length,
                      child: Text('$number', textAlign: TextAlign.end, style: monoStyle(context, size: 11.5, color: c.textTertiary)),
                    )),
                    const SizedBox(width: 12),
                    Expanded(child: Text(content, style: monoStyle(context, size: 12, color: number == cited ? c.accent : c.text))),
                  ]);
                },
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _pager(BuildContext context, int pages) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      decoration: BoxDecoration(border: Border(bottom: BorderSide(color: c.divider))),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          _ActionPill(
            icon: Icons.chevron_left_rounded,
            label: '上一页',
            onTap: _page > 0 ? () => _load(page: _page - 1) : null,
          ),
          const SizedBox(width: 14),
          Flexible(child: TextButton(
            onPressed: () async {
              final chosen = await showDialog<int>(context: context, builder: (ctx) {
                int? number;
                return StatefulBuilder(builder: (ctx, update) => AlertDialog(
                  title: const Text('跳转到页'),
                  content: TextField(autofocus: true, keyboardType: TextInputType.number,
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                      decoration: InputDecoration(hintText: '1 – $pages'),
                      onChanged: (s) => update(() => number = int.tryParse(s)),
                      onSubmitted: (_) { if (number != null && number! >= 1 && number! <= pages) Navigator.pop(ctx, number); }),
                  actions: [
                    TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
                    TextButton(onPressed: number != null && number! >= 1 && number! <= pages ? () => Navigator.pop(ctx, number) : null,
                        child: const Text('跳转')),
                  ],
                ));
              });
              if (mounted && chosen != null && chosen != _page + 1) await _load(page: chosen - 1);
            },
            child: Text('第 ${_page + 1} / $pages 页', style: monoStyle(context, size: 12, color: c.textSecondary)),
          )),
          const SizedBox(width: 14),
          _ActionPill(
            icon: Icons.chevron_right_rounded,
            label: '下一页',
            onTap: _page + 1 < pages ? () => _load(page: _page + 1) : null,
          ),
        ],
      ),
    );
  }

  Widget _loadMoreBar(int nextOffset) => Padding(
        padding: const EdgeInsets.only(top: 12),
        child: Align(
          alignment: Alignment.centerLeft,
          child: _ActionPill(
            icon: Icons.expand_more_rounded,
            label: _loadingMore ? '正在加载更多…' : (_moreError == null ? '继续加载更多内容' : '加载失败，重试这一页'),
            onTap: _loadingMore ? null : () => _load(offset: nextOffset, append: true),
          ),
        ),
      );

  Widget _downloadFallback(BuildContext context, String msg) {
    final c = context.colors;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.insert_drive_file_outlined, size: 40, color: c.textTertiary),
            const SizedBox(height: 12),
            Text(msg, textAlign: TextAlign.center, style: TextStyle(fontSize: 13, color: c.textSecondary)),
            const SizedBox(height: 14),
            _ActionPill(
              icon: Icons.download_rounded,
              label: '下载原文件',
              accent: true,
              onTap: _downloading ? null : _download,
            ),
          ],
        ),
      ),
    );
  }
}

class _ActionPill extends StatelessWidget {
  const _ActionPill({required this.icon, required this.label, this.onTap, this.accent = false});
  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  final bool accent;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final enabled = onTap != null;
    final fg = !enabled ? c.textTertiary : (accent ? c.accent : c.text);
    return Pressable(
      onTap: onTap,
      pressScale: 0.95,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        height: 28,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: accent
              ? c.accent.withValues(alpha: hi ? 0.22 : 0.14)
              : (hi ? c.hover : (c.isDark ? Colors.white.withValues(alpha: 0.06) : Colors.black.withValues(alpha: 0.04))),
          borderRadius: BorderRadius.circular(10),
          border: accent ? Border.all(color: c.accent.withValues(alpha: 0.35)) : null,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 14, color: fg),
            const SizedBox(width: 5),
            Text(label, style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500, color: fg)),
          ],
        ),
      ),
    );
  }
}
