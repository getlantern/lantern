import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lantern/features/macos_extension/provider/macos_extension_notifier.dart';
import 'package:lantern/features/vpn/connect_with_warnings.dart';
import 'package:lantern/features/vpn/provider/vpn_notifier.dart';
import 'package:lantern/features/vpn/provider/vpn_status_notifier.dart';

import '../common/common.dart';

class CensoredDialog extends ConsumerStatefulWidget {
  const CensoredDialog({super.key});

  @override
  ConsumerState<CensoredDialog> createState() => _CensoredDialogState();
}

class _CensoredDialogState extends ConsumerState<CensoredDialog> {
  void _continueIfConnected(VPNStatus? status) {
    if (status == VPNStatus.connected &&
        ModalRoute.of(context)?.isCurrent == true) {
      Navigator.of(context).pop(true);
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(
      vPNStatusProvider,
      (previous, next) => _continueIfConnected(next.value?.status),
    );

    return AlertDialog(
      backgroundColor: AppColors.gray3,
      contentPadding: EdgeInsets.symmetric(horizontal: defaultSize),
      actionsPadding: EdgeInsets.only(
          top: defaultSize,
          bottom: defaultSize,
          left: defaultSize,
          right: defaultSize),
      // contentPadding: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(height: 24),
          Text('vpn_may_be_needed'.i18n,
              style: Theme.of(context).textTheme.headlineSmall),
          SizedBox(height: 16),
          Text('google_and_apple_sign_in_blocked'.i18n,
              style: Theme.of(context).textTheme.bodyMedium),
        ],
      ),
      actions: [
        AppTextButton(
          label: 'continue_without_vpn'.i18n,
          textColor: AppColors.gray8,
          onPressed: () {
            Navigator.of(context).pop(true);
          },
        ),
        AppTextButton(
          label: 'turn_on_vpn'.i18n,
          onPressed: () async {
            if (PlatformUtils.isMacOS &&
                !ref.read(macosExtensionProvider).isReady) {
              final value = await appRouter.push(const MacOSExtensionDialog());
              if (!context.mounted || value != true) return;
            }
            final vpn = ref.read(vpnProvider.notifier);
            await connectWithWarnings(
              context,
              ref,
              (skipConflictCheck, skipLocalNetworkCheck) => vpn.startVPN(
                skipConflictCheck: skipConflictCheck,
                skipLocalNetworkCheck: skipLocalNetworkCheck,
              ),
            );
            // The VPN can also connect while a warning covers this dialog.
            if (mounted) {
              _continueIfConnected(ref.read(vPNStatusProvider).value?.status);
            }
          },
        ),
      ],
    );
  }
}
