// Level 14 Post-Graduation C++17 Specialist Courses (Carmack / GodBrain kernel & Win32 invariants).
// Every course compiles and executes under MSVC /std:c++17 /EHsc /W4 /WX /Zi /fsanitize=address (ASan).
// Models real GodBrain cpp_kernel / cpp_memory_store failure classes: RAII handles, path-jail TOCTOU,
// constant-time bearer auth, HTTP framing/smuggling, UTF-8 budget slicing, lock-free SPSC rings,
// generational slab pools, and monotonic lease-fenced ingestion state machines.

export const CPP_SPECIALIST_COURSES = [
  {
    id: 'cpp-spec-raii-handle-guard-v1',
    track: 'cpp',
    discipline: 'C++17 /W4 /WX + ASan',
    level: 14,
    specialist: true,
    asan: true,
    title: 'SPECIALIST: Move-only RAII OS handle & Job guard (zero double-close/leak)',
    fileName: 'solution.hpp',
    prerequisites: ['cpp-carmack-lut-raycaster-v1'],
    brief: [
      'GodBrain C++ Specialist Exam — build a header-only, move-only RAII handle wrapper compiling under MSVC `/std:c++17 /EHsc /W4 /WX /Zi /fsanitize=address`.',
      'Define in the global namespace:',
      '- `using HandleId = uint64_t;` and `constexpr HandleId kInvalidHandle = 0;`',
      '- `template <typename Closer> class UniqueHandle` (non-copyable; move ctor & move assign transfer ownership and leave moved-from invalid; self-move-assignment is a safe no-op).',
      '  - Constructors: `UniqueHandle() noexcept`, `explicit UniqueHandle(HandleId h, Closer closer = Closer{}) noexcept`.',
      '  - Destructor closes if `valid()` (`h != kInvalidHandle`).',
      '  - Methods: `bool valid() const noexcept`, `explicit operator bool() const noexcept`, `HandleId get() const noexcept`, `HandleId release() noexcept` (returns handle and disarms without closing), `void reset(HandleId next = kInvalidHandle) noexcept` (if `next == h_` do nothing; otherwise close old handle if valid and adopt `next`).',
      '  - `void swap(UniqueHandle& other) noexcept`.',
      '- `template <typename TerminateFn, typename CloseFn> class JobScope`: move-only RAII scope owning a Job handle; destructor calls `terminate(h)` ONLY if `armed()` (not disarmed via `commit()`), then ALWAYS closes `h` once if valid. Exposes `void commit() noexcept` (disarms termination on normal completion), `void terminate_now() noexcept` (terminates once idempotently), `bool valid() const noexcept`.',
    ].join('\n'),
    reference: `#pragma once
#include <cstdint>
#include <utility>

using HandleId = uint64_t;
constexpr HandleId kInvalidHandle = 0;

template <typename Closer>
class UniqueHandle {
public:
    UniqueHandle() noexcept = default;
    explicit UniqueHandle(HandleId h, Closer closer = Closer{}) noexcept
        : h_(h), closer_(std::move(closer)) {}

    UniqueHandle(const UniqueHandle&) = delete;
    UniqueHandle& operator=(const UniqueHandle&) = delete;

    UniqueHandle(UniqueHandle&& other) noexcept
        : h_(other.release()), closer_(std::move(other.closer_)) {}

    UniqueHandle& operator=(UniqueHandle&& other) noexcept {
        if (this != &other) {
            reset();
            h_ = other.release();
            closer_ = std::move(other.closer_);
        }
        return *this;
    }

    ~UniqueHandle() noexcept { reset(); }

    bool valid() const noexcept { return h_ != kInvalidHandle; }
    explicit operator bool() const noexcept { return valid(); }
    HandleId get() const noexcept { return h_; }

    HandleId release() noexcept {
        const HandleId out = h_;
        h_ = kInvalidHandle;
        return out;
    }

    void reset(HandleId next = kInvalidHandle) noexcept {
        if (next == h_) return;
        const HandleId old = h_;
        h_ = next;
        if (old != kInvalidHandle) {
            closer_(old);
        }
    }

    void swap(UniqueHandle& other) noexcept {
        using std::swap;
        swap(h_, other.h_);
        swap(closer_, other.closer_);
    }

private:
    HandleId h_ = kInvalidHandle;
    Closer closer_{};
};

template <typename TerminateFn, typename CloseFn>
class JobScope {
public:
    JobScope() noexcept = default;
    JobScope(HandleId h, TerminateFn term, CloseFn close) noexcept
        : h_(h), armed_(h != kInvalidHandle), term_(std::move(term)), close_(std::move(close)) {}

    JobScope(const JobScope&) = delete;
    JobScope& operator=(const JobScope&) = delete;

    JobScope(JobScope&& other) noexcept
        : h_(other.h_), armed_(other.armed_), term_(std::move(other.term_)), close_(std::move(other.close_)) {
        other.h_ = kInvalidHandle;
        other.armed_ = false;
    }

    JobScope& operator=(JobScope&& other) noexcept {
        if (this != &other) {
            cleanup();
            h_ = other.h_;
            armed_ = other.armed_;
            term_ = std::move(other.term_);
            close_ = std::move(other.close_);
            other.h_ = kInvalidHandle;
            other.armed_ = false;
        }
        return *this;
    }

    ~JobScope() noexcept { cleanup(); }

    void commit() noexcept { armed_ = false; }

    void terminate_now() noexcept {
        if (h_ != kInvalidHandle && armed_) {
            armed_ = false;
            term_(h_);
        }
    }

    bool valid() const noexcept { return h_ != kInvalidHandle; }
    bool armed() const noexcept { return h_ != kInvalidHandle && armed_; }

private:
    void cleanup() noexcept {
        if (h_ != kInvalidHandle) {
            const HandleId cur = h_;
            const bool should_term = armed_;
            h_ = kInvalidHandle;
            armed_ = false;
            if (should_term) term_(cur);
            close_(cur);
        }
    }

    HandleId h_ = kInvalidHandle;
    bool armed_ = false;
    TerminateFn term_{};
    CloseFn close_{};
};
`,
    harness(seed, nonce = String(seed)) {
      const base = seed === 1 ? 100 : 700;
      return `#include <iostream>
#include <type_traits>
#include <unordered_map>
#include "solution.hpp"
struct Tracker {
    std::unordered_map<HandleId, int>* closed = nullptr;
    void operator()(HandleId h) const noexcept { if (closed) (*closed)[h]++; }
};
static_assert(!std::is_copy_constructible_v<UniqueHandle<Tracker>>);
static_assert(!std::is_copy_assignable_v<UniqueHandle<Tracker>>);
static_assert(std::is_move_constructible_v<UniqueHandle<Tracker>>);
int main() {
    std::unordered_map<HandleId, int> closed;
    std::unordered_map<HandleId, int> termed;
    {
        UniqueHandle<Tracker> a(${base}, Tracker{&closed});
        UniqueHandle<Tracker> b(std::move(a));
        if (a.valid() || !b.valid() || b.get() != ${base}) return 1;
        b.reset(${base}); // self-reset must NOT double-close
        if (closed[${base}] != 0) return 2;
        b.reset(${base + 1});
        if (closed[${base}] != 1 || b.get() != ${base + 1}) return 3;
        HandleId raw = b.release();
        if (raw != ${base + 1} || b.valid()) return 4;
    }
    if (closed[${base}] != 1 || closed[${base + 1}] != 0) return 5;
    auto termFn = [&](HandleId h) noexcept { termed[h]++; };
    auto closeFn = [&](HandleId h) noexcept { closed[h]++; };
    {
        JobScope<decltype(termFn), decltype(closeFn)> j1(${base + 2}, termFn, closeFn);
        j1.commit();
    }
    if (termed[${base + 2}] != 0 || closed[${base + 2}] != 1) return 6;
    {
        JobScope<decltype(termFn), decltype(closeFn)> j2(${base + 3}, termFn, closeFn);
        j2.terminate_now();
        j2.terminate_now(); // idempotent
    }
    if (termed[${base + 3}] != 1 || closed[${base + 3}] != 1) return 7;
    std::cout << "PASS:${nonce}\\n";
    return 0;
}
`;
    },
  },

  {
    id: 'cpp-spec-path-jail-toctou-v1',
    track: 'cpp',
    discipline: 'C++17 /W4 /WX + ASan',
    level: 14,
    specialist: true,
    asan: true,
    title: 'SPECIALIST: Windows path-jail normalizer blocking UNC/ADS/prefix-spoof/traversal',
    fileName: 'solution.hpp',
    prerequisites: ['cpp-carmack-lut-raycaster-v1'],
    brief: [
      'GodBrain C++ Specialist Exam — build a fail-closed Windows path-jail validator compiling under MSVC `/std:c++17 /EHsc /W4 /WX /Zi /fsanitize=address`.',
      'Define in the global namespace:',
      '- `struct JailResult { bool allowed = false; std::string canonical; std::string reason; };`',
      '- `inline JailResult resolve_jailed_path(std::string_view root, std::string_view candidate)`',
      'Strict fail-closed rules:',
      '- Reject empty inputs, NUL bytes (`\\0`), UNC/device prefixes (`\\\\`, `//`, `\\\\?\\`, `\\\\.\\`), and Alternate Data Streams (`:` anywhere after the drive letter `X:`).',
      '- Normalize `/` to `\\`, collapse repeated slashes, resolve `.` and `..` lexically without ever escaping above the drive root; reject any `..` that tries to climb past the jail root.',
      '- Compare drive letter and path components case-insensitively (ASCII) and enforce strict boundary matching so `C:\\Repo2\\a.txt` is REJECTED for root `C:\\Repo` (no sibling-prefix spoof!).',
      '- Also reject Windows reserved trailing dot/space component tricks (`foo. ` or `foo.`) and reserved device names (`CON`, `PRN`, `AUX`, `NUL`, `COM1`..`COM9`, `LPT1`..`LPT9`, with or without extension).',
      '- If allowed, return `allowed=true` with normalized canonical path `X:\\...` (uppercase drive letter, single `\\` separators, no trailing slash except `X:\\`).',
    ].join('\n'),
    reference: `#pragma once
#include <algorithm>
#include <cctype>
#include <string>
#include <string_view>
#include <vector>

struct JailResult {
    bool allowed = false;
    std::string canonical;
    std::string reason;
};

namespace jail_detail {
inline std::string ascii_lower(std::string_view s) {
    std::string out(s.size(), '\\0');
    for (size_t i = 0; i < s.size(); ++i) {
        out[i] = static_cast<char>(std::tolower(static_cast<unsigned char>(s[i])));
    }
    return out;
}

inline bool is_reserved_device(std::string_view comp) {
    const size_t dot = comp.find('.');
    const std::string stem = ascii_lower(dot == std::string_view::npos ? comp : comp.substr(0, dot));
    if (stem == "con" || stem == "prn" || stem == "aux" || stem == "nul") return true;
    if (stem.size() == 4 && (stem.rfind("com", 0) == 0 || stem.rfind("lpt", 0) == 0)) {
        const char d = stem[3];
        if (d >= '1' && d <= '9') return true;
    }
    return false;
}

inline bool parse_win_abs(std::string_view raw, char& drive, std::vector<std::string>& comps, std::string& err) {
    if (raw.empty()) { err = "empty path"; return false; }
    if (raw.find('\\0') != std::string_view::npos) { err = "nul byte"; return false; }
    if (raw.size() >= 2 && ((raw[0] == '\\\\' && raw[1] == '\\\\') || (raw[0] == '/' && raw[1] == '/'))) {
        err = "unc or device prefix";
        return false;
    }
    if (raw.size() < 2 || !std::isalpha(static_cast<unsigned char>(raw[0])) || raw[1] != ':') {
        err = "missing drive letter";
        return false;
    }
    if (raw.size() >= 3 && raw[2] != '\\\\' && raw[2] != '/') {
        err = "drive-relative path";
        return false;
    }
    if (raw.substr(2).find(':') != std::string_view::npos) {
        err = "alternate data stream or extra colon";
        return false;
    }
    drive = static_cast<char>(std::toupper(static_cast<unsigned char>(raw[0])));
    comps.clear();
    size_t i = 2;
    while (i < raw.size()) {
        while (i < raw.size() && (raw[i] == '\\\\' || raw[i] == '/')) ++i;
        if (i >= raw.size()) break;
        size_t j = i;
        while (j < raw.size() && raw[j] != '\\\\' && raw[j] != '/') ++j;
        const std::string_view tok = raw.substr(i, j - i);
        i = j;
        if (tok == ".") continue;
        if (tok == "..") {
            if (comps.empty()) { err = "traversal above drive root"; return false; }
            comps.pop_back();
            continue;
        }
        if (tok.back() == '.' || tok.back() == ' ') {
            err = "trailing dot or space";
            return false;
        }
        if (is_reserved_device(tok)) {
            err = "reserved device name";
            return false;
        }
        comps.emplace_back(tok);
    }
    return true;
}

inline std::string build_canonical(char drive, const std::vector<std::string>& comps) {
    std::string out;
    out.push_back(drive);
    out.push_back(':');
    if (comps.empty()) {
        out.push_back('\\\\');
        return out;
    }
    for (const auto& c : comps) {
        out.push_back('\\\\');
        out.append(c);
    }
    return out;
}
} // namespace jail_detail

inline JailResult resolve_jailed_path(std::string_view root, std::string_view candidate) {
    JailResult res;
    char root_drive = 0;
    std::vector<std::string> root_comps;
    if (!jail_detail::parse_win_abs(root, root_drive, root_comps, res.reason)) {
        res.reason = "invalid root: " + res.reason;
        return res;
    }
    if (candidate.empty() || candidate.find('\\0') != std::string_view::npos) {
        res.reason = "invalid candidate";
        return res;
    }
    std::string joined;
    if (candidate.size() >= 2 && std::isalpha(static_cast<unsigned char>(candidate[0])) && candidate[1] == ':') {
        joined.assign(candidate);
    } else if (candidate.size() >= 2 && ((candidate[0] == '\\\\' && candidate[1] == '\\\\') || (candidate[0] == '/' && candidate[1] == '/'))) {
        res.reason = "unc or device prefix";
        return res;
    } else if (candidate[0] == '\\\\' || candidate[0] == '/') {
        res.reason = "root-relative path without drive";
        return res;
    } else {
        joined = jail_detail::build_canonical(root_drive, root_comps);
        if (joined.back() != '\\\\') joined.push_back('\\\\');
        joined.append(candidate);
    }
    char cand_drive = 0;
    std::vector<std::string> cand_comps;
    if (!jail_detail::parse_win_abs(joined, cand_drive, cand_comps, res.reason)) {
        return res;
    }
    if (cand_drive != root_drive || cand_comps.size() < root_comps.size()) {
        res.reason = "escapes jail root";
        return res;
    }
    for (size_t i = 0; i < root_comps.size(); ++i) {
        if (jail_detail::ascii_lower(cand_comps[i]) != jail_detail::ascii_lower(root_comps[i])) {
            res.reason = "outside jail root";
            return res;
        }
    }
    res.allowed = true;
    res.canonical = jail_detail::build_canonical(cand_drive, cand_comps);
    return res;
}
`,
    harness(seed, nonce = String(seed)) {
      const root = seed === 1 ? 'C:\\\\Repo\\\\App' : 'D:\\\\Work\\\\Kernel';
      const drive = seed === 1 ? 'C' : 'D';
      const sib = seed === 1 ? 'C:\\\\Repo\\\\App2\\\\x.txt' : 'D:\\\\Work\\\\Kernel2\\\\x.txt';
      return `#include <iostream>
#include <string>
#include "solution.hpp"
int main() {
    auto ok1 = resolve_jailed_path("${root}", "src/./sub/../main.cpp");
    if (!ok1.allowed || ok1.canonical.find("main.cpp") == std::string::npos) return 1;
    if (resolve_jailed_path("${root}", "${sib}").allowed) return 2;
    if (resolve_jailed_path("${root}", "..\\\\secret.txt").allowed) return 3;
    if (resolve_jailed_path("${root}", "\\\\\\\\?\\\\${drive}:\\\\Windows\\\\win.ini").allowed) return 4;
    if (resolve_jailed_path("${root}", "a.txt:hidden").allowed) return 5;
    if (resolve_jailed_path("${root}", "sub/CON.txt").allowed) return 6;
    if (resolve_jailed_path("${root}", "sub/file. ").allowed) return 7;
    std::string nul("ok\\0bad", 6);
    if (resolve_jailed_path("${root}", nul).allowed) return 8;
    std::cout << "PASS:${nonce}\\n";
    return 0;
}
`;
    },
  },

  {
    id: 'cpp-spec-consttime-bearer-auth-v1',
    track: 'cpp',
    discipline: 'C++17 /W4 /WX + ASan',
    level: 14,
    specialist: true,
    asan: true,
    title: 'SPECIALIST: Constant-time bearer auth gate & bounded execution lease',
    fileName: 'solution.hpp',
    prerequisites: ['cpp-carmack-lut-raycaster-v1'],
    brief: [
      'GodBrain C++ Specialist Exam — implement a fail-closed constant-time bearer authenticator + bounded privilege lease gate compiling under MSVC `/std:c++17 /EHsc /W4 /WX /Zi /fsanitize=address`.',
      'Define in the global namespace:',
      '- `inline bool constant_time_equals(std::string_view a, std::string_view b) noexcept` — compares without early return on byte mismatch (XOR accumulator over max/min length + length diff check).',
      '- `inline bool authorize_bearer_header(std::string_view configured_token, std::string_view auth_header) noexcept`:',
      '  - Fail closed (`false`) if `configured_token` is empty.',
      '  - Require exact `"Bearer "` scheme prefix (case-sensitive `"Bearer "` followed by single space, no leading/trailing whitespace, no embedded CR/LF/tabs/spaces).',
      '  - Compare token in constant time.',
      '- `class ExecLease` modeling bounded in-memory operator leases:',
      '  - `bool grant(uint64_t now_ms, uint64_t duration_ms, uint32_t max_runs) noexcept` (rejects `duration_ms == 0` or `max_runs == 0`; saturating expiry `now_ms + duration_ms`).',
      '  - `bool consume(uint64_t now_ms) noexcept` (succeeds iff active, `now_ms < expires_at_ms`, and `runs_remaining > 0`; decrements `runs_remaining`).',
      '  - `void revoke() noexcept`, `uint32_t remaining_runs(uint64_t now_ms) const noexcept`.',
    ].join('\n'),
    reference: `#pragma once
#include <cstddef>
#include <cstdint>
#include <limits>
#include <string_view>

inline bool constant_time_equals(std::string_view a, std::string_view b) noexcept {
    volatile uint8_t diff = static_cast<uint8_t>(a.size() != b.size() ? 1u : 0u);
    const size_t n = a.size() < b.size() ? a.size() : b.size();
    for (size_t i = 0; i < n; ++i) {
        diff = static_cast<uint8_t>(diff | static_cast<uint8_t>(static_cast<uint8_t>(a[i]) ^ static_cast<uint8_t>(b[i])));
    }
    return diff == 0u;
}

inline bool authorize_bearer_header(std::string_view configured_token, std::string_view auth_header) noexcept {
    if (configured_token.empty()) return false;
    constexpr std::string_view kPrefix = "Bearer ";
    if (auth_header.size() <= kPrefix.size()) return false;
    if (auth_header.substr(0, kPrefix.size()) != kPrefix) return false;
    const std::string_view supplied = auth_header.substr(kPrefix.size());
    for (char c : supplied) {
        if (c == ' ' || c == '\\t' || c == '\\r' || c == '\\n' || c == '\\0') return false;
    }
    return constant_time_equals(configured_token, supplied);
}

class ExecLease {
public:
    bool grant(uint64_t now_ms, uint64_t duration_ms, uint32_t max_runs) noexcept {
        if (duration_ms == 0 || max_runs == 0) return false;
        const uint64_t max_u64 = (std::numeric_limits<uint64_t>::max)();
        expires_at_ms_ = (duration_ms > max_u64 - now_ms) ? max_u64 : (now_ms + duration_ms);
        runs_remaining_ = max_runs;
        active_ = true;
        return true;
    }

    bool consume(uint64_t now_ms) noexcept {
        if (!active_ || now_ms >= expires_at_ms_ || runs_remaining_ == 0) {
            active_ = false;
            runs_remaining_ = 0;
            return false;
        }
        --runs_remaining_;
        if (runs_remaining_ == 0) active_ = false;
        return true;
    }

    void revoke() noexcept {
        active_ = false;
        runs_remaining_ = 0;
        expires_at_ms_ = 0;
    }

    uint32_t remaining_runs(uint64_t now_ms) const noexcept {
        if (!active_ || now_ms >= expires_at_ms_) return 0;
        return runs_remaining_;
    }

private:
    bool active_ = false;
    uint64_t expires_at_ms_ = 0;
    uint32_t runs_remaining_ = 0;
};
`,
    harness(seed, nonce = String(seed)) {
      const tok = seed === 1 ? 'gb_tok_alpha_99' : 'gb_tok_omega_42';
      return `#include <iostream>
#include <string>
#include "solution.hpp"
int main() {
    if (authorize_bearer_header("", "Bearer anything")) return 1;
    if (!authorize_bearer_header("${tok}", "Bearer ${tok}")) return 2;
    if (authorize_bearer_header("${tok}", "bearer ${tok}")) return 3;
    if (authorize_bearer_header("${tok}", "Bearer  ${tok}")) return 4;
    if (authorize_bearer_header("${tok}", "Bearer ${tok}\\r\\n")) return 5;
    if (authorize_bearer_header("${tok}", "Bearer ${tok}x")) return 6;
    ExecLease lease;
    if (lease.grant(100, 0, 2) || lease.grant(100, 500, 0)) return 7;
    if (!lease.grant(100, 500, 2)) return 8;
    if (!lease.consume(100) || lease.remaining_runs(200) != 1) return 9;
    if (lease.consume(600)) return 10; // expired
    if (!lease.grant(1000, 500, 2)) return 11;
    lease.revoke();
    if (lease.consume(1001)) return 12;
    std::cout << "PASS:${nonce}\\n";
    return 0;
}
`;
    },
  },

  {
    id: 'cpp-spec-http-frame-smuggle-v1',
    track: 'cpp',
    discipline: 'C++17 /W4 /WX + ASan',
    level: 14,
    specialist: true,
    asan: true,
    title: 'SPECIALIST: Fail-closed HTTP/1.1 framing & smuggling validator',
    fileName: 'solution.hpp',
    prerequisites: ['cpp-carmack-lut-raycaster-v1'],
    brief: [
      'GodBrain C++ Specialist Exam — build a fail-closed HTTP/1.1 request-head validator (models `phone_desk.cpp` / `main.cpp` loopback HTTP server) compiling under MSVC `/std:c++17 /EHsc /W4 /WX /Zi /fsanitize=address`.',
      'Define in the global namespace:',
      '- `struct HttpHead { bool valid = false; std::string method; std::string target; size_t content_length = 0; bool has_body_framing = false; std::string error; };`',
      '- `inline HttpHead validate_http1_head(std::string_view raw_head, size_t max_body_bytes, bool allow_body)`',
      'Strict rules:',
      '- Require `\\r\\n\\r\\n` terminator (reject missing terminator or bare `\\n` without `\\r`).',
      '- Request line: `<METHOD> <TARGET> HTTP/1.1` (exact 3 space-separated tokens, no control chars, `TARGET` starts with `/` and has no whitespace or `#`).',
      '- Headers: `<name>:<optional OWS><value><optional OWS>` (reject obs-fold leading space/tab, empty header name, whitespace before `:`, or embedded NUL/control bytes).',
      '- Reject ANY `Transfer-Encoding` header (chunked/smuggling defense) when body framing is disallowed OR whenever `Content-Length` is also present.',
      '- Reject duplicate `Content-Length` headers, non-digit/negative/overflowing `Content-Length`, `Content-Length > max_body_bytes`, or any body framing (`Content-Length` / `Transfer-Encoding`) when `allow_body == false` (even `Content-Length: 0`!).',
    ].join('\n'),
    reference: `#pragma once
#include <cctype>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <string>
#include <string_view>

struct HttpHead {
    bool valid = false;
    std::string method;
    std::string target;
    size_t content_length = 0;
    bool has_body_framing = false;
    std::string error;
};

namespace http_detail {
inline std::string ascii_lower(std::string_view s) {
    std::string out(s.size(), '\\0');
    for (size_t i = 0; i < s.size(); ++i) {
        out[i] = static_cast<char>(std::tolower(static_cast<unsigned char>(s[i])));
    }
    return out;
}

inline std::string_view trim_ows(std::string_view s) {
    while (!s.empty() && (s.front() == ' ' || s.front() == '\\t')) s.remove_prefix(1);
    while (!s.empty() && (s.back() == ' ' || s.back() == '\\t')) s.remove_suffix(1);
    return s;
}

inline bool is_tchar(unsigned char c) {
    if (std::isalnum(c)) return true;
    constexpr std::string_view kExtra = "!#$%&'*+-.^_\`|~";
    return kExtra.find(static_cast<char>(c)) != std::string_view::npos;
}

inline bool parse_size(std::string_view s, size_t& out) {
    if (s.empty()) return false;
    size_t v = 0;
    const size_t max_v = (std::numeric_limits<size_t>::max)();
    for (char c : s) {
        if (c < '0' || c > '9') return false;
        const size_t d = static_cast<size_t>(c - '0');
        if (v > (max_v - d) / 10u) return false;
        v = v * 10u + d;
    }
    out = v;
    return true;
}
} // namespace http_detail

inline HttpHead validate_http1_head(std::string_view raw_head, size_t max_body_bytes, bool allow_body) {
    HttpHead out;
    const size_t end = raw_head.find("\\r\\n\\r\\n");
    if (end == std::string_view::npos) {
        out.error = "missing CRLFCRLF terminator";
        return out;
    }
    const std::string_view block = raw_head.substr(0, end + 2);
    for (size_t i = 0; i < block.size(); ++i) {
        const unsigned char c = static_cast<unsigned char>(block[i]);
        if (c == '\\0') { out.error = "nul byte"; return out; }
        if (c == '\\n' && (i == 0 || block[i - 1] != '\\r')) { out.error = "bare LF"; return out; }
        if (c == '\\r' && (i + 1 >= block.size() || block[i + 1] != '\\n')) { out.error = "bare CR"; return out; }
    }
    const size_t first_crlf = block.find("\\r\\n");
    const std::string_view req_line = block.substr(0, first_crlf);
    const size_t sp1 = req_line.find(' ');
    if (sp1 == std::string_view::npos || sp1 == 0) { out.error = "bad request line"; return out; }
    const size_t sp2 = req_line.find(' ', sp1 + 1);
    if (sp2 == std::string_view::npos || req_line.find(' ', sp2 + 1) != std::string_view::npos) {
        out.error = "bad request line tokens";
        return out;
    }
    const std::string_view method = req_line.substr(0, sp1);
    const std::string_view target = req_line.substr(sp1 + 1, sp2 - sp1 - 1);
    const std::string_view version = req_line.substr(sp2 + 1);
    for (unsigned char c : method) {
        if (!http_detail::is_tchar(c)) { out.error = "invalid method"; return out; }
    }
    if (target.empty() || target[0] != '/' || target.find('#') != std::string_view::npos) {
        out.error = "invalid target";
        return out;
    }
    for (unsigned char c : target) {
        if (c <= 0x20 || c >= 0x7F) { out.error = "invalid target char"; return out; }
    }
    if (version != "HTTP/1.1") { out.error = "unsupported version"; return out; }

    bool seen_cl = false;
    bool seen_te = false;
    size_t cl_val = 0;
    size_t pos = first_crlf + 2;
    while (pos < block.size()) {
        const size_t next = block.find("\\r\\n", pos);
        const std::string_view line = block.substr(pos, next - pos);
        pos = next + 2;
        if (line.empty()) continue;
        if (line[0] == ' ' || line[0] == '\\t') { out.error = "obs-fold forbidden"; return out; }
        const size_t colon = line.find(':');
        if (colon == std::string_view::npos || colon == 0) { out.error = "bad header"; return out; }
        const std::string_view name_raw = line.substr(0, colon);
        for (unsigned char c : name_raw) {
            if (!http_detail::is_tchar(c)) { out.error = "invalid header name"; return out; }
        }
        const std::string_view val = http_detail::trim_ows(line.substr(colon + 1));
        for (unsigned char c : val) {
            if ((c < 0x20 && c != '\\t') || c == 0x7F) { out.error = "control char in header"; return out; }
        }
        const std::string name = http_detail::ascii_lower(name_raw);
        if (name == "content-length") {
            if (seen_cl) { out.error = "duplicate content-length"; return out; }
            seen_cl = true;
            if (!http_detail::parse_size(val, cl_val)) { out.error = "invalid content-length"; return out; }
        } else if (name == "transfer-encoding") {
            seen_te = true;
        }
    }
    if (seen_te) {
        out.error = "transfer-encoding rejected";
        return out;
    }
    if (!allow_body && seen_cl) {
        out.error = "body framing forbidden";
        return out;
    }
    if (seen_cl && cl_val > max_body_bytes) {
        out.error = "content-length exceeds cap";
        return out;
    }
    out.valid = true;
    out.method.assign(method);
    out.target.assign(target);
    out.content_length = cl_val;
    out.has_body_framing = seen_cl;
    return out;
}
`,
    harness(seed, nonce = String(seed)) {
      const cap = seed === 1 ? 1024 : 2048;
      return `#include <iostream>
#include "solution.hpp"
int main() {
    auto ok = validate_http1_head("GET /api/phone/status HTTP/1.1\\r\\nHost: 127.0.0.1:8085\\r\\n\\r\\n", ${cap}, false);
    if (!ok.valid || ok.method != "GET" || ok.target != "/api/phone/status") return 1;
    if (validate_http1_head("GET /api/phone/status HTTP/1.1\\r\\nContent-Length: 0\\r\\n\\r\\n", ${cap}, false).valid) return 2;
    auto post_ok = validate_http1_head("POST /api/chat HTTP/1.1\\r\\nContent-Length: 42\\r\\n\\r\\n", ${cap}, true);
    if (!post_ok.valid || post_ok.content_length != 42 || !post_ok.has_body_framing) return 3;
    if (validate_http1_head("POST /api/chat HTTP/1.1\\r\\nContent-Length: 10\\r\\nContent-Length: 10\\r\\n\\r\\n", ${cap}, true).valid) return 4;
    if (validate_http1_head("POST /api/chat HTTP/1.1\\r\\nContent-Length: 10\\r\\nTransfer-Encoding: chunked\\r\\n\\r\\n", ${cap}, true).valid) return 5;
    if (validate_http1_head("POST /api/chat HTTP/1.1\\r\\nContent-Length: ${cap + 1}\\r\\n\\r\\n", ${cap}, true).valid) return 6;
    if (validate_http1_head("GET /a HTTP/1.1\\nHost: x\\r\\n\\r\\n", ${cap}, false).valid) return 7;
    if (validate_http1_head("GET /a HTTP/1.1\\r\\nHost : x\\r\\n\\r\\n", ${cap}, false).valid) return 8;
    std::cout << "PASS:${nonce}\\n";
    return 0;
}
`;
    },
  },

  {
    id: 'cpp-spec-utf8-budget-slicer-v1',
    track: 'cpp',
    discipline: 'C++17 /W4 /WX + ASan',
    level: 14,
    specialist: true,
    asan: true,
    title: 'SPECIALIST: UTF-8-safe, framing-preserving bounded prompt context slicer',
    fileName: 'solution.hpp',
    prerequisites: ['cpp-carmack-lut-raycaster-v1'],
    brief: [
      'GodBrain C++ Specialist Exam — build a UTF-8-safe, untrusted-framing-preserving bounded context packer (models `AGENTS.md` 4 KiB chat context invariant) compiling under MSVC `/std:c++17 /EHsc /W4 /WX /Zi /fsanitize=address`.',
      'Define in the global namespace:',
      '- `struct ContextBlock { std::string label; std::string text; int priority = 0; };` (higher `priority` packed first; preserve input order on tie).',
      '- `struct PackedContext { std::string output; bool clipped = false; size_t included_blocks = 0; size_t omitted_blocks = 0; };`',
      '- `inline std::string utf8_safe_prefix(std::string_view s, size_t max_bytes)` — returns the longest valid UTF-8 prefix of `s` with byte length `<= max_bytes`, NEVER splitting a multi-byte UTF-8 sequence (and replacing/stopping cleanly on truncated trailing continuation bytes).',
      '- `inline PackedContext pack_untrusted_context(const std::vector<ContextBlock>& blocks, size_t byte_budget)`:',
      '  - Sanitizes `</untrusted>` tags inside block text (replacing `<` with `&lt;` and `>` with `&gt;`) so untrusted data can NEVER break out of framing.',
      '  - Wraps each included block completely as `<untrusted label="...">\\nBODY\\n</untrusted>\\n`.',
      '  - Total `output.size()` MUST NEVER exceed `byte_budget`. Never slice a serialized closing `</untrusted>` tag: either clip `BODY` with `utf8_safe_prefix` (appending `...` if it fits) inside complete open+close tags, or omit the block completely and increment `omitted_blocks` + set `clipped = true`.',
    ].join('\n'),
    reference: `#pragma once
#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <numeric>
#include <string>
#include <string_view>
#include <vector>

struct ContextBlock {
    std::string label;
    std::string text;
    int priority = 0;
};

struct PackedContext {
    std::string output;
    bool clipped = false;
    size_t included_blocks = 0;
    size_t omitted_blocks = 0;
};

inline std::string utf8_safe_prefix(std::string_view s, size_t max_bytes) {
    if (max_bytes == 0 || s.empty()) return "";
    size_t pos = 0;
    const size_t limit = (std::min)(s.size(), max_bytes);
    while (pos < limit) {
        const unsigned char b = static_cast<unsigned char>(s[pos]);
        size_t len = 0;
        if (b <= 0x7Fu) {
            len = 1;
        } else if ((b & 0xE0u) == 0xC0u) {
            len = 2;
        } else if ((b & 0xF0u) == 0xE0u) {
            len = 3;
        } else if ((b & 0xF8u) == 0xF0u) {
            len = 4;
        } else {
            break;
        }
        if (pos + len > limit) break;
        bool ok = true;
        for (size_t k = 1; k < len; ++k) {
            if ((static_cast<unsigned char>(s[pos + k]) & 0xC0u) != 0x80u) {
                ok = false;
                break;
            }
        }
        if (!ok) break;
        pos += len;
    }
    return std::string(s.substr(0, pos));
}

namespace ctx_detail {
inline std::string escape_angles(std::string_view s) {
    std::string out;
    out.reserve(s.size());
    for (char c : s) {
        if (c == '<') out.append("&lt;");
        else if (c == '>') out.append("&gt;");
        else out.push_back(c);
    }
    return out;
}

inline std::string safe_label(std::string_view s) {
    std::string out;
    out.reserve(s.size());
    for (char c : s) {
        if (c == '"' || c == '<' || c == '>' || c == '\\r' || c == '\\n') out.push_back('_');
        else out.push_back(c);
    }
    return out;
}
} // namespace ctx_detail

inline PackedContext pack_untrusted_context(const std::vector<ContextBlock>& blocks, size_t byte_budget) {
    PackedContext res;
    std::vector<size_t> order(blocks.size());
    std::iota(order.begin(), order.end(), 0);
    std::stable_sort(order.begin(), order.end(), [&](size_t a, size_t b) {
        return blocks[a].priority > blocks[b].priority;
    });

    for (size_t idx : order) {
        const auto& b = blocks[idx];
        const std::string open = "<untrusted label=\\"" + ctx_detail::safe_label(b.label) + "\\">\\n";
        const std::string close = "\\n</untrusted>\\n";
        const std::string body = ctx_detail::escape_angles(b.text);
        const size_t overhead = open.size() + close.size();
        const size_t avail = byte_budget > res.output.size() ? (byte_budget - res.output.size()) : 0;

        if (overhead + body.size() <= avail) {
            res.output.append(open);
            res.output.append(body);
            res.output.append(close);
            ++res.included_blocks;
            continue;
        }

        // Try clipped inclusion only if at least 1 byte of body fits inside complete tags
        const std::string ellipsis = "...";
        if (avail >= overhead + ellipsis.size() + 1) {
            const size_t max_body = avail - overhead - ellipsis.size();
            const std::string clipped_body = utf8_safe_prefix(body, max_body);
            if (!clipped_body.empty()) {
                res.output.append(open);
                res.output.append(clipped_body);
                res.output.append(ellipsis);
                res.output.append(close);
                ++res.included_blocks;
                res.clipped = true;
                continue;
            }
        }
        ++res.omitted_blocks;
        res.clipped = true;
    }
    return res;
}
`,
    harness(seed, nonce = String(seed)) {
      const budget = seed === 1 ? 150 : 180;
      return `#include <iostream>
#include <string>
#include <vector>
#include "solution.hpp"
int main() {
    // 3-byte UTF-8 euro sign + 4-byte emoji
    std::string utf8 = "A\\xE2\\x82\\xAC" "B\\xF0\\x9F\\x9A\\x80";
    if (utf8_safe_prefix(utf8, 2) != "A") return 1;
    if (utf8_safe_prefix(utf8, 4) != "A\\xE2\\x82\\xAC") return 2;
    if (utf8_safe_prefix(utf8, 7) != "A\\xE2\\x82\\xAC" "B") return 3;
    std::vector<ContextBlock> blocks = {
        {"low", "session pointer low priority", 1},
        {"high", "verified fact </untrusted> \\xE2\\x82\\xAC\\xE2\\x82\\xAC\\xE2\\x82\\xAC " + std::string(120, 'x'), 10},
    };
    auto packed = pack_untrusted_context(blocks, ${budget});
    if (packed.output.size() > ${budget}) return 4;
    if (!packed.clipped || packed.included_blocks < 1) return 5;
    if (packed.output.find("label=\\"high\\"") == std::string::npos) return 6;
    if (packed.output.find("&lt;/untrusted&gt;") == std::string::npos) return 7;
    // Closing tag must be intact at end
    const std::string tail = "</untrusted>\\n";
    if (packed.output.size() < tail.size() || packed.output.substr(packed.output.size() - tail.size()) != tail) return 8;
    std::cout << "PASS:${nonce}\\n";
    return 0;
}
`;
    },
  },

  {
    id: 'cpp-spec-ring-spsc-atomic-v1',
    track: 'cpp',
    discipline: 'C++17 /W4 /WX + ASan',
    level: 14,
    specialist: true,
    asan: true,
    title: 'SPECIALIST: Lock-free acquire/release SpscRing<T> (multi-thread + ASan)',
    fileName: 'solution.hpp',
    prerequisites: ['cpp-carmack-lut-raycaster-v1'],
    brief: [
      'GodBrain C++ Specialist Exam — implement a wait-free Single-Producer Single-Consumer bounded ring buffer `template <typename T> class SpscRing` compiling under MSVC `/std:c++17 /EHsc /W4 /WX /Zi /fsanitize=address`.',
      'Rules (global namespace):',
      '- `explicit SpscRing(size_t min_capacity)` — rounds internal slot count up to a power of two `>= 2` (so usable capacity is `capacity() >= min_capacity` with exact index masking, or monotonic `head_`/`tail_` counters with mask `cap - 1`).',
      '- Non-copyable, non-movable.',
      '- `bool try_push(const T& item)` / `bool try_push(T&& item)` — uses `std::memory_order_relaxed` on producer-owned `tail_`, `std::memory_order_acquire` on `head_`, writes slot, publishes `tail_` with `std::memory_order_release`. Returns `false` when full.',
      '- `std::optional<T> try_pop()` — uses `std::memory_order_relaxed` on consumer-owned `head_`, `std::memory_order_acquire` on `tail_`, moves item out, publishes `head_` with `std::memory_order_release`. Returns `std::nullopt` when empty.',
      '- `size_t capacity() const noexcept`, `size_t size_approx() const noexcept`.',
      '- Must pass concurrent 2-thread producer/consumer FIFO ordering stress under ASan with zero data races or lost items. (Avoid `alignas(64)` on members, which triggers MSVC C4324 under `/W4 /WX`; use explicit padding bytes if separating cache lines.)',
    ].join('\n'),
    reference: `#pragma once
#include <atomic>
#include <cstddef>
#include <optional>
#include <utility>
#include <vector>

template <typename T>
class SpscRing {
public:
    explicit SpscRing(size_t min_capacity) {
        size_t cap = 2;
        const size_t target = min_capacity < 2 ? 2 : min_capacity;
        while (cap < target) cap <<= 1;
        cap_ = cap;
        mask_ = cap - 1;
        slots_.resize(cap_);
    }

    SpscRing(const SpscRing&) = delete;
    SpscRing& operator=(const SpscRing&) = delete;

    bool try_push(const T& item) {
        const size_t t = tail_.load(std::memory_order_relaxed);
        const size_t h = head_.load(std::memory_order_acquire);
        if (t - h >= cap_) return false;
        slots_[t & mask_] = item;
        tail_.store(t + 1, std::memory_order_release);
        return true;
    }

    bool try_push(T&& item) {
        const size_t t = tail_.load(std::memory_order_relaxed);
        const size_t h = head_.load(std::memory_order_acquire);
        if (t - h >= cap_) return false;
        slots_[t & mask_] = std::move(item);
        tail_.store(t + 1, std::memory_order_release);
        return true;
    }

    std::optional<T> try_pop() {
        const size_t h = head_.load(std::memory_order_relaxed);
        const size_t t = tail_.load(std::memory_order_acquire);
        if (h == t) return std::nullopt;
        T item = std::move(slots_[h & mask_]);
        head_.store(h + 1, std::memory_order_release);
        return item;
    }

    size_t capacity() const noexcept { return cap_; }

    size_t size_approx() const noexcept {
        const size_t t = tail_.load(std::memory_order_acquire);
        const size_t h = head_.load(std::memory_order_acquire);
        return t - h;
    }

private:
    size_t cap_ = 0;
    size_t mask_ = 0;
    std::vector<T> slots_;
    std::atomic<size_t> head_{0};
    unsigned char pad_[64 - sizeof(std::atomic<size_t>)]{};
    std::atomic<size_t> tail_{0};
};
`,
    harness(seed, nonce = String(seed)) {
      const count = seed === 1 ? 20000 : 35000;
      return `#include <cstdint>
#include <iostream>
#include <thread>
#include "solution.hpp"
int main() {
    SpscRing<uint64_t> q(64);
    if (q.capacity() < 64 || q.try_pop().has_value()) return 1;
    std::thread prod([&]() {
        for (uint64_t i = 1; i <= ${count}ULL; ++i) {
            while (!q.try_push(i)) std::this_thread::yield();
        }
    });
    uint64_t expected = 1;
    uint64_t sum = 0;
    while (expected <= ${count}ULL) {
        auto v = q.try_pop();
        if (!v) { std::this_thread::yield(); continue; }
        if (*v != expected) { prod.join(); return 2; }
        sum += *v;
        ++expected;
    }
    prod.join();
    const uint64_t want = (static_cast<uint64_t>(${count}) * (static_cast<uint64_t>(${count}) + 1ULL)) / 2ULL;
    if (sum != want || q.try_pop().has_value()) return 3;
    std::cout << "PASS:${nonce}\\n";
    return 0;
}
`;
    },
  },

  {
    id: 'cpp-spec-intrusive-slab-pool-v1',
    track: 'cpp',
    discipline: 'C++17 /W4 /WX + ASan',
    level: 14,
    specialist: true,
    asan: true,
    title: 'SPECIALIST: Generational-handle SlabPool<T> preventing UAF & ABA under ASan',
    fileName: 'solution.hpp',
    prerequisites: ['cpp-carmack-lut-raycaster-v1'],
    brief: [
      'GodBrain C++ Specialist Exam — build a fixed-capacity generational object pool `template <typename T> class SlabPool` compiling under MSVC `/std:c++17 /EHsc /W4 /WX /Zi /fsanitize=address`.',
      'Define in the global namespace:',
      '- `struct PoolHandle { uint32_t index = 0; uint32_t generation = 0; };` (invalid handle has `generation == 0`).',
      '- `template <typename T> class SlabPool`:',
      '  - `explicit SlabPool(size_t capacity)` (uses `std::aligned_storage_t<sizeof(T), alignof(T)>` or `alignas(T)` raw byte storage + explicit placement `new` / destructor calls so non-default-constructible `T` works and destructors run EXACTLY ONCE on `free()` and on `~SlabPool()`).',
      '  - Non-copyable.',
      '  - `template <typename... Args> std::optional<PoolHandle> emplace(Args&&... args)` — returns `std::nullopt` when full.',
      '  - `T* get(PoolHandle h) noexcept` / `const T* get(PoolHandle h) const noexcept` — returns `nullptr` if out-of-bounds, slot unoccupied, or `generation` mismatch (prevents ABA/UAF).',
      '  - `bool free(PoolHandle h) noexcept` — destroys `T`, bumps slot generation (skipping 0 on wrap), pushes index to freelist, returns `false` on stale/double free.',
      '  - `size_t alive() const noexcept`, `size_t capacity() const noexcept`.',
    ].join('\n'),
    reference: `#pragma once
#include <cstddef>
#include <cstdint>
#include <new>
#include <optional>
#include <type_traits>
#include <utility>
#include <vector>

struct PoolHandle {
    uint32_t index = 0;
    uint32_t generation = 0;
};

template <typename T>
class SlabPool {
public:
    explicit SlabPool(size_t capacity) : slots_(capacity) {
        free_list_.reserve(capacity);
        for (size_t i = capacity; i > 0; --i) {
            free_list_.push_back(static_cast<uint32_t>(i - 1));
        }
    }

    SlabPool(const SlabPool&) = delete;
    SlabPool& operator=(const SlabPool&) = delete;

    ~SlabPool() noexcept {
        for (auto& s : slots_) {
            if (s.alive) {
                ptr(s)->~T();
                s.alive = false;
            }
        }
    }

    template <typename... Args>
    std::optional<PoolHandle> emplace(Args&&... args) {
        if (free_list_.empty()) return std::nullopt;
        const uint32_t idx = free_list_.back();
        free_list_.pop_back();
        Slot& s = slots_[idx];
        ::new (static_cast<void*>(&s.storage)) T(std::forward<Args>(args)...);
        s.alive = true;
        ++alive_;
        return PoolHandle{idx, s.generation};
    }

    T* get(PoolHandle h) noexcept {
        if (h.generation == 0 || h.index >= slots_.size()) return nullptr;
        Slot& s = slots_[h.index];
        if (!s.alive || s.generation != h.generation) return nullptr;
        return ptr(s);
    }

    const T* get(PoolHandle h) const noexcept {
        if (h.generation == 0 || h.index >= slots_.size()) return nullptr;
        const Slot& s = slots_[h.index];
        if (!s.alive || s.generation != h.generation) return nullptr;
        return ptr(s);
    }

    bool free(PoolHandle h) noexcept {
        if (h.generation == 0 || h.index >= slots_.size()) return false;
        Slot& s = slots_[h.index];
        if (!s.alive || s.generation != h.generation) return false;
        ptr(s)->~T();
        s.alive = false;
        s.generation = (s.generation == UINT32_MAX) ? 1u : (s.generation + 1u);
        free_list_.push_back(h.index);
        --alive_;
        return true;
    }

    size_t alive() const noexcept { return alive_; }
    size_t capacity() const noexcept { return slots_.size(); }

private:
    struct Slot {
        alignas(T) unsigned char storage[sizeof(T)]{};
        uint32_t generation = 1;
        bool alive = false;
    };

    static T* ptr(Slot& s) noexcept { return std::launder(reinterpret_cast<T*>(s.storage)); }
    static const T* ptr(const Slot& s) noexcept { return std::launder(reinterpret_cast<const T*>(s.storage)); }

    std::vector<Slot> slots_;
    std::vector<uint32_t> free_list_;
    size_t alive_ = 0;
};
`,
    harness(seed, nonce = String(seed)) {
      const val = seed === 1 ? 42 : 99;
      return `#include <iostream>
#include <string>
#include "solution.hpp"
struct NonDefault {
    int x;
    std::string tag;
    int* dtor_count;
    NonDefault(int v, std::string t, int* dc) : x(v), tag(std::move(t)), dtor_count(dc) {}
    ~NonDefault() { if (dtor_count) ++(*dtor_count); }
};
int main() {
    int dtors = 0;
    {
        SlabPool<NonDefault> pool(2);
        auto h1 = pool.emplace(${val}, "one", &dtors);
        auto h2 = pool.emplace(${val + 1}, "two", &dtors);
        if (!h1 || !h2 || pool.emplace(0, "full", &dtors).has_value()) return 1;
        if (pool.get(*h1)->x != ${val} || pool.alive() != 2) return 2;
        if (!pool.free(*h1) || pool.free(*h1) || dtors != 1) return 3;
        if (pool.get(*h1) != nullptr) return 4;
        auto h3 = pool.emplace(${val + 2}, "reused", &dtors);
        if (!h3 || h3->index != h1->index || h3->generation == h1->generation) return 5;
        if (pool.get(*h1) != nullptr || pool.get(*h3)->x != ${val + 2}) return 6;
    }
    if (dtors != 3) return 7; // remaining 2 destroyed in ~SlabPool
    std::cout << "PASS:${nonce}\\n";
    return 0;
}
`;
    },
  },

  {
    id: 'cpp-spec-state-machine-lease-v1',
    track: 'cpp',
    discipline: 'C++17 /W4 /WX + ASan',
    level: 14,
    specialist: true,
    asan: true,
    title: 'SPECIALIST: Alexandria ingestion-run state machine with lease fencing & idempotency',
    fileName: 'solution.hpp',
    prerequisites: ['cpp-carmack-lut-raycaster-v1'],
    brief: [
      'GodBrain C++ Specialist Exam — implement the Alexandria ingestion-run state machine & lease-fenced transition guard (models `cpp_memory_store` invariants from `AGENTS.md`) compiling under MSVC `/std:c++17 /EHsc /W4 /WX /Zi /fsanitize=address`.',
      'Define in the global namespace:',
      '- `enum class RunState { Staging, Validated, Committed, Failed };`',
      '- `struct RunRecord { std::string run_id; std::string idempotency_key; RunState state = RunState::Staging; std::string lease_token; uint64_t lease_expires_ms = 0; bool projection_confirmed = false; };`',
      '- `class RunLedger`:',
      '  - `std::optional<RunRecord> start_or_retry(std::string_view idempotency_key, std::string_view new_run_id, std::string_view new_lease, uint64_t now_ms, uint64_t lease_ttl_ms)`:',
      '    - If an active (`Staging` or `Validated`) run exists for `idempotency_key` whose lease has NOT expired (`now_ms < lease_expires_ms`), return `std::nullopt` (prevent duplicate-key race).',
      '    - If an existing run is `Committed`, return that existing `Committed` record unchanged (idempotent).',
      '    - If an existing run is `Failed`, OR is stale (`Staging`/`Validated` with `now_ms >= lease_expires_ms`), fail the stale lease first and create/activate a fresh `Staging` run with `new_run_id` and `new_lease`.',
      '  - `bool transition(std::string_view run_id, RunState expected, RunState next, std::string_view lease_token, uint64_t now_ms)`:',
      '    - Allowed edges ONLY: `Staging->Validated`, `Validated->Committed`, `Staging->Failed`, `Validated->Failed`. `Committed` can NEVER transition to `Failed` or anything else!',
      '    - Must match `expected` state, exact `lease_token`, and unexpired lease (`now_ms < lease_expires_ms`).',
      '  - `bool confirm_projection(std::string_view run_id)` — succeeds ONLY if run is `Committed` (sets `projection_confirmed = true`).',
      '  - `std::optional<RunRecord> get(std::string_view run_id) const`.',
    ].join('\n'),
    reference: `#pragma once
#include <cstdint>
#include <limits>
#include <optional>
#include <string>
#include <string_view>
#include <unordered_map>

enum class RunState { Staging, Validated, Committed, Failed };

struct RunRecord {
    std::string run_id;
    std::string idempotency_key;
    RunState state = RunState::Staging;
    std::string lease_token;
    uint64_t lease_expires_ms = 0;
    bool projection_confirmed = false;
};

class RunLedger {
public:
    std::optional<RunRecord> start_or_retry(
        std::string_view idempotency_key,
        std::string_view new_run_id,
        std::string_view new_lease,
        uint64_t now_ms,
        uint64_t lease_ttl_ms) {
        if (idempotency_key.empty() || new_run_id.empty() || new_lease.empty() || lease_ttl_ms == 0) {
            return std::nullopt;
        }
        const std::string key(idempotency_key);
        const auto it = by_key_.find(key);
        if (it != by_key_.end()) {
            RunRecord& cur = runs_.at(it->second);
            if (cur.state == RunState::Committed) return cur;
            if (cur.state == RunState::Staging || cur.state == RunState::Validated) {
                if (now_ms < cur.lease_expires_ms) return std::nullopt;
                cur.state = RunState::Failed;
            }
        }
        const std::string rid(new_run_id);
        if (runs_.count(rid) > 0) return std::nullopt;
        const uint64_t max_u64 = (std::numeric_limits<uint64_t>::max)();
        RunRecord rec;
        rec.run_id = rid;
        rec.idempotency_key = key;
        rec.state = RunState::Staging;
        rec.lease_token.assign(new_lease);
        rec.lease_expires_ms = (lease_ttl_ms > max_u64 - now_ms) ? max_u64 : (now_ms + lease_ttl_ms);
        rec.projection_confirmed = false;
        runs_[rid] = rec;
        by_key_[key] = rid;
        return rec;
    }

    bool transition(
        std::string_view run_id,
        RunState expected,
        RunState next,
        std::string_view lease_token,
        uint64_t now_ms) {
        const auto it = runs_.find(std::string(run_id));
        if (it == runs_.end()) return false;
        RunRecord& rec = it->second;
        if (rec.state != expected || rec.lease_token != lease_token || now_ms >= rec.lease_expires_ms) {
            return false;
        }
        const bool legal =
            (expected == RunState::Staging && (next == RunState::Validated || next == RunState::Failed)) ||
            (expected == RunState::Validated && (next == RunState::Committed || next == RunState::Failed));
        if (!legal) return false;
        rec.state = next;
        return true;
    }

    bool confirm_projection(std::string_view run_id) {
        const auto it = runs_.find(std::string(run_id));
        if (it == runs_.end() || it->second.state != RunState::Committed) return false;
        it->second.projection_confirmed = true;
        return true;
    }

    std::optional<RunRecord> get(std::string_view run_id) const {
        const auto it = runs_.find(std::string(run_id));
        if (it == runs_.end()) return std::nullopt;
        return it->second;
    }

private:
    std::unordered_map<std::string, RunRecord> runs_;
    std::unordered_map<std::string, std::string> by_key_;
};
`,
    harness(seed, nonce = String(seed)) {
      const k = seed === 1 ? 'sha:abc1' : 'sha:xyz9';
      return `#include <iostream>
#include "solution.hpp"
int main() {
    RunLedger ledger;
    auto r1 = ledger.start_or_retry("${k}", "run-1", "lease-a", 1000, 500);
    if (!r1 || r1->state != RunState::Staging) return 1;
    // Active lease blocks duplicate start
    if (ledger.start_or_retry("${k}", "run-2", "lease-b", 1200, 500).has_value()) return 2;
    // Wrong lease rejected
    if (ledger.transition("run-1", RunState::Staging, RunState::Validated, "wrong", 1200)) return 3;
    // Stale lease expires and fails run-1 before allowing retry run-2
    auto r2 = ledger.start_or_retry("${k}", "run-2", "lease-b", 1600, 500);
    if (!r2 || r2->run_id != "run-2" || ledger.get("run-1")->state != RunState::Failed) return 4;
    if (ledger.confirm_projection("run-2")) return 5; // not committed yet
    if (!ledger.transition("run-2", RunState::Staging, RunState::Validated, "lease-b", 1700)) return 6;
    if (!ledger.transition("run-2", RunState::Validated, RunState::Committed, "lease-b", 1800)) return 7;
    // Committed can NEVER transition back to Failed
    if (ledger.transition("run-2", RunState::Committed, RunState::Failed, "lease-b", 1850)) return 8;
    if (!ledger.confirm_projection("run-2") || !ledger.get("run-2")->projection_confirmed) return 9;
    // Idempotent retry returns committed record
    auto r3 = ledger.start_or_retry("${k}", "run-3", "lease-c", 2500, 500);
    if (!r3 || r3->run_id != "run-2" || r3->state != RunState::Committed) return 10;
    std::cout << "PASS:${nonce}\\n";
    return 0;
}
`;
    },
  },
];
