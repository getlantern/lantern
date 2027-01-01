import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lantern/core/models/app_event.dart';
import 'package:lantern/core/telemetry/telemetry.dart';
import 'package:lantern/core/updater/android_sideload_updater.dart';

void main() {
  group('androidSideloadUpdateRequestBody', () {
    test('builds the update contract expected by lantern-cloud', () {
      final body = androidSideloadUpdateRequestBody(
        appVersion: '9.0.28',
        buildNumber: '95',
        osVersion: '15',
        supportedAbis: const ['arm64-v8a', 'armeabi-v7a'],
        buildType: 'production',
      );

      expect(body['version'], 1);
      expect(body['app_version'], '9.0.28');
      expect(body['os_version'], '15');
      expect(body['checksum'], '');
      expect(body['tags'], containsPair('installer_source', 'sideload'));
      expect(body['tags'], containsPair('os', 'android'));
      expect(body['tags'], containsPair('arch', 'arm64'));
      expect(body['tags'], containsPair('channel', 'stable'));
      expect(body['tags'], containsPair('build_number', '95'));
    });
  });

  group('androidUpdateArchForAbis', () {
    test('prefers arm64 when present', () {
      expect(androidUpdateArchForAbis(['arm64-v8a', 'armeabi-v7a']), 'arm64');
    });

    test('falls back to arm for shared APK indexing', () {
      expect(androidUpdateArchForAbis(['x86_64']), 'arm');
      expect(androidUpdateArchForAbis([]), 'arm');
    });
  });

  group('androidUpdateChannelForBuildType', () {
    test('maps build types to supported update channels', () {
      expect(androidUpdateChannelForBuildType('production'), 'stable');
      expect(androidUpdateChannelForBuildType('beta'), 'beta');
      expect(androidUpdateChannelForBuildType('nightly'), 'nightly');
      expect(androidUpdateChannelForBuildType('internal'), 'nightly');
    });
  });

  group('AndroidSideloadUpdate.fromJson', () {
    test('parses full APK responses', () {
      final update = AndroidSideloadUpdate.fromJson({
        'url': 'https://downloads.example.com/lantern-installer.apk',
        'patch_type': '',
        'version': '9.1.0',
        'checksum': 'abc123',
      });

      expect(update.url, 'https://downloads.example.com/lantern-installer.apk');
      expect(update.version, '9.1.0');
      expect(update.checksum, 'abc123');
    });

    test('rejects patch responses and non-https URLs', () {
      expect(
        () => AndroidSideloadUpdate.fromJson({
          'url': 'https://downloads.example.com/lantern-installer.apk',
          'patch_type': 'bsdiff',
          'version': '9.1.0',
        }),
        throwsFormatException,
      );
      expect(
        () => AndroidSideloadUpdate.fromJson({
          'url': 'http://downloads.example.com/lantern-installer.apk',
          'patch_type': '',
          'version': '9.1.0',
          'checksum': 'abc123',
        }),
        throwsFormatException,
      );
    });

    test('requires a checksum for native APK verification', () {
      expect(
        () => AndroidSideloadUpdate.fromJson({
          'url': 'https://downloads.example.com/lantern-installer.apk',
          'patch_type': '',
          'version': '9.1.0',
        }),
        throwsFormatException,
      );
    });
  });

  group('isAndroidSideloadStartupCheckDue', () {
    final now = DateTime.utc(2026, 5, 13, 12);

    test('runs when there is no usable previous startup check', () {
      expect(
        isAndroidSideloadStartupCheckDue(now: now, lastCheckAt: null),
        isTrue,
      );
      expect(
        isAndroidSideloadStartupCheckDue(now: now, lastCheckAt: 'not a date'),
        isTrue,
      );
    });

    test('throttles checks within the configured window', () {
      expect(
        isAndroidSideloadStartupCheckDue(
          now: now,
          lastCheckAt: now
              .subtract(const Duration(hours: 23))
              .toIso8601String(),
        ),
        isFalse,
      );
    });

    test('runs after the configured window elapses', () {
      expect(
        isAndroidSideloadStartupCheckDue(
          now: now,
          lastCheckAt: now
              .subtract(const Duration(hours: 25))
              .toIso8601String(),
        ),
        isTrue,
      );
    });
  });

  group('androidSideloadInstallFailureTelemetryEvent', () {
    test('classifies checksum and download failures', () {
      expect(
        androidSideloadInstallFailureTelemetryEvent(
          PlatformException(
            code: 'install_sideload_update',
            message: 'APK checksum mismatch',
          ),
        ),
        AndroidSideloadUpdateTelemetryEvent.checksumFailed,
      );
      expect(
        androidSideloadInstallFailureTelemetryEvent(
          PlatformException(
            code: 'install_sideload_update',
            message: 'APK download failed with HTTP 500',
          ),
        ),
        AndroidSideloadUpdateTelemetryEvent.downloadFailed,
      );
    });

    test('falls back to a generic install failure', () {
      expect(
        androidSideloadInstallFailureTelemetryEvent(Exception('bad package')),
        AndroidSideloadUpdateTelemetryEvent.installFailed,
      );
    });
  });

  group('isAndroidUpdateVersionNewer', () {
    test('compares stable and prerelease versions', () {
      expect(isAndroidUpdateVersionNewer('v9.1.0', '9.0.28'), isTrue);
      expect(isAndroidUpdateVersionNewer('9.1.0', '9.1.0'), isFalse);
      expect(
        isAndroidUpdateVersionNewer('9.1.0-beta.2', '9.1.0-beta.1'),
        isTrue,
      );
      expect(isAndroidUpdateVersionNewer('9.1.0-beta.1', '9.1.0'), isFalse);
      expect(isAndroidUpdateVersionNewer('9.1.0', '9.1.0-beta.1'), isTrue);
    });

    test('orders numbered betas numerically across digit boundaries', () {
      for (final (current, candidate) in [(9, 10), (99, 100)]) {
        expect(
          isAndroidUpdateVersionNewer(
            '10.0.4-beta.$candidate',
            '10.0.4-beta.$current',
          ),
          isTrue,
        );
        expect(
          isAndroidUpdateVersionNewer(
            '10.0.4-beta.$current',
            '10.0.4-beta.$candidate',
          ),
          isFalse,
        );
        expect(
          isAndroidUpdateVersionNewer(
            '10.0.4-beta.$candidate',
            '10.0.4-beta.$candidate',
          ),
          isFalse,
        );
      }
    });

    test('promotes numbered betas to stable without downgrading stable', () {
      expect(isAndroidUpdateVersionNewer('10.0.4', '10.0.4-beta.100'), isTrue);
      expect(isAndroidUpdateVersionNewer('10.0.4-beta.100', '10.0.4'), isFalse);
    });

    test('migrates legacy betas to a higher base version', () {
      for (final current in ['10.0.3-beta-9', '10.0.3-beta-10']) {
        expect(isAndroidUpdateVersionNewer('10.0.4-beta.1', current), isTrue);
      }
    });

    test('migrates a beta stamped as stable to a higher base version', () {
      expect(isAndroidUpdateVersionNewer('10.0.4-beta.1', '10.0.3'), isTrue);
      expect(isAndroidUpdateVersionNewer('10.0.3-beta.11', '10.0.3'), isFalse);
    });
  });

  group('AndroidSideloadDownloadState.tryParse', () {
    test('reads download progress', () {
      final state = AndroidSideloadDownloadState.tryParse(
        _stateJson('downloading', downloaded: 25, total: 100),
      );

      expect(state!.phase, AndroidSideloadDownloadPhase.downloading);
      expect(state.update!.version, _update.version);
      expect(state.percent, 25);
    });

    test('leaves progress unknown without a size', () {
      final state = AndroidSideloadDownloadState.tryParse(
        _stateJson('downloading', downloaded: 25, total: -1),
      );

      expect(state!.progress, isNull);
    });

    test('ignores states it cannot use', () {
      expect(AndroidSideloadDownloadState.tryParse('not json'), isNull);
      expect(AndroidSideloadDownloadState.tryParse('[]'), isNull);
      expect(AndroidSideloadDownloadState.tryParse('{"phase":"new"}'), isNull);
      expect(
        AndroidSideloadDownloadState.tryParse('{"phase":"ready"}'),
        isNull,
      );
      expect(
        AndroidSideloadDownloadState.tryParse('{"phase":"idle"}')!.phase,
        AndroidSideloadDownloadPhase.idle,
      );
    });
  });

  group('AndroidSideloadUpdater.startUpdate', () {
    late _FakePlatform platform;
    late StreamController<AppEvent> events;
    late AndroidSideloadUpdater updater;

    setUp(() {
      platform = _FakePlatform();
      events = StreamController<AppEvent>.broadcast();
      updater = AndroidSideloadUpdater(
        platform: platform,
        appEvents: events.stream,
        isForeground: () => true,
      );
    });

    tearDown(() => events.close());

    test('a second tap does not start another download', () async {
      platform.downloadGate = Completer<void>();

      final first = updater.startUpdate(_update);
      final second = updater.startUpdate(_update);
      await second;
      await pumpEventQueue();
      await updater.startUpdate(_update);
      platform.downloadGate!.complete();
      await first;

      expect(platform.downloads, 1);
      expect(
        updater.downloadState.value.phase,
        AndroidSideloadDownloadPhase.ready,
      );
      // Nothing was on screen, so installing waits for the user.
      expect(platform.installs, 0);
    });

    test('installs a downloaded update without downloading again', () async {
      await updater.startUpdate(_update);
      await updater.startUpdate(_update);

      expect(platform.downloads, 1);
      expect(platform.installs, 1);
    });

    test('continues after the install permission is granted', () async {
      platform.canInstallResult = false;

      await updater.startUpdate(_update);
      expect(platform.downloads, 0);

      await updater.openInstallSettings(_update);
      expect(platform.settingsOpened, 1);
      platform.canInstallResult = true;
      await updater.onAppResumed();

      expect(platform.downloads, 1);
    });

    test('stays put when the install permission is still off', () async {
      platform.canInstallResult = false;

      await updater.openInstallSettings(_update);
      await updater.onAppResumed();
      platform.canInstallResult = true;
      await updater.onAppResumed();

      expect(platform.downloads, 0);
    });

    test('a failed download can be retried', () async {
      platform.downloadError = PlatformException(
        code: 'install_sideload_update',
        message: 'APK download failed: HTTP 503',
      );
      await updater.startUpdate(_update);
      expect(
        updater.downloadState.value.phase,
        AndroidSideloadDownloadPhase.idle,
      );

      platform.downloadError = null;
      await updater.startUpdate(_update);

      expect(platform.downloads, 2);
      expect(
        updater.downloadState.value.phase,
        AndroidSideloadDownloadPhase.ready,
      );
    });

    test('a late progress event does not undo a finished download', () async {
      await updater.startUpdate(_update);

      events.add(
        AppEvent(
          eventType: androidSideloadUpdateEventType,
          message: _stateJson('downloading', downloaded: 100, total: 100),
        ),
      );
      await pumpEventQueue();

      expect(
        updater.downloadState.value.phase,
        AndroidSideloadDownloadPhase.ready,
      );
    });

    test('downloads again when the kept download is gone', () async {
      await updater.startUpdate(_update);
      platform.installResult =
          AndroidSideloadInstallStatus.downloadRequired.tag;

      await updater.startUpdate(_update);

      expect(platform.installs, 1);
      expect(platform.downloads, 2);
      expect(
        updater.downloadState.value.phase,
        AndroidSideloadDownloadPhase.ready,
      );
    });

    test('a state reply older than a failure is ignored', () async {
      platform.stateJson = _stateJson(
        'downloading',
        downloaded: 50,
        total: 100,
      );
      platform.stateGate = Completer<void>();

      final restored = updater.restoreDownloadState();
      await pumpEventQueue();
      events.add(
        AppEvent(
          eventType: androidSideloadUpdateEventType,
          message: _stateJson('failed'),
        ),
      );
      await pumpEventQueue();
      platform.stateGate!.complete();
      await restored;

      expect(
        updater.downloadState.value.phase,
        AndroidSideloadDownloadPhase.idle,
      );
    });

    test('follows a download that outlived the Flutter engine', () async {
      platform.stateJson = _stateJson(
        'downloading',
        downloaded: 50,
        total: 100,
      );

      await updater.restoreDownloadState();
      expect(updater.downloadState.value.percent, 50);

      events.add(AppEvent(eventType: 'config', message: ''));
      events.add(
        AppEvent(eventType: androidSideloadUpdateEventType, message: 'oops'),
      );
      events.add(
        AppEvent(
          eventType: androidSideloadUpdateEventType,
          message: _stateJson('ready'),
        ),
      );
      await pumpEventQueue();

      expect(
        updater.downloadState.value.phase,
        AndroidSideloadDownloadPhase.ready,
      );
      expect(platform.downloads, 0);
    });
  });
}

