import 'package:auto_route/auto_route.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride, TargetPlatform;
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lantern/core/common/common.dart'
    show AppTheme, PlatformUtils, mobileSize;
import 'package:lantern/core/models/user_message.dart';
import 'package:lantern/core/router/router.dart';
import 'package:lantern/core/router/router.gr.dart';
import 'package:lantern/core/services/injection_container.dart';
import 'package:lantern/features/user_message/user_message_action_dispatcher.dart';
import 'package:material_ui/material_ui.dart';

class _RecordingRouter extends AppRouter {
  final pushedRoutes = <PageRouteInfo>[];

  @override
  Future<T?> push<T extends Object?>(
    PageRouteInfo route, {
    OnNavigationFailure? onFailure,
  }) async {
    pushedRoutes.add(route);
    return null;
  }
}

void main() {
  test(
    'application dispatcher opens plans through the shared app router',
    () async {
      sl.pushNewScope();
      final router = _RecordingRouter();
      sl.registerSingleton<AppRouter>(router);
      try {
        await UserMessageActionDispatcher.application().dispatch(
          const UserMessageAction(type: UserMessageActionType.openPlans),
        );
        final plans = router.pushedRoutes.single as Plans;
        expect(plans.args?.checkoutSource, 'user_message');
      } finally {
        await sl.popScope();
        router.dispose();
      }
    },
  );

  test('routes validated HTTPS and plans actions to typed callbacks', () async {
    final urls = <Uri>[];
    var plansCalls = 0;
    final dispatcher = UserMessageActionDispatcher(
      openHttpsUrl: (uri) async => urls.add(uri),
      openPlans: () async => plansCalls++,
    );

    await dispatcher.dispatch(
      UserMessageAction(
        type: UserMessageActionType.openHttpsUrl,
        url: Uri.parse('https://getlantern.org/plans'),
      ),
    );
    await dispatcher.dispatch(
      const UserMessageAction(type: UserMessageActionType.openPlans),
    );

    expect(urls, [Uri.parse('https://getlantern.org/plans')]);
    expect(plansCalls, 1);
  });

  Future<List<String>> openUrl(
    String url, {
    bool Function(Uri)? launch,
    bool Function(Uri)? canLaunch,
  }) async {
    final opened = <String>[];
    final dispatcher = UserMessageActionDispatcher.application(
      canLaunch: (uri) async => canLaunch?.call(uri) ?? true,
      launchExternal: (uri) async {
        opened.add(uri.toString());
        return launch?.call(uri) ?? true;
      },
    );
    await dispatcher.dispatch(
      UserMessageAction(
        type: UserMessageActionType.openHttpsUrl,
        url: Uri.parse(url),
      ),
    );
    return opened;
  }

  test('opens the matching WhatsApp destination just once', () async {
    for (final link in {
      'https://chat.whatsapp.com/Abc123': 'whatsapp://chat/?code=Abc123',
      'https://chat.whatsapp.com/%41bc123': 'whatsapp://chat/?code=Abc123',
      'https://Chat.WhatsApp.com:443/Abc123': 'whatsapp://chat/?code=Abc123',
      'https://chat.whatsapp.com/Abc123?mode=wwt':
          'whatsapp://chat/?code=Abc123',
      'https://whatsapp.com/channel/Abc123': 'whatsapp://channel/Abc123',
      'https://www.whatsapp.com/channel/Abc123': 'whatsapp://channel/Abc123',
      'https://wa.me/12025550123': 'whatsapp://send/?phone=12025550123',
      'https://wa.me/14155550123?text=50%off':
          'whatsapp://send/?phone=14155550123&text=50%25off',
      'https://wa.me/14155550123?text=Hi%xx':
          'whatsapp://send/?phone=14155550123&text=Hi%25xx',
      'https://wa.me/14155550123?text=a|b':
          'whatsapp://send/?phone=14155550123&text=a%7Cb',
      'https://wa.me/12025550123?text=Hi+%26+%F0%9F%91%8B%2B':
          'whatsapp://send/?phone=12025550123&text=Hi%20%26%20%F0%9F%91%8B%2B',
    }.entries) {
      expect(await openUrl(link.key), [link.value]);
    }
  });

  test(
    'opens the original HTTPS link if the OS cannot open WhatsApp',
    () async {
      const url = 'https://chat.whatsapp.com/Abc123?mode=wwt';
      const expected = ['whatsapp://chat/?code=Abc123', url];
      expect(
        await openUrl(url, launch: (uri) => uri.scheme == 'https'),
        expected,
      );
      expect(
        await openUrl(
          url,
          launch: (uri) {
            if (uri.scheme == 'whatsapp') {
              throw PlatformException(code: 'ACTIVITY_NOT_FOUND');
            }
            return true;
          },
        ),
        expected,
      );
    },
  );

  group('Windows WhatsApp handler', () {
    const url = 'https://whatsapp.com/channel/Abc123';
    const appLink = 'whatsapp://channel/Abc123';
    setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.windows);
    tearDown(() => debugDefaultTargetPlatformOverride = null);

    test(
      'falls back directly if the handler is missing or cannot be checked',
      () async {
        final checked = <Uri>[];
        expect(
          await openUrl(
            url,
            canLaunch: (uri) {
              checked.add(uri);
              return false;
            },
          ),
          [url],
        );
        expect(checked, [Uri.parse(appLink)]);
        expect(
          await openUrl(
            url,
            canLaunch: (_) => throw PlatformException(code: 'lookup_failed'),
          ),
          [url],
        );
      },
    );

    test(
      'tries a registered handler and falls back if launching it fails',
      () async {
        expect(await openUrl(url, canLaunch: (_) => true), [appLink]);
        expect(
          await openUrl(
            url,
            canLaunch: (_) => true,
            launch: (uri) => uri.scheme == 'https',
          ),
          [appLink, url],
        );
      },
    );
  });

  test(
    'other platforms try WhatsApp without querying installed apps',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      expect(
        await openUrl(
          'https://whatsapp.com/channel/Abc123',
          canLaunch: (_) => fail('Unexpected handler query'),
        ),
        ['whatsapp://channel/Abc123'],
      );
    },
  );

  test('keeps other links on HTTPS', () async {
    for (final url in [
      'https://example.org',
      'https://wa.me.example.org/12025550123',
      'https://ｗａ.ｍｅ/14155550123',
      'https://wa.me:444/12025550123',
      'https://wa.me/12025550123?text=Hello&text=Again',
      'https://wa.me/12025550123?text=',
      'https://wa.me/12025550123?text=%FF',
      'https://chat.whatsapp.com/Abc123?mode=wwt&next=other',
      'https://wa.me/0123',
      'https://wa.me/1234567890123456',
      'https://chat.whatsapp.com/Abc%2F123',
      'https://chat.whatsapp.com/Abc123/',
      'https://whatsapp.com/Channel/Abc123',
      'https://whatsapp.com/channel/Abc123/42',
      'https://whatsapp.com/channel/Abc123#section',
    ]) {
      expect(await openUrl(url), [Uri.parse(url).toString()]);
    }
  });

  test('refuses non-HTTPS, relative, and credential-bearing URLs', () async {
    final urls = <Uri>[];
    final dispatcher = UserMessageActionDispatcher(
      openHttpsUrl: (uri) async => urls.add(uri),
      openPlans: () async {},
    );

    for (final uri in [
      Uri.parse('http://getlantern.org'),
      Uri.parse('/relative'),
      Uri.parse('https://user:secret@getlantern.org'),
    ]) {
      await dispatcher.dispatch(
        UserMessageAction(type: UserMessageActionType.openHttpsUrl, url: uri),
      );
    }

    expect(urls, isEmpty);
  });

  testWidgets('on TV a WhatsApp action shows the HTTPS link as a QR code', (
    tester,
  ) async {
    sl.pushNewScope();
    final router = _RecordingRouter();
    sl.registerSingleton<AppRouter>(router);
    PlatformUtils.isTv = true;
    addTearDown(() async {
      PlatformUtils.isTv = false;
      await sl.popScope();
      router.dispose();
    });
    await tester.pumpWidget(
      ScreenUtilInit(
        designSize: mobileSize,
        child: MaterialApp(
          navigatorKey: router.navigatorKey,
          theme: AppTheme.appTheme(),
          home: const Scaffold(body: Text('host')),
        ),
      ),
    );

    const url = 'https://chat.whatsapp.com/Abc123';
    final opened = <Uri>[];
    final dispatched =
        UserMessageActionDispatcher.application(
          launchExternal: (uri) async {
            opened.add(uri);
            return true;
          },
        ).dispatch(
          UserMessageAction(
            type: UserMessageActionType.openHttpsUrl,
            url: Uri.parse(url),
          ),
        );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('tv.link.qr')), findsOneWidget);
    expect(find.text(url), findsOneWidget);
    router.navigatorKey.currentState!.pop();
    await tester.pumpAndSettle();
    await dispatched;
    expect(opened, isEmpty);
  });
}
