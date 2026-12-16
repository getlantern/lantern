import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_android/billing_client_wrappers.dart';
import 'package:in_app_purchase_android/in_app_purchase_android.dart';
import 'package:in_app_purchase_storekit/in_app_purchase_storekit.dart';
import 'package:in_app_purchase_storekit/store_kit_2_wrappers.dart';
import 'package:lantern/core/common/common.dart';
import 'package:lantern/core/models/user.dart';
import 'package:lantern/core/services/purchase/pending_purchase_store.dart';
import 'package:lantern/core/services/purchase/purchase_acknowledger.dart';
import 'package:lantern/core/utils/currency_utils.dart';
import 'package:lantern/lantern/lantern_platform_service.dart';

import 'injection_container.dart' show sl;
import 'local_storage_service.dart';

typedef PaymentSuccessCallback = void Function(PurchaseDetails purchase);
typedef PaymentErrorCallback = void Function(String error);

/// Mutable state of the in-progress purchase/restore flow, grouped so the
/// callbacks and pending selections have a single home and reset point.
class _PurchaseSession {
  PaymentSuccessCallback? onSuccess;
  PaymentErrorCallback? onError;

  /// The exact plan id the user chose (e.g. "1y-usd-10").
  String? pendingPlanId;

  /// Affiliate code applied at purchase start; forwarded to the backend for
  /// attribution. Empty when none.
  String pendingCouponCode = '';

  bool isRestoreFlow = false;

  /// Set once a restored receipt arrives, so iOS can detect "nothing to
  /// restore" (StoreKit emits no empty-stream event the way Play Billing does).
  bool restoreReceivedAny = false;
}

enum StorePeriodUnit { day, week, month, year }

typedef StoreBillingPeriod = ({int value, StorePeriodUnit unit});

/// One price per billing period, for [cycles] payments or indefinitely
/// when the store reports an ongoing renewal.
typedef StorePricingPhase = ({
  String formatted,
  StoreBillingPeriod period,
  int? cycles,
});

int? storePeriodMonths(StoreBillingPeriod period) => switch (period.unit) {
  StorePeriodUnit.month => period.value,
  StorePeriodUnit.year => period.value * 12,
  _ => null,
};

/// Store quote for the selected SKU. Offer phases are in billing order,
/// including renewal. An ordinary base plan has no offer phases.
typedef StorePrice = ({
  String formatted,
  double amount,
  String currencyCode,
  String regular,
  double regularAmount,
  double? monthly,
  List<StorePricingPhase> offerPhases,
});

/// A plan paid in [payments] monthly installments over a commitment. Apple
/// sells it per storefront, on iOS 26.4+.
typedef StoreCommitment = ({
  String monthly,
  double monthlyAmount,
  String total,
  int payments,
});

typedef _StoreCatalog = ({
  List<ProductDetails> products,
  Map<String, StorePrice> prices,
  Map<String, StoreCommitment> commitments,
});

class AppPurchase {
  /// The error reported when the store sheet is dismissed.
  static const purchaseCanceled = 'Purchase canceled';

  /// True when the last purchase error was our server not accepting the receipt.
  bool acknowledgeFailed = false;

  /// Tests can supply their own store, storage, and billing policy.
  AppPurchase({
    InAppPurchase? inAppPurchase,
    PendingPurchaseStore? pendingStore,
    PurchaseAcknowledger? acknowledger,
    bool Function()? canUseBilling,
    Future<bool> Function(String productId)? introOfferEligibility,
    bool? isAndroid,
  }) : _inAppPurchase = inAppPurchase ?? InAppPurchase.instance,
       _canUseBilling = canUseBilling ?? canUseStoreBilling,
       _isAndroid = isAndroid ?? Platform.isAndroid,
       _introOfferEligibility =
           introOfferEligibility ?? SK2Product.isIntroductoryOfferEligible {
    _pendingStore =
        pendingStore ?? PendingPurchaseStore(() => sl<LocalStorageService>());
    _acknowledger =
        acknowledger ??
        PurchaseAcknowledger(
          acknowledgeReceipt:
              ({
                required String purchaseToken,
                required String planId,
                required String couponCode,
              }) => sl<LanternPlatformService>().acknowledgeInAppPurchase(
                purchaseToken: purchaseToken,
                planId: planId,
                couponCode: couponCode,
              ),
          resolvePlanId: _resolvePlanId,
          resolveCouponCode: _resolveCouponCode,
          retryKeyFor: (purchase) => _pendingStore.retryKeyFor(purchase),
          isAlreadyActive: _checkIfAlreadyPurchased,
          onAcknowledged: _onAcknowledged,
        );
  }

  final InAppPurchase _inAppPurchase;

  /// Whether SKUs are Play offers, which are picked by tag.
  final bool _isAndroid;

  // Play Console offer tags. An offer without one of these is never bought.
  static const String _affiliateTag = 'affiliate';
  static const String _acquisitionTag = 'acquisition';

  /// Whether this Apple ID can still redeem [productId]'s introductory offer.
  /// StoreKit lists the offer on the product even when the user can't.
  final Future<bool> Function(String productId) _introOfferEligibility;

  /// Charge price per plan family ("1y", "1m"), resolved once per SKU fetch.
  final Map<String, StorePrice> _storePrices = <String, StorePrice>{};

  /// Commitment billing per plan family, only where the storefront sells it.
  final Map<String, StoreCommitment> _storeCommitments =
      <String, StoreCommitment>{};

