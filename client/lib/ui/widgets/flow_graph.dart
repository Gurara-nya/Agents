import 'dart:collection';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';

/// 流程图布局：节点按层级或稳定网格排布，位置变化平滑过渡，连线自动避开卡片。
///
/// 用法：
/// ```dart
/// FlowGraph(
///   edges: [FlowEdge('root', 'm1'), FlowEdge('m1', 'm2', label: '交接 1/6')],
///   children: [
///     FlowNode(id: 'root', level: 0, shape: FlowNodeShape.wide, child: ...),
///     FlowNode(id: 'm1', level: 1, child: ...),
///   ],
/// )
/// ```

@immutable
class FlowEdge {
  const FlowEdge(this.from, this.to, {this.label, this.color, this.live = false, this.dashed = false});
  final String from;
  final String to;
  final String? label;
  final Color? color;

  /// 进行中的连线：加粗、用 [color]。
  final bool live;
  final bool dashed;

  @override
  bool operator ==(Object other) =>
      other is FlowEdge &&
      other.from == from &&
      other.to == to &&
      other.label == label &&
      other.color == color &&
      other.live == live &&
      other.dashed == dashed;

  @override
  int get hashCode => Object.hash(from, to, label, color, live, dashed);
}

/// 节点形状：普通卡片（等宽）、整行宽节点（本轮的发言）、按内容宽度的小胶囊。
enum FlowNodeShape { card, wide, pill }

class FlowNodeData extends ContainerBoxParentData<RenderBox> {
  String id = '';
  int level = 0;
  FlowNodeShape shape = FlowNodeShape.card;

  /// 紧凑排列时占几列（卡片默认在生命周期内保持固定列宽，避免跳变）。
  int span = 1;
}

class FlowNode extends ParentDataWidget<FlowNodeData> {
  const FlowNode({
    super.key,
    required this.id,
    required this.level,
    this.shape = FlowNodeShape.card,
    this.span = 1,
    required super.child,
  });

  final String id;
  final int level;
  final FlowNodeShape shape;
  final int span;

  @override
  void applyParentData(RenderObject renderObject) {
    final d = renderObject.parentData! as FlowNodeData;
    if (d.id != id || d.level != level || d.shape != shape || d.span != span) {
      d
        ..id = id
        ..level = level
        ..shape = shape
        ..span = span;
      renderObject.parent?.markNeedsLayout();
    }
  }

  @override
  Type get debugTypicalAncestorWidgetClass => _FlowGraphRender;
}

/// 带连续平滑位移过渡与自动避障正交圆角连线的流程图容器。
class FlowGraph extends StatefulWidget {
  const FlowGraph({
    super.key,
    required this.edges,
    required this.children,
    required this.edgeColor,
    required this.labelStyle,
    required this.labelBackground,
    this.nodeWidth = 300,
    this.minNodeWidth = 236,
    this.wideWidth = 720,
    this.hGap = 18,
    this.vGap = 46,
    this.lineGap = 14,
    this.packed = false,
    this.fixedColumns,
    this.animate = true,
  });

  final List<FlowEdge> edges;
  final List<Widget> children;

  /// true：节点按顺序在稳定网格中排列；false：按 level 分层。
  final bool packed;

  /// 可选固定列数上限（不随卡片数量增加而变化，保证已有卡片水平位置稳定）。
  final int? fixedColumns;
  final bool animate;
  final Color edgeColor;
  final TextStyle labelStyle;
  final Color labelBackground;
  final double nodeWidth;
  final double minNodeWidth;
  final double wideWidth;
  final double hGap;
  final double vGap;
  final double lineGap;

  @override
  State<FlowGraph> createState() => _FlowGraphState();
}

class _FlowGraphState extends State<FlowGraph> with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  RenderFlowGraph? _render;
  Duration _lastElapsed = Duration.zero;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
  }

  @override
  void dispose() {
    _ticker.dispose();
    _render?.onAnimationNeeded = null;
    _render = null;
    super.dispose();
  }

  void _attachRender(RenderFlowGraph render) {
    if (_render == render) return;
    _render?.onAnimationNeeded = null;
    _render = render;
    render.onAnimationNeeded = _ensureTicking;
  }

  void _ensureTicking() {
    if (!mounted || _ticker.isActive) return;
    _lastElapsed = Duration.zero;
    _ticker.start();
  }

  void _onTick(Duration elapsed) {
    final dt = _lastElapsed == Duration.zero
        ? (1.0 / 60.0)
        : ((elapsed - _lastElapsed).inMicroseconds / 1e6).clamp(0.001, 0.05);
    _lastElapsed = elapsed;
    final stillMoving = _render?.stepAnimation(dt) ?? false;
    if (!stillMoving && _ticker.isActive) {
      _ticker.stop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final allowMotion = widget.animate && !VisualPrefs.reduced(context);
    return _FlowGraphRender(
      edges: widget.edges,
      edgeColor: widget.edgeColor,
      labelStyle: widget.labelStyle,
      labelBackground: widget.labelBackground,
      nodeWidth: widget.nodeWidth,
      minNodeWidth: widget.minNodeWidth,
      wideWidth: widget.wideWidth,
      hGap: widget.hGap,
      vGap: widget.vGap,
      lineGap: widget.lineGap,
      packed: widget.packed,
      fixedColumns: widget.fixedColumns,
      animate: allowMotion,
      onAttach: _attachRender,
      children: widget.children,
    );
  }
}

class _FlowGraphRender extends MultiChildRenderObjectWidget {
  const _FlowGraphRender({
    required this.edges,
    required super.children,
    required this.edgeColor,
    required this.labelStyle,
    required this.labelBackground,
    required this.nodeWidth,
    required this.minNodeWidth,
    required this.wideWidth,
    required this.hGap,
    required this.vGap,
    required this.lineGap,
    required this.packed,
    required this.fixedColumns,
    required this.animate,
    required this.onAttach,
  });

