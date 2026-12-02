//
//  VPNManager.swift
//  Lantern
//

import Combine
import Network
import NetworkExtension

class VPNManager: VPNBase {
  private var observer: NSObjectProtocol?
  static let shared: VPNManager = VPNManager()

  @Published private(set) var connectionStatus: NEVPNStatus = .disconnected {
    didSet {
      guard oldValue != connectionStatus else { return }
      appLogger.info(
        "VPN connection status changed: \(oldValue.rawValue) -> \(connectionStatus.rawValue)")
      didUpdateConnectionStatusCallback?(connectionStatus)
      if let status = connectionStatus.widgetStatus {
        VPNWidgetStore.setStatus(status)
      }
    }
  }

  /// Callback closure to notify about connection status updates.
  var didUpdateConnectionStatusCallback: ((NEVPNStatus) -> Void)?

  init() {
    observer = NotificationCenter.default.addObserver(
      forName: .NEVPNStatusDidChange, object: nil, queue: nil
    ) { [weak self] notification in
      guard let connection = notification.object as? NEVPNConnection else { return }
      self?.connectionStatus = connection.status
    }
    appLogger.log("VPNManager initialized")
    Task {
      await restoreVPNStatus()
    }

  }

  //    Restores the VPN connection status from the system when the user closes the app without disconnecting VPN.
  func restoreVPNStatus() async {
    appLogger.log("Restoring VPN status...")

    do {
      let vpnManagerFound = await Profile.shared.vpnManagerExists()
      if !vpnManagerFound {
        appLogger.log("No existing VPN profile found during restore. must be first run.")
        return
      }

      guard let manager = await Profile.shared.getManager() else {
        let msg = "Unable to load or create VPN manager."
        appLogger.error(msg)
        throw NSError(
          domain: "VPNManagerError",
          code: 1003,
          userInfo: [NSLocalizedDescriptionKey: msg]
        )
      }
      let status = manager.connection.status
      appLogger.log("Restored VPN status: \(status.rawValue)")
      self.connectionStatus = status
    } catch {
      appLogger.error("Failed to restore VPN status: \(error.localizedDescription)")
    }
  }

  deinit {
    if let observer {
      NotificationCenter.default.removeObserver(observer)
    }
  }
  // MARK: - VPN Control Methods

  /// Starts Smart Location or selects it on the active tunnel.
  func startTunnel() async throws {
    appLogger.log("Starting tunnel..")
    guard let manager = await Profile.shared.getManager() else {
      let msg = "Unable to load or create VPN manager."
      appLogger.error(msg)
      throw NSError(
        domain: "VPNManagerError",
        code: 1003,
        userInfo: [NSLocalizedDescriptionKey: msg]
      )
    }

    switch manager.connection.status {
    case .connected:
      appLogger.info("VPN is already connected, sending lantern/auto command to extension")
      try await triggerExtensionMethod(on: manager.connection, methodName: "Lantern")
    case .disconnected, .invalid:
      try manager.connection.startVPNTunnel(options: [
        "netEx.Type": "Lantern" as NSString,
        "netEx.StartReason": "User Initiated" as NSString,
      ])
    default:
      throw NSError(
        domain: "VPNManagerError", code: 1004,
        userInfo: [NSLocalizedDescriptionKey: "Cannot select Smart Location while the VPN is changing state."]
      )
    }
    VPNWidgetStore.setServerName(VPNWidgetState.autoServerName)
  }

