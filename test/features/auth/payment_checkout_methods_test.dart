import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_svg/svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart' show ProviderScope;
import 'package:lantern/core/common/app_theme.dart';
import 'package:lantern/core/localization/i18n.dart';
import 'package:lantern/core/models/plan_data.dart';
import 'package:lantern/features/auth/choose_payment_method.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  setUpAll(Localization.loadTranslations);

  // A 358px checkout leaves 284px for the title in the Linux smoke.
  for (final width in [358.0, 292.0]) {
    testWidgets('payment labels and logos fit a ${width}px checkout', (
      tester,
    ) async {
      final card = Android(
        method: 'credit-card',
        providers: Provider(
          name: 'stripe',
          supportSubscription: false,
          icons: [
            for (final name in [
              'visa',
              'mastercard',
              'unionpay',
              'alipay',
              'wechatpay',
            ])
              'https://example.com/$name.svg',
          ],
        ),
      );
      await tester.pumpWidget(
        ProviderScope(
          child: ScreenUtilInit(
            designSize: const Size(390, 844),
            child: MaterialApp(
              theme: AppTheme.appTheme(),
              home: Scaffold(
                body: SizedBox(
                  width: width,
                  child: PaymentCheckoutMethods(
                    providers: [card],
                    userPlan: Plan(
                      id: '1y-usd-10',
                      description: '1 year',
                      usdPrice: 4800,
                      price: {'usd': 4800},
                      expectedMonthlyPrice: {'usd': 400},
                    ),
                    isSubmitting: false,
                    onSubscribe: (_) {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text(card.label), findsOneWidget);
      expect(
        find.byType(SvgPicture),
        findsNWidgets(card.providers.icons.length),
      );
      expect(find.byKey(const Key('payment.checkout.stripe')), findsOneWidget);
    });
  }
}
