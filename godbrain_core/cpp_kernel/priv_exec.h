#pragma once

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <bcrypt.h>
#pragma comment(lib, "bcrypt.lib")

#include "json.hpp"
#include "../cpp_tools/windows_process.h"

#include <algorithm>
#include <array>
#include <cctype>
#include <chrono>
#include <cstdint>
#include <filesystem>
#include <fstream>
#include <functional>
#include <iomanip>
#include <mutex>
#include <sstream>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

namespace priv_exec {

using json = nlohmann::json;

enum class Privilege { User, Admin, Ti };
enum class Shell { Pwsh, Cmd };

constexpr DWORD kDefaultTimeoutMs = 60000;
constexpr DWORD kMinTimeoutMs = 1000;
constexpr DWORD kMaxTimeoutMs = 300000;
constexpr size_t kMaxCommandBytes = 32768;
constexpr size_t kMaxCaptureBytes = 65536;
constexpr int kMaxLeaseMinutes = 240;
constexpr int kDefaultLeaseMinutes = 15;
constexpr int kDefaultRunsOnlyMinutes = 30;
constexpr int kMaxLeaseRuns = 500;
constexpr int kTicketTtlSeconds = 600;
constexpr size_t kMaxPendingTickets = 32;
constexpr size_t kMaxActiveLeases = 16;

constexpr const char* kWsudoPath = "C:\\Tools\\TeamM2\\wsudo.exe";
constexpr const char* kMinSudoPath = "C:\\Tools\\TeamM2\\MinSudo.exe";

inline const char* privilege_name(Privilege p) {
    switch (p) {
        case Privilege::User: return "user";
        case Privilege::Admin: return "admin";
        case Privilege::Ti: return "ti";
    }
    return "user";
}

inline bool parse_privilege(const std::string& raw, Privilege& out) {
    std::string s = raw;
    for (char& c : s) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    if (s == "user" || s.empty()) { out = Privilege::User; return true; }
    if (s == "admin" || s == "administrator") { out = Privilege::Admin; return true; }
    if (s == "ti" || s == "trustedinstaller") { out = Privilege::Ti; return true; }
    return false;
}

inline int privilege_rank(Privilege p) {
    switch (p) {
        case Privilege::User: return 0;
        case Privilege::Admin: return 1;
        case Privilege::Ti: return 2;
    }
    return 0;
}

inline const char* shell_name(Shell sh) {
    return sh == Shell::Cmd ? "cmd" : "pwsh";
}

inline bool parse_shell(const std::string& raw, Shell& out) {
    std::string s = raw;
    for (char& c : s) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    if (s == "pwsh" || s == "powershell" || s.empty()) { out = Shell::Pwsh; return true; }
    if (s == "cmd") { out = Shell::Cmd; return true; }
    return false;
}

inline std::string trim_copy(const std::string& text) {
    size_t a = 0;
    while (a < text.size() && std::isspace(static_cast<unsigned char>(text[a]))) ++a;
    size_t b = text.size();
    while (b > a && std::isspace(static_cast<unsigned char>(text[b - 1]))) --b;
    return text.substr(a, b - a);
}

inline std::string lower_ascii(const std::string& text) {
    std::string out = text;
    for (char& c : out) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    return out;
}

inline std::string hex_encode(const unsigned char* data, size_t len) {
    static const char kHex[] = "0123456789abcdef";
    std::string out;
    out.reserve(len * 2);
    for (size_t i = 0; i < len; ++i) {
        out.push_back(kHex[data[i] >> 4]);
        out.push_back(kHex[data[i] & 0x0F]);
    }
    return out;
}

inline std::string random_hex(size_t bytes) {
    std::vector<unsigned char> buf(bytes);
    if (BCryptGenRandom(nullptr, buf.data(), static_cast<ULONG>(buf.size()),
                        BCRYPT_USE_SYSTEM_PREFERRED_RNG) < 0) {
        throw std::runtime_error("BCryptGenRandom failed");
    }
    return hex_encode(buf.data(), buf.size());
}

inline std::string sha256_hex(const std::string& data) {
    BCRYPT_ALG_HANDLE alg = nullptr;
    BCRYPT_HASH_HANDLE hash = nullptr;
    if (BCryptOpenAlgorithmProvider(&alg, BCRYPT_SHA256_ALGORITHM, nullptr, 0) < 0) {
        throw std::runtime_error("BCryptOpenAlgorithmProvider(SHA256) failed");
    }
    struct Guard {
        BCRYPT_ALG_HANDLE& a;
        BCRYPT_HASH_HANDLE& h;
        ~Guard() {
            if (h) BCryptDestroyHash(h);
            if (a) BCryptCloseAlgorithmProvider(a, 0);
        }
    } guard{alg, hash};

    DWORD obj_len = 0;
    DWORD cb = 0;
    if (BCryptGetProperty(alg, BCRYPT_OBJECT_LENGTH, reinterpret_cast<PUCHAR>(&obj_len),
                          sizeof(obj_len), &cb, 0) < 0) {
        throw std::runtime_error("BCryptGetProperty(OBJECT_LENGTH) failed");
    }
    std::vector<unsigned char> obj(obj_len);
    if (BCryptCreateHash(alg, &hash, obj.data(), obj_len, nullptr, 0, 0) < 0) {
        throw std::runtime_error("BCryptCreateHash failed");
    }
    if (!data.empty() &&
        BCryptHashData(hash, reinterpret_cast<PUCHAR>(const_cast<char*>(data.data())),
                       static_cast<ULONG>(data.size()), 0) < 0) {
        throw std::runtime_error("BCryptHashData failed");
    }
    std::array<unsigned char, 32> digest{};
    if (BCryptFinishHash(hash, digest.data(), static_cast<ULONG>(digest.size()), 0) < 0) {
        throw std::runtime_error("BCryptFinishHash failed");
    }
    return hex_encode(digest.data(), digest.size());
}

inline int64_t now_unix_s() {
    return std::chrono::duration_cast<std::chrono::seconds>(
               std::chrono::system_clock::now().time_since_epoch())
        .count();
}

// Minimal catastrophe guardrail: blocks irreversible disk wipe, forced reboot/shutdown,
// credential hive dumps, destructive SysInternals, and git push.
// Allows reg, sc, services, System32/ProgramData paths, takeown/icacls, and drivers freely.
inline bool check_catastrophe_denylist(const std::string& command, std::string& matched_rule) {
    const std::string low = lower_ascii(command);
    static const char* kBlocked[] = {
        "format-volume",
        "clear-disk",
        "initialize-disk",
        "diskpart",
        "format c:",
        "cipher /w",
        "stop-computer",
        "restart-computer",
        "shutdown.exe",
        "shutdown /",
        "shutdown -",
        "bcdedit /delete",
        "bcdedit /deletevalue",
        "disable-computerrestore",
        "\\system32\\config\\sam",
        "\\system32\\config\\security",
        "reg save hklm\\sam",
        "reg save hklm\\security",
        "reg save hklm\\system",
        "pskill",
        "psshutdown",
        "pssuspend",
        "pspasswd",
        "notmyfault",
        "sdelete",
        "git push",
        nullptr
    };
    for (int i = 0; kBlocked[i]; ++i) {
        if (low.find(kBlocked[i]) != std::string::npos) {
            matched_rule = kBlocked[i];
            return true;
        }
    }
    return false;
}

struct ExecRequest {
    std::string command;
    Privilege privilege = Privilege::User;
    Shell shell = Shell::Pwsh;
    std::string reasoning;
    std::string caller = "api";
    DWORD timeout_ms = kDefaultTimeoutMs;
};

struct RawProcessOutcome {
    bool ok = false;
    int exit_code = -1;
    std::string stdout_text;
    std::string stderr_text;
    bool stdout_truncated = false;
    bool stderr_truncated = false;
    std::string error;
};

struct Lease {
    std::string id;
    Privilege privilege = Privilege::Admin;
    std::string caller_filter;  // empty = any authenticated caller
    std::string reasoning;
    int64_t created_unix_s = 0;
    int64_t expires_unix_s = 0;
    int max_runs = 0;           // 0 = unlimited within expiry
    int runs_used = 0;
};

struct Ticket {
    std::string id;
    ExecRequest request;
    std::string cmd_sha256;
    int64_t created_unix_s = 0;
    int64_t expires_unix_s = 0;
};

struct ExecResponse {
    int http_status = 200;
    json body;
};

inline std::string resolve_pwsh_exe() {
    static const char* kCandidates[] = {
        "C:\\pwsh\\pwsh.exe",
        "C:\\Program Files\\PowerShell\\7\\pwsh.exe",
        nullptr
    };
    for (int i = 0; kCandidates[i]; ++i) {
        const DWORD attrs = GetFileAttributesA(kCandidates[i]);
        if (attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0) {
            return kCandidates[i];
        }
    }
    try {
        return godbrain_process::executable_path("pwsh.exe");
    } catch (...) {}
    return "C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe";
}

inline std::string resolve_cmd_exe() {
    char buf[MAX_PATH]{};
    const DWORD n = GetEnvironmentVariableA("ComSpec", buf, MAX_PATH);
    if (n > 0 && n < MAX_PATH) return std::string(buf, n);
    return "C:\\Windows\\System32\\cmd.exe";
}

inline bool regular_file_exists(const char* path) {
    const DWORD attrs = GetFileAttributesA(path);
    return attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0;
}

inline std::string ps_single_quoted(const std::string& s) {
    std::string out = "'";
    for (char c : s) {
        if (c == '\'') out += "''";
        else out.push_back(c);
    }
    out.push_back('\'');
    return out;
}

inline bool is_reparse_point(const std::string& path) {
    const DWORD attrs = GetFileAttributesA(path.c_str());
    return attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_REPARSE_POINT) != 0;
}

