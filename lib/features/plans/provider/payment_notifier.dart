import 'package:fpdart/fpdart.dart';
import 'package:lantern/core/common/common.dart';
import 'package:lantern/core/models/restore_subscription_response.dart';
import 'package:lantern/core/services/app_purchase.dart';
import 'package:lantern/lantern/lantern_service_notifier.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'payment_notifier.g.dart';

/// Notifier to manage the state of payment sessions
@Riverpod(keepAlive: true)
class PaymentSessionNotifier extends _$PaymentSessionNotifier {
  @override
  bool build() => false;

  Object? _owner;

  void markRedirectInitiated({Object? owner}) {
    _owner = owner;
    state = true;
  }

  // A separate window can close after logout or after a newer checkout starts.
  void clearRedirect({Object? owner}) {
    if (!ref.mounted || (owner != null && !identical(owner, _owner))) return;
    _owner = null;
    state = false;
  }
}

@Riverpod()
class PaymentNotifier extends _$PaymentNotifier {
  @override
  void build() {}

  Future<Either<Failure, Unit>> startInAppPurchaseFlow({
    required String planId,
    required PaymentSuccessCallback onSuccess,
    required PaymentErrorCallback onError,
    String couponCode = '',
    bool commitment = false,
  }) async {
    return ref
        .read(lanternServiceProvider)
        .startInAppPurchaseFlow(
          planId: planId,
          onSuccess: onSuccess,
          onError: onError,
          couponCode: couponCode,
          commitment: commitment,
        );
  }

  Future<Either<Failure, String>> acknowledgeInAppPurchase({
    required String purchaseToken,
    required String planId,
    String couponCode = '',
  }) async {
    return ref
        .read(lanternServiceProvider)
        .acknowledgeInAppPurchase(
          purchaseToken: purchaseToken,
          planId: planId,
          couponCode: couponCode,
        );
  }

  Future<Either<Failure, RestoreSubscriptionResponse>> restoreInAppPurchase({
    required String purchaseToken,
  }) async {
    return ref
        .read(lanternServiceProvider)
        .restoreInAppPurchase(purchaseToken: purchaseToken);
  }

  Future<Either<Failure, String>> stripeSubscriptionLink(
    BillingType type,
    String planId,
    String email, {
    String couponCode = '',
  }) async {
    final idempotencyKey = generateSecureNonce();
    return ref
        .read(lanternServiceProvider)
        .stipeSubscriptionPaymentRedirect(
          type: type,
          planId: planId,
          email: email,
          idempotencyKey: idempotencyKey,
          couponCode: couponCode,
        );
  }

  Future<Either<Failure, String>> paymentRedirect({
    required String provider,
    required String planId,
    required String email,
    String couponCode = '',
  }) async {
    final idempotencyKey = generateSecureNonce();
    return ref
        .read(lanternServiceProvider)
        .paymentRedirect(
          provider: provider,
          planId: planId,
          email: email,
          idempotencyKey: idempotencyKey,
          couponCode: couponCode,
        );
  }

  Future<Either<Failure, String?>> startUpgradeFlow({
    required String planId,
    required String email,
    required BillingType billingType,
    required PaymentSuccessCallback onSuccess,
    required PaymentErrorCallback onError,
    required String provider,
    String couponCode = '',
  }) async {
    if (isStoreVersion()) {
      // Google Play build uses IAP
      final result = await startInAppPurchaseFlow(
        planId: planId,
        onSuccess: onSuccess,
        onError: onError,
        couponCode: couponCode,
      );

      return result.match((failure) => left(failure), (_) => right(null));
    }

    // Desktop and Android sideload use Stripe/Shepherd
    final redirectResult = await paymentRedirect(
      provider: provider,
      planId: planId,
      email: email,
      couponCode: couponCode,
    );

    return redirectResult.match(
      (failure) => left(failure),
      (url) => right(url),
    );
  }
}
