import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:lantern/lantern/lantern_generated_bindings.dart';
import 'package:lantern/core/models/user.dart';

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

  Future<bool> pixelCompleted() async {
    final response = await Process.run('gh', [
      'api',
      'repos/getlantern/lantern/actions/runs/48051098944',
      '--jq',
      '[.status,.head_sha]|@tsv',
    ]);
    if (response.exitCode != 0)
      throw StateError('Pixel status could not be verified');
    final columns = (response.stdout as String).trim().split('\t');
    if (columns.length != 2 ||
        columns[1] != '6d18617a3374842e70cfdaa660539f7369dd7b0b') {
      throw StateError('Pixel head did not match scheduled auth run');
    }
    return columns[0] == 'completed';
  }

  try {
    if (Platform.environment['POSITIVE_LOGIN']?.toLowerCase() == 'true') {
      final limit = DateTime.now().add(const Duration(minutes: 40));
      while (!await pixelCompleted()) {
        if (!DateTime.now().isBefore(limit))
          throw StateError('Pixel still owns shared auth roster');
        await Future<void>.delayed(const Duration(seconds: 30));
      }
      record('PASS Pixel completed before account calls');
    }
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
    UserResponseModel user(String raw) =>
        UserResponseModel.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    bool anonymous(UserResponseModel value) =>
        !value.success &&
        value.legacyID > 0 &&
        value.legacyToken.isNotEmpty &&
        value.legacyUserData.email.isEmpty;
    late UserResponseModel active;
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
          ((jsonDecode(raw) as Map<String, dynamic>)['error'] as String? ?? '')
              .contains('ipc: status 404');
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
        anon.legacyID == active.legacyID &&
            anon.legacyToken == active.legacyToken,
        'unredeemed OAuth URL preserved active identity',
      );
      if (stage == 'live') {
        final email = 'pro_smoke@${AuthSmokeCredentials.domain}';
        require(
          AuthSmokeCredentials.proPassword.isNotEmpty,
          'documented Pro smoke credentials supplied',
        );
        require(
          await pixelCompleted(),
          'Pixel completed immediately before fixture sign-in',
        );
        try {
          final signedIn = user(login(email, AuthSmokeCredentials.proPassword));
          require(
            signedIn.success,
            'installed candidate completed Pro password sign-in',
          );
          require(
            signedIn.legacyID > 0 && signedIn.legacyID != anon.legacyID,
            'sign-in switched to a distinct registered identity',
          );
          require(
            signedIn.legacyUserData.email.toLowerCase() == email.toLowerCase(),
            'returned identity matches the fixture account',
          );
          final refreshed = user(read(bindings.fetchUserData()));
          require(
            refreshed.legacyID == signedIn.legacyID,
            'refresh retained the signed-in account ID',
          );
          require(
            refreshed.legacyUserData.email.toLowerCase() == email.toLowerCase(),
            'refresh retained the fixture account email',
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
