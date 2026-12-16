import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:lantern/core/services/local_storage_service.dart';

/// Persists the plan id and affiliate code chosen for an in-flight purchase, so
/// background acknowledge retries and post-restart re-delivery can still
/// attribute the sale.
///
/// Each purchase is keyed by its store transaction id when present, falling
/// back to the product id. Plan and coupon are kept in two separate maps to
/// preserve the original on-disk format; the single remember/forget API writes
/// and clears both together so they can't drift apart.
class PendingPurchaseStore {
  PendingPurchaseStore(this._storage);

  /// Resolved lazily so construction doesn't require [LocalStorageService] to
  /// be registered yet, and tests can inject a fake.
  final LocalStorageService Function() _storage;

  static const _plansStorageKey = 'pending_purchase_plans_json';
  static const _couponsStorageKey = 'pending_purchase_coupons_json';
  static const _productKeyPrefix = 'product:';
  static const _transactionKeyPrefix = 'transaction:';

  // Read and update both maps together, even when receipts overlap.
  late Future<void> _pending = Future.value();

  Future<T> _serialize<T>(Future<T> Function() operation) {
    final result = _pending.then((_) => operation());
    _pending = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  // --- Public API --------------------------------------------------------

  /// Remembers the plan/coupon at purchase initiation, keyed by product id only
  /// (no transaction id exists yet).
  Future<void> rememberForProduct(
    String productID, {
    String planId = '',
    String couponCode = '',
  }) => _serialize(() async {
    final keys = [_productKey(productID)];
    if (couponCode.isEmpty) await _removeAll(_couponsStorageKey, keys);
    await _remember(keys, planId: planId, couponCode: couponCode);
  });

  /// Remembers the plan/coupon for a delivered purchase, keyed by both its
  /// transaction id (when present) and product id. Omit the product key if
  /// another checkout already owns it.
  Future<void> rememberForPurchase(
    PurchaseDetails purchase, {
    String planId = '',
    String couponCode = '',
    bool includeProduct = true,
  }) => _serialize(
    () => _remember(
      _keysFor(purchase, includeProduct: includeProduct),
      planId: planId,
      couponCode: couponCode,
    ),
  );

  /// An older transaction with no coupon must not inherit one from a newer
  /// checkout for the same product. Use the product only before attribution.
  Future<({String? planId, String? couponCode, bool hasTransaction})>
  metadataFor(PurchaseDetails purchase) => _serialize(() async {
    final plans = await _storage().getStringMap(_plansStorageKey);
    final coupons = await _storage().getStringMap(_couponsStorageKey);
    final transaction = transactionKeyFor(purchase);
    final hasTransaction =
        transaction != null &&
        (plans.containsKey(transaction) || coupons.containsKey(transaction));
    final key = hasTransaction ? transaction : _productKey(purchase.productID);
    return (
      planId: plans[key],
      couponCode: coupons[key],
      hasTransaction: hasTransaction,
    );
  });

  Future<void> forgetPurchase(
    PurchaseDetails purchase, {
    bool includeProduct = true,
  }) => _forget(_keysFor(purchase, includeProduct: includeProduct));

  Future<void> forgetProduct(String productID) =>
      _forget([_productKey(productID)]);

  /// The most specific key for [purchase] (transaction id, else product id),
  /// used to dedupe in-flight acknowledgements and their retries.
  String retryKeyFor(PurchaseDetails purchase) => _keysFor(purchase).first;

  // --- Key derivation ----------------------------------------------------

  String _productKey(String productID) => '$_productKeyPrefix$productID';

  /// A stable receipt identity. A product ID alone can belong to many checkouts.
  String? transactionKeyFor(PurchaseDetails purchase) {
    final purchaseID = purchase.purchaseID;
    if (purchaseID != null && purchaseID.isNotEmpty) {
      return '$_transactionKeyPrefix$purchaseID';
    }
    final transactionDate = purchase.transactionDate;
    if (transactionDate != null && transactionDate.isNotEmpty) {
      return '$_transactionKeyPrefix${purchase.productID}:$transactionDate';
    }
    return null;
  }

  /// Transaction key first (most specific) when present, then product key.
  List<String> _keysFor(
    PurchaseDetails purchase, {
    bool includeProduct = true,
  }) {
    final keys = <String>[if (includeProduct) _productKey(purchase.productID)];
    final transactionKey = transactionKeyFor(purchase);
    if (transactionKey != null) {
      keys.insert(0, transactionKey);
    }
    return keys;
  }

  // --- Storage internals -------------------------------------------------

  Future<void> _remember(
    List<String> keys, {
    required String planId,
    required String couponCode,
  }) async {
    await _putAll(_plansStorageKey, keys, planId);
    await _putAll(_couponsStorageKey, keys, couponCode);
  }

  Future<void> _forget(List<String> keys) => _serialize(() async {
    await _removeAll(_plansStorageKey, keys);
    await _removeAll(_couponsStorageKey, keys);
  });

  /// No-op when [value] is empty, so an absent plan/coupon never overwrites a
  /// previously stored one.
  Future<void> _putAll(
    String storageKey,
    List<String> keys,
    String value,
  ) async {
    if (value.isEmpty) return;
    final map = await _storage().getStringMap(storageKey);
    for (final key in keys) {
      map[key] = value;
    }
    await _storage().setStringMap(storageKey, map);
  }

  Future<void> _removeAll(String storageKey, List<String> keys) async {
    final map = await _storage().getStringMap(storageKey);
    var changed = false;
    for (final key in keys) {
      changed = map.remove(key) != null || changed;
    }
    if (changed) {
      await _storage().setStringMap(storageKey, map);
    }
  }
}
