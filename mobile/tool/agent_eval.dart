/// 小模型 agent 固定评估集跑分器（2026-12 强脚手架 §可观测性）。
///
/// 用法（mobile 目录下）：
///   dart run tool/agent_eval.dart \
///     [--endpoint http://localhost:8080] [--model gemma-4-26b-a4b-it] \
///     [--variant disclosure|full] [--cases tool/eval_cases.json] \
///     [--out tool/eval_results.json] [--filter <caseId>]
///
/// 逐条用例：组装与生产一致的前言（buildToolSpecPrompt + 截图约定拼接点，
/// 无截图）→ POST OpenAI 兼容 /chat/completions（非流式）→ 与生产同一条
/// 解析链（ThinkTagParser → ToolBlockParser）→ 期望调用多重集匹配。
/// 结果写 JSON（含原始输出），供失败聚类：工具误用 / 格式错误 / 伪调用泄漏。
library;

import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:msgrepo_mobile/services/assistant/screenshot_convention.dart';
import 'package:msgrepo_mobile/services/assistant/think_parser.dart';
import 'package:msgrepo_mobile/services/assistant/tool_parser.dart';
import 'package:msgrepo_mobile/services/assistant/tool_spec.dart';

void main(List<String> args) async {
  final opts = _Opts.parse(args);
  final cases = _loadCases(opts.casesPath)
      .where((c) => opts.filter == null || c.id == opts.filter)
      .toList();
  if (cases.isEmpty) {
    stderr.writeln('没有匹配的用例（cases=${opts.casesPath}, filter=${opts.filter}）');
    exit(2);
  }

  final preamble = systemPreambleWithConvention(
    buildToolSpecPrompt(DateTime.now(),
        progressive: opts.variant == 'disclosure'),
    hasScreenshots: false,
  );
  stderr.writeln(
      '前言 ${preamble.length} 字符；variant=${opts.variant}；${cases.length} 条用例');

  final client = http.Client();
  final results = <_CaseResult>[];
  try {
    for (final c in cases) {
      results.add(await _runCase(client, opts, preamble, c));
      final r = results.last;
      stdout.writeln(
          '${r.pass ? 'PASS' : 'FAIL'} ${c.id}  blocks=${r.blocks.length} '
          'parseErr=${r.parseErrors} pseudoLeak=${r.pseudoLeak} '
          '${r.latencyMs}ms');
      if (!r.pass) {
        stdout.writeln('  expect: ${jsonEncode(c.expect)}');
        stdout.writeln('  actual: ${jsonEncode([
              for (final b in r.blocks) {'tool': b.tool, 'args': b.args},
            ])}');
      }
    }
  } finally {
    client.close();
  }

  final passed = results.where((r) => r.pass).length;
  stdout.writeln('\n== 汇总 ==');
  stdout.writeln('准确率: $passed/${results.length} '
      '(${(passed / results.length * 100).toStringAsFixed(1)}%)');
  stdout.writeln('解析失败块: ${results.fold<int>(0, (s, r) => s + r.parseErrors)}'
      '  伪调用泄漏: ${results.where((r) => r.pseudoLeak).length}');

  final report = {
    'variant': opts.variant,
    'model': opts.model,
    'endpoint': opts.endpoint,
    'startedAt': DateTime.now().toIso8601String(),
    'totals': {
      'cases': results.length,
      'passed': passed,
      'parseErrors':
          results.fold<int>(0, (s, r) => s + r.parseErrors),
      'pseudoLeak': results.where((r) => r.pseudoLeak).length,
    },
    'cases': [
      for (var i = 0; i < results.length; i++)
        {
          'id': cases[i].id,
          'pass': results[i].pass,
          'expect': cases[i].expect,
          'actualBlocks': [
            for (final b in results[i].blocks) {'tool': b.tool, 'args': b.args},
          ],
          'parseErrors': results[i].parseErrors,
          'pseudoLeak': results[i].pseudoLeak,
          'latencyMs': results[i].latencyMs,
          'visibleText': results[i].visibleText,
          'rawOutput': results[i].rawOutput,
        },
    ],
  };
  await File(opts.outPath).writeAsString(
      const JsonEncoder.withIndent('  ').convert(report));
  stdout.writeln('明细已写入 ${opts.outPath}');
  // 约定：任何用例失败以非零退出（CI / 回归门禁可接）
  exit(passed == results.length ? 0 : 1);
}

class _Opts {
  final String endpoint;
  final String model;
  final String variant; // disclosure | full
  final String casesPath;
  final String outPath;
  final String? filter;
  final int timeoutSecs;

  const _Opts({
    required this.endpoint,
    required this.model,
    required this.variant,
    required this.casesPath,
    required this.outPath,
    required this.timeoutSecs,
    this.filter,
  });

  static _Opts parse(List<String> args) {
    String opt(String name, String fallback) {
      final i = args.indexOf('--$name');
      return i >= 0 && i + 1 < args.length ? args[i + 1] : fallback;
    }

    final variant = opt('variant', 'disclosure');
    if (variant != 'disclosure' && variant != 'full') {
      stderr.writeln('--variant 只能是 disclosure | full');
      exit(2);
    }
    return _Opts(
      endpoint: opt('endpoint', 'http://localhost:8080'),
      model: opt('model', 'gemma-4-26b-a4b-it'),
      variant: variant,
      casesPath: opt('cases', 'tool/eval_cases.json'),
      outPath: opt('out', 'tool/eval_results_$variant.json'),
      timeoutSecs: int.tryParse(opt('timeout', '600')) ?? 600,
      filter: args.contains('--filter')
          ? args[args.indexOf('--filter') + 1]
          : null,
    );
  }
}

