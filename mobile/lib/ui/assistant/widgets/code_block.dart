import "package:flutter/material.dart";
import "package:flutter/services.dart";
import "package:flutter_markdown/flutter_markdown.dart";
import "package:markdown/markdown.dart" as md;

/// F21 第③阶段：Markdown fenced code block 渲染。
///
/// 要求：**横向滚动不换行、不撑宽容器**（SingleChildScrollView + softWrap:false）
/// ＋ 右上角**常驻**复制按钮（命中 ≥44dp），复制后轻提示；
/// 只替换 `pre` 元素，普通段落/列表/表格的渲染完全不碰。
class MarkdownCodeBlock extends StatelessWidget {
  const MarkdownCodeBlock({
    super.key,
    required this.code,
    required this.colorScheme,
  });

  final String code;
  final ColorScheme colorScheme;

  Future<void> _copy(BuildContext context) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    await Clipboard.setData(ClipboardData(text: code));
    messenger?.showSnackBar(
      const SnackBar(
        content: Text("已复制代码"),
        duration: Duration(milliseconds: 1500),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const ValueKey("markdown-code-block"),
      width: double.infinity,
      margin: const EdgeInsets.symmetric(vertical: 6),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
      ),
      padding: const EdgeInsets.fromLTRB(10, 2, 10, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              IconButton(
                key: const ValueKey("code-copy"),
                tooltip: "复制代码",
                constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
                padding: EdgeInsets.zero,
                iconSize: 18,
                color: colorScheme.onSurfaceVariant,
                icon: const Icon(Icons.copy_outlined),
                onPressed: () => _copy(context),
              ),
            ],
          ),
          SingleChildScrollView(
            key: const ValueKey("code-scroll"),
            scrollDirection: Axis.horizontal,
            child: Text(
              code,
              softWrap: false,
              style: TextStyle(
                fontFamily: "monospace",
                fontSize: 13,
                height: 1.45,
                color: colorScheme.onSurface,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 把 Markdown 的 `pre`（fenced / 缩进代码块）换成 [MarkdownCodeBlock]。
/// 返回 null 表示「不接管」，交回 flutter_markdown 默认渲染。
class FencedCodeBuilder extends MarkdownElementBuilder {
  FencedCodeBuilder(this.colorScheme);

  final ColorScheme colorScheme;

  @override
  Widget? visitElementAfter(md.Element element, TextStyle? preferredStyle) {
    final code = element.textContent.trimRight();
    if (code.isEmpty) return null;
    return MarkdownCodeBlock(code: code, colorScheme: colorScheme);
  }

  /// B34（2026-11-22，task-36 候选）：pre 内**所有** code 文本节点
  /// （空 / 空白 / 非空）统一换成不可见占位。
  ///
  /// 不可见节点**不携带代码文本**、不改 AST；可见代码只由 visitElementAfter
  /// 用原 element.textContent 创建（MarkdownCodeBlock 容器/复制/横滚均不变）。
  /// 这样上游块收尾时每条 inline 都有合法子节点可 flush，不再触发
  /// builder.dart:267 的 assert(_inlines.isEmpty)。
  /// 本方法只在 pre 内被调用（builder.dart:406 以 _blocks.last.tag 为键）。
  @override
  Widget? visitText(md.Text text, TextStyle? preferredStyle) =>
      const SizedBox.shrink();
}
// ---- 2026-12（用户定稿）：Markdown 显示层容错 ----
//
// 只改**显示副本**、绝不落库。取代 B34 的「未闭合围栏期间退回默认 pre」：
// 补齐后全程走 FencedCodeBuilder（复制按钮常驻），且历史消息里被
// 取消/出错回合留下的未闭合围栏也不再触发 flutter_markdown 块收尾断言。

/// 行级围栏标记信息（反引号/波浪号 run 长度 + 缩进）。
({String char, int run, int indent})? _fenceMarker(String line) {
  var i = 0;
  var indent = 0;
  while (i < line.length && line.codeUnitAt(i) == 0x20 && indent < 4) {
    i += 1;
    indent += 1;
  }
  if (indent > 3 || i >= line.length) return null;
  final char = line[i];
  if (char != '`' && char != '~') return null;
  var run = 0;
  while (i + run < line.length && line[i + run] == char) {
    run += 1;
  }
  if (run < 3) return null;
  return (char: char, run: run, indent: indent);
}

/// 未闭合的开栏信息；null = 没有未闭合围栏。
///
/// 行级状态机，不做奇偶计数（计数会被行内反引号、语言标识、缩进代码块
/// 带偏）：
/// - 开栏：行首（至多 3 个空格缩进）连续 ≥3 个反引号或波浪号，
///   其后允许语言标识；
/// - 闭栏：与开栏同字符、长度不短于开栏，且围栏之后只剩空白；
/// - 普通行、行内反引号、4 个及以上空格缩进的代码行都不算围栏。
({String char, int run, int indent})? _unclosedFence(String text) {
  ({String char, int run, int indent})? open;
  for (final line in text.split('\n')) {
    final marker = _fenceMarker(line);
    if (marker == null) continue;
    if (open == null) {
      open = marker;
      continue;
    }
    final rest = line.substring(marker.indent + marker.run);
    if (marker.char == open.char &&
        marker.run >= open.run &&
        rest.trim().isEmpty) {
      open = null;
    }
  }
  return open;
}

/// 显示副本里补齐未闭合的围栏代码块（只改显示数据，不落库）。
///
/// 流式中间态「围栏已开未闭合」时，交给 MarkdownBody 前补上 closing fence，
/// 全程都能走 FencedCodeBuilder（复制按钮、横向滚动那套），不再退回
/// 默认 pre（B34 的临时取舍到此废止）。历史消息同样受益：被取消/出错的
/// 回合可能留下未闭合围栏，补齐后不再触发 builder.dart:267 断言。
String closeUnclosedFence(String text) {
  final open = _unclosedFence(text);
  if (open == null) return text;
  final fence = open.char * open.run;
  final indent = ' ' * open.indent;
  final sep = text.endsWith('\n') ? '' : '\n';
  return '$text$sep$indent$fence';
}

/// 流式正文的显示层容错（只改显示数据，不落库）：
///
/// 1. [closeUnclosedFence]：补齐未闭合围栏；
/// 2. 补齐未闭合的**行内代码**反引号（围栏区域之外统计，长度匹配开栏）；
/// 3. 补齐未闭合的 `**`（围栏区域与行内代码之外统计）。
///
/// 后两条是近似（`***`、数学式 `2**3` 等极端场景按未闭合处理），只影响
/// 流式中间态的瞬时观感——最终文本一旦闭合就恢复精确渲染，且不落库。
String sanitizeStreamingMarkdown(String text) {
  final closed = closeUnclosedFence(text);
  ({String char, int run, int indent})? open;
  var backtickOpenRun = 0; // 行内代码开栏的反引号长度（0 = 未开）
  var boldOpen = false;

  for (final line in closed.split('\n')) {
    final marker = _fenceMarker(line);
    if (marker != null) {
      if (open == null) {
        open = marker;
        continue; // 开栏行：语言标识不参与行内统计
      }
      final rest = line.substring(marker.indent + marker.run);
      if (marker.char == open.char &&
          marker.run >= open.run &&
          rest.trim().isEmpty) {
        open = null;
      }
      continue; // 闭栏行，或围栏内形似围栏的代码行：都跳过
    }
    if (open != null) continue; // 围栏内容行：代码里的标记不算数

    // ---- 行内扫描：反引号代码段与 ** ----
    var i = 0;
    while (i < line.length) {
      final c = line[i];
      if (c == '`') {
        var run = 0;
        while (i + run < line.length && line[i + run] == '`') {
          run += 1;
        }
        if (backtickOpenRun == 0) {
          backtickOpenRun = run;
        } else if (run >= backtickOpenRun) {
          backtickOpenRun = 0; // CommonMark：闭栏长度不短于开栏
        }
        // 长度不足不算闭栏，按普通字符放过
        i += run;
        continue;
      }
      if (c == '*' && backtickOpenRun == 0) {
        var run = 0;
        while (i + run < line.length && line[i + run] == '*') {
          run += 1;
        }
        // 近似：连续 ≥2 个星号按一次 bold 翻转（'***' 不区分 bold-italic）
        if (run >= 2) boldOpen = !boldOpen;
        i += run;
        continue;
      }
      i += 1;
    }
  }

  var out = closed;
  if (backtickOpenRun > 0) out = '$out${'`' * backtickOpenRun}';
  if (boldOpen) out = '$out**';
  return out;
}
