import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../state/app_controller.dart';
import '../../state/room_controller.dart';
import '../chat/chat_view.dart';
import '../context/context_panel.dart';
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

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final room = app.roomController;
    return Scaffold(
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
    );
  }

  /// 群切换时中栏做一次淡入 + 轻微缩放。
  Widget _chatSwitcher(RoomController? room, {required bool compact, VoidCallback? onBack, VoidCallback? onToggleContext}) {
    return AnimatedSwitcher(
      duration: Motion.page,
      switchInCurve: Motion.emphasizedDecel,
      switchOutCurve: Curves.easeInCubic,
      layoutBuilder: (current, previous) => Stack(fit: StackFit.expand, children: [...previous, ?current]),
      transitionBuilder: (child, a) => FadeTransition(
        opacity: a,
        child: ScaleTransition(scale: Tween(begin: 0.985, end: 1.0).animate(a), child: child),
      ),
      child: room == null
          ? const SizedBox.shrink(key: ValueKey('none'))
          : KeyedSubtree(
              key: ValueKey(room.roomId),
              child: ChatView(room: room, compact: compact, onBack: onBack, onToggleContext: onToggleContext),
            ),
    );
  }

  Widget _expanded(AppController app, RoomController? room) {
    return Padding(
      padding: const EdgeInsets.all(12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SizedBox(width: 300, child: Sidebar()),
          Expanded(
            child: _chatSwitcher(room, compact: false, onToggleContext: () => app.contextOpen.value = !app.contextOpen.value),
          ),
          ValueListenableBuilder<bool>(
            valueListenable: app.contextOpen,
            builder: (context, open, _) => _SlideReveal(
              open: open && room != null,
              width: 396,
              child: Padding(
                padding: const EdgeInsets.only(left: 12),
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
          padding: const EdgeInsets.all(12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SizedBox(width: 280, child: Sidebar()),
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
      _Page.chat => ChatView(
          room: room!,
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
                  Future<void>.delayed(const Duration(milliseconds: 480), () => room.jumpTo(id));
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
            final incoming = child.key == ValueKey(page);
            final dx = _forward ? 0.22 : -0.22;
            return SlideTransition(
              position: Tween(begin: Offset(incoming ? dx : -dx, 0), end: Offset.zero).animate(a),
              child: FadeTransition(opacity: a, child: child),
            );
          },
          child: KeyedSubtree(key: ValueKey(page), child: child),
        ),
      ),
    );
  }
}

/// 右栏展开 / 收起：内容保持原宽度，外框从右侧滑出，不挤压重排。
class _SlideReveal extends StatelessWidget {
  const _SlideReveal({required this.open, required this.width, required this.child});
  final bool open;
  final double width;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(end: open ? 1 : 0),
      duration: Motion.slow,
      curve: Motion.emphasized,
      builder: (context, t, child) => ClipRect(
        child: Align(
          alignment: Alignment.centerLeft,
          widthFactor: t,
          child: Opacity(opacity: t.clamp(0.0, 1.0), child: child),
        ),
      ),
      child: SizedBox(width: width, child: child),
    );
  }
}
