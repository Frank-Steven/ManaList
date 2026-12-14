import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:msgrepo_mobile/models/task.dart';
import 'package:msgrepo_mobile/services/database.dart';
import 'package:msgrepo_mobile/ui/tasks/task_dependency_graph_page.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();

  testWidgets('graph loads dependency endpoints beyond the task list limit',
      (tester) async {
    final appDb = AppDatabase.instance;
    final db = await databaseFactoryFfiNoIsolate.openDatabase(
      inMemoryDatabasePath,
    );
    addTearDown(() async {
      appDb.debugDetachDatabase();
      await db.close();
    });
    await db.execute('''
      CREATE TABLE tasks (
        id TEXT PRIMARY KEY, title TEXT NOT NULL, kind TEXT NOT NULL,
        start_at INTEGER, priority TEXT NOT NULL DEFAULT 'normal',
        status TEXT NOT NULL, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL
      )
    ''');
    await createTaskDependenciesTable(db);
    appDb.debugAttachDatabase(db);

    final batch = db.batch();
    void addTask(String id, String title, int startAt, String status) {
      batch.insert('tasks', {
        'id': id,
        'title': title,
        'kind': TaskKind.point,
        'start_at': startAt,
        'status': status,
        'created_at': 0,
        'updated_at': 0,
      });
    }

    const cutoff = AppDatabase.defaultTaskLimit;
    for (var i = 0; i < cutoff; i++) {
      addTask('earlier-$i', 'Earlier unrelated task', i,
          i.isEven ? TaskStatus.archived : TaskStatus.active);
    }
    addTask('base', 'Prerequisite', cutoff, TaskStatus.active);
    addTask('dependent', 'Dependent', cutoff + 1, TaskStatus.active);
    addTask('done', 'Completed', cutoff + 2, TaskStatus.done);
    addTask('archived', 'Archived prerequisite', cutoff + 3, TaskStatus.archived);
    addTask('orphan', 'Surviving endpoint', cutoff + 4, TaskStatus.active);
    addTask('unrelated', 'Unrelated task', cutoff + 5, TaskStatus.active);
    for (final (task, dependency) in [
      ('dependent', 'base'),
      ('dependent', 'done'),
      ('orphan', 'archived'),
      ('orphan', 'missing'),
    ]) {
      batch.insert('task_dependencies', {
        'task_id': task,
        'depends_on_task_id': dependency,
        'created_at': 0,
      });
    }
    await batch.commit(noResult: true);

    await tester.pumpWidget(const MaterialApp(home: TaskDependencyGraphPage()));
    await tester.pumpAndSettle();

    final base = find.text('Prerequisite');
    final dependent = find.text('Dependent');
    final done = find.text('Completed');
    final orphan = find.text('Surviving endpoint');
    for (final node in [base, dependent, done, orphan]) {
      expect(node, findsOneWidget);
    }
    expect(find.text('Archived prerequisite'), findsNothing);
    expect(find.text('Earlier unrelated task'), findsNothing);
    expect(find.text('Unrelated task'), findsNothing);
    expect(
        tester.widget<Text>(done).style?.decoration, TextDecoration.lineThrough);

    final basePosition = tester.getTopLeft(base);
    expect(tester.getTopLeft(dependent).dx, greaterThan(basePosition.dx));
    expect(tester.getTopLeft(orphan).dx, basePosition.dx);
    expect(tester.getTopLeft(done).dx, basePosition.dx);
    expect(tester.getTopLeft(done).dy, lessThan(basePosition.dy));
  });
}
