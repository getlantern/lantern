import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:material_ui/material_ui.dart' show ModalRoute;
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:lantern/core/common/common.dart';
import 'package:lantern/core/models/user.dart';
import 'package:lantern/core/services/app_purchase.dart';
import 'package:lantern/core/services/injection_container.dart';
import 'package:lantern/core/telemetry/telemetry.dart';
import 'package:lantern/features/auth/device_limit_flow.dart';
import 'package:lantern/features/auth/provider/auth_notifier.dart';
import 'package:lantern/features/home/provider/home_notifier.dart';
import 'package:lantern/features/plans/checkout_funnel.dart';
import 'package:lantern/features/plans/provider/payment_notifier.dart';

/// Shared restore-purchase flow used by Settings and Plans. Drives the
/// platform restore, talks to the backend, and surfaces success / device-limit
/// / error dialogs in a single place.
mixin RestorePurchaseMixin<T extends ConsumerStatefulWidget>
    on ConsumerState<T> {
  CheckoutVisit? get restoreCheckoutVisit => null;

  bool get _current => mounted && ModalRoute.of(context)?.isCurrent == true;

  Future<void> restorePurchaseFlow() async {
    if (!mounted) return;
    final loader = Object();
    context.showLoadingDialog(owner: loader);
    try {
      await sl<AppPurchase>().restorePurchases(
        onRestore: (receipt) => _onRestoredPurchase(receipt, loader),
        onError: (error) {
          if (mounted) context.hideLoadingDialog(owner: loader);
          if (error.contains('No previous purchases found')) {
            _trackRestoreFinished('nothing_found');
            if (_current) AppDialog.noPurchaseFoundDialog(context: context);
            return;
          }
          _showRestoreError(error);
        },
      );
    } catch (e, st) {
      appLogger.error('Error initiating restore purchase flow: $e', st);
      if (mounted) context.hideLoadingDialog(owner: loader);
      _showRestoreError(e.localizedDescription);
    }
  }

  Future<bool> _onRestoredPurchase(
    PurchaseDetails purchaseDetails,
    Object loader,
  ) async {
    final purchaseToken =
        purchaseDetails.verificationData.serverVerificationData;
    if (purchaseToken.isEmpty) {
      appLogger.error(
        '[Restore] Empty server verification token for ${purchaseDetails.productID}',
      );
      if (mounted) context.hideLoadingDialog(owner: loader);
      _showRestoreError('Unable to restore purchase: missing receipt.');
      return false;
    }
    if (!mounted) return false;

    appLogger.info('Found the restore purchase calling restore subscription');
    final result = await ref
        .read(paymentProvider.notifier)
        .restoreInAppPurchase(purchaseToken: purchaseToken)
        .timeout(const Duration(minutes: 1));

    return result.fold(
      (failure) async {
        appLogger.error(
          '[Restore] restoreInAppPurchase failed: ${failure.error}',
        );
        if (mounted) context.hideLoadingDialog(owner: loader);
        _showRestoreError(failure.localizedErrorMessage, 'server_error');
        return false;
      },
      (restorePurchase) async {
        _trackRestoreFinished('restored');
        if (!mounted) return true;

        /// Once the purchase is successfully restored, we need to fetch the
        /// latest user data to get the updated subscription status and linked
        /// devices.
        try {
          await ref.read(homeProvider.notifier).fetchUserData();
        } catch (error, stackTrace) {
          // The backend already accepted the receipt. A display refresh
          // failure must not turn that into a second restore outcome.
          appLogger.error(
            '[Restore] Could not refresh account',
            error,
            stackTrace,
          );
        }
        if (!mounted) return true;
        context.hideLoadingDialog(owner: loader);
        if (!_current) return true;
        if (restorePurchase.status == 'ok' &&
            restorePurchase.devices.isNotEmpty) {
          appLogger.info(
            '[Restore] Account restored with ${restorePurchase.devices.length} linked device(s); showing device list',
          );
          _showRestoredDevicesDialog(restorePurchase.devices);
          return true;
        }
        appLogger.info('[Restore] Account restored; showing success dialog');
        AppDialog.purchaseRestoredDialog(
          context: context,
          onPressed: () => appRouter.popUntilRoot(),
        );
        return true;
      },
    );
  }

  void _showRestoredDevicesDialog(List<DeviceModel> devices) {
    startDeviceLimitFlow(devices, () async {
      if (!_current) return;
      AppDialog.purchaseRestoredDialog(
        context: context,
        onPressed: () => appRouter.popUntilRoot(),
      );
    }, removeDevice: ref.read(authProvider.notifier).deviceRemove);
  }

  void _trackRestoreFinished(String outcome, [String? reason]) =>
      (restoreCheckoutVisit?.track ?? Telemetry.track)(
        CheckoutEvent.restoreFinished,
        {'outcome': outcome, 'reason': reason},
      );

  void _showRestoreError(String message, [String reason = 'store_error']) {
    _trackRestoreFinished('failed', reason);
    appLogger.error('[Restore] $message');
    if (!_current) return;
    AppDialog.errorDialog(
      context: context,
      title: 'error'.i18n,
      content: message,
    );
  }
}
