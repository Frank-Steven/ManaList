import 'package:flutter_test/flutter_test.dart';
import 'package:msgrepo_mobile/ui/assistant/widgets/code_block.dart';

/// 2026-12（用户定稿）：Markdown 显示层容错纯函数。
/// closeUnclosedFence 补齐未闭合围栏；sanitizeStreamingMarkdown 在此基础上
/// 再平衡行内反引号与 **（只改显示副本，不落库）。
void main() {
  group('closeUnclosedFence', () {
    test('无围栏 / 已闭合：原样返回', () {
      expect(closeUnclosedFence('plain text'), 'plain text');
      const closed = '前\n\n```dart\nfinal a = 1;\n```\n\n后';
      expect(closeUnclosedFence(closed), closed);
    });

    test('未闭合围栏：按开栏字符/长度/缩进补 closing fence', () {
      expect(closeUnclosedFence('```dart\nfinal a = 1;\n'), '```dart\nfinal a = 1;\n```');
      // 无尾随换行：先补换行再补围栏
      expect(closeUnclosedFence('text\n```'), 'text\n```\n```');
      // 开栏长度 4 → 闭栏同长；波浪号围栏同规则
      expect(closeUnclosedFence('````\nx\n'), '````\nx\n````');
      expect(closeUnclosedFence('~~~\nx\n'), '~~~\nx\n~~~');
      // 缩进开栏 → 闭栏保持同缩进（列表内代码块观感不破坏）
      expect(closeUnclosedFence('  ```\nx\n'), '  ```\nx\n  ```');
    });

    test('干扰项不误判：行内反引号 / 4 空格缩进代码 / 闭栏后带文字', () {
      // 行内 ``` 不算围栏（行首非 3+ 连续同字符才有效）
      expect(closeUnclosedFence('a ``` b'), 'a ``` b');
      // 4 空格缩进是缩进代码块，不算围栏
      expect(closeUnclosedFence('    ```\nx'), '    ```\nx');
      // 闭栏后带语言标识不算闭栏（CommonMark）→ 仍视为未闭合
      expect(closeUnclosedFence('```\nx\n```js\n'), '```\nx\n```js\n```');
    });
  });

  group('sanitizeStreamingMarkdown', () {
    test('已平衡的文本原样返回', () {
      const s = '一段 **加粗** 和 `代码` 的正文';
      expect(sanitizeStreamingMarkdown(s), s);
    });

    test('未闭合 ** 补齐（瞬时观感）', () {
      expect(sanitizeStreamingMarkdown('重点是 **加粗内容'), '重点是 **加粗内容**');
    });

    test('未闭合行内代码按开栏长度补齐', () {
      expect(sanitizeStreamingMarkdown('使用 `generate 方法'), '使用 `generate 方法`');
      expect(sanitizeStreamingMarkdown('``双反引号'), '``双反引号``');
    });

    test('围栏内的标记不参与行内统计', () {
      // 围栏里恰好有 ** 和反引号：只补围栏，不再补行内标记
      expect(sanitizeStreamingMarkdown('```\n**not bold** `code`\n'), '```\n**not bold** `code`\n```');
    });

    test('行内代码里的 ** 不计入 bold 统计', () {
      const s = '命令 `**` 参数';
      expect(sanitizeStreamingMarkdown(s), s);
    });

    test('围栏补齐与行内补齐可同时发生（行内标记补在围栏之后）', () {
      expect(
        sanitizeStreamingMarkdown('**重点\n```\ncode\n'),
        '**重点\n```\ncode\n```**',
      );
    });
  });
}
