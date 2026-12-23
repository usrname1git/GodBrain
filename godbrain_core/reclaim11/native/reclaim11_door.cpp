#define UNICODE
#define _UNICODE
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX

#include <windows.h>
#include <dwmapi.h>
#include <shellapi.h>

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <cstdio>
#include <filesystem>
#include <mutex>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

namespace fs = std::filesystem;

namespace {

constexpr UINT WM_APP_LOG_LINE   = WM_APP + 1;
constexpr UINT WM_APP_WORK_DONE  = WM_APP + 2;

constexpr int BTN_TEST_ALL   = 1001;
constexpr int BTN_QOL_RUN    = 1002;
constexpr int BTN_DNS_RUN    = 1003;
constexpr int BTN_APPS_TEST  = 1004;
constexpr int BTN_AUDIT      = 1005;
constexpr int BTN_PALETTE    = 1006;
constexpr int BTN_RESTORE    = 1007;
constexpr int BTN_WPF_DOOR   = 1008;
constexpr int BTN_SCAN       = 1009;
constexpr int BTN_STOP       = 1010;
constexpr int CTRL_LOG_EDIT  = 1100;

constexpr COLORREF COL_BG          = RGB(8, 16, 30);
constexpr COLORREF COL_PANEL       = RGB(13, 24, 43);
constexpr COLORREF COL_FIELD       = RGB(6, 13, 25);
constexpr COLORREF COL_BORDER      = RGB(43, 73, 125);
constexpr COLORREF COL_BTN         = RGB(17, 31, 56);
constexpr COLORREF COL_BTN_HOVER   = RGB(24, 44, 80);
constexpr COLORREF COL_CRIMSON     = RGB(191, 10, 48);
constexpr COLORREF COL_CRIMSON_HI  = RGB(220, 28, 67);
constexpr COLORREF COL_BLUE        = RGB(96, 165, 250);
constexpr COLORREF COL_OK          = RGB(46, 204, 113);
constexpr COLORREF COL_WARN        = RGB(245, 158, 11);
constexpr COLORREF COL_INK         = RGB(244, 246, 248);
constexpr COLORREF COL_MUTED       = RGB(158, 177, 203);

struct ScopedHandle {
    HANDLE h = nullptr;
    ScopedHandle() = default;
    explicit ScopedHandle(HANDLE v) : h(v) {}
    ~ScopedHandle() { reset(); }
    void reset(HANDLE v = nullptr) {
        if (h && h != INVALID_HANDLE_VALUE) CloseHandle(h);
        h = v;
    }
    ScopedHandle(const ScopedHandle&) = delete;
    ScopedHandle& operator=(const ScopedHandle&) = delete;
};

struct ScopedScHandle {
    SC_HANDLE h = nullptr;
    explicit ScopedScHandle(SC_HANDLE v = nullptr) : h(v) {}
    ~ScopedScHandle() { if (h) CloseServiceHandle(h); }
    ScopedScHandle(const ScopedScHandle&) = delete;
    ScopedScHandle& operator=(const ScopedScHandle&) = delete;
};

struct NativeHostStatus {
    std::wstring os_pin = L"(unknown)";
    bool admin = false;
    bool secure_boot_avail = false;
    bool secure_boot_on = false;
    bool firewall_ok = false;
    bool winpe_receipt = false;
    bool wpbt_blocked = false;
    size_t backup_count = 0;
};

std::wstring quote_win32_arg(const std::wstring& arg) {
    if (!arg.empty() && arg.find_first_of(L" \t\n\v\"") == std::wstring::npos) {
        return arg;
    }
    std::wstring out;
    out.push_back(L'"');
    size_t backslashes = 0;
    for (wchar_t ch : arg) {
        if (ch == L'\\') {
            ++backslashes;
        } else if (ch == L'"') {
            out.append(backslashes * 2 + 1, L'\\');
            out.push_back(L'"');
            backslashes = 0;
        } else {
            if (backslashes > 0) {
                out.append(backslashes, L'\\');
                backslashes = 0;
            }
            out.push_back(ch);
        }
    }
    if (backslashes > 0) {
        out.append(backslashes * 2, L'\\');
    }
    out.push_back(L'"');
    return out;
}

std::wstring build_command_line(const std::wstring& exe, const std::vector<std::wstring>& args) {
    std::wstring cmd = quote_win32_arg(exe);
    for (const auto& a : args) {
        cmd.push_back(L' ');
        cmd += quote_win32_arg(a);
    }
    return cmd;
}

bool read_reg_string(HKEY root, const wchar_t* subkey, const wchar_t* name, std::wstring& out) {
    HKEY key = nullptr;
    if (RegOpenKeyExW(root, subkey, 0, KEY_READ, &key) != ERROR_SUCCESS) return false;
    DWORD type = 0;
    DWORD bytes = 0;
    LONG rc = RegQueryValueExW(key, name, nullptr, &type, nullptr, &bytes);
    if (rc != ERROR_SUCCESS || (type != REG_SZ && type != REG_EXPAND_SZ) || bytes < sizeof(wchar_t)) {
        RegCloseKey(key);
        return false;
    }
    std::wstring buf(bytes / sizeof(wchar_t), L'\0');
    rc = RegQueryValueExW(key, name, nullptr, &type, reinterpret_cast<LPBYTE>(buf.data()), &bytes);
    RegCloseKey(key);
    if (rc != ERROR_SUCCESS) return false;
    while (!buf.empty() && buf.back() == L'\0') buf.pop_back();
    out = std::move(buf);
    return true;
}

bool read_reg_dword(HKEY root, const wchar_t* subkey, const wchar_t* name, DWORD& out) {
    HKEY key = nullptr;
    if (RegOpenKeyExW(root, subkey, 0, KEY_READ, &key) != ERROR_SUCCESS) return false;
    DWORD type = 0;
    DWORD val = 0;
    DWORD bytes = sizeof(val);
    LONG rc = RegQueryValueExW(key, name, nullptr, &type, reinterpret_cast<LPBYTE>(&val), &bytes);
    RegCloseKey(key);
    if (rc != ERROR_SUCCESS || type != REG_DWORD) return false;
    out = val;
    return true;
}

std::wstring format_os_pin(const std::wstring& edition, const std::wstring& build, DWORD ubr, bool has_ubr) {
    std::wstringstream ss;
    ss << (edition.empty() ? L"Unknown" : edition) << L"/" << (build.empty() ? L"0" : build);
    if (has_ubr) ss << L"." << ubr;
    return ss.str();
}

bool is_service_running(const wchar_t* name) {
    ScopedScHandle scm(OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT));
    if (!scm.h) return false;
    ScopedScHandle svc(OpenServiceW(scm.h, name, SERVICE_QUERY_STATUS));
    if (!svc.h) return false;
    SERVICE_STATUS st{};
    if (!QueryServiceStatus(svc.h, &st)) return false;
    return st.dwCurrentState == SERVICE_RUNNING;
}

