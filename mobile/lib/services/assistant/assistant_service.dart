import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../../models/conversation.dart';
import '../app_log.dart';
import '../context_window.dart';
import '../database.dart';
import '../library_file_service.dart';
import 'assistant_client.dart';
import 'image_encoder.dart';
import 'models.dart';
import 'proposal_executor.dart';
import 'proposal_service.dart';
import 'screenshot_convention.dart';
import 'think_parser.dart';
import 'tool_parser.dart';
import 'tool_spec.dart';

/// 助理回合的流式事件（chat_page 渲染用；proposal_flow_test 也直接驱动它）。
sealed class AssistantEvent {
  const AssistantEvent();
}

/// 首条用户消息派生对话标题（design-v3 §1.4 / assistant-v4-ui §9 验收）。
///
/// F37（2026-11-13）：旧实现把标题截到 20 字 + '…' **存库**，顶栏拿到的是
/// 已被截断的短标题 —— 于是「长标题自动滚动」在物理上永远触发不了
/// （20 字英文 ≈196dp < 可用 ~256dp），用户看到的「…」其实是库里存的省略号。
/// 现在：折叠空白（换行/连续空白 → 单空格）+ trim，**保留全文**；
/// 只有真超过 [kConversationTitleMaxLength] 才截断加省略号（防极端长文进标题）。
/// 纯函数便于单测；旧会话不做数据迁移（历史标题保持原样）。
const int kConversationTitleMaxLength = 120;

String deriveConversationTitle(String firstMessage) {
  final collapsed = firstMessage.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (collapsed.length > kConversationTitleMaxLength) {
    return '${collapsed.substring(0, kConversationTitleMaxLength)}…';
  }
  return collapsed;
}

/// 可见文本增量（工具块内容不含在内）。
class AssistantTextDelta extends AssistantEvent {
  final String delta;

  /// 截至目前的完整可见文本。
  final String fullText;
  const AssistantTextDelta(this.delta, this.fullText);
}

/// 一条提案已落待确认区（对话页内联提案卡片即时出现）。
class AssistantProposalCreated extends AssistantEvent {
  final ChangeProposal proposal;
  const AssistantProposalCreated(this.proposal);
}

/// 工具块校验失败 / 只读工具结果：已回注对话为 tool 消息。
class AssistantToolMessage extends AssistantEvent {
  /// 对应的工具块序号（本条 assistant 消息内，0 起；用于落定占位块状态）。
  final int blockIndex;
  final String content;
  const AssistantToolMessage(this.blockIndex, this.content);
}

/// 回合开始（用户消息与 assistant 占位已落库）——对话页立即刷新，
/// 用户消息马上上屏（2026-11-01：原先要等首个 token 才看得到自己的消息）。
class AssistantTurnStarted extends AssistantEvent {
  const AssistantTurnStarted();
}

/// 思考块增量（<think> 标签内容，不上屏、不落库，仅流式展示）。
class AssistantThinkingDelta extends AssistantEvent {
  /// 本回合第几个思考段（0 起；思考 → 正文 → 再思考时分段递增）。
  final int section;

  /// 该段截至目前的完整思考文本。
  final String text;

  /// true = 仍在思考块内（思考中）；false = 本段思考已闭合。
  final bool active;
  const AssistantThinkingDelta(this.section, this.text, this.active);
}

/// 一个工具块开始流入（模型开始输出 ```tool 围栏块，UI 先出占位块）。
class AssistantToolBlockStarted extends AssistantEvent {
  /// 本条 assistant 消息内的块序号（0 起）。
  final int index;
  const AssistantToolBlockStarted(this.index);
}

/// 回合正常结束。
class AssistantTurnDone extends AssistantEvent {
  const AssistantTurnDone();
}

/// 回合失败（通道错误等）。
class AssistantTurnError extends AssistantEvent {
  final String message;
  const AssistantTurnError(this.message);
}

/// 回合阶段（2026-11-01 多 Agent 并行）：对话列表与对话页的状态指示。
enum TurnPhase { starting, thinking, generating, tooling, done, error }

/// 阶段的人类可读标签（对话列表副标题）。
String turnPhaseLabel(TurnPhase p) => switch (p) {
      TurnPhase.starting => '启动中',
      TurnPhase.thinking => '思考中',
      TurnPhase.generating => '回复中',
      TurnPhase.tooling => '工具执行中',
      TurnPhase.done => '已完成',
      TurnPhase.error => '出错',
    };

/// 一个在途回合（2026-11-01）：pump 由 [AssistantService] 驱动、独立于页面
/// 存活——离开对话页回合继续跑，多个对话的回合可并行（通道各自独立，
/// 并发上限由 desktop 分模型闸调度）。页面经 [events] 订阅增量事件，
/// 经 [phase] 观察阶段。
class AssistantTurnHandle {
  AssistantTurnHandle._({
    required this.conversation,
    required this.text,
    required this.attachments,
    this.reasoning,
  });

  /// 启动时的对话快照（modelConfigId 取自它）。
  final Conversation conversation;
  final String text;
  final List<ChatAttachment> attachments;

  /// F36：本回合**生效**的推理档位（对话级临时覆盖 ?? 端点配置）。
  /// null/off 都不发参数；low/medium/high 发 reasoning_effort。
  final String? reasoning;

  String get conversationId => conversation.id;

  final _controller = StreamController<AssistantEvent>.broadcast();

  /// 已流出事件的历史缓冲（2026-12 状态根治）：[events] 是 broadcast 流
  /// 不回放，页面退订期间流出的正文/工具块只存在于本缓冲；页面重新订阅前
  /// 先回放它重建流式区（修复「切换对话再切回来，正在输出的内容消失」）。
  final List<AssistantEvent> _history = [];

