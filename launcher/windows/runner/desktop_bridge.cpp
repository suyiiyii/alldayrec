#include "desktop_bridge.h"

#include <shellapi.h>
#include <shlobj.h>

#include <flutter/standard_method_codec.h>

#include <algorithm>
#include <cwctype>
#include <utility>
#include <vector>

#include "resource.h"
#include "utils.h"

namespace {

constexpr UINT kTrayIconId = 1;
constexpr UINT kTrayIconMessage = WM_APP + 101;

constexpr UINT_PTR kCmdOpenWindow = 40101;
constexpr UINT_PTR kCmdOpenWeb = 40102;
constexpr UINT_PTR kCmdConnectPhone = 40103;
constexpr UINT_PTR kCmdToggleService = 40104;
constexpr UINT_PTR kCmdRestartService = 40105;
constexpr UINT_PTR kCmdOpenLogs = 40106;
constexpr UINT_PTR kCmdCopyDiagnostics = 40107;
constexpr UINT_PTR kCmdCheckUpdates = 40108;
constexpr UINT_PTR kCmdToggleAutoStart = 40109;
constexpr UINT_PTR kCmdQuit = 40110;

constexpr const wchar_t kRunRegistrySubkey[] =
    L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
constexpr const wchar_t kRunRegistryValueName[] = L"AllDayRec";

constexpr size_t kMaxUrlLength = 2048;

const flutter::EncodableValue* FindMapValue(const flutter::EncodableMap& map,
                                            const char* key) {
  auto it = map.find(flutter::EncodableValue(std::string(key)));
  if (it == map.end()) {
    return nullptr;
  }
  return &it->second;
}

std::string GetStringArg(const flutter::EncodableMap& map,
                         const char* key,
                         const std::string& fallback = "") {
  const auto* val = FindMapValue(map, key);
  if (val == nullptr) {
    return fallback;
  }
  if (const auto* s = std::get_if<std::string>(val)) {
    return *s;
  }
  return fallback;
}

bool GetBoolArg(const flutter::EncodableMap& map,
                const char* key,
                bool fallback = false) {
  const auto* val = FindMapValue(map, key);
  if (val == nullptr) {
    return fallback;
  }
  if (const auto* b = std::get_if<bool>(val)) {
    return *b;
  }
  return fallback;
}

int GetIntArg(const flutter::EncodableMap& map,
              const char* key,
              int fallback = 0) {
  const auto* val = FindMapValue(map, key);
  if (val == nullptr) {
    return fallback;
  }
  if (const auto* i32 = std::get_if<int32_t>(val)) {
    return static_cast<int>(*i32);
  }
  if (const auto* i64 = std::get_if<int64_t>(val)) {
    return static_cast<int>(*i64);
  }
  return fallback;
}

std::wstring ToLowerAscii(const std::wstring& input) {
  std::wstring out;
  out.reserve(input.size());
  for (wchar_t ch : input) {
    if (ch >= L'A' && ch <= L'Z') {
      out.push_back(static_cast<wchar_t>(ch - L'A' + L'a'));
    } else {
      out.push_back(ch);
    }
  }
  return out;
}

bool StartsWithCaseInsensitive(const std::wstring& text,
                               const std::wstring& prefix) {
  if (text.size() < prefix.size()) {
    return false;
  }
  for (size_t i = 0; i < prefix.size(); ++i) {
    wchar_t a = text[i];
    wchar_t b = prefix[i];
    if (a >= L'A' && a <= L'Z') a = static_cast<wchar_t>(a - L'A' + L'a');
    if (b >= L'A' && b <= L'Z') b = static_cast<wchar_t>(b - L'A' + L'a');
    if (a != b) {
      return false;
    }
  }
  return true;
}

bool FileExists(const std::wstring& path) {
  DWORD attrs = ::GetFileAttributesW(path.c_str());
  return attrs != INVALID_FILE_ATTRIBUTES &&
         (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0;
}

bool QueryProcessIdentity(HANDLE proc,
                          FILETIME* creation_time,
                          std::wstring* image_path) {
  FILETIME exit_time{};
  FILETIME kernel_time{};
  FILETIME user_time{};
  if (!::GetProcessTimes(proc, creation_time, &exit_time, &kernel_time,
                         &user_time)) {
    return false;
  }
  std::wstring buf(MAX_PATH, L'\0');
  while (true) {
    DWORD size = static_cast<DWORD>(buf.size());
    if (::QueryFullProcessImageNameW(proc, 0, buf.data(), &size)) {
      buf.resize(size);
      *image_path = std::move(buf);
      return true;
    }
    if (::GetLastError() != ERROR_INSUFFICIENT_BUFFER || buf.size() >= 32768) {
      return false;
    }
    buf.resize(buf.size() * 2);
  }
}

bool SameFileTime(const FILETIME& a, const FILETIME& b) {
  return a.dwLowDateTime == b.dwLowDateTime &&
         a.dwHighDateTime == b.dwHighDateTime;
}

struct CloseWindowEnumContext {
  DWORD target_pid = 0;
  int signaled_count = 0;
};

BOOL CALLBACK CloseWindowsForPidProc(HWND hwnd, LPARAM lparam) {
  auto* ctx = reinterpret_cast<CloseWindowEnumContext*>(lparam);
  if (ctx == nullptr) {
    return FALSE;
  }
  DWORD pid = 0;
  ::GetWindowThreadProcessId(hwnd, &pid);
  if (pid == ctx->target_pid) {
    if (::PostMessageW(hwnd, WM_CLOSE, 0, 0) != 0) {
      ctx->signaled_count += 1;
    }
  }
  return TRUE;
}

}  // namespace

DesktopBridge::DesktopBridge(HWND hwnd, flutter::BinaryMessenger* messenger)
    : hwnd_(hwnd) {
  taskbar_created_message_ = ::RegisterWindowMessageW(L"TaskbarCreated");

  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, kChannelName, &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) { HandleMethodCall(call, std::move(result)); });

  tray_auto_start_enabled_ = IsAutoStartEnabled();
  EnsureServerJobObject();
  AddTrayIcon();
}

