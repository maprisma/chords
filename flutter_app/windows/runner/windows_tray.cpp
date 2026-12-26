#include "windows_tray.h"

#include <flutter/standard_method_codec.h>
#include <shellapi.h>

#include <algorithm>
#include <cstring>
#include <cwctype>
#include <vector>

namespace {

constexpr UINT kTrayIconId = 1;
constexpr UINT kTrayCallbackMsg = WM_APP + 0x510;
constexpr UINT kMenuOpenId = 1001;
constexpr UINT kMenuQuitId = 1002;
constexpr ULONG_PTR kArgsCopyDataId = 0x4D524152;
constexpr DWORD kMaxCopyDataBytes = 262144;
constexpr int IDI_APP_ICON_FALLBACK = 101;
constexpr const wchar_t kRunSubkey[] =
    L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
constexpr const wchar_t kStartupApprovedRunSubkey[] =
    L"Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\StartupApproved\\Run";
constexpr const wchar_t kStateRootSubkey[] = L"Software\\Maprisma";

// Process-lifetime handles so Win32Window::Create()'s internal Destroy() pass
// never drops the single-instance lock before the app exits.
struct InstanceHandles {
  HANDLE mutex = nullptr;
  HANDLE show_event = nullptr;
  ~InstanceHandles() {
    if (show_event) ::CloseHandle(show_event);
    if (mutex) ::CloseHandle(mutex);
  }
};

InstanceHandles g_instance;

std::wstring BuildShowEventName(const std::wstring& app_id) {
  return L"Local\\Maprisma.Show." + app_id;
}

std::wstring BuildWindowPropName(const std::wstring& app_id) {
  return L"Maprisma.AppId." + app_id;
}

std::wstring ToLower(std::wstring s) {
  std::transform(s.begin(), s.end(), s.begin(), [](wchar_t c) {
    return static_cast<wchar_t>(std::towlower(c));
  });
  return s;
}

std::wstring NormalizeWinPath(const std::wstring& raw) {
  if (raw.empty()) return L"";
  std::vector<wchar_t> buf(32768, L'\0');
  DWORD len = ::GetFullPathNameW(raw.c_str(), static_cast<DWORD>(buf.size()),
                                 buf.data(), nullptr);
  std::wstring resolved = (len > 0 && len < buf.size())
                              ? std::wstring(buf.data(), len)
                              : raw;
  if (resolved.rfind(L"\\\\?\\UNC\\", 0) == 0) {
    resolved = L"\\\\" + resolved.substr(8);
  } else if (resolved.rfind(L"\\\\?\\", 0) == 0) {
    resolved = resolved.substr(4);
  }
  return ToLower(std::move(resolved));
}

std::wstring CurrentExePath() {
  std::vector<wchar_t> buf(32768, L'\0');
  DWORD len = ::GetModuleFileNameW(nullptr, buf.data(),
                                   static_cast<DWORD>(buf.size()));
  if (len == 0 || len >= buf.size()) return L"";
  return std::wstring(buf.data(), len);
}

std::wstring ProcessExePath(DWORD pid) {
  HANDLE proc =
      ::OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
  if (!proc) return L"";
  std::vector<wchar_t> buf(32768, L'\0');
  DWORD size = static_cast<DWORD>(buf.size());
  BOOL ok = ::QueryFullProcessImageNameW(proc, 0, buf.data(), &size);
  ::CloseHandle(proc);
  if (!ok || size == 0) return L"";
  return std::wstring(buf.data(), size);
}

std::string WideToUtf8(const std::wstring& wide) {
  if (wide.empty()) return "";
  int len = ::WideCharToMultiByte(CP_UTF8, 0, wide.c_str(),
                                  static_cast<int>(wide.size()), nullptr, 0,
                                  nullptr, nullptr);
  if (len <= 0) return "";
  std::string utf8(static_cast<size_t>(len), '\0');
  ::WideCharToMultiByte(CP_UTF8, 0, wide.c_str(),
                        static_cast<int>(wide.size()), &utf8[0], len, nullptr,
                        nullptr);
  return utf8;
}

std::vector<std::string> CollectForwardArgs() {
  int argc = 0;
  LPWSTR* argv = ::CommandLineToArgvW(::GetCommandLineW(), &argc);
  std::vector<std::string> args;
  if (!argv) return args;
  for (int i = 1; i < argc; ++i) {
    std::wstring w(argv[i]);
    if (w == L"--tray") continue;
    args.push_back(WideToUtf8(w));
  }
  ::LocalFree(argv);
  return args;
}

bool IsSilentCommand(const std::wstring& app_id,
                     const std::vector<std::string>& args,
                     bool start_in_tray) {
  if (start_in_tray && args.empty()) return true;
  if (app_id == L"radio" && args.size() == 2 && args[0] == "--control") {
    return true;
  }
  if (app_id == L"mail" && args.size() == 1 && args[0] == "--check") {
    return true;
  }
  return false;
}

std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) return L"";
  int len = ::MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(),
                                  static_cast<int>(utf8.size()), nullptr, 0);
  if (len <= 0) return L"";
  std::wstring wide(static_cast<size_t>(len), L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(),
                        static_cast<int>(utf8.size()), &wide[0], len);
  return wide;
}

