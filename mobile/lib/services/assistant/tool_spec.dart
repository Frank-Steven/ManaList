/// 原子工具说明书（design-v3 §5.2、design-v3-details §2.4）：
/// 工具名、参数、示例与纪律说明的**单一事实源**，由 mobile 组装进 system prompt
/// （desktop /v1/chat 只透传、不持有说明书；双端提示词同步惯例已终结）。
library;

/// 工具类型：写工具一律落待确认区审批；只读工具直接执行并回注结果。
enum ToolKind { write, read }

class ToolSpec {
  final String name;
  final ToolKind kind;

  /// 人类可读的一句话说明（进提示词，也用于待确认区摘要兜底）。
  final String description;

  /// 参数说明（进提示词的自由文本，逐参数一行）。
  final String paramsDoc;

  /// 调用示例（```tool 块内容，进提示词）。
  final String example;

  /// 预留工具（如 inbox.triage）：不进提示词，调用一律拒绝。
  final bool reserved;

  /// 渐进披露（2026-12 强脚手架）：true = 说明书里只给一行目录，
  /// 完整参数与示例由模型用 tool.describe 按需取回；false = 常驻全量
  /// （高频工具，小模型多一跳查询只会多错一次）。
  final bool deferred;

  const ToolSpec({
    required this.name,
    required this.kind,
    required this.description,
    required this.paramsDoc,
    required this.example,
    this.reserved = false,
    this.deferred = false,
  });
}

class ToolNames {
  static const taskCreate = 'task.create';
  static const taskUpdate = 'task.update';
  static const taskDelete = 'task.delete';
  static const taskList = 'task.list';
  static const taskSearch = 'task.search';
  static const noteCreate = 'note.create';
  static const noteAppend = 'note.append';
  static const noteRead = 'note.read';
  static const anchorCreate = 'anchor.create';
  static const anchorRemove = 'anchor.remove';
  static const librarySearch = 'library.search';
  static const attachmentRead = 'attachment.read';
  static const messageSetPriority = 'message.set_priority';
  static const inboxTriage = 'inbox.triage';

  /// 渐进披露入口（2026-12 强脚手架）：低频工具只给目录，模型用本工具
  /// 按需取完整参数说明与示例后再调用。
  static const toolDescribe = 'tool.describe';
}

