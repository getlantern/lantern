import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:fpdart/fpdart.dart' show Either;
import 'package:lantern/core/common/common.dart';
import 'package:lantern/features/vpn/service_repair.dart';
import 'package:lantern/lantern/lantern_service_notifier.dart';
import 'package:material_ui/material_ui.dart';

typedef VpnConnectAttempt =
    Future<Either<Failure, String>> Function(bool skipConflictCheck);

/// Handles connection warnings and retries after a confirmed service repair or VPN conflict.
Future<bool> connectWithWarnings(
  BuildContext context,
  WidgetRef ref,
  VpnConnectAttempt attempt,
) async {
  var skipConflictCheck = false;
  while (context.mounted) {
    final result = await attempt(skipConflictCheck);
    final failure = result.getLeft().toNullable();
    if (failure == null) return true;
    if (!context.mounted) return false;

    if (failure is ServiceUnavailableFailure) {
      if (!await repairLanternService(
        context,
        ref.read(lanternServiceProvider),
      )) {
        return false;
      }
      continue;
    }
    if (failure is LocalNetworkDeniedFailure) {
      await AppDialog.localNetworkDeniedDialog(
        context: context,
        onOpenSettings: ref.read(lanternServiceProvider).openAppSettings,
      );
      return false;
    }
    if (failure is! VpnConflictFailure || skipConflictCheck) {
      context.showSnackBar(failure.localizedErrorMessage);
      appLogger.error('VPN connection failed: ${failure.error}');
      return false;
    }

    final navigator = Navigator.of(context, rootNavigator: true);
    await AppDialog.vpnConflictDialog(
      context: context,
      onConnectAnyway: () {
        skipConflictCheck = true;
        navigator.pop();
      },
    );
    if (!skipConflictCheck) return false;
  }
  return false;
}
