import 'package:flutter_test/flutter_test.dart';
import 'package:msgrepo_mobile/models/task.dart';
import 'package:msgrepo_mobile/services/database.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  final appDb = AppDatabase.instance;
  late Database db;

  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await db.execute('''
      CREATE TABLE tasks (
        id TEXT PRIMARY KEY, title TEXT NOT NULL, kind TEXT NOT NULL,
        start_at INTEGER, priority TEXT NOT NULL DEFAULT 'normal',
        status TEXT NOT NULL, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL
      )
    ''');
    appDb.debugAttachDatabase(db);
  });

  tearDown(() async {
    appDb.debugDetachDatabase();
    await db.close();
  });

  void addTask(Batch batch, String id, String status,
      {int? start, int updated = 0}) {
    batch.insert('tasks', {
      'id': id,
      'title': id,
      'kind': TaskKind.point,
      'start_at': start,
      'status': status,
      'created_at': 0,
      'updated_at': updated,
    });
  }

  test('B51 过期任务占满列表上限时仍返回未来提醒', () async {
    final batch = db.batch();
    for (var i = 0; i < AppDatabase.defaultTaskLimit; i++) {
      addTask(batch, 'past-$i', TaskStatus.active, start: i);
    }
    addTask(batch, 'future', TaskStatus.active, start: 1001);
    addTask(batch, 'now', TaskStatus.active, start: 1000);
    addTask(batch, 'untimed', TaskStatus.active);
    addTask(batch, 'done', TaskStatus.done, start: 1001);
    addTask(batch, 'archived', TaskStatus.archived, start: 1001);
    await batch.commit(noResult: true);

    final reminders = await appDb.getReminderTasks(nowMs: 1000);
    expect(reminders.map((t) => t.id), ['future']);
  });

  test('B52 最近完成任务在分页前排序，列表计数排除归档和重复', () async {
    final batch = db.batch();
    for (var i = 0; i < AppDatabase.defaultTaskLimit; i++) {
      addTask(batch, 'done-$i', TaskStatus.done, start: i, updated: i);
    }
    addTask(batch, 'latest-untimed-done', TaskStatus.done, updated: 3000);
    addTask(batch, 'untimed-active', TaskStatus.active);
    addTask(batch, 'timed-active', TaskStatus.active, start: 3);
    addTask(batch, 'archived', TaskStatus.archived, start: 1001, updated: 6000);
    await batch.commit(noResult: true);

    final done =
        await appDb.getTasks(status: TaskStatus.done, newestUpdatedFirst: true);
    final timed =
        await appDb.getTasks(status: TaskStatus.active, timedOnly: true);
    final untimed = await appDb.getUntimedTasks();
    final activeCount = await appDb.countTasks(status: TaskStatus.active);
    final doneCount = await appDb.countTasks(status: TaskStatus.done);

    expect(done.first.id, 'latest-untimed-done');
    expect(done.last.id, 'done-1');
    expect(done, hasLength(AppDatabase.defaultTaskLimit));
    expect(timed.map((t) => t.id), ['timed-active']);
    expect(untimed.map((t) => t.id), ['untimed-active']);
    expect(
        activeCount + doneCount - done.length - timed.length - untimed.length,
        1);
  });
}
