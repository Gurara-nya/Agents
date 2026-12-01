import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/file_links.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../data/remote_backend.dart';
import '../../state/app_controller.dart';
import '../context/diff_view.dart';
import '../widgets/common.dart';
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
  })  : projectId = null,
        attachmentId = null;

  const PreviewTarget.attachment({
    required String this.roomId,
    required String this.attachmentId,
    required this.title,
  })  : projectId = null,
        artifactId = null,
        path = title,
        localPath = null;

  const PreviewTarget.localFile({
    required String this.localPath,
    String? title,
  })  : projectId = null,
        roomId = null,
        artifactId = null,
        attachmentId = null,
        path = localPath,
        title = title ?? localPath;

  static PreviewTarget? fromResolved(ResolvedFileRef r) {
    if (r.hasProjectFile) {
      return PreviewTarget.projectFile(
        projectId: r.projectId!,
        path: r.relativePath!,
        title: r.label,
        localPath: r.localAbsolutePath,
      );
    }
    if (r.hasArtifact) {
      return PreviewTarget.artifact(
        roomId: r.roomId!,
        artifactId: r.artifactId!,
        title: r.label,
        path: r.displayPath,
        localPath: r.localAbsolutePath,
      );
    }
    if (r.hasLocalPath) {
      return PreviewTarget.localFile(localPath: r.localAbsolutePath!, title: r.label);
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

  bool get isArtifact => artifactId != null;
  bool get isAttachment => attachmentId != null;
  bool get isProjectFile => projectId != null && path != null && !isArtifact && !isAttachment;
  bool get isLocalOnly => !isArtifact && !isAttachment && !isProjectFile && localPath != null;
}

Future<void> showFilePreviewSheet(BuildContext context, PreviewTarget target) => showAdaptiveSheet<void>(
      context,
      maxWidth: 960,
      builder: (_) => FilePreviewSheet(target: target),
    );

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
  return PreviewTarget.fromResolved(resolved) ?? target;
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
      if (!app.isLocalHost) {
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
      if (effectiveTarget != null)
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
  const FilePreviewSheet({super.key, required this.target});
  final PreviewTarget target;

  @override
  State<FilePreviewSheet> createState() => _FilePreviewSheetState();
}

class _FilePreviewSheetState extends State<FilePreviewSheet> {
  FilePreviewData? _data;
  Uint8List? _raster;
  bool _loading = true;
  bool _loadingMore = false;
  bool _loadingRaster = false;
  bool _rawMarkdown = false;
  bool _pdfTextMode = false;
  int _page = 0;
  int _loadSeq = 0;
  int _rasterSeq = 0;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load({int? page, int offset = 0, bool append = false}) async {
    if (!mounted) return;
    final app = AppScope.read(context);
    final p = page ?? _page;
    final seq = append ? _loadSeq : ++_loadSeq;
    if (!append) _rasterSeq++;
    setState(() {
      if (append) {
        _loadingMore = true;
      } else {
        _loading = true;
        _error = null;
        _raster = null;
        _loadingRaster = false;
      }
      _page = p;
    });
    try {
      final t = _normalizeTarget(app, widget.target);
      if (t.isLocalOnly) {
        await _loadLocalFile(app, t, seq);
        return;
      }
      final res = t.isAttachment
          ? await app.backend.previewAttachment(t.roomId!, t.attachmentId!, page: p, offset: offset, limit: 80)
          : t.isArtifact
              ? await app.backend.previewArtifact(t.roomId!, t.artifactId!, page: p, offset: offset, limit: 80)
              : await app.backend.previewProjectFile(t.projectId!, t.path!, page: p, offset: offset, limit: 80);
      if (!mounted || seq != _loadSeq) return;
      if (append && _data != null) {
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
            offset: 0,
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
      setState(() {
        _error = '$e';
        _loading = false;
        _loadingMore = false;
      });
    }
  }

  /// 本机直连且文件不在已登记项目内时，直接读取本机磁盘预览（文本/Markdown/源码/图片，其余提供定位与另存为）。
  Future<void> _loadLocalFile(AppController app, PreviewTarget t, int seq) async {
    if (!app.isLocalHost) {
      setState(() {
        _error = '此文件不在已登记项目目录内，远程连接无法直接读取。';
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

  Future<void> _loadRaster(int page) async {
    if (!mounted) return;
    final app = AppScope.read(context);
    final rSeq = ++_rasterSeq;
    setState(() => _loadingRaster = true);
    try {
      final t = _normalizeTarget(app, widget.target);
      if (t.isLocalOnly) {
        if (mounted && rSeq == _rasterSeq) setState(() => _loadingRaster = false);
        return;
      }
      final bytes = t.isAttachment
          ? await app.backend.renderAttachment(t.roomId!, t.attachmentId!, page: page, edge: 1200)
          : t.isArtifact
              ? await app.backend.renderArtifact(t.roomId!, t.artifactId!, page: page, edge: 1200)
              : await app.backend.renderProjectFile(t.projectId!, t.path!, page: page, edge: 1200);
      if (!mounted || rSeq != _rasterSeq) return;
      setState(() {
        _raster = bytes;
        _loadingRaster = false;
      });
    } on Object {
      if (mounted && rSeq == _rasterSeq) setState(() => _loadingRaster = false);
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
    final visual = fileVisualOf(d?.name.isNotEmpty == true ? d!.name : (widget.target.path ?? widget.target.title));
    final height = MediaQuery.sizeOf(context).height * 0.84 - 24;
    return SizedBox(
      height: height,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 14, 12, 10),
            child: Row(
              children: [
                Icon(visual.icon, size: 20, color: visual.color(c.isDark)),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        d?.name.isNotEmpty == true ? d!.name : widget.target.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: monoStyle(context, size: 14, weight: FontWeight.w600, color: c.text),
                      ),
                      const SizedBox(height: 3),
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: [
                          if (d != null) Tag(_kindLabel(d.kind), color: c.accent),
                          if (d != null && d.size > 0) Tag(_fmtBytes(d.size), color: c.textSecondary, mono: true),
                          if (d?.encoding != null) Tag(d!.encoding!, color: c.textTertiary, mono: true),
                          if (d?.width != null && d?.height != null) Tag('${d!.width}×${d.height}', color: c.textTertiary, mono: true),
                          if (widget.target.path != null && widget.target.path != d?.name)
                            Text(widget.target.path!, style: monoStyle(context, size: 11, color: c.textTertiary)),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                if (d?.kind == 'markdown')
                  _ActionPill(
                    icon: _rawMarkdown ? Icons.article_outlined : Icons.code_rounded,
                    label: _rawMarkdown ? '渲染视图' : '源码',
                    onTap: () => setState(() => _rawMarkdown = !_rawMarkdown),
                  ),
                if (d?.kind == 'pdf') ...[
                  const SizedBox(width: 6),
                  _ActionPill(
                    icon: _pdfTextMode ? Icons.image_outlined : Icons.notes_rounded,
                    label: _pdfTextMode ? '页面预览' : '提取文本',
                    onTap: () {
                      setState(() => _pdfTextMode = !_pdfTextMode);
                      if (!_pdfTextMode && _raster == null) unawaited(_loadRaster(_page));
                    },
                  ),
                ],
                if (d?.text != null && d!.text!.isNotEmpty) ...[
                  const SizedBox(width: 6),
                  _ActionPill(
                    icon: Icons.content_copy_rounded,
                    label: '复制',
                    onTap: () {
                      Clipboard.setData(ClipboardData(text: d.text!));
                      ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(content: Text('已复制预览内容')));
                    },
                  ),
                ],
                const SizedBox(width: 6),
                _ActionPill(
                  icon: Icons.download_rounded,
                  label: '下载',
                  accent: true,
                  onTap: () => downloadPreviewTarget(context, widget.target),
                ),
                if (app.canRevealLocalFiles) ...[
                  const SizedBox(width: 6),
                  _ActionPill(
                    icon: Icons.folder_open_rounded,
                    label: '打开所在位置',
                    onTap: () => revealPreviewTarget(context, widget.target),
                  ),
                ],
                const SizedBox(width: 4),
                IconAction(icon: Icons.close_rounded, tooltip: '关闭', onTap: () => Navigator.of(context).maybePop()),
              ],
            ),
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
      return const Center(child: SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2)));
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
                  _ActionPill(
                    icon: Icons.download_rounded,
                    label: '下载原文件',
                    accent: true,
                    onTap: () => downloadPreviewTarget(context, widget.target),
                  ),
                  if (AppScope.of(context).canRevealLocalFiles)
                    _ActionPill(
                      icon: Icons.folder_open_rounded,
                      label: '打开所在位置',
                      onTap: () => revealPreviewTarget(context, widget.target),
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
                ? const Center(child: SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2)))
                : _raster != null
                    ? InteractiveViewer(
                        minScale: 0.4,
                        maxScale: 4.0,
                        child: Center(
                          child: Padding(
                            padding: const EdgeInsets.all(16),
                            child: Image.memory(_raster!, fit: BoxFit.contain),
                          ),
                        ),
                      )
                    : _downloadFallback(context, '暂不支持图片渲染，可直接下载原文件查看。'),
          ),
        ],
      );
    }

    // 仅下载 / 音视频
    if (d.downloadOnly || d.kind == 'audio' || d.kind == 'video' || d.kind == 'binary') {
      return _downloadFallback(
        context,
        d.kind == 'audio' || d.kind == 'video'
            ? '音视频文件建议使用本机播放器打开或下载查看。'
            : '此二进制文件暂不提供文本预览，请直接下载原文件。',
      );
    }

    // Diff 补丁
    if (d.kind == 'diff' && (d.text?.isNotEmpty ?? false)) {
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
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(22, 16, 22, 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            MarkdownText(d.text!, fontSize: 13.5),
            if (d.nextOffset != null) _loadMoreBar(d.nextOffset!),
          ],
        ),
      );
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
            child: Builder(
              builder: (context) {
                final colCount = d.rows.fold<int>(0, (maxC, row) => row.length > maxC ? row.length : maxC);
                if (d.rows.isEmpty || colCount == 0) {
                  return Center(child: Text('表格为空', style: TextStyle(color: c.textTertiary)));
                }
                return SingleChildScrollView(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Table(
                          defaultColumnWidth: const IntrinsicColumnWidth(),
                          border: TableBorder.all(color: c.divider, width: 0.7),
                          children: [
                            for (var r = 0; r < d.rows.length; r++)
                              TableRow(
                                decoration: r == 0 ? BoxDecoration(color: c.hover) : null,
                                children: [
                                  for (var col = 0; col < colCount; col++)
                                    Padding(
                                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                      child: SelectableText(
                                        col < d.rows[r].length ? d.rows[r][col] : '',
                                        style: monoStyle(
                                          context,
                                          size: 11.5,
                                          weight: r == 0 ? FontWeight.w600 : FontWeight.w400,
                                          color: r == 0 ? c.text : c.textSecondary,
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                          ],
                        ),
                      ),
                      if (d.nextOffset != null) _loadMoreBar(d.nextOffset!),
                    ],
                  ),
                );
              },
            ),
          ),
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
    return Column(
      children: [
        if (d.kind == 'pdf' && d.pages != null && d.pages! > 1) _pager(context, d.pages!),
        Expanded(
          child: Container(
            margin: const EdgeInsets.all(14),
            decoration: BoxDecoration(color: c.codeBg, borderRadius: BorderRadius.circular(12)),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(12, 12, 14, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SelectableText.rich(
                    TextSpan(
                      children: [
                        for (var i = 0; i < lines.length; i++) ...[
                          TextSpan(
                            text: '${(i + 1).toString().padLeft(4)}  ',
                            style: monoStyle(context, size: 11.5, color: c.textTertiary.withValues(alpha: 0.6)),
                          ),
                          TextSpan(
                            text: '${lines[i]}${i + 1 < lines.length ? '\n' : ''}',
                            style: monoStyle(context, size: 12, color: c.text),
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (d.nextOffset != null) _loadMoreBar(d.nextOffset!),
                  if (d.truncated)
                    Padding(
                      padding: const EdgeInsets.only(top: 10),
                      child: Text('文件较大，预览已截断；可点击右上角「下载」查看完整内容。',
                          style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
                    ),
                ],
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
          Text('第 ${_page + 1} / $pages 页', style: monoStyle(context, size: 12, color: c.textSecondary)),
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
            label: _loadingMore ? '正在加载更多…' : '继续加载更多内容',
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
              onTap: () => downloadPreviewTarget(context, widget.target),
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