DesktopBridge::~DesktopBridge() {
  if (channel_) {
    channel_->SetMethodCallHandler(nullptr);
  }
  SetPreventSleep(false);
  RemoveTrayIcon();
  CloseServerJobObject();
  ClearManagedProcessTracking();
  if (tray_icon_ != nullptr) {
    ::DestroyIcon(tray_icon_);
    tray_icon_ = nullptr;
  }
}

std::optional<LRESULT> DesktopBridge::HandleMessage(HWND hwnd,
                                                    UINT message,
                                                    WPARAM wparam,
                                                    LPARAM lparam) noexcept {
  if (taskbar_created_message_ != 0 && message == taskbar_created_message_) {
    tray_added_ = false;
    AddTrayIcon();
    return 0;
  }

  switch (message) {
    case WM_CLOSE:
      if (close_to_tray_ && !is_terminating_) {
        HideWindow();
        return 0;
      }
      return std::nullopt;

    case WM_QUERYENDSESSION:
      return TRUE;

    case WM_ENDSESSION:
      if (wparam != 0) {
        is_terminating_ = true;
        SetPreventSleep(false);
        RemoveTrayIcon();
        CloseServerJobObject();
        ClearManagedProcessTracking();
      }
      return 0;

    case kTrayIconMessage: {
      UINT event = static_cast<UINT>(LOWORD(lparam));
      if (event == WM_LBUTTONUP || event == WM_LBUTTONDBLCLK) {
        ShowWindowToForeground();
        EmitTrayAction("openWindow");
        return 0;
      }
      if (event == WM_RBUTTONUP || event == WM_CONTEXTMENU) {
        ShowTrayMenu();
        return 0;
      }
      if (event == NIN_BALLOONUSERCLICK) {
        ShowWindowToForeground();
        if (!active_pairing_request_id_.empty()) {
          EmitPairingNotificationAction(active_pairing_request_id_, "open");
        } else {
          EmitTrayAction("openWindow");
        }
        return 0;
      }
      return 0;
    }

    case WM_COMMAND: {
      UINT_PTR cmd = LOWORD(wparam);
      switch (cmd) {
        case kCmdOpenWindow:
          ShowWindowToForeground();
          EmitTrayAction("openWindow");
          return 0;
        case kCmdOpenWeb:
          EmitTrayAction("openWeb");
          return 0;
        case kCmdConnectPhone:
          EmitTrayAction("connectPhone");
          return 0;
        case kCmdToggleService:
          EmitTrayAction("toggleService");
          return 0;
        case kCmdRestartService:
          EmitTrayAction("restartService");
          return 0;
        case kCmdOpenLogs:
          ShowWindowToForeground();
          EmitTrayAction("openLogs");
          return 0;
        case kCmdCopyDiagnostics:
          EmitTrayAction("copyDiagnostics");
          return 0;
        case kCmdCheckUpdates:
          ShowWindowToForeground();
          EmitTrayAction("checkUpdates");
          return 0;
        case kCmdToggleAutoStart:
          EmitTrayAction("toggleAutoStart");
          return 0;
        case kCmdQuit:
          EmitTrayAction("quit");
          return 0;
        default:
          break;
      }
      break;
    }

    default:
      break;
  }
  return std::nullopt;
}

