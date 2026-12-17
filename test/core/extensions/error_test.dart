import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lantern/core/extensions/error.dart';

void main() {
  const forbidden = 'unexpected status 403 body forbidden';

  test('a rejected logout does not tell the user to check credentials', () {
    for (final message in [
      'logging out: $forbidden',
      'ipc: status 500: logging out: $forbidden',
    ]) {
      final error = PlatformException(code: 'logout', message: message);
      expect(error.toFailure().localizedErrorMessage, 'an_error_occurred');
    }
  });

  test('a rejected sign-in still prompts the user to check credentials', () {
    final error = PlatformException(code: 'login', message: forbidden);
    expect(error.toFailure().localizedErrorMessage, 'user_not_found');
  });
}
