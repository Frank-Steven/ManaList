import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:msgrepo_mobile/models/conversation.dart';
import 'package:msgrepo_mobile/models/task.dart';
import 'package:msgrepo_mobile/services/assistant/proposal_executor.dart';
import 'package:msgrepo_mobile/services/assistant/proposal_service.dart';
import 'package:msgrepo_mobile/services/assistant/tool_parser.dart';
import 'package:msgrepo_mobile/services/database.dart';
import 'package:msgrepo_mobile/services/reminder_service.dart';
import 'package:msgrepo_mobile/services/undo_service.dart';
import 'package:sqflite_common_ffi/sqflite_common_ffi.dart';

import 'task_anchors_test.dart' show createBaseTables, insertTask;

/// 任务定时提醒三档（2026-12 用户定稿，DB v19）：
/// notification 普通通知 / sticky 常驻通知 / alarm 闹钟。
/// 覆盖：模型往返与缺列默认、v18→v19 迁移幂等、三档通知详情字段、
/// 工具参数校验与提案执行落库。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  group('Task.remindKind 模型', () {
    test('toRow/fromRow 往返；缺列默认 notification', () {
      const task = Task(
        id: 't1',
        title: '买菜',
        kind: TaskKind.point,
        priority: TaskPriority.normal,
        remindKind: TaskRemindKind.alarm,
        status: TaskStatus.active,
        createdAt: 1,
        updatedAt: 1,
      );
      final row = task.toRow();
      expect(row['remind_kind'], 'alarm');
      expect(Task.fromRow(row).remindKind, TaskRemindKind.alarm);

      final noCol = Map<String, Object?>.of(row)..remove('remind_kind');
      expect(Task.fromRow(noCol).remindKind, TaskRemindKind.notification,
          reason: '旧库行 / 旧存档没有该列时按默认档处理');
      expect(
          const Task(
                  id: 't',
                  title: 'x',
                  kind: TaskKind.point,
                  createdAt: 1,
                  updatedAt: 1)
              .remindKind,
          TaskRemindKind.notification,
          reason: '构造缺省 = 普通通知（存量行为）');
    });
  });

  group('DB v18 → v19 迁移', () {
    Future<Database> v18Db() async {
      final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      await db.execute('''
        CREATE TABLE tasks(
          id TEXT PRIMARY KEY,
          title TEXT NOT NULL,
          description TEXT,
          kind TEXT NOT NULL,
          start_at INTEGER,
          end_at INTEGER,
          priority TEXT NOT NULL DEFAULT 'normal',
          is_annual INTEGER NOT NULL DEFAULT 0,
          source_message_id TEXT,
          status TEXT NOT NULL DEFAULT 'active',
          created_at INTEGER NOT NULL,
          updated_at INTEGER NOT NULL,
          parent_id TEXT
        )
      ''');
      return db;
    }

    test('加 remind_kind 列，旧行默认 notification', () async {
      final db = await v18Db();
      await db.insert('tasks', {
        'id': 't1',
        'title': '买菜',
        'kind': 'point',
        'priority': 'normal',
        'status': 'active',
        'created_at': 1,
        'updated_at': 1,
      });

      await migrateToV19(db);

      final cols = await db.rawQuery('PRAGMA table_info(tasks)');
      expect(cols.any((c) => c['name'] == 'remind_kind'), isTrue);
      final row = (await db.query('tasks')).single;
      expect(row['remind_kind'], 'notification');
      await db.close();
    });

    test('迁移幂等：重复执行不报错', () async {
      final db = await v18Db();
      await migrateToV19(db);
      await migrateToV19(db);
      final cols = await db.rawQuery('PRAGMA table_info(tasks)');
      expect(cols.where((c) => c['name'] == 'remind_kind').length, 1);
      await db.close();
    });
  });

  group('androidReminderDetailsFor 三档', () {
    test('notification：普通通知，可滑走，无动作按钮', () {
      final d = androidReminderDetailsFor(TaskRemindKind.notification);
      expect(d.channelId, ReminderService.channelId);
      expect(d.ongoing, isNot(true));
      expect(d.autoCancel, isNot(false));
      expect(d.fullScreenIntent, isNot(true));
      expect(d.actions, isNull);
    });

    test('sticky：常驻通知，不可滑走，带完成/关闭', () {
      final d = androidReminderDetailsFor(TaskRemindKind.sticky);
      expect(d.channelId, ReminderService.stickyChannelId);
      expect(d.ongoing, isTrue);
      expect(d.autoCancel, isFalse);
      expect(d.fullScreenIntent, isNot(true));
      final ids = d.actions!.map((a) => a.id).toList();
      expect(ids, [kReminderActionComplete, kReminderActionDismiss]);
    });

    test('alarm：最高优先级 + 闹钟类别 + 全屏 intent，带完成/关闭', () {
      final d = androidReminderDetailsFor(TaskRemindKind.alarm);
      expect(d.channelId, ReminderService.alarmChannelId);
      expect(d.importance, Importance.max);
      expect(d.priority, Priority.max);
      expect(d.category, AndroidNotificationCategory.alarm);
      expect(d.fullScreenIntent, isTrue);
      expect(d.ongoing, isTrue);
      expect(d.autoCancel, isFalse);
      expect(d.actions, hasLength(2));
    });

    test('全屏 intent 未授权时降级 heads-up（fullScreenIntent=false）', () {
      final d = androidReminderDetailsFor(TaskRemindKind.alarm,
          fullScreenIntentAllowed: false);
      expect(d.fullScreenIntent, isFalse);
      expect(d.importance, Importance.max, reason: '降级后仍是最高优先级');
    });

    test('未知档位按普通通知处理', () {
      final d = androidReminderDetailsFor('whatever');
      expect(d.channelId, ReminderService.channelId);
    });
  });

  group('工具参数校验与提案执行', () {
    late Database db;
    final appDb = AppDatabase.instance;
    final service = ProposalService.instance;
    final executor = ProposalExecutor.instance;

    const convId = 'conv-rk';

    ParsedToolBlock block(int index, String tool, Map<String, dynamic> args) =>
        ParsedToolBlock(index: index, tool: tool, args: args, raw: '{}');

    setUp(() async {
      db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      await createBaseTables(db);
      appDb.debugAttachDatabase(db);
      UndoService.instance.clear();
      final now = DateTime.now().millisecondsSinceEpoch;
      await appDb.insertConversation(
          Conversation(id: convId, title: '测试对话', createdAt: now, updatedAt: now));
    });

    tearDown(() async {
      // 任务写操作会起重排 timer；等它跑完再关内存库
      await Future<void>.delayed(const Duration(milliseconds: 450));
      UndoService.instance.clear();
      appDb.debugDetachDatabase();
      await db.close();
    });

    test('task.create：remindKind 枚举非法被拒，合法落 pending', () async {
      final bad = await service.handleToolBlock(
        conversationId: convId,
        batchId: 'rk-bad',
        block: block(0, 'task.create', {'title': '买菜', 'remindKind': 'loud'}),
      );
      expect(bad, isA<ProposalValidationFailure>());

      final good = await service.handleToolBlock(
        conversationId: convId,
        batchId: 'rk-good',
        block:
            block(0, 'task.create', {'title': '买菜', 'remindKind': 'alarm'}),
      );
      expect(good, isA<ProposalCreated>());
    });

    test('task.update：remindKind 可改且枚举受控', () async {
      await insertTask(db, 't1', title: '买菜');
      final bad = await service.handleToolBlock(
        conversationId: convId,
        batchId: 'rk-ubad',
        block: block(
            0, 'task.update', {'id': 't1', 'remindKind': 'scream'}),
      );
      expect(bad, isA<ProposalValidationFailure>());

      final good = await service.handleToolBlock(
        conversationId: convId,
        batchId: 'rk-ugood',
        block: block(
            0, 'task.update', {'id': 't1', 'remindKind': 'sticky'}),
      );
      expect(good, isA<ProposalCreated>());
    });

    test('提案执行：task.create 带 remindKind 落库', () async {
      final outcome = await service.handleToolBlock(
        conversationId: convId,
        batchId: 'rk-exec',
        block: block(0, 'task.create',
            {'title': '早起', 'remindKind': 'alarm'}),
      );
      expect(outcome, isA<ProposalCreated>());
      final exec = await executor.approve('rk-exec_b0');
      expect(exec.ok, isTrue);
      final task = await appDb.getTaskById('task_rk-exec_b0');
      expect(task, isNotNull);
      expect(task!.remindKind, TaskRemindKind.alarm);
    });

    test('提案执行：task.update 改 remindKind 落库', () async {
      await insertTask(db, 't2', title: '买菜');
      final outcome = await service.handleToolBlock(
        conversationId: convId,
        batchId: 'rk-uexec',
        block: block(
            0, 'task.update', {'id': 't2', 'remindKind': 'sticky'}),
      );
      expect(outcome, isA<ProposalCreated>());
      final exec = await executor.approve('rk-uexec_b0');
      expect(exec.ok, isTrue);
      expect((await appDb.getTaskById('t2'))?.remindKind,
          TaskRemindKind.sticky);
    });
  });
}
