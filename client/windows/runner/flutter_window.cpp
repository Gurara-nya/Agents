#include "flutter_window.h"
#include "host_controls.h"
#include "resource.h"

#include <dwmapi.h>
#include <flutter/standard_method_codec.h>
#include <shellapi.h>

#include <cwchar>
#include <optional>
#include <string>

#include "flutter/generated_plugin_registrant.h"

namespace {

#ifndef DWMWA_USE_IMMERSIVE_DARK_MODE
#define DWMWA_USE_IMMERSIVE_DARK_MODE 20
#endif

#ifndef DWMWA_CAPTION_COLOR
#define DWMWA_CAPTION_COLOR 35
#endif

constexpr UINT kTrayCallbackMessage = WM_APP + 101;
constexpr UINT kTrayIconId = 1001;
constexpr UINT kMenuShowWindow = 2001;
constexpr UINT kMenuHideToTray = 2002;
constexpr UINT kMenuQuitApp = 2003;

std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) {
    return L"";
  }
  const int count = MultiByteToWideChar(
      CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
  if (count <= 0) {
    return L"";
  }
  std::wstring out(static_cast<size_t>(count), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()),
                      out.data(), count);
  return out;
}

// Dark/light caption and caption color (shared by the main and detail windows).
void ApplyCaptionTo(HWND hwnd, bool dark, uint32_t argb) {
  if (!hwnd || !IsWindow(hwnd)) {
    return;
  }
  const BOOL use_dark = dark ? TRUE : FALSE;
  DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, &use_dark,
                        sizeof(use_dark));
  const BYTE r = static_cast<BYTE>((argb >> 16) & 0xFF);
  const BYTE g = static_cast<BYTE>((argb >> 8) & 0xFF);
  const BYTE b = static_cast<BYTE>(argb & 0xFF);
  const COLORREF color = RGB(r, g, b);
  DwmSetWindowAttribute(hwnd, DWMWA_CAPTION_COLOR, &color, sizeof(color));
}

// Reads dark / color / hwnd from the method call arguments.
void ReadCaptionArgs(const flutter::EncodableValue* arguments, bool* dark,
                     uint32_t* argb, HWND* hwnd) {
  const auto* args = std::get_if<flutter::EncodableMap>(arguments);
  if (!args) {
    return;
  }
  const auto dark_it = args->find(flutter::EncodableValue("dark"));
  if (dark_it != args->end()) {
    if (const auto* val = std::get_if<bool>(&dark_it->second)) {
      *dark = *val;
    }
  }
  const auto color_it = args->find(flutter::EncodableValue("color"));
  if (color_it != args->end()) {
    if (const auto* val64 = std::get_if<int64_t>(&color_it->second)) {
      *argb = static_cast<uint32_t>(*val64);
    } else if (const auto* val32 = std::get_if<int32_t>(&color_it->second)) {
      *argb = static_cast<uint32_t>(*val32);
    }
  }
  if (hwnd) {
    const auto hwnd_it = args->find(flutter::EncodableValue("hwnd"));
    if (hwnd_it != args->end()) {
      if (const auto* val64 = std::get_if<int64_t>(&hwnd_it->second)) {
        *hwnd = reinterpret_cast<HWND>(static_cast<intptr_t>(*val64));
      } else if (const auto* val32 = std::get_if<int32_t>(&hwnd_it->second)) {
        *hwnd = reinterpret_cast<HWND>(static_cast<intptr_t>(*val32));
      }
    }
  }
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

void FlutterWindow::ApplyCaptionStyle(bool dark, uint32_t argb) {
  caption_dark_ = dark;
  caption_argb_ = argb;
  ApplyCaptionTo(GetHandle(), dark, argb);
}

void FlutterWindow::InitTrayIcon() {
  HWND hwnd = GetHandle();
  if (!hwnd || tray_added_) {
    return;
  }
  if (!tray_icon_) {
    tray_icon_ = static_cast<HICON>(LoadImageW(
        GetModuleHandleW(nullptr), MAKEINTRESOURCEW(IDI_APP_ICON), IMAGE_ICON,
        GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON),
        LR_DEFAULTCOLOR | LR_SHARED));
    if (!tray_icon_) {
      tray_icon_ = LoadIconW(GetModuleHandleW(nullptr),
                             MAKEINTRESOURCEW(IDI_APP_ICON));
    }
  }
  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(nid);
  nid.hWnd = hwnd;
  nid.uID = kTrayIconId;
  nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
  nid.uCallbackMessage = kTrayCallbackMessage;
  nid.hIcon = tray_icon_;
  wcsncpy_s(nid.szTip, tray_tooltip_.c_str(), _TRUNCATE);
  if (Shell_NotifyIconW(NIM_ADD, &nid)) {
    tray_added_ = true;
  }
}

