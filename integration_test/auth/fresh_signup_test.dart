import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:lantern/main.dart' as app;

import '../utils/app_robot.dart';
import '../utils/auth_robot.dart';
import 'auth_smoke_env.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('fresh install reaches payment through OTP sign-up', (tester) async {
    expect(hasAuthSmokeCredentials, isTrue);
    await app.main();
    final appRobot = AppRobot(tester);
    final auth = AuthRobot(tester, appRobot);
    await auth.ensureSignedOut();
    await auth.openSignUpEmailScreen();
    await auth.submitSignUpEmail(signUpSmokeEmail);
    await auth.waitForConfirmEmailScreen(email: signUpSmokeEmail);
    await auth.enterOtp(authSmokeWrongOtp);
    await auth.expectInvalidOtpErrorAndClear();
    await auth.enterOtp(authSmokeOtp);
    await auth.waitForPaymentMethodScreen();
    await appRobot.resetToRoot();
    expect(auth.isSignedIn, isFalse);
  });
}
