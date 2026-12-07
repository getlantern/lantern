import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:lantern/core/common/common.dart';
import 'package:lantern/core/telemetry/telemetry.dart';
import 'package:lantern/features/home/provider/app_setting_notifier.dart';
import 'package:lantern/features/home/provider/data_cap_info_provider.dart';
import 'package:lantern/features/home/provider/home_notifier.dart';

/// Opens the plans screen, remembering where the user came from.
Future<void> openPlans(String source) {
  CheckoutFunnel.source = source;
  return appRouter.push(Plans());
}

/// One visit to the checkout, from the plans screen opening to it closing.
abstract final class CheckoutFunnel {
  /// Where the next visit comes from; [openPlans] sets it.
  static String source = 'unknown';

  static DateTime? _openedAt;
  static String _step = 'plans';

  /// True from the plans screen opening until a purchase or the screen closing.
  static bool get active => _openedAt != null;

  /// Never throws into the plans screen.
  static void opened(WidgetRef ref) {
    try {
      _opened(ref);
    } catch (e) {
      appLogger.warning('[Telemetry] Could not start the checkout funnel: $e');
    }
  }

  static void _opened(WidgetRef ref) {
    final user = ref.read(homeProvider).value?.legacyUserData;
    final tier = userTier(
      isPro: user?.isPro ?? false,
      isExpired: user?.isExpired ?? false,
    );
    final cap = ref.read(dataCapInfoProvider).value;
    Telemetry.commonProperties = {
      'checkout.flow': checkoutFlow(
        tier,
        loggedIn: ref.read(appSettingProvider).userLoggedIn,
      ),
      'checkout.source': source,
      'build.channel': _buildChannel(),
      'user.tier': tier,
      if (cap != null)
        'datacap.state': dataCapState(
          capped: cap.enabled && tier != 'pro',
          used: cap.usage?.bytesUsed ?? 0,
          allotted: cap.usage?.bytesAllotted ?? 0,
        ),
    };
    source = 'unknown';
    _openedAt = DateTime.now();
    _step = 'plans';
    Telemetry.track(CheckoutEvent.opened);
  }

  /// Records the furthest screen reached, reported if the user leaves.
  static void reached(String step) {
    if (active) _step = step;
  }

  /// The purchase went through, so closing the screens is not an exit.
  static void finished() => _openedAt = null;

  static void closed() {
    final openedAt = _openedAt;
    if (openedAt != null) {
      Telemetry.track(CheckoutEvent.exited, {
        'step': _step,
        'seconds_in_flow': DateTime.now().difference(openedAt).inSeconds,
      });
    }
    _openedAt = null;
    Telemetry.commonProperties = const {};
  }

  static String _buildChannel() {
    if (PlatformUtils.isIOS) return 'app_store';
    if (PlatformUtils.isAndroid) {
      return isStoreVersion() ? 'play_store' : 'sideload';
    }
    return 'desktop';
  }
}
