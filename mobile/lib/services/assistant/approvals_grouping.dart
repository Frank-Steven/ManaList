import 'models.dart';

/// 待确认区的 batch 分组（design-v3-details §3.2）：
/// 一个 AI 回合（batch_id = assistant 消息 id）产出的全部提案为一组。
/// 纯函数，approvals_page 与 approvals_grouping_test 共用。

class ProposalBatch {
  /// 组键：batchId；缺 batchId 的旧数据按提案自身 id 自成一组。
  final String key;
  final String? batchId;
  final String? conversationId;
  final List<ChangeProposal> proposals;

  /// 组内最新提案时间（组排序用）。
  final int latestAt;

  const ProposalBatch({
    required this.key,
    this.batchId,
    this.conversationId,
    required this.proposals,
    required this.latestAt,
  });
}

/// pending 提案按 batch 分组：组内按创建时间升序，组间按组内最新时间降序。
List<ProposalBatch> groupProposalsByBatch(List<ChangeProposal> pending) {
  final byKey = <String, List<ChangeProposal>>{};
  for (final p in pending) {
    byKey.putIfAbsent(p.batchId ?? p.id, () => []).add(p);
  }
  final groups = [
    for (final entry in byKey.entries)
      ProposalBatch(
        key: entry.key,
        batchId: entry.value.first.batchId,
        conversationId: entry.value.first.conversationId,
        proposals: entry.value
          ..sort((a, b) => a.createdAt.compareTo(b.createdAt)),
        latestAt:
            entry.value.map((p) => p.createdAt).reduce((a, b) => a > b ? a : b),
      ),
  ];
  groups.sort((a, b) => b.latestAt.compareTo(a.latestAt));
  return groups;
}

/// 工具类型过滤 chip 的分类标签（details §3.2：任务/笔记/锚点/消息标记）。
const Map<String, String> kToolCategoryLabels = {
  'task': '任务',
  'note': '笔记',
  'anchor': '锚点',
  'message': '消息标记',
  'other': '其他',
};

/// 一组提案按当前选择态/过滤条件的可见性辅助：
/// 返回组内被 [categoryFilter]（null = 不过滤）选中的提案。
List<ChangeProposal> filterByCategory(
        List<ChangeProposal> proposals, String? categoryFilter,
        {required String Function(String tool) categoryOf}) =>
    categoryFilter == null
        ? proposals
        : proposals.where((p) => categoryOf(p.tool) == categoryFilter).toList();

/// 历史区状态筛选 chip 的显示顺序（Q2 A）：已生效 / 已拒绝 / 失败 / 已被覆盖。
/// 不含 pending、approved 与未知遗留状态 —— 它们只在「全部」中照常显示。
const List<String> kHistoryStatusFilters = [
  ProposalStatus.applied,
  ProposalStatus.rejected,
  ProposalStatus.failed,
  ProposalStatus.superseded,
];

/// 历史区状态过滤（纯内存、保持输入顺序）。status == null → 原列表（全部）；
/// 不匹配返回空列表。不改变 _history 排序，也不过滤 pending。
List<ChangeProposal> filterByHistoryStatus(
        List<ChangeProposal> history, String? status) =>
    status == null
        ? history
        : history.where((p) => p.status == status).toList();

/// 内部技术字段（`base` 版本快照、`_undo` 等 `_` 前缀快照）的唯一判定规则：
/// 卡片 diff 预览、详情业务字段、技术区 keys 共用。
bool isInternalProposalField(String key) =>
    key == 'base' || key.startsWith('_');

/// 历史区状态计数（未过滤 _history 单遍统计；只含四个筛选项，不含「全部」）。
Map<String, int> countHistoryByStatus(List<ChangeProposal> history) {
  final counts = <String, int>{for (final s in kHistoryStatusFilters) s: 0};
  for (final p in history) {
    if (counts.containsKey(p.status)) counts[p.status] = counts[p.status]! + 1;
  }
  return counts;
}
