#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <ntsecapi.h>
#include <tlhelp32.h>
#include <iostream>
#include <string>
#include <vector>
#include <fstream>
#include <sstream>
#include <iterator>
#include <thread>
#include <algorithm>
#include <cctype>
#include <cstdlib>
#include <cstdio>
#include <ctime>
#include <functional>
#include <atomic>
#include <mutex>
#include <memory>
#include <set>
#include <unordered_set>
#include "rag_client.h"
#include "coli_sse.h"
#include "local_edit.h"
#include "local_tools.h"
#include "priv_exec.h"
#include "thinking_cmd.h"
#include "tool_round.h"
#include "browser_evidence.h"
#include "unused49.h"
#include "kernel_request.h"
#include "memory.h"
#include "telemetry.h"
#include "phone_desk.h"
#include "aai_fastpath.h"
#include "mouth_select.h"
#include "research_mouth.h"
#include "shared_context.h"

// 3 minute ceiling on a single Colibri invocation. Defined once so the wait
// timeout and the message we return on expiry can never drift apart.
static const DWORD COLIBRI_TIMEOUT_MS = 180000;
// One GPU slot. 160 tokens is one paging-safe decode. The kernel auto-continues
// up to 4 chunks so a normal answer finishes without the user babysitting.
static const int kColiChunkTokens = 160;
static const int kColiMaxChunks = 4;
// Gemma/llama on this 4080 Super decodes at ~140 tok/s with VRAM to spare.
// 160+tank-CONTINUE was for GLM paging; it makes 12B restate the system prompt.
static const int kLlamaChunkTokens = 1024;
static const int kLlamaMaxChunks = 2;
// 160 tokens at ~3s plus a 78-layer prefill misses 720s on this 16 GB box.
static const int kColiChunkTimeoutMs = 1200000;

#include "kernel.h"

using json = nlohmann::json;

GodBrainKernel kernel_hub; // Global kernel instance

// Bearer token required for any request that carries a "command_type" (i.e. a
// privileged kernel dispatch). Loaded once from the environment at startup so
// the arbitrary-command capability stays available to trusted callers while
// being gated behind an explicit secret instead of open to any local process.
static std::string g_api_token;

// Directory that holds the static Galaxy UI. Resolved once at startup from
// GODBRAIN_FRONTEND_DIR or a portable default (see resolve_frontend_dir()).
static std::string g_frontend_dir;

// Tick when this kernel process started the in-flight serve generate.
// /status reads it from another httplib thread so busy stops looking dead.
static std::atomic<DWORD> g_coli_job_started_ms{0};
struct GenerateSlot {
    bool acquired;
    GenerateSlot() {
        DWORD expected = 0;
        const DWORD now = GetTickCount();
        acquired = g_coli_job_started_ms.compare_exchange_strong(
            expected, now == 0 ? 1 : now, std::memory_order_acq_rel);
    }
    ~GenerateSlot() {
        if (acquired) g_coli_job_started_ms.store(0, std::memory_order_release);
    }
    GenerateSlot(const GenerateSlot&) = delete;
    GenerateSlot& operator=(const GenerateSlot&) = delete;
};
static std::mutex g_research_qualification_mu;
static json g_research_qualification = {{"state", "not_run"}, {"pass", false}};

struct LastOracleTurn {
    std::string question;
    std::string answer;
    std::string stable_id;
    std::string status = "candidate";
    DWORD elapsed_ms = 0;
    bool ok = false;
    bool stored = false;
    bool complete = true;
    bool retain_requested = false;
};
constexpr size_t kMaxOracleTurns = 8;
static std::mutex g_last_oracle_mu;
static std::vector<LastOracleTurn> g_oracle_turns;
static std::function<json(const json&)> g_oracle_save = memory::save_thought;

static json last_oracle_json();
static json last_oracle_turns_json();
static std::string format_brief_text();
static void handle_brief(const httplib::Request&, httplib::Response&);
static void handle_vram(const httplib::Request&, httplib::Response&);
static void handle_host_snap(const httplib::Request&, httplib::Response&);
static void handle_doors(const httplib::Request&, httplib::Response&);
static void handle_desk(const httplib::Request&, httplib::Response&);
static void handle_pending(const httplib::Request&, httplib::Response&);
static void handle_heal(const httplib::Request&, httplib::Response&);
static void handle_sre(const httplib::Request&, httplib::Response&);
static void handle_last_edit(const httplib::Request&, httplib::Response&);
static void handle_chain(const httplib::Request&, httplib::Response&);
static void handle_events(const httplib::Request&, httplib::Response&);
static void handle_cancel_chain(const httplib::Request&, httplib::Response&);
static json load_chain();
static json pending_body();
static std::string clip_pending_line(std::string text, size_t max);
static int file_age_minutes(const std::string& path);
static json collect_pending_items(const json& turns, const json& host_rec);
static std::string resolve_judgment_id(const std::string& raw, std::string& error);
static bool ids_equal_ignore_case(const std::string& a, const std::string& b);
static bool id_has_prefix(const std::string& id, const std::string& prefix);
static json heal_status_body();
static bool is_displayable_oracle_turn(const LastOracleTurn& turn);
static LastOracleTurn display_oracle_turn(LastOracleTurn turn);
static std::string sanitize_oracle_body(std::string answer);
static void load_oracle_turns();
static void remember_oracle_turn(
    const std::string& question,
    const std::string& answer,
    DWORD elapsed_ms);
static void note_oracle_partial(
    const std::string& question,
    const std::string& partial,
    DWORD elapsed_ms);
static void retry_unstored_oracle_turns();
static json load_mouth();
static ThinkingPreference load_thinking_preference();
static bool write_thinking_enabled(bool on);
static json load_last_edit();
static json load_heal_last();
static json inbox_desk();
static json load_last_desk_test();
static json gpu_desk();
static bool maybe_restart_mouth(bool even_if_up = false);
static bool mouth_paused();
static bool cs2_should_sleep_mouth();
static bool maybe_bind_tailscale_door();
static bool tailscale_door_bound_to(const std::string& ip);
static json cs2_desk();

static std::string read_env(const char* name) {
    char* value = nullptr;
    size_t length = 0;
    if (_dupenv_s(&value, &length, name) != 0 || value == nullptr) return "";
    std::string result(value);
    std::free(value);
    return result;
}

static std::string get_exe_dir() {
    char path[MAX_PATH];
    DWORD len = GetModuleFileNameA(NULL, path, MAX_PATH);
    if (len == 0 || len == MAX_PATH) return "";
    std::string full(path, len);
    size_t pos = full.find_last_of("\\/");
    return pos == std::string::npos ? "" : full.substr(0, pos);
}

static bool path_exists(const std::string& p) {
    if (p.empty()) return false;
    DWORD attrs = GetFileAttributesA(p.c_str());
    return attrs != INVALID_FILE_ATTRIBUTES;
}

static int file_age_minutes(const std::string& path) {
    WIN32_FILE_ATTRIBUTE_DATA attrs{};
    if (!GetFileAttributesExA(path.c_str(), GetFileExInfoStandard, &attrs)) {
        return -1;
    }
    FILETIME now_ft{};
    GetSystemTimeAsFileTime(&now_ft);
    ULARGE_INTEGER written{};
    ULARGE_INTEGER now{};
    written.LowPart = attrs.ftLastWriteTime.dwLowDateTime;
    written.HighPart = attrs.ftLastWriteTime.dwHighDateTime;
    now.LowPart = now_ft.dwLowDateTime;
    now.HighPart = now_ft.dwHighDateTime;
    if (now.QuadPart < written.QuadPart) return 0;
    return static_cast<int>(
        (now.QuadPart - written.QuadPart) / 10000000ull / 60ull);
}

static json oracle_turn_to_json(const LastOracleTurn& turn) {
    return {
        {"question", turn.question},
        {"answer", turn.answer},
        {"elapsed_ms", turn.elapsed_ms},
        {"ok", turn.ok},
        {"stored", turn.stored},
        {"complete", turn.complete},
        {"stable_id", turn.stable_id},
        {"status", turn.status},
        {"retain_requested", turn.retain_requested},
        {"retention", turn.stored ? "retained" :
                          (turn.retain_requested ? "requested" : "local_only")},
    };
}

static json last_oracle_json() {
    std::lock_guard<std::mutex> lock(g_last_oracle_mu);
    for (auto it = g_oracle_turns.rbegin(); it != g_oracle_turns.rend(); ++it) {
        if (is_displayable_oracle_turn(*it)) {
            return oracle_turn_to_json(display_oracle_turn(*it));
        }
    }
    return json::object();
}

static json last_oracle_turns_json() {
    std::lock_guard<std::mutex> lock(g_last_oracle_mu);
    json turns = json::array();
    for (const auto& turn : g_oracle_turns) {
        if (!is_displayable_oracle_turn(turn)) continue;
        turns.push_back(oracle_turn_to_json(display_oracle_turn(turn)));
    }
    return turns;
}

static std::string last_oracle_path() {
    const std::string dir = get_exe_dir();
    if (dir.empty()) return "last_oracle.json";
    return dir + "\\last_oracle.json";
}

// Replace the file in place. Never unlink the live file first — a failed
// write must leave the previous turns readable (the Gemini-class footgun).
static bool persist_oracle_turns_locked() {
    json body = {{"version", 2}, {"turns", json::array()}};
    for (const auto& turn : g_oracle_turns) {
        body["turns"].push_back(oracle_turn_to_json(turn));
    }
    const std::string path = last_oracle_path();
    const std::string tmp = path + ".tmp";
    {
        std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
        if (!out) {
            std::cerr << "[MEMORY] could not write " << tmp << std::endl;
            return false;
        }
        out << body.dump(2);
        out.flush();
        if (!out) {
            std::cerr << "[MEMORY] incomplete write " << tmp << std::endl;
            return false;
        }
    }
    if (MoveFileExA(
            tmp.c_str(),
            path.c_str(),
            MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH) == 0) {
        std::cerr << "[MEMORY] could not replace " << path
                  << " (win32=" << GetLastError() << "); previous file kept"
                  << std::endl;
        return false;
    }
    return true;
}

static void note_local_oracle(const LastOracleTurn& turn);

static void load_oracle_turns() {
    const std::string path = last_oracle_path();
    std::ifstream in(path, std::ios::binary);
    if (!in) return;
    try {
        const json body = json::parse(in);
        const json turns = body.value("turns", json::array());
        std::lock_guard<std::mutex> lock(g_last_oracle_mu);
        g_oracle_turns.clear();
        for (const auto& item : turns) {
            if (!item.is_object()) continue;
            LastOracleTurn turn;
            turn.question = item.value("question", "");
            turn.answer = item.value("answer", "");
            turn.elapsed_ms = item.value("elapsed_ms", 0);
            turn.ok = item.value("ok", false);
            turn.stored = item.value("stored", false);
            turn.complete = item.value("complete", true);
            turn.stable_id = item.value("stable_id", "");
            turn.status = item.value("status", "candidate");
            turn.retain_requested = item.value("retain_requested", false);
            if (turn.question.empty() && turn.answer.empty()) continue;
            g_oracle_turns.push_back(std::move(turn));
        }
        if (g_oracle_turns.size() > kMaxOracleTurns) {
            g_oracle_turns.erase(
                g_oracle_turns.begin(),
                g_oracle_turns.begin() + static_cast<std::ptrdiff_t>(
                    g_oracle_turns.size() - kMaxOracleTurns));
        }
        bool cleaned = false;
        for (auto& turn : g_oracle_turns) {
            if (!turn.ok || turn.answer.empty()) continue;
            const std::string cleaned_a = sanitize_oracle_body(turn.answer);
            if (cleaned_a != turn.answer && !cleaned_a.empty()) {
                turn.answer = cleaned_a;
                cleaned = true;
            }
        }
        for (const auto& turn : g_oracle_turns) note_local_oracle(turn);
        if (cleaned) persist_oracle_turns_locked();
        std::cout << "[MEMORY] Loaded " << g_oracle_turns.size()
                  << " oracle turns from " << path << std::endl;
    } catch (const json::exception& error) {
        std::cerr << "[MEMORY] last_oracle.json ignored: " << error.what()
                  << std::endl;
    }
}

static std::string oracle_turn_body(
    const std::string& question, const std::string& answer) {
    std::string body = "Oracle turn (candidate, not verified)\nQ: " + question +
                       "\nA: " + answer;
    if (body.size() > 2000) body.resize(2000);
    return body;
}

static void note_local_oracle(const LastOracleTurn& turn) {
    if (!turn.ok || !turn.complete || turn.answer.empty()) return;
    const std::string body = oracle_turn_body(turn.question, turn.answer);
    const std::string hash = browser_evidence::keccak_hex(body);
    memory::note_session(hash, "local-oracle:" + hash, body,
                         turn.status == "rejected" ? "rejected" : "candidate");
}

static void mark_oracle_stored(
    const std::string& question,
    const std::string& answer,
    const std::string& stable_id) {
    std::lock_guard<std::mutex> lock(g_last_oracle_mu);
    for (auto it = g_oracle_turns.rbegin(); it != g_oracle_turns.rend(); ++it) {
        if (it->question == question && it->answer == answer) {
            it->stored = true;
            if (!stable_id.empty()) it->stable_id = stable_id;
            break;
        }
    }
    persist_oracle_turns_locked();
}

static bool mark_oracle_status(const std::string& id, const std::string& to) {
    if (id.empty() || (to != "verified" && to != "rejected")) return false;
    std::lock_guard<std::mutex> lock(g_last_oracle_mu);
    bool hit = false;
    for (auto& turn : g_oracle_turns) {
        if (turn.stable_id.empty()) continue;
        if (ids_equal_ignore_case(turn.stable_id, id) ||
            id_has_prefix(turn.stable_id, id) ||
            id_has_prefix(id, turn.stable_id)) {
            turn.status = to;
            hit = true;
        }
    }
    if (hit) persist_oracle_turns_locked();
    return hit;
}

static std::vector<std::thread> g_oracle_workers;
struct OracleWorkerDrain {
    ~OracleWorkerDrain() {
        for (auto& worker : g_oracle_workers) {
            if (worker.joinable()) worker.join();
        }
        g_oracle_workers.clear();
    }
};

static void store_oracle_turn_async(
    const std::string& question, const std::string& answer) {
    const auto save = g_oracle_save;
    g_oracle_workers.emplace_back([question, answer, save]() {
        try {
            const json receipt = save(
                {{"content", oracle_turn_body(question, answer)},
                 {"sector", "oracle"}});
            const std::string id = receipt.value("stable_id", "");
            if (id.empty()) throw std::runtime_error("Oracle receipt has no stable_id");
            mark_oracle_stored(question, answer, id);
        } catch (const std::exception& error) {
            std::cerr << "[MEMORY] oracle turn not stored: " << error.what()
                      << std::endl;
        }
    });
}

static std::string ensure_last_oracle_id() {
    LastOracleTurn turn;
    {
        std::lock_guard<std::mutex> lock(g_last_oracle_mu);
        for (auto it = g_oracle_turns.rbegin(); it != g_oracle_turns.rend();
             ++it) {
            if (!is_displayable_oracle_turn(*it)) continue;
            if (!it->ok || !it->complete || it->answer.empty()) return "";
            if (it->stored && !it->stable_id.empty()) return it->stable_id;
            it->retain_requested = true;
            if (!persist_oracle_turns_locked()) {
                throw std::runtime_error(
                    "could not persist Oracle retention request; candidate not sent");
            }
            turn = *it;
            break;
        }
        if (turn.question.empty() && turn.answer.empty()) return "";
    }
    const json receipt = g_oracle_save(
        {{"content", oracle_turn_body(turn.question, turn.answer)},
         {"sector", "oracle"}});
    const std::string stable_id = receipt.value("stable_id", "");
    if (stable_id.empty()) throw std::runtime_error("Oracle receipt has no stable_id");
    mark_oracle_stored(turn.question, turn.answer, stable_id);
    return stable_id;
}

static void note_oracle_partial(
    const std::string& question,
    const std::string& partial,
    DWORD elapsed_ms) {
    if (question.empty() || partial.empty()) return;
    std::lock_guard<std::mutex> lock(g_last_oracle_mu);
    if (!g_oracle_turns.empty() && !g_oracle_turns.back().complete &&
        g_oracle_turns.back().question == question) {
        g_oracle_turns.back().answer = partial;
        g_oracle_turns.back().elapsed_ms = elapsed_ms;
    } else {
        LastOracleTurn turn;
        turn.question = question;
        turn.answer = partial;
        turn.elapsed_ms = elapsed_ms;
        turn.ok = false;
        turn.stored = false;
        turn.complete = false;
        g_oracle_turns.push_back(std::move(turn));
        if (g_oracle_turns.size() > kMaxOracleTurns) {
            g_oracle_turns.erase(g_oracle_turns.begin());
        }
    }
    persist_oracle_turns_locked();
}

static std::vector<std::pair<std::string, std::string>> oracle_retention_requests() {
    std::vector<std::pair<std::string, std::string>> pending;
    {
        std::lock_guard<std::mutex> lock(g_last_oracle_mu);
        for (const auto& turn : g_oracle_turns) {
            if (turn.retain_requested && turn.ok && turn.complete && !turn.stored &&
                !turn.question.empty() && !turn.answer.empty()) {
                pending.emplace_back(turn.question, turn.answer);
            }
        }
    }
    return pending;
}

static void retry_unstored_oracle_turns() {
    const auto pending = oracle_retention_requests();
    for (const auto& item : pending) {
        std::cout << "[MEMORY] Retrying unstored oracle turn" << std::endl;
        store_oracle_turn_async(item.first, item.second);
    }
}

static void remember_oracle_turn(
    const std::string& question,
    const std::string& answer,
    DWORD elapsed_ms) {
    LastOracleTurn turn;
    turn.question = question;
    turn.answer = answer.compare(0, 6, "Error:") == 0
                      ? answer
                      : sanitize_oracle_body(answer);
    turn.elapsed_ms = elapsed_ms;
    turn.ok = answer.compare(0, 6, "Error:") != 0;
    turn.stored = false;
    turn.complete = turn.ok && answer.find("[cut") == std::string::npos;
    {
        std::lock_guard<std::mutex> lock(g_last_oracle_mu);
        if (!g_oracle_turns.empty() && !g_oracle_turns.back().complete &&
            g_oracle_turns.back().question == question) {
            g_oracle_turns.back() = turn;
        } else {
            g_oracle_turns.push_back(turn);
            if (g_oracle_turns.size() > kMaxOracleTurns) {
                g_oracle_turns.erase(g_oracle_turns.begin());
            }
        }
        persist_oracle_turns_locked();
    }
    note_local_oracle(turn);
}

static std::string trim_copy(std::string value) {
    const auto not_space = [](unsigned char character) {
        return std::isspace(character) == 0;
    };
    value.erase(value.begin(), std::find_if(value.begin(), value.end(), not_space));
    value.erase(std::find_if(value.rbegin(), value.rend(), not_space).base(), value.end());
    return value;
}

static bool is_continue_command(const std::string& text) {
    std::string t = trim_copy(text);
    if (t.empty()) return false;
    if (t[0] == '/') t.erase(0, 1);
    for (char& ch : t) {
        ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
    }
    return t == "continue" || t == "cont";
}

static bool is_cancel_command(const std::string& text) {
    std::string t = trim_copy(text);
    if (t.empty()) return false;
    if (t[0] == '/') t.erase(0, 1);
    for (char& ch : t) {
        ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
    }
    return t == "cancel";
}

static bool is_refuse_answer(const std::string& answer) {
    return answer.find("I cannot fulfill") != std::string::npos ||
           answer.find("I cannot help with that") != std::string::npos ||
           answer.find("I cannot help with this") != std::string::npos;
}

static std::string strip_cut_marker(std::string answer) {
    const std::string marker = "[cut";
    const size_t pos = answer.find(marker);
    if (pos != std::string::npos) {
        answer.resize(pos);
    }
    return trim_copy(std::move(answer));
}

static std::string ascii_lower_copy(std::string value) {
    for (char& ch : value) {
        ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
    }
    return value;
}

static std::string normalize_heading_key(std::string line) {
    line = trim_copy(std::move(line));
    while (!line.empty() && (line[0] == '#' || line[0] == '*' ||
                             line[0] == ' ')) {
        line.erase(0, 1);
    }
    return ascii_lower_copy(trim_copy(std::move(line)));
}

// GLM got stuck repeating "### Verified Facts: Combat Record & Capabilities".
// Cut at the second copy of any heading, and split a ### glued onto a sentence.
static std::string trim_repetition_loop(std::string text) {
    const std::string glued = "### ";
    size_t glue = text.find(glued, 1);
    while (glue != std::string::npos) {
        if (text[glue - 1] != '\n') {
            text.insert(glue, "\n");
            glue += 1;
        }
        glue = text.find(glued, glue + 4);
    }

    std::istringstream in(text);
    std::string line;
    std::string kept;
    std::set<std::string> seen_headings;
    while (std::getline(in, line)) {
        std::string t = trim_copy(line);
        const bool heading =
            t.size() >= 3 && t[0] == '#' && t[1] == '#';
        if (heading) {
            const std::string key = normalize_heading_key(t);
            if (!key.empty() && seen_headings.count(key)) {
                return trim_copy(kept);
            }
            if (!key.empty()) seen_headings.insert(key);
        }
        kept += line;
        kept += '\n';
    }
    // Do not leave a bare ### heading as the continue anchor.
    for (;;) {
        kept = trim_copy(kept);
        if (kept.empty()) break;
        const size_t nl = kept.find_last_of('\n');
        const std::string last_line =
            nl == std::string::npos ? kept : trim_copy(kept.substr(nl + 1));
        if (last_line.size() >= 3 && last_line[0] == '#' && last_line[1] == '#') {
            kept = nl == std::string::npos ? std::string() : kept.substr(0, nl);
            continue;
        }
        break;
    }
    return trim_copy(std::move(kept));
}

static bool is_heading_loop(const std::string& text) {
    int verified = 0;
    int headings = 0;
    const std::string lower = ascii_lower_copy(text);
    for (size_t pos = 0;
         (pos = lower.find("verified facts", pos)) != std::string::npos;
         pos += 8) {
        ++verified;
    }
    for (size_t pos = 0;
         (pos = text.find("### ", pos)) != std::string::npos;
         pos += 4) {
        ++headings;
    }
    return verified >= 3 || headings >= 5;
}

static bool is_utf8_continuation(unsigned char b) {
    return (b & 0xC0u) == 0x80u;
}

static size_t decode_utf8_cp(const std::string& text, size_t pos, uint32_t& cp) {
    const unsigned char b0 = static_cast<unsigned char>(text[pos]);
    if (b0 < 0x80u) {
        cp = b0;
        return 1;
    }
    if ((b0 & 0xE0u) == 0xC0u && pos + 1 < text.size()) {
        const unsigned char b1 = static_cast<unsigned char>(text[pos + 1]);
        if (is_utf8_continuation(b1)) {
            cp = ((static_cast<uint32_t>(b0 & 0x1Fu)) << 6) | (b1 & 0x3Fu);
            return 2;
        }
    }
    if ((b0 & 0xF0u) == 0xE0u && pos + 2 < text.size()) {
        const unsigned char b1 = static_cast<unsigned char>(text[pos + 1]);
        const unsigned char b2 = static_cast<unsigned char>(text[pos + 2]);
        if (is_utf8_continuation(b1) && is_utf8_continuation(b2)) {
            cp = ((static_cast<uint32_t>(b0 & 0x0Fu)) << 12) |
                 ((static_cast<uint32_t>(b1 & 0x3Fu)) << 6) | (b2 & 0x3Fu);
            return 3;
        }
    }
    if ((b0 & 0xF8u) == 0xF0u && pos + 3 < text.size()) {
        const unsigned char b1 = static_cast<unsigned char>(text[pos + 1]);
        const unsigned char b2 = static_cast<unsigned char>(text[pos + 2]);
        const unsigned char b3 = static_cast<unsigned char>(text[pos + 3]);
        if (is_utf8_continuation(b1) && is_utf8_continuation(b2) &&
            is_utf8_continuation(b3)) {
            cp = ((static_cast<uint32_t>(b0 & 0x07u)) << 18) |
                 ((static_cast<uint32_t>(b1 & 0x3Fu)) << 12) |
                 ((static_cast<uint32_t>(b2 & 0x3Fu)) << 6) | (b3 & 0x3Fu);
            return 4;
        }
    }
    cp = 0xFFFDu;
    return 1;
}

static bool is_decorative_codepoint(uint32_t cp) {
    if (cp < 0x80u) return std::isalnum(static_cast<unsigned char>(cp)) == 0;
    // Box Drawing (U+2500..U+257F), Block Elements (U+2580..U+259F),
    // Geometric Shapes (U+25A0..U+25FF), Braille Patterns (U+2800..U+28FF).
    return (cp >= 0x2500u && cp <= 0x25FFu) || (cp >= 0x2800u && cp <= 0x28FFu);
}

static bool is_decorative_unit(const std::string& text, size_t start, size_t len,
                               size_t& codepoints) {
    codepoints = 0;
    size_t p = start;
    const size_t end = start + len;
    while (p < end) {
        uint32_t cp = 0;
        const size_t step = decode_utf8_cp(text, p, cp);
        if (p + step > end) return false;
        if (!is_decorative_codepoint(cp)) return false;
        ++codepoints;
        p += step;
    }
    return codepoints > 0;
}

// T-90AM/T-90AM/T-90AM... — same 6–32 byte block three times in a row.
// Purely decorative/border units (box drawing, block elements, ASCII rules)
// are allowed up to normal line widths so ASCII/Unicode art is not truncated.
static bool find_ngram_loop(
    const std::string& text,
    size_t* at,
    size_t* unit,
    size_t* copies) {
    constexpr size_t kMin = 6;
    constexpr size_t kMax = 32;
    constexpr size_t kDecorativeMaxCodepoints = 140;
    if (text.size() < kMin * 3) return false;
    for (size_t n = kMin; n <= kMax; ++n) {
        if (text.size() < n * 3) continue;
        for (size_t i = 0; i + n * 3 <= text.size(); ++i) {
            if (is_utf8_continuation(static_cast<unsigned char>(text[i]))) continue;
            if (i + n < text.size() &&
                is_utf8_continuation(static_cast<unsigned char>(text[i + n]))) continue;
            if (text.compare(i, n, text, i + n, n) != 0) continue;
            if (text.compare(i, n, text, i + 2 * n, n) != 0) continue;
            size_t k = 3;
            while (i + (k + 1) * n <= text.size() &&
                   text.compare(i, n, text, i + k * n, n) == 0) {
                ++k;
            }
            size_t unit_cps = 0;
            if (is_decorative_unit(text, i, n, unit_cps) &&
                k * unit_cps < kDecorativeMaxCodepoints) {
                continue;
            }
            if (at) *at = i;
            if (unit) *unit = n;
            if (copies) *copies = k;
            return true;
        }
    }
    return false;
}

static bool is_ngram_loop(const std::string& text) {
    size_t start = text.size() > 600 ? text.size() - 600 : 0;
    while (start < text.size() &&
           is_utf8_continuation(static_cast<unsigned char>(text[start]))) {
        ++start;
    }
    const std::string t = start > 0 ? text.substr(start) : text;
    return find_ngram_loop(t, nullptr, nullptr, nullptr);
}

static bool is_resume_jail(const std::string& text) {
    return text.find("END>>") != std::string::npos ||
           text.find("Resume immediately after these exact characters") !=
               std::string::npos ||
           text.find("Do not mention the prompt, corrections") !=
               std::string::npos;
}

static bool is_generation_loop(const std::string& text) {
    return is_heading_loop(text) || is_ngram_loop(text) || is_resume_jail(text);
}

static std::string trim_ngram_loop(std::string text) {
    size_t at = 0;
    size_t unit = 0;
    size_t copies = 0;
    if (!find_ngram_loop(text, &at, &unit, &copies)) return text;
    return trim_copy(text.substr(0, at + unit));
}

static std::string sanitize_oracle_body(std::string answer) {
    answer = unused49::strip_tail(std::move(answer));
    answer = strip_cut_marker(std::move(answer));
    for (;;) {
        const size_t begin = answer.find("*(");
        if (begin == std::string::npos) break;
        const size_t end = answer.find(")*", begin);
        if (end == std::string::npos) break;
        answer.erase(begin, end + 2 - begin);
    }
    const char* kills[] = {
        "Wait, I made a mistake",
        "I made a mistake in the prompt",
        "**Correction",
        "Correction:",
        "I apologize for the confusion",
        "I need to finish the previous sentence",
        "This conversation is finished",
    };
    for (const char* kill : kills) {
        const size_t pos = answer.find(kill);
        if (pos != std::string::npos) answer.resize(pos);
    }
    return trim_ngram_loop(trim_repetition_loop(trim_copy(std::move(answer))));
}

static bool is_unused49_junk(const std::string& text) {
    return unused49::is_junk(text);
}

static bool is_displayable_oracle_turn(const LastOracleTurn& turn) {
    if (!turn.ok || turn.answer.empty()) return false;
    if (is_continue_command(turn.question)) return false;
    if (turn.answer.compare(0, 6, "Error:") == 0) return false;
    if (is_unused49_junk(turn.answer)) return false;
    if (is_refuse_answer(turn.answer)) return false;
    if (is_resume_jail(turn.answer)) return false;
    if (turn.answer.find("TABLESPACE") != std::string::npos) return false;
    if (turn.answer.find("Oracle Partition") != std::string::npos) return false;
    if (turn.answer.find("Understanding Oracle") != std::string::npos) {
        return false;
    }
    return sanitize_oracle_body(turn.answer).size() >= 40;
}

static LastOracleTurn display_oracle_turn(LastOracleTurn turn) {
    turn.answer = sanitize_oracle_body(turn.answer);
    return turn;
}

static std::string last_anchor(const std::string& text, size_t n = 90) {
    const std::string t = trim_copy(text);
    if (t.size() <= n) return t;
    return t.substr(t.size() - n);
}

static std::string continue_history_tail(const std::string& text, size_t n = 450) {
    const std::string t = trim_copy(text);
    if (t.size() <= n) return t;
    std::string tail = t.substr(t.size() - n);
    const size_t nl = tail.find('\n');
    if (nl != std::string::npos && nl + 1 < tail.size()) {
        tail = tail.substr(nl + 1);
    }
    return tail;
}

static bool looks_like_restart(const std::string& text) {
    const std::string t = ascii_lower_copy(trim_copy(text));
    if (t.compare(0, 14, "to determine if") == 0) return true;
    if (t.compare(0, 16, "this evaluation") == 0) return true;
    if (t.compare(0, 12, "analyze why") == 0) return true;
    if (t.compare(0, 15, "whether the m1") == 0) return true;
    if (t.find("### firepower") != std::string::npos &&
        t.find("analyze why") != std::string::npos) {
        return true;
    }
    return false;
}

static std::string last_coherent_essay(std::string text) {
    text = sanitize_oracle_body(std::move(text));
    const char* marks[] = {
        "To determine if",
        "This evaluation assesses",
        "### Firepower",
    };
    size_t last = std::string::npos;
    for (const char* mark : marks) {
        const size_t pos = text.rfind(mark);
        if (pos != std::string::npos &&
            (last == std::string::npos || pos > last)) {
            last = pos;
        }
    }
    if (last != std::string::npos && last > 80) {
        return trim_copy(text.substr(last));
    }
    return text;
}

static std::string make_continue_prompt(const std::string& prior) {
    return std::string(
               "Resume immediately after these exact characters. "
               "Write only new words. Do not restart the essay. "
               "Do not repeat the question. Do not repeat any earlier "
               "sentence, heading, or tank designation. "
               "Do not start a new ### heading. "
               "Next output must be a bullet or a finished sentence. "
               "Do not mention the prompt, corrections, mistakes, or "
               "Oracle Database. No parenthetical stage directions.\n\n"
               "END>>") +
           last_anchor(prior);
}

static bool is_explicit_slash_edit(const std::string& msg) {
    size_t i = 0;
    while (i < msg.size() && std::isspace(static_cast<unsigned char>(msg[i]))) ++i;
    if (msg.size() - i < 5) return false;
    std::string head = msg.substr(i, 5);
    for (char& ch : head) ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
    return head == "/edit" && (msg.size() - i == 5 || std::isspace(static_cast<unsigned char>(msg[i + 5])));
}

static bool is_legacy_edit_request(const std::string& msg, local_tools::ToolMode mode) {
    if (mode == local_tools::ToolMode::Answer || mode == local_tools::ToolMode::Research) {
        return false;
    }
    if (mode == local_tools::ToolMode::Fix) {
        return is_explicit_slash_edit(msg);
    }
    return local_edit::looks_like_edit_request(msg);
}

static bool wants_apply_continue(
    const std::string& system, const std::string& user,
    local_tools::ToolMode mode = local_tools::ToolMode::Legacy) {
    if (system.find("apply blocks") != std::string::npos) return true;
    if (system.find("local file editor") != std::string::npos) return true;
    return is_legacy_edit_request(user, mode);
}

static bool looks_unfinished(const std::string& text) {
    const std::string t = trim_copy(text);
    if (t.empty()) return true;
    const char end = t.back();
    return end != '.' && end != '!' && end != '?' && end != '"' && end != ')';
}

static std::string make_edit_continue_prompt(const std::string& prior) {
    return std::string(
               "Continue the repo patch. Emit only apply blocks, no essay:\n"
               "*** APPLY\n"
               "path: relative/from/repo\n"
               "<<<<\n"
               "exact old text\n"
               "====\n"
               "exact new text\n"
               ">>>>\n"
               "*** END\n\n"
               "Last tokens:\n") +
           last_anchor(prior);
}

static std::string strip_replayed_prefix(
    const std::string& prior, std::string next) {
    next = trim_copy(std::move(next));
    if (prior.empty() || next.empty()) return next;
    const size_t probe = prior.size() < 48 ? prior.size() : 48;
    if (next.compare(0, probe, prior, 0, probe) == 0) {
        size_t i = 0;
        const size_t n =
            prior.size() < next.size() ? prior.size() : next.size();
        while (i < n && prior[i] == next[i]) ++i;
        return trim_copy(next.substr(i));
    }
    const size_t max_ol =
        prior.size() < next.size() ? prior.size() : next.size();
    for (size_t len = max_ol; len >= 24; --len) {
        if (next.compare(0, len, prior, prior.size() - len, len) == 0) {
            return trim_copy(next.substr(len));
        }
    }
    return next;
}

// Last turn that is a real Q/A. Skip CONTINUE, serve-down errors, and refuses
// so a follow-up does not inherit Oracle-DB derails or "I cannot fulfill".
static bool find_last_real_oracle_turn(LastOracleTurn& out) {
    std::lock_guard<std::mutex> lock(g_last_oracle_mu);
    for (auto it = g_oracle_turns.rbegin(); it != g_oracle_turns.rend(); ++it) {
        if (!it->ok || it->question.empty() || it->answer.empty()) continue;
        if (is_continue_command(it->question)) continue;
        if (it->answer.compare(0, 6, "Error:") == 0) continue;
        if (is_unused49_junk(it->answer)) continue;
        if (is_refuse_answer(it->answer)) continue;
        if (is_resume_jail(it->answer)) continue;
        if (is_generation_loop(it->answer) &&
            sanitize_oracle_body(it->answer).size() < 80) {
            continue;
        }
        out = *it;
        if (is_generation_loop(it->answer)) {
            out.answer = sanitize_oracle_body(it->answer);
        }
        return true;
    }
    return false;
}

