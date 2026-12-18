import 'package:flutter/services.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:lantern/core/common/app_asset.dart';
import 'package:lantern/core/common/app_theme.dart';
import 'package:lantern/core/models/user.dart';
import 'package:lantern/features/home/provider/home_notifier.dart';
import 'package:lantern/features/setting/invite_friends.dart';
import 'package:material_ui/material_ui.dart';

class _Home extends HomeNotifier {
  _Home(this.userData);

  final Map<String, dynamic> userData;

  @override
  Future<UserResponseModel> build() async => UserResponseModel.fromJson({
    'legacyID': 1,
    'legacyToken': 'token',
    'success': true,
    'legacyUserData': {'referral': 'abc123', ...userData},
  });
}

Future<void> _pump(WidgetTester tester, Map<String, dynamic> userData) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [homeProvider.overrideWith(() => _Home(userData))],
      child: ScreenUtilInit(
        designSize: const Size(393, 852),
        child: MaterialApp(
          theme: AppTheme.appTheme(),
          home: const _WhenLoaded(),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

// InviteFriends reads the loaded user, as it does behind the Settings tile.
class _WhenLoaded extends ConsumerWidget {
  const _WhenLoaded();

  @override
  Widget build(BuildContext context, WidgetRef ref) =>
      ref.watch(homeProvider).hasValue
      ? const InviteFriends()
      : const SizedBox.shrink();
}

void main() {
  const tooltip = 'free_months_applied_after_subscription';

  testWidgets('shows the month from server bonus days with its info tooltip', (
    tester,
  ) async {
    await _pump(tester, {'bonusDays': '30', 'bonusMonths': '1'});

    expect(find.text('month_earned'), findsOneWidget);
    expect(find.text(tooltip), findsNothing);

    await tester.tap(find.byType(Tooltip));
    await tester.pumpAndSettle();
    expect(find.text(tooltip), findsOneWidget);

    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
  });

  testWidgets('keyboard and remote can open and close the info tooltip', (
    tester,
  ) async {
    await _pump(tester, {'bonusDays': '60'});
    expect(find.text('months_earned'), findsOneWidget);

    final icon = find.descendant(
      of: find.byType(Tooltip),
      matching: find.byType(AppImage),
    );
    Focus.of(tester.element(icon)).requestFocus();
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text(tooltip), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text(tooltip), findsNothing);
  });

  testWidgets('no earned row or info icon without bonus time', (tester) async {
    await _pump(tester, {'bonusDays': '0'});

    expect(find.text('month_earned'), findsNothing);
    expect(find.byType(Tooltip), findsNothing);
  });
}
