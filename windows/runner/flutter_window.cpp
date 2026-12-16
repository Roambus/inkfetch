#include "flutter_window.h"

#include <commctrl.h>
#include <dwmapi.h>
#include <windows.h>

#include <optional>

#include "flutter/generated_plugin_registrant.h"

namespace {

// 标题栏跟随系统的明暗设置，与界面默认的「跟随系统」一致。
// 否则 Windows 默认会用系统强调色（常常是亮蓝）刷标题栏，
// 和这套墨色界面撞得很难看。
bool SystemPrefersDark() {
  HKEY key = nullptr;
  if (::RegOpenKeyExW(
          HKEY_CURRENT_USER,
          L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
          0, KEY_READ, &key) != ERROR_SUCCESS) {
    return false;
  }
  DWORD value = 1;
  DWORD size = sizeof(value);
  DWORD type = 0;
  const bool ok =
      ::RegQueryValueExW(key, L"AppsUseLightTheme", nullptr, &type,
                         reinterpret_cast<LPBYTE>(&value), &size) ==
      ERROR_SUCCESS;
  ::RegCloseKey(key);
  // 取不到时按浅色处理（Windows 默认）。
  return ok && value == 0;
}

// DWMWA_* 编号：20 = 深色模式（Win10 20H1+，旧系统为 19）、
// 35 = 标题栏底色、36 = 标题文字色、34 = 边框色（Win11 22000+）。
void ApplyTitleBarTheme(HWND window) {
  const bool dark = SystemPrefersDark();

  BOOL dark_mode = dark ? TRUE : FALSE;
  if (FAILED(::DwmSetWindowAttribute(window, 20, &dark_mode,
                                     sizeof(dark_mode)))) {
    ::DwmSetWindowAttribute(window, 19, &dark_mode, sizeof(dark_mode));
  }

  const COLORREF caption = dark ? RGB(0x0C, 0x0E, 0x10)   // 墨池
                                : RGB(0xF0, 0xF1, 0xEC);  // 宣纸
  const COLORREF text = dark ? RGB(0xE9, 0xE6, 0xDE) : RGB(0x14, 0x17, 0x1A);
  const COLORREF border = dark ? RGB(0x26, 0x2B, 0x30) : RGB(0xD9, 0xDC, 0xD2);
  ::DwmSetWindowAttribute(window, 35, &caption, sizeof(caption));
  ::DwmSetWindowAttribute(window, 36, &text, sizeof(text));
  ::DwmSetWindowAttribute(window, 34, &border, sizeof(border));

  // 无边框窗口没有系统标题栏，靠这条让 Win11 给出圆角与投影；
  // Win10 不认识该属性，调用失败忽略即可。
  const DWORD corner_preference = 2;  // DWMWCP_ROUND
  ::DwmSetWindowAttribute(window, 33, &corner_preference,
                          sizeof(corner_preference));
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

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
  // 设置、下载记录、队列与断点续传状态走注册表，避免在磁盘上留下散落文件。
  native_store_ = std::make_unique<NativeStore>(
      flutter_controller_->engine()->messenger());
  hosts_channel_ = std::make_unique<HostsChannel>(
      flutter_controller_->engine()->messenger());
  proxy_channel_ = std::make_unique<ProxyChannel>(
      flutter_controller_->engine()->messenger());
  window_channel_ = std::make_unique<WindowChannel>(
      flutter_controller_->engine()->messenger(), GetHandle());
  close_channel_ = std::make_unique<CloseChannel>(
      flutter_controller_->engine()->messenger(), GetHandle());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  // 无边框窗口的拖边缩放：Flutter 视图是铺满客户区的子窗口，鼠标移到
  // 窗口边缘时 WM_NCHITTEST 只会发给它，父窗口收不到，边缘就拖不动。
  // 在子窗口上挂一层子类化，靠近边框时把命中测试交还父窗口。
  if (HWND view = ::GetWindow(GetHandle(), GW_CHILD)) {
    ::SetWindowSubclass(view, ChildWindowProc, 1, 0);
  }

  ApplyTitleBarTheme(GetHandle());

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
  close_channel_ = nullptr;
  window_channel_ = nullptr;
  proxy_channel_ = nullptr;
  hosts_channel_ = nullptr;
  native_store_ = nullptr;
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

// 把靠近窗口边框的命中测试交还给父窗口，其余照常交给 Flutter。
//
// 只负责判断「是不是边框那一圈」，具体是左/右/上/下哪个方向由父窗口的
// WM_NCHITTEST 决定，避免两处各写一份方向判断。
LRESULT CALLBACK FlutterWindow::ChildWindowProc(HWND window,
                                                UINT message,
                                                WPARAM wparam,
                                                LPARAM lparam,
                                                UINT_PTR /*subclass_id*/,
                                                DWORD_PTR /*ref_data*/) {
  if (message == WM_NCHITTEST) {
    HWND parent = ::GetParent(window);
    if (parent && !::IsZoomed(parent)) {
      RECT rect;
      ::GetWindowRect(parent, &rect);
      const int border = ::GetSystemMetrics(SM_CXSIZEFRAME) +
                         ::GetSystemMetrics(SM_CXPADDEDBORDER);
      const POINT cursor = {static_cast<short>(LOWORD(lparam)),
                            static_cast<short>(HIWORD(lparam))};
      if (cursor.x < rect.left + border ||
          cursor.x >= rect.right - border ||
          cursor.y < rect.top + border ||
          cursor.y >= rect.bottom - border) {
        return HTTRANSPARENT;
      }
    }
  }
  return ::DefSubclassProc(window, message, wparam, lparam);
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
    case WM_CLOSE:
      if (close_channel_ && !close_channel_->RequestClose()) {
        return 0;
      }
      break;
    case WM_TIMER:
      if (close_channel_ && close_channel_->HandleTimer(wparam)) {
        return 0;
      }
      break;
    case WM_QUERYENDSESSION:
      // 返回 TRUE，绝不能让活动任务对话框或未完成协商挡住系统关机。
      if (close_channel_) close_channel_->OnQueryEndSession();
      return TRUE;
    case WM_ENDSESSION:
      if (close_channel_) {
        close_channel_->OnEndSession(wparam == TRUE);
      }
      break;
    case WM_SIZE:
      // 贴靠、双击边框、系统菜单都会改变最大化状态，推给界面同步按钮图标。
      if (window_channel_) {
        window_channel_->NotifyMaximized(::IsZoomed(hwnd) != 0);
      }
      break;
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}

