import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:msgrepo_mobile/models/conversation.dart';
import 'package:msgrepo_mobile/models/message.dart';
import 'package:msgrepo_mobile/services/assistant/assistant_client.dart';
import 'package:msgrepo_mobile/services/assistant/assistant_service.dart';
import 'package:msgrepo_mobile/services/assistant/models.dart';
import 'package:msgrepo_mobile/services/assistant/proposal_executor.dart';
import 'package:msgrepo_mobile/services/assistant/tool_spec.dart';
import 'package:msgrepo_mobile/services/assistant/tools/inbox_triage.dart';
import 'package:msgrepo_mobile/services/context_window.dart';
import 'package:msgrepo_mobile/services/database.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'task_anchors_test.dart' show createBaseTables;

/// Q05+Q06 阶段 A+B 专项回归（方案 q05-q06-impl-plan-20261228.md §3.④）：
/// A1–A11：失败→retryOf 补齐 / 幂等提案键 / 去重计数 / 错误分类 / 旧批保护；
/// B12–B16：崩溃确定性续跑 / 已失败不自动重试 / 幂等 / 取消透传 / 截断撤回。
class _Q06Client extends AssistantClient {
  _Q06Client(this.batches, {this.onChat}) : super.independent();

  /// 第 N 次 chat() 产出的事件（用尽后重复最后一批）。
  final List<List<ChatEvent>> batches;
  final Future<void> Function()? onChat;
  int chatCalls = 0;
  final List<List<ChatMessageModel>> calls = [];

  @override
  Stream<ChatEvent> chat({
    required String conversationId,
    required List<ChatMessageModel> messages,
    List<ChatAttachment> attachments = const [],
    String? modelConfigId,
    String? reasoning,
  }) async* {
    final i = chatCalls;
    chatCalls++;
    calls.add(List<ChatMessageModel>.of(messages));
    await onChat?.call();
    final batch = batches.isEmpty
        ? const <ChatEvent>[]
        : batches[i < batches.length ? i : batches.length - 1];
    for (final e in batch) {
      yield e;
    }
  }

  @override
  Future<ContextWindowInfo?> contextWindowFor(String? modelConfigId) async =>
      null;

  @override
  Future<bool> isVisionCapable(String? modelConfigId) async => false;

  @override
  void cancelActive() {}
}

const _triageBlock = '''
```tool
{"tool":"inbox.triage","args":{"scope":{"status":"pending","limit":50}}}
```
''';

String _evalJson(List<String> ids, {String priority = 'green'}) => jsonEncode([
      for (final id in ids)
        {'messageId': id, 'priority': priority, 'reason': '理由 $id'},
    ]);

