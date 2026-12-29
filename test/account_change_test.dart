import 'dart:async';

import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:fourier/common/constants/constants.dart';
import 'package:fourier/models/folo_account_profile.dart';
import 'package:fourier/services/account_service.dart';
import 'package:fourier/services/account_session_guard.dart';
import 'package:fourier/services/article_image_cache_service.dart';
import 'package:fourier/services/article_video_cache_service.dart';
import 'package:fourier/services/feed_automation.dart';
import 'package:fourier/services/llm_operation.dart';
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

class _RollbackFailure extends Fake implements Box<dynamic> {
  _RollbackFailure(this.box);
  final Box<dynamic> box;

  @override
  dynamic get(dynamic key, {dynamic defaultValue}) =>
      box.get(key, defaultValue: defaultValue);

  @override
  Future<void> put(dynamic key, dynamic value) => box.put(key, value);

  @override
  Future<void> flush() => box.flush();

  @override
  Future<void> putAll(Map<dynamic, dynamic> entries) async {
    throw StateError('cannot restore credentials');
  }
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
    expect(GStorage.accountChange.pending, isFalse);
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
      expect(SettingsBackupService.exportSettings, throwsStateError);
      resume.complete();
      await Future.wait([first, second]);
      expect(account.sessionToken, 'two');
      expect(calls, 2);
      expect(AccountSessionGuard.isTransitioning, isFalse);
    },
  );

  test(
    'a failed credential write retains the old account and local data',
    () async {
      var cleared = false;
      ArticleVideoCacheService.setCacheManagerForTesting(
        _MediaCache(() async {
          cleared = true;
        }),
      );
      await GStorage.setting.put(StorageKeys.sessionToken, 'old');
      await GStorage.setting.put(StorageKeys.foloAccountProfile, {
        'name': 'Old',
      });
      await GStorage.articleDb.put('article', {'title': 'Old article'});
      await GStorage.readHistory.put('article', 12345);
      await GStorage.summaries.put('article', 'summary');
      ReadSyncService.enqueue('article', isInbox: false);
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
      expect(account.profile.value?.name, 'Old');
      expect(GStorage.articleDb.get('article'), {'title': 'Old article'});
      expect(GStorage.readHistory.get('article'), 12345);
      expect(GStorage.summaries.get('article'), 'summary');
      expect(ReadSyncService.pendingReadItems.single.entryId, 'article');
      expect(cleared, isFalse);
      expect(GStorage.accountChange.pending, isFalse);
      expect(AccountSessionGuard.isTransitioning, isFalse);
    },
  );

  test(
    'a failed rollback blocks workers until a same-token retry recovers',
    () async {
      final setting = GStorage.setting;
      await setting.put(StorageKeys.sessionToken, 'old');
      await GStorage.readHistory.put('article', 12345);
      GStorage.setting = _RollbackFailure(setting);
      try {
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
        expect(setting.get(StorageKeys.sessionToken), 'next');
        expect(account.sessionToken, 'old');
        expect(GStorage.accountChange.pending, isTrue);
        expect(LlmOperation().isCurrent, isFalse);
        expect(SettingsBackupService.exportSettings, throwsStateError);
      } finally {
        GStorage.setting = setting;
        await account.switchSessionToken('old');
      }
      expect(setting.get(StorageKeys.sessionToken), 'old');
      expect(GStorage.readHistory.get('article'), 12345);
      expect(GStorage.accountChange.pending, isFalse);
      expect(LlmOperation().isCurrent, isTrue);
    },
  );

  test('a mismatched stored credential never starts cleanup', () async {
    await GStorage.setting.put(StorageKeys.sessionToken, 'old');
    await GStorage.articleDb.put('article', {'title': 'Old article'});
    await expectLater(
      account.applyAccountChange<void>(
        nextSessionToken: 'next',
        persist: () async {},
      ),
      throwsStateError,
    );
    expect(account.sessionToken, 'old');
    expect(GStorage.articleDb.containsKey('article'), isTrue);
    expect(GStorage.accountChange.pending, isFalse);
  });

  test(
    'failed account import rolls back preferences before enabling workers',
    () async {
      await GStorage.setting.putAll({
        StorageKeys.sessionToken: 'old',
        StorageKeys.deepseekApiKey: 'previous',
        StorageKeys.articleRelationEnabled: true,
        'summary_prompt': 'previous prompt',
      });
      await GStorage.relationBatches.put('old', {'pending': true});
      final payload = SettingsBackupService.parseJson(
        '{"type":"fourier_settings","version":1,"settings":{"session_token":"next",'
        '"article_relation_enabled":false,"feed_auto_readability_a":true}}',
      );
      final initialVersion = FeedAutomation.readability.version.value;
      ArticleVideoCacheService.setCacheManagerForTesting(
        _MediaCache(() async => throw StateError('cache unavailable')),
      );
      await expectLater(
        SettingsBackupService.applyPayload(payload, account: account),
        throwsStateError,
      );
      expect(account.sessionToken, 'old');
      expect(GStorage.setting.get(StorageKeys.deepseekApiKey), 'previous');
      expect(GStorage.setting.get('summary_prompt'), 'previous prompt');
      expect(GStorage.setting.get(StorageKeys.articleRelationEnabled), isTrue);
      expect(GStorage.relationBatches.containsKey('old'), isTrue);
      expect(FeedAutomation.readability.isEnabled('a'), isFalse);
      expect(FeedAutomation.readability.version.value, initialVersion);
      expect(GStorage.accountChange.pending, isFalse);
    },
  );

  test(
    'restart restores an interrupted switch before opening account stores',
    () async {
      await GStorage.setting.putAll({
        StorageKeys.sessionToken: 'old',
        StorageKeys.foloAccountProfile: {'name': 'Old'},
      });
      await GStorage.readHistory.put('article', 42);
      await GStorage.accountChange.begin([StorageKeys.deepseekApiKey]);
      await GStorage.setting.putAll({
        StorageKeys.sessionToken: 'new',
        StorageKeys.foloAccountProfile: {'name': 'New'},
        StorageKeys.deepseekApiKey: 'new key',
      });
      expect(account.sessionToken, 'old');
      await GStorage.close();
      await GStorage.init();
      final restored = AccountService();
      expect(restored.sessionToken, 'old');
      expect(restored.profile.value?.name, 'Old');
      expect(GStorage.setting.containsKey(StorageKeys.deepseekApiKey), isFalse);
      expect(GStorage.readHistory.get('article'), 42);
      expect(GStorage.accountChange.pending, isFalse);
    },
  );

  test(
    'a committed switch survives restart and clears only old account data',
    () async {
      await GStorage.setting.put(StorageKeys.sessionToken, 'old');
      await GStorage.readHistory.put('old', 1);
      ArticleVideoCacheService.setCacheManagerForTesting(
        _MediaCache(() async {}),
      );
      await account.switchSessionToken(
        'new',
        profile: const FoloAccountProfile(name: 'New'),
        deepseekKey: 'replacement',
      );
      await GStorage.close();
      await GStorage.init();
      expect(account.sessionToken, 'new');
      expect(GStorage.setting.get(StorageKeys.deepseekApiKey), 'replacement');
      expect(GStorage.readHistory.isEmpty, isTrue);
      expect(GStorage.accountChange.pending, isFalse);
    },
  );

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
    await SettingsBackupService.applyPayload(payload, account: account);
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
      await SettingsBackupService.applyPayload(payload, account: account);
      expect(account.isLoggedIn.value, isFalse);
      expect(GStorage.setting.get(StorageKeys.sessionToken), isEmpty);
    },
  );
}
