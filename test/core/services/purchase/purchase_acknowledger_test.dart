import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:lantern/core/services/purchase/purchase_acknowledger.dart';
import 'package:lantern/core/utils/failure.dart';

PurchaseDetails _purchase({
  String productID = '1y_sub',
  String purchaseID = 'txn-1',
  String receipt = 'server-receipt',
}) => PurchaseDetails(
  purchaseID: purchaseID,
  productID: productID,
  transactionDate: '1000',
  status: PurchaseStatus.purchased,
  verificationData: PurchaseVerificationData(
    localVerificationData: 'local',
    serverVerificationData: receipt,
    source: 'test',
  ),
);

Failure _failure() =>
    Failure(error: 'boom', localizedErrorMessage: 'boom');

/// Collects callback invocations so tests can assert exact counts.
class _Recorder {
  int success = 0;
  int error = 0;
  int acknowledged = 0;
}

void main() {
  late _Recorder rec;

  setUp(() => rec = _Recorder());

  /// Builds an acknowledger with sensible fakes; each collaborator is
  /// overridable per test.
  PurchaseAcknowledger build({
    required ReceiptAcknowledger acknowledgeReceipt,
    Future<bool> Function(PurchaseDetails)? isReceiptConfirmed,
    List<Duration>? retryDelays,
    int? maxRetries,
  }) => PurchaseAcknowledger(
    acknowledgeReceipt: acknowledgeReceipt,
    retryKeyFor: (p) => p.purchaseID ?? p.productID,
    isReceiptConfirmed: isReceiptConfirmed ?? (_) async => false,
    onAcknowledged: (_) async => rec.acknowledged++,
    retryDelays: retryDelays ?? const [Duration(milliseconds: 5)],
    maxRetries: maxRetries,
  );

  test('confirms on the first try: finalizes and fires onSuccess once', () async {
    final ack = build(
      acknowledgeReceipt: ({required purchaseToken, required planId, required couponCode}) async =>
          right('ok'),
    );

    await ack.acknowledge(
      _purchase(),
      planId: '1y-usd-10',
      couponCode: '',
      onSuccess: (_) => rec.success++,
      onError: (_) => rec.error++,
    );

    expect(rec.acknowledged, 1);
    expect(rec.success, 1);
    expect(rec.error, 0);
  });

  test('a confirmed receipt survives a lost acknowledgment response', () async {
    final ack = build(
      acknowledgeReceipt: ({required purchaseToken, required planId, required couponCode}) async =>
          left(_failure()),
      isReceiptConfirmed: (purchase) async => purchase.purchaseID == 'txn-1',
    );

    await ack.acknowledge(
      _purchase(),
      planId: '1y-usd-10',
      couponCode: '',
      onSuccess: (_) => rec.success++,
      onError: (_) => rec.error++,
    );

    expect(rec.acknowledged, 1);
    expect(rec.success, 1);
    expect(rec.error, 0);
  });

  testWidgets('a failed receipt check still schedules retries', (tester) async {
    var attempts = 0;
    final ack = build(
      acknowledgeReceipt: ({
        required purchaseToken,
        required planId,
        required couponCode,
      }) async => ++attempts < 3 ? left(_failure()) : right('ok'),
      isReceiptConfirmed: (_) async => throw StateError('bad account data'),
      maxRetries: 2,
    );
    final purchase = _purchase();
    await ack.acknowledge(
      purchase,
      planId: '1y-usd-10',
      couponCode: '',
      onSuccess: (_) => fail('receipt still unconfirmed'),
      onError: (_) => rec.error++,
      onRetrySuccess: (_) => rec.success++,
      onRetryExhausted: fail,
    );

    await tester.pump(const Duration(milliseconds: 5));
    expect(ack.isPending(purchase), isTrue);
    expect(rec.acknowledged, 0);
    await tester.pump(const Duration(milliseconds: 5));
    expect(ack.isPending(purchase), isFalse);
    expect(attempts, 3);
    expect(rec.acknowledged, 1);
    expect(rec.success, 1);
    expect(rec.error, 1);
  });

  test('transient failure then background-retry success', () async {
    var calls = 0;
    final ack = build(
      acknowledgeReceipt: ({required purchaseToken, required planId, required couponCode}) async {
        calls++;
        return calls == 1 ? left(_failure()) : right('ok');
      },
    );

    await ack.acknowledge(
      _purchase(),
      planId: '1y-usd-10',
      couponCode: '',
      onSuccess: (_) => rec.success++,
      onError: (_) => rec.error++,
    );

    // Initial attempt failed: user was told once, transaction not yet finalized.
    expect(rec.error, 1);
    expect(rec.acknowledged, 0);

    // Let the scheduled retry fire.
    await Future<void>.delayed(const Duration(milliseconds: 40));

    expect(calls, 2);
    expect(rec.acknowledged, 1); // retry finalized the transaction
    expect(rec.success, 0); // background retries stay silent
    expect(rec.error, 1); // no second error surfaced
  });

  test('empty receipt is treated as a failure and surfaced once', () async {
    var receiptCalls = 0;
    final ack = build(
      acknowledgeReceipt: ({required purchaseToken, required planId, required couponCode}) async {
        receiptCalls++;
        return right('ok');
      },
      isReceiptConfirmed: (_) async => true,
      retryDelays: const [Duration(seconds: 30)], // don't fire during the test
    );

    await ack.acknowledge(
      _purchase(receipt: ''),
      planId: '1y-usd-10',
      couponCode: '',
      onSuccess: (_) => rec.success++,
      onError: (_) => rec.error++,
    );

    expect(receiptCalls, 0); // never hit the backend with an empty receipt
    expect(rec.error, 1);
    expect(rec.acknowledged, 0);
    ack.dispose(); // cancel the pending retry timer
  });

  test('a thrown backend error is retried, not propagated', () async {
    var calls = 0;
    final ack = build(
      acknowledgeReceipt: ({required purchaseToken, required planId, required couponCode}) async {
        calls++;
        if (calls == 1) throw Exception('network down');
        return right('ok');
      },
    );

    // Must not throw out of acknowledge().
    await ack.acknowledge(
      _purchase(),
      planId: '1y-usd-10',
      couponCode: '',
      onSuccess: (_) => rec.success++,
      onError: (_) => rec.error++,
    );

    expect(rec.error, 1); // surfaced once
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(calls, 2); // retried
    expect(rec.acknowledged, 1); // and succeeded
  });

  testWidgets('only the original checkout gets retry exhaustion once', (
    tester,
  ) async {
    var calls = 0;
    final ack = build(
      acknowledgeReceipt: ({
        required purchaseToken,
        required planId,
        required couponCode,
      }) async {
        calls++;
        return left(_failure());
      },
      maxRetries: 2,
    );
    final purchase = _purchase();
    final errors = <String>[];
    final exhausted = <String>[];
    await ack.acknowledge(
      purchase,
      planId: '1y-usd-10',
      couponCode: '',
      onSuccess: (_) => fail('unexpected success'),
      onError: errors.add,
      onRetryExhausted: exhausted.add,
    );
    await ack.acknowledge(
      purchase,
      planId: '1y-usd-10',
      couponCode: '',
      onSuccess: (_) => fail('unexpected success'),
      onError: fail,
      onRetryExhausted: fail,
    );
    await tester.pump(const Duration(milliseconds: 5));
    expect(errors, [PurchaseAcknowledger.retryMessage]);
    expect(exhausted, isEmpty);
    expect(ack.isPending(purchase), isTrue);

    await tester.pump(const Duration(milliseconds: 5));
    expect(ack.isPending(purchase), isFalse);
    await tester.pump(const Duration(seconds: 1));
    expect(calls, 3);
    expect(rec.acknowledged, 0);
    expect(errors, [PurchaseAcknowledger.retryMessage]);
    expect(exhausted, [PurchaseAcknowledger.retryExhaustedMessage]);
  });

  test('a duplicate in-flight acknowledge for the same purchase is ignored', () async {
    final completer = Completer<Either<Failure, String>>();
    final ack = build(
      acknowledgeReceipt: ({required purchaseToken, required planId, required couponCode}) =>
          completer.future,
    );

    final purchase = _purchase();
    // Start one (does not complete yet), then a second for the same key.
    final first = ack.acknowledge(
      purchase,
      planId: '1y-usd-10',
      couponCode: '',
      onSuccess: (_) => rec.success++,
      onError: (_) => rec.error++,
    );
    await ack.acknowledge(
      purchase,
      planId: '1y-usd-10',
      couponCode: '',
      onSuccess: (_) => rec.success++,
      onError: (_) => rec.error++,
    );

    completer.complete(right('ok'));
    await first;

    expect(rec.success, 1); // only the first attempt ran
    expect(rec.acknowledged, 1);
  });
}
