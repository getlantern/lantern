import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:lantern/core/common/common.dart';
import 'package:lantern/core/models/app_event.dart';
import 'package:lantern/core/models/feature_flags.dart';
import 'package:lantern/core/models/notification_event.dart';
import 'package:lantern/core/router/router.dart';
import 'package:lantern/core/services/injection_container.dart';
import 'package:lantern/core/services/local_storage_service.dart';
import 'package:lantern/core/services/notification_service.dart';
import 'package:lantern/core/utils/store_utils.dart';
import 'package:lantern/core/telemetry/telemetry.dart';
import 'package:lantern/lantern/lantern_service.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:pub_semver/pub_semver.dart';

enum AndroidSideloadUpdateCheckSource { startup, manual }

enum AndroidSideloadInstallStatus {
  installerStarted('installer_started'),
  permissionRequired('permission_required'),
  downloadRequired('download_required');

  const AndroidSideloadInstallStatus(this.tag);

  final String tag;
}

enum AndroidSideloadDownloadPhase { idle, downloading, ready, failed }

/// Where the update download stands, for the progress dialog and Settings.
class AndroidSideloadDownloadState {
  const AndroidSideloadDownloadState._(this.phase, this.update, this.progress);

  const AndroidSideloadDownloadState.idle()
    : this._(AndroidSideloadDownloadPhase.idle, null, null);

  AndroidSideloadDownloadState.downloading(
    AndroidSideloadUpdate update, [
    double? progress,
  ]) : this._(AndroidSideloadDownloadPhase.downloading, update, progress);

  AndroidSideloadDownloadState.ready(AndroidSideloadUpdate update)
    : this._(AndroidSideloadDownloadPhase.ready, update, null);

  final AndroidSideloadDownloadPhase phase;
  final AndroidSideloadUpdate? update;

  /// 0 to 1, or null while the download size is unknown.
  final double? progress;

  int? get percent => progress == null ? null : (progress! * 100).floor();

  /// Parses the state JSON the native installer sends; null when unusable.
  static AndroidSideloadDownloadState? tryParse(String message) {
    try {
      final json = jsonDecode(message);
      if (json is! Map<String, dynamic>) return null;
      final phase = AndroidSideloadDownloadPhase.values
          .asNameMap()[json['phase']];
      if (phase == null) return null;
      if (phase == AndroidSideloadDownloadPhase.idle) {
        return const AndroidSideloadDownloadState.idle();
      }
      final downloaded = json['downloaded'];
      final total = json['total'];
      final progress = downloaded is num && total is num && total > 0
          ? (downloaded / total).clamp(0.0, 1.0).toDouble()
          : null;
      return AndroidSideloadDownloadState._(
        phase,
        AndroidSideloadUpdate.fromJson(json),
        phase == AndroidSideloadDownloadPhase.downloading ? progress : null,
      );
    } catch (_) {
      return null;
    }
  }
}

const androidSideloadUpdateEventType = 'sideload-update';

/// The native installer calls. Tests replace it.
class AndroidSideloadPlatform {
  const AndroidSideloadPlatform();

  Future<bool> canInstall() async =>
      await _sideloadMethodChannel.invokeMethod<bool>(
        'canInstallSideloadUpdates',
      ) ??
      false;

  Future<void> openInstallSettings() =>
      _sideloadMethodChannel.invokeMethod<void>('openSideloadInstallSettings');

  Future<String> state() async =>
      await _sideloadMethodChannel.invokeMethod<String>(
        'sideloadUpdateState',
      ) ??
      '';

  Future<void> download(AndroidSideloadUpdate update) => _sideloadMethodChannel
      .invokeMethod<void>('downloadSideloadUpdate', _arguments(update));

  Future<String> install(AndroidSideloadUpdate update) async =>
      await _sideloadMethodChannel.invokeMethod<String>(
        'installSideloadUpdate',
        _arguments(update),
      ) ??
      '';

  Map<String, String> _arguments(AndroidSideloadUpdate update) => {
    'url': update.url,
    'checksum': update.checksum,
    'version': update.version,
  };
}

