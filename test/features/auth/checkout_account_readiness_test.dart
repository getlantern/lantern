import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart' show Either, Unit, right, unit;
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:lantern/core/common/common.dart'
    show AppTheme, AuthFlow, Failure, VPNStatus;
import 'package:lantern/core/models/user.dart';
import 'package:lantern/core/telemetry/telemetry.dart';
import 'package:lantern/features/auth/choose_payment_method.dart';
import 'package:lantern/features/home/provider/home_notifier.dart';
import 'package:lantern/features/plans/checkout_funnel.dart';
import 'package:lantern/features/vpn/provider/vpn_notifier.dart';
import 'package:lantern/lantern/lantern_service.dart';

class _CheckoutEvents extends Fake implements LanternService {
  final sources = <String, String?>{};

  @override
  Future<Either<Failure, Unit>> recordAppEvent(
    String name,
    Map<String, String> attributes,
  ) async {
    sources[name] = attributes['checkout.source'];
    return right(unit);
  }
}

class _PendingHomeNotifier extends HomeNotifier {
  _PendingHomeNotifier(this.account);

  final Future<UserResponseModel> account;

  @override
  Future<UserResponseModel> build() => account;
}

void main() {
  test('web checkout reports only an observed outcome', () {
    CheckoutEvent? outcome({
      bool paid = false,
      bool redirect = false,
      bool observed = true,
    }) => checkoutConfirmationEvent(
      confirmed: paid,
      unconfirmedClose: !redirect,
      observesWindowClose: observed,
    );

    expect(outcome(paid: true), CheckoutEvent.completed);
    expect(outcome(paid: true, observed: false), CheckoutEvent.completed);
    expect(outcome(redirect: true), CheckoutEvent.confirmationTimedOut);
    expect(outcome(), CheckoutEvent.paymentCancelled);
    expect(outcome(observed: false), isNull);
  });

  // Create each completer inside testWidgets so pump() can flush its callbacks.
  late Completer<UserResponseModel> account;
  late ProviderContainer container;
  late ValueNotifier<bool> inFlight;
  late BuildContext screenContext;
  late WidgetRef screenRef;

  const checkout = ChoosePaymentMethod(
    email: 'person@example.com',
    authFlow: AuthFlow.renewSubscription,
  );

  setUp(() {
    container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        homeProvider.overrideWith(() => _PendingHomeNotifier(account.future)),
        vpnProvider.overrideWithValue(VPNStatus.disconnected),
      ],
    );
    inFlight = ValueNotifier(false);
  });

  tearDown(() {
    container.dispose();
    inFlight.dispose();
  });

  Widget harness() => UncontrolledProviderScope(
    container: container,
    child: ScreenUtilInit(
      designSize: const Size(390, 844),
      child: MaterialApp(
        theme: AppTheme.appTheme(),
        home: Scaffold(
          body: Consumer(
            builder: (context, ref, _) {
              screenContext = context;
              screenRef = ref;
              return const SizedBox();
            },
          ),
        ),
      ),
    ),
  );

  testWidgets('waits for the account and stops if checkout closes', (
    tester,
  ) async {
    account = Completer<UserResponseModel>();
    await tester.pumpWidget(harness());
    final result = checkout.paymentRedirectFlow(
      'shepherd',
      screenRef,
      screenContext,
      inFlight,
    );
    await tester.pump();
    expect(inFlight.value, isTrue);

    // No payment service or plans are installed: checkout must not reach
    // either while its account baseline is still unavailable.
    await tester.pumpWidget(const SizedBox());
    account.complete(
      const UserResponseModel(
        legacyID: 1,
        legacyToken: 'test-token',
        emailConfirmed: true,
        success: true,
        legacyUserData: UserDataModel(userLevel: 'pro', expiration: 200),
      ),
    );
    await tester.pump();
    await result;
    expect(tester.takeException(), isNull);
  });

  testWidgets('payment stays with its original visit when Plans opens again', (
    tester,
  ) async {
    account = Completer<UserResponseModel>();
    await tester.pumpWidget(harness());
    final events = _CheckoutEvents();
    Telemetry.init(events);
    addTearDown(Telemetry.reset);
    final first = CheckoutFunnel.opened(screenRef, source: 'go_pro');
    addTearDown(first.closed);
    final payment = ChoosePaymentMethod(
      email: checkout.email,
      authFlow: checkout.authFlow,
      checkoutVisit: first,
    );
    final second = CheckoutFunnel.opened(screenRef, source: 'referral_link');
    addTearDown(second.closed);

    final result = payment.paymentRedirectFlow(
      'shepherd',
      screenRef,
      screenContext,
      inFlight,
    );
    account.completeError(StateError('account unavailable'));
    await tester.pump();
    await result;

    expect(events.sources['checkout.payment_started'], 'go_pro');
    expect(events.sources['checkout.payment_failed'], 'go_pro');
    expect(CheckoutFunnel.current, same(second));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('does not open checkout when the account cannot be loaded', (
    tester,
  ) async {
    account = Completer<UserResponseModel>();
    await tester.pumpWidget(harness());
    final result = checkout.paymentRedirectFlow(
      'shepherd',
      screenRef,
      screenContext,
      inFlight,
    );
    account.completeError(StateError('account unavailable'));
    await tester.pump();
    await result;

    expect(inFlight.value, isFalse);
    expect(find.byType(SnackBar), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
}
