import 'dart:io';

import 'package:auto_route/auto_route.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:lantern/core/common/common.dart';
import 'package:lantern/core/services/app_purchase.dart';
import 'package:lantern/core/services/injection_container.dart';
import 'package:lantern/core/telemetry/telemetry.dart';
import 'package:lantern/core/utils/screen_utils.dart';
import 'package:lantern/core/widgets/app_rich_text.dart';
import 'package:lantern/core/widgets/loading_indicator.dart';
import 'package:lantern/features/home/provider/app_setting_notifier.dart';
import 'package:lantern/features/home/provider/country_code_notifier.dart';
import 'package:lantern/features/home/provider/home_notifier.dart';
import 'package:lantern/features/plans/feature_list.dart';
import 'package:lantern/features/plans/plans_list.dart';
import 'package:lantern/features/plans/provider/payment_notifier.dart';
import 'package:lantern/features/plans/provider/plans_notifier.dart';
import 'package:lantern/features/plans/provider/referral_notifier.dart';
import 'package:lantern/features/plans/restore_purchase_mixin.dart';

import '../../core/models/plan_data.dart';
import '../../core/models/referral_attach_response.dart';

@RoutePage(name: 'Plans')
class Plans extends StatefulHookConsumerWidget {
  const Plans({super.key, this.referralCode});

  /// Referral/affiliate code delivered via a deep link
  /// (https://lantern.io/affiliate/<code>); applied automatically on open.
  final String? referralCode;

  @override
  ConsumerState<Plans> createState() => _PlansState();
}