  /// Bumped whenever [storePriceFor] results change, so price labels rebuild
  /// even when the fetch outlives the caller's timeout.
  final ValueNotifier<int> _storePricesVersion = ValueNotifier<int>(0);

  ValueListenable<int> get storePricesVersion => _storePricesVersion;

  final bool Function() _canUseBilling;
  late final PendingPurchaseStore _pendingStore;
  late final PurchaseAcknowledger _acknowledger;

  StreamSubscription<List<PurchaseDetails>>? _subscription;
  final List<ProductDetails> _subscriptionSku = [];
  final List<String> _subscriptionIds = <String>['1m_sub', '1y_sub'];

  // iOS-only affiliate SKUs. Each mirrors a base plan but carries an
  // introductory offer configured in App Store Connect, and is only ever
  // surfaced once an affiliate/referral code is applied. StoreKit has no
  // per-offer concept, so the discount has to live on a dedicated product;
  // Android instead exposes the discount as a Play Console offer on the base
  // product, so these are never queried there.
  static const List<String> _iosAffiliateIds = <String>[
    '1m_sub_affiliate',
    '1y_sub_affiliate',
  ];

  /// True once a product query has reached the store; cleared when one fails.
  final ValueNotifier<bool> _productsLoaded = ValueNotifier<bool>(false);

  /// Lets the UI rebuild when [isStoreBillingAvailable] changes.
  ValueListenable<bool> get productsLoaded => _productsLoaded;

  /// On Android, true only once a product query has reached Google Play.
  bool get isStoreBillingAvailable =>
      _canUseBilling() && (!Platform.isAndroid || _productsLoaded.value);
  Completer<void>? _productsLoadedCompleter;

  /// Mode of the fetch behind [_productsLoadedCompleter].
  bool _inFlightIncludeOffers = false;
  Set<String> _inFlightFamilies = const {};
  Future<void>? _catalogQueue;

  final _PurchaseSession _session = _PurchaseSession();

  /// Starts listening for store purchase updates without fetching product
  /// details. Product lookup stays user-initiated to keep StoreKit out of the
  /// normal app launch path on iOS.
  void init() {
    if (!_canInitializeStorePurchases()) {
      return;
    }

    appLogger.info(
      '[AppPurchase] Subscribing to purchaseStream '
      '(platform=${Platform.operatingSystem})',
    );
    _subscription = _inAppPurchase.purchaseStream.listen(
      _onPurchaseUpdates,
      onDone: _updateStreamOnDone,
      onError: _updateStreamOnError,
    );
  }

  bool _canInitializeStorePurchases() {
    if (_subscription != null) {
      appLogger.debug('[AppPurchase] Skipping init: already subscribed');
      return false;
    }
    final allowed = _canUseBilling();
    if (!allowed) {
      appLogger.info(
        '[AppPurchase] Skipping init: store billing unavailable on this build',
      );
    }
    return allowed;
  }

  /// Starts listening if needed. Returns false when new purchases are blocked.
  bool _preparePurchaseStream() {
    if (!_canUseBilling()) return false;
    appLogger.info(
      '[AppPurchase] Preparing purchase stream: '
      'subscribed=${_subscription != null}',
    );
    init();
    final ready = _subscription != null;
    appLogger.info('[AppPurchase] Purchase stream ready=$ready');
    return ready;
  }

  /// The product IDs to query from the store. iOS additionally queries the
  /// dedicated affiliate SKUs (see [_iosAffiliateIds]); [_selectSkus] then
  /// keeps whichever set matches the requested mode. Android never queries
  /// them because its discount is an offer on the base product.
  Set<String> get _productIdsToQuery => <String>{
    ..._subscriptionIds,
    if (Platform.isIOS) ..._iosAffiliateIds,
  };

  /// Loads the subscription SKUs to purchase from.
  ///
  /// By default ([includeOffers] false) the base plans are kept, or the public
  /// intro offer on them when the store grants one. After a referral/affiliate
  /// code is applied, call again with [includeOffers] true to load only the
  /// affiliate SKUs — then that discount is what gets charged. Either way
  /// [_normalizePlan] just matches by plan prefix, so the rest of the purchase
  /// logic is identical for plans and offers.
  Future<void> fetchSubscriptions({
    bool includeOffers = false,
    int maxAttempts = 3,
    Set<String> requiredPlanIds = const {},
  }) async {
    final families = requiredPlanIds.map(_planPrefix).toSet();
    final inFlight = _productsLoadedCompleter;
    if (inFlight != null &&
        !inFlight.isCompleted &&
        _inFlightIncludeOffers == includeOffers &&
        setEquals(_inFlightFamilies, families)) {
      return inFlight.future;
    }

    final previous = _catalogQueue;
    final completer = Completer<void>();
    _productsLoadedCompleter = completer;
    _inFlightIncludeOffers = includeOffers;
    _inFlightFamilies = families;
    // Keep later requests behind earlier ones even if a queued offer times out.
    final settled = completer.future.then<void>((_) {}, onError: (Object _) {});
    _catalogQueue = previous == null ? settled : previous.then((_) => settled);
    Future<_StoreCatalog> lookup() async {
      if (previous != null) await previous;
      if (completer.isCompleted) {
        throw TimeoutException('Store offer expired');
      }
      return _queryCatalog(includeOffers, families, maxAttempts);
    }

    try {
      // Applying a code commits the quote only when the store confirms it.
      // A late response belongs to an abandoned request and cannot change checkout.
      final catalog = includeOffers
          ? await lookup().timeout(const Duration(seconds: 5))
          : await lookup();
      _subscriptionSku
        ..clear()
        ..addAll(catalog.products);
      _storePrices
        ..clear()
        ..addAll(catalog.prices);
      _storeCommitments
        ..clear()
        ..addAll(catalog.commitments);
      _productsLoaded.value = true;
      _storePricesVersion.value++;
      completer.complete();
    } catch (error, stack) {
      if (!includeOffers) {
        _subscriptionSku.clear();
        _productsLoaded.value = false;
        _clearStorePrices();
      }
      completer.completeError(error, stack);
      rethrow;
    }
  }

