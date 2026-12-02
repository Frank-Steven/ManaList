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
}
