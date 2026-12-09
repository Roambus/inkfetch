#include "window_channel.h"

#include <flutter/standard_method_codec.h>

namespace {

constexpr char kChannelName[] = "app.inkfetch/window";

}  // namespace

WindowChannel::WindowChannel(flutter::BinaryMessenger* messenger, HWND window)
    : window_(window) {
  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, kChannelName, &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) { HandleMethodCall(call, std::move(result)); });
}

WindowChannel::~WindowChannel() = default;

void WindowChannel::NotifyMaximized(bool maximized) {
  if (!channel_) return;
  channel_->InvokeMethod(
      "maximizedChanged",
      std::make_unique<flutter::EncodableValue>(maximized));
}

void WindowChannel::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  if (!window_) {
    result->Error("no-window", "窗口尚未创建");
    return;
  }

  const bool maximized = ::IsZoomed(window_) != 0;
  const std::string& method = call.method_name();

  if (method == "minimize") {
    ::ShowWindow(window_, SW_MINIMIZE);
    result->Success();
  } else if (method == "toggleMaximize") {
    ::ShowWindow(window_, maximized ? SW_RESTORE : SW_MAXIMIZE);
    result->Success(flutter::EncodableValue(!maximized));
  } else if (method == "close") {
    ::PostMessage(window_, WM_CLOSE, 0, 0);
    result->Success();
  } else if (method == "startDrag") {
    // 最大化时整窗贴着工作区，拖动没有可移动的余地，直接忽略。
    if (!maximized) {
      ::ReleaseCapture();
      ::SendMessage(window_, WM_NCLBUTTONDOWN, HTCAPTION, 0);
    }
    result->Success();
  } else if (method == "isMaximized") {
    result->Success(flutter::EncodableValue(maximized));
  } else {
    result->NotImplemented();
  }
}
