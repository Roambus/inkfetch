#ifndef RUNNER_CLOSE_CHANNEL_H_
#define RUNNER_CLOSE_CHANNEL_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>

#include <cstdint>
#include <memory>

// 活动任务关闭保护通道（app.inkfetch/window_close）。
//
// Dart 同步活动任务数量与保护开关；窗口收到 WM_CLOSE 后，由本类向 Dart
// 发起异步询问。取消时保留窗口，继续/退出或超时则放行关闭。
class CloseChannel {
 public:
  CloseChannel(flutter::BinaryMessenger* messenger, HWND window);
  ~CloseChannel();

  CloseChannel(const CloseChannel&) = delete;
  CloseChannel& operator=(const CloseChannel&) = delete;

  // 返回 true 表示继续执行默认 WM_CLOSE；false 表示已取消或正在等待 Dart。
  bool RequestClose();

  // 处理关闭协商超时定时器。
  bool HandleTimer(WPARAM timer_id);

  // 系统关机/注销不等待用户对话框，也不允许协商阻塞会话结束。
  void OnQueryEndSession();
  void OnEndSession(bool ending);

 private:
  struct Lifetime;

  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  void OnCloseResult(std::uint64_t generation,
                     const flutter::EncodableValue* result);
  void CompleteClose(bool allow);
  void CancelPendingRequest();

  HWND window_ = nullptr;
  bool protect_close_ = true;
  std::int64_t active_task_count_ = 0;
  bool close_pending_ = false;
  bool response_deadline_active_ = false;
  bool session_ending_ = false;
  bool allow_next_close_ = false;
  std::uint64_t generation_ = 0;

  // 引擎的异步回复可能晚于本类析构，用弱引用避免回调访问已释放对象。
  std::shared_ptr<Lifetime> lifetime_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
};

#endif  // RUNNER_CLOSE_CHANNEL_H_