  /// 截至目前已流出的全部事件（正文/思考增量已与同段上一条合并，
  /// 长度只随分段数增长，不随 token 数膨胀）。
  List<AssistantEvent> get eventHistory => List.unmodifiable(_history);

  /// 流式事件（broadcast：页面开关随意订阅/退订，不影响 pump）。
  Stream<AssistantEvent> get events => _controller.stream;

  /// 当前阶段（对话列表指示用）。
  final ValueNotifier<TurnPhase> phase = ValueNotifier(TurnPhase.starting);

  /// 回合开始时间（对话列表副标题「思考中 12s」的秒数来源，assistant-v4-ui §2.2）。
  final DateTime startedAt = DateTime.now();

  /// 本回合的独立通道（取消时中断其 SSE）。
  late final AssistantClient channel;

  /// F40：本回合最后一次**上游真实** token 用量（没有则 null → 上层回退估算）。
  /// 本轮不落库，仅页面展示用。
  ChatUsage? lastUsage;

  bool _closed = false;

  /// 用户主动取消了本回合（B19：续跑前必须检查——否则点了「停止」
  /// 之后循环还会再发一轮请求）。
  bool cancelledByUser = false;

  void _emit(AssistantEvent ev) {
    switch (ev) {
      case AssistantThinkingDelta():
        // 思考闭合后通常回到正文生成
        phase.value = ev.active ? TurnPhase.thinking : TurnPhase.generating;
      case AssistantTextDelta():
        phase.value = TurnPhase.generating;
      case AssistantToolBlockStarted():
        phase.value = TurnPhase.tooling;
      case AssistantProposalCreated() || AssistantToolMessage():
        phase.value = TurnPhase.generating;
      case AssistantTurnDone():
        phase.value = TurnPhase.done;
      case AssistantTurnError():
        phase.value = TurnPhase.error;
      default:
        break;
    }
    // 历史缓冲：正文/思考增量是「截至目前全量」的累计值，与同段上一条
    // 合并（保留最新），其余事件按序追加。
    final last = _history.isEmpty ? null : _history.last;
    if (ev is AssistantTextDelta && last is AssistantTextDelta) {
      _history[_history.length - 1] = ev;
    } else if (ev is AssistantThinkingDelta &&
        last is AssistantThinkingDelta &&
        last.section == ev.section) {
      _history[_history.length - 1] = ev;
    } else {
      _history.add(ev);
    }
    if (!_closed) _controller.add(ev);
  }

  void _close() {
    _closed = true;
    _controller.close();
    phase.dispose();
  }
}

/// 助理编排服务（design-v3 §5.4）：
/// 组装请求（对话历史 + 附件正文内联展开 + tool_spec 说明书）→
/// AssistantClient 通道 → tool_parser 流式解析 → proposal_service 落提案。
///
/// 2026-11-01 多 Agent 并行：回合 pump 由服务自持（[AssistantTurnHandle]），
/// 不再依赖页面消费流——多对话可同时各跑一个回合；同对话新回合自动
/// 取消旧回合。编辑/撤回/重试 = 截断后续消息（pending 提案一并撤销）后重跑。
class AssistantService {
  AssistantService._() {
    // R03③（task-110）：启动时恢复「已 approved 但未收尾」的提案（崩溃恢复）。
    // 放在构造里=单例首次使用时触发一次；失败静默（见 recoverApprovedProposals）。
    // 测试可直接 await ProposalExecutor.instance.recoverApprovedProposals()。
    unawaited(ProposalExecutor.instance.recoverApprovedProposals());
    // R03-A6：再恢复「中途崩溃的回合」（必须在提案恢复之后：先补完状态，
    // 再决定哪些回合还能继续跑）。
    unawaited(recoverTurns());
  }

  static final AssistantService instance = AssistantService._();

  static const _uuid = Uuid();

  /// 通道覆盖（测试注入用）；null = 每回合创建独立通道（并行互不干扰）。
  AssistantClient? _clientOverride;

  /// 测试兼容：读取默认通道 / 注入 mock。
  AssistantClient get client => _clientOverride ?? AssistantClient.instance;
  set client(AssistantClient c) => _clientOverride = c;

  AssistantClient _newChannel() =>
      _clientOverride ?? AssistantClient.independent();

  /// 在途回合表（conversationId → handle）。
  final Map<String, AssistantTurnHandle> activeTurns = {};

  /// 回合表/阶段任何变化都 +1（对话列表一个 Listenable 就够）。
  final ValueNotifier<int> turnsVersion = ValueNotifier(0);

  AssistantTurnHandle? turnOf(String conversationId) =>
      activeTurns[conversationId];

  // ---- 对话管理 ----

  Future<Conversation> createConversation({String? modelConfigId}) async {
    final conv = newConversationDraft(modelConfigId: modelConfigId);
    await AppDatabase.instance.insertConversation(conv);
    return conv;
  }

  /// 内存态新对话（2026-12 ux-improvements §5.2）：**不落库**——
  /// 「新对话点了又退」不再在列表里留下空对话。首次产生内容
  /// （发消息 / 加草稿附件）时由 [ensureConversationPersisted] 落库。
  Conversation newConversationDraft({String? modelConfigId}) {
    final now = DateTime.now().millisecondsSinceEpoch;
    return Conversation(
      id: _uuid.v4(),
      title: '新对话',
      modelConfigId: modelConfigId,
      createdAt: now,
      updatedAt: now,
    );
  }

