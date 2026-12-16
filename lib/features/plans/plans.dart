import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:auto_route/auto_route.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:lantern/core/common/common.dart';
import 'package:lantern/core/models/user.dart';
import 'package:lantern/core/widgets/tv_shell.dart';
import 'package:loader_overlay/loader_overlay.dart';
import 'package:lantern/core/services/app_purchase.dart';
import 'package:lantern/core/services/injection_container.dart';
import 'package:lantern/core/telemetry/telemetry.dart';
import 'package:lantern/core/utils/screen_utils.dart';
import 'package:lantern/core/widgets/app_rich_text.dart';
import 'package:lantern/core/widgets/loading_indicator.dart';
import 'package:lantern/features/home/provider/app_setting_notifier.dart';
import 'package:lantern/features/home/provider/country_code_notifier.dart';
import 'package:lantern/features/home/provider/home_notifier.dart';
import 'package:lantern/features/plans/checkout_funnel.dart';
import 'package:lantern/features/plans/feature_list.dart';
import 'package:lantern/features/plans/plans_list.dart';
import 'package:lantern/features/plans/provider/payment_notifier.dart';
import 'package:lantern/features/plans/provider/plans_notifier.dart';
import 'package:lantern/features/plans/provider/referral_notifier.dart';
import 'package:lantern/features/plans/restore_purchase_mixin.dart';
import 'package:lantern/lantern/lantern_service_notifier.dart';

import '../../core/models/plan_data.dart';
import '../../core/models/referral_attach_response.dart';

/// TV layout: the benefits column's width and the gap before the plans.
const double _tvWhyUpgradeWidth = 380;
const double _tvColumnGap = 64;

@RoutePage(name: 'Plans')
class Plans extends StatefulHookConsumerWidget {
  const Plans({super.key, this.referralCode, this.checkoutSource = 'unknown'});

  /// Referral/affiliate code delivered via a deep link
  /// (https://lantern.io/affiliate/<code>); applied automatically on open.
  final String? referralCode;
  final String checkoutSource;

  @override
  ConsumerState<Plans> createState() => _PlansState();
}

