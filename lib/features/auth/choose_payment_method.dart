import 'package:auto_route/annotations.dart';
import 'package:auto_route/auto_route.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:flutter_stripe/flutter_stripe.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:lantern/core/common/common.dart';
import 'package:lantern/core/extensions/plan.dart';
import 'package:lantern/core/models/plan_data.dart';
import 'package:lantern/core/models/referral_attach_response.dart';
import 'package:lantern/core/models/user.dart';
import 'package:lantern/core/services/injection_container.dart';
import 'package:lantern/core/services/stripe_service.dart';
import 'package:lantern/core/telemetry/telemetry.dart';
import 'package:lantern/core/widgets/app_webview.dart';
import 'package:lantern/core/widgets/logs_path.dart';
import 'package:lantern/features/home/provider/home_notifier.dart';
import 'package:lantern/features/plans/checkout_funnel.dart';
import 'package:lantern/features/plans/provider/payment_notifier.dart';
import 'package:lantern/features/plans/provider/plans_notifier.dart';
import 'package:lantern/features/plans/provider/referral_notifier.dart';

const _paymentE2EEnabled = bool.fromEnvironment('PAYMENT_E2E_ENABLED');

@RoutePage(name: 'ChoosePaymentMethod')
class ChoosePaymentMethod extends HookConsumerWidget {
  final String email;
  final String? code;
  final AuthFlow authFlow;
  final AppWebViewObserver? checkoutObserver;

