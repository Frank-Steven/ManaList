import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../models/conversation.dart';
import '../models/library_file.dart';
import '../models/message.dart';
import '../models/note.dart';
import '../models/task.dart';
import 'app_log.dart';
import 'assistant/models.dart';
import 'crdt.dart';
import 'fold_markers.dart' show isChatSource;
import 'reminder_service.dart';
export 'database_migrations.dart';

import 'database_migrations.dart';

/// 收件箱按应用筛选用的来源应用项。
class SourceApp {
  final String packageName;
  final String? appName;

  const SourceApp(this.packageName, this.appName);

  String get displayName =>
      (appName != null && appName!.isNotEmpty) ? appName! : packageName;
}

List<String> _stringList(dynamic v) =>
    v == null ? const [] : (v as List).map((e) => e.toString()).toList();

int? _intOrNull(dynamic v) => v == null ? null : (v as num).toInt();

/// 本地 SQLite 存储（设计 §1，DB v5）：messages / tasks / 笔记三级为主表；
/// v1 的 raw_messages / structured_items 旧表保留不删（只删了读写代码）。
///
/// v6 的 message_task_links 表在 v8 被 task_anchors 取代并 DROP；
/// 以下两个函数仅保留给 v5→v6 升级链使用（全新安装不再建 links 表）。
Future<int> insertMessagesIfNewInto(
    DatabaseExecutor txn, List<Message> messages) async {
  if (messages.isEmpty) return 0;

  // 1) 批内按 hash 去重：同 hash 只留第一条（先到先得）
  final seenHashes = <String>{};
  final hashUnique = <Message>[];
  for (final m in messages) {
    if (seenHashes.add(m.contentHash)) hashUnique.add(m);
  }

  // 1b) 批内非聊天近重复：同 key 只有在**窗口内**才跳（窗口外必须保留）。
  // 记录每个 key 已保留的 postedAt 列表，逐条比较 |Δ| <= 2000。
  final seenNearTimes = <String, List<int>>{};
  final candidates = <Message>[];
  for (final m in hashUnique) {
    if (isChatSource(m.packageName, m.appName)) {
      candidates.add(m); // 聊天来源不做近重复拦截
      continue;
    }
    final key = messageNearDupKey(
        packageName: m.packageName,
        title: m.title,
        body: m.body,
        sender: m.sender);
    final times = seenNearTimes[key];
    final isNearDup = times != null &&
        times.any((t) => (t - m.postedAt).abs() <= kMessageNearDupWindowMs);
    if (isNearDup) continue; // 窗口内同内容：拦掉
    (times ?? (seenNearTimes[key] = <int>[])).add(m.postedAt);
    candidates.add(m);
  }

  // 2) 一次查出库中已存在的 hash（分块，避免超出 SQLite 绑定变量上限）
  final existing = <String>{};
  for (var i = 0; i < candidates.length; i += kMessageHashLookupChunk) {
    final end = i + kMessageHashLookupChunk <= candidates.length
        ? i + kMessageHashLookupChunk
        : candidates.length;
    final part = <String>[
      for (var j = i; j < end; j++) candidates[j].contentHash,
    ];
    final rows = await txn.query('messages',
        columns: ['content_hash'],
        where: 'content_hash IN (${List.filled(part.length, '?').join(',')})',
        whereArgs: part);
    for (final r in rows) {
      existing.add(r['content_hash'] as String);
    }
  }

  // 2b) 库内非聊天近重复：**一次**时间窗查询取回相关行，内存里比较 |ΔpostedAt|。
  //     窗口取 [批内最早 - 2000, 批内最晚 + 2000]：逐条只需 ±2000，故整体并集足够。
  //     只查一次（不按条数 N 次 SQL），候选行里再用 isChatSource 排除聊天来源。
  final nearCandidates = <Message>[
    for (final m in candidates)
      if (!isChatSource(m.packageName, m.appName)) m,
  ];
  final nearBlocked = <String>{}; // 用 message id 记录被拦下的行
  if (nearCandidates.isNotEmpty) {
    var minAt = nearCandidates.first.postedAt;
    var maxAt = minAt;
    for (final m in nearCandidates) {
      if (m.postedAt < minAt) minAt = m.postedAt;
      if (m.postedAt > maxAt) maxAt = m.postedAt;
    }
    // 只取「时间窗内 **且** 内容 key 命中」的行：时间窗避免跨日回放扫全天，
    // key IN 分块（≤400）避免绑定变量超限；两者都不做逐条 SQL。
    final nearKeys = <String>[];
    final nearKeySet = <String>{};
    for (final m in nearCandidates) {
      final k = messageNearDupKey(
          packageName: m.packageName,
          title: m.title,
          body: m.body,
          sender: m.sender);
      if (nearKeySet.add(k)) nearKeys.add(k);
    }
    final existingByKey = <String, List<int>>{};
    for (var i = 0; i < nearKeys.length; i += kMessageHashLookupChunk) {
      final end = i + kMessageHashLookupChunk <= nearKeys.length
          ? i + kMessageHashLookupChunk
          : nearKeys.length;
      final part = nearKeys.sublist(i, end);
      final placeholders = List.filled(part.length, '?').join(',');
      final nearRows = await txn.query(
        'messages',
        columns: const [
          'package_name',
          'app_name',
          'title',
          'body',
          'sender',
          'posted_at',
        ],
        // key 表达式必须与 messageNearDupKey 完全一致（U+001F = char(31)、sender ifnull ''）
        where: 'posted_at >= ? AND posted_at <= ? AND '
            "(package_name||char(31)||title||char(31)||body||char(31)||ifnull(sender,'')) IN ($placeholders)",
        whereArgs: [
          minAt - kMessageNearDupWindowMs,
          maxAt + kMessageNearDupWindowMs,
          ...part,
        ],
      );
      for (final r in nearRows) {
        final pkg = (r['package_name'] as String?) ?? '';
        if (isChatSource(pkg, r['app_name'] as String?)) continue;
        final key = messageNearDupKey(
          packageName: pkg,
          title: (r['title'] as String?) ?? '',
          body: (r['body'] as String?) ?? '',
          sender: r['sender'] as String?,
        );
        existingByKey.putIfAbsent(key, () => <int>[]).add(
            (r['posted_at'] as num).toInt());
      }
    }
    for (final m in nearCandidates) {
      final at = existingByKey[messageNearDupKey(
        packageName: m.packageName,
        title: m.title,
        body: m.body,
        sender: m.sender,
      )];
      if (at == null) continue;
      if (at.any((t) => (t - m.postedAt).abs() <= kMessageNearDupWindowMs)) {
        nearBlocked.add(m.id);
      }
    }
  }

  // 3) 只插新的（batch = 事务内的多条 insert，一次性提交）
  final batch = txn.batch();
  var inserted = 0;
  for (final m in candidates) {
    if (existing.contains(m.contentHash)) continue;
    if (nearBlocked.contains(m.id)) continue;
    batch.insert('messages', m.toRow());
    inserted++;
  }
  if (inserted > 0) await batch.commit(noResult: true);
  return inserted;
}

/// 删除任务撤销快照中的一条受影响正文（[AppDatabase.snapshotTaskDeletion]）。
///
/// v12 起锚点不入正文，新快照不再产生本类条目；本类仅为兼容旧版撤销
/// payload（行内 marker 时代）保留，回写前剥离 marker。
class TaskDeletionBodySnapshot {
  final String targetType; // AnchorTargetType.message | note
  final String targetId;

  /// 删除前的正文原文（可能含旧版 ⟦task:id⟧ marker，回写前剥离）。
  final String content;

  /// 删除前的留痕字段原值：message.edited_at / note.updated_at。
  final int? editedAt;

  const TaskDeletionBodySnapshot({
    required this.targetType,
    required this.targetId,
    required this.content,
    required this.editedAt,
  });

  factory TaskDeletionBodySnapshot.fromJson(Map<String, dynamic> json) =>
      TaskDeletionBodySnapshot(
        targetType: json['targetType'] as String,
        targetId: json['targetId'] as String,
        content: json['content'] as String,
        editedAt: (json['editedAt'] as num?)?.toInt(),
      );

  Map<String, dynamic> toJson() => {
        'targetType': targetType,
        'targetId': targetId,
        'content': content,
        'editedAt': editedAt,
      };
}

/// 删除任务的撤销快照（details §1.5 撤销补全）：任务行由调用方持有，
/// 本快照覆盖 [AppDatabase.deleteTasks] 事务内被级联删除的 task_anchors 行。
/// v12 起锚点不入正文（anchors-v2.md §2），正文不受任务删除影响，
/// [bodies] 恒为空，仅为兼容旧版 payload 保留。
class TaskDeletionSnapshot {
  final List<TaskAnchor> anchors;
  final List<TaskDeletionBodySnapshot> bodies;

  /// 删除时被级联清掉的依赖边（v18）：{'task_id','depends_on_task_id','created_at'}。
  final List<Map<String, Object?>> dependencies;

  const TaskDeletionSnapshot({
    required this.anchors,
    required this.bodies,
    this.dependencies = const [],
  });

  factory TaskDeletionSnapshot.fromJson(Map<String, dynamic> json) =>
      TaskDeletionSnapshot(
        anchors: [
          for (final a in (json['anchors'] as List?) ?? const [])
            TaskAnchor.fromJson((a as Map).cast<String, dynamic>()),
        ],
        bodies: [
          for (final b in (json['bodies'] as List?) ?? const [])
            TaskDeletionBodySnapshot.fromJson(
                (b as Map).cast<String, dynamic>()),
        ],
        dependencies: [
          for (final d in (json['dependencies'] as List?) ?? const [])
            (d as Map).cast<String, Object?>(),
        ],
      );

  Map<String, dynamic> toJson() => {
        'anchors': [for (final a in anchors) a.toJson()],
        'bodies': [for (final b in bodies) b.toJson()],
        'dependencies': dependencies,
      };
}

typedef TriageTarget = ({
  String callId,
  String messageId,
  String batchId,
  bool complete,
  String? failure,
});

class AppDatabase {
  AppDatabase._();

  /// 列表默认上限（P3-8）：超出时调用方应提示「仅显示前 N 条」而不是静默截断。
  static const defaultMessageLimit = 500;

  /// v20 增加助手分拣进度。
  static const dbVersion = 20;

  /// B46：撤销备份 TTL（与 UndoService 的 10 秒撤销窗口一致）。
  static const undoBackupTtl = Duration(seconds: 10);

  /// B46：批量操作分块大小（IN 列表与事务内单块读取上限）。
  static const undoChunkSize = 500;
  static const defaultTaskLimit = 1000;

  static final AppDatabase instance = AppDatabase._();

  Database? _db;

  /// 测试注入：让 confirm 等写库路径跑内存 SQLite，而不是真机库。
  @visibleForTesting
  void debugAttachDatabase(Database db) => _db = db;

  @visibleForTesting
  void debugDetachDatabase() => _db = null;

  // ---- v12：op_log（crdt.md §2.2） ----
  // 物化表是「当前值缓存」，op_log 是事实源；写路径双写（落 op + 更新物化表），
  // 读路径仍走物化表。lamport 为库级单调计数，打开/附加库时从 op_log 恢复。

  int _lamport = 0;

  Future<void> _restoreLamport(Database db) async {
    final rows =
        await db.rawQuery('SELECT MAX(lamport) AS m FROM op_log');
    _lamport = (rows.first['m'] as num?)?.toInt() ?? 0;
  }

  /// 落一条 op 并返回其 lamport。[base] 缺省时自动填该 target 的当前版本
  /// （人工即时操作的 base = 当前版本，crdt.md §2.2）。
  Future<int> recordOp({
    required String actor,
    required String target,
    required String kind,
    Map<String, dynamic>? payload,
    OpStamp? base,
    // R03②：提案执行路径传确定性 op_id（提案ID_字段目标），
    // 使同一提案的多字段写各不相同的 op 且可重放识别；人工/其它调用方不传 = UUID。
    String? opId,
  }) async {
    final db = await database;
    _lamport += 1;
    final lamport = _lamport;
    final effectiveBase = base ?? await currentVersion(target);
    // R03②（修正）：确定性 op_id 只用于「同一次执行」的去重。撤销后再审批
    // 同一提案是**新的合法执行**，而 op_log 是 append-only —— 不能覆盖旧 op，
    // 也不能让主键冲突把这次执行打成失败。做法：保留确定性前缀（恢复逻辑
    // 用 `op_id LIKE '<提案ID>\_%'` 判定领域写入是否已发生），追加唯一后缀。
    var effectiveOpId = opId ?? const Uuid().v4();
    if (opId != null) {
      final dup = await db.query('op_log',
          columns: ['op_id'], where: 'op_id = ?', whereArgs: [effectiveOpId], limit: 1);
      if (dup.isNotEmpty) {
        effectiveOpId = '$opId#${const Uuid().v4()}';
      }
    }
    await db.insert('op_log', {
      'op_id': effectiveOpId,
      'actor': actor,
      'lamport': lamport,
      'target': target,
      'kind': kind,
      'payload': payload == null ? null : jsonEncode(payload),
      'base': effectiveBase == null ? null : jsonEncode(effectiveBase.toJson()),
      'created_at': DateTime.now().millisecondsSinceEpoch,
    });
    return lamport;
  }

