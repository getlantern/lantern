import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_android/billing_client_wrappers.dart';
import 'package:in_app_purchase_android/in_app_purchase_android.dart';
import 'package:in_app_purchase_storekit/in_app_purchase_storekit.dart';
import 'package:in_app_purchase_storekit/store_kit_2_wrappers.dart';
import 'package:lantern/core/models/user.dart';
import 'package:lantern/core/services/app_purchase.dart';
import 'package:lantern/core/services/injection_container.dart' show sl;
import 'package:lantern/core/services/local_storage_service.dart';
import 'package:lantern/core/services/purchase/pending_purchase_store.dart';
import 'package:lantern/core/utils/country_code.dart';
import 'package:lantern/core/utils/failure.dart';
import 'package:lantern/core/utils/store_utils.dart';
import 'package:lantern/features/home/provider/country_code_notifier.dart';
import 'package:lantern/lantern/lantern_platform_service.dart';

final _product = ProductDetails(
  id: '1m_sub',
  title: 'Monthly',
  description: '',
  price: r'$1.00',
  rawPrice: 1,
  currencyCode: 'USD',
);

final _annual = ProductDetails(
  id: '1y_sub',
  title: 'Annual',
  description: '',
  price: r'$10.00',
  rawPrice: 10,
  currencyCode: 'USD',
);

PurchaseDetails _receipt(
  PurchaseStatus status, {
  String id = 'purchase-1',
  String? product,
  String? date = '1000',
  String token = 'receipt',
}) =>
    PurchaseDetails(
        purchaseID: id,
        productID: product ?? _product.id,
        transactionDate: date,
        status: status,
        verificationData: PurchaseVerificationData(
          localVerificationData: '',
          serverVerificationData: token,
          source: 'test',
        ),
      )
      ..pendingCompletePurchase =
          status == PurchaseStatus.purchased ||
          status == PurchaseStatus.restored;

class _Store extends Fake implements InAppPurchase {
  final updates = StreamController<List<PurchaseDetails>>.broadcast();
  Future<void>? loadingProducts;
  Future<void>? restoring;
  Future<void>? completing;
  BillingResponse? playResponse;
  int listeners = 0;
  int checkouts = 0;
  int restores = 0;
  final completions = <PurchaseDetails>[];

  @override
  Stream<List<PurchaseDetails>> get purchaseStream {
    listeners++;
    return updates.stream;
  }

  @override
  Future<ProductDetailsResponse> queryProductDetails(Set<String> ids) async {
    await loadingProducts;
    return ProductDetailsResponse(
      productDetails: [_product, _annual],
      notFoundIDs: [],
    );
  }

  @override
  Future<bool> buyNonConsumable({required PurchaseParam purchaseParam}) async {
    checkouts++;
    return true;
  }

  @override
  Future<void> restorePurchases({String? applicationUserName}) async {
    restores++;
    await restoring;
  }

  @override
  Future<void> completePurchase(PurchaseDetails purchase) {
    completions.add(purchase);
    final response = playResponse;
    if (response != null) {
      return Future<BillingResultWrapper>.value(
        BillingResultWrapper(responseCode: response),
      );
    }
    return completing ?? Future.value();
  }
}

class _Storage extends LocalStorageService {
  final maps = <String, Map<String, String>>{};
  Future<void>? saving;

  @override
  String? getString(String key) => null;

  @override
  Future<Map<String, String>> getStringMap(String key) async =>
      Map.of(maps[key] ?? {});

  @override
  Future<void> setStringMap(String key, Map<String, String> value) async {
    await saving;
    maps[key] = Map.of(value);
  }
}

class _Backend extends Fake implements LanternPlatformService {
  final receipts = <String>[];
  Future<Either<Failure, String>>? next;
  UserDataModel userData = const UserDataModel();

  @override
  Future<Either<Failure, UserResponseModel>> fetchUserData() async => right(
    UserResponseModel(
      legacyUserData: userData,
      legacyID: 1,
      legacyToken: 'token',
      emailConfirmed: true,
      success: true,
    ),
  );

