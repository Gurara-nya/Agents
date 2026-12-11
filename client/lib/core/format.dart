import 'dart:math';

String formatTokenCount(int count) =>
    count.toString().replaceAllMapped(RegExp(r'\B(?=(\d{3})+(?!\d))'), (_) => ',');

String two(int n) => n.toString().padLeft(2, '0');

/// 聊天里显示的时间：今天只显示时分，其余显示月日。
String clockLabel(DateTime t, {DateTime? now}) {
  final n = now ?? DateTime.now();
  final local = t.toLocal();
  final sameDay = local.year == n.year && local.month == n.month && local.day == n.day;
  final hm = '${two(local.hour)}:${two(local.minute)}';
  if (sameDay) return hm;
  return '${local.month}月${local.day}日 $hm';
}

String relativeLabel(DateTime t, {DateTime? now}) {
  final n = now ?? DateTime.now();
  final d = n.difference(t);
  if (d.inSeconds < 45) return '刚刚';
  if (d.inMinutes < 60) return '${d.inMinutes} 分钟前';
  if (d.inHours < 24) return '${d.inHours} 小时前';
  return '${d.inDays} 天前';
}

final _rng = Random.secure();

/// 客户端生成的 ID，用于 clientMessageId 等幂等键。
String newId([String prefix = 'c']) {
  final b = List<int>.generate(12, (_) => _rng.nextInt(256));
  final hex = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  return '${prefix}_$hex';
}

String shortId(String id, {int keep = 10}) => id.length <= keep ? id : '${id.substring(0, keep)}…';

/// 人类可读的文件大小：`854 B`、`1.3 KB`、`2.4 MB`、`1.1 GB`。
String formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(bytes < 10 * 1024 ? 1 : 0)} KB';
  if (bytes < 1024 * 1024 * 1024) return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
}
