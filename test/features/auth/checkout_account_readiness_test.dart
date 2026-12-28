import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart' show Either, Unit, left, right, unit;
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:lantern/core/common/common.dart'
    show AppTheme, AuthFlow, Failure, VPNStatus, kPurchaseConfirmationDelays;
import 'package:lantern/core/models/plan_data.dart';
import 'package:lantern/core/models/user.dart';
import 'package:lantern/core/telemetry/telemetry.dart';
import 'package:lantern/features/auth/choose_payment_method.dart';
import 'package:lantern/features/home/provider/home_notifier.dart';
import 'package:lantern/features/plans/checkout_funnel.dart';
import 'package:lantern/features/plans/provider/payment_notifier.dart';
import 'package:lantern/features/plans/provider/plans_notifier.dart';
import 'package:lantern/features/vpn/provider/vpn_notifier.dart';
import 'package:lantern/lantern/lantern_service.dart';
import 'package:lantern/lantern/lantern_service_notifier.dart';
import 'package:loader_overlay/loader_overlay.dart';

class _CheckoutEvents extends Fake implements LanternService {
  final sent = <(String, String?)>[];
  int polls = 0;
  bool offline = false;
  UserResponseModel? refreshedUser;
  Completer<Either<Failure, String>>? redirect;

  @override
  Future<Either<Failure, UserResponseModel>> fetchUserData() async {
    polls++;
    if (offline) {
      return left(Failure(error: 'offline', localizedErrorMessage: 'offline'));
    }
    final user = refreshedUser;
    if (user == null) throw StateError('account unavailable');
    return right(user);
  }

  @override
  Future<Either<Failure, String>> paymentRedirect({
    required String provider,
    required String planId,
    required String email,
    required String idempotencyKey,
    String couponCode = '',
  }) {
    final request = Completer<Either<Failure, String>>();
    redirect = request;
    return request.future;
  }

  @override
  Future<Either<Failure, Unit>> recordAppEvent(
    String name,
    Map<String, String> attributes,
  ) async {
    sent.add((name, attributes['checkout.source']));
    return right(unit);
  }
}

class _PendingHomeNotifier extends HomeNotifier {
  _PendingHomeNotifier(this.account);

  final Future<UserResponseModel> account;

  @override
  Future<UserResponseModel> build() => account;

  @override
  void updateUserData(UserResponseModel userData) =>
      state = AsyncData(userData);
}

class _Checkout extends ChoosePaymentMethod {
  const _Checkout({
    required super.authFlow,
    required super.checkoutVisit,
    required this.onResolve,
  }) : super(email: 'person@example.com');

  final VoidCallback onResolve;

  @override
  void resolveRoute(BuildContext context) => onResolve();
}

