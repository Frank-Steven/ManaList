import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../services/assistant/approvals_grouping.dart';
import '../../../services/assistant/models.dart';
import '../../../services/assistant/proposal_service.dart';
import '../../../services/database.dart';
import '../../shared/app_tokens.dart';
import 'proposal_card.dart';

/// F19：提案只读详情底部抽屉（用户 2026-12-29 批准 Q1–Q5 全 A）。
///
/// - 打开：showModalBottomSheet + DraggableScrollableSheet（.75 初始 / .30 最小 /
///   .95 最大；snap .35/.75/.95；shouldCloseOnMinExtent）。不手写拖拽吸附算法。
/// - 只读：无审批/驳回/撤销/重提按钮；不改任何数据，只按 `${id}_result` 读结果。
/// - 业务字段全展示（排除 base/_ 内部字段）；技术区默认折叠。
/// - 状态徽标/结果左边条/工具图标统一调用 [ProposalCard.statusVisual] /
///   [ProposalCard.toolIcon]，不复制第二套状态或工具图标映射。
Future<void> showProposalDetail(
  BuildContext context, {
  required ChangeProposal proposal,
  required String sourceTitle,
}) {
  final cs = Theme.of(context).colorScheme;
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    isDismissible: true,
    enableDrag: true,
    showDragHandle: false,
    backgroundColor: cs.surfaceContainerLow,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
    ),
    builder: (ctx) => DraggableScrollableSheet(
      initialChildSize: 0.75,
      minChildSize: 0.30,
      maxChildSize: 0.95,
      snap: true,
      snapSizes: const [0.35, 0.75, 0.95],
      shouldCloseOnMinExtent: true,
      expand: false,
      // 同 message_detail_sheet：内嵌 ScaffoldMessenger，复制提示浮在面板上方。
      builder: (ctx, scrollController) => ScaffoldMessenger(
        child: Scaffold(
          backgroundColor: Colors.transparent,
          body: ProposalDetailSheet(
            proposal: proposal,
            sourceTitle: sourceTitle,
            scrollController: scrollController,
          ),
        ),
      ),
    ),
  );
}

/// 详情字段的中文提示（仅详情使用；未知 key 不补文案；沿用已批准原型清单）。
const Map<String, String> kProposalFieldHints = {
  'title': '标题',
  'description': '描述',
  'content': '正文',
  'kind': '类型',
  'startAt': '开始',
  'endAt': '结束',
  'priority': '优先级',
  'dependsOn': '依赖任务',
  'remindKind': '提醒',
  'tags': '标签',
  'checklist': '清单',
  'messageId': '消息 ID',
  'taskId': '任务 ID',
  'done': '已完成',
  'targetType': '目标类型',
  'targetId': '目标 ID',
  'anchorId': '锚点 ID',
};

/// 毫秒时间键（仅当值是数字时按本地时间显示，并保留原值小字；字符串原样）。
const Set<String> kProposalTimeFieldKeys = {
  'startAt',
  'endAt',
  'createdAt',
  'updatedAt',
  'dueAt',
};

/// 本地时间 `yyyy-MM-dd HH:mm`（与原型 fmt 一致；用于 createdAt/resolvedAt/时间字段）。
String formatProposalTimestamp(int ms) {
  final d = DateTime.fromMillisecondsSinceEpoch(ms);
  String two(int v) => v.toString().padLeft(2, '0');
  return '${d.year}-${two(d.month)}-${two(d.day)} ${two(d.hour)}:${two(d.minute)}';
}

/// 详情业务字段：排除 `base` 与全部 `_` 前缀技术字段；保持 payload 插入顺序。
List<MapEntry<String, dynamic>> businessPayloadEntries(
        Map<String, dynamic> payload) =>
    [
      for (final e in payload.entries)
        if (!isInternalProposalField(e.key)) e,
    ];

/// 技术区字段 keys（`base` + 全部 `_` 前缀），保持 payload 插入顺序。
List<String> techPayloadKeys(Map<String, dynamic> payload) => [
  for (final e in payload.entries)
    if (isInternalProposalField(e.key)) e.key,
];

/// 技术区折叠行右侧 tag：无内部键 → 无 base / _undo；有 → 含 base、_undo 等。
String proposalTechTag(List<String> techKeys) =>
    techKeys.isEmpty ? '无 base / _undo' : '含 ${techKeys.join('、')}';