bool IsDarkMode() {
  DWORD value = 1;
  DWORD size = sizeof(value);
  LONG rc = ::RegGetValueW(
      HKEY_CURRENT_USER,
      L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
      L"AppsUseLightTheme", RRF_RT_REG_DWORD, nullptr, &value, &size);
  if (rc != ERROR_SUCCESS) return false;
  return value == 0;
}

void ApplyMenuTheme(bool dark) {
  HMODULE uxtheme = ::LoadLibraryExW(L"uxtheme.dll", nullptr,
                                     LOAD_LIBRARY_SEARCH_SYSTEM32);
  if (!uxtheme) return;
  using SetPreferredAppModeFn = int(WINAPI*)(int);
  using FlushMenuThemesFn = void(WINAPI*)();
  auto set_mode = reinterpret_cast<SetPreferredAppModeFn>(
      ::GetProcAddress(uxtheme, MAKEINTRESOURCEA(135)));
  auto flush = reinterpret_cast<FlushMenuThemesFn>(
      ::GetProcAddress(uxtheme, MAKEINTRESOURCEA(136)));
  // 2 = ForceDark, 3 = ForceLight
  if (set_mode) set_mode(dark ? 2 : 3);
  if (flush) flush();
  ::FreeLibrary(uxtheme);
}

bool IsGermanUi() {
  LANGID lang = ::GetUserDefaultUILanguage();
  return PRIMARYLANGID(lang) == LANG_GERMAN;
}

struct EnumContext {
  std::wstring target_exe;
  std::wstring prop_name;
  DWORD self_pid = 0;
  DWORD found_pid = 0;
  HWND found = nullptr;
};

BOOL CALLBACK FindAppWindowProc(HWND hwnd, LPARAM lparam) {
  auto* ctx = reinterpret_cast<EnumContext*>(lparam);
  if (!ctx) return TRUE;
  DWORD pid = 0;
  ::GetWindowThreadProcessId(hwnd, &pid);
  if (pid == 0 || pid == ctx->self_pid) return TRUE;
  if (::GetWindow(hwnd, GW_OWNER) != nullptr) return TRUE;
  wchar_t cls[128] = {};
  if (::GetClassNameW(hwnd, cls, 128) == 0) return TRUE;
  if (std::wstring(cls) != L"FLUTTER_RUNNER_WIN32_WINDOW") return TRUE;
  if (!ctx->prop_name.empty() &&
      ::GetPropW(hwnd, ctx->prop_name.c_str()) != nullptr) {
    ctx->found = hwnd;
    ctx->found_pid = pid;
    return FALSE;
  }
  const std::wstring exe = NormalizeWinPath(ProcessExePath(pid));
  if (!exe.empty() && !ctx->target_exe.empty() && exe == ctx->target_exe) {
    ctx->found = hwnd;
    ctx->found_pid = pid;
    return FALSE;
  }
  return TRUE;
}

std::wstring BuildRestoreMessageName(const std::wstring& app_id) {
  return L"Maprisma.Restore." + app_id;
}

}  // namespace

WindowsTrayHost::WindowsTrayHost() = default;

WindowsTrayHost::~WindowsTrayHost() { Shutdown(); }

bool WindowsTrayHost::HasTrayArg() {
  int argc = 0;
  LPWSTR* argv = ::CommandLineToArgvW(::GetCommandLineW(), &argc);
  if (!argv) return false;
  bool found = false;
  for (int i = 1; i < argc; ++i) {
    if (std::wstring(argv[i]) == L"--tray") {
      found = true;
      break;
    }
  }
  ::LocalFree(argv);
  return found;
}

