import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_android/billing_client_wrappers.dart';
import 'package:in_app_purchase_android/in_app_purchase_android.dart';
import 'package:in_app_purchase_storekit/in_app_purchase_storekit.dart';
import 'package:in_app_purchase_storekit/store_kit_2_wrappers.dart';
import 'package:lantern/core/common/common.dart';
import 'package:lantern/core/services/purchase/pending_purchase_store.dart';
import 'package:lantern/core/services/purchase/purchase_acknowledger.dart';
import 'package:lantern/core/utils/currency_utils.dart';
import 'package:lantern/lantern/lantern_platform_service.dart';

import 'injection_container.dart' show sl;
import 'local_storage_service.dart';

typedef PaymentSuccessCallback = void Function(PurchaseDetails purchase);
typedef PaymentErrorCallback = void Function(String error);

/// Return true only once the backend has accepted the restore.
typedef RestoreCallback = Future<bool> Function(PurchaseDetails purchase);

typedef _RestoreSession = ({
  RestoreCallback onRestore,
  PaymentErrorCallback onError,
});

class _PurchaseSession {
  _PurchaseSession(
    this.onSuccess,
    this.onError, {
    this.planId,
    this.couponCode = '',
  });

  final PaymentSuccessCallback onSuccess;
  final PaymentErrorCallback onError;
  final String? planId;
  final String couponCode;
  bool launched = false;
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
  static const purchasePending =
      'Purchase is pending. You will be notified when it completes.';
  static const verificationPending = PurchaseAcknowledger.retryMessage;
  static const verificationExhausted =
      PurchaseAcknowledger.retryExhaustedMessage;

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
          retryKeyFor: (purchase) => _pendingStore.retryKeyFor(purchase),
          isReceiptConfirmed: _isReceiptConfirmed,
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

  // The store identifies a checkout by product until it delivers a receipt.
  final _waiting = <String, _PurchaseSession>{};
  // Play can omit the product on cancellation. Deferred purchases no longer own the sheet.
  String? _openSheet;
  final _processing = <String>{};
  // Finishing a restore with the store doesn't acknowledge a checkout.
  // Both sets use transaction keys only, never a product ID on its own.
  final _acknowledged = <String>{};
  final _finished = <String>{};
  _RestoreSession? _restore;
  Timer? _restoreTimeout;
  Completer<void>? _restoring;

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
    if (!_preparePurchaseStream()) {
      onError(
        "Unable to access in-app purchases. Check your network and try again.",
      );
      return;
    }

    try {
      await _waitForProducts();
    } catch (_) {
      onError(
        "Unable to load in-app purchase products. Check your network and try again.",
      );
      return;
    }

    final product = _normalizePlan(plan);
    if (product == null) {
      onError("Invalid plan: $plan");
      return;
    }

