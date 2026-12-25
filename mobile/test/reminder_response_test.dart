import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:msgrepo_mobile/models/task.dart';
import 'package:msgrepo_mobile/services/database.dart';
import 'package:msgrepo_mobile/services/reminder_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'task_anchors_test.dart' show createBaseTables, insertTask;

/// B58 回归（2026-12-25）：通知动作按钮（sticky/alarm 的「完成 / 关闭」）的 Dart 侧
/// 参数与回调语义。仅测试，不改生产逻辑；不模拟 Android 广播，也不替代真机接收器测试。
///
/// 真机修复本体是 AndroidManifest.xml 的 ActionBroadcastReceiver（见
/// manifest_receivers_test.dart）；本文件验证：
/// 1) 动作配置（id/标题/后台执行/点击后撤通知）；
/// 2) 前台完成 → active 任务置 done + 撤通知；
/// 3) 后台关闭 → 任务仍 active、op_log 不变 + 撤通知。
void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  // 复用 reminder_incremental_test.dart:11-14 的通道名与 cancel 记录方式。
  const channel = MethodChannel('dexterous.com/flutter/local_notifications');
  final appDb = AppDatabase.instance;

  late Database db;
  late List<int> cancelled;

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    cancelled = <int>[];
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel,
        (call) async {
      switch (call.method) {
        case 'cancel':
          final args = call.arguments;
          final id = args is Map ? args['id'] as int : args as int;
          cancelled.add(id);
          return null;
        case 'canScheduleExactNotifications':
          return true;
        case 'initialize':
        case 'requestNotificationsPermission':
          return true;
        default:
          return null;
      }
    });
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await createBaseTables(db);
    appDb.debugAttachDatabase(db);
  });

  tearDown(() async {
    // updateTask 会起 400ms 重排 timer；等它跑完再关内存库（task_anchors_test 同口径）。
    await Future<void>.delayed(const Duration(milliseconds: 450));
    appDb.debugDetachDatabase();
    await db.close();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  Future<int> opLogCount() async =>
      ((await db.rawQuery('SELECT COUNT(*) AS n FROM op_log')).first['n']
              as num)
          .toInt();

  group('androidReminderDetailsFor 动作参数', () {
    test('sticky/alarm：完成/关闭双动作、showsUserInterface=false、cancelNotification=true、ongoing=true',
        () {
      for (final kind in [TaskRemindKind.sticky, TaskRemindKind.alarm]) {
        final d = androidReminderDetailsFor(kind);
        expect(d.ongoing, isTrue, reason: '$kind 应为常驻通知');
        final actions = d.actions;
        expect(actions, isNotNull, reason: '$kind 必须带完成/关闭动作');
        expect(actions!.map((a) => a.id).toList(),
            [kReminderActionComplete, kReminderActionDismiss],
            reason: '$kind 动作 id 应与既有回调常量一致');
        expect(actions.map((a) => a.title).toList(), ['完成', '关闭']);
        for (final a in actions) {
          expect(a.showsUserInterface, isFalse,
              reason: '$kind/${a.id} 必须在后台执行、不拉起 UI');
          expect(a.cancelNotification, isTrue,
              reason: '$kind/${a.id} 点击后应由插件撤下通知');
        }
      }
    });

    test('notification：普通通知仍无动作按钮（不新增完成/关闭入口）', () {
      final d = androidReminderDetailsFor(TaskRemindKind.notification);
      expect(d.actions, isNull);
      expect(d.ongoing, isNot(true));
    });
  });

  test('前台完成：payload=任务 ID 的 active 任务置 done，并撤销通知 42', () async {
    await insertTask(db, 't1', title: '前台完成');
    cancelled.clear();

    await handleReminderResponse(const NotificationResponse(
      notificationResponseType:
          NotificationResponseType.selectedNotificationAction,
      id: 42,
      actionId: kReminderActionComplete,
      payload: 't1',
    ));

    final row =
        (await db.query('tasks', where: 'id = ?', whereArgs: ['t1'])).single;
    expect(row['status'], TaskStatus.done,
        reason: '完成动作必须把 active 任务置 done（handleReminderResponse）');
    expect(cancelled, contains(42), reason: '完成动作后应撤销该条通知');
  });

  test('后台关闭：任务仍 active、op_log 行数不变，并撤销通知 43', () async {
    await insertTask(db, 't2', title: '后台关闭');
    final beforeOps = await opLogCount();
    cancelled.clear();

    await reminderBackgroundResponse(const NotificationResponse(
      notificationResponseType:
          NotificationResponseType.selectedNotificationAction,
      id: 43,
      actionId: kReminderActionDismiss,
      payload: 't2',
    ));

    final row =
        (await db.query('tasks', where: 'id = ?', whereArgs: ['t2'])).single;
    expect(row['status'], TaskStatus.active,
        reason: '关闭只撤通知，不得改任务状态');
    expect(await opLogCount(), beforeOps,
        reason: '关闭动作不得写任务字段 op_log（未执行 updateTask）');
    expect(cancelled, contains(43), reason: '关闭动作后应撤销该条通知');
  });
}
