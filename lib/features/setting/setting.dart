import 'package:flutter/foundation.dart';
import 'package:auto_route/auto_route.dart';
import 'package:material_ui/material_ui.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:lantern/core/common/common.dart';
import 'package:lantern/core/localization/localization_constants.dart';
import 'package:lantern/core/updater/android_sideload_updater.dart';
import 'package:lantern/core/updater/updater.dart';
import 'package:lantern/core/utils/pro_utils.dart';
import 'package:lantern/core/widgets/subscription_tags.dart';
import 'package:lantern/core/models/feature_flags.dart';
import 'package:lantern/features/home/provider/app_setting_notifier.dart';
import 'package:lantern/features/home/provider/country_code_notifier.dart';
import 'package:lantern/features/home/provider/feature_flag_notifier.dart';
import 'package:lantern/features/home/provider/home_notifier.dart';
import 'package:lantern/features/plans/restore_purchase_mixin.dart';
import 'package:lantern/features/setting/appearance.dart'
    show appearanceModeLabel, showAppearanceBottomSheet;
import 'package:lantern/features/setting/widget_sheet.dart';

import '../../core/services/injection_container.dart';

enum _SettingType {
  account,
  signIn,
  authorizeDevice,
  vpnSetting,
  usageStats,
  actionModeSetting,
  language,
  widget,
  appearance,
  support,
  getPro,
  checkForUpdates,
  browserUnbounded,
  restorePurchase,
}

@RoutePage(name: 'Setting')
class Setting extends StatefulHookConsumerWidget {
  const Setting({super.key});

  @override
  ConsumerState<Setting> createState() => _SettingState();
}

