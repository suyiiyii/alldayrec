#ifndef RUNNER_DESKTOP_BRIDGE_H_
#define RUNNER_DESKTOP_BRIDGE_H_

#include <windows.h>

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>

#include <memory>
#include <optional>
#include <string>

// Native Windows host bridge for AllDayRec Launcher.
//
// Implements the `com.alldayrec.launcher/desktop` MethodChannel contract:
// - System tray icon & context menu (Shell_NotifyIconW + TrackPopupMenuEx)
// - Close-to-tray window lifecycle & clean shutdown
// - Job Object process tree supervision (JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE)
// - Launch-at-login registry entry (HKCU\...\Run, quoted executable path)
// - Sleep inhibition (SetThreadExecutionState)
// - Strict allowlisted ShellExecuteW browser launch & Explorer path reveal
// - Non-blocking Windows pairing notifications & window foregrounding
class DesktopBridge {
 public:
  static constexpr const char* kChannelName = "com.alldayrec.launcher/desktop";

  DesktopBridge(HWND hwnd, flutter::BinaryMessenger* messenger);
  ~DesktopBridge();

  DesktopBridge(const DesktopBridge&) = delete;
  DesktopBridge& operator=(const DesktopBridge&) = delete;

  // Intercepts top-level Win32 messages (WM_CLOSE, WM_COMMAND, tray icon,
  // WM_ENDSESSION, TaskbarCreated). Returns a value when the message was
  // consumed and should not fall through to default handling.
  std::optional<LRESULT> HandleMessage(HWND hwnd,
                                       UINT message,
                                       WPARAM wparam,
                                       LPARAM lparam) noexcept;

  // Validates external URLs before ShellExecuteW.
  // Allows only loopback http (127.0.0.1 / localhost / [::1]) and allowlisted
  // https project hosts (alldayrec.suyiiyii.top, suyiiyii.github.io/alldayrec,
  // github.com/suyiiyii/alldayrec).
  static bool IsAllowedUrl(const std::wstring& url);

  // Quotes an executable path for HKCU\...\Run, rejecting quotes/control chars.
  static std::optional<std::wstring> FormatQuotedRunValue(
      const std::wstring& executable_path);

  // Returns true iff a HKCU\...\Run registry value matches |executable_path|
  // (quoted or unquoted, case-insensitive). Stale paths from moved portable
  // folders return false.
  static bool MatchesExecutableRunValue(const std::wstring& reg_value,
                                        const std::wstring& executable_path);

 private:
  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  // Tray lifecycle
  bool AddTrayIcon();
  void RemoveTrayIcon();
  void UpdateTrayTooltip();
  void ShowTrayMenu();
  void EmitTrayAction(const std::string& action);
  void EmitPairingNotificationAction(const std::string& request_id,
                                     const std::string& action);

  // Window lifecycle
  void ShowWindowToForeground();
  void HideWindow();
  void CompleteTermination();

  // Sleep prevention
  bool SetPreventSleep(bool enabled);

  // Auto-start (HKCU\Software\Microsoft\Windows\CurrentVersion\Run)
  bool IsAutoStartEnabled() const;
  bool SetAutoStart(bool enabled, std::string* error_message) const;

  // Pairing notifications (Shell_NotifyIconW NIF_INFO + non-blocking front)
  bool ShowPairingNotification(const std::string& request_id,
                               const std::wstring& device_name,
                               const std::wstring& code);
  void ClearPairingNotification(const std::string& request_id);

  // Shell helpers
  bool OpenUrl(const std::wstring& url);
  bool RevealPath(const std::wstring& path);

  // Job Object & Windows process tree helpers
  bool EnsureServerJobObject();
  void CloseServerJobObject();
  void ClearManagedProcessTracking();
  bool IsTrackedProcessAlive() const;
  bool IsSameManagedProcess(DWORD pid) const;
  bool AssignProcessToJob(DWORD pid);
  bool IsProcessAlive(DWORD pid) const;
  bool TerminateProcessTree(DWORD pid, bool force);

  // Runtime info
  flutter::EncodableMap BuildRuntimeInfo() const;
  static std::wstring GetExecutablePath();
  static std::wstring GetExecutableDirectory();
  static std::wstring GetDefaultDataDir();
  static std::string GetWindowsVersionString();

  HWND hwnd_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;

  HICON tray_icon_ = nullptr;
  bool tray_added_ = false;
  UINT taskbar_created_message_ = 0;

  bool close_to_tray_ = true;
  bool is_terminating_ = false;
  bool prevent_sleep_active_ = false;

  HANDLE server_job_ = nullptr;
  DWORD managed_server_pid_ = 0;
  HANDLE managed_server_handle_ = nullptr;
  FILETIME managed_server_creation_time_{};
  std::wstring managed_server_image_path_;

  // Cached tray state from Dart TraySnapshot
  std::wstring tray_status_label_ = L"已停止";
  std::wstring tray_uptime_;
  int tray_pending_recordings_ = 0;
  int tray_pending_pairings_ = 0;
  bool tray_can_start_ = true;
  bool tray_auto_start_enabled_ = false;

  std::string active_pairing_request_id_;
};

#endif  // RUNNER_DESKTOP_BRIDGE_H_
