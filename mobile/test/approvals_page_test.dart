import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:msgrepo_mobile/models/conversation.dart';
import 'package:msgrepo_mobile/services/assistant/models.dart';
import 'package:msgrepo_mobile/services/assistant/proposal_executor.dart';
import 'package:msgrepo_mobile/services/assistant/proposal_service.dart';
import 'package:msgrepo_mobile/services/database.dart';
import 'package:msgrepo_mobile/ui/assistant/approvals_page.dart';
import 'package:msgrepo_mobile/ui/assistant/widgets/proposal_card.dart';
import 'package:msgrepo_mobile/ui/assistant/widgets/proposal_detail_sheet.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'task_anchors_test.dart' show createBaseTables, insertMessage;

/// 待确认区（B16）回归：
/// 1) 0 条待确认项时底部「通过所选/拒绝所选」整条隐藏（不留死按钮）；
///    即使历史区有内容也不显示 —— 证明门控是 `_pending` 而不是「有提案就显示」。
/// 2) 切换工具类型 chip 后，已选但不可见的条目不再计入底部 n：
///    计数按「当前可见 ∩ 已选」重算，与批量动作目标一致。
///
/// 用 sqflite_common_ffi 内存库跑真 SQLite（与 proposal_flow_test 同范式），
/// widget 级测试必须在 tester.runAsync 里跑：FakeAsync 区会让 DB 调用挂死。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Database db;
  final appDb = AppDatabase.instance;

  Future<void> settle(WidgetTester tester, [int times = 12]) async {
    for (var i = 0; i < times; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 30));
      await tester.pump(const Duration(milliseconds: 60));
    }
  }

  ChangeProposal proposal(
    String id, {
    required String tool,
    required String summary,
    required Map<String, dynamic> payload,
    String status = ProposalStatus.pending,
    int createdAt = 1000,
    String? conversationId = 'conv-1',
    String? batchId = 'batch-1',
    int? resolvedAt,
  }) =>
      ChangeProposal(
        id: id,
        conversationId: conversationId,
        batchId: batchId,
        tool: tool,
        summary: summary,
        payload: payload,
        status: status,
        createdAt: createdAt,
        resolvedAt: resolvedAt,
      );

  /// F19 页面级测试用：360×800 设计宽度、可选 1.3 字号 / 深色。
  Future<void> pumpPage(WidgetTester tester,
      {Key? pageKey,
      double textScale = 1.0,
      Brightness brightness = Brightness.light}) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(360, 800);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
            seedColor: Colors.indigo, brightness: brightness),
      ),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: ApprovalsPage(key: pageKey),
    ));
    await settle(tester);
  }

  Finder pageScrollable() => find
      .descendant(
          of: find.byType(CustomScrollView), matching: find.byType(Scrollable))
      .first;

  Future<void> jumpPageToTop(WidgetTester tester) async {
    tester.state<ScrollableState>(pageScrollable()).position.jumpTo(0);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
  }

  Finder historyChipsScrollable() => find
      .descendant(
          of: find.byKey(const ValueKey('history-status-filter-chips')),
          matching: find.byType(Scrollable))
      .first;

  /// 历史状态 chip 行是横向 lazy ListView（360dp 下 5 个 chip 总宽超出视口）。
  /// 用 chip 的实际 rect 判断是否完全落在屏幕内；否则沿当前方向持续拖动并
  /// pump（让 SliverList 更新 scroll extent 并构建后续 chip），最多 20 次；
  /// 最后 ensureVisible 兜底（必要时也纵向滚到该行）。返回 finder 供点击。
  Future<Finder> revealHistoryChip(WidgetTester tester, String label) async {
    final chip = find.widgetWithText(FilterChip, label);
    final width = tester.view.physicalSize.width / tester.view.devicePixelRatio;
    bool fullyVisible() {
      if (chip.evaluate().isEmpty) return false;
      final rect = tester.getRect(chip);
      return rect.left >= 4 && rect.right <= width - 4;
    }

    Future<bool> dragStep(double dx) async {
      final scrollable = historyChipsScrollable();
      if (scrollable.evaluate().isEmpty) return false;
      await tester.drag(scrollable, Offset(dx, 0));
      await tester.pump();
      return true;
    }

    if (!fullyVisible()) {
      // 先尝试回到最左（向右滑），因为目标可能已经在当前视口左侧。
      for (var i = 0; i < 20 && !fullyVisible(); i++) {
        final pos =
            tester.state<ScrollableState>(historyChipsScrollable()).position;
        if (pos.pixels <= pos.minScrollExtent) break;
        if (!await dragStep(200)) break;
      }
      // 再向前找；若已到 max 但 chip 仍未完全可见（懒估算 extent），
      // 再拖一次让 SliverList 构建更多项目并更新 extent。
      for (var i = 0; i < 20 && !fullyVisible(); i++) {
        final pos =
            tester.state<ScrollableState>(historyChipsScrollable()).position;
        if (pos.pixels >= pos.maxScrollExtent) {
          final before = pos.pixels;
          await dragStep(-200);
          final after = tester
              .state<ScrollableState>(historyChipsScrollable())
              .position
              .pixels;
          if (after == before) break;
        } else {
          await dragStep(-200);
        }
      }
    }
    if (chip.evaluate().isNotEmpty) {
      await tester.ensureVisible(chip);
      await tester.pump();
      final pos =
          tester.state<ScrollableState>(historyChipsScrollable()).position;
      final rect = tester.getRect(chip);
      if (rect.right > width) {
        pos.jumpTo((pos.pixels + (rect.right - width) + 8)
            .clamp(pos.minScrollExtent, pos.maxScrollExtent));
        await tester.pump();
      } else if (rect.left < 0) {
        pos.jumpTo((pos.pixels + rect.left - 8)
            .clamp(pos.minScrollExtent, pos.maxScrollExtent));
        await tester.pump();
      }
    }
    return chip;
  }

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

  testWidgets('0 条待确认项：底部操作条不渲染（历史区有内容也不显示）', (tester) async {
    await tester.runAsync(() async {
      // 只有一条已拒绝的历史提案：pending 为空
      await appDb.insertProposal(proposal('p-hist',
          tool: 'task.create',
          summary: '新建任务「历史项」',
          status: ProposalStatus.rejected,
          payload: const {'title': '历史项'}));

      await tester.pumpWidget(const MaterialApp(home: ApprovalsPage()));
      await settle(tester);

      expect(find.text('没有待审批的提案'), findsOneWidget);
      expect(find.text('历史（1）'), findsOneWidget,
          reason: '历史区照常显示，用来证明门控是 pending 数量');
      expect(find.textContaining('通过所选'), findsNothing,
          reason: '0 待确认项时不得留死按钮（B16-1）');
      expect(find.text('拒绝所选'), findsNothing);
    });
  });

  testWidgets('切换工具类型 chip：已选但不可见的条目不再计入底部 n', (tester) async {
    await tester.runAsync(() async {
      // A：消息标记（junk → 默认勾选）；B：任务创建（默认不勾选）
      await appDb.insertProposal(proposal('p-msg',
          tool: 'message.set_priority',
          summary: '把消息 m1 标为 junk',
          payload: const {'messageId': 'm1', 'priority': 'junk'}));
      await appDb.insertProposal(proposal('p-task',
          tool: 'task.create',
          summary: '新建任务「买菜」',
          payload: const {'title': '买菜', 'kind': 'point'},
          createdAt: 2000));

      await tester.pumpWidget(const MaterialApp(home: ApprovalsPage()));
      await settle(tester);

      // 两条都在「全部」下可见；A 默认勾选
      expect(find.text('通过所选（1）'), findsOneWidget);
      expect(find.textContaining('标为 junk'), findsWidgets);
      // 同一 batch 成一组：无筛选时组头按组内总数
      expect(find.text('测试对话 · 2 项'), findsOneWidget,
          reason: '无筛选：组头计数 = 组内总数');

      // 切到「任务」chip：A 不可见 → 选择集合清掉 A，计数归 0
      await tester.tap(find.widgetWithText(FilterChip, '任务'));
      await tester.pump();

      expect(find.text('通过所选（0）'), findsOneWidget,
          reason: '计数必须只算当前可见的已选项（B16-2）');
      expect(find.text('拒绝所选'), findsOneWidget,
          reason: '仍有待确认项，操作条本身继续显示（只是禁用）');
      expect(find.textContaining('标为 junk'), findsNothing,
          reason: '消息标记卡片已被筛选隐藏');
      expect(find.textContaining('买菜'), findsWidgets);
      // B16 残余修复：组头计数也要跟着可见集合走（否则会「写 2 项、只列 1 条」）
      expect(find.text('测试对话 · 1 项'), findsOneWidget,
          reason: '筛选后组头计数应等于可见集合大小');
      expect(find.text('测试对话 · 2 项'), findsNothing,
          reason: '筛选后不得再显示组内总数');
    });
  });

  // =====================================================================
  // F19：详情入口、历史状态筛选、懒加载、语义与布局
  // =====================================================================

  testWidgets('F19：点卡片主体开只读详情；Checkbox/拒绝按钮不打开且动作照常', (tester) async {
    await tester.runAsync(() async {
      await appDb.insertProposal(proposal('p-reject',
          tool: 'task.create',
          summary: '新建任务「要拒绝的」',
          payload: const {'title': '要拒绝的', 'kind': 'point'}));
      await pumpPage(tester);
      expect(find.text('待确认区（1）'), findsOneWidget);
      expect(find.byIcon(Icons.chevron_right), findsWidgets);

      // Checkbox 只切换选择，不打开详情
      final checkbox = find.byType(Checkbox).first;
      expect(tester.widget<Checkbox>(checkbox).value, isFalse);
      await tester.tap(checkbox);
      await tester.pump();
      expect(tester.widget<Checkbox>(find.byType(Checkbox).first).value, isTrue);
      expect(find.byType(ProposalDetailSheet), findsNothing);
      await tester.tap(find.byType(Checkbox).first);
      await tester.pump();

      // 摘要文字（卡片主体）→ 详情抽屉出现
      await tester.tap(find.text('新建任务「要拒绝的」'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byType(ProposalDetailSheet), findsOneWidget);
      expect(find.text('原始 payload / 技术信息'), findsOneWidget);
      expect(
          find.descendant(
              of: find.byType(ProposalDetailSheet),
              matching: find.text('通过')),
          findsNothing,
          reason: '详情只读：不得有通过/拒绝/撤销/重提按钮（底页按钮不算）');
      await tester.tap(find.byTooltip('关闭'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(ProposalDetailSheet), findsNothing);

      // 拒绝按钮：不冒泡到整卡 onTap；动作仍走 ProposalExecutor.reject
      await tester.tap(find.text('拒绝'));
      await settle(tester);
      expect(find.byType(ProposalDetailSheet), findsNothing,
          reason: '点操作按钮不得触发整卡详情 InkWell');
      expect((await appDb.getProposalById('p-reject'))!.status,
          ProposalStatus.rejected);
      expect(find.text('待确认区（0）'), findsOneWidget);
      expect(find.text('没有待审批的提案'), findsOneWidget);
    });
  });

  testWidgets('F19：历史状态 FilterChip 计数/过滤/同 chip 取消/全部含 approved+未知；工具筛选不干扰',
      (tester) async {
    await tester.runAsync(() async {
      var createdAt = 1000;
      Future<void> addHistory(String id, String status, String summary) async {
        await appDb.insertProposal(proposal(id,
            tool: 'task.create',
            summary: summary,
            payload: {'title': summary, 'kind': 'point'},
            status: status,
            createdAt: createdAt++));
      }
      for (final s in ['已生效甲', '已生效乙', '已生效丙']) {
        await addHistory('h-a-$s', ProposalStatus.applied, s);
      }
      for (final s in ['已拒绝甲', '已拒绝乙']) {
        await addHistory('h-r-$s', ProposalStatus.rejected, s);
      }
      for (final s in ['失败甲', '失败乙']) {
        await addHistory('h-f-$s', ProposalStatus.failed, s);
      }
      for (final s in ['已被覆盖甲', '已被覆盖乙']) {
        await addHistory('h-s-$s', ProposalStatus.superseded, s);
      }
      await addHistory('h-approved', ProposalStatus.approved, '已批准遗留项');
      await addHistory('h-unknown', 'archived_legacy', '未知遗留项');
      await appDb.insertProposal(proposal('p-msg',
          tool: 'message.set_priority',
          summary: '把消息 m1 标为 junk',
          payload: const {'messageId': 'm1', 'priority': 'junk'},
          createdAt: 5000));
      await appDb.insertProposal(proposal('p-task',
          tool: 'task.create',
          summary: '新建任务「买菜」',
          payload: const {'title': '买菜', 'kind': 'point'},
          createdAt: 5001));
      await pumpPage(tester);
      expect(find.text('待确认区（2）'), findsOneWidget);
      expect(find.text('历史（11）'), findsOneWidget);
      expect(find.text('全部 11'), findsNothing,
          reason: '历史未展开时没有状态筛选行');

      await tester.tap(find.text('历史（11）'));
      await tester.pump();
      expect(find.text('历史（11）'), findsOneWidget);
      for (final label in ['全部 11', '已生效 3', '已拒绝 2', '失败 2', '已被覆盖 2']) {
        await revealHistoryChip(tester, label);
        expect(find.widgetWithText(FilterChip, label), findsOneWidget, reason: label);
      }
      await revealHistoryChip(tester, '全部 11');
      expect(
          tester.widget<FilterChip>(find.widgetWithText(FilterChip, '全部 11')).selected,
          isTrue);
      expect(find.text('已批准遗留项'), findsOneWidget,
          reason: '全部包含 approved 遗留状态（历史倒序，最新插入在最上）');
      expect(find.text('未知遗留项'), findsOneWidget,
          reason: '全部包含未知状态，不能因过滤丢掉');

      await revealHistoryChip(tester, '失败 2');
      await tester.tap(find.widgetWithText(FilterChip, '失败 2'));
      await tester.pump();
      await revealHistoryChip(tester, '失败 2');
      expect(
          tester.widget<FilterChip>(find.widgetWithText(FilterChip, '失败 2')).selected,
          isTrue);
      expect(find.text('历史（11）'), findsOneWidget,
          reason: '历史头始终总历史数，不随过滤变化');
      expect(find.text('待确认区（2）'), findsOneWidget,
          reason: 'AppBar 只算 pending，不受历史过滤影响');
      expect(find.text('已生效甲'), findsNothing);
      await tester.scrollUntilVisible(find.text('失败甲'), 200,
          scrollable: pageScrollable(), maxScrolls: 40);
      expect(find.text('失败甲'), findsOneWidget);
      await tester.scrollUntilVisible(find.text('失败乙'), 200,
          scrollable: pageScrollable(), maxScrolls: 40);
      expect(find.text('失败乙'), findsOneWidget);
      final built = tester
          .widgetList<ProposalCard>(find.byType(ProposalCard))
          .map((c) => c.proposal)
          .toList();
      expect(built.any((x) => x.status == ProposalStatus.failed), isTrue);
      expect(
          built.where((x) =>
              x.status != ProposalStatus.failed &&
              x.status != ProposalStatus.pending),
          isEmpty,
          reason: '过滤后只构建失败历史卡（pending 可仍在缓存中）');

      // 工具类型 chip 只筛 pending，与历史状态筛选互不干扰
      await jumpPageToTop(tester);
      await revealHistoryChip(tester, '失败 2');
      expect(
          tester.widget<FilterChip>(find.widgetWithText(FilterChip, '失败 2')).selected,
          isTrue);
      await tester.tap(find.widgetWithText(FilterChip, '任务'));
      await tester.pump();
      await revealHistoryChip(tester, '失败 2');
      expect(
          tester.widget<FilterChip>(find.widgetWithText(FilterChip, '失败 2')).selected,
          isTrue,
          reason: '切换工具类型 chip 不得清除/改变历史状态筛选');
      expect(find.text('通过所选（0）'), findsOneWidget,
          reason: '工具筛选照常只作用于 pending（消息标记被隐藏、计数 0）');

      // 点回「全部」：approved/未知遗留仍可见
      await revealHistoryChip(tester, '全部 11');
      await tester.tap(find.widgetWithText(FilterChip, '全部 11'));
      await tester.pump();
      expect(
          tester.widget<FilterChip>(find.widgetWithText(FilterChip, '全部 11')).selected,
          isTrue);
      await tester.scrollUntilVisible(find.text('未知遗留项'), 200,
          scrollable: pageScrollable(), maxScrolls: 60);
      expect(find.text('未知遗留项'), findsOneWidget);
      await tester.scrollUntilVisible(find.text('已批准遗留项'), 200,
          scrollable: pageScrollable(), maxScrolls: 60);
      expect(find.text('已批准遗留项'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('F19：过滤空态+查看全部；折叠/展开保留筛选；reload 保留；重建复位',
      (tester) async {
    await tester.runAsync(() async {
      await appDb.insertProposal(proposal('h-a',
          tool: 'task.create',
          summary: '已生效一',
          payload: const {'title': '已生效一', 'kind': 'point'},
          status: ProposalStatus.applied,
          createdAt: 1000));
      await appDb.insertProposal(proposal('h-r',
          tool: 'note.append',
          summary: '已拒绝一',
          payload: const {'title': '已拒绝一'},
          status: ProposalStatus.rejected,
          createdAt: 1001));
      await pumpPage(tester);
      expect(find.text('没有待审批的提案'), findsOneWidget);
      expect(find.text('历史（2）'), findsOneWidget);
      await tester.tap(find.text('历史（2）'));
      await tester.pump();
      await revealHistoryChip(tester, '全部 2');
      expect(find.widgetWithText(FilterChip, '全部 2'), findsOneWidget);
      await revealHistoryChip(tester, '已被覆盖 0');
      expect(find.widgetWithText(FilterChip, '已被覆盖 0'), findsOneWidget);
      expect(find.text('历史（2）'), findsOneWidget);

      await revealHistoryChip(tester, '已被覆盖 0');
      await tester.tap(find.widgetWithText(FilterChip, '已被覆盖 0'));
      await tester.pump();
      expect(find.text('该状态下暂无提案'), findsOneWidget);
      expect(find.text('查看全部'), findsOneWidget);
      expect(find.byType(ProposalCard), findsNothing);
      expect(find.text('历史（2）'), findsOneWidget,
          reason: '空结果时历史头仍显示总数');
      expect(find.text('待确认区（0）'), findsOneWidget);
      expect(
          tester.widget<FilterChip>(find.widgetWithText(FilterChip, '已被覆盖 0'))
              .selected,
          isTrue,
          reason: '过滤无结果不自动重置筛选');

      await tester.tap(find.text('查看全部'));
      await tester.pump();
      expect(find.text('该状态下暂无提案'), findsNothing);
      await revealHistoryChip(tester, '全部 2');
      expect(tester.widget<FilterChip>(find.widgetWithText(FilterChip, '全部 2')).selected,
          isTrue);
      expect(find.text('已生效一'), findsOneWidget);
      expect(find.text('已拒绝一'), findsOneWidget);

      // 折叠再展开保留筛选
      await revealHistoryChip(tester, '已生效 1');
      await tester.tap(find.widgetWithText(FilterChip, '已生效 1'));
      await tester.pump();
      expect(
          tester.widget<FilterChip>(find.widgetWithText(FilterChip, '已生效 1')).selected,
          isTrue);
      await tester.tap(find.text('历史（2）'));
      await tester.pump();
      expect(find.text('已生效 1'), findsNothing,
          reason: '折叠后筛选行隐藏');
      expect(find.byType(ProposalCard), findsNothing,
          reason: '折叠后历史卡不渲染（仅 2 条历史且无 pending）');
      await tester.tap(find.text('历史（2）'));
      await tester.pump();
      await revealHistoryChip(tester, '已生效 1');
      expect(
          tester.widget<FilterChip>(find.widgetWithText(FilterChip, '已生效 1')).selected,
          isTrue,
          reason: '折叠再展开保留已选状态');
      expect(find.text('已拒绝一'), findsNothing);
      expect(find.text('已生效一'), findsOneWidget);

      // proposalsVersion reload 保留筛选（新提案数据也按当前筛选）
      await appDb.insertProposal(proposal('h-a2',
          tool: 'task.create',
          summary: '已生效二',
          payload: const {'title': '已生效二', 'kind': 'point'},
          status: ProposalStatus.applied,
          createdAt: 1002));
      ProposalService.instance.notifyProposalsChanged();
      await settle(tester);
      expect(find.text('历史（3）'), findsOneWidget);
      await revealHistoryChip(tester, '已生效 2');
      expect(
          tester.widget<FilterChip>(find.widgetWithText(FilterChip, '已生效 2')).selected,
          isTrue,
          reason: 'reload 不重置历史筛选');
      expect(find.text('已生效二'), findsOneWidget);
      expect(find.text('已拒绝一'), findsNothing);

      // 离开再进/重建页面 → State 新建，筛选复位 null
      await tester.pumpWidget(const MaterialApp(home: SizedBox()));
      await tester.pump();
      await tester.pumpWidget(const MaterialApp(home: ApprovalsPage()));
      await settle(tester);
      await tester.tap(find.text('历史（3）'));
      await tester.pump();
      await revealHistoryChip(tester, '全部 3');
      expect(
          tester.widget<FilterChip>(find.widgetWithText(FilterChip, '全部 3')).selected,
          isTrue,
          reason: '页面重建后筛选复位全部');
      await revealHistoryChip(tester, '已生效 2');
      expect(
          tester.widget<FilterChip>(find.widgetWithText(FilterChip, '已生效 2')).selected,
          isFalse);
      expect(find.text('已拒绝一'), findsOneWidget);
    });
  });

  testWidgets('F19：已生效下撤销、已被覆盖下重新提交仍按原语义；按钮不打开详情；筛选保留',
      (tester) async {
    await tester.runAsync(() async {
      await insertMessage(db, 'm-und', '普通消息');
      await appDb.insertProposal(proposal('p-und',
          tool: 'message.set_priority',
          summary: '把消息 m-und 标为 junk',
          payload: const {'messageId': 'm-und', 'priority': 'junk'},
          createdAt: 2000));
      final exec = await ProposalExecutor.instance.approve('p-und');
      expect(exec.ok, isTrue);
      final applied = await appDb.getProposalById('p-und');
      expect(applied!.status, ProposalStatus.applied);
      expect(applied.payload['_undo'], isA<Map>());
      await appDb.insertProposal(proposal('p-sup',
          tool: 'task.create',
          summary: '新建任务「被覆盖的」',
          payload: const {'title': '被覆盖的', 'kind': 'point'},
          status: ProposalStatus.superseded,
          createdAt: 3000));
      await pumpPage(tester);
      expect(find.text('待确认区（0）'), findsOneWidget);
      expect(find.textContaining('通过所选'), findsNothing);
      expect(find.text('历史（2）'), findsOneWidget);
      await tester.tap(find.text('历史（2）'));
      await tester.pump();
      await revealHistoryChip(tester, '已生效 1');
      expect(find.widgetWithText(FilterChip, '已生效 1'), findsOneWidget);
      await revealHistoryChip(tester, '已被覆盖 1');
      expect(find.widgetWithText(FilterChip, '已被覆盖 1'), findsOneWidget);

      await revealHistoryChip(tester, '已生效 1');
      await tester.tap(find.widgetWithText(FilterChip, '已生效 1'));
      await tester.pump();
      expect(find.text('撤销'), findsOneWidget);
      await tester.tap(find.text('撤销'));
      await settle(tester);
      expect(find.byType(ProposalDetailSheet), findsNothing,
          reason: '撤销按钮不得触发卡片详情');
      expect((await appDb.getProposalById('p-und'))!.status,
          ProposalStatus.pending);
      expect(find.text('已撤销，提案退回待确认区'), findsOneWidget);
      expect(find.text('待确认区（1）'), findsOneWidget);
      expect(find.text('历史（1）'), findsOneWidget,
          reason: '撤销后 applied 回 pending，历史只剩 superseded 1 条');
      await revealHistoryChip(tester, '已生效 0');
      expect(find.text('已生效 0'), findsOneWidget);
      expect(find.text('该状态下暂无提案'), findsOneWidget,
          reason: '筛选保留 applied，撤销后该筛选下为空');

      await revealHistoryChip(tester, '已被覆盖 1');
      await tester.tap(find.widgetWithText(FilterChip, '已被覆盖 1'));
      await tester.pump();
      expect(find.text('重新提交'), findsOneWidget);
      await tester.tap(find.text('重新提交'));
      await settle(tester);
      expect(find.byType(ProposalDetailSheet), findsNothing,
          reason: '重新提交按钮不得触发卡片详情');
      expect((await appDb.getProposalById('p-sup'))!.status,
          ProposalStatus.pending);
      expect(find.text('已按当前状态重新提交，回到待确认区'), findsOneWidget);
      expect(find.text('待确认区（2）'), findsOneWidget);
      expect(find.textContaining('历史（'), findsNothing,
          reason: '历史为空整段隐藏（superseded 已回到 pending）');
      expect(find.text('该状态下暂无提案'), findsNothing);
    });
  });

  testWidgets('F19：500 条历史 Sliver 懒加载（<100 构建）、可滚到末条、过滤失败仍懒加载',
      (tester) async {
    await tester.runAsync(() async {
      for (var i = 0; i < 500; i++) {
        final status = i < 250
            ? ProposalStatus.applied
            : i < 370
                ? ProposalStatus.rejected
                : i < 440
                    ? ProposalStatus.failed
                    : ProposalStatus.superseded;
        await appDb.insertProposal(proposal('h500-$i',
            tool: i.isEven ? 'task.create' : 'note.append',
            summary: '历史500-$i',
            payload: {'title': 'T$i'},
            status: status,
            createdAt: 1000 + i));
      }
      await appDb.insertProposal(proposal('p500',
          tool: 'message.set_priority',
          summary: '待确认500',
          payload: const {'messageId': 'm500', 'priority': 'junk'},
          createdAt: 5000));
      await pumpPage(tester);
      await settle(tester, 30);
      expect(find.text('待确认区（1）'), findsOneWidget);
      expect(find.text('历史（500）'), findsOneWidget);
      expect(find.text('通过所选（1）'), findsOneWidget,
          reason: '默认勾选 message.set_priority(junk)');
      expect(find.byType(ProposalCard).evaluate().length, lessThan(100));
      await tester.tap(find.text('历史（500）'));
      await tester.pump();
      for (final label in ['全部 500', '已生效 250', '已拒绝 120', '失败 70', '已被覆盖 60']) {
        await revealHistoryChip(tester, label);
        expect(find.widgetWithText(FilterChip, label), findsOneWidget, reason: label);
      }
      expect(find.byType(ProposalCard).evaluate().length, lessThan(100),
          reason: '展开 500 条历史后 SliverList 只构建可见+cacheExtent');
      await tester.scrollUntilVisible(find.text('历史500-0'), 2000,
          scrollable: pageScrollable(), maxScrolls: 80);
      expect(find.text('历史500-0'), findsOneWidget, reason: '可滚动到最早一条历史');
      expect(find.byType(ProposalCard).evaluate().length, lessThan(100));

      await jumpPageToTop(tester);
      await revealHistoryChip(tester, '失败 70');
      await tester.tap(find.widgetWithText(FilterChip, '失败 70'));
      await tester.pump();
      await revealHistoryChip(tester, '失败 70');
      expect(
          tester.widget<FilterChip>(find.widgetWithText(FilterChip, '失败 70')).selected,
          isTrue);
      expect(find.text('通过所选（1）'), findsOneWidget,
          reason: '历史筛选不影响 pending 勾选/底部计数');
      expect(find.byType(ProposalCard).evaluate().length, lessThan(100),
          reason: '过滤到 70 条失败后仍原生懒构建');
      final built = tester
          .widgetList<ProposalCard>(find.byType(ProposalCard))
          .map((c) => c.proposal)
          .toList();
      expect(built.any((x) => x.status == ProposalStatus.failed), isTrue);
      expect(
          built.where((x) =>
              x.status != ProposalStatus.failed &&
              x.status != ProposalStatus.pending),
          isEmpty);
      await tester.scrollUntilVisible(find.text('历史500-370'), 1500,
          scrollable: pageScrollable(), maxScrolls: 60);
      expect(find.text('历史500-370'), findsOneWidget,
          reason: '失败筛选保持原相对顺序，最早失败条在末位');
      expect(find.byType(ProposalCard).evaluate().length, lessThan(100));
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('F19：360dp/1.3 浅色与深色 卡片+历史展开+5 chips+空态无溢；卡片语义/chevron',
      (tester) async {
    await tester.runAsync(() async {
      final semantics = tester.ensureSemantics();
      final longPayload = <String, dynamic>{
        'title': '提交季度复盘材料并同步项目组所有成员与负责人',
        'description': '第一段很长的说明，用于在 360dp、1.3 字号下检查字段与标题是否换行且不溢出。\n第二段继续补充内容，确认没有横向滚动。',
        'kind': 'range',
        'startAt': DateTime(2026, 12, 30, 9).millisecondsSinceEpoch,
        'endAt': DateTime(2026, 12, 31, 18).millisecondsSinceEpoch,
        'priority': 'important',
        'dependsOn': ['task-a', 'task-b', 'task-c'],
        'tags': {'季度': 'Q4', '团队': '产品'},
        'base': {'v': 2},
        '_undo': {'old': 1},
      };
      await appDb.insertProposal(proposal('p-long',
          tool: 'task.create',
          summary: '新建任务：周五前提交季度复盘材料并同步项目组所有成员与负责人',
          payload: longPayload,
          createdAt: 1000));
      for (var i = 0; i < 3; i++) {
        await appDb.insertProposal(proposal('h-$i',
            tool: 'task.create',
            summary: '历史布局项 $i',
            payload: {'title': '历史布局项 $i', 'kind': 'point'},
            status: [ProposalStatus.applied, ProposalStatus.rejected,
                    ProposalStatus.failed][i],
            createdAt: 900 + i));
      }
      for (final brightness in [Brightness.light, Brightness.dark]) {
        await pumpPage(tester,
            pageKey: UniqueKey(), textScale: 1.3, brightness: brightness);
        expect(tester.takeException(), isNull, reason: '初始 1.3 $brightness 无溢');
        expect(find.text('待确认区（1）'), findsOneWidget);
        expect(find.byIcon(Icons.chevron_right), findsWidgets,
            reason: 'full 卡 onTap!=null 时状态徽标后有 chevron');
        expect(find.bySemanticsLabel(RegExp('查看提案详情：')), findsWidgets);
        final cardNode = tester.getSemantics(find.byType(ProposalCard).first);
        expect(cardNode.label, contains('查看提案详情：'));
        expect(cardNode.flagsCollection.isButton, isTrue);
        expect(tester.getSemantics(find.text('拒绝')).label, contains('拒绝'));
        final checkboxNode = tester.getSemantics(find.byType(Checkbox).first);
        expect(checkboxNode.label, isNot(contains('查看提案详情')),
            reason: 'Checkbox 语义独立，不被整卡按钮语义吞并');

        await tester.scrollUntilVisible(find.text('历史（3）'), 200,
            scrollable: pageScrollable(), maxScrolls: 40);
        await tester.tap(find.text('历史（3）'));
        await tester.pump();
        expect(tester.takeException(), isNull, reason: '历史展开+5 chips 1.3 $brightness 无溢');
        await revealHistoryChip(tester, '失败 1');
        expect(find.bySemanticsLabel(RegExp('失败 1')), findsWidgets,
            reason: '状态 chip 语义含状态+计数');
        await revealHistoryChip(tester, '已被覆盖 0');
        await tester.tap(find.widgetWithText(FilterChip, '已被覆盖 0'));
        await tester.pump();
        expect(find.text('该状态下暂无提案'), findsOneWidget);
        expect(tester.takeException(), isNull, reason: '过滤空态 1.3 $brightness 无溢');
      }
      semantics.dispose();
    });
  });

  testWidgets('F19：历史为空整段隐藏；pending 空仍显示「没有待审批的提案」且无操作条',
      (tester) async {
    await tester.runAsync(() async {
      await pumpPage(tester);
      expect(find.text('没有待审批的提案'), findsOneWidget);
      expect(find.textContaining('历史（'), findsNothing);
      expect(find.text('该状态下暂无提案'), findsNothing);
      expect(find.byType(FilterChip), findsNothing);
      expect(find.textContaining('通过所选'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('F19：关闭详情后历史展开、状态筛选与待确认勾选选择保持不变', (tester) async {
    await tester.runAsync(() async {
      await appDb.insertProposal(proposal('p-msg',
          tool: 'message.set_priority',
          summary: '把消息 m1 标为 junk',
          payload: const {'messageId': 'm1', 'priority': 'junk'},
          createdAt: 1000));
      await appDb.insertProposal(proposal('p-task',
          tool: 'task.create',
          summary: '新建任务「保留选择」',
          payload: const {'title': '保留选择', 'kind': 'point'},
          createdAt: 1001));
      await appDb.insertProposal(proposal('h-fail',
          tool: 'task.create',
          summary: '失败保留项',
          payload: const {'title': '失败保留项', 'kind': 'point'},
          status: ProposalStatus.failed,
          createdAt: 900));
      await appDb.insertProposal(proposal('h-applied',
          tool: 'task.create',
          summary: '已生效保留项',
          payload: const {'title': '已生效保留项', 'kind': 'point'},
          status: ProposalStatus.applied,
          createdAt: 901));
      await pumpPage(tester);
      expect(find.text('通过所选（1）'), findsOneWidget,
          reason: 'message.set_priority(junk) 默认勾选');
      await tester.scrollUntilVisible(find.text('历史（2）'), 200,
          scrollable: pageScrollable(), maxScrolls: 30);
      await tester.tap(find.text('历史（2）'));
      await tester.pump();
      await revealHistoryChip(tester, '失败 1');
      await tester.tap(find.widgetWithText(FilterChip, '失败 1'));
      await tester.pump();
      await revealHistoryChip(tester, '失败 1');
      expect(
          tester.widget<FilterChip>(find.widgetWithText(FilterChip, '失败 1')).selected,
          isTrue);
      await tester.scrollUntilVisible(find.text('失败保留项'), 200,
          scrollable: pageScrollable(), maxScrolls: 30);
      final offsetBeforeOpen =
          tester.state<ScrollableState>(pageScrollable()).position.pixels;
      await tester.tap(find.text('失败保留项'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byType(ProposalDetailSheet), findsOneWidget);
      await tester.tap(find.byTooltip('关闭'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(ProposalDetailSheet), findsNothing);
      expect(tester.state<ScrollableState>(pageScrollable()).position.pixels,
          closeTo(offsetBeforeOpen, 0.01),
          reason: '关闭详情回到原滚动位置');

      await jumpPageToTop(tester);
      expect(find.text('历史（2）'), findsOneWidget);
      await revealHistoryChip(tester, '失败 1');
      expect(
          tester.widget<FilterChip>(find.widgetWithText(FilterChip, '失败 1')).selected,
          isTrue,
          reason: '打开/关闭详情不得重置历史状态筛选');
      expect(find.text('通过所选（1）'), findsOneWidget,
          reason: '打开/关闭详情不得重置勾选选择');
      expect(find.text('已生效保留项'), findsNothing);
      expect(find.text('失败保留项'), findsOneWidget);
      expect(
          tester
              .widgetList<Checkbox>(find.byType(Checkbox))
              .any((c) => c.value == true),
          isTrue);
    });
  });

  testWidgets('F19：再次点击已选中的历史状态 chip 退回全部（同 chip toggle）', (tester) async {
    await tester.runAsync(() async {
      await appDb.insertProposal(proposal('h-a1',
          tool: 'task.create',
          summary: '已生效一',
          payload: const {'title': '已生效一', 'kind': 'point'},
          status: ProposalStatus.applied,
          createdAt: 1000));
      await appDb.insertProposal(proposal('h-a2',
          tool: 'task.create',
          summary: '已生效二',
          payload: const {'title': '已生效二', 'kind': 'point'},
          status: ProposalStatus.applied,
          createdAt: 1001));
      await appDb.insertProposal(proposal('h-r',
          tool: 'task.create',
          summary: '已拒绝一',
          payload: const {'title': '已拒绝一', 'kind': 'point'},
          status: ProposalStatus.rejected,
          createdAt: 1002));
      await pumpPage(tester);
      await tester.tap(find.text('历史（3）'));
      await tester.pump();
      await revealHistoryChip(tester, '已生效 2');
      await tester.tap(find.widgetWithText(FilterChip, '已生效 2'));
      await tester.pump();
      await revealHistoryChip(tester, '已生效 2');
      expect(
          tester.widget<FilterChip>(find.widgetWithText(FilterChip, '已生效 2')).selected,
          isTrue);
      expect(find.text('已拒绝一'), findsNothing);
      await tester.tap(find.widgetWithText(FilterChip, '已生效 2'));
      await tester.pump();
      await revealHistoryChip(tester, '全部 3');
      expect(
          tester.widget<FilterChip>(find.widgetWithText(FilterChip, '全部 3')).selected,
          isTrue,
          reason: '再点已选中的同一 chip → 取消该状态筛选（全部）');
      expect(find.text('已拒绝一'), findsOneWidget);
      expect(find.text('已生效二'), findsOneWidget);
    });
  });
}