  /// 确保对话行存在（幂等）：草稿对话第一次产生内容时调用。
  Future<void> ensureConversationPersisted(Conversation conv) async {
    final db = AppDatabase.instance;
    if (await db.getConversationById(conv.id) == null) {
      await db.insertConversation(conv);
    }
  }

  /// 删除对话的**唯一入口**（2026-12 状态根治；chat_page 顶栏与对话列表
  /// 菜单共用，禁止各写一份）：取消在途回合 → 删对话（提案保留、归属置
  /// null）→ 清理不再被引用的对话内图片 → 通知提案归属变化。
  Future<void> deleteConversation(String conversationId) async {
    final db = AppDatabase.instance;
    cancelTurn(conversationId);
    // v17：先收集对话引用的文件附件，删对话后清理不再被引用的对话内图片
    final fileIds = await db.conversationFileAttachmentIds(conversationId);
    await db.deleteConversation(conversationId);
    await LibraryFileService.instance.deleteUnreferencedHiddenFiles(fileIds);
    // 提案的 conversation_id 被置 null（保留在待确认区）：归属/角标变化。
    ProposalService.instance.notifyProposalsChanged();
  }

  /// 删除对话的确认文案（2026-12，用户要求）：有待确认提案时明确告知
  /// 数量与去向（提案保留在待确认区），不再一句「会保留」带过。
  Future<String> conversationDeletionMessage(Conversation conv) async {
    final proposals =
        await AppDatabase.instance.proposalsForConversation(conv.id);
    final pending =
        proposals.where((p) => p.status == ProposalStatus.pending).length;
    if (pending > 0) {
      return '删除「${conv.title}」？该对话有 $pending 条待确认提案，'
          '删除后提案保留在待确认区（来源显示为已删除对话）。';
    }
    return '删除「${conv.title}」？其待确认提案会保留在待确认区。';
  }

  // ---- 附件展开（design-v3 §3.6：请求前展开为上下文块） ----

  static const _attachmentMaxChars = 8000;

  /// 把消息级附件引用展开为带引用头的正文块（[#note:标题] 等）。
  /// 文本类文件做正文抽取（截断）；图片文件在 [visionCapable] 时内联
  /// 缩放后的 PNG（[ChatAttachment.dataBase64]），否则只在头部声明
  /// 「未附带图像内容」——避免非多模态模型误以为能看图。
  Future<List<ChatAttachment>> expandAttachments(List<ChatAttachment> refs,
      {bool visionCapable = false}) async {
    final db = AppDatabase.instance;
    final out = <ChatAttachment>[];
    for (final ref in refs) {
      switch (ref.type) {
        case ChatAttachmentType.note:
          final note = await db.getNoteById(ref.id);
          if (note == null) break;
          out.add(ChatAttachment(
            type: ref.type,
            id: ref.id,
            content: _cap('[#note:${note.title}]\n${note.content}'),
          ));
        case ChatAttachmentType.message:
          final msg = await db.getMessageById(ref.id);
          if (msg == null) break;
          out.add(ChatAttachment(
            type: ref.type,
            id: ref.id,
            content: _cap('[#message:${msg.title}]\n${msg.body}'),
          ));
        case ChatAttachmentType.file:
          final file = await db.getFileById(ref.id);
          if (file == null) break;
          var header = '[#file:${file.name}]（${file.mimeType ?? '未知类型'}）';
          final mime = file.mimeType ?? '';
          String? dataBase64;
          if (mime.startsWith('image/')) {
            if (visionCapable) {
              final inline = await encodeInlineImage(file.localPath);
              if (inline != null) {
                dataBase64 = inline.dataBase64;
                header =
                    '$header\n[图像已内联：${inline.width}×${inline.height} PNG]';
              } else {
                header = '$header\n（图像读取失败，未附带图像内容）';
              }
            } else {
              header = '$header\n（当前模型不支持图像输入，未附带图像内容）';
            }
          } else if ((mime.startsWith('text/') || mime.endsWith('json')) &&
              (file.size ?? 0) < 256 * 1024) {
            try {
              final text = await File(file.localPath).readAsString();
              header = '$header\n$text';
            } catch (_) {
              // 读不出来就只给头部元信息
            }
          }
          out.add(ChatAttachment(
            type: ref.type,
            id: ref.id,
            content: _cap(header),
            // dataBase64 固定是 PNG 重编码产物，mimeType 描述的是它而非原文件
            mimeType: dataBase64 != null ? 'image/png' : null,
            dataBase64: dataBase64,
          ));
      }
    }
    return out;
  }

  /// F03 Step3：本回合附件里是否含**截图**（图片文件）。
  ///
  /// 与 [visionCapable] 解耦：非 vision 模型看不到图，但用户「整理截图」的
  /// 意图仍成立，整理约定照样要注入系统前言，避免模型按纯文本瞎猜。
  /// 只看 `file` 类型引用（笔记/消息引用不可能是截图）。
  Future<bool> attachmentsContainScreenshot(List<ChatAttachment> refs) async {
    final db = AppDatabase.instance;
    for (final ref in refs) {
      if (ref.type != ChatAttachmentType.file) continue;
      final file = await db.getFileById(ref.id);
      if ((file?.mimeType ?? '').startsWith('image/')) return true;
    }
    return false;
  }

  static String _cap(String text) => text.length > _attachmentMaxChars
      ? '${text.substring(0, _attachmentMaxChars)}…（已截断）'
      : text;

  // ---- 回合发起 / 取消 ----

  /// 兼容旧调用（测试与 chat_page 之外的消费方）：
  /// 启动回合并以流形式返回事件。
  Stream<AssistantEvent> sendTurn({
    required Conversation conversation,
    required String text,
    List<ChatAttachment> attachments = const [],
    String? reasoning,
  }) =>
      startTurn(
              conversation: conversation,
              text: text,
              attachments: attachments,
              reasoning: reasoning)
          .events;

