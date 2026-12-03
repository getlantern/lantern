import 'dart:typed_data';

import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:fpdart/fpdart.dart';
import 'package:lantern/core/models/app_data.dart';
import 'package:lantern/core/models/app_event.dart';
import 'package:lantern/core/models/datacap_info.dart';
import 'package:lantern/core/models/usage_stats.dart';
import 'package:lantern/core/models/lantern_status.dart';
import 'package:lantern/core/models/server_location.dart';
import 'package:lantern/core/models/split_tunnel_state.dart';
import 'package:lantern/core/models/macos_extension_state.dart';
import 'package:lantern/core/models/plan_data.dart';
import 'package:lantern/core/models/referral_attach_response.dart';
import 'package:lantern/core/models/restore_subscription_response.dart';
import 'package:lantern/core/models/private_server_status.dart';
import 'package:lantern/core/services/app_purchase.dart';
import 'package:lantern/lantern/lantern_core_service.dart';
import 'package:lantern/lantern/lantern_ffi_service.dart';
import 'package:lantern/lantern/lantern_platform_service.dart';
import 'package:lantern/features/report_issue/models/report_issue_attachment.dart';
import 'package:lantern/core/models/user.dart';
import 'package:lantern/core/models/user_message.dart';

import '../core/common/common.dart' hide DeveloperMode;
import '../core/models/available_servers.dart';

///LanternService is wrapper around native and ffi services
/// all communication happens here
class LanternService implements LanternCoreService {
  final LanternFFIService _ffiService;

  final LanternPlatformService _platformService;

  String? _syncedTimeZone;

  LanternCoreService get _core =>
      PlatformUtils.isFFISupported ? _ffiService : _platformService;

  LanternService({
    required LanternFFIService ffiService,
    required LanternPlatformService platformService,
    required AppPurchase appPurchase,
  }) : _platformService = platformService,
       _ffiService = ffiService;

  @override
  Future<void> init() async {
    if (PlatformUtils.isFFISupported) {
      await _ffiService.init();
      // Windows/Linux backends run in lanternd, which starts without app-supplied options, so
      // the app-reported zone can only arrive through this update. Other platforms pass it at
      // startup.
      await syncTimeZone();
      return;
    }
    return _platformService.init();
  }

  /// Sends the device's current time zone to the backend if it changed since the last
  /// successful update. The API uses it to locate clients whose requests arrive through a
  /// relay, so it must follow zone changes while the app runs.
  Future<void> syncTimeZone() async {
    final String timeZone;
    try {
      timeZone = (await FlutterTimezone.getLocalTimezone()).identifier;
    } catch (e) {
      appLogger.warning('Failed to read the device time zone: $e');
      return;
    }
    if (timeZone.isEmpty || timeZone == _syncedTimeZone) return;
    final result = await updateTimeZone(timeZone);
    result.fold(
      (failure) =>
          appLogger.warning('Failed to update time zone: ${failure.error}'),
      (_) => _syncedTimeZone = timeZone,
    );
  }

  Future<void> waitForRadiance() {
    if (PlatformUtils.isAndroid) {
      return _platformService.waitForRadiance();
    }
    return Future.value();
  }

