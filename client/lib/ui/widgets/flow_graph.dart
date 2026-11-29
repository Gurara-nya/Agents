import 'dart:collection';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals, visibleForTesting;
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';

/// 流程图布局：节点按拓扑层级自上而下分层（或稳定网格）排布，位置变化平滑过渡，
/// 连线采用多端口自动分槽的柔和 S 形三次贝塞尔曲线（带尾端端口圆点与垂直贴边箭头）。
///
/// 分层模式（默认）：
/// * 同一层永远排成一行、不换行；层内按父节点位置重排以消除交叉，子节点尽量落在父节点正下方；
/// * 所有卡片统一宽度，放不下时整体收窄（不低于 `minNodeWidth`），仍放不下才在画布内横向滚动；
/// * 跨层长边在中间层预留竖向通道，相邻层连线只在层间空隙里拐弯，绝不穿过或贴着卡片走。
///
/// 供「回合流程」与「指挥台任务编排图」共用，两者视觉完全一致。

@immutable
class FlowEdge {
  const FlowEdge(this.from, this.to, {this.label, this.color, this.live = false, this.dashed = false});
  final String from;
  final String to;
  final String? label;
  final Color? color;

  /// 进行中的连线：加粗、用 [color] 并高亮端口圆点。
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

/// 节点形状：普通卡片（等宽）、宽节点（本轮的发言，按 `span` 列宽展开）、按内容宽度的小胶囊。
enum FlowNodeShape { card, wide, pill }

class FlowNodeData extends ContainerBoxParentData<RenderBox> {
  String id = '';
  int level = 0;
  FlowNodeShape shape = FlowNodeShape.card;

  /// 紧凑排列时占几列；分层模式下仅对宽节点生效（宽节点最多展开到 `span` 列卡片的宽度）。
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

/// 带连续平滑位移过渡与 S 形贝塞尔避障连线的流程图容器。
class FlowGraph extends StatefulWidget {
  const FlowGraph({
    super.key,
    required this.edges,
    required this.children,
    required this.edgeColor,
    required this.labelStyle,
    required this.labelBackground,
    this.nodeWidth = 280,
    this.minNodeWidth = 224,
    this.wideWidth = 620,
    this.hGap = 20,
    this.vGap = 44,
    this.lineGap = 14,
    this.packed = false,
    this.fixedColumns,
    this.animate = true,
    this.scrollOverflow = true,
  });

  final List<FlowEdge> edges;
  final List<Widget> children;

  /// true：节点按顺序在稳定网格中排列；false：按 level 拓扑分层（默认，指挥台与回合流程统一风格）。
  final bool packed;

  /// 分层模式下，最宽一层即使收窄到 `minNodeWidth` 仍放不下时，画布内横向滚动（而不是把一层拆成多行）。
  final bool scrollOverflow;

  /// 可选固定列数上限（仅 packed=true 时生效）。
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
  final _hScroll = ScrollController();
  RenderFlowGraph? _render;
  Duration _lastElapsed = Duration.zero;
  bool _centeredOnce = false;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
  }

  @override
  void dispose() {
    _ticker.dispose();
    _hScroll.dispose();
    _render?.onAnimationNeeded = null;
    _render = null;
    super.dispose();
  }

  /// 画布第一次宽于视口时，把横向滚动位置居中到发起节点附近（之后不再干预用户的滚动）。
  void _centerOnFirstOverflow() {
    if (_centeredOnce) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _centeredOnce || !_hScroll.hasClients) return;
      final p = _hScroll.position;
      if (!p.hasContentDimensions || p.maxScrollExtent <= 0) return;
      _centeredOnce = true;
      _hScroll.jumpTo(p.maxScrollExtent / 2);
    });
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
    Widget graph(double? viewportWidth) => _FlowGraphRender(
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
          viewportWidth: viewportWidth,
          onAttach: _attachRender,
          children: widget.children,
        );
    if (widget.packed || !widget.scrollOverflow) return graph(null);

    // 分层模式：画布按视口宽度排版；只有最宽一层放不下时才变宽，由外层横向滚动承载。
    return LayoutBuilder(
      builder: (context, constraints) {
        final viewport = constraints.maxWidth.isFinite ? constraints.maxWidth : widget.wideWidth;
        _centerOnFirstOverflow();
        return Scrollbar(
          controller: _hScroll,
          thumbVisibility: true,
          child: SingleChildScrollView(
            controller: _hScroll,
            scrollDirection: Axis.horizontal,
            child: ConstrainedBox(
              constraints: BoxConstraints(minWidth: viewport),
              child: graph(viewport),
            ),
          ),
        );
      },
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
    required this.viewportWidth,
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
  final double? viewportWidth;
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
      viewportWidth: viewportWidth,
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
      ..viewportWidth = viewportWidth
      ..textDirection = Directionality.of(context);
  }
}

// ---------------------------------------------------------------------------
// S 形贝塞尔曲线与多端口分槽避障路由引擎
// ---------------------------------------------------------------------------

enum _PortSide { top, bottom, left, right }

/// 一段三次贝塞尔曲线。
@immutable
class CubicSegment {
  const CubicSegment(this.p0, this.c1, this.c2, this.p3);
  final Offset p0;
  final Offset c1;
  final Offset c2;
  final Offset p3;

  Offset eval(double t) {
    final u = 1.0 - t;
    final uu = u * u;
    final tt = t * t;
    return Offset(
      uu * u * p0.dx + 3 * uu * t * c1.dx + 3 * u * tt * c2.dx + tt * t * p3.dx,
      uu * u * p0.dy + 3 * uu * t * c1.dy + 3 * u * tt * c2.dy + tt * t * p3.dy,
    );
  }
}

/// 节点边缘端口锚点与法线方向。
@immutable
class FlowPortSpec {
  const FlowPortSpec({
    required this.startAnchor,
    required this.startNormal,
    required this.endAnchor,
    required this.endNormal,
  });

  final Offset startAnchor;

  /// 从起点卡片边缘向外伸出的单位法线向量。
  final Offset startNormal;
  final Offset endAnchor;

  /// 进入终点卡片边缘的单位方向向量（箭头朝向）。
  final Offset endNormal;
}

/// 自动避障 S 形贝塞尔连线求解结果（供渲染与单元测试复用）。
@immutable
class RoutedFlowEdge {
  const RoutedFlowEdge({
    required this.points,
    required this.segments,
    required this.startAnchor,
    required this.startNormal,
    required this.endAnchor,
    required this.endNormal,
    required this.labelPoint,
    required this.usedDetour,
  });

  /// 沿曲线密集采样的点列（起止为精确端口锚点，供避障检测、标签定位与单测断言）。
  final List<Offset> points;

  /// 平滑三次贝塞尔曲线段（从 [startAnchor] 到箭头底部，起止切线严格垂直于卡片边缘）。
  final List<CubicSegment> segments;
  final Offset startAnchor;
  final Offset startNormal;
  final Offset endAnchor;
  final Offset endNormal;
  final Offset labelPoint;
  final bool usedDetour;
}

class _PortSlotRequest {
  _PortSlotRequest({
    required this.edgeIndex,
    required this.nodeId,
    required this.side,
    required this.sortCoord,
    required this.isOutgoing,
  });

  final int edgeIndex;
  final String nodeId;
  final _PortSide side;
  final double sortCoord;
  final bool isOutgoing;
}

/// 纯几何 S 形贝塞尔连线与多端口分槽路由器：
/// - 同节点多条出/入边按对端水平坐标自动排序并均匀分槽，彻底杜绝箭头头尾重叠与无谓交叉；
/// - 起止切线严格垂直于卡片边缘，箭头尖端贴合边框，绝不歪斜或断头；
/// - 跨层或同层有遮挡时自动选取最近无障碍走廊以平滑弧线绕过中间卡片。
class FlowEdgeRouter {
  const FlowEdgeRouter._();