void DesktopBridge::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  flutter::EncodableMap args;
  if (call.arguments() != nullptr) {
    if (const auto* map =
            std::get_if<flutter::EncodableMap>(call.arguments())) {
      args = *map;
    }
  }

  const std::string& method = call.method_name();
  if (method == "updateTray") {
    std::string label = GetStringArg(args, "statusLabel", "已停止");
    std::string uptime = GetStringArg(args, "uptime", "");
    tray_status_label_ = Utf16FromUtf8(label);
    if (tray_status_label_.empty()) {
      tray_status_label_ = L"已停止";
    }
    tray_uptime_ = Utf16FromUtf8(uptime);
    tray_pending_recordings_ = GetIntArg(args, "pendingRecordings", 0);
    tray_pending_pairings_ = GetIntArg(args, "pendingPairings", 0);
    tray_can_start_ = GetBoolArg(args, "canStart", true);
    if (FindMapValue(args, "autoStartEnabled") != nullptr) {
      tray_auto_start_enabled_ = GetBoolArg(args, "autoStartEnabled", false);
    }
    UpdateTrayTooltip();
    result->Success();
    return;
  }

  if (method == "showWindow") {
    ShowWindowToForeground();
    result->Success();
    return;
  }

  if (method == "hideWindow") {
    HideWindow();
    result->Success();
    return;
  }

  if (method == "setCloseToTray") {
    close_to_tray_ = GetBoolArg(args, "enabled", true);
    result->Success();
    return;
  }

  if (method == "quitApp") {
    result->Success();
    CompleteTermination();
    return;
  }

  if (method == "isAutoStartEnabled") {
    bool enabled = IsAutoStartEnabled();
    tray_auto_start_enabled_ = enabled;
    result->Success(flutter::EncodableValue(enabled));
    return;
  }

  if (method == "setAutoStart") {
    bool enabled = GetBoolArg(args, "enabled", false);
    std::string err;
    if (SetAutoStart(enabled, &err)) {
      tray_auto_start_enabled_ = enabled;
      result->Success(flutter::EncodableValue(true));
    } else {
      result->Error("AUTOSTART_ERROR",
                    err.empty() ? "Failed to update Windows startup entry"
                                : err);
    }
    return;
  }

  if (method == "setPreventSleep") {
    bool enabled = GetBoolArg(args, "enabled", false);
    bool active = SetPreventSleep(enabled);
    result->Success(flutter::EncodableValue(active));
    return;
  }

  if (method == "requestNotificationPermission") {
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (method == "showPairingNotification") {
    std::string request_id = GetStringArg(args, "requestId");
    std::wstring device_name =
        Utf16FromUtf8(GetStringArg(args, "deviceName", "手机设备"));
    std::wstring code = Utf16FromUtf8(GetStringArg(args, "verificationCode"));
    bool delivered = ShowPairingNotification(request_id, device_name, code);
    result->Success(flutter::EncodableValue(delivered));
    return;
  }

  if (method == "clearPairingNotification") {
    ClearPairingNotification(GetStringArg(args, "requestId"));
    result->Success();
    return;
  }

  if (method == "openUrl") {
    std::wstring url = Utf16FromUtf8(GetStringArg(args, "url"));
    result->Success(flutter::EncodableValue(OpenUrl(url)));
    return;
  }

  if (method == "revealPath") {
    std::wstring path = Utf16FromUtf8(GetStringArg(args, "path"));
    result->Success(flutter::EncodableValue(RevealPath(path)));
    return;
  }

  if (method == "getRuntimeInfo") {
    result->Success(flutter::EncodableValue(BuildRuntimeInfo()));
    return;
  }

  if (method == "assignProcessToJob") {
    int pid = GetIntArg(args, "pid", 0);
    bool ok = pid > 0 && AssignProcessToJob(static_cast<DWORD>(pid));
    result->Success(flutter::EncodableValue(ok));
    return;
  }

  if (method == "isProcessAlive") {
    int pid = GetIntArg(args, "pid", 0);
    bool alive = pid > 0 && IsProcessAlive(static_cast<DWORD>(pid));
    result->Success(flutter::EncodableValue(alive));
    return;
  }

  if (method == "terminateProcessTree") {
    int pid = GetIntArg(args, "pid", 0);
    bool force = GetBoolArg(args, "force", false);
    bool ok = pid > 0 && TerminateProcessTree(static_cast<DWORD>(pid), force);
    result->Success(flutter::EncodableValue(ok));
    return;
  }

  result->NotImplemented();
}

bool DesktopBridge::AddTrayIcon() {
  if (hwnd_ == nullptr) {
    return false;
  }
  if (tray_icon_ == nullptr) {
    HINSTANCE instance = ::GetModuleHandleW(nullptr);
    int cx = ::GetSystemMetrics(SM_CXSMICON);
    int cy = ::GetSystemMetrics(SM_CYSMICON);
    tray_icon_ = static_cast<HICON>(::LoadImageW(
        instance, MAKEINTRESOURCEW(IDI_APP_ICON), IMAGE_ICON, cx, cy,
        LR_DEFAULTCOLOR));
    if (tray_icon_ == nullptr) {
      tray_icon_ = ::LoadIconW(nullptr, IDI_APPLICATION);
    }
  }

  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(nid);
  nid.hWnd = hwnd_;
  nid.uID = kTrayIconId;
  nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
  nid.uCallbackMessage = kTrayIconMessage;
  nid.hIcon = tray_icon_;
  std::wstring tip = L"AllDayRec · " + tray_status_label_;
  ::wcsncpy_s(nid.szTip, ARRAYSIZE(nid.szTip), tip.c_str(), _TRUNCATE);

  tray_added_ = ::Shell_NotifyIconW(NIM_ADD, &nid) != FALSE;
  return tray_added_;
}

void DesktopBridge::RemoveTrayIcon() {
  if (!tray_added_ || hwnd_ == nullptr) {
    return;
  }
  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(nid);
  nid.hWnd = hwnd_;
  nid.uID = kTrayIconId;
  ::Shell_NotifyIconW(NIM_DELETE, &nid);
  tray_added_ = false;
}

void DesktopBridge::UpdateTrayTooltip() {
  if (!tray_added_ && !AddTrayIcon()) {
    return;
  }
  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(nid);
  nid.hWnd = hwnd_;
  nid.uID = kTrayIconId;
  nid.uFlags = NIF_TIP;
  std::wstring tip = L"AllDayRec · " + tray_status_label_;
  if (!tray_uptime_.empty()) {
    tip += L" (" + tray_uptime_ + L")";
  }
  ::wcsncpy_s(nid.szTip, ARRAYSIZE(nid.szTip), tip.c_str(), _TRUNCATE);
  ::Shell_NotifyIconW(NIM_MODIFY, &nid);
}

