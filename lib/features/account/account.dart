import 'package:auto_route/annotations.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:lantern/core/common/common.dart';
import 'package:lantern/core/extensions/plan.dart';
import 'package:lantern/core/keys/app_keys.dart';
import 'package:lantern/core/models/user.dart';
import 'package:lantern/core/widgets/info_row.dart';
import 'package:lantern/core/widgets/user_devices.dart';
import 'package:lantern/features/account/provider/account_notifier.dart';
import 'package:lantern/features/home/provider/app_setting_notifier.dart';
import 'package:lantern/features/home/provider/home_notifier.dart';
import 'package:lantern/features/home/provider/radiance_settings_providers.dart';
import 'package:lantern/lantern/lantern_service.dart';
import 'package:lantern/lantern/lantern_service_notifier.dart';

@RoutePage(name: 'Account')
class Account extends HookConsumerWidget {
  const Account({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final appSettings = ref.watch(appSettingProvider);

    return BaseScreen(
      title: 'account'.i18n,
      appBar: CustomAppBar(
        title: Text('account'.i18n),
        actions: [
          if (appSettings.userLoggedIn)
            AppTextButton(
              key: AuthKeys.accountLogoutActionButton,
              label: 'logout'.i18n,
              textColor: context.textLink,
              onPressed: () => logoutDialog(context, ref),
            ),
        ],
      ),
      body: _buildBody(context, ref),
    );
  }

  Widget _buildBody(BuildContext buildContext, WidgetRef ref) {
    final user = ref.watch(homeProvider).value;
    final isExpired = ref.watch(isUserExpiredProvider);
    final isPro = ref.watch(isUserProProvider);
    final email = ref.watch(userEmailProvider);
    final needsEmail = user?.hasLegacyPlaceholderEmail ?? false;
    final isUserFree = !isExpired && !isPro;
    final theme = TextTheme.of(buildContext);
    final isOAuthLogin = ref.watch(isOAuthLoginProvider).value ?? false;
    // The TV shell's lists run off the bottom edge.
    return SafeArea(
      bottom: !PlatformUtils.isTv,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (isUserFree)
            ProButton(
              onPressed: () {
                appRouter.push(Plans());
              },
            ),
          if (isExpired) ...{
            InfoRow(
              minTileHeight: 40,
              backgroundColor: buildContext.statusErrorBg,
              borderColor: buildContext.statusErrorBorder,
              textStyle: theme.labelLarge!.copyWith(
                color: buildContext.statusErrorText,
              ),
              text: 'pro_time_expired_message'.i18n,
            ),
            SizedBox(height: defaultSize),
            ProButton(
              label: 'renew_pro'.i18n,
              onPressed: () {
                appRouter.push(Plans());
              },
            ),
          },
          SizedBox(height: defaultSize),
          Padding(
            padding: const EdgeInsets.only(left: 16),
            child: Text(
              isUserFree ? 'lantern_email'.i18n : 'lantern_pro_email'.i18n,
              style: theme.labelLarge!.copyWith(
                color: buildContext.textSecondary,
              ),
            ),
          ),
          AppCard(
            padding: EdgeInsets.zero,
            child: AppTile(
              label: needsEmail ? 'add_your_email'.i18n : email.toLowerCase(),
              icon: AppImagePaths.email,
              contentPadding: EdgeInsets.only(left: 16),
              onPressed: kDebugMode && !needsEmail
                  ? () {
                      copyToClipboard(email);
                    }
                  : null,
              trailing: isOAuthLogin && !needsEmail
                  ? null
                  : AppTextButton(
                      label: needsEmail
                          ? 'add_email'.i18n
                          : 'change_email'.i18n,
                      onPressed: () {
                        if (needsEmail) {
                          appRouter.push(
                            AddEmail(authFlow: AuthFlow.bindLegacyEmail),
                          );
                          return;
                        }
                        appRouter.push(
                          SignInPassword(email: email, fromChangeEmail: true),
                        );
                      },
                    ),
            ),
          ),
          SizedBox(height: defaultSize),
          if (isExpired)
            Padding(
              padding: const EdgeInsets.only(left: 16),
              child: Text(
                'pro_account_expiration'.i18n,
                style: theme.labelLarge!.copyWith(
                  color: buildContext.textSecondary,
                ),
              ),
            )
          else if (isPro)
            Padding(
              padding: const EdgeInsets.only(left: 16),
              child: Text(
                user!.legacyUserData.subscriptionData.autoRenew
                    ? 'subscription_renewal_date'.i18n
                    : 'pro_account_expiration'.i18n,
                style: theme.labelLarge!.copyWith(
                  color: buildContext.textSecondary,
                ),
              ),
            ),
          if (!isUserFree) _expirationCard(user!, buildContext, theme, ref),
          if (isPro && user!.legacyUserData.devices.toList().isNotEmpty) ...[
            SizedBox(height: defaultSize),
            Padding(
              padding: const EdgeInsets.only(left: 16),
              child: Text(
                'lantern_pro_devices'.i18n,
                style: theme.labelLarge!.copyWith(
                  color: buildContext.textSecondary,
                ),
              ),
            ),
            UserDevices(),
          ],
          SizedBox(height: defaultSize),
          Spacer(),
          Padding(
            padding: const EdgeInsets.only(left: 16),
            child: Text(
              'danger_zone'.i18n,
              style: theme.labelLarge!.copyWith(
                color: buildContext.textSecondary,
              ),
            ),
          ),
          Card(
            child: AppTile(
              contentPadding: EdgeInsets.only(left: 16),
              icon: AppImagePaths.delete,
              iconUseThemeColor: false,
              label: 'delete_account'.i18n,
              trailing: AppTextButton(
                key: AuthKeys.accountDeleteActionButton,
                label: 'delete'.i18n,
                textColor: buildContext.statusErrorText,
                onPressed: _onDeleteTap,
              ),
            ),
          ),
          SizedBox(height: size24),
        ],
      ),
    );
  }

  /// Pro Account Expiration card. For one-time purchases approaching their
  /// end date it escalates per engineering#3845: amber at 7–1 days left, red
  /// on the last day. Otherwise it's the plain card (including expired, whose
  /// alert lives at the top of the screen).
  Widget _expirationCard(
    UserResponseModel user,
    BuildContext buildContext,
    TextTheme theme,
    WidgetRef ref,
  ) {
    final renewal = ref.watch(proRenewalProvider);
    final isWithinWeek = renewal.state == ProRenewalState.withinWeek;
    final isLastDay = renewal.state == ProRenewalState.expiresToday;

    if (!isWithinWeek && !isLastDay) {
      return AppCard(
        padding: EdgeInsets.zero,
        child: AppTile(
          label: user.legacyUserData.toDate(),
          subtitle: _planSubtitle(user, buildContext, theme),
          contentPadding: EdgeInsets.only(left: 16),
          icon: AppImagePaths.autoRenew,
          trailing: planTrailingWidget(user, buildContext, ref),
        ),
      );
    }

    final contentColor = isLastDay
        ? buildContext.statusErrorText
        : buildContext.textPrimary;
    final subtitle = isLastDay
        ? 'expires_today'.i18n
        : renewal.daysLeft == 1
        ? 'one_day_left'.i18n
        : 'days_left'.i18n.fill([renewal.daysLeft]);

    return Container(
      decoration: BoxDecoration(
        color: isLastDay ? buildContext.statusErrorBg : buildContext.bgPromo,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: isLastDay
              ? buildContext.statusErrorBorder
              : buildContext.borderPromo,
        ),
      ),
      child: AppTile(
        label: user.legacyUserData.toDate(),
        tileTextStyle: theme.labelLarge!.copyWith(
          color: contentColor,
          fontSize: 16,
        ),
        subtitle: Text(
          subtitle,
          style: theme.labelMedium!.copyWith(
            color: isLastDay
                ? buildContext.statusErrorText
                : buildContext.textSecondary,
          ),
        ),
        contentPadding: EdgeInsets.only(left: 16),
        icon: Icon(
          Icons.calendar_today_outlined,
          size: 24,
          color: contentColor,
        ),
        trailing: AppTextButton(
          label: 'renew_pro'.i18n,
          onPressed: onRenewTap,
        ),
      ),
    );
  }

  Widget? _planSubtitle(
    UserResponseModel user,
    BuildContext buildContext,
    TextTheme theme,
  ) {
    final lines = <String>[];
    final extendedExpiration = user.legacyUserData.extendedExpirationDate;
    if (extendedExpiration != null) {
      lines.add('pro_access_until'.i18n.fill([extendedExpiration]));
    }
    final months = user.legacyUserData.referralBonusMonths;
    if (months > 0) {
      lines.add(
        months == 1
            ? 'includes_free_month_from_referrals'.i18n.fill([months])
            : 'includes_free_months_from_referrals'.i18n.fill([months]),
      );
    }
    if (lines.isEmpty) return null;
    return Text(
      lines.join('\n'),
      style: theme.labelMedium!.copyWith(color: buildContext.textSecondary),
    );
  }

  Widget? planTrailingWidget(
    UserResponseModel user,
    BuildContext buildContext,
    WidgetRef ref,
  ) {
    final autoRenew = user.legacyUserData.subscriptionData.autoRenew;
    final isUserExpired = user.legacyUserData.isExpired;
    final isUserPro = user.legacyUserData.isPro;

    ///User has an active subscription with auto-renew enabled
    if (!isUserExpired && autoRenew) {
      return AppTextButton(
        label: 'manage_subscription'.i18n,
        onPressed: () => onManageSubscriptionTap(ref, buildContext, user),
      );
    }
    if (isUserPro && !autoRenew) {
      return AppTextButton(label: 'renew'.i18n, onPressed: onRenewTap);
    }
    return null;
  }

  void _onDeleteTap() {
    appRouter.push(const DeleteAccount());
  }

  Future<void> onManageSubscriptionTap(
    WidgetRef ref,
    BuildContext buildContext,
    UserResponseModel user,
  ) async {
    final provider = user.legacyUserData.subscriptionData.provider;
    switch (provider) {
      case 'apple':
        if (PlatformUtils.isIOS) {
          ref.read(accountProvider.notifier).openAppleSubscriptions();
          return;
        }
        AppDialog.dialog(
          context: buildContext,
          title: 'manage_subscription'.i18n,
          content: 'manage_subscription_apple_app_store'.i18n,
        );

        return;
      case 'googleplay':
        if (PlatformUtils.isAndroid) {
          openGooglePlaySubscriptions();
          return;
        }
        AppDialog.dialog(
          context: buildContext,
          title: 'manage_subscription'.i18n,
          content: 'manage_subscription_google_play'.i18n,
        );

        break;
      case 'stripe':

        /// No matter user is using desktop or mobile, if the provider is stripe, open billing portal
        stripeBillingPortal(ref, buildContext);
        break;
    }
  }

  void onRenewTap() {
    /// Most user renewal attempts are one-time purchases.
    /// Send the user to the plans page.
    appRouter.push(Plans());
  }

  Future<void> openGooglePlaySubscriptions() async {
    UrlUtils.openUrl("https://play.google.com/store/account/subscriptions");
  }

  Future<void> stripeBillingPortal(
    WidgetRef ref,
    BuildContext buildContext,
  ) async {
    try {
      buildContext.showLoadingDialog();
      final result = await ref
          .read(lanternServiceProvider)
          .stripeBillingPortal();
      result.fold(
        (failure) {
          buildContext.hideLoadingDialog();
          appLogger.error('Error on manage subscription tap', failure);
          buildContext.showSnackBar(failure.localizedErrorMessage);
        },
        (stripeUrl) {
          buildContext.hideLoadingDialog();
          UrlUtils.openWebview(
            stripeUrl,
            onWebviewResult: (p0) {
              checkSubscriptionAfterStripe(ref, buildContext);
            },
          );
        },
      );
    } catch (e) {
      appLogger.error('Error on manage subscription tap', e);
    }
  }

  Future<void> checkSubscriptionAfterStripe(
    WidgetRef ref,
    BuildContext context,
  ) async {
    try {
      context.showLoadingDialog();
      appLogger.info('Checking subscription after stripe portal');
      final oldUser = ref.read(homeProvider).value!;
      final lanternService = ref.read(lanternServiceProvider);
      final notifier = ref.read(homeProvider.notifier);

      await _handleSubscriptionChange(
        oldUser: oldUser,
        lanternService: lanternService,
        notifier: notifier,
        context: context,
      );
    } catch (e) {
      appLogger.error('Exception during subscription check', e);
    } finally {
      context.hideLoadingDialog();
    }
  }

  Future<void> _handleSubscriptionChange({
    required UserResponseModel oldUser,
    required LanternService lanternService,
    required HomeNotifier notifier,
    required BuildContext context,
  }) async {
    final delays = [Duration(seconds: 1), Duration(seconds: 2)];
    for (final delay in delays) {
      appLogger.info('Checking subscription with delay: $delay');
      if (delay != Duration.zero) await Future.delayed(delay);

      final result = await lanternService.fetchUserData();
      final shouldStop = result.fold(
        (failure) {
          appLogger.error('Subscription check error', failure);
          return;
        },
        (newUser) {
          final oldPlanId = oldUser.legacyUserData.subscriptionData.planID;
          final newPlanId = newUser.legacyUserData.subscriptionData.planID;
          final isPro = newUser.legacyUserData.isPro;
          final isPlanChanged = isPro && oldPlanId != newPlanId;
          final isCancelled =
              !isPro ||
              (oldUser.legacyUserData.subscriptionData.autoRenew &&
                  newUser.legacyUserData.subscriptionData.autoRenew == false);

          final isRenew =
              (oldUser.legacyUserData.subscriptionData.autoRenew == false &&
              newUser.legacyUserData.subscriptionData.autoRenew);

          if (isRenew) {
            appLogger.info(
              'User renewed subscription: $oldPlanId → $newPlanId',
            );
            notifier.updateUserData(newUser);
            context.showSnackBar('subscription_renewed'.i18n);
            return true;
          }

          if (isPlanChanged) {
            appLogger.info('User changed plan: $oldPlanId → $newPlanId');
            notifier.updateUserData(newUser);
            context.showSnackBar('subscription_updated'.i18n);
            return true;
          }

          if (isCancelled) {
            appLogger.info(
              'User cancelled subscription. Previous plan: $oldPlanId',
            );
            notifier.updateUserData(newUser);
            context.showSnackBar('subscription_cancelled'.i18n);
            return true;
          }
          return false;
        },
      );
      if (shouldStop ?? false) {
        break;
      }
    }
  }

  void logoutDialog(BuildContext context, WidgetRef ref) {
    final theme = TextTheme.of(context);
    final isExpired = ref.read(isUserExpiredProvider);
    AppDialog.customDialog(
      context: context,
      action: [
        AppTextButton(
          label: 'not_now'.i18n,
          textColor: context.textSecondary,
          onPressed: () {
            appRouter.pop();
          },
        ),
        AppTextButton(
          key: AuthKeys.accountLogoutConfirmButton,
          label: 'logout'.i18n,
          onPressed: () {
            // Dismiss dialog first, then run the async logout flow.
            appRouter.pop();
            onLogout(context, ref);
          },
        ),
      ],
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          SizedBox(height: defaultSize),
          Text('logout'.i18n, style: theme.headlineSmall),
          SizedBox(height: defaultSize),
          Text(
            isExpired ? 'logout_message_expired'.i18n : 'logout_message'.i18n,
            style: theme.bodyMedium!.copyWith(color: context.textPrimary),
          ),
        ],
      ),
    );
  }

  Future<void> onLogout(BuildContext context, WidgetRef ref) async {
    final email = ref.read(userEmailProvider);
    if (email.isEmpty) {
      // Not truly logged in — just clear local state and go home.
      ref.read(homeProvider.notifier).clearLogoutData();
      appRouter.popUntilRoot();
      return;
    }
    if (!context.mounted) return;
    context.showLoadingDialog();
    final result = await ref.read(lanternServiceProvider).logout(email);
    if (!context.mounted) return;
    result.fold(
      (l) {
        context.hideLoadingDialog();
        appLogger.error('Logout error: ${l.error}');
        context.showSnackBar(l.localizedErrorMessage);
      },
      (user) {
        context.hideLoadingDialog();
        ref.read(homeProvider.notifier).clearLogoutData();
        ref.read(homeProvider.notifier).updateUserData(user);
        appRouter.popUntilRoot();
        appLogger.info('Logout success');
      },
    );
  }
}
