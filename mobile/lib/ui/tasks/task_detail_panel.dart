import 'package:flutter/material.dart';

import '../../models/message.dart';
import '../../models/task.dart';
import '../../services/assistant/models.dart';
import '../../services/database.dart';
import '../../services/task_scale.dart';
import '../shared/priority_dot.dart';
import 'task_dependency_graph_page.dart';
import 'task_navigation.dart';
import 'task_picker.dart';
import 'task_tile.dart';

/// 来源锚点条目（v3 阶段 4）：锚点 + 解析后的目标标题。
class _AnchorSource {
  final TaskAnchor anchor;
  final String title;

  const _AnchorSource(this.anchor, this.title);
}

/// 任务详情面板（设计 §3/§7，v2.3；v2.5 内嵌统一）：待办列表与甘特视图底部
/// 面板共用同一组件（列表模式/详情模式互斥切换，不再是底部弹出抽屉）。
///
/// 内容：名称、尺度徽标、优先级色点、时间、描述；依赖任务（v18，取代父/
/// 子任务：可增删、带完成进度、入口直达依赖关系图）、来源锚点
/// （v3 阶段 4：图标区分 message/note/file，点击反向跳转并高亮对应 chip，
/// 无锚点时回退历史只读的 source_message_id）；
/// 右上角编辑图标进编辑器。
/// [onClose] 非空时左上角显示返回按钮（关闭详情回列表模式）。
/// 依赖/被依赖任务条目点击经 [onOpenTask] 回调，由宿主决定跳转逻辑
/// （列表视图 = 切页签并高亮；甘特视图 = 跳到所在尺度视图并选中）。
class TaskDetailPanel extends StatefulWidget {
  final Task task;

  /// 右上角编辑图标。
  final VoidCallback onEdit;

  /// 点击依赖/被依赖任务条目。
  final ValueChanged<Task>? onOpenTask;

  /// 依赖关系增删后回调（宿主刷新列表的依赖进度徽标）。
  final VoidCallback? onChanged;

  /// 左上角关闭（返回列表模式）；null 不显示。
  final VoidCallback? onClose;

  const TaskDetailPanel({
    super.key,
    required this.task,
    required this.onEdit,
    this.onOpenTask,
    this.onChanged,
    this.onClose,
  });

  @override
  State<TaskDetailPanel> createState() => _TaskDetailPanelState();
}

