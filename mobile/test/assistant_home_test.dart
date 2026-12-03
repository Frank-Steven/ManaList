import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:msgrepo_mobile/models/conversation.dart';
import 'package:msgrepo_mobile/services/assistant/assistant_client.dart';
import 'package:msgrepo_mobile/services/assistant/assistant_service.dart';
import 'package:msgrepo_mobile/services/assistant/models.dart';
import 'package:msgrepo_mobile/services/database.dart';
import 'package:msgrepo_mobile/ui/assistant/assistant_home_page.dart';
import 'package:msgrepo_mobile/ui/assistant/conversations_page.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'task_anchors_test.dart' show createBaseTables;

/// ux-improvements §5.1/§5.2 验收（2026-12）：
/// - 助理主页 = 对话页（空草稿开局），列表降级为 Drawer；
/// - 空草稿不落库（§5.2）：不打字不建库行，首发才落库；
/// - Drawer 选中切换对话、新建回到草稿。
class _IdleClient extends AssistantClient {
  _IdleClient() : super.independent();

  @override
  Stream<ChatEvent> chat({
    required String conversationId,
    required List<ChatMessageModel> messages,
    List<ChatAttachment> attachments = const [],
    String? modelConfigId,
    String? reasoning,
  }) async* {}

  @override
  void cancelActive() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Database db;
  final appDb = AppDatabase.instance;
  final service = AssistantService.instance;
  late AssistantClient realClient;

  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await createBaseTables(db);
    appDb.debugAttachDatabase(db);
    realClient = service.client;
    service.client = _IdleClient();
  });

  tearDown(() async {
    service.client = realClient;
    service.debugReset();
    ConversationsPageState.debugLoaderOverride = null;
    appDb.debugDetachDatabase();
    await db.close();
  });

  Future<void> settle(WidgetTester tester, [int rounds = 8]) async {
    for (var i = 0; i < rounds; i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump(const Duration(milliseconds: 25));
    }
    // 泵过骨架屏 500ms 延迟定时器（skeleton_list._delay），
    // 否则测试结束时报「A Timer is still pending」。
    await tester.pump(const Duration(milliseconds: 600));
  }

  /// fake_async 区内不能直接 await 真异步 DB（会死锁），走 runAsync。
  Future<List<Conversation>> readConversations(WidgetTester tester) async =>
      (await tester.runAsync(() => appDb.getConversations())) ??
      <Conversation>[];

  void stubList(List<Conversation> conversations) {
    ConversationsPageState.debugLoaderOverride =
        () async => ConversationsLoadResult(conversations: conversations);
  }

  testWidgets('开局是空草稿对话且不落库（§5.2）', (tester) async {
    stubList(const []);
    await tester.pumpWidget(const MaterialApp(home: AssistantHomePage()));
    await settle(tester);

    // 主页直接是对话页（空态引导语），不再是「对话列表」
    expect(find.text('有什么可以帮你？'), findsOneWidget);
    // 内存草稿不产生 DB 行
    expect(await readConversations(tester), isEmpty);
  });

  testWidgets('Drawer 列表选中即切换对话；新建回到草稿（§5.1）', (tester) async {
    const conv = Conversation(
      id: 'c1',
      title: '周报整理',
      createdAt: 1000,
      updatedAt: 1000,
    );
    await tester.runAsync(() => appDb.insertConversation(conv));
    stubList([conv]);
    await tester.pumpWidget(const MaterialApp(home: AssistantHomePage()));
    await settle(tester);
    expect(find.text('新对话'), findsOneWidget); // AppBar 标题 = 草稿

    // 打开 Drawer（ChatAppBar 的自动汉堡）→ 列表里有「周报整理」
    await tester.tap(find.byIcon(Icons.menu));
    await settle(tester);
    expect(find.text('周报整理'), findsOneWidget);

    // 选中 → Drawer 关闭，标题切换
    await tester.tap(find.text('周报整理'));
    await settle(tester);
    expect(find.text('周报整理'), findsOneWidget);
    expect(find.text('新对话'), findsNothing);

    // 抽屉里「新建对话」→ 回到空草稿；库里仍只有 1 行（草稿不落库）
    await tester.tap(find.byIcon(Icons.menu));
    await settle(tester);
    await tester.tap(find.byIcon(Icons.add_comment_outlined));
    await settle(tester);
    expect(find.text('新对话'), findsOneWidget);
    expect((await readConversations(tester)).length, 1);
  });

  test('内存草稿首个回合才落库（§5.2 ensureConversationPersisted）', () async {
    final draft = service.newConversationDraft();
    expect(await appDb.getConversations(), isEmpty);

    service.startTurn(conversation: draft, text: '帮我整理一下收件箱');
    // startTurn 的 _runTurn 是后台 unawaited，等落库发生
    for (var i = 0; i < 40; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
      if ((await appDb.getConversations()).isNotEmpty) break;
    }
    final saved = await appDb.getConversations();
    expect(saved.length, 1);
    expect(saved.first.title, '帮我整理一下收件箱'); // 首条消息派生标题
    service.debugReset();
  });
}