/// 首版工具清单（design-v3 §5.2）。
const List<ToolSpec> kToolSpecs = [
  ToolSpec(
    name: ToolNames.taskCreate,
    kind: ToolKind.write,
    description: '新建一个任务',
    paramsDoc: 'title(必填, 不超过20字); description; kind: point|range(默认point); '
        'startAt/endAt: 本地时间 "YYYY-MM-DDTHH:mm"(point只需startAt, 无时间可省略); '
        'priority: important|normal|minor(默认normal); '
        'remindKind: notification|sticky|alarm(默认notification, 有startAt才生效: '
        'notification到点一条可滑走/sticky常驻需手动关闭/alarm闹钟响铃); '
        'dependsOn: 依赖任务id列表(可选, 这些任务先完成后本任务才就绪)',
    example:
        '{"tool":"task.create","args":{"title":"买菜","startAt":"2026-10-29T18:00"}}',
  ),
  ToolSpec(
    name: ToolNames.taskUpdate,
    kind: ToolKind.write,
    description: '修改一个未归档任务的一个或多个字段',
    paramsDoc: 'id(必填); 可改字段: title/description/kind/startAt/endAt/priority/'
        'remindKind(notification|sticky|alarm)/status(active|done)。已归档任务不可修改',
    example:
        '{"tool":"task.update","args":{"id":"<任务id>","priority":"important"}}',
  ),
  ToolSpec(
    name: ToolNames.taskDelete,
    kind: ToolKind.write,
    description: '删除一个未归档任务',
    paramsDoc: 'id(必填)。已归档任务不可删除',
    example: '{"tool":"task.delete","args":{"id":"<任务id>"}}',
  ),
  ToolSpec(
    name: ToolNames.taskList,
    kind: ToolKind.read,
    description: '列出任务（只读，直接执行）',
    paramsDoc: 'status: active|done|archived(默认active); limit(默认50)',
    example: '{"tool":"task.list","args":{"status":"active","limit":20}}',
  ),
  ToolSpec(
    name: ToolNames.taskSearch,
    kind: ToolKind.read,
    description: '按标题/描述检索任务（只读，直接执行）',
    paramsDoc: 'query(必填)',
    example: '{"tool":"task.search","args":{"query":"买菜"}}',
  ),
  ToolSpec(
    name: ToolNames.noteCreate,
    kind: ToolKind.write,
    deferred: true,
    description: '新建一篇 markdown 笔记',
    paramsDoc: 'title(必填); content(markdown 正文); chapterId(可选, 缺省放入第一个章节)',
    example:
        '{"tool":"note.create","args":{"title":"购物清单","content":"- 牛奶\\n- 鸡蛋"}}',
  ),
  ToolSpec(
    name: ToolNames.noteAppend,
    kind: ToolKind.write,
    deferred: true,
    description: '向一篇笔记末尾追加内容',
    paramsDoc: 'noteId(必填); content(必填, 追加的 markdown 内容)',
    example:
        '{"tool":"note.append","args":{"noteId":"<笔记id>","content":"\\n补充一行"}}',
  ),
  ToolSpec(
    name: ToolNames.noteRead,
    kind: ToolKind.read,
    deferred: true,
    description: '读取一篇笔记（只读，直接执行）',
    paramsDoc: 'noteId(必填)',
    example: '{"tool":"note.read","args":{"noteId":"<笔记id>"}}',
  ),
  ToolSpec(
    name: ToolNames.anchorCreate,
    kind: ToolKind.write,
    deferred: true,
    description: '把库中对象（一条消息/一个笔记章节/一个文件）关联到一个任务',
    paramsDoc: 'targetType: message|chapter|file(必填); targetId(必填: 消息/章节/文件 id); '
        'taskId(必填)。对象级关联，不改动任何正文',
    example:
        '{"tool":"anchor.create","args":{"targetType":"message","targetId":"<消息id>","taskId":"<任务id>"}}',
  ),
  ToolSpec(
    name: ToolNames.anchorRemove,
    kind: ToolKind.write,
    deferred: true,
    description: '移除一个任务锚点（只删关联，不动正文）',
    paramsDoc: 'anchorId(必填)',
    example: '{"tool":"anchor.remove","args":{"anchorId":"<锚点id>"}}',
  ),
  ToolSpec(
    name: ToolNames.librarySearch,
    kind: ToolKind.read,
    deferred: true,
    description: '检索库：笔记/消息/文件的标题与正文（只读，直接执行）',
    paramsDoc: 'query(必填); types: ["note","message","file"] 子集(可选, 默认全部)',
    example: '{"tool":"library.search","args":{"query":"报销"}}',
  ),
  // 2026-12（用户定稿③）：历史附件的主动访问——对话里带附件的消息会以
  // 「[附件] type「名字」(type=…, id=…)」形式声明，模型按需调用本工具
  // 读取内容，不再依赖当轮被动灌输。
  ToolSpec(
    name: ToolNames.attachmentRead,
    kind: ToolKind.read,
    description: '读取对话中任何一条消息携带的附件内容（只读，直接执行）。'
        '历史消息里的附件以 [附件] 声明行给出 type 与 id；'
        '需要查看时请主动调用，不要让用户重新发送',
    paramsDoc: 'type: note|message|file(必填); id(必填: 附件对象的 id)',
    example:
        '{"tool":"attachment.read","args":{"type":"file","id":"<文件id>"}}',
  ),
  ToolSpec(
    name: ToolNames.messageSetPriority,
    kind: ToolKind.write,
    deferred: true,
    description: '标记一条消息的优先级（一条消息一个提案）',
    paramsDoc: 'messageId(必填); priority: red|yellow|green|junk|none(必填)',
    example:
        '{"tool":"message.set_priority","args":{"messageId":"<消息id>","priority":"junk"}}',
  ),
  // 提案生成器（details §4）：只读执行免审批，产出落到待确认区。
  ToolSpec(
    name: ToolNames.inboxTriage,
    kind: ToolKind.read,
    deferred: true,
    description: '对指定范围的未处理消息批量评估（垃圾规则本地预过滤 + 模型分批评估），'
        '产出一组 message.set_priority / task.create 提案到待确认区；'
        '本身不直接改任何数据',
    paramsDoc: 'scope: {status: 仅支持 "pending", limit: 1..50（默认50，'
        '超过50会报错，请分批调用）}。重试原批次时只传 retryOf（汇总中的批次标识），不传 scope。',
    example: '{"tool":"inbox.triage","args":{"scope":{"status":"pending","limit":50}}}',
  ),
  // 渐进披露入口（2026-12 强脚手架）：常驻说明书，目录里的低频工具经它取详情。
  ToolSpec(
    name: ToolNames.toolDescribe,
    kind: ToolKind.read,
    description: '查询一个工具的完整参数说明与调用示例（只读，直接执行）。'
        '「更多工具」目录里的工具调用前请先查询',
    paramsDoc: 'name(必填): 工具名，如 note.create',
    example: '{"tool":"tool.describe","args":{"name":"note.create"}}',
  ),
];

