import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../data/models.dart';
import '../state/app_controller.dart';
import '../state/room_controller.dart';

/// 文件分类与视觉样式（用于 Markdown 文件胶囊、文件列表与预览顶栏）。
@immutable
class FileVisual {
  const FileVisual({
    required this.icon,
    required this.badge,
    required this.darkColor,
    required this.lightColor,
    required this.category,
  });

  final IconData icon;
  final String badge;
  final Color darkColor;
  final Color lightColor;
  final String category;

  Color color(bool isDark) => isDark ? darkColor : lightColor;
}

/// 根据文件名或路径判断文件类型图标、徽章和语义色。
FileVisual fileVisualOf(String pathOrName) {
  final clean = pathOrName.trim();
  final base = clean.split(RegExp(r'[\\/]')).last;
  final dot = base.lastIndexOf('.');
  final ext = dot > 0 && dot < base.length - 1 ? base.substring(dot + 1).toLowerCase() : '';
  return switch (ext) {
    'pdf' => const FileVisual(
        icon: Icons.picture_as_pdf_rounded,
        badge: 'PDF',
        darkColor: Color(0xFFFF6B6B),
        lightColor: Color(0xFFD92D20),
        category: 'pdf',
      ),
    'md' || 'markdown' || 'mdx' => const FileVisual(
        icon: Icons.article_outlined,
        badge: 'MD',
        darkColor: Color(0xFF64B5F6),
        lightColor: Color(0xFF1D4ED8),
        category: 'markdown',
      ),
    'png' || 'jpg' || 'jpeg' || 'jfif' || 'webp' || 'gif' || 'bmp' || 'tif' || 'tiff' || 'ico' || 'avif' || 'svg' =>
      const FileVisual(
        icon: Icons.image_outlined,
        badge: '图片',
        darkColor: Color(0xFF34D399),
        lightColor: Color(0xFF059669),
        category: 'image',
      ),
    'doc' || 'docx' => const FileVisual(
        icon: Icons.description_outlined,
        badge: 'Word',
        darkColor: Color(0xFF60A5FA),
        lightColor: Color(0xFF2563EB),
        category: 'document',
      ),
    'xls' || 'xlsx' || 'csv' || 'tsv' => FileVisual(
        icon: Icons.table_chart_outlined,
        badge: ext == 'csv' || ext == 'tsv' ? ext.toUpperCase() : 'Excel',
        darkColor: const Color(0xFF4ADE80),
        lightColor: const Color(0xFF15803D),
        category: 'table',
      ),
    'ppt' || 'pptx' => const FileVisual(
        icon: Icons.slideshow_outlined,
        badge: 'PPT',
        darkColor: Color(0xFFFB923C),
        lightColor: Color(0xFFEA580C),
        category: 'slides',
      ),
    'zip' || 'tar' || 'gz' || '7z' || 'rar' => FileVisual(
        icon: Icons.folder_zip_outlined,
        badge: ext.toUpperCase(),
        darkColor: const Color(0xFFFBBF24),
        lightColor: const Color(0xFFD97706),
        category: 'archive',
      ),
    'diff' || 'patch' => const FileVisual(
        icon: Icons.difference_outlined,
        badge: 'Diff',
        darkColor: Color(0xFF2DD4BF),
        lightColor: Color(0xFF0D9488),
        category: 'diff',
      ),
    'mp3' || 'wav' || 'ogg' || 'oga' || 'opus' || 'flac' || 'm4a' || 'aac' => const FileVisual(
        icon: Icons.audio_file_outlined,
        badge: '音频',
        darkColor: Color(0xFFF472B6),
        lightColor: Color(0xFFDB2777),
        category: 'audio',
      ),
    'mp4' || 'm4v' || 'webm' || 'ogv' || 'mov' || 'mkv' || 'avi' => const FileVisual(
        icon: Icons.video_file_outlined,
        badge: '视频',
        darkColor: Color(0xFFF472B6),
        lightColor: Color(0xFFDB2777),
        category: 'video',
      ),
    'py' ||
    'dart' ||
    'js' ||
    'jsx' ||
    'ts' ||
    'tsx' ||
    'json' ||
    'jsonl' ||
    'yaml' ||
    'yml' ||
    'toml' ||
    'c' ||
    'h' ||
    'cpp' ||
    'cxx' ||
    'hpp' ||
    'cs' ||
    'java' ||
    'go' ||
    'rs' ||
    'sql' ||
    'sh' ||
    'ps1' ||
    'bat' ||
    'cmd' ||
    'rb' ||
    'php' ||
    'html' ||
    'htm' ||
    'css' ||
    'scss' ||
    'xml' ||
    'vue' ||
    'tex' =>
      FileVisual(
        icon: Icons.code_rounded,
        badge: ext.toUpperCase(),
        darkColor: const Color(0xFFC084FC),
        lightColor: const Color(0xFF7C3AED),
        category: 'code',
      ),
    'txt' || 'log' || 'out' || 'rst' || 'ini' || 'cfg' || 'conf' || 'env' || 'properties' => FileVisual(
        icon: Icons.notes_rounded,
        badge: ext.isEmpty ? '文本' : ext.toUpperCase(),
        darkColor: const Color(0xFF94A3B8),
        lightColor: const Color(0xFF475569),
        category: 'text',
      ),
    _ => FileVisual(
        icon: Icons.insert_drive_file_outlined,
        badge: ext.isEmpty ? '文件' : ext.toUpperCase(),
        darkColor: const Color(0xFF94A3B8),
        lightColor: const Color(0xFF475569),
        category: 'other',
      ),
  };
}

