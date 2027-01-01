import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:lantern/core/common/app_theme.dart';
import 'package:lantern/core/models/app_setting.dart';
import 'package:lantern/core/models/user.dart';
import 'package:lantern/features/home/provider/app_setting_notifier.dart';
import 'package:lantern/features/home/provider/country_code_notifier.dart';
import 'package:lantern/features/home/provider/feature_flag_notifier.dart';
import 'package:lantern/features/home/provider/home_notifier.dart';
import 'package:lantern/features/setting/setting.dart';
import 'package:material_ui/material_ui.dart';

Future<void> _pumpProSettings(
  WidgetTester tester, {
  required bool loggedIn,
  required bool registered,
}) async {
  final user = UserResponseModel(
    legacyID: 1,
    legacyToken: 'token',
    success: true,
    emailConfirmed: true,
    legacyUserData: UserDataModel(
      email: registered ? 'pro@example.com' : '',
      userLevel: 'pro',
      unpassRegistered: registered,
    ),
  );
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        homeProvider.overrideWithBuild((_, _) => user),
        appSettingProvider.overrideWithValue(
          AppSetting(userLoggedIn: loggedIn),
        ),
        countryCodeProvider.overrideWithValue('US'),
        featureFlagProvider.overrideWithValue(const {}),
      ],
      child: ScreenUtilInit(
        designSize: const Size(393, 852),
        child: MaterialApp(theme: AppTheme.appTheme(), home: const Setting()),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  final signIn = find.byKey(const Key('setting.sign_in_tile'));
  final authorize = find.byKey(const Key('setting.authorize_device_tile'));

  testWidgets('signed-out registered Pro users can sign in again', (
    tester,
  ) async {
    await _pumpProSettings(tester, loggedIn: false, registered: true);
    expect(find.byKey(const Key('setting.account_tile')), findsOneWidget);
    expect(signIn, findsOneWidget);
    expect(authorize, findsNothing);
  });

  testWidgets('signed-in Pro users see neither sign-in option', (tester) async {
    await _pumpProSettings(tester, loggedIn: true, registered: true);
    expect(signIn, findsNothing);
    expect(authorize, findsNothing);
  });

  testWidgets('unregistered Pro users can still authorize a device', (
    tester,
  ) async {
    await _pumpProSettings(tester, loggedIn: false, registered: false);
    expect(signIn, findsOneWidget);
    expect(authorize, findsOneWidget);
  });
}
