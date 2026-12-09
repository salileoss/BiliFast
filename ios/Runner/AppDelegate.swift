import AVFoundation
import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    do {
      try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
    } catch {
      print("audio session category failed: \(error)")
    }
    // Each rate change (holding for 2×, picking a speed) stops AVPlayer's clock, picture and sound, for about
    // 30 ms + 1.6 audio IO buffers while sound plays: 59 ms at the system's 21 ms buffer, 38 ms at 5 ms (iPhone 16 Pro,
    // iOS 27.2.1). The audio path then wakes four times as often, a small power cost.
    try? AVAudioSession.sharedInstance().setPreferredIOBufferDuration(0.005)
    OfflineTransfers.shared.resume()
    NotifyHost.shared.launch()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  /// 离线缓存's background transfers finished or need the app while it was suspended or closed.
  override func application(
    _ application: UIApplication,
    handleEventsForBackgroundURLSession identifier: String,
    completionHandler: @escaping () -> Void
  ) {
    guard OfflineTransfers.identifiers.contains(identifier) else {
      super.application(application, handleEventsForBackgroundURLSession: identifier, completionHandler: completionHandler)
      return
    }
    OfflineTransfers.shared.handleEvents(identifier: identifier, completion: completionHandler)
  }

  /// Full screen is the same page rotated, so the app turns only when Dart allows it through DeviceChannel. An
  /// override: Swift mirrors UIApplicationDelegate's methods onto FlutterAppDelegate, which adopts the protocol, as
  /// with didFinishLaunchingWithOptions above.
  override func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
    MainActor.assumeIsolated { DeviceChannel.mask }
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "KeychainChannel") {
      KeychainChannel.register(with: registrar.messenger())
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "PlayerChannel") {
      PlayerChannel.register(with: registrar)
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "LogServerDiscovery") {
      LogServerDiscovery.register(with: registrar.messenger())
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "PasteControl") {
      PasteControl.register(with: registrar)
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "SkinVideoView") {
      SkinVideoView.register(with: registrar)
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "GlassBarView") {
      GlassBarView.register(with: registrar)
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "LegacyDefaults") {
      LegacyDefaults.register(with: registrar.messenger())
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "DeviceChannel") {
      DeviceChannel.register(with: registrar.messenger())
      MainActor.assumeIsolated { NetworkMonitor.start() }
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "WebCookies") {
      WebCookies.register(with: registrar.messenger())
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "PictureDecoder") {
      PictureDecoder.register(with: registrar.messenger())
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "OfflineHost") {
      OfflineHost.register(with: registrar.messenger())
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "NotifyHost") {
      NotifyHost.register(with: registrar.messenger())
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "LaunchVariables") {
      registerLaunchVariables(with: registrar.messenger())
    }
  }

  /// Dart's Platform.environment is empty on iOS, so the measuring runs' BILIFAST_* launch variables reach
  /// PlaybackTuning through this; nothing else from the environment leaves Swift.
  private func registerLaunchVariables(with messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "bilifast/launch", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      guard call.method == "env" else { return result(FlutterMethodNotImplemented) }
      result(ProcessInfo.processInfo.environment.filter { $0.key.hasPrefix("BILIFAST_") })
    }
  }
}
