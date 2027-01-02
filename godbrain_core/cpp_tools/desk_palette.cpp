#define UNICODE
#define _UNICODE
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <shellapi.h>
#include <winhttp.h>
#include <wincodec.h>
#include <wrl/client.h>
#include "../cpp_kernel/json.hpp"

#include <algorithm>
#include <atomic>
#include <cctype>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <cwctype>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <memory>
#include <mutex>
#include <sstream>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

using json = nlohmann::json;
namespace fs = std::filesystem;

namespace {

constexpr UINT WM_APP_TRAY       = WM_APP + 1;
constexpr UINT WM_APP_ASYNC_DONE = WM_APP + 2;
constexpr UINT WM_APP_SHOW_PAL   = WM_APP + 3;
constexpr UINT_PTR TIMER_DEBOUNCE = 101;
constexpr int HOTKEY_ID = 1;
constexpr int CTRL_INPUT = 201;
constexpr int CTRL_DETAIL = 202;
constexpr int TRAY_CMD_OPEN = 301;
constexpr int TRAY_CMD_QUIT = 302;

constexpr int PAL_WIDTH = 720;
constexpr int INPUT_HEIGHT = 48;
constexpr int HINT_HEIGHT = 24;
constexpr int ROW_HEIGHT = 42;
constexpr int MAX_VISIBLE_ROWS = 8;
constexpr int DETAIL_HEIGHT = 240;

constexpr COLORREF COL_BG      = RGB(10, 17, 28);
constexpr COLORREF COL_FIELD   = RGB(7, 13, 22);
constexpr COLORREF COL_PANEL   = RGB(18, 32, 51);
constexpr COLORREF COL_SEL     = RGB(27, 46, 75);
constexpr COLORREF COL_BORDER  = RGB(32, 52, 82);
constexpr COLORREF COL_ACCENT  = RGB(191, 10, 48);
constexpr COLORREF COL_INK     = RGB(244, 246, 248);
constexpr COLORREF COL_MUTED   = RGB(143, 164, 196);
constexpr COLORREF COL_BADGE   = RGB(102, 217, 239);
constexpr COLORREF COL_OK      = RGB(46, 204, 113);

struct ScopedHandle {
    HANDLE h = nullptr;
    ScopedHandle() = default;
    explicit ScopedHandle(HANDLE v) : h(v) {}
    ~ScopedHandle() { if (h && h != INVALID_HANDLE_VALUE) CloseHandle(h); }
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

struct ScopedWinHttp {
    HINTERNET h = nullptr;
    explicit ScopedWinHttp(HINTERNET v = nullptr) : h(v) {}
    ~ScopedWinHttp() { if (h) WinHttpCloseHandle(h); }
    ScopedWinHttp(const ScopedWinHttp&) = delete;
    ScopedWinHttp& operator=(const ScopedWinHttp&) = delete;
};

std::string wide_to_utf8(const std::wstring& ws) {
    if (ws.empty()) return {};
    int n = WideCharToMultiByte(CP_UTF8, 0, ws.data(), static_cast<int>(ws.size()), nullptr, 0, nullptr, nullptr);
    if (n <= 0) return {};
    std::string out(static_cast<size_t>(n), '\0');
    WideCharToMultiByte(CP_UTF8, 0, ws.data(), static_cast<int>(ws.size()), out.data(), n, nullptr, nullptr);
    return out;
}

std::wstring utf8_to_wide(const std::string& s) {
    if (s.empty()) return {};
    int n = MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), nullptr, 0);
    if (n <= 0) return {};
    std::wstring out(static_cast<size_t>(n), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), out.data(), n);
    return out;
}

std::wstring trim_w(const std::wstring& s) {
    size_t a = 0;
    while (a < s.size() && iswspace(s[a])) ++a;
    size_t b = s.size();
    while (b > a && iswspace(s[b - 1])) --b;
    return s.substr(a, b - a);
}

std::string trim_a(const std::string& s) {
    size_t a = 0;
    while (a < s.size() && std::isspace(static_cast<unsigned char>(s[a]))) ++a;
    size_t b = s.size();
    while (b > a && std::isspace(static_cast<unsigned char>(s[b - 1]))) --b;
    return s.substr(a, b - a);
}

std::wstring lower_w(std::wstring s) {
    for (wchar_t& c : s) c = static_cast<wchar_t>(towlower(c));
    return s;
}

std::string lower_a(std::string s) {
    for (char& c : s) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    return s;
}

std::wstring quote_always(const std::wstring& arg) {
    std::wstring out = L"\"";
    size_t slashes = 0;
    for (wchar_t c : arg) {
        if (c == L'\\') { ++slashes; continue; }
        if (c == L'"') {
            out.append(slashes * 2 + 1, L'\\');
            out += L'"';
        } else {
            out.append(slashes, L'\\');
            out += c;
        }
        slashes = 0;
    }
    out.append(slashes * 2, L'\\');
    out += L'"';
    return out;
}

std::wstring quote_arg(const std::wstring& arg) {
    if (!arg.empty() && arg.find_first_of(L" \t\"") == std::wstring::npos) {
        return arg;
    }
    return quote_always(arg);
}

std::wstring normalize_crlf(const std::wstring& in) {
    std::wstring out;
    out.reserve(in.size() + 32);
    for (size_t i = 0; i < in.size(); ++i) {
        if (in[i] == L'\n' && (i == 0 || in[i - 1] != L'\r')) out += L"\r\n";
        else out += in[i];
    }
    return out;
}

std::wstring get_env_w(const wchar_t* name) {
    DWORD n = GetEnvironmentVariableW(name, nullptr, 0);
    if (n > 1) {
        std::wstring val(static_cast<size_t>(n - 1), L'\0');
        DWORD got = GetEnvironmentVariableW(name, val.data(), n);
        if (got > 0) {
            val.resize(got);
            return val;
        }
    }
    // Fallback to HKCU\Environment so tokens set at User scope work from Explorer launches.
    DWORD bytes = 0;
    DWORD type = 0;
    if (RegGetValueW(HKEY_CURRENT_USER, L"Environment", name, RRF_RT_REG_SZ | RRF_RT_REG_EXPAND_SZ,
                     &type, nullptr, &bytes) == ERROR_SUCCESS && bytes > sizeof(wchar_t)) {
        std::wstring val(bytes / sizeof(wchar_t), L'\0');
        if (RegGetValueW(HKEY_CURRENT_USER, L"Environment", name, RRF_RT_REG_SZ | RRF_RT_REG_EXPAND_SZ,
                         &type, val.data(), &bytes) == ERROR_SUCCESS) {
            while (!val.empty() && val.back() == L'\0') val.pop_back();
            return val;
        }
    }
    return {};
}

std::wstring get_exe_dir() {
    wchar_t buf[MAX_PATH * 2]{};
    DWORD n = GetModuleFileNameW(nullptr, buf, static_cast<DWORD>(std::size(buf)));
    if (n == 0) return L".";
    return fs::path(std::wstring(buf, n)).parent_path().wstring();
}

std::wstring get_repo_root() {
    fs::path dir(get_exe_dir());
    // Expected: <repo>\godbrain_core\cpp_tools\desk-palette.exe
    fs::path cand = dir.parent_path().parent_path();
    if (fs::exists(cand / L"AGENTS.md")) return cand.wstring();
    return dir.wstring();
}

void copy_to_clipboard(HWND owner, const std::wstring& text) {
    if (text.empty()) return;
    if (!OpenClipboard(owner)) return;
    EmptyClipboard();
    size_t bytes = (text.size() + 1) * sizeof(wchar_t);
    HGLOBAL mem = GlobalAlloc(GMEM_MOVEABLE, bytes);
    if (mem) {
        void* dst = GlobalLock(mem);
        if (dst) {
            std::memcpy(dst, text.c_str(), bytes);
            GlobalUnlock(mem);
            if (!SetClipboardData(CF_UNICODETEXT, mem)) {
                GlobalFree(mem);
            }
        } else {
            GlobalFree(mem);
        }
    }
    CloseClipboard();
}

// ---------- Captured child process (exact handle list, Job Object, timeout, capped stdout) ----------
struct ProcOutput {
    bool ok = false;
    DWORD exit_code = 1;
    std::string stdout_text;
    std::string error;
};

std::mutex g_spawn_mu;

ProcOutput run_child_capture_cmdline(const std::wstring& exe, const std::wstring& cmdline,
                                     DWORD timeout_ms = 3000, size_t max_bytes = 262144) {
    ProcOutput res;
    if (GetFileAttributesW(exe.c_str()) == INVALID_FILE_ATTRIBUTES) {
        res.error = "Executable not found: " + wide_to_utf8(exe);
        return res;
    }

    ScopedHandle read_pipe;
    ScopedHandle write_pipe;
    ScopedHandle proc;
    ScopedHandle thr;
    ScopedHandle job;

    {
        // Serialize pipe creation + CreateProcessW so no unrelated thread's inheritable handle leaks.
        std::lock_guard<std::mutex> lk(g_spawn_mu);

        SECURITY_ATTRIBUTES sa{};
        sa.nLength = sizeof(sa);
        sa.bInheritHandle = TRUE;
        HANDLE r_raw = nullptr, w_raw = nullptr;
        if (!CreatePipe(&r_raw, &w_raw, &sa, 0)) {
            res.error = "CreatePipe failed";
            return res;
        }
        read_pipe.h = r_raw;
        write_pipe.h = w_raw;
        SetHandleInformation(read_pipe.h, HANDLE_FLAG_INHERIT, 0);

        SIZE_T attr_size = 0;
        InitializeProcThreadAttributeList(nullptr, 1, 0, &attr_size);
        std::vector<BYTE> attr_buf(attr_size);
        auto* attr_list = reinterpret_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(attr_buf.data());
        bool has_attr = (attr_size > 0 && InitializeProcThreadAttributeList(attr_list, 1, 0, &attr_size) != FALSE);
        HANDLE inherit_handles[1] = {write_pipe.h};
        if (has_attr) {
            if (!UpdateProcThreadAttribute(attr_list, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
                                           inherit_handles, sizeof(inherit_handles), nullptr, nullptr)) {
                DeleteProcThreadAttributeList(attr_list);
                has_attr = false;
            }
        }

        std::vector<wchar_t> mutable_cmd(cmdline.begin(), cmdline.end());
        mutable_cmd.push_back(L'\0');

        STARTUPINFOEXW si{};
        si.StartupInfo.cb = has_attr ? sizeof(STARTUPINFOEXW) : sizeof(STARTUPINFOW);
        si.StartupInfo.dwFlags = STARTF_USESTDHANDLES | STARTF_USESHOWWINDOW;
        si.StartupInfo.wShowWindow = SW_HIDE;
        si.StartupInfo.hStdOutput = write_pipe.h;
        si.StartupInfo.hStdError = write_pipe.h;
        si.StartupInfo.hStdInput = nullptr;
        si.lpAttributeList = has_attr ? attr_list : nullptr;

        DWORD flags = CREATE_NO_WINDOW | CREATE_SUSPENDED | (has_attr ? EXTENDED_STARTUPINFO_PRESENT : 0);
        PROCESS_INFORMATION pi{};
        BOOL started = CreateProcessW(
            exe.c_str(), mutable_cmd.data(), nullptr, nullptr, TRUE,
            flags, nullptr, nullptr, &si.StartupInfo, &pi);

        if (has_attr) DeleteProcThreadAttributeList(attr_list);
        CloseHandle(write_pipe.h);
        write_pipe.h = nullptr;

        if (!started) {
            res.error = "CreateProcessW failed (" + std::to_string(GetLastError()) + ")";
            return res;
        }
        proc.h = pi.hProcess;
        thr.h = pi.hThread;

        job.h = CreateJobObjectW(nullptr, nullptr);
        if (job.h) {
            JOBOBJECT_EXTENDED_LIMIT_INFORMATION jeli{};
            jeli.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            SetInformationJobObject(job.h, JobObjectExtendedLimitInformation, &jeli, sizeof(jeli));
            AssignProcessToJobObject(job.h, proc.h);
        }
        ResumeThread(thr.h);
    }

    std::string collected;
    std::thread reader([&]() {
        char buf[4096];
        DWORD got = 0;
        while (ReadFile(read_pipe.h, buf, sizeof(buf), &got, nullptr) && got > 0) {
            if (collected.size() < max_bytes) {
                size_t take = std::min(static_cast<size_t>(got), max_bytes - collected.size());
                collected.append(buf, take);
            }
        }
    });

    DWORD waited = WaitForSingleObject(proc.h, timeout_ms);
    if (waited == WAIT_TIMEOUT) {
        if (job.h) TerminateJobObject(job.h, 124);
        TerminateProcess(proc.h, 124);
        WaitForSingleObject(proc.h, 500);
        res.error = "Timed out";
    }
    if (reader.joinable()) reader.join();

    DWORD code = 1;
    GetExitCodeProcess(proc.h, &code);
    res.exit_code = code;
    res.stdout_text = std::move(collected);
    res.ok = (waited == WAIT_OBJECT_0 && code == 0);
    if (!res.ok && res.error.empty()) {
        res.error = "Exit code " + std::to_string(code);
    }
    return res;
}

ProcOutput run_child_capture(const std::wstring& exe, const std::vector<std::wstring>& args,
                             DWORD timeout_ms = 3000, size_t max_bytes = 262144) {
    std::wstring cmd = quote_always(exe);
    for (const auto& a : args) {
        cmd += L" ";
        cmd += quote_arg(a);
    }
    return run_child_capture_cmdline(exe, cmd, timeout_ms, max_bytes);
}

// ---------- Data model ----------
enum class ItemKind {
    Action,
    File,
    SshHost,
    Service,
    ErrorCode,
    MonitorCmd,
    VaultTrigger,
    AaiTrigger,
    Info,
};

struct PaletteItem {
    ItemKind kind = ItemKind::Info;
    std::wstring badge;
    std::wstring title;
    std::wstring subtitle;
    std::wstring payload;      // path / ssh alias / service name / monitor args / query
    std::wstring detail_text;  // full text for copy or detail pane
    bool accent_green = false;
};

// ---------- SSH config parser ----------
struct SshEntry {
    std::string alias;
    std::string hostname;
    std::string user;
    std::string port;
};

bool is_safe_ssh_alias(const std::string& alias) {
    if (alias.empty() || alias.size() > 128) return false;
    if (alias[0] == '-') return false;
    for (unsigned char c : alias) {
        if (!(std::isalnum(c) || c == '.' || c == '_' || c == '-')) return false;
    }
    return true;
}

std::vector<SshEntry> parse_ssh_config_text(const std::string& content) {
    std::vector<SshEntry> entries;
    std::istringstream iss(content);
    std::string line;
    std::vector<size_t> active_indices;

    while (std::getline(iss, line)) {
        size_t hash = line.find('#');
        if (hash != std::string::npos) line = line.substr(0, hash);
        line = trim_a(line);
        if (line.empty()) continue;

        // Split key and value (whitespace or '=')
        size_t sep = 0;
        while (sep < line.size() && !std::isspace(static_cast<unsigned char>(line[sep])) && line[sep] != '=') ++sep;
        std::string key = lower_a(line.substr(0, sep));
        while (sep < line.size() && (std::isspace(static_cast<unsigned char>(line[sep])) || line[sep] == '=')) ++sep;
        std::string val = trim_a(line.substr(sep));
        if (val.empty()) continue;

        if (key == "host") {
            active_indices.clear();
            std::istringstream hss(val);
            std::string tok;
            while (hss >> tok) {
                if (tok.find('*') != std::string::npos || tok.find('?') != std::string::npos || tok[0] == '!') continue;
                if (!is_safe_ssh_alias(tok)) continue;
                SshEntry e;
                e.alias = tok;
                active_indices.push_back(entries.size());
                entries.push_back(std::move(e));
            }
        } else if (key == "hostname") {
            for (size_t idx : active_indices) if (entries[idx].hostname.empty()) entries[idx].hostname = val;
        } else if (key == "user") {
            for (size_t idx : active_indices) if (entries[idx].user.empty()) entries[idx].user = val;
        } else if (key == "port") {
            for (size_t idx : active_indices) if (entries[idx].port.empty()) entries[idx].port = val;
        }
    }
    return entries;
}

