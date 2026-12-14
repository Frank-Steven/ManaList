import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/data/latest_all.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

import '../models/task.dart';
import 'database.dart';
import '../services/app_log.dart';

/// 是否该为这个任务排提醒：active + 有未来的 start_at。纯函数，便于单测。
bool shouldScheduleReminder(Task task, {required int nowMs}) {
  if (task.status != TaskStatus.active) return false;
  final s = task.startAt;
  if (s == null) return false;
  return s > nowMs;
}

/// 依据是否具备精确闹钟权限选择调度模式：未授权时降级为不精确。
/// 纯函数，使「降级」这件事能在单测里断言（P1-5）。
AndroidScheduleMode scheduleModeFor({required bool exactAllowed}) =>
    exactAllowed
        ? AndroidScheduleMode.exactAllowWhileIdle
        : AndroidScheduleMode.inexactAllowWhileIdle;

/// 「完成」动作 id：常驻/闹钟通知上的按钮，把任务置 done。
const kReminderActionComplete = 'complete';

/// 「关闭」动作 id：常驻/闹钟通知上的按钮，仅撤下通知。
const kReminderActionDismiss = 'dismiss';

/// 按提醒档位构造 Android 通知详情。纯函数，便于单测三档字段差异。
///
/// - notification：普通高优先级通知，可滑走；
/// - sticky：ongoing 常驻，不可滑走，带「完成 / 关闭」动作；
/// - alarm：最高优先级 + 闹钟类别 + 全屏 intent（[fullScreenIntentAllowed]
///   为 false 时降级为 heads-up），ongoing 需手动关闭，带「完成 / 关闭」动作。
/// 响铃 / 振动均走渠道默认，用户可在系统渠道设置里按档位分别调整
/// （即「按系统设置及闹铃设置响铃或振动」）。
AndroidNotificationDetails androidReminderDetailsFor(
  String remindKind, {
  bool fullScreenIntentAllowed = true,
}) {
  const actions = <AndroidNotificationAction>[
    AndroidNotificationAction(kReminderActionComplete, '完成',
        showsUserInterface: false),
    AndroidNotificationAction(kReminderActionDismiss, '关闭',
        showsUserInterface: false),
  ];
  switch (remindKind) {
    case TaskRemindKind.sticky:
      return const AndroidNotificationDetails(
        ReminderService.stickyChannelId,
        ReminderService.stickyChannelName,
        channelDescription: ReminderService.stickyChannelDesc,
        importance: Importance.high,
        priority: Priority.high,
        ongoing: true,
        autoCancel: false,
        actions: actions,
      );
    case TaskRemindKind.alarm:
      return AndroidNotificationDetails(
        ReminderService.alarmChannelId,
        ReminderService.alarmChannelName,
        channelDescription: ReminderService.alarmChannelDesc,
        importance: Importance.max,
        priority: Priority.max,
        category: AndroidNotificationCategory.alarm,
        fullScreenIntent: fullScreenIntentAllowed,
        ongoing: true,
        autoCancel: false,
        actions: actions,
      );
    default:
      return const AndroidNotificationDetails(
        ReminderService.channelId,
        ReminderService.channelName,
        channelDescription: ReminderService.channelDesc,
        importance: Importance.high,
        priority: Priority.high,
      );
  }
}

/// 通知动作统一处理（前后台同一路径）：payload = taskId。
/// - complete：任务仍 active 则置 done（走 [AppDatabase.updateTask]，顺带触发重排）；
/// - dismiss：仅撤下该条通知；
/// - 点通知正文（actionId 为空）：交给系统默认行为（拉起 App）。
Future<void> handleReminderResponse(NotificationResponse response) async {
  final actionId = response.actionId;
  if (actionId == null || actionId.isEmpty) return;
  final nid = response.id;
  if (actionId == kReminderActionComplete) {
    final taskId = response.payload;
    if (taskId != null && taskId.isNotEmpty) {
      final db = AppDatabase.instance;
      final task = await db.getTaskById(taskId);
      if (task != null && task.status == TaskStatus.active) {
        await db.updateTask(task.copyWith(status: TaskStatus.done));
      }
    }
  }
  if (nid != null) {
    await FlutterLocalNotificationsPlugin().cancel(nid);
  }
}

/// 后台 isolate 入口（必须顶层 + vm:entry-point）。
@pragma('vm:entry-point')
Future<void> reminderBackgroundResponse(NotificationResponse response) =>
    handleReminderResponse(response);

