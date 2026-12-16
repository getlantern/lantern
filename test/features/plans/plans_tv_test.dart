import 'dart:async';

import 'package:auto_route/auto_route.dart';
import 'package:flutter/services.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart' show Either, Unit, right, unit;
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:lantern/core/common/common.dart';
import 'package:lantern/core/models/app_setting.dart';
import 'package:lantern/core/models/datacap_info.dart';
import 'package:lantern/core/models/plan_data.dart';
import 'package:lantern/core/models/user.dart';
import 'package:lantern/core/router/router.dart';
import 'package:lantern/core/telemetry/telemetry.dart';
import 'package:lantern/features/auth/choose_payment_method.dart'
    show checkoutConfirmationEvent;
import 'package:lantern/features/plans/checkout_funnel.dart';
import 'package:lantern/lantern/lantern_service.dart';
import 'package:lantern/lantern/lantern_service_notifier.dart';
import 'package:lantern/features/home/provider/app_setting_notifier.dart';
import 'package:lantern/features/home/provider/home_notifier.dart';
import 'package:lantern/core/models/referral_attach_response.dart';
import 'package:lantern/core/services/app_purchase.dart';
import 'package:lantern/core/services/injection_container.dart' show sl;
import 'package:lantern/features/home/provider/country_code_notifier.dart';
import 'package:lantern/features/plans/feature_list.dart';
import 'package:lantern/features/plans/plan_item.dart';
import 'package:lantern/features/plans/plans.dart' as plans_screen;
import 'package:lantern/features/plans/provider/payment_notifier.dart';
import 'package:lantern/features/plans/provider/plans_notifier.dart';
import 'package:lantern/features/plans/provider/referral_notifier.dart';
import 'package:lantern/features/plans/restore_purchase_mixin.dart';
import 'package:lantern/features/vpn/provider/vpn_notifier.dart';
import 'package:loader_overlay/loader_overlay.dart';
import 'package:material_ui/material_ui.dart';

class _Events extends Fake implements LanternService {
  final sent = <(String, Map<String, String>)>[];

  @override
  Future<Either<Failure, Unit>> recordAppEvent(
    String name,
    Map<String, String> properties,
  ) async {
    sent.add((name, properties));
    return right(unit);
  }
}

class _Checkout extends Fake implements LanternService {
  PaymentSuccessCallback? complete;
  Completer<bool>? retry;
  late PaymentErrorCallback reportError;
  int expiration = 100;
  bool? requestedCommitment;

  @override
  Future<Either<Failure, Unit>> startInAppPurchaseFlow({
    required String planId,
    required PaymentSuccessCallback onSuccess,
    required PaymentErrorCallback onError,
    String couponCode = '',
    bool commitment = false,
  }) async {
    if (complete != null && !(await retry?.future ?? false)) {
      onError('A purchase is already in progress.');
    } else {
      requestedCommitment = commitment;
      complete = onSuccess;
      reportError = onError;
    }
    return right(unit);
  }

  @override
  Future<void> waitForRadiance() async {}

  @override
  Future<Either<Failure, DataCapUsageResponse>> getDataCapInfo() async =>
      right(DataCapUsageResponse(enabled: false));

  @override
  Future<Either<Failure, UserResponseModel>> getUserData() async => right(
    UserResponseModel(
      legacyID: 1,
      legacyToken: 'test',
      emailConfirmed: true,
      success: true,
      legacyUserData: UserDataModel(userLevel: 'pro', expiration: expiration),
    ),
  );

  @override
  Future<Either<Failure, UserResponseModel>> fetchUserData() => getUserData();
}

class _Receipt extends Fake implements PurchaseDetails {
  _Receipt(this.status);

  @override
  final PurchaseStatus status;
}

class _Router extends AppRouter {
  final pushed = <PageRouteInfo>[];

  @override
  Future<T?> push<T extends Object?>(
    PageRouteInfo route, {
    OnNavigationFailure? onFailure,
  }) async {
    pushed.add(route);
    return null;
  }
}

/// A store with nothing to sell; the screen never asks it for a restore.
class _Store extends Fake implements InAppPurchase {
  @override
  Future<bool> isAvailable() async => true;
}

class _DelayedRestore extends AppPurchase {
  _DelayedRestore() : super(inAppPurchase: _Store(), canUseBilling: () => true);

  late PaymentErrorCallback reportError;

  @override
  Future<void> restorePurchases({
    required RestoreCallback onRestore,
    required PaymentErrorCallback onError,
  }) async {
    reportError = onError;
  }
}

class _Plans extends PlansNotifier {
  _Plans(this.data);

  @override
  bool commitmentSelected = false;

  final PlansData data;

  @override
  Future<PlansData> build() async => data;

  @override
  Future<PlansData> fetchPlans({bool fromBackground = false}) async => data;
}

class _PlansDown extends PlansNotifier {
  @override
  Future<PlansData> build() async => throw StateError('plans down');
}

/// A referral code applied from the test, as the dialog's flow would.
class _Referral extends ReferralNotifier {
  void apply([ReferralType type = ReferralType.referral]) =>
      state = ReferralAttachV2Response(
        plansData: null,
        code: 'TEST',
        discountPct: 10,
        type: type,
      );
}