void FlutterWindow::UpdateTrayTooltip(const std::wstring& tooltip) {
  tray_tooltip_ = tooltip.empty() ? L"Agents \u5706\u684C\u5DE5\u4F5C\u53F0"
                                  : tooltip;
  HWND hwnd = GetHandle();
  if (!hwnd || !tray_added_) {
    return;
  }
  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(nid);
  nid.hWnd = hwnd;
  nid.uID = kTrayIconId;
  nid.uFlags = NIF_TIP;
  wcsncpy_s(nid.szTip, tray_tooltip_.c_str(), _TRUNCATE);
  Shell_NotifyIconW(NIM_MODIFY, &nid);
}

void FlutterWindow::RemoveTrayIcon() {
  HWND hwnd = GetHandle();
  if (tray_added_ && hwnd) {
    NOTIFYICONDATAW nid{};
    nid.cbSize = sizeof(nid);
    nid.hWnd = hwnd;
    nid.uID = kTrayIconId;
    Shell_NotifyIconW(NIM_DELETE, &nid);
  }
  tray_added_ = false;
  tray_icon_ = nullptr;
}

void FlutterWindow::ShowFromTray() {
  HWND hwnd = GetHandle();
  if (!hwnd) {
    return;
  }
  if (IsIconic(hwnd)) {
    ShowWindow(hwnd, SW_RESTORE);
  } else {
    ShowWindow(hwnd, SW_SHOW);
  }
  SetForegroundWindow(hwnd);
  BringWindowToTop(hwnd);
}

void FlutterWindow::HideToTray() {
  HWND hwnd = GetHandle();
  if (!hwnd) {
    return;
  }
  if (!tray_added_) {
    InitTrayIcon();
  }
  ShowWindow(hwnd, SW_HIDE);
  if (tray_added_ && !tray_tip_shown_) {
    tray_tip_shown_ = true;
    NOTIFYICONDATAW nid{};
    nid.cbSize = sizeof(nid);
    nid.hWnd = hwnd;
    nid.uID = kTrayIconId;
    nid.uFlags = NIF_INFO;
    nid.dwInfoFlags = NIIF_INFO | NIIF_NOSOUND;
    wcsncpy_s(nid.szInfoTitle,
              L"Agents \u5DF2\u9000\u81F3\u7CFB\u7EDF\u6258\u76D8", _TRUNCATE);
    wcsncpy_s(
        nid.szInfo,
        L"\u4FDD\u6301\u540E\u53F0\u8FDE\u63A5\u3002\u70B9\u51FB\u6258\u76D8"
        L"\u56FE\u6807\u6062\u590D\u7A97\u53E3\uFF0C\u53F3\u952E\u53EF\u9000"
        L"\u51FA\u3002",
        _TRUNCATE);
    Shell_NotifyIconW(NIM_MODIFY, &nid);
  }
}

void FlutterWindow::ShowTrayNotification(const std::wstring& title,
                                         const std::wstring& body) {
  HWND hwnd = GetHandle();
  if (!hwnd) {
    return;
  }
  if (!tray_added_) {
    InitTrayIcon();
  }
  if (!tray_added_) {
    return;
  }
  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(nid);
  nid.hWnd = hwnd;
  nid.uID = kTrayIconId;
  nid.uFlags = NIF_INFO;
  nid.dwInfoFlags = NIIF_USER;
  nid.hBalloonIcon = tray_icon_;
  wcsncpy_s(nid.szInfoTitle, title.c_str(), _TRUNCATE);
  wcsncpy_s(nid.szInfo, body.empty() ? L" " : body.c_str(), _TRUNCATE);
  Shell_NotifyIconW(NIM_MODIFY, &nid);
}

void FlutterWindow::ShowTrayContextMenu() {
  HWND hwnd = GetHandle();
  if (!hwnd) {
    return;
  }
  HMENU menu = CreatePopupMenu();
  if (!menu) {
    return;
  }
  const bool visible = IsWindowVisible(hwnd) != FALSE;
  AppendMenuW(menu, MF_STRING, kMenuShowWindow, L"\u663E\u793A Agents");
  SetMenuDefaultItem(menu, kMenuShowWindow, FALSE);
  if (visible) {
    AppendMenuW(menu, MF_STRING, kMenuHideToTray,
                L"\u6700\u5C0F\u5316\u5230\u6258\u76D8");
  }
  AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  AppendMenuW(menu, MF_STRING, kMenuQuitApp, L"\u9000\u51FA Agents");

  POINT pt{};
  GetCursorPos(&pt);
  SetForegroundWindow(hwnd);
  const UINT cmd = TrackPopupMenuEx(
      menu, TPM_RIGHTBUTTON | TPM_RETURNCMD | TPM_NONOTIFY, pt.x, pt.y, hwnd,
      nullptr);
  PostMessageW(hwnd, WM_NULL, 0, 0);
  DestroyMenu(menu);

  switch (cmd) {
    case kMenuShowWindow:
      ShowFromTray();
      break;
    case kMenuHideToTray:
      HideToTray();
      break;
    case kMenuQuitApp:
      QuitApplication();
      break;
    default:
      break;
  }
}

