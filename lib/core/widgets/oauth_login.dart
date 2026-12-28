import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:lantern/core/models/device_limit_authorization.dart';
import 'package:lantern/core/models/user.dart';
import 'package:lantern/core/utils/country_code.dart';
import 'package:lantern/core/utils/deeplink_utils.dart';
import 'package:lantern/core/widgets/censored_dialog.dart';
import 'package:lantern/features/auth/device_limit_flow.dart';
import 'package:lantern/features/home/provider/country_code_notifier.dart';
import 'package:lantern/features/vpn/provider/vpn_notifier.dart';

import '../../features/auth/provider/auth_notifier.dart';
import '../common/common.dart';
import '../services/injection_container.dart' show sl;

/// Cloud preserves query parameters on returnTo. Bind the final browser
/// handoff to this sign-in, independently of the provider's own OAuth state.
Future<Map<String, dynamic>?> openDesktopOAuth(
  String url,
  Future<Map<String, dynamic>?> Function(String) open,
) async {
  const invalid = {'result': 'false', 'error': 'invalid_callback'};
  final login = Uri.tryParse(url);
  if (login == null) return invalid;
  final callback = Uri.tryParse(login.queryParameters['returnTo'] ?? '');
  if (callback == null || !callback.hasScheme) return invalid;
  final nonce = generateSecureNonce();
  final target = callback.replace(
    queryParameters: {...callback.queryParametersAll, 'app_state': nonce},
  );
  final request = login.replace(
    queryParameters: {
      ...login.queryParametersAll,
      'returnTo': target.toString(),
    },
  );
  final payload = await open(request.toString());
  if (payload == null) return null;
  if (payload['app_state'] != nonce) return invalid;
  return Map<String, dynamic>.of(payload)..remove('app_state');
}

class OAuthLogin extends HookConsumerWidget {
  // The desktop browser can stay open while a different sign-in button
  // is visible. Only one provider should own the callback at a time.
  static final _desktopSignIn = ValueNotifier(false);

  final SignUpMethodType methodType;
  final String? label;
  final Color? bgColor;
  final Color? foregroundColor;
  final bool? removeBorder;
  final Function(Map<String, dynamic> payload) onResult;

