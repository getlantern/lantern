import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:lantern/core/services/local_storage_service.dart';
import 'package:lantern/core/services/logger_service.dart';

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

  static const _checkoutEventsKey = 'store_checkout_events';
  static const _maxReceipts = 32;
  static const _accepted = ':acknowledged:';
  Future<void>? _checkoutWrite;

  static const _plansStorageKey = 'pending_purchase_plans_json';
  static const _couponsStorageKey = 'pending_purchase_coupons_json';
  static const _productKeyPrefix = 'product:';
  static const _transactionKeyPrefix = 'transaction:';

  // --- Public API --------------------------------------------------------

  /// Remembers the plan/coupon at purchase initiation, keyed by product id only
  /// (no transaction id exists yet).
  Future<void> rememberForProduct(
    String productID, {
    String planId = '',
    String couponCode = '',
  }) async {
    await _remember(
      [_productKey(productID)],
      planId: planId,
      couponCode: couponCode,
    );
    if (planId.isNotEmpty) {
      await _updateCheckout<void>(null, (events) {
        events[_productKey(productID)] = planId;
      });
    }
  }

  /// Remembers the plan/coupon for a delivered purchase, keyed by both its
  /// transaction id (when present) and product id.
  Future<void> rememberForPurchase(
    PurchaseDetails purchase, {
    String planId = '',
    String couponCode = '',
  }) => _remember(_keysFor(purchase), planId: planId, couponCode: couponCode);

  Future<String?> planFor(PurchaseDetails purchase) =>
      _firstNonEmpty(_plansStorageKey, _keysFor(purchase));

  Future<String?> couponFor(PurchaseDetails purchase) =>
      _firstNonEmpty(_couponsStorageKey, _keysFor(purchase));

  Future<void> forgetPurchase(PurchaseDetails purchase) =>
      _forget(_keysFor(purchase));

  Future<void> forgetProduct(String productID) async {
    await _forget([_productKey(productID)]);
    await _updateCheckout<void>(null, (events) {
      events.remove(_productKey(productID));
    });
  }

  /// An old error, cancellation or already-owned store delivery must not clear
  /// the current checkout of the same product. Return true for a new delivery.
  Future<bool> cancelCheckout(PurchaseDetails purchase) =>
      _updateCheckout(true, (events) {
        final key = _receiptKey(purchase);
        if (key != null && events.containsKey(key)) return false;
        events.remove(_productKey(purchase.productID));
        if (key != null) _rememberReceipt(events, key, '');
        return true;
      });

  /// Record every identifiable delivery, including unsolicited receipts and
  /// restores. Only the first purchased delivery of a local checkout can claim it.
  Future<String?> storePurchase(
    PurchaseDetails purchase, {
    bool restoring = false,
  }) => _updateCheckout<String?>(null, (events) {
    final key = _receiptKey(purchase);
    if (key == null || events.containsKey(key)) return null;
    final plan = !restoring && purchase.status == PurchaseStatus.purchased
        ? events.remove(_productKey(purchase.productID))
        : null;
    _rememberReceipt(events, key, plan ?? '');
    return plan;
  });

  /// True when a settled receipt is delivered again during a newer checkout.
  Future<bool> confirmedBeforeCurrentCheckout(PurchaseDetails purchase) =>
      _updateCheckout(false, (events) {
        return events.containsKey(_productKey(purchase.productID)) &&
            events[_receiptKey(purchase)] == _accepted;
      });

  Future<String?> finishCheckout(
    PurchaseDetails purchase, {
    required bool receiptAccepted,
  }) => _updateCheckout<String?>(null, (events) {
    final key = _receiptKey(purchase);
    if (key == null) return null;
    final plan = events[key];
    if (plan == null || plan == _accepted) return null;
    events.remove(key);
    events[key] = receiptAccepted ? _accepted : '';
    return receiptAccepted && plan.isNotEmpty ? plan : null;
  });

  String? _receiptKey(PurchaseDetails purchase) {
    final key = _transactionKey(purchase);
    return key == null ? null : 'receipt:${sha256.convert(utf8.encode(key))}';
  }

  // Evict settled or unattributed receipts first. Abandoned retries must also
  // have a retention limit.
  void _rememberReceipt(Map<String, String> events, String key, String plan) {
    final receipts = events.keys
        .where((key) => key.startsWith('receipt:'))
        .toList();
    if (receipts.length >= _maxReceipts) {
      final oldest = receipts.firstWhere(
        (key) => events[key]!.isEmpty || events[key] == _accepted,
        orElse: () => receipts.first,
      );
      events.remove(oldest);
    }
    events[key] = plan;
  }

  // Serialize redeliveries during an outstanding backend call. Analytics
  // storage failures must never change the way the store processes a purchase.
  Future<T> _updateCheckout<T>(
    T fallback,
    T Function(Map<String, String>) change,
  ) {
    final result = (_checkoutWrite ?? Future<void>.value()).then((_) async {
      try {
        final storage = _storage();
        final saved = await storage.getStringMap(_checkoutEventsKey);
        final events = Map.of(saved);
        final value = change(events);
        if (!mapEquals(saved, events)) {
          await storage.setStringMap(_checkoutEventsKey, events);
        }
        return value;
      } catch (e) {
        appLogger.warning('Could not record store checkout progress: $e');
        return fallback;
      }
    });
    _checkoutWrite = result.then<void>((_) {});
    return result;
  }

  /// The most specific key for [purchase] (transaction id, else product id),
  /// used to dedupe in-flight acknowledgements and their retries.
  String retryKeyFor(PurchaseDetails purchase) => _keysFor(purchase).first;

  // --- Key derivation ----------------------------------------------------

  String _productKey(String productID) => '$_productKeyPrefix$productID';

  String? _transactionKey(PurchaseDetails purchase) {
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
  List<String> _keysFor(PurchaseDetails purchase) {
    final keys = <String>[_productKey(purchase.productID)];
    final transactionKey = _transactionKey(purchase);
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

  Future<void> _forget(List<String> keys) async {
    await _removeAll(_plansStorageKey, keys);
    await _removeAll(_couponsStorageKey, keys);
  }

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

  Future<String?> _firstNonEmpty(String storageKey, List<String> keys) async {
    final map = await _storage().getStringMap(storageKey);
    for (final key in keys) {
      final value = map[key];
      if (value != null && value.isNotEmpty) {
        return value;
      }
    }
    return null;
  }
}