  final List<FlowEdge> edges;
  final bool packed;
  final int? fixedColumns;
  final bool animate;
  final Color edgeColor;
  final TextStyle labelStyle;
  final Color labelBackground;
  final double nodeWidth;
  final double minNodeWidth;
  final double wideWidth;
  final double hGap;
  final double vGap;
  final double lineGap;
  final ValueChanged<RenderFlowGraph> onAttach;

  @override
  RenderFlowGraph createRenderObject(BuildContext context) {
    final ro = RenderFlowGraph(
      edges: edges,
      edgeColor: edgeColor,
      labelStyle: labelStyle,
      labelBackground: labelBackground,
      nodeWidth: nodeWidth,
      minNodeWidth: minNodeWidth,
      wideWidth: wideWidth,
      hGap: hGap,
      vGap: vGap,
      lineGap: lineGap,
      packed: packed,
      fixedColumns: fixedColumns,
      animate: animate,
      textDirection: Directionality.of(context),
    );
    onAttach(ro);
    return ro;
  }

  @override
  void updateRenderObject(BuildContext context, RenderFlowGraph renderObject) {
    onAttach(renderObject);
    renderObject
      ..edges = edges
      ..edgeColor = edgeColor
      ..labelStyle = labelStyle
      ..labelBackground = labelBackground
      ..nodeWidth = nodeWidth
      ..minNodeWidth = minNodeWidth
      ..wideWidth = wideWidth
      ..hGap = hGap
      ..vGap = vGap
      ..lineGap = lineGap
      ..packed = packed
      ..fixedColumns = fixedColumns
      ..animate = animate
      ..textDirection = Directionality.of(context);
  }
}

/// 自动避障正交连线求解结果（供渲染与单元测试复用）。
@immutable
class RoutedFlowEdge {
  const RoutedFlowEdge({
    required this.points,
    required this.labelPoint,
    required this.usedDetour,
  });

  final List<Offset> points;
  final Offset labelPoint;
  final bool usedDetour;
}

/// 纯几何避障连线路由器：在避开所有无关节点矩形的前提下，寻找折线最短、拐角最少的正交路径。
class FlowEdgeRouter {
  const FlowEdgeRouter._();

  static const double _obstacleMargin = 10.0;
  static const double _portStub = 16.0;
  static const double _outerMargin = 18.0;
  static const double _bendPenalty = 28.0;
  static const double _overlapPenalty = 18.0;

