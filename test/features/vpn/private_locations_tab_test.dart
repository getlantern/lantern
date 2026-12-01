import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:fpdart/fpdart.dart' show Either, Left, Right;
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:lantern/core/common/common.dart';
import 'package:lantern/core/models/available_servers.dart';
import 'package:lantern/core/models/server_location.dart';
import 'package:lantern/features/helpers/models/helpers_view.dart';
import 'package:lantern/features/helpers/provider/helpers_notifier.dart';
import 'package:lantern/features/vpn/personal_proxies_section.dart';
import 'package:lantern/core/models/macos_extension_state.dart';
import 'package:lantern/core/router/router.dart';
import 'package:lantern/core/services/injection_container.dart';
import 'package:lantern/features/macos_extension/provider/macos_extension_notifier.dart';
import 'package:lantern/features/vpn/provider/available_servers_notifier.dart';
import 'package:lantern/features/vpn/provider/personal_proxy_status_notifier.dart';
import 'package:lantern/features/vpn/provider/vpn_notifier.dart';
import 'package:loader_overlay/loader_overlay.dart';
import 'package:lantern/features/vpn/provider/server_location_notifier.dart';
import 'package:lantern/features/vpn/server_selection.dart';
import 'package:lantern/lantern/lantern_service.dart';
import 'package:lantern/lantern/lantern_service_notifier.dart';

class _Helpers extends HelpersNotifier {
  _Helpers(this.initial);
  final HelpersState initial;
  int refreshes = 0;
  @override
  HelpersState build() => initial;
  @override
  Future<void> refreshIfUsed() async => refreshes++;
}

class _Status extends PersonalProxyStatusNotifier {
  int polls = 0;
  @override
  Map<String, PersonalProxyStatus>? build() => null;
  @override
  Future<void> poll() async => polls++;
}

class _Vpn extends VpnNotifier {
  _Vpn([this.status = VPNStatus.connected]);
  final VPNStatus status;
  final connects = <(ServerLocationType, String)>[];

  /// Runs while the connect is in flight, before it answers.
  Future<void> Function()? beforeReply;

  /// Answers a connect that checks for conflicts with another VPN's.
  bool conflict = false;
  bool localNetworkDenied = false;
  @override
  VPNStatus build() => status;
  @override
  Future<Either<Failure, String>> connectToServer(
    ServerLocationType location,
    String tag, {
    bool skipConflictCheck = false,
  }) async {
    connects.add((location, tag));
    if (localNetworkDenied) return Left(LocalNetworkDeniedFailure());
    if (conflict && !skipConflictCheck) return Left(VpnConflictFailure());
    await beforeReply?.call();
    return const Right('ok');
  }
}

class _Location extends ServerLocationNotifier {
  @override
  ServerLocation build() =>
      ServerLocation(serverName: '', serverType: ServerLocationType.auto.name);
  @override
  void updateServerLocation(ServerLocation entity) => state = entity;
  @override
  Future<void> switchToAuto() async =>
      state = state.copyWith(serverType: ServerLocationType.auto.name);
  @override
  Future<void> refreshAutoLocationIfNeeded() async {}
  @override
  // Saves, then reports the request retired, so the screen stays put and no
  // router is needed.
  Future<bool> saveOnceConnected(
    FutureOr<void> Function() save, {
    int? stopsSince,
  }) async {
    await save();
    return false;
  }
}

/// Answers the selected_server op with [selected], or fails when null.
/// [answers], when given, answers the reads in turn instead.
class _Service implements LanternService {
  _Service(this.selected, [this.answers]);
  final String? selected;
  final List<String?>? answers;
  int selectionReads = 0;
  int settingsOpens = 0;
  final ops = <String>[];

  /// When set, the first selection read waits for it before answering.
  Completer<void>? firstReadGate;

  @override
  Future<void> openAppSettings() async {
    settingsOpens++;
  }

