import 'package:lantern/core/extensions/plan.dart';
import 'package:lantern/core/models/plan_data.dart';
import 'package:lantern/core/services/app_purchase.dart' show StoreCommitment;
import 'package:material_ui/material_ui.dart';

import '../../core/common/common.dart';

class PlanItem extends StatelessWidget {
  final Plan plan;
  final bool planSelected;
  final Function(Plan plans) onPressed;
  final String referralMessage;

  /// When > 0, an affiliate discount is applied: the discounted price is shown
  /// alongside the strikethrough original price.
  final int discountPct;

  /// When set, the card sells the plan as monthly payments over a commitment.
  final StoreCommitment? commitment;

  /// Replaces the plan's description as the card title.
  final String? title;

  /// How the plan bills, shown under the title.
  final String billingNote;

  /// Tightens the gap above a card that has no badge to make room for.
  final bool dense;

  const PlanItem({
    super.key,
    required this.plan,
    required this.planSelected,
    required this.onPressed,
    this.referralMessage = '',
    this.discountPct = 0,
    this.commitment,
    this.title,
    this.billingNote = '',
    this.dense = false,
  });

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final commitment = this.commitment;
    final originalPrice = commitment != null ? '' : plan.formatOriginalPrice;
    // Set for any store offer, a public intro or an affiliate one. The
    // commitment card states its payments and total there instead.
    final offerCaption = commitment != null
        ? 'commitment_total'.i18n.fill([commitment.total])
        : plan.storeOfferCaption;
    final hasStoreOffer = offerCaption.isNotEmpty;
    final offerPercent = plan.storeOfferPercent;
    final showOriginalPrice =
        (discountPct > 0 || hasStoreOffer) && originalPrice.isNotEmpty;
    final monthlyPrice = plan.displayMonthlyPrice;

    // An offer can sit on any one plan. No badge when an affiliate discount is
    // applied, so it doesn't compete with the strikethrough pricing.
    final showBadge =
        commitment == null &&
        (plan.bestValue || hasStoreOffer) &&
        discountPct == 0;
    final badgeLabel = !hasStoreOffer
        ? 'best_value'.i18n
        : offerPercent > 0
        ? 'introductory_offer_percent'.i18n.fill(['$offerPercent%'])
        : 'introductory_offer'.i18n;

    return Stack(
      clipBehavior: Clip.none,
      children: [
        Padding(
          padding: EdgeInsets.only(top: dense && !showBadge ? 8 : 18),
          child: AppFocusable(
            onActivate: () => onPressed.call(plan),
            borderRadius: BorderRadius.circular(16),
            child: AnimatedContainer(
              padding: EdgeInsets.symmetric(
                horizontal: defaultSize,
                vertical: 12,
              ),
              duration: Duration(milliseconds: 300),
              decoration: getPlanDecoration(planSelected, context),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final titleMaxWidth = constraints.maxWidth * 0.4;
                  return Row(
                    children: [
                      // Natural width, capped so the price column keeps room.
                      ConstrainedBox(
                        constraints: BoxConstraints(maxWidth: titleMaxWidth),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              title ?? plan.description.toTitleCase(),
                              style: textTheme.titleMedium!.copyWith(
                                color: context.textPrimary,
                              ),
                            ),
                            if (billingNote.isNotEmpty)
                              Text(
                                billingNote,
                                style: textTheme.labelMedium!.copyWith(
                                  color: context.textTertiary,
                                ),
                              ),
                            if (referralMessage.isNotEmpty)
                              Text(
                                referralMessage,
                                style: textTheme.labelMedium,
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      // Takes the remaining width so a long offer caption wraps.
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            Wrap(
                              alignment: WrapAlignment.end,
                              spacing: 6,
                              children: [
                                Text(
                                  commitment != null
                                      ? 'price_per_month'.i18n.fill([
                                          commitment.monthly,
                                        ])
                                      : plan.displayPrice,
                                  style: textTheme.titleMedium!.copyWith(
                                    color: context.textLink,
                                  ),
                                ),
                                if (showOriginalPrice)
                                  Text(
                                    originalPrice,
                                    style: textTheme.titleSmall!.copyWith(
                                      color: context.textTertiary,
                                      decoration: TextDecoration.lineThrough,
                                      decorationColor: context.textTertiary,
                                      decorationThickness: 4,
                                    ),
                                  ),
                              ],
                            ),
                            if (hasStoreOffer)
                              Text(
                                offerCaption,
                                textAlign: TextAlign.end,
                                style: textTheme.labelMedium!.copyWith(
                                  color: context.textTertiary,
                                ),
                              )
                            else if (monthlyPrice.isNotEmpty)
                              Text(
                                'price_per_month'.i18n.fill([monthlyPrice]),
                                textAlign: TextAlign.end,
                                style: textTheme.labelMedium!.copyWith(
                                  color: context.textTertiary,
                                ),
                              ),
                          ],
                        ),
                      ),
                      // The card is the focus stop; the radio stays tappable.
                      ExcludeFocus(
                        child: Radio(
                          value: true,
                          groupValue: planSelected,
                          fillColor: WidgetStatePropertyAll(
                            context.textPrimary,
                          ),
                          onChanged: (value) {
                            onPressed.call(plan);
                          },
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
        if (showBadge)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: Center(
              child: Container(
                key: const Key('plans.item.badge'),
                padding: EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: context.statusWarningBgDot,
                  border: Border.all(color: context.statusWarningText),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Text(badgeLabel, style: textTheme.labelMedium!),
              ),
            ),
          ),
      ],
    );
  }

  BoxDecoration getPlanDecoration(bool isSelected, BuildContext context) {
    return BoxDecoration(
      color: isSelected ? context.bgHover : context.bgElevated,
      border: Border.all(
        color: isSelected ? context.textLink : context.borderInput,
        width: isSelected ? 3 : 1.5,
      ),
      borderRadius: BorderRadius.circular(16),
    );
  }
}