  /// 计算从 [fromId] 到 [toId] 的避障折线。
  static RoutedFlowEdge route({
    required String fromId,
    required String toId,
    required Map<String, Rect> rects,
    required double canvasWidth,
    required double hGap,
    required double vGap,
    List<List<Offset>> existingPaths = const [],
  }) {
    final a = rects[fromId]!;
    final b = rects[toId]!;
    final obstacles = <Rect>[
      for (final entry in rects.entries)
        if (entry.key != fromId && entry.key != toId) entry.value.inflate(_obstacleMargin),
    ];

    // 1. 快速路径：同一行、水平紧邻且视线无遮挡。
    final sameRowHoriz = b.left >= a.right - 0.5 &&
        b.left - a.right <= hGap + 18 &&
        (a.top - b.top).abs() < math.max(a.height, b.height) * 0.75;
    if (sameRowHoriz) {
      double anchorY(Rect r) => r.height < 48 ? r.center.dy : r.top + math.min(r.height / 2, 46);
      final p0 = Offset(a.right, anchorY(a));
      final p3 = Offset(b.left - 1, anchorY(b));
      final midX = (p0.dx + p3.dx) * 0.5;
      final pts = (p0.dy - p3.dy).abs() < 1.5
          ? [p0, p3]
          : [p0, Offset(midX, p0.dy), Offset(midX, p3.dy), p3];
      if (!_polylineHitsAny(pts, obstacles)) {
        return RoutedFlowEdge(
          points: pts,
          labelPoint: Offset(midX, (p0.dy + p3.dy) * 0.5),
          usedDetour: false,
        );
      }
    }

    // 2. 选择起止端口和外伸短桩（保证箭头以干净法线方向出入卡片）。
    final bool downward = b.top >= a.bottom + 6;
    final bool upward = a.top >= b.bottom + 6;
    final Offset aAnchor, aStub, bStub, bAnchor;
    if (downward) {
      final stubY = math.min(_portStub, math.max(8.0, (b.top - a.bottom) * 0.35));
      aAnchor = Offset(a.center.dx, a.bottom);
      aStub = Offset(a.center.dx, a.bottom + stubY);
      bAnchor = Offset(b.center.dx, b.top - 1);
      bStub = Offset(b.center.dx, b.top - stubY);
      // 正交单通道直连快速路径（同列且无阻挡，或单行间隙直接拐一次无阻挡）。
      final midY = (a.bottom + b.top) * 0.5;
      final direct = (aAnchor.dx - bAnchor.dx).abs() < 1.5
          ? [aAnchor, bAnchor]
          : [aAnchor, Offset(aAnchor.dx, midY), Offset(bAnchor.dx, midY), bAnchor];
      if (!_polylineHitsAny(direct, obstacles)) {
        final labelPt = _pickLabelPoint(direct, rects, fromId, toId);
        return RoutedFlowEdge(points: direct, labelPoint: labelPt, usedDetour: false);
      }
    } else if (upward) {
      aAnchor = Offset(a.center.dx, a.top);
      aStub = Offset(a.center.dx, a.top - math.min(_portStub, vGap * 0.42));
      bAnchor = Offset(b.center.dx, b.bottom + 1);
      bStub = Offset(b.center.dx, b.bottom + math.min(_portStub, vGap * 0.42));
    } else {
      // 同一行不相邻或从右回指：从顶边出，顶边入（经上方通道绕行）。
      final lift = math.min(22.0, math.max(12.0, vGap * 0.48));
      aAnchor = Offset(a.center.dx, a.top);
      aStub = Offset(a.center.dx, a.top - lift);
      bAnchor = Offset(b.center.dx, b.top - 1);
      bStub = Offset(b.center.dx, b.top - lift);
    }

    // 3. 构建正交走廊网格（节点间隙中线 + 外侧通道 + 端口坐标），在避开障碍的前提下跑 A*。
    final allRects = rects.values.toList();
    final minX = allRects.fold(double.infinity, (v, r) => math.min(v, r.left));
    final maxX = allRects.fold(double.negativeInfinity, (v, r) => math.max(v, r.right));
    final minY = allRects.fold(double.infinity, (v, r) => math.min(v, r.top));
    final maxY = allRects.fold(double.negativeInfinity, (v, r) => math.max(v, r.bottom));

    final rawXs = <double>[
      aStub.dx,
      bStub.dx,
      math.max(6.0, minX - _outerMargin),
      math.min(math.max(canvasWidth - 6.0, maxX + _outerMargin), maxX + _outerMargin),
    ];
    final rawYs = <double>[
      aStub.dy,
      bStub.dy,
      minY - _outerMargin,
      maxY + _outerMargin,
    ];

    // 收集所有节点间的水平与垂直走廊中线。
    final leftEdges = [for (final r in allRects) r.left]..sort();
    final rightEdges = [for (final r in allRects) r.right]..sort();
    for (final rEdge in rightEdges) {
      for (final lEdge in leftEdges) {
        if (lEdge > rEdge + 4) {
          rawXs.add((rEdge + lEdge) * 0.5);
          break;
        }
      }
    }
    final topEdges = [for (final r in allRects) r.top]..sort();
    final bottomEdges = [for (final r in allRects) r.bottom]..sort();
    for (final bEdge in bottomEdges) {
      for (final tEdge in topEdges) {
        if (tEdge > bEdge + 4) {
          rawYs.add((bEdge + tEdge) * 0.5);
          break;
        }
      }
    }
    for (final o in obstacles) {
      rawXs.addAll([o.left - 2.0, o.right + 2.0]);
      rawYs.addAll([o.top - 2.0, o.bottom + 2.0]);
    }

    final xs = _dedupeSorted(rawXs, tol: 2.5);
    final ys = _dedupeSorted(rawYs, tol: 2.5);

    // 自身起止卡片内部也作为柔和阻挡（避免路线穿回起止卡片主体）。
    final innerSelf = <Rect>[
      if (a.width > 8 && a.height > 8) a.deflate(2.0),
      if (b.width > 8 && b.height > 8) b.deflate(2.0),
    ];
    final routeObstacles = [...obstacles, ...innerSelf];

    final startXi = _nearestIndex(xs, aStub.dx);
    final startYi = _nearestIndex(ys, aStub.dy);
    final endXi = _nearestIndex(xs, bStub.dx);
    final endYi = _nearestIndex(ys, bStub.dy);

    final gridPath = _astarGrid(
      xs: xs,
      ys: ys,
      startXi: startXi,
      startYi: startYi,
      endXi: endXi,
      endYi: endYi,
      obstacles: routeObstacles,
      existingPaths: existingPaths,
    );

    final List<Offset> full;
    if (gridPath != null && gridPath.isNotEmpty) {
      full = _simplify([aAnchor, aStub, ...gridPath, bStub, bAnchor]);
    } else {
      // 极端无间隙兜底：走画布外侧通道绕行，同样保证不压住中间卡片。
      final leftGutter = math.max(6.0, minX - _outerMargin);
      final rightGutter = maxX + _outerMargin;
      final useLeft = (aStub.dx - leftGutter).abs() + (bStub.dx - leftGutter).abs() <=
          (aStub.dx - rightGutter).abs() + (bStub.dx - rightGutter).abs();
      final gutterX = useLeft ? leftGutter : rightGutter;
      full = _simplify([
        aAnchor,
        aStub,
        Offset(gutterX, aStub.dy),
        Offset(gutterX, bStub.dy),
        bStub,
        bAnchor,
      ]);
    }

    final labelPt = _pickLabelPoint(full, rects, fromId, toId);
    return RoutedFlowEdge(points: full, labelPoint: labelPt, usedDetour: true);
  }

  static List<double> _dedupeSorted(List<double> raw, {double tol = 2.0}) {
    final sorted = [...raw]..sort();
    final out = <double>[];
    for (final v in sorted) {
      if (v.isNaN || !v.isFinite) continue;
      if (out.isEmpty || (v - out.last).abs() > tol) {
        out.add(v);
      }
    }
    return out;
  }

  static int _nearestIndex(List<double> vals, double target) {
    var best = 0;
    var bestDist = double.infinity;
    for (var i = 0; i < vals.length; i++) {
      final d = (vals[i] - target).abs();
      if (d < bestDist) {
        bestDist = d;
        best = i;
      }
    }
    return best;
  }

  /// 检查轴对齐线段是否穿过任何障碍矩形内部。
  static bool segmentIntersectsRect(Offset p1, Offset p2, Rect r) {
    const eps = 0.01;
    final minX = math.min(p1.dx, p2.dx);
    final maxX = math.max(p1.dx, p2.dx);
    final minY = math.min(p1.dy, p2.dy);
    final maxY = math.max(p1.dy, p2.dy);
    if (maxX <= r.left + eps || minX >= r.right - eps) return false;
    if (maxY <= r.top + eps || minY >= r.bottom - eps) return false;
    return true;
  }

  static bool _segmentHitsAny(Offset p1, Offset p2, List<Rect> obstacles) {
    for (final r in obstacles) {
      if (segmentIntersectsRect(p1, p2, r)) return true;
    }
    return false;
  }

  static bool _polylineHitsAny(List<Offset> pts, List<Rect> obstacles) {
    for (var i = 0; i + 1 < pts.length; i++) {
      if (_segmentHitsAny(pts[i], pts[i + 1], obstacles)) return true;
    }
    return false;
  }