bool is_process_admin() {
    SID_IDENTIFIER_AUTHORITY nt_auth = SECURITY_NT_AUTHORITY;
    PSID admin_group = nullptr;
    BOOL ok = AllocateAndInitializeSid(
        &nt_auth, 2, SECURITY_BUILTIN_DOMAIN_RID, DOMAIN_ALIAS_RID_ADMINS,
        0, 0, 0, 0, 0, 0, &admin_group);
    if (!ok) return false;
    BOOL member = FALSE;
    CheckTokenMembership(nullptr, admin_group, &member);
    FreeSid(admin_group);
    return member == TRUE;
}

std::wstring get_env_w(const wchar_t* name) {
    DWORD needed = GetEnvironmentVariableW(name, nullptr, 0);
    if (needed == 0) return {};
    std::wstring buf(needed, L'\0');
    DWORD got = GetEnvironmentVariableW(name, buf.data(), needed);
    if (got == 0) return {};
    buf.resize(got);
    return buf;
}

bool is_windowsapps_stub(const std::wstring& path) {
    std::wstring low = path;
    std::transform(low.begin(), low.end(), low.begin(), ::towlower);
    return low.find(L"windowsapps") != std::wstring::npos;
}

std::wstring resolve_pwsh_path() {
    std::vector<std::wstring> cands;
    cands.push_back(L"C:\\pwsh\\pwsh.exe");
    std::wstring pf = get_env_w(L"ProgramFiles");
    if (!pf.empty()) {
        cands.push_back(pf + L"\\PowerShell\\7\\pwsh.exe");
        cands.push_back(pf + L"\\PowerShell\\pwsh.exe");
    }
    std::wstring sr = get_env_w(L"SystemRoot");
    if (!sr.empty()) {
        cands.push_back(sr + L"\\System32\\WindowsPowerShell\\v1.0\\powershell.exe");
    }
    for (const auto& c : cands) {
        if (is_windowsapps_stub(c)) continue;
        DWORD attr = GetFileAttributesW(c.c_str());
        if (attr != INVALID_FILE_ATTRIBUTES && (attr & FILE_ATTRIBUTE_DIRECTORY) == 0) {
            return c;
        }
    }
    return {};
}

fs::path resolve_kit_root(const fs::path& start_dir) {
    fs::path cur = start_dir;
    for (int i = 0; i < 5; ++i) {
        std::error_code ec;
        if (fs::exists(cur / L"catalog.json", ec)) return cur;
        if (fs::exists(cur / L"godbrain_core" / L"reclaim11" / L"catalog.json", ec)) {
            return cur / L"godbrain_core" / L"reclaim11";
        }
        if (!cur.has_parent_path() || cur.parent_path() == cur) break;
        cur = cur.parent_path();
    }
    return {};
}

fs::path find_desk_palette_exe(const fs::path& kit_root) {
    if (kit_root.empty()) return {};
    std::vector<fs::path> cands = {
        kit_root / L"desk-palette.exe",
        kit_root / L"tools" / L"desk-palette.exe",
        kit_root.parent_path().parent_path() / L"build" / L"cpp_tools" / L"Release" / L"desk-palette.exe",
        kit_root.parent_path().parent_path() / L"godbrain_core" / L"cpp_tools" / L"desk-palette.exe"
    };
    for (const auto& c : cands) {
        std::error_code ec;
        if (fs::is_regular_file(c, ec)) return c;
    }
    return {};
}

