#include "flutter_window.h"
#include "host_controls.h"

#include <dwmapi.h>
#include <flutter/standard_method_codec.h>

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

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  ApplyCaptionStyle(caption_dark_, caption_argb_);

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
