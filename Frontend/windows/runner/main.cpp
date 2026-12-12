// SPDX-License-Identifier: Apache-2.0
//
// Windows runner: запускает LaLuneManager.exe (Rust backend) от админа
// перед стартом UI, ловит закрытие окна и останавливает бэкенд.
//
// Админ-права запрашиваются через ShellExecuteEx "runas" в runtime,
// а НЕ через манифест. Это позволяет обойти LNK1327 на CI (mt.exe из
// Windows SDK 26100 падает с "-outputresource:file;#").

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <shellapi.h>
#include <windows.h>
#include <winhttp.h>

#include <cstdio>
#include <cstring>
#include <cwchar>
#include <initializer_list>
#include <filesystem>
#include <string>

#include "flutter_window.h"
#include "resource.h"
#include "utils.h"

#pragma comment(lib, "winhttp.lib")
#pragma comment(lib, "shell32.lib")
#pragma comment(lib, "advapi32.lib")

// ============================================================
//  Проверка админ-прав + ре-лонч с UAC
// ============================================================

static bool IsRunningAsAdmin() {
  BOOL isAdmin = FALSE;
  PSID adminGroup = nullptr;
  SID_IDENTIFIER_AUTHORITY ntAuth = SECURITY_NT_AUTHORITY;

  if (AllocateAndInitializeSid(
          &ntAuth, 2,
          SECURITY_BUILTIN_DOMAIN_RID, DOMAIN_ALIAS_RID_ADMINS,
          0, 0, 0, 0, 0, 0, &adminGroup)) {
    CheckTokenMembership(nullptr, adminGroup, &isAdmin);
    FreeSid(adminGroup);
  }
  return isAdmin == TRUE;
}

static bool RelaunchAsAdmin() {
  wchar_t exePath[MAX_PATH];
  if (!GetModuleFileNameW(nullptr, exePath, MAX_PATH)) {
    return false;
  }

  std::wstring params = GetCommandLineW();
  const size_t executable_end = !params.empty() && params.front() == L'"'
      ? params.find(L'"', 1)
      : params.find(L' ');
  params = executable_end == std::wstring::npos ? L"" : params.substr(executable_end + 1);


  SHELLEXECUTEINFOW sei = { sizeof(sei) };
  sei.fMask = SEE_MASK_NOCLOSEPROCESS;
  sei.lpVerb = L"runas";
  sei.lpFile = exePath;
  sei.lpParameters = params.empty() ? nullptr : params.c_str();
  sei.lpDirectory = nullptr;
  sei.nShow = SW_SHOWNORMAL;

  if (!ShellExecuteExW(&sei)) {
    DWORD err = GetLastError();
    if (err == ERROR_CANCELLED) {
      MessageBoxW(nullptr,
                  L"LaLune требует прав администратора для работы VPN.",
                  L"LaLune",
                  MB_OK | MB_ICONERROR);
    } else {
      MessageBoxW(nullptr,
                  L"Не удалось перезапустить LaLune с правами администратора.",
                  L"LaLune",
                  MB_OK | MB_ICONERROR);
    }
    return false;
  }

  if (sei.hProcess) CloseHandle(sei.hProcess);
  return true;
}

// ============================================================
//  Пути
// ============================================================

static std::wstring appdata_dir() {
  wchar_t buf[MAX_PATH];
  DWORD n = GetEnvironmentVariableW(L"APPDATA", buf, MAX_PATH);
  if (n == 0) return L"";
  return std::wstring(buf);
}

static std::wstring manager_dir() {
  return appdata_dir() + L"\\.la-lune";
}

static std::wstring manager_exe() {
  return manager_dir() + L"\\LaLuneManager.exe";
}

static std::wstring manager_log() {
  return manager_dir() + L"\\LaLuneManager.log";
}

static std::wstring manager_pid_file() {
  return manager_dir() + L"\\LaLuneManager.pid";
}

static bool file_exists(const std::wstring& path) {
  DWORD attr = GetFileAttributesW(path.c_str());
  return attr != INVALID_FILE_ATTRIBUTES && !(attr & FILE_ATTRIBUTE_DIRECTORY);
}

