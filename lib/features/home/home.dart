import 'package:lantern/core/common/app_text_styles.dart';
import 'package:auto_route/auto_route.dart';
import 'package:material_hooks/material_hooks.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_hooks/flutter_hooks.dart' hide useTabController;
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:lantern/core/models/feature_flags.dart';
import 'package:lantern/core/utils/pro_utils.dart';
import 'package:lantern/features/action_mode/action_mode_widgets.dart';
import 'package:lantern/features/home/provider/app_event_notifier.dart';
import 'package:lantern/features/home/provider/app_setting_notifier.dart';
import 'package:lantern/features/home/provider/country_code_notifier.dart';
import 'package:lantern/features/home/provider/feature_flag_notifier.dart';
import 'package:lantern/features/helpers/helper_approval_prompt.dart';
import 'package:lantern/features/helpers/provider/helpers_notifier.dart';
import 'package:lantern/features/home/provider/home_notifier.dart';
import 'package:lantern/features/home/pro_renewal_popup.dart';
import 'package:lantern/features/home/provider/radiance_settings_providers.dart';
import 'package:lantern/features/home/startup_presentations.dart';
import 'package:lantern/features/home/home_route_current.dart';
import 'package:lantern/features/home/vpn_tab.dart';
import 'package:lantern/features/onboarding/personal_proxies_intro.dart';
import 'package:lantern/features/setting/referral_reward_dialog.dart';
import 'package:lantern/features/action_mode/provider/share_notifier.dart';
import 'package:lantern/features/action_mode/provider/action_mode_tab_visible_notifier.dart';
import 'package:lantern/features/action_mode/provider/share_snapshot_polling.dart';
import 'package:lantern/features/action_mode/action_mode.dart';
import 'package:lantern/features/vpn/provider/available_servers_notifier.dart';
import 'package:lantern/features/vpn/provider/vpn_notifier.dart';
import 'package:lantern/lantern_app.dart' show userMessageRouteObserver;

import '../../core/common/common.dart';

/// Root tab shell hosting the VPN and Unbounded tabs. Tab strip lives in
/// the AppBar so the chrome (Lantern logo + settings menu + account
/// actions) is shared across tabs and lines up with the Figma spec at
/// figma.com/design/hNlyYToB5TnX9SDBFDYJTq?node-id=2403-19287.
///
/// Tab labels carry a small dot indicator that turns green when the
/// matching feature is active (VPN: connected; Unbounded: peer share
/// on) and grey otherwise — also per spec.
@RoutePage(name: 'Home')
class Home extends HookConsumerWidget {
  const Home({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Congratulate the user once per converted referral, whenever fresh
    // user data lands (first load or later refreshes). listenManual (not
    // ref.listen) because the subscription must outlive a rebuild and is
    // torn down explicitly; the empty dep list keeps it to one
    // subscription for the widget's lifetime rather than one per build.
    //
    // Each chain is a step in [presentations], so it never opens over the
    // Personal Proxies introduction, nor that over it.
    final presentations = useMemoized(StartupPresentations.new);
    useEffect(() => presentations.close, const []);
    useEffect(() {
      final sub = ref.listenManual(homeProvider, fireImmediately: true, (
        previous,
        next,
      ) {
        final user = next.value;
        if (user == null) return;
        if (!ref.read(appSettingProvider).onboardingCompleted) return;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          presentations.add(() async {
            if (!context.mounted) return;
            await checkAndShowReferralReward(context, user);
            // Day-of renewal popup, chained so the dialogs never stack.
            if (!context.mounted) return;
            await checkAndShowProRenewalPopup(context, ref);
          });
        });
      });
      return sub.close;
    }, const []);