class _PlansState extends ConsumerState<Plans>
    with RestorePurchaseMixin<Plans> {
  late TextTheme textTheme;

  @override
  void initState() {
    super.initState();
    final code = widget.referralCode;
    if (code != null && code.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _applyDeepLinkCode(code),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    // Billing availability changes when the country-code event arrives.
    ref.watch(countryCodeProvider);
    textTheme = Theme.of(context).textTheme;
    return BaseScreen(
      backgroundColor: context.bgElevated,
      padded: false,
      resizeToAvoidBottomInset: false,
      appBar: CustomAppBar(
        title: SizedBox(
          height: 20.h,
          child: LanternLogo(color: context.textPrimary, isPro: true),
        ),
        backgroundColor: context.bgElevated,
        leading: IconButton(
          icon: Icon(Icons.close),
          onPressed: () {
            appRouter.maybePop();
          },
        ),
        actions: [
          if (AppBuildInfo.enablePayments)
            IconButton(icon: Icon(Icons.more_vert), onPressed: onMenuTap),
        ],
      ),
      title: "",
      body: SafeArea(bottom: !PlatformUtils.isIOS, child: _buildBody()),
    );
  }

  Widget _buildBody() {
    if (!AppBuildInfo.enablePayments) return _buildLicenseOnlyBody();
    final plansState = ref.watch(plansProvider);
    return Column(
      children: [
        // Features fill whatever space the bottom section leaves, centered.
        Expanded(
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: defaultSize),
            child: Center(child: FeatureList()),
          ),
        ),
        SizedBox(height: defaultSize),
        DividerSpace(padding: EdgeInsets.zero),
        // Bottom section sizes to its content: plans, then the CTA button.
        Container(
          color: context.bgSurface,
          padding: EdgeInsets.symmetric(
            horizontal: context.isSmallDevice ? 0 : defaultSize,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              SizedBox(height: 10),
              _buildAffiliateBanner(),
              Padding(
                padding: EdgeInsets.only(left: context.isSmallDevice ? 16 : 0),
                child: plansState.when(
                  data: (data) {
                    if (data.plans.isEmpty) {
                      return Text(
                        'plans_fetch_error'.i18n,
                        style: textTheme.labelLarge,
                      );
                    }
                    return PlansListView(data: data);
                  },
                  loading: () {
                    return Center(child: LoadingIndicator());
                  },
                  error: (error, stackTrace) {
                    return Column(
                      children: [
                        Text(
                          'plans_fetch_error'.i18n,
                          style: textTheme.labelLarge,
                        ),
                        AppTextButton(
                          label: 'retry'.i18n,
                          onPressed: () {
                            ref.read(plansProvider.notifier).retryFetchPlans();
                          },
                        ),
                      ],
                    );
                  },
                ),
              ),
              SizedBox(height: defaultSize),
              Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: context.isSmallDevice ? defaultSize : 0,
                ),
                child: PrimaryButton(
                  buttonKey: const Key('plans.cta'),
                  label: 'get_lantern_pro'.i18n,
                  isTaller: true,
                  enabled:
                      !plansState.hasError &&
                      (plansState.value?.plans.isNotEmpty ?? false),
                  onPressed: onGetLanternProTap,
                ),
              ),
              ValueListenableBuilder<bool>(
                valueListenable: sl<AppPurchase>().productsLoaded,
                builder: (context, _, _) {
                  if (!sl<AppPurchase>().isStoreBillingAvailable) {
                    return const SizedBox.shrink();
                  }
                  return Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Center(
                      child: AppRichText(
                        key: const Key('plans.restore'),
                        texts: '${'already_purchased'.i18n} ',
                        boldTexts: 'restore_purchase'.i18n,
                        boldUnderline: true,
                        boldOnPressed: _restorePurchaseFlow,
                      ),
                    ),
                  );
                },
              ),
              if (PlatformUtils.isIOS) ...{
                SizedBox(height: 8),
                Padding(
                  padding: const EdgeInsets.only(left: 8.0),
                  child: Text(
                    'subscription_renewal_info'.i18n,
                    style: textTheme.labelMedium!.copyWith(
                      color: context.textTertiary,
                    ),
                  ),
                ),
                IntrinsicHeight(
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceAround,
                    children: <Widget>[
                      AppTextButton(
                        label: 'privacy_policy'.i18n,
                        fontSize: 12,
                        textColor: context.textTertiary,
                        onPressed: () {
                          UrlUtils.openWithSystemBrowser(AppUrls.privacyPolicy);
                        },
                      ),
                      VerticalDivider(indent: 10, endIndent: 10),
                      AppTextButton(
                        label: 'terms_of_service'.i18n,
                        fontSize: 12,
                        textColor: context.textTertiary,
                        onPressed: () {
                          UrlUtils.openWithSystemBrowser(
                            AppUrls.termsOfService,
                          );
                        },
                      ),
                    ],
                  ),
                ),
              },
              SizedBox(height: size24),
            ],
          ),
        ),
      ],
    );
  }

  /// Builds without in-app payments activate Pro with a license only.
  Widget _buildLicenseOnlyBody() {
    return Column(
      children: [
        Expanded(
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: defaultSize),
            child: Center(child: FeatureList()),
          ),
        ),
        SizedBox(height: defaultSize),
        DividerSpace(padding: EdgeInsets.zero),
        Container(
          color: context.bgSurface,
          padding: EdgeInsets.all(defaultSize),
          child: PrimaryButton(
            buttonKey: const Key('plans.license'),
            label: 'lantern_pro_license'.i18n,
            isTaller: true,
            onPressed: _openProLicense,
          ),
        ),
        SizedBox(height: size24),
      ],
    );
  }

  /// Banner shown above the plans list when an affiliate code is applied:
  /// the discount percentage plus a removable chip with the applied code.
  /// Referral (non-affiliate) codes keep the existing per-plan bonus message.
  Widget _buildAffiliateBanner() {
    final response = ref.watch(referralProvider);
    if (!response.isAffiliate) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: EdgeInsets.only(left: context.isSmallDevice ? 16 : 0, bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: defaultSize),
            child: Text(
              'discount_applied'.i18n.fill(['${response.discountPct}%']),
              style: textTheme.labelMedium!.copyWith(
                color: context.textSecondary,
              ),
            ),
          ),
          SizedBox(height: 6),
          Align(
            alignment: Alignment.centerLeft,
            child: Chip(
              label: Text(response.code),
              labelStyle: textTheme.titleSmall!.copyWith(
                color: context.textAttention,
              ),
              backgroundColor: context.bgAttention,
              deleteIcon: Icon(
                Icons.close,
                size: 18,
                color: context.textAttention,
              ),
              onDeleted: _onRemoveAffiliateCode,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(24),
                side: BorderSide(color: context.borderAttention),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Clears the affiliate code and refetches the base plans; the notifier
  /// reloads the base SKUs so a later purchase is charged full price.
  void _onRemoveAffiliateCode() {
    appLogger.info('Removing applied affiliate code');
    ref.read(referralProvider.notifier).resetReferral();
    ref.read(plansProvider.notifier).fetchPlans();
  }

  void onMenuTap() {
    final isReferralApplied = ref.read(referralProvider).isApplied;
    showAppBottomSheet(
      context: context,
      title: 'payment_options'.i18n,
      scrollControlDisabledMaxHeightRatio: context.isSmallDevice ? 0.5 : 0.4,
      builder: (context, scrollController) {
        return ListView(
          shrinkWrap: true,
          padding: EdgeInsets.zero,
          controller: scrollController,
          children: [
            if (!isReferralApplied) ...{
              AppTile(
                icon: AppImagePaths.star,
                label: isStoreVersion()
                    ? 'promo_code'.i18n
                    : 'promo_referral_code'.i18n,
                onPressed: () {
                  context.pop();
                  showReferralCodeDialog();
                },
              ),
              DividerSpace(),
            },
            AppTile(
              icon: AppImagePaths.keypad,
              label: 'lantern_pro_license'.i18n,
              onPressed: () {
                context.pop();
                _openProLicense();
              },
            ),
          ],
        );
      },
    );
  }

  String get _checkoutEmail {
    final user = ref.read(homeProvider).value?.legacyUserData;
    return user != null && user.hasUsableEmail ? user.email : '';
  }

  void _openProLicense() {
    final appSetting = ref.read(appSettingProvider);
    final email = _checkoutEmail;
    if (appSetting.userLoggedIn && email.isNotEmpty) {
      appRouter.push(LanternProLicense(email: email, code: ''));
      return;
    }
    appRouter.popAndPush(AddEmail(authFlow: AuthFlow.lanternProLicense));
  }

  void showReferralCodeDialog() {
    final referralCodeController = TextEditingController();
    AppDialog.customDialog(
      context: context,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          SizedBox(height: 24),
          AppImage(path: AppImagePaths.star, height: 48),
          SizedBox(height: defaultSize),
          Text(
            isStoreVersion() ? 'promo_code'.i18n : 'promo_referral_code'.i18n,
            style: textTheme.headlineSmall!.copyWith(
              color: context.textPrimary,
            ),
          ),
          SizedBox(height: 24),
          AppTextField(
            label: isStoreVersion()
                ? 'promo_code'.i18n
                : 'promo_referral_code'.i18n,
            controller: referralCodeController,
            hintText: 'XXXXXX',
            prefixIcon: AppImagePaths.star,
            autofocus: true,
            textInputAction: TextInputAction.done,
            onSubmitted: onReferralCodeContinue,
          ),
        ],
      ),
      action: [
        AppTextButton(
          label: 'cancel'.i18n,
          underLine: false,
          textColor: context.textDisabled,
          onPressed: () {
            appRouter.pop();
          },
        ),
        AppTextButton(
          label: 'continue'.i18n,
          onPressed: () => onReferralCodeContinue(referralCodeController.text),
        ),
      ],
    );
  }

  /// Applies a deep-linked affiliate code once the plans have loaded;
  /// applying earlier would let the in-flight plans fetch overwrite the
  /// discounted plans returned by the code.
  Future<void> _applyDeepLinkCode(String code) async {
    if (!mounted) return;
    try {
      await ref.read(plansProvider.future);
    } catch (e) {
      appLogger.warning(
        '[Plans] Plans failed to load, skipping deep-linked code: $e',
      );
      return;
    }
    if (!mounted) return;
    await applyReferralCode(code);
  }

  Future<void> onReferralCodeContinue(String code) async {
    if (code.trim().isEmpty) {
      context.showSnackBar('please_enter_referral_code'.i18n);
      return;
    }
    appRouter.pop();
    await applyReferralCode(code);
  }

  Future<void> applyReferralCode(String code) async {
    context.showLoadingDialog();
    final result = await ref
        .read(referralProvider.notifier)
        .applyReferralCodeV2(code);
    if (!mounted) return;

    final failure = result.getLeft().toNullable();
    if (failure != null) {
      appLogger.error('Error applying referral code: $failure');
      context.hideLoadingDialog();
      AppDialog.errorDialog(
        context: context,
        title: 'error'.i18n,
        content: failure.localizedErrorMessage,
      );
      return;
    }

    appLogger.info('Successfully applied referral code');
    context.hideLoadingDialog();
    context.showSnackBar('referral_code_applied'.i18n);
  }

  void onGetLanternProTap() {
    final userSelectedPlan = ref
        .read(plansProvider.notifier)
        .currentSelectedPlan;
    if (userSelectedPlan == null) {
      appLogger.warning(
        'Get Lantern Pro tapped with no plan from the current list',
      );
      return;
    }
    appLogger.info(
      'Get Lantern Pro button tapped with plan: ${userSelectedPlan.id}',
    );

    final appSetting = ref.read(appSettingProvider);
    final isPro = ref.read(isUserProProvider);
    final needsEmailBinding =
        ref.read(homeProvider).value?.hasLegacyPlaceholderEmail ?? false;

    // A legacy Pro account can renew before the client marks it as logged in.
    if (isPro && (appSetting.userLoggedIn || needsEmailBinding)) {
      appLogger.info('Pro user renewal flow, routing by platform');
      _renewalFlowByPlatform(userSelectedPlan);
      return;
    }

    switch (Platform.operatingSystem) {
      case 'android':
        if (isStoreVersion()) {
          /// user is using play store version
          appLogger.info('Starting in app purchase flow');
          startInAppPurchaseFlow(userSelectedPlan);
          return;
        }
        appLogger.info('Starting sign up flow for android');
        signUpFlow();
        break;
      case 'ios':
        appLogger.info('Starting in app purchase flow IOS');
        startInAppPurchaseFlow(userSelectedPlan);
        break;
      default:
        signUpFlow();
    }
  }

  void _renewalFlowByPlatform(Plan plan) {
    switch (Platform.operatingSystem) {
      case 'ios':
        appLogger.info('Pro renewal: starting in-app purchase flow for iOS');
        startInAppPurchaseFlow(plan);
        break;
      case 'android':
        if (isStoreVersion()) {
          appLogger.info(
            'Pro renewal: starting in-app purchase flow for Android store',
          );
          startInAppPurchaseFlow(plan);
          return;
        }
        appLogger.info('Pro renewal: routing to payment method screen');
        _pushRenewalPaymentScreen();
        break;
      default:
        appLogger.info('Pro renewal: routing to payment method screen');
        _pushRenewalPaymentScreen();
    }
  }

  void _pushRenewalPaymentScreen() {
    final email = _checkoutEmail;
    if (email.isEmpty) {
      appRouter.push(AddEmail(authFlow: AuthFlow.renewSubscription));
      return;
    }
    appRouter.push(
      ChoosePaymentMethod(email: email, authFlow: AuthFlow.renewSubscription),
    );
  }

  Future<void> startInAppPurchaseFlow(Plan plan) async {
    context.showLoadingDialog();
    // Mark a payment as in flight so that ConfirmEmail's back-press guard
    // (confirm_email.dart) preserves the anonymous account if the user
    // backs out before signup completes — same protection Stripe and the
    // external paymentRedirect flow already get.
    ref.read(paymentSessionProvider.notifier).markRedirectInitiated();
    // Forward any applied affiliate/referral code so the purchase is attributed
    // to the affiliate at acknowledgment. Empty when no code is applied.
    final couponCode = ref.read(referralProvider).code;
    final payments = ref.read(paymentProvider.notifier);
    final store = Platform.isIOS ? 'app_store' : 'play_store';
    trackEvent(CheckoutEvent.started, {'provider': store, 'plan': plan.id});
    final result = await payments.startInAppPurchaseFlow(
      planId: plan.id,
      couponCode: couponCode,
      onSuccess: (purchase) {
        trackEvent(CheckoutEvent.storePurchased, {'provider': store});
        processPurchase(purchase, plan);
      },
      onError: (error) {
        trackEvent(CheckoutEvent.failed, {
          'provider': store,
          'reason': 'store_error',
        });
        ref.read(paymentSessionProvider.notifier).clearRedirect();
        if (!mounted) return;
        context.hideLoadingDialog();
        context.showSnackBar(error);
        appLogger.error('Error subscribing to plan: $error');
      },
    );
    if (result.isLeft()) {
      trackEvent(CheckoutEvent.failed, {
        'provider': store,
        'reason': 'start_error',
      });
    }
    if (!mounted) return;
    result.fold((error) {
      ref.read(paymentSessionProvider.notifier).clearRedirect();
      context.hideLoadingDialog();
      context.showSnackBar(error.localizedErrorMessage);
      appLogger.error('Error subscribing to plan: $error', error);
    }, (_) {});
  }

  Future<void> processPurchase(PurchaseDetails purchase, Plan plan) async {
    context.hideLoadingDialog();
    appLogger.info('Subscription successful for plan: ${plan.id}');

    /// Refresh user data from core to update UI immediately after purchase acknowledgment.
    await ref.read(homeProvider.notifier).refreshUser();

    /// IOS Send old purchases to stream
    sl<AppPurchase>().clearCallbacks();

    final appSetting = ref.read(appSettingProvider);
    if (appSetting.userLoggedIn) {
      /// Renewal: user is already logged in, so the back-press protection
      /// the redirect flag was guarding is no longer relevant.
      ref.read(paymentSessionProvider.notifier).clearRedirect();
      userRenewalFlow();
      return;
    }
    signUpFlow();
  }

  void signUpFlow() {
    final appSetting = ref.read(appSettingProvider);
    final email = _checkoutEmail;
    if (appSetting.userLoggedIn && email.isNotEmpty) {
      /// User is logged in but not pro — account created but purchase not completed or plan expired
      appRouter.push(
        ChoosePaymentMethod(email: email, authFlow: AuthFlow.renewSubscription),
      );
      return;
    }
    appLogger.debug('Sending user to AddEmail screen for sign up');
    appRouter.push(AddEmail(authFlow: AuthFlow.signUp));
  }

  Future<void> userRenewalFlow() async {
    appLogger.info('Purchase successful, verifying account status with server');
    context.showLoadingDialog();
    appLogger.debug("Checking user account status");
    final isPro = await checkUserAccountStatus(ref, context);
    context.hideLoadingDialog();
    if (isPro) {
      appLogger.debug("User is Pro, showing Lantern Pro dialog");
      AppDialog.showLanternProDialog(
        context: context,
        onPressed: () {
          appRouter.popUntilRoot();
        },
      );
      return;
    } else {
      appLogger.debug(
        "User has made purchase is not reflected in account status, showing Lantern Pro dialog just to avoid blocking flow",
      );
      AppDialog.dialog(
        context: context,
        title: "payment".i18n,
        content: 'it_looks_like_something_went_wrong'.i18n,
        onPressed: () {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            appRouter.popUntilRoot();
          });
        },
      );
    }
  }

  Future<void> _restorePurchaseFlow() => restorePurchaseFlow();
}
