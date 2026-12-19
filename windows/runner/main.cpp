#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include "flutter_window.h"
#include "utils.h"

// Prefer the discrete GPU on hybrid laptops. Dec 14-15, 2026:
// Outride repeatedly crashed in Intel's igd10um64xe.dll
// (0xc0000005) rendering camera tiles on the iGPU; forcing the
// NVIDIA GPU (registry GpuPreference=2) stopped it. These
// exports make the preference travel with the exe so a fresh
// install does not depend on a per-machine registry entry.
extern "C" {
__declspec(dllexport) DWORD NvOptimusEnablement = 0x00000001;
__declspec(dllexport) int AmdPowerXpressRequestHighPerformance = 1;
}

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

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));
  // Dec 15, 2026 crash fix: Impeller path crashed in BOTH the
  // Intel (igd10um64xe.dll 0xc0000005) and NVIDIA
  // (nvwgf2umx.dll 0xc0000409) drivers under camera-tile churn
  // on the Alien. Disable Impeller (Skia/ANGLE path) and prefer
  // the discrete GPU explicitly.
  project.set_gpu_preference(
      flutter::GpuPreference::HighPerformancePreference);
  project.set_impeller_switch(flutter::ImpellerSwitch::Disabled);

  FlutterWindow window(project);
  // Fit inside the work area (Dec 11, 2026: at display scaling
  // the fixed 1280x720 window ran wider than the screen and
  // clipped the right-edge controls). Cap at 1280x720, center.
  RECT work_area{};
  ::SystemParametersInfo(SPI_GETWORKAREA, 0, &work_area, 0);
  // SPI_GETWORKAREA is physical pixels; Win32Window::Create
  // takes logical size/origin and scales by the monitor DPI.
  // Convert, or at 125% scaling the window is placed as if the
  // screen were 25% wider and the right edge clips.
  POINT center{(work_area.left + work_area.right) / 2,
               (work_area.top + work_area.bottom) / 2};
  HMONITOR monitor =
      ::MonitorFromPoint(center, MONITOR_DEFAULTTONEAREST);
  const double scale = FlutterDesktopGetDpiForMonitor(monitor) / 96.0;
  const int work_width = static_cast<int>(
      (work_area.right - work_area.left) / (scale > 0 ? scale : 1.0));
  const int work_height = static_cast<int>(
      (work_area.bottom - work_area.top) / (scale > 0 ? scale : 1.0));
  const int work_left = static_cast<int>(
      work_area.left / (scale > 0 ? scale : 1.0));
  const int work_top = static_cast<int>(
      work_area.top / (scale > 0 ? scale : 1.0));
  const int width = work_width > 0 && work_width < 1280 ? work_width : 1280;
  const int height =
      work_height > 0 && work_height < 720 ? work_height : 720;
  const int origin_x =
      work_left + (work_width > width ? (work_width - width) / 2 : 0);
  const int origin_y =
      work_top + (work_height > height ? (work_height - height) / 2 : 0);
  Win32Window::Point origin(origin_x > 0 ? origin_x : 0,
                            origin_y > 0 ? origin_y : 0);
  Win32Window::Size size(width, height);
  if (!window.Create(L"Outride", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