inline std::string temp_work_dir() {
    char base[MAX_PATH]{};
    DWORD n = GetEnvironmentVariableA("LOCALAPPDATA", base, MAX_PATH);
    std::filesystem::path parent;
    if (n > 0 && n < MAX_PATH) {
        parent = std::filesystem::path(std::string(base, n)) / "GodBrain";
    } else {
        parent = std::filesystem::temp_directory_path();
    }
    const std::filesystem::path dir = parent / "priv-exec";
    if (is_reparse_point(parent.string()) || is_reparse_point(dir.string())) {
        throw std::runtime_error("priv-exec work directory cannot be a symlink or junction");
    }
    std::error_code ec;
    std::filesystem::create_directories(dir, ec);
    if (is_reparse_point(parent.string()) || is_reparse_point(dir.string())) {
        throw std::runtime_error("priv-exec work directory cannot be a symlink or junction");
    }
    return dir.string();
}

inline bool write_new_file(const std::string& path, const std::string& data) {
    HANDLE h = CreateFileA(path.c_str(), GENERIC_WRITE, FILE_SHARE_READ, nullptr,
                           CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (h == INVALID_HANDLE_VALUE) return false;
    DWORD written = 0;
    bool ok = true;
    if (!data.empty()) {
        ok = WriteFile(h, data.data(), static_cast<DWORD>(data.size()), &written, nullptr) != 0 &&
             written == data.size();
    }
    CloseHandle(h);
    return ok;
}

inline std::string normalize_utf8(const std::string& raw) {
    if (raw.empty()) return raw;
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, raw.data(),
                            static_cast<int>(raw.size()), nullptr, 0) > 0) {
        return raw;
    }
    const int oem_wlen = MultiByteToWideChar(
        CP_OEMCP, 0, raw.data(), static_cast<int>(raw.size()), nullptr, 0);
    if (oem_wlen > 0) {
        std::wstring wide(static_cast<size_t>(oem_wlen), L'\0');
        if (MultiByteToWideChar(CP_OEMCP, 0, raw.data(), static_cast<int>(raw.size()),
                                wide.data(), oem_wlen) > 0) {
            const int u8_len = WideCharToMultiByte(
                CP_UTF8, 0, wide.data(), oem_wlen, nullptr, 0, nullptr, nullptr);
            if (u8_len > 0) {
                std::string out(static_cast<size_t>(u8_len), '\0');
                if (WideCharToMultiByte(CP_UTF8, 0, wide.data(), oem_wlen,
                                        out.data(), u8_len, nullptr, nullptr) > 0) {
                    return out;
                }
            }
        }
    }
    std::string fallback;
    fallback.reserve(raw.size());
    for (unsigned char c : raw) fallback.push_back(c < 0x80 ? static_cast<char>(c) : '?');
    return fallback;
}

