import 'package:get/get.dart';

import '../utils/storage.dart';

final class FeedAutomation {
  FeedAutomation._(this.keyPrefix);

  static final readability = FeedAutomation._('feed_auto_readability_');
  static final translation = FeedAutomation._('feed_auto_translate_');
  static final values = List<FeedAutomation>.unmodifiable([
    readability,
    translation,
  ]);

  final String keyPrefix;
  final RxInt version = 0.obs;

  bool isEnabled(String feedId) {
    if (feedId.isEmpty) return false;
    final stored = GStorage.setting.get('$keyPrefix$feedId');
    return stored is bool && stored;
  }

  Future<void> setEnabled(String feedId, bool enabled) async {
    if (feedId.isEmpty) return;
    await GStorage.setting.put('$keyPrefix$feedId', enabled);
    version.value++;
  }

  Future<void> toggle(String feedId) => setEnabled(feedId, !isEnabled(feedId));
}
