import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_storekit/in_app_purchase_storekit.dart';
import 'package:in_app_purchase_storekit/store_kit_2_wrappers.dart';
import 'package:lantern/core/services/app_purchase.dart';
import 'package:lantern/core/services/purchase/pending_purchase_store.dart';

const _yearly = SK2SubscriptionPeriod(
  value: 1,
  unit: SK2SubscriptionPeriodUnit.year,
);

SK2SubscriptionOffer _offer(
  SK2SubscriptionOfferType type,
  double price, {
  SK2SubscriptionPeriod period = _yearly,
  int periodCount = 1,
  SK2SubscriptionOfferPaymentMode paymentMode =
      SK2SubscriptionOfferPaymentMode.payUpFront,
}) => SK2SubscriptionOffer(
  id: type == SK2SubscriptionOfferType.introductory ? null : 'promo',
  price: price,
  type: type,
  period: period,
  periodCount: periodCount,
  paymentMode: paymentMode,
);

/// A StoreKit 2 product priced in INR, with [offers] on its subscription.
ProductDetails _sk2Product(
  String id, {
  double price = 4999,
  String displayedPrice = '₹4,999.00',
  SK2SubscriptionPeriod renewalPeriod = _yearly,
  List<SK2SubscriptionOffer> offers = const [],
  List<SK2PricingTerms>? pricingTerms,
}) => AppStoreProduct2Details.fromSK2Product(
  SK2Product(
    id: id,
    displayName: id,
    displayPrice: displayedPrice,
    description: '',
    price: price,
    type: SK2ProductType.autoRenewable,
    priceLocale: SK2PriceLocale(currencyCode: 'INR', currencySymbol: '₹'),
    subscription: SK2SubscriptionInfo(
      subscriptionGroupID: 'group',
      promotionalOffers: offers,
      subscriptionPeriod: renewalPeriod,
      pricingTerms: pricingTerms,
    ),
  ),
);

const _monthly = SK2SubscriptionPeriod(
  value: 1,
  unit: SK2SubscriptionPeriodUnit.month,
);

SK2PricingTerms _terms(
  SK2BillingPlanType type, {
  SK2SubscriptionPeriod billingPeriod = _monthly,
}) => SK2PricingTerms(
  billingPlanType: type,
  billingPrice: 19.99,
  billingDisplayPrice: 'AED 19.99',
  billingPeriod: billingPeriod,
  subscriptionOffers: const [],
  commitmentInfo: type == SK2BillingPlanType.monthly
      ? const SK2CommitmentInfo(
          price: 239.88,
          displayPrice: 'AED 239.88',
          period: _yearly,
        )
      : null,
);

class _Store extends Fake implements InAppPurchase {
  _Store(this.products);
  List<ProductDetails> products;

  /// When set, each query throws instead of answering.
  bool fail = false;

  /// When set, each query blocks until the caller completes its entry.
  final List<Completer<void>> gates = [];
  bool gated = false;

  @override
  Future<ProductDetailsResponse> queryProductDetails(Set<String> ids) async {
    if (gated) {
      final gate = Completer<void>();
      gates.add(gate);
      await gate.future;
    }
    if (fail) throw Exception('store down');
    return ProductDetailsResponse(productDetails: products, notFoundIDs: []);
  }

  PurchaseParam? checkout;