bool WindowsTrayHost::ActivateExistingInstance(const std::wstring& app_id,
                                               bool start_in_tray) {
  if (app_id.empty()) return false;
  HANDLE show_evt = ::CreateEventW(nullptr, FALSE, FALSE,
                                   BuildShowEventName(app_id).c_str());
  const std::wstring mutex_name = L"Local\\Maprisma.WinApp." + app_id;
  HANDLE mutex = ::CreateMutexW(nullptr, FALSE, mutex_name.c_str());
  if (!mutex) {
    if (show_evt) ::CloseHandle(show_evt);
    return false;
  }
  if (::GetLastError() != ERROR_ALREADY_EXISTS) {
    g_instance.mutex = mutex;
    g_instance.show_event = show_evt;
    return false;
  }
  ::CloseHandle(mutex);

  const std::vector<std::string> forward_args = CollectForwardArgs();
  const bool silent = IsSilentCommand(app_id, forward_args, start_in_tray);

  if (start_in_tray && forward_args.empty()) {
    if (show_evt) ::CloseHandle(show_evt);
    return true;
  }

  if (show_evt) {
    if (!silent) ::SetEvent(show_evt);
    ::CloseHandle(show_evt);
  }

  EnumContext ctx;
  ctx.target_exe = NormalizeWinPath(CurrentExePath());
  ctx.prop_name = BuildWindowPropName(app_id);
  ctx.self_pid = ::GetCurrentProcessId();
  ::EnumWindows(FindAppWindowProc, reinterpret_cast<LPARAM>(&ctx));
  for (int i = 0; i < 40 && !ctx.found; ++i) {
    ::Sleep(50);
    ::EnumWindows(FindAppWindowProc, reinterpret_cast<LPARAM>(&ctx));
  }
  if (ctx.found) {
    if (!silent && ctx.found_pid != 0) {
      ::AllowSetForegroundWindow(ctx.found_pid);
    }
    if (!forward_args.empty()) {
      std::string payload;
      bool fit = true;
      for (const auto& a : forward_args) {
        if (payload.size() + a.size() + 1 > kMaxCopyDataBytes) {
          fit = false;
          break;
        }
        payload.append(a);
        payload.push_back('\0');
      }
      bool delivered = false;
      if (fit && !payload.empty()) {
        COPYDATASTRUCT cds{};
        cds.dwData = kArgsCopyDataId;
        cds.cbData = static_cast<DWORD>(payload.size());
        cds.lpData = const_cast<char*>(payload.data());
        DWORD_PTR result = 0;
        LRESULT sent = ::SendMessageTimeoutW(ctx.found, WM_COPYDATA, 0,
                                             reinterpret_cast<LPARAM>(&cds),
                                             SMTO_ABORTIFHUNG, 2000, &result);
        delivered = (sent != 0 && result == TRUE);
      }
      if (!delivered && !silent) {
        const UINT restore_msg =
            ::RegisterWindowMessageW(BuildRestoreMessageName(app_id).c_str());
        DWORD_PTR result = 0;
        ::SendMessageTimeoutW(ctx.found, restore_msg, 0, 0, SMTO_ABORTIFHUNG,
                              1000, &result);
      }
    } else if (!silent) {
      const UINT restore_msg =
          ::RegisterWindowMessageW(BuildRestoreMessageName(app_id).c_str());
      DWORD_PTR result = 0;
      ::SendMessageTimeoutW(ctx.found, restore_msg, 0, 0, SMTO_ABORTIFHUNG,
                            1000, &result);
    }
  }
  return true;
}

