#include "flutter_window.h"

#include <aclapi.h>
#include <sddl.h>
#include <flutter/method_result_functions.h>
#include <flutter/standard_method_codec.h>

#include <optional>
#include <string>
#include <vector>

#include "flutter/generated_plugin_registrant.h"

namespace {

constexpr UINT kDesktopCloseAfterDrain = WM_APP + 41;
constexpr UINT kDesktopCloseResolved = WM_APP + 42;

std::wstring WideFromUtf8(const std::string& value) {
  if (value.empty()) return {};
  const int length = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
                                       value.data(),
                                       static_cast<int>(value.size()), nullptr, 0);
  if (length == 0) return {};
  std::wstring result(length, L'\0');
  if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, value.data(),
                          static_cast<int>(value.size()), result.data(),
                          length) != length) {
    return {};
  }
  return result;
}

bool MakeUserPrivateDirectory(const std::wstring& path) {
  const DWORD attributes = GetFileAttributesW(path.c_str());
  if (attributes == INVALID_FILE_ATTRIBUTES ||
      !(attributes & FILE_ATTRIBUTE_DIRECTORY) ||
      (attributes & FILE_ATTRIBUTE_REPARSE_POINT)) {
    return false;
  }
  HANDLE token = nullptr;
  if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) return false;
  DWORD bytes = 0;
  GetTokenInformation(token, TokenUser, nullptr, 0, &bytes);
  std::vector<BYTE> information(bytes);
  const bool read = bytes != 0 &&
      GetTokenInformation(token, TokenUser, information.data(), bytes, &bytes);
  CloseHandle(token);
  if (!read) return false;
  PSID owner = nullptr;
  PSECURITY_DESCRIPTOR owner_descriptor = nullptr;
  const DWORD owner_status = GetNamedSecurityInfoW(
      const_cast<LPWSTR>(path.c_str()), SE_FILE_OBJECT,
      OWNER_SECURITY_INFORMATION, &owner, nullptr, nullptr, nullptr,
      &owner_descriptor);
  const bool user_owned = owner_status == ERROR_SUCCESS && owner &&
      EqualSid(owner,
               reinterpret_cast<TOKEN_USER*>(information.data())->User.Sid);
  if (owner_descriptor) LocalFree(owner_descriptor);
  if (!user_owned) return false;
  LPWSTR sid = nullptr;
  if (!ConvertSidToStringSidW(
          reinterpret_cast<TOKEN_USER*>(information.data())->User.Sid, &sid)) {
    return false;
  }
  const std::wstring sddl =
      L"D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;" + std::wstring(sid) + L")";
  LocalFree(sid);
  PSECURITY_DESCRIPTOR descriptor = nullptr;
  if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(
          sddl.c_str(), SDDL_REVISION_1, &descriptor, nullptr)) {
    return false;
  }
  BOOL present = FALSE;
  BOOL defaulted = FALSE;
  PACL dacl = nullptr;
  DWORD status = ERROR_INVALID_SECURITY_DESCR;
  if (GetSecurityDescriptorDacl(descriptor, &present, &dacl, &defaulted) &&
      present) {
    status = SetNamedSecurityInfoW(
        const_cast<LPWSTR>(path.c_str()), SE_FILE_OBJECT,
        DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
        nullptr, nullptr, dacl, nullptr);
  }
  LocalFree(descriptor);
  return status == ERROR_SUCCESS;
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
  desktop_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "tuneberth/desktop_window",
          &flutter::StandardMethodCodec::GetInstance());
  desktop_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "activate") {
          const HWND window = GetHandle();
          ShowWindow(window, IsIconic(window) ? SW_RESTORE : SW_SHOW);
          SetForegroundWindow(window);
          if (IsWindowVisible(window)) {
            result->Success();
          } else {
            result->Error("window_unavailable", "The player window could not be shown.");
          }
        } else if (call.method_name() == "hide") {
          const HWND window = GetHandle();
          ShowWindow(window, SW_HIDE);
          if (IsWindow(window) && !IsWindowVisible(window)) {
            result->Success();
          } else {
            result->Error("window_unavailable", "The player window could not be hidden.");
          }
        } else if (call.method_name() == "requestClose") {
          if (IsWindow(GetHandle()) && PostMessage(GetHandle(), WM_CLOSE, 0, 0)) {
            result->Success();
          } else {
            result->Error("window_unavailable", "The player window could not be closed.");
          }
        } else if (call.method_name() == "allowForeground") {
          const auto* value = call.arguments();
          const auto* process_id = value ? std::get_if<int32_t>(value) : nullptr;
          if (process_id && *process_id > 0) {
            AllowSetForegroundWindow(static_cast<DWORD>(*process_id));
          }
          result->Success();
        } else if (call.method_name() == "prepareInstanceDirectory") {
          const auto* value = call.arguments();
          const auto* path = value ? std::get_if<std::string>(value) : nullptr;
          if (path && MakeUserPrivateDirectory(WideFromUtf8(*path))) {
            result->Success();
          } else {
            result->Error("private_directory_failed",
                          "Cannot secure the application instance directory.");
          }
        } else if (call.method_name() == "showStartupError") {
          const auto* value = call.arguments();
          const auto* message = value ? std::get_if<std::string>(value) : nullptr;
          if (message) {
            MessageBoxW(GetHandle(), WideFromUtf8(*message).c_str(),
                        L"听泊 · Tuneberth", MB_OK | MB_ICONWARNING);
          }
          result->Success();
        } else {
          result->NotImplemented();
        }
      });
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  desktop_channel_ = nullptr;
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == kDesktopCloseResolved) {
    if (wparam == 1) {
      // A success ACK can arrive from inside Flutter's method-reply stack.
      // Queue actual destruction for after that callback returns.
      if (!PostMessage(hwnd, kDesktopCloseAfterDrain, 0, 0)) {
        closing_ = false;
      }
    } else {
      // Keep the same view after hiding or failed close, and allow later close
      // requests. Only an explicit exit acknowledgement can destroy it.
      closing_ = false;
    }
    return 0;
  }
  if (message == kDesktopCloseAfterDrain) {
    if (closing_ && IsWindow(hwnd)) DestroyWindow(hwnd);
    return 0;
  }
  if (message == WM_CLOSE && desktop_channel_) {
    if (!closing_) {
      closing_ = true;
      const auto resolve = [hwnd](bool succeeded) {
        if (!IsWindow(hwnd)) return;
        const WPARAM acknowledged = succeeded ? 1 : 0;
        if (!PostMessage(hwnd, kDesktopCloseResolved, acknowledged, 0)) {
          // Preserve retryability if the message queue refuses a post. The
          // resolved handler only queues destruction; it never destroys the
          // engine from inside the Flutter method-reply callback.
          SendMessage(hwnd, kDesktopCloseResolved, acknowledged, 0);
        }
      };
      desktop_channel_->InvokeMethod(
          "requestClose", nullptr,
          std::make_unique<
              flutter::MethodResultFunctions<flutter::EncodableValue>>(
              [resolve](const flutter::EncodableValue* value) {
                const auto* action = value ? std::get_if<std::string>(value) : nullptr;
                resolve(action && *action == "exit");
              },
              [resolve](const std::string&, const std::string&,
                        const flutter::EncodableValue*) { resolve(false); },
              [resolve]() { resolve(false); }));
    }
    return 0;
  }
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