inline std::string read_capped_file(const std::string& path, size_t max_bytes, bool& truncated) {
    truncated = false;
    std::ifstream in(path, std::ios::binary);
    if (!in) return "";
    std::string out;
    out.resize(max_bytes + 1);
    in.read(out.data(), static_cast<std::streamsize>(max_bytes + 1));
    const auto got = static_cast<size_t>(in.gcount());
    if (got > max_bytes) {
        truncated = true;
        out.resize(max_bytes);
    } else {
        out.resize(got);
    }
    return out;
}

inline RawProcessOutcome run_host_process(const ExecRequest& req) {
    RawProcessOutcome out;
    const std::string dir = temp_work_dir();
    const std::string token = random_hex(12);
    const std::string ext = (req.shell == Shell::Cmd) ? ".cmd" : ".ps1";
    const std::string payload_path = dir + "\\payload_" + token + ext;
    const std::string wrapper_path = dir + "\\wrap_" + token + ext;
    const std::string stdout_path = dir + "\\out_" + token + ".txt";
    const std::string stderr_path = dir + "\\err_" + token + ".txt";
    const std::string rc_path = dir + "\\rc_" + token + ".txt";

    struct Cleanup {
        std::vector<std::string> files;
        ~Cleanup() {
            for (const auto& f : files) {
                if (!f.empty()) DeleteFileA(f.c_str());
            }
        }
    } cleanup;

    std::string payload = req.command;
    if (!payload.empty() && payload.back() != '\n') payload.push_back('\n');
    if (!write_new_file(payload_path, payload)) {
        out.error = "failed to write temp payload script";
        return out;
    }
    cleanup.files.push_back(payload_path);

    const std::string shell_exe = (req.shell == Shell::Cmd) ? resolve_cmd_exe() : resolve_pwsh_exe();
    godbrain_process::Options opts;
    opts.timeout_ms = std::clamp(req.timeout_ms, kMinTimeoutMs, kMaxTimeoutMs);
    opts.stdout_limit = kMaxCaptureBytes;
    opts.stderr_limit = kMaxCaptureBytes;
    opts.fail_on_stdout_limit = false;

    if (req.privilege == Privilege::User) {
        try {
            std::vector<std::string> args;
            if (req.shell == Shell::Cmd) {
                args = {"/d", "/c", payload_path};
            } else {
                args = {"-NoProfile", "-NonInteractive", "-File", payload_path};
            }
            const auto res = godbrain_process::run(shell_exe, args, "", opts);
            out.exit_code = static_cast<int>(res.exit_code);
            out.ok = (res.exit_code == 0);
            out.stdout_text = normalize_utf8(res.output);
            out.stderr_text = normalize_utf8(res.error_output);
            out.stdout_truncated = res.output_truncated;
            out.stderr_truncated = res.error_truncated;
            return out;
        } catch (const godbrain_process::TimeoutError& te) {
            out.exit_code = -1;
            out.ok = false;
            out.stdout_text = normalize_utf8(te.captured.output);
            out.stderr_text = normalize_utf8(te.captured.error_output);
            out.stdout_truncated = te.captured.output_truncated;
            out.stderr_truncated = te.captured.error_truncated;
            out.error = "command timed out";
            return out;
        } catch (const std::exception& ex) {
            out.error = ex.what();
            return out;
        }
    }

    // Admin or TrustedInstaller: elevation via wsudo/MinSudo replaces stdio handles
    // when the kernel runs without a console or non-elevated. Pre-create output/rc
    // files owned by the kernel user so both elevated child and kernel can access/clean them.
    if (!write_new_file(stdout_path, "") || !write_new_file(stderr_path, "") ||
        !write_new_file(rc_path, "")) {
        out.error = "failed to pre-create elevated capture files";
        return out;
    }
    cleanup.files.push_back(stdout_path);
    cleanup.files.push_back(stderr_path);
    cleanup.files.push_back(rc_path);

    std::string wrapper_body;
    if (req.shell == Shell::Cmd) {
        wrapper_body =
            "@echo off\r\n"
            "\"" + shell_exe + "\" /d /c \"\"" + payload_path + "\"\" >\"" + stdout_path +
            "\" 2>\"" + stderr_path + "\"\r\n"
            "set \"_gb_rc=%ERRORLEVEL%\"\r\n"
            ">\"" + rc_path + "\" echo %_gb_rc%\r\n"
            "exit /b %_gb_rc%\r\n";
    } else {
        wrapper_body =
            "$ErrorActionPreference = 'Continue'\n"
            "& " + ps_single_quoted(shell_exe) +
            " -NoProfile -NonInteractive -File " + ps_single_quoted(payload_path) +
            " 1> " + ps_single_quoted(stdout_path) +
            " 2> " + ps_single_quoted(stderr_path) + "\n"
            "$rc = if ($null -eq $LASTEXITCODE) { 0 } else { [int]$LASTEXITCODE }\n"
            "[System.IO.File]::WriteAllText(" + ps_single_quoted(rc_path) + ", $rc.ToString())\n"
            "exit $rc\n";
    }
    if (!write_new_file(wrapper_path, wrapper_body)) {
        out.error = "failed to write elevated wrapper script";
        return out;
    }
    cleanup.files.push_back(wrapper_path);

    std::string launcher;
    std::vector<std::string> args;
    if (req.privilege == Privilege::Ti) {
        if (!regular_file_exists(kWsudoPath)) {
            out.error = "wsudo.exe missing under C:\\Tools\\TeamM2 (required for TrustedInstaller)";
            return out;
        }
        launcher = kWsudoPath;
        args = {"-T", "-w", shell_exe};
    } else {
        if (regular_file_exists(kWsudoPath)) {
            launcher = kWsudoPath;
            args = {"-A", "-w", shell_exe};
        } else if (regular_file_exists(kMinSudoPath)) {
            launcher = kMinSudoPath;
            args = {"--NoLogo", shell_exe};
        } else {
            out.error = "wsudo.exe and MinSudo.exe missing under C:\\Tools\\TeamM2";
            return out;
        }
    }
    if (req.shell == Shell::Cmd) {
        args.push_back("/d");
        args.push_back("/c");
        args.push_back(wrapper_path);
    } else {
        args.push_back("-NoProfile");
        args.push_back("-NonInteractive");
        args.push_back("-File");
        args.push_back(wrapper_path);
    }

    try {
        const auto launcher_res = godbrain_process::run(launcher, args, "", opts);
        out.stdout_text = normalize_utf8(read_capped_file(stdout_path, kMaxCaptureBytes, out.stdout_truncated));
        out.stderr_text = normalize_utf8(read_capped_file(stderr_path, kMaxCaptureBytes, out.stderr_truncated));
        bool rc_trunc = false;
        const std::string rc_raw = trim_copy(read_capped_file(rc_path, 64, rc_trunc));
        if (!rc_raw.empty()) {
            try {
                out.exit_code = std::stoi(rc_raw);
                out.ok = (out.exit_code == 0);
            } catch (...) {
                out.exit_code = static_cast<int>(launcher_res.exit_code);
                out.ok = (launcher_res.exit_code == 0);
            }
        } else {
            out.exit_code = static_cast<int>(launcher_res.exit_code);
            out.ok = false;
            out.error = "elevated wrapper did not produce an exit status (elevation cancelled or launcher failed)";
            if (!launcher_res.error_output.empty()) {
                if (!out.stderr_text.empty()) out.stderr_text += "\n";
                out.stderr_text += launcher_res.error_output;
            } else if (!launcher_res.output.empty() && out.stderr_text.empty()) {
                out.stderr_text = launcher_res.output;
            }
        }
        return out;
    } catch (const godbrain_process::TimeoutError&) {
        out.stdout_text = normalize_utf8(read_capped_file(stdout_path, kMaxCaptureBytes, out.stdout_truncated));
        out.stderr_text = normalize_utf8(read_capped_file(stderr_path, kMaxCaptureBytes, out.stderr_truncated));
        out.exit_code = -1;
        out.ok = false;
        out.error = "elevated command timed out";
        return out;
    } catch (const std::exception& ex) {
        out.error = ex.what();
        return out;
    }
}