  Future<_StoreCatalog> _queryCatalog(
    bool includeOffers,
    Set<String> families,
    int maxAttempts,
  ) async {
    for (int attempt = 0; attempt < maxAttempts; attempt++) {
      try {
        appLogger.info(
          '[AppPurchase] Fetching subscriptions (includeOffers=$includeOffers), '
          'attempt: ${attempt + 1}/$maxAttempts',
        );

        final response = await _inAppPurchase.queryProductDetails(
          _productIdsToQuery,
        );

        if (response.error != null) {
          appLogger.error(
            '[AppPurchase] Error fetching subscriptions: ${response.error}',
          );
        } else if (response.productDetails.isEmpty) {
          appLogger.error(
            '[AppPurchase] Fetched 0 subscriptions. notFoundIDs=${response.notFoundIDs}',
          );
        } else {
          final products = _selectSkus(
            response.productDetails,
            includeOffers: includeOffers,
          );
          appLogger.info(
            '[AppPurchase] Fetched ${response.productDetails.length} '
            'subscriptions, ${products.length} match '
            '(includeOffers=$includeOffers)',
          );
          final bases = _basePlans(response.productDetails);
          final needed = families.isEmpty
              ? bases.map((p) => _planPrefix(p.id))
              : families;
          final available = products.map((p) => _planPrefix(p.id)).toSet();
          if (products.isEmpty || !needed.every(available.contains)) {
            throw StateError('Store SKUs do not cover the requested plans');
          }
          final prices = await _resolveStorePrices(products, bases);
          // An applied code must discount every plan it advertises.
          if (includeOffers && !needed.every((f) => _isDiscounted(prices[f]))) {
            throw StateError('Store did not confirm a discount on every plan');
          }
          return (
            products: products,
            prices: prices,
            // Affiliate SKUs are separate products without a commitment plan.
            commitments: includeOffers
                ? const <String, StoreCommitment>{}
                : _commitmentsFor(products),
          );
        }
      } on StateError {
        rethrow;
      } catch (e, st) {
        appLogger.error('[AppPurchase] Error fetching subscriptions', e, st);
      }

      if (attempt < maxAttempts - 1) {
        final delayMs = 500 * (1 << attempt);
        await Future.delayed(Duration(milliseconds: delayMs));
      }
    }

    throw StateError(
      'Unable to load in-app purchase products after $maxAttempts attempts',
    );
  }

  /// Resolves each loaded SKU's charge price, keyed by plan family. If a
  /// family has several SKUs the first is priced, because that is the one
  /// [_normalizePlan] purchases. The strikethrough
  /// comes from the matching base SKU in [baseProducts] so both prices share
  /// the storefront's currency.
  Future<Map<String, StorePrice>> _resolveStorePrices(
    List<ProductDetails> products,
    List<ProductDetails> baseProducts,
  ) async {
    final selected = <String, ProductDetails>{};
    for (final product in products) {
      selected.putIfAbsent(_planPrefix(product.id), () => product);
    }
    final prices = await Future.wait(
      selected.values.map((product) {
        final base = baseProducts
            .where(
              (p) =>
                  _planPrefix(p.id) == _planPrefix(product.id) &&
                  _basePlanIdFor(p) == _basePlanIdFor(product),
            )
            .firstOrNull;
        return _chargePrice(product, regular: base ?? product);
      }),
    );
    return Map.fromIterables(selected.keys, prices);
  }

  static bool _isDiscounted(StorePrice? price) =>
      price != null &&
      (price.offerPhases.isNotEmpty || price.amount < price.regularAmount);

  void _clearStorePrices() {
    if (_storePrices.isEmpty && _storeCommitments.isEmpty) return;
    _storePrices.clear();
    _storeCommitments.clear();
    _storePricesVersion.value++;
  }

  /// Reads each SKU's monthly commitment billing plan, keyed by plan family.
  /// Skips terms that don't divide into whole monthly payments.
  static Map<String, StoreCommitment> _commitmentsFor(
    List<ProductDetails> products,
  ) {
    final commitments = <String, StoreCommitment>{};
    for (final product in products) {
      if (product is! AppStoreProduct2Details) continue;
      final terms = product.sk2Product.subscription?.pricingTerms
          ?.where((t) => t.billingPlanType == SK2BillingPlanType.monthly)
          .firstOrNull;
      final commitment = terms?.commitmentInfo;
      if (terms == null || commitment == null) continue;
      final billing = storePeriodMonths(_storeKitPeriod(terms.billingPeriod));
      final total = storePeriodMonths(_storeKitPeriod(commitment.period));
      if (billing != 1 || total == null || total <= 1) continue;
      commitments.putIfAbsent(
        _planPrefix(product.id),
        () => (
          monthly: terms.billingDisplayPrice,
          monthlyAmount: terms.billingPrice,
          total: commitment.displayPrice,
          payments: total,
        ),
      );
    }
    return commitments;
  }

