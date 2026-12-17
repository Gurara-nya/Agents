import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/adaptive.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../state/app_controller.dart';
import '../../state/room_controller.dart';
import '../chat/chat_view.dart';
import '../context/context_panel.dart';
import '../sheets/attention_sheet.dart';
import '../sheets/file_finder_sheet.dart';
import '../sheets/project_sheet.dart';
import '../sheets/project_switcher.dart';
import '../sheets/search_sheet.dart';
import '../sheets/settings_sheet.dart';
import '../sheets/shortcuts_sheet.dart';
import '../sheets/whats_new_sheet.dart';
import '../sidebar/sidebar.dart';
import '../widgets/common.dart';
import '../widgets/page_reveal.dart';
import 'approval_toast.dart';
import 'offline_notice.dart';
import 'update_notice.dart';
import 'page_stack.dart';
import '../widgets/fit_text.dart';

/// 断点（逻辑像素）：
/// * <720：手机，单栏页面栈（圆桌列表 → 聊天 → 协作面板），支持安卓预测式返回；
/// * 720–1180：平板、折叠屏内屏：左侧栏 + 聊天，协作面板从右侧浮出（iPad 的 Slide Over）；
/// * ≥1180：左侧栏 + 聊天 + 协作面板三栏并排。
///
/// 宽屏时左右两侧都能从工具栏收起（Ctrl+B / Ctrl+Alt+B），状态会记住；
/// 折叠屏半开成书本形态时按折痕分成左右两半，内容不压在折痕上。
/// 所有面板都让开状态栏（通知栏）、导航条 / 任务栏（Dock）和刘海，壁纸照常铺满全屏。
abstract final class Breakpoints {
  static const double expanded = 1180;
  static const double medium = 720;
}

enum _Page { rooms, chat, context }

class WorkspaceShell extends StatefulWidget {
  const WorkspaceShell({super.key, this.preparing = false});
  final bool preparing;

  @override
  State<WorkspaceShell> createState() => _WorkspaceShellState();
}