class Engine {
public:
    using ExecFn = std::function<RawProcessOutcome(const ExecRequest&)>;
    using ClockFn = std::function<int64_t()>;

    explicit Engine(std::string audit_path = "",
                    ExecFn runner = run_host_process,
                    ClockFn clock = now_unix_s)
        : audit_path_(std::move(audit_path)),
          runner_(std::move(runner)),
          clock_(std::move(clock)) {}

    void set_audit_path(const std::string& path) {
        std::lock_guard<std::mutex> lock(mu_);
        audit_path_ = path;
    }

    ExecResponse grant_lease(const json& payload) {
        Privilege priv = Privilege::Admin;
        if (!payload.contains("privilege") || !payload["privilege"].is_string() ||
            !parse_privilege(payload["privilege"].get<std::string>(), priv) ||
            priv == Privilege::User) {
            return {400, {{"error", "privilege must be 'admin' or 'ti'"}}};
        }
        const std::string reasoning = trim_copy(payload.value("reasoning", ""));
        if (reasoning.empty() || reasoning.size() > 512) {
            return {400, {{"error", "non-blank reasoning (<= 512 bytes) is required"}}};
        }
        const bool has_minutes = payload.contains("minutes") && !payload["minutes"].is_null();
        const bool has_runs = payload.contains("max_runs") && !payload["max_runs"].is_null();
        int minutes = has_minutes ? payload.value("minutes", 0) : 0;
        int max_runs = has_runs ? payload.value("max_runs", 0) : 0;
        if (has_minutes && (minutes < 1 || minutes > kMaxLeaseMinutes)) {
            return {400, {{"error", "minutes must be between 1 and 240"}}};
        }
        if (has_runs && (max_runs < 1 || max_runs > kMaxLeaseRuns)) {
            return {400, {{"error", "max_runs must be between 1 and 500"}}};
        }
        if (!has_minutes && !has_runs) {
            minutes = kDefaultLeaseMinutes;
        } else if (!has_minutes && has_runs) {
            minutes = kDefaultRunsOnlyMinutes;
        }
        const std::string caller_filter = trim_copy(payload.value("caller", ""));
        if (caller_filter.size() > 64) {
            return {400, {{"error", "caller filter exceeds 64 bytes"}}};
        }

        Lease lease;
        {
            std::lock_guard<std::mutex> lock(mu_);
            const int64_t now = clock_();
            prune_locked(now);
            if (leases_.size() >= kMaxActiveLeases) {
                leases_.erase(leases_.begin());
            }
            lease.id = random_hex(8);
            lease.privilege = priv;
            lease.caller_filter = caller_filter;
            lease.reasoning = reasoning;
            lease.created_unix_s = now;
            lease.expires_unix_s = now + static_cast<int64_t>(minutes) * 60;
            lease.max_runs = max_runs;
            lease.runs_used = 0;
            leases_.push_back(lease);
            append_audit_locked({
                {"ts", now},
                {"event", "lease_granted"},
                {"lease_id", lease.id},
                {"privilege", privilege_name(lease.privilege)},
                {"caller_filter", lease.caller_filter},
                {"minutes", minutes},
                {"max_runs", lease.max_runs},
                {"reasoning", lease.reasoning}
            });
        }
        return {200, {
            {"status", "granted"},
            {"lease", lease_json(lease, clock_())}
        }};
    }

