import AppIntents
import Flutter
import UIKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    UNUserNotificationCenter.current().delegate = self
    Recorder.launch()  // here, not with the Flutter engine: a background relaunch for the BLE recorder has no UI
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  override func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    if notification.request.identifier.hasPrefix("local-") {
      completionHandler([.banner, .list])
      return
    }
    if !MicInterruptNotice.shouldPresentInForeground(identifier: notification.request.identifier) {
      completionHandler([])
      return
    }
    super.userNotificationCenter(center, willPresent: notification, withCompletionHandler: completionHandler)
  }

  override func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    if response.notification.request.identifier.hasPrefix("local-"),
       let link = response.notification.request.content.userInfo["localLink"] as? String, link.hasPrefix("local:") {
      DeepLink.deliver(link)
      completionHandler()
      return
    }
    if response.notification.request.identifier == MicInterruptNotice.identifier {
      Recorder.handleMicInterruptNotificationTap()
      completionHandler()
      return
    }
    super.userNotificationCenter(center, didReceive: response, withCompletionHandler: completionHandler)
  }

  override func applicationWillTerminate(_ application: UIApplication) {
    if #available(iOS 17.0, *) { Glance.shutdown() }
    super.applicationWillTerminate(application)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    QrScanner.register(with: engineBridge.pluginRegistry.registrar(forPlugin: "QrScanner")!)
    let messenger = engineBridge.pluginRegistry.registrar(forPlugin: "Recorder")!.messenger()
    Recorder.register(messenger)
    SystemEntries.register(messenger)
  }
}

@available(iOS 16.0, *)
struct StartRecordingIntent: AppIntent {
  static var title: LocalizedStringResource = "Start recording"
  static var description = IntentDescription("Start recording with the selected audio source.")
  static var openAppWhenRun = true
  @MainActor func perform() async throws -> some IntentResult {
    RecordingShortcut.request("start")
    return .result()
  }
}

@available(iOS 16.0, *)
struct StopRecordingIntent: AppIntent {
  static var title: LocalizedStringResource = "Stop recording"
  static var description = IntentDescription("Stop recording with the selected audio source.")
  static var openAppWhenRun = true
  @MainActor func perform() async throws -> some IntentResult {
    RecordingShortcut.request("stop")
    return .result()
  }
}

@available(iOS 16.0, *)
struct RecordingShortcuts: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(intent: StartRecordingIntent(), phrases: ["Start recording with \(.applicationName)"],
                shortTitle: "Start recording", systemImageName: "record.circle")
    AppShortcut(intent: StopRecordingIntent(), phrases: ["Stop recording with \(.applicationName)"],
                shortTitle: "Stop recording", systemImageName: "stop.circle")
  }
}