void DesktopBridge::ShowTrayMenu() {
  if (hwnd_ == nullptr) {
    return;
  }
  HMENU menu = ::CreatePopupMenu();
  if (menu == nullptr) {
    return;
  }

  std::wstring status_line = L"AllDayRec · " + tray_status_label_;
  if (!tray_uptime_.empty()) {
    status_line += L" (" + tray_uptime_ + L")";
  }
  ::AppendMenuW(menu, MF_STRING | MF_GRAYED, 0, status_line.c_str());

  if (tray_pending_recordings_ > 0) {
    std::wstring pending_line =
        L"待处理录音：" + std::to_wstring(tray_pending_recordings_) + L" 条";
    ::AppendMenuW(menu, MF_STRING | MF_GRAYED, 0, pending_line.c_str());
  }

  if (tray_pending_pairings_ > 0) {
    std::wstring pair_line =
        L"有 " + std::to_wstring(tray_pending_pairings_) +
        L" 个手机连接请求（点击处理）";
    ::AppendMenuW(menu, MF_STRING, kCmdOpenWindow, pair_line.c_str());
  }

  ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  ::AppendMenuW(menu, MF_STRING, kCmdOpenWindow, L"打开界面");
  ::AppendMenuW(menu, MF_STRING, kCmdOpenWeb, L"打开网页");
  ::AppendMenuW(menu, MF_STRING, kCmdConnectPhone, L"连接手机");

  ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  ::AppendMenuW(menu, MF_STRING, kCmdToggleService,
                tray_can_start_ ? L"启动服务" : L"停止服务");
  ::AppendMenuW(menu, MF_STRING, kCmdRestartService, L"重启服务");
  ::AppendMenuW(menu, MF_STRING, kCmdOpenLogs, L"查看日志");
  ::AppendMenuW(menu, MF_STRING, kCmdCopyDiagnostics, L"复制诊断给 AI");
  ::AppendMenuW(menu, MF_STRING, kCmdCheckUpdates, L"检查更新…");

  ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  UINT auto_start_flags =
      MF_STRING | (tray_auto_start_enabled_ ? MF_CHECKED : MF_UNCHECKED);
  ::AppendMenuW(menu, auto_start_flags, kCmdToggleAutoStart, L"开机自启动");

  ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  ::AppendMenuW(menu, MF_STRING, kCmdQuit, L"退出 AllDayRec");

  POINT cursor{};
  ::GetCursorPos(&cursor);
  // Required by Win32 shell guidelines so clicking outside dismisses the menu.
  ::SetForegroundWindow(hwnd_);
  ::TrackPopupMenuEx(menu, TPM_RIGHTBUTTON | TPM_BOTTOMALIGN | TPM_LEFTALIGN,
                     cursor.x, cursor.y, hwnd_, nullptr);
  ::PostMessageW(hwnd_, WM_NULL, 0, 0);
  ::DestroyMenu(menu);
}

void DesktopBridge::EmitTrayAction(const std::string& action) {
  if (!channel_) {
    return;
  }
  flutter::EncodableMap payload;
  payload[flutter::EncodableValue("action")] = flutter::EncodableValue(action);
  channel_->InvokeMethod(
      "onTrayAction",
      std::make_unique<flutter::EncodableValue>(std::move(payload)));
}

void DesktopBridge::EmitPairingNotificationAction(const std::string& request_id,
                                                  const std::string& action) {
  if (!channel_ || request_id.empty()) {
    return;
  }
  flutter::EncodableMap payload;
  payload[flutter::EncodableValue("requestId")] =
      flutter::EncodableValue(request_id);
  payload[flutter::EncodableValue("action")] = flutter::EncodableValue(action);
  channel_->InvokeMethod(
      "onPairingNotificationAction",
      std::make_unique<flutter::EncodableValue>(std::move(payload)));
}

void DesktopBridge::ShowWindowToForeground() {
  if (hwnd_ == nullptr) {
    return;
  }
  if (::IsIconic(hwnd_)) {
    ::ShowWindow(hwnd_, SW_RESTORE);
  } else {
    ::ShowWindow(hwnd_, SW_SHOW);
  }
  ::BringWindowToTop(hwnd_);
  if (::SetForegroundWindow(hwnd_) == FALSE &&
      ::GetForegroundWindow() != hwnd_) {
    // Non-blocking attention cue if Windows foreground lock prevents focus steal.
    FLASHWINFO flash{};
    flash.cbSize = sizeof(flash);
    flash.hwnd = hwnd_;
    flash.dwFlags = FLASHW_TRAY | FLASHW_TIMERNOFG;
    flash.uCount = 3;
    flash.dwTimeout = 0;
    ::FlashWindowEx(&flash);
  }
}

void DesktopBridge::HideWindow() {
  if (hwnd_ != nullptr) {
    ::ShowWindow(hwnd_, SW_HIDE);
  }
}

void DesktopBridge::CompleteTermination() {
  is_terminating_ = true;
  SetPreventSleep(false);
  RemoveTrayIcon();
  CloseServerJobObject();
  ClearManagedProcessTracking();
  if (hwnd_ != nullptr) {
    // Post asynchronously so the current MethodChannel call frame unwinds
    // before WM_CLOSE destroys the window and deletes DesktopBridge.
    ::PostMessageW(hwnd_, WM_CLOSE, 0, 0);
  } else {
    ::PostQuitMessage(0);
  }
}

