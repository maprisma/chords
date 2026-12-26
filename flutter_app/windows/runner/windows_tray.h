#ifndef MAPRISMA_WINDOWS_TRAY_H_
#define MAPRISMA_WINDOWS_TRAY_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>

#include <functional>
#include <memory>
#include <optional>
#include <string>
#include <vector>

struct WindowsTrayConfig {
  std::wstring app_id;
  std::wstring app_title;
  std::wstring run_value;
  bool handle_wm_close = true;
};

class WindowsTrayHost {
 public:
  WindowsTrayHost();
  ~WindowsTrayHost();

  WindowsTrayHost(const WindowsTrayHost&) = delete;
  WindowsTrayHost& operator=(const WindowsTrayHost&) = delete;

  // Returns true if --tray was passed on the process command line.
  static bool HasTrayArg();

  // Enforces single-instance per app_id. Returns true if an existing instance
  // was found (and restored when !start_in_tray) so the caller should exit.
  static bool ActivateExistingInstance(const std::wstring& app_id,
                                       bool start_in_tray);

  void Initialize(flutter::BinaryMessenger* messenger,
                  HWND hwnd,
                  WindowsTrayConfig config,
                  std::function<void()> on_quit_requested);

  void SetOpenArgsHandler(
      std::function<void(const std::vector<std::string>&)> on_open_args);

  void Shutdown();

  bool ShouldStartHidden() const { return start_hidden_ && icon_added_; }
  bool IsTrayEnabled() const { return tray_enabled_; }
  bool ShouldHideOnClose() const {
    return tray_enabled_ && icon_added_ && !force_quit_;
  }
  void ForceQuit() { force_quit_ = true; }
  void ClearForceQuit() { force_quit_ = false; }
  void RequestQuit();
  void ShowWindowFromTray();
  void HideWindowToTray();

  // Returns a handled LRESULT if the message was consumed by tray handling.
  std::optional<LRESULT> HandleMessage(HWND hwnd,
                                       UINT message,
                                       WPARAM wparam,
                                       LPARAM lparam);

 private:
  bool EnsureTrayIcon();
  void RemoveTrayIcon();
  void ShowContextMenu(HWND hwnd);
  bool ReadPersistedTrayEnabled() const;
  bool WritePersistedTrayEnabled(bool enabled) const;
  bool ReadAutostartEnabled() const;
  bool WriteAutostartEnabled(bool enabled) const;
  flutter::EncodableMap CurrentStateMap() const;

  WindowsTrayConfig config_;
  HWND hwnd_ = nullptr;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  std::function<void()> on_quit_requested_;
  std::function<void(const std::vector<std::string>&)> on_open_args_;
  UINT taskbar_created_msg_ = 0;
  UINT restore_msg_ = 0;
  UINT quit_msg_ = 0;
  bool start_hidden_ = false;
  bool tray_enabled_ = false;
  bool icon_added_ = false;
  bool force_quit_ = false;
  std::wstring open_label_;
  std::wstring quit_label_;
};

#endif  // MAPRISMA_WINDOWS_TRAY_H_