void WindowsTrayHost::Initialize(flutter::BinaryMessenger* messenger,
                                 HWND hwnd,
                                 WindowsTrayConfig config,
                                 std::function<void()> on_quit_requested) {
  config_ = std::move(config);
  hwnd_ = hwnd;
  on_quit_requested_ = std::move(on_quit_requested);
  if (hwnd_ && !config_.app_id.empty()) {
    ::SetPropW(hwnd_, BuildWindowPropName(config_.app_id).c_str(),
               reinterpret_cast<HANDLE>(1));
  }
  start_hidden_ = HasTrayArg();
  if (g_instance.show_event &&
      ::WaitForSingleObject(g_instance.show_event, 0) == WAIT_OBJECT_0) {
    start_hidden_ = false;
  }
  taskbar_created_msg_ = ::RegisterWindowMessageW(L"TaskbarCreated");
  restore_msg_ =
      ::RegisterWindowMessageW(BuildRestoreMessageName(config_.app_id).c_str());
  quit_msg_ = ::RegisterWindowMessageW(
      (L"Maprisma.Tray.Quit." + config_.app_id).c_str());

  const bool de = IsGermanUi();
  open_label_ = (de ? L"\u00D6ffnen \u2013 " : L"Open ") + config_.app_title;
  quit_label_ = de ? L"Beenden" : L"Quit";

  tray_enabled_ = ReadPersistedTrayEnabled() || ReadAutostartEnabled();
  if (start_hidden_ && !tray_enabled_) {
    tray_enabled_ = true;
    WritePersistedTrayEnabled(true);
  }
  if (tray_enabled_) {
    EnsureTrayIcon();
  }

  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, "maprisma/tray",
      &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        const auto& method = call.method_name();
        const auto* args = call.arguments();
        if (method == "getState") {
          result->Success(flutter::EncodableValue(CurrentStateMap()));
        } else if (method == "setTrayEnabled") {
          bool enabled = false;
          if (args && std::holds_alternative<bool>(*args)) {
            enabled = std::get<bool>(*args);
          }
          if (enabled) {
            const bool prev_tray = tray_enabled_;
            if (!EnsureTrayIcon()) {
              result->Error("tray_error", "Could not create tray icon.");
              return;
            }
            if (!WritePersistedTrayEnabled(true)) {
              if (!prev_tray) RemoveTrayIcon();
              result->Error("registry_error",
                            "Could not persist tray setting.");
              return;
            }
            tray_enabled_ = true;
          } else {
            const bool prev_persisted = ReadPersistedTrayEnabled();
            if (!WritePersistedTrayEnabled(false)) {
              result->Error("registry_error",
                            "Could not persist tray setting.");
              return;
            }
            if (!WriteAutostartEnabled(false)) {
              WritePersistedTrayEnabled(prev_persisted);
              result->Error("registry_error",
                            "Could not disable autostart setting.");
              return;
            }
            tray_enabled_ = false;
            RemoveTrayIcon();
          }
          result->Success(flutter::EncodableValue(CurrentStateMap()));
        } else if (method == "setAutostartEnabled") {
          bool enabled = false;
          if (args && std::holds_alternative<bool>(*args)) {
            enabled = std::get<bool>(*args);
          }
          if (enabled) {
            const bool prev_tray = tray_enabled_;
            if (!EnsureTrayIcon()) {
              result->Error("tray_error", "Could not create tray icon.");
              return;
            }
            if (!WriteAutostartEnabled(true)) {
              if (!prev_tray) RemoveTrayIcon();
              result->Error("registry_error",
                            "Could not enable autostart setting.");
              return;
            }
            if (!WritePersistedTrayEnabled(true)) {
              WriteAutostartEnabled(false);
              if (!prev_tray) RemoveTrayIcon();
              result->Error("registry_error",
                            "Could not persist tray setting.");
              return;
            }
            tray_enabled_ = true;
          } else {
            if (!WriteAutostartEnabled(false)) {
              result->Error("registry_error",
                            "Could not disable autostart setting.");
              return;
            }
          }
          result->Success(flutter::EncodableValue(CurrentStateMap()));
        } else if (method == "setLabels") {
          if (args && std::holds_alternative<flutter::EncodableMap>(*args)) {
            const auto& m = std::get<flutter::EncodableMap>(*args);
            auto open_it = m.find(flutter::EncodableValue("open"));
            if (open_it != m.end() &&
                std::holds_alternative<std::string>(open_it->second)) {
              auto w = Utf8ToWide(std::get<std::string>(open_it->second));
              if (!w.empty()) open_label_ = w;
            }
            auto quit_it = m.find(flutter::EncodableValue("quit"));
            if (quit_it != m.end() &&
                std::holds_alternative<std::string>(quit_it->second)) {
              auto w = Utf8ToWide(std::get<std::string>(quit_it->second));
              if (!w.empty()) quit_label_ = w;
            }
          }
          result->Success();
        } else if (method == "show") {
          ShowWindowFromTray();
          result->Success();
        } else if (method == "hide") {
          HideWindowToTray();
          result->Success();
        } else if (method == "quit") {
          RequestQuit();
          result->Success();
        } else if (method == "shouldHideOnClose") {
          const bool hide = ShouldHideOnClose();
          if (force_quit_) force_quit_ = false;
          result->Success(flutter::EncodableValue(hide));
        } else {
          result->NotImplemented();
        }
      });
}

