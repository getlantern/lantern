import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:lantern/core/common/common.dart';
import 'package:lantern/core/models/referral_attach_response.dart';
import 'package:lantern/core/telemetry/telemetry.dart';
import 'package:lantern/features/home/provider/app_setting_notifier.dart';
import 'package:lantern/features/home/provider/data_cap_info_provider.dart';
import 'package:lantern/features/plans/provider/referral_notifier.dart';
import 'package:lantern/features/vpn/provider/vpn_notifier.dart';

/// Opens Plans with the source attached to this particular route.
Future<void> openPlans(String source) =>
    appRouter.push(Plans(checkoutSource: source));

String checkoutDurationBucket(Duration elapsed) {
  if (elapsed.inSeconds < 10) return '<10s';
  if (elapsed.inMinutes < 1) return '10-59s';
  if (elapsed.inMinutes < 5) return '1-4m';
  return '5m+';
}

abstract final class CheckoutFunnel {
  static final _visits = <CheckoutVisit>[];

  /// Captured by the checkout's child screens when they open.
  static CheckoutVisit? get current => _visits.lastOrNull;

  static CheckoutVisit opened(WidgetRef ref, {required String source}) {
    final visit = CheckoutVisit._({
      'checkout.source': source,
      'checkout.step': 'plans',
    });
    _visits.add(visit);
    try {
      ref.listenManual(
        vpnProvider,
        (_, status) => visit.remember({'vpn.state': status.name}),
        fireImmediately: true,
      );
      ref.listenManual(
        referralProvider,
        (_, referral) => visit.remember({'checkout.promo': referral.type.name}),
        fireImmediately: true,
      );
      final tier = userTier(
        isPro: ref.read(isUserProProvider),
        isExpired: ref.read(isUserExpiredProvider),
      );
      final cap = ref.read(dataCapInfoProvider).value;
      visit.remember({
        'checkout.flow': checkoutFlow(
          tier,
          loggedIn: ref.read(appSettingProvider).userLoggedIn,
        ),
        'build.channel': _buildChannel(),
        'user.tier': tier,
        if (cap != null)
          'datacap.state': dataCapState(
            capped: cap.enabled && tier != 'pro',
            used: cap.usage?.bytesUsed ?? 0,
            allotted: cap.usage?.bytesAllotted ?? 0,
          ),
      });
    } catch (e) {
      appLogger.warning('[Telemetry] Could not read checkout context: $e');
    }
    visit.track(CheckoutEvent.opened);
    return visit;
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

/// Events and context owned by one Plans screen, including its late payment results.
final class CheckoutVisit {
  CheckoutVisit._(this._properties);

  final Map<String, Object?> _properties;
  final Stopwatch _elapsed = Stopwatch()..start();
  bool _purchased = false;
  bool _closed = false;

  void reached(String step) => remember({'checkout.step': step});

  void remember(Map<String, Object?> properties) {
    if (!_closed) _properties.addAll(properties);
  }

  void track(
    CheckoutEvent event, [
    Map<String, Object?> properties = const {},
  ]) {
    Telemetry.track(event, {
      ..._properties,
      for (final entry in properties.entries)
        if (entry.value != null) entry.key: entry.value,
    });
  }

  void finished() => _purchased = true;

  void closed() {
    if (_closed) return;
    _elapsed.stop();
    if (!_purchased) {
      track(CheckoutEvent.exited, {
        'time_in_flow': checkoutDurationBucket(_elapsed.elapsed),
      });
    }
    _closed = true;
    CheckoutFunnel._visits.remove(this);
  }
}