    ExecResponse revoke_lease(const std::string& lease_id = "") {
        int revoked = 0;
        const std::string target = trim_copy(lease_id);
        {
            std::lock_guard<std::mutex> lock(mu_);
            const int64_t now = clock_();
            prune_locked(now);
            if (target.empty()) {
                revoked = static_cast<int>(leases_.size());
                leases_.clear();
            } else {
                const auto before = leases_.size();
                leases_.erase(
                    std::remove_if(leases_.begin(), leases_.end(),
                                   [&](const Lease& l) { return l.id == target; }),
                    leases_.end());
                revoked = static_cast<int>(before - leases_.size());
            }
            append_audit_locked({
                {"ts", now},
                {"event", "lease_revoked"},
                {"lease_id", target.empty() ? "all" : target},
                {"revoked_count", revoked}
            });
        }
        return {200, {{"status", "revoked"}, {"revoked_count", revoked}}};
    }

    ExecResponse execute(const json& payload, const std::string& forced_caller = "") {
        ExecRequest req;
        std::string parse_err;
        if (!parse_exec_request(payload, forced_caller, req, parse_err)) {
            return {400, {{"error", parse_err}}};
        }
        const std::string cmd_hash = sha256_hex(req.command);

        std::string blocked_rule;
        if (check_catastrophe_denylist(req.command, blocked_rule)) {
            std::lock_guard<std::mutex> lock(mu_);
            append_audit_locked({
                {"ts", clock_()},
                {"event", "denied_catastrophe"},
                {"caller", req.caller},
                {"privilege", privilege_name(req.privilege)},
                {"shell", shell_name(req.shell)},
                {"reasoning", req.reasoning},
                {"cmd_sha256", cmd_hash},
                {"rule", blocked_rule}
            });
            return {403, {
                {"status", "denied"},
                {"executed", false},
                {"error", "command matched catastrophe guardrail: " + blocked_rule},
                {"cmd_sha256", cmd_hash}
            }};
        }

        std::string lease_id;
        json lease_snapshot = nullptr;
        if (req.privilege != Privilege::User) {
            std::lock_guard<std::mutex> lock(mu_);
            const int64_t now = clock_();
            prune_locked(now);
            Lease* matched = find_best_lease_locked(req.privilege, req.caller);
            if (!matched) {
                Ticket t;
                t.id = random_hex(6);
                t.request = req;
                t.cmd_sha256 = cmd_hash;
                t.created_unix_s = now;
                t.expires_unix_s = now + kTicketTtlSeconds;
                if (tickets_.size() >= kMaxPendingTickets) {
                    tickets_.erase(tickets_.begin());
                }
                tickets_.push_back(t);
                append_audit_locked({
                    {"ts", now},
                    {"event", "staged"},
                    {"ticket_id", t.id},
                    {"caller", req.caller},
                    {"privilege", privilege_name(req.privilege)},
                    {"shell", shell_name(req.shell)},
                    {"reasoning", req.reasoning},
                    {"cmd_sha256", cmd_hash}
                });
                return {403, {
                    {"status", "approval_required"},
                    {"executed", false},
                    {"ticket_id", t.id},
                    {"cmd_sha256", cmd_hash},
                    {"privilege", privilege_name(req.privilege)},
                    {"shell", shell_name(req.shell)},
                    {"expires_in_s", kTicketTtlSeconds},
                    {"message", "No active lease for " + std::string(privilege_name(req.privilege)) +
                                ". Approve one-shot via POST /api/exec/approve or grant a timed/counted lease via POST /api/exec/lease."}
                }};
            }
            matched->runs_used += 1;
            lease_id = matched->id;
            lease_snapshot = lease_json(*matched, now);
            if (matched->max_runs > 0 && matched->runs_used >= matched->max_runs) {
                leases_.erase(
                    std::remove_if(leases_.begin(), leases_.end(),
                                   [&](const Lease& l) { return l.id == lease_id; }),
                    leases_.end());
            }
        }

        const RawProcessOutcome outcome = runner_(req);
        {
            std::lock_guard<std::mutex> lock(mu_);
            append_audit_locked({
                {"ts", clock_()},
                {"event", "executed"},
                {"caller", req.caller},
                {"privilege", privilege_name(req.privilege)},
                {"shell", shell_name(req.shell)},
                {"reasoning", req.reasoning},
                {"cmd_sha256", cmd_hash},
                {"lease_id", lease_id},
                {"exit_code", outcome.exit_code},
                {"ok", outcome.ok},
                {"error", outcome.error}
            });
        }
        return {200, {
            {"status", outcome.ok ? "ok" : "error"},
            {"executed", true},
            {"ok", outcome.ok},
            {"privilege", privilege_name(req.privilege)},
            {"shell", shell_name(req.shell)},
            {"exit_code", outcome.exit_code},
            {"stdout", outcome.stdout_text},
            {"stderr", outcome.stderr_text},
            {"stdout_truncated", outcome.stdout_truncated},
            {"stderr_truncated", outcome.stderr_truncated},
            {"cmd_sha256", cmd_hash},
            {"lease", lease_snapshot},
            {"error", outcome.error}
        }};
    }