/// 解析后的文件引用：自动把 Windows 绝对路径（忽略盘符大小写与斜杠差异）映射为项目相对 POSIX 路径，
/// 彻底避免把绝对路径传给 `/api/v1/projects/{id}/files/preview` 触发 `请传入项目相对路径，分隔符为 /`。
@immutable
class ResolvedFileRef {
  const ResolvedFileRef({
    required this.rawPath,
    required this.fileName,
    required this.label,
    this.projectId,
    this.relativePath,
    this.roomId,
    this.artifactId,
    this.localAbsolutePath,
  });

  final String rawPath;
  final String fileName;
  final String label;
  final String? projectId;
  final String? relativePath;
  final String? roomId;
  final String? artifactId;
  final String? localAbsolutePath;

  bool get hasProjectFile => projectId != null && relativePath != null && relativePath!.isNotEmpty;
  bool get hasArtifact => roomId != null && artifactId != null;
  bool get hasLocalPath => localAbsolutePath != null && localAbsolutePath!.isNotEmpty;
  String get displayPath => relativePath ?? rawPath;
}

final _winAbsRe = RegExp(r'^[A-Za-z]:[\\/]');

/// 清洗 Markdown / file:// / 引号包裹的原始路径，并统一分隔符为 `/`。
String cleanRawFileDestination(String raw) {
  var s = raw.trim();
  if (s.startsWith('<') && s.endsWith('>') && s.length >= 2) {
    s = s.substring(1, s.length - 1).trim();
  }
  if ((s.startsWith('"') && s.endsWith('"')) || (s.startsWith("'") && s.endsWith("'"))) {
    s = s.substring(1, s.length - 1).trim();
  }
  if (s.toLowerCase().startsWith('file://')) {
    s = s.substring(7);
    if (s.toLowerCase().startsWith('localhost/')) {
      s = s.substring('localhost'.length);
    }
    if (s.startsWith('/') && s.length >= 3 && s[2] == ':') {
      // file:///G:/Workshop/... -> G:/Workshop/...
      s = s.substring(1);
    }
    try {
      s = Uri.decodeFull(s);
    } on Object {
      // 保留原字符串（含非法百分号编码时）
    }
  }
  // 去掉可选的行号锚点 #L12 或 :12:3（仅对非盘符冒号）。
  final hash = s.indexOf('#');
  if (hash > 0) s = s.substring(0, hash);
  return s.trim();
}

bool isAbsoluteFilePath(String path) {
  final s = path.trim();
  return _winAbsRe.hasMatch(s) || s.startsWith(r'\\') || s.startsWith('//') || s.startsWith('/');
}