class AndroidSideloadUpdater {
  AndroidSideloadUpdater({
    http.Client? httpClient,
    AndroidSideloadPlatform platform = const AndroidSideloadPlatform(),
    Stream<AppEvent>? appEvents,
    bool Function()? isForeground,
  }) : _httpClient = httpClient,
       _platform = platform,
       _appEvents = appEvents,
       _isForeground = isForeground ?? _isAppForeground;

  static const firstPromptDelay = Duration(seconds: 45);
  static const startupCheckThrottle = Duration(days: 1);
  static const requestTimeout = Duration(seconds: 20);
  static const readyNoticeDuration = Duration(seconds: 10);
  static const _lastStartupCheckAtKey =
      'android_sideload_update_last_startup_check_at';

  final Uri endpoint = Uri.parse(AppUrls.androidSideloadUpdateEndpoint);
  final http.Client? _httpClient;
  final AndroidSideloadPlatform _platform;
  final Stream<AppEvent>? _appEvents;
  final bool Function() _isForeground;

  final ValueNotifier<AndroidSideloadDownloadState> downloadState =
      ValueNotifier(const AndroidSideloadDownloadState.idle());

  bool _initialized = false;
  String? _lastPromptedVersion;
  StreamSubscription<AppEvent>? _eventSubscription;
  AndroidSideloadUpdate? _awaitingPermission;
  bool _starting = false;
  // A Dart call to the native installer is in flight and handles its own result.
  bool _nativeCallActive = false;
  // Native state events seen, to spot a state reply that is older than one.
  int _nativeEvents = 0;
  bool _readyNoticePending = false;
  // Identity of the open progress dialog, and its route once built.
  Object? _progressDialog;
  ModalRoute<Object?>? _progressRoute;

  bool get _progressDialogOpen => _progressDialog != null;

  /// Schedules the first throttled startup update check after a short delay.
  /// Runs once per instance and is a no-op when the updater is disabled.
  Future<void> init(Map<String, dynamic> flags) async {
    if (_initialized) return;
    _initialized = true;
    if (!isEnabled(flags)) return;

    unawaited(restoreDownloadState());
    unawaited(
      Future<void>.delayed(firstPromptDelay, () async {
        if (_readyNoticePending) _showReadySnackbar();
        try {
          await checkForUpdate(
            promptIfAvailable: true,
            source: AndroidSideloadUpdateCheckSource.startup,
            respectStartupThrottle: true,
          );
        } catch (e, st) {
          appLogger.error('Failed to check for Android sideload update', e, st);
        }
      }),
    );
  }

  /// Whether sideload auto-updates should run, based on build type and flags.
  bool isEnabled(Map<String, dynamic> flags, {bool logDisabled = false}) {
    if (!isSupportedSideloadBuild) return false;
    if (!flags.getBool(FeatureFlag.autoUpdateEnabled, defaultValue: true)) {
      if (!logDisabled) {
        appLogger.info(
          'Android sideload updater disabled by autoUpdateEnabled',
        );
      }
      return false;
    }
    if (!flags.getBool(
      FeatureFlag.androidSideloadAutoUpdateEnabled,
      defaultValue: AppBuildInfo.buildType == 'beta',
    )) {
      if (!logDisabled) {
        appLogger.info(
          'Android sideload updater disabled by rollout feature flag',
        );
      }
      return false;
    }
    return true;
  }

  bool get isSupportedSideloadBuild {
    if (kIsWeb || !Platform.isAndroid) return false;
    if (kDebugMode) return false;
    // Stealth builds de-brand the update endpoint, so it no longer points at
    // the update service.
    if (!AppBuildInfo.enableAutoUpdate) return false;
    return _isSideLoaded();
  }