typedef _ReminderSchedule = ({
  String taskId,
  String title,
  String body,
  int startAt,
  String kind,
  bool fullScreenAllowed,
  AndroidScheduleMode mode,
});

/// 本地提醒调度（设计 §0，v2）：有 start_at 的 active 任务在 start_at 时刻
/// 发一条本地通知（标题 = 任务名）。无时间任务不排。
///
/// 2026-12（用户定稿）：提醒分三档（TaskRemindKind，v19 落库 tasks.remind_kind）——
/// - notification：普通通知（到点一条，可滑走；存量任务默认）；
/// - sticky：常驻通知——ongoing 不可滑走，需手动点「完成」或「关闭」；
/// - alarm：闹钟——全屏 intent + 按系统/渠道设置响铃或振动，ongoing 需手动
///   关闭；全屏 intent 未授权时降级为最高优先级 heads-up。
/// 「完成」把任务置 done（后台 isolate 直接落库），「关闭」仅撤通知。
///
/// 启动后首次对账重建提醒，同一进程内任务变化时仅更新有差异的提醒。
///
/// P1-4 / E06：
/// - 仅取消已跟踪的任务提醒，避免波及其他本地通知；
/// - 精确闹钟权限先查询，未授予时降级为 inexactAllowWhileIdle（提醒仍会响，
///   可能延迟数分钟），状态由 [exactAlarmsAllowed] 暴露给设置页；
/// - 整个重排包在 try/catch 中并记录 [lastError]，不再静默失效。
class ReminderService {
  @visibleForTesting
  ReminderService.forTesting() : this._();

  ReminderService._();

  static final ReminderService instance = ReminderService._();

  static const channelId = 'msgrepo_reminders';
  static const channelName = '任务提醒';
  static const channelDesc = '有开始时间的任务到点本地提醒';
  static const stickyChannelId = 'msgrepo_reminders_sticky';
  static const stickyChannelName = '任务提醒（常驻）';
  static const stickyChannelDesc = '常驻通知，需手动点完成或关闭';
  static const alarmChannelId = 'msgrepo_reminders_alarm';
  static const alarmChannelName = '任务闹钟';
  static const alarmChannelDesc = '全屏闹钟提醒，需手动关闭';

  /// 已排上的任务提醒 id 列表（重排时只取消这些，避免波及别的通知）。
  static const _keyScheduledIds = 'reminder_scheduled_ids';

  /// 全屏 intent 授权状态缓存（v17 插件只有请求接口没有查询接口；
  /// 授权结果由编辑器在用户选「闹钟」档时请求并缓存到这里）。
  static const _keyFullScreenIntent = 'reminder_full_screen_intent';

  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();

  bool _initialized = false;
  Future<void> _rescheduleTail = Future<void>.value();

  // null 表示旧提醒或平台调用失败，下一轮须重试取消。
  Map<int, _ReminderSchedule?>? _scheduled;

  /// 精确闹钟权限（null = 尚未查询）。
  bool? _exactAllowed;

  /// 最近一次重排失败的原因（null = 无错误）。
  String? _lastError;

  /// 全屏 intent 授权状态（null = 尚未读取缓存）。
  bool? _fullScreenIntentAllowed;

  bool get initialized => _initialized;

  /// 最近一次重排失败的原因，设置页展示用。
  String? get lastError => _lastError;

  // ---- E06（2026-10-25）：统一失败留痕 + 同错去重 + 可控故障注入 ----

  /// 上一条**已留痕**错误的完整文本（含异常详情），用于同错去重。
  String? _lastLoggedDetail;

  /// 被去重压掉的重复次数（同类错误再次出现时不再刷 AppLog，只累计）。
  int _suppressedRepeats = 0;

  /// 统一失败记录：设置页 [lastError] + debugPrint + AppLog，三处口径一致。
  ///
  /// **同错去重/限流**：与上一条已记录的错误文本相同时，只把 [lastError] 更新为
  /// 最新（设置页仍显示当前错误），不再刷 debugPrint / AppLog —— 否则「每次写库都
  /// 触发重排、每轮都失败」会把设置页「最近错误」刷满，反而看不出真问题。
  /// 去重状态由 [clearErrorDedupe]（重排成功后）清除，让下一次真失败仍能被记录。
  void recordError(
    String message, {
    Object? error,
    StackTrace? stack,
    String scope = 'reminder',
  }) {
    final detail = error == null ? message : '$message：$error';
    _lastError = detail;
    if (_lastLoggedDetail == detail) {
      _suppressedRepeats++;
      return;
    }
    final tail =
        _suppressedRepeats > 0 ? '（同类错误另有 $_suppressedRepeats 次未重复记录）' : '';
    _suppressedRepeats = 0;
    _lastLoggedDetail = detail;
    debugPrint(detail);
    AppLog.instance.warn(scope, '$detail$tail', stack);
  }