  /// Months a plan family's regular price covers, from its id ("1y_sub" → 12).
  static int? _planMonths(String id) {
    final match = RegExp(r'^(\d+)([my])$').firstMatch(_planPrefix(id));
    if (match == null) return null;
    final count = int.parse(match.group(1)!);
    return match.group(2) == 'y' ? count * 12 : count;
  }

  static StoreBillingPeriod _storeKitPeriod(
    SK2SubscriptionPeriod period, {
    int count = 1,
  }) => (
    value: period.value * count,
    unit: switch (period.unit) {
      SK2SubscriptionPeriodUnit.day => StorePeriodUnit.day,
      SK2SubscriptionPeriodUnit.week => StorePeriodUnit.week,
      SK2SubscriptionPeriodUnit.month => StorePeriodUnit.month,
      SK2SubscriptionPeriodUnit.year => StorePeriodUnit.year,
    },
  );

  /// Reads Play's ordered charges, including renewal. If a period is
  /// unrecognized, omit the schedule rather than quote only part of it.
  static List<StorePricingPhase> _playPricingPhases(
    List<PricingPhaseWrapper> phases,
  ) {
    const units = {
      'D': StorePeriodUnit.day,
      'W': StorePeriodUnit.week,
      'M': StorePeriodUnit.month,
      'Y': StorePeriodUnit.year,
    };
    final schedule = <StorePricingPhase>[];
    for (final phase in phases) {
      final match = RegExp(r'^P(\d+)([A-Z])$').firstMatch(phase.billingPeriod);
      if (match == null) return const [];
      final value = int.tryParse(match.group(1)!);
      final unit = units[match.group(2)];
      if (value == null || value <= 0 || unit == null) return const [];
      final cycles = switch (phase.recurrenceMode) {
        RecurrenceMode.finiteRecurring => phase.billingCycleCount,
        RecurrenceMode.nonRecurring => 1,
        RecurrenceMode.infiniteRecurring => null,
      };
      if (cycles != null && cycles <= 0) return const [];
      schedule.add((
        formatted: phase.formattedPrice,
        period: (value: value, unit: unit),
        cycles: cycles,
      ));
    }
    return schedule;
  }

  static double? _perMonth(double amount, int? months) =>
      months == null || months == 0 ? null : amount / months;

  /// Quotes an iOS introductory offer only when StoreKit confirms eligibility.
  /// Play includes the selected offer in its product details.
  Future<StorePrice> _chargePrice(
    ProductDetails product, {
    required ProductDetails regular,
  }) async {
    final play = _offerDetailsFor(product);
    final playPhases = _playPricingPhases(play?.pricingPhases ?? const []);
    final months = play == null
        ? _planMonths(product.id)
        : playPhases.isEmpty
        ? null
        : storePeriodMonths(playPhases.first.period);
    final undiscounted = (
      formatted: product.price,
      amount: product.rawPrice,
      currencyCode: product.currencyCode,
      regular: regular.price,
      regularAmount: regular.rawPrice,
      monthly: _perMonth(product.rawPrice, months),
      offerPhases: play?.offerId == null
          ? const <StorePricingPhase>[]
          : playPhases,
    );
    if (product is! AppStoreProduct2Details) return undiscounted;
    final subscription = product.sk2Product.subscription;
    if (subscription == null || subscription.subscriptionPeriod.value <= 0) {
      return undiscounted;
    }
    final intro = subscription.promotionalOffers
        .where((offer) => offer.type == SK2SubscriptionOfferType.introductory)
        .firstOrNull;
    if (intro == null || intro.periodCount <= 0 || intro.period.value <= 0) {
      return undiscounted;
    }
    try {
      final eligible = await _introOfferEligibility(product.id);
      appLogger.info(
        '[AppPurchase] Intro offer eligibility for ${product.id}: $eligible',
      );
      if (!eligible) return undiscounted;
    } catch (e) {
      appLogger.warning(
        '[AppPurchase] Intro offer eligibility check failed for '
        '${product.id}, showing the regular price: $e',
      );
      return undiscounted;
    }
    // SK2 offers carry no localized display string, only the amount.
    final currencyCode = product.sk2Product.priceLocale.currencyCode;
    final formatted = CurrencyUtils.formatCurrency(
      intro.price * 100,
      currencyCode,
    );
    final recurring =
        intro.paymentMode == SK2SubscriptionOfferPaymentMode.payAsYouGo;
    final period = _storeKitPeriod(
      intro.period,
      count: recurring ? 1 : intro.periodCount,
    );
    return (
      formatted: formatted,
      amount: intro.price,
      currencyCode: currencyCode,
      regular: regular.price,
      regularAmount: regular.rawPrice,
      monthly: _perMonth(intro.price, storePeriodMonths(period)),
      offerPhases: <StorePricingPhase>[
        (
          formatted: formatted,
          period: period,
          cycles: recurring ? intro.periodCount : 1,
        ),
        (
          formatted: product.price,
          period: _storeKitPeriod(subscription.subscriptionPeriod),
          cycles: null,
        ),
      ],
    );
  }