std::vector<SshEntry> load_user_ssh_config() {
    std::wstring home = get_env_w(L"USERPROFILE");
    if (home.empty()) return {};
    fs::path cfg = fs::path(home) / L".ssh" / L"config";
    std::ifstream ifs(cfg, std::ios::binary);
    if (!ifs) return {};
    std::ostringstream ss;
    ss << ifs.rdbuf();
    return parse_ssh_config_text(ss.str());
}

// ---------- Windows Services (read-only SCM) ----------
struct ServiceEntry {
    std::wstring name;
    std::wstring display;
    DWORD state = 0;
    DWORD pid = 0;
};

std::wstring service_state_label(DWORD state) {
    switch (state) {
        case SERVICE_RUNNING: return L"Running";
        case SERVICE_STOPPED: return L"Stopped";
        case SERVICE_PAUSED: return L"Paused";
        case SERVICE_START_PENDING: return L"Starting";
        case SERVICE_STOP_PENDING: return L"Stopping";
        default: return L"Other";
    }
}

std::vector<ServiceEntry> query_services_readonly() {
    std::vector<ServiceEntry> out;
    ScopedScHandle scm(OpenSCManagerW(nullptr, nullptr, SC_MANAGER_ENUMERATE_SERVICE));
    if (!scm.h) return out;

    DWORD needed = 0, count = 0, resume = 0;
    EnumServicesStatusExW(scm.h, SC_ENUM_PROCESS_INFO, SERVICE_WIN32, SERVICE_STATE_ALL,
                          nullptr, 0, &needed, &count, &resume, nullptr);
    if (GetLastError() != ERROR_MORE_DATA || needed == 0 || needed > 16 * 1024 * 1024) return out;

    std::vector<BYTE> buf(needed);
    if (!EnumServicesStatusExW(scm.h, SC_ENUM_PROCESS_INFO, SERVICE_WIN32, SERVICE_STATE_ALL,
                               buf.data(), needed, &needed, &count, &resume, nullptr)) {
        return out;
    }
    const auto* arr = reinterpret_cast<const ENUM_SERVICE_STATUS_PROCESSW*>(buf.data());
    out.reserve(count);
    for (DWORD i = 0; i < count; ++i) {
        ServiceEntry e;
        e.name = arr[i].lpServiceName ? arr[i].lpServiceName : L"";
        e.display = arr[i].lpDisplayName ? arr[i].lpDisplayName : L"";
        e.state = arr[i].ServiceStatusProcess.dwCurrentState;
        e.pid = arr[i].ServiceStatusProcess.dwProcessId;
        out.push_back(std::move(e));
    }
    return out;
}

// ---------- Windows Error Code / HRESULT / NTSTATUS lookup ----------
struct KnownErr {
    uint32_t code;
    const wchar_t* sym;
    const wchar_t* note;
};

const KnownErr kKnownErrors[] = {
    {0x00000000u, L"ERROR_SUCCESS / S_OK", L"Operation completed successfully."},
    {0x00000002u, L"ERROR_FILE_NOT_FOUND", L"The system cannot find the file specified."},
    {0x00000005u, L"ERROR_ACCESS_DENIED", L"Access is denied."},
    {0x00000020u, L"ERROR_SHARING_VIOLATION", L"File is being used by another process."},
    {0x00000057u, L"ERROR_INVALID_PARAMETER", L"The parameter is incorrect."},
    {0x00000424u, L"ERROR_SERVICE_DOES_NOT_EXIST", L"The specified service does not exist as an installed service."},
    {0x00000422u, L"ERROR_SERVICE_DISABLED", L"The service cannot be started because it is disabled."},
    {0x000005B4u, L"ERROR_TIMEOUT", L"This operation returned because the timeout period expired."},
    {0x80004005u, L"E_FAIL", L"Unspecified failure."},
    {0x80070005u, L"E_ACCESSDENIED", L"General access denied error."},
    {0x80070057u, L"E_INVALIDARG", L"One or more arguments are not valid."},
    {0x80070424u, L"HRESULT_FROM_WIN32(ERROR_SERVICE_DOES_NOT_EXIST)", L"Required Windows service is missing (e.g. DoSvc / wuauserv)."},
    {0x80070422u, L"HRESULT_FROM_WIN32(ERROR_SERVICE_DISABLED)", L"Service is disabled."},
    {0x800706BAu, L"RPC_S_SERVER_UNAVAILABLE", L"The RPC server is unavailable."},
    {0xC0000005u, L"STATUS_ACCESS_VIOLATION", L"Memory access violation (invalid pointer / bad read or write)."},
    {0xC0000022u, L"STATUS_ACCESS_DENIED", L"NTSTATUS access denied."},
    {0xC00000FDu, L"STATUS_STACK_OVERFLOW", L"Thread stack overflow."},
    {0xC0000135u, L"STATUS_DLL_NOT_FOUND", L"A required DLL could not be located."},
    {0xC0000409u, L"STATUS_STACK_BUFFER_OVERRUN", L"Fast-fail / security check failure (__fastfail / GS)."},
    {0xC0000034u, L"STATUS_OBJECT_NAME_NOT_FOUND", L"Object name not found in NT namespace."},
};

bool parse_error_code_number(const std::wstring& raw, uint32_t& out_code) {
    std::wstring s = trim_w(raw);
    if (s.empty()) return false;
    try {
        size_t pos = 0;
        if (s.size() > 2 && s[0] == L'0' && (s[1] == L'x' || s[1] == L'X')) {
            unsigned long long v = std::stoull(s.substr(2), &pos, 16);
            if (pos != s.size() - 2 || v > 0xFFFFFFFFULL) return false;
            out_code = static_cast<uint32_t>(v);
            return true;
        }
        if (s[0] == L'-') {
            long long v = std::stoll(s, &pos, 10);
            if (pos != s.size() || v < INT32_MIN || v > INT32_MAX) return false;
            out_code = static_cast<uint32_t>(static_cast<int32_t>(v));
            return true;
        }
        // Check pure decimal vs bare 8-char hex (like 80070424 or C0000005)
        bool all_dec = std::all_of(s.begin(), s.end(), [](wchar_t c) { return c >= L'0' && c <= L'9'; });
        bool all_hex = std::all_of(s.begin(), s.end(), [](wchar_t c) { return iswxdigit(c) != 0; });
        bool has_hex_letter = std::any_of(s.begin(), s.end(), [](wchar_t c) {
            wchar_t lc = static_cast<wchar_t>(towlower(c));
            return lc >= L'a' && lc <= L'f';
        });
        if (has_hex_letter && all_hex && s.size() <= 8) {
            unsigned long long v = std::stoull(s, &pos, 16);
            if (pos == s.size() && v <= 0xFFFFFFFFULL) {
                out_code = static_cast<uint32_t>(v);
                return true;
            }
        }
        if (all_dec) {
            unsigned long long v = std::stoull(s, &pos, 10);
            if (pos == s.size() && v <= 0xFFFFFFFFULL) {
                out_code = static_cast<uint32_t>(v);
                return true;
            }
        }
    } catch (...) {
        return false;
    }
    return false;
}

std::wstring format_win_message(uint32_t code, HMODULE module = nullptr) {
    wchar_t* msg = nullptr;
    DWORD flags = FORMAT_MESSAGE_ALLOCATE_BUFFER | FORMAT_MESSAGE_IGNORE_INSERTS |
                  (module ? FORMAT_MESSAGE_FROM_HMODULE : FORMAT_MESSAGE_FROM_SYSTEM);
    DWORD len = FormatMessageW(flags, module, code, 0, reinterpret_cast<LPWSTR>(&msg), 0, nullptr);
    std::wstring out;
    if (len > 0 && msg) {
        out.assign(msg, len);
        LocalFree(msg);
        out = trim_w(out);
        for (wchar_t& c : out) if (c == L'\r' || c == L'\n') c = L' ';
    }
    return out;
}

std::wstring hex32(uint32_t v) {
    std::wostringstream oss;
    oss << L"0x" << std::uppercase << std::hex << std::setw(8) << std::setfill(L'0') << v;
    return oss.str();
}

std::vector<PaletteItem> lookup_error_items(const std::wstring& query) {
    std::vector<PaletteItem> out;
    std::wstring q = trim_w(query);
    uint32_t code = 0;
    if (parse_error_code_number(q, code)) {
        std::wstring sym;
        std::wstring note;
        for (const auto& k : kKnownErrors) {
            if (k.code == code) {
                sym = k.sym;
                note = k.note;
                break;
            }
        }
        std::wstring sys_msg = format_win_message(code, nullptr);
        std::wstring nt_msg;
        if (HMODULE ntdll = GetModuleHandleW(L"ntdll.dll")) {
            nt_msg = format_win_message(code, ntdll);
        }
        std::wstring best = !sys_msg.empty() ? sys_msg : (!nt_msg.empty() ? nt_msg : note);
        if (best.empty() && (code & 0xFFFF0000u) == 0x80070000u) {
            best = format_win_message(code & 0xFFFFu, nullptr);
        }
        if (best.empty()) best = L"(No system message string for this code)";

        std::wostringstream detail;
        detail << hex32(code) << L"  (unsigned " << code << L", signed " << static_cast<int32_t>(code) << L")\r\n";
        if (!sym.empty()) detail << L"Symbol: " << sym << L"\r\n";
        if (!sys_msg.empty()) detail << L"System: " << sys_msg << L"\r\n";
        if (!nt_msg.empty() && nt_msg != sys_msg) detail << L"NTSTATUS: " << nt_msg << L"\r\n";
        if (!note.empty() && note != sys_msg) detail << L"Note: " << note << L"\r\n";
        if ((code & 0xFFFF0000u) == 0x80070000u) {
            uint32_t w32 = code & 0xFFFFu;
            detail << L"Win32 inner code: " << w32 << L" (" << hex32(w32) << L")\r\n";
        }

        PaletteItem item;
        item.kind = ItemKind::ErrorCode;
        item.badge = L"ERR";
        item.title = hex32(code) + (sym.empty() ? L"" : (L"  " + sym));
        item.subtitle = best;
        item.detail_text = detail.str();
        item.payload = item.detail_text;
        out.push_back(std::move(item));
        return out;
    }

    std::wstring ql = lower_w(q);
    for (const auto& k : kKnownErrors) {
        std::wstring hay = lower_w(hex32(k.code) + L" " + k.sym + L" " + k.note);
        if (ql.empty() || hay.find(ql) != std::wstring::npos) {
            PaletteItem item;
            item.kind = ItemKind::ErrorCode;
            item.badge = L"ERR";
            item.title = hex32(k.code) + L"  " + k.sym;
            item.subtitle = k.note;
            item.detail_text = hex32(k.code) + L" (" + std::to_wstring(k.code) + L") " + k.sym + L"\r\n" + k.note;
            item.payload = item.detail_text;
            out.push_back(std::move(item));
        }
    }
    return out;
}

// ---------- Loopback HTTP client (127.0.0.1:8083 only, bearer auth) ----------
struct HttpResp {
    bool ok = false;
    DWORD status = 0;
    std::string body;
    std::string error;
};

HttpResp post_kernel_loopback(const std::wstring& path, const std::string& json_body,
                              const std::string& bearer_token, DWORD timeout_ms = 20000) {
    HttpResp res;
    ScopedWinHttp session(WinHttpOpen(L"GodBrainDeskPalette/1.0", WINHTTP_ACCESS_TYPE_NO_PROXY,
                                      WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0));
    if (!session.h) { res.error = "WinHttpOpen failed"; return res; }
    WinHttpSetTimeouts(session.h, 2000, 3000, static_cast<int>(timeout_ms), static_cast<int>(timeout_ms));

    ScopedWinHttp conn(WinHttpConnect(session.h, L"127.0.0.1", 8083, 0));
    if (!conn.h) { res.error = "WinHttpConnect failed"; return res; }

    ScopedWinHttp req(WinHttpOpenRequest(conn.h, L"POST", path.c_str(), nullptr,
                                         WINHTTP_NO_REFERER, WINHTTP_DEFAULT_ACCEPT_TYPES, 0));
    if (!req.h) { res.error = "WinHttpOpenRequest failed"; return res; }

    std::wstring headers = L"Content-Type: application/json; charset=utf-8\r\n";
    if (!bearer_token.empty()) {
        headers += L"Authorization: Bearer " + utf8_to_wide(bearer_token) + L"\r\n";
    }
    if (!WinHttpSendRequest(req.h, headers.c_str(), static_cast<DWORD>(headers.size()),
                            const_cast<char*>(json_body.data()), static_cast<DWORD>(json_body.size()),
                            static_cast<DWORD>(json_body.size()), 0)) {
        res.error = "Kernel :8083 unreachable (" + std::to_string(GetLastError()) + ")";
        return res;
    }
    if (!WinHttpReceiveResponse(req.h, nullptr)) {
        res.error = "No response from kernel :8083 (" + std::to_string(GetLastError()) + ")";
        return res;
    }

    DWORD status = 0;
    DWORD sz = sizeof(status);
    WinHttpQueryHeaders(req.h, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
                        WINHTTP_HEADER_NAME_BY_INDEX, &status, &sz, WINHTTP_NO_HEADER_INDEX);
    res.status = status;

    std::string body;
    constexpr size_t kMaxResp = 512 * 1024;
    for (;;) {
        DWORD avail = 0;
        if (!WinHttpQueryDataAvailable(req.h, &avail) || avail == 0) break;
        std::vector<char> chunk(avail);
        DWORD read = 0;
        if (!WinHttpReadData(req.h, chunk.data(), avail, &read) || read == 0) break;
        if (body.size() < kMaxResp) {
            size_t take = std::min(static_cast<size_t>(read), kMaxResp - body.size());
            body.append(chunk.data(), take);
        }
    }
    res.body = std::move(body);
    res.ok = (status >= 200 && status < 300);
    if (!res.ok) res.error = "HTTP " + std::to_string(status);
    return res;
}

std::wstring query_vault_context(const std::wstring& query) {
    std::string token = wide_to_utf8(get_env_w(L"GODBRAIN_API_TOKEN"));
    if (token.empty()) return L"GODBRAIN_API_TOKEN is not set in User or process environment.";
    json req = {
        {"query", wide_to_utf8(query)},
        {"scope", "technical"},
        {"thread_id", "desk-palette"},
    };
    HttpResp resp = post_kernel_loopback(L"/api/context", req.dump(), token, 15000);
    if (!resp.ok) {
        return utf8_to_wide("Vault recall failed (" + resp.error + "): " + resp.body);
    }
    try {
        json data = json::parse(resp.body);
        std::ostringstream oss;
        std::string vm_status = data.value("verified_manual", std::string(""));
        if (vm_status == "matched" && data.contains("context") && data["context"].is_string()) {
            std::string ctx = trim_a(data["context"].get<std::string>());
            if (!ctx.empty()) {
                oss << "=== VERIFIED GOLDEN RECORDS & CONTEXT ===\n" << ctx << "\n\n";
            }
        } else if (!vm_status.empty() && vm_status != "no_matches" && vm_status != "not_queried") {
            oss << "=== VERIFIED MANUAL STATUS: " << vm_status << " ===\n\n";
        }
        if (data.contains("research") && data["research"].is_object() &&
            data["research"].contains("records") && data["research"]["records"].is_array()) {
            const auto& recs = data["research"]["records"];
            if (!recs.empty()) {
                oss << "=== RESEARCH (" << recs.size() << ") ===\n";
                size_t idx = 1;
                for (const auto& r : recs) {
                    std::string title = r.value("title", std::string("(untitled)"));
                    std::string created = r.value("created_at", std::string(""));
                    std::string text = trim_a(r.value("text", std::string("")));
                    oss << "[" << idx++ << "] " << title;
                    if (!created.empty()) oss << " (" << created << ")";
                    oss << "\n" << text << "\n\n";
                }
            }
        }
        std::string out = trim_a(oss.str());
        if (out.empty()) return L"No vault matches for: " + query;
        return normalize_crlf(utf8_to_wide(out));
    } catch (const std::exception& e) {
        return utf8_to_wide(std::string("Invalid vault response: ") + e.what());
    }
}

