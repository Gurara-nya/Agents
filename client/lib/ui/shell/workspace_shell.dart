import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../state/app_controller.dart';
import '../../state/room_controller.dart';
import '../chat/chat_view.dart';
import '../context/context_panel.dart';
import '../sheets/attention_sheet.dart';
import '../sheets/search_sheet.dart';
import '../sidebar/sidebar.dart';
import '../widgets/common.dart';
import 'approval_toast.dart';

/// 断点：≥1180 三栏；720–1180 两栏 + 右侧抽屉；<720 单栏页面栈（手机）。
abstract final class Breakpoints {
  static const double expanded = 1180;
  static const double medium = 720;
}

enum _Page { rooms, chat, context }

class WorkspaceShell extends StatefulWidget {
  const WorkspaceShell({super.key});

  @override
  State<WorkspaceShell> createState() => _WorkspaceShellState();
}

class _WorkspaceShellState extends State<WorkspaceShell> {
  _Page _page = _Page.rooms;
  bool _forward = true;
  bool _drawer = false;
  double _width = 1280;
  AppController? _app;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final app = AppScope.read(context);
    if (!identical(app, _app)) {
      _app?.contextReveal.removeListener(_onReveal);
      _app = app;
      app.contextReveal.addListener(_onReveal);
    }
  }

  @override
  void dispose() {
    _app?.contextReveal.removeListener(_onReveal);
    super.dispose();
  }

  void _onReveal() {
    if (_width < Breakpoints.medium) {
      if (_page != _Page.context) _go(_Page.context);
    } else if (_width < Breakpoints.expanded) {
      setState(() => _drawer = true);
    }
  }

  void _go(_Page p) {
    if (p == _page) return;
    setState(() {
      _forward = p.index > _page.index;
      _page = p;
    });
  }

  void _selectRoomIndex(AppController app, int index) {
    final project = app.project;
    if (project == null) return;
    final rooms = app.roomsOf(project);
    if (index < 0 || index >= rooms.length) return;
    app.selectRoom(rooms[index].id);
  }

  void _cycleAuthorFilter(AppController app, RoomController? room, int delta) {
    if (room == null) return;
    final ids = app.roomById(room.roomId)?.memberIds ?? const <String>[];
    if (ids.isEmpty) return;
    final cur = room.authorFilter.value;
    if (cur.isEmpty) {
      room.toggleAuthor(delta > 0 ? ids.first : ids.last, exclusive: true);
      return;
    }
    final i = ids.indexOf(cur.first);
    final next = i < 0 ? 0 : (i + delta + ids.length) % ids.length;
    room.toggleAuthor(ids[next], exclusive: true);
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final room = app.roomController;
    final bindings = <ShortcutActivator, VoidCallback>{
      const SingleActivator(LogicalKeyboardKey.keyK, control: true): () {
        if (room != null && (app.capabilities.roomsSearch || app.isDemo)) {
          unawaited(showRoomSearchSheet(context, room));
        }
      },
      const SingleActivator(LogicalKeyboardKey.keyA, control: true, shift: true): () {
        unawaited(showAttentionSheet(context));
      },
      const SingleActivator(LogicalKeyboardKey.arrowDown, alt: true): () => _cycleAuthorFilter(app, room, 1),
      const SingleActivator(LogicalKeyboardKey.arrowUp, alt: true): () => _cycleAuthorFilter(app, room, -1),
      for (var i = 0; i < 9; i++)
        SingleActivator(
          LogicalKeyboardKey(LogicalKeyboardKey.digit1.keyId + i),
          control: true,
        ): () => _selectRoomIndex(app, i),
    };
    return CallbackShortcuts(
      bindings: bindings,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: ApprovalToastHost(
          child: LayoutBuilder(
            builder: (context, cons) {
              _width = cons.maxWidth;
              if (_width >= Breakpoints.expanded) return _expanded(app, room);
              if (_width >= Breakpoints.medium) return _medium(app, room);
              return _compact(app, room);
            },
          ),
        ),
      ),
    );
  }

  /// 中栏按圆桌重建；转场由 ChatView 内部的消息列表完成（玻璃输入框不参与淡入淡出，避免模糊层闪烁）。
  Widget _chatSwitcher(RoomController? room, {required bool compact, VoidCallback? onBack, VoidCallback? onToggleContext}) {
    if (room == null) return const SizedBox.shrink();
    return KeyedSubtree(
      key: ValueKey(room.roomId),
      child: ChatView(room: room, compact: compact, onBack: onBack, onToggleContext: onToggleContext),
    );
  }

  Widget _expanded(AppController app, RoomController? room) {
    return Padding(
      padding: const EdgeInsets.all(10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SizedBox(width: 264, child: Sidebar()),
          const SizedBox(width: 4),
          Expanded(
            child: _chatSwitcher(room, compact: false, onToggleContext: () => app.contextOpen.value = !app.contextOpen.value),
          ),
          ValueListenableBuilder<bool>(
            valueListenable: app.contextOpen,
            builder: (context, open, _) => _SlideReveal(
              open: open && room != null,
              width: 394,
              child: Padding(
                padding: const EdgeInsets.only(left: 10),
                child: room == null
                    ? const SizedBox.shrink()
                    : ContextPanel(room: room, onClose: () => app.contextOpen.value = false),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _medium(AppController app, RoomController? room) {
    void close() => setState(() => _drawer = false);
    return Stack(
      children: [
        Padding(
          padding: const EdgeInsets.all(10),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SizedBox(width: 248, child: Sidebar()),
              const SizedBox(width: 4),
              Expanded(child: _chatSwitcher(room, compact: false, onToggleContext: () => setState(() => _drawer = !_drawer))),
            ],
          ),
        ),
        Positioned.fill(
          child: IgnorePointer(
            ignoring: !_drawer,
            child: AnimatedOpacity(
              opacity: _drawer ? 1 : 0,
              duration: Motion.medium,
              child: GestureDetector(onTap: close, child: ColoredBox(color: Colors.black.withValues(alpha: 0.32))),
            ),
          ),
        ),
        AnimatedPositioned(
          duration: Motion.slow,
          curve: Motion.emphasized,
          top: 12,
          bottom: 12,
          right: _drawer ? 12 : -420,
          width: 380,
          child: room == null ? const SizedBox.shrink() : ContextPanel(room: room, onClose: close),
        ),
      ],
    );
  }

  Widget _compact(AppController app, RoomController? room) {
    final page = room == null ? _Page.rooms : _page;
    final c = context.colors;
    final Widget child = switch (page) {
      _Page.rooms => Sidebar(framed: false, onRoomOpened: () => _go(_Page.chat)),
      _Page.chat => _chatSwitcher(
          room,
          compact: true,
          onBack: () => _go(_Page.rooms),
          onToggleContext: () => _go(_Page.context),
        ),
      _Page.context => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(6, 6, 8, 0),
              child: Row(
                children: [
                  IconAction(icon: Icons.arrow_back_rounded, tooltip: '返回聊天', size: 38, iconSize: 20, onTap: () => _go(_Page.chat)),
                  const SizedBox(width: 4),
                  Text(app.room?.name ?? '', style: TextStyle(fontSize: 13, color: c.textSecondary)),
                ],
              ),
            ),
            Expanded(
              child: ContextPanel(
                room: room!,
                framed: false,
                onJump: (id) {
                  _go(_Page.chat);
                  Future<void>.delayed(const Duration(milliseconds: 480), () {
                    if (!mounted || app.roomController != room) return;
                    room.jumpTo(id);
                  });
                },
              ),
            ),
          ],
        ),
    };
    return PopScope(
      canPop: page == _Page.rooms,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _go(page == _Page.context ? _Page.chat : _Page.rooms);
      },
      child: SafeArea(
        child: AnimatedSwitcher(
          duration: Motion.page,
          switchInCurve: Motion.emphasizedDecel,
          switchOutCurve: Curves.easeInCubic,
          layoutBuilder: (current, previous) => Stack(fit: StackFit.expand, children: [...previous, ?current]),
          transitionBuilder: (child, a) {
            // 整页推入推出（macOS 风格），不淡入淡出：页面里的玻璃层在半透明图层中会失去模糊。
            final incoming = child.key == ValueKey(page);
            final dx = _forward ? 1.0 : -1.0;
            return ClipRect(
              child: SlideTransition(
                position: Tween(begin: Offset(incoming ? dx : -dx * 0.3, 0), end: Offset.zero).animate(a),
                child: child,
              ),
            );
          },
          child: KeyedSubtree(key: ValueKey(page), child: child),
        ),
      ),
    );
  }
}

/// 右栏展开 / 收起：外框随弹簧从右侧滑入，内容保持原宽度不重排。
/// 不用透明度过渡：玻璃（背景模糊）放在半透明图层里会暂时失去模糊。
class _SlideReveal extends StatelessWidget {
  const _SlideReveal({required this.open, required this.width, required this.child});
  final bool open;
  final double width;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return SpringBuilder(
      value: open ? 1 : 0,
      spring: AppSprings.smooth,
      builder: (context, t, child) => ClipRect(
        child: Align(
          alignment: Alignment.centerLeft,
          widthFactor: t.clamp(0.0, 1.0),
          child: child,
        ),
      ),
      child: SizedBox(width: width, child: child),
    );
  }
}
