import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../models/task.dart';
import '../../shared/app_tokens.dart';
import '../task_tile.dart' show taskTimeSummary;
import 'schedule_shared.dart';

// ---- 周视图几何常量（已批原型 README §6 默认值） ----
const double kWeekAxisWidth = 44;
const double kWeekHourHeight = 56;
const double kWeekHeaderHeight = 44;
const double kWeekPointHeight = 34;
const double kWeekMinBlockHeight = 20;
const double kWeekBlockRadius = 6;
const double kWeekGridHeight = 24 * kWeekHourHeight; // 1344dp
const int kWeekDayCount = 7;
const int kWeekBlankSeedDurationMs = 60 * 60 * 1000; // 长按空白默认 +1h

DateTime _dateOnly(DateTime d) => DateTime(d.year, d.month, d.day);

/// 按本地日历加天（用构造器进位，跨月/跨年安全，不依赖时长运算）。
DateTime addLocalDays(DateTime d, int days) => DateTime(d.year, d.month,
    d.day + days, d.hour, d.minute, d.second, d.millisecond, d.microsecond);

/// 周一起始：返回 [local] 所在自然周的周一 00:00（本地日历）。
DateTime weekStartFor(DateTime local) {
  final day = _dateOnly(local);
  return DateTime(day.year, day.month, day.day - (day.weekday - 1));
}

/// 周窗口右端（排他）：[local] 所在周的周一 00:00 + 7 个本地日。
DateTime weekEndFor(DateTime local) {
  final ws = weekStartFor(local);
  return addLocalDays(ws, kWeekDayCount);
}

/// 是否当前自然周（本周徽标 / 今日列高亮 / 当前时间线共用）。
bool isCurrentWeek(DateTime weekStart, {DateTime? now}) =>
    _dateOnly(weekStart) == weekStartFor(now ?? DateTime.now());

String _monthDay(DateTime d) => '${d.month}月${d.day}日';

/// 周标题（已批原型 renderTitle）：周一起始，只显示日期范围；跨年或非当年
/// 时前缀起始年份；本周徽标由调用方根据 [isCurrentWeek] 另外渲染。
String formatWeekRange(DateTime weekStart, {DateTime? now}) {
  final ws = _dateOnly(weekStart);
  final we = addLocalDays(ws, kWeekDayCount - 1);
  final currentYear = (now ?? DateTime.now()).year;
  final showYear = ws.year != we.year || ws.year != currentYear;
  final s = _monthDay(ws);
  final e = _monthDay(we);
  return showYear ? '${ws.year}年$s–$e' : '$s–$e';
}

/// 分钟数 → 24 小时制 HH:mm（0..1440；24:00 用于跨日段右端）。
String weekClockLabel(double minutes) {
  final total = minutes.round().clamp(0, 1440);
  final h = (total ~/ 60).toString().padLeft(2, '0');
  final m = (total % 60).toString().padLeft(2, '0');
  return '$h:$m';
}

/// 任务与周窗口 [wsMs, weMs) 是否有交集：复用既有 [occurrenceOverlapping]，
/// 不复制区间判断（point 忽略残留 endAt、range 半开区间语义一致）。
bool weekOverlaps(Task task, int wsMs, int weMs) =>
    occurrenceOverlapping(task, wsMs, weMs) != null;

/// 周网格任务（active/done）：有 startAt 且与周窗口重叠；排除 archived 与不定时；
/// 不按尺度白名单过滤（用户已拍板：timed/daily/weekly/... 一律按周内实际重叠纳入）。
List<Task> weekGridTasks(Iterable<Task> tasks, int wsMs, int weMs) {
  return <Task>[
    for (final t in tasks)
      if (t.startAt != null &&
          t.status != TaskStatus.archived &&
          occurrenceOverlapping(t, wsMs, weMs) != null)
        t,
  ];
}

int _statusGroup(Task t) => switch (t.status) {
      TaskStatus.done => 1,
      TaskStatus.archived => 2,
      _ => 0,
    };

/// 周底部列表任务：含 archived（垫底）、排除不定时；组序 active→done→archived，
/// 组内按 startAt 升序（同时间按 id 稳定）。
List<Task> weekListTasks(Iterable<Task> tasks, int wsMs, int weMs) {
  final list = <Task>[];
  for (final t in tasks) {
    if (t.startAt == null) continue;
    if (occurrenceOverlapping(t, wsMs, weMs) == null) continue;
    list.add(t);
  }
  list.sort((a, b) {
    final g = _statusGroup(a) - _statusGroup(b);
    if (g != 0) return g;
    final s = a.startAt!.compareTo(b.startAt!);
    if (s != 0) return s;
    return a.id.compareTo(b.id);
  });
  return list;
}

/// 周视图内一个任务在某一天的渲染片段（跨日按天切分后的续段）。
class WeekSegment {
  WeekSegment({
    required this.task,
    required this.dayIndex,
    required this.isPoint,
    required this.startMin,
    required this.endMin,
    required this.fromPrev,
    required this.toNext,
  });

  final Task task;

  /// 0=周一 … 6=周日。
  final int dayIndex;
  final bool isPoint;
  final double startMin;
  final double endMin;
  final bool fromPrev;
  final bool toNext;