  @override
  Stream<List<PurchaseDetails>> get purchaseStream => const Stream.empty();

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

// These run on the host, which AppPurchase treats as the non-Android (iOS)
// branch, so the affiliate SKU split applies.
void main() {
  final affiliate = _sk2Product(
    '1y_sub_affiliate',
    offers: [
      _offer(SK2SubscriptionOfferType.promotional, 2999),
      _offer(SK2SubscriptionOfferType.introductory, 3999),
    ],
  );
  final base = _sk2Product('1y_sub');

  AppPurchase build(
    List<ProductDetails> products, {
    Future<bool> Function(String id)? eligibility,
    _Store? store,
  }) => AppPurchase(
    inAppPurchase: store ?? _Store(products),
    pendingStore: _Pending(),
    canUseBilling: () => true,
    introOfferEligibility: eligibility ?? (_) async => true,
  );

  test('offers a commitment plan only where the store sells one', () async {
    final uae = build([
      _sk2Product('1m_sub', renewalPeriod: _monthly),
      _sk2Product(
        '1y_sub',
        pricingTerms: [
          _terms(SK2BillingPlanType.upFront, billingPeriod: _yearly),
          _terms(SK2BillingPlanType.monthly),
        ],
      ),
    ]);
    await uae.fetchSubscriptions();

    expect(uae.storeCommitmentFor('1y-aed-9'), (
      monthly: 'AED 19.99',
      monthlyAmount: 19.99,
      total: 'AED 239.88',
      payments: 12,
    ));
    expect(uae.storeCommitmentFor('1m-aed-9'), isNull);

    final elsewhere = build([
      _sk2Product(
        '1y_sub',
        pricingTerms: [
          _terms(SK2BillingPlanType.upFront, billingPeriod: _yearly),
        ],
      ),
    ]);
    await elsewhere.fetchSubscriptions();
    expect(elsewhere.storeCommitmentFor('1y-usd-9'), isNull);
  });

  test('an affiliate catalog has no commitment plan', () async {
    final purchases = build([
      _sk2Product('1y_sub', pricingTerms: [_terms(SK2BillingPlanType.monthly)]),
      affiliate,
    ]);
    await purchases.fetchSubscriptions();
    expect(purchases.storeCommitmentFor('1y-inr-9'), isNotNull);

    await purchases.fetchSubscriptions(includeOffers: true);
    expect(purchases.storeCommitmentFor('1y-inr-9'), isNull);
  });

  test('a commitment checkout asks the store for monthly billing', () async {
    final store = _Store([
      _sk2Product('1y_sub', pricingTerms: [_terms(SK2BillingPlanType.monthly)]),
    ]);
    final purchases = build(const [], store: store);
    await purchases.fetchSubscriptions();

    await purchases.startSubscription(
      plan: '1y-aed-9',
      onSuccess: (_) {},
      onError: (error) => fail(error),
      commitment: true,
    );

    final checkout = store.checkout as Sk2PurchaseParam;
    expect(checkout.productDetails.id, '1y_sub');
    expect(checkout.billingPlanType, SK2BillingPlanType.monthly);
  });

  test('an ordinary checkout carries no billing plan', () async {
    final store = _Store([
      _sk2Product('1y_sub', pricingTerms: [_terms(SK2BillingPlanType.monthly)]),
    ]);
    final purchases = build(const [], store: store);
    await purchases.fetchSubscriptions();

    await purchases.startSubscription(
      plan: '1y-aed-9',
      onSuccess: (_) {},
      onError: (error) => fail(error),
    );

    expect(store.checkout, isNotNull);
    expect(store.checkout, isNot(isA<Sk2PurchaseParam>()));
  });

  test('a commitment the store dropped fails without a checkout', () async {
    final store = _Store([
      _sk2Product('1y_sub', pricingTerms: [_terms(SK2BillingPlanType.monthly)]),
    ]);
    final purchases = build(const [], store: store);
    await purchases.fetchSubscriptions();
    expect(purchases.storeCommitmentFor('1y-aed-9'), isNotNull);

    store.products = [_sk2Product('1y_sub')];
    await purchases.fetchSubscriptions();
    final errors = <String>[];
    await purchases.startSubscription(
      plan: '1y-aed-9',
      onSuccess: (_) {},
      onError: errors.add,
      commitment: true,
    );

    expect(errors, hasLength(1));
    expect(store.checkout, isNull);
  });

  test('quotes the intro and renewal of the purchased affiliate SKU', () async {
    final publicPlan = _sk2Product(
      '1y_sub',
      price: 5999,
      displayedPrice: '₹5,999.00',
    );
    final purchases = build([publicPlan, affiliate]);

    await purchases.fetchSubscriptions(includeOffers: true);

    final price = purchases.storePriceFor('1y-inr-9')!;
    expect(price.amount, 3999.0);
    expect(price.currencyCode, 'INR');
    expect(price.formatted, contains('3,999'));
    expect(price.regular, '₹5,999.00');
    expect(price.offerPhases, [
      (
        formatted: price.formatted,
        period: (value: 1, unit: StorePeriodUnit.year),
        cycles: 1,
      ),
      (
        formatted: '₹4,999.00',
        period: (value: 1, unit: StorePeriodUnit.year),
        cycles: null,
      ),
    ]);
  });

  test('quotes an intro offer on a base SKU with its full term', () async {
    final yearly = _sk2Product(
      '1y_sub',
      offers: [_offer(SK2SubscriptionOfferType.introductory, 3999)],
    );
    final monthly = _sk2Product(
      '1m_sub',
      renewalPeriod: const SK2SubscriptionPeriod(
        value: 1,
        unit: SK2SubscriptionPeriodUnit.month,
      ),
      offers: [
        _offer(
          SK2SubscriptionOfferType.introductory,
          299,
          period: const SK2SubscriptionPeriod(
            value: 1,
            unit: SK2SubscriptionPeriodUnit.month,
          ),
          periodCount: 2,
          paymentMode: SK2SubscriptionOfferPaymentMode.payAsYouGo,
        ),
      ],
    );
    final purchases = build([yearly, monthly]);

    await purchases.fetchSubscriptions();

    final year = purchases.storePriceFor('1y-inr-9')!;
    expect(year.amount, 3999.0);
    expect(year.regular, '₹4,999.00');
    expect(year.offerPhases.first.period, (
      value: 1,
      unit: StorePeriodUnit.year,
    ));
    final month = purchases.storePriceFor('1m-inr-1')!;
    expect(month.monthly, 299.0);
    expect(month.offerPhases, [
      (
        formatted: month.formatted,
        period: (value: 1, unit: StorePeriodUnit.month),
        cycles: 2,
      ),
      (
        formatted: month.regular,
        period: (value: 1, unit: StorePeriodUnit.month),
        cycles: null,
      ),
    ]);
  });

  test('rejects an affiliate code when the user is ineligible', () async {
    final checked = <String>[];
    final purchases = build(
      [base, affiliate],
      eligibility: (id) async {
        checked.add(id);
        return id != '1y_sub_affiliate';
      },
    );
    await purchases.fetchSubscriptions();

    await expectLater(
      purchases.fetchSubscriptions(includeOffers: true),
      throwsStateError,
    );

    expect(checked, ['1y_sub_affiliate']);
    // The public catalog stays in place for checkout.
    expect(purchases.productsLoaded.value, isTrue);
    expect(purchases.storePriceFor('1y-inr-9')!.formatted, '₹4,999.00');
  });

  test('rejects an affiliate code when eligibility is unknown', () async {
    final purchases = build([
      base,
      affiliate,
    ], eligibility: (_) async => throw Exception('storekit down'));

    await expectLater(
      purchases.fetchSubscriptions(includeOffers: true),
      throwsStateError,
    );

    expect(purchases.storePriceFor('1y-inr-9'), isNull);
  });

  test('accepts an ineligible affiliate SKU that is itself cheaper', () async {
    final publicPlan = _sk2Product(
      '1y_sub',
      price: 5999,
      displayedPrice: '₹5,999.00',
    );
    final purchases = build([
      publicPlan,
      affiliate,
    ], eligibility: (_) async => false);

    await purchases.fetchSubscriptions(includeOffers: true);

    final price = purchases.storePriceFor('1y-inr-9')!;
    expect(price.amount, 4999.0);
    expect(price.regular, '₹5,999.00');
    expect(price.offerPhases, isEmpty);
  });

  test('a base-plan fetch quotes the regular price without checking', () async {
    final checked = <String>[];
    final purchases = build(
      [base, affiliate],
      eligibility: (id) async {
        checked.add(id);
        return true;
      },
    );

    await purchases.fetchSubscriptions();

    expect(checked, isEmpty);
    final price = purchases.storePriceFor('1y-inr-9')!;
    expect(price.formatted, '₹4,999.00');
    expect(price.regular, price.formatted);
    expect(price.monthly, closeTo(4999 / 12, 0.001));
    expect(price.offerPhases, isEmpty);
    expect(purchases.storePriceFor('1m-inr-1'), isNull);
  });

  group('monthly figure', () {
    test('spreads a yearly pay-up-front intro offer over 12 months', () async {
      final purchases = build([base, affiliate]);

      await purchases.fetchSubscriptions(includeOffers: true);

      expect(
        purchases.storePriceFor('1y-inr-9')!.monthly,
        closeTo(3999 / 12, 0.001),
      );
    });

    test('one upfront charge covers all of its periods', () async {
      final upfront = _sk2Product(
        '1y_sub_affiliate',
        offers: [
          _offer(
            SK2SubscriptionOfferType.introductory,
            299,
            period: const SK2SubscriptionPeriod(
              value: 1,
              unit: SK2SubscriptionPeriodUnit.month,
            ),
            periodCount: 2,
          ),
        ],
      );
      final purchases = build([base, upfront]);

      await purchases.fetchSubscriptions(includeOffers: true);

      final price = purchases.storePriceFor('1y-inr-9')!;
      expect(price.amount, 299.0);
      expect(price.monthly, 149.5);
      expect(price.offerPhases.first.period, (
        value: 2,
        unit: StorePeriodUnit.month,
      ));
      expect(price.offerPhases.first.cycles, 1);
    });

    test('is per period for a pay-as-you-go offer', () async {
      final payAsYouGo = _sk2Product(
        '1y_sub_affiliate',
        offers: [
          _offer(
            SK2SubscriptionOfferType.introductory,
            600,
            period: const SK2SubscriptionPeriod(
              value: 3,
              unit: SK2SubscriptionPeriodUnit.month,
            ),
            periodCount: 2,
            paymentMode: SK2SubscriptionOfferPaymentMode.payAsYouGo,
          ),
        ],
      );
      final purchases = build([base, payAsYouGo]);

      await purchases.fetchSubscriptions(includeOffers: true);

      expect(purchases.storePriceFor('1y-inr-9')!.monthly, 200.0);
    });

    test(
      'a weekly trial keeps its exact term without a monthly estimate',
      () async {
        final weekly = _sk2Product(
          '1y_sub_affiliate',
          offers: [
            _offer(
              SK2SubscriptionOfferType.introductory,
              0,
              period: const SK2SubscriptionPeriod(
                value: 1,
                unit: SK2SubscriptionPeriodUnit.week,
              ),
              paymentMode: SK2SubscriptionOfferPaymentMode.freeTrial,
            ),
          ],
        );
        final purchases = build([base, weekly]);

        await purchases.fetchSubscriptions(includeOffers: true);

        final price = purchases.storePriceFor('1y-inr-9')!;
        expect(price.amount, 0);
        expect(price.monthly, isNull);
        expect(price.offerPhases.first.period, (
          value: 1,
          unit: StorePeriodUnit.week,
        ));
      },
    );
  });

  test('prices the first SKU of a plan family, as purchased', () async {
    final cheaper = _sk2Product(
      '1y_sub_affiliate',
      offers: [_offer(SK2SubscriptionOfferType.introductory, 1999)],
    );
    final purchases = build([base, affiliate, cheaper]);

    await purchases.fetchSubscriptions(includeOffers: true);

    expect(purchases.storePriceFor('1y-inr-9')!.amount, 3999.0);
  });

  test('an opposite-mode request waits for the in-flight fetch', () async {
    final store = _Store([base, affiliate])..gated = true;
    final purchases = build([], store: store);

    final baseFetch = purchases.fetchSubscriptions();
    final offerFetch = purchases.fetchSubscriptions(includeOffers: true);
    await Future<void>.delayed(Duration.zero);
    expect(store.gates, hasLength(1));

    store.gates[0].complete();
    await baseFetch;
    expect(purchases.storePriceFor('1y-inr-9')!.amount, 4999.0);
    await Future<void>.delayed(Duration.zero);
    expect(store.gates, hasLength(2));

    store.gates[1].complete();
    await offerFetch;
    expect(purchases.storePriceFor('1y-inr-9')!.amount, 3999.0);
  });

  test('a same-mode request piggy-backs on the in-flight fetch', () async {
    final store = _Store([base, affiliate])..gated = true;
    final purchases = build([], store: store);

    final first = purchases.fetchSubscriptions(includeOffers: true);
    final second = purchases.fetchSubscriptions(includeOffers: true);
    await Future<void>.delayed(Duration.zero);

    store.gates.single.complete();
    await Future.wait([first, second]);
    expect(store.gates, hasLength(1));
  });

  testWidgets('a late affiliate lookup leaves the public quote in place', (
    tester,
  ) async {
    final store = _Store([base, affiliate]);
    final purchases = build([], store: store);
    await purchases.fetchSubscriptions();
    final publicQuote = purchases.storePriceFor('1y-inr-9')!;

    store.gated = true;
    final timeout = expectLater(
      purchases.fetchSubscriptions(includeOffers: true),
      throwsA(isA<TimeoutException>()),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    await timeout;
    store.gates.single.complete();
    await tester.pump();
    expect(purchases.storePriceFor('1y-inr-9'), publicQuote);
    expect(purchases.productsLoaded.value, isTrue);

    store.gated = false;
    await purchases.fetchSubscriptions(includeOffers: true);
    expect(purchases.storePriceFor('1y-inr-9')!.amount, 3999);
  });

  test('a failed reload drops the previous prices', () async {
    final store = _Store([base, affiliate]);
    final purchases = build([], store: store);
    await purchases.fetchSubscriptions(includeOffers: true);
    final version = purchases.storePricesVersion.value;

    store.fail = true;
    await expectLater(
      purchases.fetchSubscriptions(maxAttempts: 1),
      throwsStateError,
    );

    expect(purchases.productsLoaded.value, isFalse);
    expect(purchases.storePriceFor('1y-inr-9'), isNull);
    expect(purchases.storePricesVersion.value, version + 1);
  });
}
