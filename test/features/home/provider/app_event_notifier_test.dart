import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart' show Either, Right, left, right;
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:lantern/core/common/common.dart';
import 'package:lantern/core/models/app_event.dart';
import 'package:lantern/core/models/app_setting.dart';
import 'package:lantern/core/models/datacap_info.dart';
import 'package:lantern/core/models/server_location.dart';
import 'package:lantern/core/models/user.dart';
import 'package:lantern/core/services/injection_container.dart';
import 'package:lantern/core/services/local_storage_service.dart';
import 'package:lantern/core/utils/country_code.dart';
import 'package:lantern/features/helpers/models/helpers_view.dart';
import 'package:lantern/features/helpers/provider/helpers_notifier.dart';
import 'package:lantern/features/home/provider/app_event_notifier.dart';
import 'package:lantern/features/home/provider/app_setting_notifier.dart';
import 'package:lantern/features/home/provider/country_code_notifier.dart';
import 'package:lantern/features/home/provider/data_cap_info_provider.dart';
import 'package:lantern/features/home/provider/home_notifier.dart';
import 'package:lantern/features/vpn/provider/server_location_notifier.dart';
import 'package:lantern/features/vpn/provider/vpn_notifier.dart';
import 'package:lantern/lantern/lantern_service.dart';
import 'package:lantern/lantern/lantern_service_notifier.dart';

class _Service implements LanternService {
  final events = StreamController<AppEvent>.broadcast(sync: true);
  @override
  Stream<AppEvent> watchAppEvents() => events.stream;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Helpers extends HelpersNotifier {
  _Helpers([this.initial = const HelpersState()]);
  final HelpersState initial;
  int liveChanges = 0;
  @override
  HelpersState build() => initial;
  @override
  Future<void> liveChanged() async => liveChanges++;
}

class _Home extends HomeNotifier {
  int cleared = 0;
  int reloads = 0;
  int refreshes = 0;
  bool reloadOk = true;
  bool signedIn = false;
  final calls = <String>[];
  @override
  Future<UserResponseModel> build() async => const UserResponseModel(
    legacyID: 123,
    legacyToken: 'token',
    emailConfirmed: true,
    success: true,
  );
  @override
  void clearLogoutData() {
    cleared++;
    calls.add('clear');
  }

  @override
  Future<bool> reloadUserData({bool afterLogout = false}) async {
    // Stands in for the startup read the real reload waits for.
    await Future<void>.delayed(Duration.zero);
    reloads++;
    calls.add('reload');
    if (signedIn) {
      state = const AsyncData(
        UserResponseModel(
          legacyID: 456,
          legacyToken: 'new',
          emailConfirmed: true,
          success: true,
          legacyUserData: UserDataModel(email: 'new@example.com'),
        ),
      );
    }
    return reloadOk;
  }

  @override
  void dropAccount() => calls.add('drop');

  @override
  Future<void> refreshUser() async {
    refreshes++;
    calls.add('refresh');
    if (!reloadOk) throw StateError('refresh failed');
  }
}

class _AccountService extends _Service {
  _AccountService(this.user);
  Either<Failure, UserResponseModel> user;
  @override
  Future<void> waitForRadiance() async {}
  @override
  Future<Either<Failure, UserResponseModel>> getUserData() async => user;
}

class _LoggedIn extends AppSettingNotifier {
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

class _Location extends ServerLocationNotifier {
  int syncs = 0;
  @override
  ServerLocation build() =>
      ServerLocation(serverName: '', serverType: ServerLocationType.auto.name);
  @override
  Future<void> syncSelection() async => syncs++;
}

/// Lets the read made when the listener starts finish.
Future<void> _settle() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(Localization.loadTranslations);
  selectionChangedTests();