bool DesktopBridge::SetPreventSleep(bool enabled) {
  if (enabled) {
    EXECUTION_STATE prev =
        ::SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED);
    prevent_sleep_active_ = (prev != 0);
  } else {
    ::SetThreadExecutionState(ES_CONTINUOUS);
    prevent_sleep_active_ = false;
  }
  return prevent_sleep_active_;
}

// static
std::optional<std::wstring> DesktopBridge::FormatQuotedRunValue(
    const std::wstring& executable_path) {
  if (executable_path.empty()) {
    return std::nullopt;
  }
  for (wchar_t ch : executable_path) {
    if (ch == L'"' || ch < 0x20 || ch == 0x7F) {
      return std::nullopt;
    }
  }
  return L"\"" + executable_path + L"\"";
}

// static
bool DesktopBridge::MatchesExecutableRunValue(
    const std::wstring& reg_value,
    const std::wstring& executable_path) {
  if (reg_value.empty() || executable_path.empty()) {
    return false;
  }
  auto trim_spaces = [](const std::wstring& s) {
    size_t start = 0;
    while (start < s.size() && (s[start] == L' ' || s[start] == L'\t')) {
      ++start;
    }
    size_t end = s.size();
    while (end > start && (s[end - 1] == L' ' || s[end - 1] == L'\t')) {
      --end;
    }
    return s.substr(start, end - start);
  };

  std::wstring trimmed = trim_spaces(reg_value);
  std::wstring extracted = trimmed;
  if (trimmed.size() >= 2 && trimmed.front() == L'"' &&
      trimmed.back() == L'"') {
    extracted = trimmed.substr(1, trimmed.size() - 2);
  }
  return ToLowerAscii(extracted) == ToLowerAscii(executable_path);
}

bool DesktopBridge::IsAutoStartEnabled() const {
  std::wstring exe_path = GetExecutablePath();
  if (exe_path.empty()) {
    return false;
  }
  DWORD type = 0;
  DWORD byte_size = 0;
  LSTATUS status = ::RegGetValueW(
      HKEY_CURRENT_USER, kRunRegistrySubkey, kRunRegistryValueName,
      RRF_RT_REG_SZ, &type, nullptr, &byte_size);
  if (status != ERROR_SUCCESS || byte_size <= sizeof(wchar_t)) {
    return false;
  }
  std::wstring value(byte_size / sizeof(wchar_t), L'\0');
  status = ::RegGetValueW(HKEY_CURRENT_USER, kRunRegistrySubkey,
                          kRunRegistryValueName, RRF_RT_REG_SZ, &type,
                          value.data(), &byte_size);
  if (status != ERROR_SUCCESS) {
    return false;
  }
  while (!value.empty() && value.back() == L'\0') {
    value.pop_back();
  }
  return MatchesExecutableRunValue(value, exe_path);
}

bool DesktopBridge::SetAutoStart(bool enabled,
                                 std::string* error_message) const {
  HKEY key = nullptr;
  LSTATUS status = ::RegCreateKeyExW(
      HKEY_CURRENT_USER, kRunRegistrySubkey, 0, nullptr, 0, KEY_SET_VALUE,
      nullptr, &key, nullptr);
  if (status != ERROR_SUCCESS) {
    if (error_message != nullptr) {
      *error_message = "Unable to open HKCU Run registry key";
    }
    return false;
  }

  bool ok = false;
  if (enabled) {
    std::wstring exe_path = GetExecutablePath();
    auto quoted = FormatQuotedRunValue(exe_path);
    if (!quoted.has_value()) {
      if (error_message != nullptr) {
        *error_message = "Executable path contains invalid characters";
      }
    } else {
      DWORD byte_len =
          static_cast<DWORD>((quoted->size() + 1) * sizeof(wchar_t));
      status = ::RegSetValueExW(
          key, kRunRegistryValueName, 0, REG_SZ,
          reinterpret_cast<const BYTE*>(quoted->c_str()), byte_len);
      ok = (status == ERROR_SUCCESS);
      if (!ok && error_message != nullptr) {
        *error_message = "RegSetValueExW failed";
      }
    }
  } else {
    status = ::RegDeleteValueW(key, kRunRegistryValueName);
    ok = (status == ERROR_SUCCESS || status == ERROR_FILE_NOT_FOUND);
    if (!ok && error_message != nullptr) {
      *error_message = "RegDeleteValueW failed";
    }
  }

  ::RegCloseKey(key);
  return ok;
}

bool DesktopBridge::ShowPairingNotification(const std::string& request_id,
                                            const std::wstring& device_name,
                                            const std::wstring& code) {
  if (!tray_added_ && !AddTrayIcon()) {
    return false;
  }
  active_pairing_request_id_ = request_id;

  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(nid);
  nid.hWnd = hwnd_;
  nid.uID = kTrayIconId;
  nid.uFlags = NIF_INFO;
  nid.dwInfoFlags = NIIF_INFO;

  std::wstring title = L"手机请求连接 AllDayRec";
  std::wstring body =
      device_name + L" · 请核对数字：" + code + L"（点击通知或窗口允许/拒绝）";
  ::wcsncpy_s(nid.szInfoTitle, ARRAYSIZE(nid.szInfoTitle), title.c_str(),
              _TRUNCATE);
  ::wcsncpy_s(nid.szInfo, ARRAYSIZE(nid.szInfo), body.c_str(), _TRUNCATE);

  bool ok = ::Shell_NotifyIconW(NIM_MODIFY, &nid) != FALSE;

  // Bring the launcher window forward non-blockingly so the user can approve
  // directly even if Windows Focus Assist suppresses toast banners.
  ShowWindowToForeground();
  return ok;
}