/// 技术块标题：base/_undo 用批准文案，其他内部键原名。
String proposalTechBlockTitle(String key) => switch (key) {
      'base' => 'base（版本快照）',
      '_undo' => '_undo（撤销快照）',
      _ => key,
    };

/// 漂亮 JSON（2 空格缩进；Map/List 用；也用于复制）。
String formatPrettyProposalJson(Object? value) =>
    const JsonEncoder.withIndent('  ').convert(value);

/// 字段显示/复制文本：字符串原文（保留换行）；时间键数字→本地时间；
/// Map/List→pretty JSON；其余 →toString（null 显示 'null'）。
String formatProposalFieldValue(String key, dynamic value) {
  if (value is String) return value;
  if (value is num && kProposalTimeFieldKeys.contains(key)) {
    return formatProposalTimestamp(value.toInt());
  }
  if (value is Map || value is List) return formatPrettyProposalJson(value);
  return '$value';
}

/// 只读提案详情抽屉本体（由 [showProposalDetail] 的 DDS builder 调用）。
class ProposalDetailSheet extends StatefulWidget {
  const ProposalDetailSheet({
    super.key,
    required this.proposal,
    required this.sourceTitle,
    required this.scrollController,
  });

  final ChangeProposal proposal;
  final String sourceTitle;
  final ScrollController scrollController;

  @override
  State<ProposalDetailSheet> createState() => _ProposalDetailSheetState();
}

class _ProposalDetailSheetState extends State<ProposalDetailSheet> {
  String? _resultText;
  bool _techExpanded = false;

  @override
  void initState() {
    super.initState();
    _loadResult();
  }

  /// 只读结果消息：仅 applied/failed/superseded 且来源对话仍在时查一次
  /// `${id}_result`；取不到/异常静默省略整块（不出现空「处理结果」标题）。
  Future<void> _loadResult() async {
    final p = widget.proposal;
    if (p.conversationId == null) return;
    if (p.status != ProposalStatus.applied &&
        p.status != ProposalStatus.failed &&
        p.status != ProposalStatus.superseded) {
      return;
    }
    try {
      final msg = await AppDatabase.instance
          .getChatMessageById('${p.id}_result');
      if (!mounted || msg == null || msg.content.trim().isEmpty) return;
      setState(() => _resultText = msg.content);
    } catch (_) {
      // 结果消息只是补充信息：查询失败不弹错、详情照常可读。
    }
  }

  Future<void> _copy(String text) async {
    try {
      await Clipboard.setData(ClipboardData(text: text));
      if (!mounted) return;
      _toast('已复制');
    } catch (_) {
      if (!mounted) return;
      _toast('复制失败，请手动选中复制');
    }
  }

