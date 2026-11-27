import 'dart:io' show Platform;

import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../sheets/member_sheet.dart';
import '../sheets/settings_sheet.dart';
import '../widgets/common.dart';
import '../widgets/connection_pill.dart';
import '../widgets/member_avatar.dart';
import '../widgets/orbit_logo.dart';

/// 左栏：品牌与连接状态、项目切换、群列表、群成员。
class Sidebar extends StatelessWidget {
  const Sidebar({super.key, this.onRoomOpened, this.framed = true});

  /// 窄屏下点群后跳到聊天页。
  final VoidCallback? onRoomOpened;

  /// 宽屏是浮动面板；窄屏铺满整页，不要外框。
  final bool framed;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final topInset = framed && Platform.isMacOS ? 22.0 : 0.0;

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(height: topInset),
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 14, 12, 10),
          child: Row(
            children: [
              const OrbitLogo(size: 30),
              const SizedBox(width: 10),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Agents', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, letterSpacing: -0.2, color: c.text)),
                  Text('多 AI 项目群', style: TextStyle(fontSize: 10.5, color: c.textTertiary, height: 1.2)),
                ],
              ),
              const Spacer(),
              ConnectionPill(onTap: () => showSettingsSheet(context)),
            ],
          ),
        ),
        const Padding(padding: EdgeInsets.symmetric(horizontal: 10), child: _ProjectSwitcher()),
        const SizedBox(height: 14),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: SectionLabel(
            '群聊',
            trailing: IconAction(
              icon: Icons.add_rounded,
              size: 24,
              iconSize: 16,
              tooltip: '新建群（接口占位）',
              onTap: () => ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                const SnackBar(content: Text('新建群：POST /api/v1/projects/{id}/rooms，尚未接入')),
              ),
            ),
          ),
        ),
        Expanded(
          flex: 5,
          child: ValueListenableBuilder<int>(
            valueListenable: app.roomsTick,
            builder: (context, _, _) {
              final project = app.project;
              if (project == null) return const SizedBox.shrink();
              final rooms = app.roomsOf(project);
              return ListView.builder(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                itemCount: rooms.length,
                itemBuilder: (context, i) => FadeSlideIn(
                  key: ValueKey('${project.id}/${rooms[i].id}'),
                  delay: Duration(milliseconds: 50 * i),
                  offset: const Offset(-12, 0),
                  child: _RoomTile(
                    room: rooms[i],
                    selected: rooms[i].id == app.roomId,
                    onTap: () {
                      app.selectRoom(rooms[i].id);
                      onRoomOpened?.call();
                    },
                  ),
                ),
              );
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
          child: SectionLabel('成员 · ${app.members.length}'),
        ),
        Flexible(
          flex: 4,
          child: ListView(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            shrinkWrap: true,
            children: [
              for (final n in app.members)
                ValueListenableBuilder<Member>(
                  valueListenable: n,
                  builder: (context, m, _) => _MemberTile(member: m),
                ),
            ],
          ),
        ),
        Divider(height: 1, indent: 14, endIndent: 14, color: c.divider),
        _DeviceRow(onSettings: () => showSettingsSheet(context)),
      ],
    );

    if (!framed) return content;
    return GlassPanel(radius: 22, child: content);
  }
}

class _ProjectSwitcher extends StatelessWidget {
  const _ProjectSwitcher();

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final project = app.project;
    return MenuAnchor(
      alignmentOffset: const Offset(0, 6),
      menuChildren: [
        for (final p in app.projects)
          MenuItemButton(
            onPressed: () => app.selectProject(p.id),
            leadingIcon: Icon(
              p.id == app.projectId ? Icons.check_circle_rounded : Icons.folder_outlined,
              size: 18,
              color: p.id == app.projectId ? c.accent : c.textSecondary,
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(p.name, style: TextStyle(fontWeight: FontWeight.w600, color: c.text)),
                  Text(p.path, style: monoStyle(context, size: 11, color: c.textTertiary)),
                ],
              ),
            ),
          ),
        const Divider(),
        MenuItemButton(
          leadingIcon: Icon(Icons.create_new_folder_outlined, size: 18, color: c.textSecondary),
          onPressed: () => ScaffoldMessenger.maybeOf(context)?.showSnackBar(
            const SnackBar(content: Text('打开主机上的项目目录：接口占位')),
          ),
          child: const Text('打开主机上的项目…'),
        ),
      ],
      builder: (context, controller, _) => Pressable(
        onTap: () => controller.isOpen ? controller.close() : controller.open(),
        builder: (context, hi, _) => AnimatedContainer(
          duration: Motion.fast,
          padding: const EdgeInsets.fromLTRB(10, 9, 8, 9),
          decoration: BoxDecoration(
            color: hi ? c.hover : (c.isDark ? Colors.white.withValues(alpha: 0.03) : Colors.black.withValues(alpha: 0.03)),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: c.paneBorder),
          ),
          child: Row(
            children: [
              Container(
                width: 30,
                height: 30,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(9),
                  gradient: LinearGradient(colors: [c.accent.withValues(alpha: 0.35), c.accent.withValues(alpha: 0.12)]),
                ),
                child: Icon(Icons.folder_rounded, size: 16, color: c.accent),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(project?.name ?? '选择项目', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: c.text)),
                    Text(
                      project?.path ?? '',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: monoStyle(context, size: 10.5, color: c.textTertiary),
                    ),
                  ],
                ),
              ),
              ValueListenableBuilder<int>(
                valueListenable: app.roomsTick,
                builder: (context, _, _) => CountBadge(app.unreadElsewhere(), small: true),
              ),
              const SizedBox(width: 4),
              Icon(Icons.unfold_more_rounded, size: 18, color: c.textTertiary),
            ],
          ),
        ),
      ),
    );
  }
}

