import Flutter
import Security
import UIKit
import UniformTypeIdentifiers

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate, UIDocumentPickerDelegate {
  private var pickerResult: FlutterResult?
  private var temporaryExport: URL?

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let bridge = FlutterMethodChannel(
      name: "agents/window", binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    bridge.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.handle(call, result: result)
    }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "loadDeviceToken", "saveDeviceToken", "forgetDeviceToken":
      guard let host = args["host"] as? String, !host.isEmpty else {
        result(FlutterError(code: "invalid_host", message: "主机地址无效", details: nil))
        return
      }
      keychain(call.method, host: host, token: args["token"] as? String, result: result)
    case "openUrl":
      guard let text = args["url"] as? String,
            let url = URL(string: text),
            let scheme = url.scheme, ["http", "https"].contains(scheme),
            let host = url.host, !host.isEmpty else {
        result(false)
        return
      }
      UIApplication.shared.open(url, options: [:]) { opened in result(opened) }
    case "pickFiles":
      let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: true)
      picker.allowsMultipleSelection = true
      open(picker, result: result)
    case "saveBytes":
      if pickerResult != nil {
        result(FlutterError(code: "picker_busy", message: "文件窗口已打开", details: nil))
        return
      }
      guard let filename = args["filename"] as? String,
            let bytes = args["bytes"] as? FlutterStandardTypedData else {
        result(FlutterError(code: "invalid_file", message: "缺少文件内容", details: nil))
        return
      }
      let sanitized = filename.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "\\", with: "_")
      let name = ["", ".", ".."].contains(sanitized) ? "download" : sanitized
      let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
      do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        temporaryExport = directory
        let file = directory.appendingPathComponent(name)
        try bytes.data.write(to: file, options: .atomic)
        open(UIDocumentPickerViewController(forExporting: [file], asCopy: true), result: result)
      } catch {
        clearExport()
        result(FlutterError(code: "export_failed", message: error.localizedDescription, details: nil))
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func keychain(_ method: String, host: String, token: String?, result: FlutterResult) {
    let service = (Bundle.main.bundleIdentifier ?? "io.github.guraranya.agents") + ".device-tokens"
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: host,
    ]
    var status: OSStatus
    switch method {
    case "loadDeviceToken":
      var lookup = query
      lookup[kSecReturnData as String] = true
      lookup[kSecMatchLimit as String] = kSecMatchLimitOne
      var stored: CFTypeRef?
      status = SecItemCopyMatching(lookup as CFDictionary, &stored)
      if status == errSecSuccess {
        result((stored as? Data).flatMap { String(data: $0, encoding: .utf8) })
        return
      }
      if status == errSecItemNotFound {
        result(nil)
        return
      }
    case "saveDeviceToken":
      guard let token, !token.isEmpty else {
        result(FlutterError(code: "invalid_token", message: "配对凭据为空", details: nil))
        return
      }
      let value: [String: Any] = [kSecValueData as String: Data(token.utf8)]
      status = SecItemUpdate(query as CFDictionary, value as CFDictionary)
      if status == errSecItemNotFound {
        var item = query.merging(value) { _, new in new }
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        status = SecItemAdd(item as CFDictionary, nil)
      }
    default:
      status = SecItemDelete(query as CFDictionary)
      if status == errSecItemNotFound { status = errSecSuccess }
    }
    if status == errSecSuccess {
      result(nil)
    } else {
      result(FlutterError(code: "keychain_error", message: "无法访问配对凭据", details: Int(status)))
    }
  }

  private func open(_ picker: UIDocumentPickerViewController, result: @escaping FlutterResult) {
    guard pickerResult == nil else {
      result(FlutterError(code: "picker_busy", message: "文件窗口已打开", details: nil))
      return
    }
    let windows = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows }.flatMap { $0 }
    guard var presenter = windows.first(where: \.isKeyWindow)?.rootViewController else {
      clearExport()
      result(FlutterError(code: "no_window", message: "未找到当前窗口", details: nil))
      return
    }
    while let top = presenter.presentedViewController { presenter = top }
    picker.delegate = self
    pickerResult = result
    presenter.present(picker, animated: true)
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    if temporaryExport == nil {
      finishPicking(urls.map { $0.path })
    } else {
      finishPicking(urls.first?.lastPathComponent)
    }
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    finishPicking(nil)
  }

  private func finishPicking(_ value: Any?) {
    let result = pickerResult
    pickerResult = nil
    clearExport()
    result?(value)
  }

  private func clearExport() {
    if let directory = temporaryExport { try? FileManager.default.removeItem(at: directory) }
    temporaryExport = nil
  }
}