  static bool _pointInAny(Offset p, List<Rect> obstacles) {
    for (final r in obstacles) {
      if (p.dx > r.left + 0.01 && p.dx < r.right - 0.01 && p.dy > r.top + 0.01 && p.dy < r.bottom - 0.01) {
        return true;
      }
    }
    return false;
  }

  static double _overlapCost(Offset p1, Offset p2, List<List<Offset>> existing) {
    if (existing.isEmpty) return 0;
    final horiz = (p1.dy - p2.dy).abs() < 0.5;
    for (final path in existing) {
      for (var i = 0; i + 1 < path.length; i++) {
        final q1 = path[i], q2 = path[i + 1];
        if (horiz && (q1.dy - q2.dy).abs() < 0.5 && (q1.dy - p1.dy).abs() < 3.0) {
          final a0 = math.min(p1.dx, p2.dx), a1 = math.max(p1.dx, p2.dx);
          final b0 = math.min(q1.dx, q2.dx), b1 = math.max(q1.dx, q2.dx);
          if (math.min(a1, b1) - math.max(a0, b0) > 6.0) return _overlapPenalty;
        } else if (!horiz && (q1.dx - q2.dx).abs() < 0.5 && (q1.dx - p1.dx).abs() < 3.0) {
          final a0 = math.min(p1.dy, p2.dy), a1 = math.max(p1.dy, p2.dy);
          final b0 = math.min(q1.dy, q2.dy), b1 = math.max(q1.dy, q2.dy);
          if (math.min(a1, b1) - math.max(a0, b0) > 6.0) return _overlapPenalty;
        }
      }
    }
    return 0;
  }

  static List<Offset>? _astarGrid({
    required List<double> xs,
    required List<double> ys,
    required int startXi,
    required int startYi,
    required int endXi,
    required int endYi,
    required List<Rect> obstacles,
    required List<List<Offset>> existingPaths,
  }) {
    final nx = xs.length;
    final ny = ys.length;
    if (nx == 0 || ny == 0) return null;

    // state id = ((yi * nx + xi) * 3 + dir), dir: 0=init, 1=horiz, 2=vert
    int keyOf(int xi, int yi, int dir) => ((yi * nx) + xi) * 3 + dir;
    final totalStates = nx * ny * 3;
    final gScore = List<double>.filled(totalStates, double.infinity);
    final parent = List<int>.filled(totalStates, -1);
    final closed = List<bool>.filled(totalStates, false);

    final open = <_AStarNode>[];
    void push(_AStarNode node) {
      open.add(node);
      var i = open.length - 1;
      while (i > 0) {
        final p = (i - 1) >> 1;
        if (open[p].f <= open[i].f) break;
        final tmp = open[p];
        open[p] = open[i];
        open[i] = tmp;
        i = p;
      }
    }

    _AStarNode pop() {
      final top = open.first;
      final last = open.removeLast();
      if (open.isNotEmpty) {
        open[0] = last;
        var i = 0;
        while (true) {
          final l = i * 2 + 1;
          final r = l + 1;
          var best = i;
          if (l < open.length && open[l].f < open[best].f) best = l;
          if (r < open.length && open[r].f < open[best].f) best = r;
          if (best == i) break;
          final tmp = open[i];
          open[i] = open[best];
          open[best] = tmp;
          i = best;
        }
      }
      return top;
    }

    final startKey = keyOf(startXi, startYi, 0);
    gScore[startKey] = 0;
    final goalX = xs[endXi];
    final goalY = ys[endYi];
    push(_AStarNode(
      state: startKey,
      f: (xs[startXi] - goalX).abs() + (ys[startYi] - goalY).abs(),
    ));

    int goalState = -1;
    const dirs = [(1, 0, 1), (-1, 0, 1), (0, 1, 2), (0, -1, 2)];

    while (open.isNotEmpty) {
      final cur = pop();
      if (closed[cur.state]) continue;
      closed[cur.state] = true;

      final dir = cur.state % 3;
      final cell = cur.state ~/ 3;
      final xi = cell % nx;
      final yi = cell ~/ nx;

      if (xi == endXi && yi == endYi) {
        goalState = cur.state;
        break;
      }

      final p1 = Offset(xs[xi], ys[yi]);
      for (final (dx, dy, nextDir) in dirs) {
        final nxi = xi + dx;
        final nyi = yi + dy;
        if (nxi < 0 || nxi >= nx || nyi < 0 || nyi >= ny) continue;
        final nextState = keyOf(nxi, nyi, nextDir);
        if (closed[nextState]) continue;
        final p2 = Offset(xs[nxi], ys[nyi]);
        // 目标点允许紧靠节点边，其余节点及连线不得进入障碍区。
        final isGoal = nxi == endXi && nyi == endYi;
        if (!isGoal && _pointInAny(p2, obstacles)) continue;
        if (_segmentHitsAny(p1, p2, obstacles)) continue;

        final segLen = (p1.dx - p2.dx).abs() + (p1.dy - p2.dy).abs();
        final bend = (dir != 0 && dir != nextDir) ? _bendPenalty : 0.0;
        final overlap = _overlapCost(p1, p2, existingPaths);
        final tentative = gScore[cur.state] + segLen + bend + overlap;
        if (tentative < gScore[nextState]) {
          gScore[nextState] = tentative;
          parent[nextState] = cur.state;
          final h = (p2.dx - goalX).abs() + (p2.dy - goalY).abs();
          push(_AStarNode(state: nextState, f: tentative + h));
        }
      }
    }

    if (goalState < 0) return null;
    final out = <Offset>[];
    var s = goalState;
    while (s >= 0) {
      final cell = s ~/ 3;
      final xi = cell % nx;
      final yi = cell ~/ nx;
      out.add(Offset(xs[xi], ys[yi]));
      s = parent[s];
    }
    return out.reversed.toList();
  }