std::wstring query_local_aai(const std::wstring& prompt, bool force_gpu = false) {
    std::string token = wide_to_utf8(get_env_w(L"GODBRAIN_API_TOKEN"));
    if (token.empty()) return L"GODBRAIN_API_TOKEN is not set in User or process environment.";
    json req = {
        {"message", wide_to_utf8(prompt)},
        {"scope", "technical"},
        {"thread_id", "desk-palette"},
        {"allow_exec", false},
        {"force_gpu", force_gpu},
    };
    HttpResp resp = post_kernel_loopback(L"/api/aai", req.dump(), token, 120000);
    if (!resp.ok) {
        return utf8_to_wide("Local AI (/api/aai) unavailable (" + resp.error + "). Use 'r <query>' for 0-GPU vault recall.\r\n" + resp.body);
    }
    try {
        json data = json::parse(resp.body);
        std::string reply = data.value("response", data.value("reply", resp.body));
        // Normalize LF -> CRLF for Win32 multiline EDIT
        std::string crlf;
        crlf.reserve(reply.size() + 64);
        for (size_t i = 0; i < reply.size(); ++i) {
            if (reply[i] == '\n' && (i == 0 || reply[i - 1] != '\r')) crlf += "\r\n";
            else crlf += reply[i];
        }
        return utf8_to_wide(crlf);
    } catch (...) {
        return utf8_to_wide(resp.body);
    }
}

// ---------- Query routing ----------
enum class QueryMode {
    FilesAndHome,
    Ssh,
    Services,
    Errors,
    Monitor,
    Vault,
    Aai,
};

struct ParsedQuery {
    QueryMode mode = QueryMode::FilesAndHome;
    std::wstring arg;
};

ParsedQuery parse_query(const std::wstring& raw) {
    std::wstring q = trim_w(raw);
    if (q.empty()) return {QueryMode::FilesAndHome, L""};

    auto split_prefix = [&](const std::wstring& pfx, QueryMode m, ParsedQuery& out) -> bool {
        std::wstring ql = lower_w(q);
        if (ql == pfx) {
            out = {m, L""};
            return true;
        }
        if (ql.size() > pfx.size() && ql.compare(0, pfx.size(), pfx) == 0 && iswspace(ql[pfx.size()])) {
            out = {m, trim_w(q.substr(pfx.size()))};
            return true;
        }
        return false;
    };

    ParsedQuery pq;
    if (split_prefix(L"ssh", QueryMode::Ssh, pq)) return pq;
    if (split_prefix(L"svc", QueryMode::Services, pq) || split_prefix(L"service", QueryMode::Services, pq) ||
        split_prefix(L"services", QueryMode::Services, pq)) return pq;
    if (split_prefix(L"err", QueryMode::Errors, pq) || split_prefix(L"error", QueryMode::Errors, pq)) return pq;
    if (split_prefix(L"mon", QueryMode::Monitor, pq) || split_prefix(L"monitor", QueryMode::Monitor, pq)) return pq;
    if (split_prefix(L"r", QueryMode::Vault, pq) || split_prefix(L"vault", QueryMode::Vault, pq) ||
        split_prefix(L"recall", QueryMode::Vault, pq)) return pq;
    if (split_prefix(L"aai!", QueryMode::Aai, pq)) {
        pq.arg = L"!" + pq.arg;
        return pq;
    }
    if (split_prefix(L"aai", QueryMode::Aai, pq)) return pq;
    if (split_prefix(L"f", QueryMode::FilesAndHome, pq)) return pq;

    // Auto-route hex error codes like 0x80070424 or 0xC0000005 directly to Errors!
    if (q.size() > 2 && q[0] == L'0' && (q[1] == L'x' || q[1] == L'X')) {
        uint32_t dummy = 0;
        if (parse_error_code_number(q, dummy)) return {QueryMode::Errors, q};
    }
    return {QueryMode::FilesAndHome, q};
}

std::wstring resolve_tool_exe(const std::wstring& exe_name, const std::wstring& repo_root) {
    fs::path beside = fs::path(get_exe_dir()) / exe_name;
    if (GetFileAttributesW(beside.c_str()) != INVALID_FILE_ATTRIBUTES) {
        return beside.wstring();
    }
    if (!repo_root.empty()) {
        fs::path in_repo = fs::path(repo_root) / L"godbrain_core" / L"cpp_tools" / exe_name;
        if (GetFileAttributesW(in_repo.c_str()) != INVALID_FILE_ATTRIBUTES) {
            return in_repo.wstring();
        }
    }
    return beside.wstring();
}

struct DiscoveredMonitorInfo {
    unsigned index = 0;
    std::string id;
    std::string pnp;
    std::string model;
    std::string name;
    std::string alias;
    bool primary = false;
    bool ddc_supported = false;
    unsigned min_contrast = 0;
    int brightness = -1;
    int contrast = -1;
};

struct SceneMonitorStep {
    std::string id;
    std::string name;
    int brightness = -1;
    int contrast = -1;
};

struct MonitorScene {
    std::string name;
    std::string display_profile;
    std::vector<SceneMonitorStep> monitors;
};

bool is_valid_scene_name(const std::string& name) {
    if (name.empty() || name.size() > 48) return false;
    if (name.front() == ' ' || name.back() == ' ') return false;
    for (unsigned char c : name) {
        if (c < 32 || c == 127) return false;
        if (c == '<' || c == '>' || c == ':' || c == '"' || c == '/' || c == '\\' || c == '|' || c == '?' || c == '*')
            return false;
    }
    return true;
}

fs::path get_scenes_file_path() {
    std::wstring local_app = get_env_w(L"LOCALAPPDATA");
    if (!local_app.empty()) {
        return fs::path(local_app) / L"DeskPalette" / L"monitor-scenes.json";
    }
    return fs::path(get_exe_dir()) / L"monitor-scenes.json";
}

std::vector<MonitorScene> load_monitor_scenes_from(const fs::path& path) {
    std::vector<MonitorScene> out;
    std::ifstream ifs(path, std::ios::binary);
    if (!ifs) return out;
    try {
        json root = json::parse(ifs);
        if (!root.is_object() || root.value("schema_version", 0) != 1 ||
            !root.contains("scenes") || !root["scenes"].is_array()) {
            return out;
        }
        for (const auto& s : root["scenes"]) {
            if (!s.is_object()) continue;
            std::string name = s.value("name", std::string{});
            if (!is_valid_scene_name(name)) continue;
            MonitorScene sc;
            sc.name = name;
            sc.display_profile = s.value("display_profile", std::string{});
            if (s.contains("monitors") && s["monitors"].is_array()) {
                for (const auto& m : s["monitors"]) {
                    if (!m.is_object()) continue;
                    SceneMonitorStep st;
                    st.id = m.value("id", std::string{});
                    st.name = m.value("name", std::string{});
                    st.brightness = m.value("brightness", -1);
                    st.contrast = m.value("contrast", -1);
                    if (!st.id.empty() && st.brightness >= -1 && st.brightness <= 100 &&
                        st.contrast >= -1 && st.contrast <= 100) {
                        sc.monitors.push_back(std::move(st));
                    }
                }
            }
            out.push_back(std::move(sc));
            if (out.size() >= 32) break;
        }
    } catch (...) {
        return {};
    }
    return out;
}

