import 'dart:convert';

/// 工具调用块流式解析状态机（design-v3-details §2.2）。
///
/// 模型在回复中内嵌围栏块（```tool ... ```，容错 ```json 误标），
/// 本解析器按 token 增量喂入：
/// - TEXT 段照常上屏（[ToolFeedResult.text]）；
/// - 进入块内后暂停该段上屏，块闭合 → 解析 JSON → 产出 [ParsedToolBlock]；
/// - 解析失败（坏 JSON / 缺字段）不抛出，块带 [ParsedToolBlock.parseError]
///   返回，由上层回写「一个动作未能理解，已跳过」；
/// - 流中断（[finish] interrupted=true）：未闭合块整体丢弃。
///
/// 2026-12 容错②：本地/小模型常见的**伪函数调用格式**
/// `call:tool.name{k:v,k:v}`（不走围栏，甚至多个调用挤在一行）也抽成
/// 工具块——用户实测截图：模型连发 5 个 attachment.read 全部裸显在正文里。
/// 围栏格式仍是唯一正式格式（提示词已声明）；伪调用只兜基本参数形态。
///
/// 去重键：块序号为每个解析器实例内 0 起递增（对应一条 assistant 消息的
/// blockIndex）；与 chatMessageId 组合即 details §2.3 的去重键
/// （落库提案 id = '<chatMessageId>_b<blockIndex>'，见 proposal_service）。

/// 解析出的一个工具调用块。
class ParsedToolBlock {
  /// 本条 assistant 消息内的块序号（0 起）。
  final int index;

  /// 工具名（解析失败时为 null）。
  final String? tool;

  /// 调用参数（解析失败时为 null）。
  final Map<String, dynamic>? args;

  /// 块内原文（去除围栏后的 JSON 文本， trimmed）。
  final String raw;

  /// 解析失败原因；null 表示解析成功。
  final String? parseError;

  const ParsedToolBlock({
    required this.index,
    this.tool,
    this.args,
    required this.raw,
    this.parseError,
  });

  bool get ok => parseError == null && tool != null && args != null;
}

/// 一次喂入的产出。
class ToolFeedResult {
  /// 可上屏的文本增量（TEXT 段；块内内容不含在内）。
  final String text;

  /// 本次喂入期间闭合的块。
  final List<ParsedToolBlock> blocks;

  const ToolFeedResult({this.text = '', this.blocks = const []});
}

/// finish 的产出：除文本外，报告是否丢弃了未闭合块。
class ToolFinishResult {
  final String text;
  final List<ParsedToolBlock> blocks;

  /// 流中断时未闭合块被整体丢弃（details §2.2：已落库提案保留）。
  final bool discardedUnclosedBlock;

  const ToolFinishResult({
    this.text = '',
    this.blocks = const [],
    this.discardedUnclosedBlock = false,
  });
}

enum _State { text, inBlock }

class ToolBlockParser {
  _State _state = _State.text;

  /// 未按行完整到达的尾部（跨 chunk 的行缓存）。
  String _lineBuffer = '';

  /// 块内累积的 JSON 文本。
  final StringBuffer _blockBuffer = StringBuffer();

  /// R03-A6：恢复时可从指定块序号继续（0 = 全新回合）。
  ///
  /// 只影响块**编号**；feed/finish 的解析逻辑一字不改 —— 已处理过的块在恢复后
  /// 不会再被解析出来（模板解析定位由 [ToolBlockParser.startBlockIndex] 决定）。
  int _blockIndex;

  ToolBlockParser({int startBlockIndex = 0}) : _blockIndex = startBlockIndex;

  /// 已闭合块数（= 下一个块的 blockIndex）。
  int get blockCount => _blockIndex;

  /// 当前是否在工具块内（流中断判定用）。
  bool get inBlock => _state == _State.inBlock;

