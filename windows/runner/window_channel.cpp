#include "window_channel.h"

#include <objbase.h>
#include <shellapi.h>
#include <shlobj.h>
#include <shobjidl_core.h>
#include <wincrypt.h>

#include <cstring>
#include <string>
#include <vector>

#include <flutter/standard_method_codec.h>

#include "resource.h"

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

bool DpapiProtect(const std::string& plain, std::string* out_base64);
bool DpapiUnprotect(const std::string& base64, std::string* out_plain);

}  // namespace

WindowChannel::WindowChannel(flutter::BinaryMessenger* messenger, HWND window)
    : window_(window) {
  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, kChannelName, &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) { HandleMethodCall(call, std::move(result)); });

  secure_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          messenger, "app.inkfetch/secure",
          &flutter::StandardMethodCodec::GetInstance());
  secure_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() != "protect" &&
            call.method_name() != "unprotect") {
          result->NotImplemented();
          return;
        }
        const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
        if (args == nullptr) {
          result->Error("bad_args", "missing value");
          return;
        }
        auto it = args->find(flutter::EncodableValue("value"));
        if (it == args->end()) {
          result->Error("bad_args", "missing value");
          return;
        }
        const auto* value = std::get_if<std::string>(&it->second);
        if (value == nullptr) {
          result->Error("bad_args", "value must be a string");
          return;
        }
        if (call.method_name() == "protect") {
          std::string encrypted;
          if (!DpapiProtect(*value, &encrypted)) {
            result->Error("protect_failed", "CryptProtectData failed");
            return;
          }
          result->Success(flutter::EncodableValue(encrypted));
        } else {
          std::string plain;
          if (!DpapiUnprotect(*value, &plain)) {
            result->Error("unprotect_failed", "CryptUnprotectData failed");
            return;
          }
          result->Success(flutter::EncodableValue(plain));
        }
      });
}

WindowChannel::~WindowChannel() {
  if (tray_icon_added_) {
    NOTIFYICONDATAW data{};
    data.cbSize = sizeof(data);
    data.hWnd = window_;
    data.uID = 1;
    ::Shell_NotifyIconW(NIM_DELETE, &data);
    tray_icon_added_ = false;
  }
}

namespace {

bool DpapiProtect(const std::string& plain, std::string* out_base64) {
  if (plain.empty()) {
    *out_base64 = "";
    return true;
  }
  DATA_BLOB input{};
  input.pbData = reinterpret_cast<BYTE*>(const_cast<char*>(plain.data()));
  input.cbData = static_cast<DWORD>(plain.size());
  DATA_BLOB output{};
  if (!::CryptProtectData(&input, L"InkFetchTranslationSettings", nullptr,
                          nullptr, nullptr, CRYPTPROTECT_UI_FORBIDDEN,
                          &output)) {
    return false;
  }
  DWORD chars = 0;
  const DWORD flags = CRYPT_STRING_BASE64 | CRYPT_STRING_NOCRLF;
  if (!::CryptBinaryToStringA(output.pbData, output.cbData, flags, nullptr,
                              &chars)) {
    ::LocalFree(output.pbData);
    return false;
  }
  std::string encoded(chars, '\0');
  if (!::CryptBinaryToStringA(output.pbData, output.cbData, flags, &encoded[0],
                              &chars)) {
    ::LocalFree(output.pbData);
    return false;
  }
  ::LocalFree(output.pbData);
  encoded.resize(strlen(encoded.c_str()));
  *out_base64 = encoded;
  return true;
}

bool DpapiUnprotect(const std::string& base64, std::string* out_plain) {
  if (base64.empty()) {
    *out_plain = "";
    return true;
  }
  DWORD bin_len = 0;
  if (!::CryptStringToBinaryA(base64.c_str(),
                              static_cast<DWORD>(base64.size()),
                              CRYPT_STRING_BASE64, nullptr, &bin_len, nullptr,
                              nullptr)) {
    return false;
  }
  std::vector<BYTE> bin(bin_len);
  if (!::CryptStringToBinaryA(base64.c_str(),
                              static_cast<DWORD>(base64.size()),
                              CRYPT_STRING_BASE64, bin.data(), &bin_len,
                              nullptr, nullptr)) {
    return false;
  }
  DATA_BLOB input{bin_len, bin.data()};
  DATA_BLOB output{};
  if (!::CryptUnprotectData(&input, nullptr, nullptr, nullptr, nullptr,
                            CRYPTPROTECT_UI_FORBIDDEN, &output)) {
    return false;
  }
  out_plain->assign(reinterpret_cast<char*>(output.pbData), output.cbData);
  ::LocalFree(output.pbData);
  return true;
}

ITaskbarList3* TaskbarInstance() {
  static ITaskbarList3* taskbar = nullptr;
  if (taskbar != nullptr) return taskbar;
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
  ITaskbarList3* created = nullptr;
  if (SUCCEEDED(::CoCreateInstance(CLSID_TaskbarList, nullptr,
                                   CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&created)))) {
    if (SUCCEEDED(created->HrInit())) {
      taskbar = created;
    } else {
      created->Release();
    }
  }
  return taskbar;
}

}  // namespace

