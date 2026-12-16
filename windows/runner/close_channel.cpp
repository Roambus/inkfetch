#include "close_channel.h"

#include <flutter/method_result_functions.h>
#include <flutter/standard_method_codec.h>

#include <memory>
#include <string>
#include <utility>

namespace {

constexpr char kChannelName[] = "app.inkfetch/window_close";
constexpr UINT_PTR kCloseWatchdogTimerId = 1301;
constexpr UINT kCloseWatchdogMs = 1500;

const flutter::EncodableMap* GetArgumentMap(
    const flutter::MethodCall<flutter::EncodableValue>& call) {
  return std::get_if<flutter::EncodableMap>(call.arguments());
}

bool GetBool(const flutter::EncodableMap& args, const char* key, bool* out) {
  const auto it = args.find(flutter::EncodableValue(key));
  if (it == args.end()) return false;
  const auto* value = std::get_if<bool>(&it->second);
  if (!value) return false;
  *out = *value;
  return true;
}

bool GetInt64(const flutter::EncodableMap& args,
              const char* key,
              std::int64_t* out) {
  const auto it = args.find(flutter::EncodableValue(key));
  if (it == args.end()) return false;
  const auto value = it->second.TryGetLongValue();
  if (!value) return false;
  *out = *value;
  return true;
}

}  // namespace

struct CloseChannel::Lifetime {
  bool alive = true;
};

CloseChannel::CloseChannel(flutter::BinaryMessenger* messenger, HWND window)
    : window_(window), lifetime_(std::make_shared<Lifetime>()) {
  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, kChannelName, &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) { HandleMethodCall(call, std::move(result)); });
}

CloseChannel::~CloseChannel() {
  if (lifetime_) lifetime_->alive = false;
  CancelPendingRequest();
  if (channel_) channel_->SetMethodCallHandler(nullptr);
}

void CloseChannel::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const std::string& method = call.method_name();
  if (method == "setState") {
    if (const auto* args = GetArgumentMap(call)) {
      GetBool(*args, "protectClose", &protect_close_);
      GetInt64(*args, "activeTaskCount", &active_task_count_);
    }
    result->Success();
    return;
  }

  if (method == "acknowledgeClose") {
    // Dart 已收到请求并正在显示界面。此后等待用户最终选择，不能让
    // “Dart 未响应”的 1.5 秒看门狗把尚未完成的确认对话框直接跳过。
    if (close_pending_) {
      ::KillTimer(window_, kCloseWatchdogTimerId);
      response_deadline_active_ = false;
    }
    result->Success();
    return;
  }

  result->NotImplemented();
}

bool CloseChannel::RequestClose() {
  if (allow_next_close_ || session_ending_) {
    allow_next_close_ = false;
    return true;
  }

  if (!protect_close_ || active_task_count_ <= 0) return true;
  if (close_pending_) return false;
  if (!channel_ || !window_) return true;

  // SetTimer 失败时直接放行，避免因原生定时器异常导致窗口无法关闭。
  if (::SetTimer(window_, kCloseWatchdogTimerId, kCloseWatchdogMs, nullptr) ==
      0) {
    return true;
  }

  close_pending_ = true;
  response_deadline_active_ = true;
  const std::uint64_t generation = ++generation_;

  flutter::EncodableMap args;
  args[flutter::EncodableValue("activeTaskCount")] =
      flutter::EncodableValue(active_task_count_);

  auto on_success = [weak = std::weak_ptr<Lifetime>(lifetime_), this,
                     generation](const flutter::EncodableValue* value) {
    const auto lifetime = weak.lock();
    if (!lifetime || !lifetime->alive) return;
    OnCloseResult(generation, value);
  };
  auto on_error = [weak = std::weak_ptr<Lifetime>(lifetime_), this, generation](
                      const std::string&, const std::string&,
                      const flutter::EncodableValue*) {
    const auto lifetime = weak.lock();
    if (!lifetime || !lifetime->alive) return;
    OnCloseResult(generation, nullptr);
  };
  auto on_not_implemented = [weak = std::weak_ptr<Lifetime>(lifetime_), this,
                             generation]() {
    const auto lifetime = weak.lock();
    if (!lifetime || !lifetime->alive) return;
    OnCloseResult(generation, nullptr);
  };

  channel_->InvokeMethod(
      "closeRequested",
      std::make_unique<flutter::EncodableValue>(std::move(args)),
      std::make_unique<flutter::MethodResultFunctions<flutter::EncodableValue>>(
          std::move(on_success), std::move(on_error),
          std::move(on_not_implemented)));
  return false;
}

bool CloseChannel::HandleTimer(WPARAM timer_id) {
  if (timer_id != kCloseWatchdogTimerId) return false;
  if (!response_deadline_active_) return true;

  ::KillTimer(window_, kCloseWatchdogTimerId);
  response_deadline_active_ = false;
  // Dart 未响应或引擎卡住：默认继续关闭，不能让系统关机无限等待。
  CompleteClose(true);
  return true;
}

void CloseChannel::OnQueryEndSession() {
  session_ending_ = true;
  // 不取消已有协商：若其他应用随后否决注销，用户的选择仍应生效。
  // WM_QUERYENDSESSION 已直接返回 TRUE，保留请求不会阻塞系统关机。
}

void CloseChannel::OnEndSession(bool ending) {
  if (ending) {
    CancelPendingRequest();
    return;
  }
  // 其他应用否决了本次注销，恢复正常的用户关闭保护。
  session_ending_ = false;
}

void CloseChannel::OnCloseResult(std::uint64_t generation,
                                 const flutter::EncodableValue* result) {
  if (!close_pending_ || generation != generation_) return;

  std::string decision;
  if (result) {
    if (const auto* string = std::get_if<std::string>(result)) {
      decision = *string;
    } else if (const auto* map = std::get_if<flutter::EncodableMap>(result)) {
      const auto it = map->find(flutter::EncodableValue("decision"));
      if (it != map->end()) {
        if (const auto* decision_string =
                std::get_if<std::string>(&it->second)) {
          decision = *decision_string;
        }
      }
    }
  }

  if (decision == "cancel") {
    CompleteClose(false);
    return;
  }

  // continue / exit 以及未知或异常响应都按继续关闭处理。
  CompleteClose(true);
}

void CloseChannel::CompleteClose(bool allow) {
  if (!close_pending_) return;

  close_pending_ = false;
  response_deadline_active_ = false;
  ++generation_;
  if (window_) ::KillTimer(window_, kCloseWatchdogTimerId);

  if (allow && window_) {
    allow_next_close_ = true;
    ::PostMessage(window_, WM_CLOSE, 0, 0);
  }
}

void CloseChannel::CancelPendingRequest() {
  if (window_) ::KillTimer(window_, kCloseWatchdogTimerId);
  close_pending_ = false;
  response_deadline_active_ = false;
  ++generation_;
}