  /// 喂入一段增量文本。
  ///
  /// TEXT 段尽量增量上屏：完整行立即处理；未完成的尾行若不含 '`'
  /// （不可能变成围栏行）也立即上屏，含 '`' 或可能是半截伪调用
  /// （`call:` 前缀/未闭合参数）的尾行暂存等下一段——
  /// 保证围栏与伪调用跨 chunk 拆分时不被误判成普通文本。
  ToolFeedResult feed(String delta) {
    if (delta.isEmpty) return const ToolFeedResult();
    _lineBuffer += delta;
    final text = StringBuffer();
    final blocks = <ParsedToolBlock>[];
    var nl = _lineBuffer.indexOf('\n');
    while (nl >= 0) {
      final line = _lineBuffer.substring(0, nl);
      _lineBuffer = _lineBuffer.substring(nl + 1);
      _processLine(line, '$line\n', text, blocks);
      nl = _lineBuffer.indexOf('\n');
    }
    if (_state == _State.text &&
        _lineBuffer.isNotEmpty &&
        !_lineBuffer.contains('`') &&
        !_couldBePendingCall(_lineBuffer)) {
      text.write(_lineBuffer);
      _lineBuffer = '';
    }
    return ToolFeedResult(
        text: text.toString(), blocks: List.unmodifiable(blocks));
  }

  /// 流结束。interrupted=true（网络断/用户取消）时未闭合块整体丢弃；
  /// 正常结束时尾行若是闭合围栏也按闭合处理（模型偶尔省最后的换行）。
  ToolFinishResult finish({bool interrupted = false}) {
    final text = StringBuffer();
    final blocks = <ParsedToolBlock>[];
    var discarded = false;
    if (_lineBuffer.isNotEmpty) {
      final tail = _lineBuffer;
      _lineBuffer = '';
      _processLine(tail, tail, text, blocks, isFinalTail: true);
    }
    if (_state == _State.inBlock) {
      // 未闭合块：正常结束也按丢弃处理（缺闭合围栏的块不可信），
      // 但只有 interrupted 才算「流中断」语义。
      discarded = true;
      _state = _State.text;
      _blockBuffer.clear();
    }
    return ToolFinishResult(
      text: text.toString(),
      blocks: List.unmodifiable(blocks),
      discardedUnclosedBlock: discarded && interrupted,
    );
  }

  void _processLine(String line, String lineWithNl, StringBuffer text,
      List<ParsedToolBlock> blocks,
      {bool isFinalTail = false}) {
    final trimmed = line.trim();
    if (_state == _State.text) {
      if (trimmed.startsWith('```')) {
        // 围栏语言标识：tool 为约定，json 为容错误标（details §2.1）；
        // 其余语言标识/无标识的代码块是普通文本，原样上屏。
        final lang = trimmed.substring(3).trim().toLowerCase();
        if (lang == 'tool' || lang == 'json') {
          _state = _State.inBlock;
          _blockBuffer.clear();
          return;
        }
      }
      // 2026-12 容错②：伪函数调用格式（正文与调用可能挤在同一行）
      if (line.contains('call:')) {
        _extractInlineCalls(line, lineWithNl, text, blocks);
        return;
      }
      text.write(lineWithNl);
      return;
    }
    // IN_BLOCK：闭合围栏 = 整行就是 ```（容忍行内多余空白）。
    if (trimmed == '```' || trimmed.startsWith('``` ')) {
      blocks.add(_closeBlock());
      return;
    }
    if (isFinalTail && trimmed.isEmpty) return; // 末尾空行不进块
    _blockBuffer
      ..write(line)
      ..write('\n');
  }

  ParsedToolBlock _closeBlock() {
    final raw = _blockBuffer.toString().trim();
    _blockBuffer.clear();
    _state = _State.text;
    final index = _blockIndex++;
    if (raw.isEmpty) {
      return ParsedToolBlock(
          index: index, raw: raw, parseError: '工具块为空');
    }
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (e) {
      return ParsedToolBlock(
          index: index, raw: raw, parseError: '工具块 JSON 解析失败：$e');
    }
    if (decoded is! Map) {
      return ParsedToolBlock(
          index: index, raw: raw, parseError: '工具块须为 JSON 对象');
    }
    final map = decoded.cast<String, dynamic>();
    final tool = map['tool'];
    final args = map['args'];
    if (tool is! String || tool.isEmpty) {
      return ParsedToolBlock(
          index: index, raw: raw, parseError: '工具块缺少 tool 字段');
    }
    return ParsedToolBlock(
      index: index,
      tool: tool,
      args: args is Map
          ? args.cast<String, dynamic>()
          : (args == null ? const {} : null),
      raw: raw,
      parseError: args == null || args is Map ? null : 'args 须为 JSON 对象',
    );
  }