  @override
  Future<Either<Failure, String>> acknowledgeInAppPurchase({
    required String purchaseToken,
    required String planId,
    String couponCode = '',
  }) async {
    receipts.add('$purchaseToken:$planId:$couponCode');
    final response = next;
    next = null;
    return response ?? right('ok');
  }
}

void main() {
  late _Store store;
  late _Storage storage;
  late PendingPurchaseStore pending;
  late _Backend backend;
  late AppPurchase purchases;
  late ProviderContainer container;
  late List<String> errors;
  late List<PurchaseDetails> successes;

  setUp(() {
    CountryCode.update('');
    store = _Store();
    storage = _Storage();
    pending = PendingPurchaseStore(() => storage);
    backend = _Backend();
    purchases = AppPurchase(
      inAppPurchase: store,
      pendingStore: pending,
      canUseBilling: () =>
          resolvePlayBillingAvailability(isAndroid: true, isStoreVersion: true),
    );
    sl.registerSingleton<LocalStorageService>(storage);
    sl.registerSingleton<LanternPlatformService>(backend);
    sl.registerSingleton<AppPurchase>(purchases);
    container = ProviderContainer();
    errors = [];
    successes = [];
  });

  tearDown(() async {
    container.dispose();
    await store.updates.close();
    await sl.reset();
    CountryCode.update('');
  });

  void changeCountry(String country) {
    container.read(countryCodeProvider.notifier).update(country);
  }

  Future<void> checkout() => purchases.startSubscription(
    plan: '1m-usd-10',
    couponCode: 'AFF20',
    onSuccess: successes.add,
    onError: errors.add,
  );

  for (final country in ['CN', 'RU', 'IR']) {
    testWidgets('$country update preserves an active checkout', (tester) async {
      await checkout();
      expect(store.checkouts, 1);
      changeCountry(country);

      final receipt = _receipt(PurchaseStatus.purchased);
      expect((await pending.metadataFor(receipt)).planId, '1m-usd-10');
      expect((await pending.metadataFor(receipt)).couponCode, 'AFF20');
      store.updates.add([receipt]);
      await tester.pump();
      expect(backend.receipts, ['receipt:1m-usd-10:AFF20']);
      expect(store.completions, [receipt]);
      expect(successes, [receipt]);
      expect(errors, isEmpty);
      expect((await pending.metadataFor(receipt)).planId, isNull);
      expect((await pending.metadataFor(receipt)).couponCode, isNull);
    });

    testWidgets('$country allows a new checkout', (tester) async {
      changeCountry(country);
      await checkout();

      expect(store.checkouts, 1);
      expect(store.listeners, 1);
      expect(errors, isEmpty);
      expect(
        (await pending.metadataFor(_receipt(PurchaseStatus.purchased))).planId,
        '1m-usd-10',
      );
    });
  }

  for (final status in [PurchaseStatus.canceled, PurchaseStatus.error]) {
    testWidgets('country update still delivers $status', (tester) async {
      await checkout();
      changeCountry('CN');
      final receipt = _receipt(status);
      if (status == PurchaseStatus.error) {
        receipt.error = IAPError(
          source: 'test',
          code: 'billing_error',
          message: 'Payment declined',
        );
      }
      store.updates.add([receipt]);
      await tester.pump();
      expect(errors, [
        status == PurchaseStatus.canceled
            ? 'Purchase canceled'
            : 'Payment declined',
      ]);
      expect(successes, isEmpty);
      expect(store.completions, isEmpty);
      expect(backend.receipts, isEmpty);
      expect((await pending.metadataFor(receipt)).planId, isNull);
      expect((await pending.metadataFor(receipt)).couponCode, isNull);
    });
  }

  testWidgets('pending payment completes after a country update', (
    tester,
  ) async {
    await checkout();
    store.updates.add([_receipt(PurchaseStatus.pending)]);
    await tester.pump();
    expect(errors.single, contains('pending'));
    expect(successes, isEmpty);
    expect(store.completions, isEmpty);
    expect(backend.receipts, isEmpty);
    changeCountry('CN');
    final receipt = _receipt(PurchaseStatus.purchased);
    expect((await pending.metadataFor(receipt)).planId, '1m-usd-10');
    expect((await pending.metadataFor(receipt)).couponCode, 'AFF20');
    store.updates.add([receipt]);
    await tester.pump();
    expect(errors.single, contains('pending'));
    expect(successes, [receipt]);
    expect(backend.receipts, ['receipt:1m-usd-10:AFF20']);
    expect(store.completions, [receipt]);
    expect((await pending.metadataFor(receipt)).planId, isNull);
    expect((await pending.metadataFor(receipt)).couponCode, isNull);
  });

  testWidgets(
    'a Play cancellation without a product ID releases the active checkout',
    (tester) async {
      await checkout();
      store.updates.add([
        _receipt(PurchaseStatus.canceled, id: '', product: ''),
      ]);
      await tester.pump();
      expect(errors, [AppPurchase.purchaseCanceled]);
      expect(
        (await pending.metadataFor(_receipt(PurchaseStatus.purchased))).planId,
        isNull,
      );
      await checkout();
      expect(store.checkouts, 2);
    },
  );

  testWidgets('a second start cannot displace a pending store payment', (
    tester,
  ) async {
    await checkout();
    store.updates.add([_receipt(PurchaseStatus.pending)]);
    await tester.pump();
    final rejected = <String>[];
    await purchases.startSubscription(
      plan: '1m-usd-20',
      onSuccess: (_) => fail('wrong checkout'),
      onError: rejected.add,
    );
    expect(rejected, hasLength(1));
    expect(store.checkouts, 1);
    final receipt = _receipt(PurchaseStatus.purchased);
    store.updates.add([receipt]);
    await tester.pump();
    expect(successes, [receipt]);
    expect(backend.receipts, ['receipt:1m-usd-10:AFF20']);
  });

  testWidgets('an unnamed Play cancellation only closes the visible sheet', (
    tester,
  ) async {
    await checkout();
    store.updates.add([_receipt(PurchaseStatus.pending)]);
    await tester.pump();
    final annualErrors = <String>[];
    await purchases.startSubscription(
      plan: '1y-usd-10',
      onSuccess: (_) => fail('Annual checkout was cancelled'),
      onError: annualErrors.add,
    );
    store.updates.add([_receipt(PurchaseStatus.canceled, id: '', product: '')]);
    await tester.pump();
    expect(annualErrors, [AppPurchase.purchaseCanceled]);

    final receipt = _receipt(PurchaseStatus.purchased);
    store.updates.add([receipt]);
    await tester.pump();
    expect(successes, [receipt]);
    expect(errors, [AppPurchase.purchasePending]);
    expect(backend.receipts, ['receipt:1m-usd-10:AFF20']);
  });

  test('a closed store stream releases the waiting checkout', () async {
    await checkout();
    await store.updates.close();
    expect(errors, hasLength(1));
    expect(
      (await pending.metadataFor(_receipt(PurchaseStatus.purchased))).planId,
      '1m-usd-10',
    );
  });

  for (final retry in [false, true]) {
    testWidgets(
      'a late ${retry ? "retry" : "ack"} belongs to its original checkout',
      (tester) async {
        final first = Completer<Either<Failure, String>>();
        backend.next = first.future;
        await checkout();
        final a = _receipt(PurchaseStatus.purchased);
        store.updates.add([a]);
        await tester.pump();
        expect(backend.receipts, ['receipt:1m-usd-10:AFF20']);

        if (retry) {
          first.complete(
            left(Failure(error: 'offline', localizedErrorMessage: 'offline')),
          );
          await tester.pump();
          expect(errors, [AppPurchase.verificationPending]);
        }

        final second = <PurchaseDetails>[];
        final coupon = retry ? '' : 'SECOND';
        await purchases.startSubscription(
          plan: '1m-usd-20',
          couponCode: coupon,
          onSuccess: second.add,
          onError: fail,
        );
        final b = _receipt(PurchaseStatus.purchased, id: 'purchase-2');
        store.updates.add([a]);
        await tester.pump();
        expect(backend.receipts, hasLength(1));
        if (retry) {
          await tester.pump(const Duration(seconds: 5));
          expect(backend.receipts.last, 'receipt:1m-usd-10:AFF20');
        } else {
          first.complete(right('ok'));
          await tester.pump();
        }
        expect(successes, [a]);
        expect(second, isEmpty);
        expect((await pending.metadataFor(b)).planId, '1m-usd-20');
        expect(
          (await pending.metadataFor(b)).couponCode,
          retry ? null : coupon,
        );
        store.updates.add([b]);
        await tester.pump();
        expect(successes, [a]);
        expect(second, [b]);
        expect(backend.receipts.last, 'receipt:1m-usd-20:$coupon');
        expect(store.completions, [a, b]);
      },
    );
  }

  Future<void> restore({List<PurchaseDetails>? into}) =>
      purchases.restorePurchases(
        onRestore: (receipt) async {
          (into ?? successes).add(receipt);
          return true;
        },
        onError: errors.add,
      );

  testWidgets('Play retries a rejected finish without acknowledging twice', (
    tester,
  ) async {
    store.playResponse = BillingResponse.error;
    await checkout();
    final receipt = _receipt(PurchaseStatus.purchased);
    store.updates.add([receipt]);
    await tester.pump();
    store.playResponse = BillingResponse.ok;
    store.updates.add([receipt, receipt]);
    await tester.pump();
    expect(backend.receipts, hasLength(1));
    expect(successes, [receipt]);
    expect(store.completions, [receipt, receipt]);
  });

  testWidgets(
    'a receipt arriving before launch cannot claim the saved checkout',
    (tester) async {
      final save = Completer<void>();
      storage.saving = save.future;
      final start = checkout();
      await tester.pump();
      expect(store.checkouts, 0);
      final old = _receipt(PurchaseStatus.purchased, id: 'prior');
      store.updates.add([old]);
      await tester.pump();
      save.complete();
      await start;
      await tester.pump();
      expect(store.checkouts, 1);
      expect(successes, isEmpty);
      expect(backend.receipts, ['receipt:1m-usd-10:']);
      final next = _receipt(PurchaseStatus.purchased);
      store.updates.add([next]);
      await tester.pump();
      expect(successes, [next]);
      expect(backend.receipts.last, 'receipt:1m-usd-10:AFF20');
    },
  );

  testWidgets('a checkout delivered during restore waits for the backend', (
    tester,
  ) async {
    final accepted = Completer<bool>();
    final restored = _receipt(PurchaseStatus.restored);
    await purchases.restorePurchases(
      onRestore: (_) => accepted.future,
      onError: fail,
    );
    store.updates.add([restored]);
    await tester.pump();
    await restore();
    expect(errors.single, contains('already in progress'));
    expect(store.restores, 1);

    await checkout();
    final paid = _receipt(PurchaseStatus.purchased);
    store.updates.add([paid]);
    await tester.pump();
    expect(backend.receipts, isEmpty);
    accepted.complete(true);
    await tester.pump();
    expect(successes, [paid]);
    expect(backend.receipts, ['receipt:1m-usd-10:AFF20']);
    expect(store.completions, [restored]);
    await restore();
    expect(store.restores, 2);
    store.updates.add([]);
    await tester.pump();
  });

  testWidgets(
    'empty Play results leave the checkout waiting for a real receipt',
    (tester) async {
      await checkout();
      store.updates.add([
        _receipt(PurchaseStatus.purchased, product: '', token: ''),
        _receipt(PurchaseStatus.purchased, product: ''),
        _receipt(PurchaseStatus.purchased, token: ''),
      ]);
      await tester.pump();
      expect(errors, isEmpty);
      expect(successes, isEmpty);
      expect(backend.receipts, isEmpty);
      expect(store.completions, isEmpty);

      final receipt = _receipt(PurchaseStatus.purchased);
      store.updates.add([receipt]);
      await tester.pump();
      expect(backend.receipts, ['receipt:1m-usd-10:AFF20']);
      expect(successes, [receipt]);
    },
  );

  testWidgets(
    'a receipt blocked by restore keeps the metadata it arrived with',
    (tester) async {
      await pending.rememberForProduct(_product.id, planId: '1m-usd-20');
      final accepted = Completer<bool>();
      await purchases.restorePurchases(
        onRestore: (_) => accepted.future,
        onError: fail,
      );
      store.updates.add([_receipt(PurchaseStatus.restored)]);
      await tester.pump();
      store.updates.add([_receipt(PurchaseStatus.purchased)]);
      await tester.pump();
      await checkout();
      accepted.complete(true);
      await tester.pump();
      expect(backend.receipts, ['receipt:1m-usd-20:']);
      expect(successes, isEmpty);
      final next = _receipt(PurchaseStatus.purchased, id: 'new');
      store.updates.add([next]);
      await tester.pump();
      expect(successes, [next]);
      expect(backend.receipts.last, 'receipt:1m-usd-10:AFF20');
    },
  );

  testWidgets('an old receipt cannot claim another checkout for the same SKU', (
    tester,
  ) async {
    await checkout();
    final first = _receipt(PurchaseStatus.purchased);
    store.updates.add([first]);
    await tester.pump();

    final second = <PurchaseDetails>[];
    await purchases.startSubscription(
      plan: '1m-usd-20',
      onSuccess: second.add,
      onError: fail,
    );
    store.updates.add([_receipt(PurchaseStatus.purchased)]);
    await tester.pump();
    expect(second, isEmpty);
    expect(backend.receipts, hasLength(1));
    final next = _receipt(PurchaseStatus.purchased, id: 'new');
    expect((await pending.metadataFor(next)).planId, '1m-usd-20');
    store.updates.add([next]);
    await tester.pump();
    expect(second, [next]);
    expect(store.completions, [first, next]);
    expect(backend.receipts.last, 'receipt:1m-usd-20:');
  });

  testWidgets('a SKU alone cannot identify a settled transaction', (
    tester,
  ) async {
    for (var i = 0; i < 2; i++) {
      await checkout();
      store.updates.add([
        _receipt(PurchaseStatus.purchased, id: '', date: null),
      ]);
      await tester.pump();
    }
    expect(successes, hasLength(2));
    expect(backend.receipts, hasLength(2));
  });

  testWidgets('retrying store completion cannot take over another checkout', (
    tester,
  ) async {
    await checkout();
    final finishing = Completer<void>();
    store.completing = finishing.future;
    final first = _receipt(PurchaseStatus.purchased);
    store.updates.add([first]);
    await tester.pump();
    finishing.completeError(StateError('store offline'));
    await tester.pump();
    expect(successes, [first]);

    store.completing = null;
    await checkout();
    final next = _receipt(PurchaseStatus.purchased, id: 'new');
    store.updates.add([first, next]);
    await tester.pump();
    expect(successes, [first, next]);
    expect(backend.receipts, hasLength(2));
    expect(store.completions, [first, first, next]);
  });

  testWidgets(
    'a recoverable stream error keeps checkout and restore callbacks',
    (tester) async {
      await checkout();
      final restores = <PurchaseDetails>[];
      await restore(into: restores);
      store.updates.addError(StateError('temporary store error'));
      await tester.pump();
      expect(errors, isEmpty);

      final bought = _receipt(PurchaseStatus.purchased);
      final old = _receipt(
        PurchaseStatus.restored,
        id: 'old',
        product: _annual.id,
      );
      store.updates.add([bought, old]);
      await tester.pump();
      expect(successes, [bought]);
      expect(restores, [old]);
      expect(backend.receipts, ['receipt:1m-usd-10:AFF20']);
    },
  );

  testWidgets('restore claims the whole batch before completing any receipt', (
    tester,
  ) async {
    final finish = Completer<void>();
    store.completing = finish.future;
    await restore();
    final first = _receipt(PurchaseStatus.restored);
    final other = _receipt(
      PurchaseStatus.restored,
      id: 'other',
      date: '2000',
      product: _annual.id,
    );
    store.updates.add([first, other, other]);
    await tester.pump();
    expect(store.completions, hasLength(1));

    await checkout();
    store.updates.add([first, other]);
    await tester.pump();
    expect(store.completions, hasLength(1));
    expect(backend.receipts, isEmpty);
    finish.complete();
    await tester.pump();
    expect(store.completions, [other]);
    expect(successes, [other]);
    final bought = _receipt(PurchaseStatus.purchased, id: 'new');
    store.updates.add([bought]);
    await tester.pump();
    expect(successes.last, bought);
    expect(backend.receipts, ['receipt:1m-usd-10:AFF20']);
  });

  testWidgets(
    'a restore waits for backend acceptance before finishing an order',
    (tester) async {
      final accepted = Completer<bool>();
      final order = _receipt(PurchaseStatus.restored);
      await purchases.restorePurchases(
        onRestore: (_) => accepted.future,
        onError: fail,
      );
      store.updates.add([order]);
      await tester.pump();
      expect(store.completions, isEmpty);
      accepted.complete(false);
      await tester.pump();
      expect(store.completions, isEmpty);

      await restore();
      store.updates.add([order]);
      await tester.pump();
      expect(successes, [order]);
      expect(store.completions, [order]);
    },
  );

  testWidgets(
    'a restore query cannot displace an open checkout for the same order',
    (tester) async {
      await checkout();
      await restore();
      final order = _receipt(PurchaseStatus.restored);
      store.updates.add([order]);
      await tester.pump();
      expect(store.completions, isEmpty);
      expect(successes, isEmpty);
      final paid = _receipt(PurchaseStatus.purchased);
      store.updates.add([paid, paid]);
      await tester.pump();
      expect(successes, [paid]);
      expect(backend.receipts, ['receipt:1m-usd-10:AFF20']);
      expect(store.completions, [paid]);
      await tester.pump(const Duration(seconds: 10));
      expect(errors.single, contains('No previous purchases'));
    },
  );

  testWidgets('finishing a restore does not count as checkout acknowledgment', (
    tester,
  ) async {
    await restore();
    final restored = _receipt(PurchaseStatus.restored);
    store.updates.add([restored]);
    await tester.pump();
    expect(store.completions, [restored]);

    await checkout();
    final paid = _receipt(PurchaseStatus.purchased);
    store.updates.add([restored, paid, paid]);
    await tester.pump();
    expect(backend.receipts, ['receipt:1m-usd-10:AFF20']);
    expect(successes, [restored, paid]);
    expect(store.completions, [restored]);
  });

  testWidgets(
    'a replay uses its own plan without borrowing the new checkout coupon',
    (tester) async {
      final replay = _receipt(PurchaseStatus.purchased, id: 'older');
      await pending.rememberForPurchase(replay, planId: '1m-usd-20');
      await checkout();
      store.updates.add([replay]);
      await tester.pump();
      expect(backend.receipts, ['receipt:1m-usd-20:']);
      expect(successes, isEmpty);
      final paid = _receipt(PurchaseStatus.purchased);
      store.updates.add([paid]);
      await tester.pump();
      expect(backend.receipts.last, 'receipt:1m-usd-10:AFF20');
      expect(successes, [paid]);
    },
  );

  testWidgets('a restore skips a purchase waiting for acknowledgment', (
    tester,
  ) async {
    final ack = Completer<Either<Failure, String>>();
    backend.next = ack.future;
    await checkout();
    final bought = _receipt(PurchaseStatus.purchased);
    store.updates.add([bought]);
    await tester.pump();
    await restore();
    final old = _receipt(
      PurchaseStatus.restored,
      id: 'old',
      product: _annual.id,
    );
    store.updates.add([_receipt(PurchaseStatus.restored), old]);
    await tester.pump();
    expect(store.completions, [old]);
    expect(successes, [old]);
    ack.complete(right('ok'));
    await tester.pump();
    expect(store.completions, [old, bought]);
    expect(successes, [old, bought]);
  });

  testWidgets('a pending payment cannot fail a restore or block the next one', (
    tester,
  ) async {
    await restore();
    store.updates.add([_receipt(PurchaseStatus.pending)]);
    await tester.pump();
    expect(errors, isEmpty);
    final receipt = _receipt(PurchaseStatus.restored, id: 'old');
    store.updates.add([receipt]);
    await tester.pump();
    expect(successes, [receipt]);
    await tester.pump(const Duration(seconds: 10));
    expect(errors, isEmpty);

    await restore();
    store.updates.add([_receipt(PurchaseStatus.pending)]);
    await tester.pump(const Duration(seconds: 10));
    expect(errors.single, contains('No previous purchases'));
    await restore();
    store.updates.add([receipt]);
    await tester.pump();
    expect(successes, [receipt, receipt]);
    expect(errors, hasLength(1));
  });

  testWidgets('Play can label an unpaid order as restored', (tester) async {
    final order = GooglePlayPurchaseDetails.fromPurchase(
      const PurchaseWrapper(
        orderId: '',
        packageName: 'test',
        purchaseTime: 1000,
        purchaseToken: 'unpaid',
        signature: '',
        products: ['1m_sub'],
        isAutoRenewing: false,
        originalJson: '',
        isAcknowledged: false,
        purchaseState: PurchaseStateWrapper.pending,
      ),
    ).single..status = PurchaseStatus.restored;
    await restore();
    store.updates.add([order]);
    await tester.pump();
    expect(errors, isEmpty);
    expect(store.completions, isEmpty);
    expect(successes, isEmpty);
    await tester.pump(const Duration(seconds: 10));
    expect(errors.single, contains('No previous purchases'));
    expect(backend.receipts, isEmpty);
  });

  testWidgets('a Pro renewal must reach the backend even after a restart', (
    tester,
  ) async {
    backend.userData = const UserDataModel(userLevel: 'pro', expiration: 1000);
    await pending.rememberForProduct(_product.id, planId: '1m-usd-20');
    purchases.init();
    final receipt = _receipt(PurchaseStatus.purchased);
    store.updates.add([receipt]);
    await tester.pump();
    expect(backend.receipts, ['receipt:1m-usd-20:']);
    expect(store.completions, [receipt]);
  });

  testWidgets('unchanged Pro access cannot confirm a failed renewal', (
    tester,
  ) async {
    backend.userData = const UserDataModel(userLevel: 'pro', expiration: 1000);
    backend.next = Future.value(
      left(Failure(error: 'offline', localizedErrorMessage: 'offline')),
    );
    await checkout();
    final receipt = _receipt(PurchaseStatus.purchased);
    store.updates.add([receipt]);
    await tester.pump();
    expect(backend.receipts, ['receipt:1m-usd-10:AFF20']);
    expect(errors, [AppPurchase.verificationPending]);
    expect(store.completions, isEmpty);
    expect(successes, isEmpty);
    await tester.pump(const Duration(seconds: 5));
    expect(backend.receipts, hasLength(2));
    expect(store.completions, [receipt]);
    expect(successes, [receipt]);
  });

  group('StoreKit renewal after a failed acknowledgment', () {
    const previousEnd = 2000000000;
    const newEnd = previousEnd + 30 * 86400;
    for (final (description, id, endAt, retry) in [
      ('accepts the matching renewal', '1001', newEnd, false),
      ('retries an unchanged subscription', '1001', previousEnd, true),
      ('retries a different subscription', '1002', newEnd, true),
    ]) {
      testWidgets(description, (tester) async {
        backend.userData = UserDataModel(
          userLevel: 'pro',
          expiration: endAt,
          subscriptionData: SubscriptionDataModel(
            provider: 'apple',
            status: 'active',
            subscriptionID: id,
            endAt: endAt,
          ),
        );
        backend.next = Future.value(
          left(Failure(error: 'offline', localizedErrorMessage: 'offline')),
        );
        await checkout();
        final transaction = SK2Transaction(
          id: '1002',
          originalId: '1001',
          productId: _product.id,
          purchaseDate: (previousEnd * 1000).toString(),
          expirationDate: (newEnd * 1000).toString(),
          appAccountToken: null,
        );
        final receipt = SK2PurchaseDetails(
          productID: transaction.productId,
          purchaseID: transaction.id,
          transactionDate: transaction.purchaseDate,
          expirationDate: transaction.expirationDate,
          sk2Transaction: transaction,
          status: PurchaseStatus.purchased,
          verificationData: _receipt(PurchaseStatus.purchased).verificationData,
        );
        store.updates.add([receipt]);
        await tester.pump();
        expect(backend.receipts, ['receipt:1m-usd-10:AFF20']);
        if (retry) {
          expect(errors, [AppPurchase.verificationPending]);
          expect(successes, isEmpty);
          expect(store.completions, isEmpty);
          await tester.pump(const Duration(seconds: 5));
          expect(backend.receipts, hasLength(2));
        } else {
          expect(errors, isEmpty);
        }
        expect(successes, [receipt]);
        expect(store.completions, [receipt]);
      });
    }
  });

  testWidgets('country update preserves an in-flight restore', (tester) async {
    final restoring = Completer<void>();
    store.restoring = restoring.future;
    final started = restore();
    await tester.pump();
    expect(store.restores, 1);
    changeCountry('CN');
    final receipt = _receipt(PurchaseStatus.restored);
    store.updates.add([receipt]);
    restoring.complete();
    await started;
    await tester.pump();
    expect(store.completions, [receipt]);
    expect(successes, [receipt]);
    expect(errors, isEmpty);
  });

  for (final phase in ['product loading', 'metadata storage']) {
    testWidgets('country update during $phase allows checkout', (tester) async {
      final ready = Completer<void>();
      if (phase == 'product loading') {
        store.loadingProducts = ready.future;
      } else {
        storage.saving = ready.future;
      }
      final started = checkout();
      await tester.pump();
      changeCountry('CN');
      ready.complete();
      await started;
      expect(store.checkouts, 1);
      final receipt = _receipt(PurchaseStatus.purchased);
      store.updates.add([receipt]);
      await tester.pump();
      expect(backend.receipts, ['receipt:1m-usd-10:AFF20']);
      expect(store.completions, [receipt]);
      expect(successes, [receipt]);
      expect(errors, isEmpty);
      expect((await pending.metadataFor(receipt)).planId, isNull);
      expect((await pending.metadataFor(receipt)).couponCode, isNull);
    });
  }

  testWidgets('country changes reuse the existing purchase listener', (
    tester,
  ) async {
    await checkout();
    purchases.init();
    changeCountry('CN');
    changeCountry('RU');
    changeCountry('IR');
    changeCountry('US');
    expect(store.listeners, 1);
    expect(store.updates.hasListener, isTrue);
    final receipt = _receipt(PurchaseStatus.purchased);
    store.updates.add([receipt]);
    await tester.pump();
    expect(backend.receipts, ['receipt:1m-usd-10:AFF20']);
    expect(store.completions, [receipt]);
    expect(successes, [receipt]);
    expect(errors, isEmpty);
  });
}
