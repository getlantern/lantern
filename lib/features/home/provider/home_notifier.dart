import 'dart:async';

import 'package:fpdart/fpdart.dart';
import 'package:lantern/core/common/common.dart';
import 'package:lantern/core/models/user.dart';
import 'package:lantern/features/home/provider/app_setting_notifier.dart';
import 'package:lantern/features/home/provider/data_cap_info_provider.dart';
import 'package:lantern/features/plans/provider/payment_notifier.dart';
import 'package:lantern/features/plans/provider/referral_notifier.dart';
import 'package:lantern/features/vpn/provider/server_location_notifier.dart';
import 'package:lantern/lantern/lantern_service_notifier.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'home_notifier.g.dart';

@Riverpod(keepAlive: true)
class HomeNotifier extends _$HomeNotifier {
  // Tracked separately from state, which refreshUser() clears to loading
  // before new user data arrives.
  bool _isPro = false;

  // Counts updateUserData() calls, so a slow read can tell that the user
  // signed in while it was pending.
  int _accountUpdates = 0;

  @override
  Future<UserResponseModel> build() async {
    /// Check if user data is stored locally
    /// If yes, load it first to avoid delay in UI
    final updates = _accountUpdates;
    await ref.read(lanternServiceProvider).waitForRadiance();
    final result = await _readCachedUser();
    return result.fold(
      (failure) {
        appLogger.error('Error getting user data: ${failure.error}');
        final current = state.value;
        if (updates != _accountUpdates && current != null) return current;
        throw Exception('Failed to get user data');
      },
      (userData) {
        appLogger.debug('Loaded cached user data');
        _clearStaleLogin(userData);
        _applyUserData(userData);
        return userData;
      },
    );
  }

  /// Fetches the latest user data from the server
  Future<void> fetchUserData() async {
    final result = await ref.read(lanternServiceProvider).fetchUserData();
    result.fold(
      (failure) {
        appLogger.error('Error fetching user data: ${failure.error}');
      },
      (userData) {
        appLogger.debug('Fetched user data from server');
        _applyUserData(userData);
      },
    );
  }

  static bool _isAnonymous(UserResponseModel user) {
    final profile = user.legacyUserData;
    return user.id.isEmpty &&
        profile.email.isEmpty &&
        !profile.unpassRegistered &&
        !profile.isPro;
  }

  bool get hasIdentifiedAccount {
    final user = state.value;
    return user != null && !_isAnonymous(user);
  }

  /// Whether the account shown came from [updateUserData], whose callers pass
  /// accounts the server just accepted, rather than from the startup read.
  bool get hasAcceptedAccount => _accountUpdates > 0 && hasIdentifiedAccount;

  /// A sign-out whose event Flutter missed leaves the saved login flag on an anonymous account.
  void _clearStaleLogin(UserResponseModel userData) {
    if (!_isAnonymous(userData)) return;
    if (!ref.read(appSettingProvider).userLoggedIn) return;
    appLogger.info('Anonymous account at startup. Clearing stale login.');
    ref.read(appSettingProvider.notifier).setUserLoggedIn(false);
  }

  /// Reads the cached user data from Go, again if the account was updated
  /// meanwhile, since the older answer may predate a sign-in.
  Future<Either<Failure, UserResponseModel>> _readCachedUser() async {
    while (true) {
      final updates = _accountUpdates;
      final result = await ref.read(lanternServiceProvider).getUserData();
      if (!ref.mounted || updates == _accountUpdates) return result;
    }
  }

  /// Re-reads cached user data from Go without a loading state. Reports whether
  /// the account shown is current: it loaded, or was updated during the read.
  Future<bool> reloadUserData({bool afterLogout = false}) async {
    // Let a pending build() finish first so its older read cannot overwrite
    // the fresher data.
    try {
      await future;
    } catch (_) {}
    if (!ref.mounted) return false;
    final updates = _accountUpdates;
    final result = await _readCachedUser();
    if (!ref.mounted) return false;
    return result.fold(
      (failure) {
        appLogger.error('Error reloading user data: ${failure.error}');
        return updates != _accountUpdates;
      },
      (userData) {
        appLogger.debug('Reloaded cached user data');
        // Unlinking can succeed even when the anonymous account request fails.
        if (afterLogout && _isAnonymous(userData)) {
          clearLogoutData();
        }
        _applyUserData(userData);
        return true;
      },
    );
  }

