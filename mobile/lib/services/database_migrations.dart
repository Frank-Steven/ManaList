/// 数据库迁移链与建表函数（2026-12 自 database.dart 拆出，ux-improvements §8）：
/// v5→v6 links 表、v8 建表族、v9–v16 逐版迁移、op_log（v12）与锚点规范化。
/// 全部为顶层函数、只依赖 DatabaseExecutor——可用 sqflite_common_ffi 直接单测，
/// 不依赖 AppDatabase 单例。升级编排见 database.dart 的 AppDatabase._onUpgrade。
library;

import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../models/message.dart' show computeContentHash;
import 'assistant/models.dart'
    show anchorMarker, AnchorCreatedBy, AnchorTargetType;

Future<void> createMessageTaskLinksTable(DatabaseExecutor db) async {
  await db.execute('''
    CREATE TABLE IF NOT EXISTS message_task_links(
      message_id TEXT NOT NULL,
      task_id TEXT NOT NULL,
      created_at INTEGER NOT NULL,
      PRIMARY KEY(message_id, task_id)
    )
  ''');
  await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_links_task ON message_task_links(task_id)');
}

/// v5 → v6 数据迁移：把旧的 1:1 绑定（messages.linked_task_id 与
/// tasks.source_message_id 两个方向）灌进关联表。旧的列保留不删（兼容只读回放）。
Future<void> migrateLinksToV6(DatabaseExecutor db) async {
  final now = DateTime.now().millisecondsSinceEpoch;
  await db.rawInsert('''
    INSERT OR IGNORE INTO message_task_links(message_id, task_id, created_at)
    SELECT id, linked_task_id, ? FROM messages WHERE linked_task_id IS NOT NULL
  ''', [now]);
  await db.rawInsert('''
    INSERT OR IGNORE INTO message_task_links(message_id, task_id, created_at)
    SELECT source_message_id, id, ? FROM tasks WHERE source_message_id IS NOT NULL
  ''', [now]);
}

/// DB v8 建表（design-v3 §1.1/§1.3/§1.4）：task_anchors / files /
/// conversations / chat_messages / change_proposals。onCreate 与 v8 迁移共用。
///
/// v9 起初始建表直接带上新列（files.folder、conversations.draft_attachments）；
/// 老库升级链走 [migrateToV9] 的幂等 ALTER（先查 PRAGMA 再加列），两条路径收敛。
Future<void> createV8Tables(DatabaseExecutor db) async {
  await db.execute('''
    CREATE TABLE IF NOT EXISTS task_anchors(
      id TEXT PRIMARY KEY,
      task_id TEXT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
      target_type TEXT NOT NULL,
      target_id TEXT NOT NULL,
      label TEXT,
      created_by TEXT NOT NULL,
      created_at INTEGER NOT NULL
    )
  ''');
  await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_anchors_task ON task_anchors(task_id)');
  await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_anchors_target ON task_anchors(target_type, target_id)');
  await db.execute('''
    CREATE TABLE IF NOT EXISTS files(
      id TEXT PRIMARY KEY,
      name TEXT NOT NULL,
      mime_type TEXT,
      size INTEGER,
      local_path TEXT NOT NULL,
      source TEXT NOT NULL,
      folder TEXT NOT NULL DEFAULT '',
      hidden INTEGER NOT NULL DEFAULT 0,
      created_at INTEGER NOT NULL
    )
  ''');
  await db.execute('''
    CREATE TABLE IF NOT EXISTS conversations(
      id TEXT PRIMARY KEY,
      title TEXT NOT NULL,
      model_config_id TEXT,
      draft_attachments TEXT NOT NULL DEFAULT '[]',
      pinned INTEGER NOT NULL DEFAULT 0,
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL
    )
  ''');
  await db.execute('''
    CREATE TABLE IF NOT EXISTS chat_messages(
      id TEXT PRIMARY KEY,
      conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
      role TEXT NOT NULL,
      content TEXT NOT NULL,
      attachments TEXT,
      status TEXT NOT NULL,
      thinking TEXT,
      thinking_ms INTEGER,
      created_at INTEGER NOT NULL
    )
  ''');
  await db.execute('''
    CREATE TABLE IF NOT EXISTS change_proposals(
      id TEXT PRIMARY KEY,
      conversation_id TEXT REFERENCES conversations(id) ON DELETE SET NULL,
      batch_id TEXT,
      tool TEXT NOT NULL,
      summary TEXT NOT NULL,
      payload TEXT NOT NULL,
      status TEXT NOT NULL,
      created_at INTEGER NOT NULL,
      resolved_at INTEGER
    )
  ''');
  await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_proposals_status ON change_proposals(status)');
}