bool save_monitor_scenes_to(const fs::path& path, const std::vector<MonitorScene>& scenes) {
    try {
        if (path.has_parent_path()) {
            std::error_code ec;
            fs::create_directories(path.parent_path(), ec);
        }
        json arr = json::array();
        for (const auto& sc : scenes) {
            if (!is_valid_scene_name(sc.name)) continue;
            json marr = json::array();
            for (const auto& m : sc.monitors) {
                marr.push_back({
                    {"id", m.id},
                    {"name", m.name},
                    {"brightness", m.brightness},
                    {"contrast", m.contrast},
                });
            }
            arr.push_back({
                {"name", sc.name},
                {"display_profile", sc.display_profile},
                {"monitors", marr},
            });
        }
        json doc = {{"schema_version", 1}, {"scenes", arr}};
        fs::path tmp = path;
        tmp += L".tmp";
        {
            std::ofstream ofs(tmp, std::ios::binary | std::ios::trunc);
            if (!ofs) return false;
            ofs << doc.dump(2) << "\n";
            ofs.flush();
            if (!ofs) return false;
        }
        return MoveFileExW(tmp.c_str(), path.c_str(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH) != FALSE;
    } catch (...) {
        return false;
    }
}

std::vector<DiscoveredMonitorInfo> parse_discovered_monitors(const std::string& json_text) {
    std::vector<DiscoveredMonitorInfo> out;
    try {
        json doc = json::parse(json_text);
        if (!doc.is_object() || doc.value("ok", false) != true ||
            !doc.contains("monitors") || !doc["monitors"].is_array()) {
            return out;
        }
        for (const auto& m : doc["monitors"]) {
            if (!m.is_object()) continue;
            DiscoveredMonitorInfo info;
            info.index = m.value("index", 0u);
            info.id = m.value("id", std::string{});
            info.pnp = m.value("pnp", std::string{});
            info.model = m.value("model", std::string{});
            info.name = m.value("name", std::string{});
            info.alias = m.value("alias", std::string{});
            info.primary = m.value("primary", false);
            info.ddc_supported = m.value("ddc_supported", false);
            info.min_contrast = m.value("min_contrast", 0u);
            if (m.contains("brightness") && m["brightness"].is_object() && m["brightness"].value("supported", false)) {
                info.brightness = m["brightness"].value("current", -1);
            }
            if (m.contains("contrast") && m["contrast"].is_object() && m["contrast"].value("supported", false)) {
                info.contrast = m["contrast"].value("current", -1);
            }
            if (!info.id.empty() && info.index > 0) out.push_back(std::move(info));
        }
    } catch (...) {
        return {};
    }
    return out;
}

std::vector<std::string> parse_display_profile_names(const std::string& json_text) {
    std::vector<std::string> out;
    try {
        json doc = json::parse(json_text);
        if (!doc.is_object() || doc.value("ok", false) != true ||
            !doc.contains("profiles") || !doc["profiles"].is_array()) {
            return out;
        }
        for (const auto& p : doc["profiles"]) {
            if (p.is_object() && p.contains("name") && p["name"].is_string()) {
                out.push_back(p["name"].get<std::string>());
            }
        }
    } catch (...) {
        return {};
    }
    return out;
}

std::vector<PaletteItem> build_home_items(bool standalone = false) {
    std::vector<PaletteItem> items;
    items.push_back({ItemKind::Action, L"FILES", L"Type anything to search files via Everything",
                     L"Instant NTFS search (es.exe beside app, C:\\Tools\\Everything, or PATH) · Shift+Enter reveals", L"", L"", false});
    if (!standalone) {
        items.push_back({ItemKind::Action, L"VAULT", L"r <query>  —  0-GPU MongoDB Vault Recall",
                         L"Search Golden Records + Research shelf on 127.0.0.1:8083/api/context", L"r ", L"", true});
        items.push_back({ItemKind::Action, L"AAI", L"aai <prompt>  —  Ask Local AI (0-GPU Vault/Sensors first, Qwen fallback)",
                         L"0-GPU host & MongoDB first; use 'aai! <prompt>' to force GPU Qwen", L"aai ", L"", false});
    }
    items.push_back({ItemKind::Action, L"MON", L"mon  —  Hardware DDC/CI Monitors & Scenes",
                     L"Any monitor: 'mon 50', 'mon save Sleep', layouts & live readback via desk-monitor.exe", L"mon ", L"", standalone});
    items.push_back({ItemKind::Action, L"SVC", L"svc <name>  —  Windows Services Search",
                     L"Read-only Win32 SCM query (Running/Stopped/PID)", L"svc ", L"", false});
    items.push_back({ItemKind::Action, L"SSH", L"ssh <host>  —  SSH Config Launcher",
                     L"Connect to hosts from ~/.ssh/config in Windows Terminal", L"ssh ", L"", false});
    items.push_back({ItemKind::Action, L"ERR", L"err <code|text>  —  NTSTATUS / HRESULT / Win32 Lookup",
                     L"Try: 0x80070424, 0xC0000005, or -2147023836", L"err ", L"", false});
    return items;
}

std::wstring badge_for_monitor(const DiscoveredMonitorInfo& m) {
    std::string a = m.alias;
    if (a.empty()) a = "MON" + std::to_string(m.index);
    std::wstring w = utf8_to_wide(a);
    for (wchar_t& c : w) c = static_cast<wchar_t>(towupper(c));
    if (w.size() > 4) w.resize(4);
    return w;
}

bool monitor_matches_token(const DiscoveredMonitorInfo& m, const std::wstring& tok) {
    if (tok == std::to_wstring(m.index) || tok == (L"mon" + std::to_wstring(m.index))) return true;
    std::wstring alias_l = lower_w(utf8_to_wide(m.alias));
    if (!alias_l.empty() && (tok == alias_l || (alias_l.size() >= 3 && tok.size() >= 3 && alias_l.compare(0, tok.size(), tok) == 0)))
        return true;
    std::wstring name_l = lower_w(utf8_to_wide(m.name));
    if (tok.size() >= 2 && name_l.find(tok) != std::wstring::npos) return true;
    return false;
}

std::vector<PaletteItem> build_monitor_items(const std::wstring& arg,
                                             const std::vector<DiscoveredMonitorInfo>& discovered = {},
                                             const std::vector<MonitorScene>& scenes = {},
                                             const std::vector<std::string>& layouts = {}) {
    std::vector<PaletteItem> out;
    std::wstring a = trim_w(arg);
    std::wstring al = lower_w(a);

    auto try_parse_pct = [](const std::wstring& s, int& pct) -> bool {
        if (s.empty()) return false;
        for (wchar_t c : s) if (c < L'0' || c > L'9') return false;
        try {
            int v = std::stoi(s);
            if (v >= 0 && v <= 100) { pct = v; return true; }
        } catch (...) {}
        return false;
    };

    // Scene management commands: "mon save <Name>", "mon delete <Name>" / "mon rm <Name>", "mon refresh"
    if (al == L"save" || (al.size() > 5 && al.compare(0, 5, L"save ") == 0)) {
        std::wstring sname = (a.size() > 5) ? trim_w(a.substr(5)) : L"";
        if (sname.empty()) {
            out.push_back({ItemKind::Info, L"SAVE", L"Type a scene name: mon save Sleep",
                           L"Snapshots your active display layout + every monitor's live DDC/CI brightness & contrast", L"", L"", true});
        } else if (!is_valid_scene_name(wide_to_utf8(sname))) {
            out.push_back({ItemKind::Info, L"WARN", L"Invalid scene name: " + sname,
                           L"Use 1–48 normal characters (no \\ / : * ? \" < > |)", L"", L"", false});
        } else {
            out.push_back({ItemKind::MonitorCmd, L"SAVE", L"Save Current Desk as Scene '" + sname + L"'",
                           L"Captures active display layout + every monitor's live brightness & contrast into monitor-scenes.json",
                           L"scene_save|" + sname, L"", true});
        }
        return out;
    }

    if (al == L"delete" || al == L"rm" ||
        (al.size() > 7 && al.compare(0, 7, L"delete ") == 0) ||
        (al.size() > 3 && al.compare(0, 3, L"rm ") == 0)) {
        std::wstring sname = (al.compare(0, 6, L"delete") == 0)
            ? (a.size() > 7 ? trim_w(a.substr(7)) : L"")
            : (a.size() > 3 ? trim_w(a.substr(3)) : L"");
        if (!sname.empty()) {
            out.push_back({ItemKind::MonitorCmd, L"DEL", L"Delete Saved Scene '" + sname + L"'",
                           L"Removes scene from monitor-scenes.json and deletes its saved display layout",
                           L"scene_delete|" + sname, L"", false});
            return out;
        }
        for (const auto& sc : scenes) {
            std::wstring wn = utf8_to_wide(sc.name);
            out.push_back({ItemKind::MonitorCmd, L"DEL", L"Delete Scene: " + wn,
                           L"Press Enter to remove '" + wn + L"' from monitor-scenes.json",
                           L"scene_delete|" + wn, L"", false});
        }
        if (out.empty()) {
            out.push_back({ItemKind::Info, L"DEL", L"No saved scenes to delete",
                           L"Save one first with: mon save Sleep", L"", L"", false});
        }
        return out;
    }

    if (al == L"refresh" || al == L"discover") {
        out.push_back({ItemKind::MonitorCmd, L"SCAN", L"Re-scan Physical Monitors (EDID + DDC/CI)",
                       L"Runs desk-monitor --discover and display-profiles --list",
                       L"refresh|now", L"", true});
        return out;
    }

    // Tokenize args so "mon 50", "mon c 0", "mon 2 40", "mon lg 60", "mon dell c 60", "mon sam 0" all work cleanly.
    std::vector<std::wstring> toks;
    {
        std::wistringstream iss(al);
        std::wstring t;
        while (iss >> t) toks.push_back(t);
    }

    // Dynamic percentage routing against live discovered monitors when available!
    int pct = -1;
    if (!discovered.empty()) {
        auto push_gen_bright = [&](const DiscoveredMonitorInfo& m, int v, bool green) {
            std::wstring wname = utf8_to_wide(m.name);
            std::wstring wid = utf8_to_wide(m.id);
            out.push_back({ItemKind::MonitorCmd, badge_for_monitor(m),
                           L"Set " + wname + L" Brightness to " + std::to_wstring(v) + L"%",
                           L"desk-monitor --target-id " + wid + L" --set brightness " + std::to_wstring(v),
                           L"gen|" + wid + L"|set|brightness|" + std::to_wstring(v), L"", green});
        };
        auto push_gen_contrast = [&](const DiscoveredMonitorInfo& m, int v, bool green) {
            if (static_cast<unsigned>(v) < m.min_contrast) return;
            std::wstring wname = utf8_to_wide(m.name);
            std::wstring wid = utf8_to_wide(m.id);
            out.push_back({ItemKind::MonitorCmd, badge_for_monitor(m),
                           L"Set " + wname + L" Contrast to " + std::to_wstring(v) + L"%",
                           L"desk-monitor --target-id " + wid + L" --set contrast " + std::to_wstring(v),
                           L"gen|" + wid + L"|set|contrast|" + std::to_wstring(v), L"", green});
        };

        if (toks.size() == 1 && try_parse_pct(toks[0], pct)) {
            bool first = true;
            for (const auto& m : discovered) { push_gen_bright(m, pct, first); first = false; }
            for (const auto& m : discovered) { push_gen_contrast(m, pct, false); }
            return out;
        }
        if (toks.size() == 2 && try_parse_pct(toks[1], pct)) {
            if (toks[0] == L"c" || toks[0] == L"contrast") {
                bool first = true;
                for (const auto& m : discovered) {
                    if (static_cast<unsigned>(pct) >= m.min_contrast) { push_gen_contrast(m, pct, first); first = false; }
                }
                return out;
            }
            if (toks[0] == L"b" || toks[0] == L"bright" || toks[0] == L"brightness") {
                bool first = true;
                for (const auto& m : discovered) { push_gen_bright(m, pct, first); first = false; }
                return out;
            }
            bool matched = false;
            for (const auto& m : discovered) {
                if (monitor_matches_token(m, toks[0])) {
                    push_gen_bright(m, pct, !matched);
                    push_gen_contrast(m, pct, false);
                    matched = true;
                }
            }
            if (matched) return out;
        }
        if (toks.size() == 3 && try_parse_pct(toks[2], pct)) {
            bool is_c = (toks[0] == L"c" || toks[0] == L"contrast" || toks[1] == L"c" || toks[1] == L"contrast");
            bool is_b = (toks[0] == L"b" || toks[0] == L"bright" || toks[0] == L"brightness" ||
                         toks[1] == L"b" || toks[1] == L"bright" || toks[1] == L"brightness");
            const std::wstring& mtok = (toks[0] == L"c" || toks[0] == L"contrast" || toks[0] == L"b" || toks[0] == L"bright" || toks[0] == L"brightness")
                ? toks[1] : toks[0];
            bool matched = false;
            for (const auto& m : discovered) {
                if (monitor_matches_token(m, mtok)) {
                    if (is_c) { push_gen_contrast(m, pct, !matched); matched = true; }
                    else if (is_b) { push_gen_bright(m, pct, !matched); matched = true; }
                }
            }
            if (matched) return out;
        }
    } else {
        auto push_bright = [&](const std::wstring& target, const std::wstring& badge, const std::wstring& label, int v, bool green) {
            out.push_back({ItemKind::MonitorCmd, badge, L"Set " + label + L" Brightness to " + std::to_wstring(v) + L"%",
                           L"desk-monitor --target " + target + L" --set brightness " + std::to_wstring(v),
                           target + L"|set|brightness|" + std::to_wstring(v), L"", green});
        };
        auto push_contrast = [&](const std::wstring& target, const std::wstring& badge, const std::wstring& label, int v, bool green) {
            if (target == L"dell" && v < 25) return;
            out.push_back({ItemKind::MonitorCmd, badge, L"Set " + label + L" Contrast to " + std::to_wstring(v) + L"%",
                           L"desk-monitor --target " + target + L" --set contrast " + std::to_wstring(v),
                           target + L"|set|contrast|" + std::to_wstring(v), L"", green});
        };

        if (toks.size() == 1 && try_parse_pct(toks[0], pct)) {
            push_bright(L"dell", L"DELL", L"Dell", pct, true);
            push_bright(L"samsung", L"SAMS", L"Samsung", pct, false);
            push_contrast(L"dell", L"DELL", L"Dell", pct, false);
            push_contrast(L"samsung", L"SAMS", L"Samsung", pct, false);
            return out;
        }
        if (toks.size() == 2 && try_parse_pct(toks[1], pct)) {
            if (toks[0] == L"c" || toks[0] == L"contrast") {
                push_contrast(L"dell", L"DELL", L"Dell", pct, pct >= 25);
                push_contrast(L"samsung", L"SAMS", L"Samsung", pct, pct < 25);
                return out;
            }
            if (toks[0] == L"b" || toks[0] == L"bright" || toks[0] == L"brightness") {
                push_bright(L"dell", L"DELL", L"Dell", pct, true);
                push_bright(L"samsung", L"SAMS", L"Samsung", pct, false);
                return out;
            }
            if (toks[0] == L"dell") {
                push_bright(L"dell", L"DELL", L"Dell", pct, true);
                push_contrast(L"dell", L"DELL", L"Dell", pct, false);
                return out;
            }
            if (toks[0] == L"samsung" || toks[0] == L"sam") {
                push_bright(L"samsung", L"SAMS", L"Samsung", pct, true);
                push_contrast(L"samsung", L"SAMS", L"Samsung", pct, false);
                return out;
            }
        }
        if (toks.size() == 3 && try_parse_pct(toks[2], pct)) {
            bool is_dell = (toks[0] == L"dell" || toks[1] == L"dell");
            bool is_sam = (toks[0] == L"samsung" || toks[0] == L"sam" || toks[1] == L"samsung" || toks[1] == L"sam");
            bool is_c = (toks[0] == L"c" || toks[0] == L"contrast" || toks[1] == L"c" || toks[1] == L"contrast");
            bool is_b = (toks[0] == L"b" || toks[0] == L"bright" || toks[0] == L"brightness" ||
                         toks[1] == L"b" || toks[1] == L"bright" || toks[1] == L"brightness");
            if (is_dell && is_c) { push_contrast(L"dell", L"DELL", L"Dell", pct, true); return out; }
            if (is_sam && is_c) { push_contrast(L"samsung", L"SAMS", L"Samsung", pct, true); return out; }
            if (is_dell && is_b) { push_bright(L"dell", L"DELL", L"Dell", pct, true); return out; }
            if (is_sam && is_b) { push_bright(L"samsung", L"SAMS", L"Samsung", pct, true); return out; }
        }
    }

    std::vector<PaletteItem> presets;

    // 1. User's custom saved scenes always appear first!
    for (const auto& sc : scenes) {
        std::wstring wn = utf8_to_wide(sc.name);
        std::wostringstream sub;
        if (!sc.display_profile.empty()) sub << L"Layout: " << utf8_to_wide(sc.display_profile);
        for (const auto& ms : sc.monitors) {
            if (sub.tellp() > 0) sub << L"  ·  ";
            sub << utf8_to_wide(ms.name.empty() ? ms.id : ms.name);
            if (ms.brightness >= 0) sub << L" " << ms.brightness << L"%";
            if (ms.contrast >= 0) sub << L"/" << ms.contrast << L"%";
        }
        if (sub.tellp() == 0) sub << L"Saved monitor scene (monitor-scenes.json)";
        presets.push_back({ItemKind::MonitorCmd, L"SCENE", L"Scene: " + wn, sub.str(), L"scene|" + wn, L"", true});
    }

    if (!discovered.empty()) {
        // 2. Interactive Save Scene action so any user discovers customization immediately
        presets.push_back({ItemKind::Action, L"SAVE", L"Save Current Desk as Scene (type 'mon save Sleep')",
                           L"Set monitors/brightness how you want them, then snapshot layout + DDC/CI in 1 step",
                           L"mon save ", L"", false});

        // 3. Saved display layouts from display-profiles --list
        for (const auto& prof : layouts) {
            std::wstring wp = utf8_to_wide(prof);
            presets.push_back({ItemKind::MonitorCmd, L"DISP", L"Layout: " + wp,
                               L"display-profiles --apply \"" + wp + L"\" --no-confirm",
                               L"layout|" + wp, L"", false});
        }

        // 4. Universal controls for each live discovered physical monitor
        bool has_dell_s2522hg = false;
        for (const auto& m : discovered) {
            if (m.model.find("S2522HG") != std::string::npos) has_dell_s2522hg = true;
            std::wstring badge = badge_for_monitor(m);
            std::wstring wname = utf8_to_wide(m.name);
            std::wstring wid = utf8_to_wide(m.id);
            std::wostringstream cur;
            cur << L"#" << m.index << L" (" << utf8_to_wide(m.alias) << L")";
            if (m.brightness >= 0) cur << L"  ·  Current: " << m.brightness << L"% bright";
            if (m.contrast >= 0) cur << L" / " << m.contrast << L"% contrast";
            cur << L"  ·  Try 'mon " << utf8_to_wide(m.alias) << L" 50'";

            presets.push_back({ItemKind::MonitorCmd, badge, wname + L": Brightness 100%", cur.str(),
                               L"gen|" + wid + L"|set|brightness|100", L"", false});
            presets.push_back({ItemKind::MonitorCmd, badge, wname + L": Brightness 50%",
                               L"Hardware DDC/CI with verified readback",
                               L"gen|" + wid + L"|set|brightness|50", L"", false});
            presets.push_back({ItemKind::MonitorCmd, badge, wname + L": Brightness 15% (Night)",
                               L"Low-glare night brightness",
                               L"gen|" + wid + L"|set|brightness|15", L"", false});
            presets.push_back({ItemKind::MonitorCmd, badge, wname + L": Read live DDC/CI state",
                               L"desk-monitor --target-id " + wid + L" --read",
                               L"gen|" + wid + L"|read", L"", false});
        }

        // 5. Dell S2522HG vendor extras only when that physical monitor is actually present
        if (has_dell_s2522hg) {
            presets.push_back({ItemKind::MonitorCmd, L"DELL", L"Dell: ComfortView Preset",
                               L"desk-monitor --target dell --set preset comfortview", L"dell|set|preset|comfortview", L"", false});
            presets.push_back({ItemKind::MonitorCmd, L"DELL", L"Dell: Standard Preset",
                               L"desk-monitor --target dell --set preset standard", L"dell|set|preset|standard", L"", false});
            presets.push_back({ItemKind::MonitorCmd, L"DELL", L"Dell: Cycle Dark Stabilizer",
                               L"desk-monitor --target dell --cycle-dark", L"dell|cycle-dark", L"", true});
        }

        presets.push_back({ItemKind::MonitorCmd, L"SCAN", L"Re-scan Physical Monitors (mon refresh)",
                           L"Refreshes EDID discovery and saved display layouts", L"refresh|now", L"", false});
    } else {
        // Legacy / offline capture presets when no live discovery cache is populated yet
        presets.push_back({ItemKind::MonitorCmd, L"SLEEP", L"Sleep Mode: Dell Only + ComfortView + 0% / 25%", L"Turns off Samsung (DELL layout), sets Dell ComfortView + 0% brightness + 25% contrast", L"sleep|DELL", L"", false});
        presets.push_back({ItemKind::MonitorCmd, L"DISP", L"Display: Dell Only (Turn Off Samsung)", L"display-profiles --apply DELL --no-confirm", L"layout|DELL", L"", false});
        presets.push_back({ItemKind::MonitorCmd, L"DISP", L"Display: Dell + Samsung (Both Monitors)", L"display-profiles --apply \"DELL SAMSUNG\" --no-confirm", L"layout|DELL SAMSUNG", L"", false});
        presets.push_back({ItemKind::MonitorCmd, L"DELL", L"Dell: ComfortView Preset", L"desk-monitor --target dell --set preset comfortview", L"dell|set|preset|comfortview", L"", false});
        presets.push_back({ItemKind::MonitorCmd, L"DELL", L"Dell: Standard Preset", L"desk-monitor --target dell --set preset standard", L"dell|set|preset|standard", L"", false});
        presets.push_back({ItemKind::MonitorCmd, L"DELL", L"Dell: Cycle Dark Stabilizer", L"desk-monitor --target dell --cycle-dark", L"dell|cycle-dark", L"", true});
        presets.push_back({ItemKind::MonitorCmd, L"DELL", L"Dell: Brightness 100%", L"Tip: 'mon 50', 'mon save Sleep', or 'mon c 25'", L"dell|set|brightness|100", L"", false});
        presets.push_back({ItemKind::MonitorCmd, L"DELL", L"Dell: Brightness 50%", L"Hardware DDC/CI with readback confirmation", L"dell|set|brightness|50", L"", false});
        presets.push_back({ItemKind::MonitorCmd, L"DELL", L"Dell: Brightness 15% (Night)", L"Low-glare night brightness", L"dell|set|brightness|15", L"", false});
        presets.push_back({ItemKind::MonitorCmd, L"DELL", L"Dell: Brightness 0% (Min)", L"Lowest Dell S2522HG brightness (0–100)", L"dell|set|brightness|0", L"", false});
        presets.push_back({ItemKind::MonitorCmd, L"DELL", L"Dell: Contrast 75%", L"Dell contrast range: 25–100 (try 'mon dell c 75')", L"dell|set|contrast|75", L"", false});
        presets.push_back({ItemKind::MonitorCmd, L"DELL", L"Dell: Contrast 25% (Min)", L"Lowest Dell S2522HG contrast", L"dell|set|contrast|25", L"", false});
        presets.push_back({ItemKind::MonitorCmd, L"DELL", L"Dell: Read live monitor state", L"desk-monitor --target dell --read", L"dell|read", L"", false});
        presets.push_back({ItemKind::MonitorCmd, L"SAMS", L"Samsung: Brightness 100%", L"desk-monitor --target samsung --set brightness 100", L"samsung|set|brightness|100", L"", false});
        presets.push_back({ItemKind::MonitorCmd, L"SAMS", L"Samsung: Brightness 40%", L"desk-monitor --target samsung --set brightness 40", L"samsung|set|brightness|40", L"", false});
        presets.push_back({ItemKind::MonitorCmd, L"SAMS", L"Samsung: Brightness 0% (Min)", L"desk-monitor --target samsung --set brightness 0", L"samsung|set|brightness|0", L"", false});
        presets.push_back({ItemKind::MonitorCmd, L"SAMS", L"Samsung: Contrast 75%", L"Samsung contrast range: 0–100 (try 'mon sam c 0')", L"samsung|set|contrast|75", L"", false});
        presets.push_back({ItemKind::MonitorCmd, L"SAMS", L"Samsung: Contrast 0% (Min)", L"desk-monitor --target samsung --set contrast 0", L"samsung|set|contrast|0", L"", false});
        presets.push_back({ItemKind::MonitorCmd, L"SAMS", L"Samsung: Read live monitor state", L"desk-monitor --target samsung --read", L"samsung|read", L"", false});
    }

    if (al.empty()) return presets;
    for (const auto& p : presets) {
        if (lower_w(p.title + L" " + p.subtitle).find(al) != std::wstring::npos) out.push_back(p);
    }
    return out;
}

std::wstring build_es_cmdline(const std::wstring& es_exe, const std::wstring& query) {
    // Hardcoded flags stay unquoted for es.exe's raw parser; user tokens are ALWAYS double-quoted
    // so tokens starting with '-' or '/' cannot invoke side-effecting switches (-export-txt, -exit, etc.).
    std::wstring cmd = quote_always(es_exe) + L" -n 20 -sort-date-modified-descending";
    std::wistringstream qss(query);
    std::wstring tok;
    while (qss >> tok) {
        // Strip outer quotes if the user typed them, then re-quote safely.
        if (tok.size() >= 2 && tok.front() == L'"' && tok.back() == L'"') {
            tok = tok.substr(1, tok.size() - 2);
        }
        if (tok.empty()) continue;
        cmd += L" ";
        cmd += quote_always(tok);
    }
    return cmd;
}

std::wstring resolve_es_exe() {
    const auto is_file = [](const std::wstring& p) {
        DWORD attr = GetFileAttributesW(p.c_str());
        return attr != INVALID_FILE_ATTRIBUTES && !(attr & FILE_ATTRIBUTE_DIRECTORY);
    };
    const std::vector<std::wstring> candidates = {
        (fs::path(get_exe_dir()) / L"es.exe").wstring(),
        L"C:\\Tools\\Everything\\es.exe",
        L"C:\\Program Files\\Everything\\es.exe",
        L"C:\\Program Files (x86)\\Everything\\es.exe",
    };
    for (const auto& cand : candidates) {
        if (is_file(cand)) return cand;
    }
    // Query PATH explicitly so SearchPathW never checks CWD before PATH.
    DWORD pathLen = GetEnvironmentVariableW(L"PATH", nullptr, 0);
    if (pathLen > 0) {
        std::wstring pathEnv(pathLen, L'\0');
        DWORD got = GetEnvironmentVariableW(L"PATH", pathEnv.data(), pathLen);
        if (got > 0 && got < pathLen) {
            pathEnv.resize(got);
            wchar_t found[MAX_PATH * 2]{};
            DWORD n = SearchPathW(pathEnv.c_str(), L"es.exe", nullptr, static_cast<DWORD>(std::size(found)), found, nullptr);
            if (n > 0 && n < std::size(found)) {
                std::wstring path(found, n);
                if (is_file(path)) return path;
            }
        }
    }
    return {};
}

std::vector<PaletteItem> query_everything_files(const std::wstring& query) {
    std::vector<PaletteItem> out;
    std::wstring es = resolve_es_exe();
    if (es.empty()) {
        out.push_back({ItemKind::Info, L"WARN", L"Everything CLI (es.exe) not found",
                       L"Place es.exe beside desk-palette.exe, in C:\\Tools\\Everything\\, or on PATH", L"", L"", false});
        return out;
    }
    ProcOutput proc = run_child_capture_cmdline(es, build_es_cmdline(es, query), 2000, 65536);
    if (!proc.ok) {
        out.push_back({ItemKind::Info, L"WARN", L"Everything search unavailable",
                       utf8_to_wide(proc.error + " (is Everything running?)"), L"", L"", false});
        return out;
    }
    // es.exe outputs UTF-8 or ACP lines; decode UTF-8 safely (fallback ACP if invalid UTF-8)
    std::istringstream iss(proc.stdout_text);
    std::string line;
    while (std::getline(iss, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        if (line.empty()) continue;
        std::wstring wpath;
        int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, line.data(), static_cast<int>(line.size()), nullptr, 0);
        if (n > 0) {
            wpath.resize(static_cast<size_t>(n));
            MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, line.data(), static_cast<int>(line.size()), wpath.data(), n);
        } else {
            int acp = MultiByteToWideChar(CP_ACP, 0, line.data(), static_cast<int>(line.size()), nullptr, 0);
            if (acp > 0) {
                wpath.resize(static_cast<size_t>(acp));
                MultiByteToWideChar(CP_ACP, 0, line.data(), static_cast<int>(line.size()), wpath.data(), acp);
            }
        }
        if (wpath.empty()) continue;
        fs::path fp(wpath);
        std::wstring fname = fp.filename().wstring();
        if (fname.empty()) fname = wpath;
        std::wstring parent = fp.parent_path().wstring();
        DWORD attr = GetFileAttributesW(wpath.c_str());
        bool is_dir = (attr != INVALID_FILE_ATTRIBUTES && (attr & FILE_ATTRIBUTE_DIRECTORY));
        out.push_back({ItemKind::File, is_dir ? L"DIR" : L"FILE", fname, parent, wpath, wpath, is_dir});
    }
    return out;
}

