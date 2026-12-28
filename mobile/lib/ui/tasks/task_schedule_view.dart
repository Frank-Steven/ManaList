import 'package:flutter/material.dart';

import '../../models/task.dart';
import '../../services/database.dart';
import '../../services/task_scale.dart';
import '../../services/undo_service.dart';
import '../messages/message_widgets.dart';
import '../shared/app_tokens.dart';
import 'task_detail_panel.dart';
import 'task_editor.dart';
import 'task_tile.dart';
import 'views/day_view.dart';
import 'views/month_view.dart';
import 'views/schedule_shared.dart';
import 'views/week_view.dart';
import 'views/year_view.dart';
import 'views/yearly_view.dart';
import '../shared/skeleton_list.dart';

/// 任务页·甘特视图宿主（原日程页 SchedulePage，v3 阶段 4 改造；设计 §2，v2.3/v2.4 修订）：
/// 年度/年/月/日四级视图均无限滚动；周视图（granularity=4）为 7×24 固定周窗口
/// （周切换由期导航箭头驱动，纵向滚动）。
///
/// v3 阶段 4 变更：
/// - 粒度不再由本组件内的段选器控制，改由 [granularity] 构造参数下发
///   （任务页顶部「列表/日/周/月/年/年度」切换）；
/// - 详情面板跳依赖/被依赖任务需要跨粒度时经 [onSwitchGranularity] 回调请求
///   宿主（任务页）切换视图模式。
///
/// ui-structure §3/§6.2 收编：本视图不持有 AppBar（由任务页容器统一持有）；
/// 期导航（上一期/标题/下一期）降级为内容首行工具条，「现在」定位上收任务页
/// AppBar actions（经 [goNow] 调用）。
///
/// 历史行为（保持不变）：
/// - 任务加载按可视窗口增量缓存（[onVisibleWindowChanged] 驱动），
///   视图滚动即加载，不再按"当前期"整期重查；
/// - 各视图 onVisibleWindowChanged 上报**精确可视范围**（加载提前量在
///   [_ensureRange] 内统一加），底部任务面板 = 可视范围 ∩ scalesForView
///   放行集合的全部任务；
/// - 标题：年 = 「2026」、月 = 「2026-10」、日 = 「2026-10-14 周三」、周 = 周日期范围。
///
/// 尺度过滤表（§2）：年视图 = quarterly/monthly/weekly；
/// 月视图 = weekly/daily；日视图 = timed；不定时不进甘特视图。
/// 周视图（granularity 4）= 周内实际重叠的 timed/跨日片段（排除 archived/不定时，
/// 不经 scalesForView 白名单）。
class TaskScheduleView extends StatefulWidget {
  /// 0=年度 1=年 2=月 3=日 4=周（由任务页视图切换器下发）。
  final int granularity;

  /// 详情面板跳转需要切到别的粒度时回调（宿主负责换 mode 并重建本组件）。
  final ValueChanged<int>? onSwitchGranularity;

  const TaskScheduleView({
    super.key,
    required this.granularity,
    this.onSwitchGranularity,
  });

  @override
  State<TaskScheduleView> createState() => TaskScheduleViewState();
}