/// v7 → v8 迁移（design-v3 §1.5）：message_task_links 全量行 +
/// messages.linked_task_id 非空行 → task_anchors（按 (message_id, task_id)
/// 去重，悬挂引用跳过），marker 以空格分隔追加到对应消息正文末尾；
/// 完成后 DROP message_task_links；notes 加 attachments 列。
///
/// 锚点 id 为新的小写 uuid，created_by='user'，label 取任务标题快照。
/// content_hash 不在此重算：迁移产生的尾部空格差异不应改变既有去重语义
/// （details §1.4 的重算只约束编辑与锚点插入/移除路径）。
Future<void> migrateToV8(DatabaseExecutor db) async {
  await createV8Tables(db);

  final taskTitles = {
    for (final r in await db.query('tasks', columns: ['id', 'title']))
      r['id'] as String: r['title'] as String,
  };
  final messageRows =
      await db.query('messages', columns: ['id', 'body', 'created_at', 'linked_task_id']);
  final bodies = {for (final r in messageRows) r['id'] as String: r['body'] as String};

  // (messageId, taskId, createdAt)，按关联创建时间升序收集、去重、悬挂跳过
  final pairs = <(String, String, int)>[];
  final seen = <String>{};
  void add(String messageId, String taskId, int createdAt) {
    if (!seen.add('$messageId|$taskId')) return;
    if (!taskTitles.containsKey(taskId)) return; // 任务已删：悬挂引用
    if (!bodies.containsKey(messageId)) return; // 消息已删：悬挂引用
    pairs.add((messageId, taskId, createdAt));
  }

  final linkRows =
      await db.query('message_task_links', orderBy: 'created_at ASC');
  for (final r in linkRows) {
    add(r['message_id'] as String, r['task_id'] as String,
        (r['created_at'] as num).toInt());
  }
  for (final r in messageRows) {
    final linked = r['linked_task_id'] as String?;
    if (linked != null) {
      add(r['id'] as String, linked, (r['created_at'] as num).toInt());
    }
  }

  const uuid = Uuid();
  final markersByMessage = <String, List<String>>{};
  for (final (messageId, taskId, createdAt) in pairs) {
    final anchorId = uuid.v4();
    await db.insert('task_anchors', {
      'id': anchorId,
      'task_id': taskId,
      'target_type': AnchorTargetType.message,
      'target_id': messageId,
      'label': taskTitles[taskId],
      'created_by': AnchorCreatedBy.user,
      'created_at': createdAt,
    });
    markersByMessage
        .putIfAbsent(messageId, () => [])
        .add(anchorMarker(anchorId));
  }
  for (final entry in markersByMessage.entries) {
    final body = bodies[entry.key]!;
    final markers = entry.value.join(' ');
    await db.update(
      'messages',
      {'body': body.isEmpty ? markers : '$body $markers'},
      where: 'id = ?',
      whereArgs: [entry.key],
    );
  }

  await db.execute('DROP TABLE message_task_links');
  // 升级链上 notes 可能是新建的（已带 attachments 列），先查再加。
  final noteCols = await db.rawQuery('PRAGMA table_info(notes)');
  if (!noteCols.any((c) => c['name'] == 'attachments')) {
    await db.execute(
        "ALTER TABLE notes ADD COLUMN attachments TEXT NOT NULL DEFAULT '[]'");
  }
}