/// Plans that load at once; a retry publishes the states the real fetch
/// does (a plain loading state, then data or an error), ending the way the
/// test says.
class _PlansRefetch extends PlansNotifier {
  _PlansRefetch(this.data);

  final PlansData data;

  @override
  Future<PlansData> build() async => data;

  @override
  Future<void> retryFetchPlans() async {
    state = const AsyncLoading();
  }

  void arrive() => state = AsyncData(data);

  void fail() =>
      state = AsyncError(StateError('plans down'), StackTrace.current);
}

/// Plans that arrive when the test says so.
class _PlansLater extends PlansNotifier {
  _PlansLater(this.data);

  final PlansData data;
  final arrived = Completer<void>();

  @override
  Future<PlansData> build() async {
    await arrived.future;
    return data;
  }
}

class _Country extends CountryCodeNotifier {
  @override
  String build() => 'US';
}

Plan _plan(String id, {bool bestValue = false}) => Plan(
  id: id,
  description: id,
  usdPrice: 4800,
  price: const {'usd': 4800},
  expectedMonthlyPrice: const {'usd': 400},
  bestValue: bestValue,
);

void main() {
  setUp(() {
    PlatformUtils.isTv = true;
    sl.registerSingleton<AppPurchase>(
      AppPurchase(inAppPurchase: _Store(), canUseBilling: () => false),
    );
  });
  tearDown(() {
    PlatformUtils.isTv = false;
    sl.unregister<AppPurchase>();
  });

  final data = PlansData(
    providers: Providers(android: [], desktop: []),
    plans: [_plan('1m'), _plan('1y'), _plan('2y', bestValue: true)],
  );

  Future<_Plans> pumpPlans(
    WidgetTester tester, {
    bool billing = false,
    _Checkout? checkout,
    bool loggedIn = false,
    bool down = false,
    _PlansLater? later,
    _PlansRefetch? refetch,
    PlansData? plansData,
    bool rtl = false,
    bool oneToOne = false,
    bool pushed = false,
    String source = 'unknown',
    VPNStatus vpn = VPNStatus.disconnected,
    Size physicalSize = const Size(1920, 1080),
    double devicePixelRatio = 2,
  }) async {
    tester.view.physicalSize = physicalSize;
    tester.view.devicePixelRatio = devicePixelRatio;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    if (billing) {
      // Store billing available, the condition under which the phone's menu
      // offers Restore Purchase.
      sl.unregister<AppPurchase>();
      sl.registerSingleton<AppPurchase>(
        AppPurchase(inAppPurchase: _Store(), canUseBilling: () => true),
      );
    }
    final plans = _Plans(plansData ?? data);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          if (checkout != null) ...[
            lanternServiceProvider.overrideWithValue(checkout),
            appSettingProvider.overrideWithValue(
              AppSetting(userLoggedIn: loggedIn),
            ),
          ],
          if (down)
            plansProvider.overrideWith(_PlansDown.new)
          else if (later != null)
            plansProvider.overrideWith(() => later)
          else if (refetch != null)
            plansProvider.overrideWith(() => refetch)
          else
            plansProvider.overrideWith(() => plans),
          countryCodeProvider.overrideWith(_Country.new),
          referralProvider.overrideWith(_Referral.new),
          vpnProvider.overrideWithValue(vpn),
        ],
        child: ScreenUtilInit(
          // A TV lays out 1:1 (designSizeFor); the reference size scales
          // the other tests the way they were written.
          designSize: oneToOne
              ? physicalSize / devicePixelRatio
              : const Size(960, 540),
          child: MaterialApp(
            theme: AppTheme.darkTheme(),
            // The app hosts the loading overlay above its routes.
            builder: (context, child) => LoaderOverlay(
              child: rtl
                  ? Directionality(
                      textDirection: TextDirection.rtl,
                      child: child!,
                    )
                  : child!,
            ),
            home: pushed
                ? const Scaffold(body: SizedBox())
                : plans_screen.Plans(checkoutSource: source),
          ),
        ),
      ),
    );
    if (pushed) {
      tester
          .state<NavigatorState>(find.byType(Navigator))
          .push(
            MaterialPageRoute<void>(
              builder: (_) => plans_screen.Plans(checkoutSource: source),
            ),
          );
    }
    // While the plans are still to come the spinner never settles.
    if (later != null) {
      await tester.pump();
      await tester.pump();
    } else {
      await tester.pumpAndSettle();
    }
    return plans;
  }

  String? focusedPlan() => FocusManager.instance.primaryFocus?.context
      ?.findAncestorWidgetOfExactType<PlanItem>()
      ?.plan
      .id;

  Key? focusedLink() => FocusManager.instance.primaryFocus?.context
      ?.findAncestorWidgetOfExactType<AppTextButton>()
      ?.key;

  bool selected(WidgetTester tester, String id) =>
      tester.widget<PlanItem>(find.byKey(Key('plans.item.$id'))).planSelected;

  _Events captureEvents() {
    final events = _Events();
    Telemetry.init(events);
    addTearDown(Telemetry.reset);
    return events;
  }

  Future<NavigatorState> pushPlans(WidgetTester tester, String source) async {
    final nav = tester.state<NavigatorState>(find.byType(Navigator));
    nav.push(
      MaterialPageRoute<void>(
        builder: (_) => plans_screen.Plans(checkoutSource: source),
      ),
    );
    await tester.pumpAndSettle();
    return nav;
  }

  for (final (message, stage) in [
    (AppPurchase.purchasePending, 'store'),
    (AppPurchase.verificationPending, 'verification'),
  ]) {
    testWidgets('closing during $stage does not report abandonment', (
      tester,
    ) async {
      final events = captureEvents();
      await pumpPlans(tester, pushed: true);
      final payment = CheckoutPayment(
        CheckoutFunnel.current,
        provider: 'play_store',
      )..markPending();
      payment.storeError(message);
      payment.storeError(message);
      tester.state<NavigatorState>(find.byType(Navigator)).pop();
      await tester.pumpAndSettle();
      expect(events.sent.map((event) => event.$1), [
        'checkout.opened',
        'checkout.payment_started',
      ]);
    });
  }

  testWidgets('an unobserved Linux window is still pending when Plans closes', (
    tester,
  ) async {
    final events = captureEvents();
    await pumpPlans(tester, pushed: true);
    final payment = CheckoutPayment(CheckoutFunnel.current, provider: 'stripe')
      ..markPending();
    final outcome = checkoutConfirmationEvent(
      confirmed: false,
      unconfirmedClose: true,
      observesWindowClose: false,
    );
    if (outcome != null) payment.finish(outcome);
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pumpAndSettle();
    expect(events.sent.map((event) => event.$1), [
      'checkout.opened',
      'checkout.payment_started',
    ]);
  });

  // The host platform routes taps to web checkout. Exercise the store path directly.
  Future<void> startStoreCheckout(
    WidgetTester tester, {
    String plan = '1y',
  }) async {
    final dynamic screen = tester.state(find.byType(plans_screen.Plans));
    await screen.startInAppPurchaseFlow(_plan(plan));
  }

  testWidgets('a rejected retry keeps signup with the pending purchase', (
    tester,
  ) async {
    final router = _Router();
    sl.registerSingleton<AppRouter>(router);
    addTearDown(() => sl.unregister<AppRouter>());
    final store = _Checkout();
    await pumpPlans(tester, checkout: store);
    await startStoreCheckout(tester);
    store.reportError(AppPurchase.purchasePending);
    await tester.pump();
    await startStoreCheckout(tester);

    store.complete!(_Receipt(PurchaseStatus.purchased));
    await tester.pump();
    expect(router.pushed.single, isA<AddEmail>());
    final ctx = tester.element(find.byType(plans_screen.Plans));
    expect(ProviderScope.containerOf(ctx).read(paymentSessionProvider), isTrue);
  });

  testWidgets('a late cancellation cannot dismiss a newer store launch', (
    tester,
  ) async {
    final store = _Checkout();
    await pumpPlans(tester, checkout: store);
    final ctx = tester.element(find.byType(plans_screen.Plans));
    await startStoreCheckout(tester);
    store.reportError(AppPurchase.purchasePending);
    store.retry = Completer<bool>();
    final retry = startStoreCheckout(tester);

    store.reportError(AppPurchase.purchaseCanceled);
    await tester.pump();
    expect(ctx.loaderOverlay.visible, isTrue);
    expect(ProviderScope.containerOf(ctx).read(paymentSessionProvider), isTrue);

    store.retry!.complete(true);
    await retry;
    store.reportError(AppPurchase.purchaseCanceled);
    expect(ctx.loaderOverlay.visible, isFalse);
  });

  for (final accepted in [true, false]) {
    testWidgets(
      'background verification during a ${accepted ? 'successful' : 'rejected'} retry',
      (tester) async {
        final router = _Router();
        sl.registerSingleton<AppRouter>(router);
        addTearDown(() => sl.unregister<AppRouter>());
        final events = captureEvents();
        final store = _Checkout();
        await pumpPlans(tester, checkout: store);
        await startStoreCheckout(tester);
        store.reportError(AppPurchase.verificationPending);
        store.retry = Completer<bool>();
        final retry = startStoreCheckout(tester);

        store.complete!(_Receipt(PurchaseStatus.restored));
        await tester.pump();
        expect(router.pushed, isEmpty);
        expect(events.sent.last.$1, 'checkout.completed');

        store.retry!.complete(accepted);
        await retry;
        await tester.pump();
        if (accepted) {
          expect(router.pushed, isEmpty);
          store.reportError(AppPurchase.purchaseCanceled);
          await tester.pump();
        }
        expect(router.pushed.single, isA<AddEmail>());
      },
    );
  }

  for (final cancelled in [true, false]) {
    testWidgets(
      'verification after a retry ${cancelled ? 'cancels' : 'succeeds'} signs up once',
      (tester) async {
        final router = _Router();
        sl.registerSingleton<AppRouter>(router);
        addTearDown(() => sl.unregister<AppRouter>());
        final store = _Checkout();
        await pumpPlans(tester, checkout: store);
        await startStoreCheckout(tester);
        final first = store.complete!;
        store.reportError(AppPurchase.verificationPending);
        store.retry = Completer<bool>()..complete(true);
        await startStoreCheckout(tester);
        if (cancelled) {
          store.reportError(AppPurchase.purchaseCanceled);
        } else {
          store.complete!(_Receipt(PurchaseStatus.purchased));
        }
        await tester.pump();
        expect(router.pushed, hasLength(cancelled ? 0 : 1));
        first(_Receipt(PurchaseStatus.purchased));
        await tester.pump();
        expect(router.pushed.single, isA<AddEmail>());
      },
    );
  }

  testWidgets(
    'a paid checkout resumes signup when the retry exhausts verification',
    (tester) async {
      final router = _Router();
      sl.registerSingleton<AppRouter>(router);
      addTearDown(() => sl.unregister<AppRouter>());
      final store = _Checkout();
      await pumpPlans(tester, checkout: store);
      await startStoreCheckout(tester);
      final first = store.complete!;
      store.reportError(AppPurchase.purchasePending);

      store.retry = Completer<bool>()..complete(true);
      await startStoreCheckout(tester, plan: '1m');
      store.reportError(AppPurchase.verificationPending);
      first(_Receipt(PurchaseStatus.purchased));
      await tester.pump();
      expect(router.pushed, isEmpty);

      store.reportError(AppPurchase.verificationExhausted);
      await tester.pump();
      expect(router.pushed.single, isA<AddEmail>());
      final ctx = tester.element(find.byType(plans_screen.Plans));
      expect(ctx.loaderOverlay.visible, isFalse);
      expect(
        ProviderScope.containerOf(ctx).read(paymentSessionProvider),
        isTrue,
      );
    },
  );

  testWidgets('renewal keeps the billing choice made before the account read', (
    tester,
  ) async {
    final store = _Checkout();
    final plans = await pumpPlans(tester, checkout: store, loggedIn: true);
    plans.commitmentSelected = true;
    final renewal = startStoreCheckout(tester);
    plans.commitmentSelected = false;
    await renewal;

    expect(store.requestedCommitment, isTrue);
  });

  testWidgets('a rejected retry publishes the original confirmed renewal', (
    tester,
  ) async {
    final store = _Checkout();
    await pumpPlans(tester, checkout: store, loggedIn: true);
    final ctx = tester.element(find.byType(plans_screen.Plans));
    final container = ProviderScope.containerOf(ctx);
    await startStoreCheckout(tester);
    store.reportError(AppPurchase.verificationPending);
    store.retry = Completer<bool>();
    final retry = startStoreCheckout(tester);
    await tester.pump();

    store.expiration++;
    store.complete!(_Receipt(PurchaseStatus.purchased));
    await tester.pump(const Duration(seconds: 1));
    expect(container.read(homeProvider).value!.legacyUserData.expiration, 100);
    store.retry!.complete(false);
    await retry;
    await tester.pump();
    expect(container.read(homeProvider).value!.legacyUserData.expiration, 101);
  });

  testWidgets(
    'store renewal waits for the existing Pro expiration to advance',
    (tester) async {
      final events = captureEvents();
      final store = _Checkout();
      await pumpPlans(tester, checkout: store, loggedIn: true);
      await startStoreCheckout(tester);
      store.reportError(AppPurchase.purchasePending);
      await tester.pumpWidget(const SizedBox());

      store.complete!(_Receipt(PurchaseStatus.purchased));
      await tester.pump(const Duration(seconds: 1));
      expect(events.sent.last.$1, 'checkout.store_purchase_completed');
      store.expiration++;
      await tester.pump(const Duration(seconds: 2));
      expect(events.sent.last.$1, 'checkout.completed');
    },
  );

  testWidgets('a rejected retry leaves the earlier payment pending', (
    tester,
  ) async {
    final events = captureEvents();
    await pumpPlans(tester, pushed: true, source: 'go_pro');
    final visit = CheckoutFunnel.current!;
    final first = CheckoutPayment(visit, provider: 'play_store', plan: '1y')
      ..markPending();
    first.storeError(AppPurchase.verificationPending);
    final retry = CheckoutPayment(visit, provider: 'play_store', plan: '1m')
      ..markPending();
    retry.failed('start_error');
    retry.storeError(AppPurchase.purchaseCanceled);
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pumpAndSettle();

    await first.storePurchased();
    await first.storePurchased();
    expect(events.sent.map((event) => event.$1), [
      'checkout.opened',
      'checkout.payment_started',
      'checkout.payment_started',
      'checkout.payment_failed',
      'checkout.store_purchase_completed',
      'checkout.completed',
    ]);
    expect(events.sent.last.$2['payment.plan'], '1y');
    expect(events.sent.last.$2['checkout.source'], 'go_pro');
  });

  testWidgets('a renewal still confirms after Plans is disposed', (
    tester,
  ) async {
    final events = captureEvents();
    await pumpPlans(tester, pushed: true);
    final payment = CheckoutPayment(
      CheckoutFunnel.current,
      provider: 'app_store',
    )..markPending();
    final entitlement = Completer<bool>();
    final confirmed = payment.storePurchased(confirm: () => entitlement.future);
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pumpAndSettle();
    entitlement.complete(true);
    expect(await confirmed, isTrue);
    expect(events.sent.map((event) => event.$1), [
      'checkout.opened',
      'checkout.payment_started',
      'checkout.store_purchase_completed',
      'checkout.completed',
    ]);
  });

  for (final error in [AppPurchase.purchaseCanceled, 'rejected']) {
    testWidgets('a settled store attempt allows an exit after $error', (
      tester,
    ) async {
      final events = captureEvents();
      await pumpPlans(tester, pushed: true);
      final payment = CheckoutPayment(
        CheckoutFunnel.current,
        provider: 'app_store',
      )..markPending();
      payment.storeError(error);
      tester.state<NavigatorState>(find.byType(Navigator)).pop();
      await tester.pumpAndSettle();
      expect(events.sent.last.$1, 'checkout.exited');
      expect(
        events.sent.last.$2['time_in_flow'],
        isIn(['<10s', '10-59s', '1-4m', '5m+']),
      );
    });
  }

  testWidgets(
    'nested Plans own their context and restore the outer visit when popped',
    (tester) async {
      final events = captureEvents();
      await pumpPlans(
        tester,
        pushed: true,
        source: 'go_pro',
        vpn: VPNStatus.connected,
      );
      final outer = CheckoutFunnel.current!;
      expect(events.sent.first.$1, 'checkout.opened');
      expect(events.sent.first.$2['vpn.state'], 'connected');
      expect(events.sent.first.$2['checkout.source'], 'go_pro');
      outer.remember({'plan': 'outer-plan'});

      final nav = await pushPlans(tester, 'referral_link');
      final inner = CheckoutFunnel.current!;
      expect(inner, isNot(same(outer)));
      expect(events.sent.last.$2['checkout.source'], 'referral_link');
      expect(events.sent.last.$2, isNot(contains('payment.plan')));
      outer.track(CheckoutEvent.paymentStarted, {'plan': null});
      expect(events.sent.last.$2['checkout.source'], 'go_pro');
      expect(events.sent.last.$2['payment.plan'], 'outer-plan');

      final payment = CheckoutPayment(inner, provider: 'play_store')
        ..markPending();
      nav.pop();
      await tester.pumpAndSettle();
      expect(CheckoutFunnel.current, same(outer));
      expect(events.sent.last.$1, 'checkout.payment_started');
      expect(events.sent.last.$2['checkout.source'], 'referral_link');
      // A pending payment may settle after its route exits. The visit is frozen.
      inner.remember({'plan': 'late-plan'});
      payment.failed('store_error');
      expect(events.sent.last.$1, 'checkout.payment_failed');
      expect(events.sent.last.$2['checkout.source'], 'referral_link');
      expect(events.sent.last.$2['error.type'], 'store_error');
      expect(events.sent.last.$2, isNot(contains('payment.plan')));
      final before = events.sent.length;
      inner.closed();
      outer.finished();
      nav.pop();
      await tester.pumpAndSettle();
      expect(events.sent, hasLength(before));
      expect(CheckoutFunnel.current, isNull);
    },
  );

  testWidgets(
    'removing an affiliate clears the visit promo and an older route can close first',
    (tester) async {
      final events = captureEvents();
      await pumpPlans(tester, pushed: true, source: 'settings');
      final ctx = tester.element(find.byType(plans_screen.Plans));
      final outerRoute = ModalRoute.of(ctx)!;
      final outer = CheckoutFunnel.current!;
      final referral = ProviderScope.containerOf(
        ctx,
      ).read(referralProvider.notifier) as _Referral;
      referral.apply(ReferralType.affiliate);
      await tester.pumpAndSettle();
      outer.track(CheckoutEvent.planSelected);
      expect(events.sent.last.$2['checkout.promo'], 'affiliate');
      tester.widget<Chip>(find.byType(Chip)).onDeleted!();
      outer.track(CheckoutEvent.paymentStarted);
      expect(events.sent.last.$2['checkout.promo'], 'none');

      final nav = await pushPlans(tester, 'inner');
      final inner = CheckoutFunnel.current!;
      nav.removeRoute(outerRoute);
      await tester.pumpAndSettle();
      expect(events.sent.last.$1, 'checkout.exited');
      expect(events.sent.last.$2['checkout.source'], 'settings');
      expect(CheckoutFunnel.current, same(inner));
      nav.pop();
      await tester.pumpAndSettle();
      expect(events.sent.last.$2['checkout.source'], 'inner');
      expect(CheckoutFunnel.current, isNull);
    },
  );

  testWidgets('a covered restore leaves the current screen and loader alone', (
    tester,
  ) async {
    final events = captureEvents();
    final store = _DelayedRestore();
    await sl.unregister<AppPurchase>();
    sl.registerSingleton<AppPurchase>(store);
    await pumpPlans(tester, pushed: true, source: 'go_pro');
    final plans = find.byType(plans_screen.Plans);
    final original = tester.state<RestorePurchaseMixin<plans_screen.Plans>>(
      plans,
    );
    await original.restorePurchaseFlow();
    tester.element(plans).hideLoadingDialog();
    await tester.pumpAndSettle();

    final nav = await pushPlans(tester, 'referral_link');
    final current = tester.element(plans);
    current.showLoadingDialog();
    store.reportError('No previous purchases found to restore.');
    await tester.pump();
    expect(original.mounted, isTrue);
    expect(ModalRoute.of(current)?.isCurrent, isTrue);
    expect(current.loaderOverlay.visible, isTrue);
    expect(events.sent.last.$2['checkout.source'], 'go_pro');
    current.hideLoadingDialog();
    nav.pop();
    await tester.pumpAndSettle();
  });

  testWidgets('a late restore outcome belongs to the popped Plans route', (
    tester,
  ) async {
    final events = captureEvents();
    final store = _DelayedRestore();
    await sl.unregister<AppPurchase>();
    sl.registerSingleton<AppPurchase>(store);
    await pumpPlans(tester, pushed: true, source: 'go_pro');

    final plans = find.byType(plans_screen.Plans);
    final state = tester.state<RestorePurchaseMixin<plans_screen.Plans>>(plans);
    await state.restorePurchaseFlow();
    await tester.pump();
    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(state.mounted, isFalse);
    expect(events.sent.last.$1, 'checkout.exited');

    final nav = await pushPlans(tester, 'referral_link');
    final current = CheckoutFunnel.current;
    expect(events.sent.last.$2['checkout.source'], 'referral_link');

    store.reportError('No previous purchases found to restore.');
    await tester.pump();
    expect(events.sent.last.$1, 'checkout.restore_finished');
    expect(events.sent.last.$2['outcome'], 'nothing_found');
    expect(events.sent.last.$2['checkout.source'], 'go_pro');
    expect(CheckoutFunnel.current, same(current));
    expect(tester.takeException(), isNull);
    nav.pop();
    await tester.pumpAndSettle();
    expect(events.sent.last.$1, 'checkout.exited');
    expect(events.sent.last.$2['checkout.source'], 'referral_link');
  });

  test('checkout durations use bounded intervals', () {
    const seconds = [0, 9, 10, 59, 60, 299, 300, 3600];
    expect(seconds.map((s) => checkoutDurationBucket(Duration(seconds: s))), [
      '<10s',
      '<10s',
      '10-59s',
      '10-59s',
      '1-4m',
      '1-4m',
      '5m+',
      '5m+',
    ]);
  });

  testWidgets('fills the TV screen with the close, plans, button and links', (
    tester,
  ) async {
    await pumpPlans(tester);
    expect(find.byKey(const Key('plans.close')), findsOneWidget);
    expect(find.byKey(const Key('plans.cta')), findsOneWidget);
    expect(find.byKey(const Key('plans.promo_code')), findsOneWidget);
    expect(find.byKey(const Key('plans.license')), findsOneWidget);
    expect(find.byIcon(Icons.more_vert), findsNothing, reason: 'no ⋮ on TV');
    // The close glyph sits on the safe margin's corner.
    final close = tester.getCenter(find.byIcon(Icons.close));
    expect(close, const Offset(tvSafeMarginH + 12, tvSafeMarginV + 12));
    expect(tester.takeException(), isNull, reason: 'nothing overflows');
  });

  testWidgets('no Restore Purchase link on TV, with store billing or without', (
    tester,
  ) async {
    await pumpPlans(tester, billing: true);
    expect(sl<AppPurchase>().isStoreBillingAvailable, isTrue);
    expect(find.byKey(const Key('plans.restore')), findsNothing);
    expect(find.text('restore_purchase'.i18n), findsNothing);
    expect(find.byKey(const Key('plans.promo_code')), findsOneWidget);
    expect(find.byKey(const Key('plans.license')), findsOneWidget);
  });

  testWidgets('the best-value plan is preselected and the button has focus', (
    tester,
  ) async {
    final plans = await pumpPlans(tester);
    expect(selected(tester, '2y'), isTrue);
    expect(plans.currentSelectedPlan?.id, '2y');
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'plans.cta');
  });

  testWidgets('Up reaches the plans, OK selects one without leaving', (
    tester,
  ) async {
    final plans = await pumpPlans(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(focusedPlan(), isNotNull, reason: 'the plan above the button');

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    final above = focusedPlan()!;
    expect(above, isNot('2y'));

    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(selected(tester, above), isTrue);
    expect(selected(tester, '2y'), isFalse);
    expect(plans.currentSelectedPlan?.id, above);
    expect(
      find.byType(plans_screen.Plans),
      findsOneWidget,
      reason: 'still on the screen',
    );
    expect(find.byType(Dialog), findsNothing);
  });

  testWidgets('the Best Value badge sits within its card', (tester) async {
    await pumpPlans(tester);
    final card = tester.getRect(find.byKey(const Key('plans.item.2y')));
    // Every card builds its badge text; only the best-value card shows it.
    final badge = tester.getRect(
      find
          .descendant(
            of: find.byKey(const Key('plans.item.2y')),
            matching: find.text('best_value'.i18n),
          )
          .first,
    );
    expect(badge.left, greaterThanOrEqualTo(card.left));
    expect(badge.right, lessThanOrEqualTo(card.right));
  });

  testWidgets('OK on the promo link opens the code dialog', (tester) async {
    await pumpPlans(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(focusedLink(), const Key('plans.promo_code'));
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget, reason: 'the code entry');
  });

  testWidgets('an on-screen keyboard does not reflow the screen', (
    tester,
  ) async {
    tester.view.viewInsets = const FakeViewPadding(bottom: 600);
    addTearDown(tester.view.resetViewInsets);
    await pumpPlans(tester);
    expect(tester.takeException(), isNull);
    expect(find.byKey(const Key('plans.cta')), findsOneWidget);
  });

  testWidgets('when the plans fail to load, Retry has focus', (tester) async {
    await pumpPlans(tester, down: true);
    expect(find.byKey(const Key('plans.retry')), findsOneWidget);
    expect(
      FocusManager.instance.primaryFocus?.context
          ?.findAncestorWidgetOfExactType<PrimaryButton>()
          ?.buttonKey,
      const Key('plans.retry'),
    );
  });

  testWidgets('the close button is not clipped by the safe margin', (
    tester,
  ) async {
    await pumpPlans(tester);
    final stack = tester.widget<Stack>(
      find
          .ancestor(
            of: find.byKey(const Key('plans.close')),
            matching: find.byType(Stack),
          )
          .first,
    );
    expect(stack.clipBehavior, Clip.none);
  });

  testWidgets('while a checkout shows the loading overlay the controls and '
      'Back wait, then work again', (tester) async {
    await pumpPlans(tester, pushed: true);
    await tester.pumpAndSettle();
    final ctx = tester.element(find.byKey(const Key('plans.cta')));
    ctx.loaderOverlay.show();
    await tester.pump();
    // The button, Back, Close, the promo link: nothing moves while it is up.
    // Without its guard, Select on the button starts the purchase flow,
    // which reads account providers this test does not host (an exception
    // the tester would report).
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.byType(plans_screen.Plans), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.byType(plans_screen.Plans), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(focusedLink(), const Key('plans.promo_code'));
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pump();
    expect(find.byType(TextField), findsNothing, reason: 'no promo dialog');
    // The license link (below the promo link in the test font), whose screen
    // would replace Plans through the app router this test does not host.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump(const Duration(milliseconds: 300));
    expect(focusedLink(), const Key('plans.license'));
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.byType(plans_screen.Plans), findsOneWidget);
    // The checkout ends (every end hides the overlay): Back leaves.
    ctx.loaderOverlay.hide();
    await tester.pump();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(plans_screen.Plans), findsNothing);
  });

  testWidgets('a second Back or Close leaves a checkout that never settles, '
      'taking the overlay down', (tester) async {
    await pumpPlans(tester, pushed: true);
    await tester.pumpAndSettle();
    final ctx = tester.element(find.byKey(const Key('plans.cta')));
    final overlay = ctx.loaderOverlay;
    overlay.show();
    await tester.pump();
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.byType(plans_screen.Plans), findsOneWidget);
    // Close through its handler: a tap would stop at the overlay's barrier,
    // which keys do not.
    tester
        .widget<IconButton>(find.byKey(const Key('plans.close')))
        .onPressed!();
    await tester.pumpAndSettle();
    expect(find.byType(plans_screen.Plans), findsNothing);
    expect(overlay.visible, isFalse);
  });

  testWidgets('a control that leaves the screen with focus hands it back to '
      'the state\'s target', (tester) async {
    // The promo link holds the loading-time focus and is the only control
    // that ever had it, so Flutter has no earlier control to fall back to
    // when an applied referral code removes it. The code is applied from
    // the test the way the dialog's submit does once it has closed.
    final later = _PlansLater(data);
    await pumpPlans(tester, later: later);
    expect(focusedLink(), const Key('plans.promo_code'));
    final container = ProviderScope.containerOf(
      tester.element(find.byKey(const Key('plans.promo_code'))),
    );
    (container.read(referralProvider.notifier) as _Referral).apply();
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const Key('plans.promo_code')), findsNothing);
    expect(
      focusedLink(),
      const Key('plans.license'),
      reason: 'the first link left, while the cards still load',
    );
    later.arrived.complete();
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'plans.cta');
  });

  testWidgets('idle, Close leaves Plans for the route below', (tester) async {
    await pumpPlans(tester, pushed: true);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('plans.close')));
    await tester.pumpAndSettle();
    expect(find.byType(plans_screen.Plans), findsNothing);
  });

  testWidgets('a narrower, shorter TV keeps the focused control in view', (
    tester,
  ) async {
    // 1280x600 at 1.5x: 853x400dp, laid out 1:1 as a TV is; four plans so
    // neither column fits.
    final four = PlansData(
      providers: Providers(android: [], desktop: []),
      plans: [
        _plan('1m'),
        _plan('6m'),
        _plan('1y'),
        _plan('2y', bestValue: true),
      ],
    );
    await pumpPlans(
      tester,
      plansData: four,
      physicalSize: const Size(1280, 600),
      devicePixelRatio: 1.5,
      oneToOne: true,
    );
    expect(tester.takeException(), isNull);
    // The right column's own scroll viewport, not the screen.
    final viewport = tester.getRect(
      find
          .ancestor(
            of: find.byKey(const Key('plans.cta')),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    bool visible(Finder f) {
      // The visible part: a button's outer rect carries its tap-target
      // padding, and a card's its badge room, neither of which draws the
      // control.
      final ink = find.descendant(of: f, matching: find.byType(InkWell));
      final card = find.descendant(of: f, matching: find.byType(AppFocusable));
      final r = tester.getRect(
        ink.evaluate().isNotEmpty
            ? ink.first
            : card.evaluate().isNotEmpty
            ? card.first
            : f,
      );
      return r.left >= viewport.left - 0.5 &&
          r.top >= viewport.top - 0.5 &&
          r.right <= viewport.right + 0.5 &&
          r.bottom <= viewport.bottom + 0.5;
    }

    expect(
      visible(find.byKey(const Key('plans.cta'))),
      isTrue,
      reason: 'the button is revealed on initial focus',
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(
      visible(find.byKey(const Key('plans.promo_code'))),
      isTrue,
      reason: 'the link is revealed on Down',
    );
    for (var i = 0; i < 5; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
    }
    expect(
      visible(find.byKey(const Key('plans.item.1m'))),
      isTrue,
      reason: 'the first card is revealed on Up',
    );
  });

  testWidgets('a refetch that keeps the old plans disables the button and '
      'hands focus back when the cards return', (tester) async {
    final refetch = _PlansRefetch(data);
    await pumpPlans(tester, refetch: refetch);
    Key? focusedButton() => FocusManager.instance.primaryFocus?.context
        ?.findAncestorWidgetOfExactType<PrimaryButton>()
        ?.buttonKey;
    expect(focusedButton(), const Key('plans.cta'));
    await refetch.retryFetchPlans();
    await tester.pump();
    await tester.pump();
    expect(
      tester.widget<ElevatedButton>(find.byKey(const Key('plans.cta'))).enabled,
      isFalse,
      reason: 'the cards are reloading',
    );
    expect(focusedLink(), const Key('plans.promo_code'));
    refetch.arrive();
    await tester.pumpAndSettle();
    expect(
      tester.widget<ElevatedButton>(find.byKey(const Key('plans.cta'))).enabled,
      isTrue,
    );
    expect(focusedButton(), const Key('plans.cta'));
  });

  testWidgets('a retry that fails again puts focus back on Retry', (
    tester,
  ) async {
    final refetch = _PlansRefetch(data);
    await pumpPlans(tester, refetch: refetch);
    refetch.fail();
    await tester.pumpAndSettle();
    Key? focusedButton() => FocusManager.instance.primaryFocus?.context
        ?.findAncestorWidgetOfExactType<PrimaryButton>()
        ?.buttonKey;
    expect(focusedButton(), const Key('plans.retry'));
    await refetch.retryFetchPlans();
    await tester.pump();
    await tester.pump();
    expect(focusedLink(), const Key('plans.promo_code'), reason: 'reloading');
    refetch.fail();
    await tester.pumpAndSettle();
    expect(focusedButton(), const Key('plans.retry'));
  });

  testWidgets('a viewer who left the placed control and came back keeps it', (
    tester,
  ) async {
    final later = _PlansLater(data);
    await pumpPlans(tester, later: later);
    expect(focusedLink(), const Key('plans.promo_code'), reason: 'placed');
    // Away to the license link and back to the promo link.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump(const Duration(milliseconds: 300));
    expect(focusedLink(), const Key('plans.license'));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump(const Duration(milliseconds: 300));
    expect(focusedLink(), const Key('plans.promo_code'));
    later.arrived.complete();
    await tester.pumpAndSettle();
    expect(
      focusedLink(),
      const Key('plans.promo_code'),
      reason: 'the viewer chose it, the button does not take it',
    );
  });

  testWidgets('the button waits for the cards and takes focus when they '
      'arrive', (tester) async {
    final later = _PlansLater(data);
    await pumpPlans(tester, later: later);
    expect(
      tester.widget<ElevatedButton>(find.byKey(const Key('plans.cta'))).enabled,
      isFalse,
      reason: 'nothing to buy yet',
    );
    expect(
      focusedLink(),
      const Key('plans.promo_code'),
      reason: 'the first link has focus while the cards load',
    );
    later.arrived.complete();
    await tester.pumpAndSettle();
    expect(
      tester.widget<ElevatedButton>(find.byKey(const Key('plans.cta'))).enabled,
      isTrue,
    );
    expect(
      FocusManager.instance.primaryFocus?.context
          ?.findAncestorWidgetOfExactType<PrimaryButton>()
          ?.buttonKey,
      const Key('plans.cta'),
    );
  });

  testWidgets('cards arriving after the viewer moved leave focus alone', (
    tester,
  ) async {
    final later = _PlansLater(data);
    await pumpPlans(tester, later: later);
    // Right, then Down: the test font is wide enough to wrap the links.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump(const Duration(milliseconds: 300));
    expect(focusedLink(), const Key('plans.license'), reason: 'moved');
    later.arrived.complete();
    await tester.pumpAndSettle();
    expect(focusedLink(), const Key('plans.license'));
  });

  testWidgets('cards arriving under the code dialog leave its focus alone', (
    tester,
  ) async {
    final later = _PlansLater(data);
    await pumpPlans(tester, later: later);
    expect(focusedLink(), const Key('plans.promo_code'));
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(TextField), findsOneWidget);
    later.arrived.complete();
    await tester.pumpAndSettle();
    expect(
      FocusManager.instance.primaryFocus?.context
          ?.findAncestorWidgetOfExactType<TextField>(),
      isNotNull,
      reason: 'the dialog keeps focus',
    );
  });

  testWidgets('a right-to-left locale keeps the benefits left and close '
      'top-left', (tester) async {
    await pumpPlans(tester, rtl: true);
    final close = tester.getTopLeft(find.byKey(const Key('plans.close')));
    final benefits = tester.getTopLeft(find.byType(FeatureList));
    final cta = tester.getTopLeft(find.byKey(const Key('plans.cta')));
    expect(close.dx, lessThan(benefits.dx + 1));
    expect(benefits.dx, lessThan(cta.dx));
  });

  testWidgets('Down from the button reaches the links', (tester) async {
    await pumpPlans(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(focusedLink(), const Key('plans.promo_code'));

    // The test font is wide enough to wrap the links onto two lines, so the
    // second link is to the right or below.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(focusedLink(), const Key('plans.license'));
  });
}