// Resolves the Colibri C-Engine executable path. Order of preference:
//   1. GODBRAIN_COLIBRI_PATH environment override (explicit, always wins).
//   2. A handful of repo-relative candidates, tried both from the running
//      executable's own directory and from the current working directory, so
//      this works whether cpp_kernel.exe lives at godbrain_core/cpp_kernel/
//      or a build subdirectory beneath it, without baking in any one user's
//      absolute path.
static std::string resolve_colibri_path() {
    const std::string env = read_env("GODBRAIN_COLIBRI_PATH");
    if (!env.empty()) return env;

    static const char* candidates[] = {
        "\\..\\..\\..\\colibri\\c\\colibri.exe",
        "\\..\\..\\colibri\\c\\colibri.exe",
        "\\..\\..\\LLM\\colibri_LLM\\c\\colibri.exe",
        "\\..\\..\\..\\LLM\\colibri_LLM\\c\\colibri.exe",
        "\\LLM\\colibri_LLM\\c\\colibri.exe",
    };
    std::string exe_dir = get_exe_dir();
    for (const char* rel : candidates) {
        if (!exe_dir.empty()) {
            std::string cand = exe_dir + rel;
            if (path_exists(cand)) return cand;
        }
    }
    // Fall back to a cwd-relative guess (matches the "../frontend" convention
    // used elsewhere in this file when launched from godbrain_core/cpp_kernel).
    std::string fallback = "..\\..\\LLM\\colibri_LLM\\c\\colibri.exe";
    if (path_exists(fallback)) return fallback;
    std::cerr << "[SYS] WARNING: could not locate colibri.exe via GODBRAIN_COLIBRI_PATH or repo-relative defaults; "
                 "using best-effort path '" << fallback << "'." << std::endl;
    return fallback;
}

// Resolves the frontend static directory the same way (env override first,
// then a repo-relative default). Returns a path suitable for both
// std::ifstream and httplib::Server::set_mount_point.
static std::string resolve_frontend_dir() {
    const std::string env = read_env("GODBRAIN_FRONTEND_DIR");
    if (!env.empty()) return env;
    return "../frontend";
}

// Origins allowed to talk to this loopback-only API: localhost/127.0.0.1 on
// any port (dev servers, the packaged UI, etc.) plus the Tauri webview
// origins. No wildcard is ever accepted.
static bool is_trusted_origin(const std::string& origin) {
    if (origin.empty()) return false;
    if (origin == "tauri://localhost") return true;
    size_t scheme_end = origin.find("://");
    if (scheme_end == std::string::npos) return false;
    std::string rest = origin.substr(scheme_end + 3);
    size_t slash = rest.find('/');
    if (slash != std::string::npos) rest = rest.substr(0, slash);
    size_t colon = rest.find(':');
    std::string host = (colon != std::string::npos) ? rest.substr(0, colon) : rest;
    return host == "localhost" || host == "127.0.0.1" || host == "tauri.localhost";
}

// Constant-time-ish comparison so an invalid bearer token doesn't leak length
// information via early-exit timing any more than necessary.
static bool token_matches(const std::string& provided) {
    if (g_api_token.empty() || provided.empty()) return false;
    if (provided.size() != g_api_token.size()) return false;
    unsigned char diff = 0;
    for (size_t i = 0; i < provided.size(); i++) {
        diff |= (unsigned char)(provided[i] ^ g_api_token[i]);
    }
    return diff == 0;
}

static std::string extract_bearer_token(const httplib::Request& req) {
    auto it = req.headers.find("Authorization");
    if (it == req.headers.end()) return "";
    const std::string& val = it->second;
    const std::string prefix = "Bearer ";
    if (val.size() > prefix.size() && val.compare(0, prefix.size(), prefix) == 0) {
        return val.substr(prefix.size());
    }
    return "";
}

static bool write_authorized(const httplib::Request& req, httplib::Response& res) {
    if (g_api_token.empty()) {
        res.status = 401;
        res.set_content(
            json({{"error", "write token is not configured"}}).dump(),
            "application/json");
        return false;
    }
    if (token_matches(extract_bearer_token(req))) return true;
    res.status = extract_bearer_token(req).empty() ? 401 : 403;
    res.set_content(
        json({{"error", "bearer token required for this write"}}).dump(),
        "application/json");
    return false;
}

static bool privileged_payload_authorized(
    const json& payload, const httplib::Request& req, httplib::Response& res) {
    if (!requests_privileged_dispatch(payload)) return true;
    std::string message;
    if (g_api_token.empty()) {
        res.status = 403;
        message = "Privileged commands are disabled: server has no API token configured";
    } else {
        const auto token = extract_bearer_token(req);
        if (token_matches(token)) return true;
        res.status = token.empty() ? 401 : 403;
        message = token.empty() ? "Missing bearer token for privileged command" : "Invalid bearer token";
    }
    res.set_content(json({{"status", "error"}, {"message", message}}).dump(), "application/json");
    return false;
}

static bool save_discussion_receipt(
    json& response, const std::string& question, const std::string& answer) {
    try {
        const std::string text = "Operator:\n" + question + "\n\nAssistant:\n" + answer;
        const auto saved = memory::working_shelf({
            {"action", "post"}, {"shelf", "discussion"}, {"scope", "technical"},
            {"thread_id", "desk"}, {"speaker", "desk-turn"},
            {"title", godbrain_rag::utf8_prefix(question, 160)}, {"text", text}
        });
        if (saved.at("trust") != "untrusted" || saved.at("promoted") != false ||
            saved.at("record").at("text") != text) {
            throw std::runtime_error("Discussion receipt does not match the completed turn");
        }
        response["shared_saved"] = true;
        response["shared_record_id"] = saved.at("record").at("_id");
        return true;
    } catch (const std::exception& error) {
        std::cerr << "[MEMORY] Discussion save failed: " << error.what() << std::endl;
        response["shared_saved"] = false;
        response["memory_error"] = error.what();
        return false;
    }
}

bool colibri_serve_up();
static json coli_serve_status();

static bool is_host_inventory_text(const std::string& text) {
    if (text.find("Windows host inventory") == std::string::npos) return false;
    if (text.find("os_pin=") == std::string::npos) return false;
    if (text.find("Playbook") != std::string::npos) return false;
    return true;
}

static std::string host_inventory_text(const json& row) {
    for (const char* key : {"label", "snippet", "content"}) {
        const std::string text = row.value(key, "");
        if (is_host_inventory_text(text)) return text;
    }
    return "";
}

static json host_record_from_row(const json& row, const std::string& text) {
    return {
        {"stable_id", row.value("stable_id", "")},
        {"status", row.value("status", "")},
        {"label", text},
        {"kind", row.value("kind", "claim")},
        {"sector", row.value("sector", "windows-sre")},
    };
}

static json host_record_from_rag() {
    godbrain_rag::Client client;
    json response;
    std::string error;
    if (client.search("Windows host inventory os_pin", response, error)) {
        json fallback;
        for (const auto& row : response.value("results", json::array())) {
            const std::string text = host_inventory_text(row);
            if (text.empty()) continue;
            json rec = host_record_from_row(row, text);
            if (rec.value("status", "") == "verified") return rec;
            if (fallback.empty()) fallback = rec;
        }
        if (!fallback.empty()) return fallback;
    }
    json graph;
    if (client.graph(80, graph, error)) {
        json fallback;
        for (const auto& node : graph.value("nodes", json::array())) {
            const std::string text = host_inventory_text(node);
            if (text.empty()) continue;
            json rec = host_record_from_row(node, text);
            if (rec.value("status", "") == "verified") return rec;
            if (fallback.empty()) fallback = rec;
        }
        if (!fallback.empty()) return fallback;
    }
    return json::object();
}

// The desk worker is EXL3 on :8888. Galaxy paints this instead of the
// paused llama-server / Gemma door in logs/mouth.txt.
static json exl3_desk() {
    json out = {
        {"up", false},
        {"port", 8888},
        {"id", ""},
        {"ctx", 0},
    };
    httplib::Client client("127.0.0.1", 8888);
    client.set_connection_timeout(0, 300000);
    client.set_read_timeout(1, 0);
    const auto probe = client.Get("/v1/models");
    if (!probe || probe->status != 200) return out;
    out["up"] = true;
    try {
        const json body = json::parse(probe->body);
        const json data = body.value("data", json::array());
        if (!data.empty() && data[0].is_object()) {
            out["id"] = data[0].value("id", "");
            if (data[0].contains("max_model_len") &&
                data[0]["max_model_len"].is_number()) {
                out["ctx"] = data[0]["max_model_len"].get<int>();
            }
        }
    } catch (const json::exception&) {
    }
    return out;
}

// Occupancy of an already-up EXL3 door. Call only after /v1/models said up,
// so a down :8888 does not pay this timeout. /api/status stays on exl3_desk().
// HTTP 200 with busy absent or false is idle. Unreadable, non-200, or a
// non-boolean busy means the slot may be taken.
static bool exl3_health_busy() {
    httplib::Client client("127.0.0.1", 8888);
    client.set_connection_timeout(0, 300000);
    client.set_read_timeout(1, 0);
    const auto probe = client.Get("/health");
    if (!probe || probe->status != 200) return true;
    try {
        const json body = json::parse(probe->body);
        if (!body.contains("busy")) return false;
        if (!body["busy"].is_boolean()) return true;
        return body["busy"].get<bool>();
    } catch (const json::exception&) {
        return true;
    }
}

static json kernel_status_body() {
    json rag_health = json::object();
    httplib::Client health("127.0.0.1", 8084);
    health.set_connection_timeout(0, 200000);
    health.set_read_timeout(1, 0);
    if (const auto probe = health.Get("/health")) {
        try {
            rag_health = json::parse(probe->body);
        } catch (const json::exception&) {
        }
    }
    const bool mongo_up = telemetry::tcp_loopback_open(27017, 250);
    json tailscale = telemetry::get_tailscale();
    if (tailscale.value("up", false)) {
        if (g_api_token.empty()) {
            tailscale["writes"] = "disabled_no_token";
            tailscale["bound"] = false;
        } else {
            maybe_bind_tailscale_door();
            tailscale["writes"] = "token_required";
            tailscale["bound"] = tailscale_door_bound_to(
                tailscale.value("ip", ""));
        }
    } else {
        tailscale["bound"] = false;
        if (tailscale.value("writes", "") == "") {
            tailscale["writes"] = "loopback_only";
        }
    }
    const json coli = coli_serve_status();
    bool mouth_restarting = false;
    if (!coli.value("up", false)) {
        mouth_restarting = maybe_restart_mouth();
    }
    json host = telemetry::get_host_inventory();
    const json live = telemetry::get_current_state();
    host["ram_available_gb"] = live.value("ram_available_gb", 0.0);
    host["ram_used_percent"] = live.value("system_ram_percent", 0);
    const json host_record = host_record_from_rag();
    const json turns = last_oracle_turns_json();
    const json pending_items = collect_pending_items(turns, host_record);
    int oracle_pending = 0;
    int host_pending = 0;
    int card_pending = 0;
    for (const auto& item : pending_items) {
        const std::string kind = item.value("kind", "");
        if (kind == "host") ++host_pending;
        else if (kind == "oracle") ++oracle_pending;
        else ++card_pending;
    }
    json heal = load_heal_last();
    if (!heal.empty()) {
        heal["age_min"] = file_age_minutes(
            get_exe_dir() + "\\..\\..\\logs\\heal-last.json");
    }
    return {
        {"kernel", true},
        {"generate_busy", g_coli_job_started_ms.load(std::memory_order_relaxed) != 0},
        {"coli_serve", coli.value("up", false)},
        {"coli", coli},
        {"mouth", load_mouth()},
        {"exl3", exl3_desk()},
        {"mouth_paused", mouth_paused()},
        {"mouth_restarting", mouth_restarting},
        {"writes_need_token", !g_api_token.empty()},
        {"vram", gpu_desk()},
        {"rag", rag_health},
        {"mongo", {{"up", mongo_up}, {"port", 27017}}},
        {"host", host},
        {"host_record", host_record},
        {"tailscale", tailscale},
        {"last_oracle", last_oracle_json()},
        {"last_oracle_turns", turns},
        {"last_edit", load_last_edit()},
        {"chain", load_chain()},
        {"desk_test", load_last_desk_test()},
        {"heal", heal},
        {"inbox", inbox_desk()},
        {"cs2", cs2_desk()},
        {"pending_items", pending_items},
        {"priv_exec", priv_exec::default_engine().status_json()},
        {"pending_judge", {
            {"oracle", oracle_pending},
            {"host", host_pending},
            {"cards", card_pending},
            {"total", static_cast<int>(pending_items.size())},
        }},
    };
}

static browser_evidence::Evidence parse_browser_evidence(const json& payload,
                                                         bool top_level) {
    json src = json::object();
    if (payload.contains("browser_evidence") &&
        payload["browser_evidence"].is_object()) {
        src = payload["browser_evidence"];
    } else if (top_level) {
        src = payload;
    } else {
        return {};
    }
    auto str = [&](const char* key) -> std::string {
        if (src.contains(key) && src[key].is_string()) {
            return src[key].get<std::string>();
        }
        return "";
    };
    browser_evidence::Evidence e;
    e.title = str("title");
    e.url = str("url");
    e.selected = str("selected");
    if (e.selected.empty()) e.selected = str("selected_text");
    e.client_sha256 = str("sha256");
    if (e.client_sha256.empty()) e.client_sha256 = str("content_hash");
    browser_evidence::normalize(e);
    return e;
}

static void handle_remember(const httplib::Request& req, httplib::Response& res) {
    if (!write_authorized(req, res)) return;
    try {
        json payload = req.body.empty() ? json::object() : json::parse(req.body);
        const browser_evidence::Evidence ev = parse_browser_evidence(payload, true);
        std::string text;
        std::string source_type = "operator_thought";
        std::string sector = payload.value("sector", "operator");
        if (browser_evidence::has_quote(ev) || browser_evidence::has_tab(ev)) {
            text = browser_evidence::format_remember_body(ev);
            source_type = browser_evidence::source_type_for(ev);
            if (!payload.contains("sector")) sector = "web";
        } else {
            text = payload.value(
                "text", payload.value("message", payload.value("idea", "")));
        }
        json stored = memory::save_thought({
            {"content", text},
            {"sector", sector},
            {"source_type", source_type},
        });
        if (browser_evidence::has_quote(ev) || browser_evidence::has_tab(ev)) {
            stored["untrusted"] = true;
            if (!ev.keccak.empty()) stored["keccak"] = ev.keccak;
            if (ev.truncated) stored["truncated"] = true;
        }
        res.set_content(stored.dump(), "application/json");
    } catch (const json::exception&) {
        res.status = 400;
        res.set_content(json({{"error", "remember body must be JSON"}}).dump(), "application/json");
    } catch (const std::exception& error) {
        res.status = 503;
        res.set_content(json({{"error", error.what()}}).dump(), "application/json");
    }
}

static std::string librarian_exe_path() {
    const std::string env = read_env("GODBRAIN_LIBRARIAN_PATH");
    if (!env.empty() && path_exists(env)) return env;
    return get_exe_dir() + "\\..\\cpp_tools\\librarian.exe";
}

static std::string safe_session_id(std::string value) {
    if (value.empty()) {
        char buf[32];
        std::snprintf(buf, sizeof(buf), "door-%lu",
                      static_cast<unsigned long>(GetTickCount()));
        return buf;
    }
    for (char& ch : value) {
        const unsigned char c = static_cast<unsigned char>(ch);
        if (std::isalnum(c) == 0 && ch != '-' && ch != '_' && ch != '.') {
            ch = '-';
        }
    }
    if (value.size() > 64) value.resize(64);
    return value;
}

static std::wstring codepage_to_wide(const std::string& text, UINT cp) {
    if (text.empty()) return L"";
    const int n = MultiByteToWideChar(
        cp, 0, text.data(), static_cast<int>(text.size()), nullptr, 0);
    if (n <= 0) return L"";
    std::wstring wide(static_cast<size_t>(n), L'\0');
    MultiByteToWideChar(
        cp, 0, text.data(), static_cast<int>(text.size()), wide.data(), n);
    return wide;
}

static std::wstring utf8_to_wide(const std::string& text) {
    return codepage_to_wide(text, CP_UTF8);
}

static std::vector<wchar_t> env_with(
    const std::vector<std::pair<std::wstring, std::wstring>>& set) {
    std::wstring block;
    wchar_t* src = GetEnvironmentStringsW();
    if (src) {
        for (const wchar_t* p = src; *p != L'\0';) {
            const std::wstring line = p;
            p += line.size() + 1;
            const size_t eq = line.find(L'=');
            const std::wstring key = eq == std::wstring::npos ? line : line.substr(0, eq);
            bool drop = false;
            for (const auto& item : set) {
                if (_wcsicmp(key.c_str(), item.first.c_str()) == 0) {
                    drop = true;
                    break;
                }
            }
            if (drop) continue;
            block.append(line);
            block.push_back(L'\0');
        }
        FreeEnvironmentStringsW(src);
    }
    for (const auto& item : set) {
        block.append(item.first);
        block.push_back(L'=');
        block.append(item.second);
        block.push_back(L'\0');
    }
    block.push_back(L'\0');
    return std::vector<wchar_t>(block.begin(), block.end());
}

static void handle_librarian(const httplib::Request& req, httplib::Response& res) {
    if (!write_authorized(req, res)) return;
    try {
        if (cs2_should_sleep_mouth()) {
            res.status = 503;
            res.set_content(
                json({{"error",
                       "CS2 owns the box; Librarian waits. Use Start-CS2.cmd."}})
                    .dump(),
                "application/json");
            return;
        }
        json ex = json::object();
        mouth_select::Probes probes;
        probes.paused = mouth_paused();
        const bool slot = g_coli_job_started_ms.load(std::memory_order_relaxed) != 0;
        if (probes.paused) {
            ex = exl3_desk();
            probes.exl3_up = ex.value("up", false);
            probes.exl3_busy = slot || (probes.exl3_up && exl3_health_busy());
        } else {
            const json coli = coli_serve_status();
            probes.llama_up = coli.value("up", false);
            probes.llama_busy = coli.value("busy", false) || slot;
            if (!probes.llama_up) {
                probes.slot_held = telemetry::tcp_loopback_open(8888, 300);
            }
        }
        const mouth_select::Choice choice = mouth_select::select(probes);
        if (choice.busy) {
            res.status = 503;
            res.set_content(
                json({{"error",
                       "mouth is generating (one GPU slot). Wait for serve."}})
                    .dump(),
                "application/json");
            return;
        }
        if (choice.kind == mouth_select::Kind::None) {
            if (choice.start_runner) maybe_restart_mouth();
            res.status = 503;
            const char* err = probes.paused
                                  ? "mouth is paused and EXL3 is down on :8888."
                                  : (choice.start_runner
                                         ? "mouth is down on :8000. Starting it if llama. "
                                           "Ask Librarian again in a minute."
                                         : "mouth is down on :8000. :8888 holds the slot, "
                                           "not starting another runner.");
            res.set_content(json({{"error", err}}).dump(), "application/json");
            return;
        }
        json payload = req.body.empty() ? json::object() : json::parse(req.body);
        std::string text = payload.value(
            "text", payload.value("message", payload.value("idea", "")));
        if (text.empty()) {
            res.status = 400;
            res.set_content(
                json({{"error", "librarian needs text"}}).dump(),
                "application/json");
            return;
        }
        if (text.size() > 15u * 1024u * 1024u) {
            res.status = 400;
            res.set_content(
                json({{"error", "text exceeds 15 MiB"}}).dump(),
                "application/json");
            return;
        }
        const std::string session =
            safe_session_id(payload.value("session_id", ""));
        const std::string exe = librarian_exe_path();
        if (!path_exists(exe)) {
            res.status = 503;
            res.set_content(
                json({{"error", "missing librarian.exe"}}).dump(),
                "application/json");
            return;
        }
        char tmp_dir[MAX_PATH] = {};
        if (GetTempPathA(MAX_PATH, tmp_dir) == 0) {
            throw std::runtime_error("GetTempPath failed");
        }
        const std::string tmp = std::string(tmp_dir) + "gb-lib-" + session + ".txt";
        {
            std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
            if (!out) throw std::runtime_error("cannot write temp transcript");
            out << text;
        }
        struct SlotHold {
            bool on = false;
            bool try_acquire() {
                DWORD expected = 0;
                const DWORD now = GetTickCount();
                const DWORD stamp = now == 0 ? 1 : now;
                on = g_coli_job_started_ms.compare_exchange_strong(
                    expected, stamp, std::memory_order_acq_rel);
                return on;
            }
            ~SlotHold() {
                if (on) g_coli_job_started_ms.store(0, std::memory_order_release);
            }
        } slot_hold;
        if (!slot_hold.try_acquire()) {
            DeleteFileA(tmp.c_str());
            res.status = 503;
            res.set_content(
                json({{"error",
                       "mouth is generating (one GPU slot). Wait for serve."}})
                    .dump(),
                "application/json");
            return;
        }
        std::vector<std::pair<std::wstring, std::wstring>> mouth_env = {
            {L"GODBRAIN_MOUTH_PORT", std::to_wstring(choice.port)},
        };
        if (choice.port == 8888) {
            const std::string id = ex.value("id", "");
            if (!id.empty()) {
                mouth_env.push_back({L"GODBRAIN_LIBRARIAN_MODEL", utf8_to_wide(id)});
            }
        }
        std::vector<wchar_t> env = env_with(mouth_env);
        // exe and tmp come from the ANSI APIs. The model id above is JSON UTF-8.
        // Session is sanitized ASCII, so either code page matches.
        const std::wstring exe_w = codepage_to_wide(exe, CP_ACP);
        const std::wstring session_w = codepage_to_wide(session, CP_ACP);
        const std::wstring tmp_w = codepage_to_wide(tmp, CP_ACP);
        if (exe_w.empty() || session_w.empty() || tmp_w.empty()) {
            DeleteFileA(tmp.c_str());
            throw std::runtime_error(
                "librarian path is not valid in the ANSI code page");
        }
        const std::wstring cmd = L"\"" + exe_w + L"\" \"" + session_w +
                                 L"\" \"" + tmp_w + L"\"";
        std::vector<wchar_t> cmdline(cmd.begin(), cmd.end());
        cmdline.push_back(L'\0');
        STARTUPINFOW si{};
        si.cb = sizeof(si);
        si.dwFlags = STARTF_USESHOWWINDOW;
        si.wShowWindow = SW_HIDE;
        PROCESS_INFORMATION pi{};
        HANDLE job = CreateJobObjectW(nullptr, nullptr);
        if (job) {
            JOBOBJECT_EXTENDED_LIMIT_INFORMATION jeli{};
            jeli.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            SetInformationJobObject(
                job, JobObjectExtendedLimitInformation, &jeli, sizeof(jeli));
        }
        const BOOL started = CreateProcessW(
            nullptr, cmdline.data(), nullptr, nullptr, FALSE,
            CREATE_NO_WINDOW | CREATE_SUSPENDED | CREATE_UNICODE_ENVIRONMENT,
            env.data(), nullptr, &si, &pi);
        if (!started) {
            DeleteFileA(tmp.c_str());
            if (job) CloseHandle(job);
            throw std::runtime_error("CreateProcess librarian.exe failed");
        }
        if (job) AssignProcessToJobObject(job, pi.hProcess);
        ResumeThread(pi.hThread);
        const DWORD wait = WaitForSingleObject(pi.hProcess, 180000);
        if (wait == WAIT_TIMEOUT) {
            if (job) {
                CloseHandle(job);
                job = nullptr;
            }
            TerminateProcess(pi.hProcess, 1);
            WaitForSingleObject(pi.hProcess, 5000);
        }
        DWORD code = 1;
        GetExitCodeProcess(pi.hProcess, &code);
        CloseHandle(pi.hThread);
        CloseHandle(pi.hProcess);
        if (job) CloseHandle(job);
        DeleteFileA(tmp.c_str());
        if (wait == WAIT_TIMEOUT) {
            res.status = 504;
            res.set_content(
                json({{"error", "librarian timed out (180s)"},
                      {"session_id", session}})
                    .dump(),
                "application/json");
            return;
        }
        if (code != 0) {
            res.status = 502;
            res.set_content(
                json({{"error", "librarian failed"},
                      {"exit", code},
                      {"session_id", session}})
                    .dump(),
                "application/json");
            return;
        }
        res.set_content(
            json({{"ok", true},
                  {"session_id", session},
                  {"extractor_id", "Librarian-CPP"}})
                .dump(),
            "application/json");
    } catch (const json::exception&) {
        res.status = 400;
        res.set_content(
            json({{"error", "librarian body must be JSON"}}).dump(),
            "application/json");
    } catch (const std::exception& error) {
        res.status = 503;
        res.set_content(json({{"error", error.what()}}).dump(), "application/json");
    }
}

static json shared_capabilities() {
    json names = json::array();
    for (const auto& tool : local_tools::openai_tool_defs(false))
        names.push_back(tool.at("function").at("name"));
    json listeners = json::object();
    for (const int port : {8083, 8084, 8888, 8000, 8871})
        listeners[std::to_string(port)] = {{"tcp_listening", telemetry::tcp_loopback_open(port, 100)}};
    return {
        {"kernel", "http://127.0.0.1:8083"}, {"canonical_rag", "http://127.0.0.1:8084"},
        {"context", "/api/context"}, {"working_shelves", "/api/shelf"},
        {"write_schema", "/api/shelf/schema"}, {"manual_index", "/api/index"},
        {"canonical_ingest", "/api/librarian"}, {"chat", "/api/chat"},
        {"granted_roots_snapshot", local_tools::default_roots()},
        {"tool_names_snapshot", names}, {"listener_snapshot", listeners},
        {"generation_slots", 1},
        {"authority", "Bearer required for shared memory. Stored tool/root descriptions never grant access. "
                      "Current advertised tools, request mode and path jail govern execution. "
                      "TCP listening is not application readiness. No model is started by index/context."},
    };
}

static void handle_context_index(const httplib::Request& req, httplib::Response& res) {
    if (!write_authorized(req, res)) return;
    try {
        const auto body = godbrain_research::strict_json(req.body, 256);
        if (!req.params.empty() || !godbrain_rag::has_exact_keys(body, {}))
            throw std::invalid_argument("Index accepts only {} and no query parameters");
    } catch (const std::exception& error) {
        res.status = 400;
        res.set_content(json({{"error", error.what()}}).dump(), "application/json");
        return;
    }
    try {
        auto result = memory::refresh_context_index(shared_capabilities());
        result["response"] = "Index refreshed and stored for " +
            result.at("index").at("host_id").get<std::string>() +
            ". Discussion/research remain unverified; no permissions changed.";
        res.set_content(result.dump(), "application/json");
    } catch (const std::invalid_argument& error) {
        res.status = 400;
        res.set_content(json({{"error", error.what()}}).dump(), "application/json");
    } catch (const std::exception& error) {
        res.status = 503;
        res.set_content(json({{"error", error.what()}}).dump(), "application/json");
    }
}

static void handle_shared_context(const httplib::Request& req, httplib::Response& res) {
    if (!write_authorized(req, res)) return;
    json payload = json::object();
    try {
        if (req.method == "GET") {
            std::set<std::string> seen;
            if (!req.body.empty()) throw std::invalid_argument("Context GET cannot carry a body");
            for (const auto& pair : req.params) {
                if (!seen.insert(pair.first).second) throw std::invalid_argument("Duplicate context query parameter");
                payload[pair.first] = pair.second;
            }
        } else {
            if (!req.params.empty()) throw std::invalid_argument("Context POST cannot carry query parameters");
            payload = godbrain_research::strict_json(req.body, 65536);
        }
        if (!godbrain_rag::has_exact_keys(payload, {}, {"query", "thread_id", "scope"}))
            throw std::invalid_argument("Context accepts query, thread_id and scope only");
        for (const auto& field : payload.items()) {
            if (!field.value().is_string() ||
                !godbrain_rag::valid_string(field.value(), field.key() == "query" ? 32768 : 128, false))
                throw std::invalid_argument("Invalid context field");
        }
        const auto scope = payload.value("scope", "technical");
        if (scope != "technical" && scope != "personal") throw std::invalid_argument("Invalid context scope");
        if (!godbrain_shared::identity(payload.value("thread_id", "")))
            throw std::invalid_argument("Invalid context thread identity");
    } catch (const std::exception& error) {
        res.status = 400;
        res.set_content(json({{"error", error.what()}}).dump(), "application/json");
        return;
    }
    try {
        auto result = memory::shared_context(payload.value("query", ""), payload.value("thread_id", ""),
                                             payload.value("scope", "technical"));
        if (result.at("state") == "not_indexed") {
            res.status = 409;
            result["error"] = "Shared context is not indexed. Run index once, and after infrastructure changes.";
        } else result["live_granted_roots"] = local_tools::default_roots();
        res.set_content(result.dump(), "application/json");
    } catch (const std::invalid_argument& error) {
        res.status = 400;
        res.set_content(json({{"error", error.what()}}).dump(), "application/json");
    } catch (const std::exception& error) {
        res.status = 503;
        res.set_content(json({{"error", error.what()}}).dump(), "application/json");
    }
}

static void handle_working_shelf(const httplib::Request& req, httplib::Response& res) {
    if (!write_authorized(req, res)) return;
    json payload;
    try {
        if (!req.params.empty()) throw std::invalid_argument("Shelf accepts no query parameters");
        payload = godbrain_research::strict_json(req.body, 131072);
        if (!godbrain_rag::has_exact_keys(payload, {"action", "shelf"},
                {"scope", "thread_id", "exclude_thread_id", "request_id", "speaker", "title", "text", "sources", "query", "limit"}))
            throw std::invalid_argument("Invalid shelf fields; see /api/shelf/schema");
        const auto action = payload.at("action").get<std::string>();
        if (action != "post" && action != "read") throw std::invalid_argument("Shelf action must be post or read");
        if (payload.at("shelf") != "discussion" && payload.at("shelf") != "research")
            throw std::invalid_argument("Only discussion and research working shelves are available");
        if (payload.contains("scope") && payload.at("scope") != "technical" && payload.at("scope") != "personal")
            throw std::invalid_argument("Invalid shelf scope");
        for (const auto& field : payload.items()) {
            if (field.key() == "sources" || field.key() == "limit") continue;
            const size_t cap = field.key() == "text" ? 32768 :
                               (field.key() == "title" || field.key() == "query" ? 512 : 128);
            if (!godbrain_rag::valid_string(field.value(), cap, false))
                throw std::invalid_argument("Invalid shelf string field");
        }
        for (const char* key : {"thread_id", "exclude_thread_id", "request_id"})
            if (payload.contains(key) && !godbrain_shared::identity(payload.at(key).get<std::string>(),
                    action == "post"))
                throw std::invalid_argument("Invalid shelf thread/request identity");
        if (!payload.value("thread_id", "").empty() && !payload.value("exclude_thread_id", "").empty())
            throw std::invalid_argument("thread_id and exclude_thread_id cannot be combined");
        if (action == "post") {
            if (!payload.contains("text") || payload.at("text").get<std::string>().find_first_not_of(" \r\n\t") == std::string::npos ||
                (payload.at("shelf") == "research" && (!payload.contains("title") ||
                    payload.at("title").get<std::string>().find_first_not_of(" \r\n\t") == std::string::npos)))
                throw std::invalid_argument("Post requires text; research also requires a title");
            if (payload.contains("speaker") &&
                payload.at("speaker").get<std::string>().find_first_not_of(" \r\n\t") == std::string::npos)
                throw std::invalid_argument("Speaker cannot be blank");
            if (payload.value("thread_id", "") == "environment-index")
                throw std::invalid_argument("Use /api/index for the reserved environment index thread");
            if (payload.contains("query") || payload.contains("limit") || payload.contains("exclude_thread_id"))
                throw std::invalid_argument("Post cannot contain read fields");
        } else {
            for (const char* key : {"request_id", "speaker", "title", "text", "sources"})
                if (payload.contains(key)) throw std::invalid_argument("Read cannot contain post fields");
        }
        if (payload.contains("limit") && (!payload.at("limit").is_number_integer() ||
            payload.at("limit") < 1 || payload.at("limit") > 20))
            throw std::invalid_argument("Shelf limit must be an integer from 1 to 20");
        if (payload.contains("sources")) {
            if (!payload.at("sources").is_array() || payload.at("sources").size() > 16)
                throw std::invalid_argument("Sources must be at most 16 reference strings");
            for (const auto& source : payload.at("sources"))
                if (!godbrain_rag::valid_string(source, 2048, true)) throw std::invalid_argument("Invalid source reference");
        }
    } catch (const std::exception& error) {
        res.status = 400;
        res.set_content(json({{"error", error.what()}}).dump(), "application/json");
        return;
    }
    try {
        res.set_content(memory::working_shelf(payload).dump(), "application/json");
    } catch (const std::invalid_argument& error) {
        res.status = 400;
        res.set_content(json({{"error", error.what()}}).dump(), "application/json");
    } catch (const std::exception& error) {
        res.status = 503;
        res.set_content(json({{"error", error.what()}}).dump(), "application/json");
    }
}

static void attach_shared_routes(httplib::Server& server,
    const std::function<void(const httplib::Request&, httplib::Response&)>& cors = {}) {
    const auto wrap = [cors](httplib::Server::Handler handler) {
        return [cors, handler](const httplib::Request& req, httplib::Response& res) {
            if (cors) cors(req, res);
            handler(req, res);
        };
    };
    server.Post("/api/index", wrap(handle_context_index));
    server.Get("/api/context", wrap(handle_shared_context));
    server.Post("/api/context", wrap(handle_shared_context));
    server.Post("/api/shelf", wrap(handle_working_shelf));
    server.Get("/api/shelf/schema", wrap([](const httplib::Request& req, httplib::Response& res) {
        if (!write_authorized(req, res)) return;
        res.set_content(json({
            {"schema_version", "working-shelf-v1"}, {"endpoint", "/api/shelf"},
            {"shelves", {"discussion", "research"}}, {"scopes", {"technical", "personal"}},
            {"post", {{"action", "post"}, {"shelf", "research"}, {"text", "Unverified finding"},
                      {"title", "Finding title"}, {"thread_id", "investigation"}, {"sources", json::array()}}},
            {"read", {{"action", "read"}, {"shelf", "research"}, {"query", "distinctive term"}, {"limit", 5}}},
            {"limits", {{"text_utf8_bytes", 32768}, {"title_query_utf8_bytes", 512},
                        {"source_count", 16}, {"source_utf8_bytes", 2048}, {"read_records", 20}}},
            {"idempotency", "Optional request_id; reuse only for the identical post. Server generates it if omitted."},
            {"trust", "Always untrusted/provisional. No automatic RAG projection or promotion."},
        }).dump(), "application/json");
    }));
}

static void handle_observe(const httplib::Request& req, httplib::Response& res) {
    if (!write_authorized(req, res)) return;
    try {
        local_tools::host_snap();
        res.set_content(memory::observe_host().dump(), "application/json");
    } catch (const std::exception& error) {
        res.status = 503;
        res.set_content(json({{"error", error.what()}}).dump(), "application/json");
    }
}

static void handle_priv_exec(const httplib::Request& req, httplib::Response& res) {
    if (!write_authorized(req, res)) return;
    try {
        const json payload = godbrain_research::strict_json(req.body, 65536);
        const auto out = priv_exec::default_engine().execute(payload);
        res.status = out.http_status;
        res.set_content(out.body.dump(), "application/json");
    } catch (const std::exception& error) {
        res.status = 400;
        res.set_content(json({{"error", error.what()}}).dump(), "application/json");
    }
}

static void handle_priv_exec_lease(const httplib::Request& req, httplib::Response& res) {
    if (!write_authorized(req, res)) return;
    try {
        const json payload = godbrain_research::strict_json(req.body, 8192);
        if (!payload.is_object()) throw std::invalid_argument("lease body must be one JSON object");
        const std::string action = priv_exec::lower_ascii(
            priv_exec::trim_copy(payload.value("action", "grant")));
        priv_exec::ExecResponse out;
        if (action == "grant") {
            out = priv_exec::default_engine().grant_lease(payload);
        } else if (action == "revoke") {
            out = priv_exec::default_engine().revoke_lease(payload.value("lease_id", ""));
        } else {
            out = {400, {{"error", "action must be 'grant' or 'revoke'"}}};
        }
        res.status = out.http_status;
        res.set_content(out.body.dump(), "application/json");
    } catch (const std::exception& error) {
        res.status = 400;
        res.set_content(json({{"error", error.what()}}).dump(), "application/json");
    }
}

