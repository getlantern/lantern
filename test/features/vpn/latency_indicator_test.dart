import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:i18n_extension/i18n_extension.dart' show Translations;
import 'package:lantern/core/localization/i18n.dart';
import 'package:lantern/core/models/available_servers.dart';
import 'package:lantern/core/models/latency_status.dart';
import 'package:lantern/features/vpn/latency_indicator.dart';
import 'package:lantern/features/vpn/provider/available_servers_notifier.dart';
import 'package:lantern/features/vpn/server_selection.dart';
import 'package:lantern/features/vpn/single_city_server_view.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  group('LatencyStatus.of', () {
    test('shows the last successful probe', () {
      final status = LatencyStatus.of(_server(delay: 120));
      expect(status, isA<LatencyMeasured>());
      expect((status as LatencyMeasured).ms, 120);
    });

    test('is untested until the first verdict', () {
      expect(LatencyStatus.of(_server()), isA<LatencyUntested>());
    });

    test('a transient failure supersedes the last successful measurement', () {
      for (final failures in [1, 2]) {
        expect(
          LatencyStatus.of(_server(delay: 106, failures: failures)),
          isA<LatencyCheckFailed>(),
        );
      }
      expect(LatencyStatus.of(_server(failures: 1)), isA<LatencyCheckFailed>());
    });

    test('sustained failures read as unreachable, even after a success', () {
      expect(
        LatencyStatus.of(_server(delay: 120, failures: 3)),
        isA<LatencyUnreachable>(),
      );
    });
  });

  test('isFast threshold', () {
    expect(const LatencyMeasured(fastLatencyThresholdMs - 1).isFast, isTrue);
    expect(const LatencyMeasured(fastLatencyThresholdMs).isFast, isFalse);
  });

  group('LatencyStatus.best', () {
    test('picks the fastest measured server', () {
      final status = LatencyStatus.best([
        _server(delay: 220),
        _server(),
        _server(delay: 10, failures: 3),
        _server(delay: 5, failures: 1),
        _server(delay: 95),
      ]);
      expect((status as LatencyMeasured).ms, 95);
    });

    test('untested wins over a failed check and a failed check wins over unreachable', () {
      final failed = _server(delay: 10, failures: 1);
      final unreachable = _server(delay: 20, failures: 3);
      final untested = _server();
      expect(
        LatencyStatus.best([unreachable, failed]),
        isA<LatencyCheckFailed>(),
      );
      expect(
        LatencyStatus.best([failed, unreachable]),
        isA<LatencyCheckFailed>(),
      );
      expect(LatencyStatus.best([failed, untested]), isA<LatencyUntested>());
      expect(LatencyStatus.best([untested, failed]), isA<LatencyUntested>());
    });

    test('all unreachable reads as unreachable', () {
      expect(
        LatencyStatus.best([_server(failures: 3), _server(failures: 4)]),
        isA<LatencyUnreachable>(),
      );
    });
  });

  testWidgets('LatencyIndicator labels', (tester) async {
    Future<void> pump(LatencyStatus status) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: LatencyIndicator(status: status)),
      ),
    );

    await pump(const LatencyMeasured(42));
    expect(find.text('42 ms'), findsOneWidget);

    await pump(const LatencyUntested());
    expect(find.text('latency_untested'), findsOneWidget);

    await pump(const LatencyCheckFailed());
    expect(find.text('latency_check_failed'), findsOneWidget);

    await pump(const LatencyUnreachable());
    expect(find.text('latency_unreachable'), findsOneWidget);
  });

  testWidgets('measured labels occupy the same width regardless of digits', (
    tester,
  ) async {
    Future<double> widthOf(LatencyStatus status) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(child: LatencyIndicator(status: status)),
          ),
        ),
      );
      return tester.getSize(find.byType(LatencyIndicator)).width;
    }

    // The app font has no tabular figures, so without a reserved block the
    // dot column would shift with the digit count.
    final twoDigits = await widthOf(const LatencyMeasured(61));
    final fourDigits = await widthOf(const LatencyMeasured(1347));
    expect(twoDigits, fourDigits);
  });

  testWidgets('a long translated probe result leaves the city name visible', (
    tester,
  ) async {
    const failed = 'Последняя проверка не удалась';
    final oldTranslations = Localization.translations;
    final oldLocale = Localization.defaultLocale;
    Localization.defaultLocale = 'ru';
    Localization.translations =
        Translations.byLocale('ru') +
        {
          'ru': {'latency_check_failed': failed},
        };
    addTearDown(() {
      Localization.defaultLocale = oldLocale;
      Localization.translations = oldTranslations;
    });
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 640);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    for (final scale in [1.0, 2.0]) {
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(scale)),
              child: Scaffold(
                body: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: SingleCityServerView(
                    server: _server(failures: 1, city: 'Рим'),
                    nested: true,
                    onServerSelected: (_) {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      final title = tester.renderObject<RenderParagraph>(find.text('Рим'));
      // An ellipsis-only title still has a mounted Text widget.
      expect(
        title.getBoxesForSelection(
          const TextSelection(baseOffset: 0, extentOffset: 1),
        ),
        isNotEmpty,
        reason: 'first city letter at scale $scale',
      );
      final tooltip = tester.widget<Tooltip>(find.byType(Tooltip));
      expect(tooltip.message, failed);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('country sheet tracks provider refreshes while open', (
    tester,
  ) async {
    Server seattle({int? delay, int failures = 0}) => _server(
      tag: 'us-sea',
      city: 'Seattle',
      delay: delay,
      failures: failures,
    );
    final untested = seattle();
    final notifier = _FakeAvailableServers(AvailableServers([untested]));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [availableServersProvider.overrideWith(() => notifier)],
        child: MaterialApp(
          home: Scaffold(
            body: CountryCitySheetList(
              country: 'United States',
              initialLocations: [untested],
              selectedServerTag: '',
              onServerSelected: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('latency_untested'), findsOneWidget);

    notifier.set(AvailableServers([seattle(delay: 106)]));
    await tester.pump();
    expect(find.text('106 ms'), findsOneWidget);
    expect(find.text('latency_untested'), findsNothing);

    for (final failures in [1, 2, 3]) {
      notifier.set(AvailableServers([seattle(delay: 106, failures: failures)]));
      await tester.pump();
      expect(find.text('106 ms'), findsNothing);
      expect(find.text('latency_untested'), findsNothing);
      expect(
        find.text(
          failures < 3 ? 'latency_check_failed' : 'latency_unreachable',
        ),
        findsOneWidget,
      );
    }

    notifier.set(AvailableServers([seattle(delay: 87)]));
    await tester.pump();
    expect(find.text('latency_unreachable'), findsNothing);
    expect(find.text('87 ms'), findsOneWidget);

    notifier.set(AvailableServers([]));
    await tester.pump();
    expect(find.byType(SingleCityServerView), findsNothing);
  });
}

class _FakeAvailableServers extends AvailableServersNotifier {
  _FakeAvailableServers(this._initial);

  final AvailableServers _initial;

  @override
  Future<AvailableServers> build() async => _initial;

  void set(AvailableServers servers) => state = AsyncData(servers);
}

Server _server({
  int? delay,
  int failures = 0,
  String tag = 'tag',
  String city = 'New York',
}) {
  final hasHistory = delay != null || failures > 0;
  return Server(
    tag: tag,
    type: 'samizdat',
    isLantern: true,
    location: GeoLocation(
      country: 'United States',
      countryCode: 'US',
      city: city,
      latitude: 0,
      longitude: 0,
    ),
    selectionHistory: !hasHistory
        ? null
        : SelectionHistory(
            lastSuccessDelayMs: delay ?? 0,
            consecutiveFailures: failures,
          ),
  );
}