    ExecResponse approve_or_reject(const json& payload) {
        const std::string ticket_id = trim_copy(payload.value("ticket_id", ""));
        if (ticket_id.empty()) {
            return {400, {{"error", "ticket_id is required"}}};
        }
        const std::string action = lower_ascii(trim_copy(payload.value("action", "approve")));
        if (action != "approve" && action != "reject") {
            return {400, {{"error", "action must be 'approve' or 'reject'"}}};
        }
        const std::string expected_sha = lower_ascii(trim_copy(payload.value("sha256", "")));

        Ticket claimed;
        {
            std::lock_guard<std::mutex> lock(mu_);
            const int64_t now = clock_();
            prune_locked(now);
            auto it = std::find_if(tickets_.begin(), tickets_.end(),
                                   [&](const Ticket& t) { return t.id == ticket_id; });
            if (it == tickets_.end()) {
                return {404, {{"error", "ticket not found or expired"}}};
            }
            if (!expected_sha.empty() && it->cmd_sha256 != expected_sha) {
                return {409, {
                    {"error", "ticket sha256 mismatch"},
                    {"expected_sha256", expected_sha},
                    {"actual_sha256", it->cmd_sha256}
                }};
            }
            claimed = std::move(*it);
            tickets_.erase(it);
            if (action == "reject") {
                append_audit_locked({
                    {"ts", now},
                    {"event", "ticket_rejected"},
                    {"ticket_id", claimed.id},
                    {"caller", claimed.request.caller},
                    {"privilege", privilege_name(claimed.request.privilege)},
                    {"cmd_sha256", claimed.cmd_sha256}
                });
                return {200, {{"status", "rejected"}, {"ticket_id", claimed.id}}};
            }
        }

        std::string blocked_rule;
        if (check_catastrophe_denylist(claimed.request.command, blocked_rule)) {
            return {403, {{"status", "denied"}, {"error", "command matched catastrophe guardrail: " + blocked_rule}}};
        }

        const RawProcessOutcome outcome = runner_(claimed.request);
        {
            std::lock_guard<std::mutex> lock(mu_);
            append_audit_locked({
                {"ts", clock_()},
                {"event", "ticket_executed"},
                {"ticket_id", claimed.id},
                {"caller", claimed.request.caller},
                {"privilege", privilege_name(claimed.request.privilege)},
                {"shell", shell_name(claimed.request.shell)},
                {"reasoning", claimed.request.reasoning},
                {"cmd_sha256", claimed.cmd_sha256},
                {"exit_code", outcome.exit_code},
                {"ok", outcome.ok},
                {"error", outcome.error}
            });
        }
        return {200, {
            {"status", outcome.ok ? "ok" : "error"},
            {"executed", true},
            {"ok", outcome.ok},
            {"ticket_id", claimed.id},
            {"privilege", privilege_name(claimed.request.privilege)},
            {"shell", shell_name(claimed.request.shell)},
            {"exit_code", outcome.exit_code},
            {"stdout", outcome.stdout_text},
            {"stderr", outcome.stderr_text},
            {"stdout_truncated", outcome.stdout_truncated},
            {"stderr_truncated", outcome.stderr_truncated},
            {"cmd_sha256", claimed.cmd_sha256},
            {"error", outcome.error}
        }};
    }

