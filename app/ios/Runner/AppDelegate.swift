import AppIntents
import Flutter
import UIKit
import UserNotifications
import WebKit
import webview_flutter_wkwebview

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
    let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "WebViewZoom")!
    FlutterMethodChannel(name: "live_record/webview", binaryMessenger: messenger)
      .setMethodCallHandler { call, result in
        guard call.method == "lockZoom" else { return result(FlutterMethodNotImplemented) }
        guard let args = call.arguments as? [Any], args.count == 2,
              let id = args[0] as? Int64, let script = args[1] as? String,
              let web = FWFWebViewFlutterWKWebViewExternalAPI.webView(
                forIdentifier: id, withPluginRegistrar: registrar) else {
          return result(FlutterError(code: "webViewMissing", message: nil, details: nil))
        }
        web.configuration.userContentController.addUserScript(
          WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        web.addSubview(WebViewZoomLock(web))
        result(nil)
      }
    Recorder.register(messenger)
    SystemEntries.register(messenger)
  }
}

// A non-interactive view follows its WKWebView through Flutter reattachments
// and resizes. Leave WebKit's scroll delegate, pan and selection gestures alone.
private final class WebViewZoomLock: UIView {
  private weak var scroll: UIScrollView?
  private var observations: [NSKeyValueObservation] = []
  private var pinchObservation: NSKeyValueObservation?
  private weak var pinch: UIPinchGestureRecognizer?

  init(_ web: WKWebView) {
    let scroll = web.scrollView
    self.scroll = scroll
    super.init(frame: web.bounds)
    isUserInteractionEnabled = false
    autoresizingMask = [.flexibleWidth, .flexibleHeight]
    // WebKit recalculates the range as documents load or the viewport changes.
    // Reapply after its setters finish, outside the KVO callback.
    observations = [\UIScrollView.minimumZoomScale, \.maximumZoomScale, \.zoomScale].map { key in
      scroll.observe(key) { [weak self] _, _ in self?.scheduleLock() }
    }
    observations.append(web.observe(\.isLoading) { [weak self] _, _ in self?.scheduleLock() })
    lock()
  }

  required init?(coder: NSCoder) { fatalError() }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    lock()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    lock()
  }

  private func scheduleLock() {
    DispatchQueue.main.async { [weak self] in self?.lock() }
  }

  private func lock() {
    guard let scroll else { return }
    if scroll.minimumZoomScale != 1 { scroll.minimumZoomScale = 1 }
    if scroll.maximumZoomScale != 1 { scroll.maximumZoomScale = 1 }
    if scroll.zoomScale != 1 { scroll.zoomScale = 1 }
    scroll.bouncesZoom = false
    if pinch !== scroll.pinchGestureRecognizer {
      pinch = scroll.pinchGestureRecognizer
      pinchObservation = pinch?.observe(\.isEnabled) { [weak self] _, _ in self?.scheduleLock() }
    }
    if pinch?.isEnabled == true { pinch?.isEnabled = false }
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
