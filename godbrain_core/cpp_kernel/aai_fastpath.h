#pragma once
#include <algorithm>
#include <cctype>
#include <cstdint>
#include <iomanip>
#include <sstream>
#include <string>
#include <vector>
#include "json.hpp"

namespace godbrain_aai {

using json = nlohmann::json;

struct FastPathResult {
    bool matched = false;
    std::string route;
    std::string response;
};

inline std::string lower_ascii(const std::string& input) {
    std::string out;
    out.reserve(input.size());
    for (unsigned char c : input) {
        out.push_back(static_cast<char>(std::tolower(c)));
    }
    return out;
}

inline std::string trim_ascii(const std::string& input) {
    size_t start = 0;
    while (start < input.size() && std::isspace(static_cast<unsigned char>(input[start]))) ++start;
    size_t end = input.size();
    while (end > start && std::isspace(static_cast<unsigned char>(input[end - 1]))) --end;
    return input.substr(start, end - start);
}

inline bool is_word_char(char c) {
    unsigned char uc = static_cast<unsigned char>(c);
    return std::isalnum(uc) != 0 || uc == '_';
}

inline bool has_word(const std::string& lowered, const std::string& term) {
    if (term.empty() || lowered.size() < term.size()) return false;
    size_t pos = 0;
    while ((pos = lowered.find(term, pos)) != std::string::npos) {
        const bool left_ok = (pos == 0) || !is_word_char(lowered[pos - 1]);
        const size_t after = pos + term.size();
        const bool right_ok = (after == lowered.size()) || !is_word_char(lowered[after]);
        if (left_ok && right_ok) return true;
        pos += 1;
    }
    return false;
}

inline bool has_any_word(const std::string& lowered, const std::vector<std::string>& terms) {
    for (const auto& term : terms) {
        if (has_word(lowered, term)) return true;
    }
    return false;
}

inline bool starts_with_any(const std::string& lowered, const std::vector<std::string>& prefixes) {
    for (const auto& p : prefixes) {
        if (lowered.size() >= p.size() && lowered.compare(0, p.size(), p) == 0) return true;
    }
    return false;
}

inline std::string json_str(const json& obj, const char* key, const std::string& fallback = "unknown") {
    if (!obj.is_object() || !obj.contains(key)) return fallback;
    const auto& v = obj.at(key);
    if (v.is_string()) {
        const auto s = trim_ascii(v.get<std::string>());
        return s.empty() ? fallback : s;
    }
    if (v.is_number_integer()) return std::to_string(v.get<int64_t>());
    if (v.is_number_unsigned()) return std::to_string(v.get<uint64_t>());
    return fallback;
}

inline bool json_u64(const json& obj, const char* key, uint64_t& out) {
    if (!obj.is_object() || !obj.contains(key)) return false;
    const auto& v = obj.at(key);
    if (v.is_number_unsigned()) {
        out = v.get<uint64_t>();
        return true;
    }
    if (v.is_number_integer()) {
        const int64_t signed_val = v.get<int64_t>();
        if (signed_val >= 0) {
            out = static_cast<uint64_t>(signed_val);
            return true;
        }
    }
    return false;
}

inline std::string json_u64_str(const json& obj, const char* key, const std::string& fallback = "unknown") {
    uint64_t value = 0;
    return json_u64(obj, key, value) ? std::to_string(value) : fallback;
}

inline bool should_skip_fastpath(const std::string& message, bool force_gpu, bool allow_exec) {
    if (force_gpu || allow_exec) return true;
    const std::string trimmed = trim_ascii(message);
    if (trimmed.empty() || trimmed[0] == '/') return true;
    const std::string lo = lower_ascii(trimmed);
    if (lo.find("http://") != std::string::npos ||
        lo.find("https://") != std::string::npos ||
        lo.find("github.com/") != std::string::npos) {
        return true;
    }
    static const std::vector<std::string> kActionTerms = {
        "remember", "save", "store", "write", "create", "generate", "build",
        "fix", "edit", "patch", "refactor", "debug", "run", "execute",
        "script", "code", "ascii", "banner", "art", "ansi", "old glory",
        "summarize", "compare", "draft", "translate", "flash", "overclock",
        "upgrade", "update", "install", "uninstall", "delete", "remove",
        "restart", "stop", "start", "explain", "why", "how do i", "how to",
        "benchmark", "diagnose", "troubleshoot", "recommend", "suggest",
    };
    return has_any_word(lo, kActionTerms);
}

inline FastPathResult try_host_fact_answer(const std::string& message,
                                           const json& live_profile,
                                           const json& shared_context,
                                           bool force_gpu,
                                           bool allow_exec) {
    if (should_skip_fastpath(message, force_gpu, allow_exec)) return {};
    const std::string trimmed = trim_ascii(message);
    if (trimmed.size() > 160) return {};
    const std::string lo = lower_ascii(trimmed);

    // Exclude live telemetry, troubleshooting, conceptual, and sizing questions.
    static const std::vector<std::string> kNonInventoryTerms = {
        "temp", "temperature", "temps", "usage", "utilization", "load", "free",
        "available", "clock", "clocks", "freq", "frequency", "fan", "rpm",
        "watt", "watts", "power", "voltage", "crash", "crashing", "crashed",
        "freeze", "freezing", "lag", "slow", "need", "needs", "require",
        "requires", "support", "supports", "secure boot", "tpm", "xmp", "expo",
        "vs", "versus", "better", "buy", "price", "bottleneck", "driver",
        "settings", "setting", "menu", "enter", "key", "shortcut",
    };
    if (has_any_word(lo, kNonInventoryTerms)) return {};

    // Require clear host-inventory intent (possessive/local phrasing or short bare spec label).
    const bool has_host_intent =
        has_any_word(lo, {
            "my", "this pc", "this host", "this machine", "this computer",
            "installed", "do i have", "have i got", "specs", "system info",
            "host info", "host profile", "hardware summary", "pc info",
        }) ||
        lo == "bios" || lo == "bios version" || lo == "uefi" ||
        lo == "cpu" || lo == "gpu" || lo == "ram" || lo == "dimms" ||
        lo == "motherboard" || lo == "mainboard" || lo == "baseboard" || lo == "mobo" ||
        lo == "windows version" || lo == "windows build" || lo == "os version" || lo == "os pin";
    if (!has_host_intent) return {};

    const bool want_specs = has_any_word(lo, {
        "specs", "system info", "host info", "host profile", "my pc",
        "my hardware", "what hardware", "hardware summary", "pc info"
    });
    const bool want_bios = has_any_word(lo, {"bios", "uefi"});
    const bool want_board = has_any_word(lo, {"motherboard", "mainboard", "baseboard", "mobo"});
    const bool want_cpu = has_any_word(lo, {"cpu", "processor"});
    const bool want_gpu = has_any_word(lo, {"gpu", "graphics card", "video card", "vram"});
    const bool mentions_shared_mem =
        lo.find("shared memory") != std::string::npos ||
        lo.find("memory store") != std::string::npos ||
        lo.find("rag") != std::string::npos;
    const bool want_ram = !mentions_shared_mem && (
        has_any_word(lo, {"ram", "dimm", "dimms"}) ||
        (has_word(lo, "memory") && has_any_word(lo, {"my", "specs", "speed", "sticks", "gb", "gib", "installed", "much"}))
    );
    const bool want_os =
        has_any_word(lo, {"windows", "os"}) &&
        has_any_word(lo, {"version", "build", "pin", "edition", "ubr"});

    if (!want_specs && !want_bios && !want_board && !want_cpu && !want_gpu && !want_ram && !want_os) {
        return {};
    }

    const json bios = live_profile.value("bios", json::object());
    const json board = live_profile.value("baseboard", json::object());
    const std::string host = json_str(live_profile, "computer_name");
    const std::string os_pin = json_str(live_profile, "os_pin");
    const std::string bios_vendor = json_str(bios, "vendor");
    const std::string bios_ver = json_str(bios, "version");
    const std::string bios_date = json_str(bios, "release_date");
    const std::string board_mfg = json_str(board, "manufacturer");
    const std::string board_prod = json_str(board, "product");
    const std::string board_ver = json_str(board, "version", "");
    const std::string cpu = json_str(live_profile, "cpu");
    uint64_t threads = 0;
    json_u64(live_profile, "logical_processors", threads);
    uint64_t ram_gb = 0;
    const bool have_ram_gb = json_u64(live_profile, "total_physical_ram_gb", ram_gb);

    std::ostringstream out;
    out << "[0-GPU · Live Host Sensor]\n";

    if (want_specs || want_os) {
        out << "Host: " << host << " | Windows: " << os_pin << "\n";
    }
    if (want_specs || want_bios) {
        out << "BIOS: " << bios_vendor << " version " << bios_ver << " (dated " << bios_date << ") on "
            << board_mfg << " " << board_prod;
        if (!board_ver.empty() && board_ver != "unknown") out << " (" << board_ver << ")";
        out << "\n";
        if (shared_context.is_object() && shared_context.contains("host_profile") &&
            shared_context["host_profile"].is_object()) {
            const auto cached_bios = json_str(shared_context["host_profile"].value("bios", json::object()), "version", "");
            if (!cached_bios.empty() && cached_bios != "unknown" && cached_bios != bios_ver) {
                out << "Note: cached MongoDB host index lists BIOS " << cached_bios
                    << " (stale vs live registry " << bios_ver << "); run 'aai index' to refresh.\n";
            }
        }
    }
    if ((want_specs || want_board) && !want_bios) {
        out << "Motherboard: " << board_mfg << " " << board_prod;
        if (!board_ver.empty() && board_ver != "unknown") out << " (" << board_ver << ")";
        out << " | BIOS " << bios_ver << " (" << bios_date << ")\n";
    }
    if (want_specs || want_cpu) {
        out << "CPU: " << cpu;
        if (threads > 0) out << " (" << threads << " logical processors)";
        out << "\n";
    }
    if (want_specs || want_gpu) {
        out << "GPU: ";
        if (live_profile.contains("gpus") && live_profile["gpus"].is_array() && !live_profile["gpus"].empty()) {
            bool first = true;
            for (const auto& g : live_profile["gpus"]) {
                if (!g.is_object()) continue;
                if (!first) out << "; ";
                first = false;
                uint64_t vram_bytes = 0;
                const bool have_vram = json_u64(g, "dedicated_vram_bytes", vram_bytes);
                out << json_str(g, "name") << " (";
                if (have_vram) out << (vram_bytes / (1024ULL * 1024ULL)) << " MiB dedicated VRAM";
                else out << "VRAM unknown";
                out << ")";
            }
        } else {
            out << "none reported by DXGI";
        }
        out << "\n";
    }
    if (want_specs || want_ram) {
        out << "RAM: " << (have_ram_gb ? (std::to_string(ram_gb) + " GiB usable floor") : "unknown");
        if (live_profile.contains("memory_devices") && live_profile["memory_devices"].is_array() &&
            !live_profile["memory_devices"].empty()) {
            out << " | DIMMs: ";
            bool first = true;
            for (const auto& d : live_profile["memory_devices"]) {
                if (!d.is_object()) continue;
                if (!first) out << "; ";
                first = false;
                uint64_t cap_bytes = 0;
                const bool have_cap = json_u64(d, "capacity_bytes", cap_bytes);
                const std::string cap_label = have_cap
                    ? (std::to_string(cap_bytes / (1024ULL * 1024ULL * 1024ULL)) + " GiB")
                    : "unknown GiB";
                const std::string cfg_mt = json_u64_str(d, "configured_speed_mt_s", "unknown");
                const std::string rated_mt = json_u64_str(d, "rated_speed_mt_s", "unknown");
                out << cap_label << " " << json_str(d, "part_number", "DIMM")
                    << " (" << cfg_mt << "/" << rated_mt << " MT/s)";
            }
            out << " [firmware-reported, not live clocks]";
        }
        out << "\n";
    }

    std::string text = trim_ascii(out.str());
    return {true, "zero_gpu_host_sensor", std::move(text)};
}

inline std::string extract_verified_section(const std::string& full_context) {
    // Only lines emitted by godbrain_rag::render_coli_notes before host_index.status= belong
    // to Verified Golden Records. Never include host_index, research, or discussion lines.
    const std::string host_marker = "host_index.status=";
    const size_t host_pos = full_context.find(host_marker);
    const std::string before_host = (host_pos == std::string::npos)
        ? full_context
        : full_context.substr(0, host_pos);

    std::istringstream iss(before_host);
    std::ostringstream verified;
    std::string line;
    while (std::getline(iss, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        if (line.compare(0, 5, "note[") == 0) {
            verified << line << "\n";
        }
    }
    return trim_ascii(verified.str());
}

inline std::string extract_search_query(const std::string& message) {
    const std::string trimmed = trim_ascii(message);
    const std::string lo = lower_ascii(trimmed);
    static const std::vector<std::string> kPrefixes = {
        "what do we know about ", "what did we find about ", "what did we learn about ",
        "what do my notes say about ", "check vault for ", "search vault for ",
        "search mongodb for ", "find in mongodb ", "from mongodb ", "in mongodb ",
        "show notes on ", "show notes about ", "my notes on ", "my notes about ",
        "notes on ", "notes about ", "look up ", "lookup ", "recall ", "search ", "find ",
    };
    for (const auto& p : kPrefixes) {
        if (lo.size() > p.size() && lo.compare(0, p.size(), p) == 0) {
            std::string rest = trim_ascii(trimmed.substr(p.size()));
            while (!rest.empty() && (rest.back() == '?' || rest.back() == '.')) rest.pop_back();
            rest = trim_ascii(rest);
            if (!rest.empty()) return rest;
        }
    }
    return trimmed;
}

inline bool is_explicit_recall_query(const std::string& lowered) {
    return starts_with_any(lowered, {
        "recall ", "find ", "search ", "lookup ", "look up ", "check vault",
        "show notes", "my notes", "notes on ", "from mongodb", "in mongodb",
        "what do we know about ", "what did we find", "what did we learn"
    }) || has_any_word(lowered, {
        "vault", "mongodb", "golden record", "my notes", "any notes", "any research"
    });
}

inline FastPathResult try_mongodb_recall_answer(const std::string& message,
                                                const json& shared_context,
                                                bool gpu_unavailable,
                                                bool force_gpu,
                                                bool allow_exec) {
    if (force_gpu || allow_exec) return {};
    if (!shared_context.is_object() || shared_context.value("state", "") != "ready") return {};

    const std::string lo = lower_ascii(trim_ascii(message));
    const bool explicit_recall = is_explicit_recall_query(lo);
    if (!explicit_recall && should_skip_fastpath(message, false, false)) return {};
    if (!lo.empty() && lo[0] == '/') return {};

    const bool has_verified = shared_context.value("verified_manual", "") == "matched";
    const json research_records = (shared_context.contains("research") && shared_context["research"].is_object() &&
                                   shared_context["research"].contains("records") &&
                                   shared_context["research"]["records"].is_array())
        ? shared_context["research"]["records"]
        : json::array();

    if (!has_verified && research_records.empty()) return {};

    const bool concise_verified_lookup =
        has_verified && lo.size() <= 140 &&
        starts_with_any(lo, {"what is ", "what's ", "whats ", "what are ", "where is ", "who is ", "which ", "when did "});

    if (!gpu_unavailable && !explicit_recall && !concise_verified_lookup) {
        return {};
    }

    std::ostringstream out;
    if (gpu_unavailable) {
        out << "[0-GPU · MongoDB fallback — local model offline/busy]\n";
    } else {
        out << "[0-GPU · MongoDB direct]\n";
    }

    bool wrote_any = false;
    if (has_verified) {
        const std::string full = shared_context.value("context", std::string(""));
        const std::string verified_part = extract_verified_section(full);
        if (!verified_part.empty()) {
            out << "\nVerified Golden Records:\n" << verified_part << "\n";
            wrote_any = true;
        }
    }

    if (!research_records.empty()) {
        out << "\nResearch shelf (" << research_records.size() << " match"
            << (research_records.size() == 1 ? "" : "es") << ", untrusted working notes):\n";
        size_t idx = 1;
        for (const auto& rec : research_records) {
            if (!rec.is_object()) continue;
            const std::string title = json_str(rec, "title", "(untitled)");
            const std::string created = json_str(rec, "created_at", "");
            std::string body = trim_ascii(rec.value("text", std::string("")));
            if (body.size() > 700) {
                size_t cut = 700;
                while (cut > 0 && (static_cast<unsigned char>(body[cut]) & 0xC0) == 0x80) --cut;
                body = body.substr(0, cut) + "... [excerpt; open Workspace or /api/shelf for full note]";
            }
            out << "[" << idx++ << "] " << title;
            if (!created.empty() && created != "unknown") out << " (" << created << ")";
            out << "\n" << body << "\n\n";
            wrote_any = true;
        }
    }

    if (!wrote_any) return {};
    out << "(0-GPU direct read — use 'aai -Gpu' or 'aai! ...' to synthesize with Qwen.)";
    return {true, gpu_unavailable ? "zero_gpu_mongodb_fallback" : "zero_gpu_mongodb", trim_ascii(out.str())};
}

}  // namespace godbrain_aai
