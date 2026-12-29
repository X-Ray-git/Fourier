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
            GStorage.setting.get(StorageKeys.foloAccountProfile),
          );
  }

  Future<void> switchSessionToken(
    String sessionToken, {
    FoloAccountProfile? profile,
  }) {
    return applyAccountChange(
      nextSessionToken: sessionToken,
      nextProfile: profile,
      persist: () async {
        await GStorage.setting.put(
          StorageKeys.sessionToken,
          sessionToken.trim(),
        );
        await GStorage.setting.delete(StorageKeys.clientId);
        await GStorage.setting.delete(StorageKeys.sessionId);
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
    required Future<T> Function() persist,
  }) => _changes.synchronized(() async {
    final current = sessionToken ?? '';
    final next = nextSessionToken?.trim() ?? '';
    if (current == next) {
      final result = await persist();
      await _persistProfile(next.isEmpty ? null : nextProfile);
      _checkLogin();
      return result;
    }

    final previousProfile = profile.value;
    try {
      AccountDataService.beginAccountChange();
      // Keep old credentials authoritative until every account store is clear.
      await AccountDataService.clearForAccountChange();
      try {
        final result = await persist();
        await _persistProfile(next.isEmpty ? null : nextProfile);
        return result;
      } catch (_) {
        if (current.isEmpty) {
          await GStorage.setting.delete(StorageKeys.sessionToken);
        } else {
          await GStorage.setting.put(StorageKeys.sessionToken, current);
        }
        await _persistProfile(previousProfile);
        rethrow;
      }
    } finally {
      AccountSessionGuard.finishAccountChange();
      _checkLogin();
      accountRevision.value++;
    }
  });

  String? get sessionToken =>
      (GStorage.setting.get(StorageKeys.sessionToken) as String?)?.trim();

  Future<void> refreshProfileIfMissing() async {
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