  @override
  Future<Either<Failure, String>> startVPN() async {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.startVPN();
    }
    return _platformService.startVPN();
  }

  @override
  Future<bool> isTagAvailable(String tag) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.isTagAvailable(tag);
    }
    return _platformService.isTagAvailable(tag);
  }

  @override
  Future<Either<Failure, String>> stopVPN() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.stopVPN();
    }
    return _platformService.stopVPN();
  }

  @override
  Stream<List<AppData>> appsDataStream() async* {
    if (PlatformUtils.isFFISupported) {
      yield* _ffiService.appsDataStream();
    } else {
      yield* _platformService.appsDataStream();
    }
  }

  @override
  Future<Uint8List?> loadInstalledAppIconBytes({
    required String appPath,
    required String iconPath,
  }) async {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.loadInstalledAppIconBytes(
        appPath: appPath,
        iconPath: iconPath,
      );
    }
    return _platformService.loadInstalledAppIconBytes(
      appPath: appPath,
      iconPath: iconPath,
    );
  }

  @override
  Future<Either<Failure, Unit>> updateLocal(String locale) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.updateLocal(locale);
    }
    return _platformService.updateLocal(locale);
  }

  @override
  Future<Either<Failure, Unit>> updateTimeZone(String timeZone) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.updateTimeZone(timeZone);
    }
    return _platformService.updateTimeZone(timeZone);
  }

  @override
  Future<void> updateWidgetLocation({
    required String city,
    required String country,
    required String countryCode,
    required String displayName,
    required String serverName,
  }) {
    // Only iOS ships a WidgetKit extension today.
    if (!PlatformUtils.isIOS) return Future.value();
    return _platformService.updateWidgetLocation(
      city: city,
      country: country,
      countryCode: countryCode,
      displayName: displayName,
      serverName: serverName,
    );
  }

  @override
  Stream<AppEvent> watchAppEvents() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.watchAppEvents();
    }
    return _platformService.watchAppEvents();
  }

  @override
  Future<Either<Failure, UserMessage?>> currentUserMessage() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.currentUserMessage();
    }
    return _platformService.currentUserMessage();
  }

  @override
  Future<Either<Failure, Unit>> refreshUserMessages() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.refreshUserMessages();
    }
    return _platformService.refreshUserMessages();
  }

  @override
  Future<Either<Failure, Unit>> acknowledgeUserMessage(
    String displayId,
    String accountId,
  ) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.acknowledgeUserMessage(displayId, accountId);
    }
    return _platformService.acknowledgeUserMessage(displayId, accountId);
  }

  @override
  Future<Either<Failure, Unit>> setUserMessageActivity(bool active) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.setUserMessageActivity(active);
    }
    return _platformService.setUserMessageActivity(active);
  }

  @override
  Future<Either<Failure, Unit>> updateTelemetryEvents(bool consent) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.updateTelemetryEvents(consent);
    }
    return _platformService.updateTelemetryEvents(consent);
  }

  @override
  Future<Either<Failure, Unit>> setRoutingMode(bool mode) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.setRoutingMode(mode);
    }
    return _platformService.setRoutingMode(mode);
  }

  @override
  Stream<LanternStatus> watchVPNStatus() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.watchVPNStatus();
    }
    return _platformService.watchVPNStatus();
  }

  @override
  Stream<List<String>> watchLogs(String path) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.watchLogs(path);
    }
    return _platformService.watchLogs(path);
  }

  @override
  Future<Either<Failure, bool>> isVPNConnected() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.isVPNConnected();
    }
    return _platformService.isVPNConnected();
  }

  @override
  Future<Either<Failure, Unit>> startInAppPurchaseFlow({
    required String planId,
    required PaymentSuccessCallback onSuccess,
    required PaymentErrorCallback onError,
    String couponCode = '',
  }) {
    if (PlatformUtils.isFFISupported) {
      throw UnimplementedError();
    }
    return _platformService.startInAppPurchaseFlow(
      planId: planId,
      onSuccess: onSuccess,
      onError: onError,
      couponCode: couponCode,
    );
  }

  @override
  Future<Either<Failure, DataCapUsageResponse>> getDataCapInfo() async {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.getDataCapInfo();
    }
    return _platformService.getDataCapInfo();
  }

  @override
  Future<Either<Failure, UsageStats>> getUsageStats() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.getUsageStats();
    }
    return _platformService.getUsageStats();
  }

  @override
  Future<Either<Failure, Unit>> resetUsageStats() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.resetUsageStats();
    }
    return _platformService.resetUsageStats();
  }

  @override
  Future<Either<Failure, String>> stipeSubscriptionPaymentRedirect({
    required BillingType type,
    required String planId,
    required String email,
    required String idempotencyKey,
    String couponCode = '',
  }) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.stipeSubscriptionPaymentRedirect(
        type: type,
        planId: planId,
        email: email,
        idempotencyKey: idempotencyKey,
        couponCode: couponCode,
      );
    }
    return _platformService.stipeSubscriptionPaymentRedirect(
      type: type,
      planId: planId,
      email: email,
      idempotencyKey: idempotencyKey,
      couponCode: couponCode,
    );
  }

  @override
  Future<Either<Failure, Map<String, dynamic>>> stipeSubscription({
    required String planId,
    required String email,
    String couponCode = '',
  }) {
    if (PlatformUtils.isFFISupported) {
      throw UnimplementedError();
    }
    return _platformService.stipeSubscription(
      planId: planId,
      email: email,
      couponCode: couponCode,
    );
  }

  @override
  Future<Either<Failure, Unit>> addSplitTunnelItem(
    SplitTunnelFilterType type,
    String value,
  ) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.addSplitTunnelItem(type, value);
    }
    return _platformService.addSplitTunnelItem(type, value);
  }

  @override
  Future<Either<Failure, Unit>> removeSplitTunnelItem(
    SplitTunnelFilterType type,
    String value,
  ) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.removeSplitTunnelItem(type, value);
    }
    return _platformService.removeSplitTunnelItem(type, value);
  }

  @override
  Future<Either<Failure, SplitTunnelState>> getSplitTunnelState() =>
      _core.getSplitTunnelState();

  @override
  Future<Either<Failure, SplitTunnelState>> switchSplitTunnelPolicy(
    String policy,
  ) => _core.switchSplitTunnelPolicy(policy);

  @override
  Future<Either<Failure, SplitTunnelState>> clearSplitTunnelApps() =>
      _core.clearSplitTunnelApps();

  @override
  Future<Either<Failure, String>> normalizeSplitTunnelWebsite(String input) =>
      _core.normalizeSplitTunnelWebsite(input);

  @override
  Future<Either<Failure, Unit>> setSplitTunnelingEnabled(bool enabled) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.setSplitTunnelingEnabled(enabled);
    }
    return _platformService.setSplitTunnelingEnabled(enabled);
  }

  @override
  Future<Either<Failure, Unit>> reportIssue(
    String email,
    String issueType,
    String description,
    String device,
    String model,
    String logFilePath,
    List<ReportIssueAttachment> attachments,
  ) async {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.reportIssue(
        email,
        issueType,
        description,
        device,
        model,
        logFilePath,
        attachments,
      );
    }
    return _platformService.reportIssue(
      email,
      issueType,
      description,
      device,
      model,
      logFilePath,
      attachments,
    );
  }

  @override
  Future<Either<Failure, PlansData>> plans() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.plans();
    }
    return _platformService.plans();
  }

  @override
  Future<Either<Failure, String>> getOAuthLoginUrl(String provider) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.getOAuthLoginUrl(provider);
    }
    return _platformService.getOAuthLoginUrl(provider);
  }

  @override
  Future<Either<Failure, Uri?>> authenticateInApp(String url) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.authenticateInApp(url);
    }
    return _platformService.authenticateInApp(url);
  }

  @override
  Future<Either<Failure, UserResponseModel>> oAuthLoginCallback(String token) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.oAuthLoginCallback(token);
    }
    return _platformService.oAuthLoginCallback(token);
  }

  @override
  Future<Either<Failure, Unit>> oAuthDeviceLimitCallback(String token) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.oAuthDeviceLimitCallback(token);
    }
    return _platformService.oAuthDeviceLimitCallback(token);
  }

  @override
  Future<Either<Failure, UserResponseModel>> getUserData() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.getUserData();
    }
    return _platformService.getUserData();
  }

  @override
  Future<Either<Failure, String>> stripeBillingPortal() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.stripeBillingPortal();
    }
    return _platformService.stripeBillingPortal();
  }

  @override
  Future<Either<Failure, Unit>> showManageSubscriptions() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.showManageSubscriptions();
    }
    return _platformService.showManageSubscriptions();
  }

  @override
  Future<Either<Failure, UserResponseModel>> fetchUserData() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.fetchUserData();
    }
    return _platformService.fetchUserData();
  }

  @override
  Future<Either<Failure, String>> acknowledgeInAppPurchase({
    required String purchaseToken,
    required String planId,
    String couponCode = '',
  }) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.acknowledgeInAppPurchase(
        purchaseToken: purchaseToken,
        planId: planId,
        couponCode: couponCode,
      );
    }
    return _platformService.acknowledgeInAppPurchase(
      purchaseToken: purchaseToken,
      planId: planId,
      couponCode: couponCode,
    );
  }

  @override
  Future<Either<Failure, RestoreSubscriptionResponse>> restoreInAppPurchase({
    required String purchaseToken,
  }) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.restoreInAppPurchase(purchaseToken: purchaseToken);
    }
    return _platformService.restoreInAppPurchase(purchaseToken: purchaseToken);
  }

  @override
  Future<Either<Failure, UserResponseModel>> logout(String email) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.logout(email);
    }
    return _platformService.logout(email);
  }

  @override
  Future<Either<Failure, String>> paymentRedirect({
    required String provider,
    required String planId,
    required String email,
    required String idempotencyKey,
    String couponCode = '',
  }) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.paymentRedirect(
        provider: provider,
        planId: planId,
        email: email,
        idempotencyKey: idempotencyKey,
        couponCode: couponCode,
      );
    }
    return _platformService.paymentRedirect(
      provider: provider,
      planId: planId,
      email: email,
      idempotencyKey: idempotencyKey,
      couponCode: couponCode,
    );
  }

  @override
  Future<Either<Failure, UserResponseModel>> login({
    required String email,
    required String password,
  }) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.login(email: email, password: password);
    }
    return _platformService.login(email: email, password: password);
  }

  @override
  Future<Either<Failure, Unit>> startRecoveryByEmail(String email) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.startRecoveryByEmail(email);
    }
    return _platformService.startRecoveryByEmail(email);
  }

  @override
  Future<Either<Failure, Unit>> validateRecoveryCode({
    required String email,
    required String code,
  }) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.validateRecoveryCode(email: email, code: code);
    }
    return _platformService.validateRecoveryCode(email: email, code: code);
  }

  @override
  Future<Either<Failure, Unit>> completeRecoveryByEmail({
    required String email,
    required String code,
    required String newPassword,
  }) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.completeRecoveryByEmail(
        email: email,
        code: code,
        newPassword: newPassword,
      );
    }
    return _platformService.completeRecoveryByEmail(
      email: email,
      code: code,
      newPassword: newPassword,
    );
  }

  @override
  Future<Either<Failure, Unit>> signUp({
    required String email,
    required String password,
  }) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.signUp(email: email, password: password);
    }
    return _platformService.signUp(email: email, password: password);
  }

  @override
  Future<Either<Failure, UserResponseModel>> deleteAccount({
    required String email,
    required String password,
    bool isSSO = false,
  }) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.deleteAccount(
        email: email,
        password: password,
        isSSO: isSSO,
      );
    }
    return _platformService.deleteAccount(
      email: email,
      password: password,
      isSSO: isSSO,
    );
  }

  @override
  Future<Either<Failure, Unit>> activationCode({
    required String email,
    required String resellerCode,
  }) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.activationCode(
        email: email,
        resellerCode: resellerCode,
      );
    }
    return _platformService.activationCode(
      email: email,
      resellerCode: resellerCode,
    );
  }

  @override
  Future<Either<Failure, Unit>> digitalOceanPrivateServer() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.digitalOceanPrivateServer();
    }
    return _platformService.digitalOceanPrivateServer();
  }

  @override
  Future<Either<Failure, Unit>> googleCloudPrivateServer() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.googleCloudPrivateServer();
    }
    return _platformService.googleCloudPrivateServer();
  }

  @override
  Stream<PrivateServerStatus> watchPrivateServerStatus() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.watchPrivateServerStatus();
    }
    return _platformService.watchPrivateServerStatus();
  }

  @override
  Future<Either<Failure, Unit>> validateSession() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.validateSession();
    }
    return _platformService.validateSession();
  }

  @override
  Future<Either<Failure, Unit>> setUserInput({
    required PrivateServerInput methodType,
    required String input,
  }) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.setUserInput(methodType: methodType, input: input);
    }
    return _platformService.setUserInput(methodType: methodType, input: input);
  }

  @override
  Future<Either<Failure, Unit>> cancelDeployment() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.cancelDeployment();
    }
    return _platformService.cancelDeployment();
  }

  @override
  Future<Either<Failure, Unit>> startDeployment({
    required String location,
    required String serverName,
  }) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.startDeployment(
        location: location,
        serverName: serverName,
      );
    }
    return _platformService.startDeployment(
      location: location,
      serverName: serverName,
    );
  }

  @override
  Future<Either<Failure, Unit>> addServerManually({
    required String ip,
    required String port,
    required String accessToken,
    required String serverName,
  }) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.addServerManually(
        ip: ip,
        port: port,
        accessToken: accessToken,
        serverName: serverName,
      );
    }
    return _platformService.addServerManually(
      ip: ip,
      port: port,
      accessToken: accessToken,
      serverName: serverName,
    );
  }

  @override
  Future<Either<Failure, List<String>>> addServerBasedOnURLs({
    required String urls,
  }) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.addServerBasedOnURLs(urls: urls);
    }
    return _platformService.addServerBasedOnURLs(urls: urls);
  }

  /// connectToServer is used to connect to a server
  /// this will work with lantern customer and private server
  /// requires location and tag
  @override
  Future<Either<Failure, String>> connectToServer(String location, String tag) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.connectToServer(location, tag);
    }
    return _platformService.connectToServer(location, tag);
  }

  @override
  Future<Either<Failure, String>> inviteToServerManagerInstance({
    required String ip,
    required String port,
    required String accessToken,
    required String inviteName,
  }) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.inviteToServerManagerInstance(
        ip: ip,
        port: port,
        accessToken: accessToken,
        inviteName: inviteName,
      );
    }
    return _platformService.inviteToServerManagerInstance(
      ip: ip,
      port: port,
      accessToken: accessToken,
      inviteName: inviteName,
    );
  }

  @override
  Future<Either<Failure, String>> revokeServerManagerInstance({
    required String ip,
    required String port,
    required String accessToken,
    required String inviteName,
  }) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.revokeServerManagerInstance(
        ip: ip,
        port: port,
        accessToken: accessToken,
        inviteName: inviteName,
      );
    }
    return _platformService.revokeServerManagerInstance(
      ip: ip,
      port: port,
      accessToken: accessToken,
      inviteName: inviteName,
    );
  }

  @override
  Future<Either<Failure, String>> featureFlag() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.featureFlag();
    }
    return _platformService.featureFlag();
  }

  @override
  Future<Either<Failure, AvailableServers>> getLanternAvailableServers() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.getLanternAvailableServers();
    }
    return _platformService.getLanternAvailableServers();
  }

  @override
  Future<Either<Failure, String>> deviceRemove({required String deviceId}) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.deviceRemove(deviceId: deviceId);
    }
    return _platformService.deviceRemove(deviceId: deviceId);
  }

  @override
  Future<Either<Failure, String>> completeChangeEmail({
    required String newEmail,
    required String password,
    required String code,
  }) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.completeChangeEmail(
        newEmail: newEmail,
        password: password,
        code: code,
      );
    }
    return _platformService.completeChangeEmail(
      newEmail: newEmail,
      password: password,
      code: code,
    );
  }

  @override
  Future<Either<Failure, String>> verifyPassword(
    String email,
    String password,
  ) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.verifyPassword(email, password);
    }
    return _platformService.verifyPassword(email, password);
  }

  @override
  Future<Either<Failure, Unit>> startBindLegacyEmail(String email) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.startBindLegacyEmail(email);
    }
    return _platformService.startBindLegacyEmail(email);
  }

  @override
  Future<Either<Failure, Unit>> completeBindLegacyEmail({
    required String email,
    required String password,
    required String code,
  }) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.completeBindLegacyEmail(
        email: email,
        password: password,
        code: code,
      );
    }
    return _platformService.completeBindLegacyEmail(
      email: email,
      password: password,
      code: code,
    );
  }

  @override
  Future<Either<Failure, String>> startChangeEmail(
    String newEmail,
    String password,
  ) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.startChangeEmail(newEmail, password);
    }
    return _platformService.startChangeEmail(newEmail, password);
  }

  @override
  Future<Either<Failure, Server>> getAutoServerLocation() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.getAutoServerLocation();
    }
    return _platformService.getAutoServerLocation();
  }

  @override
  Future<Either<Failure, ServerLocation>> getSelectedServerLocation() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.getSelectedServerLocation();
    }
    return _platformService.getSelectedServerLocation();
  }

  @override
  Future<Either<Failure, String>> triggerSystemExtension() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.triggerSystemExtension();
    }
    return _platformService.triggerSystemExtension();
  }

  @override
  Stream<MacOSExtensionState> watchSystemExtensionStatus() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.watchSystemExtensionStatus();
    }
    return _platformService.watchSystemExtensionStatus();
  }

  @override
  Future<Either<Failure, Unit>> openSystemExtension() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.openSystemExtension();
    }
    return _platformService.openSystemExtension();
  }

  @override
  Future<Either<Failure, Unit>> isSystemExtensionInstalled() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.isSystemExtensionInstalled();
    }
    return _platformService.isSystemExtensionInstalled();
  }

  @override
  Future<Either<Failure, bool>> isBlockAdsEnabled() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.isBlockAdsEnabled();
    }
    return _platformService.isBlockAdsEnabled();
  }

  @override
  Future<Either<Failure, Unit>> setBlockAdsEnabled(bool enabled) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.setBlockAdsEnabled(enabled);
    }
    return _platformService.setBlockAdsEnabled(enabled);
  }

  @override
  Future<Either<Failure, bool>> isPeerProxyEnabled() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.isPeerProxyEnabled();
    }
    return _platformService.isPeerProxyEnabled();
  }

  @override
  Future<Either<Failure, Unit>> setPeerProxyEnabled(bool enabled) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.setPeerProxyEnabled(enabled);
    }
    return _platformService.setPeerProxyEnabled(enabled);
  }

  @override
  Future<Either<Failure, Unit>> setPeerManualPort(int port) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.setPeerManualPort(port);
    }
    return _platformService.setPeerManualPort(port);
  }

  @override
  Future<Either<Failure, int>> getPeerManualPort() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.getPeerManualPort();
    }
    return _platformService.getPeerManualPort();
  }

  @override
  Future<Either<Failure, Unit>> setSnapshotPolling(bool on) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.setSnapshotPolling(on);
    }
    return _platformService.setSnapshotPolling(on);
  }

  @override
  Future<Either<Failure, String>> getPeerStatusJSON() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.getPeerStatusJSON();
    }
    return _platformService.getPeerStatusJSON();
  }

  @override
  Future<Either<Failure, String>> helperCall(
    String op,
    Map<String, dynamic> args,
  ) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.helperCall(op, args);
    }
    return _platformService.helperCall(op, args);
  }

  @override
  Future<Either<Failure, Unit>> setUnboundedEnabled(bool enabled) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.setUnboundedEnabled(enabled);
    }
    return _platformService.setUnboundedEnabled(enabled);
  }

  @override
  Future<Either<Failure, bool>> isUnboundedEnabled() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.isUnboundedEnabled();
    }
    return _platformService.isUnboundedEnabled();
  }

  @override
  Future<Either<Failure, bool>> probeUPnP() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.probeUPnP();
    }
    return _platformService.probeUPnP();
  }

  @override
  Future<Either<Failure, bool>> isSmartRoutingEnabled() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.isSmartRoutingEnabled();
    }
    return _platformService.isSmartRoutingEnabled();
  }

  @override
  Future<Either<Failure, bool>> isTelemetryEnabled() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.isTelemetryEnabled();
    }
    return _platformService.isTelemetryEnabled();
  }

  @override
  Future<Either<Failure, bool>> isOAuthLogin() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.isOAuthLogin();
    }
    return _platformService.isOAuthLogin();
  }

  @override
  Future<Either<Failure, String>> getOAuthProvider() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.getOAuthProvider();
    }
    return _platformService.getOAuthProvider();
  }

  @override
  Future<Either<Failure, String>> attachReferralCode(String code) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.attachReferralCode(code);
    }
    return _platformService.attachReferralCode(code);
  }

  @override
  Future<Either<Failure, ReferralAttachV2Response>> attachReferralCodeV2(
    String code,
  ) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.attachReferralCodeV2(code);
    }
    return _platformService.attachReferralCodeV2(code);
  }

  @override
  Future<Either<Failure, List<String>>> getSplitTunnelItems(
    SplitTunnelFilterType type,
  ) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.getSplitTunnelItems(type);
    }
    return _platformService.getSplitTunnelItems(type);
  }

  @override
  Future<Either<Failure, Unit>> deletePrivateServerByName(String serverName) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.deletePrivateServerByName(serverName);
    }
    return _platformService.deletePrivateServerByName(serverName);
  }

  @override
  Future<Either<Failure, Unit>> updatePrivateServerName(
    String oldName,
    String newName,
  ) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.updatePrivateServerName(oldName, newName);
    }
    return _platformService.updatePrivateServerName(oldName, newName);
  }

  @override
  Future<Either<Failure, List<String>>> diagnosticLogFiles() {
    if (!PlatformUtils.isIOS) {
      throw UnimplementedError('diagnosticLogFiles is only supported on iOS');
    }
    return _platformService.diagnosticLogFiles();
  }

  @override
  Future<bool> checkVpnConflict() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.checkVpnConflict();
    }
    return _platformService.checkVpnConflict();
  }

  @override
  Future<bool> checkLocalNetworkAccess() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.checkLocalNetworkAccess();
    }
    return _platformService.checkLocalNetworkAccess();
  }

  @override
  Future<void> openAppSettings() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.openAppSettings();
    }
    return _platformService.openAppSettings();
  }

  @override
  Future<Either<Failure, Unit>> patchSettings(Map<String, dynamic> updates) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.patchSettings(updates);
    }
    return _platformService.patchSettings(updates);
  }

  @override
  Future<Either<Failure, Map<String, dynamic>>> getSettings() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.getSettings();
    }
    return _platformService.getSettings();
  }

  @override
  Future<Either<Failure, Map<String, String>>> patchEnvVars(
    Map<String, String> updates,
  ) {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.patchEnvVars(updates);
    }
    return _platformService.patchEnvVars(updates);
  }

  @override
  Future<Either<Failure, Map<String, String>>> getEnvVars() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.getEnvVars();
    }
    return _platformService.getEnvVars();
  }

  @override
  Future<Either<Failure, Unit>> runURLTests() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.runURLTests();
    }
    return _platformService.runURLTests();
  }

  @override
  Future<Either<Failure, Unit>> sendConfigRequest() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.sendConfigRequest();
    }
    return _platformService.sendConfigRequest();
  }

  @override
  Future<Either<Failure, Unit>> clearTunnelCache() {
    if (PlatformUtils.isFFISupported) {
      return _ffiService.clearTunnelCache();
    }
    return _platformService.clearTunnelCache();
  }
}