  const ChoosePaymentMethod({
    super.key,
    required this.email,
    this.code,
    required this.authFlow,
    this.checkoutObserver,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Store builds pay through the store on Plans; stealth builds cannot pay
    // in-app, and Plans offers license activation instead.
    final redirectToPlans = isStoreVersion() || !AppBuildInfo.enablePayments;
    final paymentRedirectInFlight = useState(false);
    useEffect(() {
      if (!redirectToPlans) return null;

      var cancelled = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!cancelled && context.mounted) {
          appRouter.replace(Plans());
        }
      });
      return () => cancelled = true;
    }, [redirectToPlans]);

    if (redirectToPlans) {
      return const Center(child: CircularProgressIndicator());
    }

    final userPlan = ref.watch(plansProvider.notifier).getSelectedPlan();
    final plansAsync = ref.watch(plansProvider);

    return BaseScreen(
      title: '',
      appBar: CustomAppBar(
        title: Text('choose_payment_method'.i18n),
        actions: [
          IconButton(
            icon: const Icon(Icons.more_vert),
            onPressed: () => onMoreOptionsPressed(context),
          ),
        ],
      ),
      body: Column(
        children: [
          SizedBox(height: defaultSize),
          Expanded(
            child: plansAsync.when(
              loading: () => const Center(child: CircularProgressIndicator()),
              // PlansNotifier already logs the failure.
              error: (_, _) => Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text('plans_fetch_error'.i18n, textAlign: TextAlign.center),
                    AppTextButton(
                      label: 'retry'.i18n,
                      onPressed: () =>
                          ref.read(plansProvider.notifier).retryFetchPlans(),
                    ),
                  ],
                ),
              ),
              data: (planData) {
                final providers = PlatformUtils.isAndroid
                    ? planData.providers.android
                    : planData.providers.desktop;

                return PaymentCheckoutMethods(
                  providers: providers,
                  userPlan: userPlan,
                  isSubmitting: paymentRedirectInFlight.value,
                  onSubscribe: (provider) => onSubscribe(
                    provider,
                    ref,
                    context,
                    paymentRedirectInFlight,
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  void onMoreOptionsPressed(BuildContext context) {
    showAppBottomSheet(
      context: context,
      title: 'payment_options'.i18n,
      scrollControlDisabledMaxHeightRatio: .25,
      builder: (context, scrollController) {
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            AppTile(
              label: 'add_referral_code'.i18n,
              icon: AppImagePaths.star,
              onPressed: () {
                appRouter.pop();
                showReferralCodeDialog(context);
              },
            ),
            DividerSpace(),
          ],
        );
      },
    );
  }

  void showReferralCodeDialog(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    AppDialog.customDialog(
      context: context,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          SizedBox(height: size24),
          AppImage(path: AppImagePaths.star, height: 40),
          SizedBox(height: defaultSize),
          Text('referral_code'.i18n, style: textTheme.headlineSmall),
          SizedBox(height: defaultSize),
          AppTextField(
            label: 'referral_code'.i18n,
            hintText: 'XXXXXX',
            prefixIcon: AppImagePaths.star,
          ),
        ],
      ),
      action: [
        AppTextButton(
          label: 'cancel'.i18n,
          textColor: context.textDisabled,
          underLine: false,
          onPressed: () {
            appRouter.pop();
          },
        ),
        AppTextButton(label: 'continue'.i18n, onPressed: () {}),
      ],
    );
  }

  /// The applied affiliate code (coupon) to forward to Stripe, or '' when the
  /// applied code is a plain referral / nothing is applied.
  String _affiliateCoupon(WidgetRef ref) {
    final referral = ref.read(referralProvider);
    return referral.isAffiliate ? referral.code : '';
  }

  Future<void> onSubscribe(
    Android provider,
    WidgetRef ref,
    BuildContext context,
    ValueNotifier<bool> paymentRedirectInFlight,
  ) async {
    final isDesktop = PlatformUtils.isDesktop;
    final isAndroid = PlatformUtils.isAndroid;
    final isAndroidSideload = isAndroid && !isStoreVersion();
    appLogger.info('User initiated purchase with provider: ${provider.method}');

    /// THIS SHOULD NOT HAPPEN AT ALL
    /// this is a sanity check to make sure that the user is not trying to pay
    /// DO not fail payment ask user for email again
    if (email.trim().isEmpty) {
      appLogger.warning('Checkout opened without an email');
      appRouter.replace(
        AddEmail(
          authFlow: authFlow == AuthFlow.renewSubscription
              ? AuthFlow.renewSubscription
              : AuthFlow.signUp,
        ),
      );
      return;
    }
    switch (provider.providers.name) {
      case 'stripe':
        if (isDesktop) {
          await desktopStripePurchaseFlow(
            provider,
            ref,
            context,
            paymentRedirectInFlight,
          );
          return;
        }

        if (isAndroidSideload) {
          await androidStripeSubscription(
            provider,
            ref,
            context,
            paymentRedirectInFlight,
          );
          return;
        }

        break;

      case 'shepherd':
      case 'shepherd-wechat':
        if (isDesktop || isAndroidSideload) {
          await paymentRedirectFlow(
            provider.providers.name,
            ref,
            context,
            paymentRedirectInFlight,
          );
          return;
        }
        break;

      // The payment integration test injects this staging-only provider. It
      // follows the normal desktop redirect flow so the test exercises the
      // same callback and account-refresh behavior as a real checkout without
      // creating a charge.
      case 'e2e':
        if (isDesktop && _paymentE2EEnabled) {
          await paymentRedirectFlow(
            provider.providers.name,
            ref,
            context,
            paymentRedirectInFlight,
          );
          return;
        }
        break;
    }
  }

  Future<void> androidStripeSubscription(
    Android provider,
    WidgetRef ref,
    BuildContext context,
    ValueNotifier<bool> paymentRedirectInFlight,
  ) async {
    if (!beginPaymentRedirect(paymentRedirectInFlight)) return;
    final checkout = _startCheckout('stripe', ref);
    final userBefore = await _userDataBeforeCheckout(ref, context, checkout);
    if (!context.mounted) return;
    if (userBefore == null) {
      finishPaymentRedirect(paymentRedirectInFlight);
      return;
    }
    final userPlan = ref.read(plansProvider.notifier).getSelectedPlan();

    // usdPrice is the backend's plan price in USD cents — always USD,
    // unlike the currency-keyed `price` map (local currency on CNY plans).
    final amount = userPlan.usdPrice;
    final intentMode = authFlow == AuthFlow.renewSubscription
        ? stripeIntentModeForRenewal(userBefore)
        : StripeIntentMode.payment;
    appLogger.info(
      'Stripe subscription flow started (plan: ${userPlan.id}, '
      'amount: $amount cents, intent: ${intentMode.name})',
    );

    /// Deferred-intent flow: the sheet opens right away and the backend
    /// subscription is only created once the user taps Pay (inside
    /// onCreateSubscription), so dismissing the sheet leaves no abandoned
    /// subscription behind. The flag is cleared inside the SDK callbacks
    /// since startStripeSDK returns before the user finishes the flow.
    sl<StripeService>().startStripeSDK(
      context: context,
      amount: amount,
      email: email,
      intentMode: intentMode,
      onCreateSubscription: () async {
        // paymentProvider is autoDispose, so it must be read here at Pay-tap
        // time — a notifier captured when the sheet opened is disposed by the
        // time this callback runs, and using it throws.
        appLogger.info('Stripe onCreateSubscription callback invoked');
        final payments = ref.read(paymentProvider.notifier);
        final result = await payments.stripeSubscription(
          userPlan.id,
          email,
          couponCode: _affiliateCoupon(ref),
        );
        return result.fold((error) {
          checkout.failed('server_error');
          throw Exception(error.localizedErrorMessage);
        }, (stripeData) => StripeOptions.fromJson(stripeData));
      },
      onSuccess: () {
        // These callbacks fire after async SDK work; the screen may have
        // been disposed while the sheet was open.
        if (!context.mounted) return;
        finishPaymentRedirect(paymentRedirectInFlight);
        _onPurchaseResult(
          true,
          context,
          ref,
          checkout: checkout,
          expirationBefore: userBefore.expiration,
          subscriptionBefore: userBefore.subscriptionData.subscriptionID,
        );
      },
      onError: (error) {
        final stripeCode = error is StripeException ? error.error.code : null;
        if (stripeCode == FailureCode.Canceled) {
          checkout.track(CheckoutEvent.paymentCancelled);
        } else {
          checkout.failed(stripeCode?.name ?? 'sdk_error');
        }
        if (!context.mounted) return;
        finishPaymentRedirect(paymentRedirectInFlight);
        if (error is StripeException) {
          // Dismissing the sheet is not an error — no snackbar.
          if (error.error.code == FailureCode.Canceled) return;
          appLogger.error('Error subscribing to plan: $error');
          // userFacingMessage filters out developer text (expired/invalid
          // API key, bad request, ...) that Stripe puts in localizedMessage.
          context.showSnackBar(error.userFacingMessage);
          return;
        }
        appLogger.error('Error subscribing to plan: $error');
        context.showSnackBar((error as Object).localizedDescription);
      },
    );
  }

  Future<void> desktopStripePurchaseFlow(
    Android provider,
    WidgetRef ref,
    BuildContext context,
    ValueNotifier<bool> paymentRedirectInFlight,
  ) async {
    if (!beginPaymentRedirect(paymentRedirectInFlight)) return;
    final checkout = _startCheckout('stripe', ref);
    try {
      final userBefore = await _userDataBeforeCheckout(ref, context, checkout);
      if (!context.mounted || userBefore == null) return;
      final userPlan = ref.read(plansProvider.notifier).getSelectedPlan();
      context.showLoadingDialog();

      ///Start stipe subscription flow
      final payments = ref.read(paymentProvider.notifier);
      final result = await payments.stripeSubscriptionLink(
        BillingType.subscription,
        userPlan.id,
        email,
        couponCode: _affiliateCoupon(ref),
      );
      if (!context.mounted) return;
      await result.fold<Future<void>>(
        (error) async {
          checkout.failed('server_error', stage: 'redirect');
          context.showSnackBar(error.localizedErrorMessage);
          appLogger.error('Error subscribing to plan: $error');
          context.hideLoadingDialog();
        },
        (stripeUrl) async {
          final normalizedStripeUrl = UrlUtils.normalizeWebviewUrl(stripeUrl);
          if (normalizedStripeUrl.isEmpty) {
            checkout.failed('empty_url', stage: 'redirect');
            context.showSnackBar('empty_url'.i18n);
            appLogger.error('Error subscribing to plan: empty redirect URL');
            context.hideLoadingDialog();
            return;
          }
          if (!UrlUtils.isSupportedWebviewUrl(normalizedStripeUrl)) {
            checkout.failed('unsupported_url', stage: 'redirect');
            context.showSnackBar('it_looks_like_something_went_wrong'.i18n);
            appLogger.error(
              'Error subscribing to plan: invalid redirect URL: $stripeUrl',
            );
            context.hideLoadingDialog();
            return;
          }
          appLogger.info('Successfully started stripe subscription flow');
          context.hideLoadingDialog();
          // Let the loading dialog finish dismissing before opening the webview.
          await Future.delayed(const Duration(milliseconds: 300));
          if (!context.mounted) return;
          ref.read(paymentSessionProvider.notifier).markRedirectInitiated();
          var opened = false;
          try {
            final openedAt = DateTime.now();
            final purchaseResult = await UrlUtils.openWebview<bool>(
              normalizedStripeUrl,
              title: 'stripe_payment'.i18n,
              observer: checkoutObserver,
              throwOnError: true,
            );
            opened = true;
            final timeOpen = PlatformUtils.isLinux
                ? null
                : checkoutDurationBucket(DateTime.now().difference(openedAt));
            if (!context.mounted) return;
            // A closed webview can still have a completed payment behind it.
            await _onPurchaseResult(
              purchaseResult,
              context,
              ref,
              checkout: checkout,
              expirationBefore: userBefore.expiration,
              subscriptionBefore: userBefore.subscriptionData.subscriptionID,
              timeOpen: timeOpen,
            );
          } catch (_) {
            checkout.failed(
              opened ? 'confirmation_error' : 'webview_error',
              stage: 'redirect',
            );
            if (!context.mounted) return;
            ref.read(paymentSessionProvider.notifier).clearRedirect();
            rethrow;
          }
        },
      );
    } catch (e) {
      appLogger.error('Error subscribing to plan: $e');
      if (!context.mounted) return;
      context.hideLoadingDialog();
      context.showSnackBar(e.localizedDescription);
    } finally {
      if (context.mounted) finishPaymentRedirect(paymentRedirectInFlight);
    }
  }

  Future<void> paymentRedirectFlow(
    String provider,
    WidgetRef ref,
    BuildContext context,
    ValueNotifier<bool> paymentRedirectInFlight,
  ) async {
    if (!beginPaymentRedirect(paymentRedirectInFlight)) return;
    final checkout = _startCheckout(provider, ref);
    try {
      final userBefore = await _userDataBeforeCheckout(ref, context, checkout);
      if (!context.mounted || userBefore == null) return;
      context.showLoadingDialog();
      final userPlan = ref.read(plansProvider.notifier).getSelectedPlan();
      final result = await ref
          .read(paymentProvider.notifier)
          .paymentRedirect(
            provider: provider,
            planId: userPlan.id,
            email: email,
            couponCode: _affiliateCoupon(ref),
          );
      if (!context.mounted) return;

      await result.fold<Future<void>>(
        (failure) async {
          context.hideLoadingDialog();
          checkout.failed('server_error', stage: 'redirect');
          appLogger.error('Error redirecting to payment: ${failure.error}');
          context.showSnackBar(failure.localizedErrorMessage);
        },
        (url) async {
          context.hideLoadingDialog();
          final normalizedUrl = UrlUtils.normalizeWebviewUrl(url);
          if (normalizedUrl.isEmpty) {
            checkout.failed('empty_url', stage: 'redirect');
            context.showSnackBar('empty_url'.i18n);
            appLogger.error('Empty payment redirect URL');
            return;
          }
          if (!UrlUtils.isSupportedWebviewUrl(normalizedUrl)) {
            checkout.failed('unsupported_url', stage: 'redirect');
            context.showSnackBar('it_looks_like_something_went_wrong'.i18n);
            appLogger.error('Invalid payment redirect URL: $url');
            return;
          }

          ref.read(paymentSessionProvider.notifier).markRedirectInitiated();
          var opened = false;
          try {
            final openedAt = DateTime.now();
            final purchaseResult = await UrlUtils.openWebview<bool>(
              normalizedUrl,
              observer: checkoutObserver,
              throwOnError: true,
            );
            opened = true;
            final timeOpen = PlatformUtils.isLinux
                ? null
                : checkoutDurationBucket(DateTime.now().difference(openedAt));
            if (!context.mounted) return;
            // Alipay/WeChat may finish in their own app, without a webview redirect.
            await _onPurchaseResult(
              purchaseResult,
              context,
              ref,
              checkout: checkout,
              expirationBefore: userBefore.expiration,
              timeOpen: timeOpen,
            );
          } catch (e) {
            checkout.failed(
              opened ? 'confirmation_error' : 'webview_error',
              stage: 'redirect',
            );
            if (!context.mounted) return;
            ref.read(paymentSessionProvider.notifier).clearRedirect();
            appLogger.error('Error opening payment redirect URL: $e');
            context.showSnackBar('it_looks_like_something_went_wrong'.i18n);
          }
        },
      );
    } finally {
      if (context.mounted) finishPaymentRedirect(paymentRedirectInFlight);
    }
  }

  bool beginPaymentRedirect(ValueNotifier<bool> paymentRedirectInFlight) {
    if (paymentRedirectInFlight.value) {
      appLogger.info('Payment redirect already in progress');
      return false;
    }
    paymentRedirectInFlight.value = true;
    return true;
  }

  void finishPaymentRedirect(ValueNotifier<bool> paymentRedirectInFlight) {
    paymentRedirectInFlight.value = false;
  }

  /// Wait for the account before opening checkout. Without a baseline, an
  /// existing Pro plan could look like a successful renewal after a cancel.
  Future<UserDataModel?> _userDataBeforeCheckout(
    WidgetRef ref,
    BuildContext context,
    _PaymentAttempt checkout,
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

  _PaymentAttempt _startCheckout(String provider, WidgetRef ref) {
    final visit = CheckoutFunnel.current;
    visit?.remember({'provider': provider});
    final checkout = _PaymentAttempt(
      provider,
      ref.read(plansProvider.notifier).userSelectedPlan?.id,
      visit,
    );
    checkout.track(CheckoutEvent.paymentStarted);
    return checkout;
  }

  Future<void> _onPurchaseResult(
    bool? purchaseResult,
    BuildContext context,
    WidgetRef ref, {
    required _PaymentAttempt checkout,
    required int expirationBefore,
    String? subscriptionBefore,
    String? timeOpen,
  }) async {
    if (purchaseResult == false) {
      checkout.track(CheckoutEvent.paymentCancelled, {'time_open': timeOpen});
      context.showSnackBar('purchase_not_completed'.i18n);
      ref.read(paymentSessionProvider.notifier).clearRedirect();
      return;
    }
    context.showLoadingDialog();
    final confirmStarted = DateTime.now();
    final purchaseConfirmed = await checkUserAccountStatus(
      ref,
      context,
      expirationBefore: expirationBefore,
      subscriptionBefore: subscriptionBefore,
      delays: kPurchaseConfirmationDelays,
    );
    // Polling also stops when the screen closes. Only a confirmed result
    // remains meaningful if the route was disposed in the meantime.
    if (!purchaseConfirmed && !context.mounted) return;
    final outcome = checkoutConfirmationEvent(
      confirmed: purchaseConfirmed,
      unconfirmedClose: purchaseResult == null,
      observesWindowClose: !PlatformUtils.isLinux,
    );
    if (outcome != null) {
      checkout.track(outcome, {
        'time_to_confirm': checkoutDurationBucket(
          DateTime.now().difference(confirmStarted),
        ),
        'time_open': timeOpen,
        'unconfirmed_close': purchaseResult == null && !PlatformUtils.isLinux,
      });
    }
    if (purchaseConfirmed) checkout.visit?.finished();
    if (!context.mounted) return;
    context.hideLoadingDialog();
    if (purchaseConfirmed) {
      ref.read(paymentSessionProvider.notifier).clearRedirect();
      resolveRoute(context);
    } else if (purchaseResult == null) {
      ref.read(paymentSessionProvider.notifier).clearRedirect();
    } else {
      context.showSnackBar('purchase_not_completed'.i18n);
    }
  }

  void resolveRoute(BuildContext context) {
    switch (authFlow) {
      case AuthFlow.signUp:
        appRouter.push(
          CreatePassword(email: email, authFlow: authFlow, code: code!),
        );
        break;
      case AuthFlow.oauth:
        AppDialog.showLanternProDialog(
          context: context,
          onPressed: () {
            appRouter.popUntilRoot();
          },
        );
        break;
      case AuthFlow.lanternProLicense:
        throw UnimplementedError('Activation code flow should not reach here');

      case AuthFlow.resetPassword:
        // TODO: Handle this case.
        throw UnimplementedError('reset password flow should not reach here');
      case AuthFlow.changeEmail:
        // TODO: Handle this case.
        throw UnimplementedError('change email flow should not reach here');
      case AuthFlow.renewSubscription:
        AppDialog.showLanternProDialog(
          context: context,
          onPressed: () {
            appRouter.popUntilRoot();
          },
        );
    }
  }
}

/// Linux launches checkout in a separate window and returns while it is open.
CheckoutEvent? checkoutConfirmationEvent({
  required bool confirmed,
  required bool unconfirmedClose,
  required bool observesWindowClose,
}) {
  if (confirmed) return CheckoutEvent.completed;
  if (!unconfirmedClose) return CheckoutEvent.confirmationTimedOut;
  return observesWindowClose ? CheckoutEvent.paymentCancelled : null;
}

class _PaymentAttempt {
  final String provider;
  final String? plan;
  final CheckoutVisit? visit;

  const _PaymentAttempt(this.provider, this.plan, this.visit);

  void track(CheckoutEvent event, [Map<String, Object?> details = const {}]) {
    final record = visit?.track ?? Telemetry.track;
    record(event, {'provider': provider, 'plan': plan, ...details});
  }

  void failed(String reason, {String stage = 'payment'}) =>
      track(CheckoutEvent.paymentFailed, {'stage': stage, 'reason': reason});
}

class PaymentCheckoutMethods extends HookConsumerWidget {
  final List<Android> providers;
  final Plan userPlan;
  final bool isSubmitting;
  final Function(Android provider) onSubscribe;

  const PaymentCheckoutMethods({
    super.key,
    required this.providers,
    required this.userPlan,
    required this.isSubmitting,
    required this.onSubscribe,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final referral = ref.watch(referralProvider);
    final theme = Theme.of(context).textTheme;
    // Affiliate: show the full (pre-discount) price on the plan line and the
    // deducted amount on the promo line; the discounted total stays in Order
    // Total. Computed once here (constant across the provider list).
    final originalPrice = userPlan.formatOriginalPrice;
    final discountAmount = userPlan.formatDiscountAmount;
    final showOriginalPrice = referral.isAffiliate && originalPrice.isNotEmpty;
    final showDiscountDeduction =
        referral.isAffiliate && discountAmount.isNotEmpty;
    final methodNames = [for (final m in providers) m.providers.name];
    final visit = useMemoized(() => CheckoutFunnel.current);
    useEffect(() {
      visit?.reached('order_summary');
      final record = visit?.track ?? Telemetry.track;
      record(CheckoutEvent.orderSummaryViewed, {
        'methods': methodNames,
        'methods_count': methodNames.length,
      });
      return null;
    }, [methodNames.join(',')]);
    if (providers.isEmpty) {
      return Center(
        child: Padding(
          padding: EdgeInsets.all(defaultSize),
          child: Text(
            'no_payment_methods_available'.i18n,
            key: const Key('choose_payment.empty'),
            textAlign: TextAlign.center,
            style: theme.bodyMedium,
          ),
        ),
      );
    }
    return ListView.builder(
      key: const Key('choose_payment.list'),
      shrinkWrap: true,
      itemCount: providers.length,
      padding: EdgeInsets.zero,
      itemBuilder: (context, index) {
        final method = providers[index];
        return Padding(
          padding: const EdgeInsets.only(bottom: 16),
          child: ExpansionTile(
            key: Key('payment.provider.${method.providers.name}'),
            initiallyExpanded: index == 0,
            backgroundColor: context.bgElevated,
            collapsedBackgroundColor: context.bgElevated,
            collapsedShape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
              side: BorderSide(color: context.borderInput, width: 1),
            ),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
              side: BorderSide(color: context.borderInput, width: 1),
            ),
            tilePadding: EdgeInsets.symmetric(
              horizontal: defaultSize,
              vertical: 2,
            ),
            childrenPadding: EdgeInsets.symmetric(
              horizontal: defaultSize,
              vertical: defaultSize,
            ),
            title: Row(
              children: [
                Text(method.label, style: theme.titleMedium),
                SizedBox(width: defaultSize),
                LogsPath(logoPaths: method.providers.icons),
              ],
            ),
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(userPlan.description, style: theme.bodyMedium),
                  Text(
                    showOriginalPrice
                        ? originalPrice
                        : userPlan.formattedYearlyPrice,
                    style: theme.bodyMedium!.copyWith(
                      color: context.textDisabled,
                    ),
                  ),
                ],
              ),
              DividerSpace(padding: EdgeInsets.symmetric(vertical: 10)),
              if (referral.isReferral) ...[
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      getReferralMessage().replaceAll('free', '').toTitleCase(),
                      style: theme.bodyMedium,
                    ),
                    Text(
                      'free'.i18n,
                      style: theme.bodyMedium!.copyWith(
                        color: context.textDisabled,
                      ),
                    ),
                  ],
                ),
                DividerSpace(padding: EdgeInsets.symmetric(vertical: 10)),
              ],
              // Affiliate codes: show the applied promo code and the amount
              // deducted (original − discounted, from the backend).
              if (showDiscountDeduction) ...[
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Flexible(
                      child: Text(
                        'promo_code_with'.i18n.fill([referral.code]),
                        style: theme.bodyMedium,
                      ),
                    ),
                    SizedBox(width: defaultSize),
                    Text(
                      '-$discountAmount',
                      style: theme.bodyMedium!.copyWith(
                        color: context.textDisabled,
                      ),
                    ),
                  ],
                ),
                DividerSpace(padding: EdgeInsets.symmetric(vertical: 10)),
              ],
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    'order_total'.i18n,
                    style: theme.titleSmall!.copyWith(
                      color: context.textPrimary,
                    ),
                  ),
                  Text(
                    userPlan.formattedYearlyPrice,
                    style: theme.titleSmall!.copyWith(
                      color: context.actionPrimaryBg,
                    ),
                  ),
                ],
              ),
              DividerSpace(padding: EdgeInsets.symmetric(vertical: 10)),
              SizedBox(height: 10),
              Text(
                method.providers.supportSubscription
                    ? userPlan.autoRenewNotice
                    : 'billed_once'.i18n.capitalize,
                style: theme.bodySmall!.copyWith(color: context.textDisabled),
              ),
              SizedBox(height: defaultSize),
              PrimaryButton(
                buttonKey: Key('payment.checkout.${method.providers.name}'),
                label: method.providers.supportSubscription
                    ? 'subscribe'.i18n
                    : 'checkout'.i18n,
                enabled: !isSubmitting,
                onPressed: () {
                  onSubscribe.call(method);
                },
              ),
            ],
          ),
        );
      },
    );
  }
}
