import 'dart:async';

import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart' show Either, Left;
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:lantern/core/common/common.dart';
import 'package:lantern/core/models/lantern_status.dart';
import 'package:lantern/core/models/macos_extension_state.dart';
import 'package:lantern/core/widgets/oauth_login.dart';
import 'package:lantern/features/home/provider/country_code_notifier.dart';
import 'package:lantern/features/macos_extension/provider/macos_extension_notifier.dart';
import 'package:lantern/features/vpn/provider/vpn_notifier.dart';
import 'package:lantern/lantern/lantern_service.dart';
import 'package:lantern/lantern/lantern_service_notifier.dart';
import 'package:loader_overlay/loader_overlay.dart';
import 'package:material_ui/material_ui.dart';

class _Vpn extends VpnNotifier {
  @override
  VPNStatus build() => VPNStatus.disconnected;

  @override
  Future<Either<Failure, String>> startVPN({
    bool force = false,
    bool skipConflictCheck = false,
  }) async => Left(LocalNetworkDeniedFailure());
}

class _Service extends Fake implements LanternService {
  final statuses = StreamController<LanternStatus>.broadcast();
  final oauthRequests = <String>[];
  int settingsOpens = 0;
  Completer<void>? loginGate;

  @override
  Stream<LanternStatus> watchVPNStatus() => statuses.stream;

  @override
  Future<void> openAppSettings() async {
    settingsOpens++;
  }

  @override
  Future<Either<Failure, String>> getOAuthLoginUrl(String provider) async {
    oauthRequests.add(provider);
    await loginGate?.future;
    return Left(Failure(error: 'offline', localizedErrorMessage: 'offline'));
  }
}

void main() {
  group('desktop OAuth callback', () {
    final login = Uri.https('example.com', '/users/oauth2/google', {
      'deviceId': 'device+one',
      'returnTo': 'lantern://auth?flow=signin',
    }).toString();
    String nonce(String request) {
      final query = Uri.parse(request).queryParameters;
      expect(query['deviceId'], 'device+one');
      final callback = Uri.parse(query['returnTo']!);
      expect(callback.queryParameters['flow'], 'signin');
      return callback.queryParameters['app_state']!;
    }

    test('accepts a matching login or device-limit response', () async {
      for (final payload in [
        {'token': 'success'},
        {'token': 'limit', 'result': 'false', 'device[id]': 'Laptop'},
      ]) {
        final result = await openDesktopOAuth(
          login,
          (request) async => {...payload, 'app_state': nonce(request)},
        );
        expect(result, payload);
      }
    });

    test('drops tokens from a missing or stale callback state', () async {
      late String previous;
      final closed = await openDesktopOAuth(login, (request) async {
        previous = nonce(request);
        return null;
      });
      expect(closed, isNull);
      for (final state in [null, previous]) {
        final result = await openDesktopOAuth(login, (request) async {
          expect(nonce(request), isNot(previous));
          return {'token': 'wrong', 'app_state': state};
        });
        expect(result?['result'], 'false');
        expect(result, isNot(contains('token')));
      }
    });
  });

  Future<_Service> openSignIn(WidgetTester tester) async {
    final service = _Service();
    addTearDown(service.statuses.close);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          countryCodeProvider.overrideWithValue('IR'),
          vpnProvider.overrideWith(_Vpn.new),
          lanternServiceProvider.overrideWithValue(service),
          macosExtensionProvider.overrideWithValue(
            const MacOSExtensionState(SystemExtensionStatus.activated),
          ),
        ],
        child: ScreenUtilInit(
          designSize: mobileSize,
          child: GlobalLoaderOverlay(
            child: MaterialApp(
              theme: AppTheme.appTheme(),
              home: Scaffold(
                body: OAuthLogin(
                  methodType: SignUpMethodType.google,
                  onResult: (_) {},
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('continue_with_google'.i18n));
    await tester.pumpAndSettle();
    return service;
  }

  testWidgets(
    'opening Settings or dismissing the permission dialog does not start OAuth',
    (tester) async {
      final service = await openSignIn(tester);
      final turnOnVpn = find.text('turn_on_vpn'.i18n);
      await tester.tap(turnOnVpn);
      await tester.pumpAndSettle();
      await tester.tap(find.text('open_settings'.i18n));
      await tester.pumpAndSettle();
      await tester.pump(AppDialog.actionDelay);
      expect(service.settingsOpens, 1);
      expect(service.oauthRequests, isEmpty);

      await tester.tap(turnOnVpn);
      await tester.pumpAndSettle();
      await tester.tap(find.text('not_now'.i18n));
      await tester.pumpAndSettle();
      expect(turnOnVpn, findsOneWidget);
      expect(service.oauthRequests, isEmpty);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(turnOnVpn, findsNothing);
      expect(service.oauthRequests, isEmpty);
    },
  );

  testWidgets('choosing to continue without the VPN starts OAuth', (
    tester,
  ) async {
    final service = await openSignIn(tester);
    await tester.tap(find.text('continue_without_vpn'.i18n));
    await tester.pumpAndSettle();
    expect(service.oauthRequests, ['google']);
  });

  testWidgets('desktop sign-in blocks another attempt until it finishes', (
    tester,
  ) async {
    PlatformUtils.debugIsDesktop = true;
    addTearDown(() => PlatformUtils.debugIsDesktop = null);
    final service = await openSignIn(tester);
    final gate = service.loginGate = Completer<void>();
    await tester.tap(find.text('continue_without_vpn'.i18n));
    // The loading overlay animates until the login request resolves.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final button = find.descendant(
      of: find.byType(OAuthLogin),
      matching: find.byType(SecondaryButton),
    );
    expect(tester.widget<SecondaryButton>(button).enabled, isFalse);
    gate.complete();
    await tester.pumpAndSettle();
    expect(tester.widget<SecondaryButton>(button).enabled, isTrue);
    expect(service.oauthRequests, ['google']);
  });

  testWidgets('a connected VPN starts OAuth', (tester) async {
    final service = await openSignIn(tester);
    service.statuses.add(LanternStatus(status: VPNStatus.connected));
    await tester.pumpAndSettle();
    expect(service.oauthRequests, ['google']);
  });
}
