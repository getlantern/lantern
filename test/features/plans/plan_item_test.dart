import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:i18n_extension/i18n_extension.dart' show Translations;
import 'package:lantern/core/common/app_theme.dart';
import 'package:lantern/core/localization/i18n.dart';
import 'package:lantern/core/models/plan_data.dart';
import 'package:lantern/core/services/app_purchase.dart';
import 'package:lantern/core/services/injection_container.dart' show sl;
import 'package:lantern/features/plans/plan_item.dart';
import 'package:lantern/features/plans/plans_list.dart';
import 'package:lantern/features/plans/provider/plans_notifier.dart';
import 'package:material_ui/material_ui.dart';

Plan _yearly({bool discounted = false}) => Plan(
  id: '1y-usd-10',
  description: 'one year plan',
  usdPrice: 4799,
  price: {'usd': 4799},
  expectedMonthlyPrice: {'usd': 400},
  bestValue: true,
  originalPrice: discounted ? {'usd': 5999} : null,
);

class _Purchases extends Fake implements AppPurchase {
  @override
  final ValueNotifier<int> storePricesVersion = ValueNotifier(0);

  StoreCommitment? yearlyCommitment;

  @override
  StoreCommitment? storeCommitmentFor(String planId) =>
      planId.startsWith('1y') ? yearlyCommitment : null;
}

class _Plans extends PlansNotifier {
  _Plans(this.data);
  final PlansData data;

  @override
  Future<PlansData> build() async => data;
}

void main() {
  setUpAll(() async {
    final previousTranslations = Localization.translations;
    final previousLocale = Localization.defaultLocale;
    addTearDown(() {
      Localization.translations = previousTranslations;
      Localization.defaultLocale = previousLocale;
    });
    Localization.translations = Translations.byLocale('en-US');
    Localization.defaultLocale = 'en_US';
    await Localization.loadTranslations();
  });

  Future<void> pump(WidgetTester tester, Plan plan, {int discountPct = 0}) {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    return tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.appTheme(),
        home: Scaffold(
          body: PlanItem(
            plan: plan,
            planSelected: true,
            discountPct: discountPct,
            onPressed: (_) {},
          ),
        ),
      ),
    );
  }

  testWidgets('a plain card shows the monthly line and Best Value', (
    tester,
  ) async {
    await pump(tester, _yearly());

    expect(tester.takeException(), isNull);
    expect(find.text('Best Value!'), findsOneWidget);
    // The badge sits centered over the card.
    expect(
      tester.getCenter(find.text('Best Value!')).dx,
      moreOrLessEquals(tester.getCenter(find.byType(PlanItem)).dx, epsilon: 1),
    );
    expect(find.textContaining('/month'), findsOneWidget);
    expect(find.text('Introductory Offer'), findsNothing);
  });

  testWidgets('an affiliate card keeps its strikethrough and no badge', (
    tester,
  ) async {
    await pump(tester, _yearly(discounted: true), discountPct: 15);

    expect(tester.takeException(), isNull);
    final original = tester.widget<Text>(find.textContaining('59.99'));
    expect(original.style!.decoration, TextDecoration.lineThrough);
    expect(find.textContaining('/month'), findsOneWidget);
    expect(find.byKey(const Key('plans.item.badge')), findsNothing);
  });

  testWidgets('the monthly line uses the active locale', (tester) async {
    final locale = Localization.defaultLocale;
    Localization.defaultLocale = 'ru';
    addTearDown(() => Localization.defaultLocale = locale);
    await pump(tester, _yearly());
    expect(find.textContaining('/мес.'), findsOneWidget);
  });

  testWidgets('small screens can scroll to a second card at large text sizes', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final purchases = _Purchases();
    sl.registerSingleton<AppPurchase>(purchases);
    addTearDown(() => sl.unregister<AppPurchase>());
    final plans = PlansData(
      providers: Providers(android: [], desktop: []),
      plans: [_yearly(), _yearly()..id = '1m-usd-10'],
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [plansProvider.overrideWith(() => _Plans(plans))],
        child: MaterialApp(
          theme: AppTheme.appTheme(),
          home: MediaQuery(
            data: MediaQueryData(
              size: const Size(320, 600),
              textScaler: TextScaler.linear(1.5),
            ),
            child: Scaffold(body: PlansListView(data: plans)),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.drag(
      find.byKey(const Key('plans.list')),
      const Offset(-280, 0),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('plans.item.1m-usd-10')).hitTestable(),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('the commitment card is shown and picked only where sold', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final purchases = _Purchases();
    sl.registerSingleton<AppPurchase>(purchases);
    addTearDown(() => sl.unregister<AppPurchase>());
    final plans = PlansData(
      providers: Providers(android: [], desktop: []),
      plans: [_yearly(), _yearly()..id = '1m-usd-10'],
    );
    late PlansNotifier notifier;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [plansProvider.overrideWith(() => notifier = _Plans(plans))],
        child: MaterialApp(
          theme: AppTheme.appTheme(),
          // As on the paywall, a watcher keeps the notifier alive.
          home: Consumer(
            builder: (context, ref, _) {
              ref.watch(plansProvider);
              return Scaffold(body: PlansListView(data: plans));
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    const card = Key('plans.item.1y-usd-10.commitment');
    expect(find.byKey(card), findsNothing);

    purchases.yearlyCommitment = (
      monthly: 'AED 19.99',
      monthlyAmount: 19.99,
      total: 'AED 239.88',
      payments: 12,
    );
    purchases.storePricesVersion.value++;
    await tester.pumpAndSettle();
    expect(find.text('Yearly'), findsOneWidget);
    expect(find.text('Paid up front'), findsOneWidget);
    expect(find.text('Monthly'), findsNWidgets(2));
    expect(find.text('12-month commitment'), findsOneWidget);
    expect(find.text('Cancel anytime'), findsOneWidget);
    expect(find.text('AED 19.99/month'), findsOneWidget);
    expect(find.text('AED 239.88 total'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(card),
        matching: find.byKey(const Key('plans.item.badge')),
      ),
      findsNothing,
    );
    expect(notifier.commitmentSelected, isFalse);

    await tester.tap(find.byKey(card));
    await tester.pumpAndSettle();
    expect(notifier.userSelectedPlan!.id, '1y-usd-10');
    expect(notifier.commitmentSelected, isTrue);

    // A code swaps the SKUs and the store stops selling the plan.
    purchases.yearlyCommitment = null;
    purchases.storePricesVersion.value++;
    await tester.pumpAndSettle();
    expect(find.byKey(card), findsNothing);
    expect(find.text('Paid up front'), findsNothing);
    expect(notifier.commitmentSelected, isFalse);
    expect(tester.takeException(), isNull);
  });
}