// ---------- Palette Window State ----------
struct AsyncResult {
    uint64_t seq = 0;
    std::vector<PaletteItem> items;
    bool set_detail = false;
    std::wstring detail_text;
    std::wstring status_text;
    bool update_monitors = false;
    std::vector<DiscoveredMonitorInfo> discovered_monitors;
    std::vector<std::string> discovered_layouts;
    bool invalidate_monitors = false;
};

struct AsyncSink {
    std::mutex mu;
    bool shutting_down = false;
    HWND hwnd = nullptr;
    std::vector<AsyncResult> queue;

    void post(AsyncResult r) {
        HWND target = nullptr;
        {
            std::lock_guard<std::mutex> lk(mu);
            if (shutting_down || !hwnd) return;
            queue.push_back(std::move(r));
            target = hwnd;
        }
        PostMessageW(target, WM_APP_ASYNC_DONE, 0, 0);
    }
};

struct AppState {
    HWND hwnd = nullptr;
    HWND input = nullptr;
    HWND detail = nullptr;
    WNDPROC orig_input_proc = nullptr;
    HFONT font_input = nullptr;
    HFONT font_title = nullptr;
    HFONT font_sub = nullptr;
    HFONT font_badge = nullptr;
    HFONT font_detail = nullptr;
    HBRUSH br_bg = nullptr;
    HBRUSH br_field = nullptr;
    HBRUSH br_sel = nullptr;
    HBRUSH br_panel = nullptr;
    HBRUSH br_border = nullptr;
    HBRUSH br_accent = nullptr;

    NOTIFYICONDATAW nid{};
    bool tray_added = false;
    bool visible = false;
    bool hotkey_ok = false;

    std::wstring repo_root;
    bool standalone = false;
    std::wstring mode_hint = L"ALT+SPACE  |  FILES · r VAULT · aai AI · mon · svc · ssh · err";
    std::vector<PaletteItem> items;
    std::vector<DiscoveredMonitorInfo> cached_monitors;
    std::vector<std::string> cached_layouts;
    ULONGLONG monitors_discovered_ms = 0;
    bool monitor_discovery_inflight = false;
    int selected = 0;
    int scroll_top = 0;
    bool detail_visible = false;

    std::atomic<uint64_t> seq{0};
    std::shared_ptr<AsyncSink> sink;
};

AppState g_app;

void update_layout() {
    int list_rows = std::min(static_cast<int>(g_app.items.size()), MAX_VISIBLE_ROWS);
    int list_h = list_rows * ROW_HEIGHT;
    int det_h = g_app.detail_visible ? DETAIL_HEIGHT : 0;
    int total_h = INPUT_HEIGHT + HINT_HEIGHT + list_h + det_h + 10;

    RECT rc{};
    GetWindowRect(g_app.hwnd, &rc);
    SetWindowPos(g_app.hwnd, HWND_TOPMOST, rc.left, rc.top, PAL_WIDTH, total_h,
                 SWP_NOACTIVATE | (g_app.visible ? SWP_SHOWWINDOW : SWP_HIDEWINDOW));

    if (g_app.detail_visible) {
        MoveWindow(g_app.detail, 10, INPUT_HEIGHT + HINT_HEIGHT + list_h + 4,
                   PAL_WIDTH - 20, DETAIL_HEIGHT - 8, TRUE);
        ShowWindow(g_app.detail, SW_SHOWNOACTIVATE);
    } else {
        ShowWindow(g_app.detail, SW_HIDE);
    }
    InvalidateRect(g_app.hwnd, nullptr, TRUE);
}

void show_palette() {
    POINT pt{};
    GetCursorPos(&pt);
    HMONITOR mon = MonitorFromPoint(pt, MONITOR_DEFAULTTONEAREST);
    MONITORINFO mi{};
    mi.cbSize = sizeof(mi);
    GetMonitorInfoW(mon, &mi);
    int x = mi.rcWork.left + ((mi.rcWork.right - mi.rcWork.left) - PAL_WIDTH) / 2;
    int y = mi.rcWork.top + std::max(60L, (mi.rcWork.bottom - mi.rcWork.top) / 6);

    g_app.visible = true;
    SetWindowPos(g_app.hwnd, HWND_TOPMOST, x, y, PAL_WIDTH, 0, SWP_NOSIZE | SWP_SHOWWINDOW);
    update_layout();
    SetForegroundWindow(g_app.hwnd);
    SetFocus(g_app.input);
    SendMessageW(g_app.input, EM_SETSEL, 0, -1);
}

void hide_palette() {
    g_app.visible = false;
    ShowWindow(g_app.hwnd, SW_HIDE);
}

void set_detail_text(const std::wstring& txt) {
    g_app.detail_visible = !txt.empty();
    SetWindowTextW(g_app.detail, txt.c_str());
    update_layout();
}

void run_query_now() {
    int len = GetWindowTextLengthW(g_app.input);
    std::wstring text(static_cast<size_t>(len), L'\0');
    if (len > 0) GetWindowTextW(g_app.input, text.data(), len + 1);

    ParsedQuery pq = parse_query(text);
    uint64_t my_seq = ++g_app.seq;
    g_app.selected = 0;
    g_app.scroll_top = 0;

    if (pq.mode == QueryMode::FilesAndHome && pq.arg.empty()) {
        g_app.mode_hint = g_app.standalone
            ? L"DESK PALETTE (0 MB VRAM)  |  Enter: Run  ·  Shift+Enter: Reveal  ·  Ctrl+C: Copy  ·  Esc: Hide"
            : L"GODBRAIN PALETTE (0 MB VRAM)  |  Enter: Run  ·  Shift+Enter: Reveal  ·  Ctrl+C: Copy  ·  Esc: Hide";
        g_app.items = build_home_items(g_app.standalone);
        g_app.detail_visible = false;
        update_layout();
        return;
    }

    if (pq.mode == QueryMode::Ssh) {
        g_app.mode_hint = L"SSH (~/.ssh/config)  |  Enter: Connect in terminal  ·  Ctrl+C: Copy ssh command";
        auto hosts = load_user_ssh_config();
        std::wstring fl = lower_w(pq.arg);
        g_app.items.clear();
        for (const auto& h : hosts) {
            std::wstring alias = utf8_to_wide(h.alias);
            std::wstring sub = utf8_to_wide((h.user.empty() ? "" : h.user + "@") +
                                            (h.hostname.empty() ? h.alias : h.hostname) +
                                            (h.port.empty() ? "" : ":" + h.port));
            if (fl.empty() || lower_w(alias + L" " + sub).find(fl) != std::wstring::npos) {
                g_app.items.push_back({ItemKind::SshHost, L"SSH", alias, sub, alias, L"ssh " + alias, true});
            }
        }
        if (g_app.items.empty()) {
            g_app.items.push_back({ItemKind::Info, L"SSH", L"No matching SSH hosts in ~/.ssh/config",
                                   L"Add Host entries to %USERPROFILE%\\.ssh\\config", L"", L"", false});
        }
        g_app.detail_visible = false;
        update_layout();
        return;
    }

    if (pq.mode == QueryMode::Services) {
        g_app.mode_hint = L"WINDOWS SERVICES (read-only SCM)  |  Enter: Open services.msc  ·  Ctrl+C: Copy name";
        auto svcs = query_services_readonly();
        std::wstring fl = lower_w(pq.arg);
        g_app.items.clear();
        for (const auto& s : svcs) {
            if (!fl.empty() && lower_w(s.name + L" " + s.display).find(fl) == std::wstring::npos) continue;
            std::wstring st = service_state_label(s.state);
            if (s.pid > 0) st += L" · PID " + std::to_wstring(s.pid);
            g_app.items.push_back({ItemKind::Service,
                                   s.state == SERVICE_RUNNING ? L"UP" : L"STOP",
                                   s.name + L"  —  " + s.display,
                                   st, s.name, s.name + L" (" + st + L")",
                                   s.state == SERVICE_RUNNING});
            if (g_app.items.size() >= 30) break;
        }
        g_app.detail_visible = false;
        update_layout();
        return;
    }

    if (pq.mode == QueryMode::Errors) {
        g_app.mode_hint = L"ERROR CODES (Win32 / HRESULT / NTSTATUS)  |  Enter / Ctrl+C: Copy full details";
        g_app.items = lookup_error_items(pq.arg);
        if (g_app.items.size() == 1 && !g_app.items[0].detail_text.empty()) {
            set_detail_text(g_app.items[0].detail_text);
        } else {
            g_app.detail_visible = false;
            update_layout();
        }
        return;
    }

    if (pq.mode == QueryMode::Monitor) {
        auto scenes = load_monitor_scenes_from(get_scenes_file_path());
        g_app.mode_hint = L"MONITORS & SCENES (DDC/CI)  |  'mon 50'  ·  'mon save Sleep'  ·  'mon delete <name>'  ·  'mon refresh'";
        g_app.items = build_monitor_items(pq.arg, g_app.cached_monitors, scenes, g_app.cached_layouts);
        g_app.detail_visible = false;
        update_layout();

        const ULONGLONG now = GetTickCount64();
        const bool stale = (g_app.monitors_discovered_ms == 0 || (now - g_app.monitors_discovered_ms) > 30000);
        if (stale && !g_app.monitor_discovery_inflight) {
            g_app.monitor_discovery_inflight = true;
            std::wstring repo = g_app.repo_root;
            auto sink = g_app.sink;
            std::thread([sink, repo]() {
                AsyncResult r;
                r.update_monitors = true;
                const std::wstring mon_exe = resolve_tool_exe(L"desk-monitor.exe", repo);
                const std::wstring disp_exe = resolve_tool_exe(L"display-profiles.exe", repo);
                ProcOutput mp = run_child_capture(mon_exe, {L"--discover"}, 10000, 65536);
                if (mp.ok) r.discovered_monitors = parse_discovered_monitors(mp.stdout_text);
                ProcOutput dp = run_child_capture(disp_exe, {L"--list"}, 5000, 65536);
                if (dp.ok) r.discovered_layouts = parse_display_profile_names(dp.stdout_text);
                if (sink) sink->post(std::move(r));
            }).detach();
        }
        return;
    }

    if (pq.mode == QueryMode::Vault) {
        g_app.mode_hint = L"VAULT RECALL (0-GPU MongoDB /api/context)  |  Press Enter to search  ·  Ctrl+C: Copy";
        g_app.items.clear();
        std::wstring q = pq.arg;
        g_app.items.push_back({ItemKind::VaultTrigger, L"VAULT",
                               q.empty() ? L"Type a query after 'r ' and press Enter" : (L"Search MongoDB Vault: " + q),
                               L"Zero GPU · searches Golden Records + Research shelf", q, L"", true});
        update_layout();
        return;
    }

    if (pq.mode == QueryMode::Aai) {
        const bool force_gpu = (!pq.arg.empty() && pq.arg[0] == L'!');
        const std::wstring clean_q = force_gpu ? trim_w(pq.arg.substr(1)) : pq.arg;
        g_app.mode_hint = force_gpu
            ? L"LOCAL AI (FORCE GPU Qwen /api/aai, no exec_host)  |  Press Enter to ask  ·  Ctrl+C: Copy"
            : L"LOCAL AI (0-GPU MongoDB/Sensors first, Qwen fallback)  |  'aai! ' forces GPU  ·  Enter to ask";
        g_app.items.clear();
        g_app.items.push_back({ItemKind::AaiTrigger, force_gpu ? L"GPU" : L"AAI",
                               clean_q.empty()
                                   ? (force_gpu ? L"Type a prompt after 'aai! ' to force GPU Qwen" : L"Type a prompt after 'aai ' and press Enter")
                                   : ((force_gpu ? L"Ask Local AI (Force GPU): " : L"Ask Local AI (0-GPU first): ") + clean_q),
                               force_gpu
                                   ? L"127.0.0.1:8083/api/aai · force_gpu=true · allow_exec=false"
                                   : L"127.0.0.1:8083/api/aai · 0-GPU host/MongoDB first · Qwen fallback",
                               pq.arg, L"", !force_gpu});
        update_layout();
        return;
    }

    // Default: Everything file search asynchronously
    g_app.mode_hint = L"EVERYTHING SEARCH  |  Enter: Open  ·  Shift+Enter: Reveal in Explorer  ·  Ctrl+C: Copy path";
    std::wstring search_q = pq.arg;
    auto sink = g_app.sink;
    std::thread([sink, my_seq, search_q]() {
        AsyncResult r;
        r.seq = my_seq;
        r.items = query_everything_files(search_q);
        if (r.items.empty()) {
            r.items.push_back({ItemKind::Info, L"NONE", L"No files matched: " + search_q,
                               L"Try prefix: r <vault>, aai <ai>, mon, svc, ssh, err", L"", L"", false});
        }
        if (sink) sink->post(std::move(r));
    }).detach();
}

