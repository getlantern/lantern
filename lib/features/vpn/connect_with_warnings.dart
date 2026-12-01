import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:fpdart/fpdart.dart' show Either;
import 'package:lantern/core/common/common.dart';
import 'package:lantern/lantern/lantern_service_notifier.dart';
import 'package:material_ui/material_ui.dart';

typedef VpnConnectAttempt = Future<Either<Failure, String>> Function(
  bool skipConflictCheck,
  bool skipLocalNetworkCheck,
);

/// Retries a connection only for the warnings the user explicitly accepts.
Future<bool> connectWithWarnings(
  BuildContext context,
  WidgetRef ref,
  VpnConnectAttempt attempt,
) async {
  var skipConflictCheck = false;
  var skipLocalNetworkCheck = false;
  while (context.mounted) {
    final result = await attempt(skipConflictCheck, skipLocalNetworkCheck);
    final failure = result.getLeft().toNullable();
    if (failure == null) return true;
    if (!context.mounted) return false;

    var confirmed = false;
    final navigator = Navigator.of(context, rootNavigator: true);
    void connectAnyway() {
      confirmed = true;
      navigator.pop();
    }

    if (failure is LocalNetworkDeniedFailure && !skipLocalNetworkCheck) {
      await AppDialog.localNetworkDeniedDialog(
        context: context,
        onOpenSettings: ref.read(lanternServiceProvider).openAppSettings,
        onConnectAnyway: connectAnyway,
      );
      skipLocalNetworkCheck = confirmed;
    } else if (failure is VpnConflictFailure && !skipConflictCheck) {
      await AppDialog.vpnConflictDialog(
        context: context,
        onConnectAnyway: connectAnyway,
      );
      skipConflictCheck = confirmed;
    } else {
      context.showSnackBar(failure.localizedErrorMessage);
      appLogger.error('VPN connection failed: ${failure.error}');
      return false;
    }
    if (!confirmed) return false;
  }
  return false;
}
