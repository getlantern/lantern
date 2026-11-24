import 'dart:async';
import 'dart:io';

import 'package:desktop_webview_window/desktop_webview_window.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:lantern/core/common/common.dart';
import 'package:lantern/core/widgets/app_webview.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

class UrlUtils {
  static const MethodChannel _methodChannel = MethodChannel(
    'org.getlantern.lantern/method',
  );
  static const Set<String> _webviewHandledSchemes = {
    'about',
    'blob',
    'chrome',
    'data',
    'file',
    'http',
    'https',
    'javascript',
  };
  // Keep this list intentionally narrow. These are the schemes we currently
  // need for payment app handoff from the in-app webview.
  static const Set<String> _externalAppSchemes = {
    'alipays',
    'intent',
    'market',
    'weixin',
  };

  static String normalizeWebviewUrl(String url) => url.trim();

  static bool _isSupportedWebviewUri(Uri uri) {
    if (!uri.hasScheme || uri.host.isEmpty) {
      return false;
    }
    return uri.scheme == 'http' || uri.scheme == 'https';
  }

  static bool isSupportedWebviewUrl(String url) {
    final uri = Uri.tryParse(normalizeWebviewUrl(url));
    if (uri == null) {
      return false;
    }
    return _isSupportedWebviewUri(uri);
  }

  static bool shouldOpenExternallyFromWebView(Uri uri) {
    final scheme = uri.scheme.toLowerCase();
    if (scheme.isEmpty || _webviewHandledSchemes.contains(scheme)) {
      return false;
    }
    return _externalAppSchemes.contains(scheme);
  }

  static Future<bool> launchExternalAppUrl(Uri uri) async {
    if (PlatformUtils.isAndroid) {
      final launched = await _methodChannel.invokeMethod<bool>(
        'launchExternalUrl',
        uri.toString(),
      );
      return launched ?? false;
    }
    return launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  static Future<bool> tryLaunchExternalAppUrl(
    BuildContext context,
    Uri uri,
  ) async {
    try {
      final ok = await launchExternalAppUrl(uri);
      if (!ok) throw 'Failed to open ${uri.toString()}';
      return true;
    } catch (e, st) {
      appLogger.error('Unable to launch external app URL', e, st);
      if (context.mounted) {
        context.showSnackBar('could_not_open_url'.i18n);
      }
      return false;
    }
  }

  /// A TV has no browser, so the link is shown as a QR code and text to open
  /// on a phone. Returns false off TV so the caller launches it as usual.
  static Future<bool> showLinkOnTv(BuildContext? context, String url) async {
    if (!PlatformUtils.isTv) return false;
    context ??= appRouter.navigatorKey.currentContext;
    if (context == null || !context.mounted) return false;
    final textTheme = Theme.of(context).textTheme;
    await AppDialog.show(
      context: context,
      title: 'open_on_another_device'.i18n,
      body: 'open_on_another_device_hint'.i18n,
      content: Column(
        children: [
          const SizedBox(height: 16),
          // Fixed box: the scrollable dialog needs an intrinsic height, which
          // the QR's internal LayoutBuilder cannot provide.
          Center(
            child: SizedBox(
              width: 160,
              height: 160,
              child: QrImageView(
                key: const Key('tv.link.qr'),
                data: url,
                backgroundColor: Colors.white,
              ),
            ),
          ),
          const SizedBox(height: 8),
          Text(url, textAlign: TextAlign.center, style: textTheme.labelMedium),
        ],
      ),
      primaryLabel: 'close'.i18n,
      barrierDismissible: true,
      scrollable: true,
    );
    return true;
  }

  static Future<void> openUrl(String url) async {
    if (await showLinkOnTv(null, url)) return;
    final Uri uri = Uri.parse(url);
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } else {
      appLogger.error('Could not launch $url');
    }
  }

  // openWithSystemBrowser opens a URL in the browser
  static Future<void> openWithSystemBrowser(String url) async {
    if (await showLinkOnTv(null, url)) return;
    switch (Platform.operatingSystem) {
      case 'linux':
        final webview = await WebviewWindow.create();
        webview.launch(url);
        break;
      default:
        await InAppBrowser.openWithSystemBrowser(url: WebUri(url));
    }
  }