bool WindowChannel::EnsureTrayIcon() {
  if (tray_icon_added_) return true;
  NOTIFYICONDATAW data{};
  data.cbSize = sizeof(data);
  data.hWnd = window_;
  data.uID = 1;
  data.uFlags = NIF_ICON | NIF_TIP | NIF_MESSAGE;
  data.uCallbackMessage = ::RegisterWindowMessageW(L"InkFetchTrayCallback");
  data.hIcon = static_cast<HICON>(
      ::LoadImageW(::GetModuleHandleW(nullptr), MAKEINTRESOURCEW(IDI_APP_ICON),
                   IMAGE_ICON, 16, 16, LR_DEFAULTCOLOR));
  if (data.hIcon == nullptr) {
    data.hIcon = ::LoadIconW(nullptr, IDI_APPLICATION);
  }
  wcscpy_s(data.szTip, L"InkFetch 墨取");
  if (!::Shell_NotifyIconW(NIM_ADD, &data)) return false;
  tray_icon_added_ = true;
  return true;
}

void WindowChannel::ShowTrayBalloon(const std::wstring& title,
                                    const std::wstring& body) {
  if (!EnsureTrayIcon()) return;
  NOTIFYICONDATAW data{};
  data.cbSize = sizeof(data);
  data.hWnd = window_;
  data.uID = 1;
  data.uFlags = NIF_INFO;
  data.dwInfoFlags = NIIF_INFO;
  data.uTimeout = 5000;
  wcsncpy_s(data.szInfoTitle, title.c_str(), _TRUNCATE);
  wcsncpy_s(data.szInfo, body.c_str(), _TRUNCATE);
  ::Shell_NotifyIconW(NIM_MODIFY, &data);
}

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
  } else if (method == "setTaskbarProgress") {
    const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
    if (args == nullptr) {
      result->Success();
      return;
    }
    auto state_it = args->find(flutter::EncodableValue("state"));
    std::string state = "normal";
    if (state_it != args->end()) {
      if (const auto* value = std::get_if<std::string>(&state_it->second)) {
        state = *value;
      }
    }
    auto read_int = [&](const char* key) -> long long {
      auto it = args->find(flutter::EncodableValue(key));
      if (it == args->end()) return 0;
      if (const auto* v = std::get_if<int32_t>(&it->second)) return *v;
      if (const auto* v = std::get_if<int64_t>(&it->second)) return *v;
      if (const auto* v = std::get_if<double>(&it->second)) {
        return static_cast<long long>(*v);
      }
      return 0;
    };
    ITaskbarList3* taskbar = TaskbarInstance();
    if (taskbar != nullptr) {
      if (state == "none") {
        taskbar->SetProgressState(window_, TBPF_NOPROGRESS);
      } else if (state == "indeterminate") {
        taskbar->SetProgressState(window_, TBPF_INDETERMINATE);
      } else {
        taskbar->SetProgressState(
            window_, state == "paused" ? TBPF_PAUSED : TBPF_NORMAL);
        long long done = read_int("done");
        long long total = read_int("total");
        if (total <= 0) total = 100;
        if (done < 0) done = 0;
        if (done > total) done = total;
        taskbar->SetProgressValue(window_, static_cast<ULONGLONG>(done),
                                  static_cast<ULONGLONG>(total));
      }
    }
    result->Success(flutter::EncodableValue(taskbar != nullptr));
  } else if (method == "notify") {
    const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
    if (args == nullptr) {
      result->Success();
      return;
    }
    std::string title = "InkFetch";
    std::string body;
    auto title_it = args->find(flutter::EncodableValue("title"));
    if (title_it != args->end()) {
      if (const auto* v = std::get_if<std::string>(&title_it->second)) {
        title = *v;
      }
    }
    auto body_it = args->find(flutter::EncodableValue("body"));
    if (body_it != args->end()) {
      if (const auto* v = std::get_if<std::string>(&body_it->second)) {
        body = *v;
      }
    }
    ShowTrayBalloon(Utf8ToWide(title), Utf8ToWide(body));
    result->Success();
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
