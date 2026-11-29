import 'package:material_ui/material_ui.dart';

import '../members/agent_page.dart';

/// 审批规则已并入成员单页「权限」标签，保留此转发入口以兼容既有调用点。
Future<void> showApprovalRulesSheet(
  BuildContext context, {
  required String roomId,
  required String memberId,
}) =>
    showAgentPage(context, memberId, roomId: roomId, initialTab: AgentPageTab.permission);