  /// The commitment billing plan for [planId]'s plan family, or null where
  /// this storefront or OS doesn't sell one.
  StoreCommitment? storeCommitmentFor(String planId) =>
      _storeCommitments[_planPrefix(planId)];

  /// The charge price for [planId]'s plan family, or null if not loaded.
  StorePrice? storePriceFor(String planId) => _storePrices[_planPrefix(planId)];

  /// Loads product details if they aren't already available.
  Future<void> _waitForProducts() async {
    // If a fetch is already in progress, piggy-back on it so the purchase
    // uses the SKU set being loaded rather than the previous one.
    final latest = _productsLoadedCompleter;
    if (latest != null && !latest.isCompleted) await latest.future;
    // A queued affiliate lookup can time out before a public refresh finishes.
    // The committed catalog is safe to use once that refresh also settles.
    if (_catalogQueue != null) await _catalogQueue;
    if (_productsLoaded.value) return;

    // No active fetch — reset so fetchSubscriptions creates a fresh completer.
    _productsLoadedCompleter = null;
    await fetchSubscriptions();
  }

  Future<bool> isAvailable() async {
    return await InAppPurchase.instance.isAvailable();
  }

  /// Starts the subscription flow and only triggers the callbacks related to this purchase.
  Future<void> startSubscription({
    required String plan,
    required PaymentSuccessCallback onSuccess,
    required void Function(String error) onError,
    String couponCode = '',
    bool commitment = false,
  }) async {
    acknowledgeFailed = false;
    if (!_preparePurchaseStream()) {
      onError(
        "Unable to access in-app purchases. Check your network and try again.",
      );
      return;
    }

    _session.onSuccess = onSuccess;
    _session.onError = onError;
    // Store the exact plan id user chose (ex: "1y-usd-10")
    _session.pendingPlanId = plan;
    // Capture the applied affiliate/referral code so it can be sent with the
    // acknowledgment. Reset to '' when none so a prior purchase's code never
    // leaks into an unrelated one.
    _session.pendingCouponCode = couponCode;

    try {
      await _waitForProducts();
    } catch (_) {
      _session.onError?.call(
        "Unable to load in-app purchase products. Check your network and try again.",
      );
      return;
    }

    final product = _normalizePlan(plan);
    if (product == null) {
      _session.onError?.call("Invalid plan: $plan");
      return;
    }

    final PurchaseParam purchaseParam;
    if (_isAndroid && product is GooglePlayProductDetails) {
      purchaseParam = GooglePlayPurchaseParam(
        productDetails: product,
        offerToken: product.offerToken,
      );
    } else if (commitment) {
      // The catalog can change between showing the card and the tap.
      if (storeCommitmentFor(plan) == null) {
        _session.onError?.call("This plan is no longer available.");
        return;
      }
      purchaseParam = Sk2PurchaseParam(
        productDetails: product,
        billingPlanType: SK2BillingPlanType.monthly,
      );
    } else {
      purchaseParam = PurchaseParam(productDetails: product);
    }

    try {
      appLogger.info(
        '[AppPurchase] Initiating purchase for product: ${product.id} with pendingPlanId: ${_session.pendingPlanId}',
      );
      await _pendingStore.rememberForProduct(
        product.id,
        planId: plan,
        couponCode: couponCode,
      );
      // Billing can become unavailable while we load products or save
      // purchase details.
      if (!_canUseBilling()) {
        clearCallbacks();
        try {
          await _pendingStore.forgetProduct(product.id);
        } catch (error, stackTrace) {
          appLogger.error(
            '[AppPurchase] Unable to clear pending purchase metadata',
            error,
            stackTrace,
          );
        }
        onError(
          "Unable to access in-app purchases. Check your network and try again.",
        );
        return;
      }
      final started = await _inAppPurchase.buyNonConsumable(
        purchaseParam: purchaseParam,
      );
      if (!started) {
        await _pendingStore.forgetProduct(product.id);
        _session.onError?.call("Failed to initiate purchase flow.");
      }
    } catch (e) {
      await _pendingStore.forgetProduct(product.id);
      _session.onError?.call("Error starting subscription: $e");
    }
  }

  /// Restores prior purchases from the platform store.
  ///
  /// On iOS this triggers StoreKit's restore flow; on Android it surfaces
  /// active Google Play Billing purchases through the same purchase stream.
  /// Restored receipts are acknowledged with the backend so the current user
  /// (or the user matching the receipt, if unauthenticated) is associated
  /// with the subscription.
  Future<void> restorePurchases({
    required PaymentSuccessCallback onSuccess,
    required PaymentErrorCallback onError,
  }) async {
    if (!_preparePurchaseStream()) {
      onError(
        "Unable to access in-app purchases. Check your network and try again.",
      );
      return;
    }

    _session.onSuccess = onSuccess;
    _session.onError = onError;
    _session.isRestoreFlow = true;
    _session.restoreReceivedAny = false;
    _session.pendingPlanId = null;
    _session.pendingCouponCode = '';

    try {
      appLogger.info('[AppPurchase] Initiating restore purchases');
      await _inAppPurchase.restorePurchases();
      if (Platform.isIOS) {
        // StoreKit doesn't emit anything via the stream when there are no
        // purchases to restore, so the only signal "nothing to restore" is
        // the absence of a stream event within a reasonable window.
        Future.delayed(const Duration(seconds: 10), () {
          if (_session.isRestoreFlow && !_session.restoreReceivedAny) {
            appLogger.info('[AppPurchase] iOS restore: no purchases delivered');
            _session.isRestoreFlow = false;
            final onError = _session.onError;
            clearCallbacks();
            onError?.call('No previous purchases found to restore.');
          }
        });
      }
    } catch (e, st) {
      appLogger.error('[AppPurchase] Error restoring purchases', e, st);
      _session.isRestoreFlow = false;
      final onError = _session.onError;
      clearCallbacks();
      onError?.call('Error restoring purchases: $e');
    }
  }

