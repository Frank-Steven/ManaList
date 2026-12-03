import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../models/task.dart';
import '../../services/database.dart';
import '../../services/task_dependency.dart';
import '../shared/priority_dot.dart';

/// 任务依赖关系图（v18，「父子任务 → 依赖任务」配套视图）：
/// 全部未归档任务按依赖边做**最长路径分层**布局（[dependencyLayers]）——
/// 左 = 被依赖的前置任务，右 = 依赖方；边 = 依赖项 → 依赖方 的箭头。
/// 只画至少参与一条依赖边的任务（孤立任务不进图，避免噪音）。
/// InteractiveViewer 平移/缩放；[focusTaskId] 节点高亮描边；
/// 点节点经 [onOpenTask] 回调（宿主决定关图后的跳转逻辑），null 时节点只读。
class TaskDependencyGraphPage extends StatefulWidget {
  final String? focusTaskId;
  final ValueChanged<Task>? onOpenTask;

  const TaskDependencyGraphPage({super.key, this.focusTaskId, this.onOpenTask});

  @override
  State<TaskDependencyGraphPage> createState() =>
      _TaskDependencyGraphPageState();
}

class _TaskDependencyGraphPageState extends State<TaskDependencyGraphPage> {
  static const double _nodeW = 150;
  static const double _nodeH = 44;
  static const double _hGap = 64;
  static const double _vGap = 18;
  static const double _pad = 24;

  bool _loading = true;

  /// 参与布局的节点（id → 任务）与边（两端都在节点集内）。
  Map<String, Task> _nodes = {};
  List<(String, String)> _edges = [];
  Map<String, int> _layers = {};

  /// 各层内的节点顺序（布局与绘制共用一份，保证行列一致）。
  List<List<String>> _columns = [];

  Size get _graphSize {
    final rows =
        _columns.fold<int>(0, (m, c) => math.max(m, c.length));
    return Size(
      _pad * 2 + _columns.length * (_nodeW + _hGap) - _hGap,
      _pad * 2 + rows * (_nodeH + _vGap) - _vGap,
    );
  }

