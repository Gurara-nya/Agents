import 'dart:io' show Platform;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/decor_ticker.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../members/agent_page.dart';
import '../sheets/file_finder_sheet.dart';
import '../sheets/attention_sheet.dart';
import '../sheets/host_management.dart';
import '../sheets/member_admin.dart';
import '../sheets/member_sheet.dart';
import '../sheets/project_sheet.dart';
import '../sheets/settings_sheet.dart';
import '../sheets/sheet.dart';
import '../widgets/fit_text.dart';
import '../widgets/common.dart';
import '../widgets/member_avatar.dart';
import '../widgets/orbit_loading.dart';

/// 左栏（macOS 源列表风格）：项目切换 · 圆桌 · 成员 · 底部状态条。
///
/// 只保留导航与状态：每行一个信息点，预览、模型名等细节放到聊天头部和成员详情。
class Sidebar extends StatelessWidget {
  const Sidebar({super.key, this.onRoomOpened, this.framed = true});

  /// 窄屏下点圆桌后跳到聊天页。
  final VoidCallback? onRoomOpened;

  /// 宽屏是浮动玻璃面板；窄屏铺满整页。
  final bool framed;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final rowHeight = framed ? 32.0 : 44.0;
    final topInset = framed && Platform.isMacOS ? 26.0 : 0.0;

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(height: topInset),
        Padding(
          padding: EdgeInsets.fromLTRB(8, framed ? 8 : 4, 8, 6),
          child: const _ProjectButton(),
        ),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(8, 6, 8, 10),
            children: [
              _Header(
                '圆桌',
                trailing: _HeaderAction(
                  icon: Icons.add_rounded,
                  tooltip: '新建专题圆桌（共用当前项目的 Git）',
                  onTap: () => showCreateRoomDialog(context, app, onRoomOpened: onRoomOpened),
                ),
              ),
              _RoomList(rowHeight: rowHeight, onRoomOpened: onRoomOpened),
              const SizedBox(height: 18),
              _Header(
                '成员',
                trailing: app.room == null
                    ? null
                    : Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _HeaderAction(
                            icon: Icons.folder_copy_outlined,
                            tooltip: '成员与工作目录',
                            onTap: () => showWorkspacesOverview(context),
                          ),
                          const SizedBox(width: 2),
                          _HeaderAction(
                            icon: Icons.person_add_alt_rounded,
                            tooltip: '邀请成员到本桌',
                            onTap: () => showInviteSheet(context),
                          ),
                        ],
                      ),
              ),
              // 只列本桌名单；没有选中圆桌时列出主机上的全部角色（F14：活跃成员优先展示进度，超 3 名空闲成员自动折叠）。
              _MemberSectionList(
                memberIds: app.room?.memberIds ?? [for (final n in app.members) n.value.id],
                rowHeight: rowHeight + 2,
              ),
              const SizedBox(height: 14),
              const _Header('系统成员'),
              if (app.capabilities.orchestratorV1 || app.isDemo)
                _OrchestratorRow(height: rowHeight + 2),
              _ScribeRow(height: rowHeight + 2),
            ],
          ),
        ),
        const _Footer(),
      ],
    );

    if (!framed) return content;
    return GlassPanel(radius: Radii.panel, wallpaperOnly: true, child: content);
  }
}

// ---------------------------------------------------------------------------
// 项目切换
// ---------------------------------------------------------------------------

