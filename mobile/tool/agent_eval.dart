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

Future<void> main(List<String> args) async => exit(await runAgentEval(args));

Future<int> runAgentEval(List<String> args) async {
  late final _Opts opts;
  try {
    opts = _Opts.parse(args);
  } on FormatException catch (error) {
    stderr.writeln(error.message);
    return 2;
  }
  final cases = _loadCases(opts.casesPath)
      .where((c) => opts.filter == null || c.id == opts.filter)
      .toList();
  if (cases.isEmpty) {
    stderr.writeln('没有匹配的用例（cases=${opts.casesPath}, filter=${opts.filter}）');
    return 2;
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
      'parseErrors': results.fold<int>(0, (s, r) => s + r.parseErrors),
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
  await File(opts.outPath)
      .writeAsString(const JsonEncoder.withIndent('  ').convert(report));
  stdout.writeln('明细已写入 ${opts.outPath}');
  // 约定：任何用例失败以非零退出（CI / 回归门禁可接）
  return passed == results.length ? 0 : 1;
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
      throw const FormatException('--variant 只能是 disclosure | full');
    }
    return _Opts(
      endpoint: opt('endpoint', 'http://localhost:8080'),
      model: opt('model', 'gemma-4-26b-a4b-it'),
      variant: variant,
      casesPath: opt('cases', 'tool/eval_cases.json'),
      outPath: opt('out', 'tool/eval_results_$variant.json'),
      timeoutSecs: int.tryParse(opt('timeout', '600')) ?? 600,
      filter:
          args.contains('--filter') ? args[args.indexOf('--filter') + 1] : null,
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
              for (final x in alt as List) (x as Map).cast<String, dynamic>(),
            ],
        ],
      ),
  ];
}

/// 对期望与实际工具调用做一一匹配，允许重排和实际参数为超集。
/// `<any>` 要求对应键存在且非 null，其余按现有 JSON 值比较。
bool matchesToolCalls(
  List<Map<String, dynamic>> expected,
  List<ParsedToolBlock> actual,
) {
  if (expected.length != actual.length) return false;

  final candidates = expected.map((call) {
    final tool = call['tool'];
    final args = (call['args'] as Map?)?.cast<String, dynamic>() ?? const {};
    bool matches(ParsedToolBlock block) {
      final values = block.args;
      if (block.tool != tool || block.parseError != null || values == null) {
        return false;
      }
      return args.entries.every((arg) {
        final value = values[arg.key];
        return arg.value == '<any>'
            ? value != null
            : jsonEncode(value) == jsonEncode(arg.value);
      });
    }

    return [
      for (var i = 0; i < actual.length; i++)
        if (matches(actual[i])) i,
    ];
  }).toList();

  // 为宽泛期望重新寻找候选，避免它占住严格期望唯一能用的实际调用。
  final ownerByActual = List<int?>.filled(actual.length, null);
  bool assign(int expectedIndex, Set<int> visited) {
    for (final actualIndex in candidates[expectedIndex]) {
      if (!visited.add(actualIndex)) continue;
      final owner = ownerByActual[actualIndex];
      if (owner == null || assign(owner, visited)) {
        ownerByActual[actualIndex] = expectedIndex;
        return true;
      }
    }
    return false;
  }

  for (var i = 0; i < candidates.length; i++) {
    if (!assign(i, <int>{})) return false;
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
  late final String raw;
  try {
    final body = jsonDecode(utf8.decode(resp.bodyBytes));
    final choices = body is Map ? body['choices'] : null;
    final first = choices is List && choices.isNotEmpty ? choices.first : null;
    final message = first is Map ? first['message'] : null;
    final content = message is Map ? message['content'] : null;
    if (content is! String || content.trim().isEmpty) {
      throw const FormatException('缺少非空 choices[0].message.content');
    }
    // 独立 reasoning_content 不参与面向用户的工具调用评分。
    raw = content;
  } on FormatException catch (e) {
    return _CaseResult(
      pass: false,
      blocks: const [],
      parseErrors: 0,
      pseudoLeak: false,
      latencyMs: sw.elapsedMilliseconds,
      visibleText: '',
      rawOutput: '响应异常: $e',
    );
  }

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
  final pseudoLeak = RegExp(r'call:[a-z]+\.[a-z_]+\{').hasMatch(visibleText);
  final hasAnswer = visibleText.trim().isNotEmpty || blocks.isNotEmpty;
  final pass = hasAnswer &&
      !pseudoLeak &&
      (matchesToolCalls(c.expect, blocks) ||
          c.accept.any((alt) => matchesToolCalls(alt, blocks)));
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