/// v8 → v9 迁移：files 加 folder 列（路径式虚拟文件夹，'' = 根目录）；
/// conversations 加 draft_attachments 列（草稿附件 JSON 数组 [{type,id}]，
/// 库页「发送给助理」与对话页附件选择器的落点，发送后清空）。
/// 幂等：先查 PRAGMA 再 ALTER，初始建表（createV8Tables）已带新列时不重复加。
Future<void> migrateToV9(DatabaseExecutor db) async {
  final fileCols = await db.rawQuery('PRAGMA table_info(files)');
  if (!fileCols.any((c) => c['name'] == 'folder')) {
    await db.execute(
        "ALTER TABLE files ADD COLUMN folder TEXT NOT NULL DEFAULT ''");
  }
  final convCols = await db.rawQuery('PRAGMA table_info(conversations)');
  if (!convCols.any((c) => c['name'] == 'draft_attachments')) {
    await db.execute(
        "ALTER TABLE conversations ADD COLUMN draft_attachments TEXT NOT NULL DEFAULT '[]'");
  }
}

/// v9 → v10 迁移：library_folders 表（空文件夹持久化，2026-11-01）。
/// v9 的文件夹只由文件 folder 字段派生（虚拟），会话内新建的空文件夹
/// 重启即丢；v10 起新建文件夹落表，列表/移动选择器派生时与文件
/// folder 字段取并集（空文件夹删除 = 删表内行）。
Future<void> migrateToV10(DatabaseExecutor db) async {
  await db.execute('''
    CREATE TABLE IF NOT EXISTS library_folders(
      path TEXT PRIMARY KEY,
      created_at INTEGER NOT NULL
    )
  ''');
}

/// v10 → v11 迁移：conversations.pinned（对话置顶，assistant-v4 批次 D，
/// assistant-v4-ui §2.2：置顶区排在普通区之前，区间细分隔线）。
/// PRAGMA 守卫保证幂等（onCreate 的新表已带该列时跳过）。
Future<void> migrateToV11(DatabaseExecutor db) async {
  final cols = await db.rawQuery('PRAGMA table_info(conversations)');
  if (!cols.any((c) => c['name'] == 'pinned')) {
    await db.execute(
        'ALTER TABLE conversations ADD COLUMN pinned INTEGER NOT NULL DEFAULT 0');
  }
}

/// v13（F33）：chat_messages.thinking —— 助手思考文本落库。
/// PRAGMA 守卫保证幂等（onCreate 的新表已带该列时跳过）。
Future<void> migrateToV13(DatabaseExecutor db) async {
  final cols = await db.rawQuery('PRAGMA table_info(chat_messages)');
  if (!cols.any((c) => c['name'] == 'thinking')) {
    await db.execute('ALTER TABLE chat_messages ADD COLUMN thinking TEXT');
  }
}

/// v14（F35 收尾）：chat_messages.thinking_ms —— 思考耗时落库，
/// 否则回合结束后只能显示「已思考 0s」。PRAGMA 守卫保证幂等。
Future<void> migrateToV14(DatabaseExecutor db) async {
  final cols = await db.rawQuery('PRAGMA table_info(chat_messages)');
  if (!cols.any((c) => c['name'] == 'thinking_ms')) {
    await db.execute('ALTER TABLE chat_messages ADD COLUMN thinking_ms INTEGER');
  }
}

/// v15（B46）：已归档「全选批量删除」的一次性撤销备份。
///
/// 备份的是**完整原行**（row_json），恢复不依赖 Messages 模型字段增减；
/// 锚点单独一张表（删消息会级联删 task_anchors，恢复必须**先 messages 后 anchors**）。
/// onCreate 与 v14→v15 迁移共用，IF NOT EXISTS 保证幂等。
Future<void> migrateToV15(DatabaseExecutor db) async {
  await db.execute('''
    CREATE TABLE IF NOT EXISTS undo_deleted_messages(
      batch_id TEXT NOT NULL,
      message_id TEXT NOT NULL,
      row_json TEXT NOT NULL,
      created_at INTEGER NOT NULL,
      PRIMARY KEY(batch_id, message_id)
    )
  ''');
  await db.execute('''
    CREATE TABLE IF NOT EXISTS undo_deleted_anchors(
      batch_id TEXT NOT NULL,
      anchor_id TEXT NOT NULL,
      row_json TEXT NOT NULL,
      created_at INTEGER NOT NULL,
      PRIMARY KEY(batch_id, anchor_id)
    )
  ''');
  await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_undo_msgs_created ON undo_deleted_messages(created_at)');
  await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_undo_anchors_created ON undo_deleted_anchors(created_at)');
}