  /// 发起一个回合（立即返回 handle，pump 后台自持）。
  /// 同对话已有在途回合时先取消（重试/编辑/连点发送的兜底）。
  AssistantTurnHandle startTurn({
    required Conversation conversation,
    required String text,
    List<ChatAttachment> attachments = const [],
    String? reasoning,
  }) {
    cancelTurn(conversation.id);
    final handle = AssistantTurnHandle._(
        conversation: conversation,
        text: text,
        attachments: attachments,
        reasoning: reasoning)
      ..channel = _newChannel();
    // 阶段变化同步通知（对话列表指示：思考中 → 回复中 → 工具执行中）
    handle.phase.addListener(() => turnsVersion.value++);
    activeTurns[conversation.id] = handle;
    turnsVersion.value++;
    unawaited(_runTurn(handle));
    return handle;
  }

  /// 取消指定对话的在途回合（无则静默）。
  void cancelTurn(String conversationId) {
    final handle = activeTurns[conversationId];
    if (handle == null) return;
    handle.cancelledByUser = true;
    handle.channel.cancelActive();
  }

  /// 中断全部在途回合（旧 API；未闭合工具块丢弃，已落库提案保留）。
  void cancelActive() {
    for (final h in activeTurns.values) {
      h.cancelledByUser = true;
      h.channel.cancelActive();
    }
  }

  @visibleForTesting
  void debugReset() {
    cancelActive();
    for (final h in activeTurns.values) {
      h._close();
    }
    activeTurns.clear();
    turnsVersion.value++;
  }

  // ---- 消息操作：重试 / 编辑 / 撤回（2026-11-01） ----

  /// 重试一条 assistant 回复：删除自触发它的用户消息起的全部后续消息
  /// （pending 提案一并撤销），用原用户消息内容/附件重跑回合。
  Future<AssistantTurnHandle?> retryAssistantMessage(
      Conversation conversation, String assistantMessageId,
      {String? reasoning}) async {
    final db = AppDatabase.instance;
    final messages = await db.getChatMessages(conversation.id);
    final idx = messages.indexWhere((m) => m.id == assistantMessageId);
    if (idx < 0) return null;
    ChatMessage? userMsg;
    for (var i = idx - 1; i >= 0; i--) {
      if (messages[i].role == ChatRole.user) {
        userMsg = messages[i];
        break;
      }
    }
    if (userMsg == null) return null;
    await _truncateFrom(conversation.id, userMsg.id);
    return startTurn(
        conversation: conversation,
        text: userMsg.content,
        attachments: userMsg.attachments,
        reasoning: reasoning);
  }

  /// 编辑用户消息：删除该消息及后续（pending 提案撤销），用新文本
  /// （沿用原附件）重跑回合。
  Future<AssistantTurnHandle?> editUserMessage(
      Conversation conversation, String messageId, String newText,
      {String? reasoning}) async {
    final db = AppDatabase.instance;
    final messages = await db.getChatMessages(conversation.id);
    final idx = messages.indexWhere((m) => m.id == messageId);
    if (idx < 0 || messages[idx].role != ChatRole.user) return null;
    final original = messages[idx];
    await _truncateFrom(conversation.id, messageId);
    return startTurn(
        conversation: conversation,
        text: newText,
        attachments: original.attachments,
        reasoning: reasoning);
  }

  /// 撤回用户消息：删除该消息及后续（pending 提案撤销），不重跑。
  Future<void> recallUserMessage(
          Conversation conversation, String messageId) =>
      _truncateFrom(conversation.id, messageId);

  /// 截断：删除自 [messageId]（含）起的全部消息；这些消息里 assistant
  /// 批次产出的 pending 提案一并置 rejected（applied 的走撤销队列，
  /// 不在此处回滚）。
  Future<void> _truncateFrom(String conversationId, String messageId) async {
    final db = AppDatabase.instance;
    final messages = await db.getChatMessages(conversationId);
    final idx = messages.indexWhere((m) => m.id == messageId);
    if (idx < 0) return;
    final doomed = messages.sublist(idx);
    final batchIds = [
      for (final m in doomed)
        if (m.role == ChatRole.assistant) m.id,
    ];
    if (batchIds.isNotEmpty) {
      await db.rejectPendingProposalsByBatchIds(batchIds);
      // 批量撤销也是提案状态变化：通知各监听方（对话页托盘/列表角标/待确认区）
      ProposalService.instance.notifyProposalsChanged();
    }
    await db.deleteChatMessages([for (final m in doomed) m.id]);
    await db.touchConversation(conversationId);
  }

  // ---- 回合 pump（服务自持） ----

  /// 执行一个回合：落用户消息（首条消息生成对话标题）→ 建 streaming 状态的
  /// assistant 占位消息 → 组装请求 → 流式消费 → 文本增量、工具块落提案/回注 →
  /// 结束时把可见文本与状态写回 assistant 消息。全程事件经 [handle._emit] 广播。
  /// 检查点恢复是**尽力而为**的优化：数据库不可用/未建 v16 表时静默降级。
  ///
  /// 为什么不 warn：AppLog 的节流通知会起一个 500ms Timer，widget 测试在销毁时
  /// 会判「Timer 仍挂起」而整例失败（R03-A6 全量实测踩到两次）。下列都属于
  /// **环境不可用**而非业务异常，记为告警只会制造噪声：
  /// - `no such table ... assistant_turn_checkpoints`：老库 / 测试替身库未建 v16 表；
  /// - `databaseFactory not initialized` / `MissingPluginException`：纯 widget 测试
  ///   没有初始化 sqflite 与平台插件（生产由 AppDatabase 保证可用）。
  /// 其它错误照常 warn，不掩盖真实问题。
  static bool _isCheckpointUnavailable(Object e) {
    final s = '$e';
    if (s.contains('no such table') &&
        s.contains('assistant_turn_checkpoints')) {
      return true;
    }
    return s.contains('databaseFactory not initialized') ||
        s.contains('MissingPluginException');
  }