void DesktopBridge::ClearPairingNotification(const std::string& request_id) {
  if (!request_id.empty() && request_id != active_pairing_request_id_) {
    return;
  }
  active_pairing_request_id_.clear();
  if (!tray_added_ || hwnd_ == nullptr) {
    return;
  }
  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(nid);
  nid.hWnd = hwnd_;
  nid.uID = kTrayIconId;
  nid.uFlags = NIF_INFO;
  nid.szInfoTitle[0] = L'\0';
  nid.szInfo[0] = L'\0';
  ::Shell_NotifyIconW(NIM_MODIFY, &nid);
}

// static
bool DesktopBridge::IsAllowedUrl(const std::wstring& url) {
  if (url.empty() || url.size() > kMaxUrlLength) {
    return false;
  }
  for (size_t i = 0; i < url.size(); ++i) {
    wchar_t ch = url[i];
    if (ch <= 0x20 || ch == 0x7F || ch == L'"' || ch == L'\'' || ch == L'`' ||
        ch == L'<' || ch == L'>' || ch == L'|' || ch == L'\\') {
      return false;
    }
    if (ch == L'%' && i + 2 < url.size()) {
      std::wstring hex = ToLowerAscii(url.substr(i + 1, 2));
      if (hex == L"00" || hex == L"0a" || hex == L"0d" || hex == L"22" ||
          hex == L"27" || hex == L"3c" || hex == L"3e" || hex == L"5c" ||
          hex == L"60" || hex == L"7c") {
        return false;
      }
    }
  }

  size_t scheme_pos = url.find(L"://");
  if (scheme_pos == std::wstring::npos || scheme_pos == 0) {
    return false;
  }
  std::wstring scheme = ToLowerAscii(url.substr(0, scheme_pos));
  if (scheme != L"http" && scheme != L"https") {
    return false;
  }

  size_t authority_start = scheme_pos + 3;
  size_t path_start = url.find_first_of(L"/?#", authority_start);
  std::wstring authority = (path_start == std::wstring::npos)
                               ? url.substr(authority_start)
                               : url.substr(authority_start,
                                            path_start - authority_start);
  if (authority.empty()) {
    return false;
  }
  // Reject userinfo (`user:pass@host`) to prevent spoofing and credential leaks.
  if (authority.find(L'@') != std::wstring::npos) {
    return false;
  }

  std::wstring host;
  std::wstring port_str;
  if (authority.front() == L'[') {
    size_t close_bracket = authority.find(L']');
    if (close_bracket == std::wstring::npos) {
      return false;
    }
    host = ToLowerAscii(authority.substr(0, close_bracket + 1));
    if (close_bracket + 1 < authority.size()) {
      if (authority[close_bracket + 1] != L':') {
        return false;
      }
      port_str = authority.substr(close_bracket + 2);
    }
  } else {
    size_t colon = authority.find(L':');
    if (colon != std::wstring::npos) {
      host = ToLowerAscii(authority.substr(0, colon));
      port_str = authority.substr(colon + 1);
    } else {
      host = ToLowerAscii(authority);
    }
  }

  if (host.empty()) {
    return false;
  }
  if (!port_str.empty()) {
    if (port_str.size() > 5) {
      return false;
    }
    int port_val = 0;
    for (wchar_t ch : port_str) {
      if (ch < L'0' || ch > L'9') {
        return false;
      }
      port_val = port_val * 10 + (ch - L'0');
    }
    if (port_val < 1 || port_val > 65535) {
      return false;
    }
  }

  std::wstring path_and_rest =
      (path_start == std::wstring::npos) ? L"" : url.substr(path_start);
  std::wstring path_only = path_and_rest;
  size_t query_or_frag = path_only.find_first_of(L"?#");
  if (query_or_frag != std::wstring::npos) {
    path_only = path_only.substr(0, query_or_frag);
  }

  if (scheme == L"http") {
    return host == L"127.0.0.1" || host == L"localhost" || host == L"[::1]";
  }

  // scheme == "https"
  if (host == L"alldayrec.suyiiyii.top") {
    return true;
  }
  if (host == L"suyiiyii.github.io") {
    return path_only == L"/alldayrec" ||
           StartsWithCaseInsensitive(path_only, L"/alldayrec/");
  }
  if (host == L"github.com") {
    return path_only == L"/suyiiyii/alldayrec" ||
           StartsWithCaseInsensitive(path_only, L"/suyiiyii/alldayrec/");
  }
  return false;
}

bool DesktopBridge::OpenUrl(const std::wstring& url) {
  if (!IsAllowedUrl(url)) {
    return false;
  }
  HINSTANCE res = ::ShellExecuteW(hwnd_, L"open", url.c_str(), nullptr,
                                  nullptr, SW_SHOWNORMAL);
  return reinterpret_cast<INT_PTR>(res) > 32;
}