class _ProjectButton extends StatelessWidget {
  const _ProjectButton();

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
            leadingIcon: Icon(p.id == app.projectId ? Icons.check_rounded : Icons.folder_outlined, size: 16),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 5),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(p.name, style: const TextStyle(fontWeight: FontWeight.w500)),
                  Text(p.path, style: monoStyle(context, size: 10.5, color: c.textTertiary)),
                ],
              ),
            ),
          ),
        if (app.projects.isNotEmpty) const Divider(height: 9),
        if (project != null)
          MenuItemButton(
            leadingIcon: const Icon(Icons.folder_copy_outlined, size: 16),
            shortcut: const SingleActivator(LogicalKeyboardKey.keyP, control: true),
            onPressed: () => showFileFinder(context, projectId: project.id),
            child: const Text('浏览项目文件…'),
          ),
        MenuItemButton(
          leadingIcon: const Icon(Icons.folder_open_rounded, size: 16),
          onPressed: () => showProjectSheet(context, initialTab: ProjectSheetTab.open),
          child: const Text('打开项目…'),
        ),
        MenuItemButton(
          leadingIcon: const Icon(Icons.create_new_folder_outlined, size: 16),
          onPressed: () => showProjectSheet(context, initialTab: ProjectSheetTab.create),
          child: const Text('新建项目…'),
        ),
        if (app.remote != null) ...[
          const Divider(height: 9),
          MenuItemButton(
            leadingIcon: const Icon(Icons.dns_outlined, size: 16),
            onPressed: () => showHostManagement(context, app),
            child: const Text('主机管理…'),
          ),
        ],
      ],
      builder: (context, controller, _) => Pressable(
        onTap: () => controller.isOpen ? controller.close() : controller.open(),
        pressScale: 0.98,
        builder: (context, hi, _) => AnimatedContainer(
          duration: Motion.fast,
          padding: const EdgeInsets.fromLTRB(6, 6, 8, 6),
          decoration: BoxDecoration(
            color: hi ? c.hover : Colors.transparent,
            borderRadius: BorderRadius.circular(Radii.row + 2),
          ),
          child: Row(
            children: [
              Container(
                width: 30,
                height: 30,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(8),
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [c.accent.withValues(alpha: 0.95), Color.lerp(c.accent, const Color(0xFF5E5CE6), 0.6)!],
                  ),
                  boxShadow: [BoxShadow(color: c.accent.withValues(alpha: 0.35), blurRadius: 8, offset: const Offset(0, 2))],
                ),
                child: const Icon(Icons.folder_rounded, size: 16, color: Colors.white),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    FitText(project?.name ?? '选择项目', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500, color: c.text, height: 1.25)),
                    if (project != null)
                      FitText(
                        project.git.dirtyCount > 0
                            ? '${project.git.branch} · ${project.git.dirtyCount} 处改动'
                            : project.git.branch,
                        tooltip: '${project.path}\n分支 ${project.git.branch}'
                            '${project.git.dirtyCount > 0 ? ' · ${project.git.dirtyCount} 处未提交的改动' : ''}',
                        style: TextStyle(fontSize: 11, color: c.textTertiary, height: 1.3),
                      ),
                  ],
                ),
              ),
              ValueListenableBuilder<int>(
                valueListenable: app.roomsTick,
                builder: (context, _, _) => CountBadge(app.unreadElsewhere(), small: true, color: c.accent),
              ),
              const SizedBox(width: 4),
              Icon(Icons.unfold_more_rounded, size: 16, color: c.textTertiary),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 分组标题
// ---------------------------------------------------------------------------

class _Header extends StatelessWidget {
  const _Header(this.text, {this.trailing});
  final String text;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return SizedBox(
      height: 28,
      child: Padding(
        padding: const EdgeInsets.only(left: 8, right: 2),
        child: Row(
          children: [
            Text(text, style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500, color: c.textTertiary)),
            const Spacer(),
            ?trailing,
          ],
        ),
      ),
    );
  }
}

