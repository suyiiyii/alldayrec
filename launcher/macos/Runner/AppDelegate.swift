import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  var desktopBridge: DesktopBridge?

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    // Stay resident in the menu bar tray when the management window is closed.
    return false
  }

  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag {
      desktopBridge?.showWindow()
    }
    return true
  }

  override func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    if let bridge = desktopBridge {
      return bridge.requestQuitFromApp()
    }
    return .terminateNow
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