void WindowsTrayHost::SetOpenArgsHandler(
    std::function<void(const std::vector<std::string>&)> on_open_args) {
  on_open_args_ = std::move(on_open_args);
}

void WindowsTrayHost::Shutdown() {
  if (channel_) {
    channel_->SetMethodCallHandler(nullptr);
    channel_.reset();
  }
  RemoveTrayIcon();
  if (hwnd_ && !config_.app_id.empty()) {
    ::RemovePropW(hwnd_, BuildWindowPropName(config_.app_id).c_str());
  }
  hwnd_ = nullptr;
}

void WindowsTrayHost::RequestQuit() {
  force_quit_ = true;
  if (on_quit_requested_) {
    on_quit_requested_();
  } else if (hwnd_) {
    ::PostMessageW(hwnd_, WM_CLOSE, 0, 0);
  }
}

void WindowsTrayHost::ShowWindowFromTray() {
  if (!hwnd_) return;
  ::ShowWindow(hwnd_, ::IsIconic(hwnd_) ? SW_RESTORE : SW_SHOW);
  ::SetForegroundWindow(hwnd_);
}

void WindowsTrayHost::HideWindowToTray() {
  if (!hwnd_ || !tray_enabled_ || !icon_added_) return;
  ::ShowWindow(hwnd_, SW_HIDE);
}

std::optional<LRESULT> WindowsTrayHost::HandleMessage(HWND hwnd,
                                                      UINT message,
                                                      WPARAM wparam,
                                                      LPARAM lparam) {
  if (restore_msg_ != 0 && message == restore_msg_) {
    ShowWindowFromTray();
    return 0;
  }
  if (quit_msg_ != 0 && message == quit_msg_) {
    RequestQuit();
    return 1;
  }
  if (message == WM_COPYDATA) {
    const auto* data = reinterpret_cast<const COPYDATASTRUCT*>(lparam);
    if (data && data->dwData == kArgsCopyDataId && data->lpData &&
        data->cbData > 0 && data->cbData <= kMaxCopyDataBytes) {
      const char* ptr = static_cast<const char*>(data->lpData);
      const char* end = ptr + data->cbData;
      std::vector<std::string> args;
      while (ptr < end) {
        const char* nul =
            static_cast<const char*>(std::memchr(ptr, '\0', end - ptr));
        if (!nul) {
          args.emplace_back(ptr, end);
          break;
        }
        args.emplace_back(ptr, nul);
        ptr = nul + 1;
      }
      if (!IsSilentCommand(config_.app_id, args, false)) {
        ShowWindowFromTray();
      }
      if (!args.empty()) {
        if (on_open_args_) {
          on_open_args_(args);
        } else if (channel_) {
          flutter::EncodableList list;
          for (const auto& a : args) {
            list.emplace_back(a);
          }
          channel_->InvokeMethod(
              "open", std::make_unique<flutter::EncodableValue>(std::move(list)));
        }
      }
      return TRUE;
    }
  }
  if (taskbar_created_msg_ != 0 && message == taskbar_created_msg_) {
    icon_added_ = false;
    if (tray_enabled_) {
      EnsureTrayIcon();
      if (!icon_added_) {
        ShowWindowFromTray();
      }
    }
    return 0;
  }
  if (message == kTrayCallbackMsg) {
    const UINT evt = LOWORD(static_cast<DWORD>(lparam));
    if (evt == WM_LBUTTONUP || evt == WM_LBUTTONDBLCLK) {
      ShowWindowFromTray();
      return 0;
    }
    if (evt == WM_RBUTTONUP || evt == WM_CONTEXTMENU) {
      ShowContextMenu(hwnd);
      return 0;
    }
    return 0;
  }
  if (message == WM_CLOSE && config_.handle_wm_close && ShouldHideOnClose()) {
    HideWindowToTray();
    return 0;
  }
  return std::nullopt;
}

