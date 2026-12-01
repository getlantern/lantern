import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:lantern/core/common/common.dart';
import 'package:lantern/core/models/available_servers.dart';
import 'package:lantern/core/models/macos_extension_state.dart';
import 'package:lantern/core/models/server_location.dart';
import 'package:lantern/core/router/router.dart';
import 'package:lantern/core/services/injection_container.dart';
import 'package:lantern/core/services/local_storage_service.dart';
import 'package:lantern/features/macos_extension/provider/macos_extension_notifier.dart';
import 'package:lantern/features/vpn/provider/available_servers_notifier.dart';
import 'package:lantern/features/vpn/provider/server_location_notifier.dart';
import 'package:lantern/features/vpn/provider/vpn_notifier.dart';
import 'package:lantern/features/vpn/server_selection.dart';
import 'package:lantern/lantern/lantern_service.dart';
import 'package:lantern/lantern/lantern_service_notifier.dart';
import 'package:loader_overlay/loader_overlay.dart';

/// radiance has saved the private server once the screen reads it back.
class _FakeLanternService implements LanternService {
  @override
  Future<Either<Failure, String>> helperCall(
    String op,
    Map<String, dynamic> args,
  ) async => const Right('{"tag":"private"}');

  @override
  Future<Either<Failure, ServerLocation>> getSelectedServerLocation() async =>
      Right(
        ServerLocation(
          serverType: ServerLocationType.privateServer.name,
          serverName: 'private',
          city: 'Amsterdam',
          country: 'Netherlands',
          countryCode: 'NL',
          protocol: 'samizdat',
        ),
      );

  @override
  Future<void> updateWidgetLocation({
    required String city,
    required String country,
    required String countryCode,
    required String displayName,
    required String serverName,
  }) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeStorage extends LocalStorageService {
  final values = <String, String>{};

  @override
  String? getString(String key) => values[key];

  @override
  Future<void> setString(String key, String value) async => values[key] = value;

  @override
  Future<void> remove(String key) async => values.remove(key);
}

class _FakeVpn extends VpnNotifier {
  final connection = Completer<Either<Failure, String>>();

  /// Whether the connect reports connecting at once; off, the status stays
  /// as it was until the test sets it.
  bool announce = true;

  @override
  VPNStatus build() => VPNStatus.disconnected;

  @override
  Future<Either<Failure, String>> connectToServer(
    ServerLocationType location,
    String tag, {
    bool skipConflictCheck = false,
    bool skipLocalNetworkCheck = false,
  }) {
    if (announce) state = VPNStatus.connecting;
    return connection.future;
  }

  void set(VPNStatus status) => state = status;
}

class _PrivateServers extends AvailableServersNotifier {
  @override
  Future<AvailableServers> build() async => AvailableServers([
    Server(
      tag: 'private',
      type: 'samizdat',
      isLantern: false,
      location: GeoLocation(
        city: 'Amsterdam',
        country: 'Netherlands',
        countryCode: 'NL',
        latitude: 0,
        longitude: 0,
      ),
    ),
  ]);
}

class _Router extends AppRouter {
  int popsToRoot = 0;

