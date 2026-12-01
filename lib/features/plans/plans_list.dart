import 'package:material_ui/material_ui.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:lantern/core/common/common.dart';
import 'package:lantern/core/models/plan_data.dart';
import 'package:lantern/core/models/referral_attach_response.dart';
import 'package:lantern/core/services/app_purchase.dart';
import 'package:lantern/core/services/injection_container.dart' show sl;
import 'package:lantern/core/utils/screen_utils.dart';
import 'package:lantern/core/telemetry/telemetry.dart';
import 'package:lantern/features/plans/plan_item.dart';
import 'package:lantern/features/plans/provider/plans_notifier.dart';
import 'package:lantern/features/plans/provider/referral_notifier.dart';

class PlansListView extends HookConsumerWidget {
  final PlansData data;

  const PlansListView({super.key, required this.data, this.cardWidth});

  /// Passed to each [PlanItem] for its badge; null places it from the
  /// viewport as on the phone.
  final double? cardWidth;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final referral = ref.watch(referralProvider);
    // Referral codes show the per-plan bonus message; affiliate codes instead
    // show strikethrough discount pricing.
    final showReferralBonus = referral.isReferral;
    final discountPct = referral.isAffiliate ? referral.discountPct : 0;
    // Store prices can resolve after the plans were published (slow store,
    // affiliate switch); rebuild the cards whenever they change.
    useValueListenable(sl<AppPurchase>().storePricesVersion);
    final size = MediaQuery.of(context).size;
    final defaultPlan = data.plans.firstWhere(
      (Plan plan) => plan.bestValue == true,
      orElse: () => data.plans.first,
    );
    final selectedId = useState<String>(defaultPlan.id);
    final selectedPlan = data.plans.firstWhere(
      (Plan plan) => plan.id == selectedId.value,
      orElse: () => defaultPlan,
    );
    useEffect(() {
      ref.read(plansProvider.notifier).setSelectedPlan(selectedPlan);
      return null;
    }, [data, selectedId.value]);
    useEffect(() {
      final currencies = defaultPlan.price.keys;
      trackEvent(CheckoutEvent.plansViewed, {
        'plans': data.plans.length,
        'currency': currencies.isEmpty ? null : currencies.first,
      });
      return null;
    }, [data.plans.map((p) => '${p.id}:${p.price.keys.join('+')}').join(',')]);
    return SizedBox(
      height: context.isSmallDevice ? size.height * 0.21 : null,
      child: ListView.builder(
        key: const Key('plans.list'),
        shrinkWrap: true,
        itemCount: data.plans.length,
        scrollDirection: context.isSmallDevice
            ? Axis.horizontal
            : Axis.vertical,
        padding: EdgeInsets.zero,
        physics: context.isSmallDevice
            ? null
            : const NeverScrollableScrollPhysics(),
        itemBuilder: (context, index) {
          final item = data.plans[index];
          return PlanItem(
            key: Key('plans.item.${item.id}'),
            plan: item,
            cardWidth: cardWidth,
            planSelected: selectedPlan.id == item.id,
            referralMessage: showReferralBonus ? getReferralMessage() : '',
            discountPct: discountPct,
            onPressed: (plans) {
              selectedId.value = plans.id;
            },
          );
        },
      ),
    );
  }
}
