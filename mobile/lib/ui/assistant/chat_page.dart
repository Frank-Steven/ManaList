import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:image_picker/image_picker.dart';

import '../../models/conversation.dart';
import '../../models/message.dart';
import '../../services/assistant/assistant_service.dart';
import '../../services/assistant/models.dart';
import '../../services/assistant/screenshot_convention.dart';
import '../../services/app_log.dart';
import '../../services/ai_client.dart';
import '../../services/assistant/assistant_client.dart';
import '../../services/assistant/proposal_executor.dart';
import '../../services/assistant/proposal_service.dart';
import '../../services/database.dart';
import '../../services/library_file_service.dart';
import '../../services/context_window.dart';
import '../../services/model_capabilities.dart';
import '../library/files_page.dart' show libraryFileIcon;
import '../shared/breakpoints.dart';
import 'model_picker.dart';
import 'attachment_picker.dart';
import 'conversation_export.dart';
import 'widgets/attachment_cards.dart';
import 'widgets/assistant_logo.dart';
import 'widgets/chat_appbar.dart';
import 'widgets/code_block.dart';
import 'widgets/collapsible_content.dart';
import 'widgets/input_bar.dart';
import 'widgets/process_section.dart';
import 'widgets/proposal_tray.dart';
import 'widgets/reasoning_pill_row.dart';
import 'widgets/streaming_blocks.dart';
import 'widgets/suggestion_chips.dart';
import 'widgets/tool_steps_group.dart';
import 'widgets/turn_activity_bar.dart';

/// F03（2026-11-03）：从相册批量加截图的单批上限。
const int maxScreenshotsPerBatch = 6;

/// F03：超出上限时只取前 [maxScreenshotsPerBatch] 张（纯函数，便于单测）。
List<T> clampScreenshotBatch<T>(List<T> picked) =>
    picked.length <= maxScreenshotsPerBatch
        ? List<T>.of(picked)
        : picked.sublist(0, maxScreenshotsPerBatch);

// F03 Step2/3：截图整理约定已下沉到
// services/assistant/screenshot_convention.dart（UI 横幅与模型系统前言共用）。

/// 决定本回合要发送的文本（纯函数，便于单测）。
///
/// 2026-12（用户定稿，取代 F03 的「空文本+截图 → 注入默认指令」）：
/// 允许单独发送文件/图片——**有任何附件即可空文本发送**，且不再注入
/// 「帮我整理这些截图」之类的默认话语：用户消息正文就是空的，
/// 消息流里只显示附件卡、不显示空气泡；模型侧仍有系统前言约定
/// （screenshot_convention，只进模型不进用户消息）。
///
/// - 有文本 → 原文（仅 trim）；
/// - 无文本但有附件 → ''（空文本随附件发送）；
/// - 无文本也无附件 → null，调用方应拒绝发送（纯空不可发）。
String? outgoingTextFor({
  required String typed,
  required bool hasAttachments,
}) {
  final text = typed.trim();
  if (text.isNotEmpty) return text;
  return hasAttachments ? '' : null;
}

/// 对话页（assistant-v4-ui §3，2026-11-08 重设计）：
///
/// 呈现：助理消息为**全宽时间线**（不再用气泡），用户消息保留右对齐
/// primary pill；时间戳不常驻，收进长按菜单「详情」。空对话显示情境化
/// 建议 chips（suggestion_chips.dart，按真实数据生成）。
///
/// 结构（组件拆分决策）：壳只持有回合订阅与消息状态，呈现下沉为
/// ChatAppBar（顶栏 + 切模型后果 sheet）/ ChatInputBar（附件条、
/// `/` 指令面板、发送/停止键）/ SuggestionChips 等独立组件。
///
/// 回合 pump 由 AssistantService 自持：离开本页回合继续跑（多对话并行），
/// 回来时经 turnOf 重新订阅在途回合。回合进行中允许切换模型，但先弹
/// 后果说明 sheet（assistant-v4-ui §3.2）。
///
/// 消息操作（长按）：复制 / 详情；Agent 回复可重试；用户消息可编辑/撤回——
/// 三者都删除后续消息（pending 提案一并撤销），编辑/重试随后重跑回合。
///
/// 附件 bar 即草稿附件（DB v9 conversations.draft_attachments）：打开对话时
/// 从草稿加载，附件选择器与 chip 移除都写透到草稿；发送时草稿随消息落
/// chat_messages.attachments 并清空。
class ChatPage extends StatefulWidget {
  final Conversation conversation;

  /// 搜索定位（assistant-v4-ui §2.3）：从对话列表搜索结果进入时，
  /// 首帧后滚动到该消息并高亮。
  final String? initialScrollToMessageId;

  /// 2026-12 ux-improvements §5.1：助理主页把对话列表做成 Drawer 挂在
  /// 本页 Scaffold 上（AppBar 自动出汉堡菜单）；独立 push 使用时为 null。
  final Widget? drawer;

  /// Drawer 开关回调（容器用来在打开时刷新列表）。
  final void Function(bool isOpen)? onDrawerChanged;

  /// 删除当前对话后的处理（§5.1 主页模式：容器切到新建草稿；
  /// null = 旧行为 pop 路由）。
  final VoidCallback? onDeleted;

  const ChatPage({
    super.key,
    required this.conversation,
    this.initialScrollToMessageId,
    this.drawer,
    this.onDrawerChanged,
    this.onDeleted,
  });

  @override
  State<ChatPage> createState() => ChatPageState();
}

class ChatPageState extends State<ChatPage> {
  final _input = TextEditingController();
  final _scroll = ScrollController();

  /// 跟随到底开关（2026-12 用户定稿）：流式期间允许上滚——
  /// 用户滚离底部（>50dp）后停止自动跟随，回到底部附近自动恢复；
  /// 自己发消息时强制回底。替代原先每个流事件无条件 jumpTo 的锁底行为。
  bool _followBottom = true;

  /// 搜索定位目标（§2.3）：非 null 时在消息流里高亮该条并滚动到位。
  String? _searchHitMessageId;
  final _searchHitKey = GlobalKey();
  bool _searchHitScrolled = false;

  List<ChatMessage> _messages = [];

  /// assistant 消息 id → 该回合落库的提案（内联卡片）。
  Map<String, List<ChangeProposal>> _proposalsByBatch = {};

  /// 当前回合的流式分段（思考块/工具块/正文段，按产生顺序）。
  List<ChatStreamSegment> _segments = [];

  /// 当前文本段在回合累计可见文本中的起点（段间由思考/工具块切分）。
  int _textBaseOffset = 0;
  String _lastFullText = '';
  ChatStreamSegment? _currentTextSeg;

  /// 状态秒数刷新（思考中 Ns / 执行中 Ns，等宽数字）。
  Timer? _statusTimer;

  /// 历史工具消息的展开状态（messageId 集合）。
  final Set<String> _expandedToolMsgIds = {};

  /// F33：历史内层「思考」的**显式展开覆盖**（按 thinkKey）。
  ///
  /// 语义：键不存在 = 默认展开（外层「过程」第一次展开即可见正文）；
  /// 用户点过一次即写入显式 bool，之后外层收起再展开保留该选择。
  /// 与工具块的 [_expandedToolMsgIds]（默认折叠）分开，互不干扰。
  final Map<String, bool> _thinkingExpandedOverrides = {};

  /// 附件展示元数据缓存：'type:id' → 标题/图标/文件实体。
  final Map<String, AttachmentMeta> _attachmentMeta = {};

  /// 在途回合（pump 由服务自持；本页只是事件的订阅者）。
  AssistantTurnHandle? _turn;
  StreamSubscription<AssistantEvent>? _turnSub;

  String? _errorText;

  /// 回合错误时的端点诊断行（assistant-v4-ui §5.3）：
  /// 当前生效端点持久化的上次测试结果，与模型选择器/配置向导同源。
  String? _errorDiag;
  List<ChatAttachment> _pendingAttachments = [];
  late Conversation _conversation;

  /// task-50（2026-11-03）：`modelConfigId` 解析后的可读名称。
  /// null = 还在解析；解析失败/已失效会写成「模型配置已失效」，绝不回退显示 id。
  String? _modelDisplayName;

  // ---- F36：思考强度（对话级临时覆盖，不写回端点）----
  /// 能力判定用的模型名（远程端点的 model，或 desktop 模型 id）。
  String? _capabilityModel;

  /// 端点自身配置的推理档位（null = 未配置/自动）。
  String? _endpointReasoning;

  /// F41：端点手动配置的上下文窗口（tokens；null = 未配置）。
  int? _endpointContextWindow;

  /// F44：连通性测试时上游 /models 自报的窗口（null = 上游没给）。
  int? _endpointReportedContextWindow;

  /// F41/F44：解析出的上下文窗口（上限 + 来源），圆环与面板都用它。
  /// F44 优先级：端点自报 > 模型表 > 用户自填 > 32k 兜底。
  ContextWindowInfo get _contextWindow => resolveContextWindow(
        model: _capabilityModel ?? '',
        fromEndpoint: _endpointReportedContextWindow,
        configured: _endpointContextWindow,
      );

  /// 本对话的临时覆盖：null = 跟随端点默认；用户只改这里，不写回端点。
  String? _reasoningOverride;