  static List<Offset> _simplify(List<Offset> pts) {
    final cleaned = <Offset>[];
    for (final p in pts) {
      if (cleaned.isEmpty || (cleaned.last - p).distance > 0.5) {
        cleaned.add(p);
      }
    }
    if (cleaned.length <= 2) return cleaned;
    final out = <Offset>[cleaned.first];
    for (var i = 1; i + 1 < cleaned.length; i++) {
      final a = out.last;
      final b = cleaned[i];
      final c = cleaned[i + 1];
      final sameX = (a.dx - b.dx).abs() < 0.5 && (b.dx - c.dx).abs() < 0.5;
      final sameY = (a.dy - b.dy).abs() < 0.5 && (b.dy - c.dy).abs() < 0.5;
      if (sameX || sameY) continue;
      out.add(b);
    }
    out.add(cleaned.last);
    return out;
  }

  static Offset _pickLabelPoint(
    List<Offset> pts,
    Map<String, Rect> rects,
    String fromId,
    String toId,
  ) {
    if (pts.length < 2) return pts.isEmpty ? Offset.zero : pts.first;
    final allCards = [for (final r in rects.values) r.inflate(4)];
    Offset? bestClear;
    double bestClearScore = -1;
    Offset fallback = Offset.lerp(pts.first, pts.last, 0.5)!;
    double bestFallbackLen = -1;

    for (var i = 0; i + 1 < pts.length; i++) {
      final p1 = pts[i], p2 = pts[i + 1];
      final len = (p2 - p1).distance;
      final mid = Offset((p1.dx + p2.dx) * 0.5, (p1.dy + p2.dy) * 0.5);
      if (len > bestFallbackLen) {
        bestFallbackLen = len;
        fallback = mid;
      }
      final probe = Rect.fromCenter(center: mid, width: 64, height: 22);
      final hitsCard = allCards.any((r) => r.overlaps(probe));
      // 优先选择较长且位于卡片间隙中的水平/垂直主段。
      final horizBonus = (p1.dy - p2.dy).abs() < 1.0 ? 1.15 : 1.0;
      final score = len * horizBonus;
      if (!hitsCard && score > bestClearScore) {
        bestClearScore = score;
        bestClear = mid;
      }
    }
    return bestClear ?? fallback;
  }
}

class _AStarNode {
  const _AStarNode({required this.state, required this.f});
  final int state;
  final double f;
}

