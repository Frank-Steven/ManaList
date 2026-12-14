import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:msgrepo_mobile/services/assistant/tool_parser.dart';

import '../tool/agent_eval.dart' show matchesToolCalls, runAgentEval;

void main() {
  const list = {'tool': 'task.list'};
  const buy = {
    'tool': 'task.create',
    'args': {'title': '买菜'},
  };
  const anyTitle = {
    'tool': 'task.create',
    'args': {'title': '<any>'},
  };
  const listed = ParsedToolBlock(
    index: 0,
    tool: 'task.list',
    args: {},
    raw: '',
  );
  const bought = ParsedToolBlock(
    index: 1,
    tool: 'task.create',
    args: {'title': '买菜', 'priority': 'normal'},
    raw: '',
  );
  const washed = ParsedToolBlock(
    index: 2,
    tool: 'task.create',
    args: {'title': '洗车'},
    raw: '',
  );

  test('零个预期和零个实际调用匹配', () {
    expect(matchesToolCalls([], []), isTrue);
    expect(matchesToolCalls([list], []), isFalse);
  });

  test('零调用用例拒绝实际工具调用', () {
    expect(matchesToolCalls([], [listed]), isFalse);
  });

  test('已找到所有预期调用时仍拒绝额外调用', () {
    expect(matchesToolCalls([buy], [bought, listed]), isFalse);
  });

  test('允许调用重排和实际参数包含额外键', () {
    expect(matchesToolCalls([list, buy], [bought, listed]), isTrue);
  });

  test('重复调用必须按出现次数分别匹配', () {
    expect(
      matchesToolCalls([
        buy,
        buy
      ], [
        bought,
        const ParsedToolBlock(
          index: 3,
          tool: 'task.create',
          args: {'title': '买菜'},
          raw: '',
        ),
      ]),
      isTrue,
    );
    expect(matchesToolCalls([buy, buy], [bought]), isFalse);
    expect(matchesToolCalls([buy, buy], [bought, washed]), isFalse);
    expect(matchesToolCalls([anyTitle], [bought, washed]), isFalse);
  });

  test('同一工具的宽泛期望可以让出严格期望的唯一候选', () {
    expect(matchesToolCalls([anyTitle, buy], [bought, washed]), isTrue);
    expect(matchesToolCalls([anyTitle, buy], [washed, bought]), isTrue);
    expect(matchesToolCalls([buy, anyTitle], [bought, washed]), isTrue);
  });

  test('同数且每条期望都能找到候选时仍要求全局一一匹配', () {
    expect(
      matchesToolCalls([
        anyTitle,
        buy,
        buy
      ], [
        bought,
        washed,
        const ParsedToolBlock(
          index: 3,
          tool: 'task.create',
          args: {'title': '打印'},
          raw: '',
        ),
      ]),
      isFalse,
    );
  });

  test('<any> 要求非空值，普通参数维持 JSON 值比较', () {
    const nullTitle = ParsedToolBlock(
      index: 0,
      tool: 'task.create',
      args: {'title': null},
      raw: '',
    );
    const missingTitle = ParsedToolBlock(
      index: 0,
      tool: 'task.create',
      args: {},
      raw: '',
    );
    expect(matchesToolCalls([anyTitle], [nullTitle]), isFalse);
    expect(matchesToolCalls([anyTitle], [missingTitle]), isFalse);
    expect(matchesToolCalls([buy], [washed]), isFalse);
  });

  test('解析失败块无法匹配，包括零调用用例', () {
    final failed = ToolBlockParser().feed('```tool\n{\n```\n').blocks.single;
    expect(failed.parseError, isNotNull);
    expect(matchesToolCalls([], [failed]), isFalse);
    expect(matchesToolCalls([list], [failed]), isFalse);
    expect(matchesToolCalls([list], [listed, failed]), isFalse);
  });

  test('评估器通过 loopback 评分并返回失败退出码', () async {
    const plainAnswer = '今天的安排已确认。';
    final toolOnly = '```tool\n${jsonEncode(buy)}\n```';

    String completion(String content, {String? reasoning}) => jsonEncode({
          'choices': [
            {
              'message': {
                'role': 'assistant',
                'content': content,
                if (reasoning != null) 'reasoning_content': reasoning,
              },
            },
          ],
        });

    final cases = {
      'plain': (body: completion(plainAnswer), pass: true),
      'unexpected-tool': (body: completion(toolOnly), pass: false),
      'empty-choices': (body: '{"choices":[]}', pass: false),
      'malformed-json': (body: '{"choices":', pass: false),
      'independent-reasoning': (
        body: completion(plainAnswer, reasoning: toolOnly),
        pass: true,
      ),
      'hidden-think-only': (
        body: completion('<think>仅有内部推理。</think>'),
        pass: false,
      ),
      'unclosed-pseudo-call': (
        body: completion('call:task.create{title:买菜'),
        pass: false,
      ),
      'expected-tool-only': (body: completion(toolOnly), pass: true),
    };

    final tempDir = await Directory.systemTemp.createTemp('agent-eval-test-');
    final fixture = File.fromUri(tempDir.uri.resolve('cases.json'));
    final report = File.fromUri(tempDir.uri.resolve('report.json'));
    addTearDown(() async {
      if (await report.exists()) await report.delete();
      if (await fixture.exists()) await fixture.delete();
      await tempDir.delete();
    });
    await fixture.writeAsString(jsonEncode([
      for (final id in cases.keys)
        {
          'id': id,
          'input': id,
          'expect': [if (id == 'expected-tool-only') buy],
        },
    ]));

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final requests = <String>[];
    server.listen((request) async {
      final response = request.response;
      if (request.method != 'POST' ||
          request.uri.path != '/v1/chat/completions') {
        response.statusCode = HttpStatus.notFound;
      } else {
        final payload =
            jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        final messages = payload['messages'] as List;
        final input = (messages.last as Map)['content'] as String;
        requests.add(input);
        final reply = cases[input];
        if (reply == null) {
          response.statusCode = HttpStatus.badRequest;
        } else {
          response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType.json
            ..add(utf8.encode(reply.body));
        }
      }
      await response.close();
    });

    final status = await runAgentEval([
      '--endpoint',
      'http://${server.address.address}:${server.port}',
      '--cases',
      fixture.path,
      '--out',
      report.path,
      '--timeout',
      '5',
    ]);

    expect(status, 1);
    expect(requests, unorderedEquals(cases.keys));
    final result = jsonDecode(await report.readAsString()) as Map;
    final rows = (result['cases'] as List).cast<Map<String, dynamic>>();
    expect(rows.map((row) => row['id']), unorderedEquals(cases.keys));
    final byId = {for (final row in rows) row['id'] as String: row};
    for (final entry in cases.entries) {
      expect(byId[entry.key]!['pass'], entry.value.pass, reason: entry.key);
    }
    expect(result['totals'], containsPair('cases', 8));
    expect(result['totals'], containsPair('passed', 3));
    expect(byId['unexpected-tool']!['actualBlocks'], [buy]);
    expect(byId['independent-reasoning']!['visibleText'], plainAnswer);
    expect(byId['independent-reasoning']!['actualBlocks'], isEmpty);
    expect(byId['hidden-think-only']!['visibleText'], isEmpty);
    expect(byId['unclosed-pseudo-call']!['pseudoLeak'], isTrue);
    expect(byId['expected-tool-only']!['actualBlocks'], [buy]);
    expect(byId['expected-tool-only']!['visibleText'], isEmpty);
  });
}