bool DesktopBridge::RevealPath(const std::wstring& path) {
  if (path.empty()) {
    return false;
  }
  for (wchar_t ch : path) {
    if (ch < 0x20 || ch == 0x7F || ch == L'"') {
      return false;
    }
  }
  DWORD attrs = ::GetFileAttributesW(path.c_str());
  if (attrs == INVALID_FILE_ATTRIBUTES) {
    return false;
  }
  if ((attrs & FILE_ATTRIBUTE_DIRECTORY) != 0) {
    HINSTANCE res = ::ShellExecuteW(hwnd_, L"open", path.c_str(), nullptr,
                                    nullptr, SW_SHOWNORMAL);
    return reinterpret_cast<INT_PTR>(res) > 32;
  }

  PIDLIST_ABSOLUTE pidl = ::ILCreateFromPathW(path.c_str());
  if (pidl == nullptr) {
    return false;
  }
  HRESULT hr = ::SHOpenFolderAndSelectItems(pidl, 0, nullptr, 0);
  ::ILFree(pidl);
  return SUCCEEDED(hr);
}

bool DesktopBridge::EnsureServerJobObject() {
  if (server_job_ != nullptr) {
    return true;
  }
  HANDLE job = ::CreateJobObjectW(nullptr, nullptr);
  if (job == nullptr) {
    return false;
  }
  JOBOBJECT_EXTENDED_LIMIT_INFORMATION info{};
  info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
  if (!::SetInformationJobObject(job, JobObjectExtendedLimitInformation, &info,
                                 sizeof(info))) {
    ::CloseHandle(job);
    return false;
  }
  server_job_ = job;
  return true;
}

void DesktopBridge::CloseServerJobObject() {
  if (server_job_ != nullptr) {
    ::CloseHandle(server_job_);
    server_job_ = nullptr;
  }
}

void DesktopBridge::ClearManagedProcessTracking() {
  if (managed_server_handle_ != nullptr) {
    ::CloseHandle(managed_server_handle_);
    managed_server_handle_ = nullptr;
  }
  managed_server_pid_ = 0;
  managed_server_creation_time_ = FILETIME{};
  managed_server_image_path_.clear();
}

bool DesktopBridge::IsTrackedProcessAlive() const {
  if (managed_server_handle_ == nullptr) {
    return false;
  }
  DWORD exit_code = 0;
  return ::GetExitCodeProcess(managed_server_handle_, &exit_code) != FALSE &&
         exit_code == STILL_ACTIVE;
}

bool DesktopBridge::IsSameManagedProcess(DWORD pid) const {
  if (pid == 0 || pid != managed_server_pid_ ||
      managed_server_handle_ == nullptr) {
    return false;
  }
  if (!IsTrackedProcessAlive()) {
    return false;
  }
  HANDLE probe =
      ::OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
  if (probe == nullptr) {
    return false;
  }
  FILETIME ct{};
  std::wstring img;
  bool ok = QueryProcessIdentity(probe, &ct, &img) &&
            SameFileTime(ct, managed_server_creation_time_) &&
            ToLowerAscii(img) == ToLowerAscii(managed_server_image_path_);
  ::CloseHandle(probe);
  return ok;
}

bool DesktopBridge::AssignProcessToJob(DWORD pid) {
  if (pid == 0) {
    return false;
  }
  // Ensure a fresh Job Object if the previous tracked process already exited.
  if (managed_server_handle_ != nullptr && !IsTrackedProcessAlive()) {
    CloseServerJobObject();
    ClearManagedProcessTracking();
  }
  if (!EnsureServerJobObject()) {
    return false;
  }
  HANDLE proc = ::OpenProcess(
      PROCESS_SET_QUOTA | PROCESS_TERMINATE |
          PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE,
      FALSE, pid);
  if (proc == nullptr) {
    return false;
  }

  DWORD exit_code = 0;
  FILETIME creation_time{};
  std::wstring image_path;
  bool still_running =
      ::GetExitCodeProcess(proc, &exit_code) != FALSE &&
      exit_code == STILL_ACTIVE;
  if (!still_running ||
      !QueryProcessIdentity(proc, &creation_time, &image_path)) {
    ::CloseHandle(proc);
    return false;
  }

  if (::AssignProcessToJobObject(server_job_, proc) == FALSE) {
    ::CloseHandle(proc);
    return false;
  }

  ClearManagedProcessTracking();
  managed_server_pid_ = pid;
  managed_server_handle_ = proc;  // Retain verified OS handle to defeat PID reuse.
  managed_server_creation_time_ = creation_time;
  managed_server_image_path_ = std::move(image_path);
  return true;
}

bool DesktopBridge::IsProcessAlive(DWORD pid) const {
  if (pid == 0) {
    return false;
  }
  if (pid == managed_server_pid_ && managed_server_handle_ != nullptr) {
    return IsTrackedProcessAlive();
  }
  HANDLE proc =
      ::OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
  if (proc == nullptr) {
    return false;
  }
  DWORD exit_code = 0;
  bool alive =
      ::GetExitCodeProcess(proc, &exit_code) != FALSE &&
      exit_code == STILL_ACTIVE;
  ::CloseHandle(proc);
  return alive;
}

