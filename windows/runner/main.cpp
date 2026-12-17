#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include <algorithm>
#include <cstdio>
#include <memory>
#include <string>
#include <vector>

#include "flutter_window.h"
#include "hosts.h"
#include "payload.h"
#include "utils.h"

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // hosts 写入是提权子进程的工作，必须在创建窗口之前处理：
  // 它是被 ShellExecute(runas) 以管理员身份重新拉起的同一个 exe，
  // 只做一件事然后退出，不该启动 Flutter 引擎。
  {
    std::wstring hosts_src;
    std::wstring hosts_dst;
    std::wstring hosts_result;
    const hosts::Mode hosts_mode = hosts::ParseMode(
        ::GetCommandLineW(), &hosts_src, &hosts_dst, &hosts_result);
    if (hosts_mode == hosts::Mode::Apply) {
      return hosts::RunApply(hosts_src, hosts_dst, hosts_result);
    }
    if (hosts_mode == hosts::Mode::Restore) {
      return hosts::RunRestore(hosts_dst, hosts_result);
    }
  }

  // 打包与清理是构建 / 收尾用的命令，不需要窗口和 Flutter 引擎。
  std::wstring cleanup_dir;
  std::wstring release_dir;
  std::wstring out_file;
  DWORD cleanup_pid = 0;
  const payload::Mode mode = payload::ParseMode(
      ::GetCommandLineW(), &cleanup_dir, &cleanup_pid, &release_dir, &out_file);
  if (mode == payload::Mode::Pack) {
    if (release_dir.empty() || out_file.empty()) return 2;
    return payload::PackExecutable(release_dir, out_file) ? 0 : 3;
  }
  if (mode == payload::Mode::Collect) {
    return payload::RunCollector(cleanup_dir, cleanup_pid);
  }

  // 单文件版：把内嵌的引擎 DLL 与 data\ 解到私有临时目录；
  // 普通构建（exe 旁边就是 data\）没有内嵌资源，这里返回 false。
  payload::PruneStale();
  std::wstring extracted_dir;
  std::wstring assets_dir;
  const bool bundled = payload::ExtractEmbedded(&extracted_dir, &assets_dir);
  // 立刻挂上清理子进程：它等本进程结束（正常退出、崩溃、被强杀都算）后
  // 删除临时目录，因此任何退出路径都不会留下解压出来的文件。
  if (bundled) {
    payload::ScheduleCleanup(extracted_dir);
    // 原生资产（如离线翻译的 llama.cpp 动态库）在运行时按裸文件名加载，
    // 把本次解包目录加入 DLL 搜索路径，并告知 llamadart 后端模块目录，
    // 单文件版才能找到同目录的依赖库与 ggml 后端模块。
    ::SetDllDirectoryW(extracted_dir.c_str());
    ::SetEnvironmentVariableW(L"LLAMADART_NATIVE_LIB_DIR",
                              extracted_dir.c_str());
    ::SetEnvironmentVariableW(L"LLAMADART_BACKEND_MODULE_DIR",
                              extracted_dir.c_str());
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  bool has_console = ::AttachConsole(ATTACH_PARENT_PROCESS) != FALSE;
  if (!has_console && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
    has_console = true;
  }

  // 这个 exe 是 GUI 子系统（WIN32），带参数启动当命令行用时，标准句柄
  // 往往是空的：PowerShell 里 `$v = & InkFetch.exe --list --json` 会拿到
  // 0 行输出。附加到父控制台后把空句柄重新绑到 CONOUT$/CONIN$；
  // 已经有有效句柄的情况（cmd 的 `>` 重定向、管道）必须原样保留，
  // 否则会把用户的重定向顶掉。
  if (has_console) {
    const auto rebind = [](DWORD which, const char *device, const char *mode) {
      const HANDLE handle = ::GetStdHandle(which);
      if (handle != nullptr && handle != INVALID_HANDLE_VALUE) return;
      FILE *stream = nullptr;
      freopen_s(&stream, device, mode,
                which == STD_INPUT_HANDLE
                    ? stdin
                    : (which == STD_ERROR_HANDLE ? stderr : stdout));
    };
    rebind(STD_OUTPUT_HANDLE, "CONOUT$", "w");
    rebind(STD_ERROR_HANDLE, "CONOUT$", "w");
    rebind(STD_INPUT_HANDLE, "CONIN$", "r");
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  std::unique_ptr<flutter::DartProject> project;
  if (bundled) {
    project = std::make_unique<flutter::DartProject>(
        assets_dir, extracted_dir + L"\\data\\icudtl.dat",
        extracted_dir + L"\\data\\app.so");
  } else {
    project = std::make_unique<flutter::DartProject>(L"data");
  }

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project->set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(*project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  // 高 DPI 下 1280x720 逻辑像素可能比屏幕还大，无边框窗口右上角的
  // 最小化/关闭按钮就会落到屏幕外。初始尺寸按工作区收敛，留一点边距。
  RECT work_area{};
  if (::SystemParametersInfoW(SPI_GETWORKAREA, 0, &work_area, 0)) {
    const double scale = ::GetDpiForSystem() / 96.0;
    const int work_width =
        static_cast<int>((work_area.right - work_area.left) / scale);
    const int work_height =
        static_cast<int>((work_area.bottom - work_area.top) / scale);
    const int max_width = std::max(800, work_width - 40);
    const int max_height = std::max(600, work_height - 40);
    size = Win32Window::Size(
        static_cast<unsigned int>(std::min(1280, max_width)),
        static_cast<unsigned int>(std::min(720, max_height)));
  }
  // Window title: "Mo Qu" (Chinese brand name), written as Unicode escapes
  // so the source stays ASCII-safe regardless of the compiler code page.
  if (!window.Create(L"\u58A8\u53D6", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  // 临时目录由前面挂上的 --gc 子进程在本进程结束后删除。
  return EXIT_SUCCESS;
}
