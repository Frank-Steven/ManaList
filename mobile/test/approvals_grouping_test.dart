import 'package:flutter_test/flutter_test.dart';
import 'package:msgrepo_mobile/models/message.dart';
import 'package:msgrepo_mobile/services/assistant/approvals_grouping.dart';
import 'package:msgrepo_mobile/services/assistant/models.dart';
import 'package:msgrepo_mobile/services/assistant/proposal_service.dart';

/// 待确认区组织逻辑（design-v3-details §3.2/§3.3）：
/// batch 分组、组间排序、工具类型过滤、默认勾选策略。
/// 选择态仅存内存（UI 层），这里测纯函数部分。
void main() {
  ChangeProposal p(String id, String tool,
          {String? batchId,
          String? conversationId = 'c1',
          int createdAt = 1000,
          String status = ProposalStatus.pending,
          Map<String, dynamic> payload = const {}}) =>
      ChangeProposal(
        id: id,
        conversationId: conversationId,
        batchId: batchId,
        tool: tool,
        summary: id,
        payload: payload,
        status: status,
        createdAt: createdAt,
      );

  group('batch 分组', () {
    test('同 batchId 归一组；组内按创建时间升序；组间按组内最新时间降序', () {
      final groups = groupProposalsByBatch([
        p('p1', 'task.create', batchId: 'b1', createdAt: 1000),
        p('p2', 'task.create', batchId: 'b2', createdAt: 2000),
        p('p3', 'task.create', batchId: 'b1', createdAt: 3000),
        p('p4', 'task.create', batchId: 'b2', createdAt: 1500),
      ]);
      expect(groups.map((g) => g.key), ['b1', 'b2'],
          reason: 'b1 组内最新 3000 > b2 的 2000');
      expect(groups[0].proposals.map((x) => x.id), ['p1', 'p3']);
      expect(groups[1].proposals.map((x) => x.id), ['p4', 'p2'],
          reason: '组内按创建时间升序（DAO 已按 created_at ASC 返回）');
    });

    test('缺 batchId 的旧提案各自成组', () {
      final groups = groupProposalsByBatch([
        p('solo-1', 'task.create', batchId: null),
        p('solo-2', 'task.create', batchId: null, createdAt: 2000),
      ]);
      expect(groups.length, 2);
      expect(groups.map((g) => g.key), containsAll(['solo-1', 'solo-2']));
    });
  });

  group('工具类型过滤 chip', () {
    test('任务/笔记/锚点/消息标记四类', () {
      expect(ProposalService.toolCategory('task.create'), 'task');
      expect(ProposalService.toolCategory('task.update'), 'task');
      expect(ProposalService.toolCategory('note.append'), 'note');
      expect(ProposalService.toolCategory('note.create'), 'note');
      expect(ProposalService.toolCategory('anchor.create'), 'anchor');
      expect(ProposalService.toolCategory('anchor.remove'), 'anchor');
      expect(ProposalService.toolCategory('message.set_priority'), 'message');
    });

    test('filterByCategory 只留目标类；null 不过滤', () {
      final list = [
        p('a', 'task.create'),
        p('b', 'note.append'),
        p('c', 'message.set_priority'),
      ];
      expect(
          filterByCategory(list, 'note',
                  categoryOf: ProposalService.toolCategory)
              .map((x) => x.id),
          ['b']);
      expect(
          filterByCategory(list, null, categoryOf: ProposalService.toolCategory)
              .length,
          3);
    });
  });

  group('默认勾选策略（details §3.3）', () {
    test('仅 message.set_priority(junk) 默认勾选', () {
      expect(
          ProposalService.defaultSelected(p('j', 'message.set_priority',
              payload: {'priority': MessagePriority.junk})),
          isTrue);
      expect(
          ProposalService.defaultSelected(p('r', 'message.set_priority',
              payload: {'priority': MessagePriority.red})),
          isFalse,
          reason: '非 junk 的优先级标记不默认勾选');
      expect(ProposalService.defaultSelected(p('t', 'task.create')), isFalse);
      expect(ProposalService.defaultSelected(p('n', 'note.append')), isFalse);
      expect(
          ProposalService.defaultSelected(p('a', 'anchor.create')), isFalse);
    });
  });

  // ===
  // F19：历史状态过滤 / 内部字段判定（纯函数）
  // ===

  group('历史状态过滤（F19）', () {
    test('kHistoryStatusFilters 顺序 = 已生效/已拒绝/失败/已被覆盖，无 pending/approved', () {
      expect(kHistoryStatusFilters, [
        ProposalStatus.applied,
        ProposalStatus.rejected,
        ProposalStatus.failed,
        ProposalStatus.superseded,
      ]);
      expect(kHistoryStatusFilters, isNot(contains(ProposalStatus.pending)));
      expect(kHistoryStatusFilters, isNot(contains(ProposalStatus.approved)));
    });

    test('filterByHistoryStatus：null 全部（含 approved/unknown）保序；各状态只留对应；无匹配空', () {
      final history = [
        p('h-applied', 'task.create', status: ProposalStatus.applied, createdAt: 5),
        p('h-approved', 'task.create', status: ProposalStatus.approved, createdAt: 4),
        p('h-unknown', 'task.create', status: 'archived_legacy', createdAt: 3),
        p('h-rejected', 'note.create', status: ProposalStatus.rejected, createdAt: 2),
        p('h-failed', 'task.update', status: ProposalStatus.failed, createdAt: 1),
        p('h-superseded', 'task.update', status: ProposalStatus.superseded, createdAt: 6),
        p('h-applied-2', 'note.append', status: ProposalStatus.applied, createdAt: 7),
      ];
      expect(filterByHistoryStatus(history, null), same(history),
          reason: 'null → 原列表（全部）含 approved/未知，不丢');
      expect(filterByHistoryStatus(history, null).map((x) => x.id),
          ['h-applied', 'h-approved', 'h-unknown', 'h-rejected', 'h-failed', 'h-superseded', 'h-applied-2']);
      expect(filterByHistoryStatus(history, ProposalStatus.applied).map((x) => x.id),
          ['h-applied', 'h-applied-2'], reason: '只留对应状态，保持输入顺序');
      expect(filterByHistoryStatus(history, ProposalStatus.rejected).map((x) => x.id),
          ['h-rejected']);
      expect(filterByHistoryStatus(history, ProposalStatus.failed).map((x) => x.id),
          ['h-failed']);
      expect(filterByHistoryStatus(history, ProposalStatus.superseded).map((x) => x.id),
          ['h-superseded']);
      expect(filterByHistoryStatus(history, ProposalStatus.pending), isEmpty);
      expect(filterByHistoryStatus(history, 'no-such-status'), isEmpty);
      expect(filterByHistoryStatus(const [], ProposalStatus.applied), isEmpty);
    });

    test('countHistoryByStatus 单遍统计四状态；全部含 approved/未知不计入四项', () {
      final history = [
        p('a1', 'task.create', status: ProposalStatus.applied),
        p('a2', 'task.create', status: ProposalStatus.applied),
        p('r1', 'task.create', status: ProposalStatus.rejected),
        p('f1', 'task.create', status: ProposalStatus.failed),
        p('s1', 'task.create', status: ProposalStatus.superseded),
        p('approved', 'task.create', status: ProposalStatus.approved),
        p('unknown', 'task.create', status: 'archived_legacy'),
      ];
      final counts = countHistoryByStatus(history);
      expect(counts, {
        ProposalStatus.applied: 2,
        ProposalStatus.rejected: 1,
        ProposalStatus.failed: 1,
        ProposalStatus.superseded: 1,
      });
      expect(counts.containsKey(ProposalStatus.pending), isFalse);
      expect(counts.containsKey(ProposalStatus.approved), isFalse);
      expect(history.length, 7, reason: '全部 = _history.length（含 approved/未知）');
      expect(countHistoryByStatus(const []), {
        ProposalStatus.applied: 0,
        ProposalStatus.rejected: 0,
        ProposalStatus.failed: 0,
        ProposalStatus.superseded: 0,
      });
    });
  });

  group('内部字段判定（F19 唯一规则）', () {
    test('base/_undo/任意 _ 前缀为内部字段；普通业务键不是', () {
      expect(isInternalProposalField('base'), isTrue);
      expect(isInternalProposalField('_undo'), isTrue);
      expect(isInternalProposalField('_x'), isTrue);
      expect(isInternalProposalField('_'), isTrue);
      expect(isInternalProposalField('title'), isFalse);
      expect(isInternalProposalField('description'), isFalse);
      expect(isInternalProposalField('startAt'), isFalse);
      expect(isInternalProposalField(''), isFalse);
      expect(isInternalProposalField('my_base'), isFalse);
    });
  });
}
