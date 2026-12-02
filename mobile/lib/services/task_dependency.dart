import '../models/task.dart';

/// 任务依赖（v18，取代父子任务）纯函数：进度统计 / 环检测 / 关系图分层。
/// 边 (taskId, dependsOnId) 语义：taskId 依赖 dependsOnId —— 后者先完成，
/// 前者才就绪。库层 CRUD 见 AppDatabase（task_dependencies 表）。

/// 依赖进度：taskId -> (已完成依赖数, 依赖总数)。只统计两端都在 [tasks] 里的边。
Map<String, (int, int)> computeDependencyProgress(
    Iterable<Task> tasks, Iterable<(String, String)> edges) {
  final doneById = {for (final t in tasks) t.id: t.status == TaskStatus.done};
  final result = <String, (int, int)>{};
  for (final (taskId, dependsOnId) in edges) {
    final done = doneById[dependsOnId];
    if (done == null || !doneById.containsKey(taskId)) continue;
    final cur = result[taskId] ?? (0, 0);
    result[taskId] = (cur.$1 + (done ? 1 : 0), cur.$2 + 1);
  }
  return result;
}

/// 新增边 taskId → dependsOnId 是否会成环：成环 ⟺ dependsOnId 沿依赖方向
/// 已可达 taskId。自环视为成环。
bool wouldCreateDependencyCycle(
    Iterable<(String, String)> edges, String taskId, String dependsOnId) {
  if (taskId == dependsOnId) return true;
  final outgoing = <String, List<String>>{};
  for (final (t, d) in edges) {
    outgoing.putIfAbsent(t, () => []).add(d);
  }
  final visited = <String>{dependsOnId};
  final stack = [dependsOnId];
  while (stack.isNotEmpty) {
    final cur = stack.removeLast();
    for (final next in outgoing[cur] ?? const <String>[]) {
      if (next == taskId) return true;
      if (visited.add(next)) stack.add(next);
    }
  }
  return false;
}

/// 关系图分层：taskId -> 列号（0 = 不依赖任何任务的最左列；
/// 否则 = max(依赖项列) + 1，即最长路径分层）。两端不全的边忽略；
/// 防御：残留环数据按已访问集合截断，不会死循环。
Map<String, int> dependencyLayers(
    Iterable<String> taskIds, Iterable<(String, String)> edges) {
  final ids = taskIds.toSet();
  final depsOf = <String, List<String>>{};
  for (final (t, d) in edges) {
    if (ids.contains(t) && ids.contains(d)) {
      depsOf.putIfAbsent(t, () => []).add(d);
    }
  }
  final layers = <String, int>{};
  int rankOf(String id, Set<String> visiting) {
    final cached = layers[id];
    if (cached != null) return cached;
    if (!visiting.add(id)) return 0; // 环：截断按 0 计
    var rank = 0;
    for (final dep in depsOf[id] ?? const <String>[]) {
      final r = rankOf(dep, visiting) + 1;
      if (r > rank) rank = r;
    }
    visiting.remove(id);
    layers[id] = rank;
    return rank;
  }

  for (final id in ids) {
    rankOf(id, <String>{});
  }
  return layers;
}