  @override
  void popUntilRoot() => popsToRoot++;
}

ServerLocation _location(String tag) => ServerLocation(
  serverType: ServerLocationType.lanternLocation.name,
  serverName: tag,
  displayName: tag,
  protocol: '',
  city: tag,
);

Future<void> _pump() async {
  await Future<void>.delayed(Duration.zero);
  await Future<void>.delayed(Duration.zero);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ProviderContainer container;
  late _FakeStorage storage;

  setUp(() async {
    await sl.reset();
    storage = _FakeStorage();
    sl.registerSingleton<LocalStorageService>(storage);
    container = ProviderContainer(
      overrides: [
        lanternServiceProvider.overrideWithValue(_FakeLanternService()),
        vpnProvider.overrideWith(_FakeVpn.new),
        availableServersProvider.overrideWith(_PrivateServers.new),
        // The private row checks the macOS extension first; on a Mac test
        // host Platform.isMacOS is true.
        macosExtensionProvider.overrideWithValue(
          const MacOSExtensionState(SystemExtensionStatus.activated),
        ),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(sl.reset);
    // Build while disconnected so the startup refresh skips the stubbed service.
    container.read(serverLocationProvider);
  });

  ServerLocationNotifier notifier() =>
      container.read(serverLocationProvider.notifier);
  _FakeVpn vpn() => container.read(vpnProvider.notifier) as _FakeVpn;

  group('saveOnceConnected', () {
    test('saves immediately when already connected', () async {
      vpn().set(VPNStatus.connected);
      final saved = await notifier().saveOnceConnected(
        () => notifier().updateServerLocation(_location('a')),
      );

      expect(saved, isTrue);
      expect(container.read(serverLocationProvider).serverName, 'a');
    });

    test('defers the save until the VPN reports connected', () async {
      final result = notifier().saveOnceConnected(
        () => notifier().updateServerLocation(_location('a')),
      );
      await _pump();
      expect(container.read(serverLocationProvider).serverName, isNot('a'));

      vpn().set(VPNStatus.connecting);
      await _pump();
      expect(container.read(serverLocationProvider).serverName, isNot('a'));

      vpn().set(VPNStatus.connected);
      expect(await result, isTrue);
      expect(container.read(serverLocationProvider).serverName, 'a');
      expect(storage.getServerLocation()?.serverName, 'a');
    });

    test('drops the pending save when the VPN errors', () async {
      final result = notifier().saveOnceConnected(
        () => notifier().updateServerLocation(_location('a')),
      );
      vpn().set(VPNStatus.error);
      expect(await result, isFalse);

      // A later connection must not resurrect the failed request.
      vpn().set(VPNStatus.connected);
      await _pump();
      expect(container.read(serverLocationProvider).serverName, isNot('a'));
    });

    test('a disconnected attempt cannot save on a later connection', () async {
      final result = notifier().saveOnceConnected(
        () => notifier().updateServerLocation(_location('cancelled')),
      );
      vpn().set(VPNStatus.connecting);
      await _pump();
      vpn().set(VPNStatus.disconnected);
      await _pump();
      vpn().set(VPNStatus.connected);
      await _pump();

      expect(await result, isFalse);
      expect(
        container.read(serverLocationProvider).serverName,
        isNot('cancelled'),
      );
      expect(storage.getServerLocation()?.serverName, isNot('cancelled'));
    });

    test('a newer request retires the pending one', () async {
      final first = notifier().saveOnceConnected(
        () => notifier().updateServerLocation(_location('a')),
      );
      final second = notifier().saveOnceConnected(
        () => notifier().updateServerLocation(_location('b')),
      );
      expect(await first, isFalse);

      vpn().set(VPNStatus.connected);
      expect(await second, isTrue);
      expect(container.read(serverLocationProvider).serverName, 'b');
    });

    test('still resolves when the save itself throws', () async {
      vpn().set(VPNStatus.connected);
      final saved = await notifier().saveOnceConnected(
        () => throw StateError('disk full'),
      );
      expect(saved, isTrue);
    });
  });

  for (final requestFinished in [false, true]) {
    testWidgets(
      'a private selection survives disposal ${requestFinished ? 'after' : 'before'} request acceptance',
      (tester) async {
        final subscription = container.listen(
          serverLocationProvider,
          (_, _) {},
        );
        addTearDown(subscription.close);
        final showingSelection = ValueNotifier(true);
        addTearDown(showingSelection.dispose);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: ScreenUtilInit(
              designSize: const Size(393, 852),
              child: GlobalLoaderOverlay(
                child: MaterialApp(
                  theme: AppTheme.appTheme(),
                  home: Scaffold(
                    body: ValueListenableBuilder(
                      valueListenable: showingSelection,
                      builder: (_, showing, _) => showing
                          ? const PrivateServerLocationListView()
                          : const SizedBox(),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.tap(
          find.byKey(const Key('server_selection.private_server.private')),
        );
        await tester.pump();
        expect(container.read(vpnProvider), VPNStatus.connecting);
        if (requestFinished) {
          vpn().connection.complete(const Right('ok'));
          await tester.runAsync(_pump);
          await tester.pump();
        }
        showingSelection.value = false;
        await tester.pump();
        expect(find.byType(PrivateServerLocationListView), findsNothing);
        if (!requestFinished) {
          vpn().connection.complete(const Right('ok'));
          await tester.runAsync(_pump);
          await tester.pump();
        }
        vpn().set(VPNStatus.connected);
        await tester.runAsync(_pump);
        await tester.pump();

        expect(container.read(serverLocationProvider).serverName, 'private');
        expect(storage.getServerLocation()?.serverName, 'private');
        expect(
          storage.getServerLocation()?.serverType,
          ServerLocationType.privateServer.name,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  /// Taps a button that runs Connect Now; returns the router and whether
  /// its future has completed.
  Future<(_Router, bool Function())> connectNow(WidgetTester tester) async {
    final router = _Router();
    sl.registerSingleton<AppRouter>(router);
    final subscription = container.listen(serverLocationProvider, (_, _) {});
    addTearDown(subscription.close);
    Future<void>? connecting;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: ScreenUtilInit(
          designSize: const Size(393, 852),
          child: GlobalLoaderOverlay(
            child: MaterialApp(
              theme: AppTheme.appTheme(),
              home: Scaffold(
                body: Consumer(
                  builder: (context, ref, _) => TextButton(
                    onPressed: () =>
                        connecting = connectPersonalProxy(context, ref),
                    child: const Text('connect'),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('connect'));
    await tester.pump();
    var done = false;
    unawaited(connecting!.then((_) => done = true));
    return (router, () => done);
  }

  Future<void> settle(WidgetTester tester) async {
    await tester.runAsync(_pump);
    await tester.pump();
  }

  testWidgets('Connect Now completes only once the connection has settled '
      'and returned home', (tester) async {
    final (router, done) = await connectNow(tester);

    // The connect answers while the VPN is still connecting.
    vpn().connection.complete(const Right('ok'));
    await settle(tester);
    expect(container.read(vpnProvider), VPNStatus.connecting);
    expect(
      done(),
      isFalse,
      reason: 'the caller must stay until the selection is saved',
    );
    expect(router.popsToRoot, 0);

    vpn().set(VPNStatus.connected);
    await settle(tester);
    expect(done(), isTrue);
    expect(router.popsToRoot, 1);
  });

  for (final stop in [VPNStatus.error, VPNStatus.disconnected]) {
    testWidgets('Connect Now settles when the VPN reports ${stop.name} '
        'before the connect answers', (tester) async {
      final (router, done) = await connectNow(tester);
      vpn().set(stop);
      vpn().connection.complete(const Right('ok'));
      await settle(tester);
      expect(done(), isTrue, reason: 'no later status would settle it');
      expect(router.popsToRoot, 0);
      expect(storage.getServerLocation(), isNull, reason: 'nothing saved');

      // A later connection does not resurrect it.
      vpn().set(VPNStatus.connected);
      await settle(tester);
      expect(router.popsToRoot, 0);
      expect(storage.getServerLocation(), isNull);
    });
  }

  testWidgets('Connect Now still waits while the VPN shows disconnected '
      'only because the connection has not started', (tester) async {
    vpn().announce = false;
    final (router, done) = await connectNow(tester);
    expect(container.read(vpnProvider), VPNStatus.disconnected);
    vpn().connection.complete(const Right('ok'));
    await settle(tester);
    expect(done(), isFalse);

    vpn().set(VPNStatus.connecting);
    vpn().set(VPNStatus.connected);
    await settle(tester);
    expect(done(), isTrue);
    expect(router.popsToRoot, 1);
  });

  testWidgets('Connect Now stops waiting after a while; the save and the '
      'return home still follow', (tester) async {
    returnHomeWait = const Duration(seconds: 5);
    addTearDown(() => returnHomeWait = const Duration(seconds: 60));
    final (router, done) = await connectNow(tester);
    vpn().connection.complete(const Right('ok'));
    await settle(tester);
    expect(done(), isFalse);
    await tester.pump(const Duration(seconds: 6));
    expect(done(), isTrue);
    expect(router.popsToRoot, 0);

    vpn().set(VPNStatus.connected);
    await settle(tester);
    expect(router.popsToRoot, 1);
  });
}
