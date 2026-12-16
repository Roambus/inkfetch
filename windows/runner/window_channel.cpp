#include "window_channel.h"

#include <shellapi.h>
#include <shlobj.h>

#include <string>

#include <flutter/standard_method_codec.h>

namespace {

constexpr char kChannelName[] = "app.inkfetch/window";

std::wstring Utf8ToWide(const std::string& value) {
  if (value.empty()) return {};
  const int length = ::MultiByteToWideChar(CP_UTF8, 0, value.data(),
                                           static_cast<int>(value.size()),
                                           nullptr, 0);
  if (length <= 0) return {};
  std::wstring output(length, L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, value.data(),
                        static_cast<int>(value.size()), output.data(), length);
  return output;
}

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
  } else if (method == "moveToRecyclingBin") {
    const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
    if (args == nullptr) {
      result->Error("bad_args", "缺少待删除文件路径");
      return;
    }
    const auto path_value = args->find(flutter::EncodableValue("path"));
    const auto* path = path_value == args->end()
        ? nullptr
        : std::get_if<std::string>(&path_value->second);
    if (path == nullptr || path->empty()) {
      result->Error("bad_args", "缺少待删除文件路径");
      return;
    }
    std::wstring wide = Utf8ToWide(*path);
    if (wide.empty()) {
      result->Error("bad_path", "文件路径无法转换");
      return;
    }
    // SHFileOperation 需要双 NUL 结尾的路径列表。FOF_ALLOWUNDO 请求回收站，
    // 但移动盘/网络盘或组策略可能让 Windows 直接永久删除，调用方必须说明。
    wide.push_back(L'\0');
    SHFILEOPSTRUCTW operation{};
    operation.hwnd = window_;
    operation.wFunc = FO_DELETE;
    operation.pFrom = wide.c_str();
    operation.fFlags = FOF_ALLOWUNDO | FOF_NOCONFIRMATION |
                       FOF_NOERRORUI | FOF_SILENT;
    const int status = ::SHFileOperationW(&operation);
    if (status != 0 || operation.fAnyOperationsAborted) {
      result->Error("delete_failed", "无法移入回收站，文件未被当作已删除");
      return;
    }
    result->Success(flutter::EncodableValue(true));
  } else {
    result->NotImplemented();
  }
}
