import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:msgrepo_mobile/models/task.dart';
import 'package:msgrepo_mobile/services/app_ui_state.dart';
import 'package:msgrepo_mobile/services/database.dart';
import 'package:msgrepo_mobile/ui/tasks/task_detail_panel.dart';
import 'package:msgrepo_mobile/ui/tasks/task_list_view.dart';
import 'package:msgrepo_mobile/ui/tasks/task_schedule_view.dart';
import 'package:msgrepo_mobile/ui/tasks/task_tile.dart';
import 'package:msgrepo_mobile/ui/tasks/tasks_page.dart';
import 'package:msgrepo_mobile/ui/tasks/views/month_view.dart';
import 'package:msgrepo_mobile/ui/tasks/views/week_view.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'task_anchors_test.dart' show createBaseTables;

/// 周视图组件级回归（阶段 A+B）：
/// - WeekView 固定周渲染/几何/语义/点选/长按/切周/空态（纯组件，不接 DB）；
/// - TaskScheduleView(granularity:4) 宿主过滤/默认面板 B 40dp/选中展开 A/
///   再点进详情/空白取消回 B/切周保留滚动/现在回本周；
/// - TasksPage 六页签（在 tasks_page_yearly_test 中另测）、旧 mode 迁移端到端、
///   360dp 宽 + 1.3 字号不溢出（文末）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  final appDb = AppDatabase.instance;

  DateTime d(int day, [int h = 0, int m = 0]) =>
      DateTime(2026, 12, day, h, m);
  int ms(DateTime dt) => dt.millisecondsSinceEpoch;
  final fixedWeekStart = DateTime(2026, 12, 21); // 周一

  Task task(
    String id,
    String title, {
    DateTime? start,
    DateTime? end,
    String kind = TaskKind.range,
    String status = TaskStatus.active,
    String priority = TaskPriority.normal,
    String? description,
  }) =>
      Task(
        id: id,
        title: title,
        description: description,
        kind: kind,
        startAt: start?.millisecondsSinceEpoch,
        endAt: end?.millisecondsSinceEpoch,
        priority: priority,
        status: status,
        createdAt: 0,
        updatedAt: 0,
      );

  List<Task> weekFixture() => [
        task('t1', '项目周会',
            start: d(21, 9), end: d(21, 10, 30),
            priority: TaskPriority.important),
        task('t2', '需求评审', start: d(21, 9, 30), end: d(21, 11)),
        task('t3', '提交报销单',
            start: d(21, 14), kind: TaskKind.point,
            priority: TaskPriority.minor),
        task('t4', '值班', start: d(22, 23, 30), end: d(23, 0, 30)),
        task('t5', '夜间发布', start: d(24, 20), end: d(25, 8)),
        task('t6', '出差', start: d(26, 9), end: d(28, 18)),
        task('t7', '写周报',
            start: d(22, 8), end: d(22, 9), status: TaskStatus.done),
      ];

  Future<void> settle(WidgetTester tester, [int times = 10]) async {
    for (var i = 0; i < times; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 30));
      await tester.pump(const Duration(milliseconds: 60));
    }
    await tester.pump();
  }

  // =======================================================================
  // 1) WeekView 纯组件
  // =======================================================================

  testWidgets('WeekView 固定周：表头/时间轴/7列块 + 跨日切段/point/完成态几何', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: _WeekHarness(tasks: weekFixture(), initialWeek: fixedWeekStart),
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));

    for (final wd in ['周一', '周二', '周三', '周四', '周五', '周六', '周日']) {
      expect(find.text(wd), findsOneWidget, reason: '表头含 $wd');
    }
    for (final day in [21, 22, 23, 24, 25, 26, 27]) {
      expect(find.text('$day'), findsOneWidget, reason: '表头日期号 $day');
    }
    expect(find.text('00:00'), findsOneWidget, reason: '时间轴 00:00');
    expect(find.text('24:00'), findsOneWidget, reason: '时间轴底边 24:00');

    final weekRect = tester.getRect(find.byType(WeekView));
    final state = tester.state<WeekViewState>(find.byType(WeekView));
    // 周一 09:00–10:30 与 09:30–11:00 两栏并排（n=2），各宽 colW/2 - 2。
    final colW = (weekRect.width - 44) / 7;
    final r1 = tester.getRect(find.byKey(const ValueKey('week-block-t1-0')));
    final r2 = tester.getRect(find.byKey(const ValueKey('week-block-t2-0')));
    expect(r1.height, closeTo(84, 0.01));
    expect(r1.width, closeTo(colW / 2 - 2, 0.01));
    expect(r2.width, closeTo(colW / 2 - 2, 0.01));
    expect(r1.left - weekRect.left, closeTo(44 + 1, 0.01));
    expect(r2.left - weekRect.left, closeTo(44 + colW / 2 + 1, 0.01));
    expect(r2.left - r1.right, greaterThanOrEqualTo(1.9), reason: '两栏水平间隙约 2dp');
    // 纵向时刻映射：09:00 → 9*56=504dp（相对内容顶）。
    final contentTop1 = r1.top - weekRect.top - 44 + state.scrollOffset;
    expect(contentTop1, closeTo(9 * 56, 0.5));

    // 单任务 point 高 34dp；整宽 = colW - 2。
    final r3 = tester.getRect(find.byKey(const ValueKey('week-block-t3-0')));
    expect(r3.height, closeTo(34, 0.01));
    expect(r3.width, closeTo(colW - 2, 0.01));

    // 跨午夜：Tue 23:30–24:00 与 Wed 00:00–00:30 各 28dp，两条块。
    final r4a = tester.getRect(find.byKey(const ValueKey('week-block-t4-1')));
    final r4b = tester.getRect(find.byKey(const ValueKey('week-block-t4-2')));
    expect(r4a.height, closeTo(28, 0.01));
    expect(r4b.height, closeTo(28, 0.01));
    expect(r4b.left - r4a.left, closeTo(colW, 0.01), reason: '跨午夜切到相邻日列');

    // 20:00→次日 08:00：周四 4h=224dp，周五 8h=448dp。
    expect(
        tester.getRect(find.byKey(const ValueKey('week-block-t5-3'))).height,
        closeTo(224, 0.01));
    expect(
        tester.getRect(find.byKey(const ValueKey('week-block-t5-4'))).height,
        closeTo(448, 0.01));

    // 跨周出差：周六 09:00–24:00 840dp + 周日全天 1344dp。
    final r6a = tester.getRect(find.byKey(const ValueKey('week-block-t6-5')));
    final r6b = tester.getRect(find.byKey(const ValueKey('week-block-t6-6')));
    expect(r6a.height, closeTo(840, 0.01));
    expect(r6b.height, closeTo(1344, 0.01));
    expect(find.byKey(const ValueKey('week-block-t6-0')), findsNothing,
        reason: '下周一续段不在本周网格');

    // 完成态：整块 Opacity 0.38 + 标题删除线。
    final doneBlock = find.byKey(const ValueKey('week-block-t7-1'));
    final opacity = tester.widgetList<Opacity>(
        find.ancestor(of: doneBlock, matching: find.byType(Opacity)));
    expect(opacity.any((o) => (o.opacity - 0.38).abs() < 1e-9), isTrue);
    final doneTitle = tester.widget<Text>(
        find.descendant(of: doneBlock, matching: find.text('写周报')));
    expect(doneTitle.style?.decoration, TextDecoration.lineThrough);

    expect(tester.takeException(), isNull);
  });

  testWidgets('WeekView 语义：整标题 + taskTimeSummary + 续上日/续次日，button/selected 标记',
      (tester) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: _WeekHarness(tasks: weekFixture(), initialWeek: fixedWeekStart),
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));

    final duty = find.byKey(const ValueKey('week-block-t4-2'));
    final node = tester.getSemantics(duty);
    expect(node.label, contains('值班'));
    expect(node.label, contains('续上日'));
    expect(node.label, isNot(contains('续次日')),
        reason: '00:00–00:30 续上日到本日、非续次日');
    expect(node.flagsCollection.isButton, isTrue);

    final trip = tester.getSemantics(find.byKey(const ValueKey('week-block-t6-6')));
    expect(trip.label, contains('出差'));
    expect(trip.label, contains('续上日'));
    expect(trip.label, contains('续次日'));

    final first = tester.getSemantics(find.byKey(const ValueKey('week-block-t1-0')));
    expect(first.label, contains('项目周会'));
    expect(first.flagsCollection.isSelected, Tristate.isFalse);

    // 选中后 selected 语义标记随 rebuild 更新。
    await tester.ensureVisible(find.byKey(const ValueKey('week-block-t1-0')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('week-block-t1-0')));
    await tester.pump();
    final after = tester.getSemantics(find.byKey(const ValueKey('week-block-t1-0')));
    expect(after.flagsCollection.isSelected, Tristate.isTrue);
    handle.dispose();
  });

  testWidgets('WeekView 点选/再点详情/空白取消/空白轻提示/长按空白 seed（500ms 默认）',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: _WeekHarness(tasks: weekFixture(), initialWeek: fixedWeekStart),
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    final harness = tester.state<_WeekHarnessState>(find.byType(_WeekHarness));
    final weekState = tester.state<WeekViewState>(find.byType(WeekView));
    final weekRect = tester.getRect(find.byType(WeekView));
    final colW = (weekRect.width - 44) / 7;

    final t1 = find.byKey(const ValueKey('week-block-t1-0'));
    await tester.ensureVisible(t1);
    await tester.pump();
    await tester.tap(t1);
    await tester.pump();
    expect(harness.selectedId, 't1');
    expect(harness.detailId, isNull);

    await tester.tap(t1);
    await tester.pump();
    expect(harness.detailId, 't1', reason: '再点已选块 → 详情');
    expect(harness.selectedId, 't1', reason: '详情仍保持选中');

    // 周三列仅 00:00–00:30 有块；视口内 y=40 处为空白。
    Offset blankPoint() => Offset(weekRect.left + 44 + colW * 2.5,
        weekRect.top + 44 + 40);
    await tester.tapAt(blankPoint());
    await tester.pump();
    expect(harness.selectedId, isNull, reason: '点空白取消选中');

    // 无选中时点空白不发选中、只首次轻提示。
    await tester.tapAt(blankPoint());
    await tester.pump();
    expect(harness.selectedId, isNull);
    expect(find.text('长按空白格可新建'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    await tester.pump();

    // 长按空白：seedStartAt 按列 + 15 分钟对齐（内容坐标需加滚动偏移）。
    await tester.ensureVisible(t1);
    await tester.pump();
    final point = blankPoint();
    final contentY = point.dy - (weekRect.top + 44) + weekState.scrollOffset;
    final expectedSeed = weekBlankSeedStartMs(
        fixedWeekStart, 2, contentY / kWeekHourHeight * 60);
    await tester.longPressAt(point);
    await tester.pump();
    expect(harness.seedCount, 1);
    expect(harness.seedStartMs, expectedSeed);
    expect(harness.selectedId, isNull);
    final sd = DateTime.fromMillisecondsSinceEpoch(harness.seedStartMs!);
    expect(sd.weekday, DateTime.wednesday);
    expect(sd.minute % 15, 0);
    expect(sd.second, 0);

    // 长按任务块不触发空白新建、也不选中。
    await tester.longPressAt(tester.getCenter(t1));
    await tester.pump();
    expect(harness.seedCount, 1, reason: '长按块不新建');
    expect(harness.selectedId, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('WeekView 切周：整周窗口/中心回调、保留纵向滚动；scrollToNow 回本周并定位',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: _WeekHarness(tasks: weekFixture(), initialWeek: fixedWeekStart),
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    final harness = tester.state<_WeekHarnessState>(find.byType(_WeekHarness));
    final state = tester.state<WeekViewState>(find.byType(WeekView));
    expect(harness.center, fixedWeekStart);
    expect(harness.windowStartMs, ms(fixedWeekStart));
    expect(harness.windowEndMs, ms(addLocalDays(fixedWeekStart, 7)));
    final beforeOffset = state.scrollOffset;

    final nextWs = addLocalDays(fixedWeekStart, 7);
    state.scrollTo(nextWs, animated: true, keepScroll: true);
    await tester.pump();
    expect(harness.center, nextWs);
    expect(harness.windowStartMs, ms(nextWs));
    expect(harness.windowEndMs, ms(addLocalDays(nextWs, 7)));
    expect(state.scrollOffset, closeTo(beforeOffset, 0.01),
        reason: '切周保留纵向滚动位置');
    expect(find.text('28'), findsOneWidget, reason: '下一周表头 28 日');
    expect(find.text('21'), findsNothing);

    state.scrollToNow();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    final now = DateTime.now();
    final currentWs = weekStartFor(now);
    expect(harness.center, currentWs);
    expect(harness.windowStartMs, ms(currentWs));
    final weekH = tester.getSize(find.byType(WeekView)).height - 44;
    final expected = ((now.hour * 60 + now.minute) / 60 * 56 - weekH * 0.6)
        .clamp(0.0, kWeekGridHeight - weekH);
    expect(state.scrollOffset, closeTo(expected, 2.0),
        reason: '当前时刻位于视口 60% 处（或夹到边界）');
    await tester.pump(const Duration(seconds: 2)); // 脉冲 1.5s 收尾
    expect(tester.takeException(), isNull);
  });

  testWidgets('WeekView 空周：非当前周「该周暂无任务」→ 切回本周「本周暂无任务」，表头/时间轴保留（长按仍可用）',
      (tester) async {
    final currentWeekStart = weekStartFor(DateTime.now());
    final lastWeekStart = addLocalDays(currentWeekStart, -7);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: _WeekHarness(tasks: const [], initialWeek: lastWeekStart),
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(isCurrentWeek(lastWeekStart), isFalse,
        reason: '上周必须确定性为非当前周');
    expect(find.text('该周暂无任务'), findsOneWidget);
    expect(find.text('本周暂无任务'), findsNothing);
    expect(find.text('长按空白格新建'), findsOneWidget);
    for (final wd in ['周一', '周二', '周三', '周四', '周五', '周六', '周日']) {
      expect(find.text(wd), findsOneWidget);
    }
    expect(find.text('00:00'), findsOneWidget);
    expect(find.text('24:00'), findsOneWidget);

    // 切回当前自然周：空态第一行文案变为「本周暂无任务」（确定性覆盖当前周）。
    tester
        .state<WeekViewState>(find.byType(WeekView))
        .scrollTo(currentWeekStart, keepScroll: true);
    await tester.pump();
    expect(find.text('本周暂无任务'), findsOneWidget);
    expect(find.text('该周暂无任务'), findsNothing);
    expect(find.text('长按空白格新建'), findsOneWidget);

    final harness = tester.state<_WeekHarnessState>(find.byType(_WeekHarness));
    final rect = tester.getRect(find.byType(WeekView));
    final colW = (rect.width - 44) / 7;
    await tester.longPressAt(
        Offset(rect.left + 44 + colW * 3.5, rect.top + 44 + 200));
    await tester.pump();
    expect(harness.seedCount, 1, reason: '空周的 IgnorePointer 空态不拦截长按');
    final seed = DateTime.fromMillisecondsSinceEpoch(harness.seedStartMs!);
    expect(seed.weekday, DateTime.thursday);
    expect(seed.minute % 15, 0);
    expect(tester.takeException(), isNull);
  });

  // =======================================================================
  // 2) TaskScheduleView(granularity:4) 宿主（内存 DB）
  // =======================================================================

  List<Task> hostFixture(DateTime now) {
    final today = DateTime(now.year, now.month, now.day);
    final monday = weekStartFor(today);
    final startHour = (now.hour - 1).clamp(0, 22);
    final pointHour = (now.hour + 2).clamp(0, 23);
    return [
      task('active_today', '今日主线',
          start: DateTime(today.year, today.month, today.day, startHour),
          end: DateTime(today.year, today.month, today.day, startHour + 1)),
      task('point_today', '今日节点',
          start: DateTime(today.year, today.month, today.day, pointHour),
          kind: TaskKind.point),
      task('done_today', '已完成项',
          start: DateTime(today.year, today.month, today.day, 5),
          end: DateTime(today.year, today.month, today.day, 6),
          status: TaskStatus.done),
      task('arch_today', '已归档项',
          start: DateTime(today.year, today.month, today.day, 4),
          end: DateTime(today.year, today.month, today.day, 4, 30),
          status: TaskStatus.archived),
      task('untimed', '不定时项', kind: TaskKind.point),
      task('crossday', '跨午夜',
          start: DateTime(monday.year, monday.month, monday.day, 23),
          end: DateTime(monday.year, monday.month, monday.day + 1, 0, 30)),
      task('multiday', '多日出差',
          start: DateTime(monday.year, monday.month, monday.day + 3, 9),
          end: DateTime(monday.year, monday.month, monday.day + 5, 18)),
      task('next_week', '下周任务',
          start: DateTime(monday.year, monday.month, monday.day + 7),
          end: DateTime(monday.year, monday.month, monday.day + 7, 1)),
      task('prev_week', '上周任务',
          start: DateTime(monday.year, monday.month, monday.day - 1, 10),
          end: DateTime(monday.year, monday.month, monday.day - 1, 11)),
    ];
  }

  Future<void> runWithDb(WidgetTester tester, List<Task> fixtures,
      Future<void> Function() body) async {
    await tester.runAsync(() async {
      final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      await createBaseTables(db);
      appDb.debugAttachDatabase(db);
      for (final t in fixtures) {
        await db.insert('tasks', t.toRow());
      }
      try {
        await body();
      } finally {
        appDb.debugDetachDatabase();
        await db.close();
      }
    });
  }

  String weekRangeLabel(DateTime monday) {
    final sunday = addLocalDays(monday, 6);
    return '${monday.month}月${monday.day}日 – ${sunday.month}月${sunday.day}日';
  }

  testWidgets('宿主周过滤：active/done/跨日/多日纳入，archived/不定时/周外不进网格', (tester) async {
    final now = DateTime.now();
    final monday = weekStartFor(now);
    await runWithDb(tester, hostFixture(now), () async {
      await tester.pumpWidget(const MaterialApp(
          home: Scaffold(body: TaskScheduleView(granularity: 4))));
      await settle(tester);

      expect(find.byType(WeekView), findsOneWidget);
      expect(
          tester
              .widget<TaskScheduleView>(find.byType(TaskScheduleView))
              .granularity,
          4);
      final week = tester.widget<WeekView>(find.byType(WeekView));
      expect(week.tasks.map((t) => t.id).toSet(),
          {'active_today', 'point_today', 'done_today', 'crossday', 'multiday'},
          reason: '周网格按周内实际重叠、active/done；排除 archived/不定时/周外');

      // 周标题 = 日期范围 + 本周徽标
      expect(find.text(formatWeekRange(monday)), findsOneWidget);
      expect(find.text('本周'), findsOneWidget);

      // 默认面板 B：收起 40dp（只有标题行，不渲染 TaskTile）
      expect(find.byType(TaskTile), findsNothing);
      expect(find.text('任务'), findsOneWidget);
      expect(find.text('6'), findsOneWidget, reason: '底部计数含 archived：网格 5 条 + archived 1 条');
      expect(find.text(weekRangeLabel(monday)), findsNothing,
          reason: '周视图收起态隐藏右侧周范围文字');
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('宿主播：默认 B 高 40dp；点块展开 A（45%）；再点进详情；空白取消回 B',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(400, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final now = DateTime.now();
    final todayIdx = DateTime(now.year, now.month, now.day).weekday - 1;
    await runWithDb(tester, hostFixture(now), () async {
      await tester.pumpWidget(const MaterialApp(
          home: Scaffold(body: TaskScheduleView(granularity: 4))));
      await settle(tester);

      final fullHeight = tester.getSize(find.byType(TaskScheduleView)).height;
      expect(fullHeight, 800);
      // 周期头 48 + Divider 1 + 收起面板 40 → WeekView 高 711。
      expect(tester.getSize(find.byType(WeekView)).height, closeTo(800 - 49 - 40, 1.0),
          reason: '默认面板 B = 40dp 收起态');

      // 点任务块：选中 → 面板自动展开 A（45%）。
      final blockKey = ValueKey('week-block-active_today-$todayIdx');
      final block = find.byKey(blockKey);
      await tester.ensureVisible(block);
      await tester.pump();
      await tester.tap(block);
      await tester.pump();
      await settle(tester, 5);
      await tester.pump(const Duration(milliseconds: 250));
      expect(tester.widget<WeekView>(find.byType(WeekView)).selectedTaskId,
          'active_today');
      expect(find.byType(TaskDetailPanel), findsNothing);
      expect(find.byType(TaskTile), findsWidgets, reason: '面板展开显示任务列表');
      const expandedH = 800 - 49;
      expect(tester.getSize(find.byType(WeekView)).height,
          closeTo(expandedH * 0.55, 1.5),
          reason: '面板展开到 45% → 网格占 55%');

      // 再点已选块：直接进详情（保留选中、面板仍展开）。
      await tester.ensureVisible(block);
      await tester.pump();
      await tester.tap(block);
      await tester.pump();
      expect(find.byType(TaskDetailPanel), findsOneWidget);
      expect(tester.widget<WeekView>(find.byType(WeekView)).selectedTaskId,
          'active_today');
      // 让详情面板初始化依赖查询在 DB 仍附着时完成（否则 runWithDb 先 detach）。
      await settle(tester, 8);

      // 点空白（无任务列）：取消选中 → 面板回默认 B 40dp。
      final blankDay = todayIdx == 2 ? 6 : 2; // 周三/周日恒无 fixture 任务
      expect(blankDay == 2 || blankDay == 6, isTrue);
      final rect = tester.getRect(find.byType(WeekView));
      final colW = (rect.width - 44) / 7;
      final blankPoint = Offset(
          rect.left + 44 + colW * (blankDay + 0.5), rect.top + 44 + 30);
      await tester.tapAt(blankPoint);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(tester.widget<WeekView>(find.byType(WeekView)).selectedTaskId, isNull);
      expect(find.byType(TaskDetailPanel), findsNothing);
      expect(find.byType(TaskTile), findsNothing);
      expect(tester.getSize(find.byType(WeekView)).height,
          closeTo(800 - 49 - 40, 1.0),
          reason: '取消选中回默认 B 40dp');
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('宿主面板展开（点标题行）：列表含 archived/排除不定时；周范围文字展开时出现', (tester) async {
    final now = DateTime.now();
    final monday = weekStartFor(now);
    await runWithDb(tester, hostFixture(now), () async {
      await tester.pumpWidget(const MaterialApp(
          home: Scaffold(body: TaskScheduleView(granularity: 4))));
      await settle(tester);
      expect(find.text(weekRangeLabel(monday)), findsNothing);

      await tester.tap(find.text('任务'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      await settle(tester, 4);
      expect(find.text(weekRangeLabel(monday)), findsOneWidget,
          reason: '展开后标题行才显示周范围文字');
      expect(find.byType(TaskTile), findsWidgets);
      expect(find.text('不定时项'), findsNothing, reason: '不定时任务不进周列表');

      final archived = find.text('已归档项');
      if (archived.evaluate().isEmpty) {
        await tester.scrollUntilVisible(archived, 120,
            scrollable: find.byType(Scrollable).last);
        await tester.pump();
      }
      expect(archived, findsOneWidget, reason: 'archived 垫底仍在周底部列表');
      expect(
          find.descendant(
              of: find.byType(TaskTile), matching: find.text('已完成项')),
          findsOneWidget);
      expect(find.text('任务'), findsOneWidget);
      expect(find.text('6'), findsOneWidget, reason: 'active/done/archived 共 6 条（不含不定时）');

      // 再点标题行 → 收起 40dp（周范围文字再次隐藏、不渲染 TaskTile）。
      await tester.tap(find.text('任务'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byType(TaskTile), findsNothing);
      expect(find.text(weekRangeLabel(monday)), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('宿主切周：标题更新/保留滚动/清除不可见选中；goNow 回本周并回默认 B',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(400, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final now = DateTime.now();
    final monday = weekStartFor(now);
    final todayIdx =
        DateTime(now.year, now.month, now.day).weekday - 1;
    await runWithDb(tester, hostFixture(now), () async {
      await tester.pumpWidget(const MaterialApp(
          home: Scaffold(body: TaskScheduleView(granularity: 4))));
      await settle(tester);
      final weekState = tester.state<WeekViewState>(find.byType(WeekView));

      // 选中今日任务（展开 A）。
      final block = find.byKey(ValueKey('week-block-active_today-$todayIdx'));
      await tester.ensureVisible(block);
      await tester.pump();
      await tester.tap(block);
      await tester.pump();
      await settle(tester, 5);
      await tester.pump(const Duration(milliseconds: 250));
      expect(tester.widget<WeekView>(find.byType(WeekView)).selectedTaskId,
          'active_today');
      final offsetBeforeShift = weekState.scrollOffset;

      await tester.tap(find.byTooltip('下一期'));
      await tester.pump();
      await settle(tester, 6);
      await tester.pump(const Duration(milliseconds: 250));
      final nextWs = addLocalDays(monday, 7);
      expect(find.text(formatWeekRange(nextWs)), findsOneWidget);
      expect(tester.widget<WeekView>(find.byType(WeekView)).selectedTaskId,
          isNull,
          reason: '选中任务不在新周 → 取消选中');
      expect(find.byType(TaskDetailPanel), findsNothing);
      expect(weekState.scrollOffset, closeTo(offsetBeforeShift, 0.01),
          reason: '切周保留纵向滚动');

      tester.state<TaskScheduleViewState>(find.byType(TaskScheduleView)).goNow();
      await tester.pump();
      await settle(tester, 8);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text(formatWeekRange(monday)), findsOneWidget);
      expect(tester.widget<WeekView>(find.byType(WeekView)).selectedTaskId,
          isNull);
      expect(tester.getSize(find.byType(WeekView)).height,
          closeTo(800 - 49 - 40, 1.0),
          reason: 'goNow 回默认 B 40dp');
      await tester.pump(const Duration(seconds: 2)); // 脉冲 1.5s 收尾
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('宿主空周：网格空态 + 底部 任务 0，展开显示 无', (tester) async {
    await runWithDb(tester, const [], () async {
      await tester.pumpWidget(const MaterialApp(
          home: Scaffold(body: TaskScheduleView(granularity: 4))));
      await settle(tester);
      // 宿主空周默认落在当前自然周（WeekView initialWeek=null → now）→ 本周文案。
      expect(find.text('本周'), findsOneWidget, reason: '期标题「本周」徽标确认当前周');
      expect(find.text('本周暂无任务'), findsOneWidget);
      expect(find.text('该周暂无任务'), findsNothing);
      expect(find.text('长按空白格新建'), findsOneWidget);
      expect(find.text('任务'), findsOneWidget);
      expect(find.text('0'), findsOneWidget);
      await tester.tap(find.text('任务'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('无'), findsOneWidget);
      expect(find.byType(TaskTile), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('旧 mode 2（月）迁移端到端：restore 后 TasksPage 打开月视图，不误落周视图',
      (tester) async {
    SharedPreferences.setMockInitialValues({
      AppUiState.tasksViewModePrefsKey: 2,
    });
    await AppUiState.instance.restore();
    addTearDown(() async {
      SharedPreferences.setMockInitialValues({});
      AppUiState.instance.setTasksViewMode(0);
      await Future<void>.delayed(Duration.zero);
    });
    expect(AppUiState.instance.tasksViewMode, 3, reason: '旧 2=月 → 新 3=月');
    await runWithDb(tester, const [], () async {
      await tester.pumpWidget(const MaterialApp(home: TasksPage()));
      await settle(tester);
      expect(find.byType(TaskScheduleView), findsOneWidget);
      expect(
          tester
              .widget<TaskScheduleView>(find.byType(TaskScheduleView))
              .granularity,
          2,
          reason: '新 mode 3=月 → granularity 2');
      expect(find.byType(MonthView), findsOneWidget);
      expect(find.byType(WeekView), findsNothing);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getInt(AppUiState.tasksViewModeV2PrefsKey), 3);
      expect(prefs.getInt(AppUiState.tasksViewModePrefsKey), 2);
    });
  });

  testWidgets('360dp + 1.3 字号：页签真实不裁切/等分 60dp/两端可点；轴标签 FittedBox 缩放不越界',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    SharedPreferences.setMockInitialValues({});
    AppUiState.instance.setTasksViewMode(0);
    // testWidgets 是 FakeAsync 区：用 pump 推进零时长 timer（不能用 Future.delayed）。
    await tester.pump(const Duration(milliseconds: 1));
    await runWithDb(tester, const [], () async {
      await tester.pumpWidget(MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: const TextScaler.linear(1.3)),
          child: child!,
        ),
        home: const TasksPage(),
      ));
      await settle(tester);
      expect(tester.takeException(), isNull);
      final switcher = find.byWidgetPredicate(
          (w) => w is TabBar && w.tabs.length == 6);
      Finder tabLabel(String label) =>
          find.descendant(of: switcher, matching: find.text(label));
      const labels = ['列表', '日', '周', '月', '年', '年度'];
      final tabCount = labels.length;
      final tabs = find.byType(Tab);
      expect(tabs, findsNWidgets(tabCount));
      // 真实不裁切：RenderParagraph 实际宽必须 ≥ 自然固有宽；
      // 修复前默认 labelPadding 16（可用 28dp），1.3 下 2 汉字自然宽 ~36.4dp，必失败。
      expectTabLabelsNotClipped(tester, switcher, labels);
      expect(tester.widget<TabBar>(switcher).labelPadding,
          const EdgeInsets.symmetric(horizontal: 2),
          reason: '页签文字可用宽 = 60 - 2×2 = 56dp');
      final centers = [
        for (var i = 0; i < tabCount; i++) tester.getCenter(tabs.at(i)).dx
      ];
      expect(centers.first, closeTo(30, 0.6), reason: '首格中心 = 60/2');
      for (var i = 1; i < tabCount; i++) {
        expect(centers[i] - centers[i - 1], closeTo(60, 0.6),
            reason: '六页签等分 60dp/项');
      }

      // 点击六等分槽的最右/最左格中心：labelPadding 不改变点击槽与等分。
      final barRect = tester.getRect(switcher);
      Offset tabCenter(int i) => Offset(
          barRect.left + (i + 0.5) * barRect.width / tabCount, barRect.center.dy);
      await tester.tapAt(tabCenter(5));
      await settle(tester, 25);
      expect(find.byType(TaskScheduleView), findsOneWidget);
      expect(
          tester
              .widget<TaskScheduleView>(find.byType(TaskScheduleView))
              .granularity,
          0,
          reason: '最右「年度」页签可点 → 年度视图');
      expect(find.text('现在'), findsOneWidget);
      await tester.tapAt(tabCenter(0));
      await settle(tester, 15);
      expect(find.byType(TaskListView), findsOneWidget,
          reason: '最左「列表」页签可点');
      expect(find.text('现在'), findsNothing);

      // 周视图：25 个轴标签（00:00..24:00）均有 FittedBox(scaleDown)，
      // 1.3 Ahem 自然宽 78dp → 实际缩到 38dp 内且文本仍完整 HH:mm。
      await tester.tap(tabLabel('周'));
      await settle(tester, 40);
      expect(find.byType(WeekView), findsOneWidget);
      for (final label in labels) {
        expect(tabLabel(label), findsOneWidget, reason: '切周后页签仍在');
      }
      expect(tester.takeException(), isNull);
      final weekRect = tester.getRect(find.byType(WeekView));
      expect(weekRect.width, closeTo(360, 0.01));
      expectAxisLabelsFitted(tester, mustScaleInAhem: true);
      // 44dp 轴宽与 7 列等宽不变：表头周一/周日中心按 colW=(360-44)/7 排布。
      expect(kWeekAxisWidth, 44);
      final colW = (weekRect.width - kWeekAxisWidth) / 7;
      expect(tester.getCenter(find.text('周一')).dx,
          closeTo(weekRect.left + kWeekAxisWidth + colW / 2, 0.6));
      expect(tester.getCenter(find.text('周日')).dx,
          closeTo(weekRect.left + kWeekAxisWidth + colW * 6.5, 0.6));
    });
  });

  testWidgets('360dp + 1.0 字号对照：页签同样不裁切/等分；轴标签有 FittedBox 且文本不越 38dp',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    SharedPreferences.setMockInitialValues({});
    AppUiState.instance.setTasksViewMode(0);
    await tester.pump(const Duration(milliseconds: 1));
    await runWithDb(tester, const [], () async {
      await tester.pumpWidget(const MaterialApp(home: TasksPage()));
      await settle(tester);
      expect(tester.takeException(), isNull);
      final switcher = find.byWidgetPredicate(
          (w) => w is TabBar && w.tabs.length == 6);
      Finder tabLabel(String label) =>
          find.descendant(of: switcher, matching: find.text(label));
      const labels = ['列表', '日', '周', '月', '年', '年度'];
      final tabs = find.byType(Tab);
      expect(tabs, findsNWidgets(labels.length));
      expect(tester.widget<TabBar>(switcher).labelPadding,
          const EdgeInsets.symmetric(horizontal: 2));
      expectTabLabelsNotClipped(tester, switcher, labels);
      final centers = [
        for (var i = 0; i < labels.length; i++)
          tester.getCenter(tabs.at(i)).dx
      ];
      expect(centers.first, closeTo(30, 0.6));
      for (var i = 1; i < labels.length; i++) {
        expect(centers[i] - centers[i - 1], closeTo(60, 0.6),
            reason: '1.0 下六页签仍等分 60dp/项');
      }
      await tester.tap(tabLabel('周'));
      await settle(tester, 40);
      expect(find.byType(WeekView), findsOneWidget);
      expectAxisLabelsFitted(tester, mustScaleInAhem: false);
      expect(tester.takeException(), isNull);
    });
  });
}

/// 页签真实不裁切断言：`TextOverflow.fade` 静默裁切时 RenderParagraph 实际宽会被
/// 约束到 maxWidth（< 自然固有宽），无异常也不报 overflow；必须比较两者。
void expectTabLabelsNotClipped(
    WidgetTester tester, Finder switcher, List<String> labels) {
  for (final label in labels) {
    final finder = find.descendant(of: switcher, matching: find.text(label));
    expect(finder, findsOneWidget, reason: '页签 $label 存在');
    final p = tester.renderObject<RenderParagraph>(finder);
    final natural = p.getMaxIntrinsicWidth(double.infinity);
    expect(p.size.width, greaterThanOrEqualTo(natural - 0.01),
        reason: '$label 被裁切：实际 ${p.size.width} < 自然 $natural');
    expect(p.size.width, lessThanOrEqualTo(56.01),
        reason: '$label 超出 labelPadding 2dp 后的 56dp 可用宽');
  }
}

/// 轴标签断言：25 个标签（00:00..24:00）均包在 FittedBox(scaleDown, centerRight) 中，
/// 外层 Align 在 38dp 文字宽内右对齐；1.3 Ahem 下必须真实缩小且文本完整。
void expectAxisLabelsFitted(WidgetTester tester, {required bool mustScaleInAhem}) {
  final weekRect = tester.getRect(find.byType(WeekView));
  const axisTextWidth = kWeekAxisWidth - 6;
  for (var h = 0; h <= 24; h++) {
    final label = find.byKey(ValueKey('week-axis-$h'));
    expect(label, findsOneWidget, reason: '轴标签 $h 存在');
    final fbFinder =
        find.descendant(of: label, matching: find.byType(FittedBox));
    expect(fbFinder, findsOneWidget, reason: '轴标签 $h 需 FittedBox');
    final fb = tester.widget<FittedBox>(fbFinder);
    expect(fb.fit, BoxFit.scaleDown, reason: '轴标签 $h 用 scaleDown');
    expect(fb.alignment, Alignment.centerRight);
    final alignRect = tester.getRect(label);
    expect(alignRect.left, greaterThanOrEqualTo(weekRect.left - 0.01));
    expect(alignRect.right,
        lessThanOrEqualTo(weekRect.left + axisTextWidth + 0.01),
        reason: '轴标签 $h 外层越出 38dp 文字宽');
    final textFinder = find.descendant(
        of: label,
        matching: find.text('${h.toString().padLeft(2, '0')}:00'));
    expect(textFinder, findsOneWidget, reason: '轴标签 $h 文本必须完整 HH:mm');
    final textRect = tester.getRect(textFinder);
    expect(textRect.left, greaterThanOrEqualTo(weekRect.left - 0.01));
    expect(textRect.right,
        lessThanOrEqualTo(weekRect.left + axisTextWidth + 0.01),
        reason: '轴标签 $h 文本越出 38dp');
    if (mustScaleInAhem) {
      final p = tester.renderObject<RenderParagraph>(textFinder);
      final natural = p.getMaxIntrinsicWidth(double.infinity);
      expect(natural, greaterThan(axisTextWidth),
          reason: '1.3 Ahem 下 $h 自然宽应超 38dp（需要缩放）');
      expect(textRect.width, lessThanOrEqualTo(axisTextWidth + 0.01));
      expect(textRect.width, lessThan(natural - 0.01),
          reason: '1.3 下 FittedBox 必须实际缩小 $h');
    }
  }
}

class _WeekHarness extends StatefulWidget {
  const _WeekHarness({required this.tasks, this.initialWeek});

  final List<Task> tasks;
  final DateTime? initialWeek;

  @override
  State<_WeekHarness> createState() => _WeekHarnessState();
}

class _WeekHarnessState extends State<_WeekHarness> {
  String? selectedId;
  String? detailId;
  int? seedStartMs;
  int seedCount = 0;
  int? windowStartMs;
  int? windowEndMs;
  DateTime? center;

  @override
  Widget build(BuildContext context) {
    return WeekView(
      initialWeek: widget.initialWeek,
      tasks: widget.tasks,
      selectedTaskId: selectedId,
      onTaskSelected: (t) => setState(() => selectedId = t?.id),
      onTaskDetailRequested: (t) => setState(() => detailId = t.id),
      onBlankLongPress: (ms) => setState(() {
        seedStartMs = ms;
        seedCount++;
      }),
      onVisibleWindowChanged: (s, e) => setState(() {
        windowStartMs = s;
        windowEndMs = e;
      }),
      onCenterChanged: (c) => setState(() => center = c),
    );
  }
}