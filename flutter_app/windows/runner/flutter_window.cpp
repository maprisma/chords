#include "flutter_window.h"

#include <windows.h>

#include <optional>
#include <string>
#include <variant>

#include "flutter/generated_plugin_registrant.h"

namespace {

void SetTitlebarDarkMode(HWND hwnd, bool dark) {
  if (!hwnd) return;
  HMODULE dwm = LoadLibraryExW(L"dwmapi.dll", nullptr,
                               LOAD_LIBRARY_SEARCH_SYSTEM32);
  if (!dwm) return;
  using DwmSetWindowAttributeFn = HRESULT(WINAPI*)(HWND, DWORD, LPCVOID, DWORD);
  auto fn = reinterpret_cast<DwmSetWindowAttributeFn>(
      GetProcAddress(dwm, "DwmSetWindowAttribute"));
  if (fn) {
    BOOL value = dark ? TRUE : FALSE;
    // 20 = DWMWA_USE_IMMERSIVE_DARK_MODE (Win11 / Win10 20H1+), 19 = older Win10.
    if (FAILED(fn(hwnd, 20, &value, sizeof(value)))) {
      fn(hwnd, 19, &value, sizeof(value));
    }
  }
  FreeLibrary(dwm);
}

std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) return std::wstring();
  int len = MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(),
                                static_cast<int>(utf8.size()), nullptr, 0);
  if (len <= 0) return std::wstring();
  std::wstring wide(len, L'\0');
  MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(), static_cast<int>(utf8.size()),
                      &wide[0], len);
  return wide;
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  window_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "maprisma-chords/window",
          &flutter::StandardMethodCodec::GetInstance());
  window_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        const auto& method = call.method_name();
        const auto* args = call.arguments();
        HWND hwnd = GetHandle();
        if (method == "titlebar") {
          if (args && std::holds_alternative<bool>(*args)) {
            SetTitlebarDarkMode(hwnd, std::get<bool>(*args));
          } else if (args &&
                     std::holds_alternative<flutter::EncodableMap>(*args)) {
            const auto& m = std::get<flutter::EncodableMap>(*args);
            auto it = m.find(flutter::EncodableValue("dark"));
            if (it != m.end() && std::holds_alternative<bool>(it->second)) {
              SetTitlebarDarkMode(hwnd, std::get<bool>(it->second));
            }
          }
          result->Success();
        } else if (method == "title") {
          if (hwnd && args && std::holds_alternative<std::string>(*args)) {
            SetWindowTextW(hwnd,
                           Utf8ToWide(std::get<std::string>(*args)).c_str());
          }
          result->Success();
        } else if (method == "busy") {
          if (args && std::holds_alternative<bool>(*args)) {
            busy_ = std::get<bool>(*args);
            if (!busy_ && hidden_for_busy_) {
              hidden_for_busy_ = false;
              closing_ = true;
              if (hwnd) PostMessage(hwnd, WM_CLOSE, 0, 0);
            }
          }
          result->Success();
        } else if (method == "guard") {
          if (args && std::holds_alternative<bool>(*args)) {
            guard_ = std::get<bool>(*args);
          }
          result->Success();
        } else if (method == "close") {
          if (tray_host_.ShouldHideOnClose()) {
            tray_host_.HideWindowToTray();
          } else if (busy_) {
            hidden_for_busy_ = true;
            if (hwnd) ShowWindow(hwnd, SW_HIDE);
          } else {
            closing_ = true;
            if (hwnd) PostMessage(hwnd, WM_CLOSE, 0, 0);
          }
          result->Success();
        } else if (method == "hide") {
          if (hwnd) ShowWindow(hwnd, SW_HIDE);
          result->Success();
        } else {
          result->NotImplemented();
        }
      });

  tray_host_.Initialize(
      flutter_controller_->engine()->messenger(), GetHandle(),
      WindowsTrayConfig{L"chords", L"Maprisma Chords", L"Maprisma Chords",
                        true},
      [this]() {
        HWND hwnd = GetHandle();
        if (guard_ && window_channel_) {
          window_channel_->InvokeMethod("close-request", nullptr);
        } else if (hwnd) {
          ::PostMessageW(hwnd, WM_CLOSE, 0, 0);
        }
      });
  tray_host_.SetOpenArgsHandler([this](const std::vector<std::string>& args) {
    if (!window_channel_ || args.empty()) return;
    flutter::EncodableList list;
    for (const auto& a : args) {
      list.emplace_back(a);
    }
    window_channel_->InvokeMethod(
        "open", std::make_unique<flutter::EncodableValue>(std::move(list)));
  });

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    if (!tray_host_.ShouldStartHidden()) {
      this->Show();
    }
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  tray_host_.Shutdown();
  if (window_channel_) {
    window_channel_->SetMethodCallHandler(nullptr);
    window_channel_.reset();
  }
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  if (message == WM_CLOSE) {
    if (closing_) {
      closing_ = false;
    } else if (guard_ && window_channel_) {
      window_channel_->InvokeMethod("close-request", nullptr);
      return 0;
    } else if (tray_host_.ShouldHideOnClose()) {
      tray_host_.HideWindowToTray();
      return 0;
    }
  } else {
    if (auto tray_res =
            tray_host_.HandleMessage(hwnd, message, wparam, lparam)) {
      return *tray_res;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      if (flutter_controller_ && flutter_controller_->engine()) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