  static void _warnCheckpoint(String op, Object e) {
    if (_isCheckpointUnavailable(e)) return;
    AppLog.instance.warn(op, e);
  }

  /// 删检查点（失败只 warn：清理失败不影响终态结果）。
  static Future<void> _deleteCheckpointQuietly(
      AppDatabase db, String assistantMessageId) async {
    try {
      await db.deleteTurnCheckpoint(assistantMessageId);
    } catch (e) {
      _warnCheckpoint('turn.checkpoint.delete', e);
    }
  }

  /// R03-A6：启动时恢复在途回合，返回恢复条数（测试可直接 await）。
  ///
  /// 语义：**重发请求 + 跳过已处理块**（不是续接上游流）；未闭合块按既有规则丢弃。
  /// - 会话存在且 assistant 消息仍为 streaming → 重建 handle 并 unawaited 继续跑；
  /// - 否则按「非法检查点」处理：消息置 error + 删检查点（不静默标 done）；
  /// - 同会话多条检查点 → 保留 updated_at 最新，其余删掉并 warn。
  Future<int> recoverTurns() async {
    final db = AppDatabase.instance;
    var recovered = 0;
    try {
      final all = await db.getTurnCheckpoints();
      if (all.isEmpty) return 0;
      final latest = <String, AssistantTurnCheckpoint>{};
      for (final c in all) {
        final prev = latest[c.conversationId];
        if (prev == null) {
          latest[c.conversationId] = c;
          continue;
        }
        final keepNew = c.updatedAt >= prev.updatedAt;
        final drop = keepNew ? prev : c;
        AppLog.instance.warn('turn.checkpoint.stale',
            '会话 ${c.conversationId} 有多个检查点，丢弃 ${drop.assistantMessageId}');
        await _deleteCheckpointQuietly(db, drop.assistantMessageId);
        if (keepNew) latest[c.conversationId] = c;
      }

      for (final c in latest.values) {
        try {
          final conversation = await db.getConversationById(c.conversationId);
          final msg = await db.getChatMessageById(c.assistantMessageId);
          if (conversation == null ||
              msg == null ||
              msg.status != ChatMessageStatus.streaming) {
            if (msg != null) {
              await db.updateChatMessageStatus(msg.id, ChatMessageStatus.error);
            }
            await _deleteCheckpointQuietly(db, c.assistantMessageId);
            continue;
          }
          final handle = AssistantTurnHandle._(
              conversation: conversation,
              text: c.inputText,
              attachments: c.inputAttachments,
              reasoning: c.reasoning)
            ..channel = _newChannel();
          activeTurns[conversation.id] = handle;
          handle.phase.addListener(() => turnsVersion.value++);
          turnsVersion.value++;
          recovered++;
          unawaited(_runTurn(handle, resume: c));
        } catch (e) {
          _warnCheckpoint('turn.recover', e);
        }
      }
    } catch (e) {
      _warnCheckpoint('turn.recover', e);
    }
    return recovered;
  }

