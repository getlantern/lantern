import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:material_ui/material_ui.dart' show BuildContext;
import 'package:lantern/core/common/common.dart';
import 'package:lantern/core/models/referral_attach_response.dart';
import 'package:lantern/core/models/user.dart';
import 'package:lantern/core/services/app_purchase.dart';
import 'package:lantern/core/telemetry/telemetry.dart';
import 'package:lantern/features/home/provider/app_setting_notifier.dart';
import 'package:lantern/features/home/provider/data_cap_info_provider.dart';
import 'package:lantern/features/home/provider/home_notifier.dart';
import 'package:lantern/features/plans/provider/referral_notifier.dart';
import 'package:lantern/features/vpn/provider/vpn_notifier.dart';

/// Opens Plans with the source attached to this particular route.
Future<void> openPlans(String source) =>
    appRouter.push(Plans(checkoutSource: source));

String checkoutDurationBucket(Duration elapsed) {
  if (elapsed.inSeconds < 10) return '<10s';
  if (elapsed.inMinutes < 1) return '10-59s';
  if (elapsed.inMinutes < 5) return '1-4m';
  return '5m+';
}

abstract final class CheckoutFunnel {
  static final _visits = <CheckoutVisit>[];

  /// The topmost Plans route, used to avoid updating a different checkout's UI.
  static CheckoutVisit? get current => _visits.lastOrNull;

  static CheckoutVisit opened(WidgetRef ref, {required String source}) {
    final visit = CheckoutVisit._({
      'checkout.source': source,
      'checkout.step': 'plans',
    });
    _visits.add(visit);
    try {
      ref.listenManual(
        vpnProvider,
        (_, status) => visit.remember({'vpn.state': status.name}),
        fireImmediately: true,
      );
      ref.listenManual(
        referralProvider,
        (_, referral) => visit.remember({'checkout.promo': referral.type.name}),
        fireImmediately: true,
      );
      final tier = userTier(
        isPro: ref.read(isUserProProvider),
        isExpired: ref.read(isUserExpiredProvider),
      );
      final cap = ref.read(dataCapInfoProvider).value;
      visit.remember({
        'checkout.flow': checkoutFlow(
          tier,
          loggedIn: ref.read(appSettingProvider).userLoggedIn,
        ),
        'build.channel': _buildChannel(),
        'user.tier': tier,
        if (cap != null)
          'datacap.state': dataCapState(
            capped: cap.enabled && tier != 'pro',
            used: cap.usage?.bytesUsed ?? 0,
            allotted: cap.usage?.bytesAllotted ?? 0,
          ),
      });
    } catch (e) {
      appLogger.warning('[Telemetry] Could not read checkout context: $e');
    }
    visit.track(CheckoutEvent.opened);
    return visit;
  }

  /// The store that takes payment on this platform's store builds.
  static String get storeProvider =>
      PlatformUtils.isIOS ? 'app_store' : 'play_store';

  static String _buildChannel() {
    if (PlatformUtils.isDesktop) return 'desktop';
    if (PlatformUtils.isAndroid && !isStoreVersion()) return 'sideload';
    return storeProvider;
  }
}

/// Events and context owned by one Plans screen, including its late payment results.
final class CheckoutVisit {
  CheckoutVisit._(this._properties);

  final Map<String, Object?> _properties;
  final Stopwatch _elapsed = Stopwatch()..start();
  bool _purchased = false;
  bool _closed = false;
  int _pendingPayments = 0;

  bool get hasPendingPayment => _pendingPayments > 0;

  void reached(String step) => remember({'checkout.step': step});

  void remember(Map<String, Object?> properties) {
    if (!_closed) _properties.addAll(properties);
  }

  void track(
    CheckoutEvent event, [
    Map<String, Object?> properties = const {},
  ]) {
    Telemetry.track(event, {
      ..._properties,
      for (final entry in properties.entries)
        if (entry.value != null) entry.key: entry.value,
    });
  }