  /// 该模型是否支持推理强度（不支持时隐藏思考强度胶囊）。
  bool get _reasoningSupported => resolveReasoningSupport(
        model: _capabilityModel ?? '',
        configured: _endpointReasoning,
      );

  /// 本回合真正生效的档位：对话级覆盖优先，其次端点配置。
  /// 打开档位面板（标准底部弹层：点空白即可关闭，且不会因为内联插入
  /// 导致布局位移/状态错乱——真机曾出现「只能打开一次」）。
  Future<void> _openReasoningPanel() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => ReasoningPanel(
        selected: _effectiveReasoning,
        onSelect: (level) {
          setState(() => _reasoningOverride = level);
          Navigator.of(sheetContext).pop();
        },
        onClose: () => Navigator.of(sheetContext).pop(),
      ),
    );
  }

  String? get _effectiveReasoning =>
      _reasoningOverride ?? _endpointReasoning;

  /// F40：本会话最近一次**上游真实** usage（null = 还没有 → 圆环用估算）。
  /// 不落库：重新进入对话页时从 null 开始，按估算显示（如实标注口径）。
  ChatUsage? _realUsage;

  /// F40：圆环实际使用的 token 数——真实 promptTokens 优先，否则回退估算。
  /// 上游偶发回全 0（例如某些代理不填 usage），此时按估算显示，避免误报 0%。
  int get _contextUsedTokens {
    final real = _realUsage?.promptTokens ?? 0;
    return real > 0 ? real : _approxContextTokens;
  }

  /// 传给圆环/sheet 的真实 usage（全 0 时按没有处理，口径与估算保持一致）。
  ChatUsage? get _usageForDisplay =>
      (_realUsage?.promptTokens ?? 0) > 0 ? _realUsage : null;

  /// 上下文圆环的**近似**用量：历史字符 / 4 + 草稿附件 token 估算。
  int get _approxContextTokens {
    var chars = 0;
    for (final m in _messages) {
      chars += m.content.length;
    }
    return estimateContextTokens(
      historyChars: chars,
      attachmentTokens:
          _pendingAttachments.isEmpty ? 0 : _pendingAttachmentTokens,
    );
  }

  /// 空对话建议 chips（assistant-v4-ui §3.8）；非空对话恒为空表。
  List<String> _suggestions = [];

  bool get _busy => _turn != null;

  // F21 第②阶段：主进行态条的状态（真实阶段 + 真实已完成步数）。
  TurnPhase _phase = TurnPhase.starting;
  int _completedToolSteps = 0;

  /// 当前对话的全部 pending 提案（ux-improvements §5.3：托盘数据源，
  /// 按批次插入顺序摊平）。
  List<ChangeProposal> get _pendingProposals => [
        for (final list in _proposalsByBatch.values)
          ...list.where((p) => p.status == ProposalStatus.pending),
      ];

  /// 托盘审批执行中（防连点，与 approvals_page 同口径）。
  bool _proposalBusy = false;

  /// 托盘原地审批（F3 §3.1-4：通过 = 中振；拒绝不振）。
  Future<void> _approveProposal(ChangeProposal p) async {
    HapticFeedback.mediumImpact();
    setState(() => _proposalBusy = true);
    try {
      final exec = await ProposalExecutor.instance.approve(p.id);
      if (mounted && !exec.ok) _showSnack(exec.message);
    } catch (e) {
      if (mounted) _showSnack('操作失败：$e');
    } finally {
      if (mounted) setState(() => _proposalBusy = false);
    }
    await _reload();
  }

  Future<void> _rejectProposal(ChangeProposal p) async {
    setState(() => _proposalBusy = true);
    try {
      await ProposalExecutor.instance.reject(p.id);
    } catch (e) {
      if (mounted) _showSnack('操作失败：$e');
    } finally {
      if (mounted) setState(() => _proposalBusy = false);
    }
    await _reload();
  }

  /// 批量审批（2026-12 用户定稿：会话内提案支持全部通过/全部放弃）。
  /// 逐条走 ProposalExecutor，与单条完全同口径（逐条落库、逐条校验），
  /// 失败不中断后续，结束统一提示失败数并刷新。
  Future<void> _approveAllProposals() async {
    final all = _pendingProposals;
    if (all.isEmpty) return;
    HapticFeedback.mediumImpact();
    setState(() => _proposalBusy = true);
    var failed = 0;
    try {
      for (final p in all) {
        try {
          final exec = await ProposalExecutor.instance.approve(p.id);
          if (!exec.ok) failed++;
        } catch (_) {
          failed++;
        }
      }
      if (mounted && failed > 0) _showSnack('$failed 条提案执行失败');
    } finally {
      if (mounted) setState(() => _proposalBusy = false);
    }
    await _reload();
  }

  Future<void> _rejectAllProposals() async {
    final all = _pendingProposals;
    if (all.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('放弃全部提案'),
        content: Text('放弃全部 ${all.length} 条待确认提案？此操作不可撤销。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('全部放弃'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    setState(() => _proposalBusy = true);
    try {
      for (final p in all) {
        try {
          await ProposalExecutor.instance.reject(p.id);
        } catch (_) {
          // 放弃失败不阻塞其余；刷新后状态自明
        }
      }
    } finally {
      if (mounted) setState(() => _proposalBusy = false);
    }
    await _reload();
  }

  @override
  void initState() {
    super.initState();
    _conversation = widget.conversation;
    _searchHitMessageId = widget.initialScrollToMessageId;
    _scroll.addListener(_onScrollFollow);
    _reload();
    // task-50：模型名称异步解析，不阻塞首帧
    unawaited(_refreshModelDisplayName());
    // 2026-12 状态根治：提案状态全局通知（他处审批/拒绝/新提案也要刷新托盘）
    ProposalService.instance.proposalsVersion
        .addListener(_onProposalsChanged);
    // 多 Agent 并行：离开页面回合不死，回来时重新接上在途回合
    final active =
        AssistantService.instance.turnOf(widget.conversation.id);
    if (active != null) _attachTurn(active);
  }

  @override
  void dispose() {
    ProposalService.instance.proposalsVersion
        .removeListener(_onProposalsChanged);
    // 只退订，不取消回合（服务自持 pump；要取消用停止按钮）
    _turnSub?.cancel();
    _statusTimer?.cancel();
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  /// 提案状态全局变化（2026-12 状态根治）：任何页面的审批/拒绝/撤销/新提案
  /// 都会走到这里，本页不再只在自己操作后才刷新（托盘/内联计数才不会脱节）。
  void _onProposalsChanged() {
    if (mounted) unawaited(_reload());
  }

  /// 供容器（助理主页 / HomeShell 切页）刷新：消息、草稿附件、提案全量重拉。
  Future<void> reload() => _reload();

  Future<void> _reload() async {
    final db = AppDatabase.instance;
    final messages = await db.getChatMessages(_conversation.id);
    final proposals = await db.proposalsForConversation(_conversation.id);
    final byBatch = <String, List<ChangeProposal>>{};
    for (final p in proposals) {
      if (p.batchId != null) byBatch.putIfAbsent(p.batchId!, () => []).add(p);
    }
    final conv = await db.getConversationById(_conversation.id);
    if (!mounted) return;
    setState(() {
      _messages = messages;
      _proposalsByBatch = byBatch;
      if (conv != null) {
        final prevModelId = _conversation.modelConfigId;
        _conversation = conv;
        // task-50：模型被切换时先清掉旧名称，避免短暂显示上一个接口名
        if (conv.modelConfigId != prevModelId) _modelDisplayName = null;
        // 草稿附件是附件 bar 的唯一事实源（库页「发送给助理」会追加到这里）
        _pendingAttachments = conv.draftAttachments;
      }
    });
    await _resolveAttachmentMeta();
    if (!_maybeScrollToSearchHit()) _scrollToBottom();
    // task-50：模型可能被切换过，重新解析显示名（异步，不影响列表渲染）
    unawaited(_refreshModelDisplayName());
    // 空对话：按真实数据生成建议 chips（§3.8）
    if (messages.isEmpty) {
      unawaited(_refreshSuggestions());
    } else if (_suggestions.isNotEmpty && mounted) {
      setState(() => _suggestions = []);
    }
  }

  /// 建议 chips 数据源：收件箱未处理数 + 今天的进行中任务数。
  Future<void> _refreshSuggestions() async {
    final db = AppDatabase.instance;
    try {
      final pending = await db.countMessages(status: MessageStatus.pending);
      final now = DateTime.now();
      final dayStart = DateTime(now.year, now.month, now.day);
      final todayTasks = await db.getTasksOverlapping(
          dayStart.millisecondsSinceEpoch,
          dayStart.add(const Duration(days: 1)).millisecondsSinceEpoch);
      if (!mounted || _messages.isNotEmpty) return;
      setState(() {
        _suggestions = suggestionPrompts(
            pendingMessages: pending, todayOpenTasks: todayTasks.length);
      });
    } catch (e, st) {
      AppLog.instance.warn('chat.suggestions', e, st);
    }
  }

  /// task-50（2026-11-03）：把 `modelConfigId` 解析成可读名称。
  ///
  /// 顺序：① 本地远程接口（`AiEndpoint.id == id` → `name`）；
  /// ② 桌面在线时 `/v1/models`（`DesktopModelEntry.id == id` → `name`）；
  /// ③ 都找不到 → 「模型配置已失效」。**任何情况下都不显示 id/指纹**。
  ///
  /// F36：同一次解析顺便缓存「能力判定用的模型名」与「端点配置的推理档位」，
  /// 供输入区上方的思考强度胶囊判断是否显示（不额外发请求）。
  Future<void> _refreshModelDisplayName() async {
    final id = _conversation.modelConfigId;
    String? capModel;
    String? capReasoning;
    int? capContextWindow;
    int? capReportedContextWindow;
    if (id == null || id.isEmpty) {
      // 默认模型：取默认远程端点（可能没有 → 能力判定按未知处理）。
      try {
        final ep = await AiClient.instance.defaultRemoteEndpoint();
        capModel = ep?.model;
        capReasoning = ep?.reasoning;
        capContextWindow = ep?.contextWindow;
        capReportedContextWindow = ep?.contextWindowFromEndpoint;
      } catch (e, st) {
        AppLog.instance.warn('chat.default-model', e, st);
      }
      if (!mounted) return;
      setState(() {
        _modelDisplayName = '默认模型';
        _capabilityModel = capModel;
        _endpointReasoning = capReasoning;
        _endpointContextWindow = capContextWindow;
        _endpointReportedContextWindow = capReportedContextWindow;
      });
      return;
    }
    String? name;
    try {
      for (final e in await AiClient.instance.getRemoteEndpoints()) {
        if (e.id == id) {
          name = e.name;
          capModel = e.model;
          capReasoning = e.reasoning;
          capContextWindow = e.contextWindow;
          capReportedContextWindow = e.contextWindowFromEndpoint;
          break;
        }
      }
      if ((name == null || name.trim().isEmpty) &&
          await AiClient.instance.isDesktopOnline()) {
        final result = await AssistantClient.instance.getDesktopModels();
        for (final m in result.models) {
          if (m.id == id) {
            name = m.name;
            break;
          }
        }
      }
    } catch (e, st) {
      // 解析失败按「未解析出来」处理：不阻塞、不回退显示 id
      AppLog.instance.warn('chat.model-name', e, st);
    }
    if (!mounted) return;
    final trimmed = name?.trim();
    setState(() {
      _modelDisplayName =
          (trimmed != null && trimmed.isNotEmpty) ? trimmed : '模型配置已失效';
      _capabilityModel = capModel ?? id;
      _endpointReasoning = capReasoning;
      _endpointContextWindow = capContextWindow;
      _endpointReportedContextWindow = capReportedContextWindow;
    });
  }

  /// 顶栏模型行文案：解析中先显示占位，**绝不闪现 id**。
  String get _modelLabel {
    if (_conversation.modelConfigId == null ||
        _conversation.modelConfigId!.isEmpty) {
      return '默认模型';
    }
    return _modelDisplayName ?? '加载中…';
  }

  /// 解析消息/草稿附件的展示元数据（标题/图标/文件实体）。
  Future<void> _resolveAttachmentMeta() async {
    final want = <String, ChatAttachment>{};
    void collect(List<ChatAttachment> list) {
      for (final a in list) {
        want.putIfAbsent('${a.type}:${a.id}', () => a);
      }
    }

    for (final m in _messages) {
      collect(m.attachments);
    }
    collect(_pendingAttachments);
    var changed = false;
    for (final e in want.entries) {
      if (_attachmentMeta.containsKey(e.key)) continue;
      _attachmentMeta[e.key] = await _loadAttachmentMeta(e.value);
      changed = true;
    }
    if (changed && mounted) setState(() {});
  }

  Future<AttachmentMeta> _loadAttachmentMeta(ChatAttachment a) async {
    final db = AppDatabase.instance;
    switch (a.type) {
      case ChatAttachmentType.file:
        final f = await db.getFileById(a.id);
        // B29：实体查不到（文件被删/归档丢行）→ 不静默 0，UI 显示「文件已失效」。
        if (f == null) {
          return const AttachmentMeta(
            title: '文件',
            icon: Icons.insert_drive_file_outlined,
            missing: true,
          );
        }
        final isImage = isImageAttachment(f);
        return AttachmentMeta(
          title: f.name,
          icon: libraryFileIcon(f),
          file: f,
          // 文本文件按字节数近似字符数（预算条保守估算）；
          // B29：size 为 NULL（旧数据）时给保守下界，别让附件贡献 0。
          // F22：图片**绝不**用字节数——50KB JPEG 会被算成 2.5 万 token；
          // 图片改走 imageTokens（按内联后 1024 长边的像素面积估算，无参即 1400 兜底）。
          chars: isImage ? null : (f.size ?? kUnknownTextAttachmentChars),
          imageTokens: isImage ? estimateImageTokens() : null,
        );
      case ChatAttachmentType.note:
        final n = await db.getNoteById(a.id);
        return AttachmentMeta(
            title: n?.title ?? '笔记',
            icon: Icons.note_outlined,
            chars: n?.content.length);
      default:
        final m = await db.getMessageById(a.id);
        return AttachmentMeta(
            title: m?.title ?? '消息',
            icon: Icons.mail_outline,
            chars: m == null ? null : m.title.length + m.body.length);
    }
  }

  AttachmentMeta? _metaOf(ChatAttachment a) =>
      _attachmentMeta['${a.type}:${a.id}'];

  /// 草稿附件的 token 估算合计（assistant-v4-ui §3.6 预算条）：
  /// 图片走 imageTokens（内联后像素估算，F22），其余类型字符/2（CJK 保守估计）；
  /// 元数据未解析或对象已删的按 0 计。
  int get _pendingAttachmentTokens => sumAttachmentTokens(
        _pendingAttachments.map(_metaOf),
      );

  void _onScrollFollow() {
    if (!_scroll.hasClients) return;
    final pos = _scroll.position;
    _followBottom = pos.maxScrollExtent - pos.pixels <= 50;
  }

  void _scrollToBottom({bool force = false}) {
    if (!force && !_followBottom) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  /// 搜索定位（§2.3）：命中消息在列表里时接管首屏滚动，滚动到该条。
  /// 返回 true 表示已接管（不再滚到底）。
  bool _maybeScrollToSearchHit() {
    final id = _searchHitMessageId;
    if (id == null || _searchHitScrolled) return false;
    if (!_messages.any((m) => m.id == id)) return false;
    _searchHitScrolled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = _searchHitKey.currentContext;
      if (ctx != null) {
        Scrollable.ensureVisible(ctx,
            duration: const Duration(milliseconds: 300),
            curve: Curves.easeOutCubic,
            alignment: 0.2);
      }
    });
    return true;
  }

  /// B32：草稿附件写入的**唯一入口**——setState + 落库 + 立即解析元数据。
  ///
  /// 之前 `_pickAttachments` 只 setState + 落库、没调 `_resolveAttachmentMeta()`，
  /// 于是新附件在 `_attachmentMeta` 里没有 key → `_metaOf` 返回 null → 预算算 0、
  /// 卡片标题退化成 UUID。重进会话时走初始加载的 resolve 才恢复正常。
  Future<void> _applyPendingAttachments(List<ChatAttachment> next,
      {bool persist = true}) async {
    setState(() => _pendingAttachments = next);
    if (persist) {
      // ux-improvements §5.2：草稿对话加附件 = 「已有内容」→ 落库后才能写草稿列。
      if (next.isNotEmpty) {
        await AssistantService.instance
            .ensureConversationPersisted(_conversation);
      }
      await AppDatabase.instance
          .setConversationDraftAttachments(_conversation.id, next);
    }
    await _resolveAttachmentMeta();
  }

  Future<void> _pickAttachments() async {
    final picked = await Navigator.of(context).push<List<ChatAttachment>>(
      MaterialPageRoute(
          builder: (_) => AttachmentPickerPage(selected: _pendingAttachments)),
    );
    if (picked != null && mounted) {
      // B32：立即解析元数据（预算/卡片标题当场就对，不必重进会话）。
      await _applyPendingAttachments(picked);
    }
  }

  /// F03 Step1（2026-11-03）：从相册多选截图 → 逐张复制进 attachment_store，
  /// 元数据写入 files 表，再加入当前对话的草稿附件。
  /// v17（2026-12，用户定稿）：对话内上传的图片 `hidden: true` —— 随对话
  /// 存储、不在库（文件分区）中显示；不再被任何消息/草稿引用时自动清理。
  ///
  /// 约束：单批最多 [maxScreenshotsPerBatch] 张（超出部分提示分批添加）；
  /// 逐张失败不阻塞其它图，失败数与超限数都会通过 SnackBar 可见反馈。
  Future<void> _pickScreenshots() async {
    if (_busy) return;
    List<XFile> picked;
    try {
      picked = await ImagePicker().pickMultiImage();
    } catch (e, st) {
      AppLog.instance.warn('chat.pickScreenshots', e, st);
      _showSnack('无法打开相册，请改用「附件」入口选图');
      return;
    }
    if (picked.isEmpty) return; // 用户取消
    final batch = clampScreenshotBatch(picked);
    final overflow = picked.length - batch.length;
    final added = <ChatAttachment>[];
    var failed = 0;
    for (final x in batch) {
      final file = await LibraryFileService.instance.importFromPath(
        x.path,
        name: x.name,
        mimeType: x.mimeType,
        hidden: true,
      );
      if (file == null) {
        failed++;
        continue;
      }
      added.add(ChatAttachment(type: ChatAttachmentType.file, id: file.id));
    }
    if (!mounted) return;
    if (added.isEmpty) {
      _showSnack('截图导入失败，请重试或改用「附件」入口');
      return;
    }
    // B32：同样走唯一入口（里面已包含落库 + resolve）。
    await _applyPendingAttachments([..._pendingAttachments, ...added]);
    if (!mounted) return;
    final parts = <String>['已加入 ${added.length} 张截图'];
    if (overflow > 0) {
      parts.add('单次最多 $maxScreenshotsPerBatch 张，其余 $overflow 张请分批添加');
    }
    if (failed > 0) parts.add('$failed 张导入失败');
    _showSnack(parts.join('；'));
  }

  void _removeAttachment(ChatAttachment a) {
    setState(() => _pendingAttachments.remove(a));
    AppDatabase.instance.setConversationDraftAttachments(
        _conversation.id, _pendingAttachments);
    // v17：对话内图片（hidden）从草稿移除且不再被引用时清理，不留下孤儿文件
    if (a.type == ChatAttachmentType.file) {
      unawaited(
          LibraryFileService.instance.deleteUnreferencedHiddenFiles([a.id]));
    }
  }

  void _showSnack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  /// 草稿里是否含图片附件（决定是否显示 F03 的截图约定/敏感信息提示）。
  /// 与草稿 chip 能否预览共用 [isPreviewableImage]，避免两处 mime 判断漂移。
  bool get _hasScreenshotAttachments =>
      _pendingAttachments.any((a) => isPreviewableImage(_metaOf(a)));

  Widget _buildScreenshotsHint(ColorScheme cs) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      color: cs.surfaceContainerHigh,
      child: Text(
        screenshotsConventionHint(),
        style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
      ),
    );
  }

  /// 切换模型（assistant-v4-ui §3.2 决策）：回合进行中先弹后果说明
  /// sheet；确认后（或无在途回合时直接）进模型选择器（选择模式）。
  Future<void> _switchModel() async {
    if (_busy) {
      final proceed = await showModelSwitchConsequences(context);
      if (!proceed || !mounted) return;
    }
    final selected = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (_) => ModelPickerPage(
          selectionMode: true,
          currentModelConfigId: _conversation.modelConfigId,
        ),
      ),
    );
    if (selected == null || !mounted) return;
    await AppDatabase.instance
        .setConversationModel(_conversation.id, selected.isEmpty ? null : selected);
    await _reload();
    if (mounted) _showSnack('下一条消息起使用 $_modelLabel');
  }

  // ---- 顶栏菜单动作 ----

  Future<void> _rename() async {
    final controller = TextEditingController(text: _conversation.title);
    final saved = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('重命名对话'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(labelText: '标题'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.of(dialogContext).pop(controller.text.trim()),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (saved == null || saved.isEmpty || !mounted) return;
    await AppDatabase.instance.renameConversation(_conversation.id, saved);
    await _reload();
  }

  /// 导出对话为 markdown 文件（落文件区，note_export 来源）。
  Future<void> _export() async {
    try {
      final name = await exportConversationToMarkdown(_conversation,
          modelLabel: _modelLabel);
      _showSnack('已导出到文件区：$name');
    } catch (e, st) {
      AppLog.instance.warn('chat.export', e, st);
      _showSnack('导出失败：$e');
    }
  }

  /// 清空上下文重开：删除本对话全部消息记录，待确认提案保留。
  Future<void> _clearAndRestart() async {
    if (_busy) return;
    final confirm = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('清空重开'),
        content: const Text('删除本对话的全部消息记录？待确认提案会保留在待确认区。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;
    await AppDatabase.instance.deleteChatMessages(
        _messages.map((m) => m.id).toList());
    // F40：清空对话后旧的真实 usage 已无意义，回到估算口径。
    _realUsage = null;
    await _reload();
  }

  Future<void> _deleteConversation() async {
    if (_busy) return;
    // 2026-12（用户要求）：有待确认提案时确认文案要明确数量与去向。
    final message = await AssistantService.instance
        .conversationDeletionMessage(_conversation);
    if (!mounted) return;
    final confirm = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除对话'),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;
    // 删除走服务侧唯一入口（取消在途回合 + 清理对话内图片 + 提案归属通知）
    await AssistantService.instance.deleteConversation(_conversation.id);
    if (!mounted) return;
    // §5.1 主页模式没有可 pop 的路由：由容器切换到新建草稿。
    if (widget.onDeleted != null) {
      widget.onDeleted!();
    } else {
      Navigator.of(context).pop();
    }
  }

  // ---- 回合订阅（pump 在服务侧，本页只渲染事件） ----

  void _attachTurn(AssistantTurnHandle handle) {
    _turnSub?.cancel();
    _turn = handle;
    _phase = handle.phase.value;
    handle.phase.addListener(_onTurnPhaseChanged);
    _startStatusTimer();
    // 2026-12 状态根治：订阅新事件之前，先把服务侧已流出的事件历史
    // 回放一遍——broadcast 流不回放，离开页面期间的正文/工具块只存在
    // 服务侧缓冲里；不回放则切回页面时流式区从空白重来
    // （「切换对话再切回来，正在输出的内容消失」的根因）。
    _replayTurnHistory(handle.eventHistory);
    _turnSub = handle.events.listen(_onTurnEvent);
  }

  /// 回放服务侧事件历史重建流式分段：逐事件做与 [_onTurnEvent] 相同的
  /// 状态变更，但不发 setState 风暴（末尾一次刷新 + 按需一次重载）。
  void _replayTurnHistory(List<AssistantEvent> history) {
    if (history.isEmpty) return;
    var needsReload = false;
    for (final ev in history) {
      switch (ev) {
        case AssistantTurnStarted():
          _completedToolSteps = 0;
          needsReload = true;
        case AssistantThinkingDelta():
          _updateThinkingSegment(ev);
        case AssistantTextDelta():
          _updateTextSegment(ev.fullText);
        case AssistantToolBlockStarted():
          _sealTextSegment();
          _segments.add(ChatStreamSegment(
              kind: ChatStreamSegmentKind.tool, startedAt: DateTime.now())
            ..blockIndex = ev.index);
        case AssistantProposalCreated():
          _settleToolSegment(
            index: _blockIndexOfProposal(ev.proposal),
            toolName: ev.proposal.tool,
            summary: ev.proposal.summary,
            status: '待确认',
          );
          needsReload = true;
        case AssistantToolMessage():
          final failed = ev.content.startsWith('一个动作未能理解');
          if (!failed) _completedToolSteps++;
          _settleToolSegment(
            index: ev.blockIndex,
            status: failed ? '未能理解，已跳过' : kToolStatusDone,
            detail: ev.content,
            failed: failed,
          );
          needsReload = true;
        case AssistantTurnError():
          _errorText = ev.message;
        case AssistantTurnDone():
          break; // 在途回合的历史不含 done（结束后已从在途表移除）；防御性忽略
      }
    }
    setState(() {});
    if (needsReload) unawaited(_reload());
    _scrollToBottom();
  }

  /// 阶段变化 → 主进行态条文案（ValueNotifier 回调，可能在 build 之外）。
  void _onTurnPhaseChanged() {
    if (!mounted) return;
    final next = _turn?.phase.value;
    if (next == null || next == _phase) return;
    setState(() => _phase = next);
  }

  void _detachTurn() {
    _turnSub?.cancel();
    _turnSub = null;
    _turn?.phase.removeListener(_onTurnPhaseChanged);
    _turn = null;
    _statusTimer?.cancel();
    // B22：回合结束把阶段落到 done，避免活动条按残留阶段常驻。
    _phase = TurnPhase.done;
  }

  void _onTurnEvent(AssistantEvent ev) {
    if (!mounted) return;
    switch (ev) {
      case AssistantTurnStarted():
        // 用户消息与 assistant 占位已落库：立即刷新，自己的消息马上上屏
        setState(() => _completedToolSteps = 0);
        _reload();
      case AssistantThinkingDelta():
        setState(() => _updateThinkingSegment(ev));
        _scrollToBottom();
      case AssistantTextDelta():
        setState(() => _updateTextSegment(ev.fullText));
        _scrollToBottom();
      case AssistantToolBlockStarted():
        setState(() {
          _sealTextSegment();
          final seg = ChatStreamSegment(
              kind: ChatStreamSegmentKind.tool, startedAt: DateTime.now())
            ..blockIndex = ev.index;
          _segments.add(seg);
        });
        _scrollToBottom();
      case AssistantProposalCreated():
        setState(() => _settleToolSegment(
              index: _blockIndexOfProposal(ev.proposal),
              toolName: ev.proposal.tool,
              summary: ev.proposal.summary,
              status: '待确认',
            ));
        _reload();
      case AssistantToolMessage():
        final failed = ev.content.startsWith('一个动作未能理解');
        // 主进行态条的次级「已完成 N 步」只认真实成功的工具回注。
        if (!failed) setState(() => _completedToolSteps++);
        setState(() => _settleToolSegment(
              index: ev.blockIndex,
              status: failed ? '未能理解，已跳过' : kToolStatusDone,
              detail: ev.content,
              failed: failed,
            ));
        _reload();
      case AssistantTurnDone():
        _finishTurn();
      case AssistantTurnError():
        setState(() => _errorText = ev.message);
        unawaited(_resolveErrorDiag());
        _finishTurn();
    }
  }

  /// 回合结束（done/error）：段落全部落定，退订并重载。
  void _finishTurn() {
    // F40：usage 帧在 done 之前到达，这里取回本回合最后一次真实用量。
    final usage = _turn?.lastUsage;
    if (usage != null) _realUsage = usage;
    setState(() {
      for (final s in _segments) {
        s.settle();
      }
    });
    _detachTurn();
    // 回合结束：等历史重载完成后再清空流式段，避免与落定消息重复渲染。
    _reload().then((_) {
      if (!mounted) return;
      setState(() {
        _segments = [];
        _currentTextSeg = null;
        _textBaseOffset = 0;
        _lastFullText = '';
      });
    });
  }

  /// 状态秒数（思考中 Ns / 执行中 Ns）随时间刷新。
  void _startStatusTimer() {
    _statusTimer?.cancel();
    _statusTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  /// 思考段增量：按 section 对应到独立思考块（一轮可多次思考）。
  void _updateThinkingSegment(AssistantThinkingDelta ev) {
    ChatStreamSegment? seg;
    for (final s in _segments) {
      if (s.kind == ChatStreamSegmentKind.thinking &&
          s.blockIndex == ev.section) {
        seg = s;
        break;
      }
    }
    if (seg == null) {
      // 新思考段开始：先收掉进行中的正文段
      _sealTextSegment();
      seg = ChatStreamSegment(
          kind: ChatStreamSegmentKind.thinking, startedAt: DateTime.now())
        ..blockIndex = ev.section;
      _segments.add(seg);
    }
    seg.text = ev.text;
    if (!ev.active) seg.settle();
  }

  /// 正文段增量（fullText 为全回合累计，按段起点截取当前段）。
  void _updateTextSegment(String fullText) {
    _lastFullText = fullText;
    final seg = _currentTextSeg ??
        () {
          final s = ChatStreamSegment(
              kind: ChatStreamSegmentKind.text, startedAt: DateTime.now());
          _segments.add(s);
          return s;
        }();
    _currentTextSeg = seg;
    final start = _textBaseOffset.clamp(0, fullText.length);
    seg.text = fullText.substring(start);
  }

  /// 思考/工具块插入前收掉当前正文段（后续文本另起新段）。
  void _sealTextSegment() {
    final seg = _currentTextSeg;
    if (seg != null) {
      seg.settle();
      _currentTextSeg = null;
    }
    _textBaseOffset = _lastFullText.length;
  }

  /// 工具块落定：提案落库（待审批）或结果回注/校验失败。
  void _settleToolSegment({
    int? index,
    String? toolName,
    String? summary,
    required String status,
    String? detail,
    bool failed = false,
  }) {
    ChatStreamSegment? seg;
    for (final s in _segments.reversed) {
      if (s.kind == ChatStreamSegmentKind.tool &&
          s.active &&
          (index == null || s.blockIndex == index)) {
        seg = s;
        break;
      }
    }
    seg ??= () {
      final s = ChatStreamSegment(
          kind: ChatStreamSegmentKind.tool, startedAt: DateTime.now())
        ..blockIndex = index ?? 0;
      _segments.add(s);
      return s;
    }();
    seg.toolName = toolName ?? seg.toolName;
    seg.summary = summary ?? seg.summary;
    seg.status = status;
    seg.detail = detail;
    seg.failed = failed;
    seg.settle();
  }

  /// 提案 id 约定 '<chatMessageId>_b<blockIndex>'（proposal_service）。
  int? _blockIndexOfProposal(ChangeProposal p) {
    final i = p.id.lastIndexOf('_b');
    if (i < 0) return null;
    return int.tryParse(p.id.substring(i + 2));
  }

  // ---- 发送 / 取消 / 消息操作 ----

  void _send() {
    if (_busy) return;
    // 2026-12：有任何附件即可空文本发送（不再注入默认话语）。
    final text = outgoingTextFor(
      typed: _input.text,
      hasAttachments: _pendingAttachments.isNotEmpty,
    );
    if (text == null) return;
    _input.clear();
    // 自己发消息：强制回到底部并恢复跟随（2026-12 跟随到底策略）
    _followBottom = true;
    _scrollToBottom(force: true);
    final attachments = List<ChatAttachment>.of(_pendingAttachments);
    setState(() {
      _segments = [];
      _currentTextSeg = null;
      _textBaseOffset = 0;
      _lastFullText = '';
      _errorText = null;
      _errorDiag = null;
    });
    // 草稿附件随消息落库（startTurn 的 attachments 参数），草稿立即清空。
    // B32：清空也走唯一入口（persist=true 落库空表），不 await 以免阻塞发送。
    unawaited(_applyPendingAttachments(const []));
    _attachTurn(AssistantService.instance.startTurn(
      conversation: _conversation,
      text: text,
      attachments: attachments,
      // F36：本对话的临时覆盖（不写回端点）优先，其次端点配置。
      reasoning: _effectiveReasoning,
    ));
  }

  void _cancel() {
    AssistantService.instance.cancelTurn(_conversation.id);
  }

  /// 消息长按操作：复制 / 详情；Agent 回复可重试；用户消息可编辑/撤回。
  void _showMessageActions(ChatMessage m) {
    final isUser = m.role == ChatRole.user;
    final isAssistant = m.role == ChatRole.assistant;
    if (!isUser && !isAssistant) return;
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.copy_outlined),
              title: const Text('复制'),
              onTap: () {
                Navigator.of(sheetContext).pop();
                Clipboard.setData(ClipboardData(text: m.content));
                _showSnack('已复制');
              },
            ),
            if (isAssistant)
              ListTile(
                leading: const Icon(Icons.refresh),
                title: const Text('重试'),
                subtitle: Text(
                    _busy ? '等本回合结束后可用' : '删除该回复及其后内容，重新生成',
                    style: const TextStyle(fontSize: 12)),
                onTap: _busy
                    ? null
                    : () {
                        Navigator.of(sheetContext).pop();
                        _retry(m);
                      },
              ),
            if (isUser) ...[
              ListTile(
                leading: const Icon(Icons.edit_outlined),
                title: const Text('编辑'),
                subtitle: Text(
                    _busy ? '等本回合结束后可用' : '修改后从此处重新生成回复',
                    style: const TextStyle(fontSize: 12)),
                onTap: _busy
                    ? null
                    : () {
                        Navigator.of(sheetContext).pop();
                        _editUserMessage(m);
                      },
              ),
              ListTile(
                leading: const Icon(Icons.undo),
                title: const Text('撤回'),
                subtitle: Text(
                    _busy ? '等本回合结束后可用' : '删除该消息及其后所有内容',
                    style: const TextStyle(fontSize: 12)),
                onTap: _busy
                    ? null
                    : () {
                        Navigator.of(sheetContext).pop();
                        _recall(m);
                      },
              ),
            ],
            ListTile(
              leading: const Icon(Icons.info_outline),
              title: const Text('详情'),
              onTap: () {
                Navigator.of(sheetContext).pop();
                _showMessageDetail(m);
              },
            ),
          ],
        ),
      ),
    );
  }

  /// 消息详情（时间戳不常驻消息流，收在这里；assistant-v4-ui §3.7）。
  void _showMessageDetail(ChatMessage m) {
    final rows = <(String, String)>[
      ('时间', _fmtFullTime(m.createdAt)),
      ('角色', m.role == ChatRole.user ? '我' : '助理'),
      ('字数', '${m.content.length}'),
      if (m.attachments.isNotEmpty) ('附件', '${m.attachments.length} 个'),
      if (m.role == ChatRole.assistant) ('模型', _modelLabel),
      if ((_proposalsByBatch[m.id] ?? []).isNotEmpty)
        ('产出提案', '${_proposalsByBatch[m.id]!.length} 条'),
    ];
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('消息详情'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final (k, v) in rows)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Text('$k：$v'),
              ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Future<void> _retry(ChatMessage m) async {
    if (_busy) return;
    setState(() {
      _segments = [];
      _currentTextSeg = null;
      _textBaseOffset = 0;
      _lastFullText = '';
      _errorText = null;
      _errorDiag = null;
    });
    final handle = await AssistantService.instance
        .retryAssistantMessage(_conversation, m.id,
            reasoning: _effectiveReasoning);
    if (!mounted) return;
    await _reload();
    if (handle != null) _attachTurn(handle);
  }

  /// 错误横幅的「重试」：重跑最后一条 assistant 消息（无则隐藏按钮）。
  Future<void> _retryLast() async {
    for (final m in _messages.reversed) {
      if (m.role == ChatRole.assistant) {
        await _retry(m);
        return;
      }
    }
  }

  Future<void> _editUserMessage(ChatMessage m) async {
    if (_busy) return;
    final controller = TextEditingController(text: m.content);
    final newText = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('编辑消息'),
        content: TextField(
          controller: controller,
          autofocus: true,
          minLines: 1,
          maxLines: 6,
          decoration: const InputDecoration(border: OutlineInputBorder()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.of(dialogContext).pop(controller.text.trim()),
            child: const Text('发送'),
          ),
        ],
      ),
    );
    if (newText == null || newText.isEmpty || !mounted) return;
    setState(() {
      _segments = [];
      _currentTextSeg = null;
      _textBaseOffset = 0;
      _lastFullText = '';
      _errorText = null;
      _errorDiag = null;
    });
    final handle = await AssistantService.instance
        .editUserMessage(_conversation, m.id, newText,
            reasoning: _effectiveReasoning);
    if (!mounted) return;
    await _reload();
    if (handle != null) _attachTurn(handle);
  }

  Future<void> _recall(ChatMessage m) async {
    if (_busy) return;
    final confirm = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('撤回消息'),
        content: const Text('将删除这条消息及其后的所有内容（未处理的提案一并撤销）。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('撤回'),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;
    await AssistantService.instance.recallUserMessage(_conversation, m.id);
    if (!mounted) return;
    await _reload();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final empty = _messages.isEmpty && !_busy;
    return Scaffold(
      // ux-improvements §5.1：主页模式下挂对话列表 Drawer，
      // ChatAppBar（内部 AppBar）自动显示汉堡入口。
      drawer: widget.drawer,
      onDrawerChanged: widget.onDrawerChanged,
      appBar: ChatAppBar(
        title: _conversation.title,
        onRename: _rename,
        onExport: _export,
        onClearAndRestart: _clearAndRestart,
        onDelete: _deleteConversation,
      ),
      body: Column(
        children: [
          Expanded(
            // F3 §3.2-8：点消息流空白处收起键盘（发送后不收起，便于连续对话）
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: () => FocusScope.of(context).unfocus(),
              // ux-improvements §7：宽屏阅读限宽居中（compact 零包装）。
              child: centerConstrained(
                  context, empty ? _buildEmpty(cs) : _buildMessageList(cs)),
            ),
          ),
          // ux-improvements §7：下方整个操作区与消息区同一阅读宽度。
          centerConstrained(
            context,
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // F21 第②阶段：全页唯一主进行态条——固定在消息流与输入栏之间，
                // 不随消息滚走；停止键唯一在这里。
                TurnActivityBar(
                  phase: _phase,
                  // B22：显式门控——回合结束后即使 phase 残留也不再显示进行中。
                  active: _busy,
                  completedSteps: _completedToolSteps,
                  onStop: _busy ? _cancel : null,
                ),
                // ux-improvements §5.3：待确认提案托盘——胶囊行上方常驻，原地审批。
                if (_pendingProposals.isNotEmpty)
                  ProposalTray(
                    proposals: _pendingProposals,
                    busy: _proposalBusy,
                    onApprove: _approveProposal,
                    onReject: _rejectProposal,
                    onApproveAll: _approveAllProposals,
                    onRejectAll: _rejectAllProposals,
                  ),
                // F36 方案A：胶囊行（模型胶囊最左 + 思考强度胶囊 + 右侧上下文圆环）。
                ReasoningPillRow(
                  modelLabel: _modelLabel,
                  onModelTap: _switchModel,
                  reasoningText: reasoningPillText(_effectiveReasoning),
                  reasoningActive: _effectiveReasoning != null,
                  showReasoning: _reasoningSupported,
                  onReasoningTap: _openReasoningPanel,
                  // F40：有真实 usage 时圆环直接用 promptTokens，否则回退字符估算。
                  usedTokens: _contextUsedTokens,
                  // F41：上限来自解析层（手动配置 > 端点上报 > 模型表 > 32k 兜底）。
                  limitTokens: _contextWindow.tokens,
                  window: _contextWindow,
                  usage: _usageForDisplay,
                ),
                // F03 Step2（2026-11-03）：草稿含图片时显示「单张成条 + 敏感信息离设备」提示。
                if (_hasScreenshotAttachments) _buildScreenshotsHint(cs),
                ChatInputBar(
                  controller: _input,
                  busy: _busy,
                  // 停止键已在主进行态条上：这里只留 48dp 占位，避免布局跳动。
                  showStopButton: false,
                  attachments: _pendingAttachments,
                  metaOf: _metaOf,
                  attachmentTokens: _pendingAttachments.isEmpty
                      ? null
                      : _pendingAttachmentTokens,
                  // F44：附件预算按解析出的真实上限（此前仍按 32k，1M 端点下 32k 就红）。
                  // B33：附件行不再渲染上下文圆环，`window` 形参已从 ChatInputBar 删除。
                  tokenLimit: _contextWindow.tokens,
                  onRemoveAttachment: _removeAttachment,
                  onAddAttachments: _pickAttachments,
                  onPickScreenshots: _pickScreenshots,
                  onSend: _send,
                  onCancel: _cancel,
                ),
                // F36：输入框下方一行灰字免责声明。
                Padding(
                  padding: const EdgeInsets.only(bottom: 2),
                  child: Text(
                    kAiContentDisclaimer,
                    key: const ValueKey('ai-content-disclaimer'),
                    style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 空态（§3.8）：引导语 + 情境化建议 chips。
  Widget _buildEmpty(ColorScheme cs) {
    return Column(
      children: [
        const Spacer(),
        // F45：新双星（48px，空态用 onSurfaceVariant）。
        AssistantLogo(size: 48, color: cs.onSurfaceVariant),
        const SizedBox(height: 12),
        Text('有什么可以帮你？',
            style: TextStyle(fontSize: 16, color: cs.onSurfaceVariant)),
        const SizedBox(height: 16),
        if (_suggestions.isNotEmpty)
          SuggestionChips(
            prompts: _suggestions,
            onPick: (p) {
              _input.text = p;
              _send();
            },
          ),
        const Spacer(flex: 2),
      ],
    );
  }

  Widget _buildMessageList(ColorScheme cs) {
    // ux-improvements §8（2026-12）：ListView → ListView.builder，
    // 长对话不再一次性铺开全部历史条目的 element/render 树。
    // 关键 key（'active-streaming-turn' 等）语义不变，与 B34 修复同路径。
    final items = _buildHistoryItems(cs);
    final showStreaming = _busy || _segments.isNotEmpty;
    final showError = _errorText != null;
    final itemCount =
        items.length + (showStreaming ? 1 : 0) + (showError ? 1 : 0);
    return ListView.builder(
      controller: _scroll,
      padding: const EdgeInsets.all(12),
      itemCount: itemCount,
      // B34 语义保住：builder 模式下带 key 子树跨 index 移动时，
      // 框架靠本回调找回新位置，活动流式区保持同一 element（不拆树重建）。
      findChildIndexCallback: (key) {
        final idx = items.indexWhere((w) => w.key == key);
        if (idx >= 0) return idx;
        if (showStreaming && key == const ValueKey('active-streaming-turn')) {
          return items.length;
        }
        return null;
      },
      itemBuilder: (context, i) {
        if (i < items.length) return items[i];
        var j = i - items.length;
        if (showStreaming && j == 0) return _buildStreaming(cs);
        j--;
        if (showError && j == 0) return _buildError(cs);
        return const SizedBox.shrink();
      },
    );
  }

  /// 历史消息按「回合」切开（用户消息开头），再逐回合渲染。
  List<Widget> _buildHistoryItems(ColorScheme cs) {
    final out = <Widget>[];
    var turn = <ChatMessage>[];
    void flush() {
      if (turn.isEmpty) return;
      out.addAll(_buildTurn(turn, cs));
      turn = <ChatMessage>[];
    }

    for (final m in _messages) {
      if (m.role == ChatRole.user && turn.isNotEmpty) flush();
      turn.add(m);
    }
    flush();
    return out;
  }

  /// 单回合渲染（F31 方案 B）：有工具回注 + 有正文时，
  /// 工具收进正文【上方】的默认折叠「过程」行；否则维持逐条/连续折叠原样。
  List<Widget> _buildTurn(List<ChatMessage> turn, ColorScheme cs) {
    final tools = turn.where((m) => m.role == ChatRole.tool).toList();
    final hasAnswer = turn.any(
        (m) => m.role == ChatRole.assistant && m.content.trim().isNotEmpty);
    final protectedHit = turn.any((m) => m.id == _searchHitMessageId);
    final items = groupToolMessages(
      turn,
      protectedMessageIds: {
        if (_searchHitMessageId != null) _searchHitMessageId!,
      },
    );
    final asIs = <Widget>[
      for (final item in items)
        ...switch (item) {
          SingleMessage(:final message) => _buildMessageWrapped(message, cs),
          FoldedToolMessages(:final messages) =>
            _buildFoldedToolMessages(messages),
        },
    ];
    // F33：只有思考、没有工具调用时也要有过程行（否则思考内容无处可看）。
    final thinking = turn
        .where((m) => m.role == ChatRole.assistant)
        .map((m) => (m.thinking ?? '').trim())
        .where((t) => t.isNotEmpty)
        .join('\n\n');
    if ((tools.isEmpty && thinking.isEmpty) || !hasAnswer || protectedHit) {
      return asIs;
    }

    // 顺序：用户气泡 → 过程折叠行 → 助理正文（过程不能跑到用户气泡上方）。
    final leading = <Widget>[];
    final rest = <Widget>[];
    for (final m in turn) {
      if (m.role == ChatRole.user) {
        leading.addAll(_buildMessageWrapped(m, cs));
      } else if (m.role != ChatRole.tool) {
        rest.addAll(_buildMessageWrapped(m, cs));
      }
    }
    // F33/F35：思考文本与耗时已落库 → 历史过程行可展开，且显示真实秒数。
    ChatMessage? thinkMsg;
    if (thinking.isNotEmpty) {
      for (final m in turn) {
        if (m.role == ChatRole.assistant && (m.thinking ?? '').trim().isNotEmpty) {
          thinkMsg = m;
          break;
        }
      }
    }
    final thinkKey = thinkMsg == null ? null : 'thinking:${thinkMsg.id}';
    final thinkStart = DateTime.fromMillisecondsSinceEpoch(
        thinkMsg?.createdAt ?? turn.last.createdAt);
    final thinkSeg = thinkMsg == null
        ? null
        : (ChatStreamSegment(
            kind: ChatStreamSegmentKind.thinking,
            startedAt: thinkStart)
          ..text = thinking
          ..active = false
          // F33：默认展开（见 _thinkingExpandedOverrides 注释）
          ..expanded = _thinkingExpandedOverrides[thinkKey] ?? true
          ..endedAt = thinkStart.add(
              Duration(milliseconds: thinkMsg.thinkingMs ?? 0)));
    return [
      ...leading,
      ProcessSection(
        summary: _historyProcessSummary(tools, hasThinking: thinkSeg != null),
        children: [
          if (thinkSeg != null && thinkKey != null)
            ThinkingBlock(
              segment: thinkSeg,
              // F33：状态存进独立的 _thinkingExpandedOverrides（默认展开），
              // 每次重建都读回显式选择；不要与工具块的默认折叠集合混用。
              onToggle: () => _toggleThinkingExpanded(thinkKey),
            ),
          for (final m in tools)
            ToolCallBlock(
              segment: _toolSegmentFor(m),
              onToggle: () => _toggleToolExpanded(m.id),
            ),
        ],
      ),
      ...rest,
    ];
  }

  /// 历史回合的「过程」摘要：思考（F33 落库后可读）+ 工具步数 + 失败数。
  String _historyProcessSummary(List<ChatMessage> tools,
      {bool hasThinking = false}) {
    final failed =
        tools.where((m) => m.content.startsWith('一个动作未能理解')).length;
    final parts = <String>[
      if (hasThinking) '思考',
      if (tools.isNotEmpty)
        '${tools.length} 步工具${failed > 0 ? '（$failed 步失败）' : ''}',
    ];
    return parts.isEmpty ? '过程' : '过程 · ${parts.join(' · ')}';
  }

  /// 搜索命中的消息条：包一层高亮容器并挂定位 Key（§2.3）。
  List<Widget> _buildMessageWrapped(ChatMessage m, ColorScheme cs) {
    final ws = _buildMessage(m, cs);
    if (m.id != _searchHitMessageId || ws.isEmpty) return ws;
    return [
      Container(
        key: _searchHitKey,
        decoration: BoxDecoration(
          color: cs.primaryContainer.withValues(alpha: 0.35),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: ws,
        ),
      ),
    ];
  }

  /// 用户 pill 装饰：实心 primary 圆角泡（右下小角）。
  /// 助理消息为全宽时间线，不再用气泡（assistant-v4-ui §3.3）。
  BoxDecoration _userPillDecoration(ColorScheme cs) => BoxDecoration(
        color: cs.primary,
        borderRadius: const BorderRadius.only(
          topLeft: Radius.circular(16),
          topRight: Radius.circular(16),
          bottomLeft: Radius.circular(16),
          bottomRight: Radius.circular(4),
        ),
      );

  /// 用户 pill 最大宽度：不超过屏宽 86%（F21 第③阶段口径；小屏不溢出）。
  double _pillMaxWidth(BuildContext context) =>
      (MediaQuery.of(context).size.width * 0.86).clamp(0.0, 560.0);

  static String _fmtFullTime(int ms) {
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${d.year}-${two(d.month)}-${two(d.day)} '
        '${two(d.hour)}:${two(d.minute)}';
  }

  /// Agent 正文：Markdown 渲染（代码块/引用/列表）；用户消息保持纯文本。
  Widget _messageText(BuildContext context, ChatMessage m, ColorScheme cs) {
    if (m.role == ChatRole.user) {
      // F21 第③阶段：pill 内长文默认 3 行，**真实超过 3 行才**给「展开全文」。
      return CollapsibleLines(
        text: m.content,
        maxLines: 3,
        style: TextStyle(fontSize: 16, height: 1.5, color: cs.onPrimary),
      );
    }
    return CollapsibleContent(
      fadeSurface: cs.surface,
      // 2026-12：历史消息同样补围栏——被取消/出错的回合可能留下未闭合围栏，
      // 显示层补齐（不落库），防触发 flutter_markdown 块收尾断言。
      child: _markdownView(closeUnclosedFence(m.content), cs),
    );
  }

  /// 统一的 Markdown 渲染（F34：历史与流式共用同一套样式）。
  ///
  /// 2026-12（用户定稿：容错增强）：交给 MarkdownBody 前**显示副本**先过容错——
  /// 未闭合的围栏代码块补上 closing fence（历史消息走 [closeUnclosedFence]，
  /// 流式正文走 [sanitizeStreamingMarkdown]，见调用处），因此全程可用
  /// FencedCodeBuilder（常驻复制按钮），不再保留 B34 的「未闭合期间退回
  /// 默认 pre」分支；落库原文绝不动。
  ///
  /// [keyIdentity] 只给流式正文用（传该文本段对象）：非空时给 MarkdownBody 一个
  /// 「段身份」的局部 key，维持重建期间的稳定身份。
  Widget _markdownView(
    String data,
    ColorScheme cs, {
    bool selectable = true,
    Object? keyIdentity,
  }) =>
      MarkdownBody(
        key: keyIdentity == null ? null : ValueKey<Object>(keyIdentity),
        data: data,
        selectable: selectable,
        softLineBreak: true,
        // F21 第③阶段：fenced code 横向滚动 + 常驻复制按钮（普通 markdown 不动）。
        builders: <String, MarkdownElementBuilder>{
          "pre": FencedCodeBuilder(cs),
        },
        styleSheet: _chatMarkdownSheet(cs),
      );

  MarkdownStyleSheet _chatMarkdownSheet(ColorScheme cs) => MarkdownStyleSheet(
        p: TextStyle(fontSize: 16, height: 1.6, color: cs.onSurface),
        h1: TextStyle(
            fontSize: 20, fontWeight: FontWeight.w700, color: cs.onSurface),
        h2: TextStyle(
            fontSize: 18, fontWeight: FontWeight.w700, color: cs.onSurface),
        h3: TextStyle(
            fontSize: 17, fontWeight: FontWeight.w600, color: cs.onSurface),
        code: TextStyle(
          fontFamily: 'monospace',
          fontSize: 13,
          color: cs.onSurface,
          backgroundColor: cs.surfaceContainerHighest,
        ),
        codeblockPadding: const EdgeInsets.all(10),
        codeblockDecoration: BoxDecoration(
          color: cs.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(8),
        ),
        blockquotePadding: const EdgeInsets.symmetric(horizontal: 10),
        blockquoteDecoration: BoxDecoration(
          border: Border(
              left: BorderSide(color: cs.outlineVariant, width: 3)),
        ),
        listBullet: TextStyle(fontSize: 16, color: cs.onSurface),
        tableBorder: TableBorder.all(color: cs.outlineVariant),
        horizontalRuleDecoration: BoxDecoration(
          border: Border(top: BorderSide(color: cs.outlineVariant)),
        ),
      );

  /// 历史 tool 消息 → 渲染段（回注结果作为 detail，不发裸 JSON）。
  ChatStreamSegment _toolSegmentFor(ChatMessage m) {
    final failed = m.content.startsWith('一个动作未能理解');
    // F31：回注正文前缀带工具名（'[task.list] …'）→ 步骤行显示人类可读名。
    final prefix = RegExp(r'^\[([a-z0-9_.]+)\]\s*').firstMatch(m.content);
    final tool = prefix?.group(1);
    final detail =
        prefix == null ? m.content : m.content.substring(prefix.end);
    return ChatStreamSegment(
        kind: ChatStreamSegmentKind.tool,
        startedAt: DateTime.fromMillisecondsSinceEpoch(m.createdAt))
      ..active = false
      ..endedAt = DateTime.fromMillisecondsSinceEpoch(m.createdAt)
      ..toolName = tool
      ..summary = tool == null ? '执行操作' : toolDisplay(tool).$1
      ..status = failed ? '未能理解，已跳过' : kToolStatusDone
      ..failed = failed
      ..detail = detail
      ..expanded = _expandedToolMsgIds.contains(m.id);
  }

  /// 展开/收起状态统一存进 [_expandedToolMsgIds]，reload 后仍保持。
  void _toggleToolExpanded(String id) {
    setState(() {
      if (!_expandedToolMsgIds.remove(id)) {
        _expandedToolMsgIds.add(id);
      }
    });
  }

  /// F33：内层「思考」的展开/收起（只改该 thinkKey 的显式覆盖）。
  void _toggleThinkingExpanded(String thinkKey) {
    setState(() {
      final current = _thinkingExpandedOverrides[thinkKey] ?? true;
      _thinkingExpandedOverrides[thinkKey] = !current;
    });
  }

  /// 连续成功 tool 消息的折叠组（复用 ToolStepsGroup，样式与流式侧一致）。
  /// 组自身的展开状态用 `group:<首条消息id>` 存进同一集合，切换后保持。
  List<Widget> _buildFoldedToolMessages(List<ChatMessage> messages) {
    final segments = <ChatStreamSegment>[
      for (final m in messages) _toolSegmentFor(m),
    ];
    final groupKey = 'group:${messages.first.id}';
    return [
      ToolStepsGroup(
        key: ValueKey(groupKey),
        headerKey: ValueKey('$groupKey-header'),
        steps: segments,
        expanded: _expandedToolMsgIds.contains(groupKey),
        onToggleGroup: () => _toggleToolExpanded(groupKey),
        onStepToggle: (segment) {
          final idx = segments.indexOf(segment);
          if (idx < 0) return;
          _toggleToolExpanded(messages[idx].id);
        },
      ),
    ];
  }

  List<Widget> _buildMessage(ChatMessage m, ColorScheme cs) {
    final isUser = m.role == ChatRole.user;
    final isTool = m.role == ChatRole.tool;
    // 工具消息：渲染为可展开/收起的工具块（历史默认收起），全宽
    if (isTool) {
      return [
        ToolCallBlock(
          segment: _toolSegmentFor(m),
          onToggle: () => _toggleToolExpanded(m.id),
        ),
      ];
    }
    final widgets = <Widget>[];
    if (isUser) {
      // 用户消息：右对齐 pill；附件卡栈在 pill 下方独立成行。
      // 2026-12（用户定稿）：空文本（纯附件消息）不渲染空气泡；
      // 泡泡与附件卡栈之间留 6dp（原先紧贴，不美观）。
      if (m.content.isNotEmpty) {
        widgets.add(Align(
          alignment: Alignment.centerRight,
          child: GestureDetector(
            onLongPress: () => _showMessageActions(m),
            child: Container(
              margin: const EdgeInsets.symmetric(vertical: 4),
              padding:
                  const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              constraints: BoxConstraints(maxWidth: _pillMaxWidth(context)),
              decoration: _userPillDecoration(cs),
              child: _messageText(context, m, cs),
            ),
          ),
        ));
      }
      if (m.attachments.isNotEmpty) {
        widgets.add(Padding(
          padding: EdgeInsets.only(top: m.content.isNotEmpty ? 6 : 0),
          child: Align(
            alignment: Alignment.centerRight,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: _pillMaxWidth(context)),
              child: AttachmentCardStack(
                attachments: m.attachments,
                metaOf: _metaOf,
              ),
            ),
          ),
        ));
      }
    } else {
      // 助理消息：全宽时间线，无气泡
      widgets.add(GestureDetector(
        onLongPress: () => _showMessageActions(m),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (m.content.isNotEmpty) _messageText(context, m, cs),
              if (m.status == ChatMessageStatus.error)
                Text('（本回合出错）',
                    style: TextStyle(fontSize: 11, color: cs.error)),
              if (m.attachments.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: AttachmentCardStack(
                    attachments: m.attachments,
                    metaOf: _metaOf,
                  ),
                ),
            ],
          ),
        ),
      ));
    }
    // 2026-12 ux-improvements §5.3：待确认提案不再内联在消息流
    // （会随滚动流走、审批还要跳页），统一收进输入区上方的
    // ProposalTray 原地审批；F32 内联卡片口径废止。
    return widgets;
  }

  /// 流式区：按分段渲染——思考块/工具块（状态 + 可展开收起）、
  /// 正文段直接显示（淡入 + 按住末尾两词）；活动中的尾部文本段
  /// 末尾挂呼吸圆点光标。全宽时间线（与落定的助理消息同一形态）。
  Widget _buildStreaming(ColorScheme cs) {
    // F21 第②阶段：正文末尾的循环光标已移除（全页动态只留主进行态条），
    // 因此这里不再计算 lastText/cursorInText。
    // F21 第①阶段：同一阶段连续的成功工具回注合成一条「完成 N 步 · 全部成功」；
    // 待确认（含破坏性审批）/ 失败 / 执行中一律独立、永不折叠（见 tool_steps_group.dart）。
    final items = groupStreamSegments(_segments);
    // F31（方案 B）：回合已结束且已输出正文时，思考/工具保留在正文【上方】，
    // 收进一条默认折叠的「过程」行；点开可看完整思考与工具步骤。
    final finished = !_busy;
    final hasText = _segments.any((s) =>
        s.kind == ChatStreamSegmentKind.text && s.text.trim().isNotEmpty);
    final content = <Widget>[];
    final process = <Widget>[];

    for (final item in items) {
      final isProcess = item is FoldedToolSteps ||
          (item is SingleSegment &&
              item.segment.kind != ChatStreamSegmentKind.text);
      final widget = switch (item) {
        FoldedToolSteps(:final steps) => ToolStepsGroup(
            steps: steps,
            onStepToggle: (step) =>
                setState(() => step.expanded = !step.expanded),
          ),
        SingleSegment(:final segment) => switch (segment.kind) {
            // F34：生成中的正文也走 Markdown 渲染（原先纯文本，会出现裸 ** 星号）。
            // 2026-12 容错增强：显示副本先过 sanitize（补齐未闭合围栏/行内标记），
            // 全程 FencedCodeBuilder，不再退回默认 pre。
            ChatStreamSegmentKind.text => _markdownView(
              sanitizeStreamingMarkdown(segment.text),
              cs,
              selectable: false,
              keyIdentity: segment,
            ),
            ChatStreamSegmentKind.thinking => ThinkingBlock(
              segment: segment,
              onToggle: () =>
                  setState(() => segment.expanded = !segment.expanded),
            ),
            ChatStreamSegmentKind.tool => ToolCallBlock(
              segment: segment,
              onToggle: () =>
                  setState(() => segment.expanded = !segment.expanded),
            ),
          },
      };
      if (finished && hasText && isProcess) {
        process.add(widget);
      } else {
        content.add(widget);
      }
    }
    if (process.isNotEmpty) {
      // 方案 B：过程在正文上方。
      content.insert(
        0,
        ProcessSection(
          summary: _processSummaryText(),
          children: process,
        ),
      );
    }

    return Padding(
      // B34（2026-11-22）：活动流式区的**固定身份**。
      // 零历史首回合里，外层 ListView 的 children 会从「仅活动区」变成
      // 「用户消息 + assistant 占位 + 活动区」，活动区的下标随之改变；
      // 没有 key 时 Flutter 按位置/类型匹配，会把这棵流式子树的 element
      // 拆掉重建（该结构变化是本次固定 key 要治理的候选风险；真机首断是否
      // 消除仍待功能验收）。
      // 常量 ValueKey 让它在列表中按身份移动；刻意不用索引或文本哈希当 key，
      // 也不用需要挂 State 的全局 key 替代。
      key: const ValueKey('active-streaming-turn'),
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: content,
      ),
    );
  }

  /// 「过程」摘要：思考时长 + 工具步数 + 失败步数（F31）。
  String _processSummaryText() {
    var thinkSeconds = 0;
    var toolCount = 0;
    var failed = 0;
    for (final s in _segments) {
      if (s.kind == ChatStreamSegmentKind.thinking) {
        thinkSeconds += s.elapsedSeconds;
      } else if (s.kind == ChatStreamSegmentKind.tool) {
        toolCount++;
        if (s.failed) failed++;
      }
    }
    final parts = <String>[];
    if (thinkSeconds > 0) parts.add('思考 ${thinkSeconds}s');
    if (toolCount > 0) {
      parts.add('$toolCount 步工具${failed > 0 ? '（$failed 步失败）' : ''}');
    }
    return parts.isEmpty ? '过程' : '过程 · ${parts.join(' · ')}';
  }

  /// 解析当前生效端点的持久化诊断（§5.3）：绑定接口优先，否则默认路由的
  /// 远程接口；有上次失败记录时在错误横幅里补一行，与选择器/向导读同一份。
  Future<void> _resolveErrorDiag() async {
    String? diag;
    try {
      final ai = AiClient.instance;
      final boundId = _conversation.modelConfigId;
      AiEndpoint? endpoint;
      if (boundId != null && boundId.isNotEmpty) {
        for (final e in await ai.getRemoteEndpoints()) {
          if (e.id == boundId) {
            endpoint = e;
            break;
          }
        }
      } else {
        endpoint = await ai.defaultRemoteEndpoint();
      }
      final err = endpoint?.lastError;
      if (endpoint != null && err != null && err.isNotEmpty) {
        diag = '端点「${endpoint.name}」上次测试：$err';
      }
    } catch (_) {
      // 诊断是锦上添花，读取失败不影响主错误文案
    }
    if (!mounted || diag == null) return;
    setState(() => _errorDiag = diag);
  }

  Widget _buildError(ColorScheme cs) {
    final canRetry =
        _messages.any((m) => m.role == ChatRole.assistant);
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 4),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: cs.errorContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.error_outline, size: 16, color: cs.onErrorContainer),
              const SizedBox(width: 8),
              Expanded(
                child: Text('回合出错：$_errorText',
                    style:
                        TextStyle(fontSize: 12, color: cs.onErrorContainer)),
              ),
              if (canRetry)
                TextButton(
                  onPressed: _busy ? null : _retryLast,
                  child: const Text('重试'),
                ),
            ],
          ),
          if (_errorDiag != null)
            Padding(
              padding: const EdgeInsets.only(left: 24, top: 2),
              child: Text(_errorDiag!,
                  style:
                      TextStyle(fontSize: 12, color: cs.onErrorContainer)),
            ),
        ],
      ),
    );
  }
}
