import 'package:flutter/material.dart';

import '../../../services/assistant/models.dart';
import 'proposal_card.dart';

/// 待确认提案托盘（2026-12 ux-improvements §5.3/§5.4）：
/// 固定在胶囊行（模型/思考强度/上下文）上方的常驻审批区，
/// 取代原先内联在消息流里的待确认卡片（F32 内联口径废止——
/// 审批动作应该「原地完成」，不该埋在历史里随滚动流走）。
///
/// - 收起：一行「◔ N 项待确认 · 首条摘要」，点击展开；
/// - 展开：顶部一行「全部放弃 / 全部通过」批量操作，下面逐条
///   展开式卡片（标题单行不溢出，点开看 diff + 单条通过/拒绝），
///   超高内部滚动；审批中（busy）按钮置灰。
///
/// 与 [TurnActivityBar] 的分工：活动条只管「回合进行中」（忙），
/// 托盘只管「等你审批」（闲时的待办）——两者拼成 Agent 状态区。
class ProposalTray extends StatefulWidget {
  const ProposalTray({
    super.key,
    required this.proposals,
    this.onApprove,
    this.onReject,
    this.onApproveAll,
    this.onRejectAll,
    this.busy = false,
  });

  /// 当前对话的全部 pending 提案（已按产生顺序排好）。
  final List<ChangeProposal> proposals;

  /// 单条通过/拒绝（null 时按钮置灰）；执行与刷新由调用方负责。
  final void Function(ChangeProposal p)? onApprove;
  final void Function(ChangeProposal p)? onReject;

  /// 批量通过/放弃全部待确认提案（2026-12 用户定稿）；
  /// null 时对应按钮不渲染。
  final VoidCallback? onApproveAll;
  final VoidCallback? onRejectAll;

  /// 审批执行中：全部按钮置灰（防连点，与 approvals_page 同口径）。
  final bool busy;

  @override
  State<ProposalTray> createState() => _ProposalTrayState();
}

class _ProposalTrayState extends State<ProposalTray> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final n = widget.proposals.length;
    if (n == 0) return const SizedBox.shrink();

    final first = widget.proposals.first;
    return Container(
      key: const ValueKey('proposal-tray'),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        border: Border(top: BorderSide(color: cs.outlineVariant)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          InkWell(
            onTap: () => setState(() => _expanded = !_expanded),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
              child: Row(
                children: [
                  Icon(Icons.fact_check_outlined,
                      size: 16, color: Colors.amber.shade800),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '$n 项待确认 · ${first.summary}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        color: cs.onSurface,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: _expanded ? '收起' : '展开',
                    icon: Icon(
                        _expanded ? Icons.expand_less : Icons.expand_more),
                    onPressed: () =>
                        setState(() => _expanded = !_expanded),
                  ),
                ],
              ),
            ),
          ),
          if (_expanded) ...[
            if (widget.onApproveAll != null || widget.onRejectAll != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    if (widget.onRejectAll != null)
                      TextButton(
                        onPressed:
                            widget.busy ? null : widget.onRejectAll,
                        child: const Text('全部放弃'),
                      ),
                    if (widget.onApproveAll != null) ...[
                      const SizedBox(width: 8),
                      FilledButton.tonal(
                        onPressed:
                            widget.busy ? null : widget.onApproveAll,
                        child: Text('全部通过（$n）'),
                      ),
                    ],
                  ],
                ),
              ),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 320),
              child: ListView(
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                children: [
                  for (final p in widget.proposals)
                    ProposalCard(
                      proposal: p,
                      density: ProposalCardDensity.full,
                      expandable: true,
                      onApprove:
                          widget.busy ? null : () => widget.onApprove?.call(p),
                      onReject:
                          widget.busy ? null : () => widget.onReject?.call(p),
                    ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}