/// v16（R03-A6）：回合检查点 —— 崩溃/被杀后重启恢复在途回合。
///
/// 只存「恢复请求所需的最小状态」：已生成正文/思考、下一个待处理块序号、
/// 已用续跑轮数、输入文本与附件。恢复走「重发请求 + 跳过已处理块」，
/// **不是**续接上游流。onCreate 与 v15→v16 迁移共用，IF NOT EXISTS 保证幂等。
Future<void> migrateToV16(DatabaseExecutor db) async {
  await db.execute('''
    CREATE TABLE IF NOT EXISTS assistant_turn_checkpoints(
      assistant_message_id TEXT PRIMARY KEY,
      conversation_id TEXT NOT NULL,
      phase TEXT NOT NULL,
      visible_text TEXT NOT NULL DEFAULT '',
      thinking_text TEXT NOT NULL DEFAULT '',
      next_block_index INTEGER NOT NULL DEFAULT 0,
      continuation_round INTEGER NOT NULL DEFAULT 0,
      input_text TEXT NOT NULL,
      input_attachments TEXT NOT NULL DEFAULT '[]',
      reasoning TEXT,
      updated_at INTEGER NOT NULL
    )
  ''');
  await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_turn_checkpoints_conversation ON assistant_turn_checkpoints(conversation_id)');
}

/// v17（2026-12，用户定稿）：files.hidden —— 对话页单独上传的图片随对话
/// 存储、不在库（文件分区/文件夹派生）中显示。PRAGMA 守卫保证幂等
/// （onCreate 的新表已带该列时跳过）。
Future<void> migrateToV17(DatabaseExecutor db) async {
  final cols = await db.rawQuery('PRAGMA table_info(files)');
  if (!cols.any((c) => c['name'] == 'hidden')) {
    await db.execute(
        'ALTER TABLE files ADD COLUMN hidden INTEGER NOT NULL DEFAULT 0');
  }
}

/// task_dependencies 建表（DB v18，2026-12 用户定稿「父子任务 → 依赖任务」）。
/// 语义：task_id 依赖 depends_on_task_id —— 后者先完成，前者才就绪；
/// 多对多，由服务层做环检测。onCreate 与 v18 迁移共用。
Future<void> createTaskDependenciesTable(DatabaseExecutor db) async {
  await db.execute('''
    CREATE TABLE IF NOT EXISTS task_dependencies(
      task_id TEXT NOT NULL,
      depends_on_task_id TEXT NOT NULL,
      created_at INTEGER NOT NULL,
      PRIMARY KEY(task_id, depends_on_task_id)
    )
  ''');
  await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_task_deps_on ON task_dependencies(depends_on_task_id)');
}