  /// 成功重排后清除同错去重状态（不清 [lastError]，由调用点决定）。
  void clearErrorDedupe() {
    _lastLoggedDetail = null;
    _suppressedRepeats = 0;
  }

  /// 故障注入开关的**编译期**取值（默认 false，正常构建完全不变）。
  ///
  /// 打开方式：
  /// - 构建：`flutter build apk --debug --dart-define=E06_FAULT_INJECT=true`
  /// - 运行：`flutter run --dart-define=E06_FAULT_INJECT=true`
  static const bool faultInjectCompiled =
      bool.fromEnvironment('E06_FAULT_INJECT');

  /// 运行期开关（默认取编译期常量；单测可改写以验证注入/恢复）。
  @visibleForTesting
  bool faultInjectEnabled = faultInjectCompiled;

  bool _faultInjectedOnce = false;

  /// 若开关打开且尚未注入过 → 返回 true（由 [init] 抛出一次模拟异常）。
  ///
  /// 设计成「消费一次」的形式：注入只影响当前进程的**首次** init，
  /// 之后自动恢复，避免真机验证时 App 永久起不来。
  @visibleForTesting
  bool consumeFaultInjection() {
    if (!faultInjectEnabled || _faultInjectedOnce) return false;
    _faultInjectedOnce = true;
    return true;
  }

  /// E06（2026-10-24）：记录初始化失败。
  ///
  /// F15 把 init 移到首帧后并行执行；一旦它失败，[_initialized] 会保持 false，
  /// 之后每次 [rescheduleAll] 都会被静默跳过 —— 所以这里必须留下可诊断痕迹。
  /// 走 [recordError]，与重排失败共用同一条留痕/去重口径。
  void noteInitFailure(Object error, [StackTrace? stack]) =>
      recordError('提醒初始化失败：$error', stack: stack, scope: 'reminder.init');

  /// 清空最近一次错误（测试隔离 / 用户已确认后使用）。
  void clearLastError() {
    _lastError = null;
  }

  /// 是否具备精确闹钟权限；未查询过时按 true 处理（乐观，首次重排会校准）。
  bool get exactAlarmsAllowed => _exactAllowed ?? true;

  AndroidFlutterLocalNotificationsPlugin? get _android =>
      _plugin.resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>();

  Future<void> init() async {
    if (_initialized) return;
    // E06 可控故障注入（默认关，见 [faultInjectCompiled]）：只让**首次** init 失败，
    // 用于真机验证「初始化失败 → 设置页显示提醒异常 + 最近错误留条」这条链路。
    if (consumeFaultInjection()) {
      throw StateError('E06_FAULT_INJECT：模拟提醒初始化失败（仅本次）');
    }
    tzdata.initializeTimeZones();
    _resolveLocalTimezone();

    const initSettings = InitializationSettings(
      android: AndroidInitializationSettings('@drawable/ic_notification'),
    );
    await _plugin.initialize(
      initSettings,
      onDidReceiveNotificationResponse: handleReminderResponse,
      onDidReceiveBackgroundNotificationResponse: reminderBackgroundResponse,
    );

    // 显式建三个档位渠道：渠道一旦建成属性归系统管，用户可在系统设置里
    // 分别调整各档的响铃 / 振动（闹钟档的「按系统设置响铃或振动」即由此实现）。
    await _android?.createNotificationChannel(const AndroidNotificationChannel(
      channelId,
      channelName,
      description: channelDesc,
      importance: Importance.high,
    ));
    await _android?.createNotificationChannel(const AndroidNotificationChannel(
      stickyChannelId,
      stickyChannelName,
      description: stickyChannelDesc,
      importance: Importance.high,
    ));
    await _android?.createNotificationChannel(const AndroidNotificationChannel(
      alarmChannelId,
      alarmChannelName,
      description: alarmChannelDesc,
      importance: Importance.max,
    ));

    // Android 13+ 运行时通知权限
    await _android?.requestNotificationsPermission();
    await refreshExactAlarms();

    _initialized = true;
  }