NativeHostStatus collect_native_status() {
    NativeHostStatus st{};
    st.admin = is_process_admin();

    std::wstring edition, build;
    DWORD ubr = 0;
    bool has_ed = read_reg_string(HKEY_LOCAL_MACHINE, L"SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion", L"EditionID", edition);
    bool has_bd = read_reg_string(HKEY_LOCAL_MACHINE, L"SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion", L"CurrentBuild", build);
    bool has_ubr = read_reg_dword(HKEY_LOCAL_MACHINE, L"SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion", L"UBR", ubr);
    if (has_ed || has_bd) {
        st.os_pin = format_os_pin(edition, build, ubr, has_ubr);
    }

    DWORD sb = 0;
    if (read_reg_dword(HKEY_LOCAL_MACHINE, L"SYSTEM\\CurrentControlSet\\Control\\SecureBoot\\State", L"UEFISecureBootEnabled", sb)) {
        st.secure_boot_avail = true;
        st.secure_boot_on = (sb != 0);
    }

    st.firewall_ok = is_service_running(L"BFE") && is_service_running(L"mpssvc");

    DWORD wpbt = 0;
    if (read_reg_dword(HKEY_LOCAL_MACHINE, L"SYSTEM\\CurrentControlSet\\Control\\Session Manager", L"DisableWpbtExecution", wpbt)) {
        st.wpbt_blocked = (wpbt == 1);
    }

    std::wstring sysroot = get_env_w(L"SystemRoot");
    if (!sysroot.empty()) {
        std::wstring pe_log = sysroot + L"\\reclaim11-winpe.log";
        DWORD attr = GetFileAttributesW(pe_log.c_str());
        st.winpe_receipt = (attr != INVALID_FILE_ATTRIBUTES && (attr & FILE_ATTRIBUTE_DIRECTORY) == 0);
    }

    std::wstring sysdrive = get_env_w(L"SystemDrive");
    if (!sysdrive.empty()) {
        fs::path bdir = fs::path(sysdrive + L"\\") / L"reclaim11" / L"backup";
        std::error_code ec;
        if (fs::is_directory(bdir, ec)) {
            for (const auto& entry : fs::directory_iterator(bdir, ec)) {
                if (entry.is_directory(ec) && fs::is_regular_file(entry.path() / L"restore.json", ec)) {
                    ++st.backup_count;
                }
            }
        }
    }
    return st;
}

std::wstring utf8_to_wide_lossy(const std::string& s) {
    if (s.empty()) return {};
    int n = MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), nullptr, 0);
    if (n <= 0) {
        std::wstring fallback;
        fallback.reserve(s.size());
        for (unsigned char c : s) fallback.push_back(static_cast<wchar_t>(c));
        return fallback;
    }
    std::wstring out(static_cast<size_t>(n), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), out.data(), n);
    return out;
}

struct DoorApp {
    HWND hwnd = nullptr;
    HWND log_edit = nullptr;
    fs::path kit_root;
    std::wstring pwsh_path;
    NativeHostStatus status{};

    HFONT font_title = nullptr;
    HFONT font_ui = nullptr;
    HFONT font_bold = nullptr;
    HFONT font_mono = nullptr;
    HBRUSH brush_bg = nullptr;
    HBRUSH brush_field = nullptr;

    std::mutex work_mu;
    HANDLE active_job = nullptr;
    bool cancel_requested = false;
    std::atomic<bool> busy{false};
    std::thread worker;

    ~DoorApp() {
        stop_active_work();
        if (worker.joinable()) worker.join();
        if (font_title) DeleteObject(font_title);
        if (font_ui) DeleteObject(font_ui);
        if (font_bold) DeleteObject(font_bold);
        if (font_mono) DeleteObject(font_mono);
        if (brush_bg) DeleteObject(brush_bg);
        if (brush_field) DeleteObject(brush_field);
    }

    void post_log(const std::wstring& line) {
        if (!hwnd) return;
        auto* payload = new std::wstring(line);
        if (!PostMessageW(hwnd, WM_APP_LOG_LINE, 0, reinterpret_cast<LPARAM>(payload))) {
            delete payload;
        }
    }

    void append_log_ui(const std::wstring& text) {
        if (!log_edit) return;
        std::wstring norm;
        norm.reserve(text.size() + 8);
        for (size_t i = 0; i < text.size(); ++i) {
            if (text[i] == L'\n' && (i == 0 || text[i - 1] != L'\r')) {
                norm.push_back(L'\r');
            }
            norm.push_back(text[i]);
        }
        int len = GetWindowTextLengthW(log_edit);
        SendMessageW(log_edit, EM_SETSEL, static_cast<WPARAM>(len), static_cast<LPARAM>(len));
        SendMessageW(log_edit, EM_REPLACESEL, FALSE, reinterpret_cast<LPARAM>(norm.c_str()));
        SendMessageW(log_edit, EM_SCROLLCARET, 0, 0);
    }

    void set_buttons_enabled(bool enabled) {
        const int action_ids[] = {
            BTN_TEST_ALL, BTN_QOL_RUN, BTN_DNS_RUN, BTN_APPS_TEST,
            BTN_AUDIT, BTN_PALETTE, BTN_RESTORE, BTN_WPF_DOOR, BTN_SCAN
        };
        for (int id : action_ids) {
            HWND h = GetDlgItem(hwnd, id);
            if (h) EnableWindow(h, enabled ? TRUE : FALSE);
        }
        HWND stop_btn = GetDlgItem(hwnd, BTN_STOP);
        if (stop_btn) EnableWindow(stop_btn, enabled ? FALSE : TRUE);
    }

    void stop_active_work() {
        std::lock_guard<std::mutex> lk(work_mu);
        cancel_requested = true;
        if (active_job) {
            TerminateJobObject(active_job, 1);
            CloseHandle(active_job);
            active_job = nullptr;
        }
    }