bool WindowsTrayHost::EnsureTrayIcon() {
  if (icon_added_) return true;
  if (!hwnd_) return false;
  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(NOTIFYICONDATAW);
  nid.hWnd = hwnd_;
  nid.uID = kTrayIconId;
  nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
  nid.uCallbackMessage = kTrayCallbackMsg;
  HICON loaded = static_cast<HICON>(::LoadImageW(
      ::GetModuleHandleW(nullptr), MAKEINTRESOURCEW(IDI_APP_ICON_FALLBACK),
      IMAGE_ICON, ::GetSystemMetrics(SM_CXSMICON),
      ::GetSystemMetrics(SM_CYSMICON), LR_DEFAULTCOLOR));
  const bool owns_icon = (loaded != nullptr);
  nid.hIcon = owns_icon ? loaded : ::LoadIconW(nullptr, IDI_APPLICATION);
  const size_t max_chars = (sizeof(nid.szTip) / sizeof(wchar_t)) - 1;
  const std::wstring tip = config_.app_title.substr(0, max_chars);
  wcsncpy_s(nid.szTip, tip.c_str(), _TRUNCATE);

  if (::Shell_NotifyIconW(NIM_ADD, &nid)) {
    icon_added_ = true;
  }
  if (owns_icon) {
    ::DestroyIcon(loaded);
  }
  return icon_added_;
}

void WindowsTrayHost::RemoveTrayIcon() {
  if (!hwnd_ || !icon_added_) return;
  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(NOTIFYICONDATAW);
  nid.hWnd = hwnd_;
  nid.uID = kTrayIconId;
  ::Shell_NotifyIconW(NIM_DELETE, &nid);
  icon_added_ = false;
}

void WindowsTrayHost::ShowContextMenu(HWND hwnd) {
  ApplyMenuTheme(IsDarkMode());
  HMENU menu = ::CreatePopupMenu();
  if (!menu) return;
  ::AppendMenuW(menu, MF_STRING, kMenuOpenId, open_label_.c_str());
  ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  ::AppendMenuW(menu, MF_STRING, kMenuQuitId, quit_label_.c_str());

  POINT pt{};
  ::GetCursorPos(&pt);
  ::SetForegroundWindow(hwnd);
  const BOOL cmd = ::TrackPopupMenuEx(
      menu, TPM_RIGHTBUTTON | TPM_BOTTOMALIGN | TPM_RETURNCMD | TPM_NONOTIFY,
      pt.x, pt.y, hwnd, nullptr);
  ::PostMessageW(hwnd, WM_NULL, 0, 0);
  ::DestroyMenu(menu);
  if (cmd == static_cast<BOOL>(kMenuOpenId)) {
    ShowWindowFromTray();
  } else if (cmd == static_cast<BOOL>(kMenuQuitId)) {
    RequestQuit();
  }
}

bool WindowsTrayHost::ReadPersistedTrayEnabled() const {
  const std::wstring subkey =
      std::wstring(kStateRootSubkey) + L"\\" + config_.app_id;
  DWORD value = 0;
  DWORD size = sizeof(value);
  LONG rc = ::RegGetValueW(HKEY_CURRENT_USER, subkey.c_str(), L"TrayIcon",
                           RRF_RT_REG_DWORD, nullptr, &value, &size);
  if (rc == ERROR_FILE_NOT_FOUND || rc == ERROR_PATH_NOT_FOUND) {
    return true;
  }
  return rc == ERROR_SUCCESS && value != 0;
}

bool WindowsTrayHost::WritePersistedTrayEnabled(bool enabled) const {
  const std::wstring subkey =
      std::wstring(kStateRootSubkey) + L"\\" + config_.app_id;
  HKEY key = nullptr;
  if (::RegCreateKeyExW(HKEY_CURRENT_USER, subkey.c_str(), 0, nullptr,
                        REG_OPTION_NON_VOLATILE, KEY_SET_VALUE, nullptr, &key,
                        nullptr) != ERROR_SUCCESS) {
    return false;
  }
  DWORD value = enabled ? 1 : 0;
  LONG rc = ::RegSetValueExW(key, L"TrayIcon", 0, REG_DWORD,
                             reinterpret_cast<const BYTE*>(&value),
                             sizeof(value));
  ::RegCloseKey(key);
  return rc == ERROR_SUCCESS;
}

