import 'dart:async';

import 'package:desktop_webview_window/desktop_webview_window.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lantern/core/utils/url_utils.dart';

class _FakeWebview implements Webview {
  final _closed = Completer<void>();
  @override
  final ValueNotifier<WebviewNavigationState> navigationState = ValueNotifier(
    const WebviewNavigationState(),
  );
  OnUrlRequestCallback? _onUrl;
  String? launched;
  @override
  int nativeWindowHandle = 1;
  bool closedByApp = false;
  bool failLaunch = false;

  bool navigate(String url) => _onUrl!(url);

  void userCloses() {
    nativeWindowHandle = 0;
    if (!_closed.isCompleted) _closed.complete();
  }

  @override
  Future<void> get onClose => _closed.future;

  @override
  Future<void> setOnUrlRequestCallback(OnUrlRequestCallback? callback) async {
    await Future<void>.delayed(Duration.zero);
    _onUrl = callback;
  }

  @override
  Future<void> launch(
    String url, {
    bool triggerOnUrlRequestEvent = true,
  }) async {
    if (_onUrl == null) throw StateError('Navigation handler not ready');
    if (failLaunch) throw StateError('Launch failed');
    launched = url;
  }

  @override
  Future<void> close() async {
    if (_closed.isCompleted) return;
    closedByApp = true;
    userCloses();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('UrlUtils.shouldOpenExternallyFromWebView', () {
    test('keeps normal webview schemes inside the webview', () {
      expect(
        UrlUtils.shouldOpenExternallyFromWebView(
          Uri.parse('https://lantern.io/checkout'),
        ),
        isFalse,
      );
      expect(
        UrlUtils.shouldOpenExternallyFromWebView(Uri.parse('about:blank')),
        isFalse,
      );
      expect(
        UrlUtils.shouldOpenExternallyFromWebView(
          Uri.parse('data:text/plain,payment'),
        ),
        isFalse,
      );
    });

    test('opens payment app schemes outside the webview', () {
      expect(
        UrlUtils.shouldOpenExternallyFromWebView(
          Uri.parse('alipays://platformapi/startapp'),
        ),
        isTrue,
      );
      expect(
        UrlUtils.shouldOpenExternallyFromWebView(
          Uri.parse('weixin://wap/pay?prepayid=123'),
        ),
        isTrue,
      );
      expect(
        UrlUtils.shouldOpenExternallyFromWebView(
          Uri.parse(
            'intent://platformapi/startapp#Intent;scheme=alipays;package=com.eg.android.AlipayGphone;end',
          ),
        ),
        isTrue,
      );
      expect(
        UrlUtils.shouldOpenExternallyFromWebView(
          Uri.parse('market://details?id=com.eg.android.AlipayGphone'),
        ),
        isTrue,
      );
    });

    test('keeps unrelated custom schemes out of external dispatch', () {
      expect(
        UrlUtils.shouldOpenExternallyFromWebView(
          Uri.parse('mailto:support@lantern.io'),
        ),
        isFalse,
      );
      expect(
        UrlUtils.shouldOpenExternallyFromWebView(
          Uri.parse('whatsapp://send?text=hi'),
        ),
        isFalse,
      );
    });
  });

  group('openWebview', () {
    test('returns null for a bad URL by default', () async {
      expect(await UrlUtils.openWebview<bool>('not a url'), isNull);
    });

    test('throws for a bad URL when asked to', () async {
      await expectLater(
        UrlUtils.openWebview<bool>('not a url', throwOnError: true),
        throwsArgumentError,
      );
    });
  });

  group('openLinuxWebview', () {
    const checkout = 'https://pay.example/checkout';
    late _FakeWebview window;
    setUp(() => window = _FakeWebview());
    tearDown(() => window.navigationState.dispose());

    test(
      'waits for the first checkout result and blocks its navigation',
      () async {
        final opened = UrlUtils.openLinuxWebview<bool>(window, checkout);
        await pumpEventQueue();
        expect(window.launched, checkout);
        expect(window.navigate('https://pay.example/step-2'), isTrue);
        expect(window.navigate('http://localhost:8080/done'), isTrue);
        expect(
          window.navigate('https://lantern.io/?purchaseResult=false'),
          isFalse,
        );
        expect(
          window.navigate('https://lantern.io/?purchaseResult=true'),
          isFalse,
        );
        expect(await opened, isFalse);
        expect(window.closedByApp, isTrue);
      },
    );

    test('reads a checkout hash change without a navigation request', () async {
      final opened = UrlUtils.openLinuxWebview<bool>(window, checkout);
      await pumpEventQueue();
      window.navigationState.value = const WebviewNavigationState(
        url: 'https://lantern.io/#/?purchaseResult=true',
      );
      await pumpEventQueue();
      expect(window.closedByApp, isTrue);
      expect(await opened, isTrue);
    });

    test('a close during setup skips launch', () async {
      final opened = UrlUtils.openLinuxWebview<bool>(window, checkout);
      window.userCloses();
      expect(await opened, isNull);
      expect(window.launched, isNull);
    });

    test('a close while loading is not a completed local callback', () async {
      final opened = UrlUtils.openLinuxWebview<bool>(
        window,
        checkout,
        allowLocalhost: true,
      );
      await pumpEventQueue();
      // The plugin clears isLoading before it completes onClose.
      window.userCloses();
      window.navigationState.value = const WebviewNavigationState(
        url: 'http://localhost:8888/callback',
      );
      expect(await opened, isNull);
    });

    test('returns null only after the user closes the window', () async {
      var completed = false;
      final opened = UrlUtils.openLinuxWebview<bool>(
        window,
        checkout,
      ).whenComplete(() => completed = true);
      await pumpEventQueue();
      expect(completed, isFalse);
      window.userCloses();
      expect(await opened, isNull);
      expect(window.closedByApp, isFalse);
    });

    test('launch errors propagate and close the unused window', () async {
      window.failLaunch = true;
      await expectLater(
        UrlUtils.openLinuxWebview<bool>(window, checkout),
        throwsStateError,
      );
      expect(window.closedByApp, isTrue);
    });

    test(
      'waits for the local listener before closing private server setup',
      () async {
        final opened = UrlUtils.openLinuxWebview<bool>(
          window,
          'https://cloud.example/authorize',
          allowLocalhost: true,
        );
        await pumpEventQueue();
        const callback = 'http://127.0.0.1:8080/callback?code=x';
        expect(window.navigate(callback), isTrue);
        window.navigationState.value = const WebviewNavigationState(
          url: callback,
          isLoading: true,
        );
        await pumpEventQueue();
        expect(window.closedByApp, isFalse);
        window.navigationState.value = const WebviewNavigationState(
          url: callback,
        );
        expect(await opened, isTrue);
        expect(window.closedByApp, isTrue);
      },
    );

    test('ignores completions of the wrong type during sign-in', () async {
      final opened = UrlUtils.openLinuxWebview<Map<String, dynamic>>(
        window,
        'https://accounts.example/sign-in',
      );
      await pumpEventQueue();
      expect(
        window.navigate('https://lantern.io/?purchaseResult=true'),
        isTrue,
      );
      expect(window.navigate('lantern://auth?token=abc'), isFalse);
      expect(await opened, {'token': 'abc'});
    });
  });
}
