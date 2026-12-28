import 'dart:async';

import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart' show Either, Left, Right;
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:lantern/core/common/common.dart';
import 'package:lantern/core/models/available_servers.dart';
import 'package:lantern/core/models/macos_extension_state.dart';
import 'package:lantern/core/models/server_location.dart';
import 'package:lantern/core/router/router.dart' show AppRouter;
import 'package:lantern/core/services/injection_container.dart' show sl;
import 'package:lantern/features/macos_extension/provider/macos_extension_notifier.dart';
import 'package:lantern/features/vpn/pinned_server_warning.dart';
import 'package:lantern/features/vpn/provider/available_servers_notifier.dart';
import 'package:lantern/features/vpn/provider/server_location_notifier.dart';
import 'package:lantern/features/vpn/provider/vpn_notifier.dart';
import 'package:loader_overlay/loader_overlay.dart';
import 'package:material_ui/material_ui.dart';

class _Vpn extends VpnNotifier {
  _Vpn(this.initial);
  final VPNStatus initial;
  final starts = <({bool force, bool skipConflictCheck})>[];
  Future<Either<Failure, String>> Function(bool)? respond;

  @override
  VPNStatus build() => initial;

  @override
  Future<Either<Failure, String>> startVPN({
    bool force = false,
    bool skipConflictCheck = false,
  }) async {
    starts.add((force: force, skipConflictCheck: skipConflictCheck));
    return respond == null
        ? const Right('ok')
        : await respond!(skipConflictCheck);
  }
}

class _Location extends ServerLocationNotifier {
  _Location(this.initial);
  final ServerLocation initial;

  @override
  ServerLocation build() => initial;

  @override
  Future<void> switchToAuto() async => state = initialServerLocation();
}

class _DialogRouter extends AppRouter {
  @override
  Future<bool> maybePop<T extends Object?>([T? result]) =>
      navigatorKey.currentState!.maybePop(result);
}

class _Servers extends AvailableServersNotifier {
  _Servers(this.current);
  AvailableServers current;
  int fetches = 0;

  @override
  Future<AvailableServers> build() async => current;

  @override
  Future<void> forceFetchAvailableServers() async {
    fetches++;
    state = AsyncData(current);
  }
}

Server _server({int delay = 0, int failures = 0}) => Server(
  tag: 'hk-1',
  type: 'samizdat',
  isLantern: true,
  location: GeoLocation(
    country: 'Hong Kong',
    countryCode: 'HK',
    city: 'Hong Kong',
    latitude: 0,
    longitude: 0,
  ),
  selectionHistory: SelectionHistory(
    lastSuccessDelayMs: delay,
    consecutiveFailures: failures,
  ),
);

late _Servers _servers;
late _Vpn _vpn;

