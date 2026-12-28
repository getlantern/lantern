import 'package:flutter_test/flutter_test.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:lantern/core/services/local_storage_service.dart';
import 'package:lantern/core/services/purchase/pending_purchase_store.dart';

/// In-memory [LocalStorageService] backing only the string-map API the store
/// uses. `_prefs` is `late` and never touched, so subclassing is safe.
class _FakeStorage extends LocalStorageService {
  final Map<String, Map<String, String>> maps = {};
  bool stopAfterWrite = false;

  @override
  Future<Map<String, String>> getStringMap(String key) async =>
      Map<String, String>.from(maps[key] ?? const {});

  @override
  Future<void> setStringMap(String key, Map<String, String> value) async {
    if (value.isEmpty) {
      maps.remove(key);
      return;
    }
    maps[key] = Map<String, String>.from(value);
    if (stopAfterWrite) throw StateError('interrupted after first write');
  }
}

PurchaseDetails _purchase({
  String productID = '1y_sub',
  String? purchaseID,
  String? transactionDate,
}) => PurchaseDetails(
  purchaseID: purchaseID,
  productID: productID,
  transactionDate: transactionDate,
  status: PurchaseStatus.purchased,
  verificationData: PurchaseVerificationData(
    localVerificationData: 'local',
    serverVerificationData: 'server',
    source: 'test',
  ),
);

void main() {
  late _FakeStorage storage;
  late PendingPurchaseStore store;

  setUp(() {
    storage = _FakeStorage();
    store = PendingPurchaseStore(() => storage);
  });

  group('rememberForPurchase / resolve', () {
    test('reads wait for both plan and coupon to be saved', () async {
      final purchase = _purchase(purchaseID: 'txn-1');
      final write = store.rememberForPurchase(
        purchase,
        planId: '1y-usd-10',
        couponCode: 'AFF20',
      );
      final read = store.metadataFor(purchase);
      await write;
      expect(await read, (
        planId: '1y-usd-10',
        couponCode: 'AFF20',
        hasTransaction: true,
      ));
    });

    test('stores under both the transaction and product keys', () async {
      final purchase = _purchase(purchaseID: 'txn-1');
      await store.rememberForPurchase(purchase, planId: '1y-usd-10');

      expect(storage.maps['pending_purchase_plans_json'], {
        'transaction:txn-1': '1y-usd-10',
        'product:1y_sub': '1y-usd-10',
        'coupon:transaction:txn-1': '',
        'coupon:product:1y_sub': '',
      });
    });

    test('a restart after the first write retains the full receipt', () async {
      final purchase = _purchase(purchaseID: 'txn-1');
      await store.rememberForProduct(
        purchase.productID,
        planId: '1y-usd-10',
        couponCode: 'AFF20',
      );
      storage.stopAfterWrite = true;
      await expectLater(
        store.rememberForPurchase(
          purchase,
          planId: '1y-usd-10',
          couponCode: 'AFF20',
        ),
        throwsStateError,
      );

      final reopened = PendingPurchaseStore(() => storage);
      expect(await reopened.metadataFor(purchase), (
        planId: '1y-usd-10',
        couponCode: 'AFF20',
        hasTransaction: true,
      ));
    });

    test('reads and clears coupons saved by older versions', () async {
      final purchase = _purchase(purchaseID: 'txn-1');
      storage.maps['pending_purchase_plans_json'] = {
        'transaction:txn-1': '1y-usd-10',
      };
      storage.maps['pending_purchase_coupons_json'] = {
        'transaction:txn-1': 'AFF20',
        'product:1y_sub': 'OLD',
      };
      expect((await store.metadataFor(purchase)).couponCode, 'AFF20');

      await store.rememberForProduct(purchase.productID, planId: '1y-usd-20');
      final next = _purchase(purchaseID: 'txn-2');
      expect((await store.metadataFor(next)).couponCode, isNull);
      await store.forgetPurchase(purchase);
      expect(storage.maps, isEmpty);
    });

    test('a replay without a coupon ignores a newer checkout coupon', () async {
      final first = _purchase(purchaseID: 'txn-1');
      await store.rememberForPurchase(first, planId: '1y-usd-10');
      await store.rememberForProduct(
        first.productID,
        planId: '1y-usd-20',
        couponCode: 'AFF20',
      );

      final reopened = PendingPurchaseStore(() => storage);
      expect(await reopened.metadataFor(first), (
        planId: '1y-usd-10',
        couponCode: null,
        hasTransaction: true,
      ));
      final second = _purchase(purchaseID: 'txn-2');
      expect(await reopened.metadataFor(second), (
        planId: '1y-usd-20',
        couponCode: 'AFF20',
        hasTransaction: false,
      ));
    });

    test(
      'resolves by product key when no transaction id was assigned',
      () async {
        // Remembered at initiation (product key only)...
        await store.rememberForProduct('1y_sub', planId: '1y-usd-10');
        // ...then delivered with a transaction id.
        final delivered = _purchase(purchaseID: 'txn-1');

        expect((await store.metadataFor(delivered)).planId, '1y-usd-10');
      },
    );

    test('returns empty metadata when nothing was stored', () async {
      final purchase = _purchase(purchaseID: 'txn-1');
      expect(await store.metadataFor(purchase), (
        planId: null,
        couponCode: null,
        hasTransaction: false,
      ));
    });
  });

  group('empty values never overwrite', () {
    test('an empty coupon leaves a previously stored plan intact', () async {
      final purchase = _purchase(purchaseID: 'txn-1');
      await store.rememberForPurchase(purchase, planId: '1y-usd-10');
      // Re-remember with no coupon (the common "plan only" case).
      await store.rememberForPurchase(purchase, couponCode: '');

      final saved = await store.metadataFor(purchase);
      expect(saved.planId, '1y-usd-10');
      expect(saved.couponCode, isNull);
      expect(
        storage.maps.containsKey('pending_purchase_coupons_json'),
        isFalse,
      );
    });
  });

  group('forgetPurchase', () {
    test('clears both plan and coupon in lockstep', () async {
      final purchase = _purchase(purchaseID: 'txn-1');
      await store.rememberForPurchase(
        purchase,
        planId: '1y-usd-10',
        couponCode: 'AFF20',
      );

      await store.forgetPurchase(purchase);

      final saved = await store.metadataFor(purchase);
      expect(saved.planId, isNull);
      expect(saved.couponCode, isNull);
      expect(storage.maps, isEmpty);
    });

    test('leaves an unrelated purchase untouched', () async {
      final a = _purchase(productID: '1y_sub', purchaseID: 'txn-a');
      final b = _purchase(productID: '1m_sub', purchaseID: 'txn-b');
      await store.rememberForPurchase(a, planId: '1y-usd-10');
      await store.rememberForPurchase(b, planId: '1m-usd-10');

      await store.forgetPurchase(a);

      expect((await store.metadataFor(a)).planId, isNull);
      expect((await store.metadataFor(b)).planId, '1m-usd-10');
    });
  });

  group('retryKeyFor', () {
    test('prefers the transaction id', () {
      expect(
        store.retryKeyFor(_purchase(purchaseID: 'txn-1')),
        'transaction:txn-1',
      );
    });

    test('falls back to productID:date when there is no purchase id', () {
      expect(
        store.retryKeyFor(
          _purchase(productID: '1y_sub', transactionDate: '12345'),
        ),
        'transaction:1y_sub:12345',
      );
    });

    test('falls back to the product key when nothing identifies the txn', () {
      expect(
        store.retryKeyFor(_purchase(productID: '1y_sub')),
        'product:1y_sub',
      );
    });
  });
}
