import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    self.contentViewController = flutterViewController

    let initialSize = NSSize(width: 480, height: 700)
    self.minSize = NSSize(width: 420, height: 560)
    self.title = "AllDayRec"
    var frame = self.frame
    frame.size = initialSize
    self.setFrame(frame, display: true)
    self.center()

    RegisterGeneratedPlugins(registry: flutterViewController)

    let bridge = DesktopBridge(
      window: self,
      messenger: flutterViewController.engine.binaryMessenger
    )
    if let appDelegate = NSApp.delegate as? AppDelegate {
      appDelegate.desktopBridge = bridge
    }

    super.awakeFromNib()
  }
}
