//
//  MethodHandler.swift
//  Lantern
//

import Cocoa
import FlutterMacOS
import Foundation
import Liblantern
import NetworkExtension
import StoreKit

/// Handles Flutter method channel interactions for VPN operations.
class MethodHandler {

  private var channel: FlutterMethodChannel
  private var vpnManager: VPNManager
  private var isRadianceReady = false

  init(channel: FlutterMethodChannel, vpnManager: VPNManager = VPNManager.shared) {
    self.channel = channel
    self.vpnManager = vpnManager
    setupMethodCallHandler()
  }

  /// Sets up the method call handler for the main method channel.
  private func setupMethodCallHandler() {
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { return }

      switch call.method {
      case "startUpdateRelay":
        guard let cacheDir: String = requireArg(call: call, name: "cacheDir", result: result),
          let feedURL: String = requireArg(call: call, name: "feedURL", result: result)
        else { return }
        // The Go bridge is synchronous; keep startup off the main thread.
        Task.detached {
          var error: NSError?
          let address = MobileStartUpdateRelay(cacheDir, feedURL, &error)
          let failure = error
          await MainActor.run {
            if let failure {
              result(FlutterError(code: "update_relay", message: failure.localizedDescription, details: nil))
            } else {
              result(address)
            }
          }
        }

      case "stopUpdateRelay":
        Task.detached {
          MobileStopUpdateRelay()
          await MainActor.run { result(nil) }
        }

      case "setupRadiance":
        guard
          let environment: String = self.decodeValue(
            from: call.arguments,
            result: result
          )
        else { return }
        self.setupRadiance(environment: environment, result: result)

      case "startVPN":
        self.startVPN(result: result)

      case "isTagAvailable":
        guard let tag: String = self.decodeValue(from: call.arguments, result: result) else {
          return
        }
        self.isTagAvailable(result: result, tag: tag)

      case "connectToServer":
        guard let data = self.decodeDict(from: call.arguments, result: result) else { return }
        self.connectToServer(result: result, data: data)

      case "stopVPN":
        self.stopVPN(result: result)

      case "isVPNConnected":
        self.isVPNConnected(result: result)

      case "plans":
        guard let channel: String = self.decodeValue(from: call.arguments, result: result) else {
          return
        }
        self.plans(result: result, channel: channel)

      case "oauthLoginUrl":
        guard let provider: String = self.decodeValue(from: call.arguments, result: result) else {
          return
        }
        self.oauthLoginUrl(result: result, provider: provider)

      case "oauthLoginCallback":
        guard let token: String = self.decodeValue(from: call.arguments, result: result) else {
          return
        }
        self.oauthLoginCallback(result: result, token: token)

      case "oauthDeviceLimitCallback":
        guard let token: String = self.decodeValue(from: call.arguments, result: result) else {
          return
        }
        self.oauthDeviceLimitCallback(result: result, token: token)

      case "getUserData":
        self.getUserData(result: result)

      case "fetchUserData":
        self.fetchUserData(result: result)

      case "getDataCapInfo":
        self.getDataCapInfo(result: result)

      case "getUsageStats":
        self.getUsageStats(result: result)

      case "resetUsageStats":
        self.resetUsageStats(result: result)

      case "acknowledgeInAppPurchase":
        guard
          let map = call.arguments as? [String: Any],
          let token = map["purchaseToken"] as? String,
          let planId = map["planId"] as? String
        else {
          result(
            FlutterError(
              code: "INVALID_ARGUMENTS",
              message: "Missing or invalid purchaseToken or planId",
              details: nil
            )
          )
          return
        }
        let couponCode = map["couponCode"] as? String ?? ""
        self.acknowledgeInAppPurchase(
          token: token, planId: planId, couponCode: couponCode, result: result)

      // user management
      case "startRecoveryByEmail":
        let map = (call.arguments as? [String: Any]) ?? [:]
        let email = map["email"] as? String ?? ""
        self.startRecoveryByEmail(result: result, email: email)

      case "validateRecoveryCode":
        guard let data = self.decodeDict(from: call.arguments, result: result) else { return }
        self.validateRecoveryCode(result: result, data: data)

      case "completeRecoveryByEmail":
        guard let data = self.decodeDict(from: call.arguments, result: result) else { return }
        self.completeRecoveryByEmail(result: result, data: data)

      case "login":
        guard let data = self.decodeDict(from: call.arguments, result: result) else { return }
        self.login(result: result, data: data)

      case "signUp":
        guard let data = self.decodeDict(from: call.arguments, result: result) else { return }
        self.signUp(result: result, data: data)

      case "logout":
        guard let email: String = self.decodeValue(from: call.arguments, result: result) else {
          return
        }
        self.logout(result: result, email: email)

      case "deleteAccount":
        guard let data = self.decodeDict(from: call.arguments, result: result) else { return }
        self.deleteAccount(result: result, data: data)

      case "activationCode":
        guard let data = self.decodeDict(from: call.arguments, result: result) else { return }
        self.activationCode(result: result, data: data)

      case "verifyPassword":
        self.verifyPassword(
          result: result,
          data: call.arguments as? [String: Any] ?? [:]
        )

      case "startChangeEmail":
        self.startChangeEmail(
          result: result,
          data: call.arguments as? [String: Any] ?? [:]
        )

      case "completeChangeEmail":
        self.completeChangeEmail(
          result: result,
          data: call.arguments as? [String: Any] ?? [:]
        )

      case "removeDevice":
        let data = call.arguments as? [String: Any]
        let deviceId = data?["deviceId"] as? String ?? ""
        self.deviceRemove(result: result, deviceId: deviceId)

      case "removeDeviceForLogin":
        guard let data = self.decodeDict(from: call.arguments, result: result),
          let deviceID: String = self.decodeValue(from: data["deviceId"], result: result),
          let authorization: String = self.decodeValue(from: data["authorization"], result: result)
        else { return }
        self.removeDeviceForLogin(result: result, deviceID: deviceID, authorization: authorization)

      case "appIconBytes":
        let args = (call.arguments as? [String: Any]) ?? [:]
        let iconPath = args["iconPath"] as? String ?? ""
        let appPath = args["appPath"] as? String ?? ""
        let sizePx = args["sizePx"] as? Int ?? 48
        self.appIconBytes(result: result, iconPath: iconPath, appPath: appPath, sizePx: sizePx)

      case "attachReferralCode":
        let code = call.arguments as? String ?? ""
        self.referralAttach(result: result, code: code)

      case "attachReferralCodeV2":
        let data = call.arguments as? [String: Any] ?? [:]
        let code = data["code"] as? String ?? ""
        let distributionChannel = data["distributionChannel"] as? String ?? ""
        self.referralAttachV2(
          result: result, code: code, distributionChannel: distributionChannel)

      // Private server methods
      case "digitalOcean":
        self.digitalOcean(result: result)

      case "googleCloud":
        self.googleCloud(result: result)

      case "selectAccount":
        let account = call.arguments as? String ?? ""
        self.selectAccount(result: result, account: account)

      case "selectProject":
        let project = call.arguments as? String ?? ""
        self.selectProject(result: result, project: project)

      case "startDeployment":
        guard let data = self.decodeDict(from: call.arguments, result: result) else { return }
        self.startDeployment(result: result, data: data)

      case "cancelDeployment":
        self.cancelDeployment(result: result)

      case "addServerManually":
        guard let data = self.decodeDict(from: call.arguments, result: result) else { return }
        self.addServerManually(result: result, data: data)

      case "inviteToServerManagerInstance":
        guard let data = self.decodeDict(from: call.arguments, result: result) else { return }
        self.inviteToServerManagerInstance(result: result, data: data)

      case "revokeServerManagerInstance":
        guard let data = self.decodeDict(from: call.arguments, result: result) else { return }
        self.revokeServerManagerInstance(result: result, data: data)

      case "validateSession":
        self.validateSession(result: result)

      case "addServerBasedOnURLs":
        guard let data = self.decodeDict(from: call.arguments, result: result) else { return }
        self.addServerBasedOnURLs(result: result, data: data)

      case "deletePrivateServerByName":
        guard let name = self.decodeValue(from: call.arguments, result: result) as String? else {
          return
        }
        self.deletePrivateServerByName(result: result, name: name)

      case "updatePrivateServerName":
        guard let data = self.decodeDict(from: call.arguments, result: result) else { return }
        self.updatePrivateServerName(result: result, data: data)

      case "getSplitTunnelItems":
        let filterType: String = requireArg(call: call, name: "filterType", result: result)!
        self.getSplitTunnelItems(result: result, filterType: filterType)

      case "getSplitTunnelState":
        self.splitTunnelCall(result: result) { MobileGetSplitTunnelStateJSON($0) }

      case "switchSplitTunnelPolicy":
        guard let arguments = call.arguments as? [String: Any], let policy = arguments["policy"] as? String else {
          result(FlutterError(code: "INVALID_ARGUMENTS", message: "Missing policy", details: nil))
          return
        }
        self.splitTunnelCall(result: result) { MobileSwitchSplitTunnelPolicy(policy, $0) }

      case "clearSplitTunnelApps":
        self.splitTunnelCall(result: result) { MobileClearSplitTunnelApps($0) }

      case "normalizeSplitTunnelWebsite":
        guard let arguments = call.arguments as? [String: Any], let input = arguments["input"] as? String else {
          result(FlutterError(code: "INVALID_ARGUMENTS", message: "Missing website", details: nil))
          return
        }
        self.splitTunnelCall(result: result) { MobileNormalizeSplitTunnelWebsite(input, $0) }

      // Server Selection
      case "getLanternAvailableServers":
        self.getLanternAvailableServers(result: result)

      case "getAutoServerLocation":
        self.getAutoServerLocation(result: result)

      case "getSelectedServerJSON":
        self.getSelectedServerJSON(result: result)

      // Utils
      case "featureFlag":
        self.featureFlags(result: result)

      case "updateLocale":
        let locale = call.arguments as? String ?? ""
        self.updateLocale(result: result, locale: locale)

      case "updateTimeZone":
        let timeZone = call.arguments as? String ?? ""
        self.updateTimeZone(result: result, timeZone: timeZone)

      case "currentUserMessage":
        self.currentUserMessage(result: result)

      case "refreshUserMessages":
        self.refreshUserMessages(result: result)

      case "acknowledgeUserMessage":
        guard let data = self.decodeDict(from: call.arguments, result: result),
          let displayID: String = self.decodeValue(from: data["displayId"], result: result),
          let accountID: String = self.decodeValue(from: data["accountId"], result: result)
        else { return }
        self.acknowledgeUserMessage(result: result, displayID: displayID, accountID: accountID)

      case "setUserMessageActivity":
        guard let active: Bool = self.decodeValue(from: call.arguments, result: result)
        else { return }
        self.setUserMessageActivity(result: result, active: active)

      case "reportIssue":
        guard let data = self.decodeDict(from: call.arguments, result: result) else { return }
        self.reportIssue(result: result, data: data)

      case "isBlockAdsEnabled":
        Task {
          await MainActor.run { result(MobileIsBlockAdsEnabled()) }
        }

      case "setBlockAdsEnabled":
        let data = call.arguments as? [String: Any]
        let enabled = data?["enabled"] as? Bool ?? false
        self.setBlockAdsEnabled(result: result, enabled: enabled)
      case "setSnapshotPolling":
        let data = call.arguments as? [String: Any]
        let on = data?["on"] as? Bool ?? false
        self.setSnapshotPolling(result: result, on: on)

      case "isPeerProxyEnabled":
        Task {
          await MainActor.run { result(MobileIsPeerShareEnabled()) }
        }

      case "setPeerProxyEnabled":
        // requireArg surfaces a FlutterError on missing/invalid
        // argument shape rather than silently defaulting to false
        // (which would disable sharing on caller bugs).
        guard let enabled: Bool = requireArg(call: call, name: "enabled", result: result) else { return }
        self.setPeerProxyEnabled(result: result, enabled: enabled)

      case "setPeerManualPort":
        // requireArg surfaces a FlutterError on missing/invalid
        // argument shape rather than silently defaulting to 0
        // (which has the real semantic of clearing the manual port
        // override — caller bugs would silently wipe the user's
        // setting).
        guard let port: Int = requireArg(call: call, name: "port", result: result) else { return }
        self.setPeerManualPort(result: result, port: port)

      case "getPeerManualPort":
        Task {
          await MainActor.run { result(Int(MobileGetPeerManualPort())) }
        }

      // Returns the marshalled radiance peer.Status, or "" when it could
      // not be read. The peer-status event stream carries transitions
      // only, and peer sharing resumes from persisted settings before the
      // UI is listening, so the UI needs to be able to ask outright.
      //
      // Detached like probeUPnP: this is an IPC round-trip bounded by a 5s
      // Go-side timeout, and the caller runs it from a post-frame callback
      // at first paint. Evaluating it on the main actor would stall
      // rendering for as long as the daemon takes to answer.
      case "getPeerStatus":
        Task.detached {
          let status = MobileGetPeerStatus()
          await MainActor.run { result(status) }
        }

      case "setUnboundedEnabled":
        guard let enabled: Bool = requireArg(call: call, name: "enabled", result: result) else { return }
        self.setUnboundedEnabled(result: result, enabled: enabled)

      case "isUnboundedEnabled":
        Task {
          await MainActor.run { result(MobileIsUnboundedEnabled()) }
        }

      case "probeUPnP":
        // UPnP M-SEARCH multicast wait — up to ~6s in MobileProbeUPnP.
        // Hop off the main actor (the Task default executor) so the
        // wait doesn't stall the UI, then deliver the bool back on
        // MainActor for the Flutter result callback.
        Task.detached {
          let available = MobileProbeUPnP()
          await MainActor.run { result(available) }
        }

      // One helper-invite operation (lantern-core/helper). Network-bound,
      // so it runs off the main actor. Never log the arguments.
      case "helperCall":
        let data = call.arguments as? [String: Any] ?? [:]
        let op = data["op"] as? String ?? ""
        let args = data["args"] as? String ?? "{}"
        Task.detached {
          var error: NSError?
          let json = MobileHelperCall(op, args, &error)
          await MainActor.run {
            if let error {
              result(FlutterError(code: "HELPER_CALL_FAILED", message: error.localizedDescription, details: nil))
            } else {
              result(json)
            }
          }
        }

      case "updateTelemetryEvents":
        guard let consent: Bool = self.decodeValue(from: call.arguments, result: result) else {
          return
        }
        self.updateTelemetryEvents(consent: consent, result: result)
      case "recordAppEvent":
        let data = call.arguments as? [String: Any]
        self.recordAppEvent(
          name: data?["name"] as? String ?? "",
          attributes: data?["attributes"] as? String ?? "",
          result: result)

      // Macos System extension methods
      case "triggerSystemExtension":
        self.triggerSystemExtensionFlow(result: result)
      case "isSystemExtensionInstalled":
        self.isSystemExtensionInstalled(result: result)
      case "openSystemExtensionSetting":
        self.openSystemExtensionSetting(result: result)

      //Payment methods
      case "stripeSubscriptionPaymentRedirect":
        let data = call.arguments as? [String: Any]
        self.stripeSubscriptionPaymentRedirect(result: result, data: data!)
        break
      case "paymentRedirect":
        let data = call.arguments as? [String: Any]
        self.paymentRedirect(result: result, data: data!)
        break
      case "stripeBillingPortal":
        self.stripeBillingPortal(result: result)
        break

      //Spilt Tunnling
      case "installedApps":
        self.installedApps(result: result)

      case "disableSplitTunneling":
        self.disableSplitTunneling(result: result)

      case "setSplitTunnelingEnabled":
        let enabled: Bool = requireArg(call: call, name: "enabled", result: result)!
        self.setSplitTunnelingEnabled(enabled: enabled, result: result)

      case "addSplitTunnelItem":
        let filterType: String = requireArg(call: call, name: "filterType", result: result)!
        let value: String = requireArg(call: call, name: "value", result: result)!
        self.addSplitTunnelItem(result: result, filterType: filterType, value: value)

      case "removeSplitTunnelItem":
        let filterType: String = requireArg(call: call, name: "filterType", result: result)!
        let value: String = requireArg(call: call, name: "value", result: result)!
        self.removeSplitTunnelItem(result: result, filterType: filterType, value: value)

      // Smart routing
      case "setRoutingMode":
        let enable = self.decodeValue(from: call.arguments, result: result) as Bool?
        self.setRoutingMode(result: result, enable: enable ?? false)

      case "checkVpnConflict":
        self.checkVpnConflict(result: result)

      case "isSmartRoutingEnabled":
        Task {
          await MainActor.run { result(MobileIsSmartRoutingEnabled()) }
        }

      case "isTelemetryEnabled":
        Task {
          await MainActor.run { result(MobileIsTelemetryEnabled()) }
        }

      case "isOAuthLogin":
        Task {
          await MainActor.run { result(MobileIsOAuthLogin()) }
        }

      case "getOAuthProvider":
        Task {
          await MainActor.run { result(MobileGetOAuthProvider()) }
        }

      case "patchSettings":
        guard let payload: String = self.decodeValue(from: call.arguments, result: result) else {
          return
        }
        self.patchSettings(payload: payload, result: result)

      case "getSettings":
        self.getSettings(result: result)

      case "patchEnvVars":
        guard let payload: String = self.decodeValue(from: call.arguments, result: result) else {
          return
        }
        self.patchEnvVars(payload: payload, result: result)

      case "getEnvVars":
        self.getEnvVars(result: result)

      case "runURLTests":
        self.runURLTests(result: result)

      case "sendConfigRequest":
        self.sendConfigRequest(result: result)

      case "clearTunnelCache":
        self.clearTunnelCache(result: result)

      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private func setupRadiance(environment: String, result: @escaping FlutterResult) {
    guard environment == "prod" || environment == "stage" else {
      result(
        FlutterError(
          code: "INVALID_ENVIRONMENT",
          message: "Radiance environment must be prod or stage",
          details: environment
        )
      )
      return
    }
    guard !isRadianceReady else {
      result(nil)
      return
    }

    let startupTime = Date()
    let opts = UtilsOpts()
    opts.dataDir = FilePath.dataDirectory.relativePath
    opts.logDir = FilePath.logsDirectory.relativePath
    opts.deviceid = ""
    opts.appVersion =
      Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    // Release builds leave logLevel empty so Go picks the build-type default.
    #if DEBUG
      opts.logLevel = "trace"
    #endif
    opts.env = environment
    opts.locale = Locale.current.identifier
    opts.timeZone = TimeZone.current.identifier
    appLogger.info(
      "Setting up Radiance in \(environment), logging to \(opts.logDir), dataDir: \(opts.dataDir), locale: \(opts.locale)"
    )

    var error: NSError?
    let success = MobileSetupRadiance(opts, FlutterEventListener.shared, &error)
    if let error {
      result(
        FlutterError(
          code: "RADIANCE_SETUP_FAILED",
          message: error.localizedDescription,
          details: error.debugDescription
        )
      )
      return
    }
    guard success else {
      result(
        FlutterError(
          code: "RADIANCE_SETUP_FAILED",
          message: "Radiance setup did not complete",
          details: nil
        )
      )
      return
    }

    isRadianceReady = true
    appLogger.info("Radiance setup took \(Date().timeIntervalSince(startupTime)) seconds")
    result(nil)
  }

  private func startVPN(result: @escaping FlutterResult) {
    Task {
      do {
        try await vpnManager.startTunnel()
        await MainActor.run {
          result("VPN started successfully.")
        }
      } catch {
        await MainActor.run {
          result(
            FlutterError(
              code: "START_FAILED",
              message: "Unable to start VPN tunnel.",
              details: error.localizedDescription
            )
          )
        }
      }
    }
  }

  private func isTagAvailable(result: @escaping FlutterResult, tag: String) {
    let available = MobileIsTagAvailable(tag)
    result(available)
  }

  private func connectToServer(result: @escaping FlutterResult, data: [String: Any]) {
    Task {
      do {
        let serverName = data["serverName"] as? String ?? ""
        try await self.vpnManager.connectToServer(serverName: serverName)
        await MainActor.run {
          result("VPN connected successfully to \(serverName).")
        }
      } catch {
        await MainActor.run {
          result(
            FlutterError(
              code: "CONNECT_TO_SERVER_FAILED",
              message: "Unable to connect to VPN server.",
              details: error.localizedDescription
            )
          )
        }
      }
    }
  }

  private func stopVPN(result: @escaping FlutterResult) {
    Task {
      do {
        try await vpnManager.stopTunnel()
        await MainActor.run {
          result("VPN stopped successfully.")
        }
      } catch {
        await MainActor.run {
          result(
            FlutterError(
              code: "STOP_FAILED",
              message: "Unable to stop VPN tunnel.",
              details: error.localizedDescription
            )
          )
        }
      }
    }
  }

  private func isVPNConnected(result: @escaping FlutterResult) {
    let status = vpnManager.connectionStatus
    let isConnected = status == .connected
    result(isConnected)
  }

  /// Returns true if a non-Lantern VPN interface is currently active.
  /// Uses getifaddrs() to scan for any UP+RUNNING utun/ppp interface.
  /// Guards against false positives by returning false when Lantern's
  /// own tunnel is already connected.
  private func checkVpnConflict(result: @escaping FlutterResult) {
    if vpnManager.connectionStatus == .connected {
      result(false)
      return
    }
    result(isAnotherVpnActive())
  }

  private func isAnotherVpnActive() -> Bool {
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0 else { return false }
    defer { freeifaddrs(ifaddr) }

    var ptr = ifaddr
    while let current = ptr {
      let flags = current.pointee.ifa_flags
      let isUp = (flags & UInt32(IFF_UP)) != 0
      let isRunning = (flags & UInt32(IFF_RUNNING)) != 0

      if isUp && isRunning,
        let namePtr = current.pointee.ifa_name,
        let addr = current.pointee.ifa_addr
      {
        let name = String(cString: namePtr)
        // Require AF_INET (IPv4) to exclude the always-present system utun0
        // which only carries an IPv6 link-local address (fe80::1).
        // Active VPN tunnels (WireGuard, OpenVPN, IKEv2, etc.) always
        // assign an IPv4 address to their tunnel interface.
        let isIPv4 = addr.pointee.sa_family == UInt8(AF_INET)
        if (name.hasPrefix("utun") || name.hasPrefix("ppp")) && isIPv4 {
          return true
        }
      }
      ptr = current.pointee.ifa_next
    }
    return false
  }

  // MARK: - Plans / OAuth / User data

  private func plans(result: @escaping FlutterResult, channel: String) {
    Task {
      var error: NSError?
      let data = MobilePlans(channel, &error)

      if let error {
        await self.handleFlutterError(error, result: result, code: "PLANS_ERROR")
        return
      }

      await MainActor.run {
        result(data)
      }
    }
  }

  private func appIconBytes(
    result: @escaping FlutterResult,
    iconPath: String,
    appPath: String,
    sizePx: Int
  ) {
    Task {
      if appPath.isEmpty {
        result(nil)
        return
      }

      let target = CGSize(width: sizePx, height: sizePx)

      let data: Data? = await MainActor.run {
        // Always prefer the bundle path
        let nsImage = NSWorkspace.shared.icon(forFile: appPath)
        return nsImage.pngData(resizeTo: target)
      }

      if let data, !data.isEmpty {
        result(FlutterStandardTypedData(bytes: data))
      } else {
        result(nil)
      }
    }
  }

  private func oauthLoginUrl(result: @escaping FlutterResult, provider: String) {
    Task {
      var error: NSError?
      let data = MobileOAuthLoginUrl(provider, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "OAUTH_LOGIN")
        return
      }
      await MainActor.run {
        result(data)
      }
    }
  }

  private func oauthLoginCallback(result: @escaping FlutterResult, token: String) {
    Task {
      var error: NSError?
      let json = MobileOAuthLoginCallback(token, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "OAUTH_LOGIN_CALLBACK")
        return
      }
      await MainActor.run {
        // Dart side expects bytes to utf8.decode — convert the gomobile-returned
        // string back to Data to preserve the Flutter contract.
        result(json.data(using: .utf8))
      }
    }
  }

