import 'account_session_guard.dart';

/// 一次任务的所有尝试（包括后续分块和视觉复核）必须属于同一账号和队列代次。
final class LlmOperation {
  LlmOperation({this.isActive});

  final int _revision = AccountSessionGuard.revision;
  final bool Function()? isActive;

  bool get isCurrent =>
      AccountSessionGuard.isCurrent(_revision) && (isActive?.call() ?? true);

  void ensureCurrent() {
    if (!isCurrent) throw const StaleLlmOperation();
  }
}

final class StaleLlmOperation implements Exception {
  const StaleLlmOperation();
}
