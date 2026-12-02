import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:msgrepo_mobile/services/assistant/models.dart';
import 'package:msgrepo_mobile/ui/assistant/widgets/proposal_card.dart';
import 'package:msgrepo_mobile/ui/assistant/widgets/proposal_tray.dart';

/// ux-improvements §5.3 验收：待确认提案托盘。
/// ① 空列表不占位；② 收起态 = 一行计数+首条摘要；③ 展开出 full 卡片；
/// ④ 通过/拒绝回调原地触发；⑤ busy 置灰。
ChangeProposal _p(String id, {String summary = '建任务'}) => ChangeProposal(
      id: id,
      conversationId: 'c1',
      tool: 'task.create',
      summary: summary,
      payload: const {'title': '写周报'},
      status: ProposalStatus.pending,
      createdAt: 1000,
    );

Widget _wrap(Widget child) => MaterialApp(
    home: Scaffold(body: Column(children: [child])));

void main() {
  testWidgets('空提案：整条不占位', (tester) async {
    await tester.pumpWidget(
        _wrap(const ProposalTray(proposals: [])));
    expect(find.byKey(const ValueKey('proposal-tray')), findsNothing);
  });

  testWidgets('收起态一行计数+摘要；展开出 full 卡片；回调原地触发', (tester) async {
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

    // 展开：两条 full 卡片
    await tester.tap(find.byTooltip('展开'));
    await tester.pump();
    expect(find.byType(ProposalCard), findsNWidgets(2));

    // 原地通过第一条
    await tester.tap(find.text('通过').first);
    expect(approved, ['p1']);
    // 原地拒绝第二条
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
    )));
    await tester.tap(find.byTooltip('展开'));
    await tester.pump();
    await tester.tap(find.text('通过'));
    await tester.tap(find.text('拒绝'));
    expect(calls, 0);
  });
}
