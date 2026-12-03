import 'package:flutter/material.dart';

import '../../models/task.dart';
import '../../services/database.dart';
import '../../services/undo_service.dart';
import '../messages/message_widgets.dart';
import 'task_detail_panel.dart';
import 'task_editor.dart';
import 'task_tile.dart';

/// 已归档任务页（2026-12，用户定稿）：列表视图的「已归档」页签下线，
/// 已归档任务统一收进本页（任务页大标题旁的入口进入），按更新时间倒序。
/// 行尾「取出」恢复为进行中（可撤销）；点行进详情面板，
/// 面板右上角编辑图标进编辑器（保存/删除均可撤销）。
class ArchivedTasksPage extends StatefulWidget {
  const ArchivedTasksPage({super.key});

  @override
  State<ArchivedTasksPage> createState() => _ArchivedTasksPageState();
}

class _ArchivedTasksPageState extends State<ArchivedTasksPage> {
  List<Task> _tasks = [];
  Map<String, (int, int)> _progress = {};
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    final db = AppDatabase.instance;
    final tasks = await db.getTasks(status: TaskStatus.archived);
    final progress = await db.getDependencyProgress();
    tasks.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    if (!mounted) return;
    setState(() {
      _tasks = tasks;
      _progress = progress;
      _loading = false;
    });
  }

  void _showUndoSnack(String label) {
    showUndoSnackBar(context, label, onUndone: () async => _reload());
  }

  /// 取出（恢复为进行中），撤销 = 重新归档。
  Future<void> _unarchive(Task task) async {
    final db = AppDatabase.instance;
    await db.setTaskStatus([task.id], TaskStatus.active);
    UndoService.instance.register(
      label: '已取出',
      undo: () => db.setTaskStatus([task.id], TaskStatus.archived),
    );
    await _reload();
    if (mounted) _showUndoSnack('已取出');
  }

  /// 点行进详情（内嵌与列表/甘特同一 TaskDetailPanel）；
  /// 返回 true = 任务已在详情里被删除（本页负责提示与刷新）。
  Future<void> _openDetail(Task task) async {
    final deleted = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => ArchivedTaskDetailPage(task: task)),
    );
    await _reload();
    if (deleted == true && mounted) _showUndoSnack('已删除');
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text('已归档（${_tasks.length}）')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _tasks.isEmpty
              ? Center(
                  child: Text('没有已归档的任务',
                      style: TextStyle(color: cs.onSurfaceVariant)),
                )
              : ListView.builder(
                  itemCount: _tasks.length,
                  itemBuilder: (context, i) {
                    final task = _tasks[i];
                    final progress = _progress[task.id];
                    return TaskTile(
                      task: task,
                      archived: true,
                      progress:
                          (progress != null && progress.$2 > 0) ? progress : null,
                      onTap: () => _openDetail(task),
                      onUnarchive: () => _unarchive(task),
                    );
                  },
                ),
    );
  }
}

/// 已归档任务详情（2026-12）：复用 TaskDetailPanel（与列表/甘特同一面板），
/// 右上角编辑图标进编辑器；删除走快照 + 撤销注册，pop(true) 由列表页提示。
class ArchivedTaskDetailPage extends StatefulWidget {
  final Task task;

  const ArchivedTaskDetailPage({super.key, required this.task});

  @override
  State<ArchivedTaskDetailPage> createState() =>
      _ArchivedTaskDetailPageState();
}

class _ArchivedTaskDetailPageState extends State<ArchivedTaskDetailPage> {
  late Task _task = widget.task;

  Future<void> _edit() async {
    final result = await showTaskEditor(context, existing: _task);
    if (result == null || !mounted) return;
    final db = AppDatabase.instance;
    if (result.deleted) {
      // 删除前快照锚点行 + 依赖边（v18），撤销时整体复原。
      final snapshot = await db.snapshotTaskDeletion([_task.id]);
      await db.deleteTasks([_task.id]);
      UndoService.instance.register(
        label: '已删除',
        undo: () async {
          await db.insertTask(_task);
          await db.restoreTaskDeletionSnapshot(snapshot);
        },
      );
      if (!mounted) return;
      Navigator.of(context).pop(true);
      return;
    }
    if (result.task != null) {
      await db.updateTask(result.task!);
      setState(() => _task = result.task!);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(_task.title)),
      body: SingleChildScrollView(
        child: TaskDetailPanel(
          key: ValueKey(_task.id),
          task: _task,
          onEdit: _edit,
        ),
      ),
    );
  }
}