  /// 伪函数调用（2026-12 容错②）：`call:tool.name{args}`。
  /// 工具名必须含点（task.create 形态），参数不含嵌套大括号。
  static final _inlineCallRe = RegExp(
      r'call:([a-zA-Z][a-zA-Z0-9]*(?:\.[a-zA-Z_][a-zA-Z0-9_]*)+)\{([^{}]*)\}');

  /// 尾行是否可能是**半截伪调用**：含 `call:`（参数可能未闭合），
  /// 或行尾是 `call:` 的前缀（前缀跨 chunk 拆分）。命中的尾行暂存，
  /// 等下一段/换行再判定——与含 '`' 尾行的处理同口径。
  static bool _couldBePendingCall(String s) {
    if (s.contains('call:')) return true;
    const prefix = 'call:';
    final tail = s.length <= prefix.length
        ? s
        : s.substring(s.length - prefix.length);
    for (var k = tail.length; k >= 1; k--) {
      if (prefix.startsWith(tail.substring(tail.length - k))) return true;
    }
    return false;
  }

  /// 行内抽取全部伪调用：调用抽成工具块，其余文本原样上屏。
  /// 行尾换行只在有文本上屏时补回（整行都是调用时一行抹掉，不留空行）。
  void _extractInlineCalls(String line, String lineWithNl, StringBuffer text,
      List<ParsedToolBlock> blocks) {
    final before0 = text.length;
    var last = 0;
    var matched = false;
    for (final m in _inlineCallRe.allMatches(line)) {
      final before = line.substring(last, m.start);
      if (before.trim().isNotEmpty) text.write(before);
      blocks.add(_inlineCallBlock(m.group(1)!, m.group(2)!));
      last = m.end;
      matched = true;
    }
    if (!matched) {
      text.write(lineWithNl);
      return;
    }
    final after = line.substring(last);
    if (after.trim().isNotEmpty) text.write(after);
    if (text.length > before0) text.write('\n');
  }

  ParsedToolBlock _inlineCallBlock(String tool, String argsRaw) {
    final raw = 'call:$tool{$argsRaw}';
    final index = _blockIndex++;
    final args = parseInlineCallArgs(argsRaw);
    if (args == null) {
      return ParsedToolBlock(
          index: index, raw: raw, parseError: '伪调用参数解析失败');
    }
    return ParsedToolBlock(index: index, tool: tool, args: args, raw: raw);
  }
}

/// 伪调用参数解析（2026-12 容错②，纯函数便于单测）：
/// `k:v,k:v` 简写（兼容带引号字符串/数字/布尔；引号内逗号不断开），
/// 或完整 JSON 对象。返回 null = 无法解析（上层按「未能理解」处理）。
/// 值里的冒号（如时间 "18:00"）不受影响——只在首个冒号处切键。
Map<String, dynamic>? parseInlineCallArgs(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return <String, dynamic>{};
  if (trimmed.startsWith('{')) {
    try {
      final d = jsonDecode(trimmed);
      if (d is Map) return d.cast<String, dynamic>();
    } catch (_) {
      // 落到 null
    }
    return null;
  }
  // 顶层逗号切分（双引号内的逗号不算）
  final parts = <String>[];
  var inQuote = false;
  var start = 0;
  for (var i = 0; i < trimmed.length; i++) {
    final c = trimmed[i];
    if (c == '"') inQuote = !inQuote;
    if (c == ',' && !inQuote) {
      parts.add(trimmed.substring(start, i));
      start = i + 1;
    }
  }
  parts.add(trimmed.substring(start));
  final out = <String, dynamic>{};
  for (final part in parts) {
    final colon = part.indexOf(':');
    if (colon <= 0) return null;
    final key = part.substring(0, colon).trim();
    var value = part.substring(colon + 1).trim();
    if (key.isEmpty || value.isEmpty) return null;
    if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
      value = value.substring(1, value.length - 1);
    }
    out[key] = switch (value) {
      'true' => true,
      'false' => false,
      _ => num.tryParse(value) ?? value,
    };
  }
  return out;
}