  private func oauthDeviceLimitCallback(result: @escaping FlutterResult, token: String) {
    Task {
      var error: NSError?
      MobileOAuthDeviceLimitCallback(token, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "OAUTH_DEVICE_LIMIT_CALLBACK")
        return
      }
      await self.replyOK(result)
    }
  }

  private func getUserData(result: @escaping FlutterResult) {
    Task {
      var error: NSError?
      let json = MobileUserData(&error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "USER_DATA_ERROR")
        return
      }
      await MainActor.run {
        result(json.data(using: .utf8))
      }
    }
  }

  private func getDataCapInfo(result: @escaping FlutterResult) {
    Task {
      var error: NSError?
      let data = MobileGetDataCapInfo(&error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "FETCH_DATA_CAP_INFO_FAILED")
        return
      }
      await MainActor.run {
        result(data)
      }
    }
  }

  private func getUsageStats(result: @escaping FlutterResult) {
    Task {
      var error: NSError?
      let data = MobileGetUsageStats(&error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "FETCH_USAGE_STATS_FAILED")
        return
      }
      await MainActor.run {
        result(data)
      }
    }
  }

  private func resetUsageStats(result: @escaping FlutterResult) {
    Task {
      var error: NSError?
      MobileResetUsageStats(&error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "RESET_USAGE_STATS_FAILED")
        return
      }
      await self.replyOK(result)
    }
  }

  private func fetchUserData(result: @escaping FlutterResult) {
    Task {
      var error: NSError?
      let json = MobileFetchUserData(&error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "FETCH_USER_DATA_ERROR")
        return
      }
      await MainActor.run {
        result(json.data(using: .utf8))
      }
    }
  }

  func acknowledgeInAppPurchase(
    token: String, planId: String, couponCode: String, result: @escaping FlutterResult
  ) {
    Task {
      var error: NSError?
      let json = MobileAcknowledgeApplePurchase(token, planId, couponCode, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "ACKNOWLEDGE_FAILED")
        return
      }
      await MainActor.run {
        result(json.data(using: .utf8))
      }
    }
  }

  // MARK: - User management

  func startRecoveryByEmail(result: @escaping FlutterResult, email: String) {
    Task {
      var error: NSError?
      MobileStartRecoveryByEmail(email, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "RECOVERY_FAILED")
        return
      }
      await MainActor.run {
        result("Recovery email sent successfully.")
      }
    }
  }

  func validateRecoveryCode(result: @escaping FlutterResult, data: [String: Any]) {
    Task {
      let email = data["email"] as? String ?? ""
      let code = data["code"] as? String ?? ""
      var error: NSError?
      MobileValidateChangeEmailCode(email, code, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "VALIDATE_RECOVERY_CODE_FAILED")
        return
      }
      await MainActor.run {
        result("Recovery code validated successfully.")
      }
    }
  }

  func completeRecoveryByEmail(result: @escaping FlutterResult, data: [String: Any]) {
    Task {
      let email = data["email"] as? String ?? ""
      let code = data["code"] as? String ?? ""
      let newPassword = data["newPassword"] as? String ?? ""
      var error: NSError?
      MobileCompleteRecoveryByEmail(email, newPassword, code, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "COMPLETE_RECOVERY_FAILED")
        return
      }
      await MainActor.run {
        result("Change email completed successfully.")
      }
    }
  }

  func login(result: @escaping FlutterResult, data: [String: Any]) {
    Task {
      let email = data["email"] as? String ?? ""
      let password = data["password"] as? String ?? ""
      var error: NSError?
      let payload = MobileLogin(email, password, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "LOGIN_FAILED")
        return
      }
      await MainActor.run {
        result(payload.data(using: .utf8))
      }
    }
  }

  func signUp(result: @escaping FlutterResult, data: [String: Any]) {
    Task {
      let email = data["email"] as? String ?? ""
      let password = data["password"] as? String ?? ""
      var error: NSError?
      MobileSignUp(email, password, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "SIGNUP_FAILED")
        return
      }
      await self.replyOK(result)
    }
  }

  func logout(result: @escaping FlutterResult, email: String) {
    Task {
      var error: NSError?
      let payload = MobileLogout(email, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "LOGOUT_FAILED")
        return
      }
      await MainActor.run {
        result(payload.data(using: .utf8))
      }
    }
  }

  func deleteAccount(result: @escaping FlutterResult, data: [String: Any]) {
    Task {
      let email = data["email"] as? String ?? ""
      let password = data["password"] as? String ?? ""
      var error: NSError?
      let payload = MobileDeleteAccount(email, password, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "DELETE_ACCOUNT_FAILED")
        return
      }
      await MainActor.run {
        result(payload.data(using: .utf8))
      }
    }
  }

  func activationCode(result: @escaping FlutterResult, data: [String: Any]) {
    Task {
      let email = data["email"] as? String ?? ""
      let resellerCode = data["resellerCode"] as? String ?? ""
      var error: NSError?
      MobileActivationCode(email, resellerCode, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "ACTIVATION_CODE_FAILED")
        return
      }
      await MainActor.run {
        result("ok")
      }
    }
  }

  func verifyPassword(result: @escaping FlutterResult, data: [String: Any]) {
    Task {
      guard
        let email = data["email"] as? String, !email.isEmpty,
        let password = data["password"] as? String, !password.isEmpty
      else {
        await MainActor.run {
          result(
            FlutterError(
              code: "INVALID_ARGUMENTS",
              message: "Missing or invalid email/password",
              details: nil
            )
          )
        }
        return
      }
      var error: NSError?
      MobileVerifyPassword(email, password, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "VERIFY_PASSWORD_FAILED")
        return
      }
      await MainActor.run {
        result("ok")
      }
    }
  }

  func startChangeEmail(result: @escaping FlutterResult, data: [String: Any]) {
    Task {
      let email = data["newEmail"] as? String ?? ""
      let password = data["password"] as? String ?? ""
      var error: NSError?
      MobileStartChangeEmail(email, password, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "START_CHANGE_EMAIL_FAILED")
        return
      }
      await MainActor.run {
        result("ok")
      }
    }
  }

  func completeChangeEmail(result: @escaping FlutterResult, data: [String: Any]) {
    Task {
      let newEmail = data["newEmail"] as? String ?? ""
      let password = data["password"] as? String ?? ""
      let code = data["code"] as? String ?? ""

      var error: NSError?
      MobileCompleteChangeEmail(newEmail, password, code, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "COMPLETE_CHANGE_EMAIL_FAILED")
        return
      }

      await self.replyOK(result)
    }
  }

  func deviceRemove(result: @escaping FlutterResult, deviceId: String) {
    Task {
      var error: NSError?
      MobileRemoveDevice(deviceId, &error)
      if let error {
        appLogger.error("Failed to remove device: \(error.localizedDescription)")
        await self.handleFlutterError(error, result: result, code: "REMOVE_DEVICE_FAILED")
        return
      }
      await MainActor.run {
        appLogger.info("Device removed successfully.")
        result("ok")
      }
    }
  }

  private func removeDeviceForLogin(
    result: @escaping FlutterResult, deviceID: String, authorization: String
  ) {
    Task {
      var error: NSError?
      MobileRemoveDeviceForLogin(deviceID, authorization, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "REMOVE_DEVICE_FOR_LOGIN_FAILED")
        return
      }
      await self.replyOK(result)
    }
  }

  func referralAttach(result: @escaping FlutterResult, code: String) {
    Task {
      var error: NSError?
      MobileReferralAttachment(code, &error)
      if let error {
        appLogger.error("Failed to attach referral code: \(error.localizedDescription)")
        await self.handleFlutterError(error, result: result, code: "ATTACH_REFERRAL_CODE_FAILED")
        return
      }
      await MainActor.run {
        appLogger.info("Referral code attached successfully.")
        result("ok")
      }
    }
  }

  func referralAttachV2(
    result: @escaping FlutterResult, code: String, distributionChannel: String
  ) {
    Task {
      var error: NSError?
      let json = MobileReferralAttachmentV2(code, distributionChannel, &error)
      if let error {
        appLogger.error("Failed to attach referral code v2: \(error.localizedDescription)")
        await self.handleFlutterError(error, result: result, code: "ATTACH_REFERRAL_CODE_V2_FAILED")
        return
      }
      await MainActor.run {
        appLogger.info("Referral code attached successfully (v2).")
        result(json)
      }
    }
  }

  // MARK: - Private server methods

  func digitalOcean(result: @escaping FlutterResult) {
    Task {
      var error: NSError?
      MobileDigitalOceanPrivateServer(PrivateServerListener.shared, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "DIGITAL_OCEAN_ERROR")
        return
      }
      await MainActor.run {
        result("ok")
      }
    }
  }

  func googleCloud(result: @escaping FlutterResult) {
    Task {
      var error: NSError?
      MobileGoogleCloudPrivateServer(PrivateServerListener.shared, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "GOOGLE_CLOUD_ERROR")
        return
      }
      await MainActor.run {
        result("ok")
      }
    }
  }

  func selectAccount(result: @escaping FlutterResult, account: String) {
    Task {
      var error: NSError?
      MobileSelectAccount(account, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "SELECT_ACCOUNT_ERROR")
        return
      }
      await MainActor.run {
        result("ok")
      }
    }
  }

  func selectProject(result: @escaping FlutterResult, project: String) {
    Task {
      var error: NSError?
      MobileSelectProject(project, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "SELECT_PROJECT_ERROR")
        return
      }
      await MainActor.run {
        result("ok")
      }
    }
  }

  func startDeployment(result: @escaping FlutterResult, data: [String: Any]) {
    Task {
      let location = data["location"] as? String ?? ""
      let serverName = data["serverName"] as? String ?? ""

      var error: NSError?
      let success = MobileStartDeployment(location, serverName, &error)

      if let error {
        await self.handleFlutterError(error, result: result, code: "START_DEPLOYMENT_ERROR")
        return
      }

      await MainActor.run {
        result(success ? "ok" : "failed")
      }
    }
  }

  func cancelDeployment(result: @escaping FlutterResult) {
    Task {
      var error: NSError?
      let success = MobileCancelDeployment(&error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "CANCEL_DEPLOYMENT_ERROR")
        return
      }
      await MainActor.run {
        result(success ? "ok" : "failed")
      }
    }
  }

  func addServerManually(result: @escaping FlutterResult, data: [String: Any]) {
    Task {
      let ip = data["ip"] as? String
      let port = data["port"] as? String
      let accessToken = data["accessToken"] as? String
      let serverName = data["serverName"] as? String
      var error: NSError?
      MobileAddServerManagerInstance(
        ip, port, accessToken, serverName, PrivateServerListener.shared, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "ADD_SERVER_MANUALLY_ERROR")
        return
      }
      await MainActor.run {
        result("ok")
      }
    }
  }

  func inviteToServerManagerInstance(result: @escaping FlutterResult, data: [String: Any]) {
    Task {
      let ip = data["ip"] as? String ?? ""
      let port = data["port"] as? String ?? ""
      let accessToken = data["accessToken"] as? String ?? ""
      let inviteName = data["inviteName"] as? String ?? ""
      var error: NSError?
      let successKey = MobileInviteToServerManagerInstance(
        ip, port, accessToken, inviteName, &error)
      if let error {
        await self.handleFlutterError(
          error, result: result, code: "INVITE_TO_SERVER_MANAGER_INSTANCE_ERROR")
        return
      }
      await MainActor.run {
        result(successKey)
      }
    }
  }

  func revokeServerManagerInstance(result: @escaping FlutterResult, data: [String: Any]) {
    Task {
      let ip = data["ip"] as? String ?? ""
      let port = data["port"] as? String ?? ""
      let accessToken = data["accessToken"] as? String ?? ""
      let inviteName = data["inviteName"] as? String ?? ""
      var error: NSError?
      _ = MobileRevokeServerManagerInvite(ip, port, accessToken, inviteName, &error)
      if let error {
        await self.handleFlutterError(
          error, result: result, code: "REVOKE_SERVER_MANAGER_INSTANCE_ERROR")
        return
      }
      await self.replyOK(result)
    }
  }

  func validateSession(result: @escaping FlutterResult) {
    Task {
      var error: NSError?
      MobileValidateSession(&error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "VALIDATE_SESSION_ERROR")
        return
      }
      await self.replyOK(result)
    }
  }

  func addServerBasedOnURLs(result: @escaping FlutterResult, data: [String: Any]) {
    Task {
      let urls = data["urls"] as? String ?? ""
      let skipVerification = data["skipValidation"] as? Bool ?? false
      var error: NSError?

      let tags = MobileAddServerBasedOnURLs(urls, skipVerification, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "ADD_SERVER_BASED_ON_URLS_ERROR")
        return
      }
      await MainActor.run { result(tags) }
    }
  }

  func deletePrivateServerByName(result: @escaping FlutterResult, name: String) {
    Task {
      var error: NSError?
      MobileDeletePrivateServerByName(name, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "DELETE_PRIVATE_SERVER_ERROR")
        return
      }
      await self.replyOK(result)
    }
  }

  func updatePrivateServerName(result: @escaping FlutterResult, data: [String: Any]) {
    Task {
      let oldName = data["oldName"] as? String ?? ""
      let newName = data["newName"] as? String ?? ""
      var error: NSError?
      MobileUpdatePrivateServerName(oldName, newName, &error)
      if let error {
        await self.handleFlutterError(
          error, result: result, code: "UPDATE_PRIVATE_SERVER_NAME_ERROR")
        return
      }
      await self.replyOK(result)
    }
  }

  func getSplitTunnelItems(result: @escaping FlutterResult, filterType: String) {
    Task {
      var error: NSError?
      let json = MobileGetSplitTunnelItems(filterType, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "GET_SPLIT_TUNNEL_ITEMS_ERROR")
        return
      }
      await MainActor.run { result(json) }
    }
  }

  private func splitTunnelCall<T>(result: @escaping FlutterResult, _ call: @escaping (NSErrorPointer) -> T) {
    Task {
      var error: NSError?
      let response = call(&error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "SPLIT_TUNNEL_ERROR")
        return
      }
      await MainActor.run { result(response) }
    }
  }

  // MARK: - Feature flags / locale / servers / issues

  func featureFlags(result: @escaping FlutterResult) {
    Task {
      let flags = MobileAvailableFeatures() ?? ""
      await MainActor.run {
        result(flags.isEmpty ? "{}" : flags)
      }
    }
  }

  func updateLocale(result: @escaping FlutterResult, locale: String) {
    Task {
      var error: NSError?
      MobileUpdateLocale(locale, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "UPDATE_LOCALE_ERROR")
        return
      }
      await self.replyOK(result)
    }
  }

  func updateTimeZone(result: @escaping FlutterResult, timeZone: String) {
    Task {
      var error: NSError?
      MobileUpdateTimeZone(timeZone, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "UPDATE_TIME_ZONE_ERROR")
        return
      }
      await self.replyOK(result)
    }
  }

  func currentUserMessage(result: @escaping FlutterResult) {
    Task {
      var error: NSError?
      let message = MobileCurrentUserMessage(&error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "CURRENT_USER_MESSAGE_ERROR")
        return
      }
      await MainActor.run { result(message ?? "null") }
    }
  }

  func refreshUserMessages(result: @escaping FlutterResult) {
    Task {
      var error: NSError?
      MobileRefreshUserMessages(&error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "REFRESH_USER_MESSAGES_ERROR")
        return
      }
      await self.replyOK(result)
    }
  }

  func acknowledgeUserMessage(result: @escaping FlutterResult, displayID: String, accountID: String) {
    Task {
      var error: NSError?
      MobileAcknowledgeUserMessage(displayID, accountID, &error)
      if let error {
        await self.handleFlutterError(
          error, result: result, code: "ACKNOWLEDGE_USER_MESSAGE_ERROR")
        return
      }
      await self.replyOK(result)
    }
  }

  func setUserMessageActivity(result: @escaping FlutterResult, active: Bool) {
    Task {
      var error: NSError?
      MobileSetUserMessageActivity(active, &error)
      if let error {
        await self.handleFlutterError(
          error, result: result, code: "SET_USER_MESSAGE_ACTIVITY_ERROR")
        return
      }
      await self.replyOK(result)
    }
  }

  func getLanternAvailableServers(result: @escaping FlutterResult) {
    Task {
      var error: NSError?
      let servers = MobileGetAvailableServers(&error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "GET_LANTERN_SERVERS_ERROR")
        return
      }
      await MainActor.run {
        let s = servers ?? ""
        result(s.isEmpty ? "[]" : s)
      }
    }
  }

  func getSelectedServerJSON(result: @escaping FlutterResult) {
    Task {
      var error: NSError?
      let json = MobileGetSelectedServerJSON(&error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "GET_SELECTED_SERVER_ERROR")
        return
      }
      await MainActor.run {
        let s = json ?? ""
        result(s.isEmpty ? "{}" : s)
      }
    }
  }

  func getAutoServerLocation(result: @escaping FlutterResult) {
    Task {
      var error: NSError?
      let location = MobileGetAutoLocation(&error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "GET_AUTO_LOCATION_ERROR")
        return
      }
      await MainActor.run {
        result(location)
      }
    }
  }

  func reportIssue(result: @escaping FlutterResult, data: [String: Any]) {
    Task {
      let email = data["email"] as? String ?? ""
      let issueType = data["issueType"] as? String ?? ""
      let description = data["description"] as? String ?? ""
      let device = data["device"] as? String ?? ""
      let model = data["model"] as? String ?? ""
      let logFilePath = data["logFilePath"] as? String ?? ""
      let attachments = data["attachments"] as? [[String: Any]] ?? []
      let attachmentsJSON = reportIssueAttachmentsJSON(attachments)

      var error: NSError?
      MobileReportIssue(
        email,
        issueType,
        description,
        device,
        model,
        logFilePath,
        attachmentsJSON,
        &error
      )
      if let error {
        await self.handleFlutterError(error, result: result, code: "REPORT_ISSUE_ERROR")
        return
      }
      await MainActor.run {
        result("ok")
      }
    }
  }

  private func reportIssueAttachmentsJSON(_ attachments: [[String: Any]]) -> String {
    guard JSONSerialization.isValidJSONObject(attachments),
      let data = try? JSONSerialization.data(withJSONObject: attachments),
      let json = String(data: data, encoding: .utf8)
    else {
      return "[]"
    }
    return json
  }

  func setSnapshotPolling(result: @escaping FlutterResult, on: Bool) {
    Task {
      var error: NSError?
      MobileSetSnapshotPolling(on, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "SET_SNAPSHOT_POLLING_ERROR")
        return
      }
      await MainActor.run {
        result("ok")
      }
    }
  }

  func setBlockAdsEnabled(result: @escaping FlutterResult, enabled: Bool) {
    Task {
      var error: NSError?
      MobileSetBlockAdsEnabled(enabled, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "SET_BLOCK_ADS_ERROR")
        return
      }
      await MainActor.run {
        result("ok")
      }
    }
  }

  func setPeerProxyEnabled(result: @escaping FlutterResult, enabled: Bool) {
    Task {
      var error: NSError?
      MobileSetPeerShareEnabled(enabled, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "SET_PEER_PROXY_ERROR")
        return
      }
      await MainActor.run {
        result("ok")
      }
    }
  }

  func setPeerManualPort(result: @escaping FlutterResult, port: Int) {
    Task {
      var error: NSError?
      MobileSetPeerManualPort(port, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "SET_PEER_MANUAL_PORT_ERROR")
        return
      }
      await MainActor.run {
        result("ok")
      }
    }
  }

  func setUnboundedEnabled(result: @escaping FlutterResult, enabled: Bool) {
    Task {
      var error: NSError?
      MobileSetUnboundedEnabled(enabled, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "SET_UNBOUNDED_ENABLED_ERROR")
        return
      }
      await MainActor.run {
        result("ok")
      }
    }
  }

  func recordAppEvent(name: String, attributes: String, result: @escaping FlutterResult) {
    Task {
      var error: NSError?
      MobileRecordAppEvent(name, attributes, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "RECORD_APP_EVENT_ERROR")
        return
      }
      await self.replyOK(result)
    }
  }

  func updateTelemetryEvents(consent: Bool, result: @escaping FlutterResult) {
    Task {
      var error: NSError?
      MobileUpdateTelemetryConsent(consent, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "UPDATE_TELEMETRY_EVENTS_ERROR")
        return
      }
      await MainActor.run {
        result("ok")
      }
    }
  }

  // MARK: - Developer mode

  func patchSettings(payload: String, result: @escaping FlutterResult) {
    Task {
      var error: NSError?
      MobilePatchSettings(payload, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "PATCH_SETTINGS_ERROR")
        return
      }
      await MainActor.run { result("ok") }
    }
  }

  func getSettings(result: @escaping FlutterResult) {
    Task {
      var error: NSError?
      let json = MobileGetSettings(&error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "GET_SETTINGS_ERROR")
        return
      }
      await MainActor.run { result(json ?? "{}") }
    }
  }

  func patchEnvVars(payload: String, result: @escaping FlutterResult) {
    Task {
      var error: NSError?
      let json = MobilePatchEnvVars(payload, &error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "PATCH_ENV_VARS_ERROR")
        return
      }
      await MainActor.run { result(json ?? "{}") }
    }
  }

  func getEnvVars(result: @escaping FlutterResult) {
    Task {
      var error: NSError?
      let json = MobileGetEnvVars(&error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "GET_ENV_VARS_ERROR")
        return
      }
      await MainActor.run { result(json ?? "{}") }
    }
  }

  func runURLTests(result: @escaping FlutterResult) {
    Task {
      var error: NSError?
      MobileRunURLTests(&error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "RUN_URL_TESTS_ERROR")
        return
      }
      await MainActor.run { result("ok") }
    }
  }

  func sendConfigRequest(result: @escaping FlutterResult) {
    Task {
      var error: NSError?
      MobileSendConfigRequest(&error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "SEND_CONFIG_REQUEST_ERROR")
        return
      }
      await MainActor.run { result("ok") }
    }
  }

  func clearTunnelCache(result: @escaping FlutterResult) {
    Task {
      var error: NSError?
      MobileClearTunnelCache(&error)
      if let error {
        await self.handleFlutterError(error, result: result, code: "CLEAR_TUNNEL_CACHE_ERROR")
        return
      }
      await MainActor.run { result("ok") }
    }
  }

  // Payment Methods
  func stripeSubscriptionPaymentRedirect(result: @escaping FlutterResult, data: [String: Any]) {
    Task.detached {
      let email = data["email"] as? String ?? ""
      let planId = data["planId"] as? String ?? ""
      let type = data["type"] as? String ?? ""
      let couponCode = data["couponCode"] as? String ?? ""
      let idempotencyKey: String
      do {
        idempotencyKey = try self.paymentRedirectIdempotencyKey(from: data)
      } catch {
        await self.handleFlutterError(error, result: result, code: "STRIPE_PAYMENT_REDIRECT_ERROR")
        return
      }
      var error: NSError?
      let url = MobileStripeSubscriptionPaymentRedirect(
        type,
        planId,
        email,
        idempotencyKey,
        couponCode,
        &error
      )
      if let err = error {
        await self.handleFlutterError(err, result: result, code: "STRIPE_PAYMENT_REDIRECT_ERROR")
        return
      }
      await MainActor.run {
        result(url)
      }
    }
  }

  func paymentRedirect(result: @escaping FlutterResult, data: [String: Any]) {
    Task.detached {
      let provider = data["provider"] as? String ?? ""
      let planId = data["planId"] as? String ?? ""
      let email = data["email"] as? String ?? ""
      let couponCode = data["couponCode"] as? String ?? ""
      let idempotencyKey: String
      do {
        idempotencyKey = try self.paymentRedirectIdempotencyKey(from: data)
      } catch {
        await self.handleFlutterError(error, result: result, code: "PAYMENT_REDIRECT_ERROR")
        return
      }
      var error: NSError?
      let url = MobilePaymentRedirect(
        provider,
        planId,
        email,
        idempotencyKey,
        couponCode,
        &error
      )
      if let err = error {
        await self.handleFlutterError(err, result: result, code: "PAYMENT_REDIRECT_ERROR")
        return
      }
      await MainActor.run {
        result(url)
      }
    }
  }

  func stripeBillingPortal(result: @escaping FlutterResult) {
    Task.detached {
      var error: NSError?
      let url = MobileStripeBillingPortalUrl(&error)
      if let err = error {
        await self.handleFlutterError(err, result: result, code: "STRIPE_BILLING_PORTAL_ERROR")
        return
      }
      await MainActor.run {
        result(url)
      }
    }
  }

  // Macos System extension methods
  func triggerSystemExtensionFlow(result: @escaping FlutterResult) {
    Task.detached {
      SystemExtensionManager.shared.activateExtension()
      await MainActor.run {
        result("ok")
      }
    }
  }

  //Check if system extension is installed or not
  func isSystemExtensionInstalled(result: @escaping FlutterResult) {
    Task.detached {
      SystemExtensionManager.shared.checkInstallationStatus()
      await MainActor.run {
        result("ok")
      }
    }
  }

  func openSystemExtensionSetting(result: @escaping FlutterResult) {
    SystemExtensionManager.shared.openPrivacyAndSecuritySettings()
    result("ok")
  }

  // Split Tunneling Methods

  private func installedApps(result: @escaping FlutterResult) {
    Task {
      let dataDir = FilePath.dataDirectory

      var error: NSError?
      let json = MobileLoadInstalledApps(dataDir.path, &error)

      if let err = error {
        result(
          FlutterError(
            code: "INSTALLED_APPS_ERROR",
            message: err.localizedDescription,
            details: err.debugDescription))
        return
      }
      result(json)
    }
  }

  func addSplitTunnelItem(
    result: @escaping FlutterResult,
    filterType: String,
    value: String
  ) {
    Task {
      var error: NSError?
      MobileAddSplitTunnelItem(filterType, value, &error)
      if let err = error {
        await self.handleFlutterError(err, result: result, code: "ADD_SPLIT_TUNNEL_ITEM_FAILED")
        return
      }
      await MainActor.run {
        result("ok")
      }
    }
  }

  func removeSplitTunnelItem(
    result: @escaping FlutterResult,
    filterType: String,
    value: String
  ) {
    Task {
      var error: NSError?
      MobileRemoveSplitTunnelItem(filterType, value, &error)
      if let err = error {
        await MainActor.run {
          result(
            FlutterError(
              code: "REMOVE_SPLIT_TUNNEL_ITEM_FAILED",
              message: err.localizedDescription,
              details: err.debugDescription))
        }
        return
      }
      await MainActor.run {
        result("ok")
      }
    }
  }

  func disableSplitTunneling(result: @escaping FlutterResult) {
    Task.detached {
      var error: NSError?
      MobileSetSplitTunnelingEnabled(false, &error)
      if let err = error {
        await self.handleFlutterError(err, result: result, code: "REPORT_ISSUE_ERROR")
        return
      }
      await MainActor.run {
        result("ok")
      }
    }
  }

  private func setSplitTunnelingEnabled(enabled: Bool, result: @escaping FlutterResult) {
    Task.detached {
      var error: NSError?
      MobileSetSplitTunnelingEnabled(enabled, &error)
      if let err = error {
        await self.handleFlutterError(err, result: result, code: "SET_SPLIT_TUNNELING_FAILED")
        return
      }
      await MainActor.run { result("ok") }
    }
  }

  //Smart routing

  private func setRoutingMode(result: @escaping FlutterResult, enable: Bool) {
    Task.detached {
      var error: NSError?
      MobileSetSmartRoutingEnabled(enable, &error)
      if let err = error {
        await self.handleFlutterError(err, result: result, code: "SET_SMART_ROUTING_MODE_FAILED")
        return
      }
      await MainActor.run { result("ok") }
    }
  }

  // MARK: - Utils

  private func paymentRedirectIdempotencyKey(from data: [String: Any]) throws -> String {
    let idempotencyKey = (data["idempotencyKey"] as? String ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if idempotencyKey.isEmpty {
      throw NSError(
        domain: "LanternPayment",
        code: 0,
        userInfo: [NSLocalizedDescriptionKey: "Payment redirect idempotency key is required"]
      )
    }
    return idempotencyKey
  }

  /// Helper for handling Flutter errors
  private func handleFlutterError(
    _ error: Error?,
    result: @escaping FlutterResult,
    code: String = "UNKNOWN_ERROR"
  ) async {
    guard let error = error else { return }
    let nsError = error as NSError
    await MainActor.run {
      result(
        FlutterError(
          code: code,
          message: nsError.localizedDescription,
          details: nsError.debugDescription
        )
      )
    }
  }

  @MainActor
  private func replyOK(_ result: FlutterResult) {
    result("ok")
  }

  // MARK: - Argument helpers

  private func decodeDict(
    from arguments: Any?,
    result: @escaping FlutterResult,
    code: String = "INVALID_ARGUMENTS"
  ) -> [String: Any]? {
    guard let dict = arguments as? [String: Any] else {
      result(
        FlutterError(
          code: code,
          message: "Missing or invalid arguments",
          details: nil
        )
      )
      return nil
    }
    return dict
  }

  private func decodeValue<T>(
    from arguments: Any?,
    result: @escaping FlutterResult,
    code: String = "INVALID_ARGUMENTS"
  ) -> T? {
    guard let value = arguments as? T else {
      result(
        FlutterError(
          code: code,
          message: "Missing or invalid arguments",
          details: nil
        )
      )
      return nil
    }
    return value
  }

  func requireArg<T>(
    call: FlutterMethodCall,
    name: String,
    result: FlutterResult
  ) -> T? {
    guard
      let arguments = call.arguments as? [String: Any],
      let value = arguments[name] as? T
    else {
      result(
        FlutterError(
          code: "INVALID_ARGUMENTS",
          message: "Missing or invalid argument: \(name)",
          details: nil
        )
      )
      return nil
    }

    return value
  }

}

extension NSImage {
  @MainActor
  fileprivate func pngData(resizeTo targetSize: CGSize) -> Data? {
    // Fast path: try CGImage-backed conversion
    var rect = NSRect(origin: .zero, size: targetSize)
    if let cg = self.cgImage(forProposedRect: &rect, context: nil, hints: nil) {
      let rep = NSBitmapImageRep(cgImage: cg)
      rep.size = targetSize
      return rep.representation(using: .png, properties: [:])
    }

    // Fallback: draw into a bitmap (more reliable for some NSImage types)
    let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil,
      pixelsWide: Int(targetSize.width),
      pixelsHigh: Int(targetSize.height),
      bitsPerSample: 8,
      samplesPerPixel: 4,
      hasAlpha: true,
      isPlanar: false,
      colorSpaceName: .deviceRGB,
      bytesPerRow: 0,
      bitsPerPixel: 0
    )
    guard let rep else { return nil }

    rep.size = targetSize
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }

    guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.current = ctx
    ctx.imageInterpolation = .high

    self.draw(
      in: NSRect(origin: .zero, size: targetSize),
      from: .zero,
      operation: .sourceOver,
      fraction: 1.0
    )

    return rep.representation(using: .png, properties: [:])
  }
}
