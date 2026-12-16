import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:lantern/core/common/common.dart';
import 'package:lantern/core/models/plan_data.dart';
import 'package:lantern/core/services/app_purchase.dart';
import 'package:lantern/core/services/injection_container.dart' show sl;
import 'package:lantern/core/services/local_storage_service.dart';
import 'package:lantern/core/services/stripe_service.dart';
import 'package:lantern/lantern/lantern_service_notifier.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'plans_notifier.g.dart';

@Riverpod()
class PlansNotifier extends _$PlansNotifier {
  LocalStorageService get _storage => sl<LocalStorageService>();

  Plan? userSelectedPlan;

  /// Whether the user picked the plan's monthly commitment card.
  final ValueNotifier<bool> commitmentPicked = ValueNotifier<bool>(false);

  /// False once the store stops selling it, e.g. after a code swaps the SKUs.
  bool get commitmentSelected => selectedCommitment != null;

  StoreCommitment? get selectedCommitment => commitmentPicked.value
      ? sl<AppPurchase>().storeCommitmentFor(userSelectedPlan?.id ?? '')
      : null;

  // build() reruns on the same notifier instance when the provider is
  // invalidated, but listenSelf subscriptions survive rebuilds — without this
  // guard every rebuild would stack another listener.
  bool _stripeKeyListenerAttached = false;

  /// Plans are only published after this completes, so the first paint
  /// already shows store prices (Plan.displayPrice) instead of flickering.
  Future<bool> _storeProductsReady = Future.value(true);

  @override
  Future<PlansData> build() async {
    // Every plans arrival (cache, fetch, referral update) funnels through
    // state, so this one listener keeps the Stripe key in sync. StripeService
    // is only registered on Android, hence the guard.
    if (!_stripeKeyListenerAttached && sl.isRegistered<StripeService>()) {
      _stripeKeyListenerAttached = true;
      listenSelf(
        (_, next) => next.whenData(
          (plans) =>
              sl<StripeService>().updatePublishableKey(plans.stripePubKey),
        ),
      );
    }

    state = const AsyncLoading();
    // Fetched in parallel with the plans; awaited before publishing.
    _storeProductsReady = _loadStoreProducts();
    final cached = _storage.getPlans();
    if (cached != null) {
      appLogger.info('Found cached plans, refreshing in background');
      unawaited(_refreshInBackground());
      await _storeProductsReady;
      if (ref.mounted) state = AsyncData(cached);
      return cached;
    }

    appLogger.info('No cached plans, fetching from server');
    return fetchPlans();
  }

  Future<PlansData> fetchPlans({bool fromBackground = false}) async {
    return _fetchPlansWithRetry(fromBackground: fromBackground, attempt: 0);
  }

  /// Refetches plans for a Retry button. A failure is already published as
  /// the provider's error state, so it isn't rethrown.
  Future<void> retryFetchPlans() async {
    try {
      await fetchPlans();
    } on Exception {
      // Shown through the error state.
    }
  }

  Future<PlansData> _fetchPlansWithRetry({
    required bool fromBackground,
    required int attempt,
  }) async {
    appLogger.info(
      '[PlansNotifier] _fetchPlansWithRetry(fromBackground: $fromBackground, attempt: $attempt)',
    );
    // A retry can fire after the provider is disposed.
    if (!ref.mounted) throw Exception('Plans fetch failed');
    if (!fromBackground && attempt == 0) {
      state = const AsyncLoading();
      // Retry / code removal must publish with the base SKUs, not offers.
      _storeProductsReady = _loadStoreProducts();
    }
    final result = await ref.read(lanternServiceProvider).plans();
    return result.fold(
      (error) {
        appLogger.error(
          '[PlansNotifier] Plans fetch error: $error (fromBackground: $fromBackground, attempt: $attempt)',
        );
        // The provider can be disposed while the fetch is in flight, e.g. when
        // the plans screen closes; its state is unusable from then on.
        if (!ref.mounted) throw Exception('Plans fetch failed');
        if (fromBackground) {
          return state.value ?? (throw Exception('Plans fetch failed'));
        }
        // Retry up to 2 times with increasing delay — the first attempt
        // often fails at startup before radiance is fully ready.
        if (attempt < 2) {
          appLogger.info(
            '[PlansNotifier] Retrying plans fetch (${attempt + 1}/2) after ${2 * (attempt + 1)}s delay...',
          );
          return Future.delayed(
            Duration(seconds: 2 * (attempt + 1)),
            () => _fetchPlansWithRetry(
              fromBackground: false,
              attempt: attempt + 1,
            ),
          );
        }
        appLogger.error(
          '[PlansNotifier] All retry attempts exhausted, setting error state',
        );
        state = AsyncError(error, StackTrace.current);
        throw Exception('Plans fetch failed');
      },
      (remote) async {
        appLogger.info(
          '[PlansNotifier] Plans fetched successfully: ${remote.plans.length} plans',
        );
        unawaited(_storage.savePlans(remote));
        // Never throws — see _loadStoreProducts.
        await _storeProductsReady;
        // Publish the result so standalone callers (the "Try again" button and
        // removing an affiliate code) leave the loading state. When invoked
        // from build() the framework also assigns the returned value — this
        // extra set is harmless and redundant there.
        if (ref.mounted) state = AsyncData(remote);
        return remote;
      },
    );
  }