ToolSpec? toolSpecByName(String name) {
  for (final s in kToolSpecs) {
    if (s.name == name) return s;
  }
  return null;
}

/// 组装进 system prompt 的工具说明书（design-v3-details §2.4）。
/// [now] 注入当前本地时间，供模型解析相对日期。
///
/// [progressive] = true（默认，2026-12 强脚手架）：高频工具常驻全量说明，
/// 低频工具只给一行目录（deferred），模型用 tool.describe 按需取详情——
/// 小模型上下文有限，说明书每轮请求都重复发送，目录化后显著瘦身。
/// false = 全部工具全量说明（旧行为，评估 A/B 与回退用）。
String buildToolSpecPrompt(DateTime now, {bool progressive = true}) {
  String fmt(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')} '
      '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')} '
      '(周${'日一二三四五六'[d.weekday % 7]})';
  final buf = StringBuffer()
    ..writeln('你是 ManaList 的个人助理。用户可以与你对话，你可以通过「工具调用块」操作应用。')
    ..writeln('当前本地时间：${fmt(now)}。解析相对日期（如"明天""本周五"）以此为基准。')
    ..writeln()
    ..writeln('## 工具调用块格式')
    ..writeln('在回复中内嵌围栏块，一块一个原子调用（字段仅 tool / args）：')
    ..writeln('```tool')
    ..writeln('{"tool":"task.create","args":{"title":"买菜"}}')
    ..writeln('```')
    ..writeln('普通回复文本与工具块可任意交错；一个回合允许输出多个块。')
    ..writeln('推理过程可用 <think>...</think> 标签包裹（不会展示为正文）；'
        '一个回合中思考与正文可多次交替。')
    ..writeln()
    ..writeln('## 纪律（必须遵守）')
    ..writeln('1. 原子化：一个工具块只表达一个最小变更；做多件事就输出多个块。')
    ..writeln('2. 全量审批：写工具的调用不直接生效，会进入「待确认区」由用户人工审批；'
        '你只负责生成提案，不要声称已生效。')
    ..writeln('3. 只读工具（task.list/task.search/note.read/library.search/attachment.read/'
        'tool.describe）会直接执行并把结果回给你。')
    ..writeln('   历史消息里带 [附件] 声明行的内容（如早轮发送的截图/文件），'
        '用 attachment.read 按 type+id 主动读取，任何时候都可以。')
    ..writeln('   inbox.triage 也会直接执行：它只读消息、产出提案到待确认区，'
        '执行后你会收到提案数量汇总，不要声称消息已被标记或任务已创建。')
    ..writeln('4. 已归档任务不可修改/删除；没有删除笔记/文件的工具；不要触碰设置与密钥。')
    ..writeln('5. 引用库中实体时使用其真实 id（附件以 [#note:标题] 等形式给出上下文）。')
    ..writeln('6. 工具调用**只能**用上面的 ```tool 围栏格式；禁止输出 '
        'call:工具名{参数} 之类的伪函数调用文本。')
    ..writeln()
    ..writeln('## 工具清单');

  String fullSection(ToolSpec s) =>
      '### ${s.name}（${s.kind == ToolKind.read ? '只读' : '写，需审批'}）\n'
      '${s.description}\n'
      '参数：${s.paramsDoc}\n'
      '示例：${s.example}\n';

  for (final s in kToolSpecs) {
    if (s.reserved || (progressive && s.deferred)) continue;
    buf.writeln(fullSection(s).trim());
  }
  if (progressive) {
    final deferred = [
      for (final s in kToolSpecs)
        if (!s.reserved && s.deferred) s,
    ];
    if (deferred.isNotEmpty) {
      buf
        ..writeln()
        ..writeln('## 更多工具（按需加载）')
        ..writeln('以下工具给出一行目录（含参数要点）；示例与完整说明可用 '
            'tool.describe 查询。目录里的信息已经足够正确调用时可直接调用：');
      for (final s in deferred) {
        // 2026-12 评估集实测：目录只给描述时模型会按高频工具的 id 习惯
        // 猜参数名（noteId/anchorId/messageId 全错成 id）——参数要点必须内联。
        buf.writeln('- ${s.name}（${s.kind == ToolKind.read ? '只读' : '写，需审批'}）：'
            '${s.description}。参数：${s.paramsDoc}');
      }
    }
  }
  return buf.toString();
}