void FlutterWindow::QuitApplication() {
  quitting_ = true;
  RemoveTrayIcon();
  HWND hwnd = GetHandle();
  if (hwnd && IsWindow(hwnd)) {
    DestroyWindow(hwnd);
  }
}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  ApplyCaptionStyle(caption_dark_, caption_argb_);
  taskbar_created_msg_ = RegisterWindowMessageW(L"TaskbarCreated");
  show_window_msg_ = RegisterWindowMessageW(L"AgentsClientShowWindow");
  InitTrayIcon();

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());

  window_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "agents/window",
          &flutter::StandardMethodCodec::GetInstance());
  window_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "setCaption") {
          bool dark = caption_dark_;
          uint32_t argb = caption_argb_;
          ReadCaptionArgs(call.arguments(), &dark, &argb, nullptr);
          ApplyCaptionStyle(dark, argb);
          result->Success();
          return;
        }
        // Detail windows (experimental multi-window): style the caption by HWND.
        if (call.method_name() == "setCaptionFor") {
          bool dark = caption_dark_;
          uint32_t argb = caption_argb_;
          HWND target = nullptr;
          ReadCaptionArgs(call.arguments(), &dark, &argb, &target);
          ApplyCaptionTo(target, dark, argb);
          result->Success();
          return;
        }
        if (call.method_name() == "setTrayConfig") {
          if (const auto* args =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            const auto close_it =
                args->find(flutter::EncodableValue("closeToTray"));
            if (close_it != args->end()) {
              if (const auto* val = std::get_if<bool>(&close_it->second)) {
                close_to_tray_ = *val;
              }
            }
            const auto tip_it = args->find(flutter::EncodableValue("tooltip"));
            if (tip_it != args->end()) {
              if (const auto* val = std::get_if<std::string>(&tip_it->second)) {
                UpdateTrayTooltip(Utf8ToWide(*val));
              }
            }
          }
          result->Success();
          return;
        }
        if (call.method_name() == "showNotification") {
          std::wstring title = L"Agents";
          std::wstring body;
          flutter::EncodableMap payload;
          if (const auto* args =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            auto text = [args](const char* key) -> std::string {
              const auto it = args->find(flutter::EncodableValue(key));
              if (it == args->end()) {
                return std::string();
              }
              if (const auto* val = std::get_if<std::string>(&it->second)) {
                return *val;
              }
              return std::string();
            };
            if (!text("title").empty()) {
              title = Utf8ToWide(text("title"));
            }
            body = Utf8ToWide(text("body"));
            for (const char* key : {"tag", "roomId", "kind", "targetId"}) {
              payload[flutter::EncodableValue(key)] =
                  flutter::EncodableValue(text(key));
            }
          }
          last_notification_ = payload;
          ShowTrayNotification(title, body);
          result->Success();
          return;
        }
        // Balloons expire on their own; there is nothing to retract.
        if (call.method_name() == "cancelNotification" ||
            call.method_name() == "cancelAllNotifications") {
          result->Success();
          return;
        }
        if (call.method_name() == "notificationsAllowed") {
          result->Success(flutter::EncodableValue(true));
          return;
        }
        if (call.method_name() == "hideToTray") {
          HideToTray();
          result->Success();
          return;
        }
        if (call.method_name() == "quitApp") {
          result->Success();
          QuitApplication();
          return;
        }
        if (HandleHostControl(GetHandle(), call, result.get())) return;
        result->NotImplemented();
      });

  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  RemoveTrayIcon();
  window_channel_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == WM_CLOSE && close_to_tray_ && !quitting_) {
    HideToTray();
    return 0;
  }

  if (message == kTrayCallbackMessage) {
    const UINT evt = LOWORD(lparam);
    if (evt == WM_LBUTTONUP || evt == WM_LBUTTONDBLCLK) {
      ShowFromTray();
      return 0;
    }
    if (evt == WM_RBUTTONUP || evt == WM_CONTEXTMENU) {
      ShowTrayContextMenu();
      return 0;
    }
    if (evt == NIN_BALLOONUSERCLICK) {
      // The user clicked our notification: bring the window back and let Dart
      // open the room / approvals it was about.
      ShowFromTray();
      if (window_channel_ && !last_notification_.empty()) {
        window_channel_->InvokeMethod(
            "notificationTap",
            std::make_unique<flutter::EncodableValue>(last_notification_));
      }
      return 0;
    }
    return 0;
  }

  if (taskbar_created_msg_ != 0 && message == taskbar_created_msg_) {
    tray_added_ = false;
    InitTrayIcon();
    return 0;
  }

  if (show_window_msg_ != 0 && message == show_window_msg_) {
    ShowFromTray();
    return 0;
  }

  if (message == WM_ENDSESSION && wparam == TRUE) {
    quitting_ = true;
    RemoveTrayIcon();
  }

  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
    case WM_DWMCOLORIZATIONCOLORCHANGED:
      ApplyCaptionStyle(caption_dark_, caption_argb_);
      return 0;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
