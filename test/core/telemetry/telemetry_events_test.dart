import 'package:flutter_test/flutter_test.dart';
import 'package:lantern/core/telemetry/telemetry.dart';

void main() {
  test('checkout events have names radiance accepts', () {
    final pattern = RegExp(r'^[a-z][a-z_]*(\.[a-z][a-z_]*)*$');
    for (final event in CheckoutEvent.values) {
      expect(event.appEventName, startsWith('checkout.'));
      expect(pattern.hasMatch(event.appEventName), isTrue, reason: event.tag);
      expect(event.appEventName.length, lessThanOrEqualTo(64));
    }
  });

  test('checkout flow follows the account', () {
    expect(userTier(isPro: true, isExpired: false), 'pro');
    expect(userTier(isPro: false, isExpired: true), 'expired');
    expect(userTier(isPro: false, isExpired: false), 'free');
    expect(checkoutFlow('pro', loggedIn: true), 'renew');
    expect(checkoutFlow('expired', loggedIn: true), 'renew');
    expect(checkoutFlow('free', loggedIn: true), 'upgrade');
    expect(checkoutFlow('free', loggedIn: false), 'sign_up');
  });

  test('data cap state comes from the share of the cap used', () {
    expect(dataCapState(capped: false, used: 9, allotted: 10), 'none');
    expect(dataCapState(capped: true, used: 0, allotted: 0), 'available');
    expect(dataCapState(capped: true, used: 5, allotted: 10), 'available');
    expect(dataCapState(capped: true, used: 8, allotted: 10), 'low');
    expect(dataCapState(capped: true, used: 12, allotted: 10), 'exhausted');
  });

  test('event tags are unique', () {
    final tags = CheckoutEvent.values.map((e) => e.tag).toList();
    expect(tags.toSet().length, tags.length);
  });
}
