import 'dart:async';
import 'dart:io';

import 'package:desktop_webview_window/desktop_webview_window.dart';
import 'package:material_ui/material_ui.dart';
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
        await webview.launch(url);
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

  /// Linux launches a separate window. Its launch future only acknowledges
  /// the request, so wait for the redirect or the window closing.
  @visibleForTesting
  static Future<T?> openLinuxWebview<T>(
    Webview window,
    String url, {
    bool allowLocalhost = false,
  }) async {
    final done = Completer<T?>();
    bool handleUrl(String? url, {bool loaded = false}) {
      // Block fallback navigations until the native window has closed.
      if (done.isCompleted) return false;
      if (url == null) return true;
      final uri = Uri.tryParse(url);
      if (uri == null) return true;
      final result = webViewCompletionResult(
        uri,
        allowLocalhost: loaded && allowLocalhost,
      );
      if (result is! T || result == null) return true;
      done.complete(result);
      return false;
    }

    // History and fragment changes can skip the navigation request. The
    // plugin also clears isLoading on close, without finishing the page.
    void onNavigation() {
      final state = window.navigationState.value;
      if (window.nativeWindowHandle == 0 || state.isLoading) return;
      handleUrl(state.url, loaded: true);
    }

    unawaited(
      window.onClose.then((_) {
        if (!done.isCompleted) done.complete(null);
      }),
    );
    window.navigationState.addListener(onNavigation);
    try {
      await window.setOnUrlRequestCallback(handleUrl);
      if (!done.isCompleted) await window.launch(url);
      return await done.future;
    } finally {
      window.navigationState.removeListener(onNavigation);
      // The plugin ignores close requests for windows already closed by the user.
      unawaited(
        window.close().catchError((Object e, StackTrace st) {
          appLogger.warning('Could not close the Linux webview', e, st);
        }),
      );
    }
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
    bool allowLocalhost = false,
  }) async {
    try {
      final normalizedUrl = normalizeWebviewUrl(url);
      if (!isSupportedWebviewUrl(normalizedUrl)) {
        appLogger.error("Invalid webview URL");
        if (throwOnError) throw ArgumentError('Invalid webview URL');
        return null;
      }

      final T? result;
      switch (Platform.operatingSystem) {
        case 'android':
        case 'ios':
        case 'macos':
        case 'windows':
          result = await appRouter.push<T>(
            AppWebview(
              title: title ?? '',
              url: normalizedUrl,
              observer: observer,
              allowLocalhost: allowLocalhost,
            ),
          );

        case 'linux':
          result = await openLinuxWebview<T>(
            await WebviewWindow.create(),
            normalizedUrl,
            allowLocalhost: allowLocalhost,
          );

        default:
          throw UnsupportedError(
            'Platform ${Platform.operatingSystem} is not supported',
          );
      }
      if (result != null) onWebviewResult?.call(result);
      return result;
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