/// v18（2026-12，用户定稿）：父子任务（tasks.parent_id，仅一级树）改为
/// 依赖任务（多对多 DAG）。存量父子关系按「父任务依赖子任务」落成依赖边
/// （原语义就是子先完成父才完成），随后清空 parent_id —— 列保留不删
/// （兼容旧存档回放），但 v18 起代码不再读写。
/// 幂等：INSERT OR IGNORE + parent_id 置空可重复执行。
Future<void> migrateToV18(DatabaseExecutor db) async {
  await createTaskDependenciesTable(db);
  final now = DateTime.now().millisecondsSinceEpoch;
  await db.rawInsert(
      'INSERT OR IGNORE INTO task_dependencies(task_id, depends_on_task_id, created_at) '
      'SELECT parent_id, id, ? FROM tasks WHERE parent_id IS NOT NULL',
      [now]);
  await db.execute(
      'UPDATE tasks SET parent_id = NULL WHERE parent_id IS NOT NULL');
}
/// v19（2026-12 用户定稿）：tasks.remind_kind —— 定时提醒档位
/// （notification 普通通知 / sticky 常驻通知 / alarm 闹钟）。
/// 存量任务默认 notification = 既有行为（到 startAt 一条普通通知）。幂等。
Future<void> migrateToV19(DatabaseExecutor db) async {
  final cols = await db.rawQuery('PRAGMA table_info(tasks)');
  if (!cols.any((c) => c['name'] == 'remind_kind')) {
    await db.execute(
        "ALTER TABLE tasks ADD COLUMN remind_kind TEXT NOT NULL DEFAULT 'notification'");
  }
}
/// v20 保存分拣调用的目标集合、每条消息的完成标记和简短失败原因。
Future<void> migrateToV20(DatabaseExecutor db) async {
  await db.execute('''
    CREATE TABLE IF NOT EXISTS assistant_triage_targets (
      call_id TEXT NOT NULL,
      conversation_id TEXT NOT NULL,
      batch_id TEXT NOT NULL,
      message_id TEXT NOT NULL,
      position INTEGER NOT NULL,
      complete INTEGER NOT NULL DEFAULT 0,
      failure TEXT,
      PRIMARY KEY (call_id, message_id)
    )
  ''');
  await db.execute('''
    CREATE INDEX IF NOT EXISTS idx_triage_targets_conversation
    ON assistant_triage_targets(conversation_id)
  ''');
  await db.execute('''
    CREATE INDEX IF NOT EXISTS idx_triage_targets_batch
    ON assistant_triage_targets(batch_id)
  ''');
}

/// op_log 建表（crdt.md §2.2/§7，DB v12）。onCreate 与 v12 迁移共用。
Future<void> createOpLogTable(DatabaseExecutor db) async {
  await db.execute('''
    CREATE TABLE IF NOT EXISTS op_log(
      op_id TEXT PRIMARY KEY,
      actor TEXT NOT NULL,
      lamport INTEGER NOT NULL,
      target TEXT NOT NULL,
      kind TEXT NOT NULL,
      payload TEXT,
      base TEXT,
      created_at INTEGER NOT NULL
    )
  ''');
  await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_op_log_target ON op_log(target)');
  await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_op_log_lamport ON op_log(lamport)');
}

/// v11 → v12 迁移（crdt.md §7 + anchors-v2.md §6，同窗口）：
/// 1. 新增 op_log 表（现有物化状态视为 lamport=0 的初始折叠，不补历史 op）；
/// 2. 行内 marker 锚点 → 对象级锚点：剥离 messages/notes 正文中的
///    ⟦task:<id>⟧ marker；note 锚点改写为所属章节（target_type='chapter'）；
///    同一 (task_id, target_type, target_id) 多条去重保留最早 created_at；
///    受影响消息的 content_hash 按原文明文重算（OR IGNORE 防撞 UNIQUE）。
Future<void> migrateToV12(DatabaseExecutor db) async {
  await createOpLogTable(db);
  await normalizeAnchorsToObjectLevel(db);
}

/// 行内 marker → 对象级锚点归一化（anchors-v2.md §6）：
/// 1. note 锚点改写为所属章节（target_type='chapter'），悬挂行删除；
/// 2. 同一 (task_id, target_type, target_id) 多条去重，保留最早 created_at；
/// 3. 剥离 messages/notes 正文中的 ⟦task:<id>⟧ marker（连同追加式分隔
///    空白），受影响消息的 content_hash 按原文明文重算（OR IGNORE 防撞
///    UNIQUE）。
/// v12 迁移与旧版存档导入（import 后正文/锚点仍是行内形态）共用。
/// 剥离行内 marker（连同追加式 marker 前的分隔空白），
/// v12 迁移、存档导入归一化、旧版撤销快照回写共用。
String stripMarkersWithSpacing(String text) => text.replaceAll(
    RegExp(r' ?⟦task:[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}⟧'),
    '');