/// 是否像是一个可点击的文件路径链接（排除 http/https/mailto 等网页协议）。
bool isFileLinkDestination(String raw) {
  final s = cleanRawFileDestination(raw);
  if (s.isEmpty) return false;
  final lower = s.toLowerCase();
  if (lower.startsWith('http://') ||
      lower.startsWith('https://') ||
      lower.startsWith('mailto:') ||
      lower.startsWith('tel:') ||
      lower.startsWith('conversation://') ||
      lower.startsWith('codex://')) {
    return false;
  }
  if (raw.trim().toLowerCase().startsWith('file://')) return true;
  if (_winAbsRe.hasMatch(s) || s.startsWith(r'\\') || s.startsWith('/')) return true;
  // 相对路径：含斜杠或常见文件扩展名。
  if (s.contains('/') || s.contains(r'\')) return true;
  return RegExp(r'\.[A-Za-z0-9]{1,8}$').hasMatch(s);
}

bool isWebUrlDestination(String raw) {
  final s = cleanRawFileDestination(raw).toLowerCase();
  return s.startsWith('http://') || s.startsWith('https://');
}

String _normSlashes(String path) {
  var s = path.replaceAll(r'\', '/');
  while (s.length > 1 && s.endsWith('/') && !_winAbsRe.hasMatch(s) && s != '//') {
    s = s.substring(0, s.length - 1);
  }
  // Windows 盘符根目录如 G:/ 保持原样，子目录去掉尾斜杠。
  if (_winAbsRe.hasMatch(s) && s.length > 3 && s.endsWith('/')) {
    s = s.substring(0, s.length - 1);
  }
  return s;
}

/// 折叠路径中的 `.` 和 `..`，若越界（以 `..` 开头）返回 null。
String? normalizeRelativePosix(String rel) {
  final s = rel.replaceAll(r'\', '/').trim();
  if (s.isEmpty || isAbsoluteFilePath(s)) return null;
  final out = <String>[];
  for (final seg in s.split('/')) {
    if (seg.isEmpty || seg == '.') continue;
    if (seg == '..') {
      if (out.isEmpty) return null;
      out.removeLast();
    } else {
      out.add(seg);
    }
  }
  return out.isEmpty ? null : out.join('/');
}

/// 若 [absPath] 位于 [rootPath] 之下（Windows 盘符与大小写不敏感），返回相对 POSIX 路径。
String? relativizeUnderRoot(String absPath, String rootPath) {
  final a = _normSlashes(absPath);
  final r = _normSlashes(rootPath);
  if (a.isEmpty || r.isEmpty) return null;
  final aLower = a.toLowerCase();
  final rLower = r.toLowerCase();
  if (aLower == rLower) return null;
  final prefix = rLower.endsWith('/') ? rLower : '$rLower/';
  if (!aLower.startsWith(prefix)) return null;
  return normalizeRelativePosix(a.substring(prefix.length));
}

String joinLocalNativePath(String rootPath, String relPosix) {
  final sep = Platform.isWindows ? r'\' : '/';
  final r = rootPath.replaceAll(RegExp(r'[\\/]+$'), '');
  final rel = relPosix.replaceAll('/', sep).replaceAll(r'\', sep);
  return '$r$sep$rel';
}

/// 将任意文件路径（项目相对路径、Windows 绝对路径、`file:///`、子目录相对路径）统一解析为可用于预览、下载与本地定位的引用。
ResolvedFileRef resolveFileRef(
  AppController app, {
  required String rawPath,
  String? label,
  RoomController? room,
  String? preferredProjectId,
  String? projectPath,
  String? cwd,
}) {
  final cleaned = cleanRawFileDestination(rawPath);
  final fileName = cleaned.split(RegExp(r'[\\/]')).where((e) => e.isNotEmpty).lastOrNull ?? cleaned;
  final shownLabel = (label != null && label.trim().isNotEmpty) ? label.trim() : fileName;

  // 1. 优先检查后端已给的合法项目相对路径。
  final activeRoom = room ?? app.roomController;
  final roomProjectId = preferredProjectId ??
      (activeRoom != null ? app.roomById(activeRoom.roomId)?.projectId : null) ??
      app.projectId;
  final preferredRel = projectPath == null ? null : normalizeRelativePosix(projectPath);
  if (preferredRel != null && roomProjectId != null) {
    final proj = app.projects.where((p) => p.id == roomProjectId).firstOrNull;
    final abs = proj != null && proj.path.isNotEmpty ? joinLocalNativePath(proj.path, preferredRel) : null;
    return ResolvedFileRef(
      rawPath: cleaned,
      fileName: fileName,
      label: shownLabel,
      projectId: roomProjectId,
      relativePath: preferredRel,
      localAbsolutePath: abs,
    );
  }

  // 2. 若是绝对路径：遍历所有已登记项目（当前项目优先，再按最长根路径匹配，Windows 大小写不敏感）。
  if (isAbsoluteFilePath(cleaned)) {
    final ordered = <Project>[
      if (roomProjectId != null) ...app.projects.where((p) => p.id == roomProjectId),
      ...app.projects.where((p) => p.id != roomProjectId),
    ];
    Project? bestProject;
    String? bestRel;
    var bestRootLen = -1;
    for (final p in ordered) {
      if (p.path.isEmpty) continue;
      final rel = relativizeUnderRoot(cleaned, p.path);
      if (rel != null) {
        final len = _normSlashes(p.path).length;
        if (bestProject == null || (p.id == roomProjectId && bestProject.id != roomProjectId) || len > bestRootLen) {
          bestProject = p;
          bestRel = rel;
          bestRootLen = len;
        }
      }
    }
    final nativeAbs = Platform.isWindows ? cleaned.replaceAll('/', r'\') : cleaned;
    if (bestProject != null && bestRel != null) {
      return ResolvedFileRef(
        rawPath: cleaned,
        fileName: fileName,
        label: shownLabel,
        projectId: bestProject.id,
        relativePath: bestRel,
        localAbsolutePath: nativeAbs,
      );
    }
    // 未落入已登记项目，但看是否匹配当前圆桌的 Artifact。
    final matchedArt = _matchArtifact(activeRoom, cleaned, fileName);
    return ResolvedFileRef(
      rawPath: cleaned,
      fileName: fileName,
      label: shownLabel,
      roomId: matchedArt != null ? activeRoom?.roomId : null,
      artifactId: matchedArt?.id,
      localAbsolutePath: nativeAbs,
    );
  }

  // 3. 相对路径：结合可选 cwd 子目录计算相对项目根的 POSIX 路径。
  var rel = normalizeRelativePosix(cleaned);
  String? pid = roomProjectId;
  String? abs;
  if (rel != null && cwd != null && cwd.isNotEmpty) {
    for (final p in app.projects) {
      if (p.path.isEmpty) continue;
      final cwdRel = relativizeUnderRoot(cwd, p.path);
      if (cwdRel != null) {
        final joined = normalizeRelativePosix('$cwdRel/$rel');
        if (joined != null) {
          pid = p.id;
          rel = joined;
          abs = joinLocalNativePath(p.path, joined);
          break;
        }
      }
    }
  }
  if (rel != null && pid != null) {
    final proj = app.projects.where((p) => p.id == pid).firstOrNull;
    abs ??= proj != null && proj.path.isNotEmpty ? joinLocalNativePath(proj.path, rel) : null;
    return ResolvedFileRef(
      rawPath: cleaned,
      fileName: fileName,
      label: shownLabel,
      projectId: pid,
      relativePath: rel,
      localAbsolutePath: abs,
    );
  }

  final matchedArt = _matchArtifact(activeRoom, cleaned, fileName);
  return ResolvedFileRef(
    rawPath: cleaned,
    fileName: fileName,
    label: shownLabel,
    roomId: matchedArt != null ? activeRoom?.roomId : null,
    artifactId: matchedArt?.id,
  );
}

Artifact? _matchArtifact(RoomController? room, String cleaned, String fileName) {
  if (room == null) return null;
  final norm = _normSlashes(cleaned).toLowerCase();
  final base = fileName.toLowerCase();
  for (final a in room.artifacts) {
    final ap = a.path;
    if (ap != null && ap.isNotEmpty) {
      final an = _normSlashes(ap).toLowerCase();
      if (an == norm || norm.endsWith('/$an')) return a;
    }
  }
  for (final a in room.artifacts) {
    if (a.title.toLowerCase() == base || (a.path?.split(RegExp(r'[\\/]')).last.toLowerCase() == base)) {
      return a;
    }
  }
  return null;
}