  void finished() => _purchased = true;

  void closed() {
    if (_closed) return;
    _elapsed.stop();
    // A store purchase or an external payment window can outlive Plans.
    if (!_purchased && !hasPendingPayment) {
      track(CheckoutEvent.exited, {
        'time_in_flow': checkoutDurationBucket(_elapsed.elapsed),
      });
    }
    _closed = true;
    CheckoutFunnel._visits.remove(this);
  }
}

enum _PaymentState { preparing, pending, finished }

/// A single payment can trigger both a provider callback and a failed start.
/// Keep the original visit and count the outcome once.
final class CheckoutPayment {
  CheckoutPayment(this._visit, {required String provider, String? plan})
    : _details = {'provider': provider, 'plan': ?plan} {
    _visit?.remember(_details);
    _track(CheckoutEvent.paymentStarted);
  }

  final CheckoutVisit? _visit;
  final Map<String, String> _details;
  _PaymentState _state = _PaymentState.preparing;
  bool _storeReported = false;

  /// Only a payment handed to the provider can outlive the checkout screen.
  void markPending() {
    if (_state != _PaymentState.preparing) return;
    _state = _PaymentState.pending;
    _visit?._pendingPayments++;
  }

  void _track(CheckoutEvent event, [Map<String, Object?> details = const {}]) {
    final record = _visit?.track ?? Telemetry.track;
    record(event, {..._details, ...details});
  }

  void storeError(String message) {
    if (_state == _PaymentState.finished || _storeReported) return;
    switch (message) {
      case AppPurchase.purchasePending:
      case AppPurchase.verificationPending:
        return;
      case AppPurchase.verificationExhausted:
        finish(CheckoutEvent.confirmationTimedOut);
      case AppPurchase.purchaseCanceled:
        finish(CheckoutEvent.paymentCancelled);
      default:
        failed('store_error');
    }
  }

  /// A confirmation error doesn't tell us whether the provider charged the
  /// buyer. Report it separately from a declined or cancelled payment.
  Future<bool?> confirmPurchase(Future<bool> Function() confirm) async {
    try {
      return await confirm();
    } catch (error, stackTrace) {
      appLogger.error('Could not confirm purchase', error, stackTrace);
      failed('confirmation_error', stage: 'confirmation');
      return null;
    }
  }

  /// Renewals need a fresh entitlement before reporting checkout completion.
  Future<bool> storePurchased({Future<bool> Function()? confirm}) async {
    if (_state == _PaymentState.finished || _storeReported) return false;
    _storeReported = true;
    _track(CheckoutEvent.storePurchaseCompleted);
    final confirmed = confirm == null ? true : await confirmPurchase(confirm);
    if (confirmed == null) return false;
    finish(
      confirmed ? CheckoutEvent.completed : CheckoutEvent.confirmationTimedOut,
    );
    return confirmed;
  }

  void failed(String reason, {String stage = 'payment'}) =>
      finish(CheckoutEvent.paymentFailed, {'stage': stage, 'reason': reason});

  void finish(CheckoutEvent event, [Map<String, Object?> details = const {}]) {
    if (_state == _PaymentState.finished) return;
    if (_state == _PaymentState.pending) _visit?._pendingPayments--;
    _state = _PaymentState.finished;
    if (event == CheckoutEvent.completed) _visit?.finished();
    _track(event, details);
  }
}

/// Wait for the account before opening checkout. Without a baseline, an
/// existing Pro plan could look like a successful renewal after a cancel.
Future<UserDataModel?> userDataBeforeCheckout(
  WidgetRef ref,
  BuildContext context,
  CheckoutPayment checkout,
) async {
  try {
    return (await ref.read(homeProvider.future)).legacyUserData;
  } catch (_) {
    appLogger.error('Could not load account before checkout');
    checkout.failed('account_unavailable');
    if (context.mounted) {
      context.showSnackBar('it_looks_like_something_went_wrong'.i18n);
    }
    return null;
  }
}