    json status_json() {
        std::lock_guard<std::mutex> lock(mu_);
        const int64_t now = clock_();
        prune_locked(now);
        json leases_out = json::array();
        for (const auto& l : leases_) leases_out.push_back(lease_json(l, now));
        json tickets_out = json::array();
        for (const auto& t : tickets_) {
            std::string preview = t.request.command;
            for (char& c : preview) {
                if (c == '\r' || c == '\n') c = ' ';
            }
            if (preview.size() > 160) preview = preview.substr(0, 160) + "...";
            tickets_out.push_back({
                {"ticket_id", t.id},
                {"privilege", privilege_name(t.request.privilege)},
                {"shell", shell_name(t.request.shell)},
                {"caller", t.request.caller},
                {"reasoning", t.request.reasoning},
                {"cmd_sha256", t.cmd_sha256},
                {"command_preview", preview},
                {"expires_in_s", (std::max<int64_t>)(0, t.expires_unix_s - now)}
            });
        }
        return {
            {"schema_version", "priv-exec-v1"},
            {"active_leases", leases_out},
            {"pending_tickets", tickets_out},
            {"wsudo_present", regular_file_exists(kWsudoPath)},
            {"minsudo_present", regular_file_exists(kMinSudoPath)}
        };
    }

private:
    static bool parse_exec_request(const json& payload, const std::string& forced_caller,
                                   ExecRequest& req, std::string& err) {
        if (!payload.is_object()) {
            err = "body must be one JSON object";
            return false;
        }
        req.command = payload.value("command", "");
        if (trim_copy(req.command).empty()) {
            err = "non-blank command is required";
            return false;
        }
        if (req.command.size() > kMaxCommandBytes) {
            err = "command exceeds 32768-byte limit";
            return false;
        }
        if (!parse_privilege(payload.value("privilege", "user"), req.privilege)) {
            err = "privilege must be 'user', 'admin', or 'ti'";
            return false;
        }
        if (!parse_shell(payload.value("shell", "pwsh"), req.shell)) {
            err = "shell must be 'pwsh' or 'cmd'";
            return false;
        }
        req.reasoning = trim_copy(payload.value("reasoning", ""));
        if (req.reasoning.empty() || req.reasoning.size() > 512) {
            err = "non-blank reasoning (<= 512 bytes) is required";
            return false;
        }
        req.caller = forced_caller.empty() ? trim_copy(payload.value("caller", "api")) : forced_caller;
        if (req.caller.empty()) req.caller = "api";
        if (req.caller.size() > 64) {
            err = "caller exceeds 64 bytes";
            return false;
        }
        const int64_t tmo = payload.value("timeout_ms", static_cast<int64_t>(kDefaultTimeoutMs));
        if (tmo < static_cast<int64_t>(kMinTimeoutMs) || tmo > static_cast<int64_t>(kMaxTimeoutMs)) {
            err = "timeout_ms must be between 1000 and 300000";
            return false;
        }
        req.timeout_ms = static_cast<DWORD>(tmo);
        return true;
    }

