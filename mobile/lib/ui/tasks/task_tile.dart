import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../models/message.dart';
import '../../models/task.dart';
import '../../services/database.dart';
import '../../services/task_scale.dart';
import '../../services/undo_service.dart';
import '../messages/message_widgets.dart';
import '../shared/priority_dot.dart';

/// 勾选完成/取消完成并注册撤销（设计 §3 行内勾选；待办页/日程页底部板块共用）。
/// 有来源消息时联动归档/恢复。
Future<void> toggleTaskDoneWithUndo(
  BuildContext context,
  Task task, {
  required Future<void> Function() onChanged,
}) async {
  final db = AppDatabase.instance;
  final completing = task.status != TaskStatus.done;
  // F3 §3.1-4：任务完成 = 中振；恢复（消极反向）不振
  if (completing) HapticFeedback.mediumImpact();
  final msgId = task.sourceMessageId;
  final oldMsgStatus =
      msgId == null ? null : (await db.getMessageById(msgId))?.status;
  await db.setTaskStatus(
      [task.id], completing ? TaskStatus.done : TaskStatus.active);
  if (msgId != null) {
    await db.updateMessageStatus([msgId],
        completing ? MessageStatus.archived : MessageStatus.processed);
  }
  UndoService.instance.register(
    label: completing ? '已完成' : '已恢复',
    undo: () async {
      await db.setTaskStatus([task.id], task.status);
      if (msgId != null && oldMsgStatus != null) {
        await db.updateMessageStatus([msgId], oldMsgStatus);
      }
    },
  );
  await onChanged();
  if (context.mounted) {
    showUndoSnackBar(context, completing ? '已完成' : '已恢复',
        onUndone: () async => onChanged());
  }
}

String _two(int v) => v.toString().padLeft(2, '0');

String _fmtMs(int ms) {
  final d = DateTime.fromMillisecondsSinceEpoch(ms);
  return '${_two(d.month)}-${_two(d.day)} ${_two(d.hour)}:${_two(d.minute)}';
}

/// 任务时间摘要（MM-dd HH:mm 或 起 → 止），供 TaskTile 与详情面板共用。
String taskTimeSummary(Task task) {
  final s = task.startAt;
  if (s == null) return '—';
  if (task.kind == TaskKind.range && task.endAt != null) {
    return '${_fmtMs(s)} → ${_fmtMs(task.endAt!)}';
  }
  return _fmtMs(s);
}

/// 任务行（设计 §3；待办页/日程页底部板块共用）：行首 = 多选勾选（选择态）+
/// 优先级点；行尾 = 来源/归档按钮 + 完成勾选圆框（2026-11-01
/// 打勾统一移到右边、多选统一移到左边）。中间 = 标题 + 尺度徽标 + 时间摘要。
/// v18：父子任务改为依赖任务后列表平铺，不再有缩进/折叠箭头。
class TaskTile extends StatelessWidget {
  final Task task;
  final bool archived;
  final bool recent;

  /// 阻塞态（2026-12 依赖排序）：有未完成依赖的任务优先级点渲染为灰色
  /// （排在三色之下）；无依赖或依赖已全部完成的任务保持优先级色。
  final bool blocked;

  /// 依赖进度（done, total）（v18 依赖任务）：行尾显示「已完成依赖数/总数」。
  final (int, int)? progress;

  /// 选中态（v2.3：详情面板跳转定位高亮）。
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback? onToggleDone;
  final VoidCallback? onUnarchive;
  final VoidCallback? onShowSource;

  /// 行内归档按钮（v2.6.1：已完成页签行尾）。
  final VoidCallback? onArchive;

  /// 长按（v2.6.1：进入多选模式）。
  final VoidCallback? onLongPress;

  /// 多选模式（v2.6.1）：行尾显示勾选圈，点击 = 增减选择。
  final bool selecting;

  /// 多选模式下本行已选。
  final bool multiSelected;

  const TaskTile({
    super.key,
    required this.task,
    this.archived = false,
    this.recent = false,
    this.blocked = false,
    this.progress,
    this.selected = false,
    required this.onTap,
    this.onToggleDone,
    this.onUnarchive,
    this.onShowSource,
    this.onArchive,
    this.onLongPress,
    this.selecting = false,
    this.multiSelected = false,
  });