void main() {
  test('web checkout reports only an observed outcome', () {
    CheckoutEvent outcome({bool paid = false, bool redirect = false}) =>
        checkoutConfirmationEvent(confirmed: paid, unconfirmedClose: !redirect);

    expect(outcome(paid: true), CheckoutEvent.completed);
    expect(outcome(redirect: true), CheckoutEvent.confirmationTimedOut);
    expect(outcome(), CheckoutEvent.paymentCancelled);
  });

  // Create each completer inside testWidgets so pump() can flush its callbacks.
  late Completer<UserResponseModel> account;
  late ProviderContainer container;
  late _CheckoutEvents events;
  late ValueNotifier<bool> inFlight;
  late BuildContext screenContext;
  late WidgetRef screenRef;

  const user = UserResponseModel(
    legacyID: 1,
    legacyToken: 'test-token',
    emailConfirmed: true,
    success: true,
    legacyUserData: UserDataModel(userLevel: 'pro', expiration: 200),
  );

  const checkout = ChoosePaymentMethod(
    email: 'person@example.com',
    authFlow: AuthFlow.renewSubscription,
  );

  setUp(() {
    events = _CheckoutEvents();
    Telemetry.init(events);
    container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        homeProvider.overrideWith(() => _PendingHomeNotifier(account.future)),
        vpnProvider.overrideWithValue(VPNStatus.disconnected),
        lanternServiceProvider.overrideWithValue(events),
      ],
    );
    inFlight = ValueNotifier(false);
  });

  tearDown(() {
    Telemetry.reset();
    container.dispose();
    inFlight.dispose();
  });

  test('a late window close cannot clear a newer payment session', () {
    final session = container.read(paymentSessionProvider.notifier);
    final first = Object();
    final next = Object();
    session.markRedirectInitiated(owner: first);
    session.clearRedirect();
    session.markRedirectInitiated(owner: next);
    session.clearRedirect(owner: first);
    expect(container.read(paymentSessionProvider), isTrue);
    session.clearRedirect(owner: next);
    expect(container.read(paymentSessionProvider), isFalse);
  });

  Widget harness() => UncontrolledProviderScope(
    container: container,
    child: ScreenUtilInit(
      designSize: const Size(390, 844),
      child: MaterialApp(
        theme: AppTheme.appTheme(),
        home: Scaffold(
          body: LoaderOverlay(
            child: Consumer(
              builder: (context, ref, _) {
                ref.watch(plansProvider.notifier);
                screenContext = context;
                screenRef = ref;
                return const SizedBox();
              },
            ),
          ),
        ),
      ),
    ),
  );

  testWidgets('returning to checkout cannot start a second payment', (
    tester,
  ) async {
    account = Completer<UserResponseModel>();
    await tester.pumpWidget(harness());
    final session = container.read(paymentSessionProvider.notifier);
    session.markRedirectInitiated(owner: Object());
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(harness());
    expect(container.read(paymentSessionProvider), isTrue);
    await checkout.onSubscribe(
      Android.fromJson({
        'method': 'alipay',
        'provider': {'name': 'shepherd'},
      }),
      screenRef,
      screenContext,
      inFlight,
    );
    expect(events.sent, isEmpty);
    expect(inFlight.value, isFalse);
  });

  for (final waitingForUrl in [false, true]) {
    final stage = waitingForUrl ? 'redirect URL' : 'account';
    testWidgets('leaving while waiting for the $stage counts as an exit', (
      tester,
    ) async {
      account = Completer<UserResponseModel>();
      await tester.pumpWidget(harness());
      final visit = CheckoutFunnel.opened(screenRef, source: 'go_pro');
      addTearDown(visit.closed);
      final payment = ChoosePaymentMethod(
        email: checkout.email,
        authFlow: checkout.authFlow,
        checkoutVisit: visit,
      );
      if (waitingForUrl) {
        screenRef.read(plansProvider.notifier).userSelectedPlan = Plan(
          id: '1y',
          description: 'Annual',
          usdPrice: 1000,
          price: {},
          expectedMonthlyPrice: {},
        );
        account.complete(user);
      }
      final result = payment.paymentRedirectFlow(
        'shepherd',
        screenRef,
        screenContext,
        inFlight,
      );
      await tester.pump();
      expect(inFlight.value, isTrue);
      expect(events.redirect != null, waitingForUrl);

      await tester.pumpWidget(const SizedBox());
      visit.closed();
      if (waitingForUrl) {
        events.redirect!.complete(right('https://example.com/checkout'));
      } else {
        account.complete(user);
      }
      await tester.pump();
      await result;
      expect(events.sent, [
        ('checkout.opened', 'go_pro'),
        ('checkout.payment_started', 'go_pro'),
        ('checkout.exited', 'go_pro'),
      ]);
      expect(tester.takeException(), isNull);
    });
  }

  for (final (name, result, outcome) in [
    ('Stripe success', true, 'checkout.completed'),
    ('wallet close after payment', null, 'checkout.completed'),
    ('explicit cancellation', false, 'checkout.payment_cancelled'),
    ('confirmation error', null, 'checkout.payment_failed'),
  ]) {
    testWidgets('a late $name settles the original checkout', (tester) async {
      account = Completer<UserResponseModel>();
      await tester.pumpWidget(harness());
      final visit = CheckoutFunnel.opened(screenRef, source: 'go_pro');
      addTearDown(visit.closed);
      final onResult = checkout.beginProviderCheckout(
        screenContext,
        screenRef,
        checkout: CheckoutPayment(
          visit,
          provider: result == true ? 'stripe' : 'shepherd',
        ),
        expirationBefore: 100,
        isWebview: result != true,
      );
      await tester.pumpWidget(const SizedBox());
      visit.closed();
      if (outcome == 'checkout.completed') events.refreshedUser = user;
      final done = onResult(result);
      await tester.pump(kPurchaseConfirmationDelays.first);
      await done;
      expect(events.polls, result == false ? 0 : 1);
      expect(events.sent, [
        ('checkout.opened', 'go_pro'),
        ('checkout.payment_started', 'go_pro'),
        (outcome, 'go_pro'),
      ]);
    });
  }

  for (final (name, result, outcome) in [
    ('successful redirect', true, 'checkout.confirmation_timed_out'),
    ('closed wallet', null, 'checkout.payment_cancelled'),
    ('offline wallet', null, 'checkout.confirmation_timed_out'),
    ('offline after first poll', null, 'checkout.confirmation_timed_out'),
  ]) {
    testWidgets('confirmation continues after Plans closes ($name)', (
      tester,
    ) async {
      account = Completer<UserResponseModel>();
      await tester.pumpWidget(harness());
      final visit = CheckoutFunnel.opened(screenRef, source: 'go_pro');
      addTearDown(visit.closed);
      final onResult = checkout.beginProviderCheckout(
        screenContext,
        screenRef,
        checkout: CheckoutPayment(visit, provider: 'shepherd'),
        expirationBefore: user.legacyUserData.expiration,
        isWebview: true,
      );
      events.offline = name == 'offline wallet';
      events.refreshedUser = user;
      final done = onResult(result);
      await tester.pumpWidget(const SizedBox());
      visit.closed();
      for (final delay in kPurchaseConfirmationDelays) {
        await tester.pump(delay);
        if (name == 'offline after first poll') events.offline = true;
      }
      await done;
      expect(events.polls, kPurchaseConfirmationDelays.length);
      expect(events.sent, [
        ('checkout.opened', 'go_pro'),
        ('checkout.payment_started', 'go_pro'),
        (outcome, 'go_pro'),
      ]);
    });
  }

  for (final flow in [AuthFlow.signUp, AuthFlow.renewSubscription]) {
    testWidgets(
      'overlapping Linux windows refresh ${flow.name} without crediting the retry',
      (tester) async {
        account = Completer<UserResponseModel>();
        await tester.pumpWidget(harness());
        final visit = CheckoutFunnel.opened(screenRef, source: 'go_pro');
        addTearDown(visit.closed);
        CheckoutPayment(visit, provider: 'stripe').markPending();
        var resolved = false;
        final payment = _Checkout(
          authFlow: flow,
          checkoutVisit: visit,
          onResolve: () => resolved = true,
        );
        final onResult = payment.beginProviderCheckout(
          screenContext,
          screenRef,
          checkout: CheckoutPayment(visit, provider: 'shepherd'),
          expirationBefore: 100,
          isWebview: true,
        );
        events.refreshedUser = user;
        final done = onResult(null);
        await tester.pump(kPurchaseConfirmationDelays.first);
        await done;
        expect(container.read(homeProvider).value, user);
        expect(resolved, flow == AuthFlow.signUp);
        expect(events.sent, [
          ('checkout.opened', 'go_pro'),
          ('checkout.payment_started', 'go_pro'),
          ('checkout.payment_started', 'go_pro'),
          ('checkout.confirmation_timed_out', 'go_pro'),
        ]);
      },
    );
  }

  testWidgets('late success leaves a newer screen on top', (tester) async {
    account = Completer<UserResponseModel>();
    await tester.pumpWidget(harness());
    final visit = CheckoutFunnel.opened(screenRef, source: 'go_pro');
    addTearDown(visit.closed);
    final payment = _Checkout(
      authFlow: AuthFlow.signUp,
      checkoutVisit: visit,
      onResolve: () => fail('A stale checkout must not push signup'),
    );
    final onResult = payment.beginProviderCheckout(
      screenContext,
      screenRef,
      checkout: CheckoutPayment(visit, provider: 'stripe'),
      expirationBefore: 100,
    );
    events.refreshedUser = user;
    final done = onResult(true);
    Navigator.of(screenContext)
        .push(MaterialPageRoute<void>(builder: (_) => const Text('New Plans')));
    await tester.pump();
    await tester.pump(kPurchaseConfirmationDelays.first);
    await done;
    expect(screenContext.mounted, isTrue);
    expect(find.text('New Plans'), findsOneWidget);
    expect(events.sent.last, ('checkout.completed', 'go_pro'));
  });

  testWidgets('a failed retry leaves an earlier redirect pending', (
    tester,
  ) async {
    account = Completer<UserResponseModel>();
    await tester.pumpWidget(harness());
    final visit = CheckoutFunnel.opened(screenRef, source: 'go_pro');
    addTearDown(visit.closed);
    final first = CheckoutPayment(visit, provider: 'stripe');
    first.markPending();
    final retry = CheckoutPayment(visit, provider: 'shepherd');
    retry.failed('empty_url', stage: 'redirect');

    visit.closed();
    first.finish(CheckoutEvent.completed);
    expect(events.sent, [
      ('checkout.opened', 'go_pro'),
      ('checkout.payment_started', 'go_pro'),
      ('checkout.payment_started', 'go_pro'),
      ('checkout.payment_failed', 'go_pro'),
      ('checkout.completed', 'go_pro'),
    ]);
  });

  testWidgets('payment stays with its original visit when Plans opens again', (
    tester,
  ) async {
    account = Completer<UserResponseModel>();
    await tester.pumpWidget(harness());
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

    first.closed();
    expect(events.sent, [
      ('checkout.opened', 'go_pro'),
      ('checkout.opened', 'referral_link'),
      ('checkout.payment_started', 'go_pro'),
      ('checkout.payment_failed', 'go_pro'),
      ('checkout.exited', 'go_pro'),
    ]);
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