  // 重叠分栏结果（layoutDaySegments 写入）。
  int col = 0;
  int columnCount = 1;
  int span = 1;

  double get top => startMin / 60.0 * kWeekHourHeight;
  double get height => isPoint
      ? kWeekPointHeight
      : math.max((endMin - startMin) / 60.0 * kWeekHourHeight,
          kWeekMinBlockHeight);
  double get bottom => top + height;
}

/// 把一个任务按本地日界线切成 [weekStart, weekStart+7d) 内的片段。
/// point 只按 startAt（忽略残留 endAt）；range 为半开 [start, end)，endAt 为空
/// 视作零长度不生成段；24:00 截断、次日 00:00 续段（fromPrev/toNext 标记）。
List<WeekSegment> segmentsForTaskInWeek(Task task, DateTime weekStart) {
  final s = task.startAt;
  if (s == null) return const <WeekSegment>[];
  final ws = _dateOnly(weekStart);
  final we = addLocalDays(ws, kWeekDayCount);
  if (task.kind == TaskKind.point) {
    final d = DateTime.fromMillisecondsSinceEpoch(s);
    final day = _dateOnly(d);
    if (day.isBefore(ws) || !day.isBefore(we)) return const <WeekSegment>[];
    final idx = DateTime.utc(day.year, day.month, day.day)
        .difference(DateTime.utc(ws.year, ws.month, ws.day))
        .inDays;
    final dayMs = day.millisecondsSinceEpoch;
    final startMin = (s - dayMs) / 60000.0;
    return <WeekSegment>[
      WeekSegment(
        task: task,
        dayIndex: idx,
        isPoint: true,
        startMin: startMin,
        endMin: startMin,
        fromPrev: false,
        toNext: false,
      ),
    ];
  }
  final e = task.endAt ?? s;
  final out = <WeekSegment>[];
  for (var i = 0; i < kWeekDayCount; i++) {
    final day = DateTime(ws.year, ws.month, ws.day + i);
    final dayEnd = DateTime(ws.year, ws.month, ws.day + i + 1);
    final dayMs = day.millisecondsSinceEpoch;
    final dayEndMs = dayEnd.millisecondsSinceEpoch;
    final a = s > dayMs ? s : dayMs;
    final b = e < dayEndMs ? e : dayEndMs;
    if (b <= a) continue;
    out.add(WeekSegment(
      task: task,
      dayIndex: i,
      isPoint: false,
      startMin: (a - dayMs) / 60000.0,
      endMin: (b - dayMs) / 60000.0,
      fromPrev: s < dayMs,
      toNext: e > dayEndMs,
    ));
  }
  return out;
}

/// 对一组同一天的片段做重叠并排布局（已批原型 app.js layout）：
/// 1) 排序 top↑ → 渲染高↓ → startAt↑ → task.id↑；
/// 2) 以视觉矩形（含 point 34dp / range 最小 20dp）做连通簇（ε=0.01dp）；
/// 3) 簇内贪心找第一个空闲栏（ends[i] <= top+ε）；
/// 4) 向右扩展到与其时间不重叠的空闲栏（span），列数 n 全簇共用。
void layoutDaySegments(List<WeekSegment> segments) {
  if (segments.isEmpty) return;
  const double eps = 0.01;
  for (final s in segments) {
    s.col = 0;
    s.columnCount = 1;
    s.span = 1;
  }
  segments.sort((a, b) {
    final top = a.top.compareTo(b.top);
    if (top != 0) return top;
    final h = b.height.compareTo(a.height);
    if (h != 0) return h;
    final st = (a.task.startAt ?? 0).compareTo(b.task.startAt ?? 0);
    if (st != 0) return st;
    return a.task.id.compareTo(b.task.id);
  });

  final clusters = <List<WeekSegment>>[];
  var current = <WeekSegment>[];
  var currentEnd = 0.0;
  for (final s in segments) {
    if (current.isEmpty || s.top >= currentEnd - eps) {
      if (current.isNotEmpty) clusters.add(current);
      current = <WeekSegment>[s];
      currentEnd = s.bottom;
    } else {
      current.add(s);
      if (s.bottom > currentEnd) currentEnd = s.bottom;
    }
  }
  if (current.isNotEmpty) clusters.add(current);

  for (final cluster in clusters) {
    final ends = <double>[];
    for (final s in cluster) {
      var col = -1;
      for (var i = 0; i < ends.length; i++) {
        if (ends[i] <= s.top + eps) {
          col = i;
          break;
        }
      }
      if (col == -1) {
        col = ends.length;
        ends.add(0);
      }
      ends[col] = s.bottom;
      s.col = col;
    }
    final n = ends.length;
    for (final s in cluster) {
      var span = 1;
      for (var k = s.col + 1; k < n; k++) {
        final blocked = cluster.any((o) =>
            !identical(o, s) &&
            o.col == k &&
            o.top < s.bottom - eps &&
            o.bottom > s.top + eps);
        if (blocked) break;
        span++;
      }
      s.columnCount = n;
      s.span = span;
    }
  }
}

