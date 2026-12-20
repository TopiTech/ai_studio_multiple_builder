#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include "flutter_window.h"
#include "utils.h"

namespace {

void FocusExistingInstance() {
  for (int attempt = 0; attempt < 10; ++attempt) {
    HWND existing = ::FindWindowW(L"FLUTTER_RUNNER_WIN32_WINDOW",
                                  L"ai_studio_multiple_builder");
    if (existing != nullptr) {
      if (::IsIconic(existing)) {
        ::ShowWindow(existing, SW_RESTORE);
      } else if (::IsWindowVisible(existing)) {
        ::ShowWindow(existing, SW_SHOW);
      }
      if (::IsWindowVisible(existing)) {
        ::SetForegroundWindow(existing);
      }
      return;
    }
    if (attempt < 9) {
      ::Sleep(100);
    }
  }
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // WebView2 user-data folders and the SQLite library cannot safely be shared
  // by multiple app processes. Keep a single instance and focus the existing
  // window when the user launches the app again.
  ::SetLastError(ERROR_SUCCESS);
  HANDLE single_instance_mutex = ::CreateMutexW(
      nullptr, TRUE, L"Local\\ai_studio_multiple_builder_instance");
  const DWORD mutex_error = ::GetLastError();
  if (single_instance_mutex == nullptr && mutex_error == ERROR_ACCESS_DENIED) {
    FocusExistingInstance();
    return EXIT_FAILURE;
  }
  if (single_instance_mutex != nullptr && mutex_error == ERROR_ALREADY_EXISTS) {
    FocusExistingInstance();
    ::CloseHandle(single_instance_mutex);
    return EXIT_SUCCESS;
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  const HRESULT com_hr = ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  int exit_code = EXIT_SUCCESS;
  {
    flutter::DartProject project(L"data");

    std::vector<std::string> command_line_arguments =
        GetCommandLineArguments();

    project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

    FlutterWindow window(project);
    Win32Window::Point origin(10, 10);
    Win32Window::Size size(1280, 720);
    if (!window.Create(L"ai_studio_multiple_builder", origin, size)) {
      exit_code = EXIT_FAILURE;
    } else {
      window.SetQuitOnClose(true);

      ::MSG msg;
      BOOL ret = 0;
      while ((ret = ::GetMessage(&msg, nullptr, 0, 0)) > 0) {
        ::TranslateMessage(&msg);
        ::DispatchMessage(&msg);
      }
      if (ret == -1) {
        exit_code = EXIT_FAILURE;
      }
    }
  }

  if (SUCCEEDED(com_hr)) {
    ::CoUninitialize();
  }
  if (single_instance_mutex != nullptr) {
    ::ReleaseMutex(single_instance_mutex);
    ::CloseHandle(single_instance_mutex);
  }
  return exit_code;
}
