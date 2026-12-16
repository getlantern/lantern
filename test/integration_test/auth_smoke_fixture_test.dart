import 'package:flutter_test/flutter_test.dart';
import 'package:lantern/core/models/user.dart';

import '../../integration_test/auth/auth_smoke_env.dart';

void main() {
  final now = DateTime.utc(2026, 12, 4);
  final seconds = now.millisecondsSinceEpoch ~/ 1000;
  final day = const Duration(days: 1).inSeconds;
  DeviceModel device(String id, int created) =>
      DeviceModel(deviceId: id, name: id, created: created);

  test(
    'reclaims only the oldest expired free sign-in or deletion enrollment',
    () {
      final oldest = device('oldest', seconds - 3 * day);
      final devices = [
        device('smoke-accounts', seconds - 5 * day),
        device(' ', seconds - 4 * day),
        device('next', seconds - 2 * day),
        oldest,
      ];
      for (final email in [signInSmokeEmail, deleteSmokeEmail]) {
        expect(expiredFixtureEnrollment(email, devices, now), oldest);
      }
      for (final email in [
        proSmokeEmail,
        recoverySmokeEmail,
        signUpSmokeEmail,
        signUpExistsSmokeEmail,
        'ordinary@example.com',
      ]) {
        expect(expiredFixtureEnrollment(email, devices, now), isNull);
      }
    },
  );

  test('preserves recent enrollments and ignores invalid timestamps', () {
    final devices = [
      device('no date', 0),
      device('before fixture existed', 1),
      device('future', seconds + day),
      device('current', seconds),
      device('exact cutoff', seconds - day),
    ];
    for (final email in [signInSmokeEmail, deleteSmokeEmail]) {
      expect(expiredFixtureEnrollment(email, devices, now), isNull);
    }
  });
}
