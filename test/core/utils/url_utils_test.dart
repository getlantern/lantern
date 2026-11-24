import 'dart:async';

import 'package:desktop_webview_window/desktop_webview_window.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lantern/core/utils/url_utils.dart';

/// Stands in for the native Linux webview window.
class _FakeWebview implements Webview {
  final _closed = Completer<void>();
  OnUrlRequestCallback? _onUrl;
  String? launched;
  bool closedByApp = false;

  void navigate(String url) => _onUrl?.call(url);

  void userCloses() {
    if (!_closed.isCompleted) _closed.complete();
  }

  @override
  Future<void> get onClose => _closed.future;

  @override
  void setOnUrlRequestCallback(OnUrlRequestCallback? callback) =>
      _onUrl = callback;

  @override
  void launch(String url, {bool triggerOnUrlRequestEvent = true}) =>
      launched = url;

  @override
  void close() {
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
    late _FakeWebview window;
    final original = UrlUtils.createLinuxWebview;

    setUp(() {
      window = _FakeWebview();
      UrlUtils.createLinuxWebview = () async => window;
    });
    tearDown(() => UrlUtils.createLinuxWebview = original);

    test('waits for a completion URL, then closes the window', () async {
      bool? delivered;
      final opened = UrlUtils.openLinuxWebview<bool>(
        'https://pay.example/checkout',
        (ok) => delivered = ok,
      );
      await pumpEventQueue();
      expect(window.launched, 'https://pay.example/checkout');

      window.navigate('https://pay.example/step-2');
      window.navigate('https://lantern.io/?purchaseResult=true');

      expect(await opened, isTrue);
      expect(delivered, isTrue);
      expect(window.closedByApp, isTrue);
    });

    test('returns null when the user closes the window', () async {
      var called = false;
      final opened = UrlUtils.openLinuxWebview<bool>(
        'https://pay.example/checkout',
        (_) => called = true,
      );
      await pumpEventQueue();
      window.userCloses();

      expect(await opened, isNull);
      expect(called, isFalse);
    });

    test(
      'leaves a localhost callback open so the request goes through',
      () async {
        final opened = UrlUtils.openLinuxWebview<bool>(
          'https://cloud.example/authorize',
          null,
        );
        await pumpEventQueue();
        window.navigate('http://127.0.0.1:8080/callback?code=x');

        expect(await opened, isTrue);
        expect(window.closedByApp, isFalse);
      },
    );

    test('ignores completions of the wrong type', () async {
      final opened = UrlUtils.openLinuxWebview<Map<String, dynamic>>(
        'https://accounts.example/sign-in',
        null,
      );
      await pumpEventQueue();
      window.navigate('https://lantern.io/?purchaseResult=true');
      window.navigate('lantern://auth?token=abc');

      expect(await opened, {'token': 'abc'});
    });
  });
}
