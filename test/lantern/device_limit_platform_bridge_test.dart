import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lantern/core/models/device_limit_authorization.dart';
import 'package:lantern/lantern/lantern_platform_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('org.getlantern.lantern/method');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test(
    'sign-in removals carry only the credentials for that attempt',
    () async {
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return 'ok';
      });
      final service = LanternPlatformService();
      for (final authorization in [
        const DeviceLimitAuthorization.password(
          legacyID: 7,
          legacyToken: 'srp',
        ),
        const DeviceLimitAuthorization.oauth('oauth'),
      ]) {
        final result = await service.removeDeviceForLogin(
          deviceId: 'device',
          authorization: authorization,
        );
        expect(result.isRight(), isTrue);
      }
      await service.deviceRemove(deviceId: 'device');

      expect(calls.map((call) => call.method), [
        'removeDeviceForLogin',
        'removeDeviceForLogin',
        'removeDevice',
      ]);
      expect(jsonDecode(calls[0].arguments['authorization'] as String), {
        'legacyID': 7,
        'legacyToken': 'srp',
      });
      expect(jsonDecode(calls[1].arguments['authorization'] as String), {
        'oauthToken': 'oauth',
      });
      expect(calls[2].arguments, {'deviceId': 'device'});
    },
  );
}