    void run_pwsh_worker(const std::wstring& label, const std::wstring& script_rel, const std::vector<std::wstring>& extra_args) {
        if (busy.exchange(true)) return;
        if (worker.joinable()) worker.join();
        {
            std::lock_guard<std::mutex> lk(work_mu);
            cancel_requested = false;
        }
        set_buttons_enabled(false);

        fs::path script_path = kit_root / script_rel;
        if (!fs::is_regular_file(script_path)) {
            append_log_ui(L"[ERROR] Missing script: " + script_path.wstring() + L"\r\n");
            busy.store(false);
            set_buttons_enabled(true);
            return;
        }
        if (pwsh_path.empty()) {
            append_log_ui(L"[ERROR] No PowerShell executable found.\r\n");
            busy.store(false);
            set_buttons_enabled(true);
            return;
        }

        append_log_ui(L"\r\n=== " + label + L" ===\r\n");

        std::vector<std::wstring> args = {
            L"-NoProfile", L"-ExecutionPolicy", L"Bypass", L"-File", script_path.wstring()
        };
        for (const auto& a : extra_args) args.push_back(a);
        std::wstring cmdline = build_command_line(pwsh_path, args);

        worker = std::thread([this, cmdline]() mutable {
            SECURITY_ATTRIBUTES sa{};
            sa.nLength = sizeof(sa);
            sa.bInheritHandle = TRUE;

            HANDLE read_raw = nullptr;
            HANDLE write_raw = nullptr;
            if (!CreatePipe(&read_raw, &write_raw, &sa, 0)) {
                post_log(L"[ERROR] CreatePipe failed.\n");
                PostMessageW(hwnd, WM_APP_WORK_DONE, 1, 0);
                return;
            }
            ScopedHandle read_pipe(read_raw);
            ScopedHandle write_pipe(write_raw);
            SetHandleInformation(read_pipe.h, HANDLE_FLAG_INHERIT, 0);

            HANDLE job = CreateJobObjectW(nullptr, nullptr);
            if (!job) {
                post_log(L"[ERROR] CreateJobObjectW failed.\n");
                PostMessageW(hwnd, WM_APP_WORK_DONE, 1, 0);
                return;
            }
            JOBOBJECT_EXTENDED_LIMIT_INFORMATION jeli{};
            jeli.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            SetInformationJobObject(job, JobObjectExtendedLimitInformation, &jeli, sizeof(jeli));
            {
                std::lock_guard<std::mutex> lk(work_mu);
                if (cancel_requested) {
                    CloseHandle(job);
                    post_log(L"[CANCELLED] Worker cancelled before launch.\n");
                    PostMessageW(hwnd, WM_APP_WORK_DONE, 1, 0);
                    return;
                }
                active_job = job;
            }

            STARTUPINFOW si{};
            si.cb = sizeof(si);
            si.dwFlags = STARTF_USESTDHANDLES | STARTF_USESHOWWINDOW;
            si.wShowWindow = SW_HIDE;
            si.hStdOutput = write_pipe.h;
            si.hStdError = write_pipe.h;
            si.hStdInput = GetStdHandle(STD_INPUT_HANDLE);

            PROCESS_INFORMATION pi{};
            std::wstring mutable_cmd = cmdline;
            BOOL ok = CreateProcessW(
                nullptr, mutable_cmd.data(), nullptr, nullptr, TRUE,
                CREATE_NO_WINDOW | CREATE_SUSPENDED, nullptr,
                kit_root.c_str(), &si, &pi);
            write_pipe.reset();

            if (!ok) {
                DWORD err = GetLastError();
                post_log(L"[ERROR] CreateProcessW failed (err=" + std::to_wstring(err) + L").\n");
                stop_active_work();
                PostMessageW(hwnd, WM_APP_WORK_DONE, 1, 0);
                return;
            }

            ScopedHandle proc(pi.hProcess);
            ScopedHandle thr(pi.hThread);
            bool assigned = false;
            bool cancelled = false;
            {
                std::lock_guard<std::mutex> lk(work_mu);
                cancelled = cancel_requested || (active_job == nullptr);
                if (!cancelled) {
                    assigned = (AssignProcessToJobObject(active_job, proc.h) != FALSE);
                }
            }
            if (cancelled || !assigned) {
                TerminateProcess(proc.h, 1);
                WaitForSingleObject(proc.h, 5000);
                stop_active_work();
                post_log(cancelled ? L"[CANCELLED] Worker terminated before resume.\n"
                                   : L"[ERROR] AssignProcessToJobObject failed; child terminated.\n");
                PostMessageW(hwnd, WM_APP_WORK_DONE, 1, 0);
                return;
            }
            ResumeThread(thr.h);

            char buf[2048];
            DWORD got = 0;
            while (ReadFile(read_pipe.h, buf, sizeof(buf) - 1, &got, nullptr) && got > 0) {
                std::string chunk(buf, got);
                post_log(utf8_to_wide_lossy(chunk));
            }

            WaitForSingleObject(proc.h, INFINITE);
            DWORD exit_code = 0;
            GetExitCodeProcess(proc.h, &exit_code);
            {
                std::lock_guard<std::mutex> lk(work_mu);
                if (active_job) {
                    CloseHandle(active_job);
                    active_job = nullptr;
                }
            }
            post_log(L"\n[EXIT " + std::to_wstring(exit_code) + L"]\n");
            PostMessageW(hwnd, WM_APP_WORK_DONE, static_cast<WPARAM>(exit_code), 0);
        });
    }

    void refresh_status_and_log() {
        status = collect_native_status();
        InvalidateRect(hwnd, nullptr, TRUE);
        std::wstringstream ss;
        ss << L"[SCAN] os_pin=" << status.os_pin
           << L" | admin=" << (status.admin ? L"YES" : L"NO")
           << L" | SecureBoot=" << (status.secure_boot_avail ? (status.secure_boot_on ? L"ON" : L"OFF") : L"N/A")
           << L" | Firewall(BFE+mpssvc)=" << (status.firewall_ok ? L"OK" : L"CHECK")
           << L" | WPBT=" << (status.wpbt_blocked ? L"BLOCKED" : L"STOCK")
           << L" | WinPE=" << (status.winpe_receipt ? L"UNLOCKED" : L"NONE")
           << L" | Backups=" << status.backup_count << L"\r\n";
        append_log_ui(ss.str());
    }
};