  static const double arrowLength = 7.5;
  static const double arrowHalfWidth = 4.2;
  static const double _arrowStrokeInset = 1.6;
  static const double _obstacleMargin = 8.0;
  static const double _outerMargin = 16.0;
  static const double _bendPenalty = 24.0;
  static const double _overlapPenalty = 16.0;

  static Offset _normalOut(_PortSide side) => switch (side) {
        _PortSide.top => const Offset(0, -1),
        _PortSide.bottom => const Offset(0, 1),
        _PortSide.left => const Offset(-1, 0),
        _PortSide.right => const Offset(1, 0),
      };

  static Offset _normalIn(_PortSide side) => switch (side) {
        _PortSide.top => const Offset(0, 1),
        _PortSide.bottom => const Offset(0, -1),
        _PortSide.left => const Offset(1, 0),
        _PortSide.right => const Offset(-1, 0),
      };

  static (_PortSide, _PortSide) _chooseSides(Rect a, Rect b, double hGap) {
    if (b.top >= a.bottom + 2) return (_PortSide.bottom, _PortSide.top);
    if (a.top >= b.bottom + 2) return (_PortSide.top, _PortSide.bottom);
    // 同一行：若水平紧邻则走侧边，跨卡则走顶边弧线（分槽保证不与上方入箭头重合）。
    final rightAdj = b.left >= a.right - 0.5 && b.left - a.right <= hGap + 24;
    if (rightAdj) return (_PortSide.right, _PortSide.left);
    final leftAdj = a.left >= b.right - 0.5 && a.left - b.right <= hGap + 24;
    if (leftAdj) return (_PortSide.left, _PortSide.right);
    return (_PortSide.top, _PortSide.top);
  }

  /// 为整张图的所有边批量分配不重叠的起止端口坐标（按对端位置排序，避免无谓交叉）。
  static List<FlowPortSpec?> allocatePorts({
    required List<FlowEdge> edges,
    required Map<String, Rect> rects,
    required double hGap,
  }) {
    final sides = List<(_PortSide, _PortSide)?>.filled(edges.length, null);
    final buckets = <(String, _PortSide), List<_PortSlotRequest>>{};

    for (var i = 0; i < edges.length; i++) {
      final e = edges[i];
      final a = rects[e.from];
      final b = rects[e.to];
      if (a == null || b == null) continue;
      final pair = _chooseSides(a, b, hGap);
      sides[i] = pair;
      final (fromSide, toSide) = pair;
      final fromHoriz = fromSide == _PortSide.top || fromSide == _PortSide.bottom;
      final toHoriz = toSide == _PortSide.top || toSide == _PortSide.bottom;
      (buckets[(e.from, fromSide)] ??= []).add(_PortSlotRequest(
        edgeIndex: i,
        nodeId: e.from,
        side: fromSide,
        sortCoord: fromHoriz ? b.center.dx : b.center.dy,
        isOutgoing: true,
      ));
      (buckets[(e.to, toSide)] ??= []).add(_PortSlotRequest(
        edgeIndex: i,
        nodeId: e.to,
        side: toSide,
        sortCoord: toHoriz ? a.center.dx : a.center.dy,
        isOutgoing: false,
      ));
    }

    final startAnchors = List<Offset?>.filled(edges.length, null);
    final endAnchors = List<Offset?>.filled(edges.length, null);

    for (final entry in buckets.entries) {
      final (nodeId, side) = entry.key;
      final rect = rects[nodeId]!;
      final reqs = entry.value;
      // 按对端坐标从左到右（或从上到下）排序；若坐标相同，入边与出边错开排布。
      reqs.sort((p, q) {
        final cmp = p.sortCoord.compareTo(q.sortCoord);
        if (cmp != 0) return cmp;
        if (p.isOutgoing != q.isOutgoing) return p.isOutgoing ? 1 : -1;
        return p.edgeIndex.compareTo(q.edgeIndex);
      });

      final count = reqs.length;
      final isHoriz = side == _PortSide.top || side == _PortSide.bottom;
      final spanLen = isHoriz ? rect.width : rect.height;
      final maxSpread = isHoriz
          ? math.max(0.0, math.min(spanLen * 0.56, spanLen - 36.0))
          : math.max(0.0, math.min(spanLen * 0.48, spanLen - 24.0));
      final desiredSpread = (count - 1) * (isHoriz ? 30.0 : 20.0);
      final spread = math.min(maxSpread, desiredSpread);

      for (var k = 0; k < count; k++) {
        final t = count == 1 ? 0.5 : k / (count - 1);
        final delta = (t - 0.5) * spread;
        final Offset pt;
        switch (side) {
          case _PortSide.top:
            pt = Offset(rect.center.dx + delta, rect.top);
          case _PortSide.bottom:
            pt = Offset(rect.center.dx + delta, rect.bottom);
          case _PortSide.left:
            pt = Offset(rect.left, rect.center.dy + delta);
          case _PortSide.right:
            pt = Offset(rect.right, rect.center.dy + delta);
        }
        final req = reqs[k];
        if (req.isOutgoing) {
          startAnchors[req.edgeIndex] = pt;
        } else {
          endAnchors[req.edgeIndex] = pt;
        }
      }
    }

    return [
      for (var i = 0; i < edges.length; i++)
        if (sides[i] != null && startAnchors[i] != null && endAnchors[i] != null)
          FlowPortSpec(
            startAnchor: startAnchors[i]!,
            startNormal: _normalOut(sides[i]!.$1),
            endAnchor: endAnchors[i]!,
            endNormal: _normalIn(sides[i]!.$2),
          )
        else
          null,
    ];
  }

