import 'dart:ui' show SemanticsAction;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:lantern/core/models/user_message.dart';
import 'package:lantern/core/common/app_eum.dart';
import 'package:lantern/core/models/share_state.dart';
import 'package:lantern/features/action_mode/provider/share_notifier.dart';
import 'package:lantern/features/vpn/provider/vpn_notifier.dart';
import 'package:lantern/features/user_message/user_message_image_card.dart';
import 'package:lantern/features/user_message/user_message_action_dispatcher.dart';
import 'package:lantern/features/user_message/user_message_host.dart';
import 'package:lantern/lantern/lantern_service_notifier.dart';
import 'package:lantern/features/user_message/user_message_route_observer.dart';
import 'package:lantern/features/user_message/user_message_snackbar.dart';

import 'user_message_test_fakes.dart';

class _Actions {
  final urls = <Uri>[];
  int plans = 0;

  UserMessageActionDispatcher get dispatcher => UserMessageActionDispatcher(
    openHttpsUrl: (uri) async => urls.add(uri),
    openPlans: () async => plans++,
  );
}

Widget _harness({
  required FakeUserMessageService service,
  required UserMessageRouteObserver observer,
  required UserMessageActionDispatcher dispatcher,
  Widget? home,
  bool enabled = true,
  Locale locale = const Locale('en'),
  TextScaler textScaler = TextScaler.noScaling,
  bool accessibleNavigation = false,
  bool Function(BuildContext)? criticalOverlayVisible,
  DateTime Function()? now,
  ValueListenable<bool>? imageCardEligible,
  ValueListenable<bool>? enabledListenable,
  ValueListenable<bool>? hostMountedListenable,
  GlobalKey<ScaffoldMessengerState>? scaffoldMessengerKey,
}) {
  return ProviderScope(
    overrides: [lanternServiceProvider.overrideWithValue(service)],
    child: MaterialApp(
      scaffoldMessengerKey: scaffoldMessengerKey,
      locale: locale,
      supportedLocales: const [Locale('en'), Locale('ar')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      navigatorObservers: [observer],
      builder: (context, child) {
        final appChild = child ?? const SizedBox.shrink();
        Widget withMediaQuery(Widget content) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: textScaler,
            accessibleNavigation: accessibleNavigation,
          ),
          child: content,
        );

        Widget host(bool hostEnabled, bool cardEligible) => withMediaQuery(
          UserMessageHost(
            routeObserver: observer,
            actionDispatcher: dispatcher,
            enabled: hostEnabled,
            imageCardEligible: cardEligible,
            retryInterval: const Duration(milliseconds: 20),
            criticalOverlayVisible: criticalOverlayVisible ?? (_) => false,
            now: now,
            child: appChild,
          ),
        );

        Widget buildHost(bool hostEnabled) {
          if (imageCardEligible case final listenable?) {
            return ValueListenableBuilder<bool>(
              valueListenable: listenable,
              builder: (_, value, _) => host(hostEnabled, value),
            );
          }
          return host(hostEnabled, false);
        }

        Widget buildMountedHost(bool hostEnabled) {
          if (hostMountedListenable case final listenable?) {
            return ValueListenableBuilder<bool>(
              valueListenable: listenable,
              builder: (_, hostMounted, _) => hostMounted
                  ? buildHost(hostEnabled)
                  : withMediaQuery(appChild),
            );
          }
          return buildHost(hostEnabled);
        }

        if (enabledListenable case final listenable?) {
          return ValueListenableBuilder<bool>(
            valueListenable: listenable,
            builder: (_, hostEnabled, _) => buildMountedHost(hostEnabled),
          );
        }
        return buildMountedHost(enabled);
      },
      home: home ?? const Scaffold(body: Text('home')),
    ),
  );
}

