import 'models.dart';

/// 演示模式里“主机上的文件夹”：一台 Windows 电脑的常用位置、两块磁盘，演示项目在 D:\work 下。
HostDirListing demoHostFolders(
  String? path, {
  required List<({String id, String name, String path})> projects,
  bool hidden = false,
}) {
  const home = r'C:\Users\demo';
  final tree = <String, List<String>>{
    r'C:\': ['Program Files', 'Users', 'Windows', if (hidden) r'$Recycle.Bin'],
    r'C:\Users': ['demo', 'Public'],
    home: ['Desktop', 'Documents', 'Downloads', 'Pictures', if (hidden) '.ssh'],
    '$home\\Documents': ['Agents Projects', '笔记', '论文'],
    '$home\\Documents\\Agents Projects': ['demo-site'],
    '$home\\Desktop': ['临时'],
    r'D:\': ['work', '资料'],
    r'D:\work': ['agents-workbench', 'file-sync', 'sandbox', 'website'],
  };
  const repos = {
    r'D:\work\agents-workbench',
    r'D:\work\file-sync',
    r'D:\work\website',
    r'C:\Users\demo\Documents\Agents Projects\demo-site',
  };
  String norm(String p) => p.length > 3 && (p.endsWith(r'\') || p.endsWith('/')) ? p.substring(0, p.length - 1) : p;
  String? projectAt(String p) => projects.where((x) => norm(x.path).toLowerCase() == p.toLowerCase()).firstOrNull?.id;

  if (path == null || path.isEmpty) {
    return HostDirListing(
      path: '',
      shortcuts: [
        const HostDirShortcut(label: '主目录', path: home, kind: 'home'),
        const HostDirShortcut(label: '桌面', path: '$home\\Desktop', kind: 'folder'),
        const HostDirShortcut(label: '文档', path: '$home\\Documents', kind: 'folder'),
        const HostDirShortcut(label: '下载', path: '$home\\Downloads', kind: 'folder'),
        const HostDirShortcut(label: 'Agents 项目目录', path: '$home\\Documents\\Agents Projects', kind: 'projectsHome'),
        for (final p in projects) HostDirShortcut(label: p.name, path: p.path, kind: 'project'),
        const HostDirShortcut(label: 'C:', path: r'C:\', kind: 'drive'),
        const HostDirShortcut(label: 'D:', path: r'D:\', kind: 'drive'),
      ],
    );
  }
  final p = path.length == 2 && path.endsWith(':') ? '$path\\' : norm(path);
  final isDrive = p.length == 3 && p.endsWith(r':\');
  final cut = p.lastIndexOf(r'\');
  final parent = isDrive ? '' : (cut <= 2 ? '${p.substring(0, 2)}\\' : p.substring(0, cut));
  final children = tree[p] ?? const <String>[];
  return HostDirListing(
    path: p,
    parent: parent,
    git: repos.contains(p),
    projectId: projectAt(p),
    items: [
      for (final name in children)
        () {
          final full = isDrive ? '$p$name' : '$p\\$name';
          return HostDirEntry(name: name, path: full, git: repos.contains(full), projectId: projectAt(full));
        }(),
    ],
  );
}