  Offset _nodeOrigin(String id) {
    final layer = _layers[id] ?? 0;
    final row = _columns[layer].indexOf(id);
    return Offset(
      _pad + layer * (_nodeW + _hGap),
      _pad + row * (_nodeH + _vGap),
    );
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final db = AppDatabase.instance;
    final tasks = (await db.getTasks())
        .where((t) => t.status != TaskStatus.archived)
        .toList();
    final edges = await db.getTaskDependencyEdges();
    // 只保留至少参与一条边的任务；两端不全的边忽略
    final connected = <String>{
      for (final (t, d) in edges) ...[t, d],
    };
    final nodes = {
      for (final t in tasks)
        if (connected.contains(t.id)) t.id: t,
    };
    final keptEdges = [
      for (final e in edges)
        if (nodes.containsKey(e.$1) && nodes.containsKey(e.$2)) e,
    ];
    final layers = dependencyLayers(nodes.keys, keptEdges);
    final columnCount =
        layers.values.fold<int>(-1, math.max) + 1; // 空图 = 0 列
    final columns = [for (var i = 0; i < columnCount; i++) <String>[]];
    for (final id in nodes.keys) {
      columns[layers[id] ?? 0].add(id);
    }
    for (final col in columns) {
      col.sort((a, b) => nodes[a]!.title.compareTo(nodes[b]!.title));
    }
    if (!mounted) return;
    setState(() {
      _nodes = nodes;
      _edges = keptEdges;
      _layers = layers;
      _columns = columns;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('依赖关系图')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _nodes.isEmpty
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.account_tree_outlined,
                          size: 48, color: cs.onSurfaceVariant),
                      const SizedBox(height: 12),
                      const Text('暂无任务依赖关系'),
                      const SizedBox(height: 4),
                      Text('在任务详情里添加依赖后，这里会显示关系图',
                          style: TextStyle(
                              fontSize: 12, color: cs.onSurfaceVariant)),
                    ],
                  ),
                )
              : InteractiveViewer(
                  constrained: false,
                  boundaryMargin: const EdgeInsets.all(120),
                  minScale: 0.3,
                  maxScale: 2.5,
                  child: SizedBox(
                    width: _graphSize.width,
                    height: _graphSize.height,
                    child: Stack(
                      children: [
                        CustomPaint(
                          size: _graphSize,
                          painter: _DependencyEdgePainter(
                            nodes: _nodes,
                            edges: _edges,
                            originOf: _nodeOrigin,
                            nodeSize: const Size(_nodeW, _nodeH),
                            focusTaskId: widget.focusTaskId,
                            color: cs.outlineVariant,
                            focusColor: cs.primary,
                          ),
                        ),
                        for (final entry in _nodes.entries)
                          Positioned(
                            left: _nodeOrigin(entry.key).dx,
                            top: _nodeOrigin(entry.key).dy,
                            width: _nodeW,
                            height: _nodeH,
                            child: _DependencyNode(
                              task: entry.value,
                              focused: entry.key == widget.focusTaskId,
                              onTap: widget.onOpenTask == null
                                  ? null
                                  : () => widget.onOpenTask!(entry.value),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
    );
  }
}

/// 单个任务节点：优先级点 + 标题（完成态划线变淡），焦点节点主色描边。
class _DependencyNode extends StatelessWidget {
  final Task task;
  final bool focused;
  final VoidCallback? onTap;

  const _DependencyNode({required this.task, this.focused = false, this.onTap});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final done = task.status == TaskStatus.done;
    return Material(
      color: focused ? cs.primaryContainer : cs.surfaceContainerLow,
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: focused ? cs.primary : cs.outlineVariant,
              width: focused ? 2 : 1,
            ),
          ),
          child: Row(
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: taskPriorityDotColor(task.priority),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  task.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    decoration: done ? TextDecoration.lineThrough : null,
                    color: done ? cs.onSurfaceVariant : cs.onSurface,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 依赖边绘制：依赖项右缘 → 依赖方左缘的贝塞尔箭头；
/// 与焦点节点相连的边用主色加粗。
class _DependencyEdgePainter extends CustomPainter {
  final Map<String, Task> nodes;
  final List<(String, String)> edges;
  final Offset Function(String id) originOf;
  final Size nodeSize;
  final String? focusTaskId;
  final Color color;
  final Color focusColor;

  _DependencyEdgePainter({
    required this.nodes,
    required this.edges,
    required this.originOf,
    required this.nodeSize,
    required this.focusTaskId,
    required this.color,
    required this.focusColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    for (final (taskId, dependsOnId) in edges) {
      final focused = taskId == focusTaskId || dependsOnId == focusTaskId;
      final paint = Paint()
        ..color = focused ? focusColor : color
        ..strokeWidth = focused ? 2 : 1.2
        ..style = PaintingStyle.stroke;
      final from = originOf(dependsOnId) +
          Offset(nodeSize.width, nodeSize.height / 2);
      final to = originOf(taskId) + Offset(0, nodeSize.height / 2);
      final dx = (to.dx - from.dx).abs() / 2;
      final path = Path()
        ..moveTo(from.dx, from.dy)
        ..cubicTo(
            from.dx + dx, from.dy, to.dx - dx, to.dy, to.dx, to.dy);
      canvas.drawPath(path, paint);
      // 箭头（指向依赖方）
      const arrow = 6.0;
      final arrowPath = Path()
        ..moveTo(to.dx, to.dy)
        ..lineTo(to.dx - arrow, to.dy - arrow * 0.7)
        ..lineTo(to.dx - arrow, to.dy + arrow * 0.7)
        ..close();
      canvas.drawPath(arrowPath, paint..style = PaintingStyle.fill);
    }
  }

  @override
  bool shouldRepaint(_DependencyEdgePainter old) =>
      old.edges != edges || old.focusTaskId != focusTaskId;
}