  Future<void> _onPurchaseUpdates(List<PurchaseDetails> purchases) async {
    appLogger.info(
      '[AppPurchase] Received purchase updates: ${purchases.length}',
    );
    if (_session.isRestoreFlow && purchases.isEmpty) {
      appLogger.info(
        '[AppPurchase] Restore flow: purchase stream emitted empty list',
      );
      _session.isRestoreFlow = false;
      final onError = _session.onError;
      clearCallbacks();
      onError?.call('No previous purchases found to restore.');
      return;
    }

    /// During restore, if more than one restored receipt comes back, batch
    /// them: pick one to surface and finalize the rest. Otherwise _finalize
    /// would clear isRestoreFlow after the first item and the second
    /// iteration would fall into the regular acknowledge path.
    if (_session.isRestoreFlow && purchases.length > 1) {
      final restored = purchases
          .where(
            (p) =>
                p.status == PurchaseStatus.purchased ||
                p.status == PurchaseStatus.restored,
          )
          .toList();
      if (restored.length > 1) {
        await _handleRestoreBatch(restored);
        return;
      }
    }

    for (final purchase in purchases) {
      await _handlePurchase(purchase);
    }
  }

  /// Picks the latest restored receipt, finalizes every restored receipt
  /// with the store, and fires `onSuccess` once.
  Future<void> _handleRestoreBatch(List<PurchaseDetails> restored) async {
    ///Pick the latest purchase
    restored.sort((a, b) {
      final aDate = int.tryParse(a.transactionDate ?? '') ?? 0;
      final bDate = int.tryParse(b.transactionDate ?? '') ?? 0;
      return bDate.compareTo(aDate);
    });

    final chosen = restored.first;
    appLogger.info(
      '[AppPurchase] Restore batch: ${restored.length} purchases, choosing ${chosen.productID}',
    );

    _session.restoreReceivedAny = true;

    // Complete each receipt inline (don't call _finalize — its `finally`
    // clears isRestoreFlow, which would mis-route any re-entrant stream
    // emissions through the regular acknowledge path mid-batch and fire
    // a stray error before our success callback.
    for (final purchase in restored) {
      try {
        if (purchase.pendingCompletePurchase) {
          await _inAppPurchase.completePurchase(purchase);
        }
      } catch (e) {
        appLogger.error('[AppPurchase] Error completing restored purchase: $e');
      }
    }

    final onSuccess = _session.onSuccess;
    _session.isRestoreFlow = false;
    _session.pendingPlanId = null;
    clearCallbacks();
    onSuccess?.call(chosen);
  }

  Future<void> _handlePurchase(PurchaseDetails purchaseDetails) async {
    appLogger.info(
      '[AppPurchase] Handling purchase: ${purchaseDetails.productID} with status: ${purchaseDetails.status}',
    );
    try {
      switch (purchaseDetails.status) {
        case PurchaseStatus.error:
          await _handlePurchaseError(purchaseDetails);
        case PurchaseStatus.canceled:
          await _handlePurchaseCanceled(purchaseDetails);
        case PurchaseStatus.pending:
          _handlePurchasePending(purchaseDetails);
        case PurchaseStatus.purchased:
        case PurchaseStatus.restored:
          await _handleCompletedPurchase(purchaseDetails);
      }
    } catch (e) {
      appLogger.error('[AppPurchase] Error handling purchase: $e', e);
      // Capture-clear-fire: clear the session before surfacing the error so a
      // stale onSuccess/onError can't fire again when Apple re-delivers this
      // pending transaction on the next launch (matches the restore paths).
      final onError = _session.onError;
      clearCallbacks();
      onError?.call(e.toString());
    }
  }

  Future<void> _handlePurchaseError(PurchaseDetails purchase) async {
    appLogger.error('Purchase error: ${purchase.error}');
    final errorMessage = purchase.error?.message ?? 'Unknown error';
    await _pendingStore.forgetPurchase(purchase);
    _session.pendingPlanId = null;
    _session.onError?.call(errorMessage);
  }

  Future<void> _handlePurchaseCanceled(PurchaseDetails purchase) async {
    // `canceled` is not necessarily a real user cancel — the in_app_purchase
    // plugin also maps several silent Google Play rejections (offer
    // ineligibility, missing payment method, region mismatch, billing-service
    // hiccups) to the same status. Without capturing the underlying error we
    // can't distinguish those from a user who actually X'd the dialog, which is
    // the difference between "expected" and "a bug to fix." For Android,
    // `error.details` typically contains a Map with the raw BillingClient
    // `response_code` and `debug_message`.
    appLogger.info(
      '[AppPurchase] Purchase canceled: productID=${purchase.productID}'
      ' errorCode=${purchase.error?.code}'
      ' message=${purchase.error?.message}'
      ' details=${purchase.error?.details}',
    );
    await _pendingStore.forgetPurchase(purchase);
    _session.pendingPlanId = null;
    _session.onError?.call(purchaseCanceled);
  }

