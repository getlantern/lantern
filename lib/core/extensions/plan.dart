import 'package:intl/intl.dart';
import 'package:lantern/core/common/common.dart';
import 'package:lantern/core/models/plan_data.dart';
import 'package:lantern/core/models/user.dart';
import 'package:lantern/core/services/app_purchase.dart';
import 'package:lantern/core/services/injection_container.dart' show sl;
import 'package:lantern/core/utils/currency_utils.dart';

final _ddmmyyFormatter = DateFormat('dd/MM/yy');
final _mmddyyFormatter = DateFormat('MM/dd/yy');

/// Compare weeks in days and years in months. A calendar month varies in
/// length, so a day or week count cannot establish the same billing term.
bool _sameBillingPeriod(StoreBillingPeriod first, StoreBillingPeriod second) {
  if (first.unit == second.unit) return first.value == second.value;
  final months = storePeriodMonths(first);
  if (months != null) return months == storePeriodMonths(second);
  return switch ((first.unit, second.unit)) {
    (StorePeriodUnit.week, StorePeriodUnit.day) =>
      first.value * 7 == second.value,
    (StorePeriodUnit.day, StorePeriodUnit.week) =>
      first.value == second.value * 7,
    _ => false,
  };
}

String _duration(StoreBillingPeriod period, int cycles) {
  final count = period.value * cycles;
  final key = switch (period.unit) {
    StorePeriodUnit.day => count == 1 ? 'offer_day_count' : 'offer_days_count',
    StorePeriodUnit.week =>
      count == 1 ? 'offer_week_count' : 'offer_weeks_count',
    StorePeriodUnit.month => count == 1 ? 'month_count' : 'months_count',
    StorePeriodUnit.year =>
      count == 1 ? 'offer_year_count' : 'offer_years_count',
  };
  return key.i18n.fill([count]);
}

String _firstTerm(StoreBillingPeriod period) {
  if (period.value != 1) {
    return 'offer_first_term'.i18n.fill([_duration(period, 1)]);
  }
  return switch (period.unit) {
    StorePeriodUnit.day => 'offer_first_day',
    StorePeriodUnit.week => 'offer_first_week',
    StorePeriodUnit.month => 'offer_first_month',
    StorePeriodUnit.year => 'offer_first_year',
  }.i18n;
}

String _rate(StorePricingPhase phase) {
  if (phase.period.value != 1) {
    return 'offer_price_every'.i18n.fill([
      phase.formatted,
      _duration(phase.period, 1),
    ]);
  }
  final key = switch (phase.period.unit) {
    StorePeriodUnit.day => 'price_per_day',
    StorePeriodUnit.week => 'price_per_week',
    StorePeriodUnit.month => 'price_per_month',
    StorePeriodUnit.year => 'price_per_year',
  };
  return key.i18n.fill([phase.formatted]);
}

/// The first price is the card's headline. Include each subsequent charge
/// and the cadence of any price charged more than once.
String storeOfferCaptionFor(List<StorePricingPhase> phases) {
  var caption = '';
  for (final phase in phases) {
    final cycles = phase.cycles;
    final term = switch (cycles) {
      null => _rate(phase),
      1 when caption.isEmpty => _firstTerm(phase.period),
      final int count => 'offer_price_for'.i18n.fill([
        count == 1 ? phase.formatted : _rate(phase),
        _duration(phase.period, count),
      ]),
    };
    caption = caption.isEmpty ? term : 'offer_then'.i18n.fill([caption, term]);
  }
  return caption;
}

/// Whole-percent saving of an offer's first price over the regular price.
/// 0 without an offer, or when the two prices cover different terms.
int storeOfferPercentFor(StorePrice price) {
  final phases = price.offerPhases;
  if (phases.isEmpty || price.regularAmount <= 0) return 0;
  if (!_sameBillingPeriod(phases.first.period, phases.last.period)) return 0;
  final percent = ((1 - price.amount / price.regularAmount) * 100).round();
  return percent > 0 ? percent : 0;
}

extension PlanExtension on Plan {
  String get formattedYearlyPrice => _formatPriceMap(price);

  String get formattedMonthlyPrice => _formatPriceMap(expectedMonthlyPrice);

  /// Price shown on the plan card: the store's localized price (what it will
  /// actually charge) on store builds, the API price otherwise/as fallback.
  String get displayPrice => _storePrice?.formatted ?? formattedYearlyPrice;

  /// Per-month line under [displayPrice]: the store price spread over the
  /// months it covers on store builds, the API's expected monthly price
  /// otherwise. Empty when the store charge has no per-month equivalent, and
  /// for an offer, whose caption already quotes each price.
  String get displayMonthlyPrice {
    final price = _storePrice;
    if (price == null) return formattedMonthlyPrice;
    final monthly = price.monthly;
    if (monthly == null || price.offerPhases.isNotEmpty) return '';
    return CurrencyUtils.formatCurrency(monthly * 100, price.currencyCode);
  }

