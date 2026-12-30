import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:lantern/core/extensions/user_data.dart';
import 'package:lantern/core/models/app_setting.dart';
import 'package:lantern/core/models/datacap_info.dart';
import 'package:lantern/core/models/user.dart';
import 'package:lantern/core/utils/failure.dart';
import 'package:lantern/features/home/provider/app_setting_notifier.dart';
import 'package:lantern/features/home/provider/data_cap_info_provider.dart';
import 'package:lantern/features/home/provider/home_notifier.dart';
import 'package:lantern/features/plans/provider/payment_notifier.dart';
import 'package:lantern/lantern/lantern_service.dart';
import 'package:lantern/lantern/lantern_service_notifier.dart';

const _user = UserResponseModel(
  legacyID: 1,
  legacyToken: 'token',
  emailConfirmed: true,
  success: true,
  legacyUserData: UserDataModel(userLevel: 'pro'),
);

class _Settings extends AppSettingNotifier {
  @override
  AppSetting build() => const AppSetting(userLoggedIn: true);

  @override
  Future<void> update(AppSetting updated) async => state = updated;
}

class _DataCap extends DataCapInfoNotifier {
  @override
  Future<DataCapUsageResponse> build() async =>
      DataCapUsageResponse(enabled: false);
}

class _FakeLanternService implements LanternService {
  final ready = Completer<void>();
  final waitStarted = Completer<void>();
  int waitForRadianceCalls = 0;
  int getUserDataCalls = 0;
  Future<Either<Failure, UserResponseModel>> Function() readUser = () async =>
      right(_user);

  @override
  Future<void> waitForRadiance() {
    waitForRadianceCalls += 1;
    waitStarted.complete();
    return ready.future;
  }