  /// 计算从 [fromId] 到 [toId] 的平滑 S 形贝塞尔避障连线。
  static RoutedFlowEdge route({
    required String fromId,
    required String toId,
    required Map<String, Rect> rects,
    required double canvasWidth,
    required double hGap,
    required double vGap,
    FlowPortSpec? port,
    int detourIndex = 0,
    List<List<Offset>> existingPaths = const [],
  }) {
    final a = rects[fromId]!;
    final b = rects[toId]!;
    final resolvedPort = port ?? _defaultPort(a, b, hGap);

    final startAnchor = resolvedPort.startAnchor;
    final startNormal = resolvedPort.startNormal;
    final endAnchor = resolvedPort.endAnchor;
    final endNormal = resolvedPort.endNormal;
    final strokeEnd = endAnchor - endNormal * (arrowLength - _arrowStrokeInset);

    final obstacles = <Rect>[
      for (final entry in rects.entries)
        if (entry.key != fromId && entry.key != toId) entry.value.inflate(_obstacleMargin),
    ];
    final strictObstacles = <Rect>[
      for (final entry in rects.entries)
        if (entry.key != fromId && entry.key != toId) entry.value,
    ];
    final innerSelf = <Rect>[
      if (a.width > 8 && a.height > 8) a.deflate(2.0),
      if (b.width > 8 && b.height > 8) b.deflate(2.0),
    ];

    // 1. 直接 S 形三次贝塞尔（严格垂直/水平进出端口，适用于相邻层与无遮挡连接）。
    final sameAxisOpposite = (startNormal.dx * endNormal.dx + startNormal.dy * endNormal.dy) > 0.5;
    if (sameAxisOpposite) {
      final directSeg = _makeDirectSCurve(startAnchor, startNormal, strokeEnd, endNormal);
      final directPts = _sampleSegments([directSeg], endAnchor: endAnchor, stepsPerSeg: 18);
      if (!_polylineHitsAny(directPts, obstacles) && !_polylineHitsAny(directPts, innerSelf)) {
        final labelPt = _pickLabelPoint(directPts, rects, preferMid: true);
        return RoutedFlowEdge(
          points: directPts,
          segments: [directSeg],
          startAnchor: startAnchor,
          startNormal: startNormal,
          endAnchor: endAnchor,
          endNormal: endNormal,
          labelPoint: labelPt,
          usedDetour: false,
        );
      }
    }

    // 2. 同行跨卡顶部拱桥（如 A -> C 跨越 B）：平滑圆拱绕过中间卡片顶部。
    if (startNormal.dy < -0.5 && endNormal.dy > 0.5) {
      final minX = math.min(startAnchor.dx, endAnchor.dx) - 4;
      final maxX = math.max(startAnchor.dx, endAnchor.dx) + 4;
      var topClear = math.min(a.top, b.top);
      for (final obs in strictObstacles) {
        if (obs.right > minX && obs.left < maxX) {
          topClear = math.min(topClear, obs.top);
        }
      }
      final archY = topClear - (18.0 + (detourIndex % 3) * 10.0);
      final archSegs = _makeTopArchSpline(startAnchor, strokeEnd, archY);
      final archPts = _sampleSegments(archSegs, endAnchor: endAnchor, stepsPerSeg: 14);
      if (!_polylineHitsAny(archPts, strictObstacles)) {
        final labelPt = _pickLabelPoint(archPts, rects, preferMid: true);
        return RoutedFlowEdge(
          points: archPts,
          segments: archSegs,
          startAnchor: startAnchor,
          startNormal: startNormal,
          endAnchor: endAnchor,
          endNormal: endNormal,
          labelPoint: labelPt,
          usedDetour: true,
        );
      }
    }

    // 3. 跨层垂直走廊平滑绕行（筛选所有无阻挡垂直通道：卡片列间中线与画布左右外侧走廊）。
    final allRects = rects.values.toList();
    final minAllX = allRects.fold(double.infinity, (v, r) => math.min(v, r.left));
    final maxAllX = allRects.fold(double.negativeInfinity, (v, r) => math.max(v, r.right));
    final laneShift = (detourIndex % 3) * 8.0;

    final corridorXs = <double>[
      math.max(8.0, minAllX - _outerMargin - laneShift),
      math.min(math.max(canvasWidth - 8.0, maxAllX + _outerMargin), maxAllX + _outerMargin + laneShift),
    ];
    final sortedByLeft = [...allRects]..sort((r1, r2) => r1.left.compareTo(r2.left));
    for (var i = 0; i < sortedByLeft.length; i++) {
      for (var j = i + 1; j < sortedByLeft.length; j++) {
        final gap = sortedByLeft[j].left - sortedByLeft[i].right;
        if (gap >= 16.0) {
          corridorXs.add((sortedByLeft[i].right + sortedByLeft[j].left) * 0.5);
          break;
        }
      }
    }

    if (startNormal.dy.abs() > 0.5 && endNormal.dy.abs() > 0.5) {
      final exitGap = math.min(18.0, math.max(11.0, vGap * 0.36));
      final exitY = startAnchor.dy + startNormal.dy * exitGap;
      final entryY = strokeEnd.dy - endNormal.dy * exitGap;

      List<CubicSegment>? bestSegs;
      List<Offset>? bestPts;
      var bestCost = double.infinity;

      for (final gx in _dedupeSorted(corridorXs, tol: 4.0)) {
        final segs = _makeCorridorSpline(
          startAnchor: startAnchor,
          startNormal: startNormal,
          strokeEnd: strokeEnd,
          endNormal: endNormal,
          exitY: exitY,
          entryY: entryY,
          gutterX: gx,
        );
        final pts = _sampleSegments(segs, endAnchor: endAnchor, stepsPerSeg: 12);
        if (_polylineHitsAny(pts, strictObstacles)) continue;
        final inflatedHit = _polylineHitsAny(pts, obstacles);
        final cost = (startAnchor.dx - gx).abs() +
            (strokeEnd.dx - gx).abs() +
            (exitY - entryY).abs() +
            (inflatedHit ? 80.0 : 0.0) +
            _pathOverlapPenalty(pts, existingPaths);
        if (cost < bestCost) {
          bestCost = cost;
          bestSegs = segs;
          bestPts = pts;
        }
      }

      if (bestSegs != null && bestPts != null) {
        final labelPt = _pickLabelPoint(bestPts, rects, preferMid: false);
        return RoutedFlowEdge(
          points: bestPts,
          segments: bestSegs,
          startAnchor: startAnchor,
          startNormal: startNormal,
          endAnchor: endAnchor,
          endNormal: endNormal,
          labelPoint: labelPt,
          usedDetour: true,
        );
      }
    }

    // 4. 兜底：A* 正交无障碍走廊求解后再转为平滑圆角贝塞尔曲线（确保极端网格下依然零穿卡）。
    final astarPts = _routeAstarFallback(
      startAnchor: startAnchor,
      startNormal: startNormal,
      strokeEnd: strokeEnd,
      endNormal: endNormal,
      rects: rects,
      obstacles: [...obstacles, ...innerSelf],
      canvasWidth: canvasWidth,
      vGap: vGap,
      existingPaths: existingPaths,
    );
    final smoothSegs = _polylineToSmoothCubics(astarPts, cornerRadius: 14.0);
    final sampled = _sampleSegments(smoothSegs, endAnchor: endAnchor, stepsPerSeg: 10);
    final labelPt = _pickLabelPoint(sampled, rects, preferMid: false);
    return RoutedFlowEdge(
      points: sampled,
      segments: smoothSegs,
      startAnchor: startAnchor,
      startNormal: startNormal,
      endAnchor: endAnchor,
      endNormal: endNormal,
      labelPoint: labelPt,
      usedDetour: true,
    );
  }

  static FlowPortSpec _defaultPort(Rect a, Rect b, double hGap) {
    final (fromSide, toSide) = _chooseSides(a, b, hGap);
    Offset centerOf(Rect r, _PortSide s) => switch (s) {
          _PortSide.top => Offset(r.center.dx, r.top),
          _PortSide.bottom => Offset(r.center.dx, r.bottom),
          _PortSide.left => Offset(r.left, r.center.dy),
          _PortSide.right => Offset(r.right, r.center.dy),
        };
    return FlowPortSpec(
      startAnchor: centerOf(a, fromSide),
      startNormal: _normalOut(fromSide),
      endAnchor: centerOf(b, toSide),
      endNormal: _normalIn(toSide),
    );
  }

  static CubicSegment _makeDirectSCurve(
    Offset p0,
    Offset startNormal,
    Offset p3,
    Offset endNormal,
  ) {
    final isVert = startNormal.dy.abs() > 0.5;
    final primary = isVert ? (p3.dy - p0.dy).abs() : (p3.dx - p0.dx).abs();
    final cross = isVert ? (p3.dx - p0.dx).abs() : (p3.dy - p0.dy).abs();
    final handle = primary < 42.0
        ? math.max(12.0, primary * 0.52)
        : math.min(92.0, primary * 0.52 + math.min(cross * 0.08, 20.0));
    final c1 = p0 + startNormal * handle;
    final c2 = p3 - endNormal * handle;
    return CubicSegment(p0, c1, c2, p3);
  }

  static List<CubicSegment> _makeTopArchSpline(Offset p0, Offset p3, double archY) {
    final dirX = p3.dx >= p0.dx ? 1.0 : -1.0;
    final spanX = (p3.dx - p0.dx).abs();
    final lift = math.max(14.0, (math.min(p0.dy, p3.dy) - archY).abs());
    final r = math.min(18.0, math.min(lift * 0.85, spanX * 0.28));
    final h = r * 0.62;
    final topA = Offset(p0.dx + dirX * r, archY);
    final topB = Offset(p3.dx - dirX * r, archY);
    return [
      CubicSegment(p0, Offset(p0.dx, archY + (p0.dy - archY) * 0.35), Offset(p0.dx, archY), topA),
      if ((topB.dx - topA.dx).abs() > 1.0)
        CubicSegment(topA, Offset(topA.dx + dirX * h, archY), Offset(topB.dx - dirX * h, archY), topB),
      CubicSegment(topB, Offset(p3.dx, archY), Offset(p3.dx, archY + (p3.dy - archY) * 0.35), p3),
    ];
  }