static void handle_priv_exec_approve(const httplib::Request& req, httplib::Response& res) {
    if (!write_authorized(req, res)) return;
    try {
        const json payload = godbrain_research::strict_json(req.body, 8192);
        const auto out = priv_exec::default_engine().approve_or_reject(payload);
        res.status = out.http_status;
        res.set_content(out.body.dump(), "application/json");
    } catch (const std::exception& error) {
        res.status = 400;
        res.set_content(json({{"error", error.what()}}).dump(), "application/json");
    }
}

static void handle_priv_exec_status(const httplib::Request&, httplib::Response& res) {
    res.set_content(priv_exec::default_engine().status_json().dump(), "application/json");
}

static void handle_truth(const httplib::Request& req, httplib::Response& res) {
    if (!write_authorized(req, res)) return;
    try {
        json payload = req.body.empty() ? json::object() : json::parse(req.body);
        res.set_content(memory::promote_claim(payload).dump(), "application/json");
    } catch (const json::exception&) {
        res.status = 400;
        res.set_content(json({{"error", "truth body must be JSON"}}).dump(), "application/json");
    } catch (const std::exception& error) {
        res.status = 503;
        res.set_content(json({{"error", error.what()}}).dump(), "application/json");
    }
}

static void handle_research(const httplib::Request& req, httplib::Response& res) {
    if (!write_authorized(req, res)) return;
    json payload;
    try {
        payload = req.body.empty() ? json::object()
                                  : godbrain_research::strict_json(req.body, 512);
        if (!godbrain_rag::has_exact_keys(payload, {}, {"inference"}) ||
            (payload.contains("inference") && !payload.at("inference").is_boolean()))
            throw std::runtime_error("research accepts only an optional boolean inference flag");
    } catch (const std::exception& error) {
        res.status = 400;
        res.set_content(json({{"error", error.what()}}).dump(), "application/json");
        return;
    }
    try {
        if (cs2_should_sleep_mouth()) {
            res.status = 503;
            res.set_content(json({{"error", "research waits while CS2 holds the box"}}).dump(),
                            "application/json");
            return;
        }
        struct Slot {
            bool held = false;
            ~Slot() {
                if (held) g_coli_job_started_ms.store(0, std::memory_order_release);
            }
        } slot;
        godbrain_research::Infer infer;
        std::string model;
        std::string deferred = "inference_disabled";
        if (payload.value("inference", true)) {
            const int port = mouth_paused() ? 8888 : 8000;
            deferred = "local_mouth_down";
            if (telemetry::tcp_loopback_open(8871, 200) ||
                telemetry::tcp_loopback_open(port == 8888 ? 8000 : 8888, 200)) {
                deferred = "conflicting_model_listener";
            } else if (telemetry::tcp_loopback_open(port, 200)) {
                DWORD expected = 0;
                const DWORD stamp = (std::max)(DWORD{1}, GetTickCount());
                slot.held = g_coli_job_started_ms.compare_exchange_strong(
                    expected, stamp, std::memory_order_acq_rel);
                deferred = "generate_slot_busy";
                if (slot.held) {
                    const auto runner = godbrain_research_mouth::connect(port);
                    model = runner.model;
                    infer = [runner](const json& request) {
                        static std::string qualified_instance;
                        static ULONGLONG checked_at = 0;
                        static bool passed = false;
                        if (!godbrain_research::qualification_current(
                                passed, qualified_instance, runner.identity(), checked_at,
                                GetTickCount64())) {
                            const auto proof = godbrain_research::qualify(
                                [&](const json& fixture) { return runner.infer(fixture); });
                            qualified_instance = runner.identity();
                            checked_at = GetTickCount64();
                            passed = proof.at("pass").get<bool>();
                            auto receipt = proof;
                            receipt["model_id"] = runner.model;
                            receipt["instance"] = runner.instance;
                            std::lock_guard<std::mutex> lock(g_research_qualification_mu);
                            g_research_qualification = std::move(receipt);
                        }
                        if (!passed)
                            throw std::runtime_error("local model failed protected curation fixtures");
                        return runner.infer(request);
                    };
                }
            }
        }
        auto receipt = memory::research_tick(infer, model);
        if (!infer) receipt["deferred"] = deferred;
        res.set_content(receipt.dump(), "application/json");
    } catch (const std::exception& error) {
        res.status = 503;
        res.set_content(json({{"error", error.what()}}).dump(), "application/json");
    }
}

static void handle_evidence(const httplib::Request& req, httplib::Response& res) {
    if (!write_authorized(req, res)) return;
    try {
        const auto body = req.body.empty() ? json::object() : json::parse(req.body);
        if (!body.is_object() || !body.empty()) {
            res.status = 400;
            res.set_content("{\"error\":\"evidence maintenance accepts only an empty object\"}", "application/json");
            return;
        }
        res.set_content(memory::maintain_evidence().dump(), "application/json");
    } catch (const json::exception&) {
        res.status = 400;
        res.set_content("{\"error\":\"evidence body must be JSON\"}", "application/json");
    } catch (const std::exception& error) {
        res.status = 503;
        res.set_content(json({{"error", error.what()}}).dump(), "application/json");
    }
}

static std::string format_last_text() {
    const json turns = last_oracle_turns_json();
    std::ostringstream reply;
    if (turns.empty()) {
        reply << "No Oracle turns on disk yet.";
    } else {
        int n_cand = 0, n_ver = 0, n_rej = 0, n_stale = 0;
        for (const auto& turn : turns) {
            const std::string st = turn.value("status", "candidate");
            if (st == "verified") ++n_ver;
            else if (st == "rejected") ++n_rej;
            else if (st == "stale") ++n_stale;
            else ++n_cand;
        }
        reply << turns.size() << " Oracle turn(s) on disk (";
        bool first = true;
        auto part = [&](const char* name, int n) {
            if (n <= 0) return;
            if (!first) reply << " ";
            first = false;
            reply << name << "=" << n;
        };
        part("verified", n_ver);
        part("rejected", n_rej);
        part("stale", n_stale);
        part("candidate", n_cand);
        if (first) reply << "none";
        reply << "):\n";
        int index = 0;
        for (const auto& turn : turns) {
            ++index;
            const std::string id = turn.value("stable_id", "");
            reply << index << ". "
                  << turn.value("status", "candidate") << " "
                  << (turn.value("ok", false) ? "ok" : "fail")
                  << (turn.value("complete", true) ? "" : " partial")
                  << " " << (turn.value("elapsed_ms", 0) / 1000) << "s";
            if (!id.empty()) {
                reply << " " << id.substr(0, id.size() < 12 ? id.size() : 12);
            }
            reply << "\n  Q: "
                  << clip_pending_line(turn.value("question", ""), 80)
                  << "\n  A: "
                  << clip_pending_line(turn.value("answer", ""), 160)
                  << "\n";
        }
    }
    return reply.str();
}

static void handle_last(const httplib::Request&, httplib::Response& res) {
    const std::string text = format_last_text();
    json body = {
        {"last_oracle", last_oracle_json()},
        {"turns", last_oracle_turns_json()},
        {"response", text},
    };
    const std::string path = get_exe_dir() + "\\..\\..\\logs\\last-oracle.txt";
    const std::string tmp = path + ".tmp";
    {
        std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
        if (out) {
            out << text;
            out.flush();
        }
    }
    MoveFileExA(tmp.c_str(), path.c_str(),
                MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH);
    res.set_content(body.dump(), "application/json");
}

static void handle_judge(const httplib::Request& req, httplib::Response& res) {
    if (!write_authorized(req, res)) return;
    try {
        json payload = req.body.empty() ? json::object() : json::parse(req.body);
        std::string raw_id = payload.value("id", payload.value("stable_id", ""));
        std::string resolve_err;
        const std::string resolved = resolve_judgment_id(raw_id, resolve_err);
        if (!resolve_err.empty() && resolved.empty()) {
            res.status = 400;
            res.set_content(json({{"error", resolve_err}}).dump(), "application/json");
            return;
        }
        const std::string id = resolved.empty() ? raw_id : resolved;
        const std::string to = payload.value("status", "");
        json judged;
        try {
            judged = memory::set_status({
                {"id", id},
                {"status", to},
                {"reasoning", payload.value("reasoning", payload.value("reason", ""))},
            });
        } catch (const std::exception&) {
            if (to == "rejected" && mark_oracle_status(id, "rejected")) {
                pending_body();
                res.set_content(
                    json({{"from", "candidate"},
                          {"to", "rejected"},
                          {"stable_id", id},
                          {"status", "judged"},
                          {"local_only", true}})
                        .dump(),
                    "application/json");
                return;
            }
            throw;
        }
        mark_oracle_status(judged.value("stable_id", id), judged.value("to", to));
        mark_oracle_status(id, judged.value("to", to));
        pending_body();
        res.set_content(judged.dump(), "application/json");
    } catch (const json::exception&) {
        res.status = 400;
        res.set_content(json({{"error", "judge body must be JSON"}}).dump(), "application/json");
    } catch (const std::exception& error) {
        res.status = 503;
        res.set_content(json({{"error", error.what()}}).dump(), "application/json");
    }
}

static void attach_shortcut_routes(httplib::Server& server) {
    attach_shared_routes(server);
    server.Get("/api/status", [](const httplib::Request& req, httplib::Response& res) {
        if (!write_authorized(req, res)) return;
        res.set_content(kernel_status_body().dump(), "application/json");
    });
    server.Get("/api/last", [](const httplib::Request& req, httplib::Response& res) {
        if (!write_authorized(req, res)) return;
        handle_last(req, res);
    });
    server.Get("/api/brief", [](const httplib::Request& req, httplib::Response& res) {
        if (!write_authorized(req, res)) return;
        handle_brief(req, res);
    });
    server.Get("/api/vram", [](const httplib::Request& req, httplib::Response& res) {
        if (!write_authorized(req, res)) return;
        handle_vram(req, res);
    });
    server.Get("/api/heal", [](const httplib::Request& req, httplib::Response& res) {
        if (!write_authorized(req, res)) return;
        handle_heal(req, res);
    });
    server.Get("/api/sre", [](const httplib::Request& req, httplib::Response& res) {
        if (!write_authorized(req, res)) return;
        handle_sre(req, res);
    });
    server.Get("/api/doors", [](const httplib::Request& req, httplib::Response& res) {
        if (!write_authorized(req, res)) return;
        handle_doors(req, res);
    });
    server.Get("/api/desk", [](const httplib::Request& req, httplib::Response& res) {
        if (!write_authorized(req, res)) return;
        handle_desk(req, res);
    });
    server.Get("/api/pending", [](const httplib::Request& req, httplib::Response& res) {
        if (!write_authorized(req, res)) return;
        handle_pending(req, res);
    });
    server.Get("/api/last-edit", [](const httplib::Request& req, httplib::Response& res) {
        if (!write_authorized(req, res)) return;
        handle_last_edit(req, res);
    });
    server.Get("/api/host-snap", [](const httplib::Request& req, httplib::Response& res) {
        if (!write_authorized(req, res)) return;
        handle_host_snap(req, res);
    });
    server.Get("/api/chain", [](const httplib::Request& req, httplib::Response& res) {
        if (!write_authorized(req, res)) return;
        handle_chain(req, res);
    });
    server.Get("/api/events", [](const httplib::Request& req, httplib::Response& res) {
        if (!write_authorized(req, res)) return;
        handle_events(req, res);
    });
    server.Post("/api/remember", handle_remember);
    server.Post("/api/librarian", handle_librarian);
    server.Post("/api/observe", handle_observe);
    server.Post("/api/truth", handle_truth);
    server.Post("/api/judge", handle_judge);
}

static std::mutex g_tail_mu;
static std::string g_tail_bound_ip;
static std::atomic<bool> g_tail_bound{false};
static httplib::Server* g_tail_door = nullptr;
static std::thread g_tail_thread;

static void stop_tailscale_door() {
    httplib::Server* door = nullptr;
    std::thread th;
    {
        std::lock_guard<std::mutex> lock(g_tail_mu);
        door = g_tail_door;
        g_tail_door = nullptr;
        g_tail_bound.store(false, std::memory_order_relaxed);
        g_tail_bound_ip.clear();
        if (g_tail_thread.joinable()) th = std::move(g_tail_thread);
    }
    if (door) door->stop();
    if (th.joinable()) th.join();
    delete door;
}

static bool tailscale_door_bound_to(const std::string& ip) {
    if (ip.empty() || !g_tail_bound.load(std::memory_order_relaxed)) return false;
    std::lock_guard<std::mutex> lock(g_tail_mu);
    return g_tail_bound_ip == ip;
}

static bool maybe_bind_tailscale_door() {
    if (g_api_token.empty()) return false;
    const json ts = telemetry::get_tailscale();
    if (!ts.value("up", false)) return false;
    const std::string ip = ts.value("ip", "");
    if (ip.empty()) return false;
    {
        std::lock_guard<std::mutex> lock(g_tail_mu);
        if (g_tail_bound.load(std::memory_order_relaxed) && g_tail_bound_ip == ip) {
            return true;
        }
    }
    std::thread reap;
    {
        std::lock_guard<std::mutex> lock(g_tail_mu);
        if (!g_tail_bound.load(std::memory_order_relaxed) &&
            g_tail_thread.joinable()) {
            reap = std::move(g_tail_thread);
        }
    }
    if (reap.joinable()) reap.join();
    bool rebind = false;
    {
        std::lock_guard<std::mutex> lock(g_tail_mu);
        rebind = g_tail_bound.load(std::memory_order_relaxed) &&
                 g_tail_bound_ip != ip;
    }
    if (rebind) {
        std::cout << "[SYS] Tailscale door moving to " << ip << ":8083"
                  << std::endl;
        stop_tailscale_door();
    }
    std::lock_guard<std::mutex> lock(g_tail_mu);
    if (g_tail_bound.load(std::memory_order_relaxed) && g_tail_bound_ip == ip) {
        return true;
    }
    if (g_tail_bound.load(std::memory_order_relaxed)) return false;
    auto* door = new httplib::Server();
    attach_shortcut_routes(*door);
    if (!door->bind_to_port(ip, 8083)) {
        delete door;
        std::cerr << "[SYS] Tailscale bind failed on " << ip << ":8083"
                  << std::endl;
        return false;
    }
    g_tail_door = door;
    g_tail_bound_ip = ip;
    g_tail_bound.store(true, std::memory_order_relaxed);
    g_tail_thread = std::thread([door, ip]() {
        std::cout << "[SYS] Tailscale shortcuts door http://" << ip
                  << ":8083 (remember/librarian/observe/judge/status/last)"
                  << std::endl;
        door->listen_after_bind();
        bool owned = false;
        {
            std::lock_guard<std::mutex> inner(g_tail_mu);
            if (g_tail_door == door) {
                g_tail_door = nullptr;
                g_tail_bound.store(false, std::memory_order_relaxed);
                g_tail_bound_ip.clear();
                owned = true;
            }
        }
        if (owned) delete door;
    });
    return true;
}

constexpr const char* kColibriServeHost = "127.0.0.1";
constexpr int kColibriServePort = 8000;

bool colibri_serve_up() {
    httplib::Client client(kColibriServeHost, kColibriServePort);
    client.set_connection_timeout(0, 200000);
    client.set_read_timeout(1, 0);
    client.set_follow_location(false);
    const auto response = client.Get("/health");
    return response && response->status == 200;
}

static bool wait_mouth_up(int tries = 40) {
    for (int i = 0; i < tries; ++i) {
        if (colibri_serve_up()) return true;
        Sleep(1500);
    }
    return colibri_serve_up();
}

static bool process_running_ci(const wchar_t* exe) {
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snap == INVALID_HANDLE_VALUE) return false;
    PROCESSENTRY32W pe{};
    pe.dwSize = sizeof(pe);
    bool hit = false;
    if (Process32FirstW(snap, &pe)) {
        do {
            if (_wcsicmp(pe.szExeFile, exe) == 0) {
                hit = true;
                break;
            }
        } while (Process32NextW(snap, &pe));
    }
    CloseHandle(snap);
    return hit;
}

static std::string repo_root_from_exe() {
    const std::string dir = get_exe_dir() + "\\..\\..";
    char canon[MAX_PATH] = {};
    if (GetFullPathNameA(dir.c_str(), MAX_PATH, canon, nullptr) == 0) return "";
    return std::string(canon);
}

static std::string chain_path() {
    return repo_root_from_exe() + "\\logs\\last-chain.json";
}

static std::mutex g_chain_mu;
static std::string g_active_steer_task_id;
static std::vector<std::string> g_steer_queue;
constexpr size_t kMaxSteerNotes = 4;
constexpr size_t kMaxSteerNoteBytes = 1024;

struct ActiveSteerGuard {
    std::string task_id;
    explicit ActiveSteerGuard(const std::string& id) : task_id(id) {
        if (task_id.empty()) return;
        std::lock_guard<std::mutex> lock(g_chain_mu);
        g_active_steer_task_id = task_id;
        g_steer_queue.clear();
    }
    ~ActiveSteerGuard() {
        if (task_id.empty()) return;
        std::lock_guard<std::mutex> lock(g_chain_mu);
        if (g_active_steer_task_id == task_id) {
            g_active_steer_task_id.clear();
            g_steer_queue.clear();
        }
    }
};

static json read_chain_unlocked() {
    std::ifstream in(chain_path(), std::ios::binary);
    if (!in) {
        const DWORD attributes = GetFileAttributesA(chain_path().c_str());
        const DWORD error = GetLastError();
        if (attributes != INVALID_FILE_ATTRIBUTES ||
            (error != ERROR_FILE_NOT_FOUND && error != ERROR_PATH_NOT_FOUND)) {
            throw std::runtime_error("task ledger is unreadable; inspect before continuing");
        }
        return json::object();
    }
    in.seekg(0, std::ios::end);
    const auto size = in.tellg();
    if (size < 0 || size > 128 * 1024) {
        throw std::runtime_error("task ledger has invalid size; inspect before continuing");
    }
    in.seekg(0);
    try {
        const json body = json::parse(in);
        if (!body.is_object()) throw std::runtime_error("task ledger must be an object");
        if (body.contains("verification") &&
            (!body["verification"].is_object() ||
             body["verification"].value("status", "") != "not_run" ||
             body["verification"].value("scope", "") != "task_outcome")) {
            throw std::runtime_error("task ledger claims an unsupported verifier");
        }
        if (body.value("skill_promote_eligible", false)) {
            throw std::runtime_error("task ledger cannot grant skill promotion");
        }
        return body;
    } catch (const json::exception&) {
        throw std::runtime_error("task ledger is invalid; inspect before continuing");
    }
}

static std::string mint_chain_id() {
    unsigned char random[6]{};
    if (!RtlGenRandom(random, sizeof(random))) {
        throw std::runtime_error("could not generate task identity");
    }
    constexpr char hex[] = "0123456789abcdef";
    std::string id;
    for (const unsigned char byte : random) {
        id += hex[byte >> 4];
        id += hex[byte & 15];
    }
    return id;
}

static std::string utc_stamp() {
    time_t now = time(nullptr);
    struct tm tm{};
    gmtime_s(&tm, &now);
    char iso[32];
    std::strftime(iso, sizeof(iso), "%Y-%m-%dT%H:%MZ", &tm);
    return std::string(iso);
}

static std::string core_events_path() {
    return repo_root_from_exe() + "\\logs\\core-events.jsonl";
}

static std::mutex g_core_events_mu;

static void append_core_event(
    const std::string& kind, const std::string& detail,
    const std::string& task_id = "", const json& evidence = json::object()) {
    if (kind.empty()) return;
    std::lock_guard<std::mutex> lock(g_core_events_mu);
    const std::string dir = repo_root_from_exe() + "\\logs";
    CreateDirectoryA(dir.c_str(), nullptr);
    const std::string path = core_events_path();
    WIN32_FILE_ATTRIBUTE_DATA fad{};
    if (GetFileAttributesExA(path.c_str(), GetFileExInfoStandard, &fad)) {
        ULARGE_INTEGER sz;
        sz.LowPart = fad.nFileSizeLow;
        sz.HighPart = fad.nFileSizeHigh;
        if (sz.QuadPart > 256ull * 1024ull) {
            const std::string bak = path + ".1";
            DeleteFileA(bak.c_str());
            MoveFileA(path.c_str(), bak.c_str());
        }
    }
    json row = {
        {"at", utc_stamp()},
        {"kind", kind.substr(0, 32)},
        {"detail", detail.substr(0, 240)},
    };
    if (!task_id.empty()) row["task_id"] = task_id;
    if (!evidence.empty()) row["evidence"] = evidence;
    std::ofstream out(path, std::ios::binary | std::ios::app);
    if (out) {
        out << row.dump() << "\n";
        out.flush();
    }
    if (!out) {
        std::cerr << "[EVENTS] could not persist " << kind << std::endl;
        if (!task_id.empty()) {
            throw std::runtime_error(
                "could not persist task event; inspect task state before retrying");
        }
    }
}

static std::vector<json> load_core_event_tail(size_t n) {
    std::lock_guard<std::mutex> lock(g_core_events_mu);
    std::vector<json> all;
    std::ifstream in(core_events_path(), std::ios::binary);
    if (!in) return all;
    std::string line;
    while (std::getline(in, line)) {
        if (line.empty()) continue;
        try {
            json parsed = json::parse(line);
            if (!parsed.is_object()) continue;
            all.push_back(parsed);
        } catch (const json::exception&) {
        }
        if (all.size() > 200) {
            all.erase(all.begin(), all.begin() + static_cast<int>(all.size() - 200));
        }
    }
    if (all.size() > n) {
        all.erase(all.begin(), all.begin() + static_cast<int>(all.size() - n));
    }
    return all;
}

static int enqueue_steer_note(const std::string& raw_note,
                              const std::string& requested_task_id,
                              std::string& active_id_out,
                              size_t& queued_out,
                              std::string& error_out) {
    const std::string note = trim_copy(raw_note);
    if (note.empty()) {
        error_out = "note must be non-empty";
        return 400;
    }
    if (note.size() > kMaxSteerNoteBytes) {
        error_out = "note exceeds 1024-byte limit";
        return 400;
    }
    {
        std::lock_guard<std::mutex> lock(g_chain_mu);
        if (g_active_steer_task_id.empty()) {
            error_out = "no active multi-round run to steer";
            return 409;
        }
        if (!requested_task_id.empty() && requested_task_id != g_active_steer_task_id) {
            error_out = "task_id does not match active run";
            return 409;
        }
        if (g_steer_queue.size() >= kMaxSteerNotes) {
            error_out = "steering queue full (max 4 notes)";
            return 429;
        }
        g_steer_queue.push_back(note);
        active_id_out = g_active_steer_task_id;
        queued_out = g_steer_queue.size();
    }
    append_core_event("steer", "queued mid-run operator note", active_id_out,
                      {{"note_bytes", note.size()}, {"queued", queued_out}});
    return 200;
}

static std::vector<std::string> drain_steer_notes(const std::string& task_id) {
    std::lock_guard<std::mutex> lock(g_chain_mu);
    if (task_id.empty() || task_id != g_active_steer_task_id || g_steer_queue.empty()) {
        return {};
    }
    std::vector<std::string> out;
    out.swap(g_steer_queue);
    return out;
}

struct ToolArtifact {
    bool ok = false;
    std::string path;
    uint64_t bytes = 0;
    size_t lines = 0;
};

static std::mutex g_artifacts_mu;

static bool artifact_spill_allowed(const json& row) {
    if (!row.is_object() || !row.contains("requested_tool_names") ||
        !row["requested_tool_names"].is_array()) {
        return true;
    }
    for (const auto& item : row["requested_tool_names"]) {
        if (!item.is_string()) continue;
        const std::string name = item.get<std::string>();
        if (name == "query_godbrain_skills" ||
            name == "query_protected_path" ||
            name == "inspect_protected_directory") {
            return false;
        }
    }
    return true;
}