  @override
  Future<Either<Failure, String>> helperCall(
    String op,
    Map<String, dynamic> args,
  ) async {
    ops.add(op);
    if (op != 'selected_server') return const Right('{"error":"internal"}');
    final tag = answers?[selectionReads] ?? (answers == null ? selected : null);
    final gate = selectionReads == 0 ? firstReadGate : null;
    selectionReads++;
    await gate?.future;
    return Right(tag == null ? '{"error":"unavailable"}' : '{"tag":"$tag"}');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _NoServers extends AvailableServersNotifier {
  @override
  Future<AvailableServers> build() async => AvailableServers([]);
}

late _Helpers _notifier;
late _Status _status;

Future<void> _pump(WidgetTester tester, List<HelperPairingView> helpers) async {
  _status = _Status();
  _notifier = _Helpers(
    HelpersState(
      viewLoaded: true,
      view: HelpersView(unlocked: true, helpers: helpers),
    ),
  );
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        availableServersProvider.overrideWith(_NoServers.new),
        helperInvitesAvailableProvider.overrideWithValue(false),
        helpersProvider.overrideWith(() => _notifier),
        personalProxyStatusProvider.overrideWith(() => _status),
        serverLocationProvider.overrideWithValue(
          ServerLocation(
            serverName: '',
            serverType: ServerLocationType.auto.name,
          ),
        ),
      ],
      child: ScreenUtilInit(
        designSize: const Size(393, 852),
        child: MaterialApp(
          theme: AppTheme.appTheme(),
          home: const Scaffold(body: PrivateServerLocationListView()),
        ),
      ),
    ),
  );
  await tester.pump();
}

ProviderContainer _selectionContainer(
  _Vpn vpn,
  _Location location, [
  _Service? service,
]) => ProviderContainer(
  overrides: [
    lanternServiceProvider.overrideWithValue(
      service ?? _Service('personal-proxy:helper-0123456789ab'),
    ),
    availableServersProvider.overrideWith(_NoServers.new),
    helperInvitesAvailableProvider.overrideWithValue(false),
    helpersProvider.overrideWith(
      () => _Helpers(
        const HelpersState(
          viewLoaded: true,
          view: HelpersView(
            unlocked: true,
            helpers: [
              HelperPairingView(
                pairingId: 'p1',
                name: 'Sara',
                online: true,
                outboundTag: 'helper-0123456789ab',
              ),
            ],
          ),
        ),
      ),
    ),
    personalProxyStatusProvider.overrideWith(_Status.new),
    vpnProvider.overrideWith(() => vpn),
    serverLocationProvider.overrideWith(() => location),
    macosExtensionProvider.overrideWithValue(
      const MacOSExtensionState(SystemExtensionStatus.activated),
    ),
  ],
);

/// Pops through [navigator], as the app's router pops the conflict dialog.
class _DialogRouter extends AppRouter {
  _DialogRouter(this.navigator);
  final GlobalKey<NavigatorState> navigator;

  @override
  Future<bool> maybePop<T extends Object?>([T? result]) =>
      navigator.currentState!.maybePop(result);
}

/// Starts [connectPersonalProxy] from a blank screen and returns whether its
/// future has completed.
Future<bool Function()> _connectNow(
  WidgetTester tester,
  ProviderContainer container,
) async {
  final navigator = GlobalKey<NavigatorState>();
  sl.registerSingleton<AppRouter>(_DialogRouter(navigator));
  late BuildContext context;
  late WidgetRef ref;
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: ScreenUtilInit(
        designSize: const Size(393, 852),
        child: GlobalLoaderOverlay(
          child: MaterialApp(
            navigatorKey: navigator,
            theme: AppTheme.appTheme(),
            home: Scaffold(
              body: Consumer(
                builder: (c, r, _) {
                  context = c;
                  ref = r;
                  return const SizedBox.shrink();
                },
              ),
            ),
          ),
        ),
      ),
    ),
  );
  var done = false;
  unawaited(
    connectPersonalProxy(
      context,
      ref,
      friendTag: 'helper-0123456789ab',
    ).then((_) => done = true),
  );
  await tester.pumpAndSettle();
  return () => done;
}