  static List<CubicSegment> _makeCorridorSpline({
    required Offset startAnchor,
    required Offset startNormal,
    required Offset strokeEnd,
    required Offset endNormal,
    required double exitY,
    required double entryY,
    required double gutterX,
  }) {
    final poly = _simplify([
      startAnchor,
      Offset(startAnchor.dx, exitY),
      Offset(gutterX, exitY),
      Offset(gutterX, entryY),
      Offset(strokeEnd.dx, entryY),
      strokeEnd,
    ]);
    return _polylineToSmoothCubics(poly, cornerRadius: 15.0);
  }

  static List<CubicSegment> _polylineToSmoothCubics(List<Offset> pts, {double cornerRadius = 14.0}) {
    final clean = _simplify(pts);
    if (clean.length < 2) return const [];
    if (clean.length == 2) {
      final a = clean.first;
      final b = clean.last;
      return [CubicSegment(a, Offset.lerp(a, b, 0.33)!, Offset.lerp(a, b, 0.67)!, b)];
    }

    final segs = <CubicSegment>[];
    var cursor = clean.first;
    for (var i = 1; i + 1 < clean.length; i++) {
      final prev = clean[i - 1];
      final corner = clean[i];
      final next = clean[i + 1];
      final v1 = corner - prev;
      final v2 = next - corner;
      final d1 = v1.distance;
      final d2 = v2.distance;
      if (d1 < 0.5 || d2 < 0.5) continue;
      final r = math.min(cornerRadius, math.min(d1, d2) * 0.45);
      final before = corner - (v1 / d1) * r;
      final after = corner + (v2 / d2) * r;
      if ((before - cursor).distance > 0.5) {
        segs.add(CubicSegment(cursor, Offset.lerp(cursor, before, 0.33)!, Offset.lerp(cursor, before, 0.67)!, before));
      }
      // 二次转三次贝塞尔精确等价控制点：c1 = before + 2/3*(corner-before), c2 = after + 2/3*(corner-after)
      final c1 = Offset.lerp(before, corner, 0.6667)!;
      final c2 = Offset.lerp(after, corner, 0.6667)!;
      segs.add(CubicSegment(before, c1, c2, after));
      cursor = after;
    }
    final last = clean.last;
    if ((last - cursor).distance > 0.5) {
      segs.add(CubicSegment(cursor, Offset.lerp(cursor, last, 0.33)!, Offset.lerp(cursor, last, 0.67)!, last));
    }
    return segs;
  }

  static List<Offset> _sampleSegments(
    List<CubicSegment> segs, {
    required Offset endAnchor,
    int stepsPerSeg = 14,
  }) {
    if (segs.isEmpty) return [endAnchor];
    final out = <Offset>[segs.first.p0];
    for (final s in segs) {
      for (var i = 1; i <= stepsPerSeg; i++) {
        out.add(s.eval(i / stepsPerSeg));
      }
    }
    if ((out.last - endAnchor).distance > 0.25) {
      out.add(endAnchor);
    }
    return out;
  }

  static List<Offset> _routeAstarFallback({
    required Offset startAnchor,
    required Offset startNormal,
    required Offset strokeEnd,
    required Offset endNormal,
    required Map<String, Rect> rects,
    required List<Rect> obstacles,
    required double canvasWidth,
    required double vGap,
    required List<List<Offset>> existingPaths,
  }) {
    final stubLen = math.min(16.0, math.max(10.0, vGap * 0.35));
    final aStub = startAnchor + startNormal * stubLen;
    final bStub = strokeEnd - endNormal * stubLen;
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
    for (final o in obstacles) {
      rawXs.addAll([o.left - 2.0, o.right + 2.0]);
      rawYs.addAll([o.top - 2.0, o.bottom + 2.0]);
    }
    final xs = _dedupeSorted(rawXs, tol: 1.0);
    final ys = _dedupeSorted(rawYs, tol: 1.0);
    final startXi = _nearestIndex(xs, aStub.dx);
    final startYi = _nearestIndex(ys, aStub.dy);
    final endXi = _nearestIndex(xs, bStub.dx);
    final endYi = _nearestIndex(ys, bStub.dy);
    final grid = _astarGrid(
      xs: xs,
      ys: ys,
      startXi: startXi,
      startYi: startYi,
      endXi: endXi,
      endYi: endYi,
      obstacles: obstacles,
      existingPaths: existingPaths,
    );
    if (grid != null && grid.isNotEmpty) {
      return _simplify([startAnchor, aStub, ...grid, bStub, strokeEnd]);
    }
    final leftGutter = math.max(6.0, minX - _outerMargin);
    final rightGutter = maxX + _outerMargin;
    final useLeft = (aStub.dx - leftGutter).abs() + (bStub.dx - leftGutter).abs() <=
        (aStub.dx - rightGutter).abs() + (bStub.dx - rightGutter).abs();
    final gutterX = useLeft ? leftGutter : rightGutter;
    return _simplify([
      startAnchor,
      aStub,
      Offset(gutterX, aStub.dy),
      Offset(gutterX, bStub.dy),
      bStub,
      strokeEnd,
    ]);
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

  /// 检查任意线段（含斜线段与贝塞尔采样段）是否穿过障碍矩形内部（Liang-Barsky 精确裁切）。
  static bool segmentIntersectsRect(Offset p1, Offset p2, Rect r) {
    const eps = 0.05;
    final left = r.left + eps;
    final right = r.right - eps;
    final top = r.top + eps;
    final bottom = r.bottom - eps;
    if (left >= right || top >= bottom) return false;

    final dx = p2.dx - p1.dx;
    final dy = p2.dy - p1.dy;
    var t0 = 0.0;
    var t1 = 1.0;

    bool clip(double p, double q) {
      if (p.abs() < 1e-9) return q >= 0;
      final t = q / p;
      if (p < 0) {
        if (t > t1) return false;
        if (t > t0) t0 = t;
      } else {
        if (t < t0) return false;
        if (t < t1) t1 = t;
      }
      return true;
    }

    if (!clip(-dx, p1.dx - left)) return false;
    if (!clip(dx, right - p1.dx)) return false;
    if (!clip(-dy, p1.dy - top)) return false;
    if (!clip(dy, bottom - p1.dy)) return false;
    return t0 <= t1;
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
      if (p.dx > r.left + 0.05 && p.dx < r.right - 0.05 && p.dy > r.top + 0.05 && p.dy < r.bottom - 0.05) {
        return true;
      }
    }
    return false;
  }

