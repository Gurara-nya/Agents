import 'package:material_ui/material_ui.dart';

import '../../data/models.dart';

/// 讨论回复的阶段标注：“立论 · 0.70”“第 1 轮质询 · 反方”“裁决 · 待你决定”。
String debateCaption(DebateStamp s) {
  final conf = s.confidence == null ? '' : ' · ${s.confidence!.toStringAsFixed(2)}';
  return switch (s.phase) {
    DebatePhase.position => '立论$conf',
    DebatePhase.challenge => '第 ${s.round} 轮质询${s.advocate ? ' · 反方' : ''}',
    DebatePhase.rebuttal => '第 ${s.round} 轮答辩$conf',
    DebatePhase.verdict || DebatePhase.done => s.needsUser ? '裁决 · 待你决定' : '裁决',
  };
}

IconData debateIcon(DebatePhase? phase) => switch (phase) {
      DebatePhase.position => Icons.flag_outlined,
      DebatePhase.challenge => Icons.bolt_rounded,
      DebatePhase.rebuttal => Icons.reply_rounded,
      DebatePhase.verdict || DebatePhase.done => Icons.gavel_rounded,
      null => Icons.forum_outlined,
    };
