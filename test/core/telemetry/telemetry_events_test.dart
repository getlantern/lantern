import 'package:flutter_test/flutter_test.dart';
import 'package:lantern/core/telemetry/telemetry.dart';

void main() {
  test('webview results map to funnel outcomes', () {
    expect(webviewOutcome(true), 'completed');
    expect(webviewOutcome(false), 'cancelled');
    expect(webviewOutcome(null), 'closed');
  });

  test('event tags are unique', () {
    final tags = CheckoutEvent.values.map((e) => e.tag).toList();
    expect(tags.toSet().length, tags.length);
  });

  test('webview close reports the outcome and how long it was open', () {
    expect(
      webviewClosedProperties(
        'shepherd-wechat',
        null,
        const Duration(seconds: 95),
      ),
      {'provider': 'shepherd-wechat', 'outcome': 'closed', 'seconds_open': 95},
    );
  });
}
