/// Every telemetry event the app logs. Add new event enums here.
library;

import 'package:lantern/core/telemetry/telemetry.dart';

/// Steps of the in-app checkout funnel, from the plans screen to the account
/// showing the purchase.
enum CheckoutEvent implements AppFunnelEvent {
  opened('checkout_opened'),
  plansLoadFailed('checkout_plans_load_failed'),
  promoSubmitted('checkout_promo_submitted'),
  planSelected('checkout_plan_selected'),
  emailSubmitted('checkout_email_submitted'),
  emailVerified('checkout_email_verified'),
  orderSummaryViewed('checkout_order_summary_viewed'),
  paymentStarted('checkout_payment_started'),
  paymentCancelled('checkout_payment_cancelled'),
  paymentFailed('checkout_payment_failed'),
  storePurchaseCompleted('checkout_store_purchase_completed'),
  completed('checkout_completed'),
  confirmationTimedOut('checkout_confirmation_timed_out'),
  exited('checkout_exited'),
  restoreFinished('checkout_restore_finished');

  const CheckoutEvent(this.tag);

  @override
  final String tag;

  @override
  String get appEventName => tag.replaceFirst('checkout_', 'checkout.');
}

/// Steps of an Android sideload update, from the check to the installer.
enum AndroidSideloadUpdateTelemetryEvent implements TelemetryEvent {
  checkResult('android_sideload_update_check_result'),
  updateAvailable('android_sideload_update_available'),
  downloadFailed('android_sideload_update_download_failed'),
  checksumFailed('android_sideload_update_checksum_failed'),
  installerLaunched('android_sideload_update_installer_launched'),
  installerPermissionRequired(
    'android_sideload_update_installer_permission_required',
  ),
  installFailed('android_sideload_update_install_failed');

  const AndroidSideloadUpdateTelemetryEvent(this.tag);

  @override
  final String tag;
}

/// The account level a checkout starts from.
String userTier({required bool isPro, required bool isExpired}) =>
    isPro ? 'pro' : (isExpired ? 'expired' : 'free');

/// Why the user is in the checkout, from their [tier] and whether they have
/// an account.
String checkoutFlow(String tier, {required bool loggedIn}) =>
    tier != 'free' ? 'renew' : (loggedIn ? 'upgrade' : 'sign_up');

/// How much of the free data cap is left; 'none' when no cap applies.
String dataCapState({
  required bool capped,
  required int used,
  required int allotted,
}) {
  if (!capped) return 'none';
  if (allotted <= 0) return 'available';
  final percent = used * 100 / allotted;
  if (percent >= 100) return 'exhausted';
  return percent >= 80 ? 'low' : 'available';
}
