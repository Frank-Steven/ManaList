import 'package:flutter_test/flutter_test.dart';
import 'package:msgrepo_mobile/services/assistant/tool_spec.dart';

/// 强脚手架（2026-12）：工具渐进披露 + 校验失败回注三件套。
void main() {
  group('渐进披露说明书', () {
    test('默认（渐进）：高频工具全量，低频工具只进目录', () {
      final prompt = buildToolSpecPrompt(DateTime(2026, 12, 3, 10));
      // 高频：task.create 的参数说明全文在
      expect(prompt, contains('### task.create（写，需审批）'));
      expect(prompt, contains('remindKind: notification|sticky|alarm'));
      // 渐进披露入口常驻全量
      expect(prompt, contains('### tool.describe（只读）'));
      // 低频：note.create 不出全文章节/示例，只进目录行（含参数要点）
      expect(prompt, isNot(contains('### note.create')));
      expect(prompt, isNot(contains('示例：{"tool":"note.create"')));
      expect(prompt, contains('更多工具（按需加载）'));
      expect(prompt, contains('- note.create（写，需审批）'));
      expect(prompt, contains('- inbox.triage（只读）'));
      // 目录行内联参数要点（评估集实测：只给描述时模型会猜错参数名）
      expect(prompt, contains('chapterId(可选'));
      expect(prompt, contains('priority: red|yellow|green|junk|none'));
    });

    test('非渐进（回退/评估 A/B）：全部工具全量', () {
      final prompt =
          buildToolSpecPrompt(DateTime(2026, 12, 3, 10), progressive: false);
      expect(prompt, contains('### note.create（写，需审批）'));
      expect(prompt, contains('### inbox.triage（只读）'));
      expect(prompt, isNot(contains('更多工具（按需加载）')));
    });

    test('渐进版比全量版更小（防膨胀回归）', () {
      final progressive = buildToolSpecPrompt(DateTime(2026, 12, 3, 10));
      final full =
          buildToolSpecPrompt(DateTime(2026, 12, 3, 10), progressive: false);
      // 实测基线（2026-12）：3116 / 3611 = 0.86。工具只有 15 个，
      // 目录化收益是结构性的（去标题与示例行），阈值留 0.90 防膨胀。
      expect(progressive.length < full.length * 0.90, isTrue,
          reason: '渐进版不应接近全量版体积'
              '（progressive=${progressive.length}, full=${full.length}）');
    });
  });

  group('describeToolText', () {
    test('已知工具：完整说明书（描述 + 参数 + 围栏示例）', () {
      final text = describeToolText('note.create');
      expect(text, contains('### note.create（写，需审批）'));
      expect(text, contains('参数：title(必填)'));
      expect(text, contains('```tool'));
      expect(text, contains('"tool":"note.create"'));
    });

    test('未知工具：返回可用工具清单（让模型自修正）', () {
      final text = describeToolText('task.explode');
      expect(text, contains('没有名为「task.explode」的工具'));
      expect(text, contains('task.create'));
      expect(text, contains('tool.describe'));
    });
  });

  group('validationFailureNote 三件套', () {
    test('错误原因 + 上次输出 + 修复模板', () {
      final note = validationFailureNote(
          'task.create', '{"tool":"task.create","args":{"title":123}}',
          '缺少必填参数: title');
      expect(note, startsWith('一个动作未能理解，已跳过：缺少必填参数: title'));
      expect(note, contains('你的输出：{"tool":"task.create"'));
      expect(note, contains('修复模板'));
      expect(note, contains('```tool\n${'{"tool":"task.create","args":{"title":"买菜","startAt":"2026-10-29T18:00"}}'}\n```'));
    });

    test('raw 截断到 400 字', () {
      final note =
          validationFailureNote('task.list', 'x' * 1000, 'limit 须为 1..200');
      expect(note, contains('…（已截断）'));
      expect(note.length < 1200, isTrue);
    });

    test('未知工具：不附模板，改列可用工具清单', () {
      final note = validationFailureNote('task.explode', '{}', '未知工具: task.explode');
      expect(note, contains('可用工具：'));
      expect(note, contains('task.create'));
      expect(note, isNot(contains('修复模板')));
    });

    test('解析失败（tool=null）：同样列可用工具清单', () {
      final note = validationFailureNote(null, '{bad json', '工具块解析失败');
      expect(note, startsWith('一个动作未能理解，已跳过：工具块解析失败'));
      expect(note, contains('可用工具：'));
    });
  });
}