List<String> _idsIn(String content) => [
      for (final m
          in RegExp(r'"messageId":"([^"]+)"').allMatches(content))
        m.group(1)!,
    ];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Database db;
  late Conversation conv;
  final appDb = AppDatabase.instance;
  final triage = InboxTriage.instance;
  final service = AssistantService.instance;
  late AssistantClient realClient;

  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await createBaseTables(db);
    // v16 检查点表：真实 onCreate 会建，内存库测试须补一次（同 turn_checkpoint_test）。
    await migrateToV16(db);
    appDb.debugAttachDatabase(db);
    realClient = service.client;
    service.debugReset();
    final now = DateTime.now().millisecondsSinceEpoch;
    conv = Conversation(
        id: 'c-q05q06', title: 'Q05Q06 测试对话', createdAt: now, updatedAt: now);
    await appDb.insertConversation(conv);
    triage.subCallOverride = null;
  });

  tearDown(() async {
    triage.subCallOverride = null;
    service.client = realClient;
    service.debugReset();
    appDb.debugDetachDatabase();
    await db.close();
  });

  Future<void> insertPending(String id, {int postedAt = 1000}) async {
    await db.insert('messages', {
      'id': id,
      'package_name': 'com.test',
      'app_name': '测试应用',
      'title': '标题$id',
      'body': '普通消息 $id',
      'posted_at': postedAt,
      'capture_type': 'notification',
      'content_hash': 'hash-$id',
      'created_at': postedAt,
    });
  }

  Future<void> insertPendingRange(List<String> ids,
      {int basePostedAt = 1000}) async {
    for (var i = 0; i < ids.length; i++) {
      await insertPending(ids[i], postedAt: basePostedAt + i);
    }
  }

  Future<ChatMessage> insertStreamingAssistant(String id,
      {String content = ''}) async {
    final msg = ChatMessage(
      id: id,
      conversationId: conv.id,
      role: ChatRole.assistant,
      content: content,
      status: ChatMessageStatus.streaming,
      createdAt: DateTime.now().millisecondsSinceEpoch,
    );
    await appDb.insertChatMessage(msg);
    return msg;
  }

  Future<void> putCheckpoint(String msgId, {int nextBlockIndex = 0}) async {
    await appDb.upsertTurnCheckpoint(AssistantTurnCheckpoint(
      assistantMessageId: msgId,
      conversationId: conv.id,
      phase: TurnPhase.tooling.name,
      nextBlockIndex: nextBlockIndex,
      continuationRound: 0,
      inputText: '恢复测试',
      updatedAt: DateTime.now().millisecondsSinceEpoch,
    ));
  }

  // =====================================================================
  // A. 阶段 A：Q05 失败→retryOf 补齐 / 稳定键 / 幂等 / 分类
  // =====================================================================

  test('A1 Q05 失败→重试补齐：12 条中 10 败 2 成，retryOf 只补失败批', () async {
    final ids = [for (var i = 0; i < 12; i++) 'a1-$i'];
    await insertPendingRange(ids, basePostedAt: 1000);
    var calls = 0;
    final contents = <String>[];
    triage.subCallOverride = (messages, _) async* {
      calls++;
      final content = messages.last.content;
      contents.add(content);
      final got = _idsIn(content);
      if (calls == 1) {
        yield const ChatError('模型挂了');
        return;
      }
      yield ChatTokenDelta(_evalJson(got));
      yield const ChatDone();
    };

    final first = await triage.run(
      conversationId: conv.id,
      batchId: 'amsg-a1',
      idPrefix: 'amsg-a1_b0',
      args: {
        'scope': {'status': 'pending', 'limit': 50}
      },
    );
    expect(calls, 2);
    expect(first, contains('10 条评估失败'));
    var targets = await appDb.getTriageTargets(conv.id, 'amsg-a1_b0');
    expect(targets, hasLength(12));
    expect(targets.where((t) => !t.complete && t.failure != null), hasLength(10));
    expect(
        targets
            .where((t) => !t.complete && t.failure != null)
            .every((t) => t.failure!.contains('模型子调用失败')),
        isTrue);
    expect(targets.where((t) => t.complete && t.failure == null), hasLength(2));
    var all = await appDb.getMessages(status: MessageStatus.pending, limit: 50);
    expect(all, hasLength(12));
    expect(all.every((m) => m.status == MessageStatus.pending), isTrue);
    var proposals = await appDb.getProposals();
    expect(proposals, hasLength(2));
    expect({for (final p in proposals) p.payload['messageId']}, {'a1-0', 'a1-1'});

    final second = await triage.run(
      conversationId: conv.id,
      batchId: 'amsg-a1-retry',
      idPrefix: 'amsg-a1-retry_b0',
      args: {'retryOf': 'amsg-a1_b0'},
    );
    expect(calls, 3, reason: 'retryOf 只再发 1 次子调用（10 条失败批）');
    expect(_idsIn(contents.last).length, 10);
    expect(second, isNot(contains('本对话中没有可重试')));
    targets = await appDb.getTriageTargets(conv.id, 'amsg-a1_b0');
    expect(targets, hasLength(12));
    expect(targets.every((t) => t.complete && t.failure == null), isTrue);
    proposals = await appDb.getProposals();
    expect(proposals, hasLength(12));
    expect({for (final p in proposals) p.payload['messageId']}, ids.toSet());
    expect(proposals.where((p) => p.tool == ToolNames.messageSetPriority),
        hasLength(12));
    all = await appDb.getMessages(status: MessageStatus.pending, limit: 50);
    expect(all, hasLength(12));
  });

  test('A2 只重试失败/未完成，成功跳过；全完成后再 retryOf 0 子调用 0 新提案', () async {
    final ids = [for (var i = 0; i < 12; i++) 'a2-$i'];
    await insertPendingRange(ids, basePostedAt: 1000);
    var calls = 0;
    final contents = <String>[];
    triage.subCallOverride = (messages, _) async* {
      calls++;
      final content = messages.last.content;
      contents.add(content);
      final got = _idsIn(content);
      if (calls == 1) {
        yield const ChatError('模型挂了');
        return;
      }
      yield ChatTokenDelta(_evalJson(got));
      yield const ChatDone();
    };
    await triage.run(
      conversationId: conv.id,
      batchId: 'amsg-a2',
      idPrefix: 'amsg-a2_b0',
      args: {
        'scope': {'status': 'pending', 'limit': 50}
      },
    );
    final firstTargets = await appDb.getTriageTargets(conv.id, 'amsg-a2_b0');
    final failedIds = {
      for (final t in firstTargets)
        if (!t.complete) t.messageId,
    };
    final okIds = {
      for (final t in firstTargets)
        if (t.complete) t.messageId,
    };
    expect(failedIds, hasLength(10));
    expect(okIds, hasLength(2));

    await triage.run(
      conversationId: conv.id,
      batchId: 'amsg-a2-retry',
      idPrefix: 'amsg-a2-retry_b0',
      args: {'retryOf': 'amsg-a2_b0'},
    );
    final retryIds = _idsIn(contents.last).toSet();
    expect(retryIds, failedIds);
    expect(retryIds.intersection(okIds), isEmpty);
    expect(retryIds.containsAll(okIds), isFalse);
    final proposalCount = (await appDb.getProposals()).length;
    expect(proposalCount, 12);
    final callsBefore = calls;

    final third = await triage.run(
      conversationId: conv.id,
      batchId: 'amsg-a2-retry2',
      idPrefix: 'amsg-a2-retry2_b0',
      args: {'retryOf': 'amsg-a2_b0'},
    );
    expect(calls, callsBefore, reason: '全量完成后 retryOf 不得再调子模型');
    expect((await appDb.getProposals()).length, proposalCount);
    expect(third, contains('未产生提案'));
  });

  test('A3 批内部分缺失：缺失目标 failure=模型未返回该消息的评估，重试只发缺的那条', () async {
    await insertPending('a3-1', postedAt: 1000);
    await insertPending('a3-2', postedAt: 2000);
    var calls = 0;
    final contents = <String>[];
    late String returnedId;
    late String missingId;
    triage.subCallOverride = (messages, _) async* {
      calls++;
      final content = messages.last.content;
      contents.add(content);
      final got = _idsIn(content);
      if (calls == 1) {
        returnedId = got.first;
        missingId = got.last;
        yield ChatTokenDelta(_evalJson([returnedId]));
      } else {
        yield ChatTokenDelta(_evalJson(got));
      }
      yield const ChatDone();
    };
    await triage.run(
      conversationId: conv.id,
      batchId: 'amsg-a3',
      idPrefix: 'amsg-a3_b0',
      args: {
        'scope': {'status': 'pending', 'limit': 50}
      },
    );
    expect(returnedId, isNot(missingId));
    var targets = await appDb.getTriageTargets(conv.id, 'amsg-a3_b0');
    final missingTarget =
        targets.singleWhere((t) => t.messageId == missingId);
    expect(missingTarget.complete, isFalse);
    expect(missingTarget.failure, '模型未返回该消息的评估');
    final okTarget = targets.singleWhere((t) => t.messageId == returnedId);
    expect(okTarget.complete, isTrue);
    expect(okTarget.failure, isNull);
    expect(await appDb.getProposals(), hasLength(1));

    await triage.run(
      conversationId: conv.id,
      batchId: 'amsg-a3-retry',
      idPrefix: 'amsg-a3-retry_b0',
      args: {'retryOf': 'amsg-a3_b0'},
    );
    expect(calls, 2);
    expect(_idsIn(contents.last), [missingId]);
    targets = await appDb.getTriageTargets(conv.id, 'amsg-a3_b0');
    expect(targets.every((t) => t.complete && t.failure == null), isTrue);
    expect(await appDb.getProposals(), hasLength(2));
  });

  test('A4 消息已删除：该目标 failure=消息已不存在且不调模型，其余可补齐', () async {
    await insertPending('a4-1', postedAt: 1000);
    await insertPending('a4-2', postedAt: 2000);
    var calls = 0;
    final contents = <String>[];
    triage.subCallOverride = (messages, _) async* {
      calls++;
      final content = messages.last.content;
      contents.add(content);
      if (calls == 1) {
        yield const ChatError('模型挂了');
        return;
      }
      yield ChatTokenDelta(_evalJson(_idsIn(content)));
      yield const ChatDone();
    };
    await triage.run(
      conversationId: conv.id,
      batchId: 'amsg-a4',
      idPrefix: 'amsg-a4_b0',
      args: {
        'scope': {'status': 'pending', 'limit': 50}
      },
    );
    await db.delete('messages', where: 'id = ?', whereArgs: ['a4-2']);
    await triage.run(
      conversationId: conv.id,
      batchId: 'amsg-a4-retry',
      idPrefix: 'amsg-a4-retry_b0',
      args: {'retryOf': 'amsg-a4_b0'},
    );
    expect(calls, 2);
    expect(_idsIn(contents.last), ['a4-1']);
    final targets = await appDb.getTriageTargets(conv.id, 'amsg-a4_b0');
    final gone = targets.singleWhere((t) => t.messageId == 'a4-2');
    expect(gone.complete, isFalse);
    expect(gone.failure, '消息已不存在');
    final ok = targets.singleWhere((t) => t.messageId == 'a4-1');
    expect(ok.complete, isTrue);
    expect(ok.failure, isNull);
    expect(await appDb.getProposals(), hasLength(1));
  });

  test('A5 失败消息保持 pending；审批 priority 提案后 priority 变、status 仍 pending', () async {
    await insertPending('a5-1', postedAt: 1000);
    triage.subCallOverride = (_, __) async* {
      yield const ChatError('模型挂了');
    };
    await triage.run(
      conversationId: conv.id,
      batchId: 'amsg-a5-fail',
      idPrefix: 'amsg-a5-fail_b0',
      args: {
        'scope': {'status': 'pending', 'limit': 50}
      },
    );
    var msg = await appDb.getMessageById('a5-1');
    expect(msg!.status, MessageStatus.pending);
    expect(msg.priority, MessagePriority.none);

    triage.subCallOverride = (messages, _) async* {
      final got = _idsIn(messages.last.content);
      yield ChatTokenDelta(_evalJson(got, priority: 'yellow'));
      yield const ChatDone();
    };
    await triage.run(
      conversationId: conv.id,
      batchId: 'amsg-a5-ok',
      idPrefix: 'amsg-a5-ok_b0',
      args: {
        'scope': {'status': 'pending', 'limit': 50}
      },
    );
    final proposal = (await appDb.getProposals())
        .singleWhere((p) => p.tool == ToolNames.messageSetPriority);
    expect(proposal.payload['priority'], 'yellow');
    msg = await appDb.getMessageById('a5-1');
    expect(msg!.status, MessageStatus.pending);
    final exec = await ProposalExecutor.instance.approve(proposal.id);
    expect(exec.ok, isTrue);
    msg = await appDb.getMessageById('a5-1');
    expect(msg!.priority, 'yellow');
    expect(msg.status, MessageStatus.pending,
        reason: 'priority 提案只改 priority，不改消息 status');
  });

  test('A6 同一 idPrefix 重放不重建 targets、只补未完成；手工部分 complete 后仅补余下', () async {
    final ids = [for (var i = 0; i < 12; i++) 'a6-$i'];
    await insertPendingRange(ids, basePostedAt: 1000);
    var calls = 0;
    final contents = <String>[];
    triage.subCallOverride = (messages, _) async* {
      calls++;
      final content = messages.last.content;
      contents.add(content);
      final got = _idsIn(content);
      if (calls == 1) {
        yield const ChatError('模型挂了');
        return;
      }
      yield ChatTokenDelta(_evalJson(got));
      yield const ChatDone();
    };
    await triage.run(
      conversationId: conv.id,
      batchId: 'amsg-a6',
      idPrefix: 'amsg-a6_b0',
      args: {
        'scope': {'status': 'pending', 'limit': 50}
      },
    );
    final before = await appDb.getTriageTargets(conv.id, 'amsg-a6_b0');
    expect(calls, 2);
    await triage.run(
      conversationId: conv.id,
      batchId: 'amsg-a6',
      idPrefix: 'amsg-a6_b0',
      args: {
        'scope': {'status': 'pending', 'limit': 50}
      },
    );
    expect(calls, 3);
    expect(_idsIn(contents.last).length, 10);
    final after = await appDb.getTriageTargets(conv.id, 'amsg-a6_b0');
    expect(after.map((t) => t.messageId).toList(),
        before.map((t) => t.messageId).toList(),
        reason: '同一调用不重建 targets，position 顺序不变');
    expect(after.every((t) => t.complete && t.failure == null), isTrue);
    expect(await appDb.getProposals(), hasLength(12));

    await insertPending('a6-x1', postedAt: 3001);
    await insertPending('a6-x2', postedAt: 3002);
    await insertPending('a6-x3', postedAt: 3003);
    await appDb.createTriageTargets(
        conv.id, 'amsg-a6-x', 'amsg-a6-x_b0', ['a6-x1', 'a6-x2', 'a6-x3']);
    await appDb.completeTriageTarget(
        conv.id, 'amsg-a6-x_b0', 'a6-x1', const []);
    final callsBeforeX = calls;
    await triage.run(
      conversationId: conv.id,
      batchId: 'amsg-a6-x',
      idPrefix: 'amsg-a6-x_b0',
      args: {
        'scope': {'status': 'pending', 'limit': 50}
      },
    );
    expect(calls, callsBeforeX + 1);
    expect(_idsIn(contents.last), ['a6-x2', 'a6-x3']);
    final xTargets = await appDb.getTriageTargets(conv.id, 'amsg-a6-x_b0');
    expect(xTargets.map((t) => t.messageId).toList(),
        ['a6-x1', 'a6-x2', 'a6-x3']);
    expect(xTargets.every((t) => t.complete && t.failure == null), isTrue);
    final xProposals = (await appDb.getProposals())
        .where((p) => (p.payload['messageId'] as String).startsWith('a6-x'))
        .toList();
    expect({for (final p in xProposals) p.payload['messageId']},
        {'a6-x2', 'a6-x3'});
  });

  test('A7 稳定提案键：同输入同 ID / 草稿顺序无关 / payload 变 hash 变 / 同草稿只 1 条', () async {
    const callId = 'call-a7';
    final p1 = <String, dynamic>{
      'title': '交周报',
      'description': '周五前',
      'kind': 'point',
      'startAt': '2026-12-30T18:00',
      'priority': 'important',
    };
    final p2 = <String, dynamic>{
      'priority': 'normal',
      'title': '买菜',
      'kind': 'range',
      'startAt': '2026-12-31T10:00',
      'endAt': '2026-12-31T11:00',
    };
    String taskId(Map<String, dynamic> payload, {String messageId = 'm-a7'}) =>
        triageProposalId(
            callId: callId,
            messageId: messageId,
            tool: ToolNames.taskCreate,
            payload: payload);
    expect(taskId(p1), taskId(Map<String, dynamic>.from(p1)));
    expect(taskId(p1), isNot(taskId(p2)));
    final reversedEntries =
        Map<String, dynamic>.fromEntries(p1.entries.toList().reversed);
    expect(taskId(p1), taskId(reversedEntries),
        reason: 'payload key 顺序不影响 canonical hash');
    expect({taskId(p1), taskId(p2)}, {taskId(p2), taskId(p1)});
    expect(taskId(p1).startsWith('${callId}_m'), isTrue);
    expect(taskId(p1), matches(RegExp(r'^call-a7_m[A-Za-z0-9_=-]+_t[0-9a-f]{64}$')));
    expect(taskId(p1).endsWith('_t0'), isFalse);
    expect(taskId(p1).endsWith('_t1'), isFalse);
    expect(taskId(p1), isNot('${callId}_t0'));
    expect(taskId(p1), isNot('${callId}_t1'));
    final pr = <String, dynamic>{'messageId': 'm-a7', 'priority': 'green'};
    final priId = triageProposalId(
        callId: callId,
        messageId: 'm-a7',
        tool: ToolNames.messageSetPriority,
        payload: pr);
    expect(priId, endsWith('_priority'));
    expect(priId, isNot(taskId(p1)));
    expect(
        triageProposalId(
            callId: callId,
            messageId: 'm-other',
            tool: ToolNames.messageSetPriority,
            payload: pr),
        isNot(priId));
    expect(
        triageProposalId(
            callId: 'other-call',
            messageId: 'm-a7',
            tool: ToolNames.messageSetPriority,
            payload: pr),
        isNot(priId));

    // 实际落库：同一条消息返回两份相同草稿 → 同键 → 只落 1 条 task.create。
    await insertPending('a7-dup', postedAt: 1000);
    await db.update('messages', {'priority': 'green'},
        where: 'id = ?', whereArgs: ['a7-dup']);
    final draftPayload = <String, dynamic>{
      'title': '交周报',
      'kind': 'point',
      'priority': 'normal',
    };
    triage.subCallOverride = (messages, _) async* {
      yield ChatTokenDelta(jsonEncode([
        {
          'messageId': 'a7-dup',
          'priority': 'green',
          'reason': 'r',
          'taskDrafts': [draftPayload, draftPayload],
        },
      ]));
      yield const ChatDone();
    };
    await triage.run(
      conversationId: conv.id,
      batchId: 'amsg-a7',
      idPrefix: 'amsg-a7_b0',
      args: {
        'scope': {'status': 'pending', 'limit': 50}
      },
    );
    final proposals = await appDb.getProposals();
    expect(proposals, hasLength(1), reason: '相同草稿同键去重为 1 条提案');
    expect(proposals.single.tool, ToolNames.taskCreate);
    expect(
        proposals.single.id,
        triageProposalId(
            callId: 'amsg-a7_b0',
            messageId: 'a7-dup',
            tool: ToolNames.taskCreate,
            payload: draftPayload));
    expect(proposals.single.payload, draftPayload);
  });

  test('A8 去重幂等：预插同 ID 不抛、目标变 complete、仅计新增、再调返 0', () async {
    await insertPending('a8-1', postedAt: 1000);
    const callId = 'amsg-a8_b0';
    await appDb.createTriageTargets(conv.id, 'amsg-a8', callId, ['a8-1']);
    final payloadA = <String, dynamic>{'messageId': 'a8-1', 'priority': 'green'};
    final existingId = triageProposalId(
        callId: callId,
        messageId: 'a8-1',
        tool: ToolNames.messageSetPriority,
        payload: payloadA);
    await appDb.insertProposal(ChangeProposal(
      id: existingId,
      conversationId: conv.id,
      batchId: 'amsg-a8',
      tool: ToolNames.messageSetPriority,
      summary: '手工预插',
      payload: payloadA,
      createdAt: 1,
    ));
    final taskPayload = <String, dynamic>{
      'title': '新任务',
      'kind': 'point',
      'priority': 'normal',
    };
    final newId = triageProposalId(
        callId: callId,
        messageId: 'a8-1',
        tool: ToolNames.taskCreate,
        payload: taskPayload);
    final list = [
      ChangeProposal(
        id: existingId,
        conversationId: conv.id,
        batchId: 'amsg-a8',
        tool: ToolNames.messageSetPriority,
        summary: '重复已有',
        payload: payloadA,
        createdAt: 2,
      ),
      ChangeProposal(
        id: existingId,
        conversationId: conv.id,
        batchId: 'amsg-a8',
        tool: ToolNames.messageSetPriority,
        summary: '重复已有 2',
        payload: payloadA,
        createdAt: 3,
      ),
      ChangeProposal(
        id: newId,
        conversationId: conv.id,
        batchId: 'amsg-a8',
        tool: ToolNames.taskCreate,
        summary: '新增任务提案',
        payload: taskPayload,
        createdAt: 4,
      ),
    ];
    final created = await appDb.completeTriageTarget(
        conv.id, callId, 'a8-1', list);
    expect(created, 1, reason: '只计实际新增（重复 ID 去重、已存在跳过）');
    var targets = await appDb.getTriageTargets(conv.id, callId);
    expect(targets.single.complete, isTrue);
    expect(targets.single.failure, isNull);
    final proposals = await appDb.getProposals();
    expect(proposals, hasLength(2));
    expect((await appDb.getProposalById(existingId))!.summary, '手工预插',
        reason: '已存在同 ID 提案不被覆盖');
    expect((await appDb.getProposalById(newId))!.summary, '新增任务提案');
    final again = await appDb.completeTriageTarget(
        conv.id, callId, 'a8-1', list);
    expect(again, 0);
    expect(await appDb.getProposals(), hasLength(2));
    targets = await appDb.getTriageTargets(conv.id, callId);
    expect(targets.single.complete, isTrue);
  });

  test('A9 retryOf 参数校验/未知批次/旧批保护；新键不落入旧序号前缀', () async {
    expect(InboxTriage.validateScope({'retryOf': ''}), isNotNull);
    expect(InboxTriage.validateScope({'retryOf': '   '}), isNotNull);
    expect(InboxTriage.validateScope({'retryOf': 'x' * 256}), isNull);
    expect(InboxTriage.validateScope({'retryOf': 'x' * 257}), isNotNull);
    expect(InboxTriage.validateScope({'retryOf': 'call', 'scope': {}}),
        isNotNull);
    expect(InboxTriage.validateScope({'retryOf': 'call'}), isNull);

    await insertPending('a9-1', postedAt: 1000);
    var calls = 0;
    triage.subCallOverride = (messages, _) async* {
      calls++;
      final got = _idsIn(messages.last.content);
      yield ChatTokenDelta(_evalJson(got));
      yield const ChatDone();
    };
    final unknown = await triage.run(
      conversationId: conv.id,
      batchId: 'amsg-a9-unknown',
      idPrefix: 'amsg-a9-unknown_b0',
      args: {'retryOf': 'no-such-call'},
    );
    expect(unknown, '本对话中没有可重试的分拣批次。');
    expect(calls, 0);
    expect(await db.query('assistant_triage_targets'), isEmpty);

    final oldProposal = ChangeProposal(
      id: 'amsg-a9-legacy_b0_t0',
      conversationId: conv.id,
      batchId: 'amsg-a9-legacy',
      tool: ToolNames.messageSetPriority,
      summary: '旧版子提案',
      payload: const {'messageId': 'a9-1', 'priority': 'green'},
      createdAt: 1,
    );
    await appDb.insertProposal(oldProposal);
    final legacy = await triage.run(
      conversationId: conv.id,
      batchId: 'amsg-a9-legacy',
      idPrefix: 'amsg-a9-legacy_b0',
      args: {
        'scope': {'status': 'pending', 'limit': 50}
      },
    );
    expect(legacy, contains('旧版分拣批次没有可恢复的进度'));
    expect(calls, 0);
    expect(await appDb.getTriageTargets(conv.id, 'amsg-a9-legacy_b0'),
        isEmpty);
    expect(await appDb.getProposals(), hasLength(1));
    final legacyRetry = await triage.run(
      conversationId: conv.id,
      batchId: 'amsg-a9-legacy-retry',
      idPrefix: 'amsg-a9-legacy-retry_b0',
      args: {'retryOf': 'amsg-a9-legacy_b0'},
    );
    expect(legacyRetry, '本对话中没有可重试的分拣批次。');

    final fresh = await triage.run(
      conversationId: conv.id,
      batchId: 'amsg-a9-new',
      idPrefix: 'amsg-a9-new_b0',
      args: {
        'scope': {'status': 'pending', 'limit': 50}
      },
    );
    expect(fresh, isNot(contains('旧版分拣批次')));
    final newOnes = (await appDb.getProposals())
        .where((p) => p.batchId == 'amsg-a9-new')
        .toList();
    expect(newOnes, isNotEmpty);
    expect(newOnes.every((p) => p.id.startsWith('amsg-a9-new_b0_m')), isTrue);
    expect(newOnes.any((p) => p.id.startsWith('amsg-a9-new_b0_t')), isFalse);
    expect(
        await appDb.hasLegacyTriageProposals(
            'amsg-a9-new', 'amsg-a9-new_b0'),
        isFalse);
  });

  test('A10 retryOf 忽略本轮 selected；新调用所选范围仍生效（B15 回归）', () async {
    final ids = [for (var i = 0; i < 6; i++) 'a10-$i'];
    await insertPendingRange(ids, basePostedAt: 1000);
    var calls = 0;
    final contents = <String>[];
    triage.subCallOverride = (messages, _) async* {
      calls++;
      final content = messages.last.content;
      contents.add(content);
      if (calls == 1) {
        yield const ChatError('模型挂了');
        return;
      }
      yield ChatTokenDelta(_evalJson(_idsIn(content)));
      yield const ChatDone();
    };
    await triage.run(
      conversationId: conv.id,
      batchId: 'amsg-a10',
      idPrefix: 'amsg-a10_b0',
      args: {
        'scope': {'status': 'pending', 'limit': 50}
      },
    );
    expect(calls, 1);
    await triage.run(
      conversationId: conv.id,
      batchId: 'amsg-a10-retry',
      idPrefix: 'amsg-a10-retry_b0',
      args: {'retryOf': 'amsg-a10_b0'},
      selectedMessageIds: const ['not-in-targets'],
    );
    expect(calls, 2);
    expect(_idsIn(contents.last).toSet(), ids.toSet(),
        reason: 'retryOf 忽略本回合 selected，补齐全部未完成目标');
    final firstTargets = await appDb.getTriageTargets(conv.id, 'amsg-a10_b0');
    expect(firstTargets.every((t) => t.complete && t.failure == null), isTrue);
    expect(await appDb.getProposals(), hasLength(6));

    await insertPending('a10-new-1', postedAt: 3001);
    await insertPending('a10-new-2', postedAt: 3002);
    await insertPending('a10-new-3', postedAt: 3003);
    await triage.run(
      conversationId: conv.id,
      batchId: 'amsg-a10-new',
      idPrefix: 'amsg-a10-new_b0',
      args: {
        'scope': {'status': 'pending', 'limit': 1}
      },
      selectedMessageIds: const ['a10-new-1', 'a10-new-2'],
    );
    expect(calls, 3);
    expect(_idsIn(contents.last).toSet(), {'a10-new-1', 'a10-new-2'});
    final newTargets =
        await appDb.getTriageTargets(conv.id, 'amsg-a10-new_b0');
    expect(newTargets.map((t) => t.messageId).toSet(),
        {'a10-new-1', 'a10-new-2'});
    final newProps = (await appDb.getProposals())
        .where((p) => p.batchId == 'amsg-a10-new')
        .toList();
    expect({for (final p in newProps) p.payload['messageId']},
        {'a10-new-1', 'a10-new-2'});
  });

  test('A11 表结构：dbVersion 20、v20 表列/主键/2 索引；migrateToV20 重复幂等', () async {
    expect(AppDatabase.dbVersion, 20);
    final cols = await db.rawQuery('PRAGMA table_info(assistant_triage_targets)');
    expect(cols.map((c) => c['name']).toList(), [
      'call_id',
      'conversation_id',
      'batch_id',
      'message_id',
      'position',
      'complete',
      'failure',
    ]);
    final pkNames = [
      for (final c in cols)
        if ((c['pk'] as int) > 0) c['name'] as String,
    ];
    expect(pkNames.toSet(), {'call_id', 'message_id'});
    expect(cols.singleWhere((c) => c['name'] == 'complete')['dflt_value'],
        '0');
    final indexes = await db.rawQuery(
        "PRAGMA index_list('assistant_triage_targets')");
    final indexNames = {for (final i in indexes) i['name'] as String};
    expect(indexNames, contains('idx_triage_targets_conversation'));
    expect(indexNames, contains('idx_triage_targets_batch'));
    final convIdx = await db.rawQuery(
        "PRAGMA index_info('idx_triage_targets_conversation')");
    expect(convIdx.map((c) => c['name']).toList(), ['conversation_id']);
    final batchIdx = await db.rawQuery(
        "PRAGMA index_info('idx_triage_targets_batch')");
    expect(batchIdx.map((c) => c['name']).toList(), ['batch_id']);
    await migrateToV20(db);
    await migrateToV20(db);
    expect((await db.rawQuery('PRAGMA table_info(assistant_triage_targets)')).length,
        7);
    final indexes2 = await db.rawQuery(
        "PRAGMA index_list('assistant_triage_targets')");
    expect(indexes2.length, indexes.length);
  });

  test('A-extra G6 解析错误专用分类：坏 JSON → 模型输出无法解析（不再靠文案前缀猜）', () async {
    expect(() => parseTriageEvalOutput(const [], '没有数组'),
        throwsA(isA<TriageParseException>()));
    await insertPending('a-extra-1', postedAt: 1000);
    triage.subCallOverride = (_, __) async* {
      yield const ChatTokenDelta('模型瞎说一通（无 JSON 数组）');
      yield const ChatDone();
    };
    await triage.run(
      conversationId: conv.id,
      batchId: 'amsg-a-extra',
      idPrefix: 'amsg-a-extra_b0',
      args: {
        'scope': {'status': 'pending', 'limit': 50}
      },
    );
    final target = (await appDb.getTriageTargets(conv.id, 'amsg-a-extra_b0')).single;
    expect(target.complete, isFalse);
    expect(target.failure, '模型输出无法解析');
    expect(await appDb.getProposals(), isEmpty);
    expect(
        triageProposalId(
            callId: 'c',
            messageId: 'm',
            tool: ToolNames.taskCreate,
            payload: const {'title': 't', 'kind': 'point', 'priority': 'normal', 'description': ''}),
        triageProposalId(
            callId: 'c',
            messageId: 'm',
            tool: ToolNames.taskCreate,
            payload: const {'title': 't', 'kind': 'point', 'priority': 'normal'}));
  });

  // =====================================================================
  // B. 阶段 B：崩溃/取消恢复（真实 AssistantService + 假主回合/子调用）
  // =====================================================================

  test('B12 重启确定性续跑：recoverTurns 只补未结论目标，回注 _b0_result，nextBlockIndex→1', () async {
    const msgId = 'a-q06-b12';
    const callId = 'a-q06-b12_b0';
    await insertStreamingAssistant(msgId);
    await putCheckpoint(msgId);
    final ids = ['b12-1', 'b12-2', 'b12-3', 'b12-4', 'b12-5'];
    await insertPendingRange(ids, basePostedAt: 1000);
    await appDb.createTriageTargets(conv.id, msgId, callId, ids);
    final p1Payload = <String, dynamic>{
      'messageId': 'b12-1',
      'priority': 'green',
    };
    final p1 = ChangeProposal(
      id: triageProposalId(
          callId: callId,
          messageId: 'b12-1',
          tool: ToolNames.messageSetPriority,
          payload: p1Payload),
      conversationId: conv.id,
      batchId: msgId,
      tool: ToolNames.messageSetPriority,
      summary: 'b12-1 的既有提案',
      payload: p1Payload,
      createdAt: 1,
    );
    expect(await appDb.completeTriageTarget(conv.id, callId, 'b12-1', [p1]), 1);
    expect(await appDb.completeTriageTarget(conv.id, callId, 'b12-2', const []), 0);
    final p3Payload = <String, dynamic>{
      'messageId': 'b12-3',
      'priority': 'green',
    };
    await appDb.insertProposal(ChangeProposal(
      id: triageProposalId(
          callId: callId,
          messageId: 'b12-3',
          tool: ToolNames.messageSetPriority,
          payload: p3Payload),
      conversationId: conv.id,
      batchId: msgId,
      tool: ToolNames.messageSetPriority,
      summary: '事务边界预插',
      payload: p3Payload,
      createdAt: 2,
    ));
    final before = await appDb.getTriageTargets(conv.id, callId);
    expect(
        {
          for (final t in before)
            if (!t.complete && t.failure == null) t.messageId,
        },
        {'b12-3', 'b12-4', 'b12-5'});

    var subCalls = 0;
    final subContents = <String>[];
    triage.subCallOverride = (messages, _) async* {
      subCalls++;
      final content = messages.last.content;
      subContents.add(content);
      yield ChatTokenDelta(_evalJson(_idsIn(content)));
      yield const ChatDone();
    };
    int? nextBlockAtChat;
    final fake = _Q06Client(
      [
        [const ChatTokenDelta('恢复后收尾'), const ChatDone()]
      ],
      onChat: () async {
        final cp = await appDb.getTurnCheckpoint(msgId);
        nextBlockAtChat = cp?.nextBlockIndex;
      },
    );
    service.client = fake;
    expect(await service.recoverTurns(), 1);
    final handle = service.turnOf(conv.id);
    expect(handle, isNotNull);
    await handle!.events.drain<void>();

    expect(subCalls, 1);
    expect(_idsIn(subContents.single).toSet(), {'b12-3', 'b12-4', 'b12-5'});
    expect(fake.chatCalls, 1);
    expect(nextBlockAtChat, 1, reason: '续跑 b0 后 nextBlockIndex 必须推进到 1，不回退');
    final after = await appDb.getTriageTargets(conv.id, callId);
    expect(after.every((t) => t.complete && t.failure == null), isTrue);
    final proposals = await appDb.getProposals();
    expect(proposals, hasLength(4));
    expect(proposals.map((p) => p.id).toSet(), hasLength(4));
    expect(
        {for (final p in proposals) p.payload['messageId']},
        {'b12-1', 'b12-3', 'b12-4', 'b12-5'});
    final perMessage = <String, int>{};
    for (final p in proposals) {
      final mid = p.payload['messageId'] as String;
      perMessage[mid] = (perMessage[mid] ?? 0) + 1;
    }
    expect(perMessage.values.every((v) => v == 1), isTrue,
        reason: '预插 b12-3 撞同键被跳过，无重复提案');
    final tool = await appDb.getChatMessageById('${msgId}_b0_result');
    expect(tool, isNotNull);
    expect(tool!.role, ChatRole.tool);
    expect(tool.content, startsWith('[inbox.triage]'));
    expect(
        fake.calls.single.any((m) =>
            m.role == ChatRole.tool && m.content.startsWith('[inbox.triage]')),
        isTrue,
        reason: '同一恢复回合的模型请求历史必须含确定性工具消息');
    expect(await appDb.getTurnCheckpoint(msgId), isNull);
    final assistant = await appDb.getChatMessageById(msgId);
    expect(assistant!.status, ChatMessageStatus.done);
  });

  test('B13 已知失败不自动重试：recoverTurns 只补 failure-null 目标；显式 retryOf 才重试', () async {
    const msgId = 'a-q06-b13';
    const callId = 'a-q06-b13_b0';
    await insertStreamingAssistant(msgId);
    await putCheckpoint(msgId);
    final ids = ['b13-1', 'b13-2', 'b13-3'];
    await insertPendingRange(ids, basePostedAt: 1000);
    await appDb.createTriageTargets(conv.id, msgId, callId, ids);
    await appDb.failTriageTarget(
        conv.id, callId, 'b13-1', '模型子调用失败（AiException）');
    await appDb.completeTriageTarget(conv.id, callId, 'b13-2', const []);

    var subCalls = 0;
    final subContents = <String>[];
    triage.subCallOverride = (messages, _) async* {
      subCalls++;
      final content = messages.last.content;
      subContents.add(content);
      yield ChatTokenDelta(_evalJson(_idsIn(content)));
      yield const ChatDone();
    };
    service.client = _Q06Client(
      [
        [const ChatTokenDelta('恢复完成'), const ChatDone()]
      ],
    );
    expect(await service.recoverTurns(), 1);
    final handle = service.turnOf(conv.id);
    expect(handle, isNotNull);
    await handle!.events.drain<void>();

    expect(subCalls, 1);
    expect(_idsIn(subContents.single).toSet(), {'b13-3'});
    var targets = await appDb.getTriageTargets(conv.id, callId);
    final failed = targets.singleWhere((t) => t.messageId == 'b13-1');
    expect(failed.complete, isFalse);
    expect(failed.failure, '模型子调用失败（AiException）',
        reason: 'failure!=NULL 的目标不自动重试且原因保持');
    expect(targets.singleWhere((t) => t.messageId == 'b13-2').complete, isTrue);
    expect(targets.singleWhere((t) => t.messageId == 'b13-3').complete, isTrue);
    expect(await appDb.getProposals(), hasLength(1));

    final beforeRetryCalls = subCalls;
    await triage.run(
      conversationId: conv.id,
      batchId: 'retry-b13',
      idPrefix: 'retry-b13_b0',
      args: {'retryOf': callId},
    );
    expect(subCalls, beforeRetryCalls + 1);
    expect(_idsIn(subContents.last).toSet(), {'b13-1'},
        reason: '显式 retryOf 只重试原失败目标');
    targets = await appDb.getTriageTargets(conv.id, callId);
    expect(targets.every((t) => t.complete && t.failure == null), isTrue);
    expect(await appDb.getProposals(), hasLength(2));
  });

  test('B14 恢复幂等：全部 complete 后 resume/再 recoverTurns → 0 子调用、0 新提案', () async {
    const msgId = 'a-q06-b14';
    const callId = 'a-q06-b14_b0';
    await insertStreamingAssistant(msgId);
    await putCheckpoint(msgId);
    final ids = ['b14-1', 'b14-2', 'b14-3'];
    await insertPendingRange(ids, basePostedAt: 1000);
    await appDb.createTriageTargets(conv.id, msgId, callId, ids);
    for (var i = 0; i < ids.length; i++) {
      final payload = <String, dynamic>{
        'messageId': ids[i],
        'priority': 'green',
      };
      final created = await appDb.completeTriageTarget(conv.id, callId, ids[i], [
        ChangeProposal(
          id: triageProposalId(
              callId: callId,
              messageId: ids[i],
              tool: ToolNames.messageSetPriority,
              payload: payload),
          conversationId: conv.id,
          batchId: msgId,
          tool: ToolNames.messageSetPriority,
          summary: '已完成 ${ids[i]}',
          payload: payload,
          createdAt: i + 1,
        ),
      ]);
      expect(created, 1);
    }
    final proposalsBefore = await appDb.getProposals();
    expect(proposalsBefore, hasLength(3));
    expect(
        await triage.resumeInterruptedForBatch(
            conversationId: conv.id, assistantMessageId: msgId),
        isEmpty);

    var subCalls = 0;
    triage.subCallOverride = (messages, _) async* {
      subCalls++;
      yield ChatTokenDelta(_evalJson(_idsIn(messages.last.content)));
      yield const ChatDone();
    };
    final fake = _Q06Client(
      [
        [const ChatTokenDelta('无待恢复'), const ChatDone()]
      ],
    );
    service.client = fake;
    expect(await service.recoverTurns(), 1);
    final handle = service.turnOf(conv.id);
    expect(handle, isNotNull);
    await handle!.events.drain<void>();
    expect(subCalls, 0);
    expect(fake.chatCalls, 1);
    expect(await appDb.getProposals(), hasLength(3));
    expect((await appDb.getProposals()).map((p) => p.id).toSet(),
        proposalsBefore.map((p) => p.id).toSet());
    expect(
        await triage.resumeInterruptedForBatch(
            conversationId: conv.id, assistantMessageId: msgId),
        isEmpty);
    expect(await service.recoverTurns(), 0);
    expect(subCalls, 0);
    expect(await appDb.getProposals(), hasLength(3));
  });

  test('B15 取消透传：第 2 批等待时 cancelTurn → 丢弃当前批、不写 failure/提案、保留第 1 批；retryOf 补齐', () async {
    final ids = [for (var i = 0; i < 25; i++) 'b15-$i'];
    await insertPendingRange(ids, basePostedAt: 1000);
    final secondStarted = Completer<void>();
    final releaseSecond = Completer<void>();
    var subCalls = 0;
    triage.subCallOverride = (messages, _) async* {
      subCalls++;
      final got = _idsIn(messages.last.content);
      if (subCalls == 2) {
        if (!secondStarted.isCompleted) secondStarted.complete();
        await releaseSecond.future;
      }
      yield ChatTokenDelta(_evalJson(got));
      yield const ChatDone();
    };
    final main = _Q06Client(
      [
        [const ChatTokenDelta(_triageBlock), const ChatDone()]
      ],
    );
    service.client = main;
    final handle = service.startTurn(conversation: conv, text: '分拣后取消');
    await secondStarted.future.timeout(const Duration(seconds: 10));
    expect(handle.cancelledByUser, isFalse);
    service.cancelTurn(conv.id);
    expect(handle.cancelledByUser, isTrue);
    releaseSecond.complete();
    await handle.events.drain<void>().timeout(const Duration(seconds: 10));
    expect(subCalls, 2, reason: '第 2 批已在途；取消后第 3 批不得再发起');

    final messages = await appDb.getChatMessages(conv.id);
    final assistant =
        messages.firstWhere((m) => m.role == ChatRole.assistant);
    final callId = '${assistant.id}_b0';
    final targets = await appDb.getTriageTargets(conv.id, callId);
    expect(targets, hasLength(25));
    final completed = targets.where((t) => t.complete).toList();
    final incomplete = targets.where((t) => !t.complete).toList();
    expect(completed, hasLength(10), reason: '取消前第 1 批已提交：保留');
    expect(incomplete, hasLength(15), reason: '取消后第 2 批成功结果也必须丢弃');
    expect(incomplete.every((t) => t.failure == null), isTrue,
        reason: '取消不是失败：不得写 failure/complete');
    final proposalsAfterCancel = await appDb.getProposals();
    expect(proposalsAfterCancel, hasLength(10));
    expect(
        {for (final p in proposalsAfterCancel) p.payload['messageId']},
        {for (final t in completed) t.messageId});
    expect(
        (await appDb.getMessages(status: MessageStatus.pending, limit: 100))
            .length,
        25);
    final tool = await appDb.getChatMessageById('${assistant.id}_b0_result');
    expect(tool, isNotNull);
    expect(tool!.content, contains('已取消'));
    expect(tool.content, contains('retryOf'));

    final retryCallsBefore = subCalls;
    triage.subCallOverride = (messages, _) async* {
      subCalls++;
      yield ChatTokenDelta(_evalJson(_idsIn(messages.last.content)));
      yield const ChatDone();
    };
    await triage.run(
      conversationId: conv.id,
      batchId: 'retry-b15',
      idPrefix: 'retry-b15_b0',
      args: {'retryOf': callId},
    );
    expect(subCalls, retryCallsBefore + 2,
        reason: '剩余 15 条按 10+5 两批补齐');
    final all = await appDb.getTriageTargets(conv.id, callId);
    expect(all.every((t) => t.complete && t.failure == null), isTrue);
    final proposalsAfterRetry = await appDb.getProposals();
    expect(proposalsAfterRetry, hasLength(25));
    expect(proposalsAfterRetry.map((p) => p.id).toSet(), hasLength(25));
    expect(
        {for (final p in proposalsAfterRetry) p.payload['messageId']},
        ids.toSet());
  });

  test('B16 撤回/截断：assistant_triage_targets 删除、pending 提案 rejected；retryOf 无批次', () async {
    await insertPendingRange(['b16-1', 'b16-2'], basePostedAt: 1000);
    var subCalls = 0;
    triage.subCallOverride = (messages, _) async* {
      subCalls++;
      yield ChatTokenDelta(_evalJson(_idsIn(messages.last.content)));
      yield const ChatDone();
    };
    service.client = _Q06Client(
      [
        [const ChatTokenDelta(_triageBlock), const ChatDone()],
        [const ChatTokenDelta('收尾纯文本'), const ChatDone()],
      ],
    );
    final handle = service.startTurn(conversation: conv, text: '分拣后撤回');
    await handle.events.drain<void>();
    final messages = await appDb.getChatMessages(conv.id);
    final user = messages.firstWhere((m) => m.role == ChatRole.user);
    final assistant =
        messages.firstWhere((m) => m.role == ChatRole.assistant);
    final callId = '${assistant.id}_b0';
    expect(await appDb.getTriageTargets(conv.id, callId), hasLength(2));
    expect(await appDb.getProposals(), hasLength(2));
    expect(subCalls, 1);

    await service.recallUserMessage(conv, user.id);
    expect(await appDb.getTriageTargets(conv.id, callId), isEmpty);
    final proposals = await appDb.getProposals();
    expect(proposals, hasLength(2));
    expect(proposals.every((p) => p.status == 'rejected'), isTrue);
    expect(await appDb.getChatMessages(conv.id), isEmpty);
    expect(
        (await appDb.getMessages(status: MessageStatus.pending, limit: 50))
            .length,
        2);

    final callsBefore = subCalls;
    final retry = await triage.run(
      conversationId: conv.id,
      batchId: assistant.id,
      idPrefix: callId,
      args: {'retryOf': callId},
    );
    expect(retry, '本对话中没有可重试的分拣批次。');
    expect(subCalls, callsBefore);
    expect(await appDb.getTriageTargets(conv.id, callId), isEmpty);
  });

}