void execute_selected(bool shift_held) {
    if (g_app.items.empty() || g_app.selected < 0 || g_app.selected >= static_cast<int>(g_app.items.size())) return;
    const PaletteItem item = g_app.items[static_cast<size_t>(g_app.selected)];

    switch (item.kind) {
        case ItemKind::Action:
            if (!item.payload.empty()) {
                SetWindowTextW(g_app.input, item.payload.c_str());
                int l = static_cast<int>(item.payload.size());
                SendMessageW(g_app.input, EM_SETSEL, l, l);
                run_query_now();
            }
            break;

        case ItemKind::File: {
            if (GetFileAttributesW(item.payload.c_str()) == INVALID_FILE_ATTRIBUTES) break;
            if (shift_held) {
                std::wstring params = L"/select," + quote_arg(item.payload);
                ShellExecuteW(nullptr, L"open", L"explorer.exe", params.c_str(), nullptr, SW_SHOWNORMAL);
            } else {
                ShellExecuteW(nullptr, L"open", item.payload.c_str(), nullptr, nullptr, SW_SHOWNORMAL);
            }
            hide_palette();
            break;
        }

        case ItemKind::SshHost: {
            if (!is_safe_ssh_alias(wide_to_utf8(item.payload))) break;
            std::wstring params = L"ssh " + item.payload;
            // Prefer Windows Terminal if installed, else direct ssh.exe
            HINSTANCE rc = ShellExecuteW(nullptr, L"open", L"wt.exe", params.c_str(), nullptr, SW_SHOWNORMAL);
            if (reinterpret_cast<INT_PTR>(rc) <= 32) {
                ShellExecuteW(nullptr, L"open", L"ssh.exe", item.payload.c_str(), nullptr, SW_SHOWNORMAL);
            }
            hide_palette();
            break;
        }

        case ItemKind::Service:
            ShellExecuteW(nullptr, L"open", L"services.msc", nullptr, nullptr, SW_SHOWNORMAL);
            hide_palette();
            break;

        case ItemKind::ErrorCode:
            copy_to_clipboard(g_app.hwnd, item.detail_text.empty() ? item.title : item.detail_text);
            set_detail_text((item.detail_text.empty() ? item.title : item.detail_text) + L"\r\n[Copied to clipboard]");
            break;

        case ItemKind::MonitorCmd: {
            uint64_t my_seq = ++g_app.seq;
            std::wstring repo = g_app.repo_root;
            std::wstring payload = item.payload;
            auto sink = g_app.sink;
            set_detail_text(L"Applying monitor / display command...");
            std::thread([sink, my_seq, repo, payload]() {
                std::vector<std::wstring> parts;
                size_t start = 0;
                while (start <= payload.size()) {
                    size_t bar = payload.find(L'|', start);
                    parts.push_back(bar == std::wstring::npos ? payload.substr(start) : payload.substr(start, bar - start));
                    if (bar == std::wstring::npos) break;
                    start = bar + 1;
                }
                const std::wstring mon_exe = resolve_tool_exe(L"desk-monitor.exe", repo);
                const std::wstring disp_exe = resolve_tool_exe(L"display-profiles.exe", repo);
                auto fmt_output = [](const std::string& label, const ProcOutput& pr) -> std::string {
                    if (pr.ok) {
                        try {
                            return label + ":\n" + json::parse(pr.stdout_text).dump(2);
                        } catch (...) {
                            return label + ":\n" + pr.stdout_text;
                        }
                    }
                    return label + " FAILED (" + pr.error + "):\n" + pr.stdout_text;
                };

                AsyncResult r;
                r.seq = my_seq;
                r.set_detail = true;
                if (parts.size() >= 2 && parts[0] == L"refresh") {
                    ProcOutput mp = run_child_capture(mon_exe, {L"--discover"}, 12000, 65536);
                    ProcOutput dp = run_child_capture(disp_exe, {L"--list"}, 5000, 65536);
                    r.update_monitors = true;
                    if (mp.ok) r.discovered_monitors = parse_discovered_monitors(mp.stdout_text);
                    if (dp.ok) r.discovered_layouts = parse_display_profile_names(dp.stdout_text);
                    r.detail_text = utf8_to_wide(fmt_output("desk-monitor --discover", mp) + "\n\n" +
                                                 fmt_output("display-profiles --list", dp));
                } else if (parts.size() >= 2 && parts[0] == L"scene_save") {
                    const std::string sname = wide_to_utf8(parts[1]);
                    const std::string prof_name = "Scene - " + sname;
                    std::string log;
                    ProcOutput dp = run_child_capture(disp_exe, {L"--save", utf8_to_wide(prof_name), L"--overwrite"}, 10000, 65536);
                    log += fmt_output("1. Snapshot display layout (" + prof_name + ")", dp) + "\n\n";
                    ProcOutput mp = run_child_capture(mon_exe, {L"--discover"}, 12000, 65536);
                    auto mons = mp.ok ? parse_discovered_monitors(mp.stdout_text) : std::vector<DiscoveredMonitorInfo>{};
                    log += "2. Snapshot active DDC/CI monitors: found " + std::to_string(mons.size()) + "\n";

                    MonitorScene sc;
                    sc.name = sname;
                    sc.display_profile = dp.ok ? prof_name : "";
                    for (const auto& m : mons) {
                        if (m.ddc_supported && (m.brightness >= 0 || m.contrast >= 0)) {
                            sc.monitors.push_back({m.id, m.name, m.brightness, m.contrast});
                            log += "   - " + m.name + " [" + m.id + "]: brightness=" + std::to_string(m.brightness) +
                                   ", contrast=" + std::to_string(m.contrast) + "\n";
                        }
                    }
                    const fs::path spath = get_scenes_file_path();
                    auto scenes = load_monitor_scenes_from(spath);
                    bool replaced = false;
                    for (auto& existing : scenes) {
                        if (lower_a(existing.name) == lower_a(sname)) {
                            existing = sc;
                            replaced = true;
                            break;
                        }
                    }
                    if (!replaced) scenes.push_back(sc);
                    bool saved = save_monitor_scenes_to(spath, scenes);
                    log += "\n3. Saved to " + wide_to_utf8(spath.wstring()) + ": " + (saved ? "OK" : "FAILED");
                    r.invalidate_monitors = true;
                    r.detail_text = utf8_to_wide(log);
                } else if (parts.size() >= 2 && parts[0] == L"scene_delete") {
                    const std::string sname = wide_to_utf8(parts[1]);
                    const fs::path spath = get_scenes_file_path();
                    auto scenes = load_monitor_scenes_from(spath);
                    std::string prof_to_del;
                    auto it = std::remove_if(scenes.begin(), scenes.end(), [&](const MonitorScene& sc) {
                        if (lower_a(sc.name) == lower_a(sname)) {
                            prof_to_del = sc.display_profile;
                            return true;
                        }
                        return false;
                    });
                    bool removed = (it != scenes.end());
                    scenes.erase(it, scenes.end());
                    bool saved = removed ? save_monitor_scenes_to(spath, scenes) : false;
                    std::string log = removed
                        ? ("Removed scene '" + sname + "': " + (saved ? "OK" : "SAVE FAILED") + "\n")
                        : ("Scene '" + sname + "' not found.\n");
                    if (!prof_to_del.empty()) {
                        ProcOutput dp = run_child_capture(disp_exe, {L"--delete", utf8_to_wide(prof_to_del)}, 5000, 65536);
                        log += fmt_output("Delete display layout (" + prof_to_del + ")", dp);
                    }
                    r.invalidate_monitors = true;
                    r.detail_text = utf8_to_wide(log);
                } else if (parts.size() >= 2 && parts[0] == L"scene") {
                    const std::string sname = wide_to_utf8(parts[1]);
                    auto scenes = load_monitor_scenes_from(get_scenes_file_path());
                    const MonitorScene* target_sc = nullptr;
                    for (const auto& sc : scenes) {
                        if (lower_a(sc.name) == lower_a(sname)) { target_sc = &sc; break; }
                    }
                    if (!target_sc) {
                        r.detail_text = L"Saved scene not found: " + parts[1];
                    } else {
                        std::string log;
                        int step = 1;
                        if (!target_sc->display_profile.empty()) {
                            ProcOutput dp = run_child_capture(disp_exe, {L"--apply", utf8_to_wide(target_sc->display_profile), L"--no-confirm"}, 25000, 65536);
                            log += fmt_output(std::to_string(step++) + ". Apply Layout (" + target_sc->display_profile + ")", dp) + "\n\n";
                            if (dp.ok && !target_sc->monitors.empty()) Sleep(400);
                        }
                        for (const auto& ms : target_sc->monitors) {
                            const std::wstring wid = utf8_to_wide(ms.id);
                            const std::string mlabel = ms.name.empty() ? ms.id : ms.name;
                            if (ms.brightness >= 0) {
                                ProcOutput pb = run_child_capture(mon_exe, {L"--target-id", wid, L"--set", L"brightness", std::to_wstring(ms.brightness)}, 15000, 65536);
                                log += fmt_output(std::to_string(step++) + ". " + mlabel + " Brightness " + std::to_string(ms.brightness) + "%", pb) + "\n\n";
                            }
                            if (ms.contrast >= 0) {
                                ProcOutput pc = run_child_capture(mon_exe, {L"--target-id", wid, L"--set", L"contrast", std::to_wstring(ms.contrast)}, 15000, 65536);
                                log += fmt_output(std::to_string(step++) + ". " + mlabel + " Contrast " + std::to_string(ms.contrast) + "%", pc) + "\n\n";
                            }
                        }
                        r.invalidate_monitors = true;
                        r.detail_text = utf8_to_wide(log);
                    }
                } else if (parts.size() >= 3 && parts[0] == L"gen") {
                    std::vector<std::wstring> args = {L"--target-id", parts[1]};
                    if (parts[2] == L"read") {
                        args.push_back(L"--read");
                    } else if (parts[2] == L"set" && parts.size() >= 5) {
                        args.push_back(L"--set");
                        args.push_back(parts[3]);
                        args.push_back(parts[4]);
                    }
                    ProcOutput pr = run_child_capture(mon_exe, args, 15000, 65536);
                    r.invalidate_monitors = true;
                    r.detail_text = utf8_to_wide(fmt_output("desk-monitor", pr));
                } else if (parts.size() >= 2 && parts[0] == L"layout") {
                    ProcOutput pr = run_child_capture(disp_exe, {L"--apply", parts[1], L"--no-confirm"}, 25000, 65536);
                    r.invalidate_monitors = true;
                    r.detail_text = utf8_to_wide(fmt_output("display-profiles", pr));
                } else if (parts.size() >= 2 && parts[0] == L"sleep") {
                    // Apply ComfortView preset first (presets can reset brightness/contrast), then 0%/25%, then Dell-only layout.
                    std::string log;
                    ProcOutput p1 = run_child_capture(mon_exe, {L"--target", L"dell", L"--set", L"preset", L"comfortview"}, 15000, 65536);
                    log += fmt_output("1. Dell ComfortView", p1) + "\n\n";
                    ProcOutput p2 = run_child_capture(mon_exe, {L"--target", L"dell", L"--set", L"brightness", L"0"}, 15000, 65536);
                    log += fmt_output("2. Dell Brightness 0%", p2) + "\n\n";
                    ProcOutput p3 = run_child_capture(mon_exe, {L"--target", L"dell", L"--set", L"contrast", L"25"}, 15000, 65536);
                    log += fmt_output("3. Dell Contrast 25%", p3) + "\n\n";
                    ProcOutput p4 = run_child_capture(disp_exe, {L"--apply", parts[1], L"--no-confirm"}, 25000, 65536);
                    log += fmt_output("4. Display Layout (" + wide_to_utf8(parts[1]) + ")", p4);
                    r.invalidate_monitors = true;
                    r.detail_text = utf8_to_wide(log);
                } else {
                    std::vector<std::wstring> args;
                    if (parts.size() >= 2) {
                        args.push_back(L"--target");
                        args.push_back(parts[0]);
                        if (parts[1] == L"read") args.push_back(L"--read");
                        else if (parts[1] == L"cycle-dark") args.push_back(L"--cycle-dark");
                        else if (parts[1] == L"set" && parts.size() >= 4) {
                            args.push_back(L"--set");
                            args.push_back(parts[2]);
                            args.push_back(parts[3]);
                        }
                    }
                    ProcOutput pr = run_child_capture(mon_exe, args, 15000, 65536);
                    r.invalidate_monitors = true;
                    r.detail_text = utf8_to_wide(fmt_output("desk-monitor", pr));
                }
                r.detail_text = normalize_crlf(r.detail_text);
                if (sink) sink->post(std::move(r));
            }).detach();
            break;
        }

        case ItemKind::VaultTrigger: {
            if (item.payload.empty()) break;
            uint64_t my_seq = ++g_app.seq;
            std::wstring q = item.payload;
            auto sink = g_app.sink;
            set_detail_text(L"Searching MongoDB Vault (0-GPU)...");
            std::thread([sink, my_seq, q]() {
                AsyncResult r;
                r.seq = my_seq;
                r.set_detail = true;
                r.detail_text = query_vault_context(q);
                if (sink) sink->post(std::move(r));
            }).detach();
            break;
        }

        case ItemKind::AaiTrigger: {
            if (item.payload.empty()) break;
            const bool force_gpu = (item.payload[0] == L'!');
            const std::wstring q = force_gpu ? trim_w(item.payload.substr(1)) : item.payload;
            if (q.empty()) break;
            uint64_t my_seq = ++g_app.seq;
            auto sink = g_app.sink;
            set_detail_text(force_gpu
                ? L"Asking local AI on GPU (/api/aai, force_gpu=true)..."
                : L"Querying 0-GPU sensors/MongoDB first (Qwen fallback if needed)...");
            std::thread([sink, my_seq, q, force_gpu]() {
                AsyncResult r;
                r.seq = my_seq;
                r.set_detail = true;
                r.detail_text = query_local_aai(q, force_gpu);
                if (sink) sink->post(std::move(r));
            }).detach();
            break;
        }

        case ItemKind::Info:
            break;
    }
}

void copy_selected_or_detail() {
    if (g_app.detail_visible) {
        int len = GetWindowTextLengthW(g_app.detail);
        if (len > 0) {
            std::wstring txt(static_cast<size_t>(len), L'\0');
            GetWindowTextW(g_app.detail, txt.data(), len + 1);
            copy_to_clipboard(g_app.hwnd, txt);
            g_app.mode_hint = L"Copied detail output to clipboard.";
            InvalidateRect(g_app.hwnd, nullptr, FALSE);
            return;
        }
    }
    if (!g_app.items.empty() && g_app.selected >= 0 && g_app.selected < static_cast<int>(g_app.items.size())) {
        const auto& it = g_app.items[static_cast<size_t>(g_app.selected)];
        std::wstring txt = !it.detail_text.empty() ? it.detail_text : (!it.payload.empty() ? it.payload : it.title);
        copy_to_clipboard(g_app.hwnd, txt);
        g_app.mode_hint = L"Copied: " + it.title;
        InvalidateRect(g_app.hwnd, nullptr, FALSE);
    }
}