  const OAuthLogin({
    super.key,
    required this.methodType,
    this.label,
    required this.onResult,
    this.bgColor,
    this.foregroundColor,
    this.removeBorder,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final signingIn = useValueListenable(_desktopSignIn);
    if (methodType == SignUpMethodType.apple) {
      return SecondaryButton(
        label: label ?? 'continue_with_apple'.i18n,
        enabled: !signingIn,
        icon: AppImagePaths.apple,
        isTaller: true,
        bgColor: bgColor,
        removeBorder: removeBorder,
        foregroundColor: foregroundColor,
        onPressed: () => _handleSignIn(SignUpMethodType.apple, ref, context),
      );
    }
    return SecondaryButton(
      label: label ?? 'continue_with_google'.i18n,
      enabled: !signingIn,
      icon: AppImagePaths.google,
      isTaller: true,
      bgColor: bgColor,
      useThemeColor: false,
      removeBorder: removeBorder,
      foregroundColor: foregroundColor,
      onPressed: () => _handleSignIn(SignUpMethodType.google, ref, context),
    );
  }

  Future<void> _handleSignIn(
    SignUpMethodType type,
    WidgetRef ref,
    BuildContext context,
  ) async {
    final allowed = await _isRegionAllowed(ref, context);
    if (!allowed || !context.mounted || _desktopSignIn.value) return;
    if (!PlatformUtils.isDesktop) return oAuthLogin(type, ref, context);
    _desktopSignIn.value = true;
    try {
      await oAuthLogin(type, ref, context);
    } finally {
      _desktopSignIn.value = false;
    }
  }

  Future<bool> _isRegionAllowed(WidgetRef ref, BuildContext context) async {
    final vpnStatus = ref.read(vpnProvider);
    if (vpnStatus == VPNStatus.connected) return true;

    final country = ref.read(countryCodeProvider);

    // Proceed if country is unknown or not censored.
    if (country.isEmpty ||
        !CountryCode.censoredRegions.contains(country.toUpperCase())) {
      return true;
    }
    final proceed = await showDialog<bool>(
      context: context,
      builder: (_) => const CensoredDialog(),
    );
    return proceed ?? false;
  }

  Future<void> oAuthLogin(
    SignUpMethodType type,
    WidgetRef ref,
    BuildContext context,
  ) async {
    context.showLoadingDialog();
    final result = await ref.read(authProvider.notifier).oAuthLogin(type.name);
    if (!context.mounted) return;
    await result.fold<Future<void>>(
      (failure) async {
        context.hideLoadingDialog();
        context.showSnackBar(failure.localizedErrorMessage);
      },
      (url) async {
        context.hideLoadingDialog();
        if (PlatformUtils.isIOS) {
          await _signInInApp(type, ref, context, url);
        } else if (PlatformUtils.isMobile) {
          // listen to handle the deep link
          sl<DeepLinkCallbackManager>().registerHandler((result) {
            appLogger.debug('DeepLink result received: ${result != null}');
            if (result != null) {
              // Handle the deep link result here
              unawaited(
                _handleOAuthPayload(
                  type,
                  ref,
                  context,
                  Map<String, dynamic>.from(result as Map),
                ),
              );
            }
          });

          // Mobile sign-in needs the system browser for the deep link.
          UrlUtils.openWithSystemBrowser(url);
        } else {
          final route = ModalRoute.of(context);
          final payload = await openDesktopOAuth(
            url,
            (request) => UrlUtils.openWebview<Map<String, dynamic>>(
              request,
              title: type.name.capitalize,
            ),
          );
          if (payload == null || !context.mounted || route?.isCurrent != true) {
            return;
          }
          await _handleOAuthPayload(type, ref, context, payload);
        }
      },
    );
  }

  Future<void> _signInInApp(
    SignUpMethodType type,
    WidgetRef ref,
    BuildContext context,
    String url,
  ) async {
    final result = await ref.read(authProvider.notifier).authenticateInApp(url);
    final callback = result.getOrElse((_) {
      if (context.mounted) {
        context.showSnackBarError(oAuthSignInFailedKey.i18n);
      }
      return null;
    });
    if (callback == null || !isOAuthCallbackResult(callback)) return;
    if (!context.mounted) return;
    await _handleOAuthPayload(
      type,
      ref,
      context,
      Map<String, dynamic>.from(callback.queryParameters),
    );
  }

  /// Success carries `token`; `result=false` carries `device[...]` (device
  /// limit, handled via the removal flow) or `error` (shown to the user).
  Future<void> _handleOAuthPayload(
    SignUpMethodType type,
    WidgetRef ref,
    BuildContext context,
    Map<String, dynamic> payload,
  ) async {
    if (payload['result'] != 'false') {
      onResult(payload);
      return;
    }
    final devices = _devicesFromPayload(payload);
    if (devices.isEmpty) {
      final code = payload['error']?.toString() ?? '';
      appLogger.error(
        'OAuth login failed: ${code.isEmpty ? 'no error code' : code}',
      );
      if (context.mounted) {
        context.showSnackBarError(oAuthErrorMessageKey(code).i18n);
      }
      return;
    }
    appLogger.warning(
      'OAuth login hit device limit (${devices.length} devices), '
      'starting device flow',
    );
    final token = payload['token'];
    if (token is! String || token.isEmpty) {
      appLogger.error(
        'OAuth device-limit callback payload is missing the account token',
      );
      if (context.mounted) {
        context.showSnackBar('it_looks_like_something_went_wrong'.i18n);
      }
      return;
    }
    final auth = ref.read(authProvider.notifier);
    final authorization = DeviceLimitAuthorization.oauth(token);
    await startDeviceLimitFlow(devices, () async {
      if (!context.mounted) return;
      await oAuthLogin(type, ref, context);
    }, removeDevice: (id) => auth.removeDeviceForLogin(id, authorization));
  }

  static final _devicePattern = RegExp(r'^device\[(.+)\]$');

  List<DeviceModel> _devicesFromPayload(Map<String, dynamic> payload) {
    final devices = <DeviceModel>[];
    payload.forEach((key, value) {
      final match = _devicePattern.firstMatch(key);
      if (match != null) {
        devices.add(
          DeviceModel(
            deviceId: match.group(1)!,
            name: value?.toString() ?? '',
            created: 0,
          ),
        );
      }
    });
    return devices;
  }
}
