#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include "flutter_window.h"
#include "utils.h"

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  bool is_demo = false;
  for (const auto& arg : command_line_arguments) {
    if (arg == "--demo") {
      is_demo = true;
      break;
    }
  }

  // Keep a single non-demo desktop instance; re-launching restores the tray window.
  HANDLE instance_mutex = nullptr;
  if (!is_demo) {
    instance_mutex =
        ::CreateMutexW(nullptr, FALSE, L"Local\\AgentsDesktopClient_SingleInstance_v1");
    if (instance_mutex != nullptr && ::GetLastError() == ERROR_ALREADY_EXISTS) {
      HWND existing = ::FindWindowW(L"FLUTTER_RUNNER_WIN32_WINDOW", L"Agents");
      if (existing != nullptr) {
        const UINT show_msg = ::RegisterWindowMessageW(L"AgentsClientShowWindow");
        if (show_msg != 0) {
          ::PostMessageW(existing, show_msg, 0, 0);
        } else {
          ::ShowWindow(existing, SW_RESTORE);
          ::SetForegroundWindow(existing);
        }
      }
      ::CloseHandle(instance_mutex);
      ::CoUninitialize();
      return EXIT_SUCCESS;
    }
  }

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(40, 24);
  Win32Window::Size size(1440, 900);
  if (!window.Create(L"Agents", origin, size)) {
    if (instance_mutex != nullptr) {
      ::CloseHandle(instance_mutex);
    }
    ::CoUninitialize();
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  if (instance_mutex != nullptr) {
    ::CloseHandle(instance_mutex);
  }
  ::CoUninitialize();
  return EXIT_SUCCESS;
}
