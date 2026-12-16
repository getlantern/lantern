import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart' show right;
import 'package:lantern/core/common/common.dart' hide DeviceLimitReached;
import 'package:lantern/core/models/user.dart';
import 'package:lantern/core/router/router.dart';
import 'package:lantern/core/services/injection_container.dart';
import 'package:lantern/features/auth/device_limit_reached.dart';
import 'package:loader_overlay/loader_overlay.dart';
import 'package:material_ui/material_ui.dart';

class _Router extends AppRouter {
  bool cancelled = false;
  Object? result;

  @override
  void popUntilRoot() => cancelled = true;

  @override
  void pop<T extends Object?>([T? result]) => this.result = result;
}

void main() {
  late _Router router;
  late List<String> removed;

  setUp(() {
    router = _Router();
    sl.registerSingleton<AppRouter>(router);
    removed = [];
  });
  tearDown(() => sl.reset());

  Future<void> selectDevice(WidgetTester tester) async {
    await tester.pumpWidget(
      ScreenUtilInit(
        designSize: const Size(390, 844),
        child: GlobalLoaderOverlay(
          child: MaterialApp(
            theme: AppTheme.appTheme(),
            home: DeviceLimitReached(
              devices: const [
                DeviceModel(deviceId: 'test-phone', name: 'Phone', created: 0),
              ],
              removeDevice: (id) async {
                removed.add(id);
                return right('ok');
              },
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byType(AppRadioButton<DeviceModel>));
    await tester.pump();
  }

  testWidgets('cancelling a pending sign-in leaves the selected device alone', (
    tester,
  ) async {
    await selectDevice(tester);
    await tester.tap(find.text('cancel_sign_in'.i18n));
    await tester.pump();
    expect(removed, isEmpty);
    expect(router.cancelled, isTrue);
    expect(router.result, isNull);
  });

  testWidgets('confirming removal authorizes just the selected device', (
    tester,
  ) async {
    await selectDevice(tester);
    await tester.tap(find.text('remove_device_and_sign_in'.i18n));
    await tester.pumpAndSettle();
    expect(removed, ['test-phone']);
    expect(router.result, isTrue);
  });
}
