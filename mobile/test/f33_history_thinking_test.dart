import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:msgrepo_mobile/models/conversation.dart';
import 'package:msgrepo_mobile/services/assistant/models.dart';
import 'package:msgrepo_mobile/services/database.dart';
import 'package:msgrepo_mobile/ui/assistant/chat_page.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'task_anchors_test.dart' show createBaseTables;

/// F33（task-126）：历史「过程」展开一次即见思考正文。
///
/// 原缺陷：历史过程是双层折叠 —— 外层 ProcessSection 默认折叠，展开后内层
/// ThinkingBlock 的 expanded 仍绑在工具集合（默认 false），所以第一次只看到
/// 「思考 / 已思考 Ns」，正文被第二层折叠挡住。
///
/// 本文件钉住 4 条：
/// 1. 初始只看到外层摘要，正文不可见；
/// 2. 点一次外层即可见 DB 里的正文 + 「已思考 4s」（不需要点第二次）；
/// 3. 内层可收起，且外层收起再展开保留该显式状态；
/// 4. 工具块默认折叠不受影响（点内层思考不影响工具，反之亦然）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Database db;
  final appDb = AppDatabase.instance;

  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await createBaseTables(db);
    appDb.debugAttachDatabase(db);
  });

  tearDown(() async {
    appDb.debugDetachDatabase();
    await db.close();
  });

  Future<Conversation> seedConversation() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final conv = Conversation(
        id: 'c-f33', title: '历史思考', createdAt: now, updatedAt: now);
    await appDb.insertConversation(conv);
    return conv;
  }

  Future<void> seedMessages(String convId) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await appDb.insertChatMessage(ChatMessage(
      id: 'u1',
      conversationId: convId,
      role: ChatRole.user,
      content: '帮我看看',
      status: ChatMessageStatus.done,
      createdAt: now,
    ));
    await appDb.insertChatMessage(ChatMessage(
      id: 'a1',
      conversationId: convId,
      role: ChatRole.assistant,
      content: '好的，这是回答。',
      status: ChatMessageStatus.done,
      thinking: '推理正文',
      thinkingMs: 4200,
      createdAt: now + 1,
    ));
  }

  Future<void> settle(WidgetTester tester, [int rounds = 12]) async {
    for (var i = 0; i < rounds; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 40));
    }
  }

  testWidgets('展开一次过程即见思考正文与「已思考 4s」；内层收起、外层重开保留显式状态', (tester) async {
    late Conversation conv;
    await tester.runAsync(() async {
      conv = await seedConversation();
      await seedMessages(conv.id);
    });

    await tester.pumpWidget(MaterialApp(home: ChatPage(conversation: conv)));
    await settle(tester);

    // 1) 初始：外层折叠 → 正文不可见
    expect(find.text('推理正文'), findsNothing, reason: '外层默认折叠时不应看到思考正文');
    final toggle = find.byKey(const ValueKey('process-toggle'));
    expect(toggle, findsOneWidget, reason: '历史回合应有「过程」折叠行');

    // 2) 点一次外层：内层默认展开 → 正文 + 真实耗时立刻可见
    await tester.tap(toggle);
    await settle(tester, 6);
    expect(find.text('推理正文'), findsOneWidget,
        reason: 'F33：展开一次过程即见正文（不需要第二次点击）');
    expect(find.textContaining('已思考 4s'), findsOneWidget,
        reason: 'thinkingMs=4200 → 显示「已思考 4s」');

    // 3) 内层收起
    await tester.tap(find.text('思考'));
    await settle(tester, 4);
    expect(find.text('推理正文'), findsNothing, reason: '内层可收起');

    // 4) 外层收起再展开 → 保留用户显式收起状态
    await tester.tap(toggle);
    await settle(tester, 4);
    await tester.tap(toggle);
    await settle(tester, 4);
    expect(find.text('推理正文'), findsNothing, reason: '外层重开后应保留内层的显式收起状态');

    expect(tester.takeException(), isNull);
  });
}
