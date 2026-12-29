import 'package:hive/hive.dart';

import '../common/constants/constants.dart';

/// The previous account remains authoritative until its stores are clear.
/// Only settings touched by the switch are journaled, never article/media data.
class AccountChangeJournal {
  const AccountChangeJournal(this._box);

  final Box<dynamic> _box;
  static const _key = '__pending_account_change_v1__';

  Map? get _previous => _box.get(_key) as Map?;
  bool get pending => _previous != null;

  dynamic committedValue(String key) {
    final previous = _previous;
    if (previous != null && previous.containsKey(key)) return previous[key];
    return _box.get(key);
  }

  Future<void> begin(Iterable<String> extraKeys) async {
    if (pending) throw StateError('上次账号切换尚未恢复');
    final keys = {
      StorageKeys.sessionToken,
      StorageKeys.foloAccountProfile,
      StorageKeys.clientId,
      StorageKeys.sessionId,
      ...extraKeys,
    };
    await _box.put(_key, {for (final key in keys) key: _box.get(key)});
    await _box.flush();
  }

  Future<void> commit() => _box.delete(_key);

  /// Safe to repeat if restoring the old settings was itself interrupted.
  Future<void> recover() async {
    final previous = _previous;
    if (previous == null) return;
    await _box.putAll({
      for (final entry in previous.entries)
        if (entry.value != null) entry.key: entry.value,
    });
    await _box.deleteAll(previous.keys.where((key) => previous[key] == null));
    await _box.flush();
    await commit();
  }
}