class _WorkspaceShellState extends State<WorkspaceShell> with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  _Page _page = _Page.rooms;
  bool? _wasCompact;
  AppController? _app;

  /// 浮出的协作面板（720–1180，或书本形态的左半屏）：0 收起、1 展开。
  /// 由弹簧驱动；拖动面板、安卓预测式返回手势也直接推动它，松手后从当前位置和速度接着走。
  late final AnimationController _overlay = AnimationController.unbounded(vsync: this);
  bool _overlayWanted = false;
  bool _overlayMode = false;
  bool _gesture = false;
  double _gestureBase = 1;
  bool _inline = true;
  bool _book = false;
  int _warmStage = 3;
  String? _overlayRoom;

  /// 工具栏上协作面板按钮的状态：并排时跟随 contextOpen，浮出时跟随浮层。
  final _inspectorShown = ValueNotifier<bool>(false);

  static const double _overlayWidth = 380;

  /// 工作区的键盘焦点：没有输入框或弹层持有焦点时由它接收快捷键。
  final _keys = FocusNode(debugLabel: 'workspace');

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.preparing) {
      _warmStage = 0;
      _warmNextPane();
    } else {
      _claimKeys();
    }
  }

  @override
  void didUpdateWidget(covariant WorkspaceShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.preparing && !widget.preparing) _claimKeys();
  }

  /// 进入工作区时，如果焦点还停在页面本身（没有具体控件），交给工作区，让 Ctrl+K / Ctrl+P 等立即可用。
  void _claimKeys() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final current = FocusManager.instance.primaryFocus;
      if (current == null || current is FocusScopeNode) _keys.requestFocus();
      // 升级后第一次进入工作区：展示一次本版新功能（等连接动画收尾）。
      Future<void>.delayed(const Duration(milliseconds: 900), () {
        if (mounted) maybeShowWhatsNew(context);
      });
    });
  }

  void _warmNextPane() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _warmStage >= 3) return;
      setState(() => _warmStage = widget.preparing ? _warmStage + 1 : 3);
      if (_warmStage < 3) _warmNextPane();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final app = AppScope.read(context);
    if (!identical(app, _app)) {
      _app?.contextReveal.removeListener(_onReveal);
      _app?.contextOpen.removeListener(_syncInspectorShown);
      _app = app;
      app.contextReveal.addListener(_onReveal);
      app.contextOpen.addListener(_syncInspectorShown);
      _syncInspectorShown();
    }
  }

  @override
  void dispose() {
    _keys.dispose();
    WidgetsBinding.instance.removeObserver(this);
    _app?.contextReveal.removeListener(_onReveal);
    _app?.contextOpen.removeListener(_syncInspectorShown);
    _overlay.dispose();
    _inspectorShown.dispose();
    super.dispose();
  }

  bool get _compactMode => _wasCompact ?? false;

  void _syncInspectorShown() {
    final app = _app;
    if (app == null) return;
    _inspectorShown.value = _overlayMode ? _overlayWanted : (_inline && app.contextOpen.value);
  }

  void _onReveal() {
    if (_compactMode) {
      if (_page != _Page.context) _go(_Page.context);
    } else if (_overlayMode) {
      _setOverlay(true);
    }
    // 并排时 showContext 已经把 contextOpen 设为 true。
  }

  void _go(_Page p) {
    if (p == _page) return;
    setState(() => _page = p);
  }

  void _setOverlay(bool open, {double velocity = 0}) {
    _overlayWanted = open;
    _gesture = false;
    _syncInspectorShown();
    final target = open ? 1.0 : 0.0;
    if (VisualPrefs.reduced(context)) {
      _overlay.value = target;
    } else {
      _overlay.animateWith(SpringSimulation(AppSprings.smooth, _overlay.value, target, velocity));
    }
    setState(() {});
  }

  void _toggleInspector(AppController app) {
    if (app.roomController == null) return;
    if (_compactMode) {
      _go(_page == _Page.context ? _Page.chat : _Page.context);
    } else if (_overlayMode) {
      _setOverlay(!_overlayWanted);
    } else {
      app.contextOpen.value = !app.contextOpen.value;
    }
  }

  void _toggleSidebar(AppController app) {
    if (_compactMode || _book) return;
    app.sidebarOpen.value = !app.sidebarOpen.value;
  }

  /// 窗口在手机 / 宽屏之间切换（折叠屏折起、展开，分屏拖动）时，接着显示刚才在看的东西。
  void _enterMode({required bool compact, required bool overlay, required bool book, required AppController app}) {
    final was = _wasCompact;
    if (was == null && compact && app.restoredRoom && app.roomController != null) {
      _page = _Page.chat;
    }
    if (was != null && was != compact) {
      if (compact) {
        final showingInspector = _overlayMode && _overlayWanted;
        _page = app.roomController == null ? _Page.rooms : (showingInspector ? _Page.context : _Page.chat);
        _overlayWanted = false;
        _overlay.value = 0;
      } else if (_page == _Page.context) {
        if (overlay) {
          _overlayWanted = true;
          _overlay.value = 1;
        } else {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) app.contextOpen.value = true;
          });
        }
      }
    } else if (!compact && _overlayMode && !overlay) {
      // 窗口变宽到可以并排：浮层收起，协作面板按“并排”的偏好显示。
      _overlayWanted = false;
      _overlay.value = 0;
    }
    final changed = _overlayMode != (!compact && overlay) || _inline != (!compact && !overlay) || _book != book;
    _wasCompact = compact;
    _overlayMode = !compact && overlay;
    _inline = !compact && !overlay;
    _book = book;
    if (changed || was != compact) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _syncInspectorShown();
      });
    }
  }

  // -------------------------------------------------------------------------
  // 安卓预测式返回：浮出的协作面板跟着返回手势往外退，松手确认后收起，取消则弹回。
  // （手机页面栈的返回在 PageStack 里处理。）
  // -------------------------------------------------------------------------

  @override
  bool handleStartBackGesture(PredictiveBackEvent backEvent) {
    if (backEvent.isButtonEvent || _compactMode || !_overlayMode || !_overlayWanted) return false;
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return false;
    if (VisualPrefs.reduced(context)) return false;
    _gesture = true;
    _overlay.stop();
    _gestureBase = _overlay.value;
    return true;
  }

  @override
  void handleUpdateBackGestureProgress(PredictiveBackEvent backEvent) {
    if (!_gesture) return;
    _overlay.value = _gestureBase * (1 - 0.4 * backEvent.progress);
  }

  @override
  void handleCancelBackGesture() {
    if (!_gesture) return;
    _setOverlay(true);
  }

  @override
  void handleCommitBackGesture() {
    if (!_gesture) return;
    _setOverlay(false, velocity: -1.5);
  }

  // -------------------------------------------------------------------------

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
      const SingleActivator(LogicalKeyboardKey.keyP, control: true): () => unawaited(showFileFinder(context)),
      const SingleActivator(LogicalKeyboardKey.keyP, control: true, shift: true): () => unawaited(showProjectSwitcher(context)),
      const SingleActivator(LogicalKeyboardKey.slash, control: true): () => unawaited(showShortcutsSheet(context)),
      const SingleActivator(LogicalKeyboardKey.comma, control: true): () => unawaited(showSettingsSheet(context)),
      // 与 VS Code 相同：Ctrl+B 左侧栏，Ctrl+Alt+B 右侧协作面板。
      const SingleActivator(LogicalKeyboardKey.keyB, control: true): () => _toggleSidebar(app),
      const SingleActivator(LogicalKeyboardKey.keyB, control: true, alt: true): () => _toggleInspector(app),
      const SingleActivator(LogicalKeyboardKey.escape): () {
        if (_overlayMode && _overlayWanted) _setOverlay(false);
      },
      const SingleActivator(LogicalKeyboardKey.arrowDown, alt: true): () => _cycleAuthorFilter(app, room, 1),
      const SingleActivator(LogicalKeyboardKey.arrowUp, alt: true): () => _cycleAuthorFilter(app, room, -1),
      for (var i = 0; i < 9; i++)
        SingleActivator(
          LogicalKeyboardKey(LogicalKeyboardKey.digit1.keyId + i),
          control: true,
        ): () => _selectRoomIndex(app, i),
    };
    // 没有任何控件获得焦点时（刚进入工作区、关掉弹层后）由工作区接住键盘，快捷键照样可用。
    return CallbackShortcuts(
      bindings: bindings,
      child: Focus(focusNode: _keys, child: Scaffold(
        backgroundColor: Colors.transparent,
        body: ApprovalToastHost(
          child: OfflineNotice(child: UpdateNotice(child: LayoutBuilder(
            builder: (context, cons) {
              final w = cons.maxWidth;
              final compact = w < Breakpoints.medium;
              final fold = compact ? null : FoldInfo.of(context);
              // 书本形态只在折痕两侧都放得下时才分屏（分屏 / 自由窗口跨在折痕上时，一侧可能很窄）。
              final book = fold != null &&
                  fold.vertical &&
                  fold.separating &&
                  fold.bounds.left >= 300 &&
                  w - fold.bounds.right >= 320;
              final overlay = !compact && (book || w < Breakpoints.expanded);
              _enterMode(compact: compact, overlay: overlay, book: book, app: app);
              if (compact) return _compact(app, room);
              final insets = floatingInsets(context);
              final Widget body = book
                  ? _bookLayout(app, room, fold, insets, cons.biggest)
                  : _regular(app, room, insets, wide: w >= Breakpoints.expanded);
              return PopScope(
                canPop: !(_overlayMode && _overlayWanted),
                onPopInvokedWithResult: (didPop, _) {
                  if (!didPop) _setOverlay(false);
                },
                child: body,
              );
            },
          ))),
        ),
      )),
    );
  }

  /// 中栏按圆桌重建；转场由 ChatView 内部的消息列表完成（玻璃输入框不参与淡入淡出，避免模糊层闪烁）。
  Widget _chatSwitcher(AppController app, RoomController? room, {required bool compact, VoidCallback? onBack}) {
    if (_warmStage < 2) return const SizedBox.shrink();
    if (room == null) {
      final hasProject = app.project != null;
      return GlassPanel(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                EmptyHint(
                  icon: hasProject ? Icons.forum_outlined : Icons.folder_open_rounded,
                  title: hasProject ? '这个项目还没有圆桌' : '选择一个项目开始协作',
                ),
                FilledButton.icon(
                  onPressed: () => hasProject ? showCreateRoomDialog(context, app) : showProjectSheet(context),
                  icon: Icon(hasProject ? Icons.add_rounded : Icons.folder_open_rounded),
                  label: Text(hasProject ? '新建专题圆桌' : '打开项目'),
                ),
              ],
            ),
          ),
        ),
      );
    }
    final sidebarToggle = !compact && !_book;
    return PageReveal(
      key: ValueKey(room.roomId),
      child: ChatView(
        room: room,
        compact: compact,
        onBack: onBack,
        onToggleContext: () => _toggleInspector(app),
        inspectorShown: compact ? null : _inspectorShown,
        onToggleSidebar: sidebarToggle ? () => _toggleSidebar(app) : null,
        sidebarShown: sidebarToggle ? app.sidebarOpen : null,
      ),
    );
  }

  /// 宽屏：左侧栏（可收起）+ 聊天 + 协作面板（≥1180 并排，否则从右侧浮出）。
  Widget _regular(AppController app, RoomController? room, EdgeInsets insets, {required bool wide}) {
    final sidebarW = wide ? 264.0 : 248.0;
    final row = Padding(
      padding: insets,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ValueListenableBuilder<bool>(
            valueListenable: app.sidebarOpen,
            builder: (context, open, child) => _SideReveal(open: open || room == null, width: sidebarW + 4, leading: true, child: child!),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [SizedBox(width: sidebarW, child: _warmStage >= 1 ? const Sidebar() : null), const SizedBox(width: 4)],
            ),
          ),
          Expanded(child: _chatSwitcher(app, room, compact: false)),
          if (_inline)
            ValueListenableBuilder<bool>(
              valueListenable: app.contextOpen,
              builder: (context, open, _) => _SideReveal(
                open: open && room != null,
                width: 394,
                child: Padding(
                  padding: const EdgeInsets.only(left: 10),
                  child: room == null || _warmStage < 3
                      ? const SizedBox.shrink()
                      : ContextPanel(room: room, onClose: () => app.contextOpen.value = false),
                ),
              ),
            ),
        ],
      ),
    );
    if (!_overlayMode || room == null) return row;
    if (_overlayWanted) _overlayRoom = room.roomId;
    return Stack(
      children: [
        Positioned.fill(child: row),
        if (_overlayRoom == room.roomId) Positioned.fill(child: _scrim()),
        if (_overlayRoom == room.roomId) Positioned(
          top: insets.top + 2,
          bottom: insets.bottom + 2,
          right: insets.right + 2,
          width: _overlayWidth,
          child: _slideOver(
            distance: _overlayWidth + insets.right + 24,
            child: ContextPanel(room: room, overContent: true, onClose: () => _setOverlay(false)),
          ),
        ),
      ],
    );
  }

  /// 书本形态（折叠屏半开、竖向折痕）：左半屏是圆桌列表，右半屏是聊天；协作面板在左半屏从折痕一侧滑出，盖住列表。
  Widget _bookLayout(AppController app, RoomController? room, FoldInfo fold, EdgeInsets insets, Size size) {
    if (_overlayWanted) _overlayRoom = room?.roomId;
    const gutter = 6.0;
    final leftW = math.max(0.0, fold.bounds.left - insets.left - gutter);
    final rightLeft = fold.bounds.right + gutter;
    return Stack(
      children: [
        Positioned(
          left: insets.left,
          top: insets.top,
          bottom: insets.bottom,
          width: leftW,
          child: ClipRect(
            child: Stack(
              fit: StackFit.expand,
              children: [
                AnimatedBuilder(
                  animation: _overlay,
                  builder: (context, child) {
                    final v = _overlay.value.clamp(0.0, 1.0);
                    return Transform.translate(offset: Offset(-0.12 * leftW * v, 0), child: child);
                  },
                  child: _warmStage >= 1 ? const Sidebar() : const SizedBox.shrink(),
                ),
                if (room != null && _overlayRoom == room.roomId)
                  _slideOver(
                    distance: leftW + 24,
                    child: ContextPanel(room: room, overContent: true, onClose: () => _setOverlay(false)),
                  ),
              ],
            ),
          ),
        ),
        Positioned(
          left: rightLeft,
          top: insets.top,
          bottom: insets.bottom,
          right: insets.right,
          child: _chatSwitcher(app, room, compact: rightLeft > 0 && size.width - rightLeft - insets.right < 560),
        ),
      ],
    );
  }

  /// 浮层背后的压暗：点一下收起。
  Widget _scrim() => IgnorePointer(
        ignoring: !_overlayWanted,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _setOverlay(false),
          child: AnimatedBuilder(
            animation: _overlay,
            builder: (context, _) => ColoredBox(
              color: Colors.black.withValues(alpha: 0.3 * _overlay.value.clamp(0.0, 1.0)),
            ),
          ),
        ),
      );

  /// iPad 式浮出面板：弹簧滑入；可以向右拖走（速度快或拖过一半就收起）；完全收起时不绘制但保留状态。
  Widget _slideOver({required double distance, required Widget child}) {
    return AnimatedBuilder(
      animation: _overlay,
      builder: (context, child) {
        final v = _overlay.value;
        return Visibility(
          visible: v > 0.002 || _overlayWanted,
          maintainState: true,
          child: Transform.translate(offset: Offset((1 - v) * distance, 0), child: child),
        );
      },
      child: GestureDetector(
        onHorizontalDragStart: (_) => _overlay.stop(),
        onHorizontalDragUpdate: (d) {
          _overlay.value = (_overlay.value - d.delta.dx / distance).clamp(0.0, 1.0);
        },
        onHorizontalDragEnd: (d) {
          final vx = d.velocity.pixelsPerSecond.dx;
          final close = vx > 350 || (vx > -350 && _overlay.value < 0.6);
          _setOverlay(!close, velocity: -vx / distance);
        },
        child: Stack(
          children: [
            Positioned.fill(child: child),
            // 顶部的小抓手（iPad Slide Over）：提示这块面板可以拖走。
            Positioned(
              top: 5,
              left: 0,
              right: 0,
              child: IgnorePointer(
                child: Center(
                  child: Container(
                    width: 36,
                    height: 4,
                    decoration: BoxDecoration(
                      color: context.colors.textTertiary.withValues(alpha: 0.45),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 手机：圆桌列表 → 聊天 → 协作面板，整页推入推出，支持预测式返回。
  Widget _compact(AppController app, RoomController? room) {
    final page = room == null ? _Page.rooms : _page;
    final pages = <Object>[_Page.rooms, if (page != _Page.rooms) _Page.chat, if (page == _Page.context) _Page.context];
    return SafeArea(
      child: PageStack(
        pages: pages,
        onPop: () => _go(page == _Page.context ? _Page.chat : _Page.rooms),
        builder: (context, p) => switch (p as _Page) {
          _Page.rooms => _warmStage >= 1 ? Sidebar(framed: false, onRoomOpened: () => _go(_Page.chat)) : const SizedBox.shrink(),
          _Page.chat => _chatSwitcher(app, room, compact: true, onBack: () => _go(_Page.rooms)),
          _Page.context => room == null ? const SizedBox.shrink() : _contextPage(app, room),
        },
      ),
    );
  }

  Widget _contextPage(AppController app, RoomController room) {
    final c = context.colors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(6, 6, 8, 0),
          child: Row(
            children: [
              IconAction(icon: Icons.arrow_back_rounded, tooltip: '返回聊天', size: 38, iconSize: 20, onTap: () => _go(_Page.chat)),
              const SizedBox(width: 4),
              Expanded(
                child: FitText(app.room?.name ?? '', style: TextStyle(fontSize: 13, color: c.textSecondary)),
              ),
            ],
          ),
        ),
        Expanded(
          child: ContextPanel(
            room: room,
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
    );
  }
}

/// 侧栏展开 / 收起（macOS / iPadOS 的方式）：外框随弹簧滑入滑出，内容保持原宽度不重排。
/// [leading] 为左侧栏：收起时向左滑出；否则是右侧栏：向右滑出。
/// 不用透明度过渡：玻璃（背景模糊）放在半透明图层里会暂时失去模糊。
class _SideReveal extends StatelessWidget {
  const _SideReveal({required this.open, required this.width, required this.child, this.leading = false});
  final bool open;
  final double width;
  final bool leading;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return SpringBuilder(
      value: open ? 1 : 0,
      spring: AppSprings.smooth,
      builder: (context, t, child) {
        final f = t.clamp(0.0, 1.0);
        return ClipRect(
          child: Align(
            alignment: leading ? Alignment.centerRight : Alignment.centerLeft,
            widthFactor: f,
            child: Visibility(visible: f > 0.001, maintainState: true, child: child!),
          ),
        );
      },
      child: SizedBox(width: width, child: child),
    );
  }
}