  /// 查询精确闹钟权限并缓存（init / 重排 / 设置页刷新时调用）。
  Future<bool> refreshExactAlarms() async {
    try {
      final v = await _android?.canScheduleExactNotifications();
      _exactAllowed = v ?? true;
    } catch (e) {
      // 老版本 Android 或通道异常：按可用处理，由调度层自行决定
      _exactAllowed = true;
      debugPrint('canScheduleExactNotifications 查询失败: $e');
    }
    return exactAlarmsAllowed;
  }

  /// 请求精确闹钟权限（Android 12+ 跳系统设置页）。返回请求后的实际状态。
  Future<bool> requestExactAlarms() async {
    try {
      await _android?.requestExactAlarmsPermission();
    } catch (e) {
      debugPrint('requestExactAlarmsPermission 失败: $e');
    }
    return refreshExactAlarms();
  }

  /// 排提醒用的调度模式：有精确权限用精确，否则降级为不精确。
  AndroidScheduleMode get _scheduleMode =>
      scheduleModeFor(exactAllowed: exactAlarmsAllowed);

  /// 依据「当前偏移 / 半年后偏移 / 时区缩写」在 tz 数据库里挑选本地时区（P3-6）。
  ///
  /// 旧实现只按当前 UTC 偏移取第一个匹配项：中文系统的 timeZoneName 常是
  /// 「CST」「中国标准时间」这类非 IANA 名，匹配失败后就退化成「按偏移扫描」，
  /// 而同一偏移下 DST 规则不同的地区会排错（例如把 +8 无 DST 的地方选成有 DST 的区）。
  /// 这里再加一个「半年后偏移」维度过滤 DST 规则，最后用缩写优先命中。
  /// 纯函数（时间由调用方传入），便于单测。
  String pickLocalZoneName({
    required DateTime now,
    required Duration offsetNow,
    required Duration offsetLater,
    required String abbreviation,
  }) {
    final later = now.add(const Duration(days: 180));
    String? sameAbbrev;
    String? sameRules;
    for (final name in tz.timeZoneDatabase.locations.keys) {
      final loc = tz.getLocation(name);
      final nowLoc = tz.TZDateTime.from(now, loc);
      if (nowLoc.timeZoneOffset != offsetNow) continue;
      if (tz.TZDateTime.from(later, loc).timeZoneOffset != offsetLater) continue;
      sameRules ??= name;
      if (nowLoc.timeZoneName.toUpperCase() == abbreviation) {
        sameAbbrev = name;
        break;
      }
    }
    return sameAbbrev ?? sameRules ?? 'UTC';
  }

  /// 未引入 flutter_timezone：先按系统时区名匹配（Android 通常返回 IANA 名），
  /// 失败再按偏移 + DST 规则挑选，最后退回 UTC。
  void _resolveLocalTimezone() {
    final now = DateTime.now();
    try {
      tz.setLocalLocation(tz.getLocation(now.timeZoneName));
      return;
    } catch (_) {
      // 预期分支：系统给的不是 IANA 名，走下面的偏移 + DST 规则挑选，不算错误
    }
    final name = pickLocalZoneName(
      now: now,
      offsetNow: now.timeZoneOffset,
      offsetLater: now.add(const Duration(days: 180)).timeZoneOffset,
      abbreviation: now.timeZoneName.toUpperCase(),
    );
    tz.setLocalLocation(tz.getLocation(name));
  }

  int _notificationId(String taskId) => taskId.hashCode & 0x7fffffff;

  /// 为一批任务分配互不冲突的通知 id（P3-7）。
  ///
  /// 旧实现直接用 `taskId.hashCode & 0x7fffffff`：两个任务撞上同一 id 时，
  /// 后者的提醒会把前者覆盖掉（表现为「某个任务永远不提醒」）。
  /// 这里以 hashCode 为起点做线性探测。
  Map<String, int> assignNotificationIds(Iterable<String> taskIds) {
    final used = <int>{};
    final out = <String, int>{};
    var probe = 1;
    for (final id in taskIds) {
      var n = _notificationId(id);
      while (used.contains(n)) {
        n = probe++ & 0x7fffffff;
        if (n == 0) n = 1;
      }
      used.add(n);
      out[id] = n;
    }
    return out;
  }

  Future<void> _schedule(int id, _ReminderSchedule reminder) =>
      _plugin.zonedSchedule(
        id,
        reminder.title,
        reminder.body,
        tz.TZDateTime.fromMillisecondsSinceEpoch(tz.local, reminder.startAt),
        NotificationDetails(
          android: androidReminderDetailsFor(reminder.kind,
              fullScreenIntentAllowed: reminder.fullScreenAllowed),
        ),
        androidScheduleMode: reminder.mode,
        uiLocalNotificationDateInterpretation:
            UILocalNotificationDateInterpretation.absoluteTime,
        payload: reminder.taskId,
      );