  /// Force refresh from Go
  Future<void> refreshUser() async {
    state = const AsyncValue.loading();

    final updates = _accountUpdates;
    final result = await _readCachedUser();
    if (!ref.mounted) return;
    result.fold(
      (failure) {
        appLogger.error('Error refreshing user data: ${failure.error}');
        if (updates != _accountUpdates) return;
        state = AsyncValue.error(failure, StackTrace.current);
      },
      (userData) {
        appLogger.debug('Refreshed cached user data');
        _applyUserData(userData);
      },
    );
  }

  /// Shows an anonymous account in place of one Go signed out. A failed read keeps the old value.
  void dropAccount() {
    if (!ref.mounted) return;
    _applyUserData(UserResponseModel.fromJson({}));
  }

  /// Updates the user data in state and local storage.
  /// notifies UI about changes.
  void updateUserData(UserResponseModel userData) {
    _accountUpdates++;
    _applyUserData(userData);
  }

  void _applyUserData(UserResponseModel userData) {
    final wasPro = _isPro;
    state = AsyncValue.data(userData);

    final isPro = userData.legacyUserData.isPro;
    _isPro = isPro;
    if (wasPro && !isPro) {
      // Data cap info cached while Pro reports the cap as off; refetch it.
      ref.invalidate(dataCapInfoProvider);
    }
    if (!isPro) {
      unawaited(_resetServerLocationIfDataCapped());
    }
    checkIfUserProAndDeviceIsAdded();
  }

  /// Free users without a data cap may keep a manually selected location
  /// (see canSelectServerProvider); everyone else falls back to smart location.
  Future<void> _resetServerLocationIfDataCapped() async {
    try {
      final dataCap = await ref.read(dataCapInfoProvider.future);
      if (!dataCap.enabled) return;
    } catch (e) {
      appLogger.error('Data cap info unavailable, resetting location: $e');
    }
    if (!ref.mounted) return;
    // The user may have upgraded while the data cap info was loading.
    if (_isPro) return;
    resetServerLocation();
  }

  Future<Either<Failure, Unit>> updateLocale(String locale) {
    final result = ref.read(lanternServiceProvider).updateLocal(locale);
    return result;
  }

  /// Resets the server location to default.
  /// if user logs out or downgrade to free plan
  /// we need to reset the server location set to smart location
  void resetServerLocation() {
    final serverLocation = ref.read(serverLocationProvider);

    if (serverLocation.serverType.toServerLocationType ==
        ServerLocationType.lanternLocation) {
      ref
          .read(serverLocationProvider.notifier)
          .updateServerLocation(initialServerLocation());
    }
  }

  /// Fetches the latest user data from the server if not cached locally.
  Future<void> fetchUserDataIfNeeded() async {
    appLogger.info("Checking if user data fetch is needed...");
    appLogger.info("Fetching from Go (source-of-truth)...");
    await refreshUser();
  }

  /// Checks if the user is a Pro user and if the current device is added
  /// means user has logged in from this device before an did not logout.
  /// Updates the app settings accordingly and make user logged in automatically.
  void checkIfUserProAndDeviceIsAdded() {
    final user = state.value;
    if (user == null) {
      appLogger.error("User data is not available to check devices.");
      return;
    }
    _checkIfUserProAndDeviceIsAdded(user);
  }

  void _checkIfUserProAndDeviceIsAdded(UserResponseModel user) {
    if (!user.legacyUserData.isPro) {
      appLogger.info("User is not Pro. Skipping device check.");
      return;
    }
    final appSetting = ref.read(appSettingProvider);
    if (appSetting.userLoggedIn) {
      appLogger.info("User is already logged in. Skipping device check.");
      return;
    }
    final userDeviceId = user.legacyUserData.deviceID;
    final isDeviceAdded = user.legacyUserData.devices.any(
      (device) => device.deviceId == userDeviceId,
    );
    appLogger.info("Current device is linked to the account: $isDeviceAdded");
    if (isDeviceAdded) {
      ref.read(appSettingProvider.notifier).setUserLoggedIn(true);
      appLogger.info(
        "User is Pro and device is added. Logging in automatically.",
      );
    }
  }

  /// Clear any user-specific data upon logout.
  /// Updates server location to fastest.
  /// Fetches available servers again.
  void clearLogoutData() {
    ref.read(referralProvider.notifier).resetReferral();
    ref.read(appSettingProvider.notifier).setUserLoggedIn(false);
    // Defensive: a stale payment-in-flight flag would protect future
    // unrelated signup back-presses from deleting orphaned anonymous accounts.
    ref.read(paymentSessionProvider.notifier).clearRedirect();
  }
}