  void _handlePurchasePending(PurchaseDetails purchase) {
    // Deferred payment method (e.g. on Android): the purchase completes
    // asynchronously when the payment is confirmed; just inform the user.
    appLogger.info('[AppPurchase] Purchase is pending: ${purchase.productID}');
    _session.onError?.call(
      'Purchase is pending. You will be notified when it completes.',
    );
  }

  /// Handles a `purchased`/`restored` receipt: during an explicit restore just
  /// finalize and report success; otherwise verify it with the backend (unless
  /// the account is already active) through the acknowledger.
  Future<void> _handleCompletedPurchase(PurchaseDetails purchase) async {
    if (_session.isRestoreFlow) {
      appLogger.info('[AppPurchase] Found restore purchase calling success');
      _session.restoreReceivedAny = true;
      await _finalize(purchase);
      final onSuccess = _session.onSuccess;
      clearCallbacks();
      onSuccess?.call(purchase);
      return;
    }

    // Apple re-delivers previously purchased items at launch; trust fresh
    // backend state so the same subscription isn't processed twice.
    if (await _checkIfAlreadyPurchased()) {
      appLogger.info(
        '[AppPurchase] User has already purchased the subscription. '
        'Finalizing purchase without processing.',
      );
      await _pendingStore.forgetPurchase(purchase);
      await _finalize(purchase);
      _session.onError?.call('You have already purchased this subscription.');
      return;
    }

    appLogger.info('[AppPurchase] Purchase successful: ${purchase.productID}');
    final planId = await _resolvePlanId(purchase);
    final couponCode = await _resolveCouponCode(purchase);
    await _pendingStore.rememberForPurchase(
      purchase,
      planId: planId,
      couponCode: couponCode,
    );
    await _acknowledger.acknowledge(
      purchase,
      planId: planId,
      couponCode: couponCode,
      onSuccess: _onAckSuccess,
      onError: _onAckError,
    );
  }

  void _onAckSuccess(PurchaseDetails purchase) =>
      _session.onSuccess?.call(purchase);

  /// Surfaces the "will retry in the background" message and clears the
  /// in-memory session, so a later background retry resolves the plan from
  /// persisted metadata and a stray success can't fire the now-stale callback.
  void _onAckError(String message) {
    acknowledgeFailed = true;
    final onError = _session.onError;
    _session.onSuccess = null;
    _session.onError = null;
    _session.pendingPlanId = null;
    onError?.call(message);
  }

  /// Runs once the backend confirms a purchase (or the account is found already
  /// active): drop its pending metadata and complete the store transaction.
  Future<void> _onAcknowledged(PurchaseDetails purchase) async {
    await _pendingStore.forgetPurchase(purchase);
    await _finalize(purchase);
  }

  Future<void> _finalize(PurchaseDetails purchaseDetails) async {
    try {
      if (purchaseDetails.pendingCompletePurchase) {
        appLogger.info(
          '[AppPurchase] Completing store transaction: '
          'productID=${purchaseDetails.productID} purchaseID=${purchaseDetails.purchaseID}',
        );
        await _inAppPurchase.completePurchase(purchaseDetails);
      }
    } catch (e) {
      appLogger.error('[AppPurchase] Error finalizing purchase: $e', e);
    } finally {
      _session.pendingPlanId = null;
      _session.pendingCouponCode = '';
      _session.isRestoreFlow = false;
    }
  }

  void _updateStreamOnDone() {
    _subscription?.cancel();
    _subscription = null;
  }

  void _updateStreamOnError(Object error) {
    appLogger.error('[AppPurchase] Purchase stream error: $error');
    _session.onError?.call(error.toString());
  }

  /// Keeps only the SKUs to sell for the requested mode.
  ///
  /// On Android each Play Console offer comes back as its own
  /// [GooglePlayProductDetails] and is picked by tag, never by position:
  /// with [includeOffers] (an applied affiliate code) only offers tagged
  /// [_affiliateTag]; otherwise the base plans, each swapped for its
  /// [_acquisitionTag] offer when Play returns one (it only does for users
  /// who qualify).
  ///
  /// iOS has no per-offer concept, so the affiliate discount lives on a
  /// dedicated product ([_iosAffiliateIds]); a public intro offer sits on the
  /// base SKU itself. Either way `_subscriptionSku` holds one SKU per plan
  /// family, so `_normalizePlan` resolves unambiguously.
  List<ProductDetails> _selectSkus(
    List<ProductDetails> products, {
    required bool includeOffers,
  }) {
    if (!_isAndroid) {
      return includeOffers
          ? products.where((p) => _iosAffiliateIds.contains(p.id)).toList()
          : _basePlans(products);
    }
    if (includeOffers) {
      return products.where((p) => _hasTag(p, _affiliateTag)).toList();
    }
    return _basePlans(products).map((plan) {
      final offer = products
          .where(
            (p) =>
                p.id == plan.id &&
                _basePlanIdFor(p) == _basePlanIdFor(plan) &&
                _hasTag(p, _acquisitionTag),
          )
          .firstOrNull;
      return offer ?? plan;
    }).toList();
  }

