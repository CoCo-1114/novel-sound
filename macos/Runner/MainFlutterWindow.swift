import Cocoa
import FlutterMacOS
import IOKit.pwr_mgt

class MainFlutterWindow: NSWindow {
  private var nativeChannel: FlutterMethodChannel?
  private var powerAssertion: IOPMAssertionID = 0

  override func awakeFromNib() {
    let controller = FlutterViewController()
    let originalFrame = frame
    contentViewController = controller
    setFrame(originalFrame, display: true)
    RegisterGeneratedPlugins(registry: controller)
    SourceLoginBridge.register(messenger: controller.engine.binaryMessenger)
    nativeChannel = FlutterMethodChannel(name: "fqapp/macos", binaryMessenger: controller.engine.binaryMessenger)
    nativeChannel?.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { result(nil); return }
      switch call.method {
      case "setKeepAwake":
        let enabled = call.arguments as? Bool ?? false
        if enabled && self.powerAssertion == 0 {
          IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn), "什锦铺阅读与播放" as CFString, &self.powerAssertion)
        } else if !enabled && self.powerAssertion != 0 {
          IOPMAssertionRelease(self.powerAssertion)
          self.powerAssertion = 0
        }
        result(nil)
      case "decodeText":
        guard let bytes = call.arguments as? FlutterStandardTypedData else {
          result(FlutterError(code: "invalid_text", message: "无法读取 TXT", details: nil)); return
        }
        let data = bytes.data
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
          CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let hasUTF16BOM = data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff])
        let text = hasUTF16BOM ? String(data: data, encoding: .utf16)
          : (String(data: data, encoding: .utf8) ?? String(data: data, encoding: gb18030))
        if let text = text {
          result(text.hasPrefix("\u{feff}") ? String(text.dropFirst()) : text)
        } else { result(FlutterError(code: "text_encoding", message: "无法识别 TXT 编码", details: nil)) }
      default: result(FlutterMethodNotImplemented)
      }
    }
    super.awakeFromNib()
    DispatchQueue.main.async { [weak self] in
      self?.makeKeyAndOrderFront(nil)
    }
  }

  deinit {
    if powerAssertion != 0 { IOPMAssertionRelease(powerAssertion) }
  }
}
