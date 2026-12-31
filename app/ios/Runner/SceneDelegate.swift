import Flutter
import UIKit
import UniformTypeIdentifiers

class SceneDelegate: FlutterSceneDelegate {
  /// A Live Activity tap opens alldayrec://live|device|upload. Handle it whether the app was cold or already running.
  override func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
    super.scene(scene, willConnectTo: session, options: connectionOptions)
    for ctx in connectionOptions.urlContexts { SystemEntries.receive(ctx.url, inPlace: ctx.options.openInPlace) }
  }

  override func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
    super.scene(scene, openURLContexts: URLContexts)
    for ctx in URLContexts { SystemEntries.receive(ctx.url, inPlace: ctx.options.openInPlace) }
  }
}

@MainActor
enum SystemEntries {
  private static let worker = DispatchQueue(label: "incoming-audio")
  private static let unfinished = "incomingAudioUnfinished"
  private static var copying = 0
  private static var failed: Bool = {
    let root = inbox
    worker.async {
      let fm = FileManager.default
      for item in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        where item.lastPathComponent.hasPrefix(".") && UUID(uuidString: String(item.lastPathComponent.dropFirst())) != nil {
        try? fm.removeItem(at: item)
      }
    }
    return UserDefaults.standard.bool(forKey: unfinished)
  }()
  private static var inbox: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("incoming-audio", isDirectory: true)
  }

  static func register(_ messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "live_record/entries", binaryMessenger: messenger)
    RecordingShortcut.ready = { channel.invokeMethod("ready", arguments: nil) }
    channel.setMethodCallHandler { call, result in
      guard call.method == "take" else { return result(FlutterMethodNotImplemented) }
      var response: [String: Any] = ["directory": inbox.path, "failed": failed]
      response["command"] = RecordingShortcut.take()
      if failed && copying == 0 { UserDefaults.standard.removeObject(forKey: unfinished) }
      failed = false
      result(response)
    }
  }

  static func receive(_ url: URL, inPlace: Bool) {
    guard url.isFileURL else { return DeepLink.receive(url) }
    _ = failed  // restore any interrupted delivery before starting a new one
    copying += 1
    UserDefaults.standard.set(true, forKey: unfinished)
    let scoped = url.startAccessingSecurityScopedResource()
    let directory = inbox
    worker.async {
      defer { if scoped { url.stopAccessingSecurityScopedResource() } }
      var error: NSError?
      var copied = false
      NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { source in
        do {
          try copy(source, to: directory)
          copied = true
        } catch { /* Flutter reports the failure, without exposing a provider URL. */ }
      }
      if copied && !inPlace {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        AudioInbox.removeHandoff(url, documents: docs)
      }
      let success = copied
      DispatchQueue.main.async {
        failed = failed || !success
        copying -= 1
        if copying == 0 && !failed { UserDefaults.standard.removeObject(forKey: unfinished) }
        RecordingShortcut.ready?()
      }
    }
  }

  private nonisolated static func copy(_ source: URL, to directory: URL) throws {
    let info = try source.resourceValues(forKeys: [.isRegularFileKey, .contentTypeKey, .fileSizeKey])
    guard info.isRegularFile == true, info.contentType?.conforms(to: .audio) == true,
          let size = info.fileSize, size > 0 else { throw CocoaError(.fileReadCorruptFile) }
    let fm = FileManager.default
    var root = directory
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try root.setResourceValues(values)
    let id = UUID().uuidString
    let part = root.appendingPathComponent(".\(id)")
    defer { try? fm.removeItem(at: part) }
    try fm.copyItem(at: source, to: part)
    guard try part.resourceValues(forKeys: [.fileSizeKey]).fileSize == size else {
      throw CocoaError(.fileReadCorruptFile)
    }
    let name = String(decoding: source.lastPathComponent.utf8.suffix(150), as: UTF8.self)
    try fm.moveItem(at: part, to: root.appendingPathComponent("\(id)-\(name)"))
  }
}