  /// Queries the update endpoint and returns a newer [AndroidSideloadUpdate],
  /// or null when none is available. Optionally prompts the user to install it.
  Future<AndroidSideloadUpdate?> checkForUpdate({
    bool promptIfAvailable = true,
    AndroidSideloadUpdateCheckSource source =
        AndroidSideloadUpdateCheckSource.manual,
    bool respectStartupThrottle = false,
  }) async {
    if (!isSupportedSideloadBuild) {
      return null;
    }

    appLogger.info(
      'Initiating Android sideload update check (source=${source.name})',
    );
    if (respectStartupThrottle && !_isStartupCheckDue()) {
      appLogger.info(
        'Skipping Android sideload update check due to startup throttle',
      );
      _trackCheckResult(source: source, result: 'skipped_throttled');
      return null;
    }

    if (respectStartupThrottle) {
      await _markStartupCheckAttempted();
    }

    // User-initiated checks show a loading overlay and a result dialog for
    // every outcome; background startup checks stay silent.
    final isManual = source == AndroidSideloadUpdateCheckSource.manual;
    if (isManual && _isDownloading) {
      _showProgressDialog();
      return null;
    }
    if (isManual) _showLoading();

    appLogger.info(
      'Checking for Android sideload update (source=${source.name})',
    );
    try {
      final packageInfo = await PackageInfo.fromPlatform();
      final androidInfo = await DeviceInfoPlugin().androidInfo;
      final response = await _fetchUpdate(packageInfo, androidInfo);

      // No payload, or the offered build isn't newer: we're up to date.
      if (response == null ||
          !isAndroidUpdateVersionNewer(response.version, packageInfo.version)) {
        appLogger.info(
          'Android sideload check: already up to date '
          '(current ${packageInfo.version})',
        );
        _trackCheckResult(
          source: source,
          result: response == null ? 'no_update' : 'not_newer',
          version: response?.version,
        );
        if (isManual) {
          _hideLoading();
          _showUpToDateDialog(packageInfo.version);
        }
        return null;
      }

      appLogger.info(
        'Android sideload update available: ${response.version} '
        '(current ${packageInfo.version})',
      );
      _trackCheckResult(
        source: source,
        result: 'update_available',
        version: response.version,
      );
      Telemetry.track(AndroidSideloadUpdateTelemetryEvent.updateAvailable, {
        'source': source.name,
        'version': response.version,
      });

      // Dismiss the loader before the prompt dialog so they don't overlap.
      if (isManual) _hideLoading();
      if (promptIfAvailable) {
        await _promptUpdate(response, forcePrompt: isManual);
      }
      return response;
    } catch (e) {
      _trackCheckResult(
        source: source,
        result: 'failed',
        error: androidSideloadErrorDescription(e),
      );

      if (isManual) {
        _hideLoading();
        _showCheckFailedDialog();
        return null;
      }
      rethrow;
    }
  }

