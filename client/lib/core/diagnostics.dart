import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'platform.dart';

/// 客户端诊断日志环形缓冲（F8）：替代静默吞错，供设置页「复制诊断信息」一键导出。
@immutable
class DiagEntry {
  const DiagEntry({
    required this.at,
    required this.source,
    required this.message,
    this.detail,
  });

  final DateTime at;
  final String source;
  final String message;
  final String? detail;

  String formatLine() {
    final ts = at.toIso8601String();
    final extra = detail == null || detail!.isEmpty ? '' : ' | $detail';
    return '[$ts] [$source] $message$extra';
  }
}

class DiagLog {
  DiagLog._();

  static const int maxEntries = 100;
  static final Queue<DiagEntry> _entries = Queue<DiagEntry>();

  static List<DiagEntry> get entries => List.unmodifiable(_entries);

  static void record(String source, Object error, [StackTrace? stack]) {
    final msg = '$error'.replaceAll('\r', ' ').replaceAll('\n', ' ').trim();
    final detail = stack?.toString().split('\n').take(3).join(' <- ').trim();
    if (_entries.length >= maxEntries) _entries.removeFirst();
    _entries.addLast(DiagEntry(
      at: DateTime.now(),
      source: source,
      message: msg.isEmpty ? error.runtimeType.toString() : msg,
      detail: detail,
    ));
  }

  static void info(String source, String message) {
    if (_entries.length >= maxEntries) _entries.removeFirst();
    _entries.addLast(DiagEntry(at: DateTime.now(), source: source, message: message));
  }

  static void clear() => _entries.clear();

  static String buildReport({
    required String clientVersion,
    required bool isDemo,
    required String serverUrl,
    required String deviceName,
    String? hostName,
    String? hostVersion,
    int? latencyMs,
    Set<String> capabilities = const {},
    String? activeRoomId,
    int loadedRooms = 0,
  }) {
    final buf = StringBuffer()
      ..writeln('# Agents Client Diagnostics')
      ..writeln('- generatedAt: ${DateTime.now().toIso8601String()}')
      ..writeln('- clientVersion: $clientVersion')
      ..writeln('- os: ${NativePlatform.operatingSystem} ${NativePlatform.operatingSystemVersion}')
      ..writeln('- mode: ${isDemo ? 'demo' : 'remote'}')
      ..writeln('- serverUrl: ${isDemo ? 'local-mock' : serverUrl}')
      ..writeln('- deviceName: $deviceName')
      ..writeln('- host: ${hostName ?? '-'} (${hostVersion ?? '-'})')
      ..writeln('- latencyMs: ${latencyMs ?? '-'}')
      ..writeln('- activeRoomId: ${activeRoomId ?? '-'} (cachedControllers: $loadedRooms)')
      ..writeln('- capabilities (${capabilities.length}): ${(capabilities.toList()..sort()).join(', ')}')
      ..writeln()
      ..writeln('## Recent Client Events / Errors (${_entries.length}/$maxEntries)');
    if (_entries.isEmpty) {
      buf.writeln('(none)');
    } else {
      for (final e in _entries) {
        buf.writeln(e.formatLine());
      }
    }
    return buf.toString();
  }
}