    if (_openSheet != null || _waiting.containsKey(product.id)) {
      onError('A purchase is already in progress.');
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
        onError("This plan is no longer available.");
        return;
      }
      purchaseParam = Sk2PurchaseParam(
        productDetails: product,
        billingPlanType: SK2BillingPlanType.monthly,
      );
    } else {
      purchaseParam = PurchaseParam(productDetails: product);
    }

    final session = _PurchaseSession(
      onSuccess,
      onError,
      planId: plan,
      couponCode: couponCode,
    );
    _waiting[product.id] = session;
    _openSheet = product.id;

    Future<void> reject(String message) async {
      if (_waiting[product.id] != session) return;
      _waiting.remove(product.id);
      if (_openSheet == product.id) _openSheet = null;
      try {
        await _pendingStore.forgetProduct(product.id);
      } catch (error, stackTrace) {
        appLogger.error(
          '[AppPurchase] Unable to clear pending purchase metadata',
          error,
          stackTrace,
        );
      }
      onError(message);
    }

    try {
      await _pendingStore.rememberForProduct(
        product.id,
        planId: plan,
        couponCode: couponCode,
      );
      if (_waiting[product.id] != session) return;
      // Billing can become unavailable while we load products or save
      // purchase details.
      if (_subscription == null || !_canUseBilling()) {
        await reject(
          "Unable to access in-app purchases. Check your network and try again.",
        );
        return;
      }
      session.launched = true;
      final started = await _inAppPurchase.buyNonConsumable(
        purchaseParam: purchaseParam,
      );
      if (!started) await reject("Failed to initiate purchase flow.");
    } catch (e) {
      await reject("Error starting subscription: $e");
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
    required RestoreCallback onRestore,
    required PaymentErrorCallback onError,
  }) async {
    if (!_preparePurchaseStream()) {
      onError(
        "Unable to access in-app purchases. Check your network and try again.",
      );
      return;
    }

    if (_restore != null || _restoring != null) {
      onError('A restore is already in progress.');
      return;
    }
    final session = (onRestore: onRestore, onError: onError);
    _restore = session;

    try {
      appLogger.info('[AppPurchase] Initiating restore purchases');
      await _inAppPurchase.restorePurchases();
      // StoreKit can return no batch. Play can return only pending orders
      // or transactions already being acknowledged by a checkout.
      if (_restore == session) {
        _restoreTimeout = Timer(const Duration(seconds: 10), () {
          _endRestore();
          session.onError('No previous purchases found to restore.');
        });
      }
    } catch (e, st) {
      appLogger.error('[AppPurchase] Error restoring purchases', e, st);
      if (_restore == session) {
        _endRestore();
        onError('Error restoring purchases: $e');
      }
    }
  }

  void _endRestore() {
    _restoreTimeout?.cancel();
    _restoreTimeout = null;
    _restore = null;
  }

  bool _claim(PurchaseDetails purchase) =>
      !_acknowledger.isPending(purchase) &&
      _processing.add(_pendingStore.retryKeyFor(purchase));

  Future<void> _onPurchaseUpdates(List<PurchaseDetails> purchases) async {
    appLogger.info(
      '[AppPurchase] Received purchase updates: ${purchases.length}',
    );
    final restore = _restore;
    if (restore != null && purchases.isEmpty) {
      _endRestore();
      restore.onError('No previous purchases found to restore.');
      return;
    }

    // A checkout owns its product until the store delivers its result.
    // Restore queries can include that same order or even unpaid Play orders.
    if (restore != null) {
      final restored = purchases.where((purchase) {
        if (purchase.status != PurchaseStatus.restored ||
            _waiting.containsKey(purchase.productID)) {
          return false;
        }
        if (purchase is GooglePlayPurchaseDetails &&
            purchase.billingClientPurchase.purchaseState !=
                PurchaseStateWrapper.purchased) {
          return false;
        }
        return _claim(purchase);
      }).toList();
      if (restored.isNotEmpty) {
        _endRestore();
        final restoring = _restoring = Completer<void>();
        try {
          await _handleRestoreBatch(restored, restore);
        } catch (error, stackTrace) {
          appLogger.error('[AppPurchase] Restore failed', error, stackTrace);
          restore.onError('Unable to restore purchase.');
        } finally {
          _processing.removeAll(restored.map(_pendingStore.retryKeyFor));
          _restoring = null;
          restoring.complete();
        }
      }
    }
    // A late restore result must never take a new checkout's callback.
    for (final purchase in purchases) {
      if (purchase.status != PurchaseStatus.restored) {
        await _handlePurchase(purchase);
      }
    }
  }

  /// Restoring can switch the signed-in account, so submit only the newest
  /// receipt. Leave the others untouched and finish only an accepted order.
  Future<void> _handleRestoreBatch(
    List<PurchaseDetails> restored,
    _RestoreSession session,
  ) async {
    restored.sort((a, b) {
      final aDate = int.tryParse(a.transactionDate ?? '') ?? 0;
      final bDate = int.tryParse(b.transactionDate ?? '') ?? 0;
      return bDate.compareTo(aDate);
    });

    final chosen = restored.first;
    if (await session.onRestore(chosen)) await _finalize(chosen);
  }

  Future<void> _handlePurchase(PurchaseDetails purchase) async {
    // Play can report OK with no orders. Only an error or cancellation
    // without a SKU belongs to the currently visible sheet.
    final purchased = purchase.status == PurchaseStatus.purchased;
    if (purchased &&
        (purchase.productID.isEmpty ||
            purchase.verificationData.serverVerificationData.isEmpty)) {
      return;
    }
    final key = _pendingStore.retryKeyFor(purchase);
    final product =
        purchase.productID.isEmpty &&
            (purchase.status == PurchaseStatus.error ||
                purchase.status == PurchaseStatus.canceled)
        ? _openSheet
        : purchase.productID;
    final waiting = _waiting[product];
    // Record ownership before any await. A reservation made while saving
    // metadata hasn't opened the store and can't own an incoming receipt.
    final launched = waiting?.launched == true;
    if (waiting != null &&
        !launched &&
        purchase.status != PurchaseStatus.purchased) {
      return;
    }
    // Play can deliver the purchase while restore still holds its key.
    // Snapshot attribution before another checkout can replace the product.
    final restore = purchased && _processing.contains(key) ? _restoring : null;
    final beforeRestore = restore == null
        ? null
        : await _pendingStore.metadataFor(purchase);
    if (restore != null) await restore.future;
    if (!_claim(purchase)) return;
    _PurchaseSession? session;
    try {
      if (_acknowledged.contains(key)) {
        await _finalize(purchase);
        return;
      }

      switch (purchase.status) {
        case PurchaseStatus.error:
        case PurchaseStatus.canceled:
          if (product == _openSheet) _openSheet = null;
          session = _waiting.remove(product);
          final onError = session?.onError ?? _restore?.onError;
          if (session == null) _endRestore();
          final canceled = purchase.status == PurchaseStatus.canceled;
          if (canceled) _logCanceled(purchase);
          if (purchase.productID.isEmpty && product != null) {
            await _pendingStore.forgetProduct(product);
          } else {
            await _forgetPurchase(purchase);
          }
          onError?.call(
            canceled
                ? purchaseCanceled
                : purchase.error?.message ?? 'Unknown error',
          );
        case PurchaseStatus.pending:
          if (product == _openSheet) _openSheet = null;
          waiting?.onError(purchasePending);
        case PurchaseStatus.purchased:
          final saved =
              beforeRestore ?? await _pendingStore.metadataFor(purchase);
          // A persisted transaction belongs to a prior checkout, even if
          // another checkout is waiting for the same SKU after a restart.
          if (!saved.hasTransaction &&
              launched &&
              _waiting[product] == waiting) {
            session = _waiting.remove(product);
            if (product == _openSheet) _openSheet = null;
          }
          final savedForReceipt = saved.hasTransaction || waiting == null;
          await _handleCompletedPurchase(
            purchase,
            session,
            planId:
                session?.planId ??
                (savedForReceipt ? saved.planId : null) ??
                _resolvePlanId(purchase),
            couponCode:
                session?.couponCode ??
                (savedForReceipt ? saved.couponCode : null) ??
                '',
          );
        case PurchaseStatus.restored:
          break;
      }
    } catch (e) {
      appLogger.error('[AppPurchase] Error handling purchase: $e', e);
      session?.onError(e.toString());
    } finally {
      _processing.remove(key);
    }
  }

  void _logCanceled(PurchaseDetails purchase) {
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
  }

  Future<void> _forgetPurchase(PurchaseDetails purchase) =>
      _pendingStore.forgetPurchase(
        purchase,
        includeProduct: !_waiting.containsKey(purchase.productID),
      );

  Future<void> _handleCompletedPurchase(
    PurchaseDetails purchase,
    _PurchaseSession? session, {
    required String planId,
    required String couponCode,
  }) async {
    // StoreKit can redeliver a confirmed transaction at launch. Always
    // submit a new checkout, including renewals for existing Pro users.
    if (session == null && await _acknowledger.isReceiptConfirmed(purchase)) {
      await _onAcknowledged(purchase);
      return;
    }

    appLogger.info('[AppPurchase] Purchase successful: ${purchase.productID}');
    await _pendingStore.rememberForPurchase(
      purchase,
      includeProduct: !_waiting.containsKey(purchase.productID),
      planId: planId,
      couponCode: couponCode,
    );
    await _acknowledger.acknowledge(
      purchase,
      planId: planId,
      couponCode: couponCode,
      onSuccess: (receipt) => session?.onSuccess(receipt),
      onError: (message) => session?.onError(message),
      onRetrySuccess: session?.onSuccess,
      onRetryExhausted: session?.onError,
    );
  }

  /// Drop pending metadata and finish the confirmed transaction in the store.
  Future<void> _onAcknowledged(PurchaseDetails purchase) async {
    await _forgetPurchase(purchase);
    final key = _pendingStore.transactionKeyFor(purchase);
    if (key != null) _acknowledged.add(key);
    await _finalize(purchase);
  }

  Future<void> _finalize(PurchaseDetails purchaseDetails) async {
    final key = _pendingStore.transactionKeyFor(purchaseDetails);
    if (_finished.contains(key)) return;
    try {
      if (purchaseDetails.pendingCompletePurchase) {
        appLogger.info(
          '[AppPurchase] Completing store transaction: '
          'productID=${purchaseDetails.productID} purchaseID=${purchaseDetails.purchaseID}',
        );
        // The facade declares Future<void>, but Play returns its billing
        // result through that future, including rejections that don't throw.
        final completion = _inAppPurchase.completePurchase(purchaseDetails);
        if (completion is Future<BillingResultWrapper>) {
          final result = await completion;
          if (result.responseCode != BillingResponse.ok) {
            appLogger.warning(
              '[AppPurchase] Store completion failed: ${result.responseCode}',
            );
            return;
          }
        } else {
          await completion;
        }
      }
      if (key != null) _finished.add(key);
    } catch (e) {
      appLogger.error('[AppPurchase] Error finalizing purchase: $e', e);
    }
  }

  void _updateStreamOnDone() {
    _subscription?.cancel();
    _subscription = null;
    final callbacks = [
      ..._waiting.values.map((s) => s.onError),
      ?_restore?.onError,
    ];
    _waiting.clear();
    _openSheet = null;
    _endRestore();
    for (final onError in callbacks) {
      onError('Purchase updates stopped before the store responded.');
    }
  }

  void _updateStreamOnError(Object error) {
    // The stream stays open. A later receipt still belongs to its checkout.
    appLogger.error('[AppPurchase] Purchase stream error: $error');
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

  /// StoreKit renewals share their original transaction ID. The backend
  /// must also cover this particular period before we can skip a retry.
  Future<bool> _isReceiptConfirmed(PurchaseDetails purchase) async {
    if (purchase is! SK2PurchaseDetails) return false;
    final originalId = purchase.sk2Transaction?.originalId;
    final expirationMs = int.tryParse(purchase.expirationDate ?? '');
    if (originalId == null ||
        originalId.isEmpty ||
        expirationMs == null ||
        expirationMs <= 0) {
      return false;
    }

    final result = await sl<LanternPlatformService>().fetchUserData();
    return result.fold((_) => false, (user) {
      final sub = user.legacyUserData.subscriptionData;
      return sub.provider == 'apple' &&
          sub.subscriptionID == originalId &&
          sub.status == 'active' &&
          sub.endAt >= expirationMs ~/ 1000;
    });
  }

  /// Resolves a redelivered receipt after the original checkout has gone away.
  String _resolvePlanId(PurchaseDetails purchase) {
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
}
