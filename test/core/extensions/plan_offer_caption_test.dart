import 'package:flutter_test/flutter_test.dart';
import 'package:i18n_extension/i18n_extension.dart' show Translations;
import 'package:lantern/core/extensions/plan.dart';
import 'package:lantern/core/localization/i18n.dart';
import 'package:lantern/core/services/app_purchase.dart';

StorePricingPhase _phase(
  String price,
  StorePeriodUnit unit, {
  int value = 1,
  int? cycles,
}) => (formatted: price, period: (value: value, unit: unit), cycles: cycles);

StorePrice _price(double amount, List<StorePricingPhase> phases) => (
  formatted: '\$$amount',
  amount: amount,
  currencyCode: 'USD',
  regular: r'$47.99',
  regularAmount: 47.99,
  monthly: null,
  offerPhases: phases,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    final previousTranslations = Localization.translations;
    final previousLocale = Localization.defaultLocale;
    addTearDown(() {
      Localization.translations = previousTranslations;
      Localization.defaultLocale = previousLocale;
    });
    Localization.translations = Translations.byLocale('en-US');
    Localization.defaultLocale = 'en_US';
    await Localization.loadTranslations();
  });

  test('a single upfront charge followed by annual renewal', () {
    expect(
      storeOfferCaptionFor([
        _phase(r'$34.99', StorePeriodUnit.year, cycles: 1),
        _phase(r'$47.99', StorePeriodUnit.year),
      ]),
      r'First year, then $47.99/year',
    );
  });

  test('a pay-as-you-go offer quotes the price of each payment', () {
    expect(
      storeOfferCaptionFor([
        _phase(r'$10.79', StorePeriodUnit.month, cycles: 2),
        _phase(r'$11.99', StorePeriodUnit.month),
      ]),
      r'$10.79/month for 2 months, then $11.99/month',
    );
  });

  test('a day-based trial followed by a paid multi-week intro and renewal', () {
    expect(
      storeOfferCaptionFor([
        _phase(r'$0.00', StorePeriodUnit.day, value: 7, cycles: 1),
        _phase(r'$2.99', StorePeriodUnit.week, value: 2, cycles: 2),
        _phase(r'$11.99', StorePeriodUnit.month),
      ]),
      r'First 7 days, then $2.99 every 2 weeks for 4 weeks, then $11.99/month',
    );
  });

  test('a one-off intermediate charge includes its price and duration', () {
    expect(
      storeOfferCaptionFor([
        _phase(r'$0.00', StorePeriodUnit.week, cycles: 1),
        _phase(r'$4.99', StorePeriodUnit.month, cycles: 1),
        _phase(r'$47.99', StorePeriodUnit.year),
      ]),
      r'First week, then $4.99 for 1 month, then $47.99/year',
    );
  });

  test('an offer on the same term reports its percent saving', () {
    expect(
      storeOfferPercentFor(
        _price(40.79, [
          _phase(r'$40.79', StorePeriodUnit.year, cycles: 1),
          _phase(r'$47.99', StorePeriodUnit.year),
        ]),
      ),
      15,
    );
  });

  test('savings require equivalent billing periods in either order', () {
    int savings(StoreBillingPeriod intro, StoreBillingPeriod renewal) {
      return storeOfferPercentFor(
        _price(40.79, [
          _phase(r'$40.79', intro.unit, value: intro.value, cycles: 1),
          _phase(r'$47.99', renewal.unit, value: renewal.value),
        ]),
      );
    }

    const month = (value: 1, unit: StorePeriodUnit.month);
    const year = (value: 1, unit: StorePeriodUnit.year);
    for (final (first, second, expected) in [
      (
        (value: 7, unit: StorePeriodUnit.day),
        (value: 1, unit: StorePeriodUnit.week),
        15,
      ),
      ((value: 12, unit: StorePeriodUnit.month), year, 15),
      ((value: 4, unit: StorePeriodUnit.week), month, 0),
      ((value: 30, unit: StorePeriodUnit.day), month, 0),
      ((value: 365, unit: StorePeriodUnit.day), year, 0),
    ]) {
      expect(savings(first, second), expected, reason: '$first then $second');
      expect(savings(second, first), expected, reason: '$second then $first');
    }
  });

  test('no percent for a regular plan or a trial on another term', () {
    expect(storeOfferPercentFor(_price(47.99, [])), 0);
    expect(
      storeOfferPercentFor(
        _price(0, [
          _phase(r'$0.00', StorePeriodUnit.week, cycles: 1),
          _phase(r'$47.99', StorePeriodUnit.year),
        ]),
      ),
      0,
    );
  });

  test('no caption for a regular plan', () {
    expect(storeOfferCaptionFor([]), isEmpty);
  });
}
