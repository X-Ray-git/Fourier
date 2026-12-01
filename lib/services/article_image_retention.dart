import 'package:flutter_cache_manager/flutter_cache_manager.dart';

/// Keep article originals out of ordinary thumbnail/avatar eviction. Apply
/// the byte allowance in most-recently-used order, including across restarts.
class ArticleImageRetention extends CacheObjectProvider {
  ArticleImageRetention(this.isRetained)
    : super(databaseName: DefaultCacheManager.key);
  final bool Function(String key) isRetained;
  static const protectedBytes = 512 * 1024 * 1024;

  /// Rows are ordered newest first. Upstream gives all recent objects a day
  /// before count-based eviction and deletes at most 100 candidates per pass.
  static List<int> evictionCandidates(
    List<Map<String, Object?>> rows, {
    required bool Function(String) retain,
    required int capacity,
    required int touchedBefore,
    required int budget,
  }) {
    var ordinary = 0;
    var remaining = budget;
    final remove = <int>[];
    for (final row in rows) {
      final bytes = row['length'] as int?;
      if (bytes != null &&
          bytes >= 0 &&
          bytes <= remaining &&
          retain(row['key'] as String? ?? '')) {
        remaining -= bytes;
        continue;
      }
      if ((row['touched'] as int) >= touchedBefore) continue;
      if (++ordinary > capacity) remove.add(row['_id'] as int);
      if (remove.length == 100) break;
    }
    return remove;
  }

  // CacheStore can ask every ten seconds. A recently reconciled inventory
  // only needs another pass soon if the previous 100-row batch was full.
  final _nextCheck = <Duration, DateTime>{};

  Future<List<CacheObject>> _eligible(int capacity, Duration age) async {
    final now = DateTime.now();
    final next = _nextCheck[age];
    if (next != null && next.isAfter(now)) return [];
    final cutoff = DateTime.now().subtract(age).millisecondsSinceEpoch;
    final database = db!;
    final exists = await database.query(
      'cacheObject',
      columns: ['_id'],
      where: 'touched < ?',
      whereArgs: [cutoff],
      limit: 1,
    );
    if (exists.isEmpty) {
      _nextCheck[age] = now.add(const Duration(minutes: 10));
      return [];
    }
    final rows = await database.query(
      'cacheObject',
      columns: ['_id', 'key', 'length', 'touched'],
      orderBy: 'touched DESC, _id DESC',
    );
    final ids = evictionCandidates(
      rows,
      retain: isRetained,
      capacity: capacity,
      touchedBefore: cutoff,
      budget: protectedBytes,
    );
    if (ids.length < 100) {
      _nextCheck[age] = now.add(const Duration(minutes: 10));
    }
    if (ids.isEmpty) return [];
    return CacheObject.fromMapList(
      await database.query(
        'cacheObject',
        where: '_id IN (${List.filled(ids.length, '?').join(',')})',
        whereArgs: ids,
      ),
    );
  }

  @override
  Future<List<CacheObject>> getObjectsOverCapacity(int capacity) =>
      _eligible(capacity, const Duration(days: 1));
  @override
  Future<List<CacheObject>> getOldObjects(Duration maxAge) =>
      _eligible(0, maxAge);
}
