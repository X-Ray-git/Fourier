import 'dart:async';

import 'package:get/get.dart';
import 'package:synchronized/synchronized.dart';

import '../common/constants/constants.dart';
import '../models/folo_account_profile.dart';
import '../utils/storage.dart';
import 'account_data_service.dart';
import 'account_session_guard.dart';
import 'folo_auth_service.dart';

/// Folo 单活动账号的凭据、显示资料与切换生命周期。
class AccountService extends GetxController {
  static final _changes = Lock();
  static AccountService get instance => Get.find<AccountService>();

  final isLoggedIn = false.obs;
  final accountRevision = 0.obs;
  final profile = Rxn<FoloAccountProfile>();
  bool _refreshingProfile = false;

  AccountService() {
    _checkLogin();
    unawaited(refreshProfileIfMissing());
  }

  void _checkLogin() {
    final token = sessionToken ?? '';
    isLoggedIn.value = token.isNotEmpty;
    profile.value = token.isEmpty
        ? null
        : FoloAccountProfile.fromJson(
            GStorage.accountChange.committedValue(
              StorageKeys.foloAccountProfile,
            ),
          );
  }

  Future<void> switchSessionToken(
    String sessionToken, {
    FoloAccountProfile? profile,
    String? deepseekKey,
  }) {
    return applyAccountChange(
      nextSessionToken: sessionToken,
      nextProfile: profile,
      rollbackKeys: [if (deepseekKey != null) StorageKeys.deepseekApiKey],
      persist: () async {
        await GStorage.setting.put(
          StorageKeys.sessionToken,
          sessionToken.trim(),
        );
        await GStorage.setting.delete(StorageKeys.clientId);
        await GStorage.setting.delete(StorageKeys.sessionId);
        if (deepseekKey != null) {
          if (deepseekKey.isEmpty) {
            await GStorage.setting.delete(StorageKeys.deepseekApiKey);
          } else {
            await GStorage.setting.put(StorageKeys.deepseekApiKey, deepseekKey);
          }
        }
      },
    );
  }

  Future<void> signOutLocally() {
    return applyAccountChange(
      nextSessionToken: null,
      nextProfile: null,
      persist: () async {
        await GStorage.setting.delete(StorageKeys.sessionToken);
        await GStorage.setting.delete(StorageKeys.clientId);
        await GStorage.setting.delete(StorageKeys.sessionId);
      },
    );
  }

  Future<T> applyAccountChange<T>({
    required String? nextSessionToken,
    FoloAccountProfile? nextProfile,
    Iterable<String> rollbackKeys = const [],
    required Future<T> Function() persist,
  }) => _changes.synchronized(() async {
    final journal = GStorage.accountChange;
    if (journal.pending) {
      // An earlier rollback may itself have hit a storage error. Keep workers
      // paused until the saved account can be restored, including a same-token
      // retry that would otherwise skip the account-change path below.
      await journal.recover();
      _finishChange();
    }
    final current = sessionToken ?? '';
    final next = nextSessionToken?.trim() ?? '';
    if (current == next) {
      final result = await persist();
      await _persistProfile(next.isEmpty ? null : nextProfile);
      _checkLogin();
      return result;
    }

    try {
      AccountDataService.beginAccountChange();
      await journal.begin(rollbackKeys);
      final result = await persist();
      await _persistProfile(next.isEmpty ? null : nextProfile);
      final stored = GStorage.setting.get(StorageKeys.sessionToken) as String?;
      if ((stored?.trim() ?? '') != next) {
        throw StateError('账号凭据没有正确保存');
      }
      // A failed import, profile write or flush must leave local data intact.
      await GStorage.setting.flush();
      await AccountDataService.clearForAccountChange();
      await journal.commit();
      return result;
    } catch (_) {
      await journal.recover();
      rethrow;
    } finally {
      if (!journal.pending) _finishChange();
    }
  });

  void _finishChange() {
    AccountSessionGuard.finishAccountChange();
    _checkLogin();
    accountRevision.value++;
  }

  String? get sessionToken => (GStorage.accountChange.committedValue(
    StorageKeys.sessionToken,
  ) as String?)?.trim();

  Future<void> refreshProfileIfMissing() async {
    if (AccountSessionGuard.isTransitioning || GStorage.accountChange.pending) {
      return;
    }
    final token = sessionToken ?? '';
    final revision = AccountSessionGuard.revision;
    if (token.isEmpty || profile.value != null || _refreshingProfile) return;
    _refreshingProfile = true;
    try {
      final candidate = await FoloAuthService.validateSessionToken(token);
      if (!AccountSessionGuard.isCurrent(revision) || sessionToken != token) {
        return;
      }
      await _persistProfile(candidate.profile);
      _checkLogin();
    } catch (_) {
      // Account metadata is optional. Network failures must not block startup.
    } finally {
      _refreshingProfile = false;
    }
  }

  Future<void> _persistProfile(FoloAccountProfile? nextProfile) async {
    if (nextProfile == null) {
      await GStorage.setting.delete(StorageKeys.foloAccountProfile);
      return;
    }
    await GStorage.setting.put(
      StorageKeys.foloAccountProfile,
      nextProfile.toJson(),
    );
  }
}
