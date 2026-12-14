import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:msgrepo_mobile/models/task.dart';
import 'package:msgrepo_mobile/services/database.dart';
import 'package:msgrepo_mobile/services/reminder_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const channel = MethodChannel('dexterous.com/flutter/local_notifications');
  final serviceDb = AppDatabase.instance;
  late Database db;
  late ReminderService service;
  late List<(String, int)> changes;
  late int startAt;
  late bool exact;
  late int? failCancel;
  late int? failSchedule;
  final ids = ReminderService.instance.assignNotificationIds(['one', 'two']);
  final one = ids['one']!;
  final two = ids['two']!;

  Future<void> put(String id) async {
    await db.insert('tasks', {
      'id': id,
      'title': id,
      'kind': TaskKind.point,
      'priority': TaskPriority.normal,
      'start_at': startAt,
      'status': TaskStatus.active,
      'created_at': 0,
      'updated_at': 0,
    });
  }

  Future<void> update(String id, Map<String, Object?> values) async {
    await db.update('tasks', values, where: 'id = ?', whereArgs: [id]);
  }

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    SharedPreferences.setMockInitialValues({});
    changes = [];
    exact = true;
    failCancel = failSchedule = null;
    startAt =
        DateTime.now().add(const Duration(days: 1)).millisecondsSinceEpoch;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel,
        (call) async {
      switch (call.method) {
        case 'canScheduleExactNotifications':
          return exact;
        case 'cancel':
        case 'zonedSchedule':
          final id = call.arguments['id'] as int;
          changes.add((call.method, id));
          if (id == (call.method == 'cancel' ? failCancel : failSchedule)) {
            throw PlatformException(code: 'test-failure');
          }
          return null;
        case 'initialize':
        case 'requestNotificationsPermission':
          return true;
        default:
          return null;
      }
    });
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await db.execute('''
      CREATE TABLE tasks (
        id TEXT PRIMARY KEY, title TEXT NOT NULL, kind TEXT NOT NULL,
        start_at INTEGER, description TEXT, priority TEXT,
        remind_kind TEXT, status TEXT NOT NULL,
        created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL
      )
    ''');
    serviceDb.debugAttachDatabase(db);
    service = ReminderService.forTesting();
    await service.init();
  });

  tearDown(() async {
    serviceDb.debugDetachDatabase();
    await db.close();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  test('只重排提醒内容改变的任务，完成任务只取消该条', () async {
    await put('one');
    await put('two');
    await service.rescheduleAll();
    expect(changes, [('zonedSchedule', one), ('zonedSchedule', two)]);
    changes.clear();
    await update('one', {'updated_at': 123});
    await service.rescheduleAll();
    expect(changes, isEmpty);
    await update('one', {'title': 'new title'});
    await service.rescheduleAll();
    expect(changes, [('cancel', one), ('zonedSchedule', one)]);
    changes.clear();
    await update('one', {'status': TaskStatus.done});
    await service.rescheduleAll();
    expect(changes, [('cancel', one)]);
  });

  for (final size in [4, 128, 1024]) {
    test('O11: $size 条提醒中编辑单条，只更新一个系统提醒', () async {
      await put('one');
      final batch = db.batch();
      for (var i = 1; i < size; i++) {
        final id = 'seed-$i';
        batch.insert('tasks', {
          'id': id,
          'title': id,
          'kind': TaskKind.point,
          'priority': TaskPriority.normal,
          'start_at': startAt + i,
          'status': TaskStatus.active,
          'created_at': 0,
          'updated_at': 0,
        });
      }
      await batch.commit(noResult: true);
      await service.rescheduleAll();
      expect(changes, hasLength(size));
      expect(changes.map((change) => change.$2).toSet(), hasLength(size));

      for (var i = 0; i < 5; i++) {
        changes.clear();
        await update('one', {'title': 'edited $i'});
        await service.rescheduleAll();
        expect(changes, [('cancel', one), ('zonedSchedule', one)]);
      }
      changes.clear();
      await update('one', {'updated_at': 100});
      await service.rescheduleAll();
      expect(changes, isEmpty);
      expect(service.lastError, isNull);
    });
  }

  test('冷启动重建旧排程，权限变化更新现存排程', () async {
    await put('one');
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('reminder_scheduled_ids', [one.toString()]);
    await service.rescheduleAll();
    expect(changes, [('cancel', one), ('zonedSchedule', one)]);
    changes.clear();
    exact = false;
    await Future.wait([service.rescheduleAll(), service.rescheduleAll()]);
    expect(changes, [('cancel', one), ('zonedSchedule', one)]);
  });

  test('取消和排程失败后都能在下一轮重试', () async {
    await put('one');
    await service.rescheduleAll();
    changes.clear();
    await update('one', {'title': 'new title'});
    failCancel = one;
    await service.rescheduleAll();
    expect(changes, [('cancel', one)]);
    expect(service.lastError, isNotNull);
    changes.clear();
    failCancel = null;
    failSchedule = one;
    await service.rescheduleAll();
    expect(changes, [('cancel', one), ('zonedSchedule', one)]);
    expect(service.lastError, isNotNull);
    changes.clear();
    failSchedule = null;
    await service.rescheduleAll();
    expect(changes, [('cancel', one), ('zonedSchedule', one)]);
    expect(service.lastError, isNull);
  });
}