Future<void> _pump(
  WidgetTester tester, {
  required Server server,
  VPNStatus status = VPNStatus.connected,
  bool pinned = true,
  GlobalKey<NavigatorState>? navigatorKey,
}) async {
  _servers = _Servers(AvailableServers([server]));
  _vpn = _Vpn(status);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        availableServersProvider.overrideWith(() => _servers),
        vpnProvider.overrideWith(() => _vpn),
        macosExtensionProvider.overrideWithValue(
          const MacOSExtensionState(SystemExtensionStatus.activated),
        ),
        serverLocationProvider.overrideWith(
          () => _Location(
            pinned
                ? ServerLocation.fromServer(server: server)
                : ServerLocation(
                    serverName: '',
                    serverType: ServerLocationType.auto.name,
                  ),
          ),
        ),
      ],
      child: ScreenUtilInit(
        designSize: const Size(393, 852),
        child: GlobalLoaderOverlay(
          child: MaterialApp(
            navigatorKey: navigatorKey,
            theme: AppTheme.appTheme(),
            home: const Scaffold(body: PinnedServerWarning()),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

final _warning = find.byKey(const Key('home.pinned_server_unreachable'));
final _useSmart = find.byKey(const Key('home.use_smart_location'));

void main() {
  setUpAll(Localization.loadTranslations);

  testWidgets('warns while connected through an unreachable pinned server', (
    tester,
  ) async {
    await _pump(tester, server: _server(failures: 3));
    expect(_warning, findsOneWidget);
    expect(_useSmart, findsOneWidget);
    expect(_vpn.starts, isEmpty);
    expect(
      find.text(
        'pinned_server_unreachable'.i18n.fill(['Hong Kong - Hong Kong']),
      ),
      findsOneWidget,
    );
  });

  testWidgets('two taps start one Smart Location switch and clear the warning '
      'after it succeeds', (tester) async {
    await _pump(tester, server: _server(failures: 3));
    final pending = Completer<Either<Failure, String>>();
    _vpn.respond = (_) => pending.future;
    await tester.tap(_useSmart);
    await tester.tap(_useSmart);
    await tester.pump();
    expect(_vpn.starts, [(force: true, skipConflictCheck: false)]);
    expect(_warning, findsOneWidget);
    pending.complete(const Right('ok'));
    await tester.pumpAndSettle();
    expect(_warning, findsNothing);
  });

  testWidgets('failed switch leaves the pin in place and allows a retry', (
    tester,
  ) async {
    await _pump(tester, server: _server(failures: 3));
    _vpn.respond = (_) async => Left(
      Failure(error: 'offline', localizedErrorMessage: 'Network unavailable'),
    );
    await tester.tap(_useSmart);
    await tester.pumpAndSettle();
    expect(_warning, findsOneWidget);
    expect(find.text('Network unavailable'), findsOneWidget);
    _vpn.respond = null;
    await tester.tap(_useSmart);
    await tester.pumpAndSettle();
    expect(_vpn.starts, hasLength(2));
    expect(_warning, findsNothing);
  });

  testWidgets('a VPN conflict switches only after explicit confirmation', (
    tester,
  ) async {
    final router = _DialogRouter();
    sl.registerSingleton<AppRouter>(router);
    addTearDown(() => sl.unregister<AppRouter>());
    await _pump(
      tester,
      server: _server(failures: 3),
      navigatorKey: router.navigatorKey,
    );
    _vpn.respond = (skip) async =>
        skip ? const Right('ok') : Left(VpnConflictFailure());
    await tester.tap(_useSmart);
    await tester.pumpAndSettle();
    await tester.tap(find.text('vpn_conflict_dismiss'.i18n));
    await tester.pumpAndSettle();
    expect(_vpn.starts, [(force: true, skipConflictCheck: false)]);
    expect(_warning, findsOneWidget);
    await tester.tap(_useSmart);
    await tester.pumpAndSettle();
    await tester.tap(find.text('vpn_conflict_connect_anyway'.i18n));
    await tester.pumpAndSettle();
    expect(_vpn.starts, [
      (force: true, skipConflictCheck: false),
      (force: true, skipConflictCheck: false),
      (force: true, skipConflictCheck: true),
    ]);
    expect(_warning, findsNothing);
  });

  testWidgets('stays quiet for a healthy pinned server', (tester) async {
    await _pump(tester, server: _server(delay: 90));
    expect(_warning, findsNothing);
  });

  testWidgets('stays quiet on a transient failure', (tester) async {
    await _pump(tester, server: _server(delay: 90, failures: 2));
    expect(_warning, findsNothing);
  });

  testWidgets('stays quiet when disconnected', (tester) async {
    await _pump(
      tester,
      server: _server(failures: 3),
      status: VPNStatus.disconnected,
    );
    expect(_warning, findsNothing);
    await tester.pump(pinnedServerRefreshInterval);
    expect(_servers.fetches, 0);
  });

  testWidgets('stays quiet on Smart Location', (tester) async {
    await _pump(tester, server: _server(failures: 3), pinned: false);
    expect(_warning, findsNothing);
    await tester.pump(pinnedServerRefreshInterval);
    expect(_servers.fetches, 0);
  });

  testWidgets('reloads probe results while pinned, and picks up a server '
      'that turns unreachable', (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await _pump(tester, server: _server(delay: 90));
    expect(_warning, findsNothing);

    _servers.current = AvailableServers([_server(delay: 90, failures: 3)]);
    await tester.pump(pinnedServerRefreshInterval);
    await tester.pump();
    expect(_servers.fetches, 1);
    expect(_warning, findsOneWidget);

    _servers.current = AvailableServers([_server(delay: 90)]);
    await tester.pump(pinnedServerRefreshInterval);
    await tester.pump();
    expect(_warning, findsNothing);
  });

  testWidgets('skips reloads while the app is in the background', (
    tester,
  ) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await _pump(tester, server: _server(delay: 90));
    await tester.pump(pinnedServerRefreshInterval);
    expect(_servers.fetches, 0);
  });
}