  func connectToServer(
    serverName: String,
  ) async throws {
    guard let manager = await Profile.shared.getManager() else {
      let msg = "Unable to load or create VPN manager."
      appLogger.error(msg)
      throw NSError(
        domain: "VPNManagerError",
        code: 1003,
        userInfo: [NSLocalizedDescriptionKey: msg]
      )
    }

    VPNWidgetStore.setServerName(serverName)
    if manager.connection.status == .connected || manager.connection.status == .connecting {
      appLogger.info("VPN is already connected, sending privateServer command to extension")
      try await triggerExtensionMethod(
        on: manager.connection,
        methodName: "PrivateServer",
        params: ["server": serverName]
      )
      return
    }
    let options: [String: NSObject] = [
      "netEx.Type": "PrivateServer" as NSString,
      "netEx.StartReason": "Private server Initiated" as NSString,
      "netEx.ServerName": serverName as NSString,
    ]
    try manager.connection.startVPNTunnel(options: options)
    //    self.manager.isOnDemandEnabled = true
    //    try await self.saveThenLoadProvider()

  }

  /// Stops the VPN tunnel.
  /// Terminates the VPN connection and updates the configuration.
  func stopTunnel() async throws {
    switch connectionStatus {
    case .connected, .connecting, .reasserting: break
    default: return
    }

    guard let manager = await Profile.shared.getManager() else {
      let msg = "Unable to load or create VPN manager."
      appLogger.error(msg)
      throw NSError(
        domain: "VPNManagerError",
        code: 1003,
        userInfo: [NSLocalizedDescriptionKey: msg]
      )
    }
    let startTime = Date()
    appLogger.log("Stopping tunnel..")

    manager.connection.stopVPNTunnel()
    manager.isOnDemandEnabled = false
    let elapsed = Date().timeIntervalSince(startTime)
    appLogger.log("Tunnel stopped successfully in \(elapsed) seconds")
  }

  // MARK: - Widget / App Intent entry point

  /// Applies an action requested from the widget or Control Center. Reconnects
  /// to the server the user last chose so the widget never silently downgrades
  /// a private-server session to "auto".
  func perform(widgetAction action: VPNWidgetAction) async throws {
    switch action {
    case .toggle:
      switch connectionStatus {
      case .connected, .connecting, .reasserting:
        try await stopTunnel()
      case .disconnected, .invalid:
        try await startFromWidget()
      default:
        appLogger.info("Widget toggle ignored while status is \(connectionStatus.rawValue)")
      }
    case .connect:
      guard connectionStatus == .disconnected || connectionStatus == .invalid else { return }
      try await startFromWidget()
    case .disconnect:
      try await stopTunnel()
    }
  }

  private func startFromWidget() async throws {
    let state = VPNWidgetStore.load()
    if state.isAutoServer {
      try await startTunnel()
    } else {
      try await connectToServer(serverName: state.serverName)
    }
  }

  /// MARK: - Extension Communication
  /// Triggers a method in the VPN extension and handles the response.
  private func triggerExtensionMethod(
    on connection: NEVPNConnection,
    methodName: String,
    params: [String: Any] = [:]
  ) async throws {
    guard let session = connection as? NETunnelProviderSession else {
      throw NSError(
        domain: "VPNManager", code: -1,
        userInfo: [NSLocalizedDescriptionKey: "Could not get tunnel session"])
    }

    let messageDict: [String: Any] = ["method": methodName, "params": params]
    let messageData = try JSONSerialization.data(withJSONObject: messageDict)

    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      do {
        try session.sendProviderMessage(messageData) { responseData in
          guard let data = responseData else {
            return continuation.resume(
              throwing: NSError(
                domain: "VPNManager", code: -2,
                userInfo: [NSLocalizedDescriptionKey: "No response from provider"]))
          }

          let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
          if let errorMsg = reply?["error"] as? String {
            continuation.resume(
              throwing: NSError(
                domain: "VPNManager", code: -3, userInfo: [NSLocalizedDescriptionKey: errorMsg]))
          } else if reply?["result"] is String {
            continuation.resume()
          } else {
            continuation.resume(
              throwing: NSError(
                domain: "VPNManager", code: -4,
                userInfo: [NSLocalizedDescriptionKey: "Invalid response format"]))
          }
        }
      } catch {
        continuation.resume(throwing: error)
      }
    }
  }

}