  /// R03③：是否存在以「提案ID」为前缀的 op（A2 确定性 op_id 约定：$提案ID_$字段目标）。
  /// 崩溃恢复据此判断该提案的领域写入是否已经发生，避免重复执行。
  Future<bool> hasOpForProposalPrefix(String proposalId) async {
    final db = await database;
    // op_id 形如「提案ID_字段目标」；LIKE 里 '_' 是通配符，必须 ESCAPE 成字面量
    final escaped = proposalId
        .replaceAll('\\', '\\\\')
        .replaceAll('%', '\\%')
        .replaceAll('_', '\\_');
    final rows = await db.query('op_log',
        columns: ['op_id'],
        where: "op_id LIKE ? ESCAPE '\\'",
        whereArgs: ['$escaped\\_%'],
        limit: 1);
    return rows.isNotEmpty;
  }

  /// 某 target（精确寻址串）的当前版本：lamport 最大的那条 op。
  Future<OpStamp?> currentVersion(String target) async {
    final db = await database;
    final rows = await db.query('op_log',
        columns: ['lamport', 'actor', 'op_id'],
        where: 'target = ?',
        whereArgs: [target],
        orderBy: 'lamport DESC',
        limit: 1);
    if (rows.isEmpty) return null;
    final r = rows.first;
    return OpStamp(
        lamport: (r['lamport'] as num).toInt(),
        actor: r['actor'] as String,
        opId: r['op_id'] as String);
  }

  /// 某前缀（如 `tasks:<id>:`）下全部 target 的当前版本（最大 lamport 的 op）。
  Future<OpStamp?> currentVersionPrefix(String targetPrefix) async {
    final db = await database;
    final rows = await db.query('op_log',
        columns: ['lamport', 'actor', 'op_id'],
        where: "target LIKE ? ESCAPE '\\'",
        whereArgs: ['${targetPrefix.replaceAll('\\', '\\\\')}%'],
        orderBy: 'lamport DESC',
        limit: 1);
    if (rows.isEmpty) return null;
    final r = rows.first;
    return OpStamp(
        lamport: (r['lamport'] as num).toInt(),
        actor: r['actor'] as String,
        opId: r['op_id'] as String);
  }

  /// 前缀下 lamport > [sinceLamport] 的全部 op（提案裁决的改动域检测用）。
  Future<List<Map<String, Object?>>> opsOnPrefixSince(
      String targetPrefix, int sinceLamport) async {
    final db = await database;
    return db.query('op_log',
        where: "target LIKE ? ESCAPE '\\' AND lamport > ?",
        whereArgs: [targetPrefix, sinceLamport],
        orderBy: 'lamport ASC');
  }

  /// 最近变更（审计视图用，crdt.md §5），新的在前。
  Future<List<Map<String, Object?>>> recentOps({int limit = 50}) async {
    final db = await database;
    return db.query('op_log',
        orderBy: 'lamport DESC', limit: limit);
  }

  Future<Database> get database async {
    final existing = _db;
    if (existing != null) return existing;
    final dir = await getDatabasesPath();
    _db = await openDatabase(
      p.join(dir, 'msgrepo.db'),
      version: dbVersion,
      onCreate: _onCreate,
      onUpgrade: _onUpgrade,
    );
    await _restoreLamport(_db!);
    // B46：开库后清理过期撤销备份。这里把 db 直接交给私有实现，
    // 不调用公开方法，避免在 openDatabase 回调链里重入本 getter。
    await _cleanupExpiredUndoBackups(_db!);
    return _db!;
  }

  Future<void> _onUpgrade(Database db, int oldVersion, int newVersion) async {
    if (oldVersion < 2) {
      await db.execute(
          'ALTER TABLE raw_messages ADD COLUMN needs_reprocess INTEGER NOT NULL DEFAULT 0');
    }
    if (oldVersion < 3) {
      await _splitFoldedMessages(db);
    }
    if (oldVersion < 4) {
      await _createV4Tables(db);
      await _migrateV3ToV4(db);
    }
    if (oldVersion < 5) {
      await db.execute('ALTER TABLE tasks ADD COLUMN parent_id TEXT');
    }
    if (oldVersion < 6) {
      // N1：消息 ↔ 任务从 1:1 升级为多对多（一条消息可产多个任务，多条消息可指向同一任务）
      await createMessageTaskLinksTable(db);
      await migrateLinksToV6(db);
    }
    if (oldVersion < 7) {
      // v7（2026-10-21，F07）：记录用户手动编辑正文/附件的时间，NULL = 采集原文。
      await db.execute('ALTER TABLE messages ADD COLUMN edited_at INTEGER');
    }
    if (oldVersion < 8) {
      // v8（design-v3 §1.5）：任务锚点/文件/对话/提案；links → 锚点迁移。
      await migrateToV8(db);
    }
    if (oldVersion < 9) {
      // v9：files.folder（虚拟文件夹）+ conversations.draft_attachments（草稿附件）。
      await migrateToV9(db);
    }
    if (oldVersion < 10) {
      // v10：library_folders（空文件夹持久化）。
      await migrateToV10(db);
    }
    if (oldVersion < 11) {
      // v11：conversations.pinned（对话置顶，assistant-v4 批次 D）。
      await migrateToV11(db);
    }
    if (oldVersion < 12) {
      // v12：op_log（crdt.md §7）+ 行内 marker → 对象级锚点迁移（anchors-v2 §6）。
      await migrateToV12(db);
    }
    if (oldVersion < 13) {
      // v13（F33）：chat_messages.thinking —— 回合落定后过程行仍能展开看思考。
      await migrateToV13(db);
    }
    if (oldVersion < 14) {
      // v14（F35）：thinking_ms —— 思考耗时，结束态不再显示 0s。
      await migrateToV14(db);
    }
    if (oldVersion < 15) {
      // v15（B46）：已归档批量删除的撤销备份表（messages / task_anchors 原行 JSON）。
      await migrateToV15(db);
    }
    if (oldVersion < 16) {
      // v16（R03-A6）：回合检查点表（崩溃/被杀后恢复在途回合）。
      await migrateToV16(db);
    }
    if (oldVersion < 17) {
      // v17（2026-12）：files.hidden —— 对话内上传的图片随对话存储、不进库。
      await migrateToV17(db);
    }
    if (oldVersion < 18) {
      // v18（2026-12）：父子任务（parent_id）→ 依赖任务（task_dependencies DAG）。
      await migrateToV18(db);
    }
    if (oldVersion < 19) {
      // v19（2026-12 用户定稿）：tasks.remind_kind —— 定时提醒档位
      // （notification 普通通知 / sticky 常驻通知 / alarm 闹钟）。
      // 存量任务默认 notification = 既有行为（到 startAt 一条普通通知）。
      await migrateToV19(db);
    }
    if (oldVersion < 20) {
      await migrateToV20(db);
    }
  }