  /// 行内尺度徽标（设计 §3）：派生尺度小字 chip。
  Widget _scaleChip(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final scale = deriveTaskScale(task.startAt, task.endAt, kind: task.kind);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        timeScaleLabel(scale),
        style: TextStyle(fontSize: 10, color: scheme.onSurfaceVariant),
      ),
    );
  }

  /// 提醒档位图标；任务不会触发提醒（非 active / 无开始时间 / 时间已过）时为 null。
  IconData? get _remindIcon {
    if (task.status != TaskStatus.active) return null;
    final s = task.startAt;
    if (s == null || s <= DateTime.now().millisecondsSinceEpoch) return null;
    return switch (task.remindKind) {
      TaskRemindKind.sticky => Icons.push_pin_outlined,
      TaskRemindKind.alarm => Icons.alarm,
      _ => Icons.notifications_outlined,
    };
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final done = task.status == TaskStatus.done;
    // 已归档行（2026-12）：调用方标记或任务自身状态都算——标题划线 +
    // 「已归档」灰 chip + 不显示完成勾选（与甘特底部列表的展示口径一致）。
    final archivedRow = archived || task.status == TaskStatus.archived;
    final progressValue = progress;
    return Container(
      color: selected ? scheme.secondaryContainer.withValues(alpha: 0.5) : null,
      child: InkWell(
      onTap: onTap,
      onLongPress: onLongPress,
      child: Padding(
        padding: const EdgeInsets.only(left: 12, right: 12),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              // 多选勾选统一在行首（2026-11-01 与消息/文件区一致）
              if (selecting)
                Padding(
                  padding: const EdgeInsets.only(right: 10),
                  child: Icon(
                    multiSelected
                        ? Icons.check_circle
                        : Icons.radio_button_unchecked,
                    size: 20,
                    color: multiSelected ? scheme.primary : scheme.outline,
                  ),
                ),
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  // 阻塞（有未完成依赖）的任务标灰，排在三色之下（2026-12）
                  color: blocked
                      ? scheme.outline
                      : taskPriorityDotColor(task.priority),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            task.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              decoration: done || archivedRow
                                  ? TextDecoration.lineThrough
                                  : null,
                              color: done ? scheme.onSurfaceVariant : null,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        _scaleChip(context),
                        if (archivedRow) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 5, vertical: 1),
                            decoration: BoxDecoration(
                              color: scheme.surfaceContainerHighest,
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text('已归档',
                                style: TextStyle(
                                    fontSize: 10,
                                    color: scheme.onSurfaceVariant)),
                          ),
                        ],
                        if (recent) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 5, vertical: 1),
                            decoration: BoxDecoration(
                              color: scheme.primaryContainer,
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text('最近',
                                style: TextStyle(
                                    fontSize: 10,
                                    color: scheme.onPrimaryContainer)),
                          ),
                        ],
                      ],
                    ),
                    Row(
                      children: [
                        // 提醒档位小图标（2026-12 用户定稿）：仅 active 且
                        // 开始时间在未来时显示，区分 通知/常驻/闹钟。
                        if (_remindIcon != null) ...[
                          Icon(_remindIcon,
                              size: 13, color: scheme.onSurfaceVariant),
                          const SizedBox(width: 3),
                        ],
                        Flexible(
                          child: Text(
                            taskTimeSummary(task),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context)
                                .textTheme
                                .bodySmall
                                ?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              if (progressValue != null) ...[
                const SizedBox(width: 6),
                Text(
                  '${progressValue.$1}/${progressValue.$2}',
                  style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
                ),
              ],
              if (onShowSource != null)
                IconButton(
                  tooltip: '查看来源消息',
                  visualDensity: VisualDensity.compact,
                  onPressed: onShowSource,
                  icon: Icon(Icons.message_outlined,
                      size: 18, color: scheme.onSurfaceVariant),
                ),
              if (onUnarchive != null)
                IconButton(
                  tooltip: '取出',
                  visualDensity: VisualDensity.compact,
                  onPressed: onUnarchive,
                  icon: Icon(Icons.unarchive_outlined,
                      size: 20, color: scheme.onSurfaceVariant),
                ),
              if (onArchive != null)
                IconButton(
                  tooltip: '归档',
                  visualDensity: VisualDensity.compact,
                  onPressed: onArchive,
                  icon: Icon(Icons.archive_outlined,
                      size: 20, color: scheme.onSurfaceVariant),
                ),
              // 完成勾选统一在行尾（2026-11-01：原在行首，与多选勾选挤在一起）
              if (!archivedRow) ...[
                const SizedBox(width: 4),
                GestureDetector(
                  onTap: onToggleDone,
                  child: Container(
                    width: 22,
                    height: 22,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: done ? scheme.primary : Colors.transparent,
                      border: Border.all(
                        width: 2,
                        color: done ? scheme.primary : scheme.outline,
                      ),
                    ),
                    child: done
                        ? Icon(Icons.check, size: 14, color: scheme.onPrimary)
                        : null,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      ),
    );
  }
}
