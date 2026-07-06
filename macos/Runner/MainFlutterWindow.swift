import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    self.contentViewController = flutterViewController

    let initialSize = NSSize(width: 480, height: 700)
    self.setContentSize(initialSize)
    self.minSize = NSSize(width: 380, height: 500)
    self.center()
    self.title = "ClipSync"

    RegisterGeneratedPlugins(registry: flutterViewController)

    let messenger = flutterViewController.engine.binaryMessenger
    let settingsChannel = FlutterMethodChannel(
      name: "clipsync/settings",
      binaryMessenger: messenger
    )
    settingsChannel.setMethodCallHandler { call, result in
      let key = "clipsync_bluetooth_permission_prompted"
      switch call.method {
      case "hasBluetoothPermissionPrompted":
        result(UserDefaults.standard.bool(forKey: key))
      case "setBluetoothPermissionPrompted":
        UserDefaults.standard.set(true, forKey: key)
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    super.awakeFromNib()
  }
}