  /// Posts the current build/device info to the endpoint and parses the
  /// response. Returns null on HTTP 204 (no update available).
  Future<AndroidSideloadUpdate?> _fetchUpdate(
    PackageInfo packageInfo,
    AndroidDeviceInfo androidInfo,
  ) async {
    final body = jsonEncode(
      androidSideloadUpdateRequestBody(
        appVersion: packageInfo.version,
        buildNumber: packageInfo.buildNumber,
        osVersion: androidInfo.version.release,
        supportedAbis: androidInfo.supportedAbis,
        buildType: AppBuildInfo.buildType,
      ),
    );

    final ownsClient = _httpClient == null;
    final client = _httpClient ?? http.Client();
    try {
      final response = await client
          .post(
            endpoint,
            headers: const {
              'Content-Type': 'application/json',
              'Accept': 'application/json',
            },
            body: body,
          )
          .timeout(requestTimeout);

      if (response.statusCode == 204) {
        appLogger.info('No Android sideload update available');
        return null;
      }
      if (response.statusCode != 200) {
        throw HttpException(
          'Android sideload update check failed with '
          '${response.statusCode}: ${response.body}',
          uri: endpoint,
        );
      }
      final decoded = jsonDecode(response.body);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Update response is not a JSON object');
      }
      return AndroidSideloadUpdate.fromJson(decoded);
    } finally {
      if (ownsClient) client.close();
    }
  }

  /// Routes an available [update] to the on-screen dialog, falling back to a
  /// notification when no UI context is available. Skips repeat prompts for the
  /// same version unless [forcePrompt] is set.
  Future<void> _promptUpdate(
    AndroidSideloadUpdate update, {
    bool forcePrompt = false,
  }) async {
    if (_isDownloading) return;
    if (!forcePrompt && _lastPromptedVersion == update.version) return;
    _lastPromptedVersion = update.version;

    final context = appRouter.navigatorKey.currentContext;
    if (context == null || !context.mounted) {
      await _showUpdateNotification(update);
      return;
    }
    _showUpdateAvailableDialog(update);
  }

  void _showUpdateAvailableDialog(AndroidSideloadUpdate update) {
    final context = _context;
    if (context == null) return;
    final state = downloadState.value;
    final downloaded =
        state.phase == AndroidSideloadDownloadPhase.ready &&
        state.update?.checksum == update.checksum;
    AppDialog.show(
      context: context,
      title: (downloaded ? 'update_downloaded' : 'update_available').i18n,
      body:
          (downloaded ? 'update_ready_to_install' : 'update_available_version')
              .i18n
              .fill([update.version]),
      primaryLabel: (downloaded ? 'install' : 'update_now').i18n,
      onPrimaryPressed: () => unawaited(startUpdate(update)),
      secondaryLabel: 'later'.i18n,
    );
  }

  void _showUpToDateDialog(String currentVersion) {
    final context = appRouter.navigatorKey.currentContext;
    if (context == null || !context.mounted) return;
    AppDialog.dialog(
      context: context,
      title: 'up_to_date'.i18n,
      content: 'running_latest_version'.i18n.fill([currentVersion]),
    );
  }

  void _showCheckFailedDialog() {
    final context = appRouter.navigatorKey.currentContext;
    if (context == null || !context.mounted) return;
    AppDialog.dialog(
      context: context,
      title: 'couldnt_check_for_updates'.i18n,
      content: 'check_connection_and_retry'.i18n,
      action: 'ok'.i18n,
      onPressed: () {
        appRouter.maybePop();
      },
    );
  }

  /// Posts a local notification advertising the available [update].
  Future<void> _showUpdateNotification(AndroidSideloadUpdate update) async {
    if (!sl.isRegistered<NotificationService>()) return;
    await sl<NotificationService>().showNotification(
      id: NotificationEvent.updateAvailable.id,
      title: 'update_available'.i18n,
      body: 'android_sideload_update_available_message'.i18n.fill([
        update.version,
      ]),
      payload: update.url,
    );
  }

  bool get _isDownloading =>
      downloadState.value.phase == AndroidSideloadDownloadPhase.downloading;

  /// Downloads [update] and opens Android's installer, asking for the install
  /// permission first. A repeat call while one is running only shows progress.
  Future<void> startUpdate(AndroidSideloadUpdate update) async {
    if (_isDownloading) {
      _showProgressDialog();
      return;
    }
    if (_starting) return;
    _starting = true;
    _listenForEvents();
    appLogger.info('Installing Android sideload update ${update.version}');
    try {
      if (!await _platform.canInstall()) {
        _onPermissionRequired(update);
        return;
      }

      final current = downloadState.value;
      final downloaded =
          current.phase == AndroidSideloadDownloadPhase.ready &&
          current.update?.checksum == update.checksum;
      _nativeCallActive = true;
      final downloadRequired =
          AndroidSideloadInstallStatus.downloadRequired.tag;
      // A kept download that has gone missing is downloaded again.
      var status = downloaded
          ? await _platform.install(update)
          : downloadRequired;
      if (status == downloadRequired) {
        downloadState.value = AndroidSideloadDownloadState.downloading(update);
        _showProgressDialog();
        await _platform.download(update);
        downloadState.value = AndroidSideloadDownloadState.ready(update);
        // Hidden or in the background: the user picks when to install.
        if (!_progressDialogOpen || !_isForeground()) {
          _closeProgressDialog();
          await _announceReady();
          return;
        }
        status = await _platform.install(update);
      }
      _closeProgressDialog();
      if (status == downloadRequired) {
        throw StateError('Downloaded update is missing');
      }
      if (status == AndroidSideloadInstallStatus.permissionRequired.tag) {
        _onPermissionRequired(update);
        return;
      }
      if (status == AndroidSideloadInstallStatus.installerStarted.tag) {
        appLogger.info(
          'Android sideload installer launched for ${update.version}',
        );
        Telemetry.track(AndroidSideloadUpdateTelemetryEvent.installerLaunched, {
          'version': update.version,
        });
      }
    } catch (e, st) {
      downloadState.value = const AndroidSideloadDownloadState.idle();
      _closeProgressDialog();
      Telemetry.track(androidSideloadInstallFailureTelemetryEvent(e), {
        'version': update.version,
        'error': androidSideloadErrorDescription(e),
      });
      appLogger.error('Failed to install Android sideload update', e, st);
      _showInstallFailedDialog(update);
    } finally {
      _starting = false;
      _nativeCallActive = false;
    }
  }

  /// Continues an update that was waiting on the install permission, or shows
  /// the "update downloaded" notice. Call when the app returns to the front.
  Future<void> onAppResumed() async {
    final update = _awaitingPermission;
    _awaitingPermission = null;
    try {
      if (update != null && await _platform.canInstall()) {
        await startUpdate(update);
        return;
      }
    } catch (e, st) {
      appLogger.error('Failed to resume Android sideload update', e, st);
    }
    if (_readyNoticePending) _showReadySnackbar();
  }

  /// Opens Android's "install unknown apps" page for Lantern.
  @visibleForTesting
  Future<void> openInstallSettings(AndroidSideloadUpdate update) async {
    // Continue this update when the user comes back.
    _awaitingPermission = update;
    try {
      await _platform.openInstallSettings();
    } catch (e, st) {
      appLogger.error('Failed to open install permission settings', e, st);
    }
  }

  void _onPermissionRequired(AndroidSideloadUpdate update) {
    appLogger.info('Android sideload install needs unknown-sources permission');
    Telemetry.track(
      AndroidSideloadUpdateTelemetryEvent.installerPermissionRequired,
      {'version': update.version},
    );
    final context = _context;
    if (context == null) return;
    AppDialog.show(
      context: context,
      title: 'allow_unknown_app_installs'.i18n,
      body: 'android_sideload_install_permission_message'.i18n,
      primaryLabel: 'allow'.i18n,
      onPrimaryPressed: () => unawaited(openInstallSettings(update)),
      secondaryLabel: 'not_now'.i18n,
    );
  }

  void _showInstallFailedDialog(AndroidSideloadUpdate update) {
    final context = _context;
    if (context == null) return;
    AppDialog.show(
      context: context,
      title: 'error_install_update'.i18n,
      body: 'android_sideload_install_failed_message'.i18n,
      primaryLabel: 'retry'.i18n,
      onPrimaryPressed: () => unawaited(startUpdate(update)),
      secondaryLabel: 'cancel'.i18n,
    );
  }

  /// Shows download progress. Hiding it leaves the download running.
  void _showProgressDialog() {
    if (_progressDialogOpen) return;
    final context = _context;
    if (context == null) return;
    final dialog = Object();
    _progressDialog = dialog;
    final textTheme = Theme.of(context).textTheme;
    unawaited(
      AppDialog.show(
        context: context,
        title: 'update_downloading'.i18n,
        body: 'update_download_continues'.i18n,
        primaryLabel: 'hide'.i18n,
        content: Builder(
          builder: (dialogContext) {
            final route = ModalRoute.of(dialogContext);
            if (!identical(_progressDialog, dialog)) {
              // Closed before its first frame.
              WidgetsBinding.instance.addPostFrameCallback(
                (_) => _removeRoute(route),
              );
              return const SizedBox.shrink();
            }
            _progressRoute = route;
            return ValueListenableBuilder<AndroidSideloadDownloadState>(
              valueListenable: downloadState,
              builder: (context, state, _) {
                final done = state.phase == AndroidSideloadDownloadPhase.ready;
                final percent = done ? 100 : state.percent;
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SizedBox(height: defaultSize),
                    LinearProgressIndicator(
                      value: done ? 1 : state.progress,
                      minHeight: 8,
                      borderRadius: const BorderRadius.all(Radius.circular(8)),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      percent == null ? '' : '$percent%',
                      style: textTheme.labelMedium,
                      textAlign: TextAlign.end,
                    ),
                  ],
                );
              },
            );
          },
        ),
      ).whenComplete(() {
        if (!identical(_progressDialog, dialog)) return;
        _progressDialog = null;
        _progressRoute = null;
      }),
    );
  }

  void _closeProgressDialog() {
    final route = _progressRoute;
    _progressDialog = null;
    _progressRoute = null;
    _removeRoute(route);
  }

  // Removes this route only; another dialog may be on top of it.
  void _removeRoute(ModalRoute<Object?>? route) {
    if (route != null && route.isActive) route.navigator?.removeRoute(route);
  }

  /// Tells the user a downloaded update is waiting: a snackbar in the app, or
  /// a notification when the app is in the background.
  Future<void> _announceReady() async {
    _readyNoticePending = true;
    if (_isForeground()) {
      _showReadySnackbar();
      return;
    }
    if (!sl.isRegistered<NotificationService>()) return;
    await sl<NotificationService>().showNotification(
      id: NotificationEvent.updateAvailable.id,
      title: 'update_downloaded'.i18n,
      body: 'update_tap_to_install'.i18n,
    );
  }

  void _showReadySnackbar() {
    final state = downloadState.value;
    final update = state.update;
    final context = _context;
    // Off screen it stays pending, and the notification stays up.
    if (state.phase != AndroidSideloadDownloadPhase.ready ||
        update == null ||
        context == null ||
        !_isForeground()) {
      return;
    }
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    _readyNoticePending = false;
    if (sl.isRegistered<NotificationService>()) {
      unawaited(
        sl<NotificationService>().cancelNotification(
          NotificationEvent.updateAvailable.id,
        ),
      );
    }
    final textTheme = Theme.of(context).textTheme;
    messenger
        .showSnackBar(
          SnackBar(
            behavior: SnackBarBehavior.floating,
            backgroundColor: context.bgElevated,
            elevation: 6,
            duration: readyNoticeDuration,
            padding: const EdgeInsetsDirectional.fromSTEB(16, 12, 12, 12),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
              side: BorderSide(color: context.borderInput),
            ),
            content: Row(
              children: [
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'update_downloaded'.i18n,
                        style: textTheme.titleMedium!.copyWith(
                          color: context.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        'update_ready_to_install'.i18n.fill([update.version]),
                        style: textTheme.labelMedium!.copyWith(
                          color: context.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                PrimaryButton(
                  label: 'install'.i18n,
                  expanded: false,
                  onPressed: () {
                    messenger.hideCurrentSnackBar();
                    unawaited(startUpdate(update));
                  },
                ),
              ],
            ),
          ),
        )
        .closed
        .then((reason) {
          // Timed out unseen: show it again next time the app is opened.
          if (reason == SnackBarClosedReason.timeout) {
            _readyNoticePending = true;
          }
        });
  }

  /// Picks up a download the native side kept running while Flutter restarted.
  @visibleForTesting
  Future<void> restoreDownloadState() async {
    _listenForEvents();
    try {
      final seen = _nativeEvents;
      final state = AndroidSideloadDownloadState.tryParse(
        await _platform.state(),
      );
      // An event that arrived meanwhile is newer than this reply.
      if (state != null && seen == _nativeEvents) _applyNativeState(state);
    } catch (e, st) {
      appLogger.error('Failed to read Android sideload update state', e, st);
    }
  }

  void _listenForEvents() {
    if (_eventSubscription != null) return;
    final events =
        _appEvents ??
        (sl.isRegistered<LanternService>()
            ? sl<LanternService>().watchAppEvents()
            : null);
    _eventSubscription = events?.listen((event) {
      if (event.eventType != androidSideloadUpdateEventType) return;
      _nativeEvents++;
      final state = AndroidSideloadDownloadState.tryParse(event.message);
      if (state != null) _applyNativeState(state);
    }, onError: (Object _) {});
  }

  void _applyNativeState(AndroidSideloadDownloadState state) {
    switch (state.phase) {
      case AndroidSideloadDownloadPhase.downloading:
        // A late progress event must not undo a finished download.
        final current = downloadState.value;
        if (current.phase == AndroidSideloadDownloadPhase.ready &&
            current.update?.checksum == state.update?.checksum) {
          return;
        }
        downloadState.value = state;
      case AndroidSideloadDownloadPhase.ready:
        if (_nativeCallActive) return;
        final watching = _progressDialogOpen && _isForeground();
        downloadState.value = state;
        _closeProgressDialog();
        unawaited(watching ? startUpdate(state.update!) : _announceReady());
      case AndroidSideloadDownloadPhase.failed:
      case AndroidSideloadDownloadPhase.idle:
        if (_nativeCallActive) return;
        final watching = _progressDialogOpen;
        downloadState.value = const AndroidSideloadDownloadState.idle();
        _closeProgressDialog();
        final update = state.update;
        if (update != null && (watching || _isForeground())) {
          _showInstallFailedDialog(update);
        }
    }
  }

  BuildContext? get _context {
    if (!sl.isRegistered<AppRouter>()) return null;
    final context = appRouter.navigatorKey.currentContext;
    return context != null && context.mounted ? context : null;
  }

  /// Shows the global loading overlay using the active navigator context.
  void _showLoading() {
    final context = appRouter.navigatorKey.currentContext;
    if (context == null || !context.mounted) return;
    context.showLoadingDialog();
  }

  /// Hides the global loading overlay if a navigator context is available.
  void _hideLoading() {
    final context = appRouter.navigatorKey.currentContext;
    if (context == null || !context.mounted) return;
    context.hideLoadingDialog();
  }

  /// Whether enough time has passed since the last startup check to run again.
  bool _isStartupCheckDue() {
    return isAndroidSideloadStartupCheckDue(
      now: DateTime.now(),
      lastCheckAt: _storage?.getString(_lastStartupCheckAtKey),
      throttle: startupCheckThrottle,
    );
  }

  /// Records the current time as the last startup check, for throttling.
  Future<void> _markStartupCheckAttempted() async {
    await _storage?.setString(
      _lastStartupCheckAtKey,
      DateTime.now().toUtc().toIso8601String(),
    );
  }

  void _trackCheckResult({
    required AndroidSideloadUpdateCheckSource source,
    required String result,
    String? version,
    String? error,
  }) {
    Telemetry.track(AndroidSideloadUpdateTelemetryEvent.checkResult, {
      'source': source.name,
      'result': result,
      'version': version,
      'error': error,
    });
  }

  LocalStorageService? get _storage =>
      sl.isRegistered<LocalStorageService>() ? sl<LocalStorageService>() : null;

  /// Whether the running app was sideloaded rather than store-installed.
  bool _isSideLoaded() {
    if (!sl.isRegistered<StoreUtils>()) return false;
    return sl<StoreUtils>().isSideLoaded();
  }
}