void move_selection(int delta) {
    if (g_app.items.empty()) return;
    int count = static_cast<int>(g_app.items.size());
    g_app.selected = std::clamp(g_app.selected + delta, 0, count - 1);
    if (g_app.selected < g_app.scroll_top) g_app.scroll_top = g_app.selected;
    if (g_app.selected >= g_app.scroll_top + MAX_VISIBLE_ROWS) {
        g_app.scroll_top = g_app.selected - MAX_VISIBLE_ROWS + 1;
    }
    InvalidateRect(g_app.hwnd, nullptr, FALSE);
}

LRESULT CALLBACK InputSubclassProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    if (msg == WM_KEYDOWN) {
        if (wp == VK_ESCAPE) {
            if (g_app.detail_visible) {
                g_app.detail_visible = false;
                update_layout();
            } else {
                hide_palette();
            }
            return 0;
        }
        if (wp == VK_DOWN) { move_selection(1); return 0; }
        if (wp == VK_UP) { move_selection(-1); return 0; }
        if (wp == VK_NEXT) { move_selection(MAX_VISIBLE_ROWS); return 0; }
        if (wp == VK_PRIOR) { move_selection(-MAX_VISIBLE_ROWS); return 0; }
        if (wp == VK_RETURN) {
            execute_selected((GetKeyState(VK_SHIFT) & 0x8000) != 0);
            return 0;
        }
        if (wp == 'C' && (GetKeyState(VK_CONTROL) & 0x8000)) {
            DWORD s = 0, e = 0;
            SendMessageW(hwnd, EM_GETSEL, reinterpret_cast<WPARAM>(&s), reinterpret_cast<LPARAM>(&e));
            if (s == e) {
                copy_selected_or_detail();
                return 0;
            }
        }
    } else if (msg == WM_CHAR) {
        if (wp == VK_RETURN || wp == VK_ESCAPE) return 0; // silence default EDIT beep
    }
    return CallWindowProcW(g_app.orig_input_proc, hwnd, msg, wp, lp);
}

void render_palette_dc(HDC mem, int width, int height, const std::wstring* static_input_text = nullptr) {
    RECT rc{0, 0, width, height};
    FillRect(mem, &rc, g_app.br_bg);
    SetBkMode(mem, TRANSPARENT);
    HGDIOBJ old_font = SelectObject(mem, g_app.font_sub);

    if (static_input_text) {
        RECT field_rc{14, 10, width - 14, INPUT_HEIGHT - 10};
        FillRect(mem, &field_rc, g_app.br_field);
        SelectObject(mem, g_app.font_input);
        const bool is_placeholder = static_input_text->empty();
        SetTextColor(mem, is_placeholder ? COL_MUTED : COL_INK);
        const std::wstring shown = is_placeholder
            ? L"Type to search files, or: mon · r <vault> · aai · svc · ssh · err"
            : *static_input_text;
        RECT txt_rc{field_rc.left + 8, field_rc.top, field_rc.right - 8, field_rc.bottom};
        DrawTextW(mem, shown.c_str(), -1, &txt_rc, DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS | DT_NOPREFIX);
    }

    // Input separator
    RECT sep1{0, INPUT_HEIGHT - 1, width, INPUT_HEIGHT};
    FillRect(mem, &sep1, g_app.br_border);

    // Hint bar
    RECT hint_bg{0, INPUT_HEIGHT, width, INPUT_HEIGHT + HINT_HEIGHT};
    FillRect(mem, &hint_bg, g_app.br_panel);
    SetTextColor(mem, COL_MUTED);
    SelectObject(mem, g_app.font_sub);
    RECT hint_rc{12, INPUT_HEIGHT + 3, width - 12, INPUT_HEIGHT + HINT_HEIGHT - 2};
    DrawTextW(mem, g_app.mode_hint.c_str(), -1, &hint_rc, DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS | DT_NOPREFIX);

    // Result rows
    int y = INPUT_HEIGHT + HINT_HEIGHT;
    int max_draw = std::min(static_cast<int>(g_app.items.size()) - g_app.scroll_top, MAX_VISIBLE_ROWS);
    for (int i = 0; i < max_draw; ++i) {
        int idx = g_app.scroll_top + i;
        const auto& it = g_app.items[static_cast<size_t>(idx)];
        bool is_sel = (idx == g_app.selected);

        RECT row_rc{0, y, width, y + ROW_HEIGHT};
        FillRect(mem, &row_rc, is_sel ? g_app.br_sel : g_app.br_bg);
        if (is_sel) {
            RECT bar{0, y, 4, y + ROW_HEIGHT};
            FillRect(mem, &bar, g_app.br_accent);
        }

        // Badge pill
        RECT badge_rc{12, y + 10, 68, y + 30};
        FillRect(mem, &badge_rc, g_app.br_panel);
        SelectObject(mem, g_app.font_badge);
        SetTextColor(mem, it.accent_green ? COL_OK : COL_BADGE);
        DrawTextW(mem, it.badge.c_str(), -1, &badge_rc, DT_SINGLELINE | DT_CENTER | DT_VCENTER | DT_NOPREFIX);

        // Title
        SelectObject(mem, g_app.font_title);
        SetTextColor(mem, COL_INK);
        RECT title_rc{78, y + 4, width - 14, y + 23};
        DrawTextW(mem, it.title.c_str(), -1, &title_rc, DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX);

        // Subtitle
        SelectObject(mem, g_app.font_sub);
        SetTextColor(mem, COL_MUTED);
        RECT sub_rc{78, y + 22, width - 14, y + 39};
        DrawTextW(mem, it.subtitle.c_str(), -1, &sub_rc, DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX);

        y += ROW_HEIGHT;
    }

    // Outer border
    FrameRect(mem, &rc, g_app.br_border);
    SelectObject(mem, old_font);
}

void paint_palette(HWND hwnd) {
    PAINTSTRUCT ps{};
    HDC hdc = BeginPaint(hwnd, &ps);
    RECT rc{};
    GetClientRect(hwnd, &rc);

    HDC mem = CreateCompatibleDC(hdc);
    HBITMAP bmp = CreateCompatibleBitmap(hdc, rc.right, rc.bottom);
    HGDIOBJ old_bmp = SelectObject(mem, bmp);

    render_palette_dc(mem, rc.right, rc.bottom, nullptr);

    BitBlt(hdc, 0, 0, rc.right, rc.bottom, mem, 0, 0, SRCCOPY);
    SelectObject(mem, old_bmp);
    DeleteObject(bmp);
    DeleteDC(mem);
    EndPaint(hwnd, &ps);
}

void init_gdi_resources() {
    g_app.font_input  = CreateFontW(-20, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, L"Segoe UI");
    g_app.font_title  = CreateFontW(-15, 0, 0, 0, FW_SEMIBOLD, FALSE, FALSE, FALSE, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, L"Segoe UI");
    g_app.font_sub    = CreateFontW(-12, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, L"Segoe UI");
    g_app.font_badge  = CreateFontW(-11, 0, 0, 0, FW_BOLD, FALSE, FALSE, FALSE, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, L"Consolas");
    g_app.font_detail = CreateFontW(-13, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, L"Consolas");

    g_app.br_bg     = CreateSolidBrush(COL_BG);
    g_app.br_field  = CreateSolidBrush(COL_FIELD);
    g_app.br_sel    = CreateSolidBrush(COL_SEL);
    g_app.br_panel  = CreateSolidBrush(COL_PANEL);
    g_app.br_border = CreateSolidBrush(COL_BORDER);
    g_app.br_accent = CreateSolidBrush(COL_ACCENT);
}

void free_gdi_resources() {
    DeleteObject(g_app.font_input);
    DeleteObject(g_app.font_title);
    DeleteObject(g_app.font_sub);
    DeleteObject(g_app.font_badge);
    DeleteObject(g_app.font_detail);
    DeleteObject(g_app.br_bg);
    DeleteObject(g_app.br_field);
    DeleteObject(g_app.br_sel);
    DeleteObject(g_app.br_panel);
    DeleteObject(g_app.br_border);
    DeleteObject(g_app.br_accent);
}

int render_capture_png(const std::wstring& out_path, const std::wstring& query) {
    SetProcessDPIAware();
    init_gdi_resources();
    struct Guard { ~Guard() { free_gdi_resources(); } } gdi_guard;

    ParsedQuery pq = parse_query(query);
    if (pq.mode == QueryMode::Monitor) {
        g_app.mode_hint = L"MONITOR DDC/CI (desk-monitor.exe)  |  Enter: Apply  ·  Try 'mon 60' or 'mon samsung 40'";
        g_app.items = build_monitor_items(pq.arg);
    } else if (pq.mode == QueryMode::Errors) {
        g_app.mode_hint = L"ERROR CODES (Win32 / HRESULT / NTSTATUS)  |  Enter / Ctrl+C: Copy full details";
        g_app.items = lookup_error_items(pq.arg);
    } else {
        g_app.mode_hint = L"GODBRAIN PALETTE (0 MB VRAM)  |  Enter: Run  ·  Shift+Enter: Reveal  ·  Ctrl+C: Copy  ·  Esc: Hide";
        g_app.items = build_home_items();
    }
    g_app.selected = 0;
    g_app.scroll_top = 0;

    int list_rows = std::min(static_cast<int>(g_app.items.size()), MAX_VISIBLE_ROWS);
    int width = PAL_WIDTH;
    int height = INPUT_HEIGHT + HINT_HEIGHT + list_rows * ROW_HEIGHT + 10;

    BITMAPINFO bmi{};
    bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bmi.bmiHeader.biWidth = width;
    bmi.bmiHeader.biHeight = -height; // top-down BGRA
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 32;
    bmi.bmiHeader.biCompression = BI_RGB;

    void* bits = nullptr;
    HDC screen = GetDC(nullptr);
    HDC mem = CreateCompatibleDC(screen);
    HBITMAP dib = CreateDIBSection(screen, &bmi, DIB_RGB_COLORS, &bits, nullptr, 0);
    ReleaseDC(nullptr, screen);
    if (!dib || !bits) {
        if (dib) DeleteObject(dib);
        DeleteDC(mem);
        return 1;
    }
    HGDIOBJ old_bmp = SelectObject(mem, dib);
    render_palette_dc(mem, width, height, &query);
    GdiFlush();

    // Force opaque alpha channel on GDI 32bpp DIB pixels for crisp PNG output.
    uint32_t* px = static_cast<uint32_t*>(bits);
    const size_t total_px = static_cast<size_t>(width) * static_cast<size_t>(height);
    for (size_t i = 0; i < total_px; ++i) px[i] |= 0xFF000000u;

    HRESULT hr = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    bool com_init = SUCCEEDED(hr);
    int rc = 1;
    {
        using Microsoft::WRL::ComPtr;
        ComPtr<IWICImagingFactory> factory;
        ComPtr<IWICStream> stream;
        ComPtr<IWICBitmapEncoder> encoder;
        ComPtr<IWICBitmapFrameEncode> frame;
        if (SUCCEEDED(CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&factory))) &&
            SUCCEEDED(factory->CreateStream(&stream)) &&
            SUCCEEDED(stream->InitializeFromFilename(out_path.c_str(), GENERIC_WRITE)) &&
            SUCCEEDED(factory->CreateEncoder(GUID_ContainerFormatPng, nullptr, &encoder)) &&
            SUCCEEDED(encoder->Initialize(stream.Get(), WICBitmapEncoderNoCache)) &&
            SUCCEEDED(encoder->CreateNewFrame(&frame, nullptr)) &&
            SUCCEEDED(frame->Initialize(nullptr)) &&
            SUCCEEDED(frame->SetSize(static_cast<UINT>(width), static_cast<UINT>(height)))) {
            WICPixelFormatGUID fmt = GUID_WICPixelFormat32bppBGRA;
            if (SUCCEEDED(frame->SetPixelFormat(&fmt)) &&
                SUCCEEDED(frame->WritePixels(static_cast<UINT>(height), static_cast<UINT>(width * 4),
                                             static_cast<UINT>(total_px * 4), static_cast<BYTE*>(bits))) &&
                SUCCEEDED(frame->Commit()) &&
                SUCCEEDED(encoder->Commit())) {
                rc = 0;
            }
        }
    }
    if (com_init) CoUninitialize();
    SelectObject(mem, old_bmp);
    DeleteObject(dib);
    DeleteDC(mem);
    return rc;
}

LRESULT CALLBACK PaletteWndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
        case WM_HOTKEY:
            if (wp == HOTKEY_ID) {
                if (g_app.visible) hide_palette();
                else show_palette();
                return 0;
            }
            break;

        case WM_APP_SHOW_PAL:
            show_palette();
            return 0;

        case WM_ACTIVATE:
            if (LOWORD(wp) == WA_INACTIVE && g_app.visible) {
                hide_palette();
            }
            return 0;

        case WM_COMMAND:
            if (LOWORD(wp) == CTRL_INPUT && HIWORD(wp) == EN_CHANGE) {
                SetTimer(hwnd, TIMER_DEBOUNCE, 85, nullptr);
                return 0;
            }
            if (LOWORD(wp) == TRAY_CMD_OPEN) { show_palette(); return 0; }
            if (LOWORD(wp) == TRAY_CMD_QUIT) { DestroyWindow(hwnd); return 0; }
            break;

        case WM_TIMER:
            if (wp == TIMER_DEBOUNCE) {
                KillTimer(hwnd, TIMER_DEBOUNCE);
                run_query_now();
                return 0;
            }
            break;

        case WM_APP_ASYNC_DONE: {
            std::vector<AsyncResult> ready;
            if (g_app.sink) {
                std::lock_guard<std::mutex> lk(g_app.sink->mu);
                ready.swap(g_app.sink->queue);
            }
            uint64_t cur = g_app.seq.load();
            for (auto& r : ready) {
                if (r.invalidate_monitors) {
                    g_app.monitors_discovered_ms = 0;
                }
                if (r.update_monitors) {
                    g_app.monitor_discovery_inflight = false;
                    g_app.cached_monitors = std::move(r.discovered_monitors);
                    g_app.cached_layouts = std::move(r.discovered_layouts);
                    g_app.monitors_discovered_ms = GetTickCount64();
                    if (!r.set_detail) {
                        int ilen = GetWindowTextLengthW(g_app.input);
                        std::wstring itext(static_cast<size_t>(ilen), L'\0');
                        if (ilen > 0) GetWindowTextW(g_app.input, itext.data(), ilen + 1);
                        ParsedQuery cur_pq = parse_query(itext);
                        if (cur_pq.mode == QueryMode::Monitor) {
                            auto scenes = load_monitor_scenes_from(get_scenes_file_path());
                            g_app.items = build_monitor_items(cur_pq.arg, g_app.cached_monitors, scenes, g_app.cached_layouts);
                            g_app.selected = std::clamp(g_app.selected, 0, std::max(0, static_cast<int>(g_app.items.size()) - 1));
                            update_layout();
                        }
                        continue;
                    }
                }
                if (r.seq != cur) continue;
                if (r.set_detail) {
                    set_detail_text(r.detail_text);
                } else {
                    g_app.items = std::move(r.items);
                    g_app.selected = 0;
                    g_app.scroll_top = 0;
                    g_app.detail_visible = false;
                    update_layout();
                }
            }
            return 0;
        }

        case WM_LBUTTONDOWN: {
            int my = static_cast<int>(static_cast<short>(HIWORD(lp)));
            int list_top = INPUT_HEIGHT + HINT_HEIGHT;
            if (my >= list_top) {
                int rel = (my - list_top) / ROW_HEIGHT;
                int idx = g_app.scroll_top + rel;
                if (idx >= 0 && idx < static_cast<int>(g_app.items.size())) {
                    g_app.selected = idx;
                    InvalidateRect(hwnd, nullptr, FALSE);
                    execute_selected((GetKeyState(VK_SHIFT) & 0x8000) != 0);
                }
            }
            return 0;
        }

        case WM_MOUSEWHEEL: {
            int delta = GET_WHEEL_DELTA_WPARAM(wp);
            move_selection(delta > 0 ? -1 : 1);
            return 0;
        }

        case WM_CTLCOLOREDIT:
        case WM_CTLCOLORSTATIC: {
            HDC dc = reinterpret_cast<HDC>(wp);
            SetTextColor(dc, COL_INK);
            SetBkColor(dc, COL_FIELD);
            return reinterpret_cast<LRESULT>(g_app.br_field);
        }

        case WM_APP_TRAY:
            if (LOWORD(lp) == WM_LBUTTONUP || LOWORD(lp) == WM_LBUTTONDBLCLK) {
                show_palette();
            } else if (LOWORD(lp) == WM_RBUTTONUP) {
                HMENU menu = CreatePopupMenu();
                AppendMenuW(menu, MF_STRING, TRAY_CMD_OPEN, L"Open GodBrain Palette (Alt+Space)");
                AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
                AppendMenuW(menu, MF_STRING, TRAY_CMD_QUIT, L"Quit");
                POINT pt{};
                GetCursorPos(&pt);
                SetForegroundWindow(hwnd);
                TrackPopupMenu(menu, TPM_RIGHTBUTTON, pt.x, pt.y, 0, hwnd, nullptr);
                DestroyMenu(menu);
            }
            return 0;

        case WM_PAINT:
            paint_palette(hwnd);
            return 0;

        case WM_DESTROY:
            if (g_app.sink) {
                std::lock_guard<std::mutex> lk(g_app.sink->mu);
                g_app.sink->shutting_down = true;
                g_app.sink->hwnd = nullptr;
                g_app.sink->queue.clear();
            }
            if (g_app.hotkey_ok) UnregisterHotKey(hwnd, HOTKEY_ID);
            if (g_app.tray_added) Shell_NotifyIconW(NIM_DELETE, &g_app.nid);
            PostQuitMessage(0);
            return 0;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

