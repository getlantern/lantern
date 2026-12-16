import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:lantern/core/utils/failure.dart';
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
      'seconds_open': 3,
    });
    Telemetry.track(AndroidSideloadUpdateTelemetryEvent.checkResult);
    expect(service.sent.single.$1, 'checkout.payment_failed');
    expect(service.sent.single.$2, {
      'payment.provider': 'stripe',
      'error.type': 'server_error',
      'seconds_open': '3',
    });
  });

  test('a failing service does not throw into the caller', () {
    Telemetry.init(_Broken());
    Telemetry.track(CheckoutEvent.paymentStarted);
  });

  test('common properties go on funnel events and the event can override', () {
    final service = _Service();
    Telemetry.init(service);
    Telemetry.commonProperties = {'user.tier': 'free', 'step': 'plans'};
    Telemetry.track(CheckoutEvent.exited, {'step': 'email'});
    expect(service.sent.single.$2, {'user.tier': 'free', 'step': 'email'});
  });

  test('a null property keeps the common value', () {
    final service = _Service();
    Telemetry.init(service);
    Telemetry.commonProperties = {'plan': '1y-usd-10'};
    Telemetry.track(CheckoutEvent.paymentStarted, {'plan': null});
    expect(service.sent.single.$2, {'payment.plan': '1y-usd-10'});
  });

  test('app event attributes carry every property as a string', () {
    expect(
      appEventAttributes({
        'provider': 'shepherd-wechat',
        'plan': '1y-usd-10',
        'reason': 'server_error',
        'outcome': 'closed',
        'seconds_open': 42,
        'unconfirmed_close': true,
        'methods': ['stripe', 'alipay'],
        'currency': null,
      }),
      {
        'payment.provider': 'shepherd-wechat',
        'payment.plan': '1y-usd-10',
        'error.type': 'server_error',
        'outcome': 'closed',
        'seconds_open': '42',
        'unconfirmed_close': 'true',
        'methods': 'stripe,alipay',
      },
    );
  });
}