Future<void> normalizeAnchorsToObjectLevel(DatabaseExecutor db) async {
  // 1) note 锚点 → 章节锚点
  final noteAnchors = await db.query('task_anchors',
      where: "target_type = 'note'");
  for (final a in noteAnchors) {
    final noteRows = await db.query('notes',
        columns: ['chapter_id'],
        where: 'id = ?',
        whereArgs: [a['target_id']],
        limit: 1);
    if (noteRows.isEmpty) {
      // 悬挂锚点（目标笔记已不存在）：直接删行
      await db.delete('task_anchors', where: 'id = ?', whereArgs: [a['id']]);
      continue;
    }
    await db.update('task_anchors',
        {'target_type': 'chapter', 'target_id': noteRows.first['chapter_id']},
        where: 'id = ?', whereArgs: [a['id']]);
  }

  // 2) 同一对象多条锚点去重（保留最早 created_at，并列取 id 最小者）
  final all = await db.query('task_anchors',
      orderBy: 'created_at ASC, id ASC');
  final kept = <String>{};
  final dupeIds = <String>[];
  for (final a in all) {
    final key = '${a['task_id']}|${a['target_type']}|${a['target_id']}';
    if (kept.add(key)) continue;
    dupeIds.add(a['id'] as String);
  }
  for (final id in dupeIds) {
    await db.delete('task_anchors', where: 'id = ?', whereArgs: [id]);
  }

  // 3) 剥离正文 marker（连同追加式 marker 前的分隔空白），消息哈希重算
  final messages = await db.query('messages',
      columns: ['id', 'package_name', 'title', 'body', 'posted_at'],
      where: "body LIKE '%⟦task:%'");
  for (final m in messages) {
    final body = stripMarkersWithSpacing(m['body'] as String);
    await db.rawUpdate(
      'UPDATE OR IGNORE messages SET body = ?, content_hash = ? WHERE id = ?',
      [
        body,
        computeContentHash(m['package_name'] as String, m['title'] as String,
            body, (m['posted_at'] as num).toInt()),
        m['id'],
      ],
    );
  }
  final notes = await db.query('notes',
      columns: ['id', 'content'], where: "content LIKE '%⟦task:%'");
  for (final n in notes) {
    await db.update(
        'notes',
        {'content': stripMarkersWithSpacing(n['content'] as String)},
        where: 'id = ?',
        whereArgs: [n['id']]);
  }
}

/// 批量入库的分块大小：SQLite 的绑定变量上限（老版本 999），留足余量。
const int kMessageHashLookupChunk = 400;

/// D01（2026-11-27，用户选定「非聊天来源 2 秒」）：非聊天来源的**近重复窗口**。
///
/// 同一 key（packageName + title + body + sender）在 ±[kMessageNearDupWindowMs]
/// 内（**含边界**）只保留第一条 —— 天气/音乐这类来源会在 20ms~1.3s 内重复推送
/// 同一内容，但每次 contentHash 不同（时间戳/计数变化），UNIQUE 拦不住。
///
/// 聊天来源**不适用**（同一句话连发两次是正常的），窗口只作用于
/// !isChatSource(packageName, appName) 的行。
const int kMessageNearDupWindowMs = 2000;

/// 近重复比较用的内容 key（不含 postedAt）。
///
/// 用 U+001F 分隔（与近重复查询里的 char(31) 一致），避免正文含分隔符导致串味；
/// sender 为 null 按空串处理（与 SQL 的 ifnull 保持一致）。
String messageNearDupKey({
  required String packageName,
  required String title,
  required String body,
  String? sender,
}) {
  const sep = '\u001f';
  return '$packageName$sep$title$sep$body$sep${sender ?? ''}';
}

/// 「按 contentHash 去重后批量插入」的事务内实现（O03，2026-10-21）。
///
/// 语义与**逐条**调用 [AppDatabase.insertMessageIfNew] 等价：
/// - 批内同一个 contentHash 只留**第一条**（先到先得，与逐条 check-then-insert 一致）；
/// - 库里已存在的 hash 跳过（不覆盖、不更新）；
/// - 插入顺序 = 入参顺序（rowid 递增，保证与队列文件读取顺序一致）。
///
/// 拆成顶层函数（而不是直接写在 AppDatabase 里）是为了能用 sqflite_common_ffi
/// 直接单测，不依赖 AppDatabase 单例与迁移链。调用方负责提供事务——
/// [AppDatabase.insertMessagesIfNew] 就是 `db.transaction(...)` 包一层。
///
/// 返回实际新增条数（被跳过的不计）。