  group('personal-proxy-fallback', () {
    const tag = 'helper-0123456789ab';
    late _Service service;
    late _Location location;
    late List<String> shown;
    late ProviderContainer c;

    Future<void> start(List<HelperPairingView> helpers) async {
      service = _Service();
      location = _Location();
      shown = [];
      final original = AppEventNotifier.showMessage;
      addTearDown(() => AppEventNotifier.showMessage = original);
      AppEventNotifier.showMessage = shown.add;
      c = ProviderContainer(
        overrides: [
          lanternServiceProvider.overrideWithValue(service),
          helpersProvider.overrideWith(
            () => _Helpers(
              HelpersState(
                viewLoaded: true,
                view: HelpersView(unlocked: true, helpers: helpers),
              ),
            ),
          ),
          serverLocationProvider.overrideWith(() => location),
        ],
      );
      addTearDown(() async {
        c.dispose();
        await service.events.close();
      });
      await c.read(appEventProvider.future);
      await _settle();
      expect(location.syncs, 1, reason: 'one read when the listener starts');
      location.syncs = 0;
    }

    Future<void> send(String message) async {
      service.events.add(
        AppEvent(eventType: 'personal-proxy-fallback', message: message),
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
    }

    const sara = HelperPairingView(
      pairingId: 'p1',
      name: 'Sara',
      outboundTag: tag,
    );

    test('to the group: names the friend and reads the selection', () async {
      await start(const [sara]);
      await send('{"tag":"$tag","fallback":"personal-proxies"}');
      expect(shown, [
        "Can't reach Sara right now. Switched to Your personal proxies.",
      ]);
      expect(location.syncs, 1, reason: 'reads what radiance selected');
    });

    test('to auto: Smart Location', () async {
      await start(const [sara]);
      await send('{"tag":"$tag","fallback":"auto"}');
      expect(shown, [
        "Can't reach Sara right now. Switched to Smart Location.",
      ]);
      expect(location.syncs, 1);
    });

    test('a friend the view does not know gets the generic helper name', () async {
      await start(const []);
      await send('{"tag":"$tag","fallback":"auto"}');
      expect(shown, [
        "Can't reach ${'helper_unnamed'.i18n} right now. Switched to Smart Location.",
      ]);
      expect(location.syncs, 1);
    });

    test('selection-changed reads the selection, once per event, and '
        'shows nothing', () async {
      await start(const [sara]);
      for (var i = 0; i < 3; i++) {
        service.events.add(
          AppEvent(eventType: 'selection-changed', message: ''),
        );
      }
      await Future<void>.delayed(Duration.zero);
      expect(location.syncs, 3);
      expect(shown, isEmpty);
    });

    test(
      'a selection event followed at once by snapshots still reads',
      () async {
        await start(const [sara]);
        service.events
          ..add(AppEvent(eventType: 'selection-changed', message: ''))
          ..add(AppEvent(eventType: 'peer-snapshot', message: '{}'))
          ..add(AppEvent(eventType: 'unbounded-snapshot', message: '{}'));
        await Future<void>.delayed(Duration.zero);
        expect(location.syncs, 1);
      },
    );

    test('a malformed event or unknown fallback shows nothing', () async {
      await start(const [sara]);
      await send('not json');
      await send('{"tag":"$tag","fallback":"elsewhere"}');
      expect(shown, isEmpty);
      expect(location.syncs, 0);
    });
  });

  test('helper-live re-reads the helper view, once per event, and nothing '
      'else does', () async {
    final service = _Service();
    final helpers = _Helpers();
    final c = ProviderContainer(
      overrides: [
        lanternServiceProvider.overrideWithValue(service),
        helpersProvider.overrideWith(() => helpers),
        serverLocationProvider.overrideWith(_Location.new),
      ],
    );
    addTearDown(() async {
      c.dispose();
      await service.events.close();
    });
    await c.read(appEventProvider.future);
    await _settle();
    expect(helpers.liveChanges, 1, reason: 'one read when the listener starts');
    helpers.liveChanges = 0;

    service.events.add(AppEvent(eventType: 'helper-live', message: '{}'));
    await Future<void>.delayed(Duration.zero);
    expect(helpers.liveChanges, 1);

    service.events.add(AppEvent(eventType: 'peer-snapshot', message: '{}'));
    await Future<void>.delayed(Duration.zero);
    expect(helpers.liveChanges, 1);

    service.events.add(AppEvent(eventType: 'helper-live', message: '{}'));
    await Future<void>.delayed(Duration.zero);
    expect(helpers.liveChanges, 2);
  });

  group('account-not-authorized', () {
    late _Home home;

    Future<int> prompts({
      required bool canShow,
      bool reloadOk = true,
      bool signedIn = false,
    }) async {
      final service = _Service();
      var told = 0;
      final original = AppEventNotifier.showSignedOut;
      addTearDown(() => AppEventNotifier.showSignedOut = original);
      AppEventNotifier.showSignedOut = () {
        told++;
        home.calls.add('tell');
        return canShow;
      };
      final c = ProviderContainer(
        overrides: [
          lanternServiceProvider.overrideWithValue(service),
          helpersProvider.overrideWith(_Helpers.new),
          serverLocationProvider.overrideWith(_Location.new),
          homeProvider.overrideWith(_Home.new),
        ],
      );
      home = c.read(homeProvider.notifier) as _Home;
      home.reloadOk = reloadOk;
      home.signedIn = signedIn;
      addTearDown(() async {
        c.dispose();
        await service.events.close();
      });
      await c.read(appEventProvider.future);
      await _settle();
      for (var i = 0; i < 2; i++) {
        service.events.add(
          AppEvent(eventType: 'account-not-authorized', message: ''),
        );
        await Future<void>.delayed(Duration.zero);
      }
      await _settle();
      return told;
    }

    test('drops the cached account and tells the user once', () async {
      expect(await prompts(canShow: true), 1);
      expect(home.cleared, 2);
      expect(home.reloads, 2);
      expect(home.refreshes, 0);
      // Clearing first would let the pending startup read log the account back in,
      // and telling first would let a sign-in from the dialog be undone.
      expect(home.calls.take(3), ['reload', 'clear', 'tell']);
    });

    test('a delayed event keeps a newer sign-in', () async {
      expect(await prompts(canShow: true, signedIn: true), 0);
      expect(home.cleared, 0);
      expect(home.refreshes, 0);
    });

    for (final signedIn in [true, false]) {
      test(
        'a delayed event with failed reads '
        '${signedIn ? 'keeps a newer sign-in' : 'drops the old account'}',
        () async {
          const old = UserResponseModel(
            legacyID: 123,
            legacyToken: 'old',
            emailConfirmed: true,
            success: true,
            legacyUserData: UserDataModel(email: 'user@example.com'),
          );
          // The likely sign-in is back into the same account.
          const newer = UserResponseModel(
            legacyID: 123,
            legacyToken: 'new',
            emailConfirmed: true,
            success: true,
            legacyUserData: UserDataModel(email: 'user@example.com'),
          );
          final service = _AccountService(right(old));
          var told = 0;
          final original = AppEventNotifier.showSignedOut;
          addTearDown(() => AppEventNotifier.showSignedOut = original);
          AppEventNotifier.showSignedOut = () {
            told++;
            return true;
          };
          final c = ProviderContainer(
            overrides: [
              lanternServiceProvider.overrideWithValue(service),
              helpersProvider.overrideWith(_Helpers.new),
              serverLocationProvider.overrideWith(_Location.new),
              appSettingProvider.overrideWith(_LoggedIn.new),
              dataCapInfoProvider.overrideWith(_DataCap.new),
            ],
          );
          addTearDown(() async {
            c.dispose();
            await service.events.close();
          });
          await c.read(homeProvider.future);
          await c.read(appEventProvider.future);
          await _settle();
          if (signedIn) c.read(homeProvider.notifier).updateUserData(newer);
          service.user = left(
            Failure(error: 'read failed', localizedErrorMessage: ''),
          );
          service.events.add(
            AppEvent(eventType: 'account-not-authorized', message: ''),
          );
          await pumpEventQueue();

          expect(told, signedIn ? 0 : 1);
          expect(c.read(appSettingProvider).userLoggedIn, signedIn);
          expect(
            c.read(homeProvider).value?.legacyToken,
            signedIn ? 'new' : isNot('old'),
          );
        },
      );
    }

    test(
      'a failed reload and retry still clear the rejected profile',
      () async {
        expect(await prompts(canShow: true, reloadOk: false), 1);
        expect(home.cleared, 2);
        expect(home.refreshes, 2);
        // A failed refresh keeps the value it started with, so the drop comes first.
        expect(home.calls.take(5), [
          'reload',
          'drop',
          'refresh',
          'clear',
          'tell',
        ]);
      },
    );

    test('tells the user again when the dialog could not be shown', () async {
      expect(await prompts(canShow: false), 2);
      expect(home.cleared, 2);
    });
  });

  test('a late listener, which missed the country-code event, reads the '
      'country radiance saved', () async {
    CountryCode.update('');
    addTearDown(() => CountryCode.update(''));
    final service = _SettingsService({'country_code': 'ir'});
    final c = ProviderContainer(
      overrides: [
        lanternServiceProvider.overrideWithValue(service),
        helpersProvider.overrideWith(_Helpers.new),
        serverLocationProvider.overrideWith(_Location.new),
      ],
    );
    addTearDown(() async {
      c.dispose();
      await service.events.close();
    });
    expect(c.read(countryCodeProvider), '');
    await c.read(appEventProvider.future);
    await _settle();
    expect(c.read(countryCodeProvider), 'IR');
  });

  test('a country-code event during the settings read wins over its older '
      'answer', () async {
    CountryCode.update('');
    addTearDown(() => CountryCode.update(''));
    final service = _SettingsService({'country_code': 'us'})
      ..hold = Completer<void>();
    final c = ProviderContainer(
      overrides: [
        lanternServiceProvider.overrideWithValue(service),
        helpersProvider.overrideWith(_Helpers.new),
        serverLocationProvider.overrideWith(_Location.new),
      ],
    );
    addTearDown(() async {
      c.dispose();
      await service.events.close();
    });
    await c.read(appEventProvider.future);
    await _settle();
    service.events.add(AppEvent(eventType: 'country-code', message: 'IR'));
    expect(c.read(countryCodeProvider), 'IR');
    service.hold!.complete();
    await _settle();
    expect(c.read(countryCodeProvider), 'IR');
  });
}

class _SettingsService extends _Service {
  _SettingsService(this.settings);
  final Map<String, dynamic> settings;

