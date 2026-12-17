#ifndef RUNNER_WINDOW_CHANNEL_H_
#define RUNNER_WINDOW_CHANNEL_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>
#include <shellapi.h>

#include <memory>

// 无边框窗口的窗口操作通道（app.inkfetch/window）。
//
// 系统标题栏已经去掉：移动、最小化、最大化、关闭这些原来由标题栏
// 提供的能力改由界面自绘按钮发起，在这里转成对窗口的操作。
class WindowChannel {
 public:
  WindowChannel(flutter::BinaryMessenger* messenger, HWND window);
  ~WindowChannel();

  WindowChannel(const WindowChannel&) = delete;
  WindowChannel& operator=(const WindowChannel&) = delete;

  // 把最大化状态推给界面，让按钮图标跟着切换。
  void NotifyMaximized(bool maximized);

 private:
  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  bool EnsureTrayIcon();
  void ShowTrayBalloon(const std::wstring& title, const std::wstring& body);

  HWND window_ = nullptr;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      secure_channel_;
  bool tray_icon_added_ = false;
};

#endif  // RUNNER_WINDOW_CHANNEL_H_
