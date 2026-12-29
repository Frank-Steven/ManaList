import 'dart:convert';

import 'package:flutter/material.dart';

import '../../../services/assistant/approvals_grouping.dart';
import '../../../services/assistant/models.dart';
import '../../../services/assistant/proposal_service.dart';

/// 提案卡片密度（ui-structure §7：同一组件两种密度）。
enum ProposalCardDensity {
  /// 对话页内联：图标 + 摘要 + 状态标 + 「去审批」入口。
  compact,

  /// 待确认区：compact 内容 + 关键 diff + 通过/拒绝（或 applied 撤销）。
  full,
}

/// 提案卡片（ui-structure §7）：工具图标 + 摘要 + 状态标，
/// 对话页内联与待确认区卡片同构。
///
/// 状态标语义与配色：pending 黄 / applied 绿 / rejected 灰 / failed 红。
/// 各入口回调由所在页面注入；组件本身不触服务层。
///
/// 2026-12（用户定稿）：[expandable] = true 时卡片为**展开式**——
/// 收起态只有单行标题（maxLines 1 + 省略号，标题恒不溢出）+ 状态标 +
/// 展开箭头；点开才显示关键 diff 与通过/拒绝按钮。提案托盘默认启用，
/// 待确认区保持 full 平铺（那边有筛选与批量操作，信息量诉求不同）。
class ProposalCard extends StatefulWidget {
  final ChangeProposal proposal;
  final ProposalCardDensity density;

  /// full 密度、pending 状态时的「通过」回调；null 时按钮置灰。
  final VoidCallback? onApprove;

  /// full 密度、pending 状态时的「拒绝」回调；null 时按钮置灰。
  final VoidCallback? onReject;

  /// applied 状态的「撤销」回调；null 时不显示。
  final VoidCallback? onUndo;

  /// superseded 状态的「以当前状态重新提交」回调（crdt.md §3.2）；null 时不显示。
  final VoidCallback? onResubmit;

  /// compact 密度、pending 状态时的「去审批」回调；null 时不显示。
  final VoidCallback? onGoToApprovals;

  /// 展开式卡片（见类注释）；仅 full 密度 + pending 状态生效。
  final bool expandable;

  /// 点击卡片主体（图标/摘要/meta/diff）的回调（F19：打开只读详情抽屉）。
  /// 仅 full 密度生效；默认 null，tray/chat 等既有调用方外观与行为不变。
  /// 「通过/拒绝/撤销/重新提交」按钮保留各自命中，不会触发它。
  final VoidCallback? onTap;

  const ProposalCard({
    super.key,
    required this.proposal,
    this.density = ProposalCardDensity.compact,
    this.onApprove,
    this.onReject,
    this.onUndo,
    this.onResubmit,
    this.onGoToApprovals,
    this.expandable = false,
    this.onTap,
  });

  /// 状态标（图标 + 文案 + 语义色），唯一事实源：卡片徽标、详情徽标、
  /// 处理结果左边条、历史状态 chip 都调用它，不得另写状态映射。
  static (IconData, String, Color) statusVisual(ColorScheme cs, String status) =>
      switch (status) {
        ProposalStatus.pending => (
            Icons.hourglass_top,
            '待审批',
            Colors.amber.shade700,
          ),
        ProposalStatus.applied => (
            Icons.check_circle_outline,
            '已生效',
            Colors.green.shade600,
          ),
        ProposalStatus.rejected => (Icons.block, '已拒绝', cs.onSurfaceVariant),
        ProposalStatus.failed => (Icons.error_outline, '失败', cs.error),
        ProposalStatus.superseded => (
            Icons.update_disabled_outlined,
            '已被覆盖',
            Colors.blueGrey.shade600,
          ),
        _ => (Icons.hourglass_top, status, cs.onSurfaceVariant),
      };

  /// 工具类别图标，唯一事实源：卡片图标与详情工具行共用。
  static IconData toolIcon(String tool) =>
      switch (ProposalService.toolCategory(tool)) {
        'task' => Icons.task_alt,
        'note' => Icons.note_alt_outlined,
        'anchor' => Icons.anchor,
        'message' => Icons.mark_email_read_outlined,
        _ => Icons.build_outlined,
      };

  @override
  State<ProposalCard> createState() => _ProposalCardState();
}

class _ProposalCardState extends State<ProposalCard> {
  bool _open = false;

  bool get _pending => widget.proposal.status == ProposalStatus.pending;

