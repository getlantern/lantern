import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_android/billing_client_wrappers.dart';
import 'package:in_app_purchase_android/in_app_purchase_android.dart';
import 'package:lantern/core/services/app_purchase.dart';
import 'package:lantern/core/services/purchase/pending_purchase_store.dart';

PricingPhaseWrapper _phase(
  int micros, {
  String period = 'P1Y',
  int cycles = 0,
  RecurrenceMode mode = RecurrenceMode.infiniteRecurring,
}) => PricingPhaseWrapper(
  billingCycleCount: cycles,
  billingPeriod: period,
  formattedPrice: '\$${(micros / 1000000).toStringAsFixed(2)}',
  priceAmountMicros: micros,
  priceCurrencyCode: 'USD',
  recurrenceMode: mode,
);

/// A Play offer: a discounted first phase followed by the base price.
SubscriptionOfferDetailsWrapper _offer(
  String id,
  List<String> tags,
  int micros, {
  int base = 47990000,
  String period = 'P1Y',
  int cycles = 1,
}) => SubscriptionOfferDetailsWrapper(
  basePlanId: 'plan',
  offerId: id,
  offerTags: tags,
  offerIdToken: 'token-$id',
  pricingPhases: [
    _phase(
      micros,
      period: period,
      cycles: cycles,
      mode: RecurrenceMode.finiteRecurring,
    ),
    _phase(base, period: period),
  ],
);

SubscriptionOfferDetailsWrapper _basePlan(
  int micros, {
  String period = 'P1Y',
  String basePlanId = 'plan',
  List<String> tags = const [],
}) => SubscriptionOfferDetailsWrapper(
  basePlanId: basePlanId,
  offerTags: tags,
  offerIdToken: 'token-base',
  pricingPhases: [_phase(micros, period: period)],
);

/// One [ProductDetails] per entry of [offers], in Play's order.
List<ProductDetails> _play(
  String id,
  List<SubscriptionOfferDetailsWrapper> offers,
) => GooglePlayProductDetails.fromProductDetails(
  ProductDetailsWrapper(
    description: '',
    name: id,
    productId: id,
    productType: ProductType.subs,
    subscriptionOfferDetails: offers,
    title: id,
  ),
);

class _Store extends Fake implements InAppPurchase {
  _Store(this.products);
  final List<ProductDetails> products;
  Future<void>? pendingQuery;
  PurchaseParam? checkout;

  // Keep the store connected while the test inspects the checkout request.
  @override
  Stream<List<PurchaseDetails>> get purchaseStream => Stream.multi((_) {});

  @override
  Future<ProductDetailsResponse> queryProductDetails(Set<String> ids) async {
    await pendingQuery;
    return ProductDetailsResponse(productDetails: products, notFoundIDs: []);
  }

  @override
  Future<bool> buyNonConsumable({required PurchaseParam purchaseParam}) async {
    checkout = purchaseParam;
    return true;
  }
}

class _Pending extends Fake implements PendingPurchaseStore {
  @override
  Future<void> rememberForProduct(
    String productID, {
    String planId = '',
    String couponCode = '',
  }) async {}
}