void draw_button(const DRAWITEMSTRUCT* dis, const DoorApp* app) {
    HDC hdc = dis->hDC;
    RECT rc = dis->rcItem;
    bool disabled = (dis->itemState & ODS_DISABLED) != 0;
    bool pressed = (dis->itemState & ODS_SELECTED) != 0;
    bool primary = (dis->CtlID == BTN_TEST_ALL || dis->CtlID == BTN_QOL_RUN);

    COLORREF bg = primary ? COL_CRIMSON : COL_BTN;
    COLORREF bd = primary ? COL_CRIMSON_HI : COL_BORDER;
    if (pressed) bg = primary ? RGB(150, 8, 38) : COL_BTN_HOVER;
    if (disabled) { bg = RGB(14, 24, 40); bd = RGB(31, 50, 80); }

    HBRUSH br = CreateSolidBrush(bg);
    HPEN pen = CreatePen(PS_SOLID, 1, bd);
    HGDIOBJ old_br = SelectObject(hdc, br);
    HGDIOBJ old_pen = SelectObject(hdc, pen);
    RoundRect(hdc, rc.left, rc.top, rc.right, rc.bottom, 8, 8);
    SelectObject(hdc, old_br);
    SelectObject(hdc, old_pen);
    DeleteObject(br);
    DeleteObject(pen);

    wchar_t text[128]{};
    GetWindowTextW(dis->hwndItem, text, 128);
    SetBkMode(hdc, TRANSPARENT);
    SetTextColor(hdc, disabled ? COL_MUTED : COL_INK);
    HGDIOBJ old_f = SelectObject(hdc, primary ? app->font_bold : app->font_ui);
    DrawTextW(hdc, text, -1, &rc, DT_CENTER | DT_VCENTER | DT_SINGLELINE);
    SelectObject(hdc, old_f);
}

void draw_stat_card(HDC hdc, const DoorApp* app, int x, int y, int w, int h,
                    const wchar_t* label, const std::wstring& value, COLORREF val_col) {
    RECT rc{x, y, x + w, y + h};
    HBRUSH br = CreateSolidBrush(COL_PANEL);
    HPEN pen = CreatePen(PS_SOLID, 1, COL_BORDER);
    HGDIOBJ ob = SelectObject(hdc, br);
    HGDIOBJ op = SelectObject(hdc, pen);
    RoundRect(hdc, rc.left, rc.top, rc.right, rc.bottom, 8, 8);
    SelectObject(hdc, ob);
    SelectObject(hdc, op);
    DeleteObject(br);
    DeleteObject(pen);

    SetBkMode(hdc, TRANSPARENT);
    RECT lrc{x + 12, y + 8, x + w - 10, y + 26};
    SetTextColor(hdc, COL_MUTED);
    HGDIOBJ of = SelectObject(hdc, app->font_ui);
    DrawTextW(hdc, label, -1, &lrc, DT_LEFT | DT_VCENTER | DT_SINGLELINE);

    RECT vrc{x + 12, y + 26, x + w - 10, y + h - 8};
    SetTextColor(hdc, val_col);
    SelectObject(hdc, app->font_bold);
    DrawTextW(hdc, value.c_str(), -1, &vrc, DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS);
    SelectObject(hdc, of);
}

void layout_controls(HWND hwnd, DoorApp* app) {
    RECT cr{};
    GetClientRect(hwnd, &cr);
    int w = std::max(760, static_cast<int>(cr.right - cr.left));
    int h = std::max(560, static_cast<int>(cr.bottom - cr.top));

    const int pad = 20;
    const int left_w = 270;
    const int top_y = 148;
    const int btn_h = 36;
    const int gap = 8;

    const int ids[] = {
        BTN_TEST_ALL, BTN_QOL_RUN, BTN_DNS_RUN, BTN_APPS_TEST,
        BTN_AUDIT, BTN_PALETTE, BTN_RESTORE, BTN_WPF_DOOR, BTN_SCAN, BTN_STOP
    };
    int y = top_y;
    for (int id : ids) {
        HWND hb = GetDlgItem(hwnd, id);
        if (hb) MoveWindow(hb, pad, y, left_w, btn_h, TRUE);
        y += btn_h + gap;
    }

    int log_x = pad + left_w + 16;
    int log_w = std::max(260, w - log_x - pad);
    int log_h = std::max(200, h - top_y - pad);
    if (app->log_edit) {
        MoveWindow(app->log_edit, log_x, top_y, log_w, log_h, TRUE);
    }
}

