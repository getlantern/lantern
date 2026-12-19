import 'package:auto_route/annotations.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:lantern/core/common/app_text_styles.dart';
import 'package:lantern/core/common/common.dart';
import 'package:lantern/core/extensions/user_data.dart';
import 'package:lantern/core/utils/pro_utils.dart';
import 'package:lantern/features/home/provider/app_setting_notifier.dart';
import 'package:lantern/features/home/provider/home_notifier.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart';

@RoutePage(name: 'InviteFriends')
class InviteFriends extends HookConsumerWidget {
  const InviteFriends({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final user = ref.watch(homeProvider).value;
    final referralCode = user!.legacyUserData.referral.toUpperCase();
    final bonusMonths = user.legacyUserData.earnedBonusMonths;
    final monthsEarned = bonusMonths == 1
        ? 'month_earned'.i18n.fill([bonusMonths])
        : 'months_earned'.i18n.fill([bonusMonths]);
    final isCopied = useState(false);
    final bonusInfoKey = useMemoized(GlobalKey<TooltipState>.new);
    final textTheme = Theme.of(context).textTheme;

    return BaseScreen(
      title: 'invite_friends'.i18n,
      body: CustomScrollView(
        slivers: [
          SliverFillRemaining(
            hasScrollBody: false,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16.0),
                  child: Text(
                    'invite_friends_description'.i18n,
                    style: textTheme.bodyMedium!.copyWith(
                      color: context.textSecondary,
                    ),
                  ),
                ),
                SizedBox(height: defaultSize),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16.0),
                  child: Text(
                    '${'your_referral_code'.i18n}:',
                    style: textTheme.labelLarge!.copyWith(
                      color: context.textSecondary,
                    ),
                  ),
                ),
                SizedBox(height: 4.0),
                Card(
                  child: Column(
                    children: [
                      AppTile(
                        icon: AppImagePaths.star,
                        trailing: AnimatedCrossFade(
                          duration: Duration(milliseconds: 400),
                          firstCurve: Curves.bounceOut,
                          crossFadeState: isCopied.value
                              ? CrossFadeState.showSecond
                              : CrossFadeState.showFirst,
                          firstChild: AppImage(path: AppImagePaths.copy),
                          secondChild: Icon(
                            Icons.check_circle,
                            color: context.statusSuccessBg,
                          ),
                        ),
                        label: referralCode,
                        tileTextStyle: AppTextStyles.bodyMediumBold.copyWith(
                          color: context.textPrimary,
                        ),
                        onPressed: () =>
                            _onCopyTap(context, isCopied, referralCode),
                      ),
                      if (bonusMonths > 0) ...[
                        DividerSpace(),
                        AppTile(
                          icon: Icon(
                            Icons.emoji_events_outlined,
                            color: context.textPromoIcon,
                          ),
                          label: monthsEarned,
                          labelWidget: Row(
                            children: [
                              Flexible(
                                child: Text(
                                  monthsEarned,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: textTheme.labelLarge!.copyWith(
                                    color: context.textPrimary,
                                    fontWeight: FontWeight.w400,
                                    fontSize: 16,
                                  ),
                                ),
                              ),
                              _bonusInfoTooltip(context, bonusInfoKey),
                            ],
                          ),
                          trailing: AppTextButton(
                            label: 'view_account'.i18n,
                            underLine: false,
                            padding: EdgeInsets.zero,
                            onPressed: () => _onViewAccount(context, ref),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                Spacer(),
                PrimaryButton(
                  label: 'share_referral_code'.i18n,
                  icon: AppImagePaths.share,
                  isTaller: true,
                  onPressed: () => _onShareTap(referralCode),
                ),
                SizedBox(height: defaultSize),
                SecondaryButton(
                  label: 'show_download_links'.i18n,
                  icon: AppImagePaths.qrCodeScanner,
                  useThemeColor: true,
                  onPressed: () =>
                      _showDownloadLinksSheet(context, referralCode),
                ),
                SizedBox(height: defaultSize),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // Tap to open: the default long-press isn't discoverable on an info icon.
  Widget _bonusInfoTooltip(
    BuildContext context,
    GlobalKey<TooltipState> tooltipKey,
  ) {
    return Tooltip(
      key: tooltipKey,
      message: 'free_months_applied_after_subscription'.i18n,
      triggerMode: TooltipTriggerMode.tap,
      showDuration: Duration(seconds: 6),
      preferBelow: true,
      constraints: BoxConstraints(maxWidth: 320.0),
      padding: EdgeInsets.symmetric(horizontal: 16.0, vertical: 12.0),
      margin: EdgeInsets.symmetric(horizontal: 16.0),
      decoration: BoxDecoration(
        color: context.textPrimary,
        borderRadius: BorderRadius.circular(12.0),
      ),
      textStyle: Theme.of(context).textTheme.bodyMedium!
          .copyWith(color: context.textInverse),
      child: AppFocusable(
        // Taps go to the tooltip's own trigger; Select or Enter toggles it.
        handlesTap: false,
        borderRadius: BorderRadius.circular(8.0),
        onActivate: () {
          final shown = tooltipKey.currentState?.ensureTooltipVisible();
          if (shown != true) Tooltip.dismissAllToolTips();
        },
        child: SizedBox(
          width: 36.0,
          height: 48.0,
          child: Center(
            child: AppImage(
              path: AppImagePaths.info,
              height: 18.0,
              color: context.textSecondary,
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _onCopyTap(
    BuildContext context,
    ValueNotifier<bool> isCopied,
    String referralCode,
  ) async {
    copyToClipboard(referralCode);
    isCopied.value = true;
    await Future.delayed(Duration(seconds: 1));
    if (context.mounted) {
      isCopied.value = false;
    }
  }

  void _onShareTap(String referralCode) {
    SharePlus.instance.share(
      ShareParams(
        text: 'share_message_referral_code'.i18n.fill([referralCode]),
      ),
    );
  }

  Future<void> _onViewAccount(BuildContext context, WidgetRef ref) async {
    final user = ref.read(homeProvider).value;
    final userLoggedIn = ref.read(appSettingProvider).userLoggedIn;
    await openAccountOrProAccountSetup(
      context: context,
      user: user,
      userLoggedIn: userLoggedIn,
    );
  }

  void _showDownloadLinksSheet(BuildContext context, String referralCode) {
    showAppBottomSheet(
      context: context,
      title: 'get_lantern'.i18n,
      scrollControlDisabledMaxHeightRatio: .6,
      builder: (context, scrollController) {
        return _GetLanternSheet(
          referralCode: referralCode,
          scrollController: scrollController,
        );
      },
    );
  }
}

enum _DownloadPlatform {
  android('Android'),
  androidArmv7('Android 32-bit'),
  windows('Windows'),
  macos('macOS');

  const _DownloadPlatform(this.label);

  final String label;

  bool get isAndroid => this == android || this == androidArmv7;

  String get url {
    switch (this) {
      case _DownloadPlatform.android:
        return AppUrls.directDownloadAndroid;
      case _DownloadPlatform.androidArmv7:
        return AppUrls.directDownloadAndroidArmv7;
      case _DownloadPlatform.windows:
        return AppUrls.directDownloadWindows;
      case _DownloadPlatform.macos:
        return AppUrls.directDownloadMac;
    }
  }
}

class _GetLanternSheet extends HookWidget {
  const _GetLanternSheet({
    required this.referralCode,
    required this.scrollController,
  });

  final String referralCode;
  final ScrollController scrollController;

  @override
  Widget build(BuildContext context) {
    final selectedPlatform = useState(_DownloadPlatform.android);
    final isCopied = useState(false);
    final textTheme = Theme.of(context).textTheme;
    final downloadUrl = selectedPlatform.value.url;

    return ListView(
      shrinkWrap: true,
      controller: scrollController,
      padding: EdgeInsets.symmetric(horizontal: 16.0),
      children: <Widget>[
        SizedBox(height: 10),
        Wrap(
          spacing: 8.0,
          runSpacing: 8.0,
          children: _DownloadPlatform.values
              .map(
                (platform) => _platformTab(
                  context,
                  platform,
                  platform == selectedPlatform.value,
                  () => selectedPlatform.value = platform,
                ),
              )
              .toList(),
        ),
        SizedBox(height: 10),
        DividerSpace(),
        SizedBox(height: 10),
        Text(
          'send_friend_download_link'.i18n,
          style: textTheme.bodyMedium!.copyWith(color: context.textSecondary),
        ),
        SizedBox(height: 8.0),
        _downloadLinkBox(context, isCopied, downloadUrl),
        if (selectedPlatform.value.isAndroid) ...[
          SizedBox(height: size24),
          Center(
            child: QrImageView(
              data: downloadUrl,
              version: QrVersions.auto,
              size: 150.0,
              backgroundColor: Colors.white,
            ),
          ),
          SizedBox(height: 8.0),
          Center(
            child: Text(
              'scan_to_install'.i18n,
              style: textTheme.labelMedium!.copyWith(
                color: context.textSecondary,
              ),
            ),
          ),
        ],
        SizedBox(height: size24),
        _reminderCallout(context),
        SizedBox(height: defaultSize),
      ],
    );
  }

  Widget _platformTab(
    BuildContext context,
    _DownloadPlatform platform,
    bool selected,
    VoidCallback onTap,
  ) {
    final textTheme = Theme.of(context).textTheme;
    return InkWell(
      borderRadius: BorderRadius.circular(24.0),
      onTap: onTap,
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: 16.0, vertical: 8.0),
        decoration: BoxDecoration(
          color: selected ? context.bgHover : Colors.transparent,
          borderRadius: BorderRadius.circular(24.0),
        ),
        child: Text(
          platform.label,
          style: textTheme.labelLarge!.copyWith(
            color: selected ? context.textPrimary : context.textSecondary,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
          ),
        ),
      ),
    );
  }

  Widget _downloadLinkBox(
    BuildContext context,
    ValueNotifier<bool> isCopied,
    String downloadUrl,
  ) {
    final textTheme = Theme.of(context).textTheme;
    return InkWell(
      borderRadius: BorderRadius.circular(8.0),
      onTap: () => _onCopyTap(context, isCopied, downloadUrl),
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: 12.0, vertical: 12.0),
        decoration: BoxDecoration(
          color: context.bgCallout,
          borderRadius: BorderRadius.circular(8.0),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                downloadUrl,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: textTheme.bodyMedium!.copyWith(
                  color: context.textPrimary,
                ),
              ),
            ),
            SizedBox(width: 8.0),
            AnimatedCrossFade(
              duration: Duration(milliseconds: 400),
              firstCurve: Curves.bounceOut,
              crossFadeState: isCopied.value
                  ? CrossFadeState.showSecond
                  : CrossFadeState.showFirst,
              firstChild: AppImage(path: AppImagePaths.copy),
              secondChild: Icon(
                Icons.check_circle,
                color: context.statusSuccessBg,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _reminderCallout(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final template = 'remind_use_code'.i18n;
    final parts = template.split('%s');
    // Bold the code only when the translation has exactly one placeholder;
    // otherwise fall back to the plain filled template so the code is never
    // duplicated or dropped.
    final spans = parts.length == 2
        ? [
            TextSpan(text: parts.first),
            TextSpan(
              text: referralCode,
              style: AppTextStyles.bodyMediumBold.copyWith(
                color: context.textPrimary,
              ),
            ),
            TextSpan(text: parts[1]),
          ]
        : [TextSpan(text: template.fill([referralCode]))];
    return Container(
      padding: EdgeInsets.all(12.0),
      decoration: BoxDecoration(
        color: context.bgHover,
        borderRadius: BorderRadius.circular(8.0),
      ),
      child: Row(
        children: [
          AppImage(path: AppImagePaths.star),
          SizedBox(width: 12.0),
          Expanded(
            child: RichText(
              text: TextSpan(
                style: textTheme.bodyMedium!.copyWith(
                  color: context.textPrimary,
                ),
                children: spans,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _onCopyTap(
    BuildContext context,
    ValueNotifier<bool> isCopied,
    String downloadUrl,
  ) async {
    copyToClipboard(downloadUrl);
    isCopied.value = true;
    await Future.delayed(Duration(seconds: 1));
    if (context.mounted) {
      isCopied.value = false;
    }
  }
}