const _sideloadMethodChannel = MethodChannel('org.getlantern.lantern/method');

bool _isAppForeground() {
  final state = WidgetsBinding.instance.lifecycleState;
  return state == null || state == AppLifecycleState.resumed;
}

/// The Settings row's status line for [state], or null when there is none.
String? androidSideloadDownloadLabel(AndroidSideloadDownloadState state) {
  switch (state.phase) {
    case AndroidSideloadDownloadPhase.downloading:
      final percent = state.percent;
      return percent == null
          ? 'update_downloading'.i18n
          : 'update_downloading_percent'.i18n.fill(['$percent%']);
    case AndroidSideloadDownloadPhase.ready:
      return 'update_ready_to_install'.i18n.fill([state.update!.version]);
    case AndroidSideloadDownloadPhase.idle:
    case AndroidSideloadDownloadPhase.failed:
      return null;
  }
}

/// Returns true when [now] is at least [throttle] past [lastCheckAt]
/// (treating a missing or unparseable timestamp as due).
bool isAndroidSideloadStartupCheckDue({
  required DateTime now,
  required String? lastCheckAt,
  Duration throttle = AndroidSideloadUpdater.startupCheckThrottle,
}) {
  if (lastCheckAt == null || lastCheckAt.trim().isEmpty) return true;
  final previous = DateTime.tryParse(lastCheckAt);
  if (previous == null) return true;
  final elapsed = now.toUtc().difference(previous.toUtc());
  if (elapsed.isNegative) return false;
  return elapsed >= throttle;
}