LRESULT CALLBACK door_wnd_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    auto* app = reinterpret_cast<DoorApp*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    switch (msg) {
        case WM_NCCREATE: {
            auto* cs = reinterpret_cast<CREATESTRUCTW*>(lp);
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(cs->lpCreateParams));
            return TRUE;
        }
        case WM_CREATE: {
            if (!app) return -1;
            app->hwnd = hwnd;
            BOOL dark = TRUE;
            DwmSetWindowAttribute(hwnd, 20, &dark, sizeof(dark));

            app->font_title = CreateFontW(-24, 0, 0, 0, FW_BOLD, FALSE, FALSE, FALSE,
                DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY, DEFAULT_PITCH, L"Segoe UI");
            app->font_bold = CreateFontW(-13, 0, 0, 0, FW_SEMIBOLD, FALSE, FALSE, FALSE,
                DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY, DEFAULT_PITCH, L"Segoe UI");
            app->font_ui = CreateFontW(-13, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
                DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY, DEFAULT_PITCH, L"Segoe UI");
            app->font_mono = CreateFontW(-13, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
                DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY, FIXED_PITCH, L"Consolas");
            app->brush_bg = CreateSolidBrush(COL_BG);
            app->brush_field = CreateSolidBrush(COL_FIELD);

            struct BtnSpec { int id; const wchar_t* label; };
            const BtnSpec specs[] = {
                { BTN_TEST_ALL,  L"TEST ALL  (Dry-Run, No Mutate)" },
                { BTN_QOL_RUN,   L"ANTI-OEM + W11 QOL v2  (Apply)" },
                { BTN_DNS_RUN,   L"DNS SWITCHER 1.1.1.1  (Reversible)" },
                { BTN_APPS_TEST, L"APP-PACK PREVIEW  (sre-essentials)" },
                { BTN_AUDIT,     L"EXPORT AUDIT REPORT  (HTML+JSON)" },
                { BTN_PALETTE,   L"DESK PALETTE  (Alt+Space 0-VRAM)" },
                { BTN_RESTORE,   L"RESTORE EVERYTHING  (restore.json)" },
                { BTN_WPF_DOOR,  L"OPEN POWER USER WPF CONSOLE" },
                { BTN_SCAN,      L"REFRESH NATIVE SCAN" },
                { BTN_STOP,      L"STOP ACTIVE WORKER" }
            };
            for (const auto& s : specs) {
                CreateWindowExW(0, L"BUTTON", s.label,
                    WS_CHILD | WS_VISIBLE | BS_OWNERDRAW,
                    0, 0, 100, 32, hwnd, reinterpret_cast<HMENU>(static_cast<INT_PTR>(s.id)), nullptr, nullptr);
            }

            app->log_edit = CreateWindowExW(WS_EX_CLIENTEDGE, L"EDIT", L"",
                WS_CHILD | WS_VISIBLE | WS_VSCROLL | ES_MULTILINE | ES_AUTOVSCROLL | ES_READONLY,
                0, 0, 100, 100, hwnd, reinterpret_cast<HMENU>(static_cast<INT_PTR>(CTRL_LOG_EDIT)), nullptr, nullptr);
            SendMessageW(app->log_edit, WM_SETFONT, reinterpret_cast<WPARAM>(app->font_mono), TRUE);
            SendMessageW(app->log_edit, EM_SETLIMITTEXT, 0, 0);

            app->set_buttons_enabled(true);
            layout_controls(hwnd, app);
            app->append_log_ui(L"Reclaim11 Native Win32 Door (C++17 | 0.0 MB VRAM | Old Glory Dark Mode)\r\n");
            app->append_log_ui(L"Kit root: " + (app->kit_root.empty() ? L"(not found)" : app->kit_root.wstring()) + L"\r\n");
            app->refresh_status_and_log();
            return 0;
        }
        case WM_SIZE:
            if (app) layout_controls(hwnd, app);
            return 0;
        case WM_CTLCOLORSTATIC:
        case WM_CTLCOLOREDIT: {
            if (app && reinterpret_cast<HWND>(lp) == app->log_edit) {
                HDC hdc = reinterpret_cast<HDC>(wp);
                SetTextColor(hdc, RGB(215, 226, 240));
                SetBkColor(hdc, COL_FIELD);
                return reinterpret_cast<LRESULT>(app->brush_field);
            }
            break;
        }
        case WM_DRAWITEM: {
            if (app) {
                auto* dis = reinterpret_cast<const DRAWITEMSTRUCT*>(lp);
                if (dis->CtlType == ODT_BUTTON) {
                    draw_button(dis, app);
                    return TRUE;
                }
            }
            break;
        }
        case WM_PAINT: {
            PAINTSTRUCT ps{};
            HDC hdc = BeginPaint(hwnd, &ps);
            if (app) {
                RECT cr{};
                GetClientRect(hwnd, &cr);
                FillRect(hdc, &cr, app->brush_bg);

                RECT stripe{0, 0, cr.right, 4};
                HBRUSH cr_br = CreateSolidBrush(COL_CRIMSON);
                FillRect(hdc, &stripe, cr_br);
                RECT pill{20, 18, 25, 44};
                FillRect(hdc, &pill, cr_br);
                DeleteObject(cr_br);

                SetBkMode(hdc, TRANSPARENT);
                RECT trc{36, 14, cr.right - 20, 46};
                SetTextColor(hdc, COL_INK);
                HGDIOBJ of = SelectObject(hdc, app->font_title);
                DrawTextW(hdc, L"Reclaim11  //  Native C++ Win32 Door", -1, &trc, DT_LEFT | DT_VCENTER | DT_SINGLELINE);

                RECT subrc{36, 46, cr.right - 20, 66};
                SetTextColor(hdc, COL_MUTED);
                SelectObject(hdc, app->font_ui);
                DrawTextW(hdc, L"0.0 MB VRAM | Typed restore.json rollback | Offline WinPE kill-pass | Verifiable SHA-256 audit", -1, &subrc, DT_LEFT | DT_VCENTER | DT_SINGLELINE);
                SelectObject(hdc, of);

                int total_w = std::max(720, static_cast<int>(cr.right - cr.left) - 40);
                int gap = 10;
                int card_w = (total_w - gap * 4) / 5;
                int y = 76;
                int ch = 58;
                draw_stat_card(hdc, app, 20 + (card_w + gap) * 0, y, card_w, ch, L"OS PIN", app->status.os_pin, COL_INK);
                draw_stat_card(hdc, app, 20 + (card_w + gap) * 1, y, card_w, ch, L"FIREWALL GUARD",
                    app->status.firewall_ok ? L"BFE + mpssvc OK" : L"CHECK", app->status.firewall_ok ? COL_OK : COL_WARN);
                draw_stat_card(hdc, app, 20 + (card_w + gap) * 2, y, card_w, ch, L"SECURE BOOT",
                    app->status.secure_boot_avail ? (app->status.secure_boot_on ? L"ON (ELAM gated)" : L"OFF") : L"N/A", COL_BLUE);
                draw_stat_card(hdc, app, 20 + (card_w + gap) * 3, y, card_w, ch, L"WINPE / WPBT",
                    std::wstring(app->status.winpe_receipt ? L"PE OK" : L"No PE") + L" / " + (app->status.wpbt_blocked ? L"WPBT OFF" : L"Stock"),
                    app->status.wpbt_blocked ? COL_OK : COL_MUTED);
                draw_stat_card(hdc, app, 20 + (card_w + gap) * 4, y, card_w, ch, L"BACKUPS / ADMIN",
                    std::to_wstring(app->status.backup_count) + L" receipt(s) | " + (app->status.admin ? L"ADMIN" : L"USER"),
                    app->status.admin ? COL_OK : COL_WARN);
            }
            EndPaint(hwnd, &ps);
            return 0;
        }
        case WM_APP_LOG_LINE: {
            auto* payload = reinterpret_cast<std::wstring*>(lp);
            if (payload) {
                if (app) app->append_log_ui(*payload);
                delete payload;
            }
            return 0;
        }
        case WM_APP_WORK_DONE: {
            if (app) {
                app->busy.store(false);
                app->set_buttons_enabled(true);
                app->refresh_status_and_log();
            }
            return 0;
        }
        case WM_COMMAND: {
            if (!app) break;
            int id = LOWORD(wp);
            switch (id) {
                case BTN_TEST_ALL:
                    app->run_pwsh_worker(L"TEST ALL (No Mutate)", L"ps1\\Reclaim11.ps1", { L"-Test" });
                    return 0;
                case BTN_QOL_RUN:
                    if (MessageBoxW(hwnd,
                        L"Apply Anti-OEM + W11 QoL Pack v2 (WPBT block, Recall/Copilot off, Classic W10 context menu, Explorer/StickyKeys fixes)?\n\nTyped restore.json backup is written first.",
                        L"Reclaim11 QoL Pack v2", MB_YESNO | MB_ICONWARNING) == IDYES) {
                        app->run_pwsh_worker(L"ANTI-OEM + W11 QOL v2", L"ps1\\qol_pack.ps1", {});
                    }
                    return 0;
                case BTN_DNS_RUN:
                    if (MessageBoxW(hwnd,
                        L"Switch connected physical adapters to Cloudflare DNS (1.1.1.1 / 1.0.0.1)?\n\nVirtual/Tailscale adapters are skipped. Prior DNS/DHCP state is backed up to restore.json first.",
                        L"Reclaim11 DNS Switcher", MB_YESNO | MB_ICONWARNING) == IDYES) {
                        app->run_pwsh_worker(L"DNS SWITCHER (Cloudflare 1.1.1.1)", L"ps1\\dns_tune.ps1", { L"-Provider", L"Cloudflare" });
                    }
                    return 0;
                case BTN_APPS_TEST:
                    app->run_pwsh_worker(L"APP-PACK DRY-RUN (sre-essentials)", L"ps1\\apps_pack.ps1", { L"-Profile", L"sre-essentials", L"-WhatIf" });
                    return 0;
                case BTN_AUDIT:
                    app->run_pwsh_worker(L"VERIFIABLE SRE AUDIT EXPORT (Read-Only)", L"ps1\\audit_report.ps1", {});
                    return 0;
                case BTN_PALETTE: {
                    fs::path pal = find_desk_palette_exe(app->kit_root);
                    if (pal.empty()) {
                        app->append_log_ui(L"[INFO] desk-palette.exe not found. Build it with .\\scripts\\Build-DeskPalette.ps1\r\n");
                    } else {
                        ShellExecuteW(hwnd, L"open", pal.c_str(), nullptr, pal.parent_path().c_str(), SW_HIDE);
                        app->append_log_ui(L"[OK] Launched Desk Palette (Alt+Space, 0.0 MB VRAM): " + pal.wstring() + L"\r\n");
                    }
                    return 0;
                }
                case BTN_RESTORE:
                    if (MessageBoxW(hwnd,
                        L"Restore all backed-up Reclaim11 changes (Xbox, telemetry, NIC, latency, QoL, DNS, App-Pack, Safe) from C:\\reclaim11\\backup\\*\\restore.json?",
                        L"Reclaim11 Restore Everything", MB_YESNO | MB_ICONWARNING) == IDYES) {
                        app->run_pwsh_worker(L"RESTORE EVERYTHING", L"ps1\\restore.ps1", {});
                    }
                    return 0;
                case BTN_WPF_DOOR: {
                    fs::path ps1 = app->kit_root / L"ps1" / L"Reclaim11.ps1";
                    if (!app->pwsh_path.empty() && fs::is_regular_file(ps1)) {
                        std::wstring args = L"-STA -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File " + quote_win32_arg(ps1.wstring());
                        ShellExecuteW(hwnd, L"open", app->pwsh_path.c_str(), args.c_str(), app->kit_root.c_str(), SW_HIDE);
                        app->append_log_ui(L"[OK] Opened Power User WPF Console.\r\n");
                    }
                    return 0;
                }
                case BTN_SCAN:
                    app->refresh_status_and_log();
                    return 0;
                case BTN_STOP:
                    app->stop_active_work();
                    app->append_log_ui(L"[STOP] Terminated active worker job.\r\n");
                    return 0;
                default:
                    break;
            }
            break;
        }
        case WM_CLOSE:
            if (app) app->stop_active_work();
            DestroyWindow(hwnd);
            return 0;
        case WM_DESTROY:
            PostQuitMessage(0);
            return 0;
        default:
            break;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

