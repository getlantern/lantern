import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:lantern/core/services/app_purchase.dart';
import 'package:lantern/core/utils/failure.dart';
import 'package:lantern/features/plans/checkout_funnel.dart';
import 'package:lantern/core/telemetry/telemetry.dart';
import 'package:lantern/lantern/lantern_service.dart';

class _Service extends Fake implements LanternService {
  final sent = <(String, Map<String, String>)>[];

  @override
  Future<Either<Failure, Unit>> recordAppEvent(
    String name,
    Map<String, String> attributes,
  ) async {
    sent.add((name, attributes));
    return right(unit);
  }
}

class _Broken extends Fake implements LanternService {}

void main() {
  tearDown(Telemetry.reset);

  test('funnel events go to radiance once initialised, others never', () {
    final service = _Service();
    Telemetry.track(CheckoutEvent.paymentStarted, {'provider': 'stripe'});
    expect(service.sent, isEmpty);

    Telemetry.init(service);
    Telemetry.track(CheckoutEvent.paymentFailed, {
      'provider': 'stripe',
      'reason': 'server_error',
      'time_open': '<10s',
    });
    Telemetry.track(AndroidSideloadUpdateTelemetryEvent.checkResult);
    expect(service.sent.single.$1, 'checkout.payment_failed');
    expect(service.sent.single.$2, {
      'payment.provider': 'stripe',
      'error.type': 'server_error',
      'time_open': '<10s',
    });
  });

  test('a deferred store purchase reports each outcome once', () {
    final service = _Service();
    Telemetry.init(service);
    final payment = CheckoutPayment(null, provider: 'play_store', plan: '1y');
    payment.storeError(AppPurchase.purchasePending);
    payment.storeError(AppPurchase.verificationPending);
    payment.storePurchased();
    payment.storePurchased();
    payment.finish(CheckoutEvent.completed);
    payment.finish(CheckoutEvent.completed);
    payment.storeError('late error');
    expect(service.sent.map((event) => event.$1), [
      'checkout.payment_started',
      'checkout.store_purchase_completed',
      'checkout.completed',
    ]);
    for (final (_, attributes) in service.sent) {
      expect(attributes, {
        'payment.plan': '1y',
        'payment.provider': 'play_store',
      });
    }
  });

  test('cancel and start errors cannot double count one payment', () {
    final service = _Service();
    Telemetry.init(service);
    final payment = CheckoutPayment(null, provider: 'app_store');
    payment.storeError(AppPurchase.purchaseCanceled);
    payment.failed('start_error');
    expect(service.sent.map((event) => event.$1), [
      'checkout.payment_started',
      'checkout.payment_cancelled',
    ]);
  });

  test('a failing service does not throw into the caller', () {
    Telemetry.init(_Broken());
    Telemetry.track(CheckoutEvent.paymentStarted);
  });

  test('app event attributes carry every property as a string', () {
    expect(
      appEventAttributes({
        'provider': 'shepherd-wechat',
        'plan': '1y-usd-10',
        'reason': 'server_error',
        'outcome': 'closed',
        'time_open': '10-59s',
        'unconfirmed_close': true,
        'methods': ['stripe', 'alipay'],
        'currency': null,
      }),
      {
        'payment.provider': 'shepherd-wechat',
        'payment.plan': '1y-usd-10',
        'error.type': 'server_error',
        'outcome': 'closed',
        'time_open': '10-59s',
        'unconfirmed_close': 'true',
        'methods': 'stripe,alipay',
      },
    );
  });
}