class RenderFlowGraph extends RenderBox
    with ContainerRenderObjectMixin<RenderBox, FlowNodeData>, RenderBoxContainerDefaultsMixin<RenderBox, FlowNodeData> {
  RenderFlowGraph({
    required List<FlowEdge> edges,
    required Color edgeColor,
    required TextStyle labelStyle,
    required Color labelBackground,
    required double nodeWidth,
    required double minNodeWidth,
    required double wideWidth,
    required double hGap,
    required double vGap,
    required double lineGap,
    required bool packed,
    required int? fixedColumns,
    required bool animate,
    required TextDirection textDirection,
  })  : _edges = edges,
        _packed = packed,
        _fixedColumns = fixedColumns,
        _animate = animate,
        _edgeColor = edgeColor,
        _labelStyle = labelStyle,
        _labelBackground = labelBackground,
        _nodeWidth = nodeWidth,
        _minNodeWidth = minNodeWidth,
        _wideWidth = wideWidth,
        _hGap = hGap,
        _vGap = vGap,
        _lineGap = lineGap,
        _textDirection = textDirection;

  VoidCallback? onAnimationNeeded;

  List<FlowEdge> _edges;
  set edges(List<FlowEdge> v) {
    if (listEquals(v, _edges)) return;
    _edges = v;
    markNeedsPaint();
  }

  Color _edgeColor;
  set edgeColor(Color v) {
    if (v == _edgeColor) return;
    _edgeColor = v;
    markNeedsPaint();
  }

  TextStyle _labelStyle;
  set labelStyle(TextStyle v) {
    if (v == _labelStyle) return;
    _labelStyle = v;
    markNeedsPaint();
  }

  Color _labelBackground;
  set labelBackground(Color v) {
    if (v == _labelBackground) return;
    _labelBackground = v;
    markNeedsPaint();
  }

  double _nodeWidth;
  set nodeWidth(double v) {
    if (v == _nodeWidth) return;
    _nodeWidth = v;
    markNeedsLayout();
  }

  double _minNodeWidth;
  set minNodeWidth(double v) {
    if (v == _minNodeWidth) return;
    _minNodeWidth = v;
    markNeedsLayout();
  }

  double _wideWidth;
  set wideWidth(double v) {
    if (v == _wideWidth) return;
    _wideWidth = v;
    markNeedsLayout();
  }

  double _hGap;
  set hGap(double v) {
    if (v == _hGap) return;
    _hGap = v;
    markNeedsLayout();
  }

  double _vGap;
  set vGap(double v) {
    if (v == _vGap) return;
    _vGap = v;
    markNeedsLayout();
  }

  double _lineGap;
  set lineGap(double v) {
    if (v == _lineGap) return;
    _lineGap = v;
    markNeedsLayout();
  }

  bool _packed;
  set packed(bool v) {
    if (v == _packed) return;
    _packed = v;
    markNeedsLayout();
  }

  int? _fixedColumns;
  set fixedColumns(int? v) {
    if (v == _fixedColumns) return;
    _fixedColumns = v;
    markNeedsLayout();
  }

  bool _animate;
  set animate(bool v) {
    if (v == _animate) return;
    _animate = v;
    if (!v) _snapAllToTarget();
  }

  TextDirection _textDirection;
  set textDirection(TextDirection v) {
    if (v == _textDirection) return;
    _textDirection = v;
    markNeedsPaint();
  }

  final Map<String, Rect> _rects = {};
  final Map<String, Offset> _targetOffsets = {};
  final Map<String, Offset> _displayOffsets = {};
  bool _hasLaidOutOnce = false;

  /// 当前各节点实时绘制矩形（供测试与调试检验）。
  Map<String, Rect> get nodeRects => Map.unmodifiable(_rects);

  void _snapAllToTarget() {
    var child = firstChild;
    while (child != null) {
      final d = child.parentData! as FlowNodeData;
      final target = _targetOffsets[d.id];
      if (target != null) {
        _displayOffsets[d.id] = target;
        d.offset = target;
        _rects[d.id] = target & child.size;
      }
      child = d.nextSibling;
    }
    markNeedsPaint();
  }

  /// 每帧平滑插值卡片位置（临界阻尼指数逼近，收敛 < 0.35px 后自动停表）。
  bool stepAnimation(double dt) {
    if (!_animate) {
      _snapAllToTarget();
      return false;
    }
    // 1 - e^(-15 * dt)：在 60fps 下每帧平滑推进 ~22%，约 260ms 丝滑到位且无过冲跳动。
    final alpha = 1.0 - math.exp(-15.0 * dt);
    var moving = false;
    var child = firstChild;
    while (child != null) {
      final d = child.parentData! as FlowNodeData;
      final target = _targetOffsets[d.id];
      if (target != null) {
        final cur = _displayOffsets[d.id] ?? target;
        final dist = (target - cur).distance;
        final next = dist < 0.35 ? target : Offset.lerp(cur, target, alpha)!;
        if (dist >= 0.35) moving = true;
        _displayOffsets[d.id] = next;
        d.offset = next;
        _rects[d.id] = next & child.size;
      }
      child = d.nextSibling;
    }
    markNeedsPaint();
    return moving;
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! FlowNodeData) child.parentData = FlowNodeData();
  }

  /// 布局（dry 时只计算尺寸，不动子节点）。
  Size _compute(BoxConstraints constraints, {required bool dry}) =>
      _packed ? _computePacked(constraints, dry: dry) : _computeLevels(constraints, dry: dry);

  /// 稳定网格紧凑排列：
  /// * 列数 `k` 仅取决于画布宽度与 `fixedColumns`（不随新卡片数量增加而改变），
  ///   彻底避免已有卡片在后续卡片出现时发生水平跳变；
  /// * 位置变动经由 `_displayOffsets` 连续平滑过渡。
  Size _computePacked(BoxConstraints constraints, {required bool dry}) {
    final maxW = constraints.maxWidth.isFinite ? constraints.maxWidth : _wideWidth;
    final kids = <RenderBox>[];
    var child = firstChild;
    while (child != null) {
      kids.add(child);
      child = (child.parentData! as FlowNodeData).nextSibling;
    }
    FlowNodeShape shapeOf(RenderBox b) => (b.parentData! as FlowNodeData).shape;
    // 为外侧避障连线留出安全边距（仅在桌面宽屏生效）。
    final sidePad = maxW >= 620 ? 24.0 : 0.0;
    final innerW = math.max(200.0, maxW - sidePad * 2);
    final cap = math.max(1, ((innerW + _hGap) / (_minNodeWidth + _hGap)).floor());
    int spanOf(RenderBox b) => math.min(cap, math.max(1, (b.parentData! as FlowNodeData).span));

    final cardKids = [for (final b in kids) if (shapeOf(b) == FlowNodeShape.card) b];
    final maxCardSpan = cardKids.fold(1, (a, b) => math.max(a, spanOf(b)));
    final int k;
    if (_fixedColumns != null) {
      k = math.max(1, math.min(cap, _fixedColumns!));
    } else if (cardKids.isNotEmpty && cardKids.every((b) => spanOf(b) == maxCardSpan) && maxCardSpan > 1) {
      // 全为宽卡（span=2）时按 maxCardSpan 对齐列数：避免 cap=3 时留出无用第 3 列导致整体偏左。
      k = math.max(maxCardSpan, (cap ~/ maxCardSpan) * maxCardSpan);
    } else {
      final slots = kids.where((b) => shapeOf(b) != FlowNodeShape.wide).fold(0, (a, b) => a + spanOf(b));
      k = math.max(1, math.min(cap, math.max(slots, maxCardSpan)));
    }
    final w = math.min(_nodeWidth, (innerW - (k - 1) * _hGap) / k);
    final gridW = k * w + (k - 1) * _hGap;
    final left0 = (maxW - gridW) / 2;
    final wideW = math.min(innerW, math.max(gridW, _wideWidth));

    final nextTargets = <String, Offset>{};
    final nextSizes = <String, Size>{};

    Size layoutOf(RenderBox n, BoxConstraints c) {
      if (dry) return n.getDryLayout(c);
      n.layout(c, parentUsesSize: true);
      return n.size;
    }

    void recordTarget(RenderBox n, Offset o, Size s) {
      if (dry) return;
      final d = n.parentData! as FlowNodeData;
      nextTargets[d.id] = o;
      nextSizes[d.id] = s;
    }

    var y = 0.0;
    var first = true;
    var i = 0;
    while (i < kids.length) {
      if (!first) y += _vGap;
      first = false;
      final n = kids[i];
      if (shapeOf(n) == FlowNodeShape.wide) {
        final s = layoutOf(n, BoxConstraints.tightFor(width: wideW));
        recordTarget(n, Offset((maxW - wideW) / 2, y), s);
        y += s.height;
        i++;
        continue;
      }
      final line = <RenderBox>[];
      final cols = <int>[];
      var used = 0;
      while (i < kids.length && shapeOf(kids[i]) != FlowNodeShape.wide) {
        final sp = spanOf(kids[i]);
        if (used > 0 && used + sp > k) break;
        line.add(kids[i]);
        cols.add(used);
        used += sp;
        i++;
      }
      double widthOf(RenderBox b) => spanOf(b) * w + (spanOf(b) - 1) * _hGap;
      final sizes = [
        for (final b in line)
          layoutOf(
            b,
            shapeOf(b) == FlowNodeShape.pill ? BoxConstraints(maxWidth: w) : BoxConstraints.tightFor(width: widthOf(b)),
          ),
      ];
      final hasCards = line.any((b) => shapeOf(b) == FlowNodeShape.card);
      final lineH = sizes.fold(0.0, (a, s) => math.max(a, s.height));
      if (!hasCards) {
        final total = sizes.fold(0.0, (a, s) => a + s.width) + _hGap * (line.length - 1);
        var x = (maxW - total) / 2;
        for (var j = 0; j < line.length; j++) {
          recordTarget(line[j], Offset(x, y), sizes[j]);
          x += sizes[j].width + _hGap;
        }
      } else {
        for (var j = 0; j < line.length; j++) {
          final pill = shapeOf(line[j]) == FlowNodeShape.pill;
          final x = left0 + cols[j] * (w + _hGap);
          final top = pill ? y + math.min(lineH / 2, 46) - sizes[j].height / 2 : y;
          recordTarget(line[j], Offset(x, math.max(y, top)), sizes[j]);
        }
      }
      y += lineH;
    }

    if (!dry) _commitTargets(kids, nextTargets, nextSizes);
    return constraints.constrain(Size(maxW, y));
  }

  /// 分层排列：按 level 自上而下，同层居中、放不下换行。
  Size _computeLevels(BoxConstraints constraints, {required bool dry}) {
    final maxW = constraints.maxWidth.isFinite ? constraints.maxWidth : _wideWidth;
    final kids = <RenderBox>[];
    final byLevel = SplayTreeMap<int, List<RenderBox>>();
    var child = firstChild;
    while (child != null) {
      kids.add(child);
      final d = child.parentData! as FlowNodeData;
      (byLevel[d.level] ??= []).add(child);
      child = d.nextSibling;
    }
    final nextTargets = <String, Offset>{};
    final nextSizes = <String, Size>{};
    var y = 0.0;
    var firstLevel = true;
    for (final nodes in byLevel.values) {
      if (!firstLevel) y += _vGap;
      firstLevel = false;
      var i = 0;
      var firstLine = true;
      while (i < nodes.length) {
        final head = nodes[i].parentData! as FlowNodeData;
        final List<RenderBox> line;
        final double w;
        if (head.shape == FlowNodeShape.wide) {
          line = [nodes[i]];
          w = math.min(maxW, _wideWidth);
          i++;
        } else {
          var j = i;
          while (j < nodes.length && (nodes[j].parentData! as FlowNodeData).shape != FlowNodeShape.wide) {
            j++;
          }
          final cap = math.max(1, ((maxW + _hGap) / (_minNodeWidth + _hGap)).floor());
          final k = math.min(cap, j - i);
          line = nodes.sublist(i, i + k);
          w = math.min(_nodeWidth, (maxW - (k - 1) * _hGap) / k);
          i += k;
        }
        if (!firstLine) y += _lineGap;
        firstLine = false;
        final sizes = <Size>[];
        for (final n in line) {
          final d = n.parentData! as FlowNodeData;
          final c = d.shape == FlowNodeShape.pill ? BoxConstraints(maxWidth: math.min(maxW, w)) : BoxConstraints.tightFor(width: w);
          if (dry) {
            sizes.add(n.getDryLayout(c));
          } else {
            n.layout(c, parentUsesSize: true);
            sizes.add(n.size);
          }
        }
        final lineH = sizes.fold(0.0, (a, s) => math.max(a, s.height));
        final total = sizes.fold(0.0, (a, s) => a + s.width) + _hGap * (line.length - 1);
        var x = (maxW - total) / 2;
        for (var k = 0; k < line.length; k++) {
          if (!dry) {
            final d = line[k].parentData! as FlowNodeData;
            nextTargets[d.id] = Offset(x, y);
            nextSizes[d.id] = sizes[k];
          }
          x += sizes[k].width + _hGap;
        }
        y += lineH;
      }
    }
    if (!dry) _commitTargets(kids, nextTargets, nextSizes);
    return constraints.constrain(Size(maxW, y));
  }

  void _commitTargets(List<RenderBox> kids, Map<String, Offset> nextTargets, Map<String, Size> nextSizes) {
    final activeIds = nextTargets.keys.toSet();
    _targetOffsets
      ..clear()
      ..addAll(nextTargets);
    _displayOffsets.removeWhere((id, _) => !activeIds.contains(id));
    _rects.clear();

    var needsTick = false;
    for (final n in kids) {
      final d = n.parentData! as FlowNodeData;
      final target = nextTargets[d.id];
      final s = nextSizes[d.id];
      if (target == null || s == null) continue;
      final Offset display;
      if (!_animate || !_hasLaidOutOnce) {
        display = target;
      } else if (_displayOffsets.containsKey(d.id)) {
        final prev = _displayOffsets[d.id]!;
        if ((target - prev).distance >= 0.35) {
          display = prev;
          needsTick = true;
        } else {
          display = target;
        }
      } else {
        // 新卡片入场：从略上方轻柔滑落到位，无突兀跳现。
        display = Offset(target.dx, math.max(0.0, target.dy - 14.0));
        if ((target - display).distance >= 0.35) needsTick = true;
      }
      _displayOffsets[d.id] = display;
      d.offset = display;
      _rects[d.id] = display & s;
    }
    _hasLaidOutOnce = true;
    if (needsTick) {
      onAnimationNeeded?.call();
    }
  }

  @override
  void performLayout() => size = _compute(constraints, dry: false);

  @override
  Size computeDryLayout(BoxConstraints constraints) => _compute(constraints, dry: true);

  @override
  double computeMinIntrinsicWidth(double height) => _minNodeWidth;

  @override
  double computeMaxIntrinsicWidth(double height) => _wideWidth;

  @override
  double computeMinIntrinsicHeight(double width) => _compute(BoxConstraints(maxWidth: width), dry: true).height;

  @override
  double computeMaxIntrinsicHeight(double width) => computeMinIntrinsicHeight(width);

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) {
    final canvas = context.canvas;
    final labels = <(Offset, FlowEdge)>[];
    final routedPaths = <List<Offset>>[];
    for (final e in _edges) {
      if (!_rects.containsKey(e.from) || !_rects.containsKey(e.to)) continue;
      final routed = FlowEdgeRouter.route(
        fromId: e.from,
        toId: e.to,
        rects: _rects,
        canvasWidth: size.width,
        hGap: _hGap,
        vGap: _vGap,
        existingPaths: routedPaths,
      );
      routedPaths.add(routed.points);
      _paintRoutedEdge(canvas, offset, routed.points, e);
      if (e.label != null && e.label!.isNotEmpty) {
        labels.add((offset + routed.labelPoint, e));
      }
    }
    defaultPaint(context, offset);
    // 子节点可能推入了新图层（裁剪、透明度、着色器），重新取当前画布画最上层标签，并对相邻标签做防重叠错位。
    final top = context.canvas;
    final placedLabels = <Rect>[];
    for (final (mid, e) in labels) {
      _paintLabel(top, mid, e, placedLabels);
    }
  }

  /// 用圆角正交折线（quadraticBezierTo 拐角）绘制避障连线与方向箭头。
  void _paintRoutedEdge(Canvas canvas, Offset origin, List<Offset> pts, FlowEdge e) {
    if (pts.length < 2) return;
    final color = (e.color ?? _edgeColor).withValues(alpha: e.live ? 0.88 : 0.58);
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = e.live ? 2.0 : 1.45
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    const arrow = 7.0;
    final last = pts.last;
    final prev = pts[pts.length - 2];
    final lastVec = last - prev;
    final dir = lastVec.distance < 0.01 ? const Offset(0, 1) : lastVec / lastVec.distance;
    final tail = last - dir * arrow;

    final drawPts = [
      for (var i = 0; i < pts.length - 1; i++) origin + pts[i],
      origin + tail,
    ];
    final path = _roundedPolylinePath(drawPts, radius: 11.0);
    if (e.dashed) {
      for (final m in path.computeMetrics()) {
        var d = 0.0;
        while (d < m.length) {
          canvas.drawPath(m.extractPath(d, math.min(d + 5, m.length)), paint);
          d += 9;
        }
      }
    } else {
      canvas.drawPath(path, paint);
    }

    final tip = origin + last;
    final tailAbs = origin + tail;
    final normal = Offset(-dir.dy, dir.dx);
    final head = Path()
      ..moveTo(tip.dx, tip.dy)
      ..lineTo(tailAbs.dx + normal.dx * arrow * 0.55, tailAbs.dy + normal.dy * arrow * 0.55)
      ..lineTo(tailAbs.dx - normal.dx * arrow * 0.55, tailAbs.dy - normal.dy * arrow * 0.55)
      ..close();
    canvas.drawPath(head, Paint()..color = color);
  }

  static Path _roundedPolylinePath(List<Offset> pts, {double radius = 11.0}) {
    final path = Path();
    if (pts.isEmpty) return path;
    path.moveTo(pts.first.dx, pts.first.dy);
    if (pts.length == 2) {
      path.lineTo(pts.last.dx, pts.last.dy);
      return path;
    }
    for (var i = 1; i < pts.length - 1; i++) {
      final prev = pts[i - 1];
      final cur = pts[i];
      final next = pts[i + 1];
      final v1 = cur - prev;
      final v2 = next - cur;
      final d1 = v1.distance;
      final d2 = v2.distance;
      if (d1 < 0.5 || d2 < 0.5) {
        path.lineTo(cur.dx, cur.dy);
        continue;
      }
      final r = math.min(radius, math.min(d1, d2) * 0.45);
      final pBefore = cur - (v1 / d1) * r;
      final pAfter = cur + (v2 / d2) * r;
      path.lineTo(pBefore.dx, pBefore.dy);
      path.quadraticBezierTo(cur.dx, cur.dy, pAfter.dx, pAfter.dy);
    }
    path.lineTo(pts.last.dx, pts.last.dy);
    return path;
  }

  void _paintLabel(Canvas canvas, Offset at, FlowEdge e, List<Rect> placed) {
    final tp = TextPainter(
      text: TextSpan(text: e.label, style: _labelStyle.copyWith(color: e.live ? (e.color ?? _labelStyle.color) : null)),
      textDirection: _textDirection,
      maxLines: 1,
      ellipsis: '…',
    )..layout(maxWidth: 220);
    final w = tp.width + 14;
    final h = tp.height + 6;
    var center = at;
    var rect = Rect.fromCenter(center: center, width: w, height: h);
    if (placed.any((r) => r.inflate(4).overlaps(rect))) {
      for (final dy in [h + 6, -(h + 6), (h + 6) * 2, -(h + 6) * 2]) {
        final cand = Rect.fromCenter(center: at + Offset(0, dy), width: w, height: h);
        if (!placed.any((r) => r.inflate(4).overlaps(cand))) {
          center = at + Offset(0, dy);
          rect = cand;
          break;
        }
      }
    }
    placed.add(rect);
    final rr = RRect.fromRectAndRadius(rect, Radius.circular(rect.height / 2));
    canvas.drawRRect(rr, Paint()..color = _labelBackground);
    canvas.drawRRect(
      rr,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = (e.color ?? _edgeColor).withValues(alpha: 0.35),
    );
    tp.paint(canvas, Offset(rect.left + 7, rect.top + 3));
  }

  @override
  void debugFillProperties(DiagnosticPropertiesBuilder properties) {
    super.debugFillProperties(properties);
    properties.add(IntProperty('edges', _edges.length));
  }
}

/// 让 `dart:ui` 的导入保持使用（Path.computeMetrics 来自 dart:ui）。
typedef FlowPathMetric = ui.PathMetric;