  void _toast(String text) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(
      content: Text(text),
      duration: const Duration(seconds: 2),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final p = widget.proposal;
    final fields = businessPayloadEntries(p.payload);
    final techKeys = techPayloadKeys(p.payload);
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () {
          Navigator.of(context).maybePop();
        },
      },
      child: Focus(
        autofocus: true,
        child: CustomScrollView(
          controller: widget.scrollController,
          slivers: [
            SliverToBoxAdapter(child: _buildHeader(cs)),
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(AppSpacing.lg, 0, AppSpacing.lg, 24),
              sliver: SliverToBoxAdapter(
                child: _buildBody(cs, fields, techKeys),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 48dp 把手区（32×4 胶囊 top 22）+ 右上 48dp 关闭按钮；都在同一 CustomScrollView
  /// 的 header 内，拖动即滚动，由 DDS 原生驱动高度变化/吸附。
  Widget _buildHeader(ColorScheme cs) {
    return SizedBox(
      height: 48,
      child: Stack(
        children: [
          Positioned(
            top: 22,
            left: 0,
            right: 0,
            child: Center(
              child: Container(
                width: 32,
                height: 4,
                decoration: BoxDecoration(
                  color: cs.onSurfaceVariant.withValues(alpha: 0.4),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
          ),
          Positioned(
            top: 0,
            right: 4,
            child: IconButton(
              tooltip: '关闭',
              padding: EdgeInsets.zero,
              constraints:
                  const BoxConstraints.tightFor(width: 48, height: 48),
              onPressed: () => Navigator.of(context).maybePop(),
              icon: Icon(Icons.close,
                  size: 20, color: cs.onSurfaceVariant),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBody(
    ColorScheme cs,
    List<MapEntry<String, dynamic>> fields,
    List<String> techKeys,
  ) {
    final p = widget.proposal;
    final category = ProposalService.toolCategory(p.tool);
    final categoryLabel = kToolCategoryLabels[category] ?? category;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(ProposalCard.toolIcon(p.tool),
                size: 20, color: cs.onSurfaceVariant),
            const SizedBox(width: AppSpacing.sm),
            Expanded(
              child: Text('$categoryLabel · ${p.tool}',
                  style: TextStyle(
                      fontSize: 13, color: cs.onSurfaceVariant)),
            ),
          ],
        ),
        const SizedBox(height: 6),
        SelectableText(
          p.summary,
          style: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w600,
            height: 1.35,
            color: cs.onSurface,
          ),
        ),
        const SizedBox(height: AppSpacing.sm),
        _statusChip(cs),
        const SizedBox(height: 12),
        _metaRow(cs, '来源', widget.sourceTitle),
        _metaRow(cs, '创建', formatProposalTimestamp(p.createdAt)),
        if (p.resolvedAt != null)
          _metaRow(cs, '处理', formatProposalTimestamp(p.resolvedAt!)),
        if (_resultText != null) ...[
          const SizedBox(height: AppSpacing.lg),
          _sectionTitle(cs, '处理结果'),
          _resultBox(cs, _resultText!),
        ],
        const SizedBox(height: AppSpacing.lg),
        _sectionTitle(cs, '提案内容（${fields.length} 个字段）'),
        if (fields.isEmpty)
          Text('（无业务字段）',
              style: TextStyle(fontSize: 14, height: 1.5, color: cs.onSurface))
        else
          for (var i = 0; i < fields.length; i++)
            _buildField(cs, fields[i], first: i == 0),
        const SizedBox(height: AppSpacing.lg),
        _buildTechSection(cs, techKeys),
      ],
    );
  }

  Widget _statusChip(ColorScheme cs) {
    final (icon, label, color) =
        ProposalCard.statusVisual(cs, widget.proposal.status);
    return Container(
      height: 24,
      padding: const EdgeInsets.fromLTRB(6, 0, 8, 0),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: color),
          const SizedBox(width: 4),
          Text(label,
              style: TextStyle(
                  fontSize: 12, fontWeight: FontWeight.w500, color: color)),
        ],
      ),
    );
  }

  Widget _metaRow(ColorScheme cs, String label, String value) {
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.xs),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label,
              style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
          const SizedBox(width: 12),
          Expanded(
            child: SelectableText(value,
                style: TextStyle(fontSize: 13, color: cs.onSurface)),
          ),
        ],
      ),
    );
  }

  Widget _sectionTitle(ColorScheme cs, String title, {Widget? trailing}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.xs),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 32),
        child: Row(
          children: [
            Expanded(
              child: Text(
                title,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
            if (trailing != null) trailing,
          ],
        ),
      ),
    );
  }

  Widget _resultBox(ColorScheme cs, String text) {
    final ok = text.startsWith('✅');
    final barColor = ProposalCard.statusVisual(
      cs,
      ok ? ProposalStatus.applied : ProposalStatus.failed,
    ).$3;
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: Container(
        width: double.infinity,
        decoration: BoxDecoration(
          color: cs.surfaceContainer,
          border: Border(left: BorderSide(color: barColor, width: 3)),
        ),
        padding: const EdgeInsets.fromLTRB(9, 10, 12, 10),
        child: SelectableText(
          text,
          style: TextStyle(fontSize: 14, height: 1.45, color: cs.onSurface),
        ),
      ),
    );
  }

  Widget _buildField(
    ColorScheme cs,
    MapEntry<String, dynamic> entry, {
    required bool first,
  }) {
    final key = entry.key;
    final value = entry.value;
    final hint = kProposalFieldHints[key];
    const valueStyle = TextStyle(fontSize: 14, height: 1.5);
    Widget valueWidget;
    if (value is Map || value is List) {
      valueWidget = _jsonBlock(cs, formatPrettyProposalJson(value));
    } else if (value is num && kProposalTimeFieldKeys.contains(key)) {
      valueWidget = Wrap(
        crossAxisAlignment: WrapCrossAlignment.end,
        spacing: 6,
        children: [
          SelectableText(
            formatProposalTimestamp(value.toInt()),
            style: valueStyle.copyWith(color: cs.onSurface),
          ),
          Text('$value',
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
        ],
      );
    } else {
      valueWidget = SelectableText(
        formatProposalFieldValue(key, value),
        style: valueStyle.copyWith(color: cs.onSurface),
      );
    }
    return Container(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
      decoration: first
          ? null
          : BoxDecoration(
              border: Border(
                top: BorderSide(color: cs.outlineVariant, width: 1),
              ),
            ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Row(
                  children: [
                    Flexible(
                      child: Text(
                        key,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          color: cs.onSurface,
                        ),
                      ),
                    ),
                    if (hint != null) ...[
                      const SizedBox(width: 6),
                      Text(hint,
                          style: TextStyle(
                              fontSize: 12, color: cs.onSurfaceVariant)),
                    ],
                  ],
                ),
              ),
              IconButton(
                tooltip: '复制 $key 的值',
                padding: EdgeInsets.zero,
                constraints:
                    const BoxConstraints.tightFor(width: 48, height: 48),
                onPressed: () => _copy(formatProposalFieldValue(key, value)),
                icon: const Icon(Icons.copy, size: 16),
                color: cs.onSurfaceVariant,
              ),
            ],
          ),
          valueWidget,
        ],
      ),
    );
  }

  /// 技术区：默认折叠；展开显示 ID 元信息 + 每个内部字段 JSON + 完整 payload。
  Widget _buildTechSection(ColorScheme cs, List<String> techKeys) {
    final p = widget.proposal;
    final tag = proposalTechTag(techKeys);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: () => setState(() => _techExpanded = !_techExpanded),
          child: SizedBox(
            height: 48,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xs),
              child: Row(
                children: [
                  Icon(
                    _techExpanded
                        ? Icons.expand_less
                        : Icons.expand_more,
                    size: 20,
                    color: cs.onSurfaceVariant,
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  Expanded(
                    child: Text(
                      '原始 payload / 技术信息',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w500,
                        color: cs.onSurface,
                      ),
                    ),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  // WV-F19-01：tag 取自然宽（不再与标题各分一半 flex），
                  // 标题拿剩余宽 → 1.0 单行完整、tag 贴右；1.3 空间不足时
                  // 标题单行省略而不是折出孤字。
                  Text(
                    tag,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.end,
                    style: TextStyle(fontSize: 10, color: cs.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          ),
        ),
        if (_techExpanded) ...[
          _metaRow(cs, '提案 ID', p.id),
          _metaRow(cs, '批次 ID', p.batchId ?? '—'),
          _metaRow(cs, '对话 ID', p.conversationId ?? 'null'),
          _metaRow(cs, '状态原文', p.status),
          for (final key in techKeys) ...[
            _jsonSection(cs, proposalTechBlockTitle(key), p.payload[key]),
          ],
          _jsonSection(cs, '完整 payload（原始 JSON）', p.payload),
          const SizedBox(height: AppSpacing.sm),
        ],
      ],
    );
  }

  Widget _jsonSection(ColorScheme cs, String title, Object? value) {
    final text = formatPrettyProposalJson(value);
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _sectionTitle(
            cs,
            title,
            trailing: TextButton(
              style: TextButton.styleFrom(
                minimumSize: const Size(48, 32),
                padding: const EdgeInsets.symmetric(horizontal: 8),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              onPressed: () => _copy(text),
              child: const Text('复制'),
            ),
          ),
          _jsonBlock(cs, text),
        ],
      ),
    );
  }

  /// JSON 块：12sp 等宽、圆角 6、surfaceContainer；最大高 240 可垂直/水平滚动，
  /// 文本可选中（SelectableText）。不撑爆抽屉。
  Widget _jsonBlock(ColorScheme cs, String text) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 2),
      constraints: const BoxConstraints(maxHeight: 240),
      decoration: BoxDecoration(
        color: cs.surfaceContainer,
        borderRadius: BorderRadius.circular(6),
      ),
      clipBehavior: Clip.antiAlias,
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: SelectableText(
            text,
            style: TextStyle(
              fontSize: 12,
              height: 1.5,
              fontFamily: 'monospace',
              color: cs.onSurface,
            ),
          ),
        ),
      ),
    );
  }
}