class _TaskDetailPanelState extends State<TaskDetailPanel> {
  List<Task> _dependencies = [];
  List<Task> _dependents = [];
  List<_AnchorSource> _anchorSources = [];
  List<Message> _legacySources = [];
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(TaskDetailPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.task.id != widget.task.id ||
        oldWidget.task.updatedAt != widget.task.updatedAt) {
      _load();
    }
  }

  Future<void> _load() async {
    final db = AppDatabase.instance;
    final t = widget.task;
    final dependencies = await db.getTaskDependencies(t.id);
    final dependents = await db.getTaskDependents(t.id);
    // 来源锚点（anchors-v2 §3：message/chapter/file 统一列出，图标区分）。
    final anchors = await db.anchorsForTask(t.id);
    final sources = <_AnchorSource>[];
    for (final a in anchors) {
      switch (a.targetType) {
        case AnchorTargetType.message:
          final msg = await db.getMessageById(a.targetId);
          if (msg != null) sources.add(_AnchorSource(a, msg.title));
        case AnchorTargetType.chapter:
          final chapter = await db.getChapterById(a.targetId);
          if (chapter != null) sources.add(_AnchorSource(a, chapter.name));
        case AnchorTargetType.file:
          final file = await db.getFileById(a.targetId);
          if (file != null) sources.add(_AnchorSource(a, file.name));
      }
    }
    // 无锚点时回退历史只读的 source_message_id。
    var legacy = <Message>[];
    if (sources.isEmpty && t.sourceMessageId != null) {
      final msg = await db.getMessageById(t.sourceMessageId!);
      if (msg != null) legacy = [msg];
    }

    if (!mounted) return;
    setState(() {
      _dependencies = dependencies;
      _dependents = dependents;
      _anchorSources = sources;
      _legacySources = legacy;
      _loaded = true;
    });
  }

  // ---- 依赖任务（v18） ----

  /// 添加依赖：任务选择器选已有任务；自环/重复/成环由库层与这里双重拦截。
  Future<void> _addDependency() async {
    final picked = await showTaskPicker(context);
    if (picked == null || !mounted) return;
    if (picked.id == widget.task.id) {
      _showSnack('任务不能依赖自己');
      return;
    }
    if (_dependencies.any((t) => t.id == picked.id)) {
      _showSnack('已添加过该依赖');
      return;
    }
    final ok = await AppDatabase.instance
        .addTaskDependency(widget.task.id, picked.id);
    if (!mounted) return;
    if (!ok) {
      _showSnack('无法添加：会形成循环依赖');
      return;
    }
    await _load();
    widget.onChanged?.call();
  }

  Future<void> _removeDependency(Task dep) async {
    await AppDatabase.instance.removeTaskDependency(widget.task.id, dep.id);
    if (!mounted) return;
    await _load();
    widget.onChanged?.call();
  }

  /// 依赖关系图：整图浏览，焦点节点 = 当前任务；点节点 = 关图并跳转。
  void _openDependencyGraph() {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (graphContext) => TaskDependencyGraphPage(
        focusTaskId: widget.task.id,
        onOpenTask: widget.onOpenTask == null
            ? null
            : (t) {
                Navigator.of(graphContext).pop();
                widget.onOpenTask!(t);
              },
      ),
    ));
  }

  void _showSnack(String text) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
          content: Text(text), duration: const Duration(seconds: 2)));
  }

  IconData _anchorIcon(String targetType) => switch (targetType) {
        AnchorTargetType.chapter => Icons.edit_note,
        AnchorTargetType.file => Icons.insert_drive_file_outlined,
        _ => Icons.message_outlined,
      };

  void _showLegacySourceDialog(Message msg) {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(msg.title),
        content: SingleChildScrollView(child: Text(msg.body)),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('关闭')),
        ],
      ),
    );
  }

  Widget _scaleChip(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        timeScaleLabel(deriveTaskScale(
            widget.task.startAt, widget.task.endAt,
            kind: widget.task.kind)),
        style: TextStyle(fontSize: 10, color: scheme.onSurfaceVariant),
      ),
    );
  }

  Widget _taskLinkRow(BuildContext context, Task t, {VoidCallback? onRemove}) {
    final scheme = Theme.of(context).colorScheme;
    final done = t.status == TaskStatus.done;
    return InkWell(
      onTap: widget.onOpenTask == null ? null : () => widget.onOpenTask!(t),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          children: [
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: taskPriorityDotColor(t.priority),
              ),
            ),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                t.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  decoration: done ? TextDecoration.lineThrough : null,
                  color: done ? scheme.onSurfaceVariant : null,
                ),
              ),
            ),
            const SizedBox(width: 6),
            Text(
              taskTimeSummary(t),
              style: Theme.of(context)
                  .textTheme
                  .bodySmall
                  ?.copyWith(color: scheme.onSurfaceVariant),
            ),
            if (onRemove != null)
              IconButton(
                tooltip: '移除依赖',
                visualDensity: VisualDensity.compact,
                iconSize: 16,
                icon: Icon(Icons.close, color: scheme.onSurfaceVariant),
                onPressed: onRemove,
              )
            else if (widget.onOpenTask != null)
              Icon(Icons.chevron_right,
                  size: 16, color: scheme.onSurfaceVariant),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = widget.task;
    final done = t.status == TaskStatus.done;
    final doneCount =
        _dependencies.where((c) => c.status == TaskStatus.done).length;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              if (widget.onClose != null)
                IconButton(
                  tooltip: '返回列表',
                  visualDensity: VisualDensity.compact,
                  onPressed: widget.onClose,
                  icon: const Icon(Icons.arrow_back, size: 20),
                ),
              Container(
                width: 10,
                height: 10,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: taskPriorityDotColor(t.priority),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  t.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        decoration:
                            done ? TextDecoration.lineThrough : null,
                      ),
                ),
              ),
              IconButton(
                tooltip: '编辑',
                visualDensity: VisualDensity.compact,
                onPressed: widget.onEdit,
                icon: const Icon(Icons.edit_outlined, size: 20),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Row(
            children: [
              _scaleChip(context),
              // 提醒档位（2026-12 用户定稿）：仅会触发提醒的任务显示
              if (t.status == TaskStatus.active &&
                  t.startAt != null &&
                  t.startAt! > DateTime.now().millisecondsSinceEpoch) ...[
                const SizedBox(width: 6),
                Icon(
                  switch (t.remindKind) {
                    TaskRemindKind.sticky => Icons.push_pin_outlined,
                    TaskRemindKind.alarm => Icons.alarm,
                    _ => Icons.notifications_outlined,
                  },
                  size: 13,
                  color: scheme.onSurfaceVariant,
                ),
                const SizedBox(width: 2),
                Text(TaskRemindKind.label(t.remindKind),
                    style: TextStyle(
                        fontSize: 10, color: scheme.onSurfaceVariant)),
              ],
              const SizedBox(width: 10),
              Flexible(
                child: Text(
                  taskTimeSummary(t),
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ),
            ],
          ),
          if (t.description != null && t.description!.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(t.description!,
                style: Theme.of(context).textTheme.bodySmall),
          ],
          if (!_loaded)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 8),
              child: Center(
                  child: SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2))),
            ),
          if (_anchorSources.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
                _anchorSources.length > 1
                    ? '来源锚点（${_anchorSources.length}）'
                    : '来源锚点',
                style: Theme.of(context).textTheme.labelLarge),
            for (final s in _anchorSources)
              InkWell(
                onTap: () => openAnchorTarget(context, s.anchor),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    children: [
                      Icon(_anchorIcon(s.anchor.targetType),
                          size: 16, color: scheme.onSurfaceVariant),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          s.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: scheme.onSurfaceVariant),
                        ),
                      ),
                      Icon(Icons.chevron_right,
                          size: 16, color: scheme.onSurfaceVariant),
                    ],
                  ),
                ),
              ),
          ],
          if (_legacySources.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text('来源消息', style: Theme.of(context).textTheme.labelLarge),
            for (final msg in _legacySources)
              InkWell(
                onTap: () => _showLegacySourceDialog(msg),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    children: [
                      Icon(Icons.message_outlined,
                          size: 16, color: scheme.onSurfaceVariant),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          msg.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: scheme.onSurfaceVariant),
                        ),
                      ),
                      Icon(Icons.chevron_right,
                          size: 16, color: scheme.onSurfaceVariant),
                    ],
                  ),
                ),
              ),
          ],
          // 依赖任务（v18）：需先完成的任务列表 + 添加/移除 + 关系图入口；
          // 被依赖列表只读（反向边在对方的详情里维护）。
          if (_loaded) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                Text(
                    _dependencies.isEmpty
                        ? '依赖任务'
                        : '依赖任务 $doneCount/${_dependencies.length}',
                    style: Theme.of(context).textTheme.labelLarge),
                const Spacer(),
                IconButton(
                  tooltip: '依赖关系图',
                  visualDensity: VisualDensity.compact,
                  iconSize: 18,
                  icon: Icon(Icons.account_tree_outlined,
                      color: scheme.onSurfaceVariant),
                  onPressed: _openDependencyGraph,
                ),
                IconButton(
                  tooltip: '添加依赖',
                  visualDensity: VisualDensity.compact,
                  iconSize: 18,
                  icon: Icon(Icons.add_link, color: scheme.primary),
                  onPressed: _addDependency,
                ),
              ],
            ),
            if (_dependencies.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Text('无依赖，可随时开始',
                    style: TextStyle(
                        fontSize: 12, color: scheme.onSurfaceVariant)),
              )
            else
              for (final c in _dependencies)
                _taskLinkRow(context, c,
                    onRemove: () => _removeDependency(c)),
          ],
          if (_dependents.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text('被依赖（${_dependents.length}）',
                style: Theme.of(context).textTheme.labelLarge),
            for (final c in _dependents) _taskLinkRow(context, c),
          ],
        ],
      ),
    );
  }
}