/// Classifies an install [error] into the matching failure telemetry event
/// (checksum, download, or generic install failure).
AndroidSideloadUpdateTelemetryEvent androidSideloadInstallFailureTelemetryEvent(
  Object error,
) {
  final description = androidSideloadErrorDescription(error).toLowerCase();
  if (description.contains('checksum')) {
    return AndroidSideloadUpdateTelemetryEvent.checksumFailed;
  }
  if (description.contains('download') ||
      description.contains('http') ||
      description.contains('url must use https') ||
      description.contains('unable to create update cache') ||
      description.contains('unable to finalize')) {
    return AndroidSideloadUpdateTelemetryEvent.downloadFailed;
  }
  return AndroidSideloadUpdateTelemetryEvent.installFailed;
}

/// Extracts a human-readable message from an [error], unwrapping
/// [PlatformException]s to their message or code.
String androidSideloadErrorDescription(Object error) {
  if (error is PlatformException) {
    return error.message ?? error.code;
  }
  return error.toString();
}

class AndroidSideloadUpdate {
  AndroidSideloadUpdate({
    required this.url,
    required this.version,
    required this.checksum,
  });

  final String url;
  final String version;
  final String checksum;

  factory AndroidSideloadUpdate.fromJson(Map<String, dynamic> json) {
    String requireNonEmpty(String key) {
      final value = json[key];
      if (value is! String || value.trim().isEmpty) {
        throw FormatException('Update response missing $key');
      }
      return value;
    }

    final patchType = (json['patch_type'] as String?) ?? '';
    if (patchType.isNotEmpty) {
      throw FormatException(
        'Android sideload updates must be full APK downloads, got $patchType',
      );
    }

    final url = requireNonEmpty('url');
    final version = requireNonEmpty('version');
    final checksum = requireNonEmpty('checksum');

    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) {
      throw FormatException('Update URL must be HTTPS: $url');
    }

