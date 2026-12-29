import 'package:get/get.dart';

import 'llm_operation.dart';

/// 各服务独立持有内存记录。列表项只订阅自己的版本，任务中心订阅总版本。
/// 旧格式加载和持久化顺序由服务负责，排队与运行中的状态都不落盘。
final class LlmArticleRecords<R extends Object, S extends Enum> {
  LlmArticleRecords(this._status);

  final S Function(R) _status;
  final recordsVersion = 0.obs;
  final _versions = <String, RxInt>{};
  final _records = <String, R>{};
  final _beforePending = <String, R?>{};
  final _inFlight = <String, ({LlmOperation task, Future<R> future})>{};

  RxInt versionFor(String id) => _versions.putIfAbsent(id, () => 0.obs);
  R? operator [](String id) => _records[id];

  void hydrate(String id, R value) => _records[id] = value;

  int countByStatus(S status) {
    recordsVersion.value;
    return _records.values.where((value) => _status(value) == status).length;
  }

  Map<String, R> recordsByStatus(S status) {
    recordsVersion.value;
    return Map.unmodifiable(
      Map.fromEntries(
        _records.entries.where((entry) => _status(entry.value) == status),
      ),
    );
  }

  void markPending(String id, R value) {
    _beforePending.putIfAbsent(id, () => _records[id]);
    _records[id] = value;
    notifyChanged(id);
  }

  void set(String id, R value) {
    _beforePending.remove(id);
    _records[id] = value;
    notifyChanged(id);
  }

  void remove(String id) {
    _beforePending.remove(id);
    _records.remove(id);
  }

  void notifyChanged(String id) {
    versionFor(id).value++;
    recordsVersion.value++;
  }

  /// 取消自动队列时，手动发起、仍然有效的请求保留自己的 pending。
  void releasePending(String id) {
    if (_inFlight[id]?.task.isCurrent == true) return;
    // 旧请求的清理回调不能撤销同 ID 新一轮的排队状态。
    _inFlight.remove(id);
    if (!_beforePending.containsKey(id)) return;
    final previous = _beforePending.remove(id);
    if (previous == null) {
      _records.remove(id);
    } else {
      _records[id] = previous;
    }
    notifyChanged(id);
  }

  Future<R> runOnce(String id, LlmOperation task, Future<R> Function() start) {
    final existing = _inFlight[id];
    if (existing != null && existing.task.isCurrent) return existing.future;

    final future = start();
    _inFlight[id] = (task: task, future: future);
    void clear() {
      if (!identical(_inFlight[id]?.future, future)) return;
      _inFlight.remove(id);
      // 未配置密钥等异常可能在写入结果前结束任务。
      releasePending(id);
    }

    future.then<void>(
      (_) => clear(),
      onError: (Object _, StackTrace _) => clear(),
    );
    return future;
  }

  void reset() {
    final affected = {..._records.keys, ..._versions.keys};
    _records.clear();
    _beforePending.clear();
    _inFlight.clear();
    recordsVersion.value++;
    for (final id in affected) {
      versionFor(id).value++;
    }
  }
}
