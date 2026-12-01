#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>

#include <cstdint>
#include <memory>
#include <string>

#include "win32_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  void ApplyCaptionStyle(bool dark, uint32_t argb);
  void InitTrayIcon();
  void UpdateTrayTooltip(const std::wstring& tooltip);
  void RemoveTrayIcon();
  void ShowFromTray();
  void HideToTray();
  void ShowTrayContextMenu();
  void QuitApplication();
  // Windows notification (tray balloon, shown as a toast on Windows 10/11).
  void ShowTrayNotification(const std::wstring& title, const std::wstring& body);

  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // Channel used by Dart to sync native window chrome with the active theme.
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      window_channel_;

  bool caption_dark_ = true;
  uint32_t caption_argb_ = 0xFF07090E;

  // Native Windows system tray state (close-to-tray + restore + clean quit).
  bool close_to_tray_ = true;
  bool quitting_ = false;
  bool tray_added_ = false;
  bool tray_tip_shown_ = false;
  UINT taskbar_created_msg_ = 0;
  UINT show_window_msg_ = 0;
  HICON tray_icon_ = nullptr;
  std::wstring tray_tooltip_ = L"Agents \u5706\u684C\u5DE5\u4F5C\u53F0";
  // Payload of the last notification (tag / roomId / kind / targetId), sent back
  // to Dart when the user clicks it.
  flutter::EncodableMap last_notification_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
