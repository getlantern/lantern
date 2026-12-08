import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:lantern/lantern/lantern_generated_bindings.dart';

import '../../integration_test/auth/auth_smoke_credentials.dart';

void main(List<String> args) async {
  final [stage, libraryPath, directory, progressPath] = args;
  final progress = File(progressPath);
  void record(String text) =>
      progress.writeAsStringSync('$text\n', mode: FileMode.append, flush: true);
  void require(bool condition, String label) {
    if (!condition) throw StateError(label);
    record('PASS $label');
  }

  try {
    final bindings = LanternBindings(DynamicLibrary.open(libraryPath));
    String read(Pointer<Char> ptr) {
      try {
        return ptr.cast<Utf8>().toDartString();
      } finally {
        bindings.freeCString(ptr);
      }
    }

    final port = ReceivePort()..listen((_) {});
    final nativePort = port.sendPort.nativePort;
    final result = using((arena) {
      Pointer<Char> text(String value) =>
          value.toNativeUtf8(allocator: arena).cast();
      return read(
        bindings.setup(
          text(directory),
          text(directory),
          text('en-US'),
          text('prod'),
          nativePort,
          nativePort,
          nativePort,
          nativePort,
          nativePort,
          0,
          NativeApi.initializeApiDLData,
        ),
      );
    });
    require(result == 'ok', 'FFI client initialized');
    Map<String, dynamic> user(String raw) =>
        jsonDecode(raw) as Map<String, dynamic>;
    bool anonymous(Map<String, dynamic> data) =>
        data['success'] != true &&
        (data['legacyID'] as int? ?? 0) > 0 &&
        (data['legacyToken'] as String? ?? '').isNotEmpty &&
        (data['legacyUserData']?['email'] ?? '') == '';
    Map<String, dynamic> active = {};
    for (var i = 0; i < 45; ++i) {
      active = user(read(bindings.getUserData()));
      if (anonymous(active)) break;
      await Future<void>.delayed(const Duration(seconds: 2));
    }
    require(anonymous(active), 'installed service has an anonymous account');

    String oauth() => using(
      (arena) => read(
        bindings.oauthLoginUrl('google'.toNativeUtf8(allocator: arena).cast()),
      ),
    );
    String login(String email, String password) => using(
      (arena) => read(
        bindings.login(
          email.toNativeUtf8(allocator: arena).cast(),
          password.toNativeUtf8(allocator: arena).cast(),
        ),
      ),
    );
    if (stage == 'baseline') {
      bool missing(String raw) =>
          (user(raw)['error'] as String? ?? '').contains('ipc: status 404');
      require(
        missing(oauth()),
        'candidate OAuth rejected by legacy service with HTTP 404',
      );
      require(
        missing(login('unregistered@example.invalid', 'unused')),
        'candidate password login rejected by legacy service with HTTP 404',
      );
    } else {
      final url = Uri.tryParse(oauth());
      require(
        url != null &&
            url.scheme == 'https' &&
            url.path.endsWith('/users/oauth2/google') &&
            url.queryParameters['returnTo'] == 'lantern://auth',
        'installed candidate produced scoped OAuth sign-in URL',
      );
      final anon = user(read(bindings.getUserData()));
      require(
        anon['legacyID'] == active['legacyID'] &&
            anon['legacyToken'] == active['legacyToken'],
        'unredeemed OAuth URL preserved active identity',
      );
      if (stage == 'live') {
        final email = 'pro_smoke@${AuthSmokeCredentials.domain}';
        require(
          AuthSmokeCredentials.proPassword.isNotEmpty,
          'documented Pro smoke credentials supplied',
        );
        try {
          final signedIn = user(login(email, AuthSmokeCredentials.proPassword));
          require(
            signedIn['success'] == true &&
                signedIn['legacyUserData']?['email'] == email &&
                signedIn['legacyID'] != anon['legacyID'],
            'installed candidate completed Pro password sign-in',
          );
          final refreshed = user(read(bindings.fetchUserData()));
          require(
            refreshed['legacyID'] == signedIn['legacyID'] &&
                refreshed['legacyUserData']?['email'] == email,
            'installed candidate refreshed the signed-in identity',
          );
        } finally {
          // The documented logout releases the runner's registered device on the server.
          var loggedOut = false;
          for (var attempt = 0; attempt < 3 && !loggedOut; ++attempt) {
            final response = using(
              (arena) => read(
                bindings.logout(email.toNativeUtf8(allocator: arena).cast()),
              ),
            );
            loggedOut = anonymous(user(response));
            if (!loggedOut)
              await Future<void>.delayed(const Duration(seconds: 2));
          }
          require(
            loggedOut,
            'fixture logout returned a fresh anonymous account',
          );
        }
      }
    }
    port.close();
    exit(0);
  } catch (e) {
    // Keep returned account JSON and backend error bodies out of the job log.
    record(
      e is StateError ? 'FAIL ${e.message}' : 'FAIL probe ${e.runtimeType}',
    );
    exit(1);
  }
}
