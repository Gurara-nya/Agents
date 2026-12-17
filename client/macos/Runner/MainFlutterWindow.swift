import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var fileChannel: FlutterMethodChannel?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    let channel = FlutterMethodChannel(
      name: "agents/window", binaryMessenger: flutterViewController.engine.binaryMessenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterMethodNotImplemented)
        return
      }
      switch call.method {
      case "pickFiles":
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.beginSheetModal(for: self) { response in
          result(response == .OK ? panel.urls.map(\.path) : [])
        }
      case "saveBytes":
        guard let args = call.arguments as? [String: Any],
          let filename = args["filename"] as? String,
          let bytes = args["bytes"] as? FlutterStandardTypedData
        else {
          result(FlutterError(code: "bad_arguments", message: "Missing file data", details: nil))
          return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = (filename as NSString).lastPathComponent
        panel.beginSheetModal(for: self) { response in
          guard response == .OK, let url = panel.url else {
            result(nil)
            return
          }
          do {
            try bytes.data.write(to: url, options: .atomic)
            result(url.path)
          } catch {
            result(FlutterError(code: "save_failed", message: error.localizedDescription, details: nil))
          }
        }
      case "readClipboardImage":
        let image = NSImage(pasteboard: .general)
        let bitmap = image?.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) }
        let bytes = bitmap?.representation(using: .bmp, properties: [:])
        result(bytes.map { FlutterStandardTypedData(bytes: $0) })
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    fileChannel = channel

    super.awakeFromNib()
  }
}