bool DesktopBridge::TerminateProcessTree(DWORD pid, bool force) {
  if (pid == 0 || pid != managed_server_pid_) {
    return false;
  }
  if (!force) {
    if (!IsSameManagedProcess(pid)) {
      return false;
    }
    CloseWindowEnumContext ctx{};
    ctx.target_pid = pid;
    ::EnumWindows(CloseWindowsForPidProc, reinterpret_cast<LPARAM>(&ctx));
    return ctx.signaled_count > 0;
  }

  // Already exited: clean up Job Object and tracking without touching any reused PID.
  if (managed_server_handle_ != nullptr && !IsTrackedProcessAlive()) {
    CloseServerJobObject();
    ClearManagedProcessTracking();
    EnsureServerJobObject();
    return true;
  }

  // Strictly terminate ONLY our held Job Object; never scan/kill arbitrary PIDs.
  if (server_job_ == nullptr) {
    return false;
  }
  if (::TerminateJobObject(server_job_, 0) == FALSE) {
    return false;
  }

  bool exited = true;
  if (managed_server_handle_ != nullptr) {
    DWORD wait_res = ::WaitForSingleObject(managed_server_handle_, 2000);
    exited = (wait_res == WAIT_OBJECT_0) || !IsTrackedProcessAlive();
  }

  if (exited) {
    CloseServerJobObject();
    ClearManagedProcessTracking();
    EnsureServerJobObject();
  }
  return exited;
}

flutter::EncodableMap DesktopBridge::BuildRuntimeInfo() const {
  std::wstring exe_dir = GetExecutableDirectory();
  std::wstring ffmpeg_path = exe_dir.empty() ? L"" : exe_dir + L"\\bin\\ffmpeg.exe";

  std::wstring bundled_python =
      exe_dir.empty() ? L"" : exe_dir + L"\\server\\python\\python.exe";
  std::wstring bundled_exe =
      exe_dir.empty() ? L"" : exe_dir + L"\\server\\alldayrec.exe";
  std::wstring server_path =
      (!bundled_python.empty() && FileExists(bundled_python)) ? bundled_python
                                                              : bundled_exe;

  flutter::EncodableMap info;
  info[flutter::EncodableValue("platform")] =
      flutter::EncodableValue("windows");
  info[flutter::EncodableValue("osVersion")] =
      flutter::EncodableValue(GetWindowsVersionString());
  info[flutter::EncodableValue("bundlePath")] =
      flutter::EncodableValue(Utf8FromUtf16(exe_dir.c_str()));
  info[flutter::EncodableValue("bundledFfmpegPath")] =
      flutter::EncodableValue(Utf8FromUtf16(ffmpeg_path.c_str()));
  info[flutter::EncodableValue("bundledServerPath")] =
      flutter::EncodableValue(Utf8FromUtf16(server_path.c_str()));
  info[flutter::EncodableValue("defaultDataDir")] =
      flutter::EncodableValue(Utf8FromUtf16(GetDefaultDataDir().c_str()));
  return info;
}

// static
std::wstring DesktopBridge::GetExecutablePath() {
  std::wstring buf(MAX_PATH, L'\0');
  while (true) {
    DWORD copied = ::GetModuleFileNameW(
        nullptr, buf.data(), static_cast<DWORD>(buf.size()));
    if (copied == 0) {
      return L"";
    }
    if (copied < buf.size() - 1) {
      buf.resize(copied);
      return buf;
    }
    if (buf.size() >= 32768) {
      return L"";
    }
    buf.resize(buf.size() * 2);
  }
}

// static
std::wstring DesktopBridge::GetExecutableDirectory() {
  std::wstring full = GetExecutablePath();
  size_t pos = full.find_last_of(L"\\/");
  if (pos == std::wstring::npos) {
    return L"";
  }
  return full.substr(0, pos);
}

// static
std::wstring DesktopBridge::GetDefaultDataDir() {
  PWSTR local_app_data = nullptr;
  if (SUCCEEDED(::SHGetKnownFolderPath(FOLDERID_LocalAppData, 0, nullptr,
                                       &local_app_data)) &&
      local_app_data != nullptr) {
    std::wstring result(local_app_data);
    ::CoTaskMemFree(local_app_data);
    return result + L"\\AllDayRec";
  }
  if (local_app_data != nullptr) {
    ::CoTaskMemFree(local_app_data);
  }
  return L".\\AllDayRec";
}

// static
std::string DesktopBridge::GetWindowsVersionString() {
  auto read_reg_str = [](const wchar_t* value_name) -> std::wstring {
    DWORD byte_size = 0;
    LSTATUS st = ::RegGetValueW(
        HKEY_LOCAL_MACHINE, L"SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion",
        value_name, RRF_RT_REG_SZ, nullptr, nullptr, &byte_size);
    if (st != ERROR_SUCCESS || byte_size <= sizeof(wchar_t)) {
      return L"";
    }
    std::wstring out(byte_size / sizeof(wchar_t), L'\0');
    st = ::RegGetValueW(
        HKEY_LOCAL_MACHINE, L"SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion",
        value_name, RRF_RT_REG_SZ, nullptr, out.data(), &byte_size);
    if (st != ERROR_SUCCESS) {
      return L"";
    }
    while (!out.empty() && out.back() == L'\0') {
      out.pop_back();
    }
    return out;
  };

  std::wstring product = read_reg_str(L"ProductName");
  std::wstring build = read_reg_str(L"CurrentBuildNumber");
  if (product.empty()) {
    return "Windows";
  }
  std::wstring full = product;
  if (!build.empty()) {
    full += L" (Build " + build + L")";
  }
  return Utf8FromUtf16(full.c_str());
}