class TaskScheduleViewState extends State<TaskScheduleView>
    with SingleTickerProviderStateMixin {
  /// 当前视图的可视中心（由各视图 onCenterChanged 回写）。
  DateTime _anchor = DateTime.now();

  Task? _selectedTask;

  /// 底部面板模式（v2.5）：false=任务列表（默认），true=任务详情。
  /// 图表点选只选中（列表高亮定位），不直接进详情；列表行点击才进详情。
  bool _detailMode = false;

  /// _jumpToTask 主动换粒度时置位：didUpdateWidget 不重置选中/详情。
  bool _pendingJump = false;

  /// 底部列表行 key（选中任务滚动定位用）。
  final Map<String, GlobalKey> _bottomRowKeys = {};

  /// 当前视图的精确可视范围（各视图 onVisibleWindowChanged 上报，v2.4）——
  /// 用于底部任务面板与标题。
  int? _visStartMs;
  int? _visEndMs;

  /// 增量任务缓存：覆盖 [_cacheStart, _cacheEnd] 区间（按 id 覆盖式合并）。
  final Map<String, Task> _cache = {};
  int? _cacheStart;
  int? _cacheEnd;
  bool _loading = true;

  // ---- P1 性能：_cache 派生列表缓存 ----
  /// _cache 内容版本：任何写入（清空/合并）都递增，用于失效派生列表。
  int _cacheRevision = 0;

  /// 图形 settle 动画的触发版本：**只在用户改动任务**（新建/编辑/删除/
  /// 拖拽/勾选/撤销）时递增，传给 [_GanttSettleTransition]。
  /// 不能用 _cacheRevision——被动加载（切页 reload、滚动增量加载）也会
  /// 递增它，导致每次切回任务页图表都做一次「下沉 6px 再弹回」的动画。
  int _settleRevision = 0;

  /// 甘特区任务列表缓存（键 = _cache 版本 + 当前粒度）。
  ///
  /// 注意：读取端 [_ganttTasks] 必须 lazy memo —— 未命中就**现算并回填**，
  /// 绝不能返回默认空列表，否则会静默降级成「图表整块没任务」。
  List<Task>? _ganttCache;
  int _ganttCacheRevision = -1;
  int _ganttCacheGranularity = -1;
  /// 周视图缓存所属窗口起点毫秒（其它粒度恒 0）；切周后缓存必须重算。
  int _ganttCacheScope = 0;

  final _yearlyKey = GlobalKey<YearlyViewState>();
  final _yearKey = GlobalKey<YearViewState>();
  final _monthKey = GlobalKey<MonthViewState>();
  final _dayKey = GlobalKey<DayViewState>();
  final _weekKey = GlobalKey<WeekViewState>();

  // ---- 甘特 / 底部任务列表分栏：展开/收起双模态（2026-11-01 改为跟随拖拽）----
  //
  // 交互（2026-11-01 改版，替代期导航工具条上的展开/收起按钮）：
  //  · 只有展开/收起两个稳定态；拖拽只是中间态——
  //    状态1（起始+过程）：面板标题栏中心跟随手指移动；
  //    状态2（松手）：按松手位置决定展开/收起，然后动画吸附到对应位置，
  //    所有位置切换都走动画，不做瞬间跳变；
  //  · 标题行整行点击 = 展开/收起切换（与松手吸附同一动画路径）；
  //  · 展开态：列表内容滚动到顶部后继续向下拖拽，面板跟随手指变矮；
  //    收起态：点击展开，或向上拖拽跟随；
  //  · 展开态高度 = 分栏视口的 [_barExpandedRatio]（约屏高 35%），
  //    收起态 = 只留列表标题行（[_barCollapsedH]，含该期任务数与时间范围）；
  //  · 状态按粒度记忆在 State 内（[_barExpandedByGranularity]），不持久化。
  static const _barCollapsedH = 40.0;

  /// 展开高度占分栏视口比例（2026-11-01：0.35 → 0.45，加高任务面板）。
  static const _barExpandedRatio = 0.45;

  /// 分栏容器 key：拖拽时把手指全局坐标换算成面板高度（标题栏中心跟手）。
  final _splitKey = GlobalKey();

  /// 各粒度下底部任务列表是否展开（缺省 = 展开；周视图缺省 = 收起 40dp）。
  final Map<int, bool> _barExpandedByGranularity = {};

  bool get _barExpanded =>
      _barExpandedByGranularity[widget.granularity] ??
      (widget.granularity != 4);

  set _barExpanded(bool v) =>
      _barExpandedByGranularity[widget.granularity] = v;

  /// 面板展开度（0 = 收起，1 = 展开）——常驻控制器，**唯一的中间态载体**：
  /// 拖拽中直接写 value（标题栏中心跟手），松手/点击 animateTo(0/1)。
  /// 旧实现用「可空高度 + 一次性控制器」拼装，取消回调挂不上、动画被
  /// Tab 切换的 TickerMode 打断时都会把面板留在中间高度；常驻控制器
  /// 从结构上保证稳定态只有 0 和 1。
  late final AnimationController _barCtrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 180),
    value: _barExpanded ? 1.0 : 0.0,
  );

  /// 起手时「标题栏中心 − 手指」的纵向差（全局坐标）：
  /// 拖拽中中心点与手指保持同一相对位置，起手瞬间不跳。
  double _dragGrabDelta = 0;

  /// 标题栏拖拽计时：短促拖拽（< [_tapDragMaxMs]ms）视为点击
  /// （用户意图是点标题栏切换，手指只是略有滑动）。
  static const _tapDragMaxMs = 2000;

  /// 轻拨（fling）速度阈值：松手时纵向速度超过它即按方向吸附
  /// （向下 = 收起、向上 = 展开），不再看时长与落点。
  static const _flingVelocity = 600.0;
  final _dragWatch = Stopwatch();

  /// 当前面板高度（由展开度插值，永不停留在中间稳定态）。
  double _barHeight(double vp) {
    final expandedH = vp * _barExpandedRatio;
    return _barCollapsedH +
        (expandedH - _barCollapsedH) * _barCtrl.value.clamp(0.0, 1.0);
  }

  void _barDragStart(double vp, double globalY) {
    _barCtrl.stop();
    _dragWatch
      ..reset()
      ..start();
    final box = _splitBox();
    if (box == null) {
      _dragGrabDelta = 0;
      return;
    }
    final bottom = box.localToGlobal(Offset(0, box.size.height)).dy;
    _dragGrabDelta =
        (bottom - _barHeight(vp) + _barCollapsedH / 2) - globalY;
  }

  RenderBox? _splitBox() {
    final obj = _splitKey.currentContext?.findRenderObject();
    return obj is RenderBox && obj.hasSize ? obj : null;
  }

  /// 把目标高度换算成展开度写进控制器（clamp 到 [0,1]）。
  void _barSetHeight(double h, double vp) {
    final expandedH = vp * _barExpandedRatio;
    final span = expandedH - _barCollapsedH;
    if (span <= 0) return; // 视口异常矮时不做跟随，保持当前稳定态
    _barCtrl.value = ((h - _barCollapsedH) / span).clamp(0.0, 1.0);
  }

  /// 增量拖拽（列表滚到顶部继续下拉的 Overscroll 路径，无全局坐标）：
  /// [dy] 为手指纵向位移（正 = 向下，面板变矮）。
  void _barDragUpdate(double dy, double vp) {
    final expandedH = vp * _barExpandedRatio;
    final span = expandedH - _barCollapsedH;
    _barCtrl.value = (_barCtrl.value - dy / span).clamp(0.0, 1.0);
  }

  /// 标题栏拖拽（有全局坐标）：面板标题栏中心跟随手指移动。
  /// 面板底边固定在视口底部，高度 = 底边 − 手指 + 半标题高（含起手偏差补偿）。
  void _barDragUpdateGlobal(double globalY, double vp) {
    final box = _splitBox();
    if (box == null) return;
    final bottom = box.localToGlobal(Offset(0, box.size.height)).dy;
    _barSetHeight(
        bottom - (globalY + _dragGrabDelta) + _barCollapsedH / 2, vp);
  }

  /// 标题栏拖拽松手（[velocityY] = 松手瞬时纵向速度，正 = 向下）：
  /// ① 轻拨（|速度| > [_flingVelocity]）按方向吸附，向下收起、向上展开；
  /// ② 短促拖拽（< [_tapDragMaxMs]ms）视为点击，直接切换展开/收起；
  /// ③ 否则按松手位置吸附（见 [_barDragEnd]）。
  void _barHeaderDragEnd(double vp, double velocityY) {
    if (velocityY > _flingVelocity) {
      _snapBarTo(false);
      return;
    }
    if (velocityY < -_flingVelocity) {
      _snapBarTo(true);
      return;
    }
    if (_dragWatch.elapsedMilliseconds < _tapDragMaxMs) {
      _snapBarTo(!_barExpanded);
      return;
    }
    _barDragEnd(vp);
  }

  /// 松手：只看松手位置——展开度 ≥ 1/3 吸附展开，否则收起。
  /// 收起检测区域定为下 1/3（2026-11-01：原来是下半，收起过于容易，
  /// 下拉收手势稍过一点就回不来了）。
  void _barDragEnd(double vp) {
    _snapBarTo(_barCtrl.value >= 1 / 3);
  }

  /// 动画吸附到展开/收起稳定态（松手吸附、取消吸附与点击切换共用同一条
  /// 路径，保证面板只有两种稳定状态，拖拽中间值永远不会停留）。
  void _snapBarTo(bool expand) {
    setState(() => _barExpanded = expand);
    _barCtrl.animateTo(expand ? 1.0 : 0.0, curve: Curves.easeOut);
  }

  @override
  void initState() {
    super.initState();
    reload();
  }

  @override
  void dispose() {
    _barCtrl.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(TaskScheduleView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.granularity == widget.granularity) return;
    // B14：换粒度 = 新视图尚未上报，清掉「已上报」标记，
    // 让新粒度首帧仍能播种兜底窗口（B01），不受旧粒度标记影响。
    _windowReportedGranularity = null;
    if (_pendingJump) {
      // _jumpToTask 主动换粒度：选中/详情保留，滚动由 _jumpToTask 自己安排
      _pendingJump = false;
      return;
    }
    // 宿主切换视图模式（纯 Tab 切换）：清选中，锚点重置到现在——
    // 新挂载的视图会自行定位到当前（月/年 scrollToNow、日首帧居中），
    // 不要再跳到旧锚点（2026-11-01 修复：原先这里两帧后 _scrollCurrentTo
    // 旧锚点，视图先正确定位到「现在」又被跳走）。
    setState(() {
      _selectedTask = null;
      _detailMode = false;
      _anchor = DateTime.now();
      // 粒度各有记忆的面板状态：切换后同步控制器（瞬切，不做跨粒度动画）
      _barCtrl.value = _barExpanded ? 1.0 : 0.0;
    });
  }

  /// 布局：**永远铺满屏幕**，自由度只有「底部任务列表展开 / 收起」两态。
  /// 图表 = 视口 − 列表区，不再有页面滚动，也不再有手动拖拽分割线。
  Widget _splitBody(BuildContext context) {
    return LayoutBuilder(builder: (context, constraints) {
      final vp = constraints.maxHeight;
      if (!vp.isFinite || vp <= 0) {
        return Column(children: [
          Expanded(flex: 3, child: _ganttView()),
          Expanded(flex: 2, child: _bottomSection(context, vp)),
        ]);
      }
      return KeyedSubtree(
        key: _splitKey,
        child: Column(children: [
        // 粒度切换：淡出淡入 + 轻微横移过渡。时长与任务页 TabBar 指示器
        // 动画（kTabScrollDuration 300ms）一致，两者同步起跑同步结束。
        Expanded(
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 300),
            switchInCurve: Curves.easeOut,
            switchOutCurve: Curves.easeIn,
            transitionBuilder: (child, anim) => FadeTransition(
              opacity: anim,
              child: SlideTransition(
                position: Tween<Offset>(
                        begin: const Offset(0.04, 0), end: Offset.zero)
                    .animate(anim),
                child: child,
              ),
            ),
            child: KeyedSubtree(
              key: ValueKey('gantt-${widget.granularity}'),
              // 任务数据变化（拖放/新建/编辑/删除落库后 reload）时，
              // 图形层做一次快速 settle 过渡，替代生硬跳变
              child: _GanttSettleTransition(
                revision: _settleRevision,
                child: _ganttView(),
              ),
            ),
          ),
        ),
        // 列表/详情内容滚到顶部后继续下拉 → 面板跟随手指变矮（收起手势）
        NotificationListener<ScrollNotification>(
          onNotification: (n) {
            if (n is OverscrollNotification &&
                n.overscroll < 0 &&
                n.metrics.axis == Axis.vertical) {
              // 列表滚到顶后向下的快速甩动（轻拨）：直接收起整个面板。
              // 拖拽中 velocity 恒为 0，只有惯性滚到边界的甩动才带速度
              //（滚动方向约定：手指向下 = 负速度）。
              if (n.velocity < -_flingVelocity &&
                  _barCtrl.value > 0.001) {
                _snapBarTo(false);
              } else if (_barCtrl.value > 0.001) {
                // 顶部继续下拉且面板还有高度可让：overscroll 为负，累减展开度
                _barDragUpdate(-n.overscroll, vp);
              }
            } else if (n is ScrollEndNotification &&
                n.metrics.axis == Axis.vertical) {
              // 轻拨判定覆盖整个面板（2026-11-01：原先只有标题栏 +
              // 滚到顶后越界两路）：列表/详情任意位置松手时纵向速度超过
              // 阈值即按方向吸附——向下收起、向上展开，不看列表位置。
              // dragDetails 只在拖拽发起的滚动结束时存在，普通惯性
              // 滚动到底的收尾 velocity 已衰减，不会误触发。
              final dy =
                  n.dragDetails?.velocity.pixelsPerSecond.dy ?? 0;
              if (dy > _flingVelocity && _barCtrl.value > 0.001) {
                _snapBarTo(false);
              } else if (dy < -_flingVelocity &&
                  _barCtrl.value < 0.999) {
                _snapBarTo(true);
              } else if (_barCtrl.value > 0 &&
                  _barCtrl.value < 1 &&
                  !_barCtrl.isAnimating) {
                // 展开度停在 (0,1) 且没有吸附动画在进行 = 拖拽松手，必须吸附
                //（普通列表滚动到底/到顶时展开度是 0 或 1，不会误触发）
                _barDragEnd(vp);
              }
            }
            return false;
          },
          // 展开度驱动高度：拖拽/吸附动画经 AnimatedBuilder 逐帧重建
          child: AnimatedBuilder(
            animation: _barCtrl,
            builder: (context, _) => SizedBox(
              height: _barHeight(vp),
              child: _bottomSection(context, vp),
            ),
          ),
        ),
      ]),
      );
    });
  }

  /// _cache 内容变了：递增版本，派生列表（[_ganttTasks]）下次读到时按需重算。
  void _markCacheDirty() => _cacheRevision++;

  /// 初始/全量刷新：清空缓存，加载可视中心 ±2 年。
  Future<void> reload() async {
    _cache.clear();
    _markCacheDirty();
    _cacheStart = null;
    _cacheEnd = null;
    final y = _anchor.year;
    await _ensureRange(
      DateTime(y - 2).millisecondsSinceEpoch,
      DateTime(y + 3).millisecondsSinceEpoch,
    );
    if (!mounted) return;
    setState(() {
      _loading = false;
      final sel = _selectedTask;
      if (sel != null) _selectedTask = _cache[sel.id] ?? sel;
    });
  }

  /// 视口超出缓存范围时增量加载（向两侧各扩一个窗口宽做提前量）。
  Future<void> _ensureRange(int startMs, int endMs) async {
    final cs = _cacheStart, ce = _cacheEnd;
    if (cs != null && ce != null && startMs >= cs && endMs <= ce) return;
    final span = endMs - startMs;
    final ns = (cs == null
            ? startMs
            : (startMs < cs ? startMs : cs)) -
        span;
    final ne =
        (ce == null ? endMs : (endMs > ce ? endMs : ce)) + span;
    final db = AppDatabase.instance;
    // active 为主，done 淡色/划线展示；2026-12（用户定稿）：archived 也进缓存——
    // 图形区不画（_filterByScales 排除），底部任务列表垫底显示（划线+「已归档」）。
    // getTasksOverlapping 无条件包含年度任务，这里按平移后的发生年过滤。
    final results = await Future.wait([
      db.getTasksOverlapping(ns, ne),
      db.getTasksOverlapping(ns, ne, status: TaskStatus.done),
      db.getTasksOverlapping(ns, ne, status: TaskStatus.archived),
    ]);
    final tasks = [...results[0], ...results[1], ...results[2]]
        .where((t) => occurrenceOverlapping(t, ns, ne) != null);
    if (!mounted) return;
    setState(() {
      for (final t in tasks) {
        _cache[t.id] = t;
      }
      _cacheStart =
          _cacheStart == null ? ns : (_cacheStart! < ns ? _cacheStart! : ns);
      _cacheEnd = _cacheEnd == null ? ne : (_cacheEnd! > ne ? _cacheEnd! : ne);
      _markCacheDirty(); // 合并进 _cache 后派生列表失效
    });
  }

  /// 甘特区任务：按当前粒度的尺度过滤表过滤（v2.4：不再对 is_annual
  /// 特判——该概念 UI 下线，老数据按派生尺度进各视图）。
  ///
  /// P1：按（_cache 版本, 粒度）lazy 缓存。原来每次 build 都会对全量 _cache
  /// 重跑 scalesForView + 全表 filter + toList：可视窗口滚动
  /// [_onWindowChanged] 每次 setState 都重来一遍，且下发给子视图的列表
  /// 每帧都是新实例（子视图还得逐项比内容）。命中时直接返回同一个 List。
  List<Task> get _ganttTasks {
    final scope = widget.granularity == 4 ? _weekWindowMs().$1 : 0;
    final cached = _ganttCache;
    if (cached != null &&
        _ganttCacheRevision == _cacheRevision &&
        _ganttCacheGranularity == widget.granularity &&
        _ganttCacheScope == scope) {
      return cached;
    }
    // 未命中：现算并回填（禁止返回默认空列表）
    final List<Task> tasks;
    if (widget.granularity == 4) {
      // 周视图：周内实际重叠的全部 timed/跨日片段（active/done，排除 archived）。
      final (ws, we) = _weekWindowMs();
      tasks = weekGridTasks(_cache.values, ws, we);
    } else {
      tasks = _filterByScales(_ganttScaleView);
    }
    _ganttCache = tasks;
    _ganttCacheRevision = _cacheRevision;
    _ganttCacheGranularity = widget.granularity;
    _ganttCacheScope = scope;
    return tasks;
  }

  /// 周视图当前窗口 [ws, we)：以视图上报的 _visStartMs 所在周的周一 00:00 为准，
  /// 尚未上报时由 _anchor 推算。
  (int, int) _weekWindowMs() {
    final vs = _visStartMs;
    final ws = vs != null
        ? weekStartFor(DateTime.fromMillisecondsSinceEpoch(vs))
        : weekStartFor(_anchor);
    final we = weekEndFor(ws);
    return (ws.millisecondsSinceEpoch, we.millisecondsSinceEpoch);
  }

  /// 当前粒度对应的尺度放行集合名（与 [_filterByScales] 入参同一套映射）。
  String get _ganttScaleView => switch (widget.granularity) {
        0 => 'yearly',
        1 => 'year',
        2 => 'month',
        _ => 'day',
      };

  List<Task> _filterByScales(String view) {
    final scales = scalesForView(view);
    return _cache.values
        // 2026-12：已归档只进底部列表垫底，图形区不画任务条
        .where((t) =>
            t.status != TaskStatus.archived &&
            scales.contains(deriveTaskScale(t.startAt, t.endAt, kind: t.kind)))
        .toList();
  }

  /// 底部任务列表板块（v2.4 §13 修订）：当前**可视时间范围**内、且尺度在
  /// 当前视图放行集合（scalesForView）内的全部任务，不再限定单一尺度。
  /// 2026-11-01：已完成任务也显示（原先 active-only 过滤，面板里看不到
  /// 已完成项）；2026-12（用户定稿）：已归档也显示——未完成在前、已完成
  /// 随后、已归档垫底（TaskTile 渲染为划线 + 「已归档」chip），
  /// 各组内按开始时间排序。
  List<Task> get _bottomTasks {
    if (widget.granularity == 4) {
      final (ws, we) = _weekWindowMs();
      return weekListTasks(_cache.values, ws, we);
    }
    final viewName =
        const ['yearly', 'year', 'month', 'day'][widget.granularity];
    final scales = scalesForView(viewName);
    final vs = _visStartMs, ve = _visEndMs;
    if (vs == null || ve == null) return const [];
    return _cache.values
        .where((t) =>
            t.startAt != null &&
            scales.contains(deriveTaskScale(t.startAt, t.endAt, kind: t.kind)) &&
            occurrenceOverlapping(t, vs, ve) != null)
        .toList()
      ..sort((a, b) {
        // 组序：active = 0，done = 1，archived = 2（垫底）
        int groupOf(Task t) => switch (t.status) {
              TaskStatus.done => 1,
              TaskStatus.archived => 2,
              _ => 0,
            };
        final g = groupOf(a) - groupOf(b);
        if (g != 0) return g;
        return a.startAt!.compareTo(b.startAt!);
      });
  }

  void _showUndoSnack(String label) {
    showUndoSnackBar(context, label, onUndone: () async {
      // 撤销本身也是用户改动，同样走 settle 过渡
      _settleRevision++;
      await reload();
    });
  }

  Future<void> _editTask(Task task) async {
    final result = await showTaskEditor(context, existing: task);
    if (result == null || !mounted) return;
    final db = AppDatabase.instance;
    if (result.deleted) {
      // 删除前快照锚点行 + 依赖边（v18），撤销时整体复原。
      final snapshot = await db.snapshotTaskDeletion([task.id]);
      await db.deleteTasks([task.id]);
      UndoService.instance.register(
        label: '已删除',
        undo: () async {
          await db.insertTask(task);
          await db.restoreTaskDeletionSnapshot(snapshot);
        },
      );
      if (!mounted) return; // P3-5：删除后可能已离开页面
      setState(() => _selectedTask = null);
      _detailMode = false;
      _settleRevision++; // 用户改动 → 图形 settle 过渡
      await reload();
      if (mounted) _showUndoSnack('已删除');
    } else if (result.task != null) {
      await db.updateTask(result.task!);
      UndoService.instance.register(
        label: '已保存',
        undo: () async {
          await db.updateTask(task);
        },
      );
      _settleRevision++;
      await reload();
      if (mounted) _showUndoSnack('已保存');
    }
  }

  Future<void> _createTask(
      {int? seedStartAt, int? seedEndAt, String? seedKind}) async {
    final result = await showTaskEditor(context,
        seedStartAt: seedStartAt, seedEndAt: seedEndAt, seedKind: seedKind);
    final task = result?.task;
    if (result == null || result.deleted || task == null || !mounted) return;
    final db = AppDatabase.instance;
    await db.insertTask(task);
    UndoService.instance.register(
      label: '已新建',
      undo: () async {
        await db.deleteTasks([task.id]);
      },
    );
    _settleRevision++;
    await reload();
    if (mounted) _showUndoSnack('已新建');
  }

  /// 拖拽落库：更新时间 + 撤销（恢复旧任务）+ 刷新。
  Future<void> _moveTask(Task task, int newStartMs, int? newEndMs) async {
    final updated = task.copyWith(
      startAt: () => newStartMs,
      endAt: () => newEndMs,
    );
    final db = AppDatabase.instance;
    await db.updateTask(updated);
    UndoService.instance.register(
      label: '已调整时间',
      undo: () => db.updateTask(task),
    );
    _settleRevision++;
    await reload();
    if (mounted) _showUndoSnack('已调整时间');
  }

  /// 勾选完成/取消完成（底部板块，设计 §2 行 UI 照搬待办列表）。
  Future<void> _toggleDone(Task task) =>
      toggleTaskDoneWithUndo(context, task, onChanged: () {
        _settleRevision++;
        return reload();
      });

  /// 详情面板中点依赖/被依赖任务：按目标任务的尺度切换到能展示它的粒度并定位，
  /// 选中并展示其详情。跨粒度时经 [TaskScheduleView.onSwitchGranularity]
  /// 请宿主换 mode（v3 阶段 4；年度尺度任务落到年度视图）。
  void _jumpToTask(Task t) {
    final s = t.startAt;
    if (s == null) return; // 不定时任务在甘特无视图可跳
    final g = switch (deriveTaskScale(t.startAt, t.endAt, kind: t.kind)) {
      'yearly' => 0,
      'quarterly' || 'monthly' => 1,
      'weekly' || 'daily' => 2,
      _ => 3,
    };
    setState(() {
      _selectedTask = t;
      _detailMode = true;
      _anchor = DateTime.fromMillisecondsSinceEpoch(s);
      _barExpandedByGranularity[g] = true; // 详情需要列表区空间，强制展开
    });
    if (g != widget.granularity) {
      _pendingJump = true;
      widget.onSwitchGranularity?.call(g);
    } else {
      // 同粒度：面板动画展开（跨粒度的由 didUpdateWidget 同步控制器）
      _barCtrl.animateTo(1.0, curve: Curves.easeOut);
    }
    _afterTwoFrames(() {
      switch (g) {
        case 0:
          _yearlyKey.currentState?.scrollToTask(t);
        case 1:
          _yearKey.currentState?.scrollToTask(t);
        case 2:
          _monthKey.currentState?.scrollToTask(t);
        case 3:
          _dayKey.currentState?.scrollToTask(t);
      }
    });
  }

  /// 等两帧再定位：第一帧新视图挂载（其首帧 scrollToNow），第二帧覆盖到目标。
  void _afterTwoFrames(VoidCallback fn) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      WidgetsBinding.instance.addPostFrameCallback((_) => fn());
    });
  }

  /// 图表点选（v2.5）：只选中——图表描边 + 底部列表滚动高亮定位，
  /// 不直接打开详情；空白取消选中时详情模式一并退出。
  void _onTaskSelected(Task? t) {
    setState(() {
      _selectedTask = t;
      if (t == null) {
        _detailMode = false;
      }
    });
    if (t == null) {
      // 周视图：取消选中回默认 B（收起 40dp）；其它粒度保持原状。
      if (widget.granularity == 4) _snapBarTo(false);
      return;
    }
    // 周视图：选中任务自动展开面板 A（45%）；其它粒度保持原行为。
    if (widget.granularity == 4 && !_barExpanded) _snapBarTo(true);
    // 选中的任务应当就在底部列表（同一可视范围 ∩ 尺度集合）；
    // 边界情况（拖拽出可视范围等）给短暂提示
    if (!_bottomTasks.any((e) => e.id == t.id)) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(
            content: Text('该任务不在当前可视范围的任务列表中'),
            duration: Duration(seconds: 2)));
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _ensureBottomRowVisible(t.id);
      if (widget.granularity == 4) _ensureWeekRowAfterPanelExpansion(t.id);
    });
  }

  void _ensureBottomRowVisible(String id) {
    final ctx = _bottomRowKeys[id]?.currentContext;
    if (ctx == null) return;
    Scrollable.ensureVisible(
      ctx,
      duration: const Duration(milliseconds: 300),
      curve: Curves.easeOut,
      alignment: 0.5,
    );
  }

  /// 周视图选中后面板从 40dp 动画展开到 45%，行高变化后补一次 ensureVisible
  /// （不用 Timer：监听控制器动画结束）。
  void _ensureWeekRowAfterPanelExpansion(String id) {
    if (!_barCtrl.isAnimating) return;
    late AnimationStatusListener listener;
    listener = (status) {
      if (_barCtrl.isAnimating) return;
      _barCtrl.removeStatusListener(listener);
      if (mounted && _detailMode == false && _selectedTask?.id == id) {
        _ensureBottomRowVisible(id);
      }
    };
    _barCtrl.addStatusListener(listener);
  }

  /// 可视窗口变化：记录精确可视范围（底部面板/标题用）+ 增量加载。
  void _onWindowChanged(int startMs, int endMs) {
    // B14：记下这次上报属于哪个粒度 —— 同粒度此后不得再用整日推算覆盖。
    _windowReportedGranularity = widget.granularity;
    setState(() {
      _visStartMs = startMs;
      _visEndMs = endMs;
      if (widget.granularity == 4) {
        // 切周后原选中任务不在新周：取消选中/退出详情（面板高度状态不动）。
        final sel = _selectedTask;
        if (sel != null) {
          final stillThere = weekListTasks(_cache.values, startMs, endMs)
              .any((t) => t.id == sel.id);
          if (!stillThere) {
            _selectedTask = null;
            _detailMode = false;
          }
        }
      }
    });
    _ensureRange(startMs, endMs);
  }

  /// 兜底窗口（B01，2026-10-20）：各视图的可视范围是首帧 post-frame 才上报的，
  /// 在那之前 `_visStartMs/_visEndMs` 为 null，`_bottomTasks` 直接返回空数组 ——
  /// 表现就是「刚进视图，底部显示任务 0，图上明明有任务」。
  /// 这里按当前粒度与锚点推算一个合理的默认窗口，视图上报后再被真实值覆盖。
  String _windowSeedKey = '';

  /// B14（2026-11-02）：最近一次**真实窗口上报**所属的粒度（null = 还没有过）。
  ///
  /// 同一粒度一旦上报过真实窗口，就不得再因 anchor/中心日变化用「anchor 当天整日」
  /// 覆盖它：日视图窗口跨午夜时可视中心会落到次日，anchor 换日会再次触发播种，
  /// 把刚上报的 22:30–01:30 覆盖成「次日 00:00–24:00」，于是前一日 20:00–23:00
  /// 的任务从底部面板消失（2026-10-21 真机 B14）。
  /// 粒度切换后本值不等于新粒度，新粒度首帧仍会正常播种（B01 兜底保留）。
  int? _windowReportedGranularity;

  void _maybeSeedWindow() {
    // B14：本粒度已有真实上报 → 不播种、不覆盖（否则会把真实窗口改回整日推算）。
    if (_windowReportedGranularity == widget.granularity) return;
    final key =
        '${widget.granularity}|${_anchor.year}-${_anchor.month}-${_anchor.day}';
    if (_visStartMs != null && _windowSeedKey == key) return;
    _windowSeedKey = key;
    final a = _anchor;
    late DateTime s, e;
    switch (widget.granularity) {
      case 0: // 年度视图：±20 年（与标题区间一致）
        s = DateTime(a.year - 20);
        e = DateTime(a.year + 21);
      case 1: // 年视图
        s = DateTime(a.year);
        e = DateTime(a.year + 1);
      case 2: // 月视图
        s = DateTime(a.year, a.month);
        e = DateTime(a.year, a.month + 1);
      case 4: // 周视图：整周 [周一 00:00, 下周一 00:00)
        final ws = weekStartFor(a);
        s = ws;
        e = weekEndFor(ws);
      default: // 日视图
        s = DateTime(a.year, a.month, a.day);
        e = DateTime(a.year, a.month, a.day + 1);
    }
    _visStartMs = s.millisecondsSinceEpoch;
    _visEndMs = e.millisecondsSinceEpoch;
  }

  /// 标题栏箭头平移：年度 ±20 年、年 ±1 年、月 ±1 月、日 ±1 天。
  /// 按钮触发的定位平滑滚动（2026-11-01：原先硬跳，图形位置突变）。
  void _shiftPeriod(int delta) {
    if (widget.granularity == 4) {
      final base = _visStartMs != null
          ? DateTime.fromMillisecondsSinceEpoch(_visStartMs!)
          : _anchor;
      final ws = weekStartFor(base);
      final target = DateTime(ws.year, ws.month, ws.day + 7 * delta);
      final week = _weekKey.currentState;
      if (week != null) {
        // WeekView 自管显示周并保留纵向滚动偏移，立即回传整周窗口/周中心；
        // 选中清理在 _onWindowChanged 中统一处理。
        week.scrollTo(target, animated: true, keepScroll: true);
      } else {
        setState(() => _anchor = target);
      }
      return;
    }
    final target = switch (widget.granularity) {
      0 => DateTime(_anchor.year + delta * 20, _anchor.month),
      1 => DateTime(_anchor.year + delta, _anchor.month),
      2 => DateTime(_anchor.year, _anchor.month + delta),
      // B35：日切期只改日期，**继承当前可视中心的本地时分**（不再构造目标日 00:00）。
      // 否则 ±1 天会把视口中心甩到午夜，与首帧/「现在」的居中语义不一致。
      _ => DateTime(_anchor.year, _anchor.month, _anchor.day + delta,
          _anchor.hour, _anchor.minute, _anchor.second, _anchor.millisecond,
          _anchor.microsecond),
    };
    setState(() => _anchor = target);
    _scrollCurrentTo(target, animated: true);
  }

  /// 滚动当前粒度视图到指定日期（[animated] = 平滑滚动，按钮定位用）。
  void _scrollCurrentTo(DateTime target, {bool animated = false}) {
    switch (widget.granularity) {
      case 0:
        _yearlyKey.currentState?.scrollTo(target, animated: animated);
      case 1:
        _yearKey.currentState?.scrollTo(target, animated: animated);
      case 2:
        _monthKey.currentState?.scrollTo(target, animated: animated);
      case 3:
        _dayKey.currentState?.scrollTo(target, animated: animated);
      case 4:
        _weekKey.currentState
            ?.scrollTo(target, animated: animated, keepScroll: true);
    }
  }

  /// 任务页 AppBar「现在」入口（ui-structure §6.2：仅甘特模式显示）。
  void goNow() => _goNow();

  void _goNow() {
    if (widget.granularity == 4) {
      // 周视图「现在」：回当前自然周、默认面板 B、清选中/详情、脉冲定位。
      setState(() {
        _selectedTask = null;
        _detailMode = false;
        _anchor = weekStartFor(DateTime.now());
      });
      _snapBarTo(false);
      _weekKey.currentState?.scrollToNow(animated: true);
      return;
    }
    switch (widget.granularity) {
      case 0:
        _yearlyKey.currentState?.scrollToNow(animated: true);
      case 1:
        _yearKey.currentState?.scrollToNow(animated: true);
      case 2:
        _monthKey.currentState?.scrollToNow(animated: true);
      case 3:
        _dayKey.currentState?.scrollToNow(animated: true);
    }
  }

  /// AppBar 标题（v2.4）：年 = 「2026」；月 = 「2026-10」；日 = 「2026-10-14 周三」。
  String get _title {
    switch (widget.granularity) {
      case 0:
        final vs = _visStartMs, ve = _visEndMs;
        if (vs != null && ve != null) {
          final first = DateTime.fromMillisecondsSinceEpoch(vs).year;
          final last =
              DateTime.fromMillisecondsSinceEpoch(ve - 1).year;
          return '$first–$last';
        }
        return '${_anchor.year - 10}–${_anchor.year + 9}';
      case 2:
        final m = _anchor.month.toString().padLeft(2, '0');
        return '${_anchor.year}-$m';
      case 3:
        const weekdays = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];
        final mo = _anchor.month.toString().padLeft(2, '0');
        final d = _anchor.day.toString().padLeft(2, '0');
        return '${_anchor.year}-$mo-$d ${weekdays[_anchor.weekday - 1]}';
      case 4:
        final ws = _visStartMs != null
            ? weekStartFor(DateTime.fromMillisecondsSinceEpoch(_visStartMs!))
            : weekStartFor(_anchor);
        return formatWeekRange(ws);
      default:
        return '${_anchor.year}';
    }
  }

  /// 周视图：再次点已选块直接进详情（面板保持/展开 A）。
  void _onTaskDetailRequested(Task t) {
    setState(() {
      _selectedTask = t;
      _detailMode = true;
    });
    if (widget.granularity == 4 && !_barExpanded) _snapBarTo(true);
  }

  /// 周视图：长按空白 → 新建 range 任务，预填 seedStartAt 与 +1h 结束时刻。
  void _onWeekBlankLongPress(int seedStartAtMs) {
    _createTask(
      seedStartAt: seedStartAtMs,
      seedEndAt: seedStartAtMs + kWeekBlankSeedDurationMs,
      seedKind: TaskKind.range,
    );
  }

  Widget _ganttView() {
    final tasks = _ganttTasks;
    switch (widget.granularity) {
      case 0:
        return YearlyView(
          key: _yearlyKey,
          tasks: tasks,
          selectedTaskId: _selectedTask?.id,
          onTaskSelected: _onTaskSelected,
          onTaskMoved: _moveTask,
          onYearTap: (year) {
            final target = DateTime(year, 7);
            setState(() => _anchor = target);
            _pendingJump = true; // 下钻自带定位（下方 scrollTo），跳过 didUpdateWidget
            widget.onSwitchGranularity?.call(1);
            _afterTwoFrames(() => _yearKey.currentState?.scrollTo(target));
          },
          onVisibleWindowChanged: _onWindowChanged,
          onCenterChanged: (c) => setState(() => _anchor = c),
        );
      case 2:
        return MonthView(
          key: _monthKey,
          tasks: tasks,
          selectedTaskId: _selectedTask?.id,
          onTaskSelected: _onTaskSelected,
          onDayTap: (ms) {
            final d = DateTime.fromMillisecondsSinceEpoch(ms);
            final target = DateTime(d.year, d.month, d.day);
            setState(() => _anchor = target);
            _pendingJump = true;
            widget.onSwitchGranularity?.call(3);
            _afterTwoFrames(() => _dayKey.currentState?.scrollTo(target));
          },
          onTaskMoved: _moveTask,
          onBlankLongPress: (ms) => _createTask(
            seedStartAt: ms + const Duration(hours: 9).inMilliseconds,
            seedKind: TaskKind.point,
          ),
          onVisibleWindowChanged: _onWindowChanged,
          onCenterChanged: (c) => setState(() => _anchor = c),
        );
      case 3:
        return DayView(
          key: _dayKey,
          tasks: tasks,
          selectedTaskId: _selectedTask?.id,
          onTaskSelected: _onTaskSelected,
          onTaskMoved: _moveTask,
          onBlankLongPress: (ms) => _createTask(
            seedStartAt: ms,
            seedKind: TaskKind.point,
          ),
          onVisibleWindowChanged: _onWindowChanged,
          onCenterChanged: (c) => setState(() => _anchor = c),
        );
      case 4:
        return WeekView(
          key: _weekKey,
          tasks: tasks,
          selectedTaskId: _selectedTask?.id,
          onTaskSelected: _onTaskSelected,
          onTaskDetailRequested: _onTaskDetailRequested,
          onBlankLongPress: _onWeekBlankLongPress,
          onVisibleWindowChanged: _onWindowChanged,
          onCenterChanged: (c) => setState(() => _anchor = c),
        );
      default:
        return YearView(
          key: _yearKey,
          tasks: tasks,
          selectedTaskId: _selectedTask?.id,
          onTaskSelected: _onTaskSelected,
          onMonthTap: (ms) {
            final m = DateTime.fromMillisecondsSinceEpoch(ms);
            final target = DateTime(m.year, m.month, 15);
            setState(() => _anchor = target);
            _pendingJump = true;
            widget.onSwitchGranularity?.call(2);
            _afterTwoFrames(() => _monthKey.currentState?.scrollTo(target));
          },
          onTaskMoved: _moveTask,
          onBlankLongPress: (ms) {
            final m = DateTime.fromMillisecondsSinceEpoch(ms);
            _createTask(
              seedStartAt:
                  DateTime(m.year, m.month, 1, 9).millisecondsSinceEpoch,
              seedKind: TaskKind.range,
            );
          },
          onVisibleWindowChanged: _onWindowChanged,
          onCenterChanged: (c) => setState(() => _anchor = c),
        );
    }
  }

  /// 底部板块（2026-11-01 拖拽版）：收起态只留标题行（点击展开 / 上拖跟随）；
  /// 展开态 = 详情模式 TaskDetailPanel（带返回按钮）或可视范围任务列表
  /// （选中行高亮，点击行进详情），内容滚到顶部后继续下拉 = 面板跟随手指收起。
  Widget _bottomSection(BuildContext context, double vp) {
    // 收起稳定态（展开度 0）只渲染标题行；吸附动画/拖拽中保持完整内容
    if (_barCtrl.value <= 0) {
      return Column(children: [
        const Divider(height: 1),
        _dragHandleHeader(context, vp, _bottomTasks.length),
      ]);
    }
    final selected = _selectedTask;
    if (_detailMode && selected != null) {
      return Column(children: [
        const Divider(height: 1),
        Expanded(
          child: SingleChildScrollView(
            // Clamping：顶部继续下拉时发 OverscrollNotification（收起手势）；
            // 底部 88px 空白给悬浮「+」按钮让位
            padding: const EdgeInsets.only(bottom: 88),
            physics: const AlwaysScrollableScrollPhysics(
                parent: ClampingScrollPhysics()),
            child: TaskDetailPanel(
              key: ValueKey(selected.id),
              task: selected,
              onClose: () => setState(() => _detailMode = false),
              onEdit: () => _editTask(selected),
              onOpenTask: _jumpToTask,
              onChanged: () async {
                _settleRevision++; // 依赖边变更 → 图形 settle 过渡
                await reload();
              },
            ),
          ),
        ),
      ]);
    }
    final tasks = _bottomTasks;
    return Column(
      children: [
        const Divider(height: 1),
        _dragHandleHeader(context, vp, tasks.length),
        Expanded(
          child: tasks.isEmpty
              // 空态也要可滚动（2026-11-01：原先纯 Center 不发滚动通知，
              // 空面板的下拉跟手与轻拨收起全部失效）——用与列表相同的
              // AlwaysScrollable + Clamping，让 Overscroll/ScrollEnd
              // 通知照常冒泡到面板手势层。
              ? LayoutBuilder(
                  builder: (context, c) => SingleChildScrollView(
                    physics: const AlwaysScrollableScrollPhysics(
                        parent: ClampingScrollPhysics()),
                    child: ConstrainedBox(
                      constraints:
                          BoxConstraints(minHeight: c.maxHeight),
                      child: Center(
                        child: Text('无',
                            style: TextStyle(
                                color: Theme.of(context)
                                    .colorScheme
                                    .onSurfaceVariant)),
                      ),
                    ),
                  ),
                )
              : ListView.builder(
                  // AlwaysScrollable + Clamping：短列表滚到顶部继续下拉时
                  // 也能发 OverscrollNotification（面板跟随手指收起）；
                  // 底部 88px 空白给悬浮「+」按钮让位，内容可继续上滚
                  padding: const EdgeInsets.only(bottom: 88),
                  physics: const AlwaysScrollableScrollPhysics(
                      parent: ClampingScrollPhysics()),
                  itemCount: tasks.length,
                  itemBuilder: (context, i) {
                    final task = tasks[i];
                    final isArchived = task.status == TaskStatus.archived;
                    return TaskTile(
                      key: _bottomRowKeys.putIfAbsent(
                          task.id, () => GlobalKey()),
                      task: task,
                      // 2026-12：已归档垫底行渲染为划线 + 「已归档」chip，
                      // 不显示完成勾选（TaskTile 内部处理）
                      archived: isArchived,
                      selected: task.id == _selectedTask?.id,
                      onTap: () {
                        // 详情需要列表区空间：若当前收起则顺手动画展开
                        _snapBarTo(true);
                        setState(() {
                          _selectedTask = task;
                          _detailMode = true;
                        });
                      },
                      onToggleDone:
                          isArchived ? null : () => _toggleDone(task),
                      onShowSource: task.sourceMessageId == null
                          ? null
                          : () => _showSourceMessage(task.sourceMessageId!),
                    );
                  },
                ),
        ),
      ],
    );
  }

  /// 标题栏显示的时间范围（2026-11-01：要求较具体）——面板覆盖的是
  /// 当前可视窗口 ∩ 尺度集合的任务，范围即各视图上报的精确可视窗口：
  /// 日 = 「08:00 – 20:00」、月 = 「9月28日 – 11月1日」、
  /// 年 = 「2025年11月 – 2027年1月」、年度 = 「2006 – 2046」。
  String get _panelRangeLabel {
    final vs = _visStartMs, ve = _visEndMs;
    if (vs == null || ve == null || ve <= vs) return '';
    final s = DateTime.fromMillisecondsSinceEpoch(vs);
    String two(int v) => v.toString().padLeft(2, '0');
    switch (widget.granularity) {
      case 3: // 日：窗口右端是排他的整点边界，直接取 ve 更像「到 20:00」
        final e = DateTime.fromMillisecondsSinceEpoch(ve);
        return '${two(s.hour)}:${two(s.minute)} – ${two(e.hour)}:${two(e.minute)}';
      case 2: // 月：右端减 1ms 落到最后一格
        final e = DateTime.fromMillisecondsSinceEpoch(ve - 1);
        return '${s.month}月${s.day}日 – ${e.month}月${e.day}日';
      case 1:
        final e = DateTime.fromMillisecondsSinceEpoch(ve - 1);
        return '${s.year}年${s.month}月 – ${e.year}年${e.month}月';
      case 4: // 周：周一起始的整周范围（右端减 1ms 落到周日）
        final e = DateTime.fromMillisecondsSinceEpoch(ve - 1);
        return '${s.month}月${s.day}日 – ${e.month}月${e.day}日';
      default:
        final e = DateTime.fromMillisecondsSinceEpoch(ve - 1);
        return '${s.year} – ${e.year}';
    }
  }

  /// 列表标题行：整行点击 = 展开/收起切换（与松手吸附同一动画路径）；
  /// 纵向拖拽时标题栏中心跟随手指（中间态），松手按位置吸附
  /// （展开区域上半 → 展开，否则收起）。
  Widget _dragHandleHeader(BuildContext context, double vp, int count) {
    final draggable = vp.isFinite && vp > 0;
    final cs = Theme.of(context).colorScheme;
    final range = _panelRangeLabel;
    // 周视图收起态（B）标题行只留「任务」+数量，隐藏右侧周范围文字。
    final hideWeekRange = widget.granularity == 4 && !_barExpanded;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      // 两态都响应点击：收起态展开、展开态收起（吸附动画与拖拽松手同路径）
      onTap: () => _snapBarTo(!_barExpanded),
      onVerticalDragStart:
          draggable ? (d) => _barDragStart(vp, d.globalPosition.dy) : null,
      onVerticalDragUpdate: draggable
          ? (d) => _barDragUpdateGlobal(d.globalPosition.dy, vp)
          : null,
      onVerticalDragEnd: draggable
          ? (d) => _barHeaderDragEnd(vp, d.primaryVelocity ?? 0)
          : null,
      // 手势被抢走（系统手势/多指）也要吸附回稳定态，不留中间高度。
      // 取消不是用户主动松手，按位置吸附（不做短拖拽=点击判定）
      onVerticalDragCancel: draggable ? () => _barDragEnd(vp) : null,
      child: SizedBox(
        // 上方恒有 Divider(height:1)：标题行让出 1px，否则收起态
        // 1 + 40 > 面板高 40，底部报 Bottom overflowed by 1.00 pixels
        height: _barCollapsedH - 1,
        child: Padding(
          // ux-improvements §3：右缘统一 kEdgeMargin；时间范围贴右缘对齐——
          // 旧写法 Spacer+Flexible 各占 1 份弹性空间，文本最长只能占剩余
          // 宽度的一半，看起来就像「左对齐在一个固定位置」而非右对齐。
          padding: const EdgeInsets.fromLTRB(kEdgeMargin, 6, kEdgeMargin, 2),
          child: Row(
            children: [
              Text('任务', style: Theme.of(context).textTheme.titleSmall),
              const SizedBox(width: 8),
              Text('$count',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant)),
              const Spacer(),
              if (range.isNotEmpty && !hideWeekRange)
                Text(
                  range,
                  maxLines: 1,
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: cs.onSurfaceVariant),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showSourceMessage(String messageId) async {
    final msg = await AppDatabase.instance.getMessageById(messageId);
    if (!mounted) return;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(msg?.title ?? '来源消息'),
        content: SingleChildScrollView(
            child: Text(msg == null ? '原文已不存在' : msg.body)),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('关闭')),
        ],
      ),
    );
  }

  /// 期标题：周视图用日期范围（当前周带「本周」徽标，超长自适应缩放）；
  /// 其它粒度保持原纯文本样式/主题默认字色。
  Widget _periodTitle(BuildContext context) {
    if (widget.granularity != 4) return Text(_title);
    final cs = Theme.of(context).colorScheme;
    final ws = _visStartMs != null
        ? weekStartFor(DateTime.fromMillisecondsSinceEpoch(_visStartMs!))
        : weekStartFor(_anchor);
    final current = isCurrentWeek(ws);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: LayoutBuilder(
            builder: (context, constraints) {
              final textScaler = MediaQuery.textScalerOf(context);
              TextStyle styleAt(double size) => TextStyle(
                    fontSize: size,
                    fontWeight: FontWeight.w600,
                    color: current ? cs.onSurface : cs.onSurfaceVariant,
                  );
              bool tooWide(double size) {
                final painter = TextPainter(
                  text: TextSpan(text: _title, style: styleAt(size)),
                  maxLines: 1,
                  textDirection: Directionality.of(context),
                  textScaler: textScaler,
                )..layout();
                final over = painter.width > constraints.maxWidth + 1;
                painter.dispose();
                return over;
              }

              // 原型 fitTitle：16px 起每次 -0.5，最低 11px；仍放不下交给
              // TextOverflow.ellipsis（1.3 字号下同样不溢出）。
              var fontSize = 16.0;
              while (fontSize > 11 && tooWide(fontSize)) {
                fontSize -= 0.5;
              }
              return Text(
                _title,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                style: styleAt(fontSize),
              );
            },
          ),
        ),
        if (current) ...[
          const SizedBox(width: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
            decoration: BoxDecoration(
              color: cs.primaryContainer,
              borderRadius: BorderRadius.circular(4),
            ),
            child: Text(
              '本周',
              style: TextStyle(
                fontSize: 10,
                fontWeight: FontWeight.w500,
                height: 1.2,
                color: cs.onPrimaryContainer,
              ),
            ),
          ),
        ],
      ],
    );
  }

  /// 期导航首行工具条（原 AppBar 标题 Row 降级而来）：上一期/标题/下一期。
  /// 底部任务列表的展开/收起改为面板自身拖拽手势（2026-11-01），
  /// 「现在」已上收任务页 AppBar actions（ui-structure §6.2）。
  Widget _buildPeriodHeader() {
    return SizedBox(
      height: 48,
      child: Row(children: [
        IconButton(
          tooltip: '上一期',
          visualDensity: VisualDensity.compact,
          onPressed: () => _shiftPeriod(-1),
          icon: const Icon(Icons.chevron_left),
        ),
        Expanded(child: Center(child: _periodTitle(context))),
        IconButton(
          tooltip: '下一期',
          visualDensity: VisualDensity.compact,
          onPressed: () => _shiftPeriod(1),
          icon: const Icon(Icons.chevron_right),
        ),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    // B01：视图还没上报可视窗口时，先用推算窗口，避免底部「任务 0」闪一下
    _maybeSeedWindow();

    // ui-structure §3：内嵌视图不持有 AppBar（由任务页容器统一持有）。
    return Scaffold(
      body: Column(
        children: [
          _buildPeriodHeader(),
          const Divider(height: 1),
          if (_loading)
            // F4 §3.3-10：骨架屏替代转圈（延迟出现，防闪）
            const Expanded(
                child: DeferredSkeletonList(
                    loading: true, child: SizedBox.shrink()))
          else
            // 甘特图 + 底部任务列表（展开/收起双模态，无拖拽分割线）。
            Expanded(child: _splitBody(context)),
        ],
      ),
    );
  }
}

/// 甘特图形层的数据变化过渡（2026-11-01）：任务拖放/新建/编辑落库后
/// 任务条会跳到新位置——视图是 CustomPainter 渲染，逐条任务插值成本
/// 高，这里对整层做一次快速「淡入 + 轻微上移」settle 动画，让图形
/// 变化读起来是连续过渡而不是生硬跳变。[revision] 变化时重放一次。
/// 传入的是「用户改动版本」（被动加载不递增）：切页 reload / 滚动增量
/// 加载不会触发本动画（修复：原先接缓存版本，每次切回任务页图表都会
/// 下沉 6px 再弹回）。
class _GanttSettleTransition extends StatefulWidget {
  final int revision;
  final Widget child;

  const _GanttSettleTransition({required this.revision, required this.child});

  @override
  State<_GanttSettleTransition> createState() =>
      _GanttSettleTransitionState();
}

class _GanttSettleTransitionState extends State<_GanttSettleTransition>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 200), value: 1);

  @override
  void didUpdateWidget(_GanttSettleTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.revision != widget.revision) {
      _ctrl.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _ctrl,
      builder: (context, child) => Opacity(
        opacity: 0.55 + 0.45 * _ctrl.value,
        child: Transform.translate(
          offset: Offset(0, 6 * (1 - _ctrl.value)),
          child: child,
        ),
      ),
      child: widget.child,
    );
  }
}
