import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:lantern/core/common/common.dart';
import 'package:lantern/core/models/referral_attach_response.dart';
import 'package:lantern/core/telemetry/telemetry.dart';
import 'package:lantern/features/home/provider/app_setting_notifier.dart';
import 'package:lantern/features/home/provider/data_cap_info_provider.dart';
import 'package:lantern/features/plans/provider/referral_notifier.dart';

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
  static bool _purchased = false;

  /// True from the plans screen opening until it closes.
  static bool get active => _openedAt != null;

  /// Never throws into the plans screen.
  static void opened(WidgetRef ref) {
    try {
      final tier = userTier(
        isPro: ref.read(isUserProProvider),
        isExpired: ref.read(isUserExpiredProvider),
      );
      final cap = ref.read(dataCapInfoProvider).value;
      Telemetry.commonProperties = {
        'checkout.flow': checkoutFlow(
          tier,
          loggedIn: ref.read(appSettingProvider).userLoggedIn,
        ),
        'checkout.source': source,
        'checkout.step': 'plans',
        'checkout.promo': ref.read(referralProvider).type.name,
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
      _purchased = false;
      Telemetry.track(CheckoutEvent.opened);
    } catch (e) {
      appLogger.warning('[Telemetry] Could not start the checkout funnel: $e');
    }
  }

  /// Records the furthest screen reached, on every later event of the visit.
  static void reached(String step) => remember({'checkout.step': step});

  /// Adds to the properties on every later event of this visit.
  static void remember(Map<String, Object?> properties) {
    if (!active) return;
    Telemetry.commonProperties = {...Telemetry.commonProperties, ...properties};
  }

  /// The purchase went through, so closing the screens is not an exit.
  static void finished() => _purchased = true;

  static void closed() {
    final openedAt = _openedAt;
    if (openedAt != null && !_purchased) {
      Telemetry.track(CheckoutEvent.exited, {
        'seconds_in_flow': DateTime.now().difference(openedAt).inSeconds,
      });
    }
    _openedAt = null;
    Telemetry.commonProperties = const {};
  }

  /// The store that takes payment on this platform's store builds.
  static String get storeProvider =>
      PlatformUtils.isIOS ? 'app_store' : 'play_store';

  static String _buildChannel() {
    if (PlatformUtils.isDesktop) return 'desktop';
    if (PlatformUtils.isAndroid && !isStoreVersion()) return 'sideload';
    return storeProvider;
  }
}