bool IsStartupApproved(const std::wstring& value_name) {
  BYTE buf[32] = {};
  DWORD size = sizeof(buf);
  DWORD type = 0;
  LONG rc = ::RegGetValueW(HKEY_CURRENT_USER, kStartupApprovedRunSubkey,
                           value_name.c_str(), RRF_RT_REG_BINARY, &type, buf,
                           &size);
  if (rc != ERROR_SUCCESS || size == 0) return true;
  return (buf[0] & 0x01) == 0;
}

bool ClearStartupDisabled(const std::wstring& value_name) {
  if (IsStartupApproved(value_name)) return true;
  HKEY key = nullptr;
  if (::RegOpenKeyExW(HKEY_CURRENT_USER, kStartupApprovedRunSubkey, 0,
                      KEY_SET_VALUE, &key) != ERROR_SUCCESS) {
    return false;
  }
  LONG rc = ::RegDeleteValueW(key, value_name.c_str());
  ::RegCloseKey(key);
  return rc == ERROR_SUCCESS || rc == ERROR_FILE_NOT_FOUND;
}

bool RunEntryOwnedByCurrentExe(const std::wstring& value_name) {
  wchar_t buf[32768] = {};
  DWORD size = sizeof(buf);
  LONG rc = ::RegGetValueW(HKEY_CURRENT_USER, kRunSubkey, value_name.c_str(),
                           RRF_RT_REG_SZ, nullptr, buf, &size);
  if (rc != ERROR_SUCCESS) return false;
  int argc = 0;
  LPWSTR* argv = ::CommandLineToArgvW(buf, &argc);
  if (!argv) return false;
  const std::wstring self = NormalizeWinPath(CurrentExePath());
  bool match = false;
  if (argc >= 2 && !self.empty() && NormalizeWinPath(argv[0]) == self) {
    for (int i = 1; i < argc; ++i) {
      if (std::wstring(argv[i]) == L"--tray") {
        match = true;
        break;
      }
    }
  }
  ::LocalFree(argv);
  return match;
}

bool WindowsTrayHost::ReadAutostartEnabled() const {
  if (!IsStartupApproved(config_.run_value)) return false;
  return RunEntryOwnedByCurrentExe(config_.run_value);
}

bool WindowsTrayHost::WriteAutostartEnabled(bool enabled) const {
  if (!enabled) {
    if (!RunEntryOwnedByCurrentExe(config_.run_value)) {
      return true;
    }
    HKEY write_key = nullptr;
    if (::RegOpenKeyExW(HKEY_CURRENT_USER, kRunSubkey, 0, KEY_SET_VALUE,
                        &write_key) != ERROR_SUCCESS) {
      return false;
    }
    LONG rc = ::RegDeleteValueW(write_key, config_.run_value.c_str());
    ::RegCloseKey(write_key);
    return rc == ERROR_SUCCESS || rc == ERROR_FILE_NOT_FOUND;
  }

  HKEY key = nullptr;
  if (::RegCreateKeyExW(HKEY_CURRENT_USER, kRunSubkey, 0, nullptr,
                        REG_OPTION_NON_VOLATILE, KEY_SET_VALUE, nullptr, &key,
                        nullptr) != ERROR_SUCCESS) {
    return false;
  }
  bool ok = false;
  const std::wstring exe = CurrentExePath();
  if (!exe.empty()) {
    const std::wstring cmd = L"\"" + exe + L"\" --tray";
    if (cmd.size() <= 260) {
      const DWORD bytes =
          static_cast<DWORD>((cmd.size() + 1) * sizeof(wchar_t));
      ok = ::RegSetValueExW(key, config_.run_value.c_str(), 0, REG_SZ,
                            reinterpret_cast<const BYTE*>(cmd.c_str()),
                            bytes) == ERROR_SUCCESS;
      if (ok && !ClearStartupDisabled(config_.run_value)) {
        ::RegDeleteValueW(key, config_.run_value.c_str());
        ok = false;
      }
    }
  }
  ::RegCloseKey(key);
  return ok;
}

flutter::EncodableMap WindowsTrayHost::CurrentStateMap() const {
  return flutter::EncodableMap{
      {flutter::EncodableValue("trayEnabled"),
       flutter::EncodableValue(tray_enabled_)},
      {flutter::EncodableValue("autostartEnabled"),
       flutter::EncodableValue(ReadAutostartEnabled())},
      {flutter::EncodableValue("supported"), flutter::EncodableValue(true)},
  };
}
