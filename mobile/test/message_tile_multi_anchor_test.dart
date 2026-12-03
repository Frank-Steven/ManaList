import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:msgrepo_mobile/models/message.dart';
import 'package:msgrepo_mobile/ui/messages/message_widgets.dart';

/// 2026-12（用户定稿）：消息条左侧圆圈标记删除，关联任务改为左下角
/// 横排色点（一个任务一个圆点，颜色 = 任务优先级）。数据来自 task_anchors
/// （消息页 _linkedTaskPriorities，按锚点顺序逐任务解析优先级）。
void main() {
  Message msg() => const Message(
        id: 'm1',
        packageName: 'pkg',
        title: '课代表通知',
        body: '交作业，另外记得预约体检',
        postedAt: 0,
        captureType: 'notification',
        contentHash: 'h1',
        createdAt: 0,
      );

  Widget host(MessageTile tile) => MaterialApp(home: Scaffold(body: tile));

  testWidgets('2 个关联任务 → 横排 2 个色点', (tester) async {
    await tester.pumpWidget(host(MessageTile(
      message: msg(),
      linkedTaskPriorities: const ['important', 'normal'],
      actions: const [],
    )));
    expect(find.byKey(const ValueKey('linked-task-dot')), findsNWidgets(2),
        reason: '一个任务一个圆点');
  });

  testWidgets('1 个关联任务 → 1 个色点', (tester) async {
    await tester.pumpWidget(host(MessageTile(
      message: msg(),
      linkedTaskPriorities: const ['important'],
      actions: const [],
    )));
    expect(find.byKey(const ValueKey('linked-task-dot')), findsOneWidget);
  });

  testWidgets('无关联任务 → 不渲染点行；左侧圆圈已删除', (tester) async {
    await tester.pumpWidget(host(MessageTile(
      message: msg(),
      actions: const [],
    )));
    expect(find.byKey(const ValueKey('linked-task-dots')), findsNothing);
    expect(find.byKey(const ValueKey('linked-task-dot')), findsNothing);
  });

  testWidgets('超过 8 个任务：只显示 8 个圆点 + 「+N」', (tester) async {
    await tester.pumpWidget(host(MessageTile(
      message: msg(),
      linkedTaskPriorities: const [
        'normal', 'normal', 'normal', 'normal', 'normal',
        'normal', 'normal', 'normal', 'normal', 'normal',
      ],
      actions: const [],
    )));
    expect(find.byKey(const ValueKey('linked-task-dot')), findsNWidgets(8));
    expect(find.text('+2'), findsOneWidget);
  });

  testWidgets('全部完成 → 圆点降灰（outline），不再按优先级着色', (tester) async {
    await tester.pumpWidget(host(MessageTile(
      message: msg(),
      linkedTaskDone: true,
      linkedTaskPriorities: const ['important', 'minor'],
      actions: const [],
    )));
    final dots = tester
        .widgetList<Container>(find.byKey(const ValueKey('linked-task-dot')));
    expect(dots, hasLength(2));
    // 直接从树上取 colorScheme，避免本地构造与主题不一致
    final cs = Theme.of(tester.element(
            find.byKey(const ValueKey('linked-task-dots'))))
        .colorScheme;
    for (final d in dots) {
      final deco = d.decoration! as BoxDecoration;
      expect(deco.color, cs.outline, reason: '全部完成时圆点统一降灰');
    }
  });
}