// ---------- Offline --self-test ----------
void check(bool cond, const char* msg) {
    if (!cond) throw std::runtime_error(std::string("Self-test failed: ") + msg);
}

int run_self_test() {
    // 1. SSH config parser
    const std::string sample_ssh =
        "# comment\n"
        "Host *\n"
        "  ServerAliveInterval 60\n"
        "Host winbox devuan\n"
        "  HostName 100.64.0.10\n"
        "  User autismo\n"
        "  Port 2222\n"
        "Host -badflag\n"
        "  HostName 1.2.3.4\n";
    auto ssh = parse_ssh_config_text(sample_ssh);
    check(ssh.size() == 2, "SSH parser should skip wildcards and unsafe flag aliases");
    check(ssh[0].alias == "winbox" && ssh[0].hostname == "100.64.0.10" && ssh[0].user == "autismo" && ssh[0].port == "2222",
          "SSH winbox fields mismatch");
    check(ssh[1].alias == "devuan" && ssh[1].port == "2222", "SSH second alias mismatch");

    // 2. Error code parser & lookup
    uint32_t c = 0;
    check(parse_error_code_number(L"0x80070424", c) && c == 0x80070424u, "Hex HRESULT parse");
    check(parse_error_code_number(L"-2147023836", c) && c == 0x80070424u, "Signed decimal HRESULT parse");
    check(parse_error_code_number(L"5", c) && c == 5u, "Win32 decimal parse");
    check(parse_error_code_number(L"C0000005", c) && c == 0xC0000005u, "Bare hex NTSTATUS parse");
    auto errs = lookup_error_items(L"0x80070424");
    check(errs.size() == 1 && errs[0].title.find(L"80070424") != std::wstring::npos, "Error lookup item");

    // 3. Query router
    auto p1 = parse_query(L"r voice bridge");
    check(p1.mode == QueryMode::Vault && p1.arg == L"voice bridge", "Vault prefix route");
    auto p2 = parse_query(L"aai hello world");
    check(p2.mode == QueryMode::Aai && p2.arg == L"hello world", "AAI prefix route");
    auto p2g = parse_query(L"aai! force gpu check");
    check(p2g.mode == QueryMode::Aai && p2g.arg == L"!force gpu check", "AAI force-GPU prefix route");
    auto p3 = parse_query(L"0xC0000005");
    check(p3.mode == QueryMode::Errors && p3.arg == L"0xC0000005", "Auto hex error route");
    auto p4 = parse_query(L"mon 55");
    check(p4.mode == QueryMode::Monitor && p4.arg == L"55", "Monitor prefix route");
    auto mons = build_monitor_items(L"55");
    check(mons.size() == 4 && mons[0].payload == L"dell|set|brightness|55" && mons[2].payload == L"dell|set|contrast|55", "Monitor brightness+contrast items");
    auto c0 = build_monitor_items(L"contrast 0");
    check(c0.size() == 1 && c0[0].payload == L"samsung|set|contrast|0", "Samsung accepts 0 contrast while Dell enforces 25 min");

    // 4. Quoting & switch-injection protection for es.exe
    check(quote_arg(L"-n") == L"-n", "Flag without spaces must remain unquoted");
    check(quote_arg(L"xQc") == L"xQc", "Simple token must remain unquoted");
    check(quote_arg(L"foo bar") == L"\"foo bar\"", "Token with spaces must be quoted");
    std::wstring es_cmd = build_es_cmdline(L"C:\\Tools\\Everything\\es.exe", L"-export-txt C:\\evil.txt /exit xQc");
    check(es_cmd.find(L" -n 20 -sort-date-modified-descending ") != std::wstring::npos, "Hardcoded es flags stay unquoted");
    check(es_cmd.find(L"\"-export-txt\"") != std::wstring::npos, "Leading '-' user token must be double-quoted");
    (void)resolve_es_exe();
    check(es_cmd.find(L"\"/exit\"") != std::wstring::npos, "Leading '/' user token must be double-quoted");
    check(es_cmd.find(L"\"xQc\"") != std::wstring::npos, "User query token must be double-quoted");
    check(normalize_crlf(L"a\nb\r\nc") == L"a\r\nb\r\nc", "CRLF normalization");

    // 5. Read-only Windows Services enumeration
    auto svcs = query_services_readonly();
    check(!svcs.empty(), "Read-only SCM enumeration returned services");

    // 6. Standalone mode home filtering
    auto full_home = build_home_items(false);
    auto standalone_home = build_home_items(true);
    check(full_home.size() == 7 && standalone_home.size() == 5, "Standalone home should omit VAULT and AAI");

    // 7. Universal monitor discovery, scene validation, persistence roundtrip & dynamic routing
    check(is_valid_scene_name("Sleep") && is_valid_scene_name("Night Movie 2"), "Valid scene names accepted");
    check(!is_valid_scene_name("") && !is_valid_scene_name(" Sleep") && !is_valid_scene_name("../bad") &&
          !is_valid_scene_name("a:b"), "Invalid scene names rejected");

    const std::string disc_fixture =
        "{\"schema_version\":1,\"ok\":true,\"monitors\":["
        "{\"index\":1,\"id\":\"GSM5B8F:uid1\",\"pnp\":\"GSM5B8F\",\"model\":\"27GP850\",\"name\":\"LG 27GP850\",\"alias\":\"lg\",\"primary\":true,\"ddc_supported\":true,\"min_contrast\":0,\"brightness\":{\"supported\":true,\"current\":80,\"maximum\":100},\"contrast\":{\"supported\":true,\"current\":70,\"maximum\":100}},"
        "{\"index\":2,\"id\":\"AUS27A1:uid2\",\"pnp\":\"AUS27A1\",\"model\":\"PA278QV\",\"name\":\"ASUS PA278QV\",\"alias\":\"asus\",\"primary\":false,\"ddc_supported\":true,\"min_contrast\":0,\"brightness\":{\"supported\":true,\"current\":35,\"maximum\":100},\"contrast\":{\"supported\":true,\"current\":50,\"maximum\":100}}"
        "]}";
    auto disc = parse_discovered_monitors(disc_fixture);
    check(disc.size() == 2 && disc[0].alias == "lg" && disc[1].alias == "asus" && disc[0].brightness == 80, "Monitor discovery JSON parse");

    const fs::path tmp_scenes = fs::temp_directory_path() / (L"desk-palette-scenes-test-" + std::to_wstring(GetCurrentProcessId()) + L".json");
    std::vector<MonitorScene> fixture_scenes = {
        {"Sleep", "Scene - Sleep", {{"AUS27A1:uid2", "ASUS PA278QV", 10, 40}}}
    };
    check(save_monitor_scenes_to(tmp_scenes, fixture_scenes), "Save monitor-scenes.json");
    auto loaded_scenes = load_monitor_scenes_from(tmp_scenes);
    std::error_code rm_ec;
    fs::remove(tmp_scenes, rm_ec);
    check(loaded_scenes.size() == 1 && loaded_scenes[0].name == "Sleep" &&
          loaded_scenes[0].display_profile == "Scene - Sleep" &&
          loaded_scenes[0].monitors.size() == 1 && loaded_scenes[0].monitors[0].brightness == 10,
          "Monitor scenes JSON roundtrip");

    auto dyn_default = build_monitor_items(L"", disc, loaded_scenes, {"Scene - Sleep", "Dual Work"});
    check(!dyn_default.empty() && dyn_default[0].badge == L"SCENE" && dyn_default[0].payload == L"scene|Sleep",
          "Saved scene must appear first in mon list");
    auto dyn_50 = build_monitor_items(L"50", disc, loaded_scenes);
    check(dyn_50.size() == 4 && dyn_50[0].payload == L"gen|GSM5B8F:uid1|set|brightness|50" &&
          dyn_50[1].payload == L"gen|AUS27A1:uid2|set|brightness|50", "mon 50 targets all discovered monitors");
    auto dyn_idx = build_monitor_items(L"2 15", disc, loaded_scenes);
    check(dyn_idx.size() == 2 && dyn_idx[0].payload == L"gen|AUS27A1:uid2|set|brightness|15", "mon 2 15 targets monitor index 2");
    auto dyn_lg = build_monitor_items(L"lg c 10", disc, loaded_scenes);
    check(dyn_lg.size() == 1 && dyn_lg[0].payload == L"gen|GSM5B8F:uid1|set|contrast|10", "mon lg c 10 allows 0-100 contrast on LG");
    auto dyn_save = build_monitor_items(L"save Night", disc, loaded_scenes);
    check(dyn_save.size() == 1 && dyn_save[0].payload == L"scene_save|Night", "mon save Night routes to scene_save");
    auto dyn_del = build_monitor_items(L"delete Sleep", disc, loaded_scenes);
    check(dyn_del.size() == 1 && dyn_del[0].payload == L"scene_delete|Sleep", "mon delete Sleep routes to scene_delete");

    json receipt = {
        {"status", "pass"},
        {"ssh_parsed", ssh.size()},
        {"services_enumerated", svcs.size()},
        {"discovered_fixture", disc.size()},
        {"scenes_roundtrip", loaded_scenes.size()},
        {"error_sample", wide_to_utf8(errs[0].title)},
    };
    std::string out = receipt.dump() + "\n";
    DWORD written = 0;
    WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), out.data(), static_cast<DWORD>(out.size()), &written, nullptr);
    return 0;
}

} // namespace

int wmain(int argc, wchar_t** argv) {
    bool open_on_start = false;
    bool force_standalone = false;
    std::wstring capture_png;
    std::wstring capture_query;
    for (int i = 1; i < argc; ++i) {
        if (wcscmp(argv[i], L"--self-test") == 0) {
            try {
                return run_self_test();
            } catch (const std::exception& e) {
                std::string err = std::string("{\"status\":\"fail\",\"error\":\"") + e.what() + "\"}\n";
                DWORD written = 0;
                WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), err.data(), static_cast<DWORD>(err.size()), &written, nullptr);
                return 1;
            }
        }
        if (wcscmp(argv[i], L"--show") == 0) open_on_start = true;
        if (wcscmp(argv[i], L"--standalone") == 0) force_standalone = true;
        if (wcscmp(argv[i], L"--capture-png") == 0 && i + 1 < argc) capture_png = argv[++i];
        if (wcscmp(argv[i], L"--capture-query") == 0 && i + 1 < argc) capture_query = argv[++i];
    }

    if (!capture_png.empty()) {
        return render_capture_png(capture_png, capture_query);
    }

    SetProcessDPIAware();

    // Single-instance check: wake existing palette window if already running.
    ScopedHandle mutex(CreateMutexW(nullptr, FALSE, L"Local\\GodBrainDeskPaletteV1"));
    if (GetLastError() == ERROR_ALREADY_EXISTS) {
        if (HWND existing = FindWindowW(L"GodBrainDeskPaletteWnd", nullptr)) {
            PostMessageW(existing, WM_APP_SHOW_PAL, 0, 0);
        }
        return 0;
    }

    g_app.repo_root = get_repo_root();
    g_app.standalone = force_standalone || get_env_w(L"GODBRAIN_API_TOKEN").empty();
    g_app.items = build_home_items(g_app.standalone);
    init_gdi_resources();

    HINSTANCE hInst = GetModuleHandleW(nullptr);
    WNDCLASSEXW wc{};
    wc.cbSize = sizeof(wc);
    wc.lpfnWndProc = PaletteWndProc;
    wc.hInstance = hInst;
    wc.lpszClassName = L"GodBrainDeskPaletteWnd";
    wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    wc.hbrBackground = g_app.br_bg;
    RegisterClassExW(&wc);

    g_app.hwnd = CreateWindowExW(
        WS_EX_TOPMOST | WS_EX_TOOLWINDOW,
        wc.lpszClassName, L"GodBrain Palette",
        WS_POPUP,
        100, 100, PAL_WIDTH, 380,
        nullptr, nullptr, hInst, nullptr);
    if (!g_app.hwnd) return 1;

    g_app.sink = std::make_shared<AsyncSink>();
    g_app.sink->hwnd = g_app.hwnd;

    g_app.input = CreateWindowExW(
        0, L"EDIT", L"",
        WS_CHILD | WS_VISIBLE | ES_AUTOHSCROLL,
        14, 10, PAL_WIDTH - 28, INPUT_HEIGHT - 20,
        g_app.hwnd, reinterpret_cast<HMENU>(static_cast<INT_PTR>(CTRL_INPUT)), hInst, nullptr);
    SendMessageW(g_app.input, WM_SETFONT, reinterpret_cast<WPARAM>(g_app.font_input), TRUE);
    g_app.orig_input_proc = reinterpret_cast<WNDPROC>(
        SetWindowLongPtrW(g_app.input, GWLP_WNDPROC, reinterpret_cast<LONG_PTR>(InputSubclassProc)));

    g_app.detail = CreateWindowExW(
        WS_EX_CLIENTEDGE, L"EDIT", L"",
        WS_CHILD | ES_MULTILINE | ES_READONLY | ES_AUTOVSCROLL | WS_VSCROLL,
        10, 200, PAL_WIDTH - 20, DETAIL_HEIGHT - 8,
        g_app.hwnd, reinterpret_cast<HMENU>(static_cast<INT_PTR>(CTRL_DETAIL)), hInst, nullptr);
    SendMessageW(g_app.detail, WM_SETFONT, reinterpret_cast<WPARAM>(g_app.font_detail), TRUE);

    // Register global Alt+Space hotkey (MOD_ALT | MOD_NOREPEAT, VK_SPACE)
    g_app.hotkey_ok = (RegisterHotKey(g_app.hwnd, HOTKEY_ID, MOD_ALT | MOD_NOREPEAT, VK_SPACE) != FALSE);

    // Tray icon (uses repo command-center.ico if present, else standard app icon)
    HICON tray_icon = nullptr;
    fs::path ico = fs::path(g_app.repo_root) / L"godbrain_core" / L"frontend" / L"command-center.ico";
    if (fs::exists(ico)) {
        tray_icon = static_cast<HICON>(LoadImageW(nullptr, ico.c_str(), IMAGE_ICON, 16, 16, LR_LOADFROMFILE));
    }
    if (!tray_icon) tray_icon = LoadIconW(nullptr, IDI_APPLICATION);

    g_app.nid.cbSize = sizeof(g_app.nid);
    g_app.nid.hWnd = g_app.hwnd;
    g_app.nid.uID = 1;
    g_app.nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
    g_app.nid.uCallbackMessage = WM_APP_TRAY;
    g_app.nid.hIcon = tray_icon;
    wcsncpy_s(g_app.nid.szTip, g_app.hotkey_ok ? L"GodBrain Palette (Alt+Space)" : L"GodBrain Palette (hotkey unavailable)", _TRUNCATE);
    g_app.tray_added = (Shell_NotifyIconW(NIM_ADD, &g_app.nid) != FALSE);

    if (open_on_start) show_palette();

    MSG msg{};
    while (GetMessageW(&msg, nullptr, 0, 0) > 0) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }

    free_gdi_resources();
    return 0;
}