class _HeaderAction extends StatelessWidget {
  const _HeaderAction({required this.icon, required this.onTap, this.tooltip});
  final IconData icon;
  final VoidCallback onTap;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Pressable(
      onTap: onTap,
      tooltip: tooltip,
      pressScale: 0.88,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        width: 22,
        height: 22,
        decoration: BoxDecoration(color: hi ? c.hover : Colors.transparent, borderRadius: BorderRadius.circular(6)),
        child: Icon(icon, size: 16, color: hi ? c.text : c.textTertiary),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 圆桌列表：一个选中胶囊在行间弹性滑动
// ---------------------------------------------------------------------------

class _RoomList extends StatelessWidget {
  const _RoomList({required this.rowHeight, this.onRoomOpened});
  final double rowHeight;
  final VoidCallback? onRoomOpened;

  static const _gap = 2.0;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    return ListenableBuilder(
      listenable: Listenable.merge([app.roomsTick, app.presenceTick]),
      builder: (context, _) {
        final project = app.project;
        if (project == null) return const SizedBox.shrink();
        final rooms = app.roomsOf(project);
        if (rooms.isEmpty) {
          return Padding(
            padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
            child: Text('还没有圆桌，点 + 新建。', style: TextStyle(fontSize: 12, color: c.textTertiary)),
          );
        }
        final selected = rooms.indexWhere((r) => r.id == app.roomId);
        final pitch = rowHeight + _gap;
        return SizedBox(
          height: rooms.length * pitch,
          child: Stack(
            children: [
              SpringBuilder(
                value: (selected < 0 ? 0 : selected) * pitch,
                spring: AppSprings.snappy,
                builder: (context, top, _) => Positioned(
                  top: top,
                  left: 0,
                  right: 0,
                  height: rowHeight,
                  child: AnimatedOpacity(
                    duration: Motion.fast,
                    opacity: selected < 0 ? 0 : 1,
                    child: const _SelectionCapsule(),
                  ),
                ),
              ),
              Column(
                children: [
                  for (var i = 0; i < rooms.length; i++)
                    Padding(
                      padding: const EdgeInsets.only(bottom: _gap),
                      child: _RoomRow(
                        room: rooms[i],
                        height: rowHeight,
                        selected: i == selected,
                        active: app.roomActive(rooms[i].id),
                        onTap: () {
                          app.selectRoom(rooms[i].id);
                          onRoomOpened?.call();
                        },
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

class _SelectionCapsule extends StatelessWidget {
  const _SelectionCapsule();

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: c.selection,
        borderRadius: BorderRadius.circular(Radii.row),
        border: Border.all(color: c.accent.withValues(alpha: c.isDark ? 0.35 : 0.18), width: 0.8),
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Colors.white.withValues(alpha: c.isDark ? 0.07 : 0.4), Colors.white.withValues(alpha: 0)],
        ),
      ),
    );
  }
}

class _RoomRow extends StatelessWidget {
  const _RoomRow({
    required this.room,
    required this.height,
    required this.selected,
    required this.active,
    required this.onTap,
  });

  final Room room;
  final double height;
  final bool selected;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Pressable(
      onTap: onTap,
      pressScale: 0.98,
      tooltip: room.lastPreview,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        height: height,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        decoration: BoxDecoration(
          color: hi && !selected ? c.hover : Colors.transparent,
          borderRadius: BorderRadius.circular(Radii.row),
        ),
        child: Row(
          children: [
            Icon(
              Icons.tag_rounded,
              size: 16,
              color: selected ? c.accent : c.textTertiary,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: FitText(room.name, style: TextStyle(
                  fontSize: 13.5,
                  height: 1.2,
                  fontWeight: selected || room.unread > 0 ? FontWeight.w500 : FontWeight.w500,
                  color: selected || room.unread > 0 ? c.text : c.textSecondary,
                )),
            ),
            AnimatedSwitcher(
              duration: Motion.medium,
              transitionBuilder: (child, a) => ScaleTransition(scale: a, child: FadeTransition(opacity: a, child: child)),
              child: active
                  ? _ActivityDots(key: const ValueKey('active'), color: c.accent)
                  : room.unread > 0
                      ? _UnreadPill(key: ValueKey('u${room.unread}'), count: room.unread)
                      : const SizedBox(key: ValueKey('none')),
            ),
          ],
        ),
      ),
    );
  }
}

class _UnreadPill extends StatelessWidget {
  const _UnreadPill({super.key, required this.count});
  final int count;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      constraints: const BoxConstraints(minWidth: 20),
      height: 18,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      alignment: Alignment.center,
      decoration: BoxDecoration(color: c.accent, borderRadius: BorderRadius.circular(9)),
      child: Text(
        count > 99 ? '99+' : '$count',
        style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: Colors.white, height: 1.1),
      ),
    );
  }
}

/// 三个依次亮起的小点：这张圆桌里有成员正在工作。
class _ActivityDots extends StatefulWidget {
  const _ActivityDots({super.key, required this.color});
  final Color color;

  @override
  State<_ActivityDots> createState() => _ActivityDotsState();
}

class _ActivityDotsState extends State<_ActivityDots> with DecorTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 1200));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (VisualPrefs.reduced(context)) {
      _c.value = 0.5;
    } else if (!_c.isAnimating) {
      _c.repeat();
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: '有成员正在工作',
      child: AnimatedBuilder(
        animation: _c,
        builder: (context, _) => Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var i = 0; i < 3; i++)
              Container(
                width: 4.5,
                height: 4.5,
                margin: const EdgeInsets.symmetric(horizontal: 1.3),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: widget.color.withValues(
                    alpha: 0.3 + 0.7 * (0.5 + 0.5 * _wave(_c.value - i * 0.18)),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  static double _wave(double t) {
    final x = t - t.floorToDouble();
    return x < 0.5 ? (x * 4 - 1).clamp(-1.0, 1.0) : (3 - x * 4).clamp(-1.0, 1.0);
  }
}

// ---------------------------------------------------------------------------
// 成员（F14：活跃成员置顶展示实时活动，超过 3 位空闲成员自动折叠）
// ---------------------------------------------------------------------------

class _MemberSectionList extends StatefulWidget {
  const _MemberSectionList({required this.memberIds, required this.rowHeight});
  final List<String> memberIds;
  final double rowHeight;

  @override
  State<_MemberSectionList> createState() => _MemberSectionListState();
}

class _MemberSectionListState extends State<_MemberSectionList> {
  bool _showAllIdle = false;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    return ListenableBuilder(
      listenable: Listenable.merge([
        app.presenceTick,
        for (final id in widget.memberIds) ?app.member(id),
      ]),
      builder: (context, _) {
        final active = <Member>[];
        final idle = <Member>[];
        for (final id in widget.memberIds) {
          final m = app.member(id)?.value;
          if (m == null) continue;
          if (m.status.isActive || m.status == MemberStatus.error) {
            active.add(m);
          } else {
            idle.add(m);
          }
        }
        final collapseIdle = !_showAllIdle && idle.length > 3;
        final shownIdle = collapseIdle ? idle.take(3).toList() : idle;
        final hiddenCount = idle.length - shownIdle.length;

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final m in active) _MemberRow(key: ValueKey('member:${m.id}'), member: m, height: widget.rowHeight),
            for (final m in shownIdle) _MemberRow(key: ValueKey('member:${m.id}'), member: m, height: widget.rowHeight),
            if (hiddenCount > 0 || (_showAllIdle && idle.length > 3))
              Pressable(
                onTap: () => setState(() => _showAllIdle = !_showAllIdle),
                pressScale: 0.98,
                builder: (context, hi, _) => Container(
                  height: 28,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  decoration: BoxDecoration(
                    color: hi ? c.hover : Colors.transparent,
                    borderRadius: BorderRadius.circular(Radii.row),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        _showAllIdle ? Icons.expand_less_rounded : Icons.expand_more_rounded,
                        size: 16,
                        color: c.textTertiary,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        _showAllIdle ? '收起空闲成员' : '其余 $hiddenCount 位空闲成员',
                        style: TextStyle(fontSize: 12, color: c.textTertiary),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _MemberRow extends StatelessWidget {
  const _MemberRow({super.key, required this.member, required this.height});
  final Member member;
  final double height;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final m = member;
    final style = memberStyle(m.id);
    final (Color dot, String? label) = switch (m.status) {
      MemberStatus.awaitingApproval => (c.warning, '待审批'),
      MemberStatus.awaitingReply => (c.warning, '待你转交'),
      MemberStatus.error => (c.danger, '异常'),
      MemberStatus.offline => (c.textTertiary, '离线'),
      MemberStatus.queued => (style.ink(c.isDark), '排队 ${m.queued}'),
      MemberStatus.thinking || MemberStatus.streaming || MemberStatus.tool => (style.ink(c.isDark), m.status.label),
      MemberStatus.idle => (c.success, null),
    };
    final hasActivityLine = m.status.isActive && m.activity != null && m.activity!.trim().isNotEmpty;
    return Pressable(
      onTap: () => showMemberSheet(context, m.id),
      pressScale: 0.98,
      tooltip: '${m.name} · ${m.modelLabel}${m.activity == null ? '' : '\n${m.activity}'}',
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        constraints: BoxConstraints(minHeight: hasActivityLine ? height + 10 : height),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
        decoration: BoxDecoration(
          color: hi ? c.hover : Colors.transparent,
          borderRadius: BorderRadius.circular(Radii.row),
        ),
        child: Row(
          children: [
            MemberAvatar(
              memberId: m.id,
              size: 24,
              status: m.status,
              queued: m.queued,
              ring: m.status.isActive,
              dimmed: m.status == MemberStatus.offline,
            ),
            const SizedBox(width: 9),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  // 状态标签和名字同一行，下面的活动说明就能用满整行宽度（最多两行，再长悬停看全文）。
                  Row(children: [
                    Expanded(
                      child: FitText(
                        m.name,
                        style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500, color: c.text, height: 1.2),
                      ),
                    ),
                    AnimatedSwitcher(
                      duration: Motion.medium,
                      transitionBuilder: (child, a) => FadeTransition(opacity: a, child: child),
                      child: label == null
                          ? const SizedBox.shrink(key: ValueKey('idle'))
                          : Padding(
                              key: ValueKey(label),
                              padding: const EdgeInsets.only(left: 6),
                              child: Text(label, style: TextStyle(fontSize: 11.5, color: dot, fontWeight: FontWeight.w500)),
                            ),
                    ),
                  ]),
                  if (hasActivityLine)
                    Padding(
                      padding: const EdgeInsets.only(top: 1),
                      child: FitText(
                        m.activity!,
                        maxLines: 2,
                        style: TextStyle(fontSize: 10.5, color: dot, height: 1.3),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 7),
            _StatusDot(color: dot, pulse: m.status.isBusy || m.status == MemberStatus.awaitingApproval),
          ],
        ),
      ),
    );
  }
}

class _OrchestratorRow extends StatelessWidget {
  const _OrchestratorRow({required this.height});
  final double height;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final room = app.roomController;
    return ListenableBuilder(
      listenable: Listenable.merge([?room, app.roomsTick]),
      builder: (context, _) {
        final activeCount = room?.activeRuns.length ?? 0;
        final busy = activeCount > 0;
        final tint = memberStyle(orchestratorId).ink(c.isDark);
        return Pressable(
          onTap: () => showAgentPage(context, orchestratorId),
          tooltip: '圆桌指挥者 · 点击查看概况与模型设置',
          pressScale: 0.98,
          builder: (context, hi, _) => AnimatedContainer(
            duration: Motion.fast,
            height: height,
            padding: const EdgeInsets.symmetric(horizontal: 6),
            decoration: BoxDecoration(
              color: hi ? c.hover : Colors.transparent,
              borderRadius: BorderRadius.circular(Radii.row),
            ),
            child: Row(
              children: [
                MemberAvatar(memberId: orchestratorId, size: 24, ring: busy, status: busy ? MemberStatus.thinking : null),
                const SizedBox(width: 9),
                Expanded(
                  child: Text(
                    '指挥者',
                    style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500, color: c.text, height: 1.2),
                  ),
                ),
                if (busy)
                  Text('$activeCount 运行中', style: TextStyle(fontSize: 11.5, color: tint, fontWeight: FontWeight.w500)),
                const SizedBox(width: 7),
                _StatusDot(color: busy ? tint : c.success, pulse: busy),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _ScribeRow extends StatelessWidget {
  const _ScribeRow({required this.height});
  final double height;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    return ValueListenableBuilder<ScribeInfo>(
      valueListenable: app.scribe,
      builder: (context, s, _) {
        final busy = s.status == ScribeStatus.summarizing;
        final failed = s.error != null;
        final tint = memberStyle(scribeId).ink(c.isDark);
        final label = failed ? '纪要失败' : (busy ? '整理纪要…' : (s.pending > 0 ? '待整理 ${s.pending}' : null));
        return Pressable(
          onTap: () => showAgentPage(context, scribeId),
          tooltip: '${s.name} · ${s.model}\n点击查看书记员概况与模型',
          pressScale: 0.98,
          builder: (context, hi, _) => AnimatedContainer(
            duration: Motion.fast,
            height: height,
            padding: const EdgeInsets.symmetric(horizontal: 6),
            decoration: BoxDecoration(
              color: hi ? c.hover : Colors.transparent,
              borderRadius: BorderRadius.circular(Radii.row),
            ),
            child: Row(
              children: [
                MemberAvatar(memberId: scribeId, size: 24, ring: busy, status: busy ? MemberStatus.thinking : null),
                const SizedBox(width: 9),
                Expanded(
                  child: Text(
                    '书记员',
                    style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500, color: c.text, height: 1.2),
                  ),
                ),
                if (label != null)
                  Text(label, style: TextStyle(fontSize: 11.5, color: failed ? c.danger : tint, fontWeight: FontWeight.w500)),
                const SizedBox(width: 7),
                _StatusDot(color: failed ? c.danger : (busy ? tint : c.success), pulse: busy),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _StatusDot extends StatelessWidget {
  const _StatusDot({required this.color, this.pulse = false});
  final Color color;
  final bool pulse;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 12,
      height: 12,
      child: Center(child: PulseDot(color: color, size: 6, animate: pulse)),
    );
  }
}

// ---------------------------------------------------------------------------
// 底部状态条：连接 · 主机管理 · 设置
// ---------------------------------------------------------------------------

class _Footer extends StatelessWidget {
  const _Footer();

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    return Container(
      height: 44,
      padding: const EdgeInsets.fromLTRB(12, 0, 8, 0),
      decoration: BoxDecoration(border: Border(top: BorderSide(color: c.divider))),
      child: Row(
        children: [
          Expanded(
            child: Pressable(
              onTap: () => showSettingsSheet(context),
              tooltip: app.isDemo ? '演示模式：数据来自本地模拟' : '已连接 ${app.host?.name ?? '主机'}',
              child: ValueListenableBuilder<int?>(
                valueListenable: app.latency,
                builder: (context, ms, _) => Row(
                  children: [
                    PulseDot(color: ms == null ? c.warning : c.success, size: 6, animate: ms == null),
                    const SizedBox(width: 6),
                    Flexible(
                      child: FitText(app.isDemo ? '演示模式' : (app.host?.name ?? '主机'), style: TextStyle(fontSize: 12, color: c.textSecondary, fontWeight: FontWeight.w500)),
                    ),
                    const SizedBox(width: 6),
                    Text(ms == null ? '重连中' : '$ms ms', style: monoStyle(context, size: 10.5, color: c.textTertiary)),
                  ],
                ),
              ),
            ),
          ),
          ListenableBuilder(
            listenable: Listenable.merge([
              app.pendingApprovals,
              app.pendingQuestions,
              app.serverAttention,
              app.collabTick,
              ?app.roomController,
            ]),
            builder: (context, _) {
              final count = app.attentionCount;
              return IconAction(
                icon: count > 0 ? Icons.notifications_active_outlined : Icons.notifications_none_rounded,
                size: 26,
                iconSize: 16,
                color: count > 0 ? c.warning : null,
                badge: count,
                tooltip: '待处理（Ctrl+Shift+A）',
                onTap: () => showAttentionSheet(context),
              );
            },
          ),
          const SizedBox(width: 2),
          if (app.remote != null)
            _HeaderAction(icon: Icons.dns_outlined, tooltip: '主机管理', onTap: () => showHostManagement(context, app)),
          const SizedBox(width: 2),
          _HeaderAction(icon: Icons.settings_outlined, tooltip: '设置', onTap: () => showSettingsSheet(context)),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 新建圆桌
// ---------------------------------------------------------------------------

Future<void> showCreateRoomDialog(BuildContext context, AppController app, {VoidCallback? onRoomOpened}) async {
  final project = app.project ?? await showProjectSheet(context);
  if (!context.mounted) return;
  if (project == null) return;
  await showAdaptiveSheet<void>(
    context,
    maxWidth: 480,
    builder: (ctx) => _CreateRoomDialogBody(app: app, project: project, onRoomOpened: onRoomOpened),
  );
}

class _CreateRoomDialogBody extends StatefulWidget {
  const _CreateRoomDialogBody({required this.app, required this.project, this.onRoomOpened});
  final AppController app;
  final Project project;
  final VoidCallback? onRoomOpened;

  @override
  State<_CreateRoomDialogBody> createState() => _CreateRoomDialogBodyState();
}

class _CreateRoomDialogBodyState extends State<_CreateRoomDialogBody> {
  final _nameCtrl = TextEditingController();
  final _goalCtrl = TextEditingController();
  late final List<String> _allMembers = [for (final n in widget.app.members) n.value.id];
  late final Set<String> _selected = Set<String>.from(_allMembers);
  bool _creating = false;
  String? _error;

  @override
  void dispose() {
    _nameCtrl.dispose();
    _goalCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_creating) return;
    final name = _nameCtrl.text.trim();
    if (name.isEmpty) {
      setState(() => _error = '请填写专题圆桌名称');
      return;
    }
    setState(() {
      _creating = true;
      _error = null;
    });
    try {
      await widget.app.createRoom(name: name, memberIds: _selected.toList(), goal: _goalCtrl.text.trim());
      if (!mounted) return;
      Navigator.pop(context);
      widget.onRoomOpened?.call();
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _creating = false;
          _error = '$e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final app = widget.app;
    final project = widget.project;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 14, 10),
          child: Row(
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: c.accent.withValues(alpha: c.isDark ? 0.18 : 0.12),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(Icons.forum_outlined, size: 17, color: c.accent),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('新建专题圆桌', style: context.textStyles.titleMedium),
                    FitText('${project.name} · 共用分支 ${project.git.branch}', style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
                  ],
                ),
              ),
              IconAction(icon: Icons.close_rounded, tooltip: '关闭', onTap: () => Navigator.pop(context)),
            ],
          ),
        ),
        Divider(height: 1, color: c.divider),
        Flexible(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 14, 20, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: Text(_error!, style: TextStyle(fontSize: 12, color: c.danger)),
                  ),
                TextField(
                  controller: _nameCtrl,
                  autofocus: true,
                  enabled: !_creating,
                  onChanged: (_) => setState(() => _error = null),
                  onSubmitted: (_) => _submit(),
                  style: TextStyle(fontSize: 13.5, color: c.text),
                  decoration: InputDecoration(
                    labelText: '专题圆桌名称',
                    hintText: '例如：性能优化圆桌 / 接口联调',
                    filled: true,
                    fillColor: c.isDark ? Colors.white.withValues(alpha: 0.04) : Colors.black.withValues(alpha: 0.03),
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _goalCtrl,
                  enabled: !_creating,
                  style: TextStyle(fontSize: 13, color: c.text),
                  decoration: InputDecoration(
                    labelText: '这个圆桌的目标（可选）',
                    filled: true,
                    fillColor: c.isDark ? Colors.white.withValues(alpha: 0.04) : Colors.black.withValues(alpha: 0.03),
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 14),
                Text('参会角色（各自绑定独立会话 ID）', style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 7,
                  runSpacing: 7,
                  children: [
                    for (final id in _allMembers)
                      Pressable(
                        onTap: () => setState(() {
                          if (_selected.contains(id)) {
                            if (_selected.length > 1) _selected.remove(id);
                          } else {
                            _selected.add(id);
                          }
                        }),
                        pressScale: 0.96,
                        builder: (context, hi, _) {
                          final on = _selected.contains(id);
                          final ink = memberStyle(id, name: app.nameOf(id)).ink(c.isDark);
                          return AnimatedContainer(
                            duration: Motion.fast,
                            padding: const EdgeInsets.fromLTRB(5, 4, 10, 4),
                            decoration: BoxDecoration(
                              color: on ? ink.withValues(alpha: c.isDark ? 0.2 : 0.12) : (hi ? c.hover : c.card),
                              borderRadius: BorderRadius.circular(18),
                              border: Border.all(color: on ? ink.withValues(alpha: 0.55) : c.paneBorder),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                MemberAvatar(memberId: id, name: app.nameOf(id), size: 20, ring: false),
                                const SizedBox(width: 6),
                                Text(
                                  app.nameOf(id),
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: on ? FontWeight.w600 : FontWeight.w400,
                                    color: on ? c.text : c.textSecondary,
                                  ),
                                ),
                                if (on) ...[
                                  const SizedBox(width: 4),
                                  Icon(Icons.check_rounded, size: 13, color: ink),
                                ],
                              ],
                            ),
                          );
                        },
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
        Divider(height: 1, color: c.divider),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 14),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(onPressed: _creating ? null : () => Navigator.pop(context), child: const Text('取消')),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: _creating ? null : _submit,
                child: _creating
                    ? const SizedBox(width: 14, height: 14, child: OrbitSpinner())
                    : const Text('创建圆桌'),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