class _PlansState extends ConsumerState<Plans>
    with RestorePurchaseMixin<Plans> {
  late TextTheme textTheme;
  late final CheckoutVisit _checkoutVisit;
  Completer<void>? _storePayment;
  bool _storeLaunching = false;

  @override
  CheckoutVisit get restoreCheckoutVisit => _checkoutVisit;

  /// TV: focus nodes for the controls this screen gives focus to itself.
  final _tvCtaFocus = FocusNode(debugLabel: 'plans.cta');
  final _tvRetryFocus = FocusNode(debugLabel: 'plans.retry');
  final _tvPromoFocus = FocusNode(debugLabel: 'plans.promo_code');
  final _tvLicenseFocus = FocusNode(debugLabel: 'plans.license');

  /// The control this screen last focused; cleared when it loses focus.
  FocusNode? _tvPlacedFocus;

  void _tvPlacedFocusChanged() {
    final placed = _tvPlacedFocus;
    if (placed == null) return;
    if (!placed.hasFocus) {
      placed.removeListener(_tvPlacedFocusChanged);
      _tvPlacedFocus = null;
    }
  }

  @override
  void dispose() {
    _tvCtaFocus.dispose();
    _tvPlacedFocus?.removeListener(_tvPlacedFocusChanged);
    _tvRetryFocus.dispose();
    _tvPromoFocus.dispose();
    _tvLicenseFocus.dispose();
    _checkoutVisit.closed();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _checkoutVisit = CheckoutFunnel.opened(ref, source: widget.checkoutSource);
    if (AppBuildInfo.enablePayments) {
      ref.listenManual(plansProvider, (_, plans) {
        if (plans.isLoading || CheckoutFunnel.current != _checkoutVisit) return;
        final reason = plans.hasError
            ? 'fetch_error'
            : (plans.value?.plans.isEmpty ?? false ? 'empty' : null);
        if (reason == null) return;
        _checkoutVisit.track(CheckoutEvent.plansLoadFailed, {'reason': reason});
      }, fireImmediately: true);
    }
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
    if (PlatformUtils.isTv && AppBuildInfo.enablePayments) {
      return _buildTvScreen();
    }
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
        // Features fill whatever space the bottom section leaves, centered,
        // and scroll when the plans leave too little.
        Expanded(
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: defaultSize),
            child: Center(child: SingleChildScrollView(child: FeatureList())),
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
                child: _plansListOrStatus(plansState),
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
                  child: ListenableBuilder(
                    // A late catalog can drop the picked commitment.
                    listenable: Listenable.merge([
                      ref.read(plansProvider.notifier).commitmentPicked,
                      sl<AppPurchase>().storePricesVersion,
                    ]),
                    builder: (context, _) => Text(
                      switch (ref
                          .read(plansProvider.notifier)
                          .selectedCommitment) {
                        final commitment? =>
                          'subscription_commitment_info'.i18n.fill([
                            commitment.payments,
                            commitment.monthly,
                            commitment.total,
                            commitment.payments,
                          ]),
                        null => 'subscription_renewal_info'.i18n,
                      },
                      style: textTheme.labelMedium!.copyWith(
                        color: context.textTertiary,
                      ),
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

  /// The plan cards, or their loading or error state.
  Widget _plansListOrStatus(AsyncValue<PlansData> plansState) {
    return plansState.when(
      // An empty list is a failed fetch too, with the same Retry.
      data: (data) =>
          data.plans.isEmpty ? _plansFetchError() : PlansListView(data: data),
      loading: () => Center(child: LoadingIndicator()),
      error: (_, _) => _plansFetchError(),
    );
  }

  Widget _plansFetchError() {
    void retry() => ref.read(plansProvider.notifier).retryFetchPlans();
    return Column(
      children: [
        Text('plans_fetch_error'.i18n, style: textTheme.labelLarge),
        if (PlatformUtils.isTv)
          PrimaryButton(
            buttonKey: const Key('plans.retry'),
            focusNode: _tvRetryFocus,
            label: 'retry'.i18n,
            onPressed: retry,
          )
        else
          AppTextButton(label: 'retry'.i18n, onPressed: retry),
      ],
    );
  }

  /// The full-screen TV layout: logo and benefits on the left (not
  /// focusable); plan cards, "Get Lantern Pro" and links on the right.
  /// No Restore Purchase here; Settings keeps it.
  Widget _buildTvScreen() {
    final plansState = ref.watch(plansProvider);
    // A value kept during a refetch is not ready: the list shows loading.
    final plansReady = _tvPlansReady(plansState);
    final isReferralApplied = ref.watch(referralProvider).isApplied;
    // A no-op while the viewer holds focus on this screen.
    _tvInitialFocus(_tvFocusTargetFor(plansState, isReferralApplied));
    final textDirection = Directionality.of(context);
    // Back and Close wait for a checkout; a second press leaves anyway.
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_tvStoreBusy) {
          if (!_tvLeaveWhileBusy) {
            _tvLeaveWhileBusy = true;
            return;
          }
          context.hideLoadingDialog();
        }
        final navigator = Navigator.of(context);
        if (navigator.canPop()) navigator.pop();
      },
      child: Scaffold(
        backgroundColor: context.bgElevated,
        // The columns are sized to the screen, not the keyboard.
        resizeToAvoidBottomInset: false,
        // Reading order, scrolling the focused control into the safe area.
        body: FocusTraversalGroup(
          policy: ReadingOrderTraversalPolicy(
            requestFocusCallback: tvRequestFocus,
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: tvSafeMarginH,
              vertical: tvSafeMarginV,
            ),
            child: Stack(
              // The close button's ring reaches past the safe margin's corner.
              clipBehavior: Clip.none,
              children: [
                // The columns keep their physical places in right-to-left locales.
                LayoutBuilder(
                  builder: (context, constraints) => Directionality(
                    textDirection: TextDirection.ltr,
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SizedBox(
                          width: math.min(
                            _tvWhyUpgradeWidth,
                            constraints.maxWidth * 0.42,
                          ),
                          child: ExcludeFocus(
                            child: Directionality(
                              textDirection: textDirection,
                              // Clips rather than overflows on a short TV.
                              child: SingleChildScrollView(
                                physics: const NeverScrollableScrollPhysics(),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    const SizedBox(height: 80),
                                    Padding(
                                      // Lines the logo up with the benefit icons.
                                      padding: const EdgeInsetsDirectional.only(
                                        start: defaultSize,
                                      ),
                                      child: AppImage(
                                        path: AppImagePaths.lanternPro,
                                        color: context.textPrimary,
                                        width: 246,
                                        height: 32,
                                        fit: BoxFit.contain,
                                      ),
                                    ),
                                    const SizedBox(height: 40),
                                    const FeatureList(),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: _tvColumnGap),
                        Expanded(
                          child: Directionality(
                            textDirection: textDirection,
                            child: SingleChildScrollView(
                              child: ConstrainedBox(
                                constraints: BoxConstraints(
                                  minHeight: constraints.maxHeight,
                                ),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    _buildAffiliateBanner(),
                                    _plansListOrStatus(plansState),
                                    const SizedBox(height: 28),
                                    PrimaryButton(
                                      buttonKey: const Key('plans.cta'),
                                      focusNode: _tvCtaFocus,
                                      label: 'get_lantern_pro'.i18n,
                                      enabled: plansReady,
                                      onPressed: _tvGetLanternPro,
                                    ),
                                    const SizedBox(height: 20),
                                    // The three-dot menu's items as links; no Restore Purchase.
                                    Wrap(
                                      alignment: WrapAlignment.spaceBetween,
                                      spacing: defaultSize,
                                      runSpacing: 8,
                                      children: [
                                        if (!isReferralApplied)
                                          AppTextButton(
                                            key: const Key('plans.promo_code'),
                                            focusNode: _tvPromoFocus,
                                            label: isStoreVersion()
                                                ? 'promo_code'.i18n
                                                : 'promo_referral_code'.i18n,
                                            onPressed:
                                                _tvShowReferralCodeDialog,
                                          ),
                                        AppTextButton(
                                          key: const Key('plans.license'),
                                          focusNode: _tvLicenseFocus,
                                          label: 'lantern_pro_license'.i18n,
                                          onPressed: _tvOpenProLicense,
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                // Close, with its glyph on the safe margin's corner.
                Positioned(
                  left: -12,
                  top: -12,
                  child: TvNotInitialFocus(
                    child: IconButton(
                      key: const Key('plans.close'),
                      icon: const Icon(Icons.close),
                      tooltip: MaterialLocalizations.of(context)
                          .closeButtonTooltip,
                      onPressed: () => Navigator.of(context).maybePop(),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Focuses [node] after the frame, unless the viewer moved focus or
  /// another route covers this one.
  void _tvInitialFocus(FocusNode node) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (!(ModalRoute.of(context)?.isCurrent ?? true)) return;
      // A backgrounded app parks focus on the root scope.
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      if (lifecycle != null && lifecycle != AppLifecycleState.resumed) return;
      final focused = FocusManager.instance.primaryFocus;
      final scope = FocusScope.of(context);
      final viewerMoved =
          focused != null &&
          focused != scope &&
          focused.ancestors.contains(scope) &&
          !identical(focused, _tvPlacedFocus);
      if (viewerMoved) return;
      _tvPlacedFocus?.removeListener(_tvPlacedFocusChanged);
      _tvPlacedFocus = node;
      node.addListener(_tvPlacedFocusChanged);
      tvRequestFocus(node);
    });
  }

  /// Whether the cards are showing with at least one plan to pick.
  static bool _tvPlansReady(AsyncValue<PlansData> state) =>
      state is AsyncData<PlansData> && state.value.plans.isNotEmpty;

  /// The control that takes focus for [state]: the first link while
  /// loading, the button once the cards show, otherwise Retry.
  FocusNode _tvFocusTargetFor(
    AsyncValue<PlansData> state,
    bool isReferralApplied,
  ) {
    if (state.isLoading) {
      return isReferralApplied ? _tvLicenseFocus : _tvPromoFocus;
    }
    return _tvPlansReady(state) ? _tvCtaFocus : _tvRetryFocus;
  }

  /// True while the app-wide loading overlay is up. It is not a route, so
  /// keys still reach this screen; its controls wait until it hides.
  bool get _tvStoreBusy => context.loaderOverlay.visible;

  /// Back or Close was pressed once during the current store operation.
  bool _tvLeaveWhileBusy = false;

  /// A purchase is done and its account refresh runs with the overlay down.
  bool _tvFinishingPurchase = false;

  void _tvShowReferralCodeDialog() {
    if (_tvStoreBusy) return;
    _tvLeaveWhileBusy = false;
    showReferralCodeDialog();
  }

  void _tvOpenProLicense() {
    if (_tvStoreBusy) return;
    _openProLicense();
  }

  void _tvGetLanternPro() {
    if (_tvStoreBusy || _tvFinishingPurchase) return;
    // A reload may have replaced the cards since the press.
    if (!_tvPlansReady(ref.read(plansProvider))) return;
    _tvLeaveWhileBusy = false;
    onGetLanternProTap();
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
    // Not under a running checkout (a TV remote still reaches the chip).
    if (context.loaderOverlay.visible) return;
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

  void _openProLicense() {
    final appSetting = ref.read(appSettingProvider);
    final email = ref.read(userEmailProvider);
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
    final referral = ref.read(referralProvider);
    _checkoutVisit.track(CheckoutEvent.promoSubmitted, {
      'accepted': failure == null,
      if (failure == null)
        'kind': referral.isAffiliate ? 'affiliate' : 'referral',
    });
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
    _checkoutVisit.remember({'plan': userSelectedPlan.id});
    _checkoutVisit.track(CheckoutEvent.planSelected);

    final appSetting = ref.read(appSettingProvider);
    final isPro = ref.read(isUserProProvider);

    /// Pro user coming to renew — send directly to payment screen by platform
    if (appSetting.userLoggedIn && isPro) {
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
    final email = ref.read(userEmailProvider);
    // Sometime pro user can have empty email, (ex v7 or v8 users)
    // if email is empty then ask user for email-
    if (email.isEmpty) {
      appRouter.push(
        AddEmail(
          authFlow: AuthFlow.renewSubscription,
          checkoutVisit: _checkoutVisit,
        ),
      );
      return;
    }
    appRouter.push(
      ChoosePaymentMethod(
        email: email,
        authFlow: AuthFlow.renewSubscription,
        checkoutVisit: _checkoutVisit,
      ),
    );
  }

  Future<void> startInAppPurchaseFlow(Plan plan) async {
    if (_storeLaunching) return;
    _storeLaunching = true;
    try {
      await _launchStorePayment(plan);
    } finally {
      _storeLaunching = false;
    }
  }

  Future<void> _launchStorePayment(Plan plan) async {
    // Opening a store sheet isn't a payment. A cancelled retry gives signup
    // back to the previous checkout even after the sheet has opened.
    final previous = _storePayment;
    final payment = _storePayment = Completer<void>();
    void reject() {
      if (payment.isCompleted) return;
      if (_storePayment == payment) _storePayment = previous;
      payment.complete();
    }

    // Keep the billing choice from the tap even if the catalog changes
    // while we refresh the account. The store rechecks availability.
    final commitment = ref.read(plansProvider.notifier).commitmentSelected;
    final renewal = ref.read(appSettingProvider).userLoggedIn;
    final checkout = CheckoutPayment(
      _checkoutVisit,
      provider: CheckoutFunnel.storeProvider,
      plan: plan.id,
    );
    final route = ModalRoute.of(context);
    int? expirationBefore;
    context.showLoadingDialog();
    if (renewal) {
      final user = await userDataBeforeCheckout(ref, context, checkout);
      if (!mounted || user == null || route?.isCurrent != true) {
        reject();
        if (mounted) context.hideLoadingDialog();
        return;
      }
      // A new Stripe subscription cannot confirm an App Store or Play renewal.
      expirationBefore = user.expiration;
    }

    // Mark a payment as in flight so that ConfirmEmail's back-press guard
    // (confirm_email.dart) preserves the anonymous account if the user
    // backs out before signup completes — same protection Stripe and the
    // external paymentRedirect flow already get.
    ref.read(paymentSessionProvider.notifier).markRedirectInitiated();
    // Forward any applied affiliate/referral code so the purchase is attributed
    // to the affiliate at acknowledgment. Empty when no code is applied.
    final couponCode = ref.read(referralProvider).code;
    final payments = ref.read(paymentProvider.notifier);
    final service = ref.read(lanternServiceProvider);
    UserResponseModel? confirmedUser;

    bool active() =>
        mounted &&
        route?.isCurrent == true &&
        _storePayment == payment &&
        CheckoutFunnel.current == _checkoutVisit;

    Future<bool> confirm() => pollForPurchase(
      service,
      expirationBefore: expirationBefore,
      onConfirmed: (user) => confirmedUser = user,
    );

    checkout.markPending();
    final result = await payments.startInAppPurchaseFlow(
      planId: plan.id,
      couponCode: couponCode,
      commitment: commitment,
      onSuccess: (_) async {
        if (payment.isCompleted) return;
        payment.complete();
        if (renewal && active()) {
          ref.read(paymentSessionProvider.notifier).clearRedirect();
          context.showLoadingDialog();
        }
        final confirmed = await checkout.storePurchased(
          confirm: renewal ? confirm : null,
        );
        // A pending receipt can settle while the store decides on a retry.
        if (_storePayment != payment) await _storePayment?.future;
        if (!mounted || !active()) return;
        if (renewal) {
          if (confirmedUser case final user?) {
            ref.read(homeProvider.notifier).updateUserData(user);
          }
          _showRenewalResult(confirmed);
          return;
        }
        if (!confirmed) return;
        context.hideLoadingDialog();
        _tvFinishingPurchase = true;
        try {
          await ref.read(homeProvider.notifier).refreshUser();
        } finally {
          _tvFinishingPurchase = false;
        }
        if (active()) {
          // A pending notification may have cleared the original signup guard.
          ref.read(paymentSessionProvider.notifier).markRedirectInitiated();
          signUpFlow();
        }
      },
      onError: (error) {
        checkout.storeError(error);
        final showError = active();
        if (error != AppPurchase.purchasePending &&
            error != AppPurchase.verificationPending) {
          reject();
        }
        if (!showError) return;
        ref.read(paymentSessionProvider.notifier).clearRedirect();
        context.hideLoadingDialog();
        context.showSnackBar(error);
        appLogger.error('Error subscribing to plan: $error');
      },
    );
    result.fold((error) {
      checkout.failed('start_error');
      if (active()) {
        ref.read(paymentSessionProvider.notifier).clearRedirect();
        context.hideLoadingDialog();
        context.showSnackBar(error.localizedErrorMessage);
        appLogger.error('Error subscribing to plan: $error', error);
      }
      reject();
    }, (_) {});
  }

  void signUpFlow() {
    final appSetting = ref.read(appSettingProvider);
    final email = ref.read(userEmailProvider);
    if (appSetting.userLoggedIn && email.isNotEmpty) {
      /// User is logged in but not pro — account created but purchase not completed or plan expired
      appRouter.push(
        ChoosePaymentMethod(
          email: email,
          authFlow: AuthFlow.renewSubscription,
          checkoutVisit: _checkoutVisit,
        ),
      );
      return;
    }
    appLogger.debug('Sending user to AddEmail screen for sign up');
    appRouter.push(
      AddEmail(authFlow: AuthFlow.signUp, checkoutVisit: _checkoutVisit),
    );
  }

  void _showRenewalResult(bool isPro) {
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