    return AndroidSideloadUpdate(
      url: url,
      version: version,
      checksum: checksum,
    );
  }
}

/// Builds the JSON request body sent to the update endpoint for the current
/// app version, OS, and device ABIs.
Map<String, dynamic> androidSideloadUpdateRequestBody({
  required String appVersion,
  required String buildNumber,
  required String osVersion,
  required List<String> supportedAbis,
  required String buildType,
}) {
  return {
    'version': 1,
    'app_version': appVersion,
    'os_version': osVersion,
    'checksum': '',
    'tags': {
      'os': 'android',
      'arch': androidUpdateArchForAbis(supportedAbis),
      'channel': androidUpdateChannelForBuildType(buildType),
      'build_type': buildType,
      'build_number': buildNumber,
      'installer_source': 'sideload',
    },
  };
}

/// Maps the device's [supportedAbis] to the update arch tag (`arm64` or `arm`).
String androidUpdateArchForAbis(List<String> supportedAbis) {
  final normalized = supportedAbis.map((abi) => abi.toLowerCase()).toSet();
  if (normalized.contains('arm64-v8a')) return 'arm64';
  return 'arm';
}

/// Maps a [buildType] to its release channel (`beta`, `nightly`, or `stable`).
String androidUpdateChannelForBuildType(String buildType) {
  switch (buildType.toLowerCase()) {
    case 'beta':
      return 'beta';
    case 'nightly':
    case 'internal':
    case 'dev':
    case 'development':
      return 'nightly';
    default:
      return 'stable';
  }
}

/// Whether [candidate] is a strictly newer semver than [current]
/// (returns false if either version fails to parse).
bool isAndroidUpdateVersionNewer(String candidate, String current) {
  final candidateVersion = _tryParseVersion(candidate);
  final currentVersion = _tryParseVersion(current);
  if (candidateVersion == null || currentVersion == null) return false;
  return candidateVersion > currentVersion;
}

/// Parses [input] as a semver, stripping a leading `v`; null on failure.
Version? _tryParseVersion(String input) {
  var normalized = input.trim();
  if (normalized.startsWith('v') || normalized.startsWith('V')) {
    normalized = normalized.substring(1);
  }
  try {
    return Version.parse(normalized);
  } on FormatException {
    return null;
  }
}