class _Case {
  final String id;
  final String input;
  final List<Map<String, String>> history;
  final List<Map<String, dynamic>> expect;
  final List<List<Map<String, dynamic>>> accept;

  const _Case({
    required this.id,
    required this.input,
    required this.history,
    required this.expect,
    required this.accept,
  });
}

class _CaseResult {
  final bool pass;
  final List<ParsedToolBlock> blocks;
  final int parseErrors;
  final bool pseudoLeak;
  final int latencyMs;
  final String visibleText;
  final String rawOutput;

  const _CaseResult({
    required this.pass,
    required this.blocks,
    required this.parseErrors,
    required this.pseudoLeak,
    required this.latencyMs,
    required this.visibleText,
    required this.rawOutput,
  });
}

List<_Case> _loadCases(String path) {
  final data = jsonDecode(File(path).readAsStringSync()) as List;
  return [
    for (final e in data)
      _Case(
        id: e['id'] as String,
        input: e['input'] as String,
        history: [
          for (final h in (e['history'] as List?) ?? const [])
            {'role': h['role'] as String, 'content': h['content'] as String},
        ],
        expect: [
          for (final x in (e['expect'] as List?) ?? const [])
            (x as Map).cast<String, dynamic>(),
        ],
        accept: [
          for (final alt in (e['accept'] as List?) ?? const [])
            [
              for (final x in alt as List)
                (x as Map).cast<String, dynamic>(),
            ],
        ],
      ),
  ];
}

/// 期望调用多重集匹配：每个期望块找一个「工具同名且 args 超集」的未消耗块。
/// args 期望项 '<any>' = 键存在且非 null；其余按 JSON 深比较。
bool _matches(List<Map<String, dynamic>> expect, List<ParsedToolBlock> blocks) {
  final remaining = List<ParsedToolBlock>.of(blocks);
  for (final e in expect) {
    final tool = e['tool'];
    final args = (e['args'] as Map?)?.cast<String, dynamic>() ?? const {};
    final idx = remaining.indexWhere((b) {
      if (b.tool != tool || b.args == null) return false;
      return args.entries.every((en) {
        final actual = b.args![en.key];
        if (en.value == '<any>') return actual != null;
        return jsonEncode(actual) == jsonEncode(en.value);
      });
    });
    if (idx < 0) return false;
    remaining.removeAt(idx);
  }
  return true;
}

Future<_CaseResult> _runCase(
    http.Client client, _Opts opts, String preamble, _Case c) async {
  final url = opts.endpoint.endsWith('/v1')
      ? '${opts.endpoint}/chat/completions'
      : '${opts.endpoint}/v1/chat/completions';
  final messages = [
    {'role': 'user', 'content': preamble},
    ...c.history,
    {'role': 'user', 'content': c.input},
  ];
  final sw = Stopwatch()..start();
  http.Response resp;
  try {
    resp = await client
        .post(
          Uri.parse(url),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({
            'model': opts.model,
            'temperature': 0,
            'stream': false,
            'messages': messages,
          }),
        )
        .timeout(Duration(seconds: opts.timeoutSecs));
  } catch (e) {
    // 单例超时/断连不致命：记为失败用例继续跑（失败聚类需要原始信息）
    sw.stop();
    return _CaseResult(
      pass: false,
      blocks: const [],
      parseErrors: 0,
      pseudoLeak: false,
      latencyMs: sw.elapsedMilliseconds,
      visibleText: '',
      rawOutput: '请求异常: $e',
    );
  }
  sw.stop();
  if (resp.statusCode != 200) {
    return _CaseResult(
      pass: false,
      blocks: const [],
      parseErrors: 0,
      pseudoLeak: false,
      latencyMs: sw.elapsedMilliseconds,
      visibleText: '',
      rawOutput: 'HTTP ${resp.statusCode}: ${resp.body}',
    );
  }
  final body = jsonDecode(utf8.decode(resp.bodyBytes)) as Map;
  final choices = body['choices'] as List? ?? const [];
  final message =
      choices.isEmpty ? const {} : (choices.first as Map)['message'] as Map? ?? const {};
  final raw = (message['content'] as String? ?? '') +
      ((message['reasoning_content'] as String?) ?? '');

  // 与生产同一条解析链：先剥 <think>，再抽工具块。
  final think = ThinkTagParser();
  final parser = ToolBlockParser();
  final blocks = <ParsedToolBlock>[];
  final visible = StringBuffer();
  final thinkRes = think.feed(raw);
  final toolRes = parser.feed(thinkRes.text);
  visible.write(toolRes.text);
  blocks.addAll(toolRes.blocks);
  final thinkTail = think.finish();
  final toolTail = parser.feed(thinkTail.text);
  visible.write(toolTail.text);
  blocks.addAll(toolTail.blocks);
  final tail = parser.finish();
  visible.write(tail.text);
  blocks.addAll(tail.blocks);

  final visibleText = visible.toString();
  final parseErrors = blocks.where((b) => b.parseError != null).length;
  // 伪调用泄漏：上屏文本里仍残留 call:tool.name{...}（parser 未抽出的）
  final pseudoLeak =
      RegExp(r'call:[a-z]+\.[a-z_]+\{').hasMatch(visibleText);
  final pass = _matches(c.expect, blocks) ||
      c.accept.any((alt) => _matches(alt, blocks));
  return _CaseResult(
    pass: pass,
    blocks: blocks,
    parseErrors: parseErrors,
    pseudoLeak: pseudoLeak,
    latencyMs: sw.elapsedMilliseconds,
    visibleText: visibleText,
    rawOutput: raw,
  );
}
