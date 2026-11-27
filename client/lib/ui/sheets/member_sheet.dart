import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../widgets/common.dart';
import '../widgets/member_avatar.dart';
import 'sheet.dart';

Future<void> showMemberSheet(BuildContext context, String memberId) =>
    showAdaptiveSheet<void>(context, builder: (_) => _MemberBody(memberId: memberId));

class _MemberBody extends StatelessWidget {
  const _MemberBody({required this.memberId});
  final String memberId;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final n = app.member(memberId);
    if (n == null) return const SizedBox(height: 120);
    final room = app.room;
    final session = room?.sessions[memberId];
    return ValueListenableBuilder<Member>(
      valueListenable: n,
      builder: (context, m, _) {
        final c = context.colors;
        final style = memberStyle(m.id);
        return SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  MemberAvatar(memberId: m.id, size: 64, status: m.status, queued: m.queued),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(m.name, style: context.textStyles.headlineSmall?.copyWith(color: style.solid)),
                        const SizedBox(height: 2),
                        Text('${m.vendor.label} · ${m.vendor.runtime}', style: TextStyle(fontSize: 12.5, color: c.textSecondary)),
                      ],
                    ),
                  ),
                  IconAction(icon: Icons.close_rounded, tooltip: '关闭', onTap: () => Navigator.of(context).maybePop()),
                ],
              ),
              const SizedBox(height: 16),
              SheetRow(
                label: '模型',
                icon: Icons.memory_rounded,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(m.model, style: monoStyle(context, size: 12.5, weight: FontWeight.w600)),
                    const SizedBox(width: 8),
                    m.modelVerified
                        ? Tag('已验证', color: c.success, filled: true, icon: Icons.verified_rounded)
                        : Tag('待首轮验证', color: c.warning, filled: true),
                  ],
                ),
              ),
              SheetRow(
                label: '状态',
                icon: Icons.bolt_rounded,
                child: Text(
                  m.activity == null ? m.status.label : '${m.status.label} · ${m.activity}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.right,
                  style: TextStyle(fontSize: 12.5, color: c.text),
                ),
              ),
              SheetRow(
                label: '排队',
                icon: Icons.queue_rounded,
                child: Text(m.queued == 0 ? '无' : '${m.queued} 条来信等待', style: TextStyle(fontSize: 12.5, color: c.text)),
              ),
              if (session != null)
                SheetRow(
                  label: m.vendor.sessionKey,
                  icon: Icons.fingerprint_rounded,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Text(session, maxLines: 1, overflow: TextOverflow.ellipsis, style: monoStyle(context, size: 11.5)),
                      ),
                      IconAction(
                        icon: Icons.content_copy_rounded,
                        size: 26,
                        iconSize: 13,
                        tooltip: '复制会话 ID',
                        onTap: () => Clipboard.setData(ClipboardData(text: session)),
                      ),
                    ],
                  ),
                ),
              if (m.unavailableReason != null)
                Container(
                  margin: const EdgeInsets.only(top: 8),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: c.danger.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text('模型不可用：${m.unavailableReason}', style: TextStyle(fontSize: 12.5, color: c.danger)),
                ),
              const SizedBox(height: 6),
              Text(
                '每个群各有一条独立的原生会话；成员每次只执行一轮，忙时来信排队。',
                style: TextStyle(fontSize: 11.5, height: 1.5, color: c.textTertiary),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () => ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                        const SnackBar(content: Text('切换模型：接口占位（Codex 走 model/list，agy 走 configOptions）')),
                      ),
                      icon: const Icon(Icons.swap_horiz_rounded, size: 18),
                      label: const Text('切换模型'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton.icon(
                      style: FilledButton.styleFrom(backgroundColor: c.danger, foregroundColor: Colors.white),
                      onPressed: m.status.isActive ? () => app.cancelTurn(m.id) : null,
                      icon: const Icon(Icons.stop_circle_outlined, size: 18),
                      label: const Text('取消当前回合'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}