  static double _pathOverlapPenalty(List<Offset> pts, List<List<Offset>> existing) {
    if (existing.isEmpty) return 0;
    var penalty = 0.0;
    for (var i = 2; i < pts.length - 2; i += 3) {
      final p = pts[i];
      for (final other in existing) {
        for (var j = 2; j < other.length - 2; j += 3) {
          if ((p - other[j]).distance < 6.0) {
            penalty += _overlapPenalty;
            break;
          }
        }
      }
    }
    return penalty;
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
    Map<String, Rect> rects, {
    required bool preferMid,
  }) {
    if (pts.isEmpty) return Offset.zero;
    if (pts.length == 1) return pts.first;
    final allCards = [for (final r in rects.values) r.inflate(4)];

    // 计算总弧长并取中点优先，若中点被卡片压住则沿弧线向外找第一个无遮挡点。
    final cum = List<double>.filled(pts.length, 0);
    for (var i = 1; i < pts.length; i++) {
      cum[i] = cum[i - 1] + (pts[i] - pts[i - 1]).distance;
    }
    final totalLen = cum.last;
    Offset pointAt(double frac) {
      final target = totalLen * frac.clamp(0.0, 1.0);
      for (var i = 1; i < pts.length; i++) {
        if (cum[i] >= target) {
          final seg = cum[i] - cum[i - 1];
          final t = seg < 1e-4 ? 0.0 : (target - cum[i - 1]) / seg;
          return Offset.lerp(pts[i - 1], pts[i], t)!;
        }
      }
      return pts.last;
    }

    final candidates = preferMid
        ? const [0.5, 0.42, 0.58, 0.34, 0.66, 0.25, 0.75]
        : const [0.5, 0.38, 0.62, 0.28, 0.72, 0.18, 0.82];
    for (final f in candidates) {
      final p = pointAt(f);
      final probe = Rect.fromCenter(center: p, width: 64, height: 20);
      if (!allCards.any((r) => r.overlaps(probe))) return p;
    }
    return pointAt(0.5);
  }
}

class _AStarNode {
  const _AStarNode({required this.state, required this.f});
  final int state;
  final double f;
}

/// 分层布局中的一个位置：真实节点，或跨层长边穿过中间层时预留的竖向通道（虚拟节点）。
class _LNode {
  _LNode({
    required this.id,
    required this.level,
    this.box,
    this.shape = FlowNodeShape.card,
    this.span = 1,
    this.dummy = false,
  });

  final String id;
  final int level;
  final RenderBox? box;
  final FlowNodeShape shape;
  final int span;
  final bool dummy;

  /// 横向中心坐标（求解过程中的局部坐标）。
  double x = 0;
  double width = 0;

  /// 在本层中的归一化次序（0..1），用于重心排序。
  double rank = 0;
  final List<_LNode> up = [];
  final List<_LNode> down = [];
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
    double? viewportWidth,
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
        _textDirection = textDirection,
        _viewportWidth = viewportWidth;

  /// 分层模式下画布左右的呼吸边距（只需容纳端口圆点与进行中连线的光晕）。
  static const double _sidePad = 6.0;

  /// 长边竖向通道与相邻卡片之间的最小间距。
  static const double _laneGap = 16.0;

  /// 同一侧多个端口之间的间距。
  static const double _portPitch = 24.0;

  /// 画布宽于视口（横向滚动）时，底部为滚动条预留的高度。
  static const double _scrollbarPad = 12.0;

  VoidCallback? onAnimationNeeded;

  List<FlowEdge> _edges;
  set edges(List<FlowEdge> v) {
    if (listEquals(v, _edges)) return;
    _edges = v;
    // 连线决定层内顺序与长边通道，需要重新排版（子节点约束不变时不会重排卡片本身）。
    markNeedsLayout();
  }

  /// 分层模式的排版视口宽度（外层横向滚动时由 [FlowGraph] 传入）；为空时取约束的最大宽度。
  double? _viewportWidth;
  set viewportWidth(double? v) {
    if (v == _viewportWidth) return;
    _viewportWidth = v;
    markNeedsLayout();
  }

  // 分层排版结果（供绘制连线使用）。
  final Map<String, int> _levelOf = {};
  final Map<int, List<(double, int)>> _lanes = {};
  final Set<int> _layeredEdges = {};
  final Map<int, (double, double)> _bands = {};
  bool _overflowing = false;

  /// 最宽一层收窄到 `minNodeWidth` 仍放不下、画布比视口更宽（需要横向滚动）。
  bool get overflowing => _overflowing;

  /// 跨层长边在各中间层预留通道的横坐标（按连线下标，供测试检验）。
  @visibleForTesting
  Map<int, List<double>> get debugLaneXs => {
        for (final e in _lanes.entries) e.key: [for (final (x, _) in e.value) x],
      };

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

  Size _compute(BoxConstraints constraints, {required bool dry}) =>
      _packed ? _computePacked(constraints, dry: dry) : _computeLayered(constraints, dry: dry);