  /// R03-A6：运行一个回合。[resume] 非空 = 从检查点**恢复**（重发请求 + 跳过已处理块）。
  Future<void> _runTurn(AssistantTurnHandle handle,
      {AssistantTurnCheckpoint? resume}) async {
    final conversation = handle.conversation;
    final db = AppDatabase.instance;
    final now = DateTime.now().millisecondsSinceEpoch;
    final resumed = resume != null;

    late final ChatMessage assistantMsg;
    if (!resumed) {
      // ux-improvements §5.2：内存态草稿对话在首个回合落库（消息写入前）。
      await ensureConversationPersisted(conversation);
      final userMsg = ChatMessage(
        id: _uuid.v4(),
        conversationId: conversation.id,
        role: ChatRole.user,
        content: handle.text,
        attachments: handle.attachments,
        status: ChatMessageStatus.done,
        createdAt: now,
      );
      await db.insertChatMessage(userMsg);
      // 首条用户消息截断生成对话标题（design-v3 §1.4）
      if (conversation.title == '新对话') {
        final title = deriveConversationTitle(handle.text);
        // 纯附件回合没有文本：保留「新对话」，等第一条有文本的消息再命名
        if (title.isNotEmpty) {
          await db.renameConversation(conversation.id, title);
        }
      }
      await db.touchConversation(conversation.id);

      assistantMsg = ChatMessage(
        id: _uuid.v4(),
        conversationId: conversation.id,
        role: ChatRole.assistant,
        content: '',
        status: ChatMessageStatus.streaming,
        createdAt: DateTime.now().millisecondsSinceEpoch,
      );
      await db.insertChatMessage(assistantMsg);
      // 用户消息与占位已落库：让对话页立即刷新上屏（不等首个 token）
      handle._emit(const AssistantTurnStarted());
    } else {
      // 恢复：复用原 assistant 消息；不新建、不重发用户消息、不 emit TurnStarted。
      final existing = await db.getChatMessageById(resume.assistantMessageId);
      if (existing == null ||
          existing.status != ChatMessageStatus.streaming ||
          await db.getConversationById(conversation.id) == null) {
        if (existing != null) {
          await db.updateChatMessageStatus(
              existing.id, ChatMessageStatus.error);
        }
        try {
          await db.deleteTurnCheckpoint(resume.assistantMessageId);
        } catch (e) {
          _warnCheckpoint('turn.checkpoint.delete', e);
        }
        // 不得静默标 done：明确告知恢复失败
        handle._emit(const AssistantTurnError(
            '恢复失败：原生成消息不存在或已非流式状态，本次未继续生成'));
        return;
      }
      assistantMsg = existing;
    }

    final vision = await handle.channel.isVisionCapable(conversation.modelConfigId);
    final expanded =
        await expandAttachments(handle.attachments, visionCapable: vision);
    // F03 Step3/4：有截图时把「整理约定」注入系统前言（唯一拼接点见
    // screenshot_convention.dart）。约定**只进模型侧**：用户消息正文仍是
    // handle.text 原文（或 UI 的默认指令），不受影响、也不会重复拼。
    final hasScreenshot =
        await attachmentsContainScreenshot(handle.attachments);

    // B15：本回合用户**选中**的消息（附件里的 message 引用）= inbox.triage 范围。
    // 未选中的消息不进 triage、不产提案。
    final selectedMessageIds = selectedMessageIdsOf(handle.attachments);

    // R03-A6：恢复时已生成正文接着往后追加（不重复输出）
    final visible = StringBuffer(resumed ? resume.visibleText : '');
    var interrupted = false;
    String? errorText;

    // B19（2026-11-10）：只读工具回注后的**有界续跑**。
    //
    // 背景：一个回合原本只发一次请求，而工具结果是以 role=tool 的消息落库的
    // （ProposalExecutor.reportToolMessage）。若不在此刻再请求一次，模型要等
    // 用户下一句话才看得到「[工具执行结果]」——表现出来就是「工具回注后
    // Agent 停住，需要用户再问一句」。
    //
    // 规则（用户批准的最小方案）：
    // 1. 只有**只读工具结果**（ReadToolResult）触发续跑；本轮一旦产出待审批
    //    提案（ProposalCreated / ProposalDuplicate）立刻停止，等审批；
    // 2. 每轮**重建历史与请求**（否则第二轮看不到上一轮的 [工具执行结果]）；
    // 3. 续跑上限 [maxToolContinuations] 轮（首轮之外），防连环只读烧额度；
    // 4. 出错 / 中断早退；**审批通过后的续跑属 Q13，本轮不做**。
    const maxToolContinuations = 2;
    // R03-A6：恢复沿用检查点里的轮数 —— 恢复**不能**多送轮数，仍受上限约束
    var continuationRound = resumed ? resume.continuationRound : 0;
    // 恢复的首轮要按「续跑」处理历史（让模型看到已生成正文）
    var forceContinuationOnce = resumed;
    // 已处理块的序号（跨轮保存，供检查点使用）
    var lastBlockCount = resumed ? resume.nextBlockIndex : 0;
    // 首轮解析器从检查点块序号继续：已处理过的块不会再产出
    var nextParserStart = resumed ? resume.nextBlockIndex : 0;
    // F33：本轮各段思考文本（section → 文本），回合收尾落库到 assistant 消息。
    final thinkingBySection = <int, String>{};
    // R03-A6：恢复时回填已生成思考文本（历史「过程」行续上）
    if (resumed && resume.thinkingText.isNotEmpty) {
      thinkingBySection[0] = resume.thinkingText;
    }
    // F35：协议级推理内容（reasoning_content）单独占一个段号，避免与 <think> 段冲突。
    const reasoningSection = 10000;
    final reasoningBuf = StringBuffer();
    // F35：思考起止时间（首次/末次思考事件），用于落库真实耗时。
    DateTime? thinkingStartedAt;
    DateTime? thinkingLastAt;

    /// R03-A6：检查点写入的**唯一入口**（去抖 400ms 合并；落库失败只 warn）。
    ///
    /// 内容 = 恢复所需的最小状态；不阻塞事件 pump。
    Timer? checkpointTimer;
    Future<void> writeCheckpoint() async {
      try {
        final thinking = thinkingBySection.values
            .where((t) => t.trim().isNotEmpty)
            .join('\n\n');
        await db.upsertTurnCheckpoint(AssistantTurnCheckpoint(
          assistantMessageId: assistantMsg.id,
          conversationId: conversation.id,
          phase: handle.phase.value.name,
          visibleText: visible.toString(),
          thinkingText: thinking,
          nextBlockIndex: lastBlockCount,
          continuationRound: continuationRound,
          inputText: handle.text,
          inputAttachments: handle.attachments,
          reasoning: handle.reasoning,
          updatedAt: DateTime.now().millisecondsSinceEpoch,
        ));
      } catch (e) {
        // 检查点只是崩溃恢复的辅助：写失败绝不中断回合
        _warnCheckpoint('turn.checkpoint.write', e);
      }
    }

    /// 去抖版（delta 高频调用）；闭合块/续跑前直接 await [writeCheckpoint]。
    void scheduleCheckpoint() {
      checkpointTimer?.cancel();
      checkpointTimer = Timer(const Duration(milliseconds: 400), () {
        unawaited(writeCheckpoint());
      });
    }

    void markThinking() {
      final now = DateTime.now();
      thinkingStartedAt ??= now;
      thinkingLastAt = now;
      scheduleCheckpoint();
    }

    while (true) {
      final isContinuation = continuationRound > 0 || forceContinuationOnce;
      if (isContinuation) {
        // 续跑前把本轮已生成的正文先落库：第二轮请求要带上这段 narration，
        // 否则模型看不到自己上一轮说过什么，容易重复生成同一段。
        await db.updateChatMessageContent(assistantMsg.id, visible.toString());
      }
      forceContinuationOnce = false;
      // ---- 每轮：重建历史与请求（续跑必须看到上一轮回注的工具结果）----
      final history = (await db.getChatMessages(conversation.id))
          .where((m) {
            if (m.content.isEmpty) return false;
            // 本回合的 assistant 消息在 DB 里仍是 streaming（收尾才置 done）：
            // 首轮按既有规则排除；续跑轮**纳入**，且时间戳早于工具消息，
            // 顺序天然是 [user] → [assistant 正文] → [tool 结果]。
            if (m.id == assistantMsg.id) return isContinuation;
            return m.status == ChatMessageStatus.done;
          })
          .map((m) => ChatMessageModel(
              role: m.role, content: m.content, attachments: m.attachments))
          .toList();
      // 请求消息序列：说明书前言（schema 的 role 枚举无 system，前言作为
      // 首条 user 消息注入，details §2.4 说明书由 mobile 组装）+ 历史
      // （streaming/error 占位与空消息不进上下文）。
      final requestMessages = [
        ChatMessageModel(
            role: ChatRole.user,
            content: systemPreambleWithConvention(
              buildToolSpecPrompt(DateTime.now()),
              hasScreenshots: hasScreenshot)),
        ...history,
      ];

      final thinkParser = ThinkTagParser();
      // 恢复的首轮从检查点块序号继续（已处理块不再产出）；后续轮是新流，从 0 开始
      final parser = ToolBlockParser(startBlockIndex: nextParserStart);
      nextParserStart = 0;
      lastBlockCount = parser.blockCount;

      /// 本轮只读工具结果条数 / 本轮待审批提案条数（B19 续跑判据）。
      var readResultsThisRound = 0;
      var proposalsThisRound = 0;

      /// 已播报「开始流入」的工具块序号（parser 只在块闭合时产出块，
      /// 开始状态靠 inBlock + blockCount 组合探测）。
      int announcedBlockStart = -1;

      /// 闭包产出的事件中转队列（每回合独立，并行回合互不串扰）。
      final pendingEvents = <AssistantEvent>[];

      Future<void> handleBlock(ParsedToolBlock block) async {
        final outcome = await ProposalService.instance.handleToolBlock(
          conversationId: conversation.id,
          batchId: assistantMsg.id,
          block: block,
          selectedMessageIds: selectedMessageIds,
        );
        switch (outcome) {
          case ProposalCreated():
            proposalsThisRound++;
            pendingEvents.add(AssistantProposalCreated(outcome.proposal));
          case ProposalDuplicate():
            // 重放命中去重键：已有待确认项，等同于「本轮有提案」→ 不续跑。
            proposalsThisRound++;
            break;
          case ProposalValidationFailure():
            final content = '一个动作未能理解，已跳过：${outcome.reason}';
            // R03②：只读/失败的确定性回注 id（同一条 assistant 消息 + block 序号）
            await ProposalExecutor.instance.reportToolMessage(
                conversation.id, content,
                messageId: '${assistantMsg.id}_b${block.index}_result');
            pendingEvents.add(AssistantToolMessage(block.index, content));
          case ReadToolResult():
            readResultsThisRound++;
            // F31：回注正文带上工具名，历史回合的过程步骤才能显示
            // 「读取任务列表」而不是笼统的「工具回注」。
            final tool = block.tool ?? 'tool';
            final resultText = outcome.text;
            final content = '[$tool] $resultText';
            // R03②：只读工具回注也走确定性 id，重复执行同一 block 只有 1 条
            await ProposalExecutor.instance.reportToolMessage(
                conversation.id, content,
                messageId: '${assistantMsg.id}_b${block.index}_result');
            pendingEvents.add(AssistantToolMessage(block.index, content));
        }
      }

    // R03-A5（task-112）：**发请求前**做请求级预算硬闸门。
    // 每轮循环顶部判定（续跑轮也要，因为工具结果会加进历史）；
    // 超限 → 直接走既有 error 收尾（break 出 while），不发起网络请求、不静默截断。
    // desktop 路径的窗口本地不可知（见 contextWindowFor 注释）→ window==null 不判定。
    final window =
        await handle.channel.contextWindowFor(conversation.modelConfigId);
    if (window != null) {
      final budget = estimateRequestBudget(
        messages: requestMessages,
        attachments: expanded,
        limitTokens: window.tokens,
      );
      if (budget.over100) {
        errorText = '上下文超出上限：估算 $budget.usedTokens tokens / 上限 '
            '${formatContextWindowTokens(window.tokens)}（字符估算，本次未发送请求）。'
            '请精简历史/附件，或改用窗口更大的模型。';
        break;
      }
    }

    try {
      await for (final ev in handle.channel.chat(
        conversationId: conversation.id,
        messages: requestMessages,
        attachments: expanded,
        modelConfigId: conversation.modelConfigId,
        // F36：本回合生效的推理档位（对话级覆盖 ?? 端点配置）。
        reasoning: handle.reasoning,
      )) {
        switch (ev) {
          case ChatTokenDelta():
            // 先剥思考块（<think> 标签），剩余文本再过工具块解析
            final thinkRes = thinkParser.feed(ev.delta);
            if (thinkRes.thinkingChanged || thinkRes.stateChanged) {
              markThinking();
              thinkingBySection[thinkParser.sectionIndex] =
                  thinkParser.sectionThinking;
              handle._emit(AssistantThinkingDelta(thinkParser.sectionIndex,
                  thinkParser.sectionThinking, thinkParser.inThinking));
            }
            final res = parser.feed(thinkRes.text);
            // 工具块开始流入：先出占位（闭合后由提案/回注事件落定状态）
            if (parser.inBlock && parser.blockCount != announcedBlockStart) {
              announcedBlockStart = parser.blockCount;
              handle._emit(AssistantToolBlockStarted(parser.blockCount));
            }
            if (res.text.isNotEmpty) {
              visible.write(res.text);
              handle._emit(AssistantTextDelta(res.text, visible.toString()));
              scheduleCheckpoint(); // R03-A6：正文增量去抖落检查点
            }
            for (final block in res.blocks) {
              await handleBlock(block);
            }
            if (res.blocks.isNotEmpty) {
              // R03-A6：闭合块处理后**立即**落检查点（避免崩溃后重放已处理块）
              lastBlockCount = parser.blockCount;
              await writeCheckpoint();
            }
          case ChatReasoningDelta():
            // F35：协议级推理内容（reasoning_content）直接作为思考段上报，
            // 不经过 <think> 解析器；与正文分段互不影响。
            markThinking();
            reasoningBuf.write(ev.delta);
            thinkingBySection[reasoningSection] = reasoningBuf.toString();
            handle._emit(AssistantThinkingDelta(
                reasoningSection, reasoningBuf.toString(), true));
          case ChatProposalEvent():
            // desktop 不透传 proposal 事件（提案由手机端落库）；忽略。
            break;
          case ChatUsage():
            // F40：真实 usage 只记录（末帧覆盖），不影响正文/工具解析。
            handle.lastUsage = ev;
          case ChatDone():
            break;
          case ChatError():
            errorText = ev.error;
        }
        // 中转闭包产出的事件
        while (pendingEvents.isNotEmpty) {
          handle._emit(pendingEvents.removeAt(0));
        }
        if (errorText != null) break;
      }
    } catch (e) {
      errorText = '$e';
    }

    // 流收尾：先冲思考解析器的暂存（标签前缀残段按普通内容落出），
    // 未闭合工具块整体丢弃（details §2.2），尾行文本仍上屏
    final thinkTail = thinkParser.finish();
    if (thinkTail.thinkingChanged || thinkTail.stateChanged) {
      markThinking();
      thinkingBySection[thinkParser.sectionIndex] =
          thinkParser.sectionThinking;
      handle._emit(AssistantThinkingDelta(
          thinkParser.sectionIndex, thinkParser.sectionThinking, false));
    }
    final toolTail = parser.feed(thinkTail.text);
    if (toolTail.text.isNotEmpty) {
      visible.write(toolTail.text);
      handle._emit(AssistantTextDelta(toolTail.text, visible.toString()));
    }
    for (final block in toolTail.blocks) {
      await handleBlock(block);
    }
    final tail = parser.finish(interrupted: interrupted || errorText != null);
    if (tail.text.isNotEmpty) {
      visible.write(tail.text);
      handle._emit(AssistantTextDelta(tail.text, visible.toString()));
    }
    for (final block in tail.blocks) {
      await handleBlock(block);
    }
      while (pendingEvents.isNotEmpty) {
        handle._emit(pendingEvents.removeAt(0));
      }

      // ---- B19 续跑判定 ----
      // 只读回注过（readResultsThisRound > 0）、本轮没有待审批提案、
      // 还有轮数余额、且没有错误/中断时才继续。
      final shouldContinue = errorText == null &&
          !interrupted &&
          !handle.cancelledByUser &&
          readResultsThisRound > 0 &&
          proposalsThisRound == 0 &&
          continuationRound < maxToolContinuations;
      if (!shouldContinue) break;
      // R03-A6：续跑前把当前进度落检查点（取消/崩溃也能从这里恢复）
      await writeCheckpoint();
      continuationRound++;
      // 续跑沿用**同一个** handle 与 assistantMsg：阶段拨回「思考中」，
      // 界面继续显示同一个进行态；不新增事件类型（避免 UI 改动）。
      handle.phase.value = TurnPhase.thinking;
    }

    // F33：思考文本落库（空则不写，保持 NULL）；历史「过程」行据此渲染思考块。
    final thinkingText = thinkingBySection.values
        .where((t) => t.trim().isNotEmpty)
        .join('\n\n')
        .trim();
    if (thinkingText.isNotEmpty) {
      final started = thinkingStartedAt;
      final last = thinkingLastAt;
      final ms = (started != null && last != null)
          ? last.difference(started).inMilliseconds
          : null;
      await db.updateChatMessageThinking(assistantMsg.id, thinkingText,
          thinkingMs: ms);
    }

    // R03-A6：终态（done / error / 取消后落到 done）先写终态、再删检查点。
    checkpointTimer?.cancel();
    if (errorText != null) {
      await db.updateChatMessageContent(assistantMsg.id, visible.toString());
      await db.updateChatMessageStatus(
          assistantMsg.id, ChatMessageStatus.error);
      await _deleteCheckpointQuietly(db, assistantMsg.id);
      handle._emit(AssistantTurnError(errorText));
    } else {
      await db.updateChatMessageContent(assistantMsg.id, visible.toString());
      await db.updateChatMessageStatus(
          assistantMsg.id, ChatMessageStatus.done);
      await _deleteCheckpointQuietly(db, assistantMsg.id);
      handle._emit(const AssistantTurnDone());
    }

    // 回合收尾：移出在途表并通知（对话列表状态指示熄灭）
    if (activeTurns[conversation.id] == handle) {
      activeTurns.remove(conversation.id);
    }
    turnsVersion.value++;
    handle._close();
  }
}