/// 周内全部片段，按 7 个日列分组并完成重叠布局。
List<List<WeekSegment>> weekSegmentsByDay(List<Task> tasks, DateTime weekStart) {
  final byDay = List<List<WeekSegment>>.generate(
      kWeekDayCount, (_) => <WeekSegment>[]);
  for (final t in tasks) {
    for (final seg in segmentsForTaskInWeek(t, weekStart)) {
      byDay[seg.dayIndex].add(seg);
    }
  }
  for (final day in byDay) {
    layoutDaySegments(day);
  }
  return byDay;
}

/// 长按空白：列内时刻按 15 分钟对齐并夹到 00:00..23:45，返回 seedStartAt 毫秒。
int weekBlankSeedStartMs(DateTime weekStart, int dayIndex, double minutes) {
  final ws = _dateOnly(weekStart);
  final idx = dayIndex.clamp(0, kWeekDayCount - 1);
  final rounded = ((minutes / 15.0).round() * 15).toInt();
  final clamped = rounded.clamp(0, 23 * 60 + 45);
  final d = DateTime(
    ws.year,
    ws.month,
    ws.day + idx,
    clamped ~/ 60,
    clamped % 60,
  );
  return d.millisecondsSinceEpoch;
}

Color _lineHourColor(ColorScheme scheme) => scheme.outlineVariant
    .withValues(alpha: scheme.brightness == Brightness.dark ? 0.95 : 0.7);
Color _lineHalfColor(ColorScheme scheme) => scheme.outlineVariant
    .withValues(alpha: scheme.brightness == Brightness.dark ? 0.7 : 0.45);

/// 周视图（阶段 A+B；已批原型 work/designs/week-view/）。
///
/// 只负责显示当前周 7 列 × 24h 网格与交互回调；周标题/底部任务列表/面板/详情
/// 由宿主 TaskScheduleView 负责。周一起始；v1 不做拖拽/缩放/横滑/12h/表头下钻。
class WeekView extends StatefulWidget {
  final List<Task> tasks;
  final String? selectedTaskId;

  /// 点未选中块 = 选中；点空白（有选中时）= 取消选中（null）。
  final ValueChanged<Task?> onTaskSelected;

  /// 再次点已选块 = 直接进入详情。
  final ValueChanged<Task> onTaskDetailRequested;

  /// 长按空白：参数为预填 seedStartAt（毫秒）；宿主负责 +1h 与 range 类型。
  final ValueChanged<int> onBlankLongPress;

  /// 可视周窗口上报（始终整周 [周一 00:00, 下周一 00:00)）。
  final void Function(int startMs, int endMs) onVisibleWindowChanged;

  /// 周中心变化（当前显示周的周一 00:00）。
  final ValueChanged<DateTime> onCenterChanged;

  /// 可选初始周（测试用）；默认当前自然周。
  final DateTime? initialWeek;

  const WeekView({
    super.key,
    required this.tasks,
    required this.selectedTaskId,
    required this.onTaskSelected,
    required this.onTaskDetailRequested,
    required this.onBlankLongPress,
    required this.onVisibleWindowChanged,
    required this.onCenterChanged,
    this.initialWeek,
  });

  @override
  State<WeekView> createState() => WeekViewState();
}

