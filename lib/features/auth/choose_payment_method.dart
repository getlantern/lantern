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
    _trackStarted('stripe', ref);
    final userBefore = await _userDataBeforeCheckout(ref, context, 'stripe');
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
          _trackFailed('stripe', 'server_error');
          throw Exception(error.localizedErrorMessage);
        }, (stripeData) => StripeOptions.fromJson(stripeData));
      },
      onSuccess: () {
        // These callbacks fire after async SDK work; the screen may have
        // been disposed while the sheet was open.
        if (!context.mounted) return;
        finishPaymentRedirect(paymentRedirectInFlight);
        onPurchaseResult(
          true,
          context,
          ref,
          provider: 'stripe',
          expirationBefore: userBefore.expiration,
          subscriptionBefore: userBefore.subscriptionData.subscriptionID,
        );
      },
      onError: (error) {
        final stripeCode = error is StripeException ? error.error.code : null;
        if (stripeCode == FailureCode.Canceled) {
          Telemetry.track(CheckoutEvent.paymentCancelled, {
            'provider': 'stripe',
          });
        } else {
          _trackFailed('stripe', stripeCode?.name ?? 'sdk_error');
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
    _trackStarted('stripe', ref);
    try {
      final userBefore = await _userDataBeforeCheckout(ref, context, 'stripe');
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
          _trackRedirectFailed('stripe', 'server_error');
          context.showSnackBar(error.localizedErrorMessage);
          appLogger.error('Error subscribing to plan: $error');
          context.hideLoadingDialog();
        },
        (stripeUrl) async {
          final normalizedStripeUrl = UrlUtils.normalizeWebviewUrl(stripeUrl);
          if (normalizedStripeUrl.isEmpty) {
            _trackRedirectFailed('stripe', 'empty_url');
            context.showSnackBar('empty_url'.i18n);
            appLogger.error('Error subscribing to plan: empty redirect URL');
            context.hideLoadingDialog();
            return;
          }
          if (!UrlUtils.isSupportedWebviewUrl(normalizedStripeUrl)) {
            _trackRedirectFailed('stripe', 'unsupported_url');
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
            final secondsOpen = _secondsOpen(openedAt);
            if (!context.mounted) return;
            // A closed webview can still have a completed payment behind it.
            await onPurchaseResult(
              purchaseResult ?? true,
              context,
              ref,
              provider: 'stripe',
              expirationBefore: userBefore.expiration,
              subscriptionBefore: userBefore.subscriptionData.subscriptionID,
              unconfirmedClose: purchaseResult == null,
              secondsOpen: secondsOpen,
            );
          } catch (_) {
            _trackRedirectFailed(
              'stripe',
              opened ? 'confirmation_error' : 'webview_error',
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
    _trackStarted(provider, ref);
    try {
      final userBefore = await _userDataBeforeCheckout(ref, context, provider);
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
          _trackRedirectFailed(provider, 'server_error');
          appLogger.error('Error redirecting to payment: ${failure.error}');
          context.showSnackBar(failure.localizedErrorMessage);
        },
        (url) async {
          context.hideLoadingDialog();
          final normalizedUrl = UrlUtils.normalizeWebviewUrl(url);
          if (normalizedUrl.isEmpty) {
            _trackRedirectFailed(provider, 'empty_url');
            context.showSnackBar('empty_url'.i18n);
            appLogger.error('Empty payment redirect URL');
            return;
          }
          if (!UrlUtils.isSupportedWebviewUrl(normalizedUrl)) {
            _trackRedirectFailed(provider, 'unsupported_url');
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
            final secondsOpen = _secondsOpen(openedAt);
            if (!context.mounted) return;
            // Alipay/WeChat may finish in their own app, without a webview redirect.
            await onPurchaseResult(
              purchaseResult ?? true,
              context,
              ref,
              provider: provider,
              expirationBefore: userBefore.expiration,
              unconfirmedClose: purchaseResult == null,
              secondsOpen: secondsOpen,
            );
          } catch (e) {
            _trackRedirectFailed(
              provider,
              opened ? 'confirmation_error' : 'webview_error',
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
    String provider,
  ) async {
    try {
      return (await ref.read(homeProvider.future)).legacyUserData;
    } catch (_) {
      appLogger.error('Could not load account before checkout');
      _trackFailed(provider, 'account_unavailable');
      if (context.mounted) {
        context.showSnackBar('it_looks_like_something_went_wrong'.i18n);
      }
      return null;
    }
  }

  void _trackStarted(String provider, WidgetRef ref) {
    CheckoutFunnel.remember({'provider': provider});
    Telemetry.track(CheckoutEvent.paymentStarted, {
      'provider': provider,
      'plan': ref.read(plansProvider.notifier).userSelectedPlan?.id,
    });
  }

  void _trackRedirectFailed(String provider, String reason) =>
      _trackFailed(provider, reason, stage: 'redirect');

  void _trackFailed(
    String provider,
    String reason, {
    String stage = 'payment',
  }) => Telemetry.track(CheckoutEvent.paymentFailed, {
    'provider': provider,
    'stage': stage,
    'reason': reason,
  });

  /// How long the payment page was open; null on Linux, which can't see it close.
  int? _secondsOpen(DateTime openedAt) => PlatformUtils.isLinux
      ? null
      : DateTime.now().difference(openedAt).inSeconds;

  /// [unconfirmedClose] marks a webview that was closed without a completion
  /// redirect: the backend is still checked (the payment may have settled),
  /// but a negative result is treated as a deliberate cancel, not an error.
  Future<void> onPurchaseResult(
    bool purchased,
    BuildContext context,
    WidgetRef ref, {
    required String provider,
    required int expirationBefore,
    String? subscriptionBefore,
    bool unconfirmedClose = false,
    int? secondsOpen,
  }) async {
    if (!purchased) {
      Telemetry.track(CheckoutEvent.paymentCancelled, {
        'provider': provider,
        'seconds_open': secondsOpen,
      });
      context.showSnackBar('purchase_not_completed'.i18n);
      ref.read(paymentSessionProvider.notifier).clearRedirect();
      return;
    }
    context.showLoadingDialog();
    final confirmStarted = DateTime.now();
    // Read now: ref can't be used if the screen closes while confirming.
    final planId = ref.read(plansProvider.notifier).userSelectedPlan?.id;
    final purchaseConfirmed = await checkUserAccountStatus(
      ref,
      context,
      expirationBefore: expirationBefore,
      subscriptionBefore: subscriptionBefore,
      delays: kPurchaseConfirmationDelays,
    );
    Telemetry.track(
      purchaseConfirmed
          ? CheckoutEvent.completed
          : CheckoutEvent.confirmationTimedOut,
      {
        'provider': provider,
        'plan': planId,
        'seconds_to_confirm': DateTime.now()
            .difference(confirmStarted)
            .inSeconds,
        'unconfirmed_close': unconfirmedClose,
        'seconds_open': secondsOpen,
        // Linux can't see the window close, so this may fire mid-payment.
        if (PlatformUtils.isLinux) 'window_observed': false,
      },
    );
    if (purchaseConfirmed) CheckoutFunnel.finished();
    if (!context.mounted) return;
    context.hideLoadingDialog();
    if (purchaseConfirmed) {
      ref.read(paymentSessionProvider.notifier).clearRedirect();
      resolveRoute(context);
    } else if (unconfirmedClose) {
      appLogger.info(
        'Webview closed without completion redirect and backend shows no '
        'new purchase; treating as cancel',
      );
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
    useEffect(() {
      CheckoutFunnel.reached('order_summary');
      Telemetry.track(CheckoutEvent.orderSummaryViewed, {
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
                // Scale logos down on narrow tiles instead of overflowing.
                Flexible(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: LogsPath(logoPaths: method.providers.icons),
                  ),
                ),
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
