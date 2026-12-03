import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:msgrepo_mobile/services/assistant/models.dart';
import 'package:msgrepo_mobile/ui/assistant/widgets/proposal_card.dart';
import 'package:msgrepo_mobile/ui/assistant/widgets/proposal_tray.dart';

/// ux-improvements §5.3 验收：待确认提案托盘。
/// ① 空列表不占位；② 收起态 = 一行计数+首条摘要；③ 展开出卡片列表；
/// ④ 单条通过/拒绝回调原地触发（展开式卡片需先点开）；
/// ⑤ busy 置灰；⑥ 全部通过/全部放弃批量回调（2026-12 用户定稿）。
ChangeProposal _p(String id, {String summary = '建任务'}) => ChangeProposal(
      id: id,
      conversationId: 'c1',
      tool: 'task.create',
      summary: summary,
      payload: const {'title': '写周报'},
      status: ProposalStatus.pending,
      createdAt: 1000,
    );

Widget _wrap(Widget child) =>
    MaterialApp(home: Scaffold(body: Column(children: [child])));

void main() {
  testWidgets('空提案：整条不占位', (tester) async {
    await tester.pumpWidget(_wrap(const ProposalTray(proposals: [])));
    expect(find.byKey(const ValueKey('proposal-tray')), findsNothing);
  });

  testWidgets('收起态一行计数+摘要；展开出卡片；单条回调原地触发', (tester) async {
    final approved = <String>[];
    final rejected = <String>[];
    await tester.pumpWidget(_wrap(ProposalTray(
      proposals: [_p('p1', summary: '建任务：写周报'), _p('p2')],
      onApprove: (p) => approved.add(p.id),
      onReject: (p) => rejected.add(p.id),
    )));

    // 收起：一行摘要，无卡片
    expect(find.text('2 项待确认 · 建任务：写周报'), findsOneWidget);
    expect(find.byType(ProposalCard), findsNothing);

    // 展开托盘：两张展开式卡片（此时收起，无通过/拒绝按钮）
    await tester.tap(find.byTooltip('展开'));
    await tester.pump();
    expect(find.byType(ProposalCard), findsNWidgets(2));
    expect(find.text('通过'), findsNothing);

    // 点开第一张卡片，原地通过
    await tester.tap(find.byTooltip('展开').first);
    await tester.pump();
    await tester.tap(find.text('通过'));
    expect(approved, ['p1']);

    // 点开第二张卡片（第一张已展开，「展开」tooltip 只剩它），原地拒绝。
    // 第一张卡片仍展开，两个「拒绝」取后一个（卡片按顺序渲染）。
    await tester.tap(find.byTooltip('展开'));
    await tester.pump();
    await tester.tap(find.text('拒绝').last);
    expect(rejected, ['p2']);
  });

  testWidgets('busy：按钮置灰', (tester) async {
    var calls = 0;
    await tester.pumpWidget(_wrap(ProposalTray(
      proposals: [_p('p1')],
      busy: true,
      onApprove: (_) => calls++,
      onReject: (_) => calls++,
      onApproveAll: () => calls++,
      onRejectAll: () => calls++,
    )));
    await tester.tap(find.byTooltip('展开'));
    await tester.pump();
    // 批量按钮置灰
    await tester.tap(find.text('全部放弃'));
    await tester.tap(find.text('全部通过（1）'));
    // 单条按钮置灰
    await tester.tap(find.byTooltip('展开'));
    await tester.pump();
    await tester.tap(find.text('通过'));
    await tester.tap(find.text('拒绝'));
    expect(calls, 0);
  });

  testWidgets('批量：全部通过/全部放弃回调', (tester) async {
    var approveAll = 0;
    var rejectAll = 0;
    await tester.pumpWidget(_wrap(ProposalTray(
      proposals: [_p('p1'), _p('p2'), _p('p3')],
      onApproveAll: () => approveAll++,
      onRejectAll: () => rejectAll++,
    )));

    // 收起态不渲染批量按钮
    expect(find.text('全部放弃'), findsNothing);

    await tester.tap(find.byTooltip('展开'));
    await tester.pump();
    expect(find.text('全部放弃'), findsOneWidget);
    expect(find.text('全部通过（3）'), findsOneWidget);

    await tester.tap(find.text('全部通过（3）'));
    expect(approveAll, 1);
    await tester.tap(find.text('全部放弃'));
    expect(rejectAll, 1);
  });

  testWidgets('未注入批量回调时不渲染批量行', (tester) async {
    await tester.pumpWidget(_wrap(ProposalTray(
      proposals: [_p('p1')],
      onApprove: (_) {},
      onReject: (_) {},
    )));
    await tester.tap(find.byTooltip('展开'));
    await tester.pump();
    expect(find.text('全部放弃'), findsNothing);
    expect(find.textContaining('全部通过'), findsNothing);
  });
}