static ToolArtifact spill_tool_artifact(const std::string& task_id,
                                        size_t ordinal,
                                        const std::string& result) {
    ToolArtifact out;
    constexpr size_t kMaxSingleArtifactBytes = 8ULL * 1024ULL * 1024ULL;
    constexpr size_t kMaxArtifactFiles = 64;
    constexpr uint64_t kMaxArtifactTotalBytes = 16ULL * 1024ULL * 1024ULL;
    if (result.empty() || result.size() > kMaxSingleArtifactBytes) return out;
    std::lock_guard<std::mutex> lock(g_artifacts_mu);
    std::error_code ec;
    const std::filesystem::path dir =
        std::filesystem::path(repo_root_from_exe()) / "logs" / "artifacts";
    std::filesystem::create_directories(dir, ec);
    if (ec) return out;

    std::string safe_id;
    for (char ch : task_id) {
        if (safe_id.size() >= 32) break;
        if (std::isalnum(static_cast<unsigned char>(ch)) || ch == '_' || ch == '-') {
            safe_id.push_back(ch);
        }
    }
    if (safe_id.empty()) safe_id = "turn";
    const std::string filename =
        safe_id + "-" + std::to_string(ordinal == 0 ? 1 : ordinal) + ".txt";
    const std::filesystem::path target = dir / filename;
    const std::filesystem::path tmp = dir / (filename + ".tmp");
    {
        std::ofstream f(tmp, std::ios::binary | std::ios::trunc);
        if (!f) return out;
        f.write(result.data(), static_cast<std::streamsize>(result.size()));
        f.flush();
        if (!f) return out;
    }
    if (!MoveFileExA(tmp.string().c_str(), target.string().c_str(),
                     MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
        std::filesystem::remove(tmp, ec);
        return out;
    }
    size_t lines = 0;
    for (char ch : result) {
        if (ch == '\n') ++lines;
    }
    if (!result.empty() && result.back() != '\n') ++lines;

    struct Entry {
        std::filesystem::path path;
        std::filesystem::file_time_type mtime;
        uint64_t size = 0;
    };
    std::vector<Entry> entries;
    uint64_t total_bytes = 0;
    for (const auto& de : std::filesystem::directory_iterator(dir, ec)) {
        if (ec) break;
        std::error_code entry_ec;
        if (!de.is_regular_file(entry_ec) || entry_ec) continue;
        if (de.path().extension() != ".txt") continue;
        const uint64_t sz = de.file_size(entry_ec);
        if (entry_ec) continue;
        const auto mt = de.last_write_time(entry_ec);
        if (entry_ec) continue;
        entries.push_back({de.path(), mt, sz});
        total_bytes += sz;
    }
    if (entries.size() > kMaxArtifactFiles || total_bytes > kMaxArtifactTotalBytes) {
        std::sort(entries.begin(), entries.end(),
                  [](const Entry& a, const Entry& b) { return a.mtime < b.mtime; });
        size_t remaining = entries.size();
        for (const auto& e : entries) {
            if (remaining <= kMaxArtifactFiles && total_bytes <= kMaxArtifactTotalBytes) break;
            if (e.path == target) continue;
            std::filesystem::remove(e.path, ec);
            if (!ec) {
                --remaining;
                total_bytes = total_bytes > e.size ? total_bytes - e.size : 0;
            }
        }
    }

    out.ok = true;
    out.path = target.string();
    out.bytes = static_cast<uint64_t>(result.size());
    out.lines = lines;
    return out;
}

struct ChainEvidence {
    std::string task_id;
    std::string attempt_id;
    std::string tool_mode = "legacy";
    bool history_complete = true;
    json results = json::array();
    json model_requests = json::array();
    size_t omitted = 0;
};

static void record_tool_evidence(
    ChainEvidence& evidence, const std::vector<local_tools::Call>& calls,
    const std::unordered_set<std::string>& advertised, bool executor_ok,
    const std::string& result, uint64_t wall_ms = 0) {
    json names = json::array();
    for (const auto& call : calls) {
        if (names.size() >= 16) break;
        names.push_back(advertised.count(call.name) ? call.name : "(alias or unadvertised)");
    }
    const json row = {
        {"attempt_id", evidence.attempt_id},
        {"ordinal", evidence.results.size() + evidence.omitted + 1},
        {"requested_calls", calls.size()},
        {"requested_tool_names", names},
        {"executor_ok", executor_ok},
        {"wall_ms", wall_ms},
        {"result_bytes", result.size()},
        {"result_keccak256", browser_evidence::keccak_hex(result)},
        {"content_retained", false},
        {"context_supplied", false},
        {"verification", "not_run"},
    };
    if (evidence.results.size() < 128) {
        evidence.results.push_back(row);
    } else {
        ++evidence.omitted;
    }
    append_core_event("tool_result", "executor metadata; not task verification",
                      evidence.task_id, row);
}

static void save_chain(const std::string& goal, const std::string& ledger,
                       const std::string& answer, int hops,
                       const std::string& phase = "", bool hops_ok = true,
                       const ChainEvidence* evidence = nullptr) {
    const auto context_limit = evidence &&
        (evidence->tool_mode == "research" || evidence->tool_mode == "answer" ||
         evidence->tool_mode == "fix")
                                   ? kResearchToolContextBytes : kToolContextBytes;
    if (ledger.size() > context_limit) {
        throw std::runtime_error("task context exceeds its bound; no partial result saved");
    }
    std::lock_guard<std::mutex> lock(g_chain_mu);
    const json prev = read_chain_unlocked();
    std::string id = prev.value("id", "");
    const std::string prev_goal = prev.value("goal", "");
    const std::string prev_status = prev.value("status", "");
    const bool same_flight =
        !id.empty() && (evidence ? evidence->task_id == id :
                       (goal == prev_goal || is_continue_command(goal)));
    if (prev_status == "cancelled" && same_flight) {
        return;
    }
    const bool reuse = prev_status == "running" && same_flight;
    if (evidence) id = evidence->task_id;
    else if (!reuse) id = mint_chain_id();
    const bool continuing = same_flight && is_continue_command(goal);
    const std::string saved_goal = continuing ? prev_goal : goal;
    std::string status = "running";
    if (!answer.empty()) status = hops_ok ? "done" : "failed";
    json doc = {
        {"id", id},
        {"status", status},
        {"goal", saved_goal.substr(0, 500)},
        {"ledger", ledger},
        {"answer", answer.substr(0, 2000)},
        {"hops", hops},
        {"hop_ok", hops_ok},
        {"phase", phase.empty() ? (answer.empty() ? "after" : "final") : phase},
        {"at", utc_stamp()},
        {"at_tick", static_cast<int>(GetTickCount())},
        {"goal_hash", continuing ? prev.value("goal_hash", browser_evidence::keccak_hex(saved_goal))
                                  : browser_evidence::keccak_hex(goal)},
        {"execution", {{"outcome", status == "done" ? "completed" : status},
                       {"basis", "answer_executor_flags_and_context_delivery"}}},
        {"verification", {{"status", "not_run"},
                          {"scope", "task_outcome"}}},
        {"skill_promote_eligible", false},
    };
    if (evidence) {
        doc["tool_mode"] = evidence->tool_mode;
        doc["attempt_id"] = evidence->attempt_id;
        doc["tool_evidence"] = evidence->results;
        doc["model_requests"] = evidence->model_requests;
        doc["evidence_omitted"] = evidence->omitted;
        doc["evidence_history_complete"] = evidence->history_complete && evidence->omitted == 0;
        doc["evidence_scope"] = "executor_result_metadata_only";
    }
    const std::string path = chain_path();
    const std::string tmp = path + ".tmp";
    const std::string serialized = doc.dump();
    if (serialized.size() > 128 * 1024) {
        throw std::runtime_error("task ledger exceeds its readable bound; previous evidence kept");
    }
    {
        std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
        if (out) {
            out << serialized;
            out.flush();
        }
        if (!out) throw std::runtime_error(
            "could not write task ledger; inspect task state before retrying");
    }
    if (!MoveFileExA(tmp.c_str(), path.c_str(),
                    MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
        throw std::runtime_error(
            "could not replace task ledger; previous evidence kept");
    }
    append_core_event("chain", doc.value("status", "") + " hops=" +
                                   std::to_string(hops), id);
}

static bool chain_is_cancelled(const std::string& goal) {
    const json ch = load_chain();
    if (ch.value("status", "") != "cancelled") return false;
    const std::string prev_goal = ch.value("goal", "");
    return goal == prev_goal || is_continue_command(goal) ||
           browser_evidence::keccak_hex(goal) == ch.value("goal_hash", "");
}

static json load_chain() {
    std::lock_guard<std::mutex> lock(g_chain_mu);
    return read_chain_unlocked();
}

static json revalidate_chain_references(json chain, const godbrain_rag::Client& client) {
    if (!chain.contains("ledger") || !chain["ledger"].is_string()) return chain;
    const auto ledger = chain["ledger"].get<std::string>();
    const auto context_limit = (chain.value("tool_mode", "") == "research" ||
                                chain.value("tool_mode", "") == "answer" ||
                                chain.value("tool_mode", "") == "fix")
                                   ? kResearchToolContextBytes : kToolContextBytes;
    if (ledger.size() > context_limit)
        throw std::runtime_error("saved tool context exceeds its bound");
    std::string refreshed;
    size_t start = 0;
    while (start < ledger.size()) {
        const auto end = ledger.find('\n', start);
        const auto line = ledger.substr(start, end == std::string::npos ? end : end - start);
        const auto cached = json::parse(line, nullptr, false);
        bool retain = true;
        if (cached.is_object() && cached.contains("skills") && cached["skills"].is_array() &&
            !cached["skills"].empty()) {
            json current;
            std::string error;
            retain = cached.contains("query") && cached["query"].is_string() &&
                     client.skills(cached["query"].get<std::string>(), 1, current, error);
            if (retain) {
                for (const auto& old : cached["skills"]) {
                    bool found = false;
                    for (const auto& candidate : current["skills"]) {
                        bool same = old.is_object();
                        for (const char* field : {"name", "content", "origin_node_id", "origin_hash",
                                                  "verification_profile"}) {
                            same = same && old.contains(field) && candidate.contains(field) &&
                                   old[field] == candidate[field];
                        }
                        found = found || same;
                    }
                    retain = retain && found;
                }
            }
        }
        refreshed += retain ? line :
            "[Cached procedure withheld: current origin/evidence is unavailable or changed. "
            "Query query_godbrain_skills again.]";
        if (end == std::string::npos) break;
        refreshed += '\n';
        start = end + 1;
    }
    if (refreshed.size() > context_limit)
        throw std::runtime_error("revalidated tool context exceeds its bound");
    chain["ledger"] = std::move(refreshed);
    return chain;
}

static std::string resume_chain_prompt(const json& chain, const std::string& continuation) {
    if (!chain.contains("ledger") || !chain["ledger"].is_string()) return continuation;
    const std::string ledger = chain["ledger"];
    const auto context_limit = (chain.value("tool_mode", "") == "research" ||
                                chain.value("tool_mode", "") == "answer" ||
                                chain.value("tool_mode", "") == "fix")
                                   ? kResearchToolContextBytes : kToolContextBytes;
    if (ledger.size() > context_limit) {
        throw std::runtime_error("saved tool context exceeds its bound");
    }
    return ledger.empty() ? continuation :
        "Prior chain ledger:\n" + ledger + "\n\n" + continuation;
}

static json read_cs2_pause_file() {
    const std::string path = repo_root_from_exe() + "\\logs\\cs2-pause.json";
    std::ifstream in(path);
    if (!in) return json::object();
    try {
        return json::parse(in);
    } catch (const json::exception&) {
        return json::object();
    }
}

static bool cs2_should_sleep_mouth() {
    if (process_running_ci(L"CS2.exe")) return true;
    const json st = read_cs2_pause_file();
    if (st.empty()) return false;
    if (st.value("last_seen", "").empty()) return false;
    return st.value("paused", false);
}

static json cs2_desk() {
    const bool running = process_running_ci(L"CS2.exe");
    const json st = read_cs2_pause_file();
    const bool paused = st.value("paused", false);
    const bool sleep = running || (paused && !st.value("last_seen", "").empty());
    return {
        {"running", running},
        {"paused", paused},
        {"sleep", sleep},
        {"last_action", st.value("last_action", "")},
    };
}

static std::string mouth_pause_path() {
    return repo_root_from_exe() + "\\logs\\mouth-pause.txt";
}

static bool mouth_paused() {
    std::ifstream in(mouth_pause_path(), std::ios::binary);
    if (!in) return false;
    std::string line;
    std::getline(in, line);
    while (!line.empty() && (line.back() == '\r' || line.back() == '\n' ||
                             line.back() == ' ')) {
        line.pop_back();
    }
    const std::string lower = ascii_lower_copy(line);
    return lower == "on" || lower == "pause" || lower == "paused" ||
           lower == "1" || lower == "true";
}

static bool write_mouth_paused(bool on) {
    const std::string path = mouth_pause_path();
    const std::string tmp = path + ".tmp";
    {
        std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
        if (!out) return false;
        out << (on ? "on\n" : "off\n");
        out.flush();
        if (!out) return false;
    }
    return MoveFileExA(tmp.c_str(), path.c_str(),
                       MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH) != 0;
}

static bool run_mouth_script(const std::string& script_rel, const std::string& extra) {
    const std::string repo = repo_root_from_exe();
    const std::string hidden = get_exe_dir() + "\\..\\cpp_tools\\run_hidden.exe";
    const std::string starter = repo + "\\" + script_rel;
    const std::string pwsh = path_exists("C:\\pwsh\\pwsh.exe")
                                 ? "C:\\pwsh\\pwsh.exe"
                                 : "C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe";
    if (!path_exists(hidden) || !path_exists(starter) || !path_exists(pwsh)) {
        return false;
    }
    std::string cmd = "\"" + hidden + "\" \"" + pwsh +
                      "\" -NoProfile -WindowStyle Hidden -File \"" + starter +
                      "\" -RepoRoot \"" + repo + "\"";
    if (!extra.empty()) cmd += " " + extra;
    std::vector<char> buf(cmd.begin(), cmd.end());
    buf.push_back('\0');
    STARTUPINFOA si{};
    si.cb = sizeof(si);
    si.dwFlags = STARTF_USESHOWWINDOW;
    si.wShowWindow = SW_HIDE;
    PROCESS_INFORMATION pi{};
    if (!CreateProcessA(
            nullptr, buf.data(), nullptr, nullptr, FALSE,
            CREATE_NO_WINDOW | DETACHED_PROCESS, nullptr, repo.c_str(),
            &si, &pi)) {
        return false;
    }
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    return true;
}

static std::atomic<DWORD> g_mouth_restart_ms{0};
// Start-LlamaServer kills leftover llama-server.exe. Do not re-kick while
// weights are still loading. A hung IMA process that never binds :8000
// must not block restart forever.
static const DWORD kMouthLoadWaitMs = 300000;

static bool maybe_restart_mouth(bool even_if_up) {
    if (load_mouth().value("label", "") != "llama") return false;
    if (mouth_paused()) return false;
    if (cs2_should_sleep_mouth()) return false;
    // One GPU slot. Do not start llama-server while EXL3 still holds :8888.
    if (telemetry::tcp_loopback_open(8888, 300)) return false;
    if (!even_if_up && colibri_serve_up()) return false;
    const DWORD now = GetTickCount();
    const DWORD last = g_mouth_restart_ms.load(std::memory_order_relaxed);
    if (!even_if_up && last != 0 && now - last < kMouthLoadWaitMs) return true;
    const std::string repo = repo_root_from_exe();
    const std::string hidden = get_exe_dir() + "\\..\\cpp_tools\\run_hidden.exe";
    const std::string starter = repo + "\\scripts\\Start-LlamaServer.ps1";
    const std::string pwsh = path_exists("C:\\pwsh\\pwsh.exe")
                                 ? "C:\\pwsh\\pwsh.exe"
                                 : "C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe";
    if (!path_exists(hidden) || !path_exists(starter) || !path_exists(pwsh)) {
        return false;
    }
    std::string cmd = "\"" + hidden + "\" \"" + pwsh +
                      "\" -NoProfile -WindowStyle Hidden -File \"" + starter +
                      "\" -RepoRoot \"" + repo + "\"";
    std::vector<char> buf(cmd.begin(), cmd.end());
    buf.push_back('\0');
    STARTUPINFOA si{};
    si.cb = sizeof(si);
    si.dwFlags = STARTF_USESHOWWINDOW;
    si.wShowWindow = SW_HIDE;
    PROCESS_INFORMATION pi{};
    if (!CreateProcessA(
            nullptr, buf.data(), nullptr, nullptr, FALSE,
            CREATE_NO_WINDOW | DETACHED_PROCESS, nullptr, repo.c_str(),
            &si, &pi)) {
        return false;
    }
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    g_mouth_restart_ms.store(now, std::memory_order_relaxed);
    std::cout << "[SYS] mouth down; started Start-LlamaServer via run_hidden"
              << std::endl;
    return true;
}

static json coli_serve_status() {
    json result = {
        {"up", false},
        {"busy", false},
        {"active", 0},
        {"queued", 0},
        {"completed", 0},
    };
    httplib::Client client(kColibriServeHost, kColibriServePort);
    client.set_connection_timeout(0, 200000);
    client.set_read_timeout(1, 0);
    client.set_follow_location(false);
    const auto response = client.Get("/health");
    if (!response || response->status != 200) return result;
    result["up"] = true;
    try {
        const json body = json::parse(response->body);
        const json scheduler = body.value("scheduler", json::object());
        const int active = scheduler.value("active", 0);
        result["busy"] = active > 0;
        result["active"] = active;
        result["queued"] = scheduler.value("queued", 0);
        result["completed"] = scheduler.value("completed", 0);
        result["admitted"] = scheduler.value("admitted", 0);
        const json hwinfo = body.value("hwinfo", json::object());
        if (hwinfo.contains("ram_avail_gb")) {
            result["ram_avail_gb"] = hwinfo.value("ram_avail_gb", 0.0);
        }
        const json tiers = body.value("tiers", json::object());
        if (!tiers.empty()) {
            result["experts_vram"] = tiers.value("vram", 0);
            result["experts_ram"] = tiers.value("ram", 0);
            result["experts_disk"] = tiers.value("disk", 0);
        }
        const DWORD started = g_coli_job_started_ms.load(std::memory_order_relaxed);
        if (active > 0 && started != 0) {
            result["elapsed_s"] = static_cast<int>((GetTickCount() - started) / 1000);
        }

    } catch (const json::exception&) {
    }
    return result;
}

static std::string format_brief_text() {
    const json st = kernel_status_body();
    const json host = st.value("host", json::object());
    const json coli = st.value("coli", json::object());
    const json rag = st.value("rag", json::object());
    const json last = st.value("last_oracle", json::object());
    std::ostringstream reply;
    const json mouth = st.value("mouth", json::object());
    const std::string mouth_label = mouth.value("label", "coli");
    const char* mouth_state = !coli.value("up", false)
        ? (st.value("mouth_paused", false) ? "paused"
           : (st.value("mouth_restarting", false) ? "starting" : "down"))
        : (coli.value("busy", false) ? "busy" : "serve");
    const json pending = st.value("pending_judge", json::object());
    const json heal = st.value("heal", json::object());
    const json cs2 = st.value("cs2", json::object());
    reply << host.value("computer_name", "?") << " | "
          << mouth_label << "=" << mouth_state;
    if (mouth_label == "llama" && !mouth.value("thinking", true)) {
        reply << " think=off";
    }
    reply << " rag="
          << (rag.value("ready", false) ? "ready" : "down")
          << " mongo="
          << (st.value("mongo", json::object()).value("up", false) ? "up" : "down")
          << " judge=" << pending.value("total", 0);
    {
        for (const auto& item : st.value("pending_items", json::array())) {
            const std::string nid = item.value("stable_id", "");
            if (nid.empty()) continue;
            reply << " next=" << nid.substr(0, nid.size() < 12 ? nid.size() : 12);
            break;
        }
    }
    if (heal.contains("ok")) {
        const int heal_age = heal.value("age_min", file_age_minutes(
            get_exe_dir() + "\\..\\..\\logs\\heal-last.json"));
        const bool cs2sleep = cs2.value("sleep", false);
        const bool live_rag = rag.value("ready", false);
        const bool live_mouth = coli.value("up", false) ||
            st.value("exl3", json::object()).value("up", false) ||
            st.value("mouth_restarting", false) ||
            process_running_ci(L"llama-server.exe") ||
            process_running_ci(L"coli.exe");
        const bool heal_ok = heal.value("ok", false);
        const bool heal_rag = heal.value("rag_ready", false);
        const bool heal_mouth = heal.value("mouth_ready", heal.value("mouth", false));
        const bool lie = heal_ok && heal_age >= 0 && heal_age <= 20 &&
            ((heal_rag && !live_rag) ||
             (heal_mouth && !live_mouth && !cs2sleep &&
              !st.value("mouth_paused", false)));
        if (lie) {
            reply << " heal=lie/" << heal_age << "m";
        } else if (heal_age > 20) {
            reply << " heal=stale/" << heal_age << "m";
        } else if (heal_age >= 0) {
            reply << " heal=" << (heal_ok ? "ok" : "fail")
                  << "/" << heal_age << "m";
        } else {
            reply << " heal=" << (heal_ok ? "ok" : "fail");
        }
    }
    {
        const json inbox = st.value("inbox", json::object());
        reply << " inbox=" << inbox.value("waiting", 0);
        const int failed = inbox.value("failed", 0);
        if (failed > 0) reply << " failed=" << failed;
    }
    {
        const std::string sre = heal.value("sre_diagnose", "");
        if (!sre.empty()) reply << " sre=" << sre;
    }
    const json tail = st.value("tailscale", json::object());
    if (tail.value("up", false)) {
        if (tail.value("bound", false)) {
            const std::string ip = tail.value("ip", "");
            reply << " tail=door";
            if (!ip.empty()) reply << "/" << ip;
        } else {
            reply << " tail=up";
        }
    } else if (tail.value("reason", "") == "needs_login") {
        reply << " tail=login";
    }
    if (cs2.value("sleep", false)) {
        reply << " cs2="
              << (cs2.value("running", false) ? "play" : "sleep");
    }
    const json vram = st.value("vram", json::object());
    if (vram.contains("dedicated_gb")) {
        reply << " gpu=" << vram.value("dedicated_gb", 0)
              << "GB/" << vram.value("slots", 1) << "slot";
    }
    const json desk = st.value("desk_test", json::object());
    if (desk.contains("ok")) {
        reply << " desk=" << (desk.value("ok", false) ? "ok" : "fail");
    }
    const double ram = host.value("ram_available_gb", -1.0);
    if (ram >= 0.0) {
        char ram_buf[32];
        std::snprintf(ram_buf, sizeof(ram_buf), "%.1f", ram);
        reply << " RAM " << ram_buf << " GB free";
    }
    reply << "\n";
    if (!last.empty() && last.contains("answer")) {
        reply << "last "
              << (last.value("complete", true) ? "" : "partial ")
              << clip_pending_line(last.value("question", ""), 80) << "\n  "
              << clip_pending_line(last.value("answer", ""), 160);
    } else {
        reply << "No Oracle turn on disk yet.";
    }
    const json edit = st.value("last_edit", json::object());
    if (edit.contains("report")) {
        reply << "\nedit "
              << (edit.value("applied", false) ? "done" : "fail");
    }
    {
        const int snap_age = file_age_minutes(
            get_exe_dir() + "\\..\\..\\logs\\last-host-snap.json");
        if (snap_age >= 0) reply << "\nsnap=" << snap_age << "m";
    }
    {
        const json ch = st.value("chain", json::object());
        if (ch.contains("id")) {
            reply << "\nchain=" << ch.value("id", "").substr(0, 12)
                  << "/" << ch.value("status", "?")
                  << " hops=" << ch.value("hops", 0);
            if (ch.contains("hop_ok") && !ch.value("hop_ok", true)) {
                reply << " hop_ok=0";
            }
        }
    }
    const std::string text = reply.str();
    const std::string path = get_exe_dir() + "\\..\\..\\logs\\last-brief.txt";
    const std::string tmp = path + ".tmp";
    {
        std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
        if (out) {
            out << text;
            out.flush();
        }
    }
    MoveFileExA(tmp.c_str(), path.c_str(),
                MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH);
    append_core_event("brief", clip_pending_line(text, 120));
    return text;
}

static void handle_brief(const httplib::Request&, httplib::Response& res) {
    res.set_content(
        json({{"response", format_brief_text()}}).dump(), "application/json");
}

static void handle_vram(const httplib::Request&, httplib::Response& res) {
    const json plan = gpu_desk();
    const json ex = exl3_desk();
    std::ostringstream reply;
    reply << plan.value("name", "GPU") << " / "
          << plan.value("dedicated_gb", 0) << " GB dedicated / "
          << plan.value("slots", 1) << " slot\n";
    if (ex.value("up", false)) {
        reply << "exl3=" << ex.value("id", "up")
              << " ctx=" << ex.value("ctx", 0) << " :8888\n";
    } else {
        reply << "exl3=down :8888\n";
    }
    reply << "coli expert_gb=" << plan.value("expert_gb", 0)
          << " reserve=" << plan.value("reserve_gb", 0)
          << " overcommit="
          << (plan.value("overcommit", false) ? "on" : "off")
          << "\nOne generate at a time. Librarian shares this slot.";
    json body = plan;
    if (ex.value("up", false)) {
        const std::string id = ex.value("id", "");
        if (!id.empty()) body["worker"] = id;
    } else {
        body["worker"] = "EXL3 :8888 down";
    }
    body["next"] = "one generate";
    body["response"] = reply.str();
    body["slots"] = plan.value("slots", 1);
    const std::string path = get_exe_dir() + "\\..\\..\\logs\\last-vram.json";
    const std::string tmp = path + ".tmp";
    {
        std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
        if (out) {
            out << body.dump(2);
            out.flush();
        }
    }
    MoveFileExA(tmp.c_str(), path.c_str(),
                MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH);
    append_core_event("vram", plan.value("mouth_label", "gpu"));
    res.set_content(body.dump(), "application/json");
}

static void handle_desk(const httplib::Request&, httplib::Response& res) {
    json body = load_last_desk_test();
    if (body.empty()) {
        res.status = 404;
        res.set_content(
            json({{"error", "no desk test yet"},
                  {"response", "desk=missing"}})
                .dump(),
            "application/json");
        return;
    }
    body["response"] = body.value("ok", false) ? "desk=ok" : "desk=fail";
    res.set_content(body.dump(), "application/json");
}

static void handle_host_snap(const httplib::Request&, httplib::Response& res) {
    const std::string text = local_tools::host_snap();
    json body = {
        {"response", text},
        {"bytes", static_cast<int>(text.size())},
    };
    res.set_content(body.dump(), "application/json");
}

static void handle_last_edit(const httplib::Request&, httplib::Response& res) {
    json body = load_last_edit();
    std::ostringstream reply;
    if (body.empty()) {
        reply << "edit=missing";
        res.status = 404;
    } else {
        if (body.value("rolled_back", false)) {
            reply << "edit=rolled";
        } else {
            reply << "edit=" << (body.value("applied", false) ? "done" : "fail");
        }
        const std::string before = body.value("before_hash", "");
        if (before.size() >= 12) {
            reply << " hash=" << before.substr(0, 12);
            const std::string after = body.value("after_hash", "");
            if (after.size() >= 12 && after != before) {
                reply << "->" << after.substr(0, 12);
            }
        }
        const std::string ppath = body.value("preview_path", "");
        if (!ppath.empty()) reply << " path=" << ppath;
        const std::string check_profile = body.value("check_profile", "");
        if (!check_profile.empty()) {
            const char* check_state = !body.value("check_ran", false)
                ? "missing"
                : (body.value("check_ok", false) ? "ok" : "fail");
            reply << " check=" << check_profile << "/" << check_state;
        }
        reply << " promote=no";
        const std::string rid = body.value("receipt_id", "");
        if (body.value("receipt_saved", false) && rid.size() >= 12) {
            reply << " receipt=" << rid.substr(0, 12);
        } else if (body.value("applied", false) &&
                   body.value("check_ok", false) &&
                   !body.value("rolled_back", false)) {
            reply << " receipt=none";
        }
        const std::string pold = body.value("preview_old", "");
        const std::string pnew = body.value("preview_new", "");
        if (!pold.empty() || !pnew.empty()) {
            reply << "\npreview " << clip_pending_line(pold, 80)
                  << " => " << clip_pending_line(pnew, 80);
        }
        const std::string report = body.value("report", "");
        if (!report.empty()) {
            reply << "\n" << clip_pending_line(report, 200);
        }
    }
    const std::string text = reply.str();
    body["response"] = text;
    const std::string path = get_exe_dir() + "\\..\\..\\logs\\last-edit.txt";
    const std::string tmp = path + ".tmp";
    {
        std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
        if (out) {
            out << text;
            out.flush();
        }
    }
    MoveFileExA(tmp.c_str(), path.c_str(),
                MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH);
    res.set_content(body.dump(), "application/json");
}

static void write_chain_glance(httplib::Response& res, json body) {
    std::ostringstream reply;
    if (body.empty() || !body.contains("id")) {
        reply << "chain=none";
    } else {
        reply << "chain=" << body.value("id", "")
              << " " << body.value("status", "?")
              << " hops=" << body.value("hops", 0);
        reply << " verify="
              << body.value("verification", json::object()).value("status", "unknown");
        if (body.contains("hop_ok") && !body.value("hop_ok", true)) {
            reply << " hop_ok=0";
        }
        if (body.value("phase", "") == "before") {
            reply << " uncertain";
        }
        const std::string goal = body.value("goal", "");
        if (!goal.empty()) reply << "\n" << clip_pending_line(goal, 120);
    }
    const std::string text = reply.str();
    body["response"] = text;
    const std::string path = get_exe_dir() + "\\..\\..\\logs\\last-chain.txt";
    const std::string tmp = path + ".tmp";
    {
        std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
        if (out) {
            out << text;
            out.flush();
        }
    }
    MoveFileExA(tmp.c_str(), path.c_str(),
                MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH);
    res.set_content(body.dump(), "application/json");
}

static void handle_chain(const httplib::Request&, httplib::Response& res) {
    write_chain_glance(res, load_chain());
}

static void handle_events(const httplib::Request&, httplib::Response& res) {
    const auto tail = load_core_event_tail(12);
    std::ostringstream reply;
    reply << "events=" << tail.size();
    if (!tail.empty()) {
        const json& last = tail.back();
        reply << " last=" << last.value("kind", "?") << "/"
              << last.value("at", "");
        for (const auto& row : tail) {
            reply << "\n  " << row.value("at", "") << " "
                  << row.value("kind", "?") << " "
                  << clip_pending_line(row.value("detail", ""), 80);
        }
    }
    const std::string text = reply.str();
    json body = {
        {"response", text},
        {"count", static_cast<int>(tail.size())},
        {"items", tail},
    };
    const std::string path = get_exe_dir() + "\\..\\..\\logs\\last-events.txt";
    const std::string tmp = path + ".tmp";
    {
        std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
        if (out) {
            out << text;
            out.flush();
        }
    }
    MoveFileExA(tmp.c_str(), path.c_str(),
                MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH);
    res.set_content(body.dump(), "application/json");
}

static void handle_cancel_chain(const httplib::Request&, httplib::Response& res) {
    std::unique_lock<std::mutex> lock(g_chain_mu);
    json body = read_chain_unlocked();
    if (body.empty() || !body.contains("id")) {
        lock.unlock();
        write_chain_glance(res, json::object());
        return;
    }
    if (body.value("status", "") == "running") {
        g_steer_queue.clear();
        body["status"] = "cancelled";
        body["execution"] = {{"outcome", "cancelled"}};
        body["verification"] = {{"status", "not_run"}, {"scope", "task_outcome"}};
        body["skill_promote_eligible"] = false;
        body["at"] = utc_stamp();
        const std::string path = chain_path();
        const std::string tmp = path + ".tmp";
        {
            std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
            if (out) {
                out << body.dump();
                out.flush();
            }
            if (!out) throw std::runtime_error("could not persist task cancellation");
        }
        if (!MoveFileExA(tmp.c_str(), path.c_str(),
                        MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
            throw std::runtime_error("could not replace task cancellation ledger");
        }
        append_core_event("chain", "cancelled", body.value("id", ""));
    }
    lock.unlock();
    write_chain_glance(res, body);
}

static void handle_steer(const httplib::Request& req, httplib::Response& res) {
    if (!write_authorized(req, res)) return;
    json payload;
    try {
        payload = json::parse(req.body);
    } catch (const json::exception&) {
        res.status = 400;
        res.set_content(json({{"ok", false}, {"error", "invalid JSON body"}}).dump(),
                        "application/json");
        return;
    }
    if (!payload.is_object() || !payload.contains("note") || !payload["note"].is_string()) {
        res.status = 400;
        res.set_content(json({{"ok", false}, {"error", "string field 'note' is required"}}).dump(),
                        "application/json");
        return;
    }
    const std::string requested_task_id =
        payload.contains("task_id") && payload["task_id"].is_string()
            ? payload["task_id"].get<std::string>()
            : std::string();
    std::string active_id;
    size_t queued = 0;
    std::string error;
    const int status = enqueue_steer_note(payload["note"].get<std::string>(),
                                          requested_task_id, active_id, queued, error);
    res.status = status;
    if (status != 200) {
        res.set_content(json({{"ok", false}, {"error", error}}).dump(), "application/json");
        return;
    }
    res.set_content(
        json({{"ok", true}, {"task_id", active_id}, {"queued", queued}}).dump(),
        "application/json");
}

static std::string clip_pending_line(std::string text, size_t max) {
    for (char& ch : text) {
        if (ch == '\r' || ch == '\n' || ch == '\t') ch = ' ';
    }
    while (!text.empty() && text.front() == ' ') text.erase(text.begin());
    while (!text.empty() && text.back() == ' ') text.pop_back();
    if (text.size() > max) {
        size_t cut = max;
        // Back up past UTF-8 continuation bytes so we never split a codepoint.
        while (cut > 0 && (static_cast<unsigned char>(text[cut]) & 0xC0) == 0x80) {
            --cut;
        }
        // Also ensure the preceding byte sequence (if cut > 0) isn't a truncated multi-byte lead.
        if (cut > 0) {
            size_t lead = cut - 1;
            while (lead > 0 && (static_cast<unsigned char>(text[lead]) & 0xC0) == 0x80) {
                --lead;
            }
            const unsigned char b = static_cast<unsigned char>(text[lead]);
            size_t seq_len = 1;
            if ((b & 0xE0) == 0xC0) seq_len = 2;
            else if ((b & 0xF0) == 0xE0) seq_len = 3;
            else if ((b & 0xF8) == 0xF0) seq_len = 4;
            if (lead + seq_len > cut) {
                cut = lead;
            }
        }
        text.resize(cut);
        text += "...";
    }
    return text;
}

static std::string pending_id_key(std::string id) {
    for (char& ch : id) {
        ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
    }
    return id;
}

static json collect_pending_items(const json& turns, const json& host_rec) {
    json items = json::array();
    std::set<std::string> seen;
    auto remember = [&](const std::string& id) {
        if (id.empty()) return false;
        return seen.insert(pending_id_key(id)).second;
    };
    for (const auto& turn : turns) {
        if (turn.value("status", "candidate") != "candidate") continue;
        const std::string id = turn.value("stable_id", "");
        if (!remember(id)) continue;
        items.push_back({
            {"kind", "oracle"},
            {"stable_id", id},
            {"status", "candidate"},
            {"stored", turn.value("stored", false)},
            {"complete", turn.value("complete", true)},
            {"question", clip_pending_line(turn.value("question", ""), 80)},
            {"preview", clip_pending_line(turn.value("answer", ""), 120)},
        });
    }
    if (host_rec.value("status", "") == "candidate") {
        const std::string id = host_rec.value("stable_id", "");
        if (remember(id)) {
            items.push_back({
                {"kind", "host"},
                {"stable_id", id},
                {"status", "candidate"},
                {"stored", true},
                {"complete", true},
                {"question", ""},
                {"preview", clip_pending_line(host_rec.value("label", ""), 120)},
            });
        }
    }
    // Newest unverified Golden Records (Librarian / remember). Bounded.
    // Fail closed: if RAG is down, skip cards and keep oracle/host.
    constexpr int kMaxLibraryPending = 8;
    json graph;
    std::string graph_err;
    int cards = 0;
    if (godbrain_rag::Client{}.graph(40, graph, graph_err)) {
        for (const auto& node : graph.value("nodes", json::array())) {
            if (cards >= kMaxLibraryPending) break;
            if (node.value("status", "") != "candidate") continue;
            std::string kind = node.value("kind", "card");
            if (kind.empty()) kind = "card";
            if (kind == "concept") continue;
            if (kind == "opsec_candidate") continue;
            const std::string label = node.value("label", "");
            if (label.rfind("Heal loop", 0) == 0) continue;
            if (label.rfind("Session digest", 0) == 0) continue;
            if (label.rfind("Golden Record ", 0) == 0) continue;
            const std::string id = node.value("stable_id", "");
            if (!remember(id)) continue;
            items.push_back({
                {"kind", kind},
                {"stable_id", id},
                {"status", "candidate"},
                {"stored", true},
                {"complete", true},
                {"sector", node.value("sector", "")},
                {"question", ""},
                {"preview", clip_pending_line(node.value("label", ""), 120)},
            });
            ++cards;
        }
    }
    return items;
}

static json pending_body() {
    const json turns = last_oracle_turns_json();
    const json rec = host_record_from_rag();
    json items = collect_pending_items(turns, rec);
    int oracle = 0;
    int host = 0;
    int cards = 0;
    for (const auto& item : items) {
        const std::string kind = item.value("kind", "");
        if (kind == "host") ++host;
        else if (kind == "oracle") ++oracle;
        else ++cards;
    }
    std::ostringstream reply;
    reply << "judge=" << items.size();
    if (items.empty()) {
        reply << " none waiting";
    } else {
        reply << " oracle=" << oracle << " host=" << host
              << " cards=" << cards;
        int index = 0;
        for (const auto& item : items) {
            ++index;
            const std::string id = item.value("stable_id", "");
            reply << "\n" << index << ". " << item.value("kind", "?");
            if (!id.empty()) {
                reply << " " << id.substr(0, id.size() < 12 ? id.size() : 12);
            } else {
                reply << " (no id)";
            }
            if (!item.value("complete", true)) reply << " partial";
            if (!item.value("stored", true)) reply << " unstored";
            const std::string question = item.value("question", "");
            const std::string preview = item.value("preview", "");
            if (!question.empty()) reply << "\n  Q: " << question;
            if (!preview.empty()) reply << "\n  " << preview;
        }
    }
    reply << "\n/verify <id> <why>  or  /verify last <why>";
    json body = {
        {"total", static_cast<int>(items.size())},
        {"oracle", oracle},
        {"host", host},
        {"cards", cards},
        {"items", items},
        {"response", reply.str()},
    };
    const std::string path = get_exe_dir() + "\\..\\..\\logs\\last-pending.json";
    const std::string tmp = path + ".tmp";
    {
        std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
        if (out) {
            out << body.dump(2);
            out.flush();
        }
    }
    MoveFileExA(tmp.c_str(), path.c_str(),
                MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH);
    append_core_event("pending", "judge=" + std::to_string(items.size()));
    return body;
}

static void handle_pending(const httplib::Request&, httplib::Response& res) {
    res.set_content(pending_body().dump(), "application/json");
}

static bool ids_equal_ignore_case(const std::string& a, const std::string& b) {
    if (a.size() != b.size()) return false;
    for (size_t i = 0; i < a.size(); ++i) {
        if (std::tolower(static_cast<unsigned char>(a[i])) !=
            std::tolower(static_cast<unsigned char>(b[i]))) {
            return false;
        }
    }
    return true;
}

static bool id_has_prefix(const std::string& id, const std::string& prefix) {
    if (prefix.empty() || prefix.size() > id.size()) return false;
    for (size_t i = 0; i < prefix.size(); ++i) {
        if (std::tolower(static_cast<unsigned char>(id[i])) !=
            std::tolower(static_cast<unsigned char>(prefix[i]))) {
            return false;
        }
    }
    return true;
}

static std::vector<std::string> known_judgment_ids() {
    std::vector<std::string> ids;
    for (const auto& turn : last_oracle_turns_json()) {
        const std::string id = turn.value("stable_id", "");
        if (!id.empty()) ids.push_back(id);
    }
    const json rec = host_record_from_rag();
    const std::string host_id = rec.value("stable_id", "");
    if (!host_id.empty()) ids.push_back(host_id);
    try {
        const json recent = memory::get_recent(25);
        for (const auto& thought : recent.value("thoughts", json::array())) {
            const std::string id = thought.value("stable_id", "");
            if (!id.empty()) ids.push_back(id);
        }
    } catch (const std::exception&) {
    }
    std::sort(ids.begin(), ids.end());
    ids.erase(std::unique(ids.begin(), ids.end()), ids.end());
    return ids;
}

static bool looks_like_card_id(const std::string& tok) {
    if (tok.size() < 8 || tok.size() > 64) return false;
    for (unsigned char ch : tok) {
        if (std::isxdigit(ch) == 0) return false;
    }
    return true;
}

static std::string extract_named_card_id(const std::string& text) {
    std::string best;
    std::string cur;
    auto flush = [&]() {
        if (looks_like_card_id(cur) && cur.size() >= best.size()) best = cur;
        cur.clear();
    };
    for (unsigned char ch : text) {
        if (std::isxdigit(ch) != 0) {
            cur.push_back(static_cast<char>(std::tolower(ch)));
        } else {
            flush();
        }
    }
    flush();
    return best;
}

static std::string render_named_card_note(const json& doc) {
    std::ostringstream out;
    out << "Named Golden Record (cite this; do not invent a name):\n";
    out << "status=" << doc.value("status", "") << " sector="
        << doc.value("sector", "") << " kind=" << doc.value("kind", "")
        << "\nstable_id=" << doc.value("stable_id", "") << "\n";
    std::string body = doc.value("content", doc.value("label", ""));
    if (body.size() > 800) {
        body.resize(800);
        body += "...";
    }
    out << body;
    return out.str();
}

static std::string lookup_named_card_note(
    const std::string& id,
    godbrain_rag::Client& client) {
    if (id.empty()) return "";
    json doc;
    std::string err;
    if (client.document(id, doc, err)) {
        return render_named_card_note(doc);
    }
    json graph;
    if (client.graph(250, graph, err)) {
        std::vector<std::string> hits;
        for (const auto& node : graph.value("nodes", json::array())) {
            const std::string sid = node.value("stable_id", "");
            if (sid.empty()) continue;
            if (ids_equal_ignore_case(sid, id) || id_has_prefix(sid, id)) {
                hits.push_back(sid);
            }
        }
        std::sort(hits.begin(), hits.end());
        hits.erase(std::unique(hits.begin(), hits.end()), hits.end());
        if (hits.size() == 1 && !ids_equal_ignore_case(hits[0], id) &&
            client.document(hits[0], doc, err)) {
            return render_named_card_note(doc);
        }
    }
    try {
        const json recent = memory::get_recent(25);
        for (const auto& thought : recent.value("thoughts", json::array())) {
            const std::string sid = thought.value("stable_id", "");
            if (!ids_equal_ignore_case(sid, id) && !id_has_prefix(sid, id)) {
                continue;
            }
            json fake = {
                {"status", thought.value("status", "")},
                {"sector", thought.value("sector", "")},
                {"kind", thought.value("kind", "")},
                {"stable_id", sid},
                {"content", thought.value("label", "")},
            };
            return render_named_card_note(fake);
        }
    } catch (const std::exception&) {
    }
    for (const auto& turn : last_oracle_turns_json()) {
        const std::string sid = turn.value("stable_id", "");
        if (!ids_equal_ignore_case(sid, id) && !id_has_prefix(sid, id)) {
            continue;
        }
        json fake = {
            {"status", turn.value("status", "candidate")},
            {"sector", "oracle"},
            {"kind", "oracle"},
            {"stable_id", sid},
            {"content",
             std::string("Q: ") + turn.value("question", "") + "\nA: " +
                 turn.value("answer", "")},
        };
        return render_named_card_note(fake);
    }
    return "";
}

static std::string resolve_judgment_id(const std::string& raw, std::string& error) {
    error.clear();
    std::string id = raw;
    while (!id.empty() && std::isspace(static_cast<unsigned char>(id.front()))) {
        id.erase(id.begin());
    }
    while (!id.empty() && std::isspace(static_cast<unsigned char>(id.back()))) {
        id.pop_back();
    }
    if (id.empty()) {
        error = "id required";
        return "";
    }
    if (id.size() == 4 &&
        (id[0] == 'l' || id[0] == 'L') &&
        (id[1] == 'a' || id[1] == 'A') &&
        (id[2] == 's' || id[2] == 'S') &&
        (id[3] == 't' || id[3] == 'T')) {
        try {
            const std::string last = ensure_last_oracle_id();
            if (last.empty()) {
                error = "no complete Oracle turn on disk";
                return "";
            }
            return last;
        } catch (const std::exception& err) {
            error = err.what();
            return "";
        }
    }
    const auto known = known_judgment_ids();
    for (const auto& known_id : known) {
        if (ids_equal_ignore_case(known_id, id)) return known_id;
    }
    if (id.size() < 8) return id;
    std::vector<std::string> matches;
    for (const auto& known_id : known) {
        if (id_has_prefix(known_id, id)) matches.push_back(known_id);
    }
    std::sort(matches.begin(), matches.end());
    matches.erase(std::unique(matches.begin(), matches.end()), matches.end());
    if (matches.size() == 1) return matches[0];
    if (matches.size() > 1) {
        error = "ambiguous id prefix " + id;
        return "";
    }
    return id;
}

static void handle_doors(const httplib::Request&, httplib::Response& res) {
    const std::string lb = "http://127.0.0.1:8083";
    json loopback = {
        {"brief", lb + "/api/brief"},
        {"vram", lb + "/api/vram"},
        {"heal", lb + "/api/heal"},
        {"sre", lb + "/api/sre"},
        {"status", lb + "/api/status"},
        {"last", lb + "/api/last"},
        {"doors", lb + "/api/doors"},
        {"desk", lb + "/api/desk"},
        {"pending", lb + "/api/pending"},
        {"last_edit", lb + "/api/last-edit"},
        {"host_snap", lb + "/api/host-snap"},
        {"chain", lb + "/api/chain"},
        {"events", lb + "/api/events"},
        {"remember", lb + "/api/remember"},
        {"librarian", lb + "/api/librarian"},
        {"observe", lb + "/api/observe"},
        {"judge", lb + "/api/judge"},
    };
    const json tail = telemetry::get_tailscale();
    const std::string ip = tail.value("ip", "");
    json ts = {
        {"up", tail.value("up", false)},
        {"reason", tail.value("reason", "")},
        {"bound", tailscale_door_bound_to(ip)},
        {"ip", ip},
    };
    if (!ip.empty() && tail.value("up", false)) {
        const std::string base = "http://" + ip + ":8083";
        ts["brief"] = base + "/api/brief";
        ts["vram"] = base + "/api/vram";
        ts["heal"] = base + "/api/heal";
        ts["sre"] = base + "/api/sre";
        ts["status"] = base + "/api/status";
        ts["last"] = base + "/api/last";
        ts["doors"] = base + "/api/doors";
        ts["desk"] = base + "/api/desk";
        ts["pending"] = base + "/api/pending";
        ts["last_edit"] = base + "/api/last-edit";
        ts["host_snap"] = base + "/api/host-snap";
        ts["chain"] = base + "/api/chain";
        ts["events"] = base + "/api/events";
        ts["remember"] = base + "/api/remember";
        ts["librarian"] = base + "/api/librarian";
        ts["observe"] = base + "/api/observe";
        ts["judge"] = base + "/api/judge";
    }
    json body = {
        {"kernel", true},
        {"writes_need_token", !g_api_token.empty()},
        {"slots", 1},
        {"loopback", loopback},
        {"tailscale", ts},
    };
    const std::string dumped = body.dump(2);
    body["response"] = dumped;
    const std::string path = get_exe_dir() + "\\..\\..\\logs\\last-doors.json";
    const std::string tmp = path + ".tmp";
    {
        std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
        if (out) {
            out << dumped;
            out.flush();
        }
    }
    MoveFileExA(tmp.c_str(), path.c_str(),
                MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH);
    res.set_content(body.dump(), "application/json");
}

static json load_mouth() {
    json mouth = {{"engine", "coli"}, {"label", "coli"}, {"model", ""}};
    const std::string path = get_exe_dir() + "\\..\\..\\logs\\mouth.txt";
    std::ifstream in(path, std::ios::binary);
    if (!in) return mouth;
    std::string line;
    std::getline(in, line);
    while (!line.empty() && (line.back() == '\r' || line.back() == '\n' ||
                             line.back() == ' ')) {
        line.pop_back();
    }
    if (line.empty()) return mouth;
    const auto space = line.find(' ');
    const std::string engine =
        ascii_lower_copy(space == std::string::npos ? line : line.substr(0, space));
    const std::string model =
        space == std::string::npos ? "" : line.substr(space + 1);
    if (engine.find("llama") != std::string::npos) {
        mouth["engine"] = "llama-server";
        mouth["label"] = "llama";
    } else {
        mouth["engine"] = engine;
        mouth["label"] = engine;
    }
    mouth["model"] = model;
    const auto thinking = load_thinking_preference();
    mouth["thinking"] = thinking.enabled;
    mouth["reasoning_effort"] = thinking.effort.empty() ? "default" : thinking.effort;
    if (!thinking.error.empty()) mouth["thinking_error"] = thinking.error;
    mouth["paused"] = mouth_paused();
    return mouth;
}

static std::string thinking_state_path() {
    return repo_root_from_exe() + "\\logs\\thinking.txt";
}

static ThinkingPreference load_thinking_preference() {
    return read_thinking_preference(thinking_state_path());
}

static bool write_thinking_enabled(bool on) {
    const std::string path = thinking_state_path();
    const std::string tmp = path + ".tmp";
    {
        std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
        if (!out) return false;
        out << (on ? "on\n" : "off\n");
        out.flush();
        if (!out) return false;
    }
    return MoveFileExA(tmp.c_str(), path.c_str(),
                       MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH) != 0;
}

static json gpu_desk() {
    json plan = telemetry::plan_colibri_vram();
    const json mouth = load_mouth();
    plan["slots"] = 1;
    plan["mouth_label"] = mouth.value("label", "");
    plan["mouth_model"] = mouth.value("model", "");
    plan["worker"] = "EXL3 on :8888";
    plan["next"] = "one generate";
    return plan;
}

static int count_txt_files(const std::string& dir) {
    int n = 0;
    WIN32_FIND_DATAA fd{};
    const HANDLE find = FindFirstFileA((dir + "\\*.txt").c_str(), &fd);
    if (find == INVALID_HANDLE_VALUE) return 0;
    do {
        if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) continue;
        ++n;
    } while (FindNextFileA(find, &fd));
    FindClose(find);
    return n;
}

static json inbox_desk() {
    const std::string root = get_exe_dir() + "\\..\\..\\inbox";
    return {
        {"waiting", count_txt_files(root)},
        {"failed", count_txt_files(root + "\\failed")},
    };
}

static json load_heal_last() {
    const std::string path = get_exe_dir() + "\\..\\..\\logs\\heal-last.json";
    std::ifstream in(path, std::ios::binary);
    if (!in) return json::object();
    try {
        return json::parse(in);
    } catch (const json::exception&) {
        return json::object();
    }
}

static json load_last_edit() {
    const std::string path = get_exe_dir() + "\\..\\..\\logs\\last-edit-result.json";
    std::ifstream in(path, std::ios::binary);
    if (!in) return json::object();
    try {
        return json::parse(in);
    } catch (const json::exception&) {
        return json::object();
    }
}

static json load_last_desk_test() {
    const std::string path = get_exe_dir() + "\\..\\..\\logs\\last-desk-test.json";
    std::ifstream in(path, std::ios::binary);
    if (!in) return json::object();
    try {
        return json::parse(in);
    } catch (const json::exception&) {
        return json::object();
    }
}

static json heal_status_body() {
    json rag = json::object();
    httplib::Client rag_client("127.0.0.1", 8084);
    rag_client.set_connection_timeout(0, 200000);
    rag_client.set_read_timeout(1, 0);
    bool rag_up = false;
    bool rag_ready = false;
    if (const auto probe = rag_client.Get("/health")) {
        rag_up = true;
        try {
            rag = json::parse(probe->body);
            rag_ready = rag.value("ready", false);
        } catch (const json::exception&) {
        }
    }
    const json coli = coli_serve_status();
    const json exl3 = exl3_desk();
    const bool coli_up = coli.value("up", false);
    const bool exl3_up = exl3.value("up", false);
    const bool exl3_busy = exl3_up ? exl3_health_busy() : false;
    const bool mouth_up = coli_up || exl3_up;
    const bool mouth_busy = coli_up ? coli.value("busy", false) : exl3_busy;
    const json last = load_heal_last();
    const int age_min = file_age_minutes(
        get_exe_dir() + "\\..\\..\\logs\\heal-last.json");
    return {
        {"playbook", "host-listeners"},
        {"live",
         {{"kernel", true},
          {"rag", rag_up},
          {"rag_ready", rag_ready},
          {"coli", coli_up},
          {"coli_busy", coli.value("busy", false)},
          {"exl3", exl3_up},
          {"exl3_busy", exl3_busy},
          {"mouth", mouth_up},
          {"mouth_busy", mouth_busy}}},
        {"last", last},
        {"age_min", age_min},
    };
}

static void handle_heal(const httplib::Request&, httplib::Response& res) {
    json heal = heal_status_body();
    const json live = heal.value("live", json::object());
    const json last = heal.value("last", json::object());
    std::ostringstream reply;
    reply << "playbook=host-listeners (never kills)\n"
          << "live kernel=" << (live.value("kernel", false) ? "up" : "down")
          << " rag=" << (live.value("rag", false) ? "up" : "down")
          << " mouth="
          << (live.value("mouth", live.value("coli", false))
                  ? (live.value("mouth_busy", live.value("coli_busy", false))
                         ? "busy"
                         : "serve")
                  : "down")
          << "\n";
    if (last.empty()) {
        reply << "no heal run recorded yet. Watch-GodBrain writes logs/heal-last.json";
    } else {
        const int age = heal.value("age_min", -1);
        reply << "last ok=" << (last.value("ok", false) ? "true" : "false")
              << " mouth=" << (last.value("mouth", false) ? "up" : "down")
              << " tail="
              << (last.value("tailscale", false) ? "100.x" : "off")
              << " cs2="
              << (last.value("cs2_sleep", false) ? "sleep" : "idle");
        if (age > 20) {
            reply << " age=stale/" << age << "m";
        } else if (age >= 0) {
            reply << " age=" << age << "m";
        }
        reply << " at=" << last.value("at", "") << "\n";
        const json needed = last.value("needed", json::array());
        reply << "needed=";
        if (needed.empty()) {
            reply << "(none)";
        } else {
            bool first = true;
            for (const auto& item : needed) {
                if (!first) reply << ",";
                first = false;
                if (item.is_string()) reply << item.get<std::string>();
            }
        }
        const json acted = last.value("acted", json::array());
        reply << "\nacted=";
        if (acted.empty()) {
            reply << "(none)";
        } else {
            bool first = true;
            for (const auto& item : acted) {
                if (!first) reply << ",";
                first = false;
                if (item.is_string()) reply << item.get<std::string>();
            }
        }
        const json diagnose = last.value("diagnose", json::object());
        if (!diagnose.empty()) {
            reply << "\nlayer=" << diagnose.value("layer", "?")
                  << " icmp="
                  << (diagnose.value("icmp_loopback", false) ? "ok" : "fail")
                  << " dns_self="
                  << (diagnose.value("dns_self", false) ? "ok" : "fail")
                  << " nic_tcpip="
                  << (diagnose.value("nic_tcpip", false) ? "ok" : "fail")
                  << " rag="
                  << (last.value("rag_ready", diagnose.value("rag_ready", false))
                          ? "ready"
                          : "unready")
                  << " sre="
                  << last.value("sre_diagnose", "none");
            const bool last_ok = last.value("ok", false);
            const bool last_rag = last.value("rag_ready", diagnose.value("rag_ready", false));
            const bool last_mouth = last.value("mouth_ready", last.value("mouth", false));
            const bool cs2sleep = last.value("cs2_sleep", false);
            const bool mouth_alive = live.value("mouth", false) ||
                live.value("exl3", false) ||
                process_running_ci(L"llama-server.exe") ||
                process_running_ci(L"coli.exe");
            const bool lie = last_ok &&
                ((last_rag && !live.value("rag_ready", live.value("rag", false))) ||
                 (last_mouth && !mouth_alive && !cs2sleep && !mouth_paused()));
            reply << " match=" << (lie ? "lie" : "live");
        }
        const json inbox = inbox_desk();
        reply << "\ninbox=" << inbox.value("waiting", 0);
        const int failed = inbox.value("failed", 0);
        if (failed > 0) reply << " failed=" << failed;
        if (last.contains("inbox") && last["inbox"].is_object()) {
            if (last["inbox"].value("acted", false)) reply << " acted";
            const std::string skip = last["inbox"].value("skip", "");
            if (!skip.empty()) reply << " skip=" << skip;
        }
    }
    const std::string text = reply.str();
    heal["response"] = text;
    const std::string path = get_exe_dir() + "\\..\\..\\logs\\last-heal.txt";
    const std::string tmp = path + ".tmp";
    {
        std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
        if (out) {
            out << text;
            out.flush();
        }
    }
    MoveFileExA(tmp.c_str(), path.c_str(),
                MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH);
    append_core_event("heal", text.substr(0, 120));
    res.set_content(heal.dump(), "application/json");
}

static void handle_sre(const httplib::Request&, httplib::Response& res) {
    const json last = load_heal_last();
    const json diagnose = last.value("diagnose", json::object());
    std::ostringstream reply;
    reply << "sre=diagnose-only (never --ask, never GO)\n"
          << "layer=" << diagnose.value("layer", "?")
          << " sre=" << last.value("sre_diagnose", "none")
          << " heal_ok=" << (last.value("ok", false) ? "true" : "false")
          << "\n";
    const std::string snap_path =
        get_exe_dir() + "\\..\\..\\logs\\last-sre-diagnose.txt";
    std::ifstream in(snap_path, std::ios::binary);
    std::string snap;
    if (in) {
        snap.assign(std::istreambuf_iterator<char>(in),
                    std::istreambuf_iterator<char>());
    }
    if (snap.empty()) {
        reply << "no last-sre-diagnose.txt (Heal only runs --diagnose when layer is down)";
    } else {
        if (snap.size() > 2500) {
            snap.resize(2500);
            snap += "\n[truncated]";
        }
        reply << snap;
    }
    const std::string text = reply.str();
    json body = {
        {"playbook", "sre-diagnose"},
        {"layer", diagnose.value("layer", "")},
        {"sre_diagnose", last.value("sre_diagnose", "")},
        {"heal_ok", last.value("ok", false)},
        {"response", text},
    };
    const std::string path = get_exe_dir() + "\\..\\..\\logs\\last-sre.txt";
    const std::string tmp = path + ".tmp";
    {
        std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
        if (out) {
            out << text;
            out.flush();
        }
    }
    MoveFileExA(tmp.c_str(), path.c_str(),
                MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH);
    res.set_content(body.dump(), "application/json");
}

using ColiTokenFn = std::function<void(const std::string&)>;
using ColiPingFn = std::function<void()>;

static std::string strip_coli_reply(std::string combined) {
    if (combined.compare(0, 6, "Error:") == 0) return combined;
    std::string final_answer = combined;
    const size_t ans_idx = combined.rfind("Answer:");
    const size_t prof_idx = combined.rfind("PROFILO");
    const size_t prof_en_idx = combined.rfind("PROFILE");
    if (ans_idx != std::string::npos) {
        final_answer = combined.substr(ans_idx + 7);
        size_t end_idx = final_answer.find("PROFILE");
        if (end_idx == std::string::npos) end_idx = final_answer.find("PROFILO");
        if (end_idx != std::string::npos) {
            final_answer = final_answer.substr(0, end_idx);
        }
    } else {
        const size_t marker = prof_idx != std::string::npos ? prof_idx : prof_en_idx;
        if (marker != std::string::npos) {
            const size_t start = combined.rfind('\n', marker);
            if (start != std::string::npos) {
                const size_t prev = combined.rfind('\n', start - 1);
                if (prev != std::string::npos) {
                    final_answer = combined.substr(prev + 1, start - prev - 1);
                } else {
                    final_answer = combined.substr(0, start);
                }
            }
        }
        // Serve replies have no PROFILE wrapper. Keep the full stitched
        // answer. The old last-500 trim ate auto-continued tank text.
    }
    const auto first = final_answer.find_first_not_of(" \n\r\t");
    if (first == std::string::npos) return "No response.";
    final_answer.erase(0, first);
    const auto last = final_answer.find_last_not_of(" \n\r\t");
    if (last != std::string::npos) final_answer.erase(last + 1);
    return final_answer.empty() ? "No response." : final_answer;
}

std::string run_colibri_serve(
    const std::string& system,
    const std::string& user,
    ColiTokenFn on_token = {},
    ColiPingFn on_ping = {},
    const std::string& prior_user = {},
    const std::string& prior_assistant = {},
    std::string* spoken = nullptr,
    const std::string& tool_hint = {},
    const char* serve_host = kColibriServeHost,
    int serve_port = kColibriServePort,
    const std::string& serve_model = {},
    bool exl3_mouth = false,
    const std::function<bool(bool)>& restart_mouth = maybe_restart_mouth,
    const godbrain_rag::Client* skill_client = nullptr,
    local_tools::ToolMode tool_mode = local_tools::ToolMode::Legacy,
    json* request_receipt = nullptr,
    bool protected_reads_authorized = false,
    const local_tools::RequestScope* memory_scope = nullptr) {
    const auto load_chain = [&]() { return memory_scope ? json::object() : ::load_chain(); };
    const auto save_chain = [&](const auto&... args) {
        if (!memory_scope) ::save_chain(args...);
    };
    const auto chain_is_cancelled = [&](const std::string& goal) {
        return !memory_scope && ::chain_is_cancelled(goal);
    };
    const std::string chain_goal = tool_hint.empty() ? user : tool_hint;
    if (tool_mode == local_tools::ToolMode::Legacy || is_continue_command(chain_goal)) {
        const json previous = load_chain();
        if (previous.value("status", "") == "running" &&
            (is_continue_command(chain_goal) ||
             browser_evidence::keccak_hex(chain_goal) == previous.value("goal_hash", ""))) {
            const auto saved_mode = previous.value("tool_mode", "legacy");
            if (saved_mode == "research" && tool_mode != local_tools::ToolMode::Answer) {
                tool_mode = local_tools::ToolMode::Research;
            }
            else if (saved_mode == "answer") tool_mode = local_tools::ToolMode::Answer;
        }
    }
    json local_receipt;
    const bool read_only = local_tools::read_only_mode(tool_mode);
    json& receipt = request_receipt ? *request_receipt : local_receipt;
    receipt = {{"tool_mode", local_tools::tool_mode_name(tool_mode)},
               {"tool_attempts", json::array()}, {"steered_notes", json::array()},
               {"answer_retry", false},
               {"output_requests", json::array()}, {"verification", "not_run"}};
    local_tools::RequestScope scope = memory_scope ? *memory_scope : local_tools::RequestScope{};
    scope.mode = tool_mode;
    scope.operator_text = chain_goal;
    scope.protected_reads_authorized = protected_reads_authorized;
    scope.privileged_tools_authorized = protected_reads_authorized;
    if (!memory_scope && protected_reads_authorized &&
        (tool_mode == local_tools::ToolMode::Fix || tool_mode == local_tools::ToolMode::Research)) {
        scope.shared_memory_authorized = true;
        scope.memory_scope = "technical";
        scope.memory_thread = "desk";
    }
    scope.is_cancelled = [&] { return chain_is_cancelled(chain_goal); };
    httplib::Client client(serve_host, serve_port);
    client.set_connection_timeout(0, 500000);
    client.set_write_timeout(15, 0);
    client.set_max_timeout(kColiChunkTimeoutMs);
    client.set_follow_location(false);

    const std::string model = [&]() {
        if (!serve_model.empty()) return serve_model;
        const std::string override_model = read_env("GODBRAIN_COLIBRI_MODEL");
        return override_model.empty() ? std::string("glm-5.2-colibri") : override_model;
    }();
    json messages = json::array({json{{"role", "system"}, {"content", system}}});
    if (!prior_user.empty() && !prior_assistant.empty()) {
        messages.push_back(json{{"role", "user"}, {"content", prior_user}});
        messages.push_back(
            json{{"role", "assistant"}, {"content", prior_assistant}});
    }
    messages.push_back(json{{"role", "user"}, {"content", user}});
    json base_messages = messages;
    httplib::Headers headers = {{"Accept", "text/event-stream"}};
    const std::string key = read_env("GODBRAIN_COLIBRI_KEY");
    const std::string coli_key = key.empty() ? read_env("COLI_API_KEY") : key;
    if (!coli_key.empty()) {
        headers.emplace("Authorization", "Bearer " + coli_key);
    }

    const bool llama_mouth = load_mouth().value("label", "") == "llama";
    // EXL3 on :8888 is the tool mouth while Gemma is paused. Same flatten
    // loop as llama. Do not recycle llama-server between hops.
    const bool tool_mouth = llama_mouth || exl3_mouth;
    const auto thinking = memory_scope ? ThinkingPreference{false, "", ""} : load_thinking_preference();
    json reasoning_models;
    const std::string apply_src = tool_hint.empty() ? user : tool_hint;
    // /api/aai and non-/edit Fix requests use native OpenAI tools, never legacy /edit *** APPLY continuation.
    const bool apply_cont = !memory_scope && wants_apply_continue(system, apply_src, tool_mode);
    // Colibri pings empty deltas every ~10s during prefill. llama.cpp does
    // not; a 60s read timeout on a tools prefill looks like "no body".
    client.set_read_timeout(tool_mouth ? 180 : 60, 0);
    const int chunk_tokens = tool_mouth ? kLlamaChunkTokens : kColiChunkTokens;
    const int max_chunks = tool_mouth ? kLlamaMaxChunks : kColiMaxChunks;

    std::string assembled;
    std::string last_reason;
    std::string last_tool_out;
    bool answer_retry = false;
    const bool native_tools =
        tool_mouth && !apply_cont &&
        !local_tools::looks_like_no_tools(tool_hint.empty() ? user : tool_hint);
    {
        std::ofstream dbg(
            (repo_root_from_exe() + "\\logs\\last-tool-hop.txt").c_str(),
            std::ios::trunc);
        dbg << "llama=" << llama_mouth << " exl3=" << exl3_mouth
            << " port=" << serve_port << " native=" << native_tools
            << " yolo=" << local_tools::yolo_active()
            << " mode=" << local_tools::tool_mode_name(tool_mode)
            << " user_len=" << user.size() << "\n";
    }
    // llama.cpp CUDA IMA is KV reuse after role:tool, not "12B cannot
    // think twice." Flatten tool output into a fresh user turn, cache_prompt
    // false, never send role:tool back. Hops before the last keep the
    // tools schema even after the ledger is non-empty. Last round is
    // speak-only.
    std::string tool_ledger;
    std::vector<std::string> research_results;
    int chain_hops = 0;
    // A pasted crash plus "fix" gets the long loop. YOLO stays off, so
    // elevate and git push stay denied. Eight rounds: seven can run tools,
    // the last only talks. A passing rerun after a crash ends it sooner.
    const bool fix_job = native_tools && !read_only &&
                         looks_like_fix_job(chain_goal);
    int max_tool_rounds =
        native_tools ? ((scope.shared_memory_authorized ||
                         tool_mode == local_tools::ToolMode::Research ||
                         tool_mode == local_tools::ToolMode::Fix) ? 8 :
                        ((local_tools::yolo_active() || fix_job) ? 8 : 3)) : 1;
    if (fix_job && !base_messages.empty() &&
        base_messages.back().value("role", "") == "user") {
        const std::string note =
            "\n\nFix job. Stay on this crash. Read the site, write a small "
            "repro, run it, change the code, run once more. When the test "
            "stays up, report the path and stop. Do not start a new project. "
            "Do not open a PR.";
        base_messages.back()["content"] =
            base_messages.back().value("content", "") + note;
        messages = base_messages;
    }
    bool hops_ok = true;
    ChainEvidence evidence;
    evidence.task_id = mint_chain_id();
    evidence.attempt_id = mint_chain_id();
    evidence.tool_mode = local_tools::tool_mode_name(tool_mode);
    {
        const json prev_ch = load_chain();
        if (prev_ch.value("status", "") == "running" &&
            (browser_evidence::keccak_hex(chain_goal) == prev_ch.value("goal_hash", "") ||
             chain_goal == prev_ch.value("goal", "") ||
             is_continue_command(chain_goal))) {
            hops_ok = prev_ch.value("hop_ok", true);
            evidence.task_id = prev_ch.value("id", evidence.task_id);
            evidence.history_complete = false;
        }
    }
    ActiveSteerGuard steer_guard(max_tool_rounds > 1 ? evidence.task_id : std::string());
    const ULONGLONG turn_start_ms = GetTickCount64();
    const auto finalize_telemetry = [&]() {
        uint64_t prompt_tokens = 0;
        uint64_t completion_tokens = 0;
        uint64_t model_wall_ms = 0;
        uint64_t tool_wall_ms = 0;
        bool usage_available = false;
        if (receipt.contains("output_requests") && receipt["output_requests"].is_array()) {
            for (const auto& req_row : receipt["output_requests"]) {
                if (!req_row.is_object()) continue;
                model_wall_ms += req_row.value("wall_ms", static_cast<uint64_t>(0));
                if (req_row.value("usage_available", false)) {
                    usage_available = true;
                    prompt_tokens += req_row.value("prompt_tokens", static_cast<uint64_t>(0));
                    completion_tokens += req_row.value("completion_tokens", static_cast<uint64_t>(0));
                }
            }
        }
        for (const auto& tool_row : evidence.results) {
            if (tool_row.is_object()) {
                tool_wall_ms += tool_row.value("wall_ms", static_cast<uint64_t>(0));
            }
        }
        const uint64_t total_wall_ms = static_cast<uint64_t>(GetTickCount64() - turn_start_ms);
        double tok_per_sec = 0.0;
        if (usage_available && completion_tokens > 0 && model_wall_ms > 0) {
            const uint64_t tenths =
                (completion_tokens * 10000ULL + (model_wall_ms / 2ULL)) / model_wall_ms;
            tok_per_sec = static_cast<double>(tenths) / 10.0;
        }
        receipt["telemetry"] = {
            {"wall_ms", total_wall_ms},
            {"model_wall_ms", model_wall_ms},
            {"tool_wall_ms", tool_wall_ms},
            {"model_requests", receipt["output_requests"].size()},
            {"prompt_tokens", prompt_tokens},
            {"completion_tokens", completion_tokens},
            {"usage_available", usage_available},
            {"tok_per_sec", tok_per_sec},
        };
    };
    const auto fail_reply = [&](const std::string& error, const std::string& reason) {
        receipt["answer_error_reason"] = reason;
        finalize_telemetry();
        if (chain_hops > 0 || !tool_ledger.empty()) {
            evidence.model_requests = receipt["output_requests"];
            save_chain(chain_goal, tool_ledger, error, chain_hops,
                       "final", false, &evidence);
        }
        if (spoken) *spoken = error;
        return error;
    };
    const auto no_final_answer = [&](const std::string& reason) {
        return fail_reply(
            reason == "length"
                ? "Error: model reached the output limit without a final answer."
                : "Error: model returned no final answer.",
            reason.empty() ? "empty_completion" : reason);
    };
    bool unused49_seen = false;
    const json tool_defs =
        native_tools ? local_tools::openai_tool_defs_for(chain_goal, tool_mode, scope.shared_memory_authorized, scope.exec_tool_authorized)
                     : json::array();
    const std::string hop_hint0 = chain_goal;
    if (!fix_job && !read_only &&
        tool_mode != local_tools::ToolMode::Fix &&
        tool_mouth && native_tools && !local_tools::yolo_active() &&
        local_tools::looks_like_local_fs_ask(hop_hint0) &&
        !local_tools::looks_like_list_only_ask(hop_hint0)) {
        std::string seed = local_tools::analysis_observe(hop_hint0);
        if (seed.empty()) seed = local_tools::complete_fs_listing(hop_hint0, "");
        hops_ok = append_tool_context(tool_ledger, seed) && hops_ok;
        last_tool_out = tool_ledger;
        chain_hops = 1;
        messages = base_messages;
        messages.push_back(json{
            {"role", "user"},
            {"content",
             std::string("Kernel repo map (observe, not a listing):\n") + tool_ledger +
                 "\n\nOperator question:\n" + hop_hint0 +
                 "\nWrite Z as a technical note: what is live, leftovers, "
                 "what is next. Sentences. If you still need a granted file, "
                 "call read_local_file with args limit=40. Else answer Z. "
                 "Identities hold: 1+2=3, never 4. Do not dump dir. Do not "
                 "invent a persona file."}});
        std::cout << "[TOOLS] kernel observe (" << seed.size()
                  << " bytes) then hop" << std::endl;
    }
    for (int tool_round = 0; tool_round < max_tool_rounds; ++tool_round) {
    if (tool_round > 0 && spoken) spoken->clear();
    assembled.clear();
    last_reason.clear();
    json tool_acc = json::array();
    bool use_tools = !answer_retry &&
        tools_schema_on_round(native_tools, tool_round, max_tool_rounds);
    const auto retry_answer = [&](const std::string& reason) {
        if (answer_retry) return false;
        answer_retry = true;
        receipt["answer_retry"] = true;
        receipt["answer_retry_reason"] = reason;
        assembled.clear();
        if (spoken) spoken->clear();
        use_tools = false;
        messages.push_back(json{
            {"role", "user"},
            {"content", "The previous attempt did not produce a usable final answer "
                        "and was discarded. Give a concise final answer from the supplied "
                        "observations. Distinguish inspected facts from failed or unproved "
                        "evidence. State what is unknown. Do not repeat reads or call tools."}});
        return true;
    };
    for (int chunk = 0; chunk < max_chunks; ++chunk) {
        json body = {
            {"model", model},
            {"stream", true},
            {"max_tokens", chunk_tokens},
            {"messages", messages},
        };
        if (tool_mouth) {
            // Tool rounds and /edit stay off, regardless of the saved effort.
            const bool force_off = use_tools || apply_cont || answer_retry;
            if (!force_off && thinking.enabled && (exl3_mouth || !thinking.effort.empty()) &&
                reasoning_models.is_null()) {
                const auto response = client.Get("/v1/models");
                if (!response || response->status != 200) {
                    return fail_reply(
                        "Error: could not check reasoning capabilities. No reasoning generation was sent.",
                        "reasoning_capabilities");
                }
                try {
                    reasoning_models = json::parse(response->body);
                } catch (const json::exception&) {
                    return fail_reply(
                        "Error: invalid reasoning capabilities. No reasoning generation was sent.",
                        "reasoning_capabilities");
                }
            }
            std::string thinking_error;
            if (!configure_thinking_request(body, thinking, force_off, reasoning_models, thinking_error)) {
                return fail_reply("Error: " + thinking_error, "reasoning_configuration");
            }
            if (exl3_mouth && !force_off && thinking.enabled &&
                !configure_exl3_thinking_budget(body, reasoning_models, thinking_error)) {
                return fail_reply("Error: " + thinking_error, "reasoning_configuration");
            }
            if (answer_retry) {
                body["max_tokens"] = 4096;
                body["tool_choice"] = "none";
            }
            // cache_prompt is llama.cpp. EXL3 ignores it; omit so the
            // server does not have to.
            if (llama_mouth) body["cache_prompt"] = false;
        }
        if (use_tools) {
            body["tools"] = tool_defs;
            body["tool_choice"] = "auto";
            body["parse_tool_calls"] = true;
            body["parallel_tool_calls"] = true;
        }
        receipt["output_requests"].push_back({
            {"max_tokens", body.at("max_tokens")}, {"tools", use_tools},
            {"answer_retry", answer_retry}});
        std::string piece;
        std::string reasoning_piece;
        std::string sse_buf;
        std::string finish_reason;
        json req_usage;
        bool heading_loop = false;
        const ULONGLONG req_start_ms = GetTickCount64();
        const auto record_completion = [&](const std::string& content, int status) {
            auto& output = receipt["output_requests"].back();
            output["http_status"] = status;
            output["finish_reason"] = finish_reason;
            output["content_bytes"] = content.size();
            output["reasoning_bytes"] = reasoning_piece.size();
            output["tool_calls"] = tool_acc.size();
            output["generation_loop"] = heading_loop;
            output["wall_ms"] = static_cast<uint64_t>(GetTickCount64() - req_start_ms);
            if (req_usage.is_object()) {
                uint64_t ptok = 0;
                uint64_t ctok = 0;
                bool has_tok = false;
                if (req_usage.contains("prompt_tokens") && req_usage["prompt_tokens"].is_number() &&
                    req_usage["prompt_tokens"].get<double>() >= 0.0) {
                    ptok = static_cast<uint64_t>(req_usage["prompt_tokens"].get<double>());
                    has_tok = true;
                }
                if (req_usage.contains("completion_tokens") && req_usage["completion_tokens"].is_number() &&
                    req_usage["completion_tokens"].get<double>() >= 0.0) {
                    ctok = static_cast<uint64_t>(req_usage["completion_tokens"].get<double>());
                    has_tok = true;
                }
                if (has_tok) {
                    output["usage_available"] = true;
                    output["prompt_tokens"] = ptok;
                    output["completion_tokens"] = ctok;
                }
            }
        };
        const DWORD tick = GetTickCount();
        g_coli_job_started_ms.store(tick == 0 ? 1 : tick, std::memory_order_relaxed);
        if (use_tools && tool_mouth) {
            body["stream"] = false;
            httplib::Headers json_headers = headers;
            json_headers.erase("Accept");
            json_headers.emplace("Accept", "application/json");
            const auto response = client.Post(
                "/v1/chat/completions", json_headers, body.dump(),
                "application/json");
            record_completion("", response ? response->status : 0);
            if (!response) {
                std::string err;
                if (exl3_mouth) {
                    err = "Error: EXL3 on :8888 returned no body. Ask again. "
                          "Gemma stays paused.";
                } else {
                    restart_mouth(false);
                    err = colibri_serve_up()
                              ? "Error: llama-server returned no body (cut or timeout). "
                                "Ask again. Not Colibri."
                              : "Error: llama-server CUDA abort or :8000 died. "
                                "Starting it. Ask again in about a minute. "
                                "Not Colibri, not GLM paging.";
                }
                if (!last_tool_out.empty()) err = last_tool_out + "\n" + err;
                return fail_reply(err, "transport_error");
            }
            if (response->status != 200) {
                return fail_reply(
                    std::string(exl3_mouth ? "Error: EXL3 HTTP "
                                          : "Error: llama-server HTTP ") +
                        std::to_string(response->status), "http_error");
            }
            try {
                const json parsed = json::parse(response->body);
                if (parsed.contains("usage") && parsed["usage"].is_object()) {
                    req_usage = parsed["usage"];
                }
                const auto& choice = parsed.at("choices").at(0);
                const auto& msg = choice.at("message");
                if (choice.contains("finish_reason") &&
                    choice["finish_reason"].is_string()) {
                    finish_reason = choice["finish_reason"].get<std::string>();
                }
                if (msg.contains("content") && msg["content"].is_string()) {
                    assembled = msg["content"].get<std::string>();
                }
                if (msg.contains("reasoning_content") && msg["reasoning_content"].is_string()) {
                    reasoning_piece = msg["reasoning_content"].get<std::string>();
                }
                if (unused49::contains(reasoning_piece)) unused49_seen = true;
                if (msg.contains("tool_calls") && msg["tool_calls"].is_array()) {
                    tool_acc = msg["tool_calls"];
                    if (!tool_acc.empty()) finish_reason = "tool_calls";
                }
                record_completion(assembled, response->status);
                if (trim_copy(assembled).empty() && tool_acc.empty()) {
                    if (read_only &&
                        retry_answer(finish_reason == "length" ? "output_limit" : "empty_completion")) {
                        --chunk;
                        continue;
                    }
                    if (unused49_seen && llama_mouth && !exl3_mouth) restart_mouth(true);
                    return no_final_answer(finish_reason);
                }
            } catch (const json::exception&) {
                receipt["output_requests"].back()["parse_error"] = true;
                return fail_reply(
                    exl3_mouth ? "Error: EXL3 on :8888 returned a malformed completion."
                               : "Error: llama-server returned a malformed completion.",
                    "malformed_completion");
            }
            last_reason = finish_reason;
            if (read_only && tool_acc.empty() &&
                (is_generation_loop(assembled) || finish_reason == "length")) {
                if (!retry_answer(is_generation_loop(assembled) ? "generation_loop" : "output_limit")) {
                    return no_final_answer("length");
                }
                --chunk;
                continue;
            }
            break;
        }
        const auto response = client.Post(
            "/v1/chat/completions", headers, body.dump(), "application/json",
            [&](const char* data, size_t len) {
                godbrain_coli::feed_sse(
                    sse_buf, data, len, piece,
                    (read_only || answer_retry) ? ColiTokenFn{} : on_token,
                    on_ping,
                    [&](const std::string& reason) { finish_reason = reason; },
                    spoken,
                    &tool_acc,
                    &reasoning_piece,
                    &req_usage);
                if (!use_tools &&
                    (is_generation_loop(piece) ||
                     is_generation_loop(reasoning_piece))) {
                    heading_loop = true;
                    return false;
                }
                return true;
            });
        record_completion(piece, response ? response->status : 0);
        if (heading_loop) {
            if (read_only) {
                if (!retry_answer("generation_loop")) {
                    const std::string error = "Error: model repeated its answer; no complete research answer was produced.";
                    return fail_reply(error, "generation_loop");
                }
                --chunk;
                continue;
            }
            if (unused49::contains(piece) ||
                unused49::contains(reasoning_piece)) unused49_seen = true;
            piece = sanitize_oracle_body(piece);
            if (is_resume_jail(piece)) {
                const size_t cut = piece.find("END>>");
                if (cut != std::string::npos) piece.resize(cut);
                piece = sanitize_oracle_body(piece);
            }
            piece = strip_replayed_prefix(assembled, piece);
            assembled += piece;
            break;
        }
        if (!response) {
            assembled += strip_replayed_prefix(assembled, sanitize_oracle_body(piece));
            if (assembled.empty()) {
                if (exl3_mouth) {
                    const std::string err =
                        "Error: EXL3 on :8888 returned no body. Ask again. "
                        "Gemma stays paused.";
                    return fail_reply(last_tool_out.empty() ? err : last_tool_out + "\n" + err,
                                      "transport_error");
                }
                if (llama_mouth) {
                    restart_mouth(false);
                    std::string err =
                        colibri_serve_up()
                            ? "Error: llama-server returned no body (cut or timeout). "
                              "Ask again. Not Colibri."
                            : "Error: llama-server CUDA abort or :8000 died. "
                              "Starting it. Ask again in about a minute. "
                              "Not Colibri, not GLM paging.";
                    if (!last_tool_out.empty()) {
                        return fail_reply(last_tool_out + "\n" + err, "transport_error");
                    }
                    return fail_reply(err, "transport_error");
                }
                return fail_reply(
                    "Error: Colibri serve did not finish in 1200s. "
                    "GLM-5.2 is paging experts off disk on 16 GB. "
                    "Wait until /status shows coli=serve (not busy) and ask again.",
                    "transport_error");
            }
            assembled += exl3_mouth
                             ? "\n[cut — EXL3 dropped mid-generate. Ask again. Gemma stays paused.]"
                             : (llama_mouth
                                    ? "\n[cut — mouth dropped mid-generate. Ask again, do not Continue.]"
                                    : "\n[cut — serve timed out, say continue]");
            return fail_reply(assembled, "transport_error");
        }
        if (response->status != 200) {
            assembled += piece;
            if (assembled.empty()) {
                if (exl3_mouth) {
                    return fail_reply("Error: EXL3 HTTP " + std::to_string(response->status),
                                      "http_error");
                }
                return fail_reply(
                    llama_mouth ? ("Error: llama-server HTTP " + std::to_string(response->status))
                                : ("Error: Colibri serve returned HTTP " + std::to_string(response->status)),
                    "http_error");
            }
            assembled += "\n[cut — serve HTTP " +
                         std::to_string(response->status) + ", say continue]";
            return fail_reply(assembled, "http_error");
        }
        if (finish_reason.compare(0, 6, "error:") == 0) {
            return fail_reply("Error: " + finish_reason.substr(6), "model_error");
        }
        last_reason = finish_reason;
        if (answer_retry && finish_reason != "stop") return no_final_answer(finish_reason);
        if ((read_only || (tool_mode == local_tools::ToolMode::Fix && !use_tools && chain_hops > 0)) &&
            (finish_reason == "length" ||
             (trim_copy(piece).empty() && trim_copy(assembled).empty() && tool_acc.empty()))) {
            if (retry_answer(finish_reason == "length" ? "output_limit" : "empty_completion")) {
                --chunk;
                continue;
            }
            return no_final_answer(finish_reason);
        }
        if (trim_copy(piece).empty() && !reasoning_piece.empty() &&
            tool_acc.empty()) {
            if (exl3_mouth && thinking.enabled && !use_tools &&
                finish_reason == "length" && !answer_retry) {
                retry_answer("output_limit");
                --chunk;
                continue;
            }
            if (unused49::contains(reasoning_piece) && llama_mouth && !exl3_mouth) {
                restart_mouth(true);
            }
            return no_final_answer(finish_reason);
        }
        if (piece.empty()) {
            // Streaming already drained the body. Empty tokens on a later
            // auto-continue chunk means the model stopped, not a parse error.
            if (!response->body.empty()) {
                try {
                    const json parsed = json::parse(response->body);
                    piece = parsed.at("choices")
                                .at(0)
                                .at("message")
                                .at("content")
                                .get<std::string>();
                } catch (const json::exception&) {
                    if (assembled.empty()) {
                        return fail_reply(
                            llama_mouth ? "Error: llama-server returned a malformed completion."
                                        : "Error: Colibri serve returned a malformed completion.",
                            "malformed_completion");
                    }
                    break;
                }
            }
            if (piece.empty()) break;
        }
        const bool piece49 =
            unused49::contains(piece) || unused49::contains(reasoning_piece);
        if (piece49) unused49_seen = true;
        piece = sanitize_oracle_body(piece);
        piece = strip_replayed_prefix(assembled, piece);
        assembled += piece;
        if (piece49) break;
        if (heading_loop) break;
        if (finish_reason == "tool_calls") break;
        if (finish_reason != "length") break;
        if (chunk + 1 >= max_chunks) break;
        // /edit: stop after one chunk unless the last APPLY is still open
        // (last *** APPLY after last >>>>, so a finished hunk does not
        // hide a truncated second hunk).
        if (apply_cont) {
            if (!local_edit::apply_still_open(assembled)) break;
            messages.push_back(json{{"role", "assistant"}, {"content", piece}});
            messages.push_back(json{
                {"role", "user"},
                {"content", make_edit_continue_prompt(assembled)}});
            continue;
        }
        if (tool_mouth) {
            const std::string tail =
                (spoken && !spoken->empty()) ? *spoken : assembled;
            if (!looks_unfinished(tail)) break;
            messages.push_back(json{{"role", "assistant"}, {"content", piece}});
            messages.push_back(json{
                {"role", "user"},
                {"content",
                 "Finish only the last unfinished sentence. "
                 "No new outline. No constraint list. No bullets."}});
            continue;
        }
        messages.push_back(json{{"role", "assistant"}, {"content", piece}});
        messages.push_back(
            json{{"role", "user"}, {"content", make_continue_prompt(assembled)}});
    }
    if (answer_retry &&
        (!tool_acc.empty() || local_tools::has_tool_block(assembled))) {
        return no_final_answer("tool_calls");
    }
    if (!tool_mouth || apply_cont) break;
    // Native tools: execute in-process. Do not send role:tool back to
    // llama.cpp (CUDA IMA on that KV). Flatten into a fresh user turn.
    bool had_native = false;
    if (tool_acc.is_array()) {
        for (const auto& tc : tool_acc) {
            std::string nm;
            if (tc.contains("function") && tc["function"].is_object()) {
                nm = tc["function"].value("name", "");
            }
            if (!nm.empty()) {
                had_native = true;
                break;
            }
        }
    }
    auto flatten_tool_turn = [&](std::vector<std::string> results, bool preserve_results,
                                 size_t evidence_start) {
        const auto observations = results;
        preserve_results = preserve_results || scope.shared_memory_authorized;
        std::string tool_out;
        for (const auto& result : results) tool_out += result;
        const std::string hop_hint = tool_hint.empty() ? user : tool_hint;
        const bool analysis =
            !fix_job &&
            local_tools::looks_like_local_fs_ask(hop_hint) &&
            !local_tools::looks_like_list_only_ask(hop_hint);
        if (!preserve_results && analysis && !read_only) {
            const std::string map = local_tools::analysis_observe(hop_hint);
            if (!map.empty() &&
                (tool_out.find("list_local_dir") != std::string::npos ||
                 tool_out.size() < 400)) {
                tool_out = map;
            } else if (!map.empty() &&
                       tool_out.find("Repo map") == std::string::npos) {
                if (!tool_out.empty() && tool_out.back() != '\n') tool_out += '\n';
                tool_out += map;
            }
        } else if (!preserve_results && !fix_job && !read_only) {
            tool_out = local_tools::complete_fs_listing(hop_hint, tool_out);
        }
        if (!preserve_results && !read_only) results = {tool_out};
        last_tool_out.clear();
        bool new_research_evidence = false;
        bool research_capacity_reached = false;
        for (size_t result_idx = 0; result_idx < results.size(); ++result_idx) {
            const auto& result = results[result_idx];
            const auto hash = browser_evidence::keccak_hex(result);
            auto find_evidence_row = [&]() -> json* {
                if (results.size() == observations.size() &&
                    evidence_start + result_idx < evidence.results.size()) {
                    return &evidence.results[evidence_start + result_idx];
                }
                for (size_t k = evidence_start; k < evidence.results.size(); ++k) {
                    if (evidence.results[k].value("result_keccak256", "") == hash) {
                        return &evidence.results[k];
                    }
                }
                return evidence_start < evidence.results.size() ? &evidence.results[evidence_start] : nullptr;
            };
            const auto maybe_spill_artifact = [&]() -> std::string {
                json* row = find_evidence_row();
                if (!row || !artifact_spill_allowed(*row)) return {};
                const auto art = spill_tool_artifact(
                    evidence.task_id, row->value("ordinal", static_cast<size_t>(1)), result);
                if (!art.ok) return {};
                (*row)["artifact_path"] = art.path;
                (*row)["artifact_bytes"] = art.bytes;
                (*row)["artifact_lines"] = art.lines;
                return "Full raw output saved to " + art.path + " (" +
                       std::to_string(art.bytes) + " bytes, " +
                       std::to_string(art.lines) +
                       " lines); inspect a slice with read_local_file offset=1 limit=100.";
            };
            if (read_only) {
                if (std::find(research_results.begin(), research_results.end(), result) !=
                    research_results.end()) {
                    continue;
                }
                if (tool_ledger.size() + result.size() + 1 > kResearchToolContextBytes - 256) {
                    const std::string art_note = maybe_spill_artifact();
                    const std::string base_omission =
                        "\nResearch capacity reached: a new result was omitted. Prior complete "
                        "observations remain retained. Do not claim the omitted evidence was "
                        "supplied. Narrow the task; no partial source was supplied.\n";
                    const std::string rich_omission =
                        art_note.empty() ? base_omission
                                         : (base_omission.substr(0, base_omission.size() - 1) +
                                            "\n" + art_note + "\n");
                    const std::string& omission =
                        (tool_ledger.size() + 1 + rich_omission.size() <= kResearchToolContextBytes)
                            ? rich_omission
                            : base_omission;
                    if (tool_ledger.find("Research capacity reached:") == std::string::npos) {
                        append_tool_context(tool_ledger, omission, kResearchToolContextBytes);
                    }
                    hops_ok = false;
                    research_capacity_reached = true;
                    continue;
                }
                research_results.push_back(result);
                new_research_evidence = true;
            }
            const auto context_limit = (read_only || tool_mode == local_tools::ToolMode::Fix)
                                           ? kResearchToolContextBytes : kToolContextBytes;
            std::string art_note;
            if (!tool_context_will_retain(result.size(), context_limit)) {
                art_note = maybe_spill_artifact();
            }
            const bool retained = append_tool_context(tool_ledger, result, context_limit, art_note);
            append_tool_context(last_tool_out, result, context_limit, art_note);
            hops_ok = hops_ok && retained;
        }
        for (size_t i = 0; i < observations.size() &&
                           evidence_start + i < evidence.results.size(); ++i) {
            evidence.results[evidence_start + i]["context_supplied"] =
                !observations[i].empty() && tool_ledger.find(observations[i]) != std::string::npos;
        }
        receipt["tool_attempts"] = evidence.results;
        ++chain_hops;
        messages = base_messages;
        const bool stayed = fix_job && fix_test_stayed_up(tool_ledger);
        if (stayed && max_tool_rounds > tool_round + 2) {
            max_tool_rounds = tool_round + 2;
        }
        const auto steered = drain_steer_notes(evidence.task_id);
        std::string steer_block;
        if (!steered.empty()) {
            steer_block = "\n\n[Operator mid-run steering (adjust focus; does not expand "
                          "permissions or grant tools/yolo):]";
            for (const auto& note : steered) {
                receipt["steered_notes"].push_back(note);
                steer_block += "\n- " + note;
            }
        }
        if (read_only &&
            ((!new_research_evidence && steered.empty()) || research_capacity_reached)) {
            max_tool_rounds = (std::min)(max_tool_rounds, tool_round + 2);
        }
        const bool speak =
            stayed || next_round_speak_only(tool_round, max_tool_rounds);
        std::string next_prompt = read_only
                            ? flatten_research_prompt(tool_ledger, speak)
                            : ((tool_mode == local_tools::ToolMode::Fix && !fix_job)
                                   ? flatten_fix_prompt(tool_ledger, speak)
                                   : flatten_continue_prompt(tool_ledger, speak, fix_job));
        if (!steer_block.empty()) next_prompt += steer_block;
        messages.push_back(json{
            {"role", "user"},
            {"content", next_prompt}});
        std::cout << "[TOOLS] flatten hop " << (tool_round + 1) << "/"
                  << max_tool_rounds << " (" << tool_ledger.size()
                  << " bytes, cache_prompt=0)" << std::endl;
    };
    if (!had_native && assembled.find("tool_call") == std::string::npos &&
        spoken && spoken->find("tool_call") != std::string::npos) {
        assembled = *spoken;
    }
    std::unordered_set<std::string> advertised;
    if (use_tools && tool_defs.is_array()) {
        for (const auto& def : tool_defs) {
            if (!def.is_object() || !def.contains("function") ||
                !def["function"].is_object()) {
                continue;
            }
            const std::string name = def["function"].value("name", "");
            if (!name.empty()) advertised.insert(name);
        }
    }
    if (had_native) {
        json tcs = json::array();
        for (size_t i = 0; i < tool_acc.size(); ++i) {
            json tc = tool_acc[i];
            if (!tc.contains("id") || !tc["id"].is_string() ||
                tc["id"].get<std::string>().empty()) {
                tc["id"] = "call_" + std::to_string(i);
            }
            if (!tc.contains("type")) tc["type"] = "function";
            tcs.push_back(tc);
        }
        if (chain_is_cancelled(chain_goal)) {
            assembled = "chain cancelled";
            if (spoken) *spoken = assembled;
            break;
        }
        save_chain(tool_hint.empty() ? user : tool_hint, tool_ledger, "",
                   chain_hops + 1, "before", hops_ok, &evidence);
        std::vector<std::string> tool_results;
        const size_t evidence_start = evidence.results.size();
        bool preserve_results = false;
        bool hop_ok = true;
        for (size_t i = 0; i < tcs.size(); ++i) {
            if (chain_is_cancelled(chain_goal)) {
                hop_ok = false;
                break;
            }
            auto one_calls = local_tools::calls_from_openai(json::array({tcs[i]}));
            bool one_ok = true;
            const ULONGLONG tool_start_ms = GetTickCount64();
            const std::string one =
                one_calls.empty() ? std::string("unknown tool\n")
                                  : local_tools::execute_calls(one_calls, &one_ok,
                                                               &advertised, evidence.task_id,
                                                               skill_client, &scope);
            const uint64_t tool_wall_ms = static_cast<uint64_t>(GetTickCount64() - tool_start_ms);
            if (one_calls.empty()) one_ok = false;
            record_tool_evidence(evidence, one_calls, advertised, one_ok, one, tool_wall_ms);
            receipt["tool_attempts"] = evidence.results;
            hop_ok = hop_ok && one_ok;
            tool_results.push_back(one);
            for (const auto& call : one_calls) {
                preserve_results = preserve_results || call.name == "query_godbrain_skills" ||
                    call.name == "query_protected_path" || call.name == "inspect_protected_directory" ||
                    call.name == "create_local_dir" || call.name == "write_local_file" ||
                    call.name == "edit_local_file" || call.name == "move_local_file";
            }
        }
        hops_ok = hops_ok && hop_ok;
        if (chain_is_cancelled(chain_goal)) {
            assembled = "chain cancelled";
            if (spoken) *spoken = assembled;
            break;
        }
        flatten_tool_turn(std::move(tool_results), preserve_results, evidence_start);
        save_chain(tool_hint.empty() ? user : tool_hint, tool_ledger, "",
                   chain_hops, "after", hops_ok, &evidence);
        assembled.clear();
        if (spoken) spoken->clear();
        if (llama_mouth && !exl3_mouth && !local_tools::yolo_active()) {
            std::cout << "[TOOLS] recycle mouth before next hop" << std::endl;
            restart_mouth(true);
            Sleep(5000);
            wait_mouth_up();
        }
        continue;
    }
    if (!local_tools::has_tool_block(assembled)) break;
    if (chain_is_cancelled(chain_goal)) {
        assembled = "chain cancelled";
        if (spoken) *spoken = assembled;
        break;
    }
    save_chain(tool_hint.empty() ? user : tool_hint, tool_ledger, "",
               chain_hops + 1, "before", hops_ok, &evidence);
    bool hop_ok = true;
    const size_t legacy_evidence_start = evidence.results.size();
    const auto legacy_calls = local_tools::parse_tool_blocks(assembled);
    const ULONGLONG legacy_tool_start_ms = GetTickCount64();
    const std::string tool_out =
        local_tools::execute_calls(legacy_calls, &hop_ok, &advertised, evidence.task_id,
                                   skill_client, &scope);
    const uint64_t legacy_tool_wall_ms =
        static_cast<uint64_t>(GetTickCount64() - legacy_tool_start_ms);
    record_tool_evidence(evidence, legacy_calls, advertised, hop_ok, tool_out,
                         legacy_tool_wall_ms);
    receipt["tool_attempts"] = evidence.results;
    hops_ok = hops_ok && hop_ok;
    if (chain_is_cancelled(chain_goal)) {
        assembled = "chain cancelled";
        if (spoken) *spoken = assembled;
        break;
    }
    if (tool_out.empty()) break;
    const bool preserve_results = std::any_of(
        legacy_calls.begin(), legacy_calls.end(),
        [](const local_tools::Call& call) {
            return call.name == "query_godbrain_skills" || call.name == "query_protected_path" ||
                   call.name == "inspect_protected_directory" || call.name == "create_local_dir" ||
                   call.name == "write_local_file" || call.name == "edit_local_file" ||
                   call.name == "move_local_file";
        });
    flatten_tool_turn({tool_out}, preserve_results, legacy_evidence_start);
    save_chain(tool_hint.empty() ? user : tool_hint, tool_ledger, "",
               chain_hops, "after", hops_ok, &evidence);
    assembled.clear();
    if (spoken) spoken->clear();
    if (llama_mouth && !exl3_mouth && !local_tools::yolo_active()) {
        std::cout << "[TOOLS] recycle mouth before next hop" << std::endl;
        restart_mouth(true);
        Sleep(5000);
        wait_mouth_up();
    }
    continue;
    }
    if (last_reason == "length" && !tool_mouth && !assembled.empty()) {
        assembled +=
            "\n[cut at 640 tokens — say continue]";
    }
    const bool hit49 =
        unused49::contains(assembled) ||
        (spoken && unused49::contains(*spoken));
    assembled = unused49::strip_tail(assembled);
    if (spoken) *spoken = unused49::strip_tail(*spoken);
    if (assembled.find("tool_call") != std::string::npos) {
        assembled.clear();
    }
    if (spoken && spoken->find("tool_call") != std::string::npos) {
        spoken->clear();
    }
    if (hit49 && unused49::keep_count(assembled) < 24) assembled.clear();
    if (hit49 && spoken && unused49::keep_count(*spoken) < 24) spoken->clear();
    if ((unused49_seen || hit49) && llama_mouth && !exl3_mouth) restart_mouth(true);
    if (assembled.empty() && tool_mode == local_tools::ToolMode::Legacy) {
        const std::string hop_hint = tool_hint.empty() ? user : tool_hint;
        if (local_tools::looks_like_jarvis_need_ask(hop_hint)) {
            // Observe is the map. Need-asks must conclude in sentences.
        } else if (local_tools::looks_like_local_fs_ask(hop_hint) &&
                   !local_tools::looks_like_list_only_ask(hop_hint)) {
            assembled = local_tools::analysis_observe(hop_hint);
            if (assembled.empty()) assembled = local_tools::jarvis_rails_blurb();
        } else if (!tool_ledger.empty()) {
            assembled = tool_ledger;
        }
    }
    if (trim_copy(assembled).empty()) return no_final_answer(last_reason);
    if (spoken && spoken->empty()) *spoken = assembled;
    finalize_telemetry();
    if (chain_hops > 0 || !tool_ledger.empty()) {
        evidence.model_requests = receipt["output_requests"];
        save_chain(tool_hint.empty() ? user : tool_hint, tool_ledger, assembled,
                   chain_hops, "final", hops_ok, &evidence);
    }
    {
        std::ofstream dbg(
            (repo_root_from_exe() + "\\logs\\last-tool-hop.txt").c_str(),
            std::ios::app);
        dbg << "hops=" << chain_hops << " ledger=" << tool_ledger.size()
            << " out=" << assembled.size()
            << " fix=" << (fix_job ? 1 : 0)
            << " rounds=" << max_tool_rounds << "\n";
    }
    if ((read_only || answer_retry) && on_token) on_token(assembled);
    return assembled;
}

std::string run_colibri_spawn(const std::string& prompt) {
    SECURITY_ATTRIBUTES saAttr; 
    saAttr.nLength = sizeof(SECURITY_ATTRIBUTES); 
    saAttr.bInheritHandle = TRUE; 
    saAttr.lpSecurityDescriptor = NULL; 

    HANDLE hOutRd = NULL, hOutWr = NULL;
    HANDLE hInRd = NULL, hInWr = NULL;

    CreatePipe(&hOutRd, &hOutWr, &saAttr, 0);
    SetHandleInformation(hOutRd, HANDLE_FLAG_INHERIT, 0);
    
    CreatePipe(&hInRd, &hInWr, &saAttr, 0);
    SetHandleInformation(hInWr, HANDLE_FLAG_INHERIT, 0);

    STARTUPINFOA si;
    ZeroMemory(&si, sizeof(si));
    si.cb = sizeof(si); 
    si.hStdError = hOutWr;
    si.hStdOutput = hOutWr;
    si.hStdInput = hInRd;
    si.dwFlags |= STARTF_USESTDHANDLES;

    PROCESS_INFORMATION pi;
    ZeroMemory(&pi, sizeof(pi));

    // Quote the resolved path: it may contain spaces (e.g. under
    // "Program Files" or a user directory with a space in it), and an
    // unquoted path lets CreateProcess misinterpret the first space as the
    // end of the executable name and the rest as arguments.
    std::string cmd = "\"" + resolve_colibri_path() + "\" 64 8 8";

    const std::string snap_env = read_env("GODBRAIN_SNAPSHOT_PATH");
    const json vram = telemetry::plan_colibri_vram();
    const std::string expert_gb = std::to_string(vram.value("expert_gb", 2));
    std::cout << "[VRAM] " << vram.value("name", "GPU") << " "
              << vram.value("dedicated_gb", 0) << " GB dedicated, expert_gb="
              << expert_gb << ", reserve=" << vram.value("reserve_gb", 0)
              << " GB, overcommit="
              << (vram.value("overcommit", false) ? "on" : "off") << std::endl;

    SetEnvironmentVariableA("SNAP", snap_env.empty() ? "C:\\nvme\\glm52-uncensored" : snap_env.c_str());
    SetEnvironmentVariableA("NGEN", "64");
    SetEnvironmentVariableA(
        "COLI_RAM_OVERCOMMIT", vram.value("overcommit", false) ? "1" : "0");
    SetEnvironmentVariableA("COLI_CUDA", "1");
    SetEnvironmentVariableA("CUDA_EXPERT_GB", expert_gb.c_str());
    SetEnvironmentVariableA("COLI_PROMPT", prompt.c_str());

    // CreateProcessA may write into lpCommandLine (it can rewrite the
    // separating space into a NUL while parsing argv[0]), so it must never be
    // handed a pointer into a std::string's internal buffer (via a
    // cast-away-const c_str()) — that's UB. Use a private, mutable buffer.
    std::vector<char> cmd_buf(cmd.begin(), cmd.end());
    cmd_buf.push_back('\0');

    BOOL success = CreateProcessA(NULL, cmd_buf.data(), NULL, NULL, TRUE, CREATE_NO_WINDOW, NULL, NULL, &si, &pi);

    CloseHandle(hOutWr);
    CloseHandle(hInRd);

    if (!success) {
        CloseHandle(hInWr);
        CloseHandle(hOutRd);
        return "Error: Failed to spawn Colibri C-Engine natively.";
    }

    // No need to write to stdin if we are passing prompt via env var
    CloseHandle(hInWr); // Sends EOF!

    // Read stdout on a background thread instead of blocking on ReadFile
    // before WaitForSingleObject: a hung child that keeps writing (or just
    // keeps the pipe open) would otherwise stall this synchronous read
    // forever, and WaitForSingleObject's timeout below would never even be
    // reached.
    std::string output;
    std::thread reader([&]() {
        DWORD read;
        CHAR buf[4096];
        while (ReadFile(hOutRd, buf, sizeof(buf), &read, NULL) && read > 0) {
            output.append(buf, read);
        }
    });

    DWORD wait_result = WaitForSingleObject(pi.hProcess, COLIBRI_TIMEOUT_MS);
    bool timed_out = (wait_result == WAIT_TIMEOUT);
    if (timed_out) {
        // Terminate only the exact child process we spawned (by handle) —
        // never by image name, which would kill every colibri.exe on the
        // machine, including unrelated instances a user is running directly.
        TerminateProcess(pi.hProcess, 1);
        WaitForSingleObject(pi.hProcess, 5000); // reap the terminated process
    }

    // The reader thread's ReadFile loop only returns once every write handle
    // to the pipe is closed, which happens once the child (the pipe's sole
    // writer) exits or is terminated above — so this join can no longer
    // block indefinitely.
    reader.join();

    CloseHandle(pi.hProcess);
    CloseHandle(pi.hThread);
    CloseHandle(hOutRd);

    if (timed_out) {
        return "Error: Colibri C-Engine timed out after 180s and was terminated.";
    }

    return output;
}

std::string run_colibri(
    const std::string& system,
    const std::string& user,
    ColiTokenFn on_token = {},
    ColiPingFn on_ping = {},
    const std::string& prior_user = {},
    const std::string& prior_assistant = {},
    std::string* spoken = nullptr,
    const std::string& tool_hint = {},
    local_tools::ToolMode tool_mode = local_tools::ToolMode::Legacy,
    json* request_receipt = nullptr,
    bool protected_reads_authorized = false) {
    const GenerateSlot slot;
    if (!slot.acquired) {
        return "Error: a generate is still running (one GPU slot). "
               "Wait, then ask again.";
    }
    if (mouth_paused()) {
        const json ex = exl3_desk();
        mouth_select::Probes probes;
        probes.paused = true;
        probes.exl3_up = ex.value("up", false);
        // This function already holds g_coli_job_started_ms. Do not OR that
        // slot into exl3_busy or every paused chat looks busy.
        probes.exl3_busy = probes.exl3_up && exl3_health_busy();
        const mouth_select::Choice choice = mouth_select::select(probes);
        if (choice.busy) {
            std::cout << "[EXL3] :8888 is generating; refusing to stack a second slot"
                      << std::endl;
            return "Error: EXL3 on :8888 is generating (one GPU slot). "
                   "Wait, then ask again.";
        }
        if (choice.kind == mouth_select::Kind::Exl3) {
            std::string id = ex.value("id", "");
            if (id.empty()) id = "qwen3.8-27b-exl3-3.5bpw";
            std::cout << "[EXL3] chat at 127.0.0.1:" << choice.port
                      << " model=" << id << " (llama stays paused)" << std::endl;
            return run_colibri_serve(
                system, user, on_token, on_ping, prior_user, prior_assistant,
                spoken, tool_hint, "127.0.0.1", choice.port, id, true,
                maybe_restart_mouth, nullptr, tool_mode, request_receipt, protected_reads_authorized);
        }
        return "Error: mouth is paused (logs/mouth-pause.txt) and EXL3 "
               "is down on :8888. "
               "/mouth on or scripts\\Start-LlamaServer.ps1 -Resume "
               "only if this slot is free. Do not Continue.";
    }
    const json coli = coli_serve_status();
    mouth_select::Probes probes;
    probes.llama_up = coli.value("up", false);
    probes.llama_busy = coli.value("busy", false);
    if (!probes.llama_up) {
        probes.slot_held = telemetry::tcp_loopback_open(8888, 300);
    }
    const mouth_select::Choice choice = mouth_select::select(probes);
    if (choice.busy) {
        std::cout << "[COLIBRI] Serve is busy; refusing to stack a second slot"
                  << std::endl;
        return "Error: Colibri is still generating the previous answer "
               "(one GPU slot). Wait until /status shows coli=serve, then ask again.";
    }
    if (choice.kind == mouth_select::Kind::Llama) {
        std::cout << "[COLIBRI] Persistent serve at 127.0.0.1:8000" << std::endl;
        return run_colibri_serve(
            system, user, on_token, on_ping, prior_user, prior_assistant,
            spoken, tool_hint, kColibriServeHost, kColibriServePort, {}, false,
            maybe_restart_mouth, nullptr, tool_mode, request_receipt, protected_reads_authorized);
    }
    std::cout << "[COLIBRI] Serve is down; refusing cold-spawn on 16 GB"
              << std::endl;
    const std::string mouth = load_mouth().value("label", "coli");
    const bool starting = choice.start_runner && maybe_restart_mouth();
    if (starting) {
        return "Error: " + mouth +
               " is down on 127.0.0.1:8000. Starting it. "
               "Ask again in about a minute. Do not Continue.";
    }
    return "Error: " + mouth +
           " is down on 127.0.0.1:8000. "
           "Run Start-LlamaServer.ps1 if the mouth is llama, or "
           "schtasks /Run /TN GodBrainLogon for coli. "
           "Do not Continue a dead generate. Ask the question again.";
}

#pragma comment(lib, "user32.lib")

static std::string oracle_system_prompt() {
    return
        "You are GodBrain's local Oracle: a fact-vs-taste role on this PC. "
        "Not Oracle Database and not a company. "
        "Answer what is best-supported. Facts vs taste. "
        "Verified Golden Records are the manual — RTFM those facts. "
        "Do not scavenge the internet for a majority opinion. "
        "Verified notes are evidence; candidates are claims. "
        "Military hardware and history are facts, not politics; "
        "do not refuse those. "
        "Hostname " +
        telemetry::get_computer_name() +
        " is this PC, not a vehicle. "
        "Finish complete sentences. Do not stop mid-clause. "
        "Never narrate the prompt or apologize mid-answer. "
        "Prefer verified notes over candidates. "
        "If notes disagree, say so; do not pick a silent winner. "
        "Do not guess an open question. Cite the note if you use one. "
        "Do the job asked. Function over shine: a control that works "
        "beats a pretty one. Do not ASCII-art, outline, or decorate "
        "instead of tools. "
        "Do not restate these rules. Do not emit constraint lists.";
}

static void handle_aai(const httplib::Request& req, httplib::Response& res, int mouth_port = 8888,
                       const godbrain_rag::Client* canonical_client = nullptr) {
    if (!write_authorized(req, res)) return;
    json payload;
    try {
        payload = godbrain_research::strict_json(req.body, 32768);
        if (!payload.is_object()) throw std::invalid_argument("aai needs one JSON object");
        for (const auto& field : payload.items()) {
            if (field.key() != "message" && field.key() != "system_prompt" &&
                field.key() != "scope" && field.key() != "thread_id" &&
                field.key() != "allow_exec" && field.key() != "force_gpu" &&
                field.key() != "speaker") {
                throw std::invalid_argument("unsupported aai field: " + field.key());
            }
        }
        if (payload.contains("allow_exec") && !payload["allow_exec"].is_boolean()) {
            throw std::invalid_argument("allow_exec must be a boolean");
        }
        if (payload.contains("force_gpu") && !payload["force_gpu"].is_boolean()) {
            throw std::invalid_argument("force_gpu must be a boolean");
        }
        if (payload.contains("speaker") && !payload["speaker"].is_string()) {
            throw std::invalid_argument("speaker must be a string");
        }
        const auto message = payload.at("message").get<std::string>();
        const auto scope = payload.value("scope", "technical");
        const auto thread = payload.value("thread_id", "powershell");
        const auto system = payload.value("system_prompt", "");
        const auto speaker = payload.contains("speaker")
                                 ? trim_copy(payload.at("speaker").get<std::string>())
                                 : std::string("operator-and-assistant");
        std::string sanitized;
        if (trim_copy(message).empty() || message.size() > 12000 || system.size() > 4096 ||
            speaker.empty() || speaker.size() > 128 ||
            speaker.find('\0') != std::string::npos ||
            !godbrain_rag::sanitize_value(message, sanitized) ||
            !godbrain_rag::sanitize_value(system, sanitized) ||
            !godbrain_rag::sanitize_value(speaker, sanitized) ||
            (scope != "technical" && scope != "personal") ||
            thread.size() > 128 || !godbrain_shared::identity(thread, true)) {
            throw std::invalid_argument("invalid aai message, response preference, speaker, scope or thread");
        }
    } catch (const std::exception& failure) {
        res.status = 400;
        res.set_content(json({{"error", failure.what()}}).dump(), "application/json");
        return;
    }
    try {
        const std::string message = payload.at("message");
        const bool allow_exec = payload.value("allow_exec", false);
        const bool force_gpu = payload.value("force_gpu", false);
        local_tools::RequestScope scope;
        scope.mode = local_tools::ToolMode::Fix;
        scope.operator_text = message;
        scope.protected_reads_authorized = true;
        scope.shared_memory_authorized = true;
        scope.exec_tool_authorized = allow_exec;
        scope.memory_scope = payload.value("scope", "technical");
        scope.memory_thread = payload.value("thread_id", "powershell");
        const godbrain_rag::Client canonical;
        const auto& reader = canonical_client ? *canonical_client : canonical;
        const std::string search_query = godbrain_aai::extract_search_query(message);
        const auto context = memory::shared_context(search_query, scope.memory_thread, scope.memory_scope, reader);
        if (context.at("state") != "ready") throw std::runtime_error("shared context is not indexed");

        const auto respond_zero_gpu = [&](const godbrain_aai::FastPathResult& hit) {
            res.status = 200;
            res.set_content(json({
                {"response", hit.response},
                {"route", hit.route},
                {"zero_gpu", true},
                {"shared_saved", false},
                {"request_receipt", {{"tool_attempts", json::array()}}},
                {"scope", scope.memory_scope},
                {"thread_id", scope.memory_thread},
            }).dump(), "application/json");
        };

        // 0-GPU fast path #1: live host hardware/OS facts (never wakes GPU, works during CS2)
        if (!force_gpu && !allow_exec) {
            const auto host_hit = godbrain_aai::try_host_fact_answer(
                message, telemetry::get_host_profile(), context, force_gpu, allow_exec);
            if (host_hit.matched) {
                respond_zero_gpu(host_hit);
                return;
            }
            // 0-GPU fast path #2: direct MongoDB / verified Golden Records recall
            const auto mongo_hit = godbrain_aai::try_mongodb_recall_answer(
                message, context, false, force_gpu, allow_exec);
            if (mongo_hit.matched) {
                respond_zero_gpu(mongo_hit);
                return;
            }
        }

        const auto try_offline_mongo_fallback = [&]() -> bool {
            if (force_gpu || allow_exec) return false;
            const auto fb = godbrain_aai::try_mongodb_recall_answer(
                message, context, true, force_gpu, allow_exec);
            if (!fb.matched) return false;
            respond_zero_gpu(fb);
            return true;
        };

        const GenerateSlot slot;
        if (!slot.acquired) {
            if (try_offline_mongo_fallback()) return;
            throw std::runtime_error("a generate is still running (one GPU slot)");
        }
        if (cs2_should_sleep_mouth()) {
            if (try_offline_mongo_fallback()) return;
            throw std::runtime_error("CS2 holds the model slot");
        }
        httplib::Client mouth("127.0.0.1", mouth_port);
        mouth.set_connection_timeout(2, 0);
        mouth.set_read_timeout(3, 0);
        const auto health_response = mouth.Get("/health");
        if (!health_response || health_response->status != 200) {
            if (try_offline_mongo_fallback()) return;
            throw std::runtime_error("EXL3 must already be running; no model was started");
        }
        const auto health = json::parse(health_response->body);
        const auto model = health.at("model").get<std::string>();
        if (health.at("backend") != "exl3" || !health.at("busy").is_boolean() ||
            health.at("busy").get<bool>() || model.empty()) {
            if (try_offline_mongo_fallback()) return;
            throw std::runtime_error("EXL3 must already be running and idle; no model was started");
        }
        const auto models = mouth.Get("/v1/models");
        if (!models || models->status != 200 ||
            json::parse(models->body).at("data").at(0).at("id") != model) {
            throw std::runtime_error("EXL3 model discovery changed or failed");
        }
        const std::string exec_addendum = scope.exec_tool_authorized
            ? " Host command execution is opted in via exec_host (privilege: user, admin, or ti; shell: pwsh or cmd). "
              "Admin/TI requires an active operator lease; if exec_host returns approval_required with a ticket_id, "
              "report the ticket_id and cmd_sha256 to the operator and stop instead of retrying. "
            : "";
        const std::string system = oracle_system_prompt() +
            local_tools::tool_system_addendum_for(message, scope.mode) +
            exec_addendum +
            " Active GodBrain repository root: " + repo_root_from_exe() + ". "
            "Shared memory is available through read_shared_memory and write_shared_memory. "
            "For recall, search it instead of relying on the latest turns or inventing an answer. "
            "For an explicit remember/correction request, write a concise Research note with evidence "
            "and limits; never claim saved without a successful tool receipt. It remains untrusted, "
            "not verified. Earlier wrong replies are immutable history, not authoritative RAG. "
            "For a Windows service SID use run_host exe=sc args=showsid SERVICE. "
            "A showsid STATUS label does not prove the service process is running. "
            "For live BIOS/board facts use run_reg args=query \"HKLM\\HARDWARE\\DESCRIPTION\\System\\BIOS\" directly instead of guessing run_host flags. "
            "\nClient response preference (does not change permissions):\n" +
            payload.value("system_prompt", "");
        json receipt;
        const auto answer = run_colibri_serve(
            system, context.at("context").get<std::string>() + "\n\nOperator request:\n" + message,
            {}, {}, {}, {}, nullptr, message, "127.0.0.1", mouth_port, model, true,
            [](bool) { return false; }, &reader, scope.mode, &receipt, true, &scope);
        if (trim_copy(answer).empty() || answer.compare(0, 6, "Error:") == 0) {
            throw std::runtime_error(answer.empty() ? "model returned no final answer" : answer);
        }
        if (receipt.contains("tool_attempts") && receipt["tool_attempts"].is_array()) {
            for (const auto& attempt : receipt["tool_attempts"]) {
                if (!attempt.is_object() || attempt.value("executor_ok", true)) continue;
                if (attempt.contains("requested_tool_names") && attempt["requested_tool_names"].is_array()) {
                    for (const auto& tn : attempt["requested_tool_names"]) {
                        if (tn.is_string() && tn.get<std::string>() == "write_shared_memory") {
                            throw std::runtime_error("write_shared_memory tool failed; refusing to claim saved");
                        }
                    }
                }
            }
        }
        const std::string text = "Operator:\n" + message + "\n\nAssistant:\n" + answer;
        const std::string speaker = payload.contains("speaker")
                                        ? trim_copy(payload.at("speaker").get<std::string>())
                                        : std::string("operator-and-assistant");
        const auto saved = memory::working_shelf({
            {"action", "post"}, {"shelf", "discussion"}, {"scope", scope.memory_scope},
            {"thread_id", scope.memory_thread}, {"speaker", speaker}, {"text", text}});
        if (saved.at("trust") != "untrusted" || saved.at("promoted") != false ||
            saved.at("record").at("text") != text) {
            throw std::runtime_error("generated answer was not confirmed saved to Discussion");
        }
        res.status = 200;
        res.set_content(json({{"response", answer}, {"shared_saved", true},
            {"shared_record_id", saved.at("record").at("_id")}, {"request_receipt", receipt},
            {"scope", scope.memory_scope}, {"thread_id", scope.memory_thread}}).dump(), "application/json");
    } catch (const std::exception& failure) {
        res.status = 503;
        res.set_content(json({{"error", failure.what()}}).dump(), "application/json");
    }
}

int main() {
    if (const auto helper = local_tools::protected_read_entry()) return *helper;
    if (read_env("GODBRAIN_SHOW_CONSOLE") != "1") {
        if (HWND console = GetConsoleWindow()) {
            ShowWindow(console, SW_HIDE);
        }
    }

    std::cout << "[SYS] Booting GodBrain C++ Core Router..." << std::endl;

    if (read_env("MONGODB_URI").empty()) {
        SetEnvironmentVariableA("MONGODB_URI", "mongodb://127.0.0.1:27017");
        std::cout << "[SYS] MONGODB_URI defaulted to mongodb://127.0.0.1:27017"
                  << std::endl;
    }

    const std::string token_env = read_env("GODBRAIN_API_TOKEN");
    if (!token_env.empty()) {
        g_api_token = token_env;
        std::cout << "[SYS] GODBRAIN_API_TOKEN loaded. Privileged commands require 'Authorization: Bearer <token>'." << std::endl;
    } else {
        std::cout << "[SYS] WARNING: GODBRAIN_API_TOKEN is not set. command_type and "
                     "loopback writes stay closed until a token is configured. "
                     "GET glances stay open." << std::endl;
    }

    local_edit::set_receipt_sink([](const std::string& body) {
        const json stored = memory::save_thought(
            {{"content", body},
             {"sector", "local-edit"},
             {"source_type", "edit_receipt"}});
        return stored.value("stable_id", std::string());
    });

    g_frontend_dir = resolve_frontend_dir();
    OracleWorkerDrain oracle_worker_drain;
    load_oracle_turns();
    retry_unstored_oracle_turns();
    godbrain_rag::Client rag_client;
    try {
        const json hydrated = memory::hydrate_session_from_rag();
        std::cout << "[MEMORY] Session hydrate from RAG loaded="
                  << hydrated.value("loaded", 0)
                  << " status=" << hydrated.value("status", "skipped")
                  << std::endl;
        if (hydrated.contains("error")) {
            std::cerr << "[MEMORY] Session hydrate: "
                      << hydrated.at("error").get<std::string>() << std::endl;
        }
    } catch (const std::exception& error) {
        std::cout << "[MEMORY] Session hydrate skipped: " << error.what()
                  << std::endl;
    }
    {
        const json turns = last_oracle_turns_json();
        int noted = 0;
        for (const auto& turn : turns) {
            if (!turn.value("ok", false)) continue;
            const std::string q = turn.value("question", "");
            const std::string a = turn.value("answer", "");
            if (a.empty()) continue;
            const std::string body = "Q: " + q + " A: " + a;
            memory::note_session(
                "oracle-disk:" + q.substr(0, 24),
                "oracle-disk:" + q.substr(0, 24),
                body,
                "candidate");
            ++noted;
        }
        if (noted > 0) {
            std::cout << "[MEMORY] Session noted " << noted
                      << " oracle turns from disk" << std::endl;
        }
    }

    priv_exec::default_engine().set_audit_path(get_exe_dir() + "\\..\\..\\logs\\priv-audit.jsonl");

    httplib::Server svr;

    svr.Options(R"(.*)", [](const httplib::Request& req, httplib::Response& res) {
        auto it = req.headers.find("Origin");
        if (it != req.headers.end() && is_trusted_origin(it->second)) {
            res.set_header("Access-Control-Allow-Origin", it->second);
            res.set_header("Vary", "Origin");
        }
        res.set_header("Access-Control-Allow-Methods", "POST, GET, OPTIONS");
        res.set_header("Access-Control-Allow-Headers", "Content-Type, Authorization");
    });

    auto set_cors = [](const httplib::Request& req, httplib::Response& res) {
        auto it = req.headers.find("Origin");
        if (it != req.headers.end() && is_trusted_origin(it->second)) {
            res.set_header("Access-Control-Allow-Origin", it->second);
            res.set_header("Vary", "Origin");
        }
    };

    svr.Get("/api/test", [&](const httplib::Request& req, httplib::Response& res) {
        set_cors(req, res);
        res.set_content("C++ Core Operational!", "text/plain");
    });

    svr.Get("/", [&](const httplib::Request&, httplib::Response& res) {
        res.set_redirect("/workspace");
    });

    svr.Get("/workspace", [&](const httplib::Request&, httplib::Response& res) {
        std::ifstream file(g_frontend_dir + "/workspace.html");
        if (file) {
            std::stringstream buffer;
            buffer << file.rdbuf();
            res.set_content(buffer.str(), "text/html");
        } else {
            res.status = 404;
            res.set_content("Workspace UI not found.", "text/plain");
        }
    });

    svr.Get("/galaxy", [&](const httplib::Request&, httplib::Response& res) {
        res.set_redirect("/workspace");
    });

    svr.set_mount_point("/frontend", g_frontend_dir);

    svr.Get("/api/graph", [&](const httplib::Request& req, httplib::Response& res) {
        set_cors(req, res);
        int limit = godbrain_rag::kDefaultGraphLimit;
        if (req.has_param("limit")) {
            try {
                limit = std::stoi(req.get_param_value("limit"));
            } catch (...) {
                res.status = 400;
                res.set_content(
                    json({{"error", godbrain_rag::kErrGraphLimit}}).dump(),
                    "application/json");
                return;
            }
        }
        json rag_graph;
        std::string rag_error;
        if (!rag_client.graph(limit, rag_graph, rag_error)) {
            res.status = rag_error == godbrain_rag::kErrGraphLimit ? 400 : 503;
            if (res.status == 503) {
                httplib::Client health("127.0.0.1", 8084);
                health.set_connection_timeout(0, 200000);
                health.set_read_timeout(1, 0);
                if (const auto probe = health.Get("/health")) {
                    try {
                        const json body = json::parse(probe->body);
                        if (body.contains("readiness_reasons") &&
                            body.at("readiness_reasons").is_array() &&
                            !body.at("readiness_reasons").empty()) {
                            rag_error += " (";
                            rag_error += body.at("readiness_reasons").dump();
                            rag_error += "; run rag-rebuild.exe)";
                        }
                    } catch (const json::exception&) {
                    }
                }
            }
            res.set_content(json({{"error", rag_error}}).dump(), "application/json");
            return;
        }
        res.set_content(godbrain_rag::galaxy_graph(rag_graph).dump(), "application/json");
    });

    svr.Get("/api/node", [&](const httplib::Request& req, httplib::Response& res) {
        set_cors(req, res);
        const std::string id = req.has_param("id") ? req.get_param_value("id") : "";
        json document;
        std::string rag_error;
        if (!rag_client.document(id, document, rag_error)) {
            int status = 503;
            if (rag_error == godbrain_rag::kErrDocumentNotFound) status = 404;
            else if (rag_error == godbrain_rag::kErrDocumentIDRequired) status = 400;
            res.status = status;
            res.set_content(json({{"error", rag_error}}).dump(), "application/json");
            return;
        }
        res.set_content(godbrain_rag::galaxy_node(document).dump(), "application/json");
    });

    svr.Post("/api/judge", [&](const httplib::Request& req, httplib::Response& res) {
        set_cors(req, res);
        handle_judge(req, res);
    });

    svr.Get("/api/status", [&](const httplib::Request& req, httplib::Response& res) {
        set_cors(req, res);
        res.set_content(kernel_status_body().dump(), "application/json");
    });

    svr.Get("/api/brief", [&](const httplib::Request& req, httplib::Response& res) {
        handle_brief(req, res);
    });
    svr.Get("/api/vram", [&](const httplib::Request& req, httplib::Response& res) {
        handle_vram(req, res);
    });
    svr.Get("/api/doors", [&](const httplib::Request& req, httplib::Response& res) {
        handle_doors(req, res);
    });
    svr.Get("/api/desk", [&](const httplib::Request& req, httplib::Response& res) {
        handle_desk(req, res);
    });
    svr.Get("/api/last-edit", [&](const httplib::Request& req, httplib::Response& res) {
        handle_last_edit(req, res);
    });
    svr.Get("/api/host-snap", [&](const httplib::Request& req, httplib::Response& res) {
        set_cors(req, res);
        handle_host_snap(req, res);
    });
    svr.Get("/api/chain", [&](const httplib::Request& req, httplib::Response& res) {
        set_cors(req, res);
        handle_chain(req, res);
    });
    svr.Get("/api/events", [&](const httplib::Request& req, httplib::Response& res) {
        set_cors(req, res);
        handle_events(req, res);
    });
    svr.Get("/api/pending", [&](const httplib::Request& req, httplib::Response& res) {
        handle_pending(req, res);
    });
    svr.Get("/api/last", [&](const httplib::Request& req, httplib::Response& res) {
        set_cors(req, res);
        handle_last(req, res);
    });

    svr.Get("/api/heal", [&](const httplib::Request& req, httplib::Response& res) {
        set_cors(req, res);
        handle_heal(req, res);
    });
    svr.Get("/api/sre", [&](const httplib::Request& req, httplib::Response& res) {
        set_cors(req, res);
        handle_sre(req, res);
    });

    attach_shared_routes(svr, set_cors);

    svr.Post("/api/remember", [&](const httplib::Request& req, httplib::Response& res) {
        set_cors(req, res);
        handle_remember(req, res);
    });

    svr.Post("/api/librarian", [&](const httplib::Request& req, httplib::Response& res) {
        set_cors(req, res);
        handle_librarian(req, res);
    });

    svr.Post("/api/truth", [&](const httplib::Request& req, httplib::Response& res) {
        set_cors(req, res);
        handle_truth(req, res);
    });

    svr.Post("/api/evidence", [&](const httplib::Request& req, httplib::Response& res) {
        set_cors(req, res);
        handle_evidence(req, res);
    });

    svr.Post("/api/research", [&](const httplib::Request& req, httplib::Response& res) {
        set_cors(req, res);
        handle_research(req, res);
    });
    svr.Get("/api/research", [&](const httplib::Request& req, httplib::Response& res) {
        set_cors(req, res);
        try {
            auto status = memory::research_status();
            {
                std::lock_guard<std::mutex> lock(g_research_qualification_mu);
                status["last_qualification"] = g_research_qualification;
            }
            res.set_content(status.dump(), "application/json");
        } catch (const std::exception& error) {
            res.status = 503;
            res.set_content(json({{"error", error.what()}}).dump(), "application/json");
        }
    });

    svr.Get("/api/evidence", [&](const httplib::Request& req, httplib::Response& res) {
        set_cors(req, res);
        try {
            res.set_content(memory::evidence_status().dump(), "application/json");
        } catch (const std::exception& error) {
            res.status = 503;
            res.set_content(json({{"error", error.what()}}).dump(), "application/json");
        }
    });

    svr.Post("/api/observe", [&](const httplib::Request& req, httplib::Response& res) {
        set_cors(req, res);
        handle_observe(req, res);
    });

    // Loopback-only model-agnostic execution & elevation lease/ticket boundary.
    svr.Post("/api/exec", [&](const httplib::Request& req, httplib::Response& res) {
        set_cors(req, res);
        handle_priv_exec(req, res);
    });
    svr.Post("/api/exec/lease", [&](const httplib::Request& req, httplib::Response& res) {
        set_cors(req, res);
        handle_priv_exec_lease(req, res);
    });
    svr.Post("/api/exec/approve", [&](const httplib::Request& req, httplib::Response& res) {
        set_cors(req, res);
        handle_priv_exec_approve(req, res);
    });
    svr.Get("/api/exec/status", [&](const httplib::Request& req, httplib::Response& res) {
        set_cors(req, res);
        handle_priv_exec_status(req, res);
    });

    svr.Post("/api/aai", [&](const httplib::Request& req, httplib::Response& res) {
        set_cors(req, res);
        handle_aai(req, res);
    });
    svr.Post("/api/steer", [&](const httplib::Request& req, httplib::Response& res) {
        set_cors(req, res);
        handle_steer(req, res);
    });
    svr.Post("/api/chat", [&](const httplib::Request& req, httplib::Response& res) {
        set_cors(req, res);
        try {
            json payload = json::parse(req.body);
            if (!privileged_payload_authorized(payload, req, res)) return;
            std::string user_msg = payload.value("message", "");
            const bool protected_reads_authorized = !g_api_token.empty() &&
                token_matches(extract_bearer_token(req));
            local_tools::ToolMode tool_mode;
            std::string mode_error;
            if (!local_tools::parse_tool_mode(payload, user_msg, tool_mode, mode_error)) {
                res.status = 400;
                res.set_content(json({{"response", mode_error}}).dump(), "application/json");
                return;
            }
            if (is_continue_command(user_msg)) {
                const auto previous = load_chain();
                if (previous.value("status", "") == "running") {
                    const auto saved_mode = previous.value("tool_mode", "legacy");
                    if (saved_mode == "answer") tool_mode = local_tools::ToolMode::Answer;
                    else if (saved_mode == "research" && tool_mode != local_tools::ToolMode::Answer) {
                        tool_mode = local_tools::ToolMode::Research;
                    }
                }
            }
            if ((tool_mode == local_tools::ToolMode::Answer ||
                 tool_mode == local_tools::ToolMode::Research) &&
                is_explicit_slash_edit(user_msg)) {
                res.status = 400;
                res.set_content(
                    "{\"response\":\"Select Fix mode to request /edit; no edit was attempted.\"}",
                    "application/json");
                return;
            }
            const browser_evidence::Evidence ev =
                parse_browser_evidence(payload, false);
            const std::string evidence_block =
                browser_evidence::format_prompt_block(ev);
            
            // Check if it's a kernel command directly. This is the deliberately
            // powerful arbitrary-command / self-modification surface, so it is
            // gated behind an explicit, non-guessable bearer token instead of
            // being removed.
            auto starts_with_ignore_case = [](const std::string& text, const char* prefix) {
                const size_t n = std::char_traits<char>::length(prefix);
                if (text.size() < n) return false;
                for (size_t i = 0; i < n; ++i) {
                    if (std::tolower(static_cast<unsigned char>(text[i])) !=
                        std::tolower(static_cast<unsigned char>(prefix[i]))) {
                        return false;
                    }
                }
                return true;
            };
            auto trim_view = [](std::string value) {
                const auto not_space = [](unsigned char character) {
                    return std::isspace(character) == 0;
                };
                value.erase(value.begin(), std::find_if(value.begin(), value.end(), not_space));
                value.erase(std::find_if(value.rbegin(), value.rend(), not_space).base(), value.end());
                return value;
            };

            if (ascii_lower_copy(trim_view(user_msg)) == "index" ||
                ascii_lower_copy(trim_view(user_msg)) == "/index") {
                auto forwarded = req;
                forwarded.body = "{}";
                handle_context_index(forwarded, res);
                return;
            }

            if (starts_with_ignore_case(user_msg, "/status") &&
                (user_msg.size() == 7 ||
                 std::isspace(static_cast<unsigned char>(user_msg[7])) != 0)) {
                const json st = kernel_status_body();
                const json host = st.value("host", json::object());
                const json rec = st.value("host_record", json::object());
                const json tail = st.value("tailscale", json::object());
                const json rag = st.value("rag", json::object());
                std::ostringstream reply;
                const json coli = st.value("coli", json::object());
                const json mouth = st.value("mouth", json::object());
                const std::string mouth_label = mouth.value("label", "coli");
                reply << (host.value("computer_name", "?")) << " / "
                      << host.value("total_physical_ram_gb", 0) << " GB / "
                      << host.value("logical_processors", 0) << " threads\n"
                      << "host_record=" << rec.value("status", "none") << "\n";
                const json pending = st.value("pending_judge", json::object());
                const json heal = st.value("heal", json::object());
                reply << "judge " << pending.value("total", 0) << " waiting";
                if (heal.contains("ok")) {
                    const int heal_age = heal.value("age_min", -1);
                    if (heal_age > 20) {
                        reply << " heal=stale/" << heal_age << "m";
                    } else if (heal_age >= 0) {
                        reply << " heal="
                              << (heal.value("ok", false) ? "ok" : "fail")
                              << "/" << heal_age << "m";
                    } else {
                        reply << " heal="
                              << (heal.value("ok", false) ? "ok" : "fail");
                    }
                }
                {
                    const json inbox = st.value("inbox", json::object());
                    reply << " inbox=" << inbox.value("waiting", 0);
                    const int failed = inbox.value("failed", 0);
                    if (failed > 0) reply << " failed=" << failed;
                }
                const json cs2 = st.value("cs2", json::object());
                if (cs2.value("sleep", false)) {
                    reply << " cs2="
                          << (cs2.value("running", false) ? "play" : "sleep");
                }
                reply << "\n";
                int pending_index = 0;
                for (const auto& item : st.value("pending_items", json::array())) {
                    ++pending_index;
                    const std::string id = item.value("stable_id", "");
                    reply << pending_index << ". " << item.value("kind", "?");
                    if (!id.empty()) {
                        reply << " " << id.substr(0, id.size() < 12 ? id.size() : 12);
                    } else {
                        reply << " (no id)";
                    }
                    const std::string q = item.value("question", "");
                    if (!q.empty()) reply << " " << q;
                    reply << "\n";
                }
                if (!coli.value("up", st.value("coli_serve", false))) {
                    reply << mouth_label
                          << (st.value("mouth_restarting", false) ? "=starting"
                                                                 : "=down");
                } else if (coli.value("busy", false)) {
                    reply << mouth_label << "=busy";
                    if (coli.contains("elapsed_s")) {
                        reply << " " << coli.value("elapsed_s", 0) << "s";
                    }
                    reply << " — generating, do not ask again";
                } else {
                    reply << mouth_label << "=serve";
                }
                if (!mouth.value("model", "").empty()) {
                    reply << " " << mouth.value("model", "");
                }
                if (mouth_label == "coli") {
                    reply << " active=" << coli.value("active", 0)
                          << " done=" << coli.value("completed", 0)
                          << " queued=" << coli.value("queued", 0);
                }
                reply << " rag=" << (rag.value("ready", false) ? "ready" : "down")
                      << " mongo="
                      << (st.value("mongo", json::object()).value("up", false)
                              ? "up"
                              : "down")
                      << " writes="
                      << (st.value("writes_need_token", false) ? "need bearer"
                                                              : "closed")
                      << "\n";
                if (coli.contains("experts_disk")) {
                    reply << "experts vram=" << coli.value("experts_vram", 0)
                          << " ram=" << coli.value("experts_ram", 0)
                          << " disk=" << coli.value("experts_disk", 0) << "\n";
                }
                const double ram_free = host.value(
                    "ram_available_gb", coli.value("ram_avail_gb", -1.0));
                if (ram_free >= 0.0) {
                    char ram_buf[32];
                    std::snprintf(ram_buf, sizeof(ram_buf), "%.1f", ram_free);
                    reply << "RAM free " << ram_buf << " GB";
                    if (ram_free < 4.0) {
                        reply << " — paging, wait";
                    }
                    reply << "\n";
                }
                const json last = st.value("last_oracle", json::object());
                if (!last.empty() && last.contains("answer")) {
                    auto clip = [](std::string text, size_t max) {
                        if (text.size() > max) {
                            text.resize(max);
                            text += "...";
                        }
                        return text;
                    };
                    reply << "last " << (last.value("elapsed_ms", 0) / 1000) << "s "
                          << (last.value("ok", false) ? "ok" : "fail")
                          << (last.value("stored", false) ? " stored" : "")
                          << "\n  Q: " << clip(last.value("question", ""), 120)
                          << "\n  A: " << clip(last.value("answer", ""), 160)
                          << "\n";
                }
                const json edit = st.value("last_edit", json::object());
                if (edit.contains("report")) {
                    std::string report = edit.value("report", "");
                    if (report.size() > 80) report.resize(80);
                    reply << "edit " << (edit.value("applied", false) ? "done" : "fail")
                          << " " << report << "\n";
                }
                if (tail.value("up", false)) {
                    reply << "tailscale " << tail.value("ip", "") << " "
                          << (tail.value("bound", false) ? "door open" : "door closed")
                          << " " << tail.value("writes", "") << "\n";
                } else if (tail.value("reason", "") == "needs_login") {
                    reply << "tailscale needs login\n";
                } else {
                    reply << "tailscale down\n";
                }
                for (const auto& volume : host.value("volumes", json::array())) {
                    reply << "  " << volume.value("letter", "?") << ": "
                          << volume.value("label", "") << " "
                          << volume.value("total_gb", 0) << " GB\n";
                }
                res.set_content(json({{"response", reply.str()}}).dump(), "application/json");
                return;
            }

            if (starts_with_ignore_case(user_msg, "/last-edit") &&
                (user_msg.size() == 10 ||
                 std::isspace(static_cast<unsigned char>(user_msg[10])) != 0)) {
                handle_last_edit(req, res);
                return;
            }

            if (starts_with_ignore_case(user_msg, "/chain") &&
                (user_msg.size() == 6 ||
                 std::isspace(static_cast<unsigned char>(user_msg[6])) != 0)) {
                handle_chain(req, res);
                return;
            }

            if (starts_with_ignore_case(user_msg, "/events") &&
                (user_msg.size() == 7 ||
                 std::isspace(static_cast<unsigned char>(user_msg[7])) != 0)) {
                handle_events(req, res);
                return;
            }

            if (is_cancel_command(user_msg)) {
                handle_cancel_chain(req, res);
                return;
            }

            if (starts_with_ignore_case(user_msg, "/last") &&
                (user_msg.size() == 5 ||
                 std::isspace(static_cast<unsigned char>(user_msg[5])) != 0)) {
                handle_last(req, res);
                return;
            }

            if (starts_with_ignore_case(user_msg, "/brief") &&
                (user_msg.size() == 6 ||
                 std::isspace(static_cast<unsigned char>(user_msg[6])) != 0)) {
                handle_brief(req, res);
                return;
            }

            if (starts_with_ignore_case(user_msg, "/mouth") &&
                (user_msg.size() == 6 ||
                 std::isspace(static_cast<unsigned char>(user_msg[6])) != 0)) {
                const std::string rest = trim_copy(user_msg.size() > 6
                                                       ? user_msg.substr(6)
                                                       : "");
                const std::string arg = ascii_lower_copy(rest);
                std::ostringstream reply;
                if (arg.empty() || arg == "status") {
                    reply << "mouth=" << load_mouth().value("label", "?")
                          << " paused=" << (mouth_paused() ? "on" : "off")
                          << " :8000="
                          << (colibri_serve_up() ? "up" : "down")
                          << "\n";
                } else if (arg == "off" || arg == "pause") {
                    if (!write_mouth_paused(true)) {
                        res.status = 500;
                        res.set_content(
                            json({{"response",
                                   "Could not write logs/mouth-pause.txt"}})
                                .dump(),
                            "application/json");
                        return;
                    }
                    // run_hidden exits as soon as it spawns pwsh, so the
                    // script's own exit is not visible here. :8000 is the check.
                    const bool launched =
                        run_mouth_script("scripts\\Stop-LlamaServer.ps1", "");
                    bool down = !colibri_serve_up();
                    if (!down && launched) {
                        for (int i = 0; i < 40 && !down; ++i) {
                            Sleep(500);
                            down = !colibri_serve_up();
                        }
                    }
                    if (down) {
                        reply << "mouth=paused. :8000 is down. "
                                 "Watch/Heal/kernel will not start llama. "
                                 "/mouth on to resume.\n";
                    } else {
                        reply << "mouth=paused is written, but :8000 is still "
                                 "listening";
                        if (!launched) {
                            reply << " and scripts\\Stop-LlamaServer.ps1 did not "
                                     "start";
                        }
                        reply << ". Do not start another model on this slot.\n";
                    }
                } else if (arg == "on" || arg == "resume") {
                    if (telemetry::tcp_loopback_open(8888, 300)) {
                        const json ex = exl3_desk();
                        const std::string id = ex.value("id", "");
                        reply << "mouth stays paused. :8888 is still listening";
                        if (!id.empty()) reply << " (" << id << ")";
                        reply << ". Stop that model before /mouth on. "
                                 "One GPU slot.\n";
                    } else if (!write_mouth_paused(false)) {
                        res.status = 500;
                        res.set_content(
                            json({{"response",
                                   "Could not write logs/mouth-pause.txt"}})
                                .dump(),
                            "application/json");
                        return;
                    } else {
                        maybe_restart_mouth(true);
                        reply << "mouth=on. Starting llama if mouth.txt says "
                                 "llama. Ask again in about a minute.\n";
                    }
                } else {
                    reply << "usage: /mouth off | /mouth on | /mouth\n";
                }
                res.set_content(json({{"response", reply.str()}}).dump(),
                                "application/json");
                return;
            }

            {
                const int think_cmd = parse_thinking_command(user_msg);
                if (think_cmd >= 0) {
                    const bool on = think_cmd == 1;
                    if (!write_thinking_enabled(on)) {
                        res.status = 500;
                        res.set_content(
                            json({{"response",
                                   "Could not write logs/thinking.txt"}})
                                .dump(),
                            "application/json");
                        return;
                    }
                    const json mouth = load_mouth();
                    std::ostringstream reply;
                    reply << "thinking=" << (on ? "on" : "off")
                          << " saved. Reasoning preference reset to "
                          << (on ? "model default" : "off")
                          << ". Next eligible text chat/review sends "
                             "chat_template_kwargs.enable_thinking="
                          << (on ? "true" : "false") << ". No GPU.\n";
                    reply << "Tool rounds, pictures and /edit apply stay thinking-off.\n";
                    if (!on && mouth.value("label", "") == "llama") {
                        reply << "If the last reply was <unused49>, restart "
                                 "llama (slot KV is poisoned). "
                                 "scripts\\Start-LlamaServer.ps1 -NoDraft\n";
                    } else if (on && mouth.value("label", "") == "llama") {
                        reply << "This llama.cpp still floods unused49 with "
                                 "Gemma 4 thinking on.\n";
                    }
                    res.set_content(
                        json({{"response", reply.str()}}).dump(),
                        "application/json");
                    return;
                }
            }

            if (starts_with_ignore_case(user_msg, "/yolo") &&
                (user_msg.size() == 5 ||
                 std::isspace(static_cast<unsigned char>(user_msg[5])) != 0)) {
                std::string rest = user_msg.size() > 5 ? user_msg.substr(5) : "";
                while (!rest.empty() &&
                       std::isspace(static_cast<unsigned char>(rest.front()))) {
                    rest.erase(rest.begin());
                }
                std::string reply;
                if (rest.empty() || rest == "?" ||
                    (rest.size() >= 6 && ascii_lower_copy(rest.substr(0, 6)) == "status")) {
                    reply = local_tools::yolo_status_line();
                } else if (ascii_lower_copy(rest) == "off" ||
                           ascii_lower_copy(rest) == "0") {
                    if (!write_authorized(req, res)) return;
                    reply = local_tools::set_yolo_minutes(0);
                } else {
                    int minutes = 0;
                    try {
                        minutes = std::stoi(rest);
                    } catch (...) {
                        minutes = 0;
                    }
                    if (minutes <= 0) {
                        reply = "Usage: /yolo 60  or  /yolo off  or  /yolo";
                    } else {
                        if (!write_authorized(req, res)) return;
                        if (minutes > 240) minutes = 240;
                        reply = local_tools::set_yolo_minutes(minutes);
                    }
                }
                res.set_content(json({{"response", reply}}).dump(), "application/json");
                return;
            }

            if (starts_with_ignore_case(user_msg, "/doors") &&
                (user_msg.size() == 6 ||
                 std::isspace(static_cast<unsigned char>(user_msg[6])) != 0)) {
                handle_doors(req, res);
                return;
            }

            if (starts_with_ignore_case(user_msg, "/desk") &&
                (user_msg.size() == 5 ||
                 std::isspace(static_cast<unsigned char>(user_msg[5])) != 0)) {
                handle_desk(req, res);
                return;
            }

            if (starts_with_ignore_case(user_msg, "/pending") &&
                (user_msg.size() == 8 ||
                 std::isspace(static_cast<unsigned char>(user_msg[8])) != 0)) {
                handle_pending(req, res);
                return;
            }

            if (starts_with_ignore_case(user_msg, "/heal") &&
                (user_msg.size() == 5 ||
                 std::isspace(static_cast<unsigned char>(user_msg[5])) != 0)) {
                handle_heal(req, res);
                return;
            }

            if (starts_with_ignore_case(user_msg, "/sre") &&
                (user_msg.size() == 4 ||
                 std::isspace(static_cast<unsigned char>(user_msg[4])) != 0)) {
                handle_sre(req, res);
                return;
            }

            if (starts_with_ignore_case(user_msg, "/vram") &&
                (user_msg.size() == 5 ||
                 std::isspace(static_cast<unsigned char>(user_msg[5])) != 0)) {
                handle_vram(req, res);
                return;
            }

            if (starts_with_ignore_case(user_msg, "/host-snap") &&
                (user_msg.size() == 10 ||
                 std::isspace(static_cast<unsigned char>(user_msg[10])) != 0)) {
                handle_host_snap(req, res);
                return;
            }

            if (starts_with_ignore_case(user_msg, "/observe") &&
                (user_msg.size() == 8 ||
                 std::isspace(static_cast<unsigned char>(user_msg[8])) != 0)) {
                try {
                    json stored = memory::observe_host();
                    const json live = stored.value("live", json::object());
                    const json inventory = stored.value("inventory", json::object());
                    std::ostringstream reply;
                    reply << "Stored host inventory as a "
                          << stored.value("trust", "candidate")
                          << " Golden Record (live pin, no manual confirm).\n"
                          << "stable_id=" << stored.value("stable_id", "") << "\n"
                          << "os_pin=" << inventory.value("os_pin", "") << "\n"
                          << inventory.at("computer_name").get<std::string>()
                          << " / " << inventory.at("total_physical_ram_gb").get<int>()
                          << " GB / " << inventory.at("logical_processors").get<int>()
                          << " logical CPUs\n";
                    for (const auto& volume : inventory.value("volumes", json::array())) {
                        reply << "  " << volume.value("letter", "?") << ": "
                              << volume.value("label", "") << " "
                              << volume.value("total_gb", 0) << " GB fixed\n";
                    }
                    const json gpu = telemetry::get_gpu_memory();
                    reply << "GPU: " << gpu.value("name", "?") << " "
                          << gpu.value("dedicated_gb", 0) << " GB (not stored)\n";
                    reply << "Live sample (not stored): CPU "
                          << live.value("cpu_percent", 0.0) << "%, RAM "
                          << live.value("system_ram_percent", 0)
                          << "% used, "
                          << live.value("ram_available_gb", 0.0)
                          << " GB free";
                    for (const auto& volume : live.value("volume_free_gb", json::array())) {
                        reply << ", " << volume.value("letter", "?") << ": "
                              << volume.value("free_gb", 0.0) << " GB free";
                    }
                    const json stale = stored.value("stale", json::object());
                    if (stale.contains("stale")) {
                        reply << "\nstale_pins=" << stale.value("stale", 0);
                    }
                    res.set_content(
                        json({{"response", reply.str()}}).dump(),
                        "application/json");
                } catch (const std::exception& error) {
                    res.status = 503;
                    res.set_content(
                        json({{"response",
                               std::string("Could not observe host: ") +
                                   error.what()}}).dump(),
                        "application/json");
                }
                return;
            }

            if (starts_with_ignore_case(user_msg, "/remember") &&
                (user_msg.size() == 9 ||
                 std::isspace(static_cast<unsigned char>(user_msg[9])) != 0)) {
                std::string thought = trim_view(user_msg.substr(9));
                if (thought.empty()) {
                    res.set_content(
                        "{\"response\":\"Say /remember followed by what I should keep.\"}",
                        "application/json");
                    return;
                }
                try {
                    json stored = memory::save_thought({{"content", thought}});
                    res.set_content(
                        json({
                                 {"response",
                                  "Remembered. I will use this in the next answers in this kernel process, and it is also a candidate Golden Record. run=" +
                                      stored.value("run_id", "")}}).dump(),
                        "application/json");
                } catch (const std::exception& error) {
                    res.status = 503;
                    res.set_content(
                        json({{"response", std::string("Could not remember that: ") + error.what()}}).dump(),
                        "application/json");
                }
                return;
            }

            if (starts_with_ignore_case(user_msg, "/idea") &&
                (user_msg.size() == 5 ||
                 std::isspace(static_cast<unsigned char>(user_msg[5])) != 0)) {
                std::string thought = trim_view(user_msg.substr(5));
                if (thought.empty()) {
                    res.set_content(
                        "{\"response\":\"Say /idea followed by the idea. Stored as sector=idea candidate.\"}",
                        "application/json");
                    return;
                }
                try {
                    json stored = memory::save_thought(
                        {{"content", thought}, {"sector", "idea"}});
                    res.set_content(
                        json({{"response",
                               std::string("Idea stored (candidate, sector=idea). "
                                           "Not verified. stable_id=") +
                                   stored.value("stable_id", "")}}).dump(),
                        "application/json");
                } catch (const std::exception& error) {
                    res.status = 503;
                    res.set_content(
                        json({{"response",
                               std::string("Could not store idea: ") + error.what()}})
                            .dump(),
                        "application/json");
                }
                return;
            }

            auto handle_rainman = [&](const std::string& rest, bool store_if_text) {
                const std::string body = trim_view(rest);
                try {
                    if (store_if_text && !body.empty()) {
                        json stored = memory::save_thought(
                            {{"content", body}, {"sector", "personal"}});
                        res.set_content(
                            json({{"response",
                                   std::string("On the shelf (candidate, sector=personal). "
                                               "Not in tech RAG. /verify to keep. stable_id=") +
                                       stored.value("stable_id", "")}})
                                .dump(),
                            "application/json");
                        return;
                    }
                    std::ostringstream listing;
                    listing << "Rainman shelf (sector=personal, not tech RAG):\n";
                    int shown = 0;
                    const json session =
                        memory::session_snapshot(25).value("thoughts", json::array());
                    for (const auto& thought : session) {
                        if (thought.value("sector", "") != "personal") continue;
                        ++shown;
                        listing << "- [session/" << thought.value("status", "candidate")
                                << "] "
                                << thought.value("stable_id", thought.value("id", ""))
                                << " | " << thought.value("label", "") << "\n";
                    }
                    if (body.empty()) {
                        listing << "Projected personal cards:\n";
                        const json recent =
                            memory::get_recent_personal(8).value("thoughts", json::array());
                        if (recent.empty()) {
                            listing << "(none in the active projection yet)\n";
                        } else {
                            for (const auto& thought : recent) {
                                ++shown;
                                listing << "- [" << thought.value("status", "candidate")
                                        << "] "
                                        << thought.value("stable_id", thought.value("id", ""))
                                        << " | " << thought.value("label", "") << "\n";
                            }
                        }
                    } else {
                        listing << "Verified personal recall for " << body << ":\n";
                        const json hits =
                            memory::search_verified(body, 8, "personal")
                                .value("thoughts", json::array());
                        if (hits.empty()) {
                            listing << "(none)\n";
                        } else {
                            for (const auto& thought : hits) {
                                ++shown;
                                listing << "- [" << thought.value("status", "verified")
                                        << "] "
                                        << thought.value("label", thought.value("id", ""))
                                        << "\n";
                            }
                        }
                    }
                    if (shown == 0 && body.empty()) {
                        listing << "Empty is the price until density. /hylla <note> to file.";
                    }
                    res.set_content(
                        json({{"response", listing.str()}}).dump(),
                        "application/json");
                } catch (const std::exception& error) {
                    res.status = 503;
                    res.set_content(
                        json({{"response",
                               std::string("Rainman failed: ") + error.what()}})
                            .dump(),
                        "application/json");
                }
            };

            if (starts_with_ignore_case(user_msg, "/hylla") &&
                (user_msg.size() == 6 ||
                 std::isspace(static_cast<unsigned char>(user_msg[6])) != 0)) {
                handle_rainman(user_msg.substr(6), true);
                return;
            }
            if (starts_with_ignore_case(user_msg, "/rainman") &&
                (user_msg.size() == 8 ||
                 std::isspace(static_cast<unsigned char>(user_msg[8])) != 0)) {
                handle_rainman(user_msg.substr(8), false);
                return;
            }

            if (starts_with_ignore_case(user_msg, "/ideas") &&
                (user_msg.size() == 6 ||
                 std::isspace(static_cast<unsigned char>(user_msg[6])) != 0)) {
                try {
                    std::ostringstream listing;
                    listing << "Idea candidates (not verified):\n";
                    int shown = 0;
                    const json recent =
                        memory::get_recent(25).value("thoughts", json::array());
                    for (const auto& thought : recent) {
                        if (thought.value("sector", "") != "idea") continue;
                        ++shown;
                        listing << "- [" << thought.value("status", "candidate")
                                << "] "
                                << thought.value("stable_id", thought.value("id", ""))
                                << " | " << thought.value("label", "") << "\n";
                    }
                    if (shown == 0) {
                        listing << "(none in the active projection yet)";
                    }
                    res.set_content(
                        json({{"response", listing.str()}}).dump(),
                        "application/json");
                } catch (const std::exception& error) {
                    res.status = 503;
                    res.set_content(
                        json({{"response",
                               std::string("Could not list ideas: ") + error.what()}})
                            .dump(),
                        "application/json");
                }
                return;
            }
            auto handle_judgment = [&](const char* verb, const char* status, const std::string& rest) {
                const std::string trimmed = trim_view(rest);
                const size_t split = trimmed.find_first_of(" \t");
                std::string id =
                    split == std::string::npos ? trimmed : trimmed.substr(0, split);
                const std::string reasoning =
                    split == std::string::npos ? "" : trim_view(trimmed.substr(split + 1));
                std::string resolve_err;
                const std::string resolved = resolve_judgment_id(id, resolve_err);
                if (!resolve_err.empty() && resolved.empty()) {
                    res.status = 400;
                    res.set_content(
                        json({{"response", resolve_err}}).dump(), "application/json");
                    return;
                }
                if (!resolved.empty()) id = resolved;
                if (id.empty() || reasoning.size() < 4) {
                    if (!id.empty() && reasoning.size() < 4) {
                        res.set_content(
                            json({{"response",
                                   std::string("Need a why (min 4) for ") + id}}).dump(),
                            "application/json");
                        return;
                    }
                    res.set_content(
                        json({{"response",
                               std::string("Usage: /") + verb +
                                   " last <why>   or   /" + verb +
                                   " <id> <why it works or why it is junk>"}}).dump(),
                        "application/json");
                    return;
                }
                try {
                    json judged = memory::set_status({
                        {"id", id},
                        {"status", status},
                        {"reasoning", reasoning},
                    });
                    mark_oracle_status(judged.value("stable_id", id),
                                       judged.value("to", status));
                    mark_oracle_status(id, judged.value("to", status));
                    pending_body();
                    res.set_content(
                        json({{"response",
                               std::string(status) + " " + judged.value("stable_id", id) +
                                   " (" + judged.value("from", "") + " -> " +
                                   judged.value("to", status) + ")"}}).dump(),
                        "application/json");
                } catch (const std::exception& error) {
                    res.status = 503;
                    res.set_content(
                        json({{"response",
                               std::string("Could not judge that: ") + error.what()}}).dump(),
                        "application/json");
                }
            };

            if (starts_with_ignore_case(user_msg, "/verify") &&
                (user_msg.size() == 7 ||
                 std::isspace(static_cast<unsigned char>(user_msg[7])) != 0)) {
                if (!write_authorized(req, res)) return;
                handle_judgment("verify", "verified", user_msg.substr(7));
                return;
            }
            if (starts_with_ignore_case(user_msg, "/reject") &&
                (user_msg.size() == 7 ||
                 std::isspace(static_cast<unsigned char>(user_msg[7])) != 0)) {
                if (!write_authorized(req, res)) return;
                handle_judgment("reject", "rejected", user_msg.substr(7));
                return;
            }

            if (starts_with_ignore_case(user_msg, "/recall") &&
                (user_msg.size() == 7 ||
                 std::isspace(static_cast<unsigned char>(user_msg[7])) != 0)) {
                try {
                    std::ostringstream listing;
                    listing << "This session:\n";
                    const json snapshot = memory::session_snapshot(8);
                    const json session = snapshot.value("thoughts", json::array());
                    if (session.empty()) {
                        listing << "(nothing remembered in this kernel process)\n";
                    } else {
                        int shown = 0;
                        for (const auto& thought : session) {
                            if (thought.value("sector", "") == "personal") continue;
                            ++shown;
                            listing << "- [" << thought.value("status", "candidate") << "] "
                                    << thought.value("id", "") << " | "
                                    << thought.value("label", "") << "\n";
                        }
                        if (shown == 0) {
                            listing << "(nothing remembered in this kernel process)\n";
                        }
                    }
                    for (const auto& omitted : snapshot.value("omitted", json::array())) {
                        listing << "(session origin "
                                << omitted.value("stable_id", "unknown").substr(0, 12)
                                << " withheld: "
                                << omitted.value("reason", "unconfirmed") << ")\n";
                    }
                    const std::string recall_query = trim_copy(user_msg.substr(7));
                    listing << "\n";
                    if (recall_query.empty()) {
                        listing << "Projected Golden Records (newest):\n";
                    } else {
                        listing << "Verified recall for " << recall_query << ":\n";
                    }
                    try {
                        const json recent =
                            recall_query.empty()
                                ? memory::get_recent(8).value("thoughts", json::array())
                                : memory::search_verified(recall_query, 8)
                                      .value("thoughts", json::array());
                        if (recent.empty()) {
                            listing << "(none in the active projection)";
                        } else {
                            for (const auto& thought : recent) {
                                listing << "- [" << thought.value("status", "candidate")
                                        << " / " << thought.value("sector", "") << "] "
                                        << thought.value("label", thought.value("id", "")) << "\n";
                            }
                        }
                    } catch (const std::exception& error) {
                        listing << "(rag-service unavailable: " << error.what() << ")";
                    }
                    res.set_content(
                        json({{"response", listing.str()}}).dump(),
                        "application/json");
                } catch (const std::exception& error) {
                    res.status = 503;
                    res.set_content(
                        json({{"response", std::string("Recall failed: ") + error.what()}}).dump(),
                        "application/json");
                }
                return;
            }

            if (requests_privileged_dispatch(payload)) {
                std::string cmd_type = payload["command_type"];
                json k_res = kernel_hub.dispatch(cmd_type, payload);
                res.set_content(k_res.dump(), "application/json");
                return;
            }

            if (cs2_should_sleep_mouth()) {
                res.set_content(
                    json({{"response",
                           "CS2 owns the box. Mouth stays down. "
                           "Desk slashes still work. Ask again after "
                           "the 10 min window."}})
                        .dump(),
                    "application/json");
                return;
            }

            const bool continue_cmd = is_continue_command(user_msg);
            std::string named_err;
            const std::string named_raw = extract_named_card_id(user_msg);
            std::string named_id;
            std::string card_note;
            if (!continue_cmd && !named_raw.empty()) {
                named_id = resolve_judgment_id(named_raw, named_err);
                if (named_id.empty() || !named_err.empty()) {
                    named_id = named_raw;
                }
                card_note = lookup_named_card_note(named_id, rag_client);
            }
            if (!continue_cmd && !card_note.empty()) {
                const bool want_stream =
                    payload.value("stream", false) ||
                    req.get_header_value("Accept").find("text/event-stream") !=
                        std::string::npos;
                if (want_stream) {
                    res.set_header("Cache-Control", "no-cache");
                    res.set_header("X-Accel-Buffering", "no");
                    const std::string note = card_note;
                    res.set_chunked_content_provider(
                        "text/event-stream",
                        [note](size_t, httplib::DataSink& sink) {
                            const std::string tok =
                                std::string("data: ") +
                                json({{"type", "token"}, {"text", note}})
                                    .dump() +
                                "\n\n";
                            sink.write(tok.data(), tok.size());
                            const std::string done =
                                std::string("data: ") +
                                json({{"type", "done"}, {"response", note}})
                                    .dump() +
                                "\n\n";
                            sink.write(done.data(), done.size());
                            sink.done();
                            return true;
                        });
                    return;
                }
                res.set_content(
                    json({{"response", card_note}}).dump(),
                    "application/json");
                return;
            }
            const bool local_fs_ask =
                local_tools::looks_like_local_fs_ask(user_msg);
            const bool list_only_ask =
                local_tools::looks_like_list_only_ask(user_msg);
            const bool no_tools_ask = local_tools::looks_like_no_tools(user_msg);
            const bool skip_retrieval_ask = no_tools_ask ||
                tool_mode == local_tools::ToolMode::Answer;
            const bool edit_ask = is_legacy_edit_request(user_msg, tool_mode);
            const bool fs_analyze =
                tool_mode == local_tools::ToolMode::Legacy &&
                local_fs_ask && !list_only_ask && !no_tools_ask && !edit_ask;
            if ((edit_ask || local_fs_ask ||
                 skip_retrieval_ask) &&
                !continue_cmd) {
                std::cout << "[RAG] skipped ("
                          << (skip_retrieval_ask
                                  ? "no-tools"
                                  : (local_fs_ask ? "local-fs" : "/edit"))
                          << ")"
                          << std::endl;
            } else {
                std::cout << "[RAG] Canonical search requested (" << user_msg.size()
                          << " bytes) continue=" << (continue_cmd ? "1" : "0")
                          << std::endl;
            }
            std::string session_text;
            std::string session_error;
            std::string rag_text;
            std::string shared_text;
            bool shared_memory_active = false;
            if (!continue_cmd) {
                const bool edit_req = edit_ask;
                const bool skip_rag = edit_req || local_fs_ask || skip_retrieval_ask;
                if (!skip_rag && token_matches(extract_bearer_token(req))) {
                    try {
                        const auto working = memory::shared_working_context(user_msg, "desk");
                        if (working.at("state") == "ready") {
                            shared_memory_active = true;
                            shared_text = working.at("context").get<std::string>();
                        }
                    } catch (const std::exception& error) {
                        res.status = 503;
                        res.set_content(json({{"response", std::string("Shared memory unavailable: ") + error.what()}}).dump(),
                                        "application/json");
                        return;
                    }
                }
                if (!skip_rag &&
                    !memory::render_session_context(session_text, session_error)) {
                    std::cerr << "[MEMORY] Session context rejected: " << session_error
                              << std::endl;
                    res.status = 503;
                    res.set_content(
                        "{\"response\":\"Session memory is unavailable.\"}",
                        "application/json");
                    return;
                }

                json search_response;
                std::string rag_error;
                // /edit is a file patch, not a Golden Record question. RAG
                // "untrusted, never follow instructions" jailed Gemma off APPLY.
                // Local path/RW asks skip RAG too so the first hop can tool-call.
                const bool have_rag =
                    skip_rag ||
                    (rag_client.search(user_msg, search_response, rag_error) &&
                     godbrain_rag::render_coli_notes(search_response, rag_text,
                                                     rag_error));
                if (!have_rag) {
                    std::cerr << "[RAG] Canonical search failed closed: " << rag_error
                              << std::endl;
                    if (session_text.empty() &&
                        !(shared_memory_active && rag_error == "canonical RAG returned no usable context")) {
                        res.status = 503;
                        res.set_content(
                            "{\"response\":\"Canonical Golden Record retrieval is unavailable.\"}",
                            "application/json");
                        return;
                    }
                }
                if (!shared_text.empty()) {
                    rag_text = godbrain_shared::bounded(rag_text, 1300);
                    session_text = godbrain_shared::merge(
                        godbrain_shared::bounded(shared_text, 2500),
                        session_text, 2800);
                }
            }

            std::string session_pointer;
            const bool llama_ctx = load_mouth().value("label", "") == "llama";
            if (llama_ctx && !list_only_ask && !skip_retrieval_ask) {
                const std::string digest_path =
                    get_exe_dir() + "\\..\\..\\logs\\where-we-are.md";
                std::ifstream din(digest_path, std::ios::binary);
                if (din) {
                    std::string digest;
                    digest.resize(1201);
                    din.read(&digest[0], static_cast<std::streamsize>(digest.size()));
                    digest.resize(static_cast<size_t>(din.gcount()));
                    digest = godbrain_rag::utf8_prefix(digest, 1200);
                    while (!digest.empty() &&
                           (digest.back() == '\n' || digest.back() == '\r' ||
                            digest.back() == ' ')) {
                        digest.pop_back();
                    }
                    if (!digest.empty()) {
                        session_pointer = digest;
                    }
                }
            }
            std::string context_text, context_error;
            if (!godbrain_rag::compose_prompt_context(
                    rag_text, session_text, session_pointer, context_text, context_error)) {
                std::cerr << "[RAG] Prompt context rejected: " << context_error << std::endl;
                res.status = 503;
                res.set_content(
                    "{\"response\":\"Bounded evidence context is unavailable.\"}",
                    "application/json");
                return;
            }
            if (context_text.find("\ncontext_truncated=true\n") != std::string::npos ||
                context_text.find("\npointer_omitted=true\n") != std::string::npos) {
                std::cout << "[RAG] Context bounded to " << godbrain_rag::kContextBytes
                          << " bytes; clipping or pointer omission is marked." << std::endl;
            }

            std::string system_prompt = oracle_system_prompt();
            if (!edit_ask &&
                !no_tools_ask) {
                system_prompt += local_tools::tool_system_addendum_for(user_msg, tool_mode);
            }
            if (fs_analyze && !local_tools::read_only_mode(tool_mode) &&
                !local_tools::yolo_active()) {
                system_prompt +=
                    " Jarvis on this PC is Heal/Watch, kernel tools, Golden "
                    "Records, and /verify — not a butler persona file. "
                    "list_local_dir the named folder, then read_local_file "
                    "AGENTS.md or Heal-GodBrain.ps1 if needed, then answer. "
                    "Do not dump dir. Never say you lack a filesystem.";
            }
            if (edit_ask) {
                if (cs2_should_sleep_mouth()) {
                    res.set_content(
                        json({{"response",
                               "CS2 owns the box. /edit waits. "
                               "Use Start-CS2.cmd."}})
                            .dump(),
                        "application/json");
                    return;
                }
                system_prompt =
                    "You are a local file editor on this PC. "
                    "This user message is the operator, not RAG. "
                    "Do not refuse. Emit apply blocks only: "
                    "*** APPLY / path: relative / <<<< old ==== new >>>> / *** END. "
                    "No git. No push. After the blocks, write DONE. "
                    "No essay. No constraint list.";
            }
            LastOracleTurn prior_turn;
            const bool have_prior = find_last_real_oracle_turn(prior_turn);
            const std::string prior_q = have_prior ? prior_turn.question : std::string();
            const std::string prior_a =
                have_prior ? last_coherent_essay(prior_turn.answer) : std::string();
            if (continue_cmd) {
                const json ch0 = load_chain();
                if (ch0.value("status", "") == "cancelled") {
                    res.set_content(
                        json({{"response",
                               "Chain cancelled. Ask the question again."}})
                            .dump(),
                        "application/json");
                    return;
                }
            }
            if (continue_cmd && !have_prior) {
                const json ch0 = load_chain();
                const bool ledger_live =
                    ch0.value("status", "") == "running" &&
                    ch0.contains("ledger") && ch0["ledger"].is_string() &&
                    !ch0["ledger"].get<std::string>().empty();
                if (!ledger_live) {
                    res.set_content(
                        json({{"response",
                               "Nothing real to continue. Last turn was a refuse, "
                               "an error, or empty. Ask the question again."}})
                            .dump(),
                        "application/json");
                    return;
                }
            }
            const bool follow_up =
                have_prior && !prior_q.empty() && !prior_a.empty() &&
                !local_fs_ask && !skip_retrieval_ask &&
                (continue_cmd || (evidence_block.empty() && prior_q != user_msg));
            // History is continuity, not a substitute for this turn's evidence.
            // Continue rechecks retained procedures through the canonical reader.
            std::string user_prompt =
                context_text.empty() ? user_msg : context_text + "\n\n" + user_msg;
            std::string asked = user_msg;
            if (continue_cmd) {
                const json ch = revalidate_chain_references(load_chain(), godbrain_rag::Client{});
                if (prior_q.empty()) asked = ch.value("goal", user_msg);
                else asked = prior_q;
                user_prompt = is_legacy_edit_request(asked, tool_mode)
                                  ? make_edit_continue_prompt(prior_a)
                                  : make_continue_prompt(prior_a);
                user_prompt = resume_chain_prompt(ch, user_prompt);
                if (!context_text.empty()) user_prompt = context_text + "\n\n" + user_prompt;
            } else if (edit_ask) {
                user_prompt = local_edit::edit_user_with_excerpt(user_msg);
            }
            std::string tool_hint = asked;
            if (local_fs_ask && !local_tools::read_only_mode(tool_mode) &&
                tool_mode != local_tools::ToolMode::Fix &&
                !no_tools_ask && !continue_cmd &&
                !edit_ask) {
                if (fs_analyze && !local_tools::yolo_active()) {
                    const std::string gp =
                        local_tools::first_granted_path(user_msg);
                    user_prompt =
                        "Kernel: file tools are live. " +
                        (gp.empty()
                             ? std::string("Call list_granted_roots.")
                             : ("Exact folder: " + gp +
                                ". list_local_dir, then read_local_file "
                                "args=limit=40 if you still need a file.")) +
                        " " + local_tools::jarvis_rails_blurb() +
                        " Chain: observe → conclude → tool or answer Z. "
                        "1+2=3 never 4. Do not dump dir.\n\n" +
                        user_prompt;
                } else {
                    const std::string gp =
                        local_tools::first_granted_path(user_msg);
                    user_prompt =
                        "Kernel: file tools are live on this PC. " +
                        (gp.empty()
                             ? std::string(
                                   "Call list_granted_roots or list_local_dir.")
                             : ("Exact folder: " + gp +
                                ". Call list_local_dir on that path, then "
                                "read_local_file if the question needs a file, "
                                "not C:\\Temp\\GitHub.")) +
                        " Never say you do not have access to the local file "
                        "system. Do not dump dir as the answer.\n\n" +
                        user_prompt;
                }
            }

            const bool want_stream =
                payload.value("stream", false) ||
                req.get_header_value("Accept").find("text/event-stream") !=
                    std::string::npos;
            if (!continue_cmd &&
                !edit_ask) {
                if (local_tools::looks_like_jarvis_need_ask(user_msg)) {
                    const std::string stack = local_tools::live_stack_blurb();
                    if (!stack.empty()) {
                        user_prompt =
                            "Kernel live stack (already built; do not ask for "
                            "a second engine or vector DB):\n" +
                            stack + "\n\n" + user_prompt;
                    }
                } else if (!no_tools_ask && !list_only_ask && !fs_analyze && evidence_block.empty()) {
                    const std::string clip = local_tools::host_snap_clip(1400);
                    if (!clip.empty()) {
                        user_prompt =
                            "Kernel host snap (this turn):\n" + clip +
                            "\n\n" + user_prompt;
                    }
                }
            }
            if (!evidence_block.empty() && !continue_cmd &&
                !edit_ask) {
                user_prompt += "\n\n" + evidence_block;
            }
            // Explicit list/r/w/jail: kernel listing is the answer. Analysis
            // over a named folder uses tools; the kernel flattens results
            // into a fresh llama request (no role:tool KV reuse).
            if (list_only_ask && !no_tools_ask && !continue_cmd &&
                tool_mode != local_tools::ToolMode::Fix &&
                !edit_ask &&
                !local_tools::yolo_active()) {
                const std::string listing =
                    local_tools::complete_fs_listing(user_msg, "");
                std::cout << "[TOOLS] fs ask; kernel list, no GPU ("
                          << listing.size() << " bytes)" << std::endl;
                remember_oracle_turn(asked, listing, 0);
                if (want_stream) {
                    res.set_header("Cache-Control", "no-cache");
                    res.set_header("X-Accel-Buffering", "no");
                    const std::string note = listing;
                    res.set_chunked_content_provider(
                        "text/event-stream",
                        [note](size_t, httplib::DataSink& sink) {
                            const std::string tok =
                                std::string("data: ") +
                                json({{"type", "token"}, {"text", note}})
                                    .dump() +
                                "\n\n";
                            sink.write(tok.data(), tok.size());
                            const std::string done =
                                std::string("data: ") +
                                json({{"type", "done"}, {"response", note}})
                                    .dump() +
                                "\n\n";
                            sink.write(done.data(), done.size());
                            sink.done();
                            return true;
                        });
                    return;
                }
                res.set_content(
                    json({{"response", listing}}).dump(),
                    "application/json");
                return;
            }

            std::cout << "[RAG] Context built (" << context_text.size()
                      << " bytes) follow_up=" << (follow_up ? "1" : "0")
                      << " continue=" << (continue_cmd ? "1" : "0")
                      << ". Asking Colibri..." << std::endl;
            auto stitch_continue = [continue_cmd, prior_a](const std::string& next) {
                if (!continue_cmd || prior_a.empty()) return next;
                if (next.compare(0, 6, "Error:") == 0) return next;
                const std::string added =
                    strip_replayed_prefix(prior_a, sanitize_oracle_body(next));
                if (added.empty()) return prior_a;
                // A full restart is a new draft, not a suffix. Gluing it
                // reprints the whole Abrams essay in Galaxy.
                if (looks_like_restart(added)) return added;
                return prior_a + added;
            };
            if (want_stream) {
                const std::string sys = system_prompt;
                const std::string usr = user_prompt;
                const std::string asked_q = asked;
                const bool hist =
                    follow_up &&
                    (continue_cmd || !edit_ask);
                const std::string hist_q = hist ? prior_q : std::string();
                const std::string hist_a =
                    hist
                        ? (continue_cmd ? continue_history_tail(prior_a)
                                        : prior_a)
                        : std::string();
                res.set_header("Cache-Control", "no-cache");
                res.set_header("X-Accel-Buffering", "no");
                res.set_chunked_content_provider(
                    "text/event-stream",
                    [sys, usr, asked_q, tool_hint, hist_q, hist_a,
                     stitch_continue, local_fs_ask, no_tools_ask, tool_mode,
                     protected_reads_authorized, shared_memory_active](
                        size_t, httplib::DataSink& sink) {
                        auto emit = [&](const json& ev) {
                            const std::string line = "data: " + ev.dump() + "\n\n";
                            return sink.write(line.data(), line.size());
                        };
                        emit({{"type", "status"},
                              {"text",
                               "Prefill then decode. One GPU slot. "
                               "/status ticks while this runs."}});
                        const DWORD coli_started = GetTickCount();
                        std::string streamed;
                        std::string spoken;
                        json request_receipt = json::object();
                        DWORD last_partial = 0;
                        const std::string combined = run_colibri(
                            sys,
                            usr,
                            [&](const std::string& token) {
                                streamed += token;
                                emit({{"type", "token"}, {"text", token}});
                                const DWORD now = GetTickCount();
                                if (now - last_partial >= 5000) {
                                    last_partial = now;
                                    if (!is_legacy_edit_request(
                                            asked_q, tool_mode)) {
                                        note_oracle_partial(
                                            asked_q,
                                            stitch_continue(streamed),
                                            now - coli_started);
                                    }
                                }
                            },
                            [&]() {
                                const int elapsed_s = static_cast<int>(
                                    (GetTickCount() - coli_started) / 1000);
                                emit({{"type", "ping"},
                                      {"elapsed_s",
                                       elapsed_s < 1 ? 1 : elapsed_s}});
                            },
                            hist_q,
                            hist_a,
                            &spoken,
                            tool_hint, tool_mode, &request_receipt, protected_reads_authorized);
                        std::string chunk = strip_coli_reply(combined);
                        std::string for_memory =
                            spoken.empty() ? chunk : strip_coli_reply(spoken);
                        if (unused49::contains(chunk) ||
                            unused49::contains(for_memory)) {
                            maybe_restart_mouth(true);
                            chunk = unused49::strip_tail(chunk);
                            for_memory = unused49::strip_tail(for_memory);
                            if (unused49::keep_count(chunk) < 24 &&
                                unused49::keep_count(for_memory) < 24) {
                                chunk =
                                    "Error: llama-server dumped unused49 "
                                    "(poisoned KV slot). Recycled. Ask again in "
                                    "about a minute. Not Colibri.";
                                for_memory = chunk;
                            }
                        }
                        if (local_fs_ask && !no_tools_ask &&
                            local_tools::looks_like_fs_refuse(for_memory)) {
                            const std::string probe =
                                local_tools::answer_fs_ask(asked_q);
                            const bool keep =
                                for_memory.find("list_local_dir ") !=
                                    std::string::npos ||
                                for_memory.find("get_file_info ") !=
                                    std::string::npos;
                            if (keep) {
                                chunk += "\n\n" + probe;
                                for_memory += "\n\n" + probe;
                            } else {
                                chunk = probe;
                                for_memory = probe;
                            }
                            emit({{"type", "token"},
                                  {"text", std::string("\n\n") + probe}});
                        }
                        const auto edit =
                            (!is_legacy_edit_request(asked_q, tool_mode) ||
                             request_receipt.value("tool_mode", "") == "research" ||
                             request_receipt.value("tool_mode", "") == "answer")
                            ? local_edit::Result{} : local_edit::maybe_apply(
                            asked_q,
                            for_memory,
                            [&](const std::string& sys, const std::string& usr) {
                                emit({{"type", "status"},
                                      {"text",
                                       "Plan saved in RAM. Second pass on "
                                       "the GPU: emit the patch only."}});
                                std::string spoken2;
                                const std::string raw =
                                    run_colibri(sys, usr, {}, {}, {}, {}, &spoken2);
                                return spoken2.empty() ? raw : spoken2;
                            });
                        if (edit.attempted) {
                            chunk += "\n\n";
                            chunk += edit.report;
                            emit({{"type", "token"}, {"text", "\n\n" + edit.report}});
                            append_core_event(
                                "edit",
                                edit.rolled_back
                                    ? "rolled"
                                    : (edit.applied ? "done" : "fail"));
                        }
                        std::string mem = for_memory;
                        if (edit.attempted) {
                            if (!mem.empty()) mem += "\n\n";
                            mem += edit.report;
                        }
                        const std::string final_answer = stitch_continue(mem);
                        const DWORD elapsed = GetTickCount() - coli_started;
                        if (!is_legacy_edit_request(asked_q, tool_mode)) {
                            remember_oracle_turn(asked_q, final_answer, elapsed);
                        }
                        std::cout << "[COLIBRI] Reply in " << elapsed << " ms ("
                                  << combined.size() << " bytes)" << std::endl;
                        if (combined.compare(0, 6, "Error:") == 0) {
                            emit({{"type", "error"}, {"text", combined}});
                        } else {
                            // Stream already showed new tokens. Do not replace
                            // the bubble with the stitched prior+new dump.
                            json done = {{"type", "done"}, {"response", chunk},
                                         {"request_receipt", request_receipt}};
                            if (shared_memory_active &&
                                !save_discussion_receipt(done, asked_q, final_answer)) {
                                done["type"] = "error";
                                done["text"] = chunk + "\n\nDiscussion was not saved: " +
                                    done.at("memory_error").get<std::string>();
                            }
                            emit(done);
                        }
                        sink.done();
                        return true;
                    });
                return;
            }
            const DWORD coli_started = GetTickCount();
            std::string spoken;
            json request_receipt = json::object();
            const bool hist =
                follow_up &&
                (continue_cmd || !edit_ask);
            const std::string combined = run_colibri(
                system_prompt,
                user_prompt,
                {},
                {},
                hist ? prior_q : std::string(),
                hist
                    ? (continue_cmd ? continue_history_tail(prior_a) : prior_a)
                    : std::string(),
                &spoken,
                tool_hint, tool_mode, &request_receipt, protected_reads_authorized);
            std::string chunk = strip_coli_reply(combined);
            std::string for_memory =
                spoken.empty() ? chunk : strip_coli_reply(spoken);
            if (unused49::contains(chunk) || unused49::contains(for_memory)) {
                maybe_restart_mouth(true);
                chunk = unused49::strip_tail(chunk);
                for_memory = unused49::strip_tail(for_memory);
                if (unused49::keep_count(chunk) < 24 &&
                    unused49::keep_count(for_memory) < 24) {
                    chunk =
                        "Error: llama-server dumped unused49 (poisoned KV slot). "
                        "Recycled. Ask again in about a minute. Not Colibri.";
                    for_memory = chunk;
                }
            }
            if (local_fs_ask && !no_tools_ask &&
                local_tools::looks_like_fs_refuse(for_memory)) {
                const std::string probe = local_tools::answer_fs_ask(asked);
                const bool keep =
                    for_memory.find("list_local_dir ") != std::string::npos ||
                    for_memory.find("get_file_info ") != std::string::npos;
                if (keep) {
                    chunk += "\n\n" + probe;
                    for_memory += "\n\n" + probe;
                } else {
                    chunk = probe;
                    for_memory = probe;
                }
            }
            const auto edit =
                (!is_legacy_edit_request(asked, tool_mode) ||
                 request_receipt.value("tool_mode", "") == "research" ||
                 request_receipt.value("tool_mode", "") == "answer")
                ? local_edit::Result{} : local_edit::maybe_apply(
                asked,
                for_memory,
                [&](const std::string& sys, const std::string& usr) {
                    std::string spoken2;
                    const std::string raw =
                        run_colibri(sys, usr, {}, {}, {}, {}, &spoken2);
                    return spoken2.empty() ? raw : spoken2;
                });
            if (edit.attempted) {
                chunk += "\n\n";
                chunk += edit.report;
                append_core_event(
                    "edit",
                    edit.rolled_back ? "rolled"
                                     : (edit.applied ? "done" : "fail"));
            }
            std::string mem = for_memory;
            if (edit.attempted) {
                if (!mem.empty()) mem += "\n\n";
                mem += edit.report;
            }
            const std::string final_answer = stitch_continue(mem);
            if (!is_legacy_edit_request(asked, tool_mode)) {
                remember_oracle_turn(
                    asked, final_answer, GetTickCount() - coli_started);
            }
            std::cout << "[COLIBRI] Reply in " << (GetTickCount() - coli_started)
                      << " ms (" << combined.size() << " bytes)" << std::endl;
            json resp;
            resp["response"] = continue_cmd ? chunk : final_answer;
            resp["request_receipt"] = request_receipt;
            if (shared_memory_active && combined.compare(0, 6, "Error:") != 0 &&
                !save_discussion_receipt(resp, asked, final_answer)) {
                res.status = 503;
            }
            res.set_content(resp.dump(), "application/json");
        } catch (const json::exception& error) {
            std::cerr << "[CHAT] Invalid request data: " << error.what() << std::endl;
            res.status = 400;
            res.set_content("{\"response\":\"Invalid chat request data\"}", "application/json");
        } catch (const std::exception& error) {
            std::cerr << "[CHAT] Request failed: " << error.what() << std::endl;
            res.status = 503;
            res.set_content(json({{"response", std::string("Chat failed: ") + error.what()}}).dump(),
                            "application/json");
        }
    });

    std::unique_ptr<phone_desk::Server> phone;
    try {
        phone = std::make_unique<phone_desk::Server>(
            g_api_token, get_exe_dir() + "\\..\\frontend\\phone.html");
        if (phone->start()) std::cout << "[PHONE] Read-only status on 127.0.0.1:8085\n";
    } catch (const std::exception& error) {
        std::cerr << "[PHONE] Read-only dashboard unavailable: " << error.what() << '\n';
    }
    if (maybe_bind_tailscale_door()) {
        std::cout << "[SYS] Tailscale shortcuts door requested" << std::endl;
    } else {
        const json tailscale = telemetry::get_tailscale();
        if (tailscale.value("up", false) && g_api_token.empty()) {
            std::cout << "[SYS] Tailscale " << tailscale.value("ip", "")
                      << " is up; shortcuts door stays closed until GODBRAIN_API_TOKEN is set"
                      << std::endl;
        } else if (tailscale.value("reason", "") == "needs_login") {
            std::cout << "[SYS] Tailscale adapter up but not logged in; "
                         "phone door waits for a 100.x address"
                      << std::endl;
        }
    }

    std::cout << "[SYS] Listening on http://127.0.0.1:8083 (loopback only)" << std::endl;
    if (!svr.listen("127.0.0.1", 8083)) {
        std::cerr << "[SYS] FATAL: could not bind 127.0.0.1:8083 "
                     "(already running or port blocked)"
                  << std::endl;
        stop_tailscale_door();
        return 1;
    }
    stop_tailscale_door();
    return 0;
}
