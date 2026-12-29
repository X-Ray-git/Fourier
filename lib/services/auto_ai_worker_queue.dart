import 'dart:async';

import 'package:get/get.dart';

import '../models/article.dart';
import 'account_session_guard.dart';
import 'llm_operation.dart';

/// 各任务独立持有队列、定时器和并发配置。已在运行的任务不因并发下调而中断。
final class AutoAiWorkerQueue {
  AutoAiWorkerQueue({
    required this.concurrency,
    required this.run,
    this.isStale,
    this.onQueued,
    this.onDropped,
    this.onIdle,
  });

  final int Function() concurrency;
  final Future<void> Function(ArticleModel, LlmOperation) run;
  final bool Function(ArticleModel)? isStale;
  final void Function(String)? onQueued;
  final void Function(String)? onDropped;
  final void Function()? onIdle;

  final _queue = <String, ArticleModel>{};
  final _running = <String>{};
  final queuedCount = 0.obs;
  final processingCount = 0.obs;
  Timer? _timer;
  int _generation = 0;

  int get queueSize => _queue.length;
  int get runningCount => _running.length;

  void enqueue(ArticleModel article) {
    final id = article.entryId;
    if (id.isEmpty ||
        AccountSessionGuard.isTransitioning ||
        _running.contains(id)) {
      return;
    }
    if (!_queue.containsKey(id)) {
      _queue[id] = article;
      queuedCount.value = queueSize;
      onQueued?.call(id);
    }
    _timer ??= Timer.periodic(
      const Duration(milliseconds: 500),
      (_) => _pump(),
    );
    _pump();
  }

  void _pump() {
    while (_queue.isNotEmpty && runningCount < concurrency()) {
      final id = _queue.keys.first;
      final article = _queue.remove(id)!;
      if (isStale?.call(article) == true) {
        onDropped?.call(id);
        continue;
      }
      final generation = _generation;
      final task = LlmOperation(isActive: () => generation == _generation);
      _running.add(id);
      processingCount.value = runningCount;
      unawaited(
        run(article, task).whenComplete(() {
          if (generation != _generation) return;
          _running.remove(id);
          processingCount.value = runningCount;
          _pump();
        }),
      );
    }
    queuedCount.value = queueSize;
    if (_queue.isEmpty && _running.isEmpty) {
      _timer?.cancel();
      _timer = null;
      onIdle?.call();
    }
  }

  void cancel() {
    _generation++;
    _timer?.cancel();
    _timer = null;
    if (onDropped != null) {
      for (final id in [..._queue.keys, ..._running]) {
        onDropped!(id);
      }
    }
    _queue.clear();
    _running.clear();
    queuedCount.value = 0;
    processingCount.value = 0;
  }
}