void main() {
  AppPurchase buildStore(_Store store) => AppPurchase(
    inAppPurchase: store,
    pendingStore: _Pending(),
    canUseBilling: () => true,
    isAndroid: true,
  );
  AppPurchase build(List<ProductDetails> products) =>
      buildStore(_Store(products));

  final retention = _offer('retention-30', ['retention'], 33590000);
  final untagged = _offer('us-test', [], 20000000);
  final affiliate = _offer('affiliate-15off', ['affiliate'], 40790000);
  final intro = _offer('intro-15', ['acquisition'], 40790000);
  final yearlyBase = _basePlan(47990000);

  test('prefers the acquisition offer over the base plan', () async {
    final purchases = build([
      ..._play('1y_sub', [retention, untagged, affiliate, intro, yearlyBase]),
      ..._play('1m_sub', [_basePlan(11990000, period: 'P1M')]),
    ]);

    await purchases.fetchSubscriptions();

    final year = purchases.storePriceFor('1y-usd-10')!;
    expect(year.amount, 40.79);
    expect(year.regular, '\$47.99');
    expect(year.offerPhases, [
      (
        formatted: '\$40.79',
        period: (value: 1, unit: StorePeriodUnit.year),
        cycles: 1,
      ),
      (
        formatted: '\$47.99',
        period: (value: 1, unit: StorePeriodUnit.year),
        cycles: null,
      ),
    ]);
    expect(year.monthly, closeTo(40.79 / 12, 0.001));
    final month = purchases.storePriceFor('1m-usd-10')!;
    expect(month.amount, 11.99);
    expect(month.regular, month.formatted);
    expect(month.offerPhases, isEmpty);
  });

  test('sells the base plan when Play returns no acquisition offer', () async {
    final purchases = build(
      _play('1y_sub', [retention, untagged, affiliate, yearlyBase]),
    );

    await purchases.fetchSubscriptions();

    final year = purchases.storePriceFor('1y-usd-10')!;
    expect(year.amount, 47.99);
    expect(year.offerPhases, isEmpty);
  });

  test('an affiliate code picks the affiliate-tagged offer only', () async {
    final purchases = build(
      _play('1y_sub', [retention, untagged, intro, affiliate, yearlyBase]),
    );

    await purchases.fetchSubscriptions(includeOffers: true);

    final year = purchases.storePriceFor('1y-usd-10')!;
    expect(year.formatted, '\$40.79');
    expect(year.regular, '\$47.99');
  });

  test('an affiliate fetch fails without an affiliate-tagged offer', () async {
    final purchases = build(
      _play('1y_sub', [retention, untagged, intro, yearlyBase]),
    );

    await expectLater(
      purchases.fetchSubscriptions(includeOffers: true),
      throwsStateError,
    );
  });

  test('a multi-cycle monthly offer reports its whole term', () async {
    final purchases = build(
      _play('1m_sub', [
        _offer(
          'intro-10',
          ['acquisition'],
          10790000,
          base: 11990000,
          period: 'P1M',
          cycles: 2,
        ),
        _basePlan(11990000, period: 'P1M'),
      ]),
    );

    await purchases.fetchSubscriptions();

    final month = purchases.storePriceFor('1m-usd-10')!;
    expect(month.monthly, 10.79);
    expect(month.offerPhases.first, (
      formatted: '\$10.79',
      period: (value: 1, unit: StorePeriodUnit.month),
      cycles: 2,
    ));
  });

  test('a single-payment phase counts as one period', () async {
    final singlePayment = SubscriptionOfferDetailsWrapper(
      basePlanId: 'plan',
      offerId: 'intro-15',
      offerTags: const ['acquisition'],
      offerIdToken: 'token-intro',
      pricingPhases: [
        _phase(40790000, mode: RecurrenceMode.nonRecurring),
        _phase(47990000),
      ],
    );
    final purchases = build(_play('1y_sub', [singlePayment, yearlyBase]));

    await purchases.fetchSubscriptions();

    expect(purchases.storePriceFor('1y-usd-10')!.offerPhases.first.cycles, 1);
  });

  test(
    'a weekly trial and monthly intro on a yearly plan preserve all charges',
    () async {
      final trialThenIntro = SubscriptionOfferDetailsWrapper(
        basePlanId: 'plan',
        offerId: 'trial',
        offerTags: const ['acquisition'],
        offerIdToken: 'token-trial',
        pricingPhases: [
          _phase(
            0,
            period: 'P1W',
            cycles: 1,
            mode: RecurrenceMode.finiteRecurring,
          ),
          _phase(
            20000000,
            period: 'P1M',
            cycles: 2,
            mode: RecurrenceMode.finiteRecurring,
          ),
          _phase(47990000),
        ],
      );
      final purchases = build(_play('1y_sub', [trialThenIntro, yearlyBase]));

      await purchases.fetchSubscriptions();

      final year = purchases.storePriceFor('1y-usd-10')!;
      expect(year.monthly, isNull);
      expect(year.offerPhases, [
        (
          formatted: '\$0.00',
          period: (value: 1, unit: StorePeriodUnit.week),
          cycles: 1,
        ),
        (
          formatted: '\$20.00',
          period: (value: 1, unit: StorePeriodUnit.month),
          cycles: 2,
        ),
        (
          formatted: '\$47.99',
          period: (value: 1, unit: StorePeriodUnit.year),
          cycles: null,
        ),
      ]);
    },
  );

  test(
    'quotes the monthly intro charge and passes its token to checkout',
    () async {
      final monthlyIntro = SubscriptionOfferDetailsWrapper(
        basePlanId: 'plan',
        offerId: 'monthly-intro',
        offerTags: const ['acquisition'],
        offerIdToken: 'monthly-intro-token',
        pricingPhases: [
          _phase(
            6990000,
            period: 'P1M',
            cycles: 2,
            mode: RecurrenceMode.finiteRecurring,
          ),
          _phase(47990000),
        ],
      );
      final store = _Store([
        ..._play('1y_sub', [retention, affiliate, yearlyBase, monthlyIntro]),
        ..._play('1m_sub', [_basePlan(11990000, period: 'P1M')]),
      ]);
      final purchases = buildStore(store);

      await purchases.fetchSubscriptions();
      expect(purchases.storePriceFor('1y-usd-10')!.monthly, 6.99);
      await purchases.startSubscription(
        plan: '1y-usd-10',
        onSuccess: (_) {},
        onError: fail,
      );
      final checkout = store.checkout as GooglePlayPurchaseParam;
      expect(checkout.productDetails.id, '1y_sub');
      expect(checkout.offerToken, monthlyIntro.offerIdToken);
    },
  );

  test('an acquisition offer stays with its own base plan', () async {
    final otherPlanOffer = SubscriptionOfferDetailsWrapper(
      basePlanId: 'other',
      offerId: 'intro-other',
      offerTags: const ['acquisition'],
      offerIdToken: 'token-other',
      pricingPhases: [
        _phase(10000000, cycles: 1, mode: RecurrenceMode.finiteRecurring),
        _phase(99990000),
      ],
    );
    final purchases = build(
      _play('1y_sub', [
        otherPlanOffer,
        yearlyBase,
        _basePlan(99990000, basePlanId: 'other'),
      ]),
    );

    await purchases.fetchSubscriptions();

    final year = purchases.storePriceFor('1y-usd-10')!;
    expect(year.amount, 47.99);
    expect(year.regular, year.formatted);
  });

  test('an affiliate fetch fails when a plan has no affiliate offer', () async {
    final purchases = build([
      ..._play('1y_sub', [affiliate, yearlyBase]),
      ..._play('1m_sub', [_basePlan(11990000, period: 'P1M')]),
    ]);

    await expectLater(
      purchases.fetchSubscriptions(includeOffers: true),
      throwsStateError,
    );
  });

  test(
    'an affiliate tag on a base plan cannot qualify it as an offer',
    () async {
      final taggedBase = _basePlan(47990000, tags: ['affiliate']);
      final purchases = build(_play('1y_sub', [taggedBase]));
      await purchases.fetchSubscriptions();
      await expectLater(
        purchases.fetchSubscriptions(includeOffers: true),
        throwsStateError,
      );
      final year = purchases.storePriceFor('1y-usd-10')!;
      expect(year.amount, 47.99);
      expect(year.offerPhases, isEmpty);
    },
  );

  test(
    'an unrecognized intro period keeps the base quote and checkout token',
    () async {
      final unsupported = _offer(
        'mixed-period',
        ['acquisition'],
        5000000,
        period: 'P1M2D',
      );
      final store = _Store(_play('1y_sub', [unsupported, yearlyBase]));
      final purchases = buildStore(store);
      await purchases.fetchSubscriptions();
      final year = purchases.storePriceFor('1y-usd-10')!;
      expect(year.amount, 47.99);
      expect(year.offerPhases, isEmpty);
      await purchases.startSubscription(
        plan: '1y-usd-10',
        onSuccess: (_) {},
        onError: fail,
      );
      expect(
        (store.checkout as GooglePlayPurchaseParam).offerToken,
        yearlyBase.offerIdToken,
      );
    },
  );

  test(
    'a missing affiliate product leaves the prior store quotes intact',
    () async {
      final products = [
        ..._play('1y_sub', [yearlyBase]),
        ..._play('1m_sub', [_basePlan(11990000, period: 'P1M')]),
      ];
      final purchases = build(products);
      await purchases.fetchSubscriptions();
      final year = purchases.storePriceFor('1y-usd-10');
      final month = purchases.storePriceFor('1m-usd-10');

      products
        ..clear()
        ..addAll(_play('1y_sub', [affiliate, yearlyBase]));
      await expectLater(
        purchases.fetchSubscriptions(
          includeOffers: true,
          requiredPlanIds: {'1m-usd-10', '1y-usd-10'},
        ),
        throwsStateError,
      );
      expect(purchases.storePriceFor('1y-usd-10'), year);
      expect(purchases.storePriceFor('1m-usd-10'), month);
    },
  );

  testWidgets(
    'checkout waits for a public refresh after a queued affiliate request expires',
    (tester) async {
      final store = _Store(_play('1y_sub', [yearlyBase]));
      final purchases = buildStore(store);
      await purchases.fetchSubscriptions();

      final response = Completer<void>();
      store.pendingQuery = response.future;
      store.products.addAll(_play('1y_sub', [intro]));
      final refresh = purchases.fetchSubscriptions();
      final expired = expectLater(
        purchases.fetchSubscriptions(includeOffers: true),
        throwsA(isA<TimeoutException>()),
      );
      await tester.pump(const Duration(seconds: 5));
      await expired;

      final checkout = purchases.startSubscription(
        plan: '1y-usd-10',
        onSuccess: (_) {},
        onError: fail,
      );
      await tester.pump();
      expect(store.checkout, isNull);
      response.complete();
      await refresh;
      await checkout;
      expect(
        (store.checkout as GooglePlayPurchaseParam).offerToken,
        intro.offerIdToken,
      );
    },
  );
}