  /// Loads store products on store builds; never throws — on failure or
  /// timeout (the billing client has none of its own) cards show API prices.
  /// Does not wait for the country-code event: an unknown country must not
  /// delay or skip the prefetch, and the timeout bounds the cost where Play
  /// is unreachable.
  ///
  /// A slow public catalog can update the cards later. An affiliate catalog
  /// must confirm every advertised plan before the discounted cards appear.
  Future<bool> _loadStoreProducts({Set<String>? affiliatePlanIds}) async {
    if (!isStoreVersion()) {
      return true;
    }
    if (PlatformUtils.isAndroid && !canUsePlayBilling()) {
      return true;
    }
    try {
      final purchase = sl<AppPurchase>();
      if (affiliatePlanIds != null) {
        await purchase.fetchSubscriptions(
          includeOffers: true,
          requiredPlanIds: affiliatePlanIds,
        );
      } else {
        await purchase.fetchSubscriptions().timeout(const Duration(seconds: 5));
      }
      return true;
    } on TimeoutException catch (e) {
      appLogger.warning('[PlansNotifier] Store product lookup timed out: $e');
      return affiliatePlanIds == null;
    } catch (e) {
      appLogger.warning(
        '[PlansNotifier] Store products unavailable, showing API prices: $e',
      );
      return false;
    }
  }

  /// Unawaited by build(), so a failure is logged here instead of surfacing
  /// as an uncaught error; the cached plans stay in place.
  Future<void> _refreshInBackground() async {
    appLogger.info('[PlansNotifier] _refreshInBackground started');
    try {
      final remotePlans = await fetchPlans(fromBackground: true);
      appLogger.info(
        '[PlansNotifier] Background refresh complete, updating state',
      );
      if (ref.mounted) state = AsyncData(remotePlans);
    } catch (e) {
      appLogger.warning('[PlansNotifier] Background refresh failed: $e');
    }
  }

  /// Publishes the discounted [plans] from an applied affiliate code, after
  /// loading the offer SKUs so the cards rebuild once with store prices.
  /// In-memory only: the discount must not overwrite the cached base plans.
  ///
  /// Returns false and leaves the state untouched when the offer SKUs could
  /// not be loaded: checkout would then charge the base SKU, so the discounted
  /// cards must not be shown.
  Future<bool> updatePlans(PlansData plans) async {
    appLogger.info('[PlansNotifier] updatePlans: ${plans.plans.length} plans');
    _storeProductsReady = _loadStoreProducts(
      affiliatePlanIds: plans.plans.map((plan) => plan.id).toSet(),
    );
    final loaded = await _storeProductsReady;
    if (!loaded) return false;
    // The plans screen may have closed while the store was queried.
    if (!ref.mounted) return false;
    state = AsyncData(plans);
    return true;
  }

  void setSelectedPlan(Plan plan) {
    appLogger.info('[PlansNotifier] setSelectedPlan: ${plan.id}');
    userSelectedPlan = plan;
  }

  Plan getSelectedPlan() {
    appLogger.info('[PlansNotifier] getSelectedPlan: ${userSelectedPlan?.id}');
    return userSelectedPlan!;
  }

  /// The selected plan, or null if it isn't in the current plan list.
  Plan? get currentSelectedPlan {
    final id = userSelectedPlan?.id;
    if (id == null) return null;
    return state.value?.plans.where((p) => p.id == id).firstOrNull;
  }
}