  /// 启动和任务写入共用队列，避免交叉修改同一组系统闹钟。
  Future<void> rescheduleAll() =>
      _rescheduleTail = _rescheduleTail.then((_) => _reconcileReminders());

  Future<void> _reconcileReminders() async {
    if (!_initialized) {
      recordError('提醒重排被跳过：ReminderService 未初始化', scope: 'reminder.reschedule');
      return;
    }
    _lastError = null;
    try {
      final prefs = await SharedPreferences.getInstance();
      final previousIds = prefs.getStringList(_keyScheduledIds) ?? const [];
      final current = _scheduled ??= {
        for (final rawId in previousIds)
          if (int.tryParse(rawId) case final int id) id: null,
      };
      await refreshExactAlarms();
      final mode = _scheduleMode;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final tasks = await AppDatabase.instance.getReminderTasks(nowMs: nowMs);
      final ids = assignNotificationIds(tasks.map((task) => task.id));
      final fullScreenAllowed = await _canUseFullScreenIntent();
      final desired = <int, _ReminderSchedule>{
        for (final task in tasks)
          if (shouldScheduleReminder(task, nowMs: nowMs))
            ids[task.id]!: (
              taskId: task.id,
              title: task.title,
              body: task.description?.isNotEmpty == true
                  ? task.description!
                  : task.title,
              startAt: task.startAt!,
              kind: task.remindKind,
              fullScreenAllowed:
                  task.remindKind != TaskRemindKind.alarm || fullScreenAllowed,
              mode: mode,
            ),
      };

      // E06：单条失败不阻塞其余任务，整轮汇总一条错误记录。
      var failed = 0;
      String? firstFailure;
      for (final id in current.keys.toList()) {
        if (current[id] != null && current[id] == desired[id]) continue;
        try {
          await _plugin.cancel(id);
          current.remove(id);
        } catch (e) {
          // 不覆盖可能仍然存在的旧提醒，同一 ID 留到下一轮重试。
          current[id] = null;
          failed++;
          firstFailure ??= '取消提醒 $id 失败：$e';
        }
      }
      for (final entry in desired.entries) {
        if (current.containsKey(entry.key)) continue;
        final reminder = entry.value;
        if (reminder.startAt <= DateTime.now().millisecondsSinceEpoch) continue;
        try {
          await _schedule(entry.key, reminder);
          current[entry.key] = reminder;
        } catch (e) {
          // 平台调用可能已部分成功，下一轮先清理该 ID 再重试。
          current[entry.key] = null;
          failed++;
          firstFailure ??= '任务「${reminder.title}」排提醒失败：$e';
        }
      }
      final trackedIds = current.keys.map((id) => id.toString()).toSet();
      if (!setEquals(previousIds.toSet(), trackedIds)) {
        await prefs.setStringList(_keyScheduledIds, trackedIds.toList());
      }
      if (failed > 0) {
        recordError('提醒排程失败 $failed 条，首个：$firstFailure',
            scope: 'reminder.reschedule');
      } else {
        clearErrorDedupe();
      }
    } catch (e, st) {
      recordError('提醒重排失败', error: e, stack: st, scope: 'reminder.reschedule');
    }
  }

  /// 请求全屏 intent 权限（Android 14+ 跳系统设置页；编辑器在用户选
  /// 「闹钟」档时调用）。返回请求后的实际状态并缓存。
  Future<bool> requestFullScreenIntent() async {
    try {
      final granted = await _android?.requestFullScreenIntentPermission();
      final v = granted ?? true;
      _fullScreenIntentAllowed = v;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_keyFullScreenIntent, v);
      return v;
    } catch (e) {
      debugPrint('requestFullScreenIntentPermission 失败: $e');
      return _fullScreenIntentAllowed ?? true;
    }
  }

  /// 全屏 intent 是否可用：读缓存（默认 true——Android 14 之前默认授予；
  /// 14+ 若用户拒绝，授权流程会把 false 写进缓存，这里据此降级 heads-up）。
  Future<bool> _canUseFullScreenIntent() async {
    final cached = _fullScreenIntentAllowed;
    if (cached != null) return cached;
    try {
      final prefs = await SharedPreferences.getInstance();
      _fullScreenIntentAllowed = prefs.getBool(_keyFullScreenIntent) ?? true;
    } catch (_) {
      _fullScreenIntentAllowed = true;
    }
    return _fullScreenIntentAllowed!;
  }
}