    final tabController = useTabController(initialLength: 2);
    // Tell the Action Mode globe whether its tab is on screen so it can mute
    // its ~60fps sphere re-projection while the user is on the VPN tab
    // (the globe keeps itself alive across tab switches). The globe
    // lives in tab index 1, so it should animate whenever any part of it
    // is on screen — including mid-swipe. animation.value is the
    // fractional tab position (0.0 = VPN fully shown, 1.0 = Unbounded
    // fully shown), so > 0 means the Unbounded tab is at least partly
    // revealed. (indexIsChanging only covers tap/animateTo, not a finger
    // drag, so it would freeze the globe during a swipe in.)
    //
    // The same listener drives the app bar wordmark, which swaps with the tab.
    final onUnboundedTab = useState(false);
    useEffect(() {
      void sync() {
        final pos =
            tabController.animation?.value ?? tabController.index.toDouble();
        ref.read(actionModeTabVisibleProvider.notifier).set(pos > 0.0);
        // Halfway through the swipe, so the title swaps once rather than
        // flickering per frame.
        onUnboundedTab.value = pos >= 0.5;
      }

      tabController.addListener(sync);
      // Deferred: on first mount this effect body runs inside Home.build, and
      // sync writes to a provider, which Riverpod rejects during a build.
      // Later invocations come from the controller's animation ticks, which
      // are already outside the build phase.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!context.mounted) return;
        sync();
      });
      return () => tabController.removeListener(sync);
    }, [tabController]);
    useReportHomeRouteCurrent(context, ref);
    final isUserPro = ref.watch(isUserProProvider);
    final userLoggedIn = ref.watch(
      appSettingProvider.select((s) => s.userLoggedIn),
    );
    final unboundedHidden = ref.watch(
      appSettingProvider.select((s) => s.unboundedHidden),
    );
    final featureFlag = ref.watch(featureFlagProvider);
    // Server-side gate for the whole Unbounded UI surface. Censored
    // regions get the flag off, so the tab, strip, and any auto-enable
    // hook disappear. The user's own "Hide Unbounded tab" toggle still
    // wins on top of this for non-censored users who want it hidden.
    // The TV shell has no Action Mode entry points (the code stays), so the
    // feature counts as unavailable there: nothing may start or resume a
    // session the user could not stop.
    final tvShell = PlatformUtils.tvShellEnabled;
    final unboundedAvailable =
        featureFlag.getBool(FeatureFlag.unbounded) && !tvShell;
    final showUnboundedTab = unboundedAvailable && !unboundedHidden;
    useEffect(() {
      if (!showUnboundedTab) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (context.mounted) tabController.index = 0;
        });
      }
      return null;
    }, [showUnboundedTab]);
    final vpnStatus = ref.watch(vpnProvider);
    final shareActive = ref.watch(shareProvider.select((s) => s.active));

    // First-frame side effects: kick off server fetch, gate onboarding,
    // macOS sysext dialog. Lifted unchanged from the old Home body so
    // app-launch behaviour stays the same after the tab refactor.
    useEffect(() {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        ref.read(availableServersProvider);
        final appSetting = ref.read(appSettingProvider);
        final appSettingNotifier = ref.read(appSettingProvider.notifier);
        if (!appSetting.onboardingCompleted) {
          appLogger.info(
            "User has not completed onboarding, navigating to Onboarding Screen",
          );
          appRouter.push(const Onboarding());
          return;
        }
        if (PlatformUtils.isMacOS) {
          appLogger.info(
            "App Setting - showSplashScreen: ${appSetting.showSplashScreen}",
          );
          if (appSetting.showSplashScreen) {
            appLogger.info("Showing System Extension Dialog");
            appRouter.push(const MacOSExtensionDialog());
            appLogger.info("Setting showSplashScreen to false");
            appSettingNotifier.setSplashScreen(false);
          }
        }
      });
      return null;
    }, const []);

    // Telemetry consent dialog — fires once per app session after the
    // first successful connection, gated on the metrics + traces
    // feature flags. Preserved from the old Home behaviour.
    useEffect(() {
      final appSetting = ref.read(appSettingProvider);
      if (appSetting.successfulConnection) {
        if (!appSetting.telemetryDialogDismissed &&
            (featureFlag.getBool(FeatureFlag.metrics) &&
                featureFlag.getBool(FeatureFlag.traces))) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            _showHelpLanternDialog(context, ref);
            ref.read(appSettingProvider.notifier).setShowTelemetryDialog(true);
          });
        }
      }
      return null;
    }, [featureFlag]);

    ref.read(appEventProvider);
    ref.read(shareSnapshotPollingProvider);

    // Reconcile the share UI with the backend before anything reads its
    // state. radiance resumes sharing (Unbounded or SmC) from persisted
    // settings at process start, and the peer-status stream is
    // edge-triggered, so without asking outright the UI opens at mode=off
    // while SmC is already serving. syncFromBackend is deliberately not
    // gated on unboundedAutoEnable: it reflects what is running.
    //
    // reconcileLaunch then holds the resumed session to the user's
    // settings. With "Auto-enable Unbounded" off, or the tab hidden (hiding
    // is the opt-out), a resumed session is stopped, unless this device
    // helps a friend through a helper-invite pairing: stopping it would cut
    // off the friend's personal proxy. On TV it is stopped regardless, and
    // nothing starts: the shell has no sharing controls (ShareNotifier
    // enforces this itself). A kept Unbounded session switches to
    // SmC when a manual port is set (not on iOS), since a manual port is an
    // explicit request for SmC. Once the user has toggled sharing this run,
    // the launch auto-start below leaves that choice alone.
    //
    // Auto-enable Unbounded: gated on the "Auto-enable Unbounded" toggle
    // from Unbounded Settings (opt-in, default off) AND the per-user "Hide
    // Unbounded" toggle. Fires from two entry points so the spec's subtitle
    // "Turn on automatically when Lantern is open" is honoured whether the
    // user connects the VPN or not:
    //   1. App launch (this useEffect): once on Home mount, when nothing
    //      was resumed.
    //   2. VPN connect (ref.listen further down): on every
    //      disconnected → connected transition, in case the toggle
    //      flipped on after launch or the user finally connects.
    // Both paths gate on (active || probing) to avoid re-triggering
    // while a Start is in flight, and skip the disclosure dialog
    // because the user has already opted in via settings. Auto-start is
    // always Unbounded: it cannot disclose that SmC makes the device a
    // residential exit.
    //
    // The reconciliation must complete before that gate is read, which is
    // why these are one sequential callback. Until the UI asks outright it
    // believes mode=off, and evaluating (active || probing) against that
    // would start Unbounded on top of a session that is already serving.
    useEffect(() {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        // Home can be torn down before the frame settles, and again while
        // the reconciliation is in flight; reading a disposed scope throws.
        // Same guard the other post-frame callbacks in this file use.
        if (!context.mounted) return;
        // Not gated on unboundedAvailable: a session radiance resumed is
        // reconciled either way, and Unbounded unavailable counts as not
        // wanted. The flag gates only the auto-start below. The flag may be
        // off only until the config loads; this effect runs again when it
        // flips, and reconcileLaunch runs once per process.
        await ref.read(shareProvider.notifier).syncFromBackend(ref);
        if (!context.mounted) return;
        final mayAutoStart = await ref
            .read(shareProvider.notifier)
            .reconcileLaunch(ref);
        if (!context.mounted || !mayAutoStart) return;
        // Read again: the flag captured before the awaits may have turned
        // off while the reconciliation ran, and stopped the session for it.
        if (tvShell ||
            !ref.read(featureFlagProvider).getBool(FeatureFlag.unbounded)) {
          return;
        }
        final appSetting = ref.read(appSettingProvider);
        if (appSetting.unboundedHidden) return;
        if (!appSetting.onboardingCompleted) return;
        if (!appSetting.unboundedAutoEnable) return;
        final share = ref.read(shareProvider);
        if (share.active || share.probing) return;
        ref.read(shareProvider.notifier).autoStart(ref);
      });
      return null;
    }, [unboundedAvailable]);

    ref.listen<VPNStatus>(vpnProvider, (prev, next) {
      if (prev == next) return;
      if (next != VPNStatus.connected) return;
      if (!unboundedAvailable) return;
      final appSetting = ref.read(appSettingProvider);
      if (appSetting.unboundedHidden) return;
      if (!appSetting.unboundedAutoEnable) return;
      // The launch reconciliation may not show a resumed session yet; the
      // launch auto-start that follows it covers this connect.
      if (ref.read(shareProvider.notifier).launchInProgress) return;
      final share = ref.read(shareProvider);
      if (share.active || share.probing) return;
      // Call autoStart synchronously — shareProvider is a different
      // provider than vpnProvider (the one we're listening to), so
      // mutating it inside this callback doesn't risk a re-entrancy
      // cycle. The previous Future.microtask defer was unsafe under
      // teardown: if Home unmounted between the listener firing and
      // the microtask running, the deferred ref.read would be on a
      // disposed scope.
      ref.read(shareProvider.notifier).autoStart(ref);
    });

    // A device that has used helper invites refreshes them at launch, so a
    // volunteer approved while the app was closed starts helping now. Not
    // behind the helper_invites flag: volunteers abroad are not flagged.
    // Not on TV: the refresh unlocks the helper engine and hands the core
    // its pairing keys, from which it could serve a pairing on its own.
    useEffect(() {
      if (!AppBuildInfo.enableHelperInvites || tvShell) return null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (context.mounted) ref.read(helpersProvider.notifier).refreshIfUsed();
      });
      return null;
    }, const []);

    // A friend who claimed an invite waits on approval: open the code sheet
    // over whatever shows, once per claim. Not on TV, which has no Personal
    // Proxies controls to manage what it would approve.
    useHelperApprovalPrompt(
      context,
      ref,
      userMessageRouteObserver,
      enabled: !tvShell,
    );

    // Introduces Personal Proxies to a user who finished onboarding before
    // it did, once its flag and the user's flags allow.
    usePersonalProxiesIntro(
      context,
      ref,
      userMessageRouteObserver,
      presentations: presentations,
    );

    // A newly approved pairing this device helps: start sharing, picking the
    // mode as the toggle does. Not gated on the Unbounded tab being visible:
    // a paired volunteer's widget is turned on server-side (Features[unbounded]).
    // startForHelper holds the start back while this device's country is
    // unknown or censored; a later country-code event retries it. Not while
    // a HelpFriend screen waits on its claim: its success dialog's
    // Auto-enable row decides.
    if (!tvShell) {
      ref.listen<int>(helpersProvider.select((s) => s.helpingApprovals), (
        prev,
        next,
      ) {
        if (next <= (prev ?? 0)) return;
        if (ref.read(helpersProvider.notifier).approvalStartHeld) return;
        ref.read(shareProvider.notifier).startForHelper(ref);
      });
      ref.listen<String>(countryCodeProvider, (prev, next) {
        if (prev == next) return;
        ref.read(shareProvider.notifier).retryPendingHelperStart(ref);
      });
    }

    return Scaffold(
      key: const Key('home.screen'),
      appBar: AppBar(
        // The TV shell shows the logo in its left panel: the header keeps
        // only the menu and the account action, on the plain background.
        title: tvShell
            ? null
            : showUnboundedTab && onUnboundedTab.value
            ? Text(
                'unbounded'.i18n,
                style: Theme.of(context).textTheme.titleLarge,
              )
            : LanternLogo(isPro: isUserPro, color: context.textPrimary),
        toolbarHeight: tvShell ? tvToolbarHeight : null,
        // bg/elevated (white in light mode) per the Figma spec — the Home
        // shell's app bar + tab strip render on a white surface, distinct
        // from every other screen's app bar which uses the app-wide
        // bg/surface grey from AppTheme.appBarTheme.
        backgroundColor: tvShell ? Colors.transparent : context.bgElevated,
        elevation: tvShell ? 0 : 5,
        scrolledUnderElevation: tvShell ? 0 : null,
        shape: tvShell ? const Border() : null,
        // The same on both tabs: menu left, title centered, account right.
        leading: IconButton(
          key: const Key('home.menu_button'),
          tooltip: 'settings'.i18n,
          onPressed: () {
            appRouter.push(Setting());
          },
          icon: const AppImage(path: AppImagePaths.menu),
        ),
        actions: [
          if (isUserPro)
            AppIconButton(
              path: AppImagePaths.accountCircle,
              onPressed: () async {
                final localUser = ref.read(homeProvider).value;
                final userSignedIn = ref.read(appSettingProvider).userLoggedIn;
                await openAccountOrProAccountSetup(
                  context: context,
                  user: localUser,
                  userLoggedIn: userSignedIn,
                );
              },
            )
          // A Pro user signs in through account setup, from the account icon.
          else if (!userLoggedIn)
            AppTextButton(
              label: 'sign_in'.i18n,
              onPressed: () => appRouter.push(const SignInEmail()),
            ),
        ],
        // Tab strip collapses when Unbounded is unavailable — either the
        // server flag is off (censored region) or the user hid the tab
        // in Unbounded Settings. With only one tab left, a strip is just
        // noise; body falls back to VpnTab directly. On mobile the strip
        // moves to a bottom nav bar (Scaffold.bottomNavigationBar below)
        // per the Figma spec, so the AppBar carries no bottom widget there.
        bottom: !showUnboundedTab || PlatformUtils.isMobile
            ? null
            : PreferredSize(
                preferredSize: Size.fromHeight(
                  ActionModeNavigation.desktopHeight(context),
                ),
                child: ActionModeNavigation(
                  selectedIndex: onUnboundedTab.value ? 1 : 0,
                  onSelected: tabController.animateTo,
                  vpnActive: vpnStatus == VPNStatus.connected,
                  actionActive: shareActive,
                  desktop: true,
                ),
              ),
      ),
      body: !showUnboundedTab
          ? const VpnTab()
          : TabBarView(
              controller: tabController,
              children: const [VpnTab(), ActionModeTab()],
            ),
      bottomNavigationBar: !showUnboundedTab || !PlatformUtils.isMobile
          ? null
          : SafeArea(
              minimum: const EdgeInsets.fromLTRB(16, 8, 16, 16),
              child: ActionModeNavigation(
                selectedIndex: onUnboundedTab.value ? 1 : 0,
                vpnActive: vpnStatus == VPNStatus.connected,
                actionActive: shareActive,
                onSelected: tabController.animateTo,
                desktop: false,
              ),
            ),
    );
  }
}