class _RoomTile extends StatelessWidget {
  const _RoomTile({required this.room, required this.selected, required this.onTap});
  final Room room;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Pressable(
        onTap: onTap,
        pressScale: 0.98,
        builder: (context, hi, _) => AnimatedContainer(
          duration: Motion.medium,
          curve: Motion.emphasized,
          padding: const EdgeInsets.fromLTRB(8, 9, 10, 9),
          decoration: BoxDecoration(
            color: selected ? c.accentSoft : (hi ? c.hover : Colors.transparent),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: selected ? c.accent.withValues(alpha: 0.35) : Colors.transparent),
          ),
          child: Row(
            children: [
              AnimatedContainer(
                duration: Motion.medium,
                curve: Motion.spring,
                width: 3,
                height: selected ? 26 : 0,
                margin: const EdgeInsets.only(right: 8),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(2),
                  gradient: const LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: brandGradient),
                ),
              ),
              _AvatarStack(ids: room.memberIds),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            room.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: room.unread > 0 || selected ? FontWeight.w700 : FontWeight.w500,
                              color: c.text,
                            ),
                          ),
                        ),
                        if (room.lastAt != null)
                          Text(relativeLabel(room.lastAt!), style: TextStyle(fontSize: 10.5, color: c.textTertiary)),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Row(
                      children: [
                        Expanded(
                          child: AnimatedSwitcher(
                            duration: Motion.medium,
                            transitionBuilder: (child, a) => FadeTransition(opacity: a, child: child),
                            child: Text(
                              room.lastPreview ?? '',
                              key: ValueKey(room.lastPreview),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 12, color: room.unread > 0 ? c.textSecondary : c.textTertiary),
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        CountBadge(room.unread, small: true, color: c.accent),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _AvatarStack extends StatelessWidget {
  const _AvatarStack({required this.ids});
  final List<String> ids;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final shown = ids.take(3).toList();
    const size = 20.0;
    const step = 11.0;
    return SizedBox(
      width: size + step * (shown.length - 1).clamp(0, 2) + 2,
      height: 30,
      child: Stack(
        children: [
          for (var i = 0; i < shown.length; i++)
            Positioned(
              left: i * step,
              top: shown.length == 1 ? 5 : (i.isEven ? 2 : 9),
              child: Container(
                decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: c.paneSolid, width: 1.5)),
                child: MemberAvatar(memberId: shown[i], size: size, ring: false),
              ),
            ),
        ],
      ),
    );
  }
}

class _MemberTile extends StatelessWidget {
  const _MemberTile({required this.member});
  final Member member;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final m = member;
    final style = memberStyle(m.id);
    final statusColor = switch (m.status) {
      MemberStatus.awaitingApproval => c.warning,
      MemberStatus.error || MemberStatus.offline => c.danger,
      MemberStatus.idle => c.textTertiary,
      _ => style.solid,
    };
    return Pressable(
      onTap: () => showMemberSheet(context, m.id),
      pressScale: 0.98,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        margin: const EdgeInsets.only(bottom: 2),
        padding: const EdgeInsets.fromLTRB(8, 7, 10, 7),
        decoration: BoxDecoration(
          color: hi ? c.hover : Colors.transparent,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            MemberAvatar(memberId: m.id, size: 34, status: m.status, queued: m.queued, dimmed: m.status == MemberStatus.offline),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(m.name, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: c.text)),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          m.model,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: monoStyle(context, size: 10.5, color: c.textTertiary),
                        ),
                      ),
                      if (m.modelVerified) ...[
                        const SizedBox(width: 4),
                        Tooltip(
                          message: '已完成一轮完整作答，模型绑定已验证',
                          child: Icon(Icons.verified_rounded, size: 13, color: c.success),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 1),
                  AnimatedSwitcher(
                    duration: Motion.medium,
                    transitionBuilder: (child, a) => FadeTransition(
                      opacity: a,
                      child: SlideTransition(
                        position: Tween(begin: const Offset(0, 0.5), end: Offset.zero).animate(a),
                        child: child,
                      ),
                    ),
                    child: Text(
                      m.unavailableReason ?? m.activity ?? '${m.status.label} · ${m.vendor.label} ${m.vendor.runtime}',
                      key: ValueKey('${m.status}${m.activity}'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: statusColor),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _DeviceRow extends StatelessWidget {
  const _DeviceRow({required this.onSettings});
  final VoidCallback onSettings;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 8, 8, 10),
      child: Row(
        children: [
          Icon(
            Platform.isAndroid
                ? Icons.smartphone_rounded
                : Platform.isWindows
                    ? Icons.laptop_windows_rounded
                    : Icons.computer_rounded,
            size: 16,
            color: c.textTertiary,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              app.settings.deviceName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: c.textSecondary),
            ),
          ),
          IconAction(icon: Icons.tune_rounded, tooltip: '设置', onTap: onSettings),
        ],
      ),
    );
  }
}