/// tool.describe 只读工具的输出：一个工具的完整说明书（格式与常驻章节一致）。
/// [name] 未知或预留时返回可用的工具名清单，让模型自修正。
String describeToolText(String name) {
  final spec = toolSpecByName(name);
  if (spec == null || spec.reserved) {
    final available =
        kToolSpecs.where((s) => !s.reserved).map((s) => s.name).join(' / ');
    return '没有名为「$name」的工具。可用工具：$available';
  }
  return '### ${spec.name}（${spec.kind == ToolKind.read ? '只读，直接执行' : '写，需审批'}）\n'
      '${spec.description}\n'
      '参数：${spec.paramsDoc}\n'
      '调用格式（围栏块）：\n```tool\n${spec.example}\n```';
}

/// 校验失败回注（2026-12 强脚手架）：错误原因 + 模型上次输出 + 修复模板
/// 三件套——只说「再试一次」小模型不会自修正，把它的原始输出和正确范式
/// 一起回注，下一轮它才能对着改。第一行是给人看的简明结论。
///
/// [raw] 为模型原始块文本（截断 400 字防爆历史）；[tool] 命中已知工具时
/// 附修复模板，未知工具改列可用工具清单。
String validationFailureNote(String? tool, String? raw, String reason) {
  final buf = StringBuffer('一个动作未能理解，已跳过：$reason');
  final trimmed = raw?.trim() ?? '';
  if (trimmed.isNotEmpty) {
    final shown =
        trimmed.length > 400 ? '${trimmed.substring(0, 400)}…（已截断）' : trimmed;
    buf.write('\n你的输出：$shown');
  }
  final spec = tool == null ? null : toolSpecByName(tool);
  if (spec != null && !spec.reserved) {
    buf.write('\n修复模板（参数：${spec.paramsDoc}）：\n```tool\n${spec.example}\n```');
  } else {
    final available =
        kToolSpecs.where((s) => !s.reserved).map((s) => s.name).join(' / ');
    buf.write('\n可用工具：$available');
  }
  return buf.toString();
}
