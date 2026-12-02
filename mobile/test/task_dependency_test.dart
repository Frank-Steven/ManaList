import 'package:flutter_test/flutter_test.dart';
import 'package:msgrepo_mobile/models/task.dart';
import 'package:msgrepo_mobile/services/task_dependency.dart';

Task _t(String id, {String status = TaskStatus.active}) =>
    Task(id: id, title: id, kind: TaskKind.point,
        status: status, createdAt: 0, updatedAt: 0);

void main() {
  group('computeDependencyProgress（v18 依赖进度，取代子任务进度）', () {
    test('统计各任务的依赖 done/总数', () {
      final progress = computeDependencyProgress([
        _t('p1'),
        _t('c1', status: TaskStatus.done),
        _t('c2'),
        _t('c3', status: TaskStatus.done),
        _t('p2'),
        _t('c4'),
      ], [
        ('p1', 'c1'),
        ('p1', 'c2'),
        ('p1', 'c3'),
        ('p2', 'c4'),
      ]);
      expect(progress['p1'], (2, 3));
      expect(progress['p2'], (0, 1));
    });

    test('无依赖的任务不出现在结果里', () {
      expect(computeDependencyProgress([_t('a'), _t('b')], const []), isEmpty);
    });

    test('同一依赖项可服务多个任务（多对多）', () {
      final progress = computeDependencyProgress(
        [_t('a'), _t('b'), _t('base', status: TaskStatus.done)],
        [('a', 'base'), ('b', 'base')],
      );
      expect(progress['a'], (1, 1));
      expect(progress['b'], (1, 1));
    });

    test('archived 依赖项计入总数但不计入完成数', () {
      final progress = computeDependencyProgress(
        [_t('p'), _t('c', status: TaskStatus.archived)],
        [('p', 'c')],
      );
      expect(progress['p'], (0, 1));
    });

    test('两端不全的边忽略（依赖项已删/未加载）', () {
      final progress = computeDependencyProgress([_t('a')], [('a', 'ghost')]);
      expect(progress, isEmpty);
    });
  });

  group('wouldCreateDependencyCycle', () {
    const edges = [('a', 'b'), ('b', 'c')]; // a 依赖 b，b 依赖 c

    test('自环成环', () {
      expect(wouldCreateDependencyCycle(edges, 'a', 'a'), isTrue);
    });

    test('反向边成环（c 依赖 a：a→b→c 已可达）', () {
      expect(wouldCreateDependencyCycle(edges, 'c', 'a'), isTrue);
    });

    test('间接环（c 依赖 b 的依赖者 a 之外的传递环）', () {
      expect(wouldCreateDependencyCycle(edges, 'c', 'b'), isTrue);
    });

    test('同向平行边不成环', () {
      expect(wouldCreateDependencyCycle(edges, 'a', 'c'), isFalse);
      expect(wouldCreateDependencyCycle(edges, 'd', 'a'), isFalse);
    });
  });

  group('dependencyLayers（关系图最长路径分层）', () {
    test('链式依赖分层', () {
      final layers = dependencyLayers(
          ['a', 'b', 'c', 'd'], [('a', 'b'), ('b', 'c'), ('a', 'd')]);
      expect(layers['c'], 0);
      expect(layers['d'], 0);
      expect(layers['b'], 1);
      expect(layers['a'], 2);
    });

    test('菱形依赖取最长路径', () {
      // top 依赖 left/right；left 依赖 base；right 也依赖 base
      final layers = dependencyLayers(['top', 'left', 'right', 'base'],
          [('top', 'left'), ('top', 'right'), ('left', 'base'), ('right', 'base')]);
      expect(layers['base'], 0);
      expect(layers['left'], 1);
      expect(layers['right'], 1);
      expect(layers['top'], 2);
    });

    test('环数据防御：不死循环，环上节点归 0/就近层', () {
      final layers = dependencyLayers(['x', 'y'], [('x', 'y'), ('y', 'x')]);
      expect(layers.keys, containsAll(['x', 'y']));
    });

    test('两端不全的边忽略', () {
      final layers = dependencyLayers(['a'], [('a', 'ghost')]);
      expect(layers['a'], 0);
    });
  });

  group('blockedTaskIds（2026-12 阻塞灰判定）', () {
    test('依赖未完成 = 阻塞；依赖全部完成或无依赖 = 不阻塞', () {
      final blocked = blockedTaskIds({
        'p1': (2, 3), // 3 个依赖只完成 2 个 → 阻塞
        'p2': (1, 1), // 全部完成 → 不阻塞
        'p3': (0, 1), // 一个都没完成 → 阻塞
      });
      expect(blocked, {'p1', 'p3'});
    });

    test('空进度 = 无人阻塞', () {
      expect(blockedTaskIds(const {}), isEmpty);
    });
  });

  group('sortTasksForList（2026-12 列表排序：红>黄>绿>阻塞灰，组内拓扑序）', () {
    Task p(String id, String priority) => Task(
        id: id, title: id, kind: TaskKind.point, priority: priority,
        status: TaskStatus.active, createdAt: 0, updatedAt: 0);

    test('组序：红 > 黄 > 绿 > 阻塞灰；阻塞无视优先级沉底', () {
      final sorted = sortTasksForList([
        p('green', TaskPriority.minor),
        p('blocked-red', TaskPriority.important),
        p('red', TaskPriority.important),
        p('yellow', TaskPriority.normal),
      ], const <(String, String)>[], {'blocked-red'});
      expect(sorted.map((t) => t.id).toList(),
          ['red', 'yellow', 'green', 'blocked-red']);
    });

    test('同优先级组内按依赖拓扑序：被依赖者排前', () {
      // a 依赖 b：同色时 b 必须排在 a 前面
      final sorted = sortTasksForList(
          [p('a', TaskPriority.normal), p('b', TaskPriority.normal)],
          [('a', 'b')],
          const {});
      expect(sorted.map((t) => t.id).toList(), ['b', 'a']);
    });

    test('拓扑序不破坏组序：被依赖的低优先级仍排在高优先级之后', () {
      // a（红）依赖 b（绿）：组序优先，a 仍在前；但阻塞灰组内 topo 生效
      final sorted = sortTasksForList(
          [p('a', TaskPriority.important), p('b', TaskPriority.minor)],
          [('a', 'b')],
          const {});
      expect(sorted.map((t) => t.id).toList(), ['a', 'b']);
    });

    test('同组同层保持传入相对顺序（稳定排序）', () {
      final sorted = sortTasksForList(
          [p('x', TaskPriority.normal), p('y', TaskPriority.normal)],
          const <(String, String)>[],
          const {});
      expect(sorted.map((t) => t.id).toList(), ['x', 'y']);
    });

    test('两端不全的边忽略；环数据不死循环', () {
      final sorted = sortTasksForList(
          [p('a', TaskPriority.normal), p('b', TaskPriority.normal)],
          [('a', 'b'), ('b', 'a'), ('a', 'ghost')],
          const {});
      expect(sorted.map((t) => t.id).toSet(), {'a', 'b'});
    });
  });
}