  /// The undiscounted SKUs: Play base plans, or the non-affiliate iOS SKUs.
  List<ProductDetails> _basePlans(List<ProductDetails> products) {
    if (!_isAndroid) {
      return products.where((p) => !_iosAffiliateIds.contains(p.id)).toList();
    }
    return products
        .where((p) => (_offerDetailsFor(p)?.offerId ?? '').isEmpty)
        .toList();
  }

  String? _basePlanIdFor(ProductDetails product) =>
      _offerDetailsFor(product)?.basePlanId;

  bool _hasTag(ProductDetails product, String tag) {
    final offer = _offerDetailsFor(product);
    return offer != null &&
        (offer.offerId?.isNotEmpty ?? false) &&
        offer.offerTags.contains(tag) &&
        _playPricingPhases(offer.pricingPhases).isNotEmpty;
  }

  /// The Play offer (or base plan) entry backing [product]; null when it's
  /// not an Android subscription product.
  SubscriptionOfferDetailsWrapper? _offerDetailsFor(ProductDetails product) {
    if (product is! GooglePlayProductDetails) {
      return null;
    }
    final index = product.subscriptionIndex;
    final offers = product.productDetails.subscriptionOfferDetails;
    if (index == null || offers == null || index >= offers.length) {
      return null;
    }
    return offers[index];
  }

  /// The plan-family prefix shared by a plan id and its store product id:
  /// "1y-usd-10" → "1y", "1y_sub" → "1y", "1y_sub_affiliate" → "1y". Splitting
  /// on either delimiter lets a plan and its (base or affiliate) SKU match.
  static String _planPrefix(String id) => id.split(RegExp('[-_]')).first;

  /// Resolves the store product to purchase for [planId] by matching the plan
  /// prefix (e.g. "1y"). Whether this returns a base plan or a discount offer
  /// depends purely on which SKU set was loaded by [fetchSubscriptions].
  ProductDetails? _normalizePlan(String planId) {
    final plan = _planPrefix(planId);
    appLogger.info('[AppPurchase] Normalizing planId: $planId to plan: $plan');
    for (final sku in _subscriptionSku) {
      if (_planPrefix(sku.id) == plan) {
        return sku;
      }
    }
    appLogger.error(
      '[AppPurchase] No matching product found for planId: $planId '
      '_subscriptionSku length: ${_subscriptionSku.length}',
    );
    return null;
  }

  /// Apple sends purchase updates for previously purchased items when the app
  /// starts. Only fresh backend state is trusted here so we don't complete a
  /// pending StoreKit transaction based on stale cached account data.
  Future<bool> _checkIfAlreadyPurchased() async {
    final lanternService = sl<LanternPlatformService>();

    final fetchResult = await lanternService.fetchUserData();
    final user = fetchResult.fold((failure) {
      appLogger.warning(
        '[AppPurchase] Failed to fetch latest user data for purchase check: ${failure.error}',
      );
      return null;
    }, (user) => user);

    if (user == null) {
      return false;
    }

    return _userHasActivePurchase(user);
  }

  /// Deliberately wider than [UserDataProX.isPro]: a subscription can read as
  /// active before the account level flips, and wrongly telling someone their
  /// payment failed is worse than being early. Entitlement decisions must still
  /// use isPro — this only gates post-purchase messaging.
  bool _userHasActivePurchase(UserResponseModel user) {
    if (user.legacyUserData.isPro) return true;
    return user.legacyUserData.subscriptionData.status.toLowerCase() ==
        'active';
  }

  /// Determines the plan id to send to the backend for acknowledgment.
  ///
  /// Prefers the exact plan the user selected, then the value persisted for
  /// this purchase (so background retries and post-restart re-delivery still
  /// resolve it), then a cached plan matching the product prefix, then a
  /// default.
  Future<String> _resolvePlanId(PurchaseDetails purchase) async {
    final pendingPlanId = _session.pendingPlanId;
    if (pendingPlanId != null && pendingPlanId.isNotEmpty) {
      return pendingPlanId;
    }

    final pendingPlan = await _pendingStore.planFor(purchase);
    if (pendingPlan != null) {
      appLogger.info(
        '[AppPurchase] Resolved plan from pending purchase metadata: $pendingPlan',
      );
      return pendingPlan;
    }

    final prefix = _planPrefix(purchase.productID); // "1y" or "1m"
    final localPlans = sl<LocalStorageService>().getPlans();
    if (localPlans != null) {
      for (final plan in localPlans.plans) {
        if (plan.id.startsWith('$prefix-')) {
          appLogger.info('[AppPurchase] Resolved plan from cache: ${plan.id}');
          return plan.id;
        }
      }
    }

    appLogger.debug(
      '[AppPurchase] No cached plan for prefix=$prefix, using default',
    );
    return '$prefix-usd-10';
  }

  /// Resolves the affiliate/referral code to send with acknowledgment.
  ///
  /// Prefers the code captured for the in-flight purchase; falls back to the
  /// value persisted for this purchase so background retries and store
  /// re-delivery after a restart still attribute the sale. Returns '' when no
  /// code was applied.
  Future<String> _resolveCouponCode(PurchaseDetails purchase) async {
    if (_session.pendingCouponCode.isNotEmpty) {
      return _session.pendingCouponCode;
    }
    return await _pendingStore.couponFor(purchase) ?? '';
  }

  void clearCallbacks() {
    _session.onSuccess = null;
    _session.onError = null;
    _session.pendingPlanId = null;
    _session.pendingCouponCode = '';
    _session.isRestoreFlow = false;
  }
}