  /// When set, the settings answer waits for it.
  Completer<void>? hold;
  @override
  Future<Either<Failure, Map<String, dynamic>>> getSettings() async {
    await hold?.future;
    return Right(settings);
  }
}

/// The real location notifier's view of radiance: each selected_server read
/// gets the next answer.
class _SelectionService extends _Service {
  _SelectionService(this.answers);
  final List<String> answers;
  var _next = 0;
  @override
  Future<Either<Failure, String>> helperCall(
    String op,
    Map<String, dynamic> args,
  ) async => Right('{"tag":"${answers[_next++]}"}');
  @override
  Future<void> updateWidgetLocation({
    required String city,
    required String country,
    required String countryCode,
    required String displayName,
    required String serverName,
  }) async {}
}

class _Storage implements LocalStorageService {
  ServerLocation? location;
  @override
  ServerLocation? getServerLocation() => location;
  @override
  Future<void> saveServerLocation(ServerLocation l) async => location = l;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void selectionChangedTests() {
  test(
    'acknowledged before the switch: the read after the connect sees '
    'friend A, then selection-changed reads friend B, and B is shown',
    () async {
      const a = 'personal-proxy:helper-aaaaaaaaaaaa';
      const b = 'personal-proxy:helper-bbbbbbbbbbbb';
      final storage = _Storage()
        ..location = ServerLocation.personalProxy(
          friendTag: 'helper-aaaaaaaaaaaa',
        );
      sl.registerSingleton<LocalStorageService>(storage);
      addTearDown(sl.reset);
      // The read when the listener starts, the read after the connect, then
      // the read on selection-changed.
      final service = _SelectionService([a, a, b]);
      final c = ProviderContainer(
        overrides: [
          lanternServiceProvider.overrideWithValue(service),
          helpersProvider.overrideWith(_Helpers.new),
          vpnProvider.overrideWithValue(VPNStatus.disconnected),
        ],
      );
      addTearDown(() async {
        c.dispose();
        await service.events.close();
      });
      await c.read(appEventProvider.future);
      await _settle();
      final location = c.read(serverLocationProvider.notifier);

      // The platform acknowledged the connect before switching.
      await location.syncSelection();
      expect(c.read(serverLocationProvider).serverName, a);

      service.events.add(AppEvent(eventType: 'selection-changed', message: ''));
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(c.read(serverLocationProvider).serverName, b);
      expect(storage.location!.serverName, b);
    },
  );

  test('a late listener, which missed every selection event, still ends on '
      'the selection radiance has', () async {
    const b = 'personal-proxy:helper-bbbbbbbbbbbb';
    final storage = _Storage()
      ..location = ServerLocation.personalProxy(
        friendTag: 'helper-aaaaaaaaaaaa',
      );
    sl.registerSingleton<LocalStorageService>(storage);
    addTearDown(sl.reset);
    final service = _SelectionService([b]);
    final c = ProviderContainer(
      overrides: [
        lanternServiceProvider.overrideWithValue(service),
        helpersProvider.overrideWith(_Helpers.new),
        vpnProvider.overrideWithValue(VPNStatus.disconnected),
      ],
    );
    addTearDown(() async {
      c.dispose();
      await service.events.close();
    });
    await c.read(appEventProvider.future);
    await _settle();
    expect(c.read(serverLocationProvider).serverName, b);
  });
}
