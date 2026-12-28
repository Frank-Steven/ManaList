import 'package:flutter_test/flutter_test.dart';
import 'package:msgrepo_mobile/services/app_ui_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// U19-B/C 回归：可见性判定 + 角标计数。
/// 后台或不在消息页时不应弹 AI 面板（改发系统通知）。
/// 导航结构调整：库页三分区顺序「消息 / 笔记 / 文件」、默认消息分区；
/// 库分区与任务视图经 shared_preferences 记忆（ui_library_section /
/// ui_tasks_view_mode_v2），主 Tab 不记忆。
/// 周视图（2026-12-28）：任务视图 mode 扩为 0..5（列表/日/周/月/年/年度），
/// 旧 key `ui_tasks_view_mode`（0..4）保留，首次 restore 映射到新语义并写 v2。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    // 单例跨用例共享，先复位，避免污染其它测试文件
    SharedPreferences.setMockInitialValues({});
    AppUiState.instance.setTab(0);
    AppUiState.instance.setLibrarySection(AppUiState.librarySectionMessages);
    AppUiState.instance.setTasksViewMode(0);
    AppUiState.instance.setForeground(true);
    AppUiState.instance.clearTaskFocus();
    MessageBadges.instance.setPending(0);
    // 冲掉上面 setter 触发的未 await 持久化写入（避免落到下一个用例的新 mock 值里）
    await Future<void>.delayed(Duration.zero);
  });

  test('只有「前台 + 库页的消息分区」才算消息页可见', () {
    final s = AppUiState.instance;
    s.openLibrary(AppUiState.librarySectionMessages);
    s.setForeground(true);
    expect(s.messagesVisible, isTrue, reason: '前台 + 库页消息分区');

    s.setForeground(false);
    expect(s.messagesVisible, isFalse, reason: '切到后台就不算可见');

    s.setForeground(true);
    s.setTab(AppUiState.tasksTabIndex);
    expect(s.messagesVisible, isFalse, reason: '前台但在日程页也不算');

    s.openLibrary(AppUiState.librarySectionMessages);
    expect(s.messagesVisible, isTrue);

    s.setLibrarySection(AppUiState.librarySectionFiles);
    expect(s.messagesVisible, isFalse, reason: '库页停在文件分区也不算');

    s.setLibrarySection(AppUiState.librarySectionMessages);
    expect(s.messagesVisible, isTrue);
  });

  test('openLibrary 同时切 tab 与分区；setTab 不丢分区记忆', () {
    final s = AppUiState.instance;
    s.openLibrary(AppUiState.librarySectionFiles);
    expect(s.tabIndex, AppUiState.libraryTabIndex);
    expect(s.librarySection, AppUiState.librarySectionFiles);

    s.setTab(AppUiState.tasksTabIndex);
    expect(s.librarySection, AppUiState.librarySectionFiles,
        reason: '切走再切回时应保留上次分区');

    s.setTab(AppUiState.libraryTabIndex);
    expect(s.librarySection, AppUiState.librarySectionFiles);
  });

  test('默认：库页消息分区、任务页列表视图、主 Tab 回库', () {
    expect(AppUiState.librarySectionMessages, 0);
    expect(AppUiState.librarySectionNotes, 1);
    expect(AppUiState.librarySectionFiles, 2);
    expect(AppUiState.tabCount, 4);
    expect(AppUiState.settingsTabIndex, 3);
  });

  test('位置记忆：v2 key 优先读取；setter 只写 v2（旧 key 保留不删）', () async {
    final s = AppUiState.instance;
    SharedPreferences.setMockInitialValues({
      AppUiState.librarySectionPrefsKey: AppUiState.librarySectionFiles,
      AppUiState.tasksViewModePrefsKey: 1,
      AppUiState.tasksViewModeV2PrefsKey: 4,
    });
    await s.restore();
    expect(s.librarySection, AppUiState.librarySectionFiles);
    expect(s.tasksViewMode, 4, reason: 'v2 存在时优先：4=年，旧 1 不得覆盖');
    expect(s.tabIndex, AppUiState.libraryTabIndex, reason: '主 Tab 不记忆，回库');

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getInt(AppUiState.tasksViewModeV2PrefsKey), 4);
    expect(prefs.getInt(AppUiState.tasksViewModePrefsKey), 1,
        reason: '旧 key 保留不删');

    // setter 持久化：切分区/视图后 prefs 同步更新，且只写 v2
    s.setLibrarySection(AppUiState.librarySectionNotes);
    s.setTasksViewMode(2);
    await Future<void>.delayed(Duration.zero);
    expect(prefs.getInt(AppUiState.librarySectionPrefsKey),
        AppUiState.librarySectionNotes);
    expect(prefs.getInt(AppUiState.tasksViewModeV2PrefsKey), 2,
        reason: '新值 2=周');
    expect(prefs.getInt(AppUiState.tasksViewModePrefsKey), 1,
        reason: 'setter 不改旧 key');
  });

  test('旧 mode 0..4 迁移：0→0 1→1 2→月(3) 3→年(4) 4→年度(5)，写 v2 且旧 key 保留', () async {
    final s = AppUiState.instance;
    const expected = {0: 0, 1: 1, 2: 3, 3: 4, 4: 5};
    for (final entry in expected.entries) {
      SharedPreferences.setMockInitialValues({
        AppUiState.tasksViewModePrefsKey: entry.key,
      });
      await s.restore();
      expect(s.tasksViewMode, entry.value,
          reason: '旧 ${entry.key} → 新 ${entry.value}');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getInt(AppUiState.tasksViewModeV2PrefsKey), entry.value,
          reason: '首次迁移写入 v2');
      expect(prefs.getInt(AppUiState.tasksViewModePrefsKey), entry.key,
          reason: '旧 key 保留不删');
    }
  });

  test('迁移只做一次：旧 2 → 月(3)，再次 restore 读 v2=3 不二次映射为年(4)', () async {
    final s = AppUiState.instance;
    SharedPreferences.setMockInitialValues({
      AppUiState.tasksViewModePrefsKey: 2,
    });
    await s.restore();
    expect(s.tasksViewMode, 3);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getInt(AppUiState.tasksViewModeV2PrefsKey), 3);
    expect(prefs.getInt(AppUiState.tasksViewModePrefsKey), 2);
    await s.restore();
    expect(s.tasksViewMode, 3,
        reason: '二次 restore 读 v2=3（月），不得再把 3 当年映射成 4');
    expect(prefs.getInt(AppUiState.tasksViewModeV2PrefsKey), 3);
    expect(prefs.getInt(AppUiState.tasksViewModePrefsKey), 2);
  });

  test('v2 语义：2=周 3=月 4=年 5=年度，原样恢复；setter 写 v2 0..5', () async {
    final s = AppUiState.instance;
    for (final v in [0, 1, 2, 3, 4, 5]) {
      SharedPreferences.setMockInitialValues({
        AppUiState.tasksViewModeV2PrefsKey: v,
      });
      await s.restore();
      expect(s.tasksViewMode, v, reason: 'v2=$v 原样恢复，不得再经旧映射');
    }
    SharedPreferences.setMockInitialValues({});
    await s.restore();
    for (final v in [2, 3, 4, 5, 0]) {
      s.setTasksViewMode(v);
      await Future<void>.delayed(Duration.zero);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getInt(AppUiState.tasksViewModeV2PrefsKey), v);
      expect(prefs.getInt(AppUiState.tasksViewModePrefsKey), isNull,
          reason: 'setter 只写 v2，不创建旧 key');
    }
  });

  test('非法值默认 0（列表）：v2 越界不回落旧 key；旧 key 越界；setter 越界忽略', () async {
    final s = AppUiState.instance;
    for (final bad in [-1, 6, 99]) {
      SharedPreferences.setMockInitialValues({
        AppUiState.librarySectionPrefsKey: 9,
        AppUiState.tasksViewModeV2PrefsKey: bad,
        AppUiState.tasksViewModePrefsKey: 4,
      });
      await s.restore();
      expect(s.librarySection, AppUiState.librarySectionMessages);
      expect(s.tasksViewMode, 0,
          reason: 'v2=$bad 非法 → 默认 0，不回落旧 4 迁移');
    }
    for (final bad in [-1, 5, 99]) {
      SharedPreferences.setMockInitialValues({
        AppUiState.tasksViewModePrefsKey: bad,
      });
      await s.restore();
      expect(s.tasksViewMode, 0, reason: '旧 $bad 非法 → 默认 0');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getInt(AppUiState.tasksViewModeV2PrefsKey), isNull,
          reason: '非法旧值不写 v2');
    }
    SharedPreferences.setMockInitialValues({});
    await s.restore();
    expect(s.tasksViewMode, 0, reason: '无键默认列表');
    s.setTasksViewMode(6);
    expect(s.tasksViewMode, 0, reason: 'setter 越界忽略');
    s.setTasksViewMode(-1);
    expect(s.tasksViewMode, 0);
  });

  test('legacyTasksViewModeToCurrent 映射表', () {
    expect(
        [for (final v in [0, 1, 2, 3, 4, 5, -1, 99]) legacyTasksViewModeToCurrent(v)],
        [0, 1, 3, 4, 5, 0, 0, 0]);
  });

  test('F14 定位请求：投递唤醒任务页，且只能被取走一次', () {
    final s = AppUiState.instance;
    var notified = 0;
    void listener() => notified++;
    s.addListener(listener);
    addTearDown(() => s.removeListener(listener));

    expect(s.pendingTaskFocusId, isNull, reason: '初始无定位请求');

    s.requestTaskFocus('t1');
    expect(s.pendingTaskFocusId, 't1');
    expect(notified, 1, reason: '投递请求要唤醒任务页（它监听同一个 AppUiState）');

    expect(s.takeTaskFocus(), 't1');
    expect(s.pendingTaskFocusId, isNull, reason: '消费一次即清空');
    expect(s.takeTaskFocus(), isNull, reason: '重复消费返回 null（幂等）');
  });

  test('F14 定位请求：空 id 忽略；clearTaskFocus 丢弃未消费请求', () {
    final s = AppUiState.instance;
    s.requestTaskFocus('');
    expect(s.pendingTaskFocusId, isNull, reason: '空 id 不产生请求');

    s.requestTaskFocus('t2');
    expect(s.pendingTaskFocusId, 't2');
    s.clearTaskFocus();
    expect(s.pendingTaskFocusId, isNull);
    expect(s.takeTaskFocus(), isNull);
  });

  test('F14 定位请求与 tab/视图记忆互不干扰', () {
    final s = AppUiState.instance;
    s.setTasksViewMode(2);
    s.requestTaskFocus('t3');

    expect(s.pendingTaskFocusId, 't3');
    expect(s.tasksViewMode, 2, reason: '投递定位请求不改任务页视图记忆（2=周）');

    s.setTab(AppUiState.tasksTabIndex);
    expect(s.tabIndex, AppUiState.tasksTabIndex);
    expect(s.pendingTaskFocusId, 't3', reason: '切页不消费定位请求（由任务页消费）');
  });

  test('角标：负数归零，同值不重复通知', () {
    final b = MessageBadges.instance;
    var notified = 0;
    void listener() => notified++;
    b.addListener(listener);
    addTearDown(() => b.removeListener(listener));

    b.setPending(7);
    expect(b.pending, 7);
    final afterFirst = notified;
    b.setPending(7);
    expect(notified, afterFirst, reason: '同值不该触发重建');

    b.setPending(-3);
    expect(b.pending, 0);
  });
}
