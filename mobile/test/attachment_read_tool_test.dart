import 'package:flutter_test/flutter_test.dart';
import 'package:msgrepo_mobile/services/assistant/attachment_expansion.dart';
import 'package:msgrepo_mobile/services/assistant/models.dart';
import 'package:msgrepo_mobile/services/assistant/proposal_executor.dart';
import 'package:msgrepo_mobile/services/assistant/proposal_service.dart';
import 'package:msgrepo_mobile/services/assistant/tool_parser.dart';
import 'package:msgrepo_mobile/services/database.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'task_anchors_test.dart' show createBaseTables, insertMessage;

/// 2026-12（用户定稿③）：附件主动访问工具 attachment.read + 历史附件引用声明。
///
/// 背景：此前历史消息的附件只随当轮请求展开一次，下一轮就被静默丢弃
/// （「附件只保留了一轮」）。现在历史消息带「[附件] type「名字」(id=…)」
/// 声明行，模型随时用 attachment.read 主动读取，不再被动灌输。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Database db;
  final appDb = AppDatabase.instance;
  final service = ProposalService.instance;
  final executor = ProposalExecutor.instance;

  ParsedToolBlock block(String tool, Map<String, dynamic> args) =>
      ParsedToolBlock(index: 0, tool: tool, args: args, raw: '{}');

  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    // createBaseTables 已含 files 表（v8）
    await createBaseTables(db);
    appDb.debugAttachDatabase(db);
    await db.insert('notes', {
      'id': 'n1',
      'chapter_id': 'c1',
      'title': '会议纪要',
      'content': '周一同步：Q4 目标',
      'created_at': 1,
      'updated_at': 1,
    });
    await insertMessage(db, 'm1', '快递到了记得拿');
    await db.insert('files', {
      'id': 'f-img',
      'name': '截图.png',
      'mime_type': 'image/png',
      'size': 100,
      'local_path': '/nonexistent/截图.png',
      'source': 'test',
      'created_at': 1,
    });
  });

  tearDown(() async {
    appDb.debugDetachDatabase();
    await db.close();
  });

  group('attachment.read 校验', () {
    Future<ProposalOutcome> h(Map<String, dynamic> args) =>
        service.handleToolBlock(
            conversationId: 'conv-1',
            batchId: 'b1',
            block: block('attachment.read', args));

    test('type 非法 / 缺 id / 目标不存在 → 校验失败', () async {
      expect(await h({'type': 'chapter', 'id': 'x'}),
          isA<ProposalValidationFailure>());
      expect(await h({'type': 'note'}), isA<ProposalValidationFailure>());
      final missing = await h({'type': 'note', 'id': 'ghost'});
      expect(missing, isA<ProposalValidationFailure>());
      expect((missing as ProposalValidationFailure).reason, contains('不存在'));
    });

    test('合法调用直接执行（只读免审批），不落提案', () async {
      final outcome = await h({'type': 'note', 'id': 'n1'});
      expect(outcome, isA<ReadToolResult>());
      expect(await appDb.proposalsForConversation('conv-1'), isEmpty);
    });
  });

  group('attachment.read 执行', () {
    test('笔记附件：返回标题 + 正文', () async {
      final text = await executor
          .executeReadTool('attachment.read', {'type': 'note', 'id': 'n1'});
      expect(text, contains('会议纪要'));
      expect(text, contains('Q4 目标'));
    });

    test('消息附件：返回标题 + 正文', () async {
      final text = await executor
          .executeReadTool('attachment.read', {'type': 'message', 'id': 'm1'});
      expect(text, contains('快递到了记得拿'));
    });

    test('图片附件：文本通道给说明（图像由回合层内联进下一轮请求）', () async {
      final text = await executor.executeReadTool(
          'attachment.read', {'type': 'file', 'id': 'f-img'});
      expect(text, contains('截图.png'));
      expect(text, contains('图像内容将随下一轮请求'));
    });
  });

  group('历史附件引用声明', () {
    test('无附件：正文原样', () {
      expect(historyContentWithAttachmentDecls('你好', const []), '你好');
      expect(historyContentWithAttachmentDecls('', const []), '');
    });

    test('有附件：正文后追加声明行（type+名字+id+读取提示）', () {
      final out = historyContentWithAttachmentDecls('看看这个', [
        (type: 'note', id: 'n1', name: '会议纪要'),
        (type: 'file', id: 'f-img', name: '截图.png'),
      ]);
      expect(out, startsWith('看看这个\n[附件] '));
      expect(out, contains('note「会议纪要」(type=note, id=n1)'));
      expect(out, contains('file「截图.png」(type=file, id=f-img)'));
      expect(out, contains('attachment.read'));
    });

    test('空正文（纯附件消息）：只剩声明行，不再被历史构建丢弃', () {
      final out = historyContentWithAttachmentDecls('', [
        (type: 'file', id: 'f-img', name: '截图.png'),
      ]);
      expect(out, startsWith('[附件] '));
      expect(out, isNotEmpty);
    });

    test('attachmentDisplayNames：解析名字，已删除的跳过', () async {
      final names = await attachmentDisplayNames(appDb, const [
        ChatAttachment(type: 'note', id: 'n1'),
        ChatAttachment(type: 'message', id: 'm1'),
        ChatAttachment(type: 'file', id: 'f-img'),
        ChatAttachment(type: 'note', id: 'ghost'),
      ]);
      expect(names.map((d) => d.name), ['会议纪要', '标题m1', '截图.png']);
    });
  });
}