void _showHelpLanternDialog(BuildContext context, WidgetRef ref) {
  final textTheme = Theme.of(context).textTheme;
  AppDialog.customDialog(
    context: context,
    content: Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        const SizedBox(height: 24),
        const AppImage(path: AppImagePaths.assessment),
        const SizedBox(height: 24),
        Text(
          'help_improve_lantern'.i18n,
          style: textTheme.headlineSmall!.copyWith(color: context.textPrimary),
        ),
        SizedBox(height: defaultSize),
        Text(
          'share_anonymous_usage_data'.i18n,
          style: textTheme.bodyMedium!.copyWith(color: context.textSecondary),
        ),
        SizedBox(height: defaultSize),
        Text(
          'data_we_collect'.i18n,
          style: AppTextStyles.bodyMediumBold.copyWith(
            color: context.textSecondary,
          ),
        ),
        SizedBox(height: defaultSize),
        Text(
          'you_can_change_anytime'.i18n,
          style: textTheme.bodyMedium!.copyWith(color: context.textSecondary),
        ),
      ],
    ),
    action: [
      AppTextButton(
        label: 'dont_allow'.i18n,
        textColor: context.textDisabled,
        onPressed: () {
          context.pop();
          ref.read(radianceSettingsProvider.notifier).setTelemetry(false);
        },
      ),
      AppTextButton(
        label: 'allow'.i18n,
        textColor: AppColors.blue6,
        onPressed: () {
          context.pop();
          ref.read(radianceSettingsProvider.notifier).setTelemetry(true);
        },
      ),
    ],
  );
}