  /// Term of the store's discounted price, e.g. "First year, then
  /// $48.00/year". Empty without an offer.
  String get storeOfferCaption {
    final price = _storePrice;
    return price == null ? '' : storeOfferCaptionFor(price.offerPhases);
  }

  /// Percent saved by the store's offer, 0 without one.
  int get storeOfferPercent {
    final price = _storePrice;
    return price == null ? 0 : storeOfferPercentFor(price);
  }

  StorePrice? get _storePrice =>
      isStoreVersion() ? sl<AppPurchase>().storePriceFor(id) : null;

  /// The pre-discount yearly price shown struck through next to the
  /// discounted one. On store builds it is the base SKU's store price, so it
  /// matches the charge price's currency; otherwise the backend's
  /// `originalPrice`. Empty when nothing is discounted.
  String get formatOriginalPrice {
    final store = _storePrice;
    if (store != null) {
      final phases = store.offerPhases;
      if (phases.isNotEmpty &&
          !_sameBillingPeriod(phases.first.period, phases.last.period)) {
        // The caption quotes renewal separately when it covers another term.
        return '';
      }
      return store.amount < store.regularAmount ? store.regular : '';
    }
    return _formatPriceMap(originalPrice);
  }

  /// The amount deducted by the affiliate discount: original − discounted
  /// yearly price, both taken directly from the backend (no percentage math).
  /// Shown as the "Promo Code" deduction at checkout. Empty when the backend
  /// didn't supply an original price.
  String get formatDiscountAmount {
    final original = originalPrice;
    if (original == null || original.isEmpty) return '';
    final deducted = _amountOf(original) - _amountOf(price);
    return CurrencyUtils.formatCurrency(deducted, price.keys.first);
  }

  /// Formats the first `<currency>: amount` entry of [prices] as currency;
  /// returns '' when [prices] is null or empty.
  String _formatPriceMap(Map<String, dynamic>? prices) {
    if (prices == null || prices.isEmpty) return '';
    return CurrencyUtils.formatCurrency(_amountOf(prices), prices.keys.first);
  }

  double _amountOf(Map<String, dynamic> prices) =>
      double.parse(prices.values.first.toString());

  /// "Billed every year. Cancel anytime." for a subscription, localized.
  String get autoRenewNotice => switch (id.split('-').first) {
    '1m' => 'billed_monthly_cancel_anytime'.i18n,
    '1y' => 'billed_yearly_cancel_anytime'.i18n,
    '2y' => 'billed_every_two_years_cancel_anytime'.i18n,
    _ => 'renews_automatically_cancel_anytime'.i18n,
  };
}

extension IsoDateFormatter on UserDataModel {
  String toDate() {
    try {
      if (isExpired) {
        if (lastExpiredOn <= 0) {
          return "N/A";
        }
        final expirationDate = DateTime.fromMillisecondsSinceEpoch(
          lastExpiredOn * 1000,
          isUtc: true,
        ).toLocal();
        final formattedDate = _formatDate(expirationDate);
        return "$formattedDate  ${'expired'.i18n}";
      }

      final autoRenew = subscriptionData.autoRenew;
      final endAt = subscriptionData.endAt;
      // Validate expiration exists
      if (expiration <= 0) {
        return "N/A";
      }
      if (autoRenew && endAt != 0) {
        // Active subscription case
        if (endAt <= 0) {
          return "N/A";
        }
        final dateTime = DateTime.fromMillisecondsSinceEpoch(
          endAt * 1000,
          isUtc: true,
        ).toLocal();

        return _formatDate(dateTime);
      }
      // Non-subscription plan case
      final expirationDate = DateTime.fromMillisecondsSinceEpoch(
        expiration * 1000,
        isUtc: true,
      ).toLocal();
      final formattedDate = _formatDate(expirationDate);
      if (expirationDate.isBefore(DateTime.now())) {
        return "$formattedDate  ${'expired'.i18n}";
      }
      return formattedDate;
    } catch (e) {
      return "N/A";
    }
  }

  /// Formatted account expiration when it extends past the subscription's
  /// endAt (e.g. stacked or support-granted time). Null when there is no
  /// extra time to show.
  String? get extendedExpirationDate {
    try {
      if (isExpired) return null;
      final endAt = subscriptionData.endAt;
      if (!subscriptionData.autoRenew || endAt <= 0) return null;
      if (expiration <= endAt) return null;
      final expirationDate = DateTime.fromMillisecondsSinceEpoch(
        expiration * 1000,
        isUtc: true,
      ).toLocal();
      return _formatDate(expirationDate);
    } catch (e) {
      return null;
    }
  }

  String _formatDate(DateTime dateTime) =>
      AppDateFormats.dayMonthYearOrdinal(dateTime);
}