class _SettingState extends ConsumerState<Setting>
    with RestorePurchaseMixin<Setting> {
  late final Future<bool> _canCheckForUpdates = _canCheckForUpdatesSafely();
  late final ValueListenable<AndroidSideloadDownloadState> _updateDownload =
      sl.isRegistered<Updater>()
      ? sl<Updater>().androidDownloadState
      : ValueNotifier(const AndroidSideloadDownloadState.idle());

  Future<bool> _canCheckForUpdatesSafely() async {
    if (!sl.isRegistered<Updater>()) {
      appLogger.warning('Updater not registered, hiding update check setting');
      return false;
    }
    try {
      return await sl<Updater>().canCheckForUpdates();
    } catch (e, st) {
      appLogger.error('Failed to determine update check availability', e, st);
      return false;
    }
  }

  @override
  Widget build(BuildContext context) {
    // Keep store actions in sync with country-based billing availability.
    ref.watch(countryCodeProvider);
    final isExpired = ref.watch(isUserExpiredProvider);
    final user = ref.watch(homeProvider).value;
    final isUserPro = ref.watch(isUserProProvider);
    final email = ref.watch(userEmailProvider);

    final appSetting = ref.watch(appSettingProvider);
    // Server-side gate. Censored regions get Features[unbounded]=false,
    // which hides the Unbounded settings sub-page link below.
    final unboundedAvailable = ref
        .watch(featureFlagProvider)
        .getBool(FeatureFlag.unbounded);

    final hasProSession = hasRegisteredProAccount(user);

    final isAuthenticated = appSetting.userLoggedIn || hasProSession;

    final locale = appSetting.locale;
    final themeMode = appSetting.themeMode;
    final textTheme = Theme.of(context).textTheme;
    final userLoggedIn = appSetting.userLoggedIn;

    return BaseScreen(
      title: 'settings'.i18n,
      padded: false,
      body: ListView(
        padding: EdgeInsets.symmetric(horizontal: defaultSize),
        children: <Widget>[
          if (!isUserPro)
            Padding(
              padding: const EdgeInsets.only(top: 16),
              child: ProButton(
                key: const Key('setting.upgrade_pro_button'),
                label: isExpired
                    ? 'renew_pro_subscription'.i18n
                    : 'upgrade_to_pro'.i18n,
                onPressed: () {
                  appRouter.push(Plans());
                },
              ),
            ),
          const SizedBox(height: defaultSize),
          if (userLoggedIn || isUserPro)
            AppCard(
              padding: EdgeInsets.zero,
              margin: EdgeInsets.zero,
              child: AppTile(
                tileKey: const Key('setting.account_tile'),
                label: 'account'.i18n,
                labelWidget: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: <Widget>[
                    Text('account'.i18n),
                    if (isUserPro || isExpired)
                      SubscriptionTags(
                        type: isUserPro
                            ? SubscriptionTagType.pro
                            : SubscriptionTagType.expired,
                      ),
                  ],
                ),
                icon: AppImagePaths.accountSetting,
                subtitle: email.isEmpty
                    ? null
                    : Text(
                        email,
                        style: textTheme.labelMedium!.copyWith(
                          color: context.textLink,
                        ),
                      ),
                onPressed: () => settingMenuTap(_SettingType.account),
              ),
            ),
          const SizedBox(height: defaultSize),
          if (!isAuthenticated)
            AppCard(
              padding: EdgeInsets.zero,
              child: Column(
                children: [
                  AppTile(
                    tileKey: const Key('setting.sign_in_tile'),
                    label: 'sign_in'.i18n,
                    icon: AppImagePaths.signIn,
                    onPressed: () => settingMenuTap(_SettingType.signIn),
                  ),
                  DividerSpace(),
                  // Pre-v10 users look for the old device link code here.
                  AppTile(
                    tileKey: const Key('setting.authorize_device_tile'),
                    label: 'authorize_device_for_pro'.i18n,
                    icon: AppImagePaths.connectDevice,
                    onPressed: () =>
                        settingMenuTap(_SettingType.authorizeDevice),
                  ),
                ],
              ),
            ),
          const SizedBox(height: defaultSize),
          AppCard(
            padding: EdgeInsets.zero,
            child: Column(
              children: [
                AppTile(
                  tileKey: const Key('setting.vpn_setting_tile'),
                  label: 'vpn_settings'.i18n,
                  icon: AppImagePaths.glob,
                  onPressed: () => settingMenuTap(_SettingType.vpnSetting),
                ),
                if (unboundedAvailable && !PlatformUtils.isTv) ...[
                  DividerSpace(),
                  AppTile(
                    label: 'unbounded_settings_title'.i18n,
                    icon: AppImagePaths.handshake,
                    onPressed: () =>
                        settingMenuTap(_SettingType.actionModeSetting),
                  ),
                ],
                DividerSpace(),
                AppTile(
                  tileKey: const Key('setting.language_tile'),
                  label: 'language'.i18n,
                  icon: AppImagePaths.translate,
                  trailing: Text(
                    displayLanguage(locale),
                    style: textTheme.titleMedium!.copyWith(
                      color: context.textLink,
                    ),
                  ),
                  onPressed: () => settingMenuTap(_SettingType.language),
                ),
                if (PlatformUtils.isIOS) ...[
                  DividerSpace(),
                  AppTile(
                    tileKey: const Key('setting.widget_tile'),
                    label: 'widget'.i18n,
                    icon: AppImagePaths.widgets,
                    onPressed: () => settingMenuTap(_SettingType.widget),
                  ),
                ],
                DividerSpace(),
                AppTile(
                  tileKey: const Key('setting.appearance_tile'),
                  label: 'appearance'.i18n,
                  icon: AppImagePaths.theme,
                  trailing: Text(
                    appearanceModeLabel(themeMode),
                    style: textTheme.titleMedium!.copyWith(
                      color: context.textLink,
                    ),
                  ),
                  onPressed: () => settingMenuTap(_SettingType.appearance),
                ),
              ],
            ),
          ),
          const SizedBox(height: defaultSize),
          AppCard(
            padding: EdgeInsets.zero,
            child: Column(
              children: [
                AppTile(
                  tileKey: const Key('setting.support_tile'),
                  label: 'support'.i18n,
                  icon: AppImagePaths.support,
                  onPressed: () => settingMenuTap(_SettingType.support),
                ),
                DividerSpace(),
                AppTile(
                  tileKey: const Key('setting.usage_stats_tile'),
                  label: 'usage_stats'.i18n,
                  icon: AppImagePaths.dataUsage,
                  onPressed: () => settingMenuTap(_SettingType.usageStats),
                ),
                FutureBuilder<bool>(
                  future: _canCheckForUpdates,
                  builder: (context, snapshot) {
                    final show =
                        PlatformUtils.isDesktop ||
                        (snapshot.connectionState == ConnectionState.done &&
                            snapshot.data == true);
                    if (!show) return const SizedBox.shrink();
                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        DividerSpace(),
                        ValueListenableBuilder<AndroidSideloadDownloadState>(
                          valueListenable: _updateDownload,
                          builder: (context, state, _) {
                            final status = androidSideloadDownloadLabel(state);
                            return AppTile(
                              tileKey: const Key(
                                'setting.check_for_updates_tile',
                              ),
                              label: 'check_for_updates'.i18n,
                              semanticsLabel: 'check_for_updates'.i18n,
                              icon: AppImagePaths.update,
                              subtitle: status == null
                                  ? null
                                  : Text(
                                      status,
                                      style: textTheme.labelMedium!.copyWith(
                                        color: context.textSecondary,
                                      ),
                                    ),
                              onPressed: () async => await settingMenuTap(
                                _SettingType.checkForUpdates,
                              ),
                            );
                          },
                        ),
                      ],
                    );
                  },
                ),
                if (!isStoreVersion()) ...[
                  DividerSpace(),
                  AppTile(
                    label: 'get_30_days_of_pro_free'.i18n,
                    icon: AppImagePaths.star,
                    onPressed: () => settingMenuTap(_SettingType.getPro),
                  ),
                ],
                if (canUseStoreBilling() && !isUserPro) ...[
                  DividerSpace(),
                  AppTile(
                    label: 'restore_purchase'.i18n,
                    icon: AppImagePaths.restorePurchase,
                    onPressed: () =>
                        settingMenuTap(_SettingType.restorePurchase),
                  ),
                ],
              ],
            ),
          ),
          if (AppBuildInfo.isDevModeEnabled) ...{
            SizedBox(height: defaultSize),
            AppCard(
              padding: EdgeInsets.zero,
              child: AppTile(
                label: 'developer_mode'.i18n,
                icon: Icon(Icons.developer_board),
                onPressed: () {
                  appRouter.push(const DeveloperMode());
                },
              ),
            ),
          },
        ],
      ),
    );
  }

  Future<void> settingMenuTap(_SettingType menu) async {
    switch (menu) {
      case _SettingType.signIn:
        appRouter.push(const SignInEmail());
        break;
      case _SettingType.authorizeDevice:
        final email = ref.read(userEmailProvider);
        AppDialog.deviceLinkingReplacedDialog(
          context: context,
          onAddPassword: () => appRouter.push(
            ResetPasswordEmail(email: email.isEmpty ? null : email),
          ),
          onSignIn: () => appRouter.push(const SignInEmail()),
        );
        break;
      case _SettingType.language:
        appRouter.push(Language());
        return;
      case _SettingType.widget:
        showWidgetBottomSheet(context: context);
        break;
      case _SettingType.appearance:
        if (PlatformUtils.isDesktop) {
          appRouter.push(const Appearance());
          return;
        }
        showAppearanceBottomSheet(context: context);
        break;
      case _SettingType.support:
        appRouter.push(Support());
        break;

      case _SettingType.getPro:
        appRouter.push(InviteFriends());
        break;
      case _SettingType.checkForUpdates:
        await checkForUpdates();
        break;

      case _SettingType.account:
        final user = ref.read(homeProvider).value;
        final userSignedIn = ref.read(appSettingProvider).userLoggedIn;
        await openAccountOrProAccountSetup(
          context: context,
          user: user,
          userLoggedIn: userSignedIn,
        );
        break;
      case _SettingType.vpnSetting:
        appRouter.push(VPNSetting());
        break;
      case _SettingType.usageStats:
        appRouter.push(const UsageStatsScreen());
        break;
      case _SettingType.actionModeSetting:
        appRouter.push(ActionModeSetting());
        break;
      case _SettingType.browserUnbounded:
        // TODO: Handle this case.
        throw UnimplementedError();
      case _SettingType.restorePurchase:
        restorePurchaseFlow();
        break;
    }
  }

  Future<void> checkForUpdates() async {
    try {
      await sl<Updater>().checkNow();
    } catch (e, st) {
      appLogger.error('Error checking for updates: $e', st);
      if (!mounted) return;
      AppDialog.errorDialog(
        context: context,
        title: 'error'.i18n,
        content: e.localizedDescription,
      );
    }
  }
}