  Widget _statusBadge(ColorScheme cs) {
    final (icon, label, color) =
        ProposalCard.statusVisual(cs, widget.proposal.status);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 12, color: color),
        const SizedBox(width: 2),
        Text(label, style: TextStyle(fontSize: 11, color: color)),
      ],
    );
  }

  /// 关键 diff：payload 的标量条目（跳过 `_undo` 等内部快照），至多 4 条。
  List<MapEntry<String, String>> _diffEntries() {
    final entries = <MapEntry<String, String>>[];
    for (final e in widget.proposal.payload.entries) {
      if (isInternalProposalField(e.key)) continue;
      final v = e.value;
      entries.add(MapEntry(e.key, v is String ? v : jsonEncode(v)));
      if (entries.length >= 4) break;
    }
    return entries;
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      margin: EdgeInsets.symmetric(
          vertical: widget.density == ProposalCardDensity.compact ? 4 : 2),
      child: widget.density == ProposalCardDensity.compact
          ? _buildCompact(cs)
          : (widget.expandable && _pending
              ? _buildExpandable(cs)
              : _buildFull(cs)),
    );
  }

  Widget _buildCompact(ColorScheme cs) {
    final proposal = widget.proposal;
    return ListTile(
      dense: true,
      leading: Icon(ProposalCard.toolIcon(proposal.tool), size: 20),
      title: Text(proposal.summary,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 13)),
      subtitle: Row(
        children: [
          Flexible(
            child: Text('${proposal.tool} · ',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant)),
          ),
          _statusBadge(cs),
        ],
      ),
      trailing: _pending && widget.onGoToApprovals != null
          ? TextButton(
              style: TextButton.styleFrom(
                  minimumSize: const Size(64, 48),
                  tapTargetSize: MaterialTapTargetSize.padded),
              onPressed: widget.onGoToApprovals,
              child: const Text('去审批'))
          : null,
    );
  }

  /// 副信息行：类别 · 工具名 · 状态标（full 与展开式共用）。
  /// [showChevron] 仅 full 卡 onTap!=null 时传 true：16dp 箭头在状态徽标后，
  /// 不占摘要/字段列宽度，不单独成为点击目标（整卡主体 InkWell 为命中区）。
  Widget _metaRow(ColorScheme cs, {bool showChevron = false}) {
    final proposal = widget.proposal;
    final category =
        kToolCategoryLabels[ProposalService.toolCategory(proposal.tool)] ??
            proposal.tool;
    return Row(
      children: [
        Flexible(
          child: Text('$category · ${proposal.tool} · ',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant)),
        ),
        _statusBadge(cs),
        if (showChevron) ...[
          const SizedBox(width: 2),
          ExcludeSemantics(
            child: Icon(Icons.chevron_right,
                size: 16, color: cs.onSurfaceVariant),
          ),
        ],
      ],
    );
  }

  /// 关键 diff 列（full 与展开式共用）。
  Widget _diffColumn(ColorScheme cs) {
    final diff = _diffEntries();
    if (diff.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final e in diff)
            Text('${e.key}: ${e.value}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant)),
        ],
      ),
    );
  }

  /// full 密度的操作区（通过/拒绝 或 撤销/重新提交）。
  Widget? _actionWidget() {
    final proposal = widget.proposal;
    if (_pending) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextButton(
              style: TextButton.styleFrom(
                  minimumSize: const Size(64, 48),
                  tapTargetSize: MaterialTapTargetSize.padded),
              onPressed: widget.onApprove,
              child: const Text('通过')),
          TextButton(
              style: TextButton.styleFrom(
                  minimumSize: const Size(64, 48),
                  tapTargetSize: MaterialTapTargetSize.padded),
              onPressed: widget.onReject,
              child: const Text('拒绝')),
        ],
      );
    }
    if (proposal.status == ProposalStatus.applied && widget.onUndo != null) {
      return TextButton(
          style: TextButton.styleFrom(
              minimumSize: const Size(64, 48),
              tapTargetSize: MaterialTapTargetSize.padded),
          onPressed: widget.onUndo,
          child: const Text('撤销'));
    }
    if (proposal.status == ProposalStatus.superseded &&
        widget.onResubmit != null) {
      return TextButton(
          style: TextButton.styleFrom(
              minimumSize: const Size(64, 48),
              tapTargetSize: MaterialTapTargetSize.padded),
          onPressed: widget.onResubmit,
          child: const Text('重新提交'));
    }
    return null;
  }

  /// 展开式（2026-12）：收起 = 单行标题 + 状态标 + 箭头；点开显示 diff 与操作。
  Widget _buildExpandable(ColorScheme cs) {
    final proposal = widget.proposal;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        InkWell(
          onTap: () => setState(() => _open = !_open),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
            child: Row(
              children: [
                Icon(ProposalCard.toolIcon(proposal.tool),
                    size: 20, color: cs.onSurfaceVariant),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(proposal.summary,
                          // 收起恒单行省略（标题不溢出）；展开显示全文
                          maxLines: _open ? null : 1,
                          overflow:
                              _open ? null : TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 13)),
                      const SizedBox(height: 2),
                      _metaRow(cs),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: _open ? '收起' : '展开',
                  visualDensity: VisualDensity.compact,
                  icon: Icon(_open ? Icons.expand_less : Icons.expand_more),
                  onPressed: () => setState(() => _open = !_open),
                ),
              ],
            ),
          ),
        ),
        if (_open)
          Padding(
            padding: const EdgeInsets.fromLTRB(40, 0, 8, 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _diffColumn(cs),
                Align(
                  alignment: Alignment.centerRight,
                  child: _actionWidget() ?? const SizedBox.shrink(),
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildFull(ColorScheme cs) {
    final proposal = widget.proposal;
    final content = Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
      child: Row(
        children: [
          Icon(ProposalCard.toolIcon(proposal.tool),
              size: 20, color: cs.onSurfaceVariant),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(proposal.summary,
                    maxLines: 2, overflow: TextOverflow.ellipsis),
                const SizedBox(height: 2),
                _metaRow(cs, showChevron: widget.onTap != null),
                _diffColumn(cs),
              ],
            ),
          ),
          if (_actionWidget() case final action?) action,
        ],
      ),
    );
    if (widget.onTap == null) return content;
    return Semantics(
      button: true,
      label: '查看提案详情：${proposal.summary}',
      child: InkWell(
        onTap: widget.onTap,
        borderRadius: BorderRadius.circular(12),
        child: content,
      ),
    );
  }
}