  /// 拆分系统折叠通知留下的存量消息：body 形如 "[5条]周辰羽: 。"、
  /// 标题形如 "26软工班长们的窝(3条新消息)"。折叠层里被盖住的历史消息无法找回，
  /// 这里把每条快照还原成它携带的最新一条（去前缀、解析 sender、重算 content_hash）。
  Future<void> _splitFoldedMessages(Database db) async {
    final foldBody = RegExp(r'^\[(\d+)条\]');
    final foldTitle = RegExp(r'\(\d+条新消息\)$');
    final senderPrefix = RegExp(r'^([^:：\n]{1,30})[:：]\s*');
    final rows = await db.query('raw_messages',
        columns: ['id', 'package_name', 'title', 'body', 'posted_at', 'sender'],
        where: "body LIKE '[%条]%' OR title LIKE '%(%条新消息)'");
    for (final row in rows) {
      var title = row['title'] as String;
      var body = row['body'] as String;
      String? sender = row['sender'] as String?;
      final newTitle = title.replaceFirst(foldTitle, '');
      var newBody = body.replaceFirst(foldBody, '');
      if (sender == null) {
        final m = senderPrefix.firstMatch(newBody);
        if (m != null) sender = m.group(1);
      }
      if (newTitle == title && newBody == body) continue;
      await db.update(
        'raw_messages',
        {
          'title': newTitle,
          'body': newBody,
          'sender': sender,
          'content_hash': computeContentHash(row['package_name'] as String,
              newTitle, newBody, row['posted_at'] as int),
        },
        where: 'id = ?',
        whereArgs: [row['id']],
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
    }
  }

  Future<void> _onCreate(Database db, int version) async {
    await db.execute('''
      CREATE TABLE raw_messages(
        id TEXT PRIMARY KEY,
        package_name TEXT NOT NULL,
        app_name TEXT,
        channel_id TEXT,
        conversation_title TEXT,
        sender TEXT,
        title TEXT NOT NULL,
        body TEXT NOT NULL,
        posted_at INTEGER NOT NULL,
        capture_type TEXT NOT NULL,
        attachments TEXT NOT NULL DEFAULT '[]',
        content_hash TEXT NOT NULL UNIQUE,
        status TEXT NOT NULL DEFAULT 'pending',
        needs_reprocess INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL
      )
    ''');
    await db.execute(
        'CREATE INDEX idx_raw_messages_status ON raw_messages(status)');
    await db.execute(
        'CREATE INDEX idx_raw_messages_posted_at ON raw_messages(posted_at)');
    await db.execute('''
      CREATE TABLE structured_items(
        id TEXT PRIMARY KEY,
        raw_message_ids TEXT NOT NULL,
        category TEXT NOT NULL,
        schema_version TEXT NOT NULL,
        title TEXT NOT NULL,
        summary TEXT NOT NULL,
        priority TEXT NOT NULL,
        confidence REAL NOT NULL,
        time TEXT NOT NULL,
        payload TEXT NOT NULL,
        tags TEXT NOT NULL DEFAULT '[]',
        processed_by TEXT NOT NULL,
        created_at INTEGER NOT NULL
      )
    ''');
    await _createV4Tables(db);
    await createV8Tables(db);
    // v10 起初始建库直接带上 library_folders（与老库升级链收敛）
    await migrateToV10(db);
    // v12 起初始建库直接带上 op_log（空库上锚点迁移为 no-op）
    await migrateToV12(db);
    // v15 起初始建库直接带上撤销备份表（B46）
    await migrateToV15(db);
    // v16 起初始建库直接带上回合检查点表（R03-A6）
    await migrateToV16(db);
    // v18 起初始建库直接带上任务依赖表（父子任务 → 依赖任务）
    await createTaskDependenciesTable(db);
    await migrateToV20(db);
  }

  /// v2 数据层建表（设计 §1.1 messages、§1.2 tasks、§1.3 笔记三级）。
  Future<void> _createV4Tables(Database db) async {
    await db.execute('''
      CREATE TABLE messages(
        id TEXT PRIMARY KEY,
        package_name TEXT NOT NULL,
        app_name TEXT,
        channel_id TEXT,
        conversation_title TEXT,
        sender TEXT,
        title TEXT NOT NULL,
        body TEXT NOT NULL,
        posted_at INTEGER NOT NULL,
        capture_type TEXT NOT NULL,
        import_source TEXT,
        attachments TEXT NOT NULL DEFAULT '[]',
        content_hash TEXT NOT NULL UNIQUE,
        status TEXT NOT NULL DEFAULT 'pending',
        priority TEXT NOT NULL DEFAULT 'none',
        linked_task_id TEXT,
        edited_at INTEGER,
        created_at INTEGER NOT NULL
      )
    ''');
    await db.execute('CREATE INDEX idx_messages_status ON messages(status)');
    await db
        .execute('CREATE INDEX idx_messages_posted_at ON messages(posted_at)');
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
        remind_kind TEXT NOT NULL DEFAULT 'notification',
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL,
        parent_id TEXT
      )
    ''');
    await db.execute('CREATE INDEX idx_tasks_start ON tasks(start_at)');
    await db.execute('CREATE INDEX idx_tasks_status ON tasks(status)');
    await db.execute('''
      CREATE TABLE notebooks(
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        sort INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE chapters(
        id TEXT PRIMARY KEY,
        notebook_id TEXT NOT NULL REFERENCES notebooks(id),
        name TEXT NOT NULL,
        sort INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE notes(
        id TEXT PRIMARY KEY,
        chapter_id TEXT NOT NULL REFERENCES chapters(id),
        title TEXT NOT NULL,
        content TEXT NOT NULL DEFAULT '',
        content_format TEXT NOT NULL DEFAULT 'plain',
        attachments TEXT NOT NULL DEFAULT '[]',
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      )
    ''');
  }

  /// v3 → v4 迁移：只增不删，旧表（raw_messages / structured_items）原样保留。
  Future<void> _migrateV3ToV4(Database db) async {
    // 1. messageId → priority 映射：P0/P1→red、P2→yellow、P3→green；
    //    一条消息被多条条目引用时取更高优先级（red > yellow > green）。
    const rank = {'red': 3, 'yellow': 2, 'green': 1};
    String? itemPriorityToMessage(String p) => switch (p) {
          'P0' || 'P1' => 'red',
          'P2' => 'yellow',
          'P3' => 'green',
          _ => null,
        };
    String itemPriorityToTask(String p) => switch (p) {
          'P0' => 'important',
          'P1' || 'P2' => 'normal',
          _ => 'minor',
        };
    final items = await db.query('structured_items');
    final messagePriorities = <String, String>{};
    for (final row in items) {
      final mapped = itemPriorityToMessage(row['priority'] as String);
      if (mapped == null) continue;
      final ids = _stringList(jsonDecode(row['raw_message_ids'] as String));
      for (final id in ids) {
        final existing = messagePriorities[id];
        if (existing == null || rank[mapped]! > rank[existing]!) {
          messagePriorities[id] = mapped;
        }
      }
    }

    // 2. raw_messages 全量复制进 messages（status 原样、priority 用映射）。
    final rawMessages = await db.query('raw_messages');
    for (final row in rawMessages) {
      await db.insert(
        'messages',
        {
          'id': row['id'],
          'package_name': row['package_name'],
          'app_name': row['app_name'],
          'channel_id': row['channel_id'],
          'conversation_title': row['conversation_title'],
          'sender': row['sender'],
          'title': row['title'],
          'body': row['body'],
          'posted_at': row['posted_at'],
          'capture_type': row['capture_type'],
          'import_source': null,
          'attachments': row['attachments'],
          'content_hash': row['content_hash'],
          'status': row['status'],
          'priority':
              messagePriorities[row['id'] as String] ?? MessagePriority.none,
          'linked_task_id': null,
          'created_at': row['created_at'],
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
    }

    // 3/4. structured_items 按 category 分流：todo/schedule → tasks，
    //      note → 默认笔记本「导入」章节「AI 笔记」下的 notes，其他不动。
    const importNotebookId = 'nb-import';
    const aiNotesChapterId = 'ch-ai-notes';
    for (final row in items) {
      final category = row['category'] as String;
      if (category == 'todo' || category == 'schedule') {
        // v1 time 对象（structured-item.schema.json）→ v2 kind/startAt/endAt
        final time =
            (jsonDecode(row['time'] as String) as Map).cast<String, dynamic>();
        String kind;
        int? startAt;
        int? endAt;
        switch (time['kind']) {
          case 'point':
            kind = TaskKind.point;
            startAt = _intOrNull(time['startAt']);
          case 'deadline':
            kind = TaskKind.point;
            startAt = _intOrNull(time['deadline']);
          case 'range':
            kind = TaskKind.range;
            startAt = _intOrNull(time['startAt']);
            endAt = _intOrNull(time['endAt']);
          default:
            kind = TaskKind.point;
        }
        final rawIds =
            _stringList(jsonDecode(row['raw_message_ids'] as String));
        final createdAt = (row['created_at'] as num).toInt();
        await db.insert(
          'tasks',
          {
            'id': row['id'],
            'title': row['title'],
            'description': row['summary'],
            'kind': kind,
            'start_at': startAt,
            'end_at': endAt,
            'priority': itemPriorityToTask(row['priority'] as String),
            'is_annual': 0,
            'source_message_id': rawIds.isEmpty ? null : rawIds.first,
            'status': TaskStatus.active,
            'created_at': createdAt,
            'updated_at': createdAt,
          },
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
      } else if (category == 'note') {
        final now = DateTime.now().millisecondsSinceEpoch;
        await db.insert(
          'notebooks',
          {'id': importNotebookId, 'name': '导入', 'sort': 0, 'created_at': now},
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
        await db.insert(
          'chapters',
          {
            'id': aiNotesChapterId,
            'notebook_id': importNotebookId,
            'name': 'AI 笔记',
            'sort': 0,
            'created_at': now,
          },
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
        final createdAt = (row['created_at'] as num).toInt();
        await db.insert(
          'notes',
          {
            'id': row['id'],
            'chapter_id': aiNotesChapterId,
            'title': row['title'],
            'content': row['summary'],
            'content_format': 'plain',
            'created_at': createdAt,
            'updated_at': createdAt,
          },
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
      }
    }
  }

  // ---- v2: messages ----

  /// 入库前按 contentHash（+ 非聊天近重复窗口）查重；返回是否为新插入。
  ///
  /// D01：为避免单条/批量两套判定走偏，这里**委托**批量实现（等价于
  /// 逐条 check-then-insert 的老语义，只是多了非聊天 2 秒近重复这一条规则）。
  Future<bool> insertMessageIfNew(Message message) async {
    final inserted = await insertMessagesIfNew(<Message>[message]);
    return inserted == 1;
  }

  /// 批量「去重后插入」，**整批一个事务**（O03，2026-10-21）：通知队列一次拉取
  /// 往往有几十上百个文件，原来每个文件一次 `insertMessageIfNew`（一次查重 +
  /// 一次插入，各自隐式事务）= N 次 SQL 往返；现在变成 1 次事务（内含分块的
  /// IN 查重 + 一次 batch insert）。返回实际新增条数。
  ///
  /// 去重/顺序语义见 [insertMessagesIfNewInto]。
  Future<int> insertMessagesIfNew(List<Message> messages) async {
    if (messages.isEmpty) return 0;
    final db = await database;
    return db.transaction((txn) => insertMessagesIfNewInto(txn, messages));
  }

  /// 全部消息的 content_hash 集（批量导入一次性查重用，v2.6）。
  Future<Set<String>> getAllMessageContentHashes() async {
    final db = await database;
    final rows = await db.query('messages', columns: ['content_hash']);
    return {for (final r in rows) r['content_hash'] as String};
  }

  /// 批量插入消息（单事务；调用方负责 content_hash 预去重，v2.6 导入用）。
  Future<void> insertMessagesBatch(List<Message> messages) async {
    final db = await database;
    await db.transaction((txn) async {
      final batch = txn.batch();
      for (final m in messages) {
        batch.insert('messages', m.toRow());
      }
      await batch.commit(noResult: true);
    });
  }

  /// [oldestFirst] = true 时按 posted_at 升序（自动处理用：先清最早的积压）。
  ///
  /// [limit] 可传 null（F18）：null = 不加 LIMIT，用于消息页「全量非归档」加载；
  /// 不传时仍是既有的 [defaultMessageLimit]，其它调用方行为不变。
  Future<List<Message>> getMessages(
      {String? status,
      String? packageName,
      List<String>? priorities,
      int? limit = defaultMessageLimit,
      int offset = 0,
      bool oldestFirst = false,
      // F18（task-85）：消息主列表只要非归档。false 时在 **SQL 层**排除归档，
      // 避免把全量归档行解码到 Dart 再丢弃（真机 57k 行时这一步很贵）。
      bool includeArchived = true}) async {
    final db = await database;
    final wheres = <String>[];
    final args = <Object?>[];
    if (status != null) {
      wheres.add('status = ?');
      args.add(status);
    }
    if (!includeArchived) {
      wheres.add('status != ?');
      args.add(MessageStatus.archived);
    }
    if (packageName != null) {
      wheres.add('package_name = ?');
      args.add(packageName);
    }
    if (priorities != null && priorities.isNotEmpty) {
      wheres.add(
          'priority IN (${List.filled(priorities.length, '?').join(',')})');
      args.addAll(priorities);
    }
    final rows = await db.query(
      'messages',
      where: wheres.isEmpty ? null : wheres.join(' AND '),
      whereArgs: args.isEmpty ? null : args,
      orderBy: 'posted_at DESC',
      limit: limit,
      offset: offset,
    );
    return rows.map(Message.fromRow).toList();
  }

  Future<Message?> getMessageById(String id) async {
    final db = await database;
    final rows =
        await db.query('messages', where: 'id = ?', whereArgs: [id], limit: 1);
    return rows.isEmpty ? null : Message.fromRow(rows.first);
  }

  Future<List<Message>> getMessagesByIds(List<String> ids) async {
    if (ids.isEmpty) return [];
    final db = await database;
    final placeholders = List.filled(ids.length, '?').join(',');
    final rows =
        await db.query('messages', where: 'id IN ($placeholders)', whereArgs: ids);
    return rows.map(Message.fromRow).toList();
  }

  /// 消息列表按应用筛选：distinct 来源应用，按最近消息时间降序。
  Future<List<SourceApp>> getDistinctMessageSources() async {
    final db = await database;
    final rows = await db.rawQuery(
        'SELECT package_name, app_name FROM messages '
        'GROUP BY package_name ORDER BY MAX(posted_at) DESC');
    return rows
        .map((r) =>
            SourceApp(r['package_name'] as String, r['app_name'] as String?))
        .toList();
  }

  /// F2（ux-fixes-2026-11 §2.1）：应用名懒解析成功后回填消息行——
  /// 只覆盖「未解析」的行（null / 空串 / 采集期被固化成的包名），
  /// 不动已有正常名称。返回更新行数。
  Future<int> backfillMessageAppName(
      String packageName, String appName) async {
    final db = await database;
    var total = 0;
    for (final table in ['messages', 'raw_messages']) {
      total += await db.update(
        table,
        {'app_name': appName},
        where: "package_name = ? "
            "AND (app_name IS NULL OR app_name = '' OR app_name = ?)",
        whereArgs: [packageName, packageName],
      );
    }
    return total;
  }

  Future<void> updateMessageStatus(List<String> ids, String status) async {
    if (ids.isEmpty) return;
    final db = await database;
    final placeholders = List.filled(ids.length, '?').join(',');
    await db.update('messages', {'status': status},
        where: 'id IN ($placeholders)', whereArgs: ids);
  }

  Future<void> updateMessagePriority(List<String> ids, String priority,
      {String actor = OpActor.user, String? opId}) async {
    if (ids.isEmpty) return;
    final db = await database;
    final placeholders = List.filled(ids.length, '?').join(',');
    await db.update('messages', {'priority': priority},
        where: 'id IN ($placeholders)', whereArgs: ids);
    for (final id in ids) {
      await recordOp(
          actor: actor,
          target: messageFieldTarget(id, 'priority'),
          kind: OpKind.lwwSet,
          payload: {'value': priority},
          // 多 ID 时追加 id 后缀，保证各自 op_id 唯一（R03②）
          opId: opId == null
              ? null
              : (ids.length == 1 ? opId : '${opId}_$id'));
    }
  }

  /// 用户手动编辑消息正文（F07）：同时打上 edited_at，便于区分采集原文。
  /// v12 起正文不再含锚点 marker，content_hash 对原文直接计算。
  Future<void> updateMessageBody(String id, String body,
      {String actor = OpActor.user}) async {
    final db = await database;
    final values = <String, Object?>{
      'body': body,
      'edited_at': DateTime.now().millisecondsSinceEpoch,
    };
    final rows = await db.query('messages',
        columns: ['package_name', 'title', 'posted_at'],
        where: 'id = ?',
        whereArgs: [id],
        limit: 1);
    if (rows.isNotEmpty) {
      final r = rows.first;
      values['content_hash'] = computeContentHash(r['package_name'] as String,
          r['title'] as String, body, (r['posted_at'] as num).toInt());
    }
    await db.update('messages', values, where: 'id = ?', whereArgs: [id]);
    await recordOp(
        actor: actor,
        target: messageFieldTarget(id, 'body'),
        kind: OpKind.lwwSet,
        payload: {'value': body});
  }

  /// 用户增删消息附件（F07）：整份 attachments JSON 覆盖写，同样打 edited_at。
  Future<void> updateMessageAttachments(
      String id, List<Map<String, dynamic>> attachments) async {
    final db = await database;
    await db.update(
      'messages',
      {
        'attachments': jsonEncode(attachments),
        'edited_at': DateTime.now().millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// 某条消息关联的任务（F08）：走 task_anchors（v8 起），未定时的排在后面。
  Future<List<Task>> tasksForMessage(String messageId) async {
    final db = await database;
    final rows = await db.rawQuery(
      'SELECT t.* FROM tasks t '
      'INNER JOIN task_anchors a ON a.task_id = t.id '
      "WHERE a.target_type = 'message' AND a.target_id = ? "
      'ORDER BY t.start_at IS NULL, t.start_at ASC',
      [messageId],
    );
    return rows.map(Task.fromRow).toList();
  }

  // ---- v8：任务锚点（task_anchors，design-v3 §1.1） ----
  // 锚点 marker 的正文写入统一走 AnchorService；这里只做表行 CRUD 与查询。

  static TaskAnchor _anchorFromRow(Map<String, Object?> r) => TaskAnchor(
        id: r['id'] as String,
        taskId: r['task_id'] as String,
        targetType: r['target_type'] as String,
        targetId: r['target_id'] as String,
        label: r['label'] as String?,
        createdBy: r['created_by'] as String,
        createdAt: (r['created_at'] as num).toInt(),
      );

  static Map<String, Object?> _anchorToRow(TaskAnchor a) => {
        'id': a.id,
        'task_id': a.taskId,
        'target_type': a.targetType,
        'target_id': a.targetId,
        'label': a.label,
        'created_by': a.createdBy,
        'created_at': a.createdAt,
      };

  Future<void> insertAnchor(TaskAnchor anchor,
      {String actor = OpActor.user, String? opId}) async {
    final db = await database;
    await db.insert('task_anchors', _anchorToRow(anchor),
        conflictAlgorithm: ConflictAlgorithm.replace);
    await recordOp(
        actor: actor,
        target: anchorSetTarget(anchor.taskId),
        kind: OpKind.orAdd,
        payload: {
          'tag': anchor.id,
          'targetType': anchor.targetType,
          'targetId': anchor.targetId,
        },
        // R03②：提案路径传确定性 op_id（提案ID_tasks:<id>:anchors:<tag>）
        opId: opId == null
            ? null
            : '${opId}_tasks:${anchor.taskId}:anchors:${anchor.id}');
  }

  Future<TaskAnchor?> getAnchorById(String id) async {
    final db = await database;
    final rows = await db.query('task_anchors',
        where: 'id = ?', whereArgs: [id], limit: 1);
    return rows.isEmpty ? null : _anchorFromRow(rows.first);
  }

  /// 某任务的全部锚点（任务详情「来源」列表用）。
  Future<List<TaskAnchor>> anchorsForTask(String taskId) async {
    final db = await database;
    final rows = await db.query('task_anchors',
        where: 'task_id = ?', whereArgs: [taskId], orderBy: 'created_at ASC');
    return rows.map(_anchorFromRow).toList();
  }

  /// 某目标（消息/笔记/文件）的全部锚点（目标详情展示用）。
  Future<List<TaskAnchor>> anchorsForTarget(
      String targetType, String targetId) async {
    final db = await database;
    final rows = await db.query('task_anchors',
        where: 'target_type = ? AND target_id = ?',
        whereArgs: [targetType, targetId],
        orderBy: 'created_at ASC');
    return rows.map(_anchorFromRow).toList();
  }

  /// 按 id 批量取锚点（渲染预取缓存用，避免逐 marker 查库）。
  Future<List<TaskAnchor>> anchorsByIds(List<String> ids) async {
    if (ids.isEmpty) return const [];
    final db = await database;
    final result = <TaskAnchor>[];
    for (var i = 0; i < ids.length; i += kMessageHashLookupChunk) {
      final end = i + kMessageHashLookupChunk <= ids.length
          ? i + kMessageHashLookupChunk
          : ids.length;
      final part = ids.sublist(i, end);
      final rows = await db.query('task_anchors',
          where: 'id IN (${List.filled(part.length, '?').join(',')})',
          whereArgs: part);
      result.addAll(rows.map(_anchorFromRow));
    }
    return result;
  }

  /// 全量锚点（存档导出用）。
  Future<List<TaskAnchor>> allAnchors() async {
    final db = await database;
    final rows =
        await db.query('task_anchors', orderBy: 'created_at ASC, id ASC');
    return rows.map(_anchorFromRow).toList();
  }

  Future<void> deleteAnchor(String id,
      {String actor = OpActor.user, String? opId}) async {
    final db = await database;
    final rows = await db.query('task_anchors',
        where: 'id = ?', whereArgs: [id], limit: 1);
    await db.delete('task_anchors', where: 'id = ?', whereArgs: [id]);
    if (rows.isNotEmpty) {
      // OR-Set 移除：只移除观察到的 tag（本行 id），并发再添加的新 tag 保留。
      await recordOp(
          actor: actor,
          target: anchorSetTarget(rows.first['task_id'] as String),
          kind: OpKind.orRemove,
          payload: {'tags': [id]},
          opId: opId == null ? null : '${opId}_anchors-remove:$id');
    }
  }

  /// 全量映射 messageId → taskIds（消息列表一次取回，避免 N+1 查询）。
  Future<Map<String, List<String>>> messageAnchorTaskIds() async {
    final db = await database;
    final rows = await db.query('task_anchors',
        columns: ['target_id', 'task_id'],
        where: "target_type = 'message'",
        orderBy: 'created_at ASC');
    final map = <String, List<String>>{};
    for (final r in rows) {
      map
          .putIfAbsent(r['target_id'] as String, () => [])
          .add(r['task_id'] as String);
    }
    return map;
  }

  /// 全量映射 taskId → messageIds（任务详情展示「来源消息」用）。
  Future<Map<String, List<String>>> taskAnchorMessageIds() async {
    final db = await database;
    final rows = await db.query('task_anchors',
        columns: ['task_id', 'target_id'],
        where: "target_type = 'message'",
        orderBy: 'created_at ASC');
    final map = <String, List<String>>{};
    for (final r in rows) {
      map
          .putIfAbsent(r['task_id'] as String, () => [])
          .add(r['target_id'] as String);
    }
    return map;
  }

  /// 某个任务的来源消息（可能多条）。
  Future<List<Message>> messagesForTask(String taskId) async {
    final ids = await taskAnchorMessageIds();
    final list = ids[taskId] ?? const <String>[];
    if (list.isEmpty) return const [];
    return getMessagesByIds(list);
  }

  Future<void> deleteMessages(List<String> ids) async {
    if (ids.isEmpty) return;
    final db = await database;
    final placeholders = List.filled(ids.length, '?').join(',');
    await db.transaction((txn) async {
      // 锚点行级联删除（应用层；sqflite 默认不开外键）。
      await txn.delete('task_anchors',
          where: "target_type = 'message' AND target_id IN ($placeholders)",
          whereArgs: ids);
      await txn.delete('messages', where: 'id IN ($placeholders)', whereArgs: ids);
    });
  }

  /// 撤销删除用：整体回插（replace 覆盖同 id 残留）。
  Future<void> restoreMessages(List<Message> messages) async {
    if (messages.isEmpty) return;
    final db = await database;
    final batch = db.batch();
    for (final m in messages) {
      batch.insert('messages', m.toRow(),
          conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
  }

  // ---- B46：已归档「全选」ID 快照 / 分块删除 / 一次撤销备份（DB v15） ----

  /// 全部已归档消息的 **ID 列表**（只 SELECT id，不加载全量 Message）。
  ///
  /// B46 的关键点：已归档页首屏仍只查 [defaultMessageLimit] 条，但「全选」用本方法
  /// 拿到的 ID 快照作为选择范围，因此全选 = 全部已归档（不再受首屏 500 限制）。
  Future<List<String>> getArchivedMessageIds() async {
    final db = await database;
    final rows = await db.query(
      'messages',
      columns: ['id'],
      where: 'status = ?',
      whereArgs: [MessageStatus.archived],
      orderBy: 'posted_at DESC',
    );
    return <String>[for (final r in rows) r['id'] as String];
  }

  /// 按 [undoChunkSize] 分块改状态（B46「取出」用：IN 列表不超过 500）。
  Future<void> updateMessageStatusChunked(
      List<String> ids, String status) async {
    for (final chunk in _chunked(ids)) {
      await updateMessageStatus(chunk, status);
    }
  }

  /// 按 [undoChunkSize] 分块改优先级（F18：大全选标记/移出垃圾时避免 IN 超参）。
  ///
  /// 只是既有 [updateMessagePriority] 的 500 分块包装，不新增任何写语义
  /// （含每条的 op_log 记录）。归档批量仍用 [updateMessageStatusChunked]。
  Future<void> updateMessagePriorityChunked(List<String> ids, String priority,
      {String actor = OpActor.user}) async {
    for (final chunk in _chunked(ids)) {
      await updateMessagePriority(chunk, priority, actor: actor);
    }
  }

  /// 按 ID 批量删除消息，并在**同一个事务**里写好一次性撤销备份。
  ///
  /// F18（2026-11-26）：SQL 只按传入 ID 操作、不筛归档状态，因此归档页与主消息页的
  /// 永久删除共用本方法（方法名保留 deleteArchivedWithBackup，避免牵动 archived_page）。
  ///
  /// 事务内每块 ≤ [undoChunkSize]：读 messages / task_anchors 的原行 → jsonEncode 入
  /// undo_deleted_* → 删除消息与其锚点（复用既有应用层级联口径）。
  /// **任何一块失败则整个事务回滚**：消息不删、备份不留。
  /// 返回撤销批次 id（入参为空时返回 null，且不产生任何备份行）。
  Future<String?> deleteArchivedWithBackup(List<String> ids) async {
    if (ids.isEmpty) return null;
    final db = await database;
    // 新备份前先清过期记录，避免备份表堆积死行。
    await _cleanupExpiredUndoBackups(db);
    final batchId = const Uuid().v4();
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.transaction((txn) async {
      for (final chunk in _chunked(ids)) {
        final placeholders = List.filled(chunk.length, '?').join(',');
        final msgRows = await txn.query('messages',
            where: 'id IN ($placeholders)', whereArgs: chunk);
        final anchorRows = await txn.query('task_anchors',
            where: "target_type = 'message' AND target_id IN ($placeholders)",
            whereArgs: chunk);
        for (final row in msgRows) {
          await txn.insert(
            'undo_deleted_messages',
            {
              'batch_id': batchId,
              'message_id': row['id'],
              'row_json': jsonEncode(row),
              'created_at': now,
            },
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
        for (final row in anchorRows) {
          await txn.insert(
            'undo_deleted_anchors',
            {
              'batch_id': batchId,
              'anchor_id': row['id'],
              'row_json': jsonEncode(row),
              'created_at': now,
            },
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
        // 与 deleteMessages 相同的级联口径（sqflite 默认不开外键）。
        await txn.delete('task_anchors',
            where: "target_type = 'message' AND target_id IN ($placeholders)",
            whereArgs: chunk);
        await txn.delete('messages',
            where: 'id IN ($placeholders)', whereArgs: chunk);
      }
    });
    return batchId;
  }

  /// B46：一次撤销 —— 在**同一个事务**里按块恢复该批 messages，再恢复 task_anchors，
  /// 最后清掉该批备份行。恢复完全按 row_json 原样回插，不经过模型字段映射。
  Future<void> restoreDeletedMessageBatch(String batchId) async {
    final db = await database;
    await db.transaction((txn) async {
      final msgRows = await txn.query('undo_deleted_messages',
          where: 'batch_id = ?', whereArgs: [batchId], orderBy: 'message_id ASC');
      for (final chunk in _chunked(msgRows)) {
        final batch = txn.batch();
        for (final r in chunk) {
          final row = (jsonDecode(r['row_json'] as String) as Map)
              .cast<String, Object?>();
          batch.insert('messages', row,
              conflictAlgorithm: ConflictAlgorithm.replace);
        }
        await batch.commit(noResult: true);
      }
      final anchorRows = await txn.query('undo_deleted_anchors',
          where: 'batch_id = ?', whereArgs: [batchId], orderBy: 'anchor_id ASC');
      for (final chunk in _chunked(anchorRows)) {
        final batch = txn.batch();
        for (final r in chunk) {
          final row = (jsonDecode(r['row_json'] as String) as Map)
              .cast<String, Object?>();
          batch.insert('task_anchors', row,
              conflictAlgorithm: ConflictAlgorithm.replace);
        }
        await batch.commit(noResult: true);
      }
      await _deleteUndoBatchRows(txn, batchId);
    });
  }

  /// B46：丢弃某一批备份（撤销窗口到期 / UndoService.clear / undo 失败时调用）。
  Future<void> deleteUndoBackupBatch(String batchId) async {
    final db = await database;
    await db.transaction((txn) => _deleteUndoBatchRows(txn, batchId));
  }

  /// B46：清理过期撤销备份（默认 10 秒 TTL）。
  ///
  /// 调用点：开库后（见 [database] getter）、新建备份前、UndoService 到期回调。
  /// 未 attach/开库时是 no-op（测试可直接用 [debugAttachDatabase] 走同一条实现）。
  Future<void> cleanupExpiredUndoBackups({Duration? ttl}) async {
    final db = _db;
    if (db == null) return;
    await _cleanupExpiredUndoBackups(db, ttl: ttl ?? undoBackupTtl);
  }

  Future<void> _cleanupExpiredUndoBackups(Database db,
      {Duration ttl = undoBackupTtl}) async {
    final cutoff =
        DateTime.now().subtract(ttl).millisecondsSinceEpoch;
    for (final table in <String>[
      'undo_deleted_messages',
      'undo_deleted_anchors',
    ]) {
      await db.delete(table, where: 'created_at < ?', whereArgs: [cutoff]);
    }
  }

  Future<void> _deleteUndoBatchRows(DatabaseExecutor txn, String batchId) async {
    for (final table in <String>[
      'undo_deleted_messages',
      'undo_deleted_anchors',
    ]) {
      await txn.delete(table, where: 'batch_id = ?', whereArgs: [batchId]);
    }
  }

  /// 按 [undoChunkSize] 切块（IN 列表与事务内单块读取上限）。
  static Iterable<List<T>> _chunked<T>(List<T> items, {int? size}) sync* {
    final step = size ?? undoChunkSize;
    for (var i = 0; i < items.length; i += step) {
      final end = i + step > items.length ? items.length : i + step;
      yield items.sublist(i, end);
    }
  }
  // ---- v2: tasks ----

  Future<void> insertTask(Task task) async {
    final db = await database;
    await db.insert('tasks', task.toRow(),
        conflictAlgorithm: ConflictAlgorithm.replace);
    _rescheduleReminders();
  }

  /// 全字段更新并自动刷新 updated_at。
  /// v12：逐字段 diff 落 lww_set op（crdt.md §4.1 字段级寄存器）。
  Future<void> updateTask(Task task,
      {String actor = OpActor.user, String? opId}) async {
    final db = await database;
    final old = await getTaskById(task.id);
    await db.update(
      'tasks',
      task
          .copyWith(updatedAt: DateTime.now().millisecondsSinceEpoch)
          .toRow(),
      where: 'id = ?',
      whereArgs: [task.id],
    );
    if (old != null) {
      final changed = <String, Object?>{};
      if (old.title != task.title) changed['title'] = task.title;
      if (old.description != task.description) {
        changed['description'] = task.description;
      }
      if (old.kind != task.kind) changed['kind'] = task.kind;
      if (old.startAt != task.startAt) changed['startAt'] = task.startAt;
      if (old.endAt != task.endAt) changed['endAt'] = task.endAt;
      if (old.priority != task.priority) changed['priority'] = task.priority;
      if (old.status != task.status) changed['status'] = task.status;
      if (old.remindKind != task.remindKind) {
        changed['remindKind'] = task.remindKind;
      }
      if (old.parentId != task.parentId) changed['parentId'] = task.parentId;
      for (final e in changed.entries) {
        await recordOp(
            actor: actor,
            target: taskFieldTarget(task.id, e.key),
            kind: OpKind.lwwSet,
            payload: {'value': e.value},
            // R03②：同一提案的多个字段写 → op_id 前缀相同、字段后缀不同；
            // 不传 opId 时保持 UUID（人工编辑路径）。
            opId: opId == null ? null : '${opId}_tasks:${task.id}:${e.key}');
      }
    }
    _rescheduleReminders();
  }

  Future<Task?> getTaskById(String id) async {
    final db = await database;
    final rows =
        await db.query('tasks', where: 'id = ?', whereArgs: [id], limit: 1);
    return rows.isEmpty ? null : Task.fromRow(rows.first);
  }

  /// 按 id 批量取任务（锚点 chip 联查标题/状态用）。
  Future<List<Task>> tasksByIds(List<String> ids) async {
    if (ids.isEmpty) return [];
    final db = await database;
    final placeholders = List.filled(ids.length, '?').join(',');
    final rows =
        await db.query('tasks', where: 'id IN ($placeholders)', whereArgs: ids);
    return rows.map(Task.fromRow).toList();
  }

  Future<List<Task>> getTasks(
      {String? status,
      int limit = defaultTaskLimit,
      int offset = 0,
      bool timedOnly = false,
      bool newestUpdatedFirst = false}) async {
    final db = await database;
    final filters = [
      if (status != null) 'status = ?',
      if (timedOnly) 'start_at IS NOT NULL',
    ];
    final rows = await db.query(
      'tasks',
      where: filters.isEmpty ? null : filters.join(' AND '),
      whereArgs: status != null ? [status] : null,
      orderBy: newestUpdatedFirst
          ? 'updated_at DESC, id ASC'
          : 'start_at IS NULL, start_at ASC',
      limit: limit,
      offset: offset,
    );
    return rows.map(Task.fromRow).toList();
  }

  /// 提醒调度不受列表分页限制，只读取未来开始的活动任务。
  Future<List<Task>> getReminderTasks({required int nowMs}) async {
    final db = await database;
    final rows = await db.query(
      'tasks',
      where: 'status = ? AND start_at > ?',
      whereArgs: [TaskStatus.active, nowMs],
      orderBy: 'start_at ASC, id ASC',
    );
    return rows.map(Task.fromRow).toList();
  }

  /// 全部「进行中」任务（任务复用查询；写操作量小，不做分页）。
  /// 已完成/已放弃的任务不参与复用：同一件事再次出现时应当新建。
  Future<List<Task>> getActiveTasks() async {
    final db = await database;
    final rows = await db.query(
      'tasks',
      where: 'status = ?',
      whereArgs: [TaskStatus.active],
      orderBy: 'created_at ASC',
    );
    return rows.map(Task.fromRow).toList();
  }

  /// 与 [getMessages] 同条件的总条数（用于提示「仅显示前 N 条」）。
  Future<int> countMessages(
      {String? status, String? packageName, List<String>? priorities}) async {
    final db = await database;
    final wheres = <String>[];
    final args = <Object?>[];
    if (status != null) {
      wheres.add('status = ?');
      args.add(status);
    }
    if (packageName != null) {
      wheres.add('package_name = ?');
      args.add(packageName);
    }
    if (priorities != null && priorities.isNotEmpty) {
      wheres.add(
          'priority IN (${List.filled(priorities.length, '?').join(',')})');
      args.addAll(priorities);
    }
    final rows = await db.rawQuery(
      'SELECT COUNT(*) AS n FROM messages'
      '${wheres.isEmpty ? '' : ' WHERE ${wheres.join(' AND ')}'}',
      args.isEmpty ? null : args,
    );
    return (rows.first['n'] as num?)?.toInt() ?? 0;
  }

  /// 与 [getTasks] 同条件的总条数。
  Future<int> countTasks({String? status}) async {
    final db = await database;
    final rows = await db.rawQuery(
      'SELECT COUNT(*) AS n FROM tasks${status != null ? ' WHERE status = ?' : ''}',
      status != null ? [status] : null,
    );
    return (rows.first['n'] as num?)?.toInt() ?? 0;
  }

  /// 与半开区间 [startMs, endMs) 有交集的任务（start_at 非空）。
  /// （v2.4：is_annual 逐年平移下线，一律按普通区间判断。）
  Future<List<Task>> getTasksOverlapping(int startMs, int endMs,
      {String status = 'active'}) async {
    final db = await database;
    final rows = await db.query(
      'tasks',
      where: 'status = ? AND start_at IS NOT NULL AND '
          'start_at < ? AND ((end_at IS NULL AND start_at >= ?) OR end_at > ?)',
      whereArgs: [status, endMs, startMs, startMs],
      orderBy: 'start_at ASC',
    );
    return rows.map(Task.fromRow).toList();
  }

  /// 无时间任务（"我的待办"）：优先级 important > normal > minor，再按创建时间。
  Future<List<Task>> getUntimedTasks() async {
    final db = await database;
    final rows = await db.query(
      'tasks',
      where: "start_at IS NULL AND status = 'active'",
      orderBy: "CASE priority WHEN 'important' THEN 0 WHEN 'normal' THEN 1 "
          'ELSE 2 END, created_at ASC',
    );
    return rows.map(Task.fromRow).toList();
  }

  // ---- v18：任务依赖（task_dependencies，多对多 DAG，取代父子任务） ----
  //
  // 语义：task_id 依赖 depends_on_task_id —— 依赖项先完成，本任务才就绪。
  // 旧 parent_id 列保留不删（兼容旧存档回放），v18 起代码不再读写。

  /// 全部依赖边（task_id 依赖 depends_on_task_id），依赖关系图/进度统计用。
  Future<List<(String, String)>> getTaskDependencyEdges() async {
    final db = await database;
    final rows = await db.query('task_dependencies',
        columns: ['task_id', 'depends_on_task_id']);
    return [
      for (final r in rows)
        (r['task_id'] as String, r['depends_on_task_id'] as String),
    ];
  }

  /// 依赖关系图的节点：参与依赖边的非归档任务，不受列表分页限制。
  Future<List<Task>> getTaskDependencyGraphTasks() async {
    final db = await database;
    final rows = await db.rawQuery('''
      SELECT t.* FROM tasks t
      WHERE t.id IN (
        SELECT task_id FROM task_dependencies
        UNION
        SELECT depends_on_task_id FROM task_dependencies
      ) AND t.status != ?
      ORDER BY t.start_at IS NULL, t.start_at ASC
    ''', [TaskStatus.archived]);
    return rows.map(Task.fromRow).toList();
  }

  /// 本任务依赖的任务（需先完成），按开始时间升序。
  Future<List<Task>> getTaskDependencies(String taskId) async {
    final db = await database;
    final rows = await db.rawQuery(
        'SELECT t.* FROM tasks t JOIN task_dependencies d '
        'ON t.id = d.depends_on_task_id WHERE d.task_id = ? '
        'ORDER BY t.start_at IS NULL, t.start_at ASC',
        [taskId]);
    return rows.map(Task.fromRow).toList();
  }

  /// 依赖本任务的任务（本任务完成后它们才就绪），按开始时间升序。
  Future<List<Task>> getTaskDependents(String taskId) async {
    final db = await database;
    final rows = await db.rawQuery(
        'SELECT t.* FROM tasks t JOIN task_dependencies d '
        'ON t.id = d.task_id WHERE d.depends_on_task_id = ? '
        'ORDER BY t.start_at IS NULL, t.start_at ASC',
        [taskId]);
    return rows.map(Task.fromRow).toList();
  }

  /// 全部任务的依赖进度：taskId -> (已完成依赖数, 依赖总数)（行尾徽标用，
  /// 取代 v2.3 的子任务进度）。
  Future<Map<String, (int, int)>> getDependencyProgress() async {
    final db = await database;
    final rows = await db.rawQuery(
        'SELECT d.task_id AS task_id, t.status AS status '
        'FROM task_dependencies d JOIN tasks t ON t.id = d.depends_on_task_id');
    final result = <String, (int, int)>{};
    for (final r in rows) {
      final id = r['task_id'] as String;
      final cur = result[id] ?? (0, 0);
      result[id] = (
        cur.$1 + (r['status'] == TaskStatus.done ? 1 : 0),
        cur.$2 + 1,
      );
    }
    return result;
  }

  /// 沿「依赖方向」从 [from] 出发可达 [target] 则存在路径（环检测用）。
  Future<bool> _dependencyPathExists(String from, String target) async {
    final db = await database;
    final visited = <String>{from};
    var frontier = [from];
    while (frontier.isNotEmpty) {
      final placeholders = List.filled(frontier.length, '?').join(',');
      final rows = await db.query('task_dependencies',
          columns: ['depends_on_task_id'],
          where: 'task_id IN ($placeholders)',
          whereArgs: frontier);
      final next = <String>[];
      for (final r in rows) {
        final id = r['depends_on_task_id'] as String;
        if (id == target) return true;
        if (visited.add(id)) next.add(id);
      }
      frontier = next;
    }
    return false;
  }

  /// 加依赖边（[taskId] 依赖 [dependsOnId]）。
  /// 自环、重复边、会形成依赖环时返回 false（不写库）。
  Future<bool> addTaskDependency(String taskId, String dependsOnId,
      {String actor = OpActor.user}) async {
    if (taskId == dependsOnId) return false;
    final db = await database;
    final dup = await db.query('task_dependencies',
        where: 'task_id = ? AND depends_on_task_id = ?',
        whereArgs: [taskId, dependsOnId],
        limit: 1);
    if (dup.isNotEmpty) return false;
    // 新边 taskId → dependsOnId 成环 ⟺ dependsOnId 已可达 taskId
    if (await _dependencyPathExists(dependsOnId, taskId)) return false;
    await db.insert('task_dependencies', {
      'task_id': taskId,
      'depends_on_task_id': dependsOnId,
      'created_at': DateTime.now().millisecondsSinceEpoch,
    });
    await recordOp(
        actor: actor,
        target: taskDependencyTarget(taskId, dependsOnId),
        kind: OpKind.orAdd,
        payload: {'taskId': taskId, 'dependsOnTaskId': dependsOnId});
    return true;
  }

  /// 删依赖边（不存在也静默成功）。
  Future<void> removeTaskDependency(String taskId, String dependsOnId,
      {String actor = OpActor.user}) async {
    final db = await database;
    await db.delete('task_dependencies',
        where: 'task_id = ? AND depends_on_task_id = ?',
        whereArgs: [taskId, dependsOnId]);
    await recordOp(
        actor: actor,
        target: taskDependencyTarget(taskId, dependsOnId),
        kind: OpKind.orRemove,
        payload: {'taskId': taskId, 'dependsOnTaskId': dependsOnId});
  }

  Future<void> setTaskStatus(List<String> ids, String status,
      {String actor = OpActor.user}) async {
    if (ids.isEmpty) return;
    final db = await database;
    final placeholders = List.filled(ids.length, '?').join(',');
    await db.update('tasks', {'status': status},
        where: 'id IN ($placeholders)', whereArgs: ids);
    for (final id in ids) {
      await recordOp(
          actor: actor,
          target: taskFieldTarget(id, 'status'),
          kind: OpKind.lwwSet,
          payload: {'value': status});
    }
    _rescheduleReminders();
  }

  /// 删除任务：锚点行级联删除（对象级锚点不入正文，无需残迹化，
  /// anchors-v2.md §2），依赖边（v18：两个方向）一并清除，再删任务行，
  /// 同一事务；每任务落 tombstone op（crdt.md §4.2）。
  ///
  /// 需要可撤销的调用方：删除前先 [snapshotTaskDeletion]，撤销时
  /// [restoreTaskDeletionSnapshot] + 回插任务行。
  Future<void> deleteTasks(List<String> ids,
      {String actor = OpActor.user, String? opId}) async {
    if (ids.isEmpty) return;
    final db = await database;
    final placeholders = List.filled(ids.length, '?').join(',');
    await db.transaction((txn) async {
      await txn.delete('task_anchors',
          where: 'task_id IN ($placeholders)', whereArgs: ids);
      await txn.delete('task_dependencies',
          where: 'task_id IN ($placeholders) OR depends_on_task_id IN ($placeholders)',
          whereArgs: [...ids, ...ids]);
      await txn.delete('tasks', where: 'id IN ($placeholders)', whereArgs: ids);
    });
    for (final id in ids) {
      await recordOp(
          actor: actor,
          target: taskPrefix(id),
          kind: OpKind.tombstone,
          // R03②：多 ID 时后缀区分，保证同提案内 op_id 唯一
          opId: opId == null ? null : (ids.length == 1 ? opId : '${opId}_$id'));
    }
    _rescheduleReminders();
  }

  /// 删除任务前的锚点 + 依赖边快照（撤销用）：[taskIds] 全部任务的锚点行，
  /// 以及任一方向涉及这些任务的依赖边（v18）。
  /// v12 起锚点不入正文（anchors-v2.md §2），正文不受任务删除影响，
  /// bodies 恒为空；旧版撤销 payload 中的 bodies 仍由 restore 兼容处理
  /// （回写前剥离 marker）。
  Future<TaskDeletionSnapshot> snapshotTaskDeletion(
      List<String> taskIds) async {
    final db = await database;
    final anchors = <TaskAnchor>[];
    final seenTasks = <String>{};
    for (final id in taskIds) {
      if (!seenTasks.add(id)) continue;
      final rows = await db.query('task_anchors',
          where: 'task_id = ?', whereArgs: [id], orderBy: 'created_at ASC');
      anchors.addAll(rows.map(_anchorFromRow));
    }
    final dependencies = <Map<String, Object?>>[];
    if (taskIds.isNotEmpty) {
      final placeholders = List.filled(taskIds.length, '?').join(',');
      final rows = await db.query('task_dependencies',
          where:
              'task_id IN ($placeholders) OR depends_on_task_id IN ($placeholders)',
          whereArgs: [...taskIds, ...taskIds]);
      dependencies.addAll(rows);
    }
    return TaskDeletionSnapshot(
        anchors: anchors, bodies: const [], dependencies: dependencies);
  }

  /// 撤销删除：锚点行原样回插（任务行本身由调用方回插）。
  /// 旧版快照中的 bodies（含行内 marker 的正文）回写前剥离 marker。
  Future<void> restoreTaskDeletionSnapshot(TaskDeletionSnapshot snap) async {
    if (snap.anchors.isEmpty &&
        snap.bodies.isEmpty &&
        snap.dependencies.isEmpty) {
      return;
    }
    final db = await database;
    await db.transaction((txn) async {
      for (final b in snap.bodies) {
        final content = stripMarkersWithSpacing(b.content);
        if (b.targetType == AnchorTargetType.message) {
          final rows = await txn.query('messages',
              columns: ['package_name', 'title', 'posted_at'],
              where: 'id = ?',
              whereArgs: [b.targetId],
              limit: 1);
          if (rows.isEmpty) continue;
          final r = rows.first;
          await txn.update(
            'messages',
            {
              'body': content,
              'edited_at': b.editedAt,
              'content_hash': computeContentHash(
                  r['package_name'] as String,
                  r['title'] as String,
                  content,
                  (r['posted_at'] as num).toInt()),
            },
            where: 'id = ?',
            whereArgs: [b.targetId],
          );
        } else if (b.targetType == AnchorTargetType.note ||
            b.targetType == AnchorTargetType.chapter) {
          await txn.update(
            'notes',
            {'content': content, 'updated_at': b.editedAt},
            where: 'id = ?',
            whereArgs: [b.targetId],
          );
        }
      }
      for (final a in snap.anchors) {
        await txn.insert('task_anchors', _anchorToRow(a),
            conflictAlgorithm: ConflictAlgorithm.replace);
      }
      // v18：依赖边整体回插（任务行已由调用方先回插；两端可能涉及未删任务，
      // INSERT OR IGNORE 防与现存边主键冲突）。
      for (final d in snap.dependencies) {
        await txn.insert('task_dependencies', d,
            conflictAlgorithm: ConflictAlgorithm.ignore);
      }
    });
  }

  Timer? _rescheduleTimer;
  bool _rescheduling = false;
  bool _rescheduleAgain = false;

  /// 任务写操作后重排本地提醒。
  ///
  /// **合并 + 单飞**（2026-10-20 性能修复）：原实现每次写任务都 fire-and-forget 一次
  /// `rescheduleAll()`——它要取消上一轮 N 个提醒再逐个 zonedSchedule（2N 次平台通道
  /// 调用）且无互斥。AI 批量确认时等于上百次并发全量重排，直接把界面拖卡。
  void _rescheduleReminders() {
    _rescheduleTimer?.cancel();
    _rescheduleTimer = Timer(const Duration(milliseconds: 400), _runReschedule);
  }

  Future<void> _runReschedule() async {
    if (_rescheduling) {
      _rescheduleAgain = true; // 跑到一半又来了写操作：等这轮结束再补一次
      return;
    }
    _rescheduling = true;
    try {
      await ReminderService.instance.rescheduleAll();
    } catch (e, st) {
      AppLog.instance.warn('db.reschedule', e, st);
    } finally {
      _rescheduling = false;
      if (_rescheduleAgain) {
        _rescheduleAgain = false;
        _rescheduleReminders();
      }
    }
  }

  // ---- v2: 笔记三级 ----

  Future<List<Notebook>> getNotebooks() async {
    final db = await database;
    final rows = await db.query('notebooks', orderBy: 'sort ASC');
    return rows.map(Notebook.fromRow).toList();
  }

  Future<void> insertNotebook(Notebook notebook) async {
    final db = await database;
    // R03②：提案路径会用确定性 id（提案ID_notebook）重复写入 → 必须幂等
    await db.insert('notebooks', notebook.toRow(),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> renameNotebook(String id, String name) async {
    final db = await database;
    await db.update('notebooks', {'name': name},
        where: 'id = ?', whereArgs: [id]);
  }

  /// 级联删除：笔记本 + 其下全部章节 + 章节下全部笔记（含笔记锚点行），一个事务。
  Future<void> deleteNotebook(String id) async {
    final db = await database;
    await db.transaction((txn) async {
      // v12 起锚点为章节级：删笔记本级联其章节锚点行。
      await txn.delete('task_anchors',
          where:
              "target_type = 'chapter' AND target_id IN (SELECT id FROM chapters WHERE notebook_id = ?)",
          whereArgs: [id]);
      await txn.delete('notes',
          where:
              'chapter_id IN (SELECT id FROM chapters WHERE notebook_id = ?)',
          whereArgs: [id]);
      await txn.delete('chapters', where: 'notebook_id = ?', whereArgs: [id]);
      await txn.delete('notebooks', where: 'id = ?', whereArgs: [id]);
    });
  }

  Future<List<Chapter>> getChapters(String notebookId) async {
    final db = await database;
    final rows = await db.query('chapters',
        where: 'notebook_id = ?', whereArgs: [notebookId], orderBy: 'sort ASC');
    return rows.map(Chapter.fromRow).toList();
  }

  Future<void> insertChapter(Chapter chapter) async {
    final db = await database;
    await db.insert('chapters', chapter.toRow(),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> renameChapter(String id, String name) async {
    final db = await database;
    await db
        .update('chapters', {'name': name}, where: 'id = ?', whereArgs: [id]);
  }

  /// 级联删除：章节 + 其下全部笔记 + 该章节的对象级锚点行。
  Future<void> deleteChapter(String id) async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.delete('task_anchors',
          where: "target_type = 'chapter' AND target_id = ?",
          whereArgs: [id]);
      await txn.delete('notes', where: 'chapter_id = ?', whereArgs: [id]);
      await txn.delete('chapters', where: 'id = ?', whereArgs: [id]);
    });
  }

  Future<Chapter?> getChapterById(String id) async {
    final db = await database;
    final rows =
        await db.query('chapters', where: 'id = ?', whereArgs: [id], limit: 1);
    return rows.isEmpty ? null : Chapter.fromRow(rows.first);
  }

  Future<List<Note>> getNotes(String chapterId) async {
    final db = await database;
    final rows = await db.query('notes',
        where: 'chapter_id = ?',
        whereArgs: [chapterId],
        orderBy: 'updated_at DESC');
    return rows.map(Note.fromRow).toList();
  }

  Future<Note?> getNoteById(String id) async {
    final db = await database;
    final rows =
        await db.query('notes', where: 'id = ?', whereArgs: [id], limit: 1);
    return rows.isEmpty ? null : Note.fromRow(rows.first);
  }

  Future<void> insertNote(Note note) async {
    final db = await database;
    await db.insert('notes', note.toRow());
  }

  /// 更新笔记。content 变化时落 op（crdt.md §4.4）：普通编辑为 lww_set；
  /// note.append 路径传 [opKind] = append + [opPayload] 携带追加段。
  Future<void> updateNote(Note note,
      {String actor = OpActor.user,
      String opKind = OpKind.lwwSet,
      Map<String, dynamic>? opPayload,
      String? opId}) async {
    final db = await database;
    final old = await getNoteById(note.id);
    await db.update(
      'notes',
      note.copyWith(updatedAt: DateTime.now().millisecondsSinceEpoch).toRow(),
      where: 'id = ?',
      whereArgs: [note.id],
    );
    if (old != null && old.content != note.content) {
      await recordOp(
          actor: actor,
          target: noteFieldTarget(note.id, 'content'),
          kind: opKind,
          payload: opPayload ?? {'value': note.content},
          opId: opId == null ? null : '${opId}_notes:${note.id}:content');
    }
  }

  Future<void> deleteNote(String id) async {
    final db = await database;
    // v12 起锚点为章节级对象锚点，删单篇笔记不影响锚点行。
    await db.delete('notes', where: 'id = ?', whereArgs: [id]);
  }

  // ---- v8：文件区（files，design-v3 §1.3） ----

  Future<void> insertFile(LibraryFile file) async {
    final db = await database;
    await db.insert('files', file.toRow(),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<List<LibraryFile>> getFiles() async {
    final db = await database;
    final rows = await db.query('files', orderBy: 'created_at DESC');
    return rows.map(LibraryFile.fromRow).toList();
  }

  /// 某个文件夹（v9，'' = 根目录）下的直接文件，按创建时间倒序。
  /// v17：hidden 行（对话内上传的图片）不进库列表。
  Future<List<LibraryFile>> getFilesInFolder(String folder) async {
    final db = await database;
    final rows = await db.query('files',
        where: 'folder = ? AND hidden = 0',
        whereArgs: [folder],
        orderBy: 'created_at DESC');
    return rows.map(LibraryFile.fromRow).toList();
  }

  // 用字面量前缀匹配后代，避免通配符和不区分大小写的 LIKE 跨到其他目录。
  static String _folderTreeWhere(String column) =>
      '($column = ? OR instr($column, ?) = 1)';

  /// 某个文件夹及其全部后代文件夹下的文件（2026-11-01 文件夹整选用）。
  /// v17：hidden 行（对话内上传的图片）不参与整选。
  Future<List<LibraryFile>> getFilesUnderFolder(String folder) async {
    final db = await database;
    if (folder.isEmpty) {
      final rows = await db.query('files',
          where: 'hidden = 0', orderBy: 'created_at DESC');
      return rows.map(LibraryFile.fromRow).toList();
    }
    final rows = await db.query('files',
        where: '${_folderTreeWhere('folder')} AND hidden = 0',
        whereArgs: [folder, '$folder/'],
        orderBy: 'created_at DESC');
    return rows.map(LibraryFile.fromRow).toList();
  }

  /// 全部非空文件夹路径（去重，按字典序；文件夹是虚拟的，由文件 folder 字段派生）。
  /// v17：hidden 行不参与文件夹派生（防御：对话内图片 folder 恒为 ''）。
  Future<List<String>> getFileFolders() async {
    final db = await database;
    final rows = await db.rawQuery(
        "SELECT DISTINCT folder FROM files WHERE folder != '' AND hidden = 0 ORDER BY folder ASC");
    return [for (final r in rows) r['folder'] as String];
  }

  // ---- v10：library_folders（空文件夹持久化） ----

  /// 持久化的文件夹路径（含空文件夹），按字典序。
  Future<List<String>> getLibraryFolders() async {
    final db = await database;
    final rows = await db.query('library_folders', orderBy: 'path ASC');
    return [for (final r in rows) r['path'] as String];
  }

  /// 新建文件夹落表（含祖先路径一并补齐，幂等）。
  Future<void> insertLibraryFolder(String path) async {
    if (path.isEmpty) return;
    final db = await database;
    final now = DateTime.now().millisecondsSinceEpoch;
    var cur = path;
    while (cur.isNotEmpty) {
      await db.insert('library_folders', {'path': cur, 'created_at': now},
          conflictAlgorithm: ConflictAlgorithm.ignore);
      final i = cur.lastIndexOf('/');
      cur = i < 0 ? '' : cur.substring(0, i);
    }
  }

  /// 删除文件夹：删掉该路径及其全部后代（子文件夹跟随消失；
  /// 其中文件由服务层先上移，不在此处理）。
  Future<void> deleteLibraryFolderTree(String path) async {
    if (path.isEmpty) return;
    final db = await database;
    await db.delete('library_folders',
        where: _folderTreeWhere('path'), whereArgs: [path, '$path/']);
  }

  /// 文件夹重命名：整棵子树换前缀（与 files.folder 的换前缀同语义）。
  Future<void> renameLibraryFolderTree(String from, String to) async {
    if (from.isEmpty || from == to) return;
    final db = await database;
    final rows = await db.query('library_folders',
        where: _folderTreeWhere('path'), whereArgs: [from, '$from/']);
    for (final r in rows) {
      final oldPath = r['path'] as String;
      final newPath = '$to${oldPath.substring(from.length)}';
      await db.delete('library_folders',
          where: 'path = ?', whereArgs: [oldPath]);
      await db.insert(
          'library_folders',
          {
            'path': newPath,
            'created_at': r['created_at'] as int,
          },
          conflictAlgorithm: ConflictAlgorithm.ignore);
    }
  }

  /// 批量移动文件到目标文件夹（v9；'' = 根目录）。
  Future<void> moveFilesToFolder(List<String> ids, String folder) async {
    if (ids.isEmpty) return;
    final db = await database;
    final placeholders = List.filled(ids.length, '?').join(',');
    await db.update('files', {'folder': folder},
        where: 'id IN ($placeholders)', whereArgs: ids);
  }

  Future<LibraryFile?> getFileById(String id) async {
    final db = await database;
    final rows =
        await db.query('files', where: 'id = ?', whereArgs: [id], limit: 1);
    return rows.isEmpty ? null : LibraryFile.fromRow(rows.first);
  }

  /// 按 id 批量取文件（笔记 `![name](file://id)` 渲染联查用）。
  Future<List<LibraryFile>> filesByIds(List<String> ids) async {
    if (ids.isEmpty) return [];
    final db = await database;
    final placeholders = List.filled(ids.length, '?').join(',');
    final rows =
        await db.query('files', where: 'id IN ($placeholders)', whereArgs: ids);
    return rows.map(LibraryFile.fromRow).toList();
  }

  Future<void> renameFile(String id, String name) async {
    final db = await database;
    await db.update('files', {'name': name}, where: 'id = ?', whereArgs: [id]);
  }

  /// 删除文件元数据（引用检查在 UI 层做）；其锚点行级联删除（应用层）。
  Future<void> deleteFile(String id) async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.delete('task_anchors',
          where: "target_type = 'file' AND target_id = ?", whereArgs: [id]);
      await txn.delete('files', where: 'id = ?', whereArgs: [id]);
    });
  }

  // ---- v8：助理对话（conversations / chat_messages，design-v3 §1.4） ----

  Future<void> insertConversation(Conversation conversation) async {
    final db = await database;
    await db.insert('conversations', conversation.toRow(),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<List<Conversation>> getConversations() async {
    final db = await database;
    // 置顶区在前，区内都按最近更新（assistant-v4-ui §2.2）
    final rows = await db.query('conversations',
        orderBy: 'pinned DESC, updated_at DESC');
    return rows.map(Conversation.fromRow).toList();
  }

  Future<Conversation?> getConversationById(String id) async {
    final db = await database;
    final rows = await db.query('conversations',
        where: 'id = ?', whereArgs: [id], limit: 1);
    return rows.isEmpty ? null : Conversation.fromRow(rows.first);
  }

  Future<void> renameConversation(String id, String title) async {
    final db = await database;
    await db.update(
        'conversations',
        {'title': title, 'updated_at': DateTime.now().millisecondsSinceEpoch},
        where: 'id = ?',
        whereArgs: [id]);
  }

  Future<void> setConversationPinned(String id, bool pinned) async {
    final db = await database;
    await db.update('conversations', {'pinned': pinned ? 1 : 0},
        where: 'id = ?', whereArgs: [id]);
  }

  /// 每个对话的待审批提案数（assistant-v4-ui §2.2 副标题三态之一）：
  /// 一条 GROUP BY 查全量，列表页避免逐行 N+1。
  Future<Map<String, int>> pendingProposalCountsByConversation() async {
    final db = await database;
    final rows = await db.rawQuery(
        "SELECT conversation_id, COUNT(*) AS c FROM change_proposals "
        "WHERE status = 'pending' AND conversation_id IS NOT NULL "
        "GROUP BY conversation_id");
    return {
      for (final r in rows)
        r['conversation_id'] as String: (r['c'] as num).toInt(),
    };
  }

  /// 对话搜索（assistant-v4-ui §2.3）：标题命中优先，其次消息全文命中
  /// （带回命中消息与片段，点击进对话后滚动定位）。大小写不敏感走 LIKE。
  Future<List<ConversationSearchHit>> searchConversations(String query) async {
    final q = query.trim();
    if (q.isEmpty) return const [];
    final db = await database;
    final like = '%${q.replaceAll('%', '').replaceAll('_', '')}%';
    final hits = <String, ConversationSearchHit>{};
    final titleRows = await db.query('conversations',
        where: 'title LIKE ?', whereArgs: [like]);
    for (final r in titleRows) {
      final c = Conversation.fromRow(r);
      hits[c.id] = ConversationSearchHit(conversation: c);
    }
    final msgRows = await db.rawQuery(
        'SELECT m.id AS mid, m.content AS content, m.conversation_id AS cid '
        'FROM chat_messages m WHERE m.content LIKE ? '
        'ORDER BY m.created_at DESC',
        [like]);
    for (final r in msgRows) {
      final cid = r['cid'] as String;
      if (hits.containsKey(cid)) continue; // 标题命中优先
      final convRow = await db.query('conversations',
          where: 'id = ?', whereArgs: [cid], limit: 1);
      if (convRow.isEmpty) continue;
      final content = r['content'] as String;
      hits[cid] = ConversationSearchHit(
        conversation: Conversation.fromRow(convRow.first),
        matchedMessageId: r['mid'] as String,
        snippet: makeSearchSnippet(content, q),
      );
      if (hits.length >= 50) break; // 结果上限，防止全文 LIKE 扫出超大列表
    }
    return hits.values.toList();
  }

  Future<void> setConversationModel(String id, String? modelConfigId) async {
    final db = await database;
    await db.update('conversations', {'model_config_id': modelConfigId},
        where: 'id = ?', whereArgs: [id]);
  }

  /// 绑定了某个模型配置的对话数（v4 批次 C：删除端点前的确认文案用，
  /// 删除后这些对话回退默认路由）。
  Future<int> countConversationsByModelConfig(String modelConfigId) async {
    final db = await database;
    final rows = await db.rawQuery(
        'SELECT COUNT(*) AS c FROM conversations WHERE model_config_id = ?',
        [modelConfigId]);
    final v = rows.first['c'];
    return v is int ? v : 0;
  }

  /// 刷新 updated_at（有新消息时把对话顶到列表前）。
  Future<void> touchConversation(String id) async {
    final db = await database;
    await db.update('conversations',
        {'updated_at': DateTime.now().millisecondsSinceEpoch},
        where: 'id = ?', whereArgs: [id]);
  }

  /// 整份覆盖草稿附件（v9；对话页附件选择器与移除 chip 的写透路径）。
  Future<void> setConversationDraftAttachments(
      String id, List<ChatAttachment> attachments) async {
    final db = await database;
    await db.update(
        'conversations',
        {'draft_attachments': jsonEncode(attachments.map((e) => e.toJson()).toList())},
        where: 'id = ?', whereArgs: [id]);
  }

  /// 追加草稿附件（v9，库页「发送给助理」用）：按 type:id 去重，返回追加后的全量。
  Future<List<ChatAttachment>> appendConversationDraftAttachments(
      String id, List<ChatAttachment> items) async {
    final db = await database;
    final rows = await db.query('conversations',
        columns: ['draft_attachments'], where: 'id = ?', whereArgs: [id], limit: 1);
    if (rows.isEmpty) return const [];
    final current = rows.first['draft_attachments'] == null
        ? <ChatAttachment>[]
        : (jsonDecode(rows.first['draft_attachments'] as String) as List)
            .map((e) => ChatAttachment.fromJson(e as Map<String, dynamic>))
            .toList();
    final seen = {for (final a in current) '${a.type}:${a.id}'};
    for (final a in items) {
      if (seen.add('${a.type}:${a.id}')) current.add(a);
    }
    await db.update(
        'conversations',
        {'draft_attachments': jsonEncode(current.map((e) => e.toJson()).toList())},
        where: 'id = ?', whereArgs: [id]);
    return current;
  }

  /// 对话引用的全部文件附件 id（聊天消息附件 + 草稿附件，去重）。
  /// 删除对话**之前**收集，之后交给
  /// [LibraryFileService.deleteUnreferencedHiddenFiles] 清理对话内图片（v17）。
  Future<List<String>> conversationFileAttachmentIds(String id) async {
    final db = await database;
    final ids = <String>{};
    void collect(String? raw) {
      if (raw == null || raw.isEmpty || raw == '[]') return;
      try {
        for (final a in jsonDecode(raw) as List) {
          if (a is Map && a['type'] == 'file' && a['id'] is String) {
            ids.add(a['id'] as String);
          }
        }
      } catch (_) {
        // 单行解析失败不阻塞收集（保守：漏收只是少清理，不会误删）
      }
    }

    final msgRows = await db.query('chat_messages',
        columns: ['attachments'],
        where: 'conversation_id = ?',
        whereArgs: [id]);
    for (final r in msgRows) {
      collect(r['attachments'] as String?);
    }
    final convRows = await db.query('conversations',
        columns: ['draft_attachments'], where: 'id = ?', whereArgs: [id]);
    for (final r in convRows) {
      collect(r['draft_attachments'] as String?);
    }
    return ids.toList();
  }

  /// 删除对话：chat_messages 级联删（应用层）；change_proposals 松耦合，
  /// conversation_id 置空保留在待确认区（design-v3 §1.4）。
  Future<void> deleteConversation(String id) async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.delete('chat_messages',
          where: 'conversation_id = ?', whereArgs: [id]);
      await txn.delete('assistant_triage_targets',
          where: 'conversation_id = ?', whereArgs: [id]);
      await txn.update('change_proposals', {'conversation_id': null},
          where: 'conversation_id = ?', whereArgs: [id]);
      await txn.delete('conversations', where: 'id = ?', whereArgs: [id]);
    });
  }

  Future<void> insertChatMessage(ChatMessage message) async {
    final db = await database;
    await db.insert('chat_messages', message.toRow(),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<ChatMessage?> getChatMessageById(String id) async {
    final db = await database;
    final rows = await db.query('chat_messages',
        where: 'id = ?', whereArgs: [id], limit: 1);
    return rows.isEmpty ? null : ChatMessage.fromRow(rows.first);
  }

  Future<List<ChatMessage>> getChatMessages(String conversationId) async {
    final db = await database;
    final rows = await db.query('chat_messages',
        where: 'conversation_id = ?',
        whereArgs: [conversationId],
        orderBy: 'created_at ASC');
    return rows.map(ChatMessage.fromRow).toList();
  }

  /// 流式输出结束/编辑时整份覆盖内容。
  Future<void> updateChatMessageContent(String id, String content) async {
    final db = await database;
    await db.update('chat_messages', {'content': content},
        where: 'id = ?', whereArgs: [id]);
  }

  /// F33：把本轮思考文本写进 assistant 消息（空串不写，保持 NULL）。
  Future<void> updateChatMessageThinking(String id, String thinking,
      {int? thinkingMs}) async {
    final db = await database;
    await db.update(
        'chat_messages',
        {
          'thinking': thinking,
          if (thinkingMs != null) 'thinking_ms': thinkingMs,
        },
        where: 'id = ?',
        whereArgs: [id]);
  }

  Future<void> updateChatMessageStatus(String id, String status) async {
    final db = await database;
    await db.update('chat_messages', {'status': status},
        where: 'id = ?', whereArgs: [id]);
  }

  /// 按 id 批量删除消息（2026-11-01：编辑/撤回/重试的截断）。
  Future<void> deleteChatMessages(List<String> ids) async {
    if (ids.isEmpty) return;
    final db = await database;
    final placeholders = List.filled(ids.length, '?').join(',');
    await db.transaction((txn) async {
      await txn.delete('assistant_triage_targets',
          where: 'batch_id IN ($placeholders)', whereArgs: ids);
      await txn.delete('chat_messages',
          where: 'id IN ($placeholders)', whereArgs: ids);
    });
  }

  /// 撤销这些 assistant 批次里仍 pending 的提案（编辑/撤回/重试联动，
  /// 置 rejected 留痕；applied 的不动——回滚走撤销队列）。
  Future<void> rejectPendingProposalsByBatchIds(List<String> batchIds) async {
    if (batchIds.isEmpty) return;
    final db = await database;
    final placeholders = List.filled(batchIds.length, '?').join(',');
    await db.update(
      'change_proposals',
      {
        'status': 'rejected',
        'resolved_at': DateTime.now().millisecondsSinceEpoch,
      },
      where: "status = 'pending' AND batch_id IN ($placeholders)",
      whereArgs: batchIds,
    );
  }

  // ---- v8：变更提案（change_proposals，待确认区，design-v3 §1.4） ----

  static ChangeProposal _proposalFromRow(Map<String, Object?> r) =>
      ChangeProposal(
        id: r['id'] as String,
        conversationId: r['conversation_id'] as String?,
        batchId: r['batch_id'] as String?,
        tool: r['tool'] as String,
        summary: r['summary'] as String,
        payload:
            (jsonDecode(r['payload'] as String) as Map).cast<String, dynamic>(),
        status: r['status'] as String,
        createdAt: (r['created_at'] as num).toInt(),
        resolvedAt: (r['resolved_at'] as num?)?.toInt(),
      );

  static Map<String, Object?> _proposalToRow(ChangeProposal p) => {
        'id': p.id,
        'conversation_id': p.conversationId,
        'batch_id': p.batchId,
        'tool': p.tool,
        'summary': p.summary,
        'payload': jsonEncode(p.payload),
        'status': p.status,
        'created_at': p.createdAt,
        'resolved_at': p.resolvedAt,
      };

  /// R03③（task-110）：提案**收尾**的原子事务。
  ///
  /// 只在 approved 状态下成功（CAS：id + status='approved'，affected==1），
  /// 并在**同一事务**内完成：写 undo payload、写确定性结果消息（replace）、
  /// touchConversation（更新 updated_at）。
  ///
  /// 返回 false = 状态已被其它执行者改走 → 调用方不得再回注/注册撤销。
  Future<bool> completeProposal(
    String proposalId,
    String to, {
    Map<String, dynamic>? undoPayload,
    ChatMessage? resultMessage,
    String? conversationId,
  }) async {
    final db = await database;
    return db.transaction((txn) async {
      final now = DateTime.now().millisecondsSinceEpoch;
      // 仅允许 approved → applied/failed/superseded
      if (to != ProposalStatus.applied &&
          to != ProposalStatus.failed &&
          to != ProposalStatus.superseded) {
        return false;
      }
      final affected = await txn.update(
        'change_proposals',
        {'status': to, 'resolved_at': now},
        where: 'id = ? AND status = ?',
        whereArgs: [proposalId, ProposalStatus.approved],
      );
      if (affected != 1) return false;

      if (undoPayload != null) {
        final rows = await txn.query('change_proposals',
            columns: ['payload'],
            where: 'id = ?',
            whereArgs: [proposalId],
            limit: 1);
        if (rows.isNotEmpty) {
          final raw = rows.first['payload'];
          final map = <String, dynamic>{};
          if (raw is String && raw.isNotEmpty) {
            final decoded = jsonDecode(raw);
            if (decoded is Map) map.addAll(decoded.cast<String, dynamic>());
          }
          map['_undo'] = undoPayload;
          await txn.update('change_proposals', {'payload': jsonEncode(map)},
              where: 'id = ?', whereArgs: [proposalId]);
        }
      }

      if (resultMessage != null) {
        // 确定性 result id + replace → 重复恢复也只有 1 条
        await txn.insert('chat_messages', resultMessage.toRow(),
            conflictAlgorithm: ConflictAlgorithm.replace);
      }

      if (conversationId != null) {
        await txn.update('conversations', {'updated_at': now},
            where: 'id = ?', whereArgs: [conversationId]);
      }
      return true;
    });
  }

// ---- R03-A6：回合检查点（v16） ----

  /// 写入/覆盖一条回合检查点（主键 = assistant 消息 id）。
  Future<void> upsertTurnCheckpoint(AssistantTurnCheckpoint c) async {
    final db = await database;
    await db.insert('assistant_turn_checkpoints', c.toRow(),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// 全部检查点（按 updated_at 升序，恢复时同会话取最新）。
  Future<List<AssistantTurnCheckpoint>> getTurnCheckpoints() async {
    final db = await database;
    final rows = await db.query('assistant_turn_checkpoints',
        orderBy: 'updated_at ASC');
    return rows.map(AssistantTurnCheckpoint.fromRow).toList();
  }

  Future<AssistantTurnCheckpoint?> getTurnCheckpoint(
      String assistantMessageId) async {
    final db = await database;
    final rows = await db.query('assistant_turn_checkpoints',
        where: 'assistant_message_id = ?',
        whereArgs: [assistantMessageId],
        limit: 1);
    return rows.isEmpty ? null : AssistantTurnCheckpoint.fromRow(rows.first);
  }

  Future<void> deleteTurnCheckpoint(String assistantMessageId) async {
    final db = await database;
    await db.delete('assistant_turn_checkpoints',
        where: 'assistant_message_id = ?', whereArgs: [assistantMessageId]);
  }

  Future<void> deleteTurnCheckpointsForConversation(
      String conversationId) async {
    final db = await database;
    await db.delete('assistant_turn_checkpoints',
        where: 'conversation_id = ?', whereArgs: [conversationId]);
  }

  // ---- Q05/Q06：分拣调用的固定范围与每条目标的完成状态 ----

  Future<List<TriageTarget>> getTriageTargets(
      String conversationId, String callId) async {
    return _readTriageTargets(await database, conversationId, callId);
  }

  TriageTarget _triageTargetFromRow(Map<String, Object?> row) => (
        callId: row['call_id'] as String,
        messageId: row['message_id'] as String,
        batchId: row['batch_id'] as String,
        complete: row['complete'] == 1,
        failure: row['failure'] as String?,
      );

  Future<List<TriageTarget>> _readTriageTargets(
      DatabaseExecutor db, String conversationId, String callId) async {
    final rows = await db.query('assistant_triage_targets',
        where: 'call_id = ? AND conversation_id = ?',
        whereArgs: [callId, conversationId],
        orderBy: 'position ASC');
    return [for (final row in rows) _triageTargetFromRow(row)];
  }

  /// Q06 阶段 B：某条 assistant 消息（原发调用）尚未得出结论的目标 ——
  /// `complete=0 AND failure IS NULL` 即崩溃/取消打断后未尝试或未落结论的，
  /// 按 callId 分组并保持调用内 position 顺序。已记失败的留给显式 retryOf。
  Future<List<TriageTarget>> getUninterruptedTriageTargetsForBatch(
      String batchId) async {
    final db = await database;
    final rows = await db.query('assistant_triage_targets',
        where: 'batch_id = ? AND complete = 0 AND failure IS NULL',
        whereArgs: [batchId],
        orderBy: 'call_id ASC, position ASC');
    return [for (final row in rows) _triageTargetFromRow(row)];
  }

  Future<List<TriageTarget>> createTriageTargets(String conversationId,
      String batchId, String callId, Iterable<String> ids) async {
    final db = await database;
    return db.transaction((txn) async {
      final existing = await _readTriageTargets(txn, conversationId, callId);
      if (existing.isNotEmpty) return existing;
      final batch = txn.batch();
      var position = 0;
      for (final id in ids.toSet()) {
        batch.insert('assistant_triage_targets', {
          'call_id': callId,
          'conversation_id': conversationId,
          'batch_id': batchId,
          'message_id': id,
          'position': position++,
        });
      }
      await batch.commit(noResult: true);
      return _readTriageTargets(txn, conversationId, callId);
    });
  }

  Future<bool> hasLegacyTriageProposals(String batchId, String callId) async {
    final db = await database;
    final prefix = '${callId}_t';
    final rows = await db.query('change_proposals',
        columns: ['id'],
        where: 'batch_id = ? AND substr(id, 1, ?) = ?',
        whereArgs: [batchId, prefix.length, prefix],
        limit: 1);
    return rows.isNotEmpty;
  }

  Future<int> completeTriageTarget(String conversationId, String callId,
      String messageId, List<ChangeProposal> proposals) async {
    final db = await database;
    return db.transaction((txn) async {
      final claimed = await txn.update('assistant_triage_targets',
          {'complete': 1, 'failure': null},
          where: 'call_id = ? AND conversation_id = ? AND message_id = ? AND complete = 0',
          whereArgs: [callId, conversationId, messageId]);
      if (claimed == 0) return 0;
      // 同 ID 已存在（重放/幂等/与手工预插撞键）→ 跳过，不抛唯一约束；
      // created 只计实际新增的提案数。传入重复 id 也只保留首个。
      final seen = <String>{};
      var inserted = 0;
      for (final proposal in proposals) {
        if (!seen.add(proposal.id)) continue;
        final existing = await txn.query('change_proposals',
            columns: ['id'],
            where: 'id = ?',
            whereArgs: [proposal.id],
            limit: 1);
        if (existing.isNotEmpty) continue;
        await txn.insert('change_proposals', _proposalToRow(proposal));
        inserted++;
      }
      return inserted;
    });
  }

  Future<void> failTriageTarget(String conversationId, String callId,
      String messageId, String reason) async {
    final db = await database;
    await db.update('assistant_triage_targets', {'failure': reason},
        where: 'call_id = ? AND conversation_id = ? AND message_id = ? AND complete = 0',
        whereArgs: [callId, conversationId, messageId]);
  }

  Future<void> insertProposal(ChangeProposal proposal) async {
    final db = await database;
    await db.insert('change_proposals', _proposalToRow(proposal),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<ChangeProposal?> getProposalById(String id) async {
    final db = await database;
    final rows = await db.query('change_proposals',
        where: 'id = ?', whereArgs: [id], limit: 1);
    return rows.isEmpty ? null : _proposalFromRow(rows.first);
  }

  /// 按状态过滤（null = 全部），按创建时间升序。
  Future<List<ChangeProposal>> getProposals({String? status}) async {
    final db = await database;
    final rows = await db.query('change_proposals',
        where: status != null ? 'status = ?' : null,
        whereArgs: status != null ? [status] : null,
        orderBy: 'created_at ASC');
    return rows.map(_proposalFromRow).toList();
  }

  Future<List<ChangeProposal>> proposalsForConversation(
      String conversationId) async {
    final db = await database;
    final rows = await db.query('change_proposals',
        where: 'conversation_id = ?',
        whereArgs: [conversationId],
        orderBy: 'created_at ASC');
    return rows.map(_proposalFromRow).toList();
  }

  /// 同一 AI 回合（batch）的全部提案（待确认区分组用，details §3.2）。
  Future<List<ChangeProposal>> proposalsForBatch(String batchId) async {
    final db = await database;
    final rows = await db.query('change_proposals',
        where: 'batch_id = ?', whereArgs: [batchId], orderBy: 'created_at ASC');
    return rows.map(_proposalFromRow).toList();
  }

  /// 提案状态流转（design-v3 §1.4 + crdt.md §3.2）：
  /// pending→approved/rejected→applied/failed；approved→superseded 为
  /// 「被并发修改覆盖」（人优先决胜）；superseded→pending 为
  /// 「以当前状态重新提交」（base 由 proposal_executor 刷新）。
  /// applied→pending 为「撤销已应用的变更」（details §3.2 历史区撤销入口）：
  /// 逆操作由 proposal_executor 先执行，再把提案退回待确认区。
  /// 非法流转或不存在的 id 返回 false；流转成功打 resolved_at。
  ///
  /// R03①（task-107）：这里是**审批 CAS** 的唯一落点 —— 更新条件带
  /// 「id = ? AND status = <读到的 from>」，以 **affected rows == 1** 作为成功。
  /// 并发两个执行者同时审批同一提案时，只有第一个能把 pending→approved，
  /// 第二个 affected=0 → 返回 false（调用方必须据此停止，不得继续执行/回注）。
  Future<bool> transitionProposal(String id, String to) async {
    const allowed = {
      ProposalStatus.pending: {ProposalStatus.approved, ProposalStatus.rejected},
      ProposalStatus.approved: {
        ProposalStatus.applied,
        ProposalStatus.failed,
        ProposalStatus.superseded,
      },
      ProposalStatus.applied: {ProposalStatus.pending},
      ProposalStatus.superseded: {ProposalStatus.pending},
    };
    final db = await database;
    return db.transaction((txn) async {
      final rows = await txn.query('change_proposals',
          columns: ['status'], where: 'id = ?', whereArgs: [id], limit: 1);
      if (rows.isEmpty) return false;
      final from = rows.first['status'] as String;
      if (!(allowed[from]?.contains(to) ?? false)) return false;
      // CAS：where 里带上读到的 from；并发者改了状态时这里 affected=0
      final affected = await txn.update(
          'change_proposals',
          {
            'status': to,
            'resolved_at': DateTime.now().millisecondsSinceEpoch,
          },
          where: 'id = ? AND status = ?',
          whereArgs: [id, from]);
      return affected == 1;
    });
  }
}