void write_std_handle(DWORD which, const std::string& msg) {
    HANDLE h = GetStdHandle(which);
    if (h && h != INVALID_HANDLE_VALUE) {
        DWORD written = 0;
        WriteFile(h, msg.data(), static_cast<DWORD>(msg.size()), &written, nullptr);
    }
}

int run_self_test() {
    int passed = 0;
    auto check = [&](bool cond, const char* msg) {
        if (!cond) {
            write_std_handle(STD_ERROR_HANDLE, std::string("FAIL: ") + msg + "\n");
            std::exit(1);
        }
        ++passed;
    };

    check(quote_win32_arg(L"simple") == L"simple", "plain arg quoting");
    check(quote_win32_arg(L"with space") == L"\"with space\"", "space arg quoting");
    check(quote_win32_arg(L"a\"b") == L"\"a\\\"b\"", "embedded quote escaping");
    check(quote_win32_arg(L"C:\\path with space\\") == L"\"C:\\path with space\\\\\"", "trailing backslash escaping");
    check(is_windowsapps_stub(L"C:\\Users\\x\\AppData\\Local\\Microsoft\\WindowsApps\\pwsh.exe"), "reject WindowsApps stub");
    check(!is_windowsapps_stub(L"C:\\pwsh\\pwsh.exe"), "accept C:\\pwsh\\pwsh.exe");
    check(format_os_pin(L"EnterpriseS", L"26100", 1742, true) == L"EnterpriseS/26100.1742", "os_pin formatting with UBR");
    check(format_os_pin(L"Pro", L"26100", 0, false) == L"Pro/26100", "os_pin formatting without UBR");

    std::wstring pwsh = resolve_pwsh_path();
    check(!pwsh.empty() && !is_windowsapps_stub(pwsh), "resolved real PowerShell binary");

    wchar_t exe_buf[MAX_PATH]{};
    GetModuleFileNameW(nullptr, exe_buf, MAX_PATH);
    fs::path kit = resolve_kit_root(fs::path(exe_buf).parent_path());
    check(!kit.empty() && fs::exists(kit / L"catalog.json"), "resolved Reclaim11 kit root with catalog.json");

    NativeHostStatus st = collect_native_status();
    check(!st.os_pin.empty() && st.os_pin != L"(unknown)", "native read-only os_pin probe");

    std::string out = "PASS reclaim11-door self-test (" + std::to_string(passed) +
                      " checks, 0-VRAM native Win32, mutate=false)\n";
    write_std_handle(STD_OUTPUT_HANDLE, out);
    return 0;
}

} // namespace