  static Future<void> tryLaunchExternalUrl(
    BuildContext context,
    Uri uri,
  ) async {
    if (await showLinkOnTv(context, uri.toString())) return;
    try {
      if (!await canLaunchUrl(uri)) {
        throw 'Cannot open ${uri.toString()}';
      }
      final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!ok) throw 'Failed to open ${uri.toString()}';
    } catch (e, st) {
      appLogger.error('Unable to launch url', e, st);
      if (context.mounted) {
        context.showSnackBar('could_not_open_url'.i18n);
      }
    }
  }

  @visibleForTesting
  static Future<Webview> Function() createLinuxWebview = WebviewWindow.create;

  /// Linux has no in-app webview, so the page opens in its own window. Returns
  /// the result of the first completion URL it navigates to, or null once the
  /// user closes the window.
  @visibleForTesting
  static Future<T?> openLinuxWebview<T>(
    String url,
    Function(T)? onWebviewResult,
  ) async {
    final webview = await createLinuxWebview();
    final done = Completer<T?>();
    webview.setOnUrlRequestCallback((requested) {
      final uri = Uri.tryParse(requested);
      final result = uri == null ? null : webViewCompletionResult(uri);
      if (result is T && !done.isCompleted) {
        done.complete(result);
        // A localhost callback still has to reach the local server, so that
        // page stays open for the user to close.
        if (!isLocalhost(uri!)) webview.close();
      }
      return true;
    });
    unawaited(
      webview.onClose.then((_) {
        if (!done.isCompleted) done.complete(null);
      }),
    );
    webview.launch(url);

    final result = await done.future;
    if (result != null) onWebviewResult?.call(result);
    return result;
  }

  /// Opens [url] in the in-app webview and returns its result, or null when
  /// the user closes it. A webview that fails to open also returns null,
  /// unless [throwOnError] is set, in which case the error is rethrown.
  static Future<T?> openWebview<T>(
    String url, {
    String? title,
    Function(T)? onWebviewResult,
    AppWebViewObserver? observer,
    bool throwOnError = false,
  }) async {
    try {
      final normalizedUrl = normalizeWebviewUrl(url);
      if (!isSupportedWebviewUrl(normalizedUrl)) {
        appLogger.error("Invalid webview URL: $url");
        if (throwOnError) throw ArgumentError.value(url, 'url');
        return null;
      }

      switch (Platform.operatingSystem) {
        case 'android':
        case 'ios':
        case 'macos':
        case 'windows':
          final result = await appRouter.push<T>(
            AppWebview(
              title: title ?? '',
              url: normalizedUrl,
              observer: observer,
            ),
          );
          if (result != null) {
            onWebviewResult?.call(result);
          }
          return result;

        case 'linux':
          return openLinuxWebview<T>(normalizedUrl, onWebviewResult);

        default:
          throw UnsupportedError(
            'Platform ${Platform.operatingSystem} is not supported',
          );
      }
    } catch (e, st) {
      appLogger.error("Failed to open webview", e, st);
      if (throwOnError) rethrow;
      return null;
    }
  }

  static bool isValidDomain(String input) {
    final domainPattern = r'^(?!-)[A-Za-z0-9-]{1,63}(?<!-)\.[A-Za-z]{2,6}$';
    return RegExp(domainPattern).hasMatch(input);
  }

  static bool isValidIPv4(String input) {
    final pattern = r'^(?:[0-9]{1,3}\.){3}[0-9]{1,3}$';
    final segments = input.split('.');
    return RegExp(pattern).hasMatch(input) &&
        segments.every((s) => int.parse(s) <= 255);
  }

  static bool isValidDomainOrIP(String input) =>
      isValidDomain(input) || isValidIPv4(input);

  static String extractDomain(String input) {
    var formatted = input;
    if (!formatted.startsWith("http://") && !formatted.startsWith("https://")) {
      formatted = "https://$formatted";
    }

    final uri = Uri.parse(formatted);
    final parts = uri.host.split('.');
    return parts.length > 2
        ? "${parts[parts.length - 2]}.${parts.last}"
        : uri.host;
  }
}