    static json lease_json(const Lease& l, int64_t now) {
        const int rem = (l.max_runs > 0) ? (std::max)(0, l.max_runs - l.runs_used) : -1;
        return {
            {"id", l.id},
            {"privilege", privilege_name(l.privilege)},
            {"caller_filter", l.caller_filter},
            {"reasoning", l.reasoning},
            {"max_runs", l.max_runs},
            {"runs_used", l.runs_used},
            {"remaining_runs", rem},
            {"expires_in_s", (std::max<int64_t>)(0, l.expires_unix_s - now)}
        };
    }

    void prune_locked(int64_t now) {
        leases_.erase(
            std::remove_if(leases_.begin(), leases_.end(),
                           [&](const Lease& l) {
                               return l.expires_unix_s <= now ||
                                      (l.max_runs > 0 && l.runs_used >= l.max_runs);
                           }),
            leases_.end());
        tickets_.erase(
            std::remove_if(tickets_.begin(), tickets_.end(),
                           [&](const Ticket& t) { return t.expires_unix_s <= now; }),
            tickets_.end());
    }

    Lease* find_best_lease_locked(Privilege needed, const std::string& caller) {
        Lease* best = nullptr;
        const int need_rank = privilege_rank(needed);
        for (auto& l : leases_) {
            if (privilege_rank(l.privilege) < need_rank) continue;
            if (!l.caller_filter.empty() && lower_ascii(l.caller_filter) != lower_ascii(caller)) {
                continue;
            }
            // Prefer narrowest matching privilege (e.g. admin lease for admin call before burning a TI lease)
            if (!best || privilege_rank(l.privilege) < privilege_rank(best->privilege)) {
                best = &l;
            }
        }
        return best;
    }

    void append_audit_locked(const json& entry) {
        if (audit_path_.empty()) return;
        try {
            std::filesystem::path p(audit_path_);
            if (p.has_parent_path()) {
                std::error_code ec;
                std::filesystem::create_directories(p.parent_path(), ec);
            }
            std::ofstream out(audit_path_, std::ios::app | std::ios::binary);
            if (out) {
                out << entry.dump() << "\n";
            }
        } catch (...) {}
    }

    std::mutex mu_;
    std::string audit_path_;
    ExecFn runner_;
    ClockFn clock_;
    std::vector<Lease> leases_;
    std::vector<Ticket> tickets_;
};

inline Engine& default_engine() {
    static Engine engine;
    return engine;
}

}  // namespace priv_exec