class WeekViewState extends State<WeekView>
    with SingleTickerProviderStateMixin {
  late DateTime _weekStart;
  final ScrollController _scroll = ScrollController();
  Timer? _nowTimer;
  late final AnimationController _pulseCtrl = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 1500));
  bool _blankHintShown = false;
  double _colW = 0;

  List<Task>? _segTaskList;
  DateTime? _segWeekStart;
  double? _segColW;
  List<List<WeekSegment>> _segCache =
      List<List<WeekSegment>>.generate(kWeekDayCount, (_) => <WeekSegment>[]);

  /// 最近一次 build 的日列片段（点击/长按命中测试用）。
  List<List<WeekSegment>> _daySegments = const <List<WeekSegment>>[];

  /// 当前纵向滚动偏移（单测用）。
  double get scrollOffset =>
      _scroll.hasClients ? _scroll.position.pixels : 0.0;

  double get _nowMinutes {
    final n = DateTime.now();
    return n.hour * 60.0 + n.minute;
  }

  @override
  void initState() {
    super.initState();
    _weekStart = weekStartFor(widget.initialWeek ?? DateTime.now());
    _nowTimer = Timer.periodic(const Duration(minutes: 1), (_) {
      if (mounted) setState(() {});
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _jumpToNowPosition(animated: false);
      _reportWindow();
    });
  }

  @override
  void dispose() {
    _nowTimer?.cancel();
    _pulseCtrl.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _reportWindow() {
    if (!mounted) return;
    final ws = _weekStart;
    final we = addLocalDays(ws, kWeekDayCount);
    widget.onVisibleWindowChanged(
        ws.millisecondsSinceEpoch, we.millisecondsSinceEpoch);
    widget.onCenterChanged(ws);
  }

  void _jumpToNowPosition({required bool animated}) {
    if (!_scroll.hasClients) return;
    final pos = _scroll.position;
    final target = (_nowMinutes / 60.0 * kWeekHourHeight -
            pos.viewportDimension * 0.6)
        .clamp(0.0, pos.maxScrollExtent)
        .toDouble();
    if (animated) {
      _scroll.animateTo(target,
          duration: const Duration(milliseconds: 260),
          curve: Curves.easeOutCubic);
    } else {
      _scroll.jumpTo(target);
    }
  }

  // ---- 供宿主调用的定位方法 ----

  /// 切到 [target] 所在周；[keepScroll] 保留纵向偏移（期移箭头用），
  /// [animated] 仅在不保留滚动时用于回滚到当前时刻。
  void scrollTo(DateTime target, {bool animated = false, bool keepScroll = true}) {
    final next = weekStartFor(target);
    if (next != _weekStart) {
      setState(() => _weekStart = next);
      _reportWindow();
      return;
    }
    if (!keepScroll) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _jumpToNowPosition(animated: animated);
      });
    }
  }

  /// 回到当前周、滚到当前时刻（视口 60% 处）并触发 1.5s 脉冲。
  void scrollToNow({bool animated = false}) {
    final next = weekStartFor(DateTime.now());
    setState(() => _weekStart = next);
    _pulseCtrl.forward(from: 0.0);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _jumpToNowPosition(animated: animated);
    });
    _reportWindow();
  }

  /// 定位到任务所在周并使其大致居中（详情跳转用；周视图当前不经 _jumpToTask）。
  void scrollToTask(Task t) {
    final s = t.startAt;
    if (s == null) return;
    final d = DateTime.fromMillisecondsSinceEpoch(s);
    final next = weekStartFor(d);
    setState(() => _weekStart = next);
    _reportWindow();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      final pos = _scroll.position;
      final minOfDay = d.hour * 60.0 + d.minute;
      final target = (minOfDay / 60.0 * kWeekHourHeight -
              pos.viewportDimension * 0.5)
          .clamp(0.0, pos.maxScrollExtent)
          .toDouble();
      _scroll.jumpTo(target);
    });
  }

  // ---- 命中测试（按几何矩形，含 2dp 透明命中扩展，视觉几何不变） ----

  Rect _blockRect(WeekSegment seg, double colW) {
    final n = seg.columnCount;
    final left = seg.col * colW / n + 1.0;
    final w = math.max(0.0, seg.span * colW / n - 2.0);
    return Rect.fromLTWH(left, seg.top, w, seg.height);
  }

  WeekSegment? _hitTest(Offset local) {
    final x = local.dx - kWeekAxisWidth;
    if (x < 0 || _colW <= 0) return null;
    final day = (x / _colW).floor();
    if (day < 0 || day >= kWeekDayCount) return null;
    final localX = x - day * _colW;
    if (day >= _daySegments.length) return null;
    final segs = _daySegments[day];
    if (segs.isEmpty) return null;
    final selectedId = widget.selectedTaskId;
    // 选中块绘制在最上层、命中优先；其余按绘制逆序。
    final ordered = <WeekSegment>[
      ...segs.where((s) => s.task.id == selectedId),
      ...segs.where((s) => s.task.id != selectedId).toList().reversed,
    ];
    for (final seg in ordered) {
      final r = _blockRect(seg, _colW);
      final hit = Rect.fromLTRB(
        math.max(0.0, r.left - 2.0),
        math.max(0.0, r.top - 2.0),
        math.min(_colW, r.right + 2.0),
        math.min(kWeekGridHeight, r.bottom + 2.0),
      );
      if (hit.contains(Offset(localX, local.dy))) return seg;
    }
    return null;
  }

  void _handleTapUp(Offset local) {
    final hit = _hitTest(local);
    if (hit != null) {
      final task = hit.task;
      if (widget.selectedTaskId == task.id) {
        widget.onTaskDetailRequested(task);
      } else {
        widget.onTaskSelected(task);
      }
      return;
    }
    // 空白：有选中 → 取消选中；无选中 → 不新建，首次轻提示。
    if (widget.selectedTaskId != null) {
      widget.onTaskSelected(null);
    } else if (!_blankHintShown) {
      _blankHintShown = true;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(
        content: Text('长按空白格可新建'),
        duration: Duration(seconds: 2),
      ));
    }
  }

  void _handleLongPress(Offset local) {
    if (_hitTest(local) != null) return; // 长按任务块不新建、不触发空白逻辑
    final x = local.dx - kWeekAxisWidth;
    if (x < 0 || _colW <= 0) return;
    final day = (x / _colW).floor().clamp(0, kWeekDayCount - 1);
    final minutes = local.dy / kWeekHourHeight * 60.0;
    widget.onBlankLongPress(weekBlankSeedStartMs(_weekStart, day, minutes));
  }

  List<List<WeekSegment>> _segmentsFor(double colW) {
    if (identical(_segTaskList, widget.tasks) &&
        _segWeekStart == _weekStart &&
        _segColW == colW &&
        _segCache.length == kWeekDayCount) {
      return _segCache;
    }
    final segs = weekSegmentsByDay(widget.tasks, _weekStart);
    _segTaskList = widget.tasks;
    _segWeekStart = _weekStart;
    _segColW = colW;
    _segCache = segs;
    return segs;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final now = DateTime.now();
    final currentWeek = isCurrentWeek(_weekStart, now: now);
    final todayIndex = currentWeek ? now.weekday - 1 : -1;
    final nowMinutes = now.hour * 60.0 + now.minute;
    return LayoutBuilder(builder: (context, constraints) {
      final width = constraints.maxWidth;
      final colW = math.max(0.0, (width - kWeekAxisWidth) / kWeekDayCount);
      _colW = colW;
      final daySegments = _segmentsFor(colW);
      _daySegments = daySegments;
      final hasBlocks = daySegments.any((d) => d.isNotEmpty);
      return Column(children: [
        _WeekHeader(
          weekStart: _weekStart,
          todayIndex: todayIndex,
          scheme: scheme,
        ),
        Expanded(
          child: Stack(children: [
            SingleChildScrollView(
              controller: _scroll,
              physics: const ClampingScrollPhysics(),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapUp: (d) => _handleTapUp(d.localPosition),
                onLongPressStart: (d) => _handleLongPress(d.localPosition),
                child: SizedBox(
                  height: kWeekGridHeight,
                  width: width,
                  child: Stack(children: [
                    Positioned.fill(
                      child: RepaintBoundary(
                        child: CustomPaint(
                          painter: _WeekGridPainter(
                            scheme: scheme,
                            axisWidth: kWeekAxisWidth,
                            colWidth: colW,
                            todayIndex: todayIndex,
                          ),
                        ),
                      ),
                    ),
                    ..._axisLabels(scheme),
                    for (var i = 0; i < kWeekDayCount; i++)
                      Positioned(
                        left: kWeekAxisWidth + i * colW,
                        top: 0,
                        width: colW,
                        height: kWeekGridHeight,
                        child: _dayColumn(
                            i, daySegments[i], colW, scheme),
                      ),
                    if (currentWeek)
                      Positioned.fill(
                        child: IgnorePointer(
                          child: AnimatedBuilder(
                            animation: _pulseCtrl,
                            builder: (context, _) => CustomPaint(
                              painter: _WeekNowPainter(
                                scheme: scheme,
                                axisWidth: kWeekAxisWidth,
                                colWidth: colW,
                                todayIndex: todayIndex,
                                nowMinutes: nowMinutes,
                                pulseOpacity: _pulseCtrl.isAnimating
                                    ? (1 - Curves.easeOut
                                            .transform(_pulseCtrl.value)) *
                                        0.18
                                    : 0.0,
                              ),
                            ),
                          ),
                        ),
                      ),
                    if (currentWeek)
                      _nowPill(scheme, nowMinutes),
                  ]),
                ),
              ),
            ),
            if (!hasBlocks)
              IgnorePointer(
                  child: _WeekEmptyHint(currentWeek: currentWeek)),
          ]),
        ),
      ]);
    });
  }

  List<Widget> _axisLabels(ColorScheme scheme) {
    final style = AppText.caption(scheme.onSurfaceVariant);
    return <Widget>[
      for (var h = 0; h <= 24; h++)
        Positioned(
          left: 0,
          width: kWeekAxisWidth - 6,
          top: h == 24
              ? kWeekGridHeight - 16
              : h == 0
                  ? 2
                  : h * kWeekHourHeight - 8,
          child: Align(
            key: ValueKey('week-axis-$h'),
            alignment: Alignment.centerRight,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerRight,
              child: Text(
                '${h.toString().padLeft(2, '0')}:00',
                textAlign: TextAlign.right,
                maxLines: 1,
                softWrap: false,
                style: style,
              ),
            ),
          ),
        ),
    ];
  }

  Widget _dayColumn(
      int dayIndex, List<WeekSegment> segs, double colW, ColorScheme scheme) {
    if (segs.isEmpty) return const SizedBox.shrink();
    final selectedId = widget.selectedTaskId;
    // 选中块绘制在最上层（命中优先）。
    final ordered = <WeekSegment>[
      ...segs.where((s) => s.task.id != selectedId),
      ...segs.where((s) => s.task.id == selectedId),
    ];
    return Stack(clipBehavior: Clip.none, children: [
      for (final seg in ordered)
        Positioned.fromRect(
          rect: _blockRect(seg, colW),
          child: _WeekBlock(
            segment: seg,
            width: _blockRect(seg, colW).width,
            height: _blockRect(seg, colW).height,
            selected: seg.task.id == selectedId,
            scheme: scheme,
            onTap: () {
              if (selectedId == seg.task.id) {
                widget.onTaskDetailRequested(seg.task);
              } else {
                widget.onTaskSelected(seg.task);
              }
            },
          ),
        ),
    ]);
  }

  Widget _nowPill(ColorScheme scheme, double nowMinutes) {
    final y = nowMinutes / 60.0 * kWeekHourHeight;
    return Positioned(
      left: 0,
      top: y - 9,
      width: kWeekAxisWidth - 3,
      height: 18,
      child: Align(
        alignment: Alignment.centerRight,
        child: Container(
          height: 18,
          padding: const EdgeInsets.symmetric(horizontal: 4),
          decoration: BoxDecoration(
            color: scheme.primary,
            borderRadius: BorderRadius.circular(9),
          ),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              weekClockLabel(nowMinutes),
              maxLines: 1,
              softWrap: false,
              style: TextStyle(
                fontSize: 10,
                fontWeight: FontWeight.w500,
                height: 1.0,
                color: scheme.onPrimary,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _WeekHeader extends StatelessWidget {
  const _WeekHeader({
    required this.weekStart,
    required this.todayIndex,
    required this.scheme,
  });

  final DateTime weekStart;
  final int todayIndex;
  final ColorScheme scheme;

  static const _weekdays = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];

  @override
  Widget build(BuildContext context) {
    final line = _lineHourColor(scheme);
    return Container(
      height: kWeekHeaderHeight,
      decoration: BoxDecoration(
        color: scheme.surface,
        border: Border(bottom: BorderSide(color: scheme.outlineVariant)),
      ),
      child: Row(children: [
        Container(
          width: kWeekAxisWidth,
          decoration: BoxDecoration(
            border: Border(right: BorderSide(color: line)),
          ),
        ),
        for (var i = 0; i < kWeekDayCount; i++)
          Expanded(child: _cell(i, line)),
      ]),
    );
  }

  Widget _cell(int i, Color line) {
    final d = DateTime(weekStart.year, weekStart.month, weekStart.day + i);
    final isToday = i == todayIndex;
    final otherMonth = d.month != weekStart.month;
    final dayColor = isToday
        ? scheme.primary
        : (otherMonth ? scheme.onSurfaceVariant : scheme.onSurface);
    return Container(
      decoration: BoxDecoration(
        color: isToday
            ? scheme.primaryContainer.withValues(alpha: 0.45)
            : null,
        border: Border(left: i == 0 ? BorderSide.none : BorderSide(color: line)),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text(
            _weekdays[i],
            maxLines: 1,
            softWrap: false,
            style: TextStyle(
              fontSize: 12,
              height: 1.15,
              color: isToday ? scheme.primary : scheme.onSurfaceVariant,
              fontWeight: isToday ? FontWeight.w700 : FontWeight.w400,
            ),
          ),
          const SizedBox(height: 1),
          Text(
            '${d.day}',
            maxLines: 1,
            softWrap: false,
            style: TextStyle(
              fontSize: 13,
              height: 1.2,
              color: dayColor,
              fontWeight: isToday ? FontWeight.w700 : FontWeight.w400,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}

class _WeekEmptyHint extends StatelessWidget {
  const _WeekEmptyHint({required this.currentWeek});

  /// 当前自然周 →「本周暂无任务」；其它周 →「该周暂无任务」（WV-VIS-08）。
  final bool currentWeek;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // 原型 .empty-hint：left = 时间轴宽（只在 7 列区域内居中）。
    return Center(
      child: Padding(
        padding: const EdgeInsets.only(left: kWeekAxisWidth),
        child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            currentWeek ? '本周暂无任务' : '该周暂无任务',
            style: AppText.bodyLarge(cs.onSurfaceVariant)
                .copyWith(fontWeight: FontWeight.w500),
          ),
          const SizedBox(height: 4),
          Text(
            '长按空白格新建',
            style: AppText.caption(cs.onSurfaceVariant.withValues(alpha: 0.8)),
          ),
        ],
        ),
      ),
    );
  }
}

enum _WeekWidthClass { wide, mid, narrow, tiny }
enum _WeekSizeClass { lg, md, sm, xs }

class _WeekBlock extends StatelessWidget {
  const _WeekBlock({
    required this.segment,
    required this.width,
    required this.height,
    required this.selected,
    required this.scheme,
    required this.onTap,
  });

  final WeekSegment segment;
  final double width;
  final double height;
  final bool selected;
  final ColorScheme scheme;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final task = segment.task;
    final isPoint = segment.isPoint;
    final dark = scheme.brightness == Brightness.dark;
    final fontScale = MediaQuery.textScalerOf(context).scale(1.0);
    final w = width;
    final h = height;
    final wc = w >= 40
        ? _WeekWidthClass.wide
        : w >= 28
            ? _WeekWidthClass.mid
            : w >= 16
                ? _WeekWidthClass.narrow
                : _WeekWidthClass.tiny;
    final sizeClass = h >= 44
        ? _WeekSizeClass.lg
        : h >= 26
            ? _WeekSizeClass.md
            : h >= 16
                ? _WeekSizeClass.sm
                : _WeekSizeClass.xs;
    final bool compact = wc == _WeekWidthClass.wide || wc == _WeekWidthClass.mid;
    final bool tiny = wc == _WeekWidthClass.tiny;
    final bool narrow = wc == _WeekWidthClass.narrow;
    final double padLeft = isPoint
        ? (tiny ? 2 : narrow ? 8 : 10)
        : (tiny ? 2 : narrow ? 4 : 5);
    final double padTop = compact ? 2 : 1;
    final double inset = isPoint
        ? (tiny ? 2 : narrow ? 9 : 12)
        : (tiny ? 2 : narrow ? 8 : 10);
    final double cw = math.max(0.0, w - inset);
    // CSS 实际内边距（range 宽/中 5+2、窄 4+1、极小 2+0）决定文字换行宽；
    // 字号/行数预算沿用原型 JS 的 cw（W - inset）。
    final double padRight = compact ? 2 : (narrow ? 1 : 0);
    final double contentW = math.max(0.0, w - padLeft - padRight);
    final double padH = compact ? 4 : 2;
    const double gap = 1;
    final int base = sizeClass == _WeekSizeClass.lg
        ? 13
        : sizeClass == _WeekSizeClass.md
            ? 12
            : 11;
    var fontSize = math.min(base * fontScale, cw - 0.5);
    if (!fontSize.isFinite || fontSize < 1) fontSize = 1;
    fontSize = (fontSize * 10).round() / 10;
    final double lh = fontSize * 1.2;
    final double th = 11 * 1.2 * fontScale;
    var showTime = false;
    var rangeTime = false;
    var lines = 0;
    if (sizeClass != _WeekSizeClass.xs && fontSize >= 9) {
      if (wc == _WeekWidthClass.wide) {
        rangeTime = cw >= 58 * fontScale;
        showTime = rangeTime || cw >= 28.5 * fontScale;
        if (sizeClass != _WeekSizeClass.lg && h < 34) showTime = false;
      }
      final double avail = h - padH - (showTime ? th + gap : 0);
      lines = math.max(0, math.min(2, (avail / lh).floor()));
      if (lines == 0) showTime = false;
    }
    String? timeText;
    if (showTime) {
      if (isPoint) {
        timeText = weekClockLabel(segment.startMin);
      } else {
        final a = segment.fromPrev ? '00:00' : weekClockLabel(segment.startMin);
        final b = segment.toNext ? '24:00' : weekClockLabel(segment.endMin);
        timeText = rangeTime ? '$a–$b' : a;
      }
    }
    final prio = priorityColor(scheme, task.priority);
    const radius = Radius.circular(kWeekBlockRadius);
    final borderRadius = BorderRadius.only(
      topLeft: segment.fromPrev ? Radius.zero : radius,
      topRight: segment.fromPrev ? Radius.zero : radius,
      bottomLeft: segment.toNext ? Radius.zero : radius,
      bottomRight: segment.toNext ? Radius.zero : radius,
    );
    final bg = Color.alphaBlend(
        prio.withValues(alpha: dark ? 0.22 : 0.12), scheme.surface);
    final isDone = task.status == TaskStatus.done;
    final semanticLabel = '${task.title}，${taskTimeSummary(task)}'
        '${segment.fromPrev ? '（续上日）' : ''}'
        '${segment.toNext ? '（续次日）' : ''}';
    final bool showTitle = lines > 0 && contentW > 0;
    final bool showTimeText = timeText != null && contentW > 0;
    final block = Semantics(
      key: ValueKey('week-block-${task.id}-${segment.dayIndex}'),
      container: true,
      button: true,
      selected: selected,
      label: semanticLabel,
      onTap: onTap,
      excludeSemantics: true,
      child: Container(
        width: w,
        height: h,
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(color: bg, borderRadius: borderRadius),
        foregroundDecoration: selected
            ? BoxDecoration(
                borderRadius: borderRadius,
                border: Border.all(color: scheme.primary, width: 2),
              )
            : null,
        child: Stack(clipBehavior: Clip.hardEdge, children: [
          if (!isPoint && !tiny)
            Positioned(
              left: 0,
              top: 0,
              bottom: 0,
              width: 3,
              child: ColoredBox(color: prio),
            ),
          if (isPoint && !tiny)
            Positioned(
              left: narrow ? 1 : 2,
              top: (h - (narrow ? 5 : 6)) / 2,
              child: Container(
                width: narrow ? 5 : 6,
                height: narrow ? 5 : 6,
                decoration: BoxDecoration(color: prio, shape: BoxShape.circle),
              ),
            ),
          // 跨日续段：续接侧居中 8×4dp 小三角（上=续上日，下=续次日），px 同原型。
          if (segment.fromPrev)
            Positioned(
              left: w / 2 - 4,
              top: 0,
              width: 8,
              height: 4,
              child: CustomPaint(
                painter: _WeekTrianglePainter(
                  down: false,
                  color: scheme.onSurfaceVariant.withValues(alpha: 0.55),
                ),
              ),
            ),
          if (segment.toNext)
            Positioned(
              left: w / 2 - 4,
              bottom: 0,
              width: 8,
              height: 4,
              child: CustomPaint(
                painter: _WeekTrianglePainter(
                  down: true,
                  color: scheme.onSurfaceVariant.withValues(alpha: 0.55),
                ),
              ),
            ),
          if (showTitle || showTimeText)
            Positioned(
              left: padLeft,
              top: padTop,
              width: contentW,
              height: math.max(0.0, h - 2 * padTop),
              child: ClipRect(
                child: OverflowBox(
                  alignment: Alignment.topLeft,
                  minWidth: contentW,
                  maxWidth: contentW,
                  minHeight: 0,
                  maxHeight: double.infinity,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (showTitle)
                        Text(
                          task.title,
                          maxLines: lines,
                          softWrap: true,
                          overflow: compact
                              ? TextOverflow.ellipsis
                              : TextOverflow.clip,
                          textScaler: TextScaler.noScaling,
                          style: TextStyle(
                            fontSize: fontSize,
                            height: 1.2,
                            fontWeight: FontWeight.w500,
                            color: scheme.onSurface,
                            decoration: isDone
                                ? TextDecoration.lineThrough
                                : null,
                            decorationColor: scheme.onSurface,
                          ),
                        ),
                      if (showTimeText) ...[
                        const SizedBox(height: gap),
                        Text(
                          timeText,
                          maxLines: 1,
                          softWrap: false,
                          overflow: TextOverflow.ellipsis,
                          textScaler: TextScaler.noScaling,
                          style: TextStyle(
                            fontSize: 11 * fontScale,
                            height: 1.2,
                            color: scheme.onSurfaceVariant,
                            fontFeatures: const [
                              FontFeature.tabularFigures()
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
        ]),
      ),
    );
    return isDone ? Opacity(opacity: doneTaskOpacity, child: block) : block;
  }
}

class _WeekTrianglePainter extends CustomPainter {
  const _WeekTrianglePainter({required this.down, required this.color});

  final bool down;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path();
    if (down) {
      path.moveTo(0, 0);
      path.lineTo(size.width, 0);
      path.lineTo(size.width / 2, size.height);
    } else {
      path.moveTo(size.width / 2, 0);
      path.lineTo(0, size.height);
      path.lineTo(size.width, size.height);
    }
    path.close();
    canvas.drawPath(path, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_WeekTrianglePainter old) =>
      old.down != down || old.color != color;
}

class _WeekGridPainter extends CustomPainter {
  _WeekGridPainter({
    required this.scheme,
    required this.axisWidth,
    required this.colWidth,
    required this.todayIndex,
  });

  final ColorScheme scheme;
  final double axisWidth;
  final double colWidth;
  final int todayIndex;

  @override
  void paint(Canvas canvas, Size size) {
    final dark = scheme.brightness == Brightness.dark;
    final lineHour = _lineHourColor(scheme);
    final lineHalf = _lineHalfColor(scheme);
    if (todayIndex >= 0 && colWidth > 0) {
      final tint = scheme.primary
          .withValues(alpha: dark ? 0.06 : 0.045);
      canvas.drawRect(
        Rect.fromLTWH(
            axisWidth + todayIndex * colWidth, 0, colWidth, size.height),
        Paint()..color = tint,
      );
    }
    final hourPaint = Paint()
      ..color = lineHour
      ..strokeWidth = 1;
    for (var h = 0; h <= 24; h++) {
      final y = h * kWeekHourHeight;
      canvas.drawLine(
          Offset(axisWidth, y), Offset(size.width, y), hourPaint);
    }
    final halfPaint = Paint()
      ..color = lineHalf
      ..strokeWidth = 1;
    for (var h = 0; h < 24; h++) {
      final y = h * kWeekHourHeight + kWeekHourHeight / 2;
      _dashedLine(canvas, Offset(axisWidth, y), Offset(size.width, y),
          halfPaint);
    }
    final colPaint = Paint()
      ..color = lineHour
      ..strokeWidth = 1;
    for (var i = 0; i <= kWeekDayCount; i++) {
      final x = axisWidth + i * colWidth;
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), colPaint);
    }
  }

  void _dashedLine(Canvas canvas, Offset a, Offset b, Paint paint) {
    const double dash = 4;
    const double gap = 4;
    var x = a.dx;
    while (x < b.dx) {
      final end = math.min(x + dash, b.dx);
      canvas.drawLine(Offset(x, a.dy), Offset(end, b.dy), paint);
      x += dash + gap;
    }
  }

  @override
  bool shouldRepaint(_WeekGridPainter old) =>
      old.scheme != scheme ||
      old.axisWidth != axisWidth ||
      old.colWidth != colWidth ||
      old.todayIndex != todayIndex;
}

class _WeekNowPainter extends CustomPainter {
  _WeekNowPainter({
    required this.scheme,
    required this.axisWidth,
    required this.colWidth,
    required this.todayIndex,
    required this.nowMinutes,
    required this.pulseOpacity,
  });

  final ColorScheme scheme;
  final double axisWidth;
  final double colWidth;
  final int todayIndex;
  final double nowMinutes;
  final double pulseOpacity;

  @override
  void paint(Canvas canvas, Size size) {
    final y = nowMinutes / 60.0 * kWeekHourHeight;
    if (pulseOpacity > 0) {
      canvas.drawRect(
        Rect.fromLTWH(axisWidth, y - 8, size.width - axisWidth, 16),
        Paint()..color = scheme.primary.withValues(alpha: pulseOpacity),
      );
    }
    final linePaint = Paint()
      ..color = scheme.primary
      ..strokeWidth = 1.5;
    canvas.drawLine(
        Offset(axisWidth, y), Offset(size.width, y), linePaint);
    if (todayIndex >= 0) {
      canvas.drawCircle(
        Offset(axisWidth + todayIndex * colWidth, y),
        4.5,
        Paint()..color = scheme.primary,
      );
    }
  }

  @override
  bool shouldRepaint(_WeekNowPainter old) =>
      old.scheme != scheme ||
      old.axisWidth != axisWidth ||
      old.colWidth != colWidth ||
      old.todayIndex != todayIndex ||
      old.nowMinutes != nowMinutes ||
      old.pulseOpacity != pulseOpacity;
}