// A portable bundle may carry the backend and signed Wintun DLL next to the
// runner. Install only missing files; never overwrite an existing installation.
static void install_bundled_backend() {
  wchar_t exePath[MAX_PATH];
  DWORD n = GetModuleFileNameW(nullptr, exePath, MAX_PATH);
  if (n == 0 || n >= MAX_PATH || appdata_dir().empty()) return;
  std::wstring folder(exePath, n);
  size_t slash = folder.find_last_of(L"\\/");
  if (slash == std::wstring::npos) return;
  folder.resize(slash);
  CreateDirectoryW(manager_dir().c_str(), nullptr);
  for (const wchar_t* name : {L"LaLuneManager.exe", L"wintun.dll"}) {
    std::wstring source = folder + L"\\" + name;
    std::wstring target = manager_dir() + L"\\" + name;
    if (file_exists(source) && !file_exists(target) &&
        !CopyFileW(source.c_str(), target.c_str(), TRUE)) {
      OutputDebugStringW(L"[LaLune] failed to install bundled backend file\n");
    }
  }
}

// ============================================================
//  Backend: старт / стоп
// ============================================================

static bool backend_alive() {
  if (!file_exists(manager_pid_file())) return false;
  HANDLE h = CreateFileW(manager_pid_file().c_str(), GENERIC_READ, FILE_SHARE_READ,
                         nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (h == INVALID_HANDLE_VALUE) return false;

  char buf[32] = {};
  DWORD read = 0;
  ReadFile(h, buf, sizeof(buf) - 1, &read, nullptr);
  CloseHandle(h);

  DWORD pid = (DWORD)strtoul(buf, nullptr, 10);
  if (pid == 0) return false;

  HANDLE proc = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
  if (!proc) return false;
  DWORD code = 0;
  bool alive = GetExitCodeProcess(proc, &code) && code == STILL_ACTIVE;
  CloseHandle(proc);
  return alive;
}

static void start_backend() {
  install_bundled_backend();
  std::wstring mgr = manager_exe();

  if (!file_exists(mgr)) {
    OutputDebugStringW(L"[LaLune] LaLuneManager.exe not found\n");
    return;
  }

  if (backend_alive()) {
    OutputDebugStringW(L"[LaLune] LaLuneManager already running\n");
    return;
  }

  SECURITY_ATTRIBUTES sa = {};
  sa.nLength = sizeof(sa);
  sa.bInheritHandle = TRUE;

  HANDLE hLog = CreateFileW(manager_log().c_str(), GENERIC_WRITE,
                            FILE_SHARE_READ | FILE_SHARE_WRITE, &sa,
                            CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (hLog == INVALID_HANDLE_VALUE) hLog = nullptr;

  STARTUPINFOW si = { sizeof(si) };
  si.dwFlags = STARTF_USESHOWWINDOW | (hLog ? STARTF_USESTDHANDLES : 0);
  si.wShowWindow = SW_HIDE;
  if (hLog) {
    si.hStdOutput = hLog;
    si.hStdError = hLog;
    si.hStdInput = nullptr;
  }

  PROCESS_INFORMATION pi = {};
  std::wstring cmd = L"\"" + mgr + L"\"";

  BOOL ok = CreateProcessW(
      nullptr,
      const_cast<LPWSTR>(cmd.c_str()),
      nullptr, nullptr, TRUE,
      CREATE_NO_WINDOW,
      nullptr,
      manager_dir().c_str(),
      &si, &pi);

  if (hLog) CloseHandle(hLog);

  if (!ok) {
    OutputDebugStringW(L"[LaLune] CreateProcessW failed\n");
    return;
  }

  HANDLE h = CreateFileW(manager_pid_file().c_str(), GENERIC_WRITE,
                         FILE_SHARE_READ, nullptr, CREATE_ALWAYS,
                         FILE_ATTRIBUTE_NORMAL, nullptr);
  if (h != INVALID_HANDLE_VALUE) {
    char buf[32];
    int n = snprintf(buf, sizeof(buf), "%lu", pi.dwProcessId);
    DWORD written = 0;
    WriteFile(h, buf, n, &written, nullptr);
    CloseHandle(h);
  }

  CloseHandle(pi.hProcess);
  CloseHandle(pi.hThread);
}

static void http_post_shutdown() {
  HINTERNET hSession = WinHttpOpen(L"LaLune/0.6",
                                   WINHTTP_ACCESS_TYPE_NO_PROXY,
                                   WINHTTP_NO_PROXY_NAME,
                                   WINHTTP_NO_PROXY_BYPASS, 0);
  if (!hSession) return;

  WinHttpSetTimeouts(hSession, 1000, 1000, 1000, 2000);

  HINTERNET hConnect = WinHttpConnect(hSession, L"127.0.0.1", 1062, 0);
  if (!hConnect) { WinHttpCloseHandle(hSession); return; }

  HINTERNET hRequest = WinHttpOpenRequest(hConnect, L"POST", L"/shutdown",
                                          nullptr, WINHTTP_NO_REFERER,
                                          WINHTTP_DEFAULT_ACCEPT_TYPES, 0);
  if (hRequest) {
    WinHttpSendRequest(hRequest, WINHTTP_NO_ADDITIONAL_HEADERS, 0,
                       WINHTTP_NO_REQUEST_DATA, 0, 0, 0);
    WinHttpReceiveResponse(hRequest, nullptr);
    WinHttpCloseHandle(hRequest);
  }

  WinHttpCloseHandle(hConnect);
  WinHttpCloseHandle(hSession);
}

static void stop_backend() {
  http_post_shutdown();
  Sleep(500);

  if (!file_exists(manager_pid_file())) return;
  HANDLE h = CreateFileW(manager_pid_file().c_str(), GENERIC_READ,
                         FILE_SHARE_READ, nullptr, OPEN_EXISTING,
                         FILE_ATTRIBUTE_NORMAL, nullptr);
  if (h == INVALID_HANDLE_VALUE) return;

  char buf[32] = {};
  DWORD read = 0;
  ReadFile(h, buf, sizeof(buf) - 1, &read, nullptr);
  CloseHandle(h);

  DWORD pid = (DWORD)strtoul(buf, nullptr, 10);
  if (pid == 0) return;

  HANDLE proc = OpenProcess(PROCESS_TERMINATE, FALSE, pid);
  if (proc) {
    TerminateProcess(proc, 0);
    CloseHandle(proc);
  }
}

// ============================================================
//  Windows notification-area icon and menu
// ============================================================

namespace {
  constexpr UINT kTrayCallbackMessage = WM_APP + 0x51;
  constexpr UINT kTrayIconId = 1;
  constexpr UINT kTrayConnectSelected = 0x7A01;
  constexpr UINT kTrayDisconnect = 0x7A02;
  constexpr UINT kTrayReconnect = 0x7A03;
  constexpr UINT kTrayExit = 0x7A04;

  WNDPROC g_original_wndproc = nullptr;
  HWND g_main_hwnd = nullptr;
  NOTIFYICONDATAW g_tray_data = {};
  bool g_tray_added = false;
  bool g_exit_requested = false;
  UINT g_taskbar_created_message = 0;

  bool post_backend_action(const wchar_t* path, const char* body) {
    HINTERNET session = WinHttpOpen(L"LaLune-Tray/0.9",
                                    WINHTTP_ACCESS_TYPE_NO_PROXY,
                                    WINHTTP_NO_PROXY_NAME,
                                    WINHTTP_NO_PROXY_BYPASS, 0);
    if (!session) return false;
    WinHttpSetTimeouts(session, 1000, 1000, 1000, 2500);

    HINTERNET connection = WinHttpConnect(session, L"127.0.0.1", 1062, 0);
    if (!connection) {
      WinHttpCloseHandle(session);
      return false;
    }

    HINTERNET request = WinHttpOpenRequest(
        connection, L"POST", path, nullptr, WINHTTP_NO_REFERER,
        WINHTTP_DEFAULT_ACCEPT_TYPES, 0);
    bool ok = false;
    if (request) {
      const DWORD body_size = static_cast<DWORD>(strlen(body));
      const wchar_t* headers = L"Content-Type: application/json\r\n";
      if (WinHttpSendRequest(request, headers, static_cast<DWORD>(-1),
                             const_cast<char*>(body), body_size, body_size, 0) &&
          WinHttpReceiveResponse(request, nullptr)) {
        DWORD status = 0;
        DWORD status_size = sizeof(status);
        if (WinHttpQueryHeaders(request,
                                WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
                                WINHTTP_HEADER_NAME_BY_INDEX, &status,
                                &status_size, WINHTTP_NO_HEADER_INDEX)) {
          ok = status >= 200 && status < 300;
        }
      }
      WinHttpCloseHandle(request);
    }
    WinHttpCloseHandle(connection);
    WinHttpCloseHandle(session);
    return ok;
  }

  void remove_tray_icon() {
    if (g_tray_added) {
      Shell_NotifyIconW(NIM_DELETE, &g_tray_data);
      g_tray_added = false;
    }
  }

  void add_tray_icon(HWND hwnd) {
    if (!hwnd) return;
    g_tray_data = {};
    g_tray_data.cbSize = sizeof(g_tray_data);
    g_tray_data.hWnd = hwnd;
    g_tray_data.uID = kTrayIconId;
    g_tray_data.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
    g_tray_data.uCallbackMessage = kTrayCallbackMessage;
    g_tray_data.hIcon = LoadIconW(GetModuleHandleW(nullptr),
                                  MAKEINTRESOURCEW(IDI_APP_ICON));
    if (!g_tray_data.hIcon) g_tray_data.hIcon = LoadIconW(nullptr, IDI_APPLICATION);
    wcscpy_s(g_tray_data.szTip, L"LaLune VPN");
    if (Shell_NotifyIconW(NIM_ADD, &g_tray_data)) {
      g_tray_added = true;
      g_tray_data.uVersion = NOTIFYICON_VERSION;
      Shell_NotifyIconW(NIM_SETVERSION, &g_tray_data);
    } else {
      OutputDebugStringW(L"[LaLune] Shell_NotifyIcon(NIM_ADD) failed\n");
    }
  }

  void show_main_window(HWND hwnd) {
    if (!hwnd) return;
    ShowWindow(hwnd, SW_RESTORE);
    SetForegroundWindow(hwnd);
  }

  void show_tray_menu(HWND hwnd) {
    HMENU menu = CreatePopupMenu();
    if (!menu) return;
    AppendMenuW(menu, MF_STRING, kTrayConnectSelected, L"Connect selected");
    AppendMenuW(menu, MF_STRING, kTrayDisconnect, L"Disconnect");
    AppendMenuW(menu, MF_STRING, kTrayReconnect, L"Reconnect");
    AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
    AppendMenuW(menu, MF_STRING, kTrayExit, L"Exit");

    POINT point = {};
    GetCursorPos(&point);
    SetForegroundWindow(hwnd);
    TrackPopupMenu(menu, TPM_RIGHTBUTTON | TPM_BOTTOMALIGN,
                   point.x, point.y, 0, hwnd, nullptr);
    PostMessageW(hwnd, WM_NULL, 0, 0);
    DestroyMenu(menu);
  }

  void handle_tray_command(HWND hwnd, UINT command) {
    switch (command) {
      case kTrayConnectSelected:
        post_backend_action(L"/vpn/connect", "{}");
        break;
      case kTrayDisconnect:
        post_backend_action(L"/vpn/disconnect", "{}");
        break;
      case kTrayReconnect:
        post_backend_action(L"/vpn/reconnect", "{}");
        break;
      case kTrayExit:
        g_exit_requested = true;
        stop_backend();
        remove_tray_icon();
        PostMessageW(hwnd, WM_CLOSE, 0, 0);
        break;
      default:
        break;
    }
  }

  LRESULT CALLBACK MainWndProcHook(HWND hwnd, UINT msg, WPARAM w, LPARAM l) {
    if (g_taskbar_created_message != 0 && msg == g_taskbar_created_message) {
      add_tray_icon(hwnd);
      return 0;
    }

    if (msg == kTrayCallbackMessage) {
      const UINT tray_event = static_cast<UINT>(l);
      if (tray_event == WM_RBUTTONUP || tray_event == WM_CONTEXTMENU) {
        show_tray_menu(hwnd);
      } else if (tray_event == WM_LBUTTONUP || tray_event == WM_LBUTTONDBLCLK) {
        show_main_window(hwnd);
      }
      return 0;
    }

    if (msg == WM_COMMAND) {
      const UINT command = LOWORD(w);
      if (l == 0 && HIWORD(w) == 0 &&
          command >= kTrayConnectSelected && command <= kTrayExit) {
        handle_tray_command(hwnd, command);
        return 0;
      }
    }

    // Closing the window hides the UI but deliberately leaves the backend and
    // notification-area icon alive. The tray's Exit command performs shutdown.
    if (msg == WM_CLOSE && !g_exit_requested) {
      ShowWindow(hwnd, SW_HIDE);
      OutputDebugStringW(L"[LaLune] window hidden to notification area\n");
      return 0;
    }

    if (msg == WM_QUERYENDSESSION) {
      g_exit_requested = true;
      remove_tray_icon();
      stop_backend();
      return TRUE;
    }

    if (msg == WM_DESTROY) {
      remove_tray_icon();
    }

    return CallWindowProcW(g_original_wndproc, hwnd, msg, w, l);
  }
}

// ============================================================
//  wWinMain
// ============================================================

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t* command_line, _In_ int show_command) {
  wchar_t executable[MAX_PATH];
  const DWORD length = GetModuleFileNameW(nullptr, executable, MAX_PATH);
  const std::filesystem::path executable_path(std::wstring(executable, (length < MAX_PATH ? length : 0)));
  if (!executable_path.empty()) {
    HKEY key;
    if (RegCreateKeyExW(HKEY_CURRENT_USER, L"Software\\Classes\\lalune", 0, nullptr, 0,
                        KEY_SET_VALUE, nullptr, &key, nullptr) == ERROR_SUCCESS) {
      constexpr wchar_t description[] = L"URL:LaLune";
      constexpr wchar_t marker[] = L"";
      RegSetValueExW(key, nullptr, 0, REG_SZ, reinterpret_cast<const BYTE*>(description), sizeof(description));
      RegSetValueExW(key, L"URL Protocol", 0, REG_SZ, reinterpret_cast<const BYTE*>(marker), sizeof(marker));
      RegCloseKey(key);
    }
    if (RegCreateKeyExW(HKEY_CURRENT_USER, L"Software\\Classes\\lalune\\shell\\open\\command", 0,
                        nullptr, 0, KEY_SET_VALUE, nullptr, &key, nullptr) == ERROR_SUCCESS) {
      const auto command = L"\"" + executable_path.wstring() + L"\" \"%1\"";
      RegSetValueExW(key, nullptr, 0, REG_SZ, reinterpret_cast<const BYTE*>(command.c_str()),
                     static_cast<DWORD>((command.size() + 1) * sizeof(wchar_t)));
      RegCloseKey(key);
    }
  }

  // 1. Проверяем админ-права. Если нет — перезапускаемся с UAC и выходим.
  if (!IsRunningAsAdmin()) {
    if (RelaunchAsAdmin()) {
      return EXIT_SUCCESS;
    }
    return EXIT_FAILURE;
  }

  // 2. Attach to console (для flutter run) или создаём при отладке.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // 3. Запускаем бэкенд.
  start_backend();

  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project((executable_path.parent_path() / L"data").wstring());
  std::vector<std::string> command_line_arguments = GetCommandLineArguments();
  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(480, 850);
  if (!window.Create(L"LaLune", origin, size)) {
    stop_backend();
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  // 4. Хук на окно и установка tray icon.
  g_main_hwnd = window.GetHandle();
  if (g_main_hwnd) {
    g_original_wndproc = reinterpret_cast<WNDPROC>(
        SetWindowLongPtrW(g_main_hwnd, GWLP_WNDPROC,
                          reinterpret_cast<LONG_PTR>(MainWndProcHook)));
    g_taskbar_created_message = RegisterWindowMessageW(L"TaskbarCreated");
    add_tray_icon(g_main_hwnd);
  }

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
