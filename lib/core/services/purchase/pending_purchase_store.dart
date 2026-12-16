import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:lantern/core/services/local_storage_service.dart';

/// Persists the plan id and affiliate code chosen for an in-flight purchase, so
/// background acknowledge retries and post-restart re-delivery can still
/// attribute the sale.
///
/// Each purchase is keyed by its store transaction id when present, falling
/// back to the product id. Keep the original plan keys and store coupons
/// alongside them so one preferences write saves the whole checkout.
class PendingPurchaseStore {
  PendingPurchaseStore(this._storage);

  /// Resolved lazily so construction doesn't require [LocalStorageService] to
  /// be registered yet, and tests can inject a fake.
  final LocalStorageService Function() _storage;

  static const _metadataStorageKey = 'pending_purchase_plans_json';
  static const _legacyCouponsKey = 'pending_purchase_coupons_json';
  static const _productKeyPrefix = 'product:';
  static const _transactionKeyPrefix = 'transaction:';

  // Serialize updates and reads across overlapping receipts.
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
  }) => _remember([_productKey(productID)], planId, couponCode);

  /// Remembers the plan/coupon for a delivered purchase, keyed by both its
  /// transaction id (when present) and product id. Omit the product key if
  /// another checkout already owns it.
  Future<void> rememberForPurchase(
    PurchaseDetails purchase, {
    String planId = '',
    String couponCode = '',
    bool includeProduct = true,
  }) => _remember(
    _keysFor(purchase, includeProduct: includeProduct),
    planId,
    couponCode,
  );

  /// An older transaction with no coupon must not inherit one from a newer
  /// checkout for the same product. Use the product only before attribution.
  Future<({String? planId, String? couponCode, bool hasTransaction})>
  metadataFor(PurchaseDetails purchase) => _serialize(() async {
    final metadata = await _storage().getStringMap(_metadataStorageKey);
    final legacyCoupons = await _storage().getStringMap(_legacyCouponsKey);
    final transaction = transactionKeyFor(purchase);
    final hasTransaction =
        transaction != null &&
        (metadata.containsKey(transaction) ||
            metadata.containsKey(_couponKey(transaction)) ||
            legacyCoupons.containsKey(transaction));
    final key = hasTransaction ? transaction : _productKey(purchase.productID);
    final coupon = metadata[_couponKey(key)] ?? legacyCoupons[key];
    return (
      planId: metadata[key],
      couponCode: coupon == '' ? null : coupon,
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

  String _couponKey(String key) => 'coupon:$key';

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

  Future<void> _remember(List<String> keys, String planId, String couponCode) =>
      _serialize(() async {
        if (keys.isEmpty || (planId.isEmpty && couponCode.isEmpty)) return;
        final metadata = await _storage().getStringMap(_metadataStorageKey);
        for (final key in keys) {
          if (planId.isNotEmpty) metadata[key] = planId;
          // An explicit empty coupon supersedes any legacy coupon for this key.
          metadata[_couponKey(key)] = couponCode;
        }
        await _storage().setStringMap(_metadataStorageKey, metadata);
      });

  Future<void> _forget(List<String> keys) => _serialize(() async {
    await _removeAll(_legacyCouponsKey, keys);
    await _removeAll(_metadataStorageKey, [...keys, ...keys.map(_couponKey)]);
  });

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