final _update = AndroidSideloadUpdate(
  url: 'https://downloads.example.com/lantern-installer.apk',
  version: '10.0.4',
  checksum: 'abc123',
);

String _stateJson(String phase, {int downloaded = 0, int total = -1}) =>
    jsonEncode({
      'phase': phase,
      'url': _update.url,
      'checksum': _update.checksum,
      'version': _update.version,
      'downloaded': downloaded,
      'total': total,
    });

class _FakePlatform extends AndroidSideloadPlatform {
  bool canInstallResult = true;
  int downloads = 0;
  int installs = 0;
  int settingsOpened = 0;
  Completer<void>? downloadGate;
  Completer<void>? stateGate;
  String installResult = AndroidSideloadInstallStatus.installerStarted.tag;
  Object? downloadError;
  String stateJson = '{"phase":"idle"}';

  @override
  Future<bool> canInstall() async => canInstallResult;

  @override
  Future<void> openInstallSettings() async => settingsOpened++;

  @override
  Future<String> state() async {
    await stateGate?.future;
    return stateJson;
  }

  @override
  Future<void> download(AndroidSideloadUpdate update) async {
    downloads++;
    await downloadGate?.future;
    final error = downloadError;
    if (error != null) throw error;
  }

  @override
  Future<String> install(AndroidSideloadUpdate update) async {
    installs++;
    return installResult;
  }
}
