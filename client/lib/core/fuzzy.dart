/// 文件名 / 路径的模糊匹配与排序，与主机 `room_server/file_search.py` 的规则一致：
/// 完全同名 > 去掉扩展名同名 > 名称前缀 > 名称包含 > 路径包含 > 名称子序列 > 路径子序列；
/// 含 `/` 的关键词按路径匹配，空格分隔的多个关键词须全部命中。
library;

const _separators = '/\\_-. ';

int? _subsequence(String text, String query) {
  var score = 0;
  var run = 0;
  var at = 0;
  var previous = -2;
  for (final ch in query.split('')) {
    final found = text.indexOf(ch, at);
    if (found < 0) return null;
    if (found == previous + 1) {
      run += 1;
      score += 6 + run * 2;
    } else {
      run = 0;
      score -= (found - at).clamp(0, 12);
    }
    if (found == 0 || _separators.contains(text[found - 1])) score += 10;
    previous = found;
    at = found + 1;
  }
  return score;
}

/// 单个关键词（已转小写）对一项的得分；null 表示不匹配。
int? fuzzyPathScore(String path, String name, String token) {
  final n = name.toLowerCase();
  final p = path.toLowerCase();
  if (token.contains('/')) {
    final t = token.replaceAll(RegExp(r'^/+|/+$'), '');
    if (t.isEmpty) return null;
    if (p == t) return 9000;
    if (p.startsWith(t)) return 7600 - p.length;
    final idx = p.indexOf(t);
    if (idx >= 0) return 5200 - idx - p.length ~/ 4;
    final f = _subsequence(p, t);
    return f == null ? null : 1500 + f - p.length ~/ 3;
  }
  if (n == token) return 10000 - p.length ~/ 4;
  final dot = n.lastIndexOf('.');
  final stem = dot > 0 ? n.substring(0, dot) : n;
  if (stem == token) return 9500 - p.length ~/ 4;
  if (n.startsWith(token)) return 8000 - n.length - p.length ~/ 6;
  var idx = n.indexOf(token);
  if (idx >= 0) {
    final bonus = _separators.contains(n[idx - 1]) ? 300 : 0;
    return 6000 + bonus - idx * 8 - p.length ~/ 6;
  }
  idx = p.indexOf(token);
  if (idx >= 0) return 3800 - idx ~/ 2 - p.length ~/ 4;
  var f = _subsequence(n, token);
  if (f != null) return 2400 + f * 4 - p.length ~/ 4;
  f = _subsequence(p, token);
  return f == null ? null : 900 + f - p.length ~/ 3;
}

/// 多个关键词（空格分隔）的总分；任一关键词不匹配时返回 null。
int? fuzzyQueryScore(String path, String name, String query) {
  final tokens = query.replaceAll(r'\', '/').toLowerCase().split(RegExp(r'\s+')).where((t) => t.isNotEmpty);
  var total = 0;
  var any = false;
  for (final t in tokens) {
    final s = fuzzyPathScore(path, name, t);
    if (s == null) return null;
    total += s;
    any = true;
  }
  return any ? total : 0;
}

/// 返回 [text] 中与 [query] 子序列 / 子串匹配的字符下标（用于高亮）。不匹配返回空集合。
Set<int> fuzzyHighlights(String text, String query) {
  final t = text.toLowerCase();
  final out = <int>{};
  for (final token in query.toLowerCase().split(RegExp(r'[\s/\\]+')).where((s) => s.isNotEmpty)) {
    final idx = t.indexOf(token);
    if (idx >= 0) {
      for (var i = idx; i < idx + token.length; i++) {
        out.add(i);
      }
      continue;
    }
    var at = 0;
    final hits = <int>[];
    for (final ch in token.split('')) {
      final found = t.indexOf(ch, at);
      if (found < 0) {
        hits.clear();
        break;
      }
      hits.add(found);
      at = found + 1;
    }
    out.addAll(hits);
  }
  return out;
}