Future<void> _pumpToSnackbar(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 20));
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  test(
    'only connected Action Mode participants are eligible for image cards',
    () {
      for (final status in VPNStatus.values) {
        for (final sharing in [false, true]) {
          final container = ProviderContainer(
            overrides: [
              vpnProvider.overrideWithValue(status),
              shareProvider.overrideWithValue(ShareState(active: sharing)),
            ],
          );
          addTearDown(container.dispose);
          expect(
            container.read(imageCardEligibleProvider),
            sharing && status == VPNStatus.connected,
          );
        }
      }
    },
  );

  testWidgets(
    'uses the snackbar when the app is not ready for the native card',
    (tester) async {
      final service = FakeUserMessageService()
        ..currentMessage = testUserMessage(
          card: testImageCard(),
          fallback: testUserMessage(
            displayId: 'other',
            body: 'A separate notice',
          ),
        );
      addTearDown(service.dispose);
      await tester.pumpWidget(
        _harness(
          service: service,
          observer: UserMessageRouteObserver(),
          dispatcher: _Actions().dispatcher,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('A separate notice'), findsOneWidget);
      expect(find.byType(UserMessageImageCard), findsNothing);
      expect(service.acknowledged, ['other']);
    },
  );

  testWidgets('an interrupted entrance does not consume the card', (
    tester,
  ) async {
    final eligible = ValueNotifier(true);
    addTearDown(eligible.dispose);
    final service = FakeUserMessageService()
      ..currentMessage = testUserMessage(card: testImageCard());
    addTearDown(service.dispose);
    await tester.pumpWidget(
      _harness(
        service: service,
        observer: UserMessageRouteObserver(),
        dispatcher: _Actions().dispatcher,
        imageCardEligible: eligible,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));
    expect(find.byType(UserMessageImageCard), findsOneWidget);
    expect(service.acknowledged, isEmpty);
    eligible.value = false;
    await tester.pumpAndSettle();
    expect(service.acknowledged, isEmpty);
    eligible.value = true;
    await tester.pumpAndSettle();
    expect(service.acknowledged, hasLength(1));
  });

  testWidgets('back during the opening animation dismisses the card once', (
    tester,
  ) async {
    final eligible = ValueNotifier(true);
    addTearDown(eligible.dispose);
    final service = FakeUserMessageService()
      ..currentMessage = testUserMessage(card: testImageCard());
    addTearDown(service.dispose);
    await tester.pumpWidget(
      _harness(
        service: service,
        observer: UserMessageRouteObserver(),
        dispatcher: _Actions().dispatcher,
        imageCardEligible: eligible,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    expect(find.byType(UserMessageImageCard), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(UserMessageImageCard), findsNothing);
    expect(service.acknowledged, hasLength(1));
  });

  testWidgets('reloads a card that became eligible during checkout', (
    tester,
  ) async {
    final enabled = ValueNotifier(false);
    final eligible = ValueNotifier(false);
    final service = FakeUserMessageService();
    addTearDown(enabled.dispose);
    addTearDown(eligible.dispose);
    addTearDown(service.dispose);
    await tester.pumpWidget(
      _harness(
        service: service,
        observer: UserMessageRouteObserver(),
        dispatcher: _Actions().dispatcher,
        enabledListenable: enabled,
        imageCardEligible: eligible,
      ),
    );
    await tester.pumpAndSettle();

    service.currentMessage = testUserMessage(card: testImageCard());
    eligible.value = true;
    await tester.pumpAndSettle();
    expect(find.byType(UserMessageImageCard), findsNothing);
    expect(service.acknowledged, isEmpty);

    enabled.value = true;
    await tester.pumpAndSettle();
    expect(find.byType(UserMessageImageCard), findsOneWidget);
    expect(service.acknowledged, ['campaign-1:generation-1']);
  });

  testWidgets(
    'waits for eligibility and dismisses the displayed card when it is lost',
    (tester) async {
      final eligible = ValueNotifier(false);
      addTearDown(eligible.dispose);
      final service = FakeUserMessageService()
        ..currentMessage = testUserMessage(card: testImageCard());
      addTearDown(service.dispose);
      await tester.pumpWidget(
        _harness(
          service: service,
          observer: UserMessageRouteObserver(),
          dispatcher: _Actions().dispatcher,
          imageCardEligible: eligible,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(UserMessageImageCard), findsNothing);
      expect(service.acknowledged, isEmpty);
      eligible.value = true;
      await tester.pumpAndSettle();
      expect(find.text('Weekly impact', findRichText: true), findsOneWidget);
      expect(find.byType(UserMessageSnackbar), findsNothing);
      expect(service.acknowledged, ['campaign-1:generation-1']);
      await tester.pump(const Duration(seconds: 15));
      expect(find.byType(UserMessageImageCard), findsOneWidget);
      eligible.value = false;
      await tester.pumpAndSettle();
      expect(find.byType(UserMessageImageCard), findsNothing);
      eligible.value = true;
      await tester.pumpAndSettle();
      expect(find.byType(UserMessageImageCard), findsNothing);
      expect(service.acknowledged, hasLength(1));
    },
  );

  testWidgets(
    'caps and crops the image, keeps the CTA visible, and dispatches it once',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 420);
      addTearDown(tester.view.reset);
      final actions = _Actions();
      final eligible = ValueNotifier(true);
      addTearDown(eligible.dispose);
      final service = FakeUserMessageService()
        ..currentMessage = testUserMessage(
          body: List.filled(45, 'Weekly update').join(' '),
          card: testImageCard(),
          buttonLabel: 'Learn more',
          action: const UserMessageAction(
            type: UserMessageActionType.openPlans,
          ),
        );
      addTearDown(service.dispose);
      await tester.pumpWidget(
        _harness(
          service: service,
          observer: UserMessageRouteObserver(),
          dispatcher: actions.dispatcher,
          imageCardEligible: eligible,
          textScaler: const TextScaler.linear(1.6),
        ),
      );
      await tester.pumpAndSettle();
      final sheet = find.byType(UserMessageImageCard);
      final image = find.descendant(of: sheet, matching: find.byType(Image));
      expect(tester.getSize(sheet).height, lessThanOrEqualTo(420 * .9));
      expect(tester.getSize(image), const Size(320, 168));
      expect(tester.widget<Image>(image).fit, BoxFit.cover);
      final cta = find.text('Learn more');
      final position = tester.getCenter(cta);
      await tester.drag(
        find.descendant(
          of: sheet,
          matching: find.byType(SingleChildScrollView),
        ),
        const Offset(0, -100),
      );
      await tester.pumpAndSettle();
      expect(tester.getCenter(cta), position);
      await tester.tap(cta);
      await tester.pumpAndSettle();
      expect(actions.plans, 1);
      expect(find.byType(UserMessageImageCard), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('ignores a card action if the clock passes expiry', (
    tester,
  ) async {
    final expiry = DateTime.now().toUtc().add(const Duration(minutes: 5));
    var now = expiry.subtract(const Duration(minutes: 1));
    final actions = _Actions();
    final eligible = ValueNotifier(true);
    addTearDown(eligible.dispose);
    final service = FakeUserMessageService()
      ..currentMessage = testUserMessage(
        expiresAt: expiry,
        card: testImageCard(),
        buttonLabel: 'Learn more',
        action: const UserMessageAction(type: UserMessageActionType.openPlans),
      );
    addTearDown(service.dispose);
    await tester.pumpWidget(
      _harness(
        service: service,
        observer: UserMessageRouteObserver(),
        dispatcher: actions.dispatcher,
        imageCardEligible: eligible,
        now: () => now,
      ),
    );
    await tester.pumpAndSettle();
    now = expiry;
    await tester.tap(find.text('Learn more'));
    await tester.pumpAndSettle();
    expect(actions.plans, 0);
    expect(find.byType(UserMessageImageCard), findsNothing);
  });

  testWidgets('the localized close button dismisses an actionless card', (
    tester,
  ) async {
    final eligible = ValueNotifier(true);
    addTearDown(eligible.dispose);
    final service = FakeUserMessageService()
      ..currentMessage = testUserMessage(card: testImageCard());
    addTearDown(service.dispose);
    await tester.pumpWidget(
      _harness(
        service: service,
        observer: UserMessageRouteObserver(),
        dispatcher: _Actions().dispatcher,
        locale: const Locale('ar'),
        imageCardEligible: eligible,
      ),
    );
    await tester.pumpAndSettle();
    final sheet = find.byType(UserMessageImageCard);
    final close = MaterialLocalizations.of(tester.element(sheet))
        .closeButtonTooltip;
    expect(
      find.descendant(of: sheet, matching: find.byType(FilledButton)),
      findsNothing,
    );
    await tester.tap(find.byTooltip(close));
    await tester.pumpAndSettle();
    expect(sheet, findsNothing);
    expect(service.acknowledged, hasLength(1));
  });

  testWidgets('closing the image card preserves a dialog opened above it', (
    tester,
  ) async {
    final eligible = ValueNotifier(true);
    addTearDown(eligible.dispose);
    final observer = UserMessageRouteObserver();
    final service = FakeUserMessageService()
      ..currentMessage = testUserMessage(card: testImageCard());
    addTearDown(service.dispose);
    await tester.pumpWidget(
      _harness(
        service: service,
        observer: observer,
        dispatcher: _Actions().dispatcher,
        imageCardEligible: eligible,
      ),
    );
    await tester.pumpAndSettle();
    final context = tester.element(find.byType(UserMessageImageCard));
    showDialog<void>(
      context: context,
      builder: (_) => const AlertDialog(title: Text('Account dialog')),
    );
    await tester.pumpAndSettle();
    expect(find.text('Account dialog'), findsOneWidget);
    expect(
      find.byType(UserMessageImageCard, skipOffstage: false),
      findsNothing,
    );
    expect(service.acknowledged, hasLength(1));
  });

  testWidgets(
    'presents plain text, dismiss action, and acknowledges on visible',
    (tester) async {
      final service = FakeUserMessageService()
        ..currentMessage = testUserMessage(body: 'Service announcement');
      addTearDown(service.dispose);
      final observer = UserMessageRouteObserver();

      await tester.pumpWidget(
        _harness(
          service: service,
          observer: observer,
          dispatcher: _Actions().dispatcher,
        ),
      );
      await _pumpToSnackbar(tester);

      expect(find.text('Service announcement'), findsOneWidget);
      expect(find.byKey(UserMessageSnackbar.bodyKey), findsOneWidget);
      expect(find.byKey(UserMessageSnackbar.closeKey), findsOneWidget);
      expect(service.acknowledged, ['campaign-1:generation-1']);
    },
  );

  testWidgets(
    'routes a validated CTA and exposes keyboard-focusable controls',
    (tester) async {
      final actions = _Actions();
      final service = FakeUserMessageService()
        ..currentMessage = testUserMessage(
          buttonLabel: 'Learn more',
          action: UserMessageAction(
            type: UserMessageActionType.openHttpsUrl,
            url: Uri.parse('https://chat.whatsapp.com/Abc123'),
          ),
        );
      addTearDown(service.dispose);

      await tester.pumpWidget(
        _harness(
          service: service,
          observer: UserMessageRouteObserver(),
          dispatcher: actions.dispatcher,
        ),
      );
      await _pumpToSnackbar(tester);

      final actionFinder = find.byKey(UserMessageSnackbar.actionKey);
      expect(actionFinder, findsOneWidget);
      expect(tester.widget(actionFinder), isA<TextButton>());
      expect(find.byKey(UserMessageSnackbar.closeKey), findsOneWidget);
      expect(actions.urls, isEmpty);
      await tester.tap(actionFinder);
      await tester.tap(actionFinder);
      await tester.pump();
      expect(actions.urls, [Uri.parse('https://chat.whatsapp.com/Abc123')]);
    },
  );

  testWidgets('contains CTA failures after dismissing the message', (
    tester,
  ) async {
    final service = FakeUserMessageService()
      ..currentMessage = testUserMessage(
        buttonLabel: 'Learn more',
        action: UserMessageAction(
          type: UserMessageActionType.openHttpsUrl,
          url: Uri.parse('https://getlantern.org/learn'),
        ),
      );
    addTearDown(service.dispose);
    final dispatcher = UserMessageActionDispatcher(
      openHttpsUrl: (_) async => throw Exception('launcher unavailable'),
      openPlans: () async {},
    );

    await tester.pumpWidget(
      _harness(
        service: service,
        observer: UserMessageRouteObserver(),
        dispatcher: dispatcher,
      ),
    );
    await _pumpToSnackbar(tester);

    await tester.tap(find.byKey(UserMessageSnackbar.actionKey));
    await tester.pump();

    expect(find.byKey(UserMessageSnackbar.bodyKey), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('removes a visible message when it expires', (tester) async {
    final baseTime = DateTime.now().toUtc();
    final service = FakeUserMessageService()
      ..currentMessage = testUserMessage(
        body: 'Short-lived message',
        expiresAt: baseTime.add(const Duration(seconds: 2)),
      );
    addTearDown(service.dispose);

    await tester.pumpWidget(
      _harness(
        service: service,
        observer: UserMessageRouteObserver(),
        dispatcher: _Actions().dispatcher,
        now: () => baseTime,
      ),
    );
    await _pumpToSnackbar(tester);
    expect(find.text('Short-lived message'), findsOneWidget);

    await tester.pump(const Duration(seconds: 2));
    expect(find.text('Short-lived message'), findsNothing);
  });

  testWidgets('enforces one displayed message per Flutter session', (
    tester,
  ) async {
    final service = FakeUserMessageService()
      ..currentMessage = testUserMessage(body: 'First message');
    addTearDown(service.dispose);

    await tester.pumpWidget(
      _harness(
        service: service,
        observer: UserMessageRouteObserver(),
        dispatcher: _Actions().dispatcher,
      ),
    );
    await _pumpToSnackbar(tester);
    expect(service.acknowledged, hasLength(1));

    service.currentMessage = testUserMessage(
      displayId: 'campaign-2:generation-1',
      body: 'Second message',
    );
    service.emitMessageAvailable();
    await tester.pump(const Duration(seconds: 11));
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Second message'), findsNothing);
    expect(service.acknowledged, ['campaign-1:generation-1']);
  });

  testWidgets('queues in background and reconciles on foreground', (
    tester,
  ) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    addTearDown(() {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });
    final service = FakeUserMessageService()
      ..currentMessage = testUserMessage(body: 'Foreground only');
    addTearDown(service.dispose);

    await tester.pumpWidget(
      _harness(
        service: service,
        observer: UserMessageRouteObserver(),
        dispatcher: _Actions().dispatcher,
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Foreground only'), findsNothing);
    expect(service.acknowledged, isEmpty);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await _pumpToSnackbar(tester);
    expect(find.text('Foreground only'), findsOneWidget);
  });

  testWidgets('queues until the main shell enables presentation', (
    tester,
  ) async {
    final enabled = ValueNotifier(false);
    addTearDown(enabled.dispose);
    final service = FakeUserMessageService()
      ..currentMessage = testUserMessage(body: 'After onboarding');
    addTearDown(service.dispose);

    await tester.pumpWidget(
      _harness(
        service: service,
        observer: UserMessageRouteObserver(),
        dispatcher: _Actions().dispatcher,
        enabledListenable: enabled,
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('After onboarding'), findsNothing);
    expect(service.acknowledged, isEmpty);

    enabled.value = true;
    await _pumpToSnackbar(tester);
    expect(find.text('After onboarding'), findsOneWidget);
    expect(service.acknowledged, ['campaign-1:generation-1']);
  });

  testWidgets(
    'revalidates queued content before presenting after a blocked flow',
    (tester) async {
      final enabled = ValueNotifier(false);
      addTearDown(enabled.dispose);
      final service = FakeUserMessageService()
        ..currentMessage = testUserMessage(body: 'Previous account');
      addTearDown(service.dispose);
      await tester.pumpWidget(
        _harness(
          service: service,
          observer: UserMessageRouteObserver(),
          dispatcher: _Actions().dispatcher,
          enabledListenable: enabled,
        ),
      );
      await _pumpToSnackbar(tester);
      service.currentMessage = null;
      enabled.value = true;
      await _pumpToSnackbar(tester);
      expect(find.text('Previous account'), findsNothing);
      expect(service.acknowledged, isEmpty);
    },
  );

  testWidgets('retains accessible messages and exposes the close action', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    try {
      final service = FakeUserMessageService()
        ..currentMessage = testUserMessage(body: 'Take time to read this');
      addTearDown(service.dispose);
      await tester.pumpWidget(
        _harness(
          service: service,
          observer: UserMessageRouteObserver(),
          dispatcher: _Actions().dispatcher,
          accessibleNavigation: true,
        ),
      );
      await _pumpToSnackbar(tester);
      await tester.pump(const Duration(seconds: 11));
      expect(find.text('Take time to read this'), findsOneWidget);
      final close = tester.getSemantics(
        find.byKey(UserMessageSnackbar.closeKey),
      );
      expect(close.getSemanticsData().label, 'Close');
      expect(close.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      close.owner!.performAction(close.id, SemanticsAction.tap);
      await tester.pump();
      expect(find.text('Take time to read this'), findsNothing);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('wraps translated actions at large text sizes', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final label = List.filled(8, 'Mehr erfahren').join(' ');
    final service = FakeUserMessageService()
      ..currentMessage = testUserMessage(
        body: 'An announcement',
        buttonLabel: label,
        action: const UserMessageAction(type: UserMessageActionType.openPlans),
      );
    addTearDown(service.dispose);
    await tester.pumpWidget(
      _harness(
        service: service,
        observer: UserMessageRouteObserver(),
        dispatcher: _Actions().dispatcher,
        textScaler: const TextScaler.linear(3),
      ),
    );
    await _pumpToSnackbar(tester);
    expect(find.text(label), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('releases an unshown claim when the host is disposed', (
    tester,
  ) async {
    final hostMounted = ValueNotifier(true);
    addTearDown(hostMounted.dispose);
    final service = FakeUserMessageService()
      ..currentMessage = testUserMessage(body: 'Survives host replacement');
    addTearDown(service.dispose);

    await tester.pumpWidget(
      _harness(
        service: service,
        observer: UserMessageRouteObserver(),
        dispatcher: _Actions().dispatcher,
        hostMountedListenable: hostMounted,
      ),
    );
    await tester.pump();

    hostMounted.value = false;
    await tester.pump();
    expect(service.acknowledged, isEmpty);

    hostMounted.value = true;
    await _pumpToSnackbar(tester);
    expect(find.text('Survives host replacement'), findsOneWidget);
    expect(service.acknowledged, ['campaign-1:generation-1']);
  });

  testWidgets(
    'does not remove an application snackbar when the host deactivates',
    (tester) async {
      final hostMounted = ValueNotifier(true);
      addTearDown(hostMounted.dispose);
      final messengerKey = GlobalKey<ScaffoldMessengerState>();
      final service = FakeUserMessageService();
      addTearDown(service.dispose);

      await tester.pumpWidget(
        _harness(
          service: service,
          observer: UserMessageRouteObserver(),
          dispatcher: _Actions().dispatcher,
          hostMountedListenable: hostMounted,
          scaffoldMessengerKey: messengerKey,
        ),
      );
      await tester.pump();
      messengerKey.currentState!.showSnackBar(
        const SnackBar(
          content: Text('Application snackbar'),
          duration: Duration(hours: 1),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));

      service.currentMessage = testUserMessage(body: 'Queued user message');
      service.emitMessageAvailable();
      await _pumpToSnackbar(tester);
      expect(find.text('Application snackbar'), findsOneWidget);
      expect(find.text('Queued user message'), findsOneWidget);
      expect(service.acknowledged, ['campaign-1:generation-1']);

      hostMounted.value = false;
      await tester.pump();
      await tester.pump();
      expect(find.text('Application snackbar'), findsOneWidget);
      expect(find.text('Queued user message'), findsNothing);

      hostMounted.value = true;
      await tester.pump();
      await _pumpToSnackbar(tester);
      expect(find.text('Application snackbar'), findsOneWidget);
      expect(find.text('Queued user message'), findsNothing);
      expect(service.acknowledged, ['campaign-1:generation-1']);
    },
  );

  testWidgets(
    'does not remove an application snackbar when a message expires before display',
    (tester) async {
      final messengerKey = GlobalKey<ScaffoldMessengerState>();
      final baseTime = DateTime.now().toUtc();
      var clockReads = 0;
      final service = FakeUserMessageService();
      addTearDown(service.dispose);

      await tester.pumpWidget(
        _harness(
          service: service,
          observer: UserMessageRouteObserver(),
          dispatcher: _Actions().dispatcher,
          scaffoldMessengerKey: messengerKey,
          now: () => clockReads++ == 0
              ? baseTime
              : baseTime.add(const Duration(seconds: 2)),
        ),
      );
      await tester.pump();
      messengerKey.currentState!.showSnackBar(
        const SnackBar(
          content: Text('Application snackbar'),
          duration: Duration(hours: 1),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));

      service.currentMessage = testUserMessage(
        body: 'Expiring user message',
        expiresAt: baseTime.add(const Duration(seconds: 1)),
      );
      service.emitMessageAvailable();
      await _pumpToSnackbar(tester);

      expect(find.text('Application snackbar'), findsOneWidget);
      expect(find.text('Expiring user message'), findsNothing);
      expect(service.acknowledged, isEmpty);
    },
  );

  testWidgets('does not wedge when a claimed message expires before display', (
    tester,
  ) async {
    final baseTime = DateTime.now().toUtc();
    var clockReads = 0;
    final service = FakeUserMessageService()
      ..currentMessage = testUserMessage(
        body: 'Expired during presentation',
        expiresAt: baseTime.add(const Duration(seconds: 1)),
      );
    addTearDown(service.dispose);

    await tester.pumpWidget(
      _harness(
        service: service,
        observer: UserMessageRouteObserver(),
        dispatcher: _Actions().dispatcher,
        now: () => clockReads++ == 0
            ? baseTime
            : baseTime.add(const Duration(seconds: 2)),
      ),
    );
    await _pumpToSnackbar(tester);
    expect(find.text('Expired during presentation'), findsNothing);
    expect(service.acknowledged, isEmpty);

    service.currentMessage = testUserMessage(
      displayId: 'campaign-2:generation-1',
      body: 'Next eligible message',
      expiresAt: baseTime.add(const Duration(hours: 1)),
    );
    service.emitMessageAvailable();
    await _pumpToSnackbar(tester);
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Next eligible message'), findsOneWidget);
    expect(service.acknowledged, ['campaign-2:generation-1']);
  });

  testWidgets('queues behind a dialog and rechecks expiration before display', (
    tester,
  ) async {
    final service = FakeUserMessageService();
    addTearDown(service.dispose);
    final observer = UserMessageRouteObserver();
    final baseTime = DateTime.now().toUtc();
    var currentTime = baseTime;

    await tester.pumpWidget(
      _harness(
        service: service,
        observer: observer,
        dispatcher: _Actions().dispatcher,
        now: () => currentTime,
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => showDialog<void>(
                context: context,
                builder: (_) => const AlertDialog(content: Text('critical')),
              ),
              child: const Text('open dialog'),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('open dialog'));
    await tester.pumpAndSettle();

    service.currentMessage = testUserMessage(
      body: 'Expires behind dialog',
      expiresAt: baseTime.add(const Duration(seconds: 1)),
    );
    service.emitMessageAvailable();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Expires behind dialog'), findsNothing);

    currentTime = baseTime.add(const Duration(seconds: 2));
    Navigator.of(tester.element(find.text('critical'))).pop();
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('Expires behind dialog'), findsNothing);
    expect(service.acknowledged, isEmpty);
  });

  testWidgets('dismisses a visible message when a critical dialog opens', (
    tester,
  ) async {
    final service = FakeUserMessageService()
      ..currentMessage = testUserMessage(body: 'Visible before dialog');
    addTearDown(service.dispose);

    await tester.pumpWidget(
      _harness(
        service: service,
        observer: UserMessageRouteObserver(),
        dispatcher: _Actions().dispatcher,
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => showDialog<void>(
                context: context,
                builder: (_) => const AlertDialog(content: Text('critical')),
              ),
              child: const Text('open dialog'),
            ),
          ),
        ),
      ),
    );
    await _pumpToSnackbar(tester);
    expect(find.text('Visible before dialog'), findsOneWidget);
    expect(service.acknowledged, ['campaign-1:generation-1']);

    await tester.tap(find.text('open dialog'));
    await tester.pumpAndSettle();
    expect(find.text('critical'), findsOneWidget);
    expect(find.text('Visible before dialog'), findsNothing);
    expect(service.acknowledged, ['campaign-1:generation-1']);
  });

  testWidgets(
    'supports RTL, large text, long copy, and live-region semantics',
    (tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final semantics = tester.ensureSemantics();
      try {
        final body = List.filled(18, 'رسالة طويلة من لانترن').join(' ');
        final service = FakeUserMessageService()
          ..currentMessage = testUserMessage(body: body);
        addTearDown(service.dispose);

        await tester.pumpWidget(
          _harness(
            service: service,
            observer: UserMessageRouteObserver(),
            dispatcher: _Actions().dispatcher,
            locale: const Locale('ar'),
            textScaler: const TextScaler.linear(2),
          ),
        );
        await _pumpToSnackbar(tester);

        final bodyFinder = find.byKey(UserMessageSnackbar.bodyKey);
        expect(bodyFinder, findsOneWidget);
        expect(
          Directionality.of(tester.element(bodyFinder)),
          TextDirection.rtl,
        );
        expect(find.bySemanticsLabel(body), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        semantics.dispose();
      }
    },
  );
}
