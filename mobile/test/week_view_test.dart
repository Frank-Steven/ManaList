import 'package:flutter_test/flutter_test.dart';
import 'package:msgrepo_mobile/models/task.dart';
import 'package:msgrepo_mobile/ui/tasks/views/week_view.dart';

/// 周视图阶段 A+B 纯逻辑：周窗口/标题、周内过滤、跨日切段、重叠分栏、长按 seed。
/// 固定周：2026-12-21（周一）… 2026-12-27（周日）。
void main() {
  DateTime d(int day, [int h = 0, int m = 0]) => DateTime(2026, 12, day, h, m);
  int ms(DateTime dt) => dt.millisecondsSinceEpoch;

  Task task(
    String id, {
    String title = '任务',
    int? start,
    int? end,
    String kind = TaskKind.range,
    String status = TaskStatus.active,
    String priority = TaskPriority.normal,
  }) =>
      Task(
        id: id,
        title: title,
        kind: kind,
        startAt: start,
        endAt: end,
        priority: priority,
        status: status,
        createdAt: 0,
        updatedAt: 0,
      );

  group('周窗口与标题', () {
    test('周一起始，跨月/跨年用本地日历构造', () {
      expect(DateTime(2026, 12, 21).weekday, DateTime.monday);
      expect(weekStartFor(DateTime(2026, 12, 28, 9, 30)),
          DateTime(2026, 12, 28));
      expect(weekStartFor(DateTime(2027, 1, 1, 15)), DateTime(2026, 12, 28));
      expect(weekStartFor(DateTime(2026, 12, 27, 23, 59)),
          DateTime(2026, 12, 21));
      expect(weekEndFor(DateTime(2027, 1, 1)), DateTime(2027, 1, 4));
      expect(addLocalDays(DateTime(2026, 12, 31, 10, 20), 1),
          DateTime(2027, 1, 1, 10, 20));
    });

    test('formatWeekRange：同月/跨月/跨年/非当年；isCurrentWeek 只认本周', () {
      final now = DateTime(2026, 12, 28, 10);
      expect(formatWeekRange(DateTime(2026, 12, 21), now: now),
          '12月21日–12月27日');
      expect(formatWeekRange(DateTime(2026, 11, 30), now: now),
          '11月30日–12月6日');
      expect(formatWeekRange(DateTime(2026, 12, 28), now: now),
          '2026年12月28日–1月3日');
      expect(formatWeekRange(DateTime(2025, 12, 22), now: now),
          '2025年12月22日–12月28日');
      expect(formatWeekRange(DateTime(2027, 1, 4), now: now),
          '2027年1月4日–1月10日');
      expect(isCurrentWeek(DateTime(2026, 12, 28), now: now), isTrue);
      expect(isCurrentWeek(DateTime(2026, 12, 21), now: now), isFalse);
    });

    test('weekClockLabel：24 小时制与 24:00 右端', () {
      expect(weekClockLabel(0), '00:00');
      expect(weekClockLabel(9 * 60 + 5), '09:05');
      expect(weekClockLabel(1440), '24:00');
      expect(weekClockLabel(-5), '00:00');
      expect(weekClockLabel(2000), '24:00');
    });
  });

  group('周内过滤', () {
    test('weekGridTasks：周内重叠全尺度；不含 archived/不定时/周外；含跨周任务', () {
      final ws = DateTime(2026, 12, 21);
      final we = DateTime(2026, 12, 28);
      final wsMs = ms(ws), weMs = ms(we);
      final tasks = [
        task('a', start: ms(d(22, 9)), end: ms(d(22, 10))),
        task('done', start: ms(d(23, 9)), end: ms(d(23, 10)), status: TaskStatus.done),
        task('arch', start: ms(d(22, 9)), end: ms(d(22, 10)), status: TaskStatus.archived),
        task('untimed', kind: TaskKind.point),
        // 跨周整周任务（跨度会让 deriveTaskScale 落到月度/季度等）：周视图不看尺度白名单
        task('longspan', start: ms(DateTime(2026, 12, 1, 9)), end: ms(DateTime(2026, 12, 31, 10))),
        task('fromPrev', start: ms(d(20, 23)), end: ms(d(22, 1))),
        task('toNext', start: ms(d(27, 20)), end: ms(d(30, 8))),
        task('out', start: ms(we), end: ms(d(29, 1))), // 起点恰在右端 → 不重叠
        task('pointEnd', start: ms(we), kind: TaskKind.point),
      ];
      final grid = weekGridTasks(tasks, wsMs, weMs);
      expect(grid.map((t) => t.id).toList(),
          ['a', 'done', 'longspan', 'fromPrev', 'toNext']);
      expect(weekOverlaps(tasks[2], wsMs, weMs), isTrue,
          reason: 'archived 与周有重叠（只是网格排除）');
      expect(weekOverlaps(tasks[3], wsMs, weMs), isFalse);
      expect(weekOverlaps(tasks[7], wsMs, weMs), isFalse);
      expect(weekOverlaps(tasks[8], wsMs, weMs), isFalse);
    });

    test('weekListTasks：含 archived 垫底；active→done→archived；组内 startAt↑；排除不定时', () {
      final ws = DateTime(2026, 12, 21);
      final we = DateTime(2026, 12, 28);
      final tasks = [
        task('z_arch', start: ms(d(21, 8)), end: ms(d(21, 9)), status: TaskStatus.archived),
        task('done', start: ms(d(22, 8)), end: ms(d(22, 9)), status: TaskStatus.done),
        task('b_active', start: ms(d(22, 9)), end: ms(d(22, 10))),
        task('a_active', start: ms(d(21, 9)), end: ms(d(21, 10))),
        task('untimed', kind: TaskKind.point),
        task('c_active', start: ms(d(27, 23)), end: ms(d(28, 1))),
        task('a_arch', start: ms(d(21, 8)), end: ms(d(21, 9)), status: TaskStatus.archived),
      ];
      final list = weekListTasks(tasks, ms(ws), ms(we));
      expect(list.map((t) => t.id).toList(),
          ['a_active', 'b_active', 'c_active', 'done', 'a_arch', 'z_arch']);
    });
  });

  group('跨日切段', () {
    test('跨午夜切两段：23:30–24:00 + 00:00–00:30，续接标记与最小高', () {
      final ws = DateTime(2026, 12, 21);
      final duty = task('duty', start: ms(d(22, 23, 30)), end: ms(d(23, 0, 30)));
      final segs = segmentsForTaskInWeek(duty, ws);
      expect(segs.length, 2);
      expect(segs[0].dayIndex, 1);
      expect(segs[0].startMin, 1410);
      expect(segs[0].endMin, 1440);
      expect(segs[0].isPoint, isFalse);
      expect(segs[0].fromPrev, isFalse);
      expect(segs[0].toNext, isTrue);
      expect(segs[0].height, 28);
      expect(segs[1].dayIndex, 2);
      expect(segs[1].startMin, 0);
      expect(segs[1].endMin, 30);
      expect(segs[1].fromPrev, isTrue);
      expect(segs[1].toNext, isFalse);
      expect(segs[1].height, 28);
    });

    test('跨周任务：本周只出现对应片段，下周继续续段', () {
      final trip = task('trip', start: ms(d(26, 9)), end: ms(d(28, 18)));
      final ws = DateTime(2026, 12, 21);
      final ts = segmentsForTaskInWeek(trip, ws);
      expect(ts.map((s) => s.dayIndex).toList(), [5, 6]);
      expect(ts[0].startMin, 540);
      expect(ts[0].endMin, 1440);
      expect(ts[0].fromPrev, isFalse);
      expect(ts[0].toNext, isTrue);
      expect(ts[1].startMin, 0);
      expect(ts[1].endMin, 1440);
      expect(ts[1].fromPrev, isTrue);
      expect(ts[1].toNext, isTrue);

      final next = segmentsForTaskInWeek(trip, DateTime(2026, 12, 28));
      expect(next.length, 1);
      expect(next[0].dayIndex, 0);
      expect(next[0].startMin, 0);
      expect(next[0].endMin, 1080);
      expect(next[0].fromPrev, isTrue);
      expect(next[0].toNext, isFalse);
    });

    test('多日任务：首段 toNext、中间两侧续、末段 fromPrev；24h 满日截断', () {
      final ws = DateTime(2026, 12, 21);
      final mid = task('mid', start: ms(d(21, 22)), end: ms(d(24, 2)));
      final segs = segmentsForTaskInWeek(mid, ws);
      expect(segs.map((s) => s.dayIndex).toList(), [0, 1, 2, 3]);
      expect(segs.map((s) => s.fromPrev).toList(),
          [false, true, true, true]);
      expect(segs.map((s) => s.toNext).toList(), [true, true, true, false]);
      expect(segs[0].startMin, 1320);
      expect(segs[0].endMin, 1440);
      expect(segs[1].startMin, 0);
      expect(segs[1].endMin, 1440);
      expect(segs[2].startMin, 0);
      expect(segs[2].endMin, 1440);
      expect(segs[3].startMin, 0);
      expect(segs[3].endMin, 120);
    });

    test('point：只取 startAt、周一起点算周一、下周一起点不入本周；零长度 range 不成段', () {
      final ws = DateTime(2026, 12, 21);
      final p = task('p', start: ms(d(21, 0)), kind: TaskKind.point, end: ms(d(21, 23)));
      final ps = segmentsForTaskInWeek(p, ws);
      expect(ps.length, 1);
      expect(ps[0].dayIndex, 0);
      expect(ps[0].isPoint, isTrue);
      expect(ps[0].startMin, 0);
      expect(ps[0].endMin, 0);
      expect(ps[0].height, 34);
      expect(ps[0].fromPrev, isFalse);
      expect(ps[0].toNext, isFalse);

      final pEnd = task('pEnd', start: ms(DateTime(2026, 12, 28)), kind: TaskKind.point);
      expect(segmentsForTaskInWeek(pEnd, ws), isEmpty);
      expect(
          segmentsForTaskInWeek(
              task('zero', start: ms(d(22, 9)), end: ms(d(22, 9))), ws),
          isEmpty);
      expect(segmentsForTaskInWeek(task('untimed', kind: TaskKind.point), ws),
          isEmpty);
    });
  });

  group('重叠并排布局', () {
    test('两栏重叠：同簇 n=2，各占一栏无重叠', () {
      final segs = weekSegmentsByDay([
        task('a', start: ms(d(22, 9)), end: ms(d(22, 10, 30))),
        task('b', start: ms(d(22, 9, 30)), end: ms(d(22, 11))),
      ], DateTime(2026, 12, 21))[1];
      expect(segs.length, 2);
      expect(segs.every((s) => s.columnCount == 2), isTrue);
      expect(segs.every((s) => s.span == 1), isTrue);
      expect(segs.map((s) => s.col).toSet(), {0, 1});
      expect(segs[0].top, 56 * 9);
      expect(segs[0].height, 84);
    });

    test('三栏重叠：n=3；贪心按 top/h/startAt/id 排序分栏', () {
      final segs = weekSegmentsByDay([
        task('a', start: ms(d(22, 14)), end: ms(d(22, 15, 30))),
        task('b', start: ms(d(22, 14)), end: ms(d(22, 15))),
        task('c', start: ms(d(22, 14, 30)), end: ms(d(22, 15))),
      ], DateTime(2026, 12, 21))[1];
      // 同 top 按高降序：b(56)、a(84)？a 高 84 先、b 56、c 28。
      expect(segs.map((s) => s.task.id).toList(), ['a', 'b', 'c']);
      expect(segs.every((s) => s.columnCount == 3), isTrue);
      expect(segs.every((s) => s.span == 1), isTrue);
      expect(segs[0].col, 0);
      expect(segs[1].col, 1);
      expect(segs[2].col, 2);
    });

    test('向右扩展 span：狭窄早期段可跨空栏，列数 n 全簇共用', () {
      final segs = weekSegmentsByDay([
        task('a', start: ms(d(22, 9)), end: ms(d(22, 11))),
        task('b', start: ms(d(22, 9)), end: ms(d(22, 10))),
        task('c', start: ms(d(22, 9)), end: ms(d(22, 9, 30))),
        task('d', start: ms(d(22, 10)), end: ms(d(22, 10, 30))),
      ], DateTime(2026, 12, 21))[1];
      expect(segs.every((s) => s.columnCount == 3), isTrue);
      final byId = {for (final s in segs) s.task.id: s};
      expect(byId['a']!.col, 0);
      expect(byId['b']!.col, 1);
      expect(byId['c']!.col, 2);
      expect(byId['d']!.col, 1);
      expect(byId['d']!.span, 2, reason: 'd(10–10:30) 不与 col2 的 c(9–9:30) 重叠，可向右扩 1 栏');
      expect(byId['a']!.span, 1);
      expect(byId['b']!.span, 1);
      expect(byId['c']!.span, 1);
    });

    test('最小块高参与碰撞：point 34dp / range 20dp；端点相接不算重叠、另起簇', () {
      final ws = DateTime(2026, 12, 21);
      final withPoint = weekSegmentsByDay([
        task('p', start: ms(d(22, 9)), kind: TaskKind.point),
        task('r', start: ms(d(22, 9, 20)), end: ms(d(22, 9, 30))),
      ], ws)[1];
      expect(withPoint.length, 2);
      expect(withPoint.every((s) => s.columnCount == 2), isTrue,
          reason: 'point 34dp 延伸到约 09:36，与 09:20 的 20dp 段同簇');
      expect(withPoint.firstWhere((s) => s.isPoint).height, 34);
      expect(withPoint.firstWhere((s) => !s.isPoint).height, 20,
          reason: '10 分钟原始 9.33dp → 最小 20dp');

      final touching = weekSegmentsByDay([
        task('a', start: ms(d(22, 9)), end: ms(d(22, 10))),
        task('b', start: ms(d(22, 10)), end: ms(d(22, 10, 30))),
      ], ws)[1];
      expect(touching.length, 2);
      expect(touching.every((s) => s.columnCount == 1), isTrue);
      expect(touching.every((s) => s.col == 0), isTrue);

      final minHeightCluster = weekSegmentsByDay([
        task('short', start: ms(d(22, 9)), end: ms(d(22, 9, 10))),
        task('next', start: ms(d(22, 9, 15)), end: ms(d(22, 9, 20))),
      ], ws)[1];
      expect(minHeightCluster.every((s) => s.columnCount == 2), isTrue,
          reason: '20dp 最小高（≈21.4 分钟）与 09:15 的段视觉重叠');
    });

    test('不相交任务独立成簇：各 n=1、col=0、span=1', () {
      final segs = weekSegmentsByDay([
        task('a', start: ms(d(21, 9)), end: ms(d(21, 10))),
        task('b', start: ms(d(21, 11)), end: ms(d(21, 12))),
        task('c', start: ms(d(23, 9)), end: ms(d(23, 10))),
      ], DateTime(2026, 12, 21));
      expect(segs[0].length, 2);
      expect(
          segs[0].every(
              (s) => s.columnCount == 1 && s.col == 0 && s.span == 1),
          isTrue);
      expect(segs[1], isEmpty);
      expect(segs[2].single.task.id, 'c');
      expect(segs[2].single.columnCount, 1);
      expect(segs[6], isEmpty);
    });
  });

  group('长按空白 seed', () {
    test('列 0..6、15 分钟对齐（四舍五入）、夹到 00:00..23:45、列越界夹紧', () {
      final ws = DateTime(2026, 12, 21);
      expect(weekBlankSeedStartMs(ws, 0, 0), ms(d(21, 0)));
      expect(weekBlankSeedStartMs(ws, 2, 14 * 60 + 23), ms(d(23, 14, 30)));
      expect(weekBlankSeedStartMs(ws, 2, 14 * 60 + 22), ms(d(23, 14, 15)));
      expect(weekBlankSeedStartMs(ws, 2, 23 * 60 + 59), ms(d(23, 23, 45)));
      expect(weekBlankSeedStartMs(ws, 2, -10), ms(d(23, 0)));
      expect(weekBlankSeedStartMs(ws, 6, 9 * 60), ms(d(27, 9)));
      expect(weekBlankSeedStartMs(ws, 99, 9 * 60), ms(d(27, 9)));
      expect(weekBlankSeedStartMs(ws, -3, 9 * 60), ms(d(21, 9)));
    });
  });
}