  /// 稳定网格紧凑排列（仅在 packed=true 时使用）。
  Size _computePacked(BoxConstraints constraints, {required bool dry}) {
    final maxW = constraints.maxWidth.isFinite ? constraints.maxWidth : _wideWidth;
    final kids = <RenderBox>[];
    var child = firstChild;
    while (child != null) {
      kids.add(child);
      child = (child.parentData! as FlowNodeData).nextSibling;
    }
    FlowNodeShape shapeOf(RenderBox b) => (b.parentData! as FlowNodeData).shape;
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

  /// 拓扑分层排列（Sugiyama 式）：
  /// 1. 按 level 自上而下分层，同一层永远排成一行；跨层长边在中间层插入竖向通道占位；
  /// 2. 层内按父节点（或子节点）的重心反复重排，取交叉最少的次序（树状回合天然零交叉）；
  /// 3. 统一卡片宽度：尽量用满 nodeWidth，放不下整体收窄到 minNodeWidth，仍放不下才让画布变宽（外层横向滚动）；
  /// 4. 横坐标用保序的加权最小二乘（PAVA）反复对齐：子节点落在父节点正下方，父节点居中于子节点之上。
  Size _computeLayered(BoxConstraints constraints, {required bool dry}) {
    final viewport = _viewportWidth ?? (constraints.maxWidth.isFinite ? constraints.maxWidth : _wideWidth);
    final innerW = math.max(120.0, viewport - _sidePad * 2);
    final maxCardW = math.max(40.0, _nodeWidth);
    final minCardW = math.min(math.max(40.0, _minNodeWidth), maxCardW);

    Size measure(RenderBox b, BoxConstraints c) {
      if (dry) return b.getDryLayout(c);
      b.layout(c, parentUsesSize: true);
      return b.size;
    }

    // 1. 真实节点。
    final kids = <RenderBox>[];
    final all = <_LNode>[];
    final byId = <String, _LNode>{};
    var child = firstChild;
    while (child != null) {
      final d = child.parentData! as FlowNodeData;
      kids.add(child);
      final n = _LNode(id: d.id, level: d.level, box: child, shape: d.shape, span: math.max(1, d.span));
      all.add(n);
      byId.putIfAbsent(d.id, () => n);
      child = d.nextSibling;
    }

    // 2. 连线拆成相邻层之间的链段；跨层长边在每个中间层放一个虚拟通道节点。
    final chains = <int, List<_LNode>>{};
    for (var i = 0; i < _edges.length; i++) {
      final e = _edges[i];
      final a = byId[e.from];
      final b = byId[e.to];
      if (a == null || b == null || identical(a, b) || b.level <= a.level) continue;
      final chain = <_LNode>[];
      var prev = a;
      for (var l = a.level + 1; l < b.level; l++) {
        final v = _LNode(id: '\u0000$i@$l', level: l, dummy: true);
        all.add(v);
        chain.add(v);
        prev.down.add(v);
        v.up.add(prev);
        prev = v;
      }
      prev.down.add(b);
      b.up.add(prev);
      chains[i] = chain;
    }

    // 3. 分层并按交叉最少重排。
    final byLevel = SplayTreeMap<int, List<_LNode>>();
    for (final n in all) {
      (byLevel[n.level] ??= []).add(n);
    }
    final rows = byLevel.values.toList();
    _orderRows(rows);

    // 4. 统一卡片宽度。
    final pillW = <_LNode, double>{};
    for (final n in all) {
      if (!n.dummy && n.shape == FlowNodeShape.pill) {
        pillW[n] = measure(n.box!, BoxConstraints(maxWidth: math.min(innerW, maxCardW))).width;
      }
    }
    double gapOf(_LNode a, _LNode b) => (a.dummy || b.dummy) ? _laneGap : _hGap;
    var cardW = maxCardW;
    var widest = 1;
    for (final r in rows) {
      var cards = 0;
      var fixed = 0.0;
      for (var i = 0; i < r.length; i++) {
        final n = r[i];
        if (i > 0) fixed += gapOf(r[i - 1], n);
        if (n.dummy) continue;
        if (n.shape == FlowNodeShape.pill) {
          fixed += pillW[n]!;
        } else {
          cards++;
        }
      }
      if (cards > 0) {
        widest = math.max(widest, cards);
        cardW = math.min(cardW, (innerW - fixed) / cards);
      }
    }
    cardW = cardW.clamp(minCardW, maxCardW);

    // 5. 横坐标；整体超宽时再收窄几次（子树展开可能比最宽一层略宽）。
    for (var attempt = 0; attempt < 3; attempt++) {
      final extent = _positionRows(rows, all, cardW, pillW, gapOf);
      if (extent <= innerW + 0.5 || cardW <= minCardW + 0.5) break;
      cardW = math.max(minCardW, cardW - (extent - innerW) / widest - 0.5);
    }

    // 6. 宽节点（本轮发言）独占一层时按 span 列展开，但不超过 wideWidth 与视口。
    for (final n in all) {
      if (n.dummy || n.shape != FlowNodeShape.wide) continue;
      if (byLevel[n.level]!.length > 1) continue;
      final spanW = n.span * cardW + (n.span - 1) * _hGap;
      n.width = math.max(cardW, math.min(spanW, math.min(_wideWidth, innerW)));
    }
    var minL = double.infinity;
    var maxR = double.negativeInfinity;
    for (final n in all) {
      minL = math.min(minL, n.x - n.width / 2);
      maxR = math.max(maxR, n.x + n.width / 2);
    }
    if (all.isEmpty) {
      minL = 0;
      maxR = 0;
    }
    final contentW = maxR - minL;
    final overflow = contentW > innerW + 0.5;
    final shift = overflow ? _sidePad - minL : viewport / 2 - (minL + maxR) / 2;
    final graphW = overflow ? contentW + _sidePad * 2 : viewport;

    // 7. 纵向分层：同层顶端对齐；层高取该层最高的节点。
    final nextTargets = <String, Offset>{};
    final nextSizes = <String, Size>{};
    final bands = <int, (double, double)>{};
    var y = 0.0;
    for (var li = 0; li < rows.length; li++) {
      if (li > 0) y += _vGap;
      final top = y;
      var h = 0.0;
      for (final n in rows[li]) {
        if (n.dummy) continue;
        final c = n.shape == FlowNodeShape.pill
            ? BoxConstraints(maxWidth: math.min(innerW, math.max(cardW, pillW[n] ?? 0)))
            : BoxConstraints.tightFor(width: n.width);
        final s = measure(n.box!, c);
        h = math.max(h, s.height);
        if (!dry) {
          nextTargets[n.id] = Offset(n.x + shift - s.width / 2, top);
          nextSizes[n.id] = s;
        }
      }
      bands[rows[li].first.level] = (top, top + h);
      y = top + h;
    }
    if (overflow) y += _scrollbarPad;

    if (!dry) {
      _overflowing = overflow;
      _levelOf
        ..clear()
        ..addAll({for (final n in all) if (!n.dummy) n.id: n.level});
      _bands
        ..clear()
        ..addAll(bands);
      _lanes.clear();
      _layeredEdges.clear();
      chains.forEach((i, chain) {
        _layeredEdges.add(i);
        _lanes[i] = [for (final v in chain) (v.x + shift, v.level)];
      });
      _commitTargets(kids, nextTargets, nextSizes);
    }
    return constraints.constrain(Size(graphW, y));
  }

  /// 层内排序：自上而下按父节点重心、自下而上按子节点重心交替重排（稳定排序，平局保持原有先后），
  /// 保留交叉数最少的结果；初始次序（插入顺序）本身无交叉时原样保留。
  static void _orderRows(List<List<_LNode>> rows) {
    if (rows.length < 2) return;
    void ranks() {
      for (final r in rows) {
        for (var i = 0; i < r.length; i++) {
          r[i].rank = (i + 0.5) / r.length;
        }
      }
    }

    int crossings() {
      var total = 0;
      for (final r in rows) {
        final segs = <(double, double)>[
          for (final n in r)
            for (final c in n.down) (n.rank, c.rank),
        ];
        for (var i = 0; i < segs.length; i++) {
          for (var j = i + 1; j < segs.length; j++) {
            if ((segs[i].$1 - segs[j].$1) * (segs[i].$2 - segs[j].$2) < 0) total++;
          }
        }
      }
      return total;
    }

    double meanRank(List<_LNode> ns) => ns.fold(0.0, (a, n) => a + n.rank) / ns.length;

    void sortRow(List<_LNode> r, double Function(_LNode) key) {
      final keyed = [for (var i = 0; i < r.length; i++) (key(r[i]), i, r[i])];
      keyed.sort((p, q) {
        final c = p.$1.compareTo(q.$1);
        return c != 0 ? c : p.$2.compareTo(q.$2);
      });
      for (var i = 0; i < r.length; i++) {
        r[i] = keyed[i].$3;
      }
    }

    ranks();
    var best = [for (final r in rows) [...r]];
    var bestCrossings = crossings();
    for (var iter = 0; iter < 4 && bestCrossings > 0; iter++) {
      for (var li = 1; li < rows.length; li++) {
        ranks();
        sortRow(rows[li], (n) => n.up.isEmpty ? n.rank : meanRank(n.up));
      }
      ranks();
      var c = crossings();
      if (c < bestCrossings) {
        bestCrossings = c;
        best = [for (final r in rows) [...r]];
      }
      if (bestCrossings == 0) break;
      for (var li = rows.length - 2; li >= 0; li--) {
        ranks();
        sortRow(rows[li], (n) => n.down.isEmpty ? n.rank : meanRank(n.down));
      }
      ranks();
      c = crossings();
      if (c < bestCrossings) {
        bestCrossings = c;
        best = [for (final r in rows) [...r]];
      }
    }
    for (var i = 0; i < rows.length; i++) {
      rows[i]
        ..clear()
        ..addAll(best[i]);
    }
    ranks();
  }

  /// 求各节点横向中心：每层在“保持次序 + 最小间距”约束下做加权最小二乘（PAVA），
  /// 自上而下贴近父节点、自下而上居中于子节点，交替迭代至稳定。返回整体内容宽度。
  static double _positionRows(
    List<List<_LNode>> rows,
    List<_LNode> all,
    double cardW,
    Map<_LNode, double> pillW,
    double Function(_LNode, _LNode) gapOf,
  ) {
    for (final n in all) {
      n.width = n.dummy ? 0 : (n.shape == FlowNodeShape.pill ? math.min(pillW[n] ?? cardW, cardW) : cardW);
    }

    void place(List<_LNode> row, double Function(_LNode) desire, double Function(_LNode) weight) {
      final n = row.length;
      if (n == 0) return;
      final off = List<double>.filled(n, 0);
      for (var i = 1; i < n; i++) {
        off[i] = off[i - 1] + row[i - 1].width / 2 + gapOf(row[i - 1], row[i]) + row[i].width / 2;
      }
      final vals = <double>[];
      final wts = <double>[];
      final cnts = <int>[];
      for (var i = 0; i < n; i++) {
        var v = desire(row[i]) - off[i];
        var w = weight(row[i]);
        var c = 1;
        while (vals.isNotEmpty && vals.last > v) {
          final pv = vals.removeLast();
          final pw = wts.removeLast();
          c += cnts.removeLast();
          v = (pv * pw + v * w) / (pw + w);
          w += pw;
        }
        vals.add(v);
        wts.add(w);
        cnts.add(c);
      }
      var i = 0;
      for (var b = 0; b < vals.length; b++) {
        for (var k = 0; k < cnts[b]; k++) {
          row[i].x = vals[b] + off[i];
          i++;
        }
      }
    }

    double meanX(List<_LNode> ns) => ns.fold(0.0, (a, n) => a + n.x) / ns.length;
    double weightOf(_LNode n, bool linked) => (n.dummy ? 0.5 : 1.0) * (linked ? 1.0 : 0.3);
    void downPass() {
      for (var li = 1; li < rows.length; li++) {
        place(rows[li], (n) => n.up.isEmpty ? n.x : meanX(n.up), (n) => weightOf(n, n.up.isNotEmpty));
      }
    }

    void upPass() {
      for (var li = rows.length - 2; li >= 0; li--) {
        place(rows[li], (n) => n.down.isEmpty ? n.x : meanX(n.down), (n) => weightOf(n, n.down.isNotEmpty));
      }
    }

    for (final r in rows) {
      place(r, (_) => 0, (_) => 1);
    }
    for (var it = 0; it < 12; it++) {
      downPass();
      upPass();
    }
    downPass();

    var minL = double.infinity;
    var maxR = double.negativeInfinity;
    for (final n in all) {
      minL = math.min(minL, n.x - n.width / 2);
      maxR = math.max(maxR, n.x + n.width / 2);
    }
    return all.isEmpty ? 0 : maxR - minL;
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
    if (_packed) {
      _paintRouted(context, offset);
    } else {
      _paintLayered(context, offset);
    }
  }

  /// 分层模式：相邻层之间只在层间空隙里画一段竖直进出的 S 形曲线（源卡片比同层其它卡片矮时先竖直落到层底），
  /// 跨层长边沿预留通道竖直穿过中间层；端口按对端位置从左到右分槽，头尾互不交叉重叠。
  void _paintLayered(PaintingContext context, Offset offset) {
    final canvas = context.canvas;
    final bandTop = <int, double>{};
    final bandBottom = <int, double>{};
    _rects.forEach((id, r) {
      final l = _levelOf[id];
      if (l == null) return;
      bandTop[l] = math.min(bandTop[l] ?? double.infinity, r.top);
      bandBottom[l] = math.max(bandBottom[l] ?? double.negativeInfinity, r.bottom);
    });
    double topOf(int l) => bandTop[l] ?? _bands[l]?.$1 ?? 0;
    double bottomOf(int l) => bandBottom[l] ?? _bands[l]?.$2 ?? 0;

    final outs = <String, List<(int, double)>>{};
    final ins = <String, List<(int, double)>>{};
    final irregular = <int>[];
    for (var i = 0; i < _edges.length; i++) {
      final e = _edges[i];
      final a = _rects[e.from];
      final b = _rects[e.to];
      if (a == null || b == null) continue;
      if (!_layeredEdges.contains(i)) {
        irregular.add(i);
        continue;
      }
      final lanes = _lanes[i] ?? const <(double, int)>[];
      (outs[e.from] ??= []).add((i, lanes.isEmpty ? b.center.dx : lanes.first.$1));
      (ins[e.to] ??= []).add((i, lanes.isEmpty ? a.center.dx : lanes.last.$1));
    }
    final starts = <int, Offset>{};
    final ends = <int, Offset>{};
    void spread(Map<String, List<(int, double)>> groups, bool bottomSide, Map<int, Offset> out) {
      groups.forEach((id, list) {
        final r = _rects[id]!;
        list.sort((p, q) {
          final c = p.$2.compareTo(q.$2);
          return c != 0 ? c : p.$1.compareTo(q.$1);
        });
        final n = list.length;
        final maxSpread = math.max(0.0, math.min(r.width * 0.56, r.width - 36.0));
        final spread = math.min(maxSpread, (n - 1) * _portPitch);
        for (var k = 0; k < n; k++) {
          final t = n == 1 ? 0.5 : k / (n - 1);
          out[list[k].$1] = Offset(r.center.dx + (t - 0.5) * spread, bottomSide ? r.bottom : r.top);
        }
      });
    }

    spread(outs, true, starts);
    spread(ins, false, ends);

    const down = Offset(0, 1);
    final routedEdges = <(RoutedFlowEdge, FlowEdge, bool)>[];
    for (var i = 0; i < _edges.length; i++) {
      final start = starts[i];
      final end = ends[i];
      if (start == null || end == null) continue;
      final e = _edges[i];
      final lanes = _lanes[i] ?? const <(double, int)>[];
      final strokeEnd = end - down * (FlowEdgeRouter.arrowLength - FlowEdgeRouter._arrowStrokeInset);
      final segs = <CubicSegment>[];
      var cur = start;
      void lineTo(Offset p) {
        if ((p - cur).distance > 0.5) segs.add(_lineSegment(cur, p));
        cur = p;
      }

      void curveTo(Offset p) {
        if (p.dy - cur.dy < 2.0 || (p.dx - cur.dx).abs() < 0.75) {
          lineTo(p);
        } else {
          segs.add(FlowEdgeRouter._makeDirectSCurve(cur, down, p, down));
          cur = p;
        }
      }

      lineTo(Offset(cur.dx, math.max(cur.dy, bottomOf(_levelOf[e.from] ?? 0))));
      for (final (x, l) in lanes) {
        curveTo(Offset(x, math.max(cur.dy, topOf(l))));
        lineTo(Offset(x, math.max(cur.dy, bottomOf(l))));
      }
      final approach = cur;
      curveTo(strokeEnd);
      final pts = FlowEdgeRouter._sampleSegments(segs, endAnchor: end, stepsPerSeg: 14);

      // 标签贴在最后一段的箭杆旁：竖直连线放在层间正中；S 形曲线放在箭头上方、曲线来向的另一侧。
      final dx = end.dx - approach.dx;
      final straight = dx.abs() < 2.0;
      final labelPoint = Offset(end.dx, straight ? (approach.dy + strokeEnd.dy) / 2 : strokeEnd.dy - 12);
      final routed = RoutedFlowEdge(
        points: pts,
        segments: segs,
        startAnchor: start,
        startNormal: down,
        endAnchor: end,
        endNormal: down,
        labelPoint: labelPoint,
        usedDetour: lanes.isNotEmpty,
      );
      routedEdges.add((routed, e, dx >= -1.0));
      _paintCurveStroke(canvas, offset, routed, e);
    }

    // 少见的同层或回指连线：交给通用避障路由器。
    final irregularRouted = <(RoutedFlowEdge, FlowEdge)>[];
    if (irregular.isNotEmpty) {
      final paths = [for (final (r, _, _) in routedEdges) r.points];
      var detours = 0;
      for (final i in irregular) {
        final e = _edges[i];
        final routed = FlowEdgeRouter.route(
          fromId: e.from,
          toId: e.to,
          rects: _rects,
          canvasWidth: size.width,
          hGap: _hGap,
          vGap: _vGap,
          detourIndex: detours,
          existingPaths: paths,
        );
        if (routed.usedDetour) detours++;
        paths.add(routed.points);
        irregularRouted.add((routed, e));
        _paintCurveStroke(canvas, offset, routed, e);
      }
    }

    defaultPaint(context, offset);

    // 卡片之上再画尾端端口圆点、贴边箭头与标签，确保它们不被卡片边缘盖住。
    final top = context.canvas;
    final placedLabels = <Rect>[];
    for (final (routed, e, _) in routedEdges) {
      _paintPortAndArrow(top, offset, routed, e);
    }
    for (final (routed, e) in irregularRouted) {
      _paintPortAndArrow(top, offset, routed, e);
    }
    for (final (routed, e, right) in routedEdges) {
      if (e.label != null && e.label!.isNotEmpty) {
        _paintSideLabel(top, offset, routed.labelPoint, right, e, placedLabels);
      }
    }
    for (final (routed, e) in irregularRouted) {
      if (e.label != null && e.label!.isNotEmpty) {
        _paintLabel(top, offset + routed.labelPoint, e, placedLabels);
      }
    }
  }

  static CubicSegment _lineSegment(Offset a, Offset b) =>
      CubicSegment(a, Offset.lerp(a, b, 1 / 3)!, Offset.lerp(a, b, 2 / 3)!, b);

  /// 网格模式：逐条交给通用避障路由器求解。
  void _paintRouted(PaintingContext context, Offset offset) {
    final canvas = context.canvas;
    final ports = FlowEdgeRouter.allocatePorts(edges: _edges, rects: _rects, hGap: _hGap);
    final routedEdges = <(RoutedFlowEdge, FlowEdge)>[];
    final routedPaths = <List<Offset>>[];
    var detourCount = 0;

    for (var i = 0; i < _edges.length; i++) {
      final e = _edges[i];
      if (!_rects.containsKey(e.from) || !_rects.containsKey(e.to)) continue;
      final routed = FlowEdgeRouter.route(
        fromId: e.from,
        toId: e.to,
        rects: _rects,
        canvasWidth: size.width,
        hGap: _hGap,
        vGap: _vGap,
        port: ports[i],
        detourIndex: detourCount,
        existingPaths: routedPaths,
      );
      if (routed.usedDetour) detourCount++;
      routedPaths.add(routed.points);
      routedEdges.add((routed, e));
      _paintCurveStroke(canvas, offset, routed, e);
    }

    defaultPaint(context, offset);

    // 在卡片边框之上精准绘制尾端端口圆点、贴边箭头与防重叠标签，确保圆点与箭头不被卡片边缘裁半。
    final top = context.canvas;
    final placedLabels = <Rect>[];
    for (final (routed, e) in routedEdges) {
      _paintPortAndArrow(top, offset, routed, e);
    }
    for (final (routed, e) in routedEdges) {
      if (e.label != null && e.label!.isNotEmpty) {
        _paintLabel(top, offset + routed.labelPoint, e, placedLabels);
      }
    }
  }

  Color _edgePaintColor(FlowEdge e) => (e.color ?? _edgeColor).withValues(alpha: e.live ? 0.92 : 0.68);

  void _paintCurveStroke(Canvas canvas, Offset origin, RoutedFlowEdge routed, FlowEdge e) {
    if (routed.segments.isEmpty) return;
    final color = _edgePaintColor(e);
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = e.live ? 2.1 : 1.55
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final path = Path()
      ..moveTo(origin.dx + routed.segments.first.p0.dx, origin.dy + routed.segments.first.p0.dy);
    for (final seg in routed.segments) {
      path.cubicTo(
        origin.dx + seg.c1.dx,
        origin.dy + seg.c1.dy,
        origin.dx + seg.c2.dx,
        origin.dy + seg.c2.dy,
        origin.dx + seg.p3.dx,
        origin.dy + seg.p3.dy,
      );
    }

    if (e.live) {
      // 进行中的连线加一层柔和光晕。
      canvas.drawPath(
        path,
        Paint()
          ..color = (e.color ?? _edgeColor).withValues(alpha: 0.22)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 5.0
          ..strokeCap = StrokeCap.round,
      );
    }

    if (e.dashed) {
      for (final m in path.computeMetrics()) {
        var d = 0.0;
        while (d < m.length) {
          canvas.drawPath(m.extractPath(d, math.min(d + 5.5, m.length)), paint);
          d += 9.5;
        }
      }
    } else {
      canvas.drawPath(path, paint);
    }
  }

  /// 在卡片边缘绘制精确对齐的尾端端口圆点与燕尾式方向箭头。
  void _paintPortAndArrow(Canvas canvas, Offset origin, RoutedFlowEdge routed, FlowEdge e) {
    final color = _edgePaintColor(e);

    // 1. 尾端端口圆点（居中骑跨卡片出边，空心带底色或进行中实心点）。
    final start = origin + routed.startAnchor;
    if (e.live) {
      canvas.drawCircle(start, 4.5, Paint()..color = color.withValues(alpha: 0.24));
      canvas.drawCircle(start, 2.9, Paint()..color = color);
    } else {
      canvas.drawCircle(start, 3.0, Paint()..color = _labelBackground);
      canvas.drawCircle(
        start,
        3.0,
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.55,
      );
    }

    // 2. 头端精确垂直贴边箭头（方向严格等于 endNormal，与曲线末段切线完全共线）。
    final dir = routed.endNormal;
    final normal = Offset(-dir.dy, dir.dx);
    const len = FlowEdgeRouter.arrowLength;
    const hw = FlowEdgeRouter.arrowHalfWidth;
    final tip = origin + routed.endAnchor - dir * 0.5;
    final wingBase = tip - dir * len;
    final notch = tip - dir * (len * 0.78);

    final head = Path()
      ..moveTo(tip.dx, tip.dy)
      ..lineTo(wingBase.dx + normal.dx * hw, wingBase.dy + normal.dy * hw)
      ..lineTo(notch.dx, notch.dy)
      ..lineTo(wingBase.dx - normal.dx * hw, wingBase.dy - normal.dy * hw)
      ..close();
    canvas.drawPath(head, Paint()..color = color);
  }

  /// 分层模式的连线标签：不压在连线上，而是以小字贴在箭杆一侧（底色与画布一致，仅用于遮住偶尔经过的其它连线）。
  void _paintSideLabel(Canvas canvas, Offset origin, Offset anchor, bool right, FlowEdge e, List<Rect> placed) {
    final color = e.live ? (e.color ?? _labelStyle.color) : _labelStyle.color;
    final tp = TextPainter(
      text: TextSpan(text: e.label, style: _labelStyle.copyWith(color: color)),
      textDirection: _textDirection,
      maxLines: 1,
      ellipsis: '…',
    )..layout(maxWidth: 160);
    const padH = 4.0;
    const padV = 1.5;
    const gap = 6.0;
    final w = tp.width + padH * 2;
    final h = tp.height + padV * 2;
    Rect at(double dy) => right
        ? Rect.fromLTWH(anchor.dx + gap, anchor.dy + dy - h / 2, w, h)
        : Rect.fromLTWH(anchor.dx - gap - w, anchor.dy + dy - h / 2, w, h);
    var rect = at(0);
    if (placed.any((r) => r.inflate(3).overlaps(rect))) {
      for (final dy in [-(h + 4), h + 4, -(h + 4) * 2, (h + 4) * 2]) {
        final cand = at(dy);
        if (!placed.any((r) => r.inflate(3).overlaps(cand))) {
          rect = cand;
          break;
        }
      }
    }
    placed.add(rect);
    final shifted = rect.shift(origin);
    canvas.drawRRect(RRect.fromRectAndRadius(shifted, const Radius.circular(5)), Paint()..color = _labelBackground);
    tp.paint(canvas, shifted.topLeft + const Offset(padH, padV));
    tp.dispose();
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
        ..color = (e.color ?? _edgeColor).withValues(alpha: 0.38),
    );
    tp.paint(canvas, Offset(rect.left + 7, rect.top + 3));
    tp.dispose();
  }

  @override
  void debugFillProperties(DiagnosticPropertiesBuilder properties) {
    super.debugFillProperties(properties);
    properties.add(IntProperty('edges', _edges.length));
  }
}

/// 让 `dart:ui` 的导入保持使用（Path.computeMetrics 来自 dart:ui）。
typedef FlowPathMetric = ui.PathMetric;