int WINAPI wWinMain(HINSTANCE hinst, HINSTANCE, PWSTR, int show_cmd) {
    int argc = 0;
    LPWSTR* argv = CommandLineToArgvW(GetCommandLineW(), &argc);
    bool self_test = false;
    bool no_elevate = false;
    if (argv) {
        for (int i = 1; i < argc; ++i) {
            std::wstring arg(argv[i]);
            if (arg == L"--self-test") self_test = true;
            if (arg == L"--no-elevate") no_elevate = true;
        }
        LocalFree(argv);
    }
    if (self_test) {
        return run_self_test();
    }

    wchar_t exe_buf[MAX_PATH]{};
    GetModuleFileNameW(nullptr, exe_buf, MAX_PATH);
    if (!no_elevate && !is_process_admin()) {
        HINSTANCE rc = ShellExecuteW(nullptr, L"runas", exe_buf, L"--no-elevate", nullptr, SW_SHOWNORMAL);
        if (reinterpret_cast<INT_PTR>(rc) > 32) {
            return 0;
        }
    }
    DoorApp app{};
    app.kit_root = resolve_kit_root(fs::path(exe_buf).parent_path());
    app.pwsh_path = resolve_pwsh_path();

    WNDCLASSEXW wc{};
    wc.cbSize = sizeof(wc);
    wc.lpfnWndProc = door_wnd_proc;
    wc.hInstance = hinst;
    wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    wc.hbrBackground = CreateSolidBrush(COL_BG);
    wc.lpszClassName = L"Reclaim11NativeDoorClass";
    if (!RegisterClassExW(&wc)) return 1;

    HWND hwnd = CreateWindowExW(
        0, wc.lpszClassName, L"Reclaim11 — Native C++ Win32 Door",
        WS_OVERLAPPEDWINDOW, CW_USEDEFAULT, CW_USEDEFAULT, 1080, 680,
        nullptr, nullptr, hinst, &app);
    if (!hwnd) return 1;

    ShowWindow(hwnd, show_cmd ? show_cmd : SW_SHOW);
    UpdateWindow(hwnd);

    MSG msg{};
    while (GetMessageW(&msg, nullptr, 0, 0) > 0) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }
    return 0;
}