  @override
  Future<Either<Failure, UserResponseModel>> getUserData() async {
    getUserDataCalls += 1;
    return readUser();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('waits for Radiance before loading user data', () async {
    final service = _FakeLanternService();
    final container = ProviderContainer(
      overrides: [
        lanternServiceProvider.overrideWithValue(service),
        appSettingProvider.overrideWithValue(
          const AppSetting(userLoggedIn: true),
        ),
      ],
    );
    addTearDown(container.dispose);

    final user = container.read(homeProvider.future);
    await service.waitStarted.future;

    expect(service.waitForRadianceCalls, 1);
    expect(service.getUserDataCalls, 0);

    service.ready.complete();

    expect(await user, _user);
    expect(service.getUserDataCalls, 1);
  });

  test('reload waits for the initial account read to finish', () async {
    final service = _FakeLanternService();
    final container = ProviderContainer(
      overrides: [
        lanternServiceProvider.overrideWithValue(service),
        appSettingProvider.overrideWithValue(
          const AppSetting(userLoggedIn: true),
        ),
      ],
    );
    addTearDown(container.dispose);
    final notifier = container.read(homeProvider.notifier);
    final reload = notifier.reloadUserData();
    await service.waitStarted.future;
    expect(service.getUserDataCalls, 0);

    service.ready.complete();
    await reload;
    expect(service.getUserDataCalls, 2);
    expect(container.read(homeProvider).value, _user);
  });

  test(
    'a logout error only clears login after Radiance unlinks the account',
    () async {
      final service = _FakeLanternService()..ready.complete();
      final container = ProviderContainer(
        overrides: [
          lanternServiceProvider.overrideWithValue(service),
          appSettingProvider.overrideWith(_Settings.new),
          dataCapInfoProvider.overrideWith(_DataCap.new),
        ],
      );
      addTearDown(container.dispose);
      await container.read(homeProvider.future);
      final home = container.read(homeProvider.notifier);
      container.read(paymentSessionProvider.notifier).markRedirectInitiated();

      await home.reloadUserData(afterLogout: true);
      expect(container.read(appSettingProvider).userLoggedIn, isTrue);
      expect(container.read(paymentSessionProvider), isTrue);
      expect(container.read(homeProvider).value, _user);

      service.readUser = () async => right(UserResponseModel.fromJson({}));
      await home.reloadUserData(afterLogout: true);
      expect(container.read(appSettingProvider).userLoggedIn, isFalse);
      expect(container.read(paymentSessionProvider), isFalse);
      expect(container.read(homeProvider).value?.legacyID, 0);
    },
  );

  group('startup login state', () {
    Future<bool> loggedInAfterStartup(UserResponseModel user) async {
      final service = _FakeLanternService()..ready.complete();
      service.readUser = () async => right(user);
      final container = ProviderContainer(
        overrides: [
          lanternServiceProvider.overrideWithValue(service),
          appSettingProvider.overrideWith(_Settings.new),
          dataCapInfoProvider.overrideWith(_DataCap.new),
        ],
      );
      addTearDown(container.dispose);
      await container.read(homeProvider.future);
      return container.read(appSettingProvider).userLoggedIn;
    }

    test('an anonymous account clears a stale login', () async {
      expect(await loggedInAfterStartup(UserResponseModel.fromJson({})), false);
    });

    test('a free account with an email stays logged in', () async {
      const user = UserResponseModel(
        legacyID: 1,
        legacyToken: 'token',
        emailConfirmed: true,
        success: true,
        legacyUserData: UserDataModel(email: 'user@example.com'),
      );
      expect(await loggedInAfterStartup(user), true);
    });

    test('a Pro account stays logged in', () async {
      expect(await loggedInAfterStartup(_user), true);
    });
  });

  test('reload reports a failed read and keeps the current account', () async {
    final service = _FakeLanternService()..ready.complete();
    final container = ProviderContainer(
      overrides: [
        lanternServiceProvider.overrideWithValue(service),
        appSettingProvider.overrideWithValue(
          const AppSetting(userLoggedIn: true),
        ),
      ],
    );
    addTearDown(container.dispose);
    await container.read(homeProvider.future);
    final home = container.read(homeProvider.notifier);
    expect(await home.reloadUserData(), true);

    service.readUser = () async =>
        left(Failure(error: 'read failed', localizedErrorMessage: ''));
    expect(await home.reloadUserData(), false);
    expect(container.read(homeProvider).value, _user);
  });

  test('a dropped account is not kept by a failed refresh', () async {
    final service = _FakeLanternService()..ready.complete();
    final container = ProviderContainer(
      overrides: [
        lanternServiceProvider.overrideWithValue(service),
        appSettingProvider.overrideWith(_Settings.new),
        dataCapInfoProvider.overrideWith(_DataCap.new),
      ],
    );
    addTearDown(container.dispose);
    await container.read(homeProvider.future);
    final home = container.read(homeProvider.notifier);
    service.readUser = () async =>
        left(Failure(error: 'read failed', localizedErrorMessage: ''));

    // A failed refresh alone keeps the old value.
    await home.refreshUser();
    expect(container.read(homeProvider).value, _user);

    home.dropAccount();
    await home.refreshUser();
    final shown = container.read(homeProvider).value;
    expect(shown?.legacyID, 0);
    expect(shown?.legacyUserData.isPro, isFalse);
  });

  group('a sign-in while a read is pending', () {
    const newer = UserResponseModel(
      legacyID: 2,
      legacyToken: 'new',
      emailConfirmed: true,
      success: true,
      legacyUserData: UserDataModel(email: 'new@example.com'),
    );
    final failed = left<Failure, UserResponseModel>(
      Failure(error: 'read failed', localizedErrorMessage: ''),
    );
    final anonymous = right<Failure, UserResponseModel>(
      UserResponseModel.fromJson({}),
    );

    for (final (name, stale, reread) in [
      (
        'a stale anonymous answer',
        anonymous,
        right<Failure, UserResponseModel>(newer),
      ),
      ('a stale answer, then a failed read', anonymous, failed),
      ('failed reads', failed, failed),
    ]) {
      for (final refresh in [false, true]) {
        test('${refresh ? 'refresh' : 'reload'} survives $name', () async {
          final service = _FakeLanternService()..ready.complete();
          final container = ProviderContainer(
            overrides: [
              lanternServiceProvider.overrideWithValue(service),
              appSettingProvider.overrideWith(_Settings.new),
              dataCapInfoProvider.overrideWith(_DataCap.new),
            ],
          );
          addTearDown(container.dispose);
          await container.read(homeProvider.future);
          final home = container.read(homeProvider.notifier);

          final readStarted = Completer<void>();
          final response = Completer<Either<Failure, UserResponseModel>>();
          service.readUser = () {
            readStarted.complete();
            return response.future;
          };
          final Future<Object?> pending = refresh
              ? home.refreshUser().then((_) => null)
              : home.reloadUserData();
          await readStarted.future;
          home.updateUserData(newer);
          service.readUser = () async => reread;
          response.complete(stale);
          final result = await pending;

          if (!refresh) expect(result, true);
          final shown = container.read(homeProvider);
          expect(shown.hasError, false);
          expect(shown.value, newer);
          expect(home.hasIdentifiedAccount, true);
        });
      }
    }

    for (final (name, stale, reread) in [
      (
        'a stale anonymous answer',
        anonymous,
        right<Failure, UserResponseModel>(newer),
      ),
      ('a stale answer, then a failed read', anonymous, failed),
      ('failed reads', failed, failed),
    ]) {
      test('startup survives $name', () async {
        final service = _FakeLanternService()..ready.complete();
        final container = ProviderContainer(
          overrides: [
            lanternServiceProvider.overrideWithValue(service),
            appSettingProvider.overrideWith(_Settings.new),
            dataCapInfoProvider.overrideWith(_DataCap.new),
          ],
        );
        addTearDown(container.dispose);
        final readStarted = Completer<void>();
        final response = Completer<Either<Failure, UserResponseModel>>();
        service.readUser = () {
          readStarted.complete();
          return response.future;
        };
        final home = container.read(homeProvider.notifier);
        await readStarted.future;
        home.updateUserData(newer);
        service.readUser = () async => reread;
        response.complete(stale);
        await pumpEventQueue();

        final shown = container.read(homeProvider);
        expect(shown.hasError, false);
        expect(shown.value, newer);
        expect(container.read(appSettingProvider).userLoggedIn, true);
      });
    }
  });

  test('reload ignores a result after the provider is disposed', () async {
    final service = _FakeLanternService();
    final container = ProviderContainer(
      overrides: [
        lanternServiceProvider.overrideWithValue(service),
        appSettingProvider.overrideWithValue(
          const AppSetting(userLoggedIn: true),
        ),
      ],
    );
    service.ready.complete();
    await container.read(homeProvider.future);
    final readStarted = Completer<void>();
    final response = Completer<Either<Failure, UserResponseModel>>();
    service.readUser = () {
      readStarted.complete();
      return response.future;
    };
    final reload = container.read(homeProvider.notifier).reloadUserData();
    await readStarted.future;
    container.dispose();
    response.complete(right(_user));
    await reload;
  });
}
