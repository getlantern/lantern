import 'dart:async';

import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart' show Either, Left, Right;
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
    bool skipLocalNetworkCheck = false,
  }) async {
    if (!skipLocalNetworkCheck) return Left(LocalNetworkDeniedFailure());
    if (!skipConflictCheck) return Left(VpnConflictFailure());
    return const Right('ok');
  }
}

class _Service extends Fake implements LanternService {
  final statuses = StreamController<LanternStatus>.broadcast();
  final oauthRequests = <String>[];
  int settingsOpens = 0;

  @override
  Stream<LanternStatus> watchVPNStatus() => statuses.stream;

  @override
  Future<void> openAppSettings() async {
    settingsOpens++;
  }

  @override
  Future<Either<Failure, String>> getOAuthLoginUrl(String provider) async {
    oauthRequests.add(provider);
    return Left(Failure(error: 'offline', localizedErrorMessage: 'offline'));
  }
}

void main() {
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
    'opening Settings or dismissing VPN warnings does not start OAuth',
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
      await tester.tap(find.text('vpn_conflict_connect_anyway'.i18n));
      await tester.pumpAndSettle();
      await tester.tap(find.text('vpn_conflict_dismiss'.i18n));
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

  testWidgets('a connected VPN starts OAuth', (tester) async {
    final service = await openSignIn(tester);
    service.statuses.add(LanternStatus(status: VPNStatus.connected));
    await tester.pumpAndSettle();
    expect(service.oauthRequests, ['google']);
  });
}