Future<void> _pumpSelection(
  WidgetTester tester,
  ProviderContainer container,
) async {
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: ScreenUtilInit(
        designSize: const Size(393, 852),
        child: GlobalLoaderOverlay(
          child: MaterialApp(
            theme: AppTheme.appTheme(),
            home: const Scaffold(body: PrivateServerLocationListView()),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('personal proxies alone fill the Private Locations tab', (
    tester,
  ) async {
    await _pump(tester, const [
      HelperPairingView(pairingId: 'p1', name: 'Ali', online: true),
    ]);
    expect(find.byType(PersonalProxiesSection), findsOneWidget);
    expect(
      find.byKey(const Key('server_selection.personal_proxy.p1')),
      findsOneWidget,
    );
    expect(find.text('no_private_server_setup_yet'.i18n), findsNothing);
  });

  testWidgets('the empty state shows without servers or personal proxies', (
    tester,
  ) async {
    await _pump(tester, const []);
    expect(find.text('no_private_server_setup_yet'.i18n), findsOneWidget);
    expect(find.byType(PersonalProxiesSection), findsNothing);
  });

  testWidgets('helper presence refreshes on the interval only while resumed', (
    tester,
  ) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    addTearDown(
      () => tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.resumed,
      ),
    );
    await _pump(tester, const [HelperPairingView(pairingId: 'p1')]);
    expect(_notifier.refreshes, 0);
    await tester.pump(personalProxiesRefreshInterval);
    expect(_notifier.refreshes, 1);
    await tester.pump(personalProxiesRefreshInterval);
    expect(_notifier.refreshes, 2);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(personalProxiesRefreshInterval * 3);
    expect(_notifier.refreshes, 2);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(personalProxiesRefreshInterval);
    expect(_notifier.refreshes, 3);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(personalProxiesRefreshInterval);
    expect(_notifier.refreshes, 3);
  });

  testWidgets('no refresh timer without personal proxies', (tester) async {
    await _pump(tester, const []);
    await tester.pump(personalProxiesRefreshInterval * 2);
    expect(_notifier.refreshes, 0);
  });

  testWidgets("radiance's friend status is read on opening and on its "
      'interval, only while the tab shows friends and the app is resumed', (
    tester,
  ) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    addTearDown(
      () => tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.resumed,
      ),
    );
    await _pump(tester, const [HelperPairingView(pairingId: 'p1')]);
    expect(_status.polls, 1, reason: 'read once on opening');
    await tester.pump(personalProxyStatusInterval);
    expect(_status.polls, 2);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(personalProxyStatusInterval * 3);
    expect(_status.polls, 2);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(personalProxyStatusInterval);
    expect(_status.polls, 3);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(personalProxyStatusInterval * 3);
    expect(_status.polls, 3, reason: 'closing the list stops the poll');
  });

  testWidgets('no status poll without personal proxies', (tester) async {
    await _pump(tester, const []);
    await tester.pump(personalProxyStatusInterval * 3);
    expect(_status.polls, 0);
  });

  testWidgets('opening the tab with the VPN off reads no status and does '
      'not change a provider during build', (tester) async {
    HelpersNotifier.debugBuildEnabled = true;
    addTearDown(() => HelpersNotifier.debugBuildEnabled = null);
    final service = _Service(null);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          lanternServiceProvider.overrideWithValue(service),
          availableServersProvider.overrideWith(_NoServers.new),
          helperInvitesAvailableProvider.overrideWithValue(false),
          helpersProvider.overrideWith(
            () => _Helpers(
              const HelpersState(
                viewLoaded: true,
                view: HelpersView(
                  unlocked: true,
                  helpers: [HelperPairingView(pairingId: 'p1', online: true)],
                ),
              ),
            ),
          ),
          vpnProvider.overrideWith(() => _Vpn(VPNStatus.disconnected)),
          serverLocationProvider.overrideWithValue(
            ServerLocation(
              serverName: '',
              serverType: ServerLocationType.auto.name,
            ),
          ),
        ],
        child: ScreenUtilInit(
          designSize: const Size(393, 852),
          child: MaterialApp(
            theme: AppTheme.appTheme(),
            home: const Scaffold(body: PrivateServerLocationListView()),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(personalProxyStatusInterval);
    expect(tester.takeException(), isNull);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(PrivateServerLocationListView)),
    );
    expect(container.read(personalProxyStatusProvider), isNull);
    expect(service.ops, isNot(contains('personal_proxy_status')));
    await tester.pumpWidget(const SizedBox());
  });

  // The connect is faked, so only the screen's save reads radiance's
  // selection, plus whatever the event in flight triggers.
  for (final (name, selected, duringConnect, want) in [
    (
      'a fallback during a pending connect ends on the group',
      'personal-proxies',
      (_Location l) => l.syncSelection(),
      'personal-proxies',
    ),
    (
      'a location metadata event while selecting a friend ends on the friend',
      'personal-proxy:helper-0123456789ab',
      (_Location l) async {
        // What a server-location event does while still on auto.
        l.updateServerLocation(
          ServerLocation(
            serverName: '',
            serverType: ServerLocationType.auto.name,
            city: 'Berlin',
          ),
        );
        await l.syncSelection();
      },
      'personal-proxy:helper-0123456789ab',
    ),
    (
      'a failed read leaves the friend asked for',
      null,
      null,
      'personal-proxy:helper-0123456789ab',
    ),
  ]) {
    testWidgets(name, (tester) async {
      await sl.reset();
      final vpn = _Vpn();
      final location = _Location();
      final service = _Service(selected);
      final container = _selectionContainer(vpn, location, service);
      addTearDown(container.dispose);
      await _pumpSelection(tester, container);
      if (duringConnect != null) {
        vpn.beforeReply = () => duringConnect(location);
      }
      await tester.tap(
        find.byKey(const Key('server_selection.personal_proxy.p1')),
      );
      await tester.pump();
      await tester.pump();
      final shown = container.read(serverLocationProvider);
      expect(shown.serverName, want);
      expect(shown.serverType, ServerLocationType.personalProxy.name);
    });
  }

  testWidgets('a read started before the tap does not stop the save of the '
      'friend asked for', (tester) async {
    await sl.reset();
    final vpn = _Vpn();
    final location = _Location();
    // A read already in flight at the tap answers with the old selection
    // during the connect; the read after the connect fails.
    final service = _Service(null, ['auto', null])
      ..firstReadGate = Completer<void>();
    final container = _selectionContainer(vpn, location, service);
    addTearDown(container.dispose);
    await _pumpSelection(tester, container);
    final early = location.syncSelection();
    vpn.beforeReply = () async {
      service.firstReadGate!.complete();
      await early;
    };
    await tester.tap(
      find.byKey(const Key('server_selection.personal_proxy.p1')),
    );
    await tester.pump();
    await tester.pump();
    expect(service.selectionReads, 2);
    expect(
      container.read(serverLocationProvider).personalProxyFriendTag,
      'helper-0123456789ab',
    );
  });

  testWidgets('a fallback read during the connect stays shown when the read '
      'after it fails', (tester) async {
    await sl.reset();
    final vpn = _Vpn();
    final location = _Location();
    // The read on radiance's selection-changed event during the connect
    // finds the group; the read after the connect fails.
    final service = _Service(null, ['personal-proxies', null]);
    final container = _selectionContainer(vpn, location, service);
    addTearDown(container.dispose);
    await _pumpSelection(tester, container);
    vpn.beforeReply = location.syncSelection;
    await tester.tap(
      find.byKey(const Key('server_selection.personal_proxy.p1')),
    );
    await tester.pump();
    await tester.pump();
    expect(service.selectionReads, 2);
    final shown = container.read(serverLocationProvider);
    expect(shown.serverName, 'personal-proxies');
    expect(shown.personalProxyFriendTag, isNull);
  });

  testWidgets('selecting a friend connects by their selection tag and '
      'saves them as the location', (tester) async {
    await sl.reset();
    final vpn = _Vpn();
    final location = _Location();
    final container = _selectionContainer(vpn, location);
    addTearDown(container.dispose);
    await _pumpSelection(tester, container);
    await tester.tap(
      find.byKey(const Key('server_selection.personal_proxy.p1')),
    );
    await tester.pump();
    await tester.pump();
    expect(vpn.connects, [
      (ServerLocationType.personalProxy, 'personal-proxy:helper-0123456789ab'),
    ]);
    final saved = container.read(serverLocationProvider);
    expect(saved.personalProxyFriendTag, 'helper-0123456789ab');
    expect(saved.countryCode, isEmpty);
  });
  testWidgets('Connect Now on a VPN conflict settles only once Connect '
      'Anyway has been chosen and its retry has settled', (tester) async {
    await sl.reset();
    final vpn = _Vpn()..conflict = true;
    final container = _selectionContainer(vpn, _Location());
    addTearDown(container.dispose);
    final done = await _connectNow(tester, container);
    expect(find.text('vpn_conflict_connect_anyway'.i18n), findsOneWidget);
    expect(done(), isFalse);
    final retry = Completer<void>();
    vpn.beforeReply = () => retry.future;
    await tester.tap(find.text('vpn_conflict_connect_anyway'.i18n));
    // The loading overlay spins while the retry is in flight.
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('vpn_conflict_connect_anyway'.i18n), findsNothing);
    expect(vpn.connects, hasLength(2));
    expect(done(), isFalse);
    retry.complete();
    await tester.pumpAndSettle();
    expect(done(), isTrue);
  });

  testWidgets('Connect Now on a VPN conflict settles when the user declines', (
    tester,
  ) async {
    await sl.reset();
    final vpn = _Vpn()..conflict = true;
    final container = _selectionContainer(vpn, _Location());
    addTearDown(container.dispose);
    final done = await _connectNow(tester, container);
    expect(done(), isFalse);
    await tester.tap(find.text('vpn_conflict_dismiss'.i18n));
    await tester.pumpAndSettle();
    expect(done(), isTrue);
    expect(vpn.connects, hasLength(1));
  });

  testWidgets('accepting a VPN conflict still checks local network access', (
    tester,
  ) async {
    await sl.reset();
    final vpn = _Vpn(VPNStatus.disconnected)..conflict = true;
    final container = _selectionContainer(vpn, _Location());
    addTearDown(container.dispose);
    final done = await _connectNow(tester, container);

    vpn.localNetworkDenied = true;
    await tester.tap(find.text('vpn_conflict_connect_anyway'.i18n));
    await tester.pumpAndSettle();
    expect(find.text('local_network_denied_title'.i18n), findsOneWidget);
    await tester.tap(find.text('not_now'.i18n));
    await tester.pumpAndSettle();
    expect(done(), isTrue);
    expect(vpn.connects, hasLength(2));
    expect(
      container.read(serverLocationProvider).personalProxyFriendTag,
      isNull,
    );
  });

  testWidgets(
    'selecting a server requires a fresh attempt after permission is granted',
    (tester) async {
      await sl.reset();
      final vpn = _Vpn(VPNStatus.disconnected)..localNetworkDenied = true;
      final container = _selectionContainer(vpn, _Location());
      addTearDown(container.dispose);
      await _pumpSelection(tester, container);
      final friend = find.byKey(
        const Key('server_selection.personal_proxy.p1'),
      );
      await tester.tap(friend);
      await tester.pumpAndSettle();

      expect(find.text('local_network_denied_title'.i18n), findsOneWidget);
      expect(find.text('vpn_conflict_connect_anyway'.i18n), findsNothing);
      await tester.tap(find.text('not_now'.i18n));
      await tester.pumpAndSettle();
      expect(vpn.connects, hasLength(1));
      expect(
        container.read(serverLocationProvider).personalProxyFriendTag,
        isNull,
      );

      vpn.localNetworkDenied = false;
      await tester.tap(friend);
      await tester.pumpAndSettle();
      expect(vpn.connects, hasLength(2));
      expect(
        container.read(serverLocationProvider).personalProxyFriendTag,
        'helper-0123456789ab',
      );
    },
  );

  testWidgets('Open Settings leaves the VPN disconnected', (tester) async {
    await sl.reset();
    final vpn = _Vpn(VPNStatus.disconnected)..localNetworkDenied = true;
    final service = _Service(null);
    final container = _selectionContainer(vpn, _Location(), service);
    addTearDown(container.dispose);
    final done = await _connectNow(tester, container);

    await tester.tap(find.text('open_settings'.i18n));
    await tester.pumpAndSettle();
    await tester.pump(AppDialog.actionDelay);
    expect(service.settingsOpens, 1);
    expect(vpn.connects, hasLength(1));
    expect(done(), isTrue);
  });

  testWidgets('a VPN conflict cannot retry after its screen is removed', (
    tester,
  ) async {
    await sl.reset();
    final vpn = _Vpn()..conflict = true;
    final container = _selectionContainer(vpn, _Location());
    addTearDown(container.dispose);
    final done = await _connectNow(tester, container);

    final origin = tester.element(find.byType(Scaffold));
    Navigator.of(origin).replace(
      oldRoute: ModalRoute.of(origin)!,
      newRoute: MaterialPageRoute<void>(builder: (_) => const SizedBox()),
    );
    await tester.pumpAndSettle();
    expect(origin.mounted, isFalse);
    await tester.tap(find.text('vpn_conflict_connect_anyway'.i18n));
    await tester.pumpAndSettle();
    expect(done(), isTrue);
    expect(vpn.connects, hasLength(1));
    expect(tester.takeException(), isNull);
  });
}
