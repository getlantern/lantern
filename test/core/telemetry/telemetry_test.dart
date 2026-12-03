import 'package:flutter_test/flutter_test.dart';
import 'package:lantern/core/telemetry/telemetry.dart';

void main() {
  test('telemetry lines drop null properties and encode the rest as JSON', () {
    expect(
      telemetryLine('checkout_started', {
        'provider': 'shepherd-wechat',
        'plan': null,
        'methods': ['shepherd-wechat', 'stripe'],
        'seconds_open': 42,
      }),
      'telemetry event=checkout_started properties='
      '{"provider":"shepherd-wechat","methods":["shepherd-wechat","stripe"],'
      '"seconds_open":42}',
    );
  });

  test('values JSON cannot encode are logged as strings', () {
    expect(
      telemetryLine('checkout_started', {'open': const Duration(seconds: 2)}),
      'telemetry event=checkout_started properties={"open":"0:00:02.000000"}',
    );
  });

  test('app event attributes keep only what radiance accepts', () {
    expect(
      appEventAttributes({
        'provider': 'shepherd-wechat',
        'plan': '1y-usd-10',
        'reason': 'server_error',
        'outcome': 'closed',
        'seconds_open': 42,
      }),
      {
        'payment.provider': 'shepherd-wechat',
        'payment.plan': '1y-usd-10',
        'error.type': 'server_error',
      },
    );
  });

  test('app event attributes drop values radiance would reject', () {
    expect(
      appEventAttributes({
        'provider': 'stripe',
        'plan': null,
        'reason': 'card was declined',
      }),
      {'payment.provider': 'stripe'},
    );
    expect(appEventAttributes({'plan': 'user-48213'}), isEmpty);
    expect(appEventAttributes({'plan': 'a' * 33}), isEmpty);
    expect(appEventAttributes({'reason': 'a@example.com'}), isEmpty);
  });
}
