import 'dart:async';

import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fourier/common/constants/constants.dart';
import 'package:fourier/services/account_service.dart';
import 'package:fourier/services/account_session_guard.dart';
import 'package:fourier/services/article_image_cache_service.dart';
import 'package:fourier/services/article_video_cache_service.dart';
import 'package:fourier/services/feed_automation.dart';
import 'package:fourier/services/read_sync_service.dart';
import 'package:fourier/services/settings_backup_service.dart';
import 'package:fourier/utils/storage.dart';

import 'support/hive_test_helper.dart';

class _MediaCache extends Fake implements BaseCacheManager {
  final Future<void> Function() clear;
  _MediaCache(this.clear);

  @override
  Future<void> emptyCache() => clear();
}

void main() {
  late AccountService account;
  setUp(() async {
    await HiveTestHelper.setUp();
    ArticleImageCacheService.cacheManagerForTesting = _MediaCache(() async {});
    account = AccountService();
  });
  tearDown(() async {
    ArticleImageCacheService.cacheManagerForTesting = null;
    ArticleVideoCacheService.setCacheManagerForTesting(null);
    await HiveTestHelper.tearDown();
  });

  test('media cleanup failure cannot activate the next account', () async {
    await GStorage.setting.put(StorageKeys.sessionToken, 'old');
    await GStorage.articleDb.put('article', {'title': 'old'});
    ReadSyncService.enqueue('article', isInbox: false);
    ArticleVideoCacheService.setCacheManagerForTesting(
      _MediaCache(() async => throw StateError('cache unavailable')),
    );
    await expectLater(account.switchSessionToken('next'), throwsStateError);
    expect(account.sessionToken, 'old');
    expect(account.isLoggedIn.value, isTrue);
    expect(GStorage.articleDb.containsKey('article'), isTrue);
    expect(ReadSyncService.pendingReadItems.single.entryId, 'article');
    expect(AccountSessionGuard.isTransitioning, isFalse);

    ArticleVideoCacheService.setCacheManagerForTesting(
      _MediaCache(() async {}),
    );
    await account.switchSessionToken(' next ');
    expect(account.sessionToken, 'next');
    expect(GStorage.articleDb.isEmpty, isTrue);
    expect(ReadSyncService.pendingReadItems, isEmpty);
  });

  test(
    'a second switch cannot end isolation before cleanup finishes',
    () async {
      final entered = Completer<void>();
      final resume = Completer<void>();
      var calls = 0;
      ArticleVideoCacheService.setCacheManagerForTesting(
        _MediaCache(() async {
          if (++calls == 1) {
            entered.complete();
            await resume.future;
          }
        }),
      );
      final first = account.switchSessionToken('one');
      await entered.future;
      final second = account.switchSessionToken('two');
      await Future<void>.delayed(Duration.zero);
      expect(calls, 1);
      expect(AccountSessionGuard.isTransitioning, isTrue);
      expect(account.sessionToken, isNull);
      resume.complete();
      await Future.wait([first, second]);
      expect(account.sessionToken, 'two');
      expect(calls, 2);
      expect(AccountSessionGuard.isTransitioning, isFalse);
    },
  );

  test('a failed credential write restores the previous token', () async {
    ArticleVideoCacheService.setCacheManagerForTesting(
      _MediaCache(() async {}),
    );
    await GStorage.setting.put(StorageKeys.sessionToken, 'old');
    await expectLater(
      account.applyAccountChange<void>(
        nextSessionToken: 'next',
        persist: () async {
          await GStorage.setting.put(StorageKeys.sessionToken, 'next');
          throw StateError('incomplete import');
        },
      ),
      throwsStateError,
    );
    expect(account.sessionToken, 'old');
    expect(account.isLoggedIn.value, isTrue);
    expect(AccountSessionGuard.isTransitioning, isFalse);
  });

  test('import updates only affected automation flags without dropping the current token', () async {
    await GStorage.setting.put(StorageKeys.sessionToken, 'same');
    final translation = FeedAutomation.translation;
    final readability = FeedAutomation.readability;
    final initial = readability.version.value;
    await translation.toggle('a');
    expect(translation.isEnabled('a'), isTrue);
    expect(readability.isEnabled('a'), isFalse);
    expect(readability.version.value, initial);
    final events = <bool>[];
    final subscription = GStorage.setting
        .watch(key: StorageKeys.sessionToken)
        .listen((event) => events.add(event.deleted));
    addTearDown(subscription.cancel);
    final before = translation.version.value;
    final payload = SettingsBackupService.parseJson(
      '{"type":"fourier_settings","version":1,"settings":{"session_token":" same ","feed_auto_readability_a":true}}',
    );
    await account.applyAccountChange(
      nextSessionToken: payload.sessionToken,
      persist: () => SettingsBackupService.applyPayload(payload),
    );
    expect(events, isNot(contains(true)));
    expect(account.sessionToken, 'same');
    expect(translation.isEnabled('a'), isFalse);
    expect(translation.version.value, before + 1);
    expect(readability.isEnabled('a'), isTrue);
    expect(readability.version.value, initial + 1);
  });

  test(
    'import uses the same normalized token for validation and storage',
    () async {
      final payload = SettingsBackupService.parseJson(
        '{"type":"fourier_settings","version":1,"settings":{"session_token":"   "}}',
      );
      expect(payload.summary.hasFoloCredentials, isFalse);
      await account.applyAccountChange(
        nextSessionToken: payload.sessionToken,
        persist: () => SettingsBackupService.applyPayload(payload),
      );
      expect(account.isLoggedIn.value, isFalse);
      expect(GStorage.setting.get(StorageKeys.sessionToken), isEmpty);
    },
  );
}
