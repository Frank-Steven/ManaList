import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:msgrepo_mobile/models/conversation.dart';
import 'package:msgrepo_mobile/services/assistant/models.dart';
import 'package:msgrepo_mobile/services/database.dart';
import 'package:msgrepo_mobile/ui/assistant/widgets/proposal_card.dart';
import 'package:msgrepo_mobile/ui/assistant/widgets/proposal_detail_sheet.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'task_anchors_test.dart' show createBaseTables;

ChangeProposal _p({
  String status = ProposalStatus.pending,
  Map<String, dynamic>? payload,
  String id = 'p-detail',
  String summary = '创建任务：周五前提交季度复盘材料',
  String tool = 'task.create',
  String? conversationId = 'conv-1',
  int? resolvedAt,
  int? createdAt,
}) =>
    ChangeProposal(
      id: id,
      conversationId: conversationId,
      batchId: 'batch-1',
      tool: tool,
      summary: summary,
      payload: payload ?? const {'title': '交周报', 'kind': 'point'},
      status: status,
      createdAt: createdAt ?? DateTime(2026, 12, 29, 18, 30).millisecondsSinceEpoch,
      resolvedAt: resolvedAt,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Database db;
  final appDb = AppDatabase.instance;

  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await createBaseTables(db);
    appDb.debugAttachDatabase(db);
    final now = DateTime.now().millisecondsSinceEpoch;
    await appDb.insertConversation(
        Conversation(id: 'conv-1', title: '测试对话', createdAt: now, updatedAt: now));
  });

  tearDown(() async {
    appDb.debugDetachDatabase();
    await db.close();
  });

  Future<void> insertResult(String proposalId, String content) async {
    await appDb.insertChatMessage(ChatMessage(
      id: '${proposalId}_result',
      conversationId: 'conv-1',
      role: ChatRole.tool,
      content: content,
      status: ChatMessageStatus.done,
      createdAt: DateTime.now().millisecondsSinceEpoch,
    ));
  }

  Future<void> pumpHost(
    WidgetTester tester,
    ChangeProposal p, {
    String sourceTitle = '测试对话',
    double textScale = 1.0,
    Brightness brightness = Brightness.light,
  }) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(360, 800);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(
          colorScheme: ColorScheme.fromSeed(
              seedColor: Colors.indigo, brightness: brightness)),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: Scaffold(
        body: Builder(
          builder: (context) => Center(
            child: FilledButton(
              onPressed: () => showProposalDetail(
                context,
                proposal: p,
                sourceTitle: sourceTitle,
              ),
              child: const Text('打开详情'),
            ),
          ),
        ),
      ),
    ));
    await tester.pump();
  }

  Future<void> openDetail(
    WidgetTester tester,
    ChangeProposal p, {
    String sourceTitle = '测试对话',
    double textScale = 1.0,
    Brightness brightness = Brightness.light,
  }) async {
    await pumpHost(tester, p,
        sourceTitle: sourceTitle,
        textScale: textScale,
        brightness: brightness);
    await tester.tap(find.text('打开详情'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump(const Duration(milliseconds: 350));
  }

  Future<void> closeByButton(WidgetTester tester) async {
    await tester.tap(find.byTooltip('关闭'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  List<String> selectableTexts(WidgetTester tester) => [
        for (final w in tester.widgetList<SelectableText>(find.byType(SelectableText)))
          w.data ?? '',
      ];

  // =================================================================
  // 纯函数：格式化 / 字段筛选 / 技术键
  // =================================================================

  test('纯函数：业务字段排除 base/_ 前缀（含 _undo/_hidden）且保持顺序，>4 个字段全量', () {
    final payload = <String, dynamic>{
      'title': 'T',
      'description': 'D',
      'kind': 'point',
      'startAt': 1,
      'endAt': 2,
      'priority': 'normal',
      'dependsOn': ['a', 'b'],
      'base': {'v': 1},
      '_undo': {'u': 1},
      '_hidden': true,
    };
    final fields = businessPayloadEntries(payload);
    expect(fields.map((e) => e.key).toList(),
        ['title', 'description', 'kind', 'startAt', 'endAt', 'priority', 'dependsOn']);
    expect(fields, hasLength(7));
    expect(fields.map((e) => e.value).toList(),
        ['T', 'D', 'point', 1, 2, 'normal', ['a', 'b']]);
  });

  test('纯函数：技术 keys 包含 base/_undo/其它 _ 键；tag 与块标题正确', () {
    final payload = <String, dynamic>{
      'title': 'T',
      'base': {'v': 1},
      '_undo': {'u': 1},
      '_hidden': true,
    };
    expect(techPayloadKeys(payload), ['base', '_undo', '_hidden']);
    expect(proposalTechTag(const []), '无 base / _undo');
    expect(proposalTechTag(const ['base', '_undo']), '含 base、_undo');
    expect(proposalTechTag(const ['_hidden']), '含 _hidden');
    expect(proposalTechBlockTitle('base'), 'base（版本快照）');
    expect(proposalTechBlockTitle('_undo'), '_undo（撤销快照）');
    expect(proposalTechBlockTitle('_hidden'), '_hidden');
    expect(proposalTechTag(techPayloadKeys(const {'title': 'T'})), '无 base / _undo');
  });

  test('纯函数：时间戳/字段值（毫秒时间键、字符串时间、JSON、bool/null、换行原文）', () {
    final ms = DateTime(2026, 12, 29, 18, 30).millisecondsSinceEpoch;
    expect(formatProposalTimestamp(ms), '2026-12-29 18:30');
    expect(formatProposalFieldValue('startAt', ms), '2026-12-29 18:30');
    expect(formatProposalFieldValue('startAt', '2026-12-30T18:00'),
        '2026-12-30T18:00', reason: '字符串时间原样显示，不误当毫秒');
    expect(formatProposalFieldValue('description', '第一行\n\n第三行'),
        '第一行\n\n第三行', reason: '保留多段换行');
    expect(formatProposalFieldValue('priority', 'important'), 'important');
    expect(formatProposalFieldValue('done', true), 'true');
    expect(formatProposalFieldValue('done', false), 'false');
    expect(formatProposalFieldValue('description', null), 'null');
    expect(formatPrettyProposalJson({'a': 1, 'b': [1, 2]}),
        '{\n  "a": 1,\n  "b": [\n    1,\n    2\n  ]\n}');
    expect(formatProposalFieldValue('meta', {'a': 1}),
        '{\n  "a": 1\n}');
    expect(formatProposalFieldValue('tags', ['a', 'b']),
        '[\n  "a",\n  "b"\n]');
  });

  test('纯函数：字段中文 hint（命中已知键，未知键不补）', () {
    expect(kProposalFieldHints['title'], '标题');
    expect(kProposalFieldHints['messageId'], '消息 ID');
    expect(kProposalFieldHints['dependsOn'], '依赖任务');
    expect(kProposalFieldHints['checklist'], '清单');
    expect(kProposalFieldHints.containsKey('customField'), isFalse);
    expect(kProposalFieldHints.containsKey('base'), isFalse);
    expect(kProposalFieldHints.containsKey('_undo'), isFalse);
  });

  // =================================================================
  // Widget：详情内容
  // =================================================================

  testWidgets('详情：pending 完整字段（7+、172 字多段、Map/List JSON），无结果区无操作按钮',
      (tester) async {
    await tester.runAsync(() async {
      const longDescription = '这是一段很长的描述，用来验证详情中完整换行显示，不截断、不省略。'
          '第一段说明任务背景与交付要求，第二段补充相关联系人与提交方式。'
          '请务必在周五之前完成季度复盘材料并提交给负责人，同时抄送项目组所有成员。'
          '如遇问题请提前沟通，不要拖到最后一天。这里继续补充文字以达到超过一百七十二个字的目标，'
          '让卡片预览会截断但详情要完整展示。';
      expect(longDescription.length, greaterThan(100));
      final payload = <String, dynamic>{
        'title': '提交季度复盘材料',
        'description': longDescription,
        'kind': 'range',
        'startAt': DateTime(2026, 12, 30, 9).millisecondsSinceEpoch,
        'endAt': DateTime(2026, 12, 31, 18).millisecondsSinceEpoch,
        'priority': 'important',
        'dependsOn': ['task-a', 'task-b'],
        'remindKind': 'notification',
        'tags': {'团队': '产品', '季度': 'Q4'},
        'base': {'v': 2, 'actor': 'ai'},
        '_undo': {'snapshot': true},
        '_hidden': '内部字段',
      };
      final p = _p(
        payload: payload,
        summary: '创建任务：周五前提交季度复盘材料（完整标题不截断）',
        createdAt: DateTime(2026, 12, 29, 18, 30).millisecondsSinceEpoch,
      );
      await openDetail(tester, p);
      expect(find.byType(ProposalDetailSheet), findsOneWidget);
      expect(find.text('任务 · task.create'), findsOneWidget);
      expect(find.textContaining('完整标题不截断'), findsWidgets);
      expect(find.text('待审批'), findsOneWidget);
      expect(find.text('来源'), findsOneWidget);
      expect(find.text('测试对话'), findsOneWidget);
      expect(find.text('创建'), findsOneWidget);
      expect(find.text(formatProposalTimestamp(p.createdAt)), findsOneWidget);
      expect(find.text('处理结果'), findsNothing,
          reason: 'pending 无结果，不得出现空标题');
      expect(find.text('提案内容（9 个字段）'), findsOneWidget);
      expect(find.text('title'), findsOneWidget);
      expect(find.text('标题'), findsOneWidget);
      expect(find.text('description'), findsOneWidget);
      expect(find.text('描述'), findsOneWidget);
      expect(find.text('startAt'), findsOneWidget);
      expect(find.text('开始'), findsOneWidget);
      expect(find.text('endAt'), findsOneWidget);
      expect(find.text('结束'), findsOneWidget);
      expect(find.text('dependsOn'), findsOneWidget);
      expect(find.text('依赖任务'), findsOneWidget);
      expect(find.text('tags'), findsOneWidget);
      expect(find.text('标签'), findsOneWidget);
      expect(find.text('bug'), findsNothing); // 未知键不补文案，但下面仍应有值
      final texts = selectableTexts(tester);
      final startMs = payload['startAt'] as int;
      final endMs = payload['endAt'] as int;
      expect(texts.any((t) => t.contains(formatProposalTimestamp(startMs))), isTrue,
          reason: '毫秒时间键格式化显示');
      expect(find.text('$startMs'), findsOneWidget, reason: '毫秒时间原值小字保留');
      expect(texts.any((t) => t.contains(formatProposalTimestamp(endMs))), isTrue);
      expect(find.text('$endMs'), findsOneWidget);
      expect(texts.any((t) => t.contains(longDescription)), isTrue,
          reason: '长描述全文（SelectableText）必须完整存在');
      expect(texts.any((t) => t.contains('task-a') && t.contains('task-b')), isTrue,
          reason: 'List 字段 pretty JSON');
      expect(texts.any((t) => t.contains('产品') && t.contains('Q4')), isTrue,
          reason: 'Map 字段 pretty JSON');
      expect(find.text('base'), findsNothing);
      expect(find.text('_undo'), findsNothing);
      expect(find.text('_hidden'), findsNothing);
      expect(texts.any((t) => t.contains('"base":')), isFalse);
      expect(texts.any((t) => t.contains('"_undo":')), isFalse);
      expect(find.text('通过'), findsNothing);
      expect(find.text('拒绝'), findsNothing);
      expect(find.text('撤销'), findsNothing);
      expect(find.text('重新提交'), findsNothing);
      expect(find.text('原始 payload / 技术信息'), findsOneWidget);
      expect(find.text('含 base、_undo、_hidden'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('详情：技术区默认折叠→展开显示 ID/状态原文/各内部块/完整 payload，再收起',
      (tester) async {
    await tester.runAsync(() async {
      final p = _p(
        payload: const {
          'title': '交周报',
          'base': {'v': 2},
          '_undo': {'old': 1},
        },
      );
      await openDetail(tester, p);
      expect(find.text('提案 ID'), findsNothing);
      expect(find.text('base（版本快照）'), findsNothing);
      expect(find.text('完整 payload（原始 JSON）'), findsNothing);
      expect(selectableTexts(tester).any((t) => t.contains('"base":')), isFalse);

      await tester.tap(find.text('原始 payload / 技术信息'));
      await tester.pump();
      expect(find.text('提案 ID'), findsOneWidget);
      expect(find.text('批次 ID'), findsOneWidget);
      expect(find.text('对话 ID'), findsOneWidget);
      expect(find.text('状态原文'), findsOneWidget);
      expect(find.text(p.id), findsOneWidget);
      expect(find.text('batch-1'), findsOneWidget);
      expect(find.text('conv-1'), findsOneWidget);
      expect(find.text('pending'), findsOneWidget);
      expect(find.text('base（版本快照）'), findsOneWidget);
      expect(find.text('_undo（撤销快照）'), findsOneWidget);
      expect(find.text('完整 payload（原始 JSON）'), findsOneWidget);
      expect(find.text('复制'), findsNWidgets(3));
      final texts = selectableTexts(tester);
      expect(texts.any((t) => t.contains('"base":')), isTrue);
      expect(texts.any((t) => t.contains('"v": 2')), isTrue);
      expect(texts.any((t) => t.contains('"old": 1')), isTrue);
      expect(texts.any((t) => t.contains('"title": "交周报"') && t.contains('"_undo"')), isTrue,
          reason: '完整 payload JSON 含全部字段与内部快照');
      expect(tester.takeException(), isNull);

      await tester.tap(find.text('原始 payload / 技术信息'));
      await tester.pump();
      expect(find.text('提案 ID'), findsNothing);
      expect(find.text('完整 payload（原始 JSON）'), findsNothing);
      expect(find.text('含 base、_undo'), findsOneWidget);
    });
  });

  testWidgets('详情：结果区 failed ❌ 红条 / applied ✅ 绿条，结果全文显示', (tester) async {
    await tester.runAsync(() async {
      const failedText = '❌ [note.create] 笔记正文超过 20000 字上限（当前 24310 字），未创建';
      final failed = _p(
          id: 'p-failed', status: ProposalStatus.failed, tool: 'note.create',
          payload: const {'title': '记笔记'},
          resolvedAt: DateTime(2026, 12, 29, 19).millisecondsSinceEpoch);
      await insertResult('p-failed', failedText);
      await openDetail(tester, failed);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      await tester.pump();
      expect(find.text('处理结果'), findsOneWidget);
      expect(find.text(failedText), findsOneWidget);
      expect(find.text('处理'), findsOneWidget);
      var boxes = tester.widgetList<Container>(find.byType(Container)).where((c) {
        final d = c.decoration;
        return d is BoxDecoration &&
            d.border is Border &&
            (d.border! as Border).left.width == 3;
      }).toList();
      expect(boxes, hasLength(1));
      final cs = Theme.of(tester.element(find.byType(ProposalDetailSheet))).colorScheme;
      final failedBorder =
          (boxes.single.decoration! as BoxDecoration).border! as Border;
      expect(failedBorder.left.color, cs.error);
      await closeByButton(tester);

      const okText = '✅ [task.create] 已创建任务 t_1250';
      final applied = _p(
          id: 'p-applied', status: ProposalStatus.applied,
          payload: const {'title': '交周报'});
      await insertResult('p-applied', okText);
      await openDetail(tester, applied);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      await tester.pump();
      expect(find.text('处理结果'), findsOneWidget);
      expect(find.text(okText), findsOneWidget);
      boxes = tester.widgetList<Container>(find.byType(Container)).where((c) {
        final d = c.decoration;
        return d is BoxDecoration &&
            d.border is Border &&
            (d.border! as Border).left.width == 3;
      }).toList();
      final okBorder =
          (boxes.single.decoration! as BoxDecoration).border! as Border;
      expect(okBorder.left.color,
          ProposalCard.statusVisual(cs, ProposalStatus.applied).$3);
    });
  });

  testWidgets('详情：无结果消息 / rejected / conversationId null → 无处理结果标题不抛错',
      (tester) async {
    await tester.runAsync(() async {
      // 1) 无结果消息
      await openDetail(tester, _p(id: 'p-nomsg', status: ProposalStatus.applied));
      await tester.pump(const Duration(milliseconds: 80));
      expect(find.text('处理结果'), findsNothing);
      await closeByButton(tester);

      // 2) rejected（即便有人为结果消息也不查/不显示）
      await insertResult('p-rej', '❌ 不应显示');
      await openDetail(tester, _p(id: 'p-rej', status: ProposalStatus.rejected));
      await tester.pump(const Duration(milliseconds: 80));
      expect(find.text('处理结果'), findsNothing);
      expect(find.text('❌ 不应显示'), findsNothing);
      await closeByButton(tester);

      // 3) conversationId null（来源已删除）：有同 id 结果消息也不读
      await insertResult('p-nullconv', '❌ 对话已删的结果');
      await openDetail(tester,
          _p(id: 'p-nullconv', status: ProposalStatus.failed, conversationId: null),
          sourceTitle: '未知来源');
      await tester.pump(const Duration(milliseconds: 80));
      expect(find.text('处理结果'), findsNothing);
      expect(find.text('来源'), findsOneWidget);
      expect(find.text('未知来源'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('详情：关闭按钮关闭；重新打开技术区复位折叠；系统返回键可关闭', (tester) async {
    await tester.runAsync(() async {
      final p = _p(payload: const {'title': 'T', 'base': {'v': 1}});
      await openDetail(tester, p);
      await tester.tap(find.text('原始 payload / 技术信息'));
      await tester.pump();
      expect(find.text('提案 ID'), findsOneWidget);
      await closeByButton(tester);
      expect(find.byType(ProposalDetailSheet), findsNothing);
      expect(find.text('打开详情'), findsOneWidget);

      await tester.tap(find.text('打开详情'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('提案 ID'), findsNothing,
          reason: '每次打开技术区默认折叠');
      // 系统返回（Navigator.maybePop 走同一路由）
      final nav = tester.state<NavigatorState>(find.byType(Navigator));
      await nav.maybePop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(ProposalDetailSheet), findsNothing);
      expect(find.text('打开详情'), findsOneWidget);
    });
  });

  testWidgets('详情：字段复制写入剪贴板并提示已复制；技术区 JSON 复制同样可用',
      (tester) async {
    await tester.runAsync(() async {
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null));
      final p = _p(payload: const {
        'title': '复制标题',
        'description': '第一行\n第二行',
        'tags': ['a', 'b'],
      });
      await openDetail(tester, p);
      await tester.tap(find.byTooltip('复制 title 的值'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(copied, '复制标题');
      expect(find.text('已复制'), findsOneWidget);

      await tester.tap(find.byTooltip('复制 tags 的值'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(copied, '[\n  "a",\n  "b"\n]');

      await tester.ensureVisible(find.text('原始 payload / 技术信息'));
      await tester.pump();
      await tester.tap(find.text('原始 payload / 技术信息'));
      await tester.pump();
      // 技术区首个复制按钮 = 完整 payload（无 base/_）或完整 payload 单块
      final copyButtons = find.widgetWithText(TextButton, '复制');
      expect(copyButtons, findsWidgets);
      await tester.ensureVisible(copyButtons.first);
      await tester.pump();
      await tester.tap(copyButtons.first);
      await tester.pump();
      expect(copied, isNotNull);
      expect(copied, contains('"title": "复制标题"'));
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('详情：360dp/1.3 字号/浅色+深色 长字段+技术区展开无溢出；标题不截断', (tester) async {
    await tester.runAsync(() async {
      final payload = <String, dynamic>{
        'title': '很长的任务标题用于检查详情标题是否完整显示不截断',
        'description': List.filled(20, '长描述行用于验证换行与无横向溢出。').join('\n'),
        'tags': ['一', '二', '三', '四', '五', '六', '七', '八'],
        'base': {'veryLongKey': List.filled(20, 'base-value').join(',')},
        '_undo': {'line': '带\n多行\n撤销快照'},
      };
      final p = _p(
        payload: payload,
        summary: '创建任务：这是一条非常长的提案摘要，详情标题必须完整换行显示且不能出现省略号或截断',
        tool: 'task.create',
      );
      for (final brightness in [Brightness.light, Brightness.dark]) {
        await openDetail(tester, p, textScale: 1.3, brightness: brightness);
        expect(tester.takeException(), isNull, reason: '1.3 $brightness 初始无溢');
        expect(find.text('提案内容（3 个字段）'), findsOneWidget);
        final title = tester.widget<SelectableText>(find.byWidgetPredicate(
            (w) => w is SelectableText && w.data == p.summary));
        expect(title.maxLines, isNull);
        await tester.ensureVisible(find.text('原始 payload / 技术信息'));
        await tester.pump();
        await tester.tap(find.text('原始 payload / 技术信息'));
        await tester.pump();
        expect(find.text('base（版本快照）'), findsOneWidget);
        expect(find.text('_undo（撤销快照）'), findsOneWidget);
        expect(find.text('完整 payload（原始 JSON）'), findsOneWidget);
        await tester.pump(const Duration(milliseconds: 100));
        expect(tester.takeException(), isNull, reason: '1.3 $brightness 技术区展开无溢');
        // 技术区展开滚动后头部关闭按钮已滚出，这里用系统返回关闭（同一路由）。
        await tester.state<NavigatorState>(find.byType(Navigator)).maybePop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byType(ProposalDetailSheet), findsNothing);
      }
    });
  });

  testWidgets('ProposalCard：仅 onTap!=null 的 full 卡有 chevron/Semantics；无 onTap 旧结构；按钮命中不冒泡',
      (tester) async {
    final semantics = tester.ensureSemantics();
    var bodyTaps = 0;
    var approves = 0;
    var rejects = 0;
    final noTap = _p(id: 'no-tap', summary: '无点击回调的卡片', payload: const {'title': '无点击'});
    final withTap = _p(id: 'with-tap', summary: '可看详情的卡片', payload: const {'title': '可看详情'});
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Column(children: [
          ProposalCard(
            proposal: noTap,
            density: ProposalCardDensity.full,
            onApprove: () => approves++,
          ),
          ProposalCard(
            proposal: withTap,
            density: ProposalCardDensity.full,
            onTap: () => bodyTaps++,
            onApprove: () => approves++,
            onReject: () => rejects++,
          ),
        ]),
      ),
    ));
    await tester.pump();

    expect(find.byIcon(Icons.chevron_right), findsOneWidget,
        reason: '只有 onTap!=null 的 full 卡才出现 16dp chevron');
    expect(find.bySemanticsLabel(RegExp('查看提案详情：')), findsWidgets);
    final withTapNode = tester.getSemantics(find.byType(ProposalCard).last);
    expect(withTapNode.label, contains('查看提案详情：可看详情的卡片'));
    expect(withTapNode.flagsCollection.isButton, isTrue);
    final noTapNode = tester.getSemantics(find.byType(ProposalCard).first);
    expect(noTapNode.label, isNot(contains('查看提案详情')));
    final rejectFinder = find.descendant(
        of: find.byType(ProposalCard).last, matching: find.text('拒绝'));
    expect(tester.getSemantics(rejectFinder).flagsCollection.isButton, isTrue);

    await tester.tap(find.text('无点击回调的卡片'));
    await tester.pump();
    expect(bodyTaps, 0);
    await tester.tap(find.text('可看详情的卡片'));
    await tester.pump();
    expect(bodyTaps, 1);

    final withTapCard = find.byType(ProposalCard).last;
    await tester.tap(find.descendant(of: withTapCard, matching: find.text('通过')));
    await tester.pump();
    expect(approves, 1);
    expect(bodyTaps, 1, reason: '通过按钮不得触发整卡 onTap');
    await tester.tap(find.descendant(of: withTapCard, matching: find.text('拒绝')));
    await tester.pump();
    expect(rejects, 1);
    expect(bodyTaps, 1, reason: '拒绝按钮不得触发整卡 onTap');
    semantics.dispose();
  });
}
