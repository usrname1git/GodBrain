#include "godbrain/memory_store/dependencies.hpp"

#include "godbrain/memory_store/evidence.hpp"
#include "godbrain/memory_store/json.hpp"
#include "../../cpp_kernel/json.hpp"

#include <algorithm>
#include <cctype>
#include <chrono>
#include <cmath>
#include <ctime>
#include <memory>
#include <queue>
#include <set>
#include <sstream>
#include <stdexcept>
#include <utility>

#if defined(GODBRAIN_HAVE_MONGOC)
#include "projector.hpp"
#include <mongoc/mongoc.h>
#endif

namespace godbrain::memory {
namespace {

using J = nlohmann::json;

bool fail(std::string* error, const std::string& message) {
    if (error) *error = message;
    return false;
}

bool valid_utf8_text(const std::string& value, std::size_t cap, bool required) {
    if (value.size() > cap || value.find('\0') != std::string::npos ||
        (required && normalize_ws(value).empty())) {
        return false;
    }
    try {
        (void)J(value).dump();
        return true;
    } catch (const J::exception&) {
        return false;
    }
}

bool is_hex_lower(const std::string& s, std::size_t len) {
    if (s.size() != len) return false;
    for (unsigned char c : s) {
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return false;
    }
    return true;
}

bool valid_kind(const std::string& k) {
    return k == "quotes" || k == "depends_on" || k == "supersedes" || k == "contradicts";
}

bool valid_sector_name(const std::string& s) {
    if (s.empty() || s.size() > 64) return false;
    for (unsigned char c : s) {
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
              (c >= '0' && c <= '9') || c == '-' || c == '_')) {
            return false;
        }
    }
    return true;
}

// --- Deterministic contradiction detection helpers ---

struct Quantity {
    double value = 0.0;
    std::string raw_num;
    std::string unit;   // normalized unit family, or anchor word for bare numbers
    bool has_explicit_unit = false;
};

struct ClaimSignature {
    std::set<std::string> subject_tokens;
    std::vector<Quantity> quantities;
    bool has_negative_polarity = false;
    bool has_positive_polarity = false;
};

bool is_stopword(const std::string& w) {
    static const std::set<std::string> kStops = {
        "a", "an", "the", "is", "are", "was", "were", "be", "been", "being",
        "to", "of", "in", "on", "at", "for", "from", "by", "with", "as",
        "and", "or", "but", "if", "that", "this", "these", "those", "it",
        "its", "their", "our", "your", "all", "any", "into", "over", "per",
        "now", "only", "still", "will", "should", "must", "can", "may",
        "goes", "changed", "updated", "stays", "remains", "set", "has", "have",
        "standard", "current", "new", "old", "within", "after", "before",
    };
    return kStops.find(w) != kStops.end();
}

std::string canonical_unit(const std::string& raw) {
    if (raw == "d" || raw == "day" || raw == "days") return "days";
    if (raw == "h" || raw == "hr" || raw == "hrs" || raw == "hour" || raw == "hours") return "hours";
    if (raw == "m" || raw == "min" || raw == "mins" || raw == "minute" || raw == "minutes") return "minutes";
    if (raw == "s" || raw == "sec" || raw == "secs" || raw == "second" || raw == "seconds") return "seconds";
    if (raw == "ms" || raw == "msec" || raw == "millisecond" || raw == "milliseconds") return "ms";
    if (raw == "wk" || raw == "wks" || raw == "week" || raw == "weeks") return "weeks";
    if (raw == "mo" || raw == "mos" || raw == "month" || raw == "months") return "months";
    if (raw == "yr" || raw == "yrs" || raw == "year" || raw == "years") return "years";
    if (raw == "kb" || raw == "kib") return "kb";
    if (raw == "mb" || raw == "mib") return "mb";
    if (raw == "gb" || raw == "gib") return "gb";
    if (raw == "tb" || raw == "tib") return "tb";
    if (raw == "%" || raw == "pct" || raw == "percent") return "%";
    if (raw == "usd" || raw == "dollars" || raw == "dollar") return "usd";
    if (raw == "sek" || raw == "eur") return raw;
    return "";
}

bool is_numeric_token(const std::string& t, double* out) {
    if (t.empty()) return false;
    std::size_t idx = 0;
    if (t[0] == '-') {
        if (t.size() == 1) return false;
        idx = 1;
    }
    bool has_digit = false;
    bool has_dot = false;
    for (; idx < t.size(); ++idx) {
        unsigned char c = static_cast<unsigned char>(t[idx]);
        if (c >= '0' && c <= '9') {
            has_digit = true;
        } else if (c == '.' && !has_dot) {
            has_dot = true;
        } else {
            return false;
        }
    }
    if (!has_digit) return false;
    try {
        *out = std::stod(t);
        return std::isfinite(*out);
    } catch (...) {
        return false;
    }
}

bool is_negative_marker(const std::string& w) {
    return w == "not" || w == "never" || w == "disabled" || w == "disable" ||
           w == "cannot" || w == "cant" || w == "forbidden" || w == "prohibited" ||
           w == "blocked" || w == "denied" || w == "off" || w == "false" || w == "no";
}

bool is_positive_marker(const std::string& w) {
    return w == "enabled" || w == "enable" || w == "allowed" || w == "allow" ||
           w == "permitted" || w == "required" || w == "active" || w == "true";
}

std::string stem_simple(std::string w) {
    if (w.size() > 4 && w.back() == 's' && w[w.size() - 2] != 's') {
        w.pop_back();
    }
    return w;
}

ClaimSignature extract_signature(const std::string& text) {
    ClaimSignature sig;
    std::vector<std::string> raw_tokens;
    std::string cur;
    auto flush = [&]() {
        if (!cur.empty()) {
            raw_tokens.push_back(cur);
            cur.clear();
        }
    };
    for (std::size_t i = 0; i < text.size(); ++i) {
        unsigned char c = static_cast<unsigned char>(text[i]);
        auto next_is_digit = [&]() {
            return i + 1 < text.size() &&
                   text[i + 1] >= '0' && text[i + 1] <= '9';
        };
        auto prev_is_digit = [&]() {
            return !cur.empty() && cur.back() >= '0' && cur.back() <= '9';
        };
        if (c == '%' || c == '$') {
            flush();
            raw_tokens.push_back(std::string(1, static_cast<char>(c)));
        } else if (c == ',' && prev_is_digit() && next_is_digit()) {
            // Skip thousands separator inside numbers (e.g., 1,000 -> 1000).
            continue;
        } else if (c == '-' && cur.empty() &&
                   (next_is_digit() || (i + 2 < text.size() && text[i + 1] == '.' &&
                                        text[i + 2] >= '0' && text[i + 2] <= '9'))) {
            cur.push_back('-');
        } else if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                   (c >= '0' && c <= '9') || c == '.' || c == '_') {
            cur.push_back(static_cast<char>(std::tolower(c)));
        } else {
            flush();
        }
    }
    flush();

    // Split fused number+unit tokens like "30d", "14days", ".5s", "-10ms", "16gb".
    std::vector<std::string> tokens;
    tokens.reserve(raw_tokens.size() + 4);
    for (std::string tok : raw_tokens) {
        while (!tok.empty() && tok.back() == '.') tok.pop_back();
        while (tok.size() >= 2 && tok.front() == '.' &&
               !(tok[1] >= '0' && tok[1] <= '9')) {
            tok.erase(tok.begin());
        }
        if (tok == ".") tok.clear();
        if (tok.empty()) continue;
        std::size_t split = (tok[0] == '-') ? 1 : 0;
        bool saw_digit = false;
        while (split < tok.size() &&
               ((tok[split] >= '0' && tok[split] <= '9') || tok[split] == '.')) {
            if (tok[split] >= '0' && tok[split] <= '9') saw_digit = true;
            ++split;
        }
        if (saw_digit && split < tok.size()) {
            std::string num_part = tok.substr(0, split);
            std::string alpha_part = tok.substr(split);
            if (!canonical_unit(alpha_part).empty()) {
                tokens.push_back(num_part);
                tokens.push_back(alpha_part);
                continue;
            }
        }
        tokens.push_back(tok);
    }

    for (std::size_t i = 0; i < tokens.size(); ++i) {
        const std::string& tok = tokens[i];
        if (is_negative_marker(tok)) {
            sig.has_negative_polarity = true;
            continue;
        }
        if (is_positive_marker(tok)) {
            sig.has_positive_polarity = true;
            continue;
        }
        double val = 0.0;
        if (is_numeric_token(tok, &val)) {
            std::string unit;
            bool explicit_unit = false;
            if (i + 1 < tokens.size()) {
                unit = canonical_unit(tokens[i + 1]);
                if (!unit.empty()) explicit_unit = true;
            }
            if (!explicit_unit && i > 0 && tokens[i - 1] == "$") {
                unit = "usd";
                explicit_unit = true;
            }
            if (!explicit_unit && i > 0) {
                const std::string prev = stem_simple(tokens[i - 1]);
                if (prev == "port" || prev == "limit" || prev == "max" ||
                    prev == "min" || prev == "cap" || prev == "version" ||
                    prev == "attempt" || prev == "depth" || prev == "hop" ||
                    prev == "round" || prev == "window" || prev == "timeout" ||
                    prev == "retry" || prev == "count") {
                    unit = "anchor:" + prev;
                }
            }
            if (!unit.empty()) {
                sig.quantities.push_back(Quantity{val, tok, unit, explicit_unit});
            }
            continue;
        }
        if (!canonical_unit(tok).empty() || tok == "$" || tok == "%") continue;
        if (tok.size() < 2 || is_stopword(tok)) continue;
        sig.subject_tokens.insert(stem_simple(tok));
    }
    return sig;
}

}  // namespace

bool validate_dependency_request(const DependencyRequest& r, std::string* error) {
    if (r.action != "link" && r.action != "list" &&
        r.action != "cascade" && r.action != "contradictions") {
        return fail(error, "dependency action must be link, list, cascade, or contradictions");
    }
    if (r.limit < 1 || r.limit > 100) {
        return fail(error, "dependency limit must be an integer from 1 to 100");
    }
    if (r.action == "link") {
        if (!is_hex_lower(r.from_node_id, 24) || !is_hex_lower(r.to_node_id, 24)) {
            return fail(error, "dependency link requires 24 lowercase hex from_node_id and to_node_id");
        }
        if (r.from_node_id == r.to_node_id) {
            return fail(error, "dependency link cannot reference itself");
        }
        if (!valid_kind(r.kind)) {
            return fail(error, "dependency kind must be quotes, depends_on, supersedes, or contradicts");
        }
        if (!r.to_hash.empty() && !is_hex_lower(r.to_hash, 64)) {
            return fail(error, "dependency to_hash must be 64 lowercase hex characters");
        }
        const std::string reason = normalize_ws(r.reasoning);
        if (!valid_utf8_text(r.reasoning, kMaxJudgmentReason, true) ||
            static_cast<int>(reason.size()) < kMinJudgmentReason) {
            return fail(error, "dependency link requires reasoning between 4 and 2048 characters");
        }
        return true;
    }
    if (r.action == "list" || r.action == "cascade") {
        if (!is_hex_lower(r.node_id, 24)) {
            return fail(error, "dependency list/cascade requires 24 lowercase hex node_id");
        }
        return true;
    }
    // action == "contradictions"
    if (r.node_id.empty() && r.sector.empty()) {
        return fail(error, "dependency contradictions requires node_id or sector");
    }
    if (!r.node_id.empty() && !is_hex_lower(r.node_id, 24)) {
        return fail(error, "dependency contradictions node_id must be 24 lowercase hex characters");
    }
    if (!r.sector.empty() && !valid_sector_name(r.sector)) {
        return fail(error, "dependency contradictions sector is invalid");
    }
    return true;
}

bool parse_dependency_request(const Json& root, DependencyRequest* r, std::string* error) {
    static const char* const link_keys[] = {
        "command", "action", "from_node_id", "to_node_id", "to_hash", "kind", "reasoning", nullptr};
    static const char* const list_keys[] = {
        "command", "action", "node_id", "limit", nullptr};
    static const char* const contradictions_keys[] = {
        "command", "action", "node_id", "sector", "limit", nullptr};

    *r = DependencyRequest{};
    if (!json_string(root, "action", &r->action)) {
        return fail(error, "dependency action must be a string");
    }
    const char* const* allowed = nullptr;
    if (r->action == "link") allowed = link_keys;
    else if (r->action == "list" || r->action == "cascade") allowed = list_keys;
    else if (r->action == "contradictions") allowed = contradictions_keys;
    else return fail(error, "dependency action must be link, list, cascade, or contradictions");

    if (!json_reject_unknown_keys(root, allowed, error)) return false;

    for (const auto& field : std::vector<std::pair<const char*, std::string*>>{
             {"from_node_id", &r->from_node_id},
             {"to_node_id", &r->to_node_id},
             {"node_id", &r->node_id},
             {"to_hash", &r->to_hash},
             {"kind", &r->kind},
             {"sector", &r->sector},
             {"reasoning", &r->reasoning}}) {
        if (json_has(root, field.first) && !json_string(root, field.first, field.second)) {
            return fail(error, std::string("dependency field must be a string: ") + field.first);
        }
    }
    if (json_has(root, "limit")) {
        double n = 0;
        if (!json_number(root, "limit", &n) || !(n >= 1 && n <= 100) ||
            n != static_cast<int>(n)) {
            return fail(error, "dependency limit must be an integer from 1 to 100");
        }
        r->limit = static_cast<int>(n);
    }
    return validate_dependency_request(*r, error);
}

ClaimComparison compare_claims_for_contradiction(
    const std::string& candidate_content, const std::string& verified_content) {
    ClaimComparison result;
    if (normalize_ws(candidate_content) == normalize_ws(verified_content)) return result;

    const ClaimSignature a = extract_signature(candidate_content);
    const ClaimSignature b = extract_signature(verified_content);
    if (a.subject_tokens.empty() || b.subject_tokens.empty()) return result;

    std::size_t shared = 0;
    for (const auto& tok : a.subject_tokens) {
        if (b.subject_tokens.find(tok) != b.subject_tokens.end()) ++shared;
    }
    const std::size_t min_size = (std::min)(a.subject_tokens.size(), b.subject_tokens.size());
    const double overlap = min_size > 0
        ? static_cast<double>(shared) / static_cast<double>(min_size)
        : 0.0;

    // 1. Per-unit value-set conflict on matching subject (>= 2 shared domain terms, >= 0.35 overlap).
    if (shared >= 2 && overlap >= 0.35 && !a.quantities.empty() && !b.quantities.empty()) {
        auto group_by_unit = [](const std::vector<Quantity>& qs) {
            std::map<std::string, std::vector<Quantity>> by_unit;
            for (const auto& q : qs) {
                auto& vec = by_unit[q.unit];
                bool dup = false;
                for (const auto& ex : vec) {
                    if (std::fabs(ex.value - q.value) <= 1e-9) {
                        dup = true;
                        break;
                    }
                }
                if (!dup) vec.push_back(q);
            }
            for (auto& kv : by_unit) {
                std::sort(kv.second.begin(), kv.second.end(),
                          [](const Quantity& x, const Quantity& y) { return x.value < y.value; });
            }
            return by_unit;
        };
        const auto ma = group_by_unit(a.quantities);
        const auto mb = group_by_unit(b.quantities);
        for (const auto& kv : ma) {
            auto it = mb.find(kv.first);
            if (it == mb.end()) continue;
            const auto& va = kv.second;
            const auto& vb = it->second;
            bool equal_sets = (va.size() == vb.size());
            if (equal_sets) {
                for (std::size_t idx = 0; idx < va.size(); ++idx) {
                    if (std::fabs(va[idx].value - vb[idx].value) > 1e-9) {
                        equal_sets = false;
                        break;
                    }
                }
            }
            if (!equal_sets) {
                const std::string unit_label = kv.first.rfind("anchor:", 0) == 0
                    ? kv.first.substr(7)
                    : kv.first;
                auto join_vals = [](const std::vector<Quantity>& v) {
                    std::string s;
                    for (std::size_t i = 0; i < v.size(); ++i) {
                        if (i) s += "/";
                        s += v[i].raw_num;
                    }
                    return s;
                };
                result.contradicts = true;
                result.reason = "numeric conflict (" + unit_label + "): " +
                                join_vals(va) + " vs " + join_vals(vb);
                return result;
            }
        }
    }

    // 2. Opposite polarity on tightly matching subject (>= 3 shared domain terms, >= 0.55 overlap).
    if (shared >= 3 && overlap >= 0.55) {
        const bool a_neg_only = a.has_negative_polarity && !a.has_positive_polarity;
        const bool b_neg_only = b.has_negative_polarity && !b.has_positive_polarity;
        const bool a_pos_only = a.has_positive_polarity && !a.has_negative_polarity;
        const bool b_pos_only = b.has_positive_polarity && !b.has_negative_polarity;
        if ((a_neg_only && b_pos_only) || (a_pos_only && b_neg_only)) {
            result.contradicts = true;
            result.reason = "polarity conflict on matching subject";
            return result;
        }
    }

    return result;
}

std::vector<std::string> compute_transitive_dependents(
    const std::string& root_id,
    const std::map<std::string, std::vector<std::string>>& reverse_edges,
    int max_depth,
    std::size_t max_nodes) {
    std::vector<std::string> out;
    if (root_id.empty() || max_depth <= 0 || max_nodes == 0) return out;

    std::set<std::string> visited;
    visited.insert(root_id);
    std::queue<std::pair<std::string, int>> q;
    q.push({root_id, 0});

    while (!q.empty() && out.size() < max_nodes) {
        auto [cur, depth] = q.front();
        q.pop();
        if (depth >= max_depth) continue;
        auto it = reverse_edges.find(cur);
        if (it == reverse_edges.end()) continue;
        for (const auto& dep : it->second) {
            if (dep.empty() || visited.count(dep) > 0) continue;
            visited.insert(dep);
            out.push_back(dep);
            if (out.size() >= max_nodes) break;
            q.push({dep, depth + 1});
        }
    }
    return out;
}

#if defined(GODBRAIN_HAVE_MONGOC)
namespace {

using Collection = std::unique_ptr<mongoc_collection_t, decltype(&mongoc_collection_destroy)>;
using Bson = std::unique_ptr<bson_t, decltype(&bson_destroy)>;
using Cursor = std::unique_ptr<mongoc_cursor_t, decltype(&mongoc_cursor_destroy)>;

Bson make_bson(const J& value) {
    const std::string encoded = value.dump();
    bson_error_t err{};
    return Bson(
        bson_new_from_json(
            reinterpret_cast<const uint8_t*>(encoded.data()),
            static_cast<ssize_t>(encoded.size()),
            &err),
        bson_destroy);
}

J bson_to_json(const bson_t* doc) {
    size_t len = 0;
    char* encoded = bson_as_relaxed_extended_json(doc, &len);
    if (!encoded) throw std::runtime_error("dependency BSON decode failed");
    std::unique_ptr<char, decltype(&bson_free)> owned(encoded, bson_free);
    return J::parse(encoded, encoded + len);
}

std::int64_t now_utc_ms() {
    return std::chrono::duration_cast<std::chrono::milliseconds>(
               std::chrono::system_clock::now().time_since_epoch())
        .count();
}

std::string now_utc_iso() {
    const auto now = std::chrono::system_clock::now();
    const std::time_t secs = std::chrono::system_clock::to_time_t(now);
    std::tm utc{};
#if defined(_WIN32)
    gmtime_s(&utc, &secs);
#else
    gmtime_r(&secs, &utc);
#endif
    char stamp[32]{};
    std::strftime(stamp, sizeof(stamp), "%Y-%m-%dT%H:%M:%SZ", &utc);
    return stamp;
}

Collection open_coll(mongoc_client_t* client, const std::string& db_name, const char* name) {
    Collection c(mongoc_client_get_collection(client, db_name.c_str(), name),
                 mongoc_collection_destroy);
    std::unique_ptr<mongoc_read_prefs_t, decltype(&mongoc_read_prefs_destroy)> primary(
        mongoc_read_prefs_new(MONGOC_READ_PRIMARY), mongoc_read_prefs_destroy);
    mongoc_collection_set_read_prefs(c.get(), primary.get());
    return c;
}

bool ensure_dependency_indexes(mongoc_collection_t* deps, std::string* error) {
    auto k1 = make_bson(J{{"from_node_id", 1}, {"kind", 1}});
    auto o1 = make_bson(J{{"name", "node_dependencies_from_kind_v1"}});
    auto k2 = make_bson(J{{"to_node_id", 1}, {"kind", 1}});
    auto o2 = make_bson(J{{"name", "node_dependencies_to_kind_v1"}});
    auto k3 = make_bson(J{{"kind", 1}, {"sector", 1}, {"created_ms", -1}});
    auto o3 = make_bson(J{{"name", "node_dependencies_kind_sector_v1"}});
    if (!k1 || !o1 || !k2 || !o2 || !k3 || !o3) {
        return fail(error, "dependency index encoding failed");
    }
    mongoc_index_model_t* models[] = {
        mongoc_index_model_new(k1.get(), o1.get()),
        mongoc_index_model_new(k2.get(), o2.get()),
        mongoc_index_model_new(k3.get(), o3.get()),
    };
    bson_error_t issue{};
    const bool ok = mongoc_collection_create_indexes_with_opts(
        deps, models, 3, nullptr, nullptr, &issue);
    for (auto* m : models) mongoc_index_model_destroy(m);
    return ok || fail(error, std::string("node_dependencies index: ") + issue.message);
}

struct NodeRow {
    bool found = false;
    std::string id;
    std::string stable_id;
    std::string version;
    std::string status;
    std::string sector;
    std::string content;
};

bool load_node(
    mongoc_client_t* client, const std::string& db_name, const std::string& id,
    NodeRow* out, std::string* error) {
    *out = NodeRow{};
    if (!looks_like_object_id(id)) return true;
    bson_oid_t oid;
    bson_oid_init_from_string(&oid, id.c_str());
    auto nodes = open_coll(client, db_name, "knowledge_nodes");
    bson_t q = BSON_INITIALIZER;
    BSON_APPEND_OID(&q, "_id", &oid);
    auto opts = make_bson(J{{"limit", 1}, {"maxTimeMS", 2000}});
    Cursor cur(mongoc_collection_find_with_opts(nodes.get(), &q, opts.get(), nullptr),
               mongoc_cursor_destroy);
    bson_destroy(&q);
    const bson_t* doc = nullptr;
    if (mongoc_cursor_next(cur.get(), &doc)) {
        out->found = true;
        out->id = id;
        bson_iter_t it;
        auto read_str = [&](const char* k, std::string* dst) {
            if (bson_iter_init_find(&it, doc, k) && BSON_ITER_HOLDS_UTF8(&it)) {
                uint32_t len = 0;
                const char* s = bson_iter_utf8(&it, &len);
                if (s) dst->assign(s, len);
            }
        };
        read_str("stable_id", &out->stable_id);
        read_str("version", &out->version);
        read_str("status", &out->status);
        read_str("sector", &out->sector);
        read_str("content", &out->content);
    }
    bson_error_t issue{};
    if (mongoc_cursor_error(cur.get(), &issue)) {
        return fail(error, std::string("knowledge_nodes read: ") + issue.message);
    }
    return true;
}

std::string dependency_edge_id(
    const std::string& from_id, const std::string& to_id,
    const std::string& kind, const std::string& to_hash) {
    return keccak256_hex(
        std::string(kDependencySchemaVersion) + "\n" +
        from_id + "\n" + to_id + "\n" + kind + "\n" + to_hash);
}

bool insert_edge_idempotent(
    mongoc_client_t* client,
    const std::string& db_name,
    const std::string& from_id,
    const std::string& to_id,
    const std::string& to_hash,
    const std::string& kind,
    const std::string& sector,
    const std::string& reasoning,
    bool* created_out,
    J* edge_out,
    std::string* error) {
    auto deps = open_coll(client, db_name, "node_dependencies");
    if (!ensure_dependency_indexes(deps.get(), error)) return false;

    const std::string id = dependency_edge_id(from_id, to_id, kind, to_hash);
    J row{
        {"_id", id},
        {"schema_version", kDependencySchemaVersion},
        {"from_node_id", from_id},
        {"to_node_id", to_id},
        {"to_hash", to_hash},
        {"kind", kind},
        {"sector", sector},
        {"reasoning", normalize_ws(reasoning)},
        {"created_at", now_utc_iso()},
        {"created_ms", now_utc_ms()},
    };

    auto doc = make_bson(row);
    if (!doc) return fail(error, "dependency edge BSON encode failed");

    std::unique_ptr<mongoc_write_concern_t, decltype(&mongoc_write_concern_destroy)> wc(
        mongoc_write_concern_new(), mongoc_write_concern_destroy);
    mongoc_write_concern_set_w(wc.get(), 1);
    mongoc_write_concern_set_journal(wc.get(), true);
    mongoc_collection_set_write_concern(deps.get(), wc.get());

    bson_error_t issue{};
    bool created = true;
    if (!mongoc_collection_insert_one(deps.get(), doc.get(), nullptr, nullptr, &issue)) {
        if (issue.code != 11000) {
            return fail(error, std::string("node_dependencies insert: ") + issue.message);
        }
        created = false;
    }

    auto fq = make_bson(J{{"_id", id}});
    auto fopts = make_bson(J{{"limit", 1}, {"maxTimeMS", 2000}});
    Cursor cur(mongoc_collection_find_with_opts(deps.get(), fq.get(), fopts.get(), nullptr),
               mongoc_cursor_destroy);
    const bson_t* found = nullptr;
    if (!mongoc_cursor_next(cur.get(), &found)) {
        return fail(error, "dependency edge insert could not be confirmed");
    }
    if (created_out) *created_out = created;
    if (edge_out) *edge_out = bson_to_json(found);
    return true;
}

bool mark_node_stale_and_sync(
    mongoc_client_t* client,
    const std::string& db_name,
    const NodeRow& node,
    const std::string& reasoning,
    bool* transitioned,
    std::string* error) {
    *transitioned = false;
    if (!node.found || !is_hex_lower(node.id, 24)) return true;

    bson_oid_t oid;
    bson_oid_init_from_string(&oid, node.id.c_str());

    // Repair RAG projection on retry if a prior cascade already wrote stale to knowledge_nodes.
    if (node.status == kStatusStale) {
        return sync_projected_node_status(client, db_name, oid, kStatusStale, error);
    }
    if (node.status != kStatusVerified) return true;

    auto nodes = open_coll(client, db_name, "knowledge_nodes");
    bson_t uq = BSON_INITIALIZER;
    BSON_APPEND_OID(&uq, "_id", &oid);
    BSON_APPEND_UTF8(&uq, "status", kStatusVerified);
    bson_t set = BSON_INITIALIZER;
    BSON_APPEND_UTF8(&set, "status", kStatusStale);
    bson_t upd = BSON_INITIALIZER;
    BSON_APPEND_DOCUMENT(&upd, "$set", &set);
    bson_t reply = BSON_INITIALIZER;
    bson_error_t issue{};
    const bool ok = mongoc_collection_update_one(
        nodes.get(), &uq, &upd, nullptr, &reply, &issue);
    int64_t matched = 0;
    bson_iter_t rit;
    if (bson_iter_init_find(&rit, &reply, "matchedCount") && BSON_ITER_HOLDS_INT(&rit)) {
        matched = bson_iter_as_int64(&rit);
    }
    bson_destroy(&uq);
    bson_destroy(&set);
    bson_destroy(&upd);
    bson_destroy(&reply);
    if (!ok) return fail(error, std::string("cascade stale update: ") + issue.message);
    if (matched != 1) return true;  // Already transitioned concurrently.

    auto judges = open_coll(client, db_name, "node_judgments");
    bson_t jdoc = BSON_INITIALIZER;
    BSON_APPEND_OID(&jdoc, "node_id", &oid);
    BSON_APPEND_UTF8(&jdoc, "stable_id", node.stable_id.c_str());
    BSON_APPEND_UTF8(&jdoc, "from", kStatusVerified);
    BSON_APPEND_UTF8(&jdoc, "to", kStatusStale);
    BSON_APPEND_UTF8(&jdoc, "reasoning", normalize_ws(reasoning).c_str());
    BSON_APPEND_DATE_TIME(&jdoc, "judged_at", now_utc_ms());
    const bool jok = mongoc_collection_insert_one(
        judges.get(), &jdoc, nullptr, nullptr, &issue);
    bson_destroy(&jdoc);
    if (!jok) return fail(error, std::string("cascade node_judgments: ") + issue.message);

    if (!sync_projected_node_status(client, db_name, oid, kStatusStale, error)) {
        return false;
    }
    *transitioned = true;
    return true;
}

bool find_reverse_dependents_mongo(
    mongoc_client_t* client,
    const std::string& db_name,
    const std::string& root_id,
    bool active_only,
    std::vector<std::string>* dependents_out,
    std::string* error) {
    dependents_out->clear();
    auto deps = open_coll(client, db_name, "node_dependencies");

    std::set<std::string> visited;
    visited.insert(root_id);
    std::queue<std::pair<std::string, int>> q;
    q.push({root_id, 0});

    while (!q.empty() && dependents_out->size() < kMaxDependencyCascadeNodes) {
        auto [cur, depth] = q.front();
        q.pop();
        if (depth >= kMaxDependencyDepth) continue;

        J stages = J::array({
            J{{"$match", {{"to_node_id", cur},
                          {"kind", {{"$in", J::array({"quotes", "depends_on"})}}}}}},
        });
        if (active_only) {
            stages.push_back(J{{"$addFields", {{"_from_oid", {{"$toObjectId", "$from_node_id"}}}}}});
            stages.push_back(J{{"$lookup",
                                {{"from", "knowledge_nodes"},
                                 {"localField", "_from_oid"},
                                 {"foreignField", "_id"},
                                 {"as", "_node"}}}});
            stages.push_back(J{{"$match",
                                {{"_node.status", {{"$in", J::array({kStatusVerified, kStatusStale})}}}}}});
        }
        stages.push_back(J{{"$project", {{"from_node_id", 1}}}});
        auto pipeline = make_bson(J{{"pipeline", stages}});
        auto opts = make_bson(J{{"batchSize", 100}, {"maxTimeMS", 2000}});
        Cursor cursor(
            mongoc_collection_aggregate(deps.get(), MONGOC_QUERY_NONE, pipeline.get(), opts.get(), nullptr),
            mongoc_cursor_destroy);
        const bson_t* doc = nullptr;
        while (mongoc_cursor_next(cursor.get(), &doc)) {
            bson_iter_t it;
            if (bson_iter_init_find(&it, doc, "from_node_id") && BSON_ITER_HOLDS_UTF8(&it)) {
                uint32_t len = 0;
                const char* s = bson_iter_utf8(&it, &len);
                if (!s) continue;
                const std::string from_id(s, len);
                if (visited.count(from_id) > 0) continue;
                visited.insert(from_id);
                dependents_out->push_back(from_id);
                if (dependents_out->size() >= kMaxDependencyCascadeNodes) break;
                q.push({from_id, depth + 1});
            }
        }
        bson_error_t issue{};
        if (mongoc_cursor_error(cursor.get(), &issue)) {
            return fail(error, std::string("node_dependencies reverse walk: ") + issue.message);
        }
    }
    return true;
}

bool has_verified_superseder(
    mongoc_client_t* client,
    const std::string& db_name,
    const std::string& target_node_id,
    bool* superseded,
    std::string* error) {
    *superseded = false;
    auto deps = open_coll(client, db_name, "node_dependencies");
    auto pipeline = make_bson(J{
        {"pipeline",
         J::array({
             J{{"$match", {{"to_node_id", target_node_id}, {"kind", "supersedes"}}}},
             J{{"$addFields", {{"_from_oid", {{"$toObjectId", "$from_node_id"}}}}}},
             J{{"$lookup",
                {{"from", "knowledge_nodes"},
                 {"localField", "_from_oid"},
                 {"foreignField", "_id"},
                 {"as", "_succ"}}}},
             J{{"$match", {{"_succ.status", kStatusVerified}}}},
             J{{"$limit", 1}},
         })},
    });
    auto opts = make_bson(J{{"maxTimeMS", 2000}});
    Cursor cur(
        mongoc_collection_aggregate(deps.get(), MONGOC_QUERY_NONE, pipeline.get(), opts.get(), nullptr),
        mongoc_cursor_destroy);
    const bson_t* doc = nullptr;
    if (mongoc_cursor_next(cur.get(), &doc)) {
        *superseded = true;
    }
    bson_error_t issue{};
    if (mongoc_cursor_error(cur.get(), &issue)) {
        return fail(error, std::string("supersedes check: ") + issue.message);
    }
    return true;
}

}  // namespace
#endif

bool dependencies_current(
    _mongoc_client_t* client,
    const std::string& db_name,
    const std::string& node_id,
    bool* current,
    std::string* error) {
    *current = false;
#if !defined(GODBRAIN_HAVE_MONGOC)
    (void)client;
    (void)db_name;
    (void)node_id;
    return fail(error, "mongo-c-driver not linked");
#else
    if (!is_hex_lower(node_id, 24)) {
        *current = false;
        return true;
    }
    try {
        bool self_superseded = false;
        if (!has_verified_superseder(client, db_name, node_id, &self_superseded, error)) {
            return false;
        }
        if (self_superseded) {
            *current = false;
            return true;
        }

        auto deps = open_coll(client, db_name, "node_dependencies");
        std::set<std::string> visited;
        visited.insert(node_id);
        std::queue<std::pair<std::string, int>> q;
        q.push({node_id, 0});

        while (!q.empty()) {
            auto [cur, depth] = q.front();
            q.pop();

            auto filter = make_bson(J{
                {"from_node_id", cur},
                {"kind", {{"$in", J::array({"quotes", "depends_on"})}}},
            });
            // At max depth, fail closed if any further upstream dependency exists.
            const int probe_limit = (depth >= kMaxDependencyDepth)
                ? 1
                : static_cast<int>(kMaxDependencyReadNodes) + 1;
            auto opts = make_bson(J{{"limit", probe_limit}, {"maxTimeMS", 2000}});
            Cursor cursor(mongoc_collection_find_with_opts(deps.get(), filter.get(), opts.get(), nullptr),
                          mongoc_cursor_destroy);
            const bson_t* doc = nullptr;
            std::size_t edge_count = 0;
            while (mongoc_cursor_next(cursor.get(), &doc)) {
                ++edge_count;
                if (depth >= kMaxDependencyDepth || edge_count > kMaxDependencyReadNodes) {
                    *current = false;
                    return true;
                }
                std::string to_id, to_hash;
                bson_iter_t it;
                if (bson_iter_init_find(&it, doc, "to_node_id") && BSON_ITER_HOLDS_UTF8(&it)) {
                    uint32_t len = 0;
                    const char* s = bson_iter_utf8(&it, &len);
                    if (s) to_id.assign(s, len);
                }
                if (bson_iter_init_find(&it, doc, "to_hash") && BSON_ITER_HOLDS_UTF8(&it)) {
                    uint32_t len = 0;
                    const char* s = bson_iter_utf8(&it, &len);
                    if (s) to_hash.assign(s, len);
                }
                NodeRow upstream;
                if (!load_node(client, db_name, to_id, &upstream, error)) return false;
                if (!upstream.found || upstream.status != kStatusVerified ||
                    upstream.sector == "personal" ||
                    keccak256_hex(upstream.content) != to_hash) {
                    *current = false;
                    return true;
                }
                bool up_superseded = false;
                if (!has_verified_superseder(client, db_name, to_id, &up_superseded, error)) {
                    return false;
                }
                if (up_superseded) {
                    *current = false;
                    return true;
                }
                bool up_fresh = false;
                if (!evidence_self_current(
                        client, db_name, upstream.id, upstream.version, upstream.content,
                        &up_fresh, error)) {
                    return false;
                }
                if (!up_fresh) {
                    *current = false;
                    return true;
                }
                if (visited.count(to_id) == 0) {
                    if (visited.size() >= kMaxDependencyReadNodes) {
                        *current = false;
                        return true;
                    }
                    visited.insert(to_id);
                    q.push({to_id, depth + 1});
                }
            }
            bson_error_t issue{};
            if (mongoc_cursor_error(cursor.get(), &issue)) {
                return fail(error, std::string("node_dependencies forward check: ") + issue.message);
            }
        }

        *current = true;
        return true;
    } catch (const std::exception& ex) {
        return fail(error, ex.what());
    }
#endif
}

bool dependency_cascade_stale(
    _mongoc_client_t* client,
    const std::string& db_name,
    const std::string& source_node_id,
    const std::string& trigger_reason,
    int* cascaded_count,
    std::string* error) {
    if (cascaded_count) *cascaded_count = 0;
#if !defined(GODBRAIN_HAVE_MONGOC)
    (void)client;
    (void)db_name;
    (void)source_node_id;
    (void)trigger_reason;
    return fail(error, "mongo-c-driver not linked");
#else
    try {
        std::vector<std::string> deps;
        if (!find_reverse_dependents_mongo(client, db_name, source_node_id, true, &deps, error)) {
            return false;
        }
        int count = 0;
        const std::string reason =
            "Transitive dependency invalidation from " + source_node_id + ": " +
            (trigger_reason.empty() ? "upstream stale" : trigger_reason);
        for (const auto& dep_id : deps) {
            NodeRow row;
            if (!load_node(client, db_name, dep_id, &row, error)) return false;
            bool changed = false;
            if (!mark_node_stale_and_sync(client, db_name, row, reason, &changed, error)) {
                return false;
            }
            if (changed) ++count;
        }
        if (cascaded_count) *cascaded_count = count;
        return true;
    } catch (const std::exception& ex) {
        return fail(error, ex.what());
    }
#endif
}

bool dependency_apply_supersedes(
    _mongoc_client_t* client,
    const std::string& db_name,
    const std::string& successor_node_id,
    int* cascaded_count,
    std::string* error) {
    if (cascaded_count) *cascaded_count = 0;
#if !defined(GODBRAIN_HAVE_MONGOC)
    (void)client;
    (void)db_name;
    (void)successor_node_id;
    return fail(error, "mongo-c-driver not linked");
#else
    try {
        auto deps = open_coll(client, db_name, "node_dependencies");
        auto filter = make_bson(J{{"from_node_id", successor_node_id}, {"kind", "supersedes"}});
        auto opts = make_bson(J{{"batchSize", 100}, {"maxTimeMS", 2000}});
        Cursor cur(mongoc_collection_find_with_opts(deps.get(), filter.get(), opts.get(), nullptr),
                   mongoc_cursor_destroy);
        std::vector<std::string> targets;
        const bson_t* doc = nullptr;
        while (mongoc_cursor_next(cur.get(), &doc)) {
            bson_iter_t it;
            if (bson_iter_init_find(&it, doc, "to_node_id") && BSON_ITER_HOLDS_UTF8(&it)) {
                uint32_t len = 0;
                const char* s = bson_iter_utf8(&it, &len);
                if (s) targets.emplace_back(s, len);
            }
        }
        bson_error_t issue{};
        if (mongoc_cursor_error(cur.get(), &issue)) {
            return fail(error, std::string("supersedes lookup: ") + issue.message);
        }
        int total = 0;
        for (const auto& target_id : targets) {
            NodeRow target;
            if (!load_node(client, db_name, target_id, &target, error)) return false;
            bool changed = false;
            const std::string reason = "Superseded by verified node " + successor_node_id;
            if (!mark_node_stale_and_sync(client, db_name, target, reason, &changed, error)) {
                return false;
            }
            if (changed) ++total;
            int sub = 0;
            if (!dependency_cascade_stale(client, db_name, target_id, reason, &sub, error)) {
                return false;
            }
            total += sub;
        }
        if (cascaded_count) *cascaded_count = total;
        return true;
    } catch (const std::exception& ex) {
        return fail(error, ex.what());
    }
#endif
}

bool dependency_flag_ingest_contradictions(
    _mongoc_client_t* client,
    const std::string& db_name,
    const std::string& new_node_id,
    const std::string& sector,
    const std::string& content,
    int* flagged_count,
    std::string* error) {
    if (flagged_count) *flagged_count = 0;
#if !defined(GODBRAIN_HAVE_MONGOC)
    (void)client;
    (void)db_name;
    (void)new_node_id;
    (void)sector;
    (void)content;
    return fail(error, "mongo-c-driver not linked");
#else
    if (!looks_like_object_id(new_node_id) || sector.empty() || sector == "personal") {
        return true;
    }
    try {
        auto nodes = open_coll(client, db_name, "knowledge_nodes");
        auto filter = make_bson(J{
            {"sector", sector},
            {"status", kStatusVerified},
            {"kind", "claim"},
        });
        auto opts = make_bson(J{
            {"sort", {{"created_at", -1}}},
            {"limit", kMaxContradictionScan},
            {"maxTimeMS", 2000},
        });
        Cursor cur(mongoc_collection_find_with_opts(nodes.get(), filter.get(), opts.get(), nullptr),
                   mongoc_cursor_destroy);
        int flagged = 0;
        const bson_t* doc = nullptr;
        while (mongoc_cursor_next(cur.get(), &doc)) {
            bson_iter_t it;
            if (!bson_iter_init_find(&it, doc, "_id") || !BSON_ITER_HOLDS_OID(&it)) continue;
            char hex[25];
            bson_oid_to_string(bson_iter_oid(&it), hex);
            const std::string existing_id(hex);
            if (existing_id == new_node_id) continue;

            std::string existing_content;
            if (bson_iter_init_find(&it, doc, "content") && BSON_ITER_HOLDS_UTF8(&it)) {
                uint32_t len = 0;
                const char* s = bson_iter_utf8(&it, &len);
                if (s) existing_content.assign(s, len);
            }
            const ClaimComparison cmp = compare_claims_for_contradiction(content, existing_content);
            if (!cmp.contradicts) continue;

            bool created = false;
            if (!insert_edge_idempotent(
                    client, db_name, new_node_id, existing_id,
                    keccak256_hex(existing_content), "contradicts", sector,
                    cmp.reason, &created, nullptr, error)) {
                return false;
            }
            ++flagged;
        }
        bson_error_t issue{};
        if (mongoc_cursor_error(cur.get(), &issue)) {
            return fail(error, std::string("contradiction sweep: ") + issue.message);
        }
        if (flagged_count) *flagged_count = flagged;
        return true;
    } catch (const std::exception& ex) {
        return fail(error, ex.what());
    }
#endif
}

bool dependency_command(
    _mongoc_client_t* client,
    const std::string& db_name,
    const DependencyRequest& r,
    std::string* output,
    std::string* error) {
    if (!validate_dependency_request(r, error)) return false;
#if !defined(GODBRAIN_HAVE_MONGOC)
    (void)client;
    (void)db_name;
    (void)output;
    return fail(error, "mongo-c-driver not linked");
#else
    try {
        if (r.action == "link") {
            NodeRow from_node, to_node;
            if (!load_node(client, db_name, r.from_node_id, &from_node, error)) return false;
            if (!from_node.found) return fail(error, "from_node_id not found");
            if (!load_node(client, db_name, r.to_node_id, &to_node, error)) return false;
            if (!to_node.found) return fail(error, "to_node_id not found");
            if ((from_node.sector == "personal") != (to_node.sector == "personal")) {
                return fail(error, "cannot link personal and technical knowledge nodes");
            }
            const std::string live_hash = keccak256_hex(to_node.content);
            if (!r.to_hash.empty() && r.to_hash != live_hash) {
                return fail(error, "to_hash does not match target node content");
            }
            bool created = false;
            J edge;
            if (!insert_edge_idempotent(
                    client, db_name, r.from_node_id, r.to_node_id, live_hash,
                    r.kind, from_node.sector, r.reasoning, &created, &edge, error)) {
                return false;
            }
            int cascaded = 0;
            if (r.kind == "supersedes" && from_node.status == kStatusVerified) {
                if (!dependency_apply_supersedes(client, db_name, r.from_node_id, &cascaded, error)) {
                    return false;
                }
            }
            *output = J{
                {"status", "linked"},
                {"schema_version", kDependencySchemaVersion},
                {"idempotent", !created},
                {"cascaded_stale", cascaded},
                {"edge", edge},
            }.dump() + "\n";
            return true;
        }

        if (r.action == "list") {
            auto deps = open_coll(client, db_name, "node_dependencies");
            auto fetch_edges = [&](const J& filter, J* arr) -> bool {
                *arr = J::array();
                auto f = make_bson(filter);
                auto opts = make_bson(J{{"sort", {{"created_ms", -1}}}, {"limit", r.limit}, {"maxTimeMS", 2000}});
                Cursor cur(mongoc_collection_find_with_opts(deps.get(), f.get(), opts.get(), nullptr),
                           mongoc_cursor_destroy);
                const bson_t* doc = nullptr;
                while (mongoc_cursor_next(cur.get(), &doc)) arr->push_back(bson_to_json(doc));
                bson_error_t issue{};
                if (mongoc_cursor_error(cur.get(), &issue)) {
                    return fail(error, std::string("dependency list: ") + issue.message);
                }
                return true;
            };
            J outgoing, incoming;
            if (!fetch_edges(J{{"from_node_id", r.node_id}}, &outgoing)) return false;
            if (!fetch_edges(J{{"to_node_id", r.node_id}}, &incoming)) return false;
            *output = J{
                {"status", "ok"},
                {"schema_version", kDependencySchemaVersion},
                {"node_id", r.node_id},
                {"outgoing", outgoing},
                {"incoming", incoming},
            }.dump() + "\n";
            return true;
        }

        if (r.action == "cascade") {
            std::vector<std::string> dependents;
            if (!find_reverse_dependents_mongo(client, db_name, r.node_id, false, &dependents, error)) {
                return false;
            }
            if (static_cast<int>(dependents.size()) > r.limit) {
                dependents.resize(static_cast<std::size_t>(r.limit));
            }
            *output = J{
                {"status", "ok"},
                {"schema_version", kDependencySchemaVersion},
                {"node_id", r.node_id},
                {"max_depth", kMaxDependencyDepth},
                {"count", static_cast<int>(dependents.size())},
                {"dependents", dependents},
            }.dump() + "\n";
            return true;
        }

        // action == "contradictions"
        auto deps = open_coll(client, db_name, "node_dependencies");
        J filter{{"kind", "contradicts"}};
        if (!r.node_id.empty()) {
            filter["$or"] = J::array({
                J{{"from_node_id", r.node_id}},
                J{{"to_node_id", r.node_id}},
            });
        }
        if (!r.sector.empty()) filter["sector"] = r.sector;
        auto fb = make_bson(filter);
        auto opts = make_bson(J{{"sort", {{"created_ms", -1}}}, {"limit", r.limit}, {"maxTimeMS", 2000}});
        Cursor cur(mongoc_collection_find_with_opts(deps.get(), fb.get(), opts.get(), nullptr),
                   mongoc_cursor_destroy);
        J items = J::array();
        const bson_t* doc = nullptr;
        while (mongoc_cursor_next(cur.get(), &doc)) items.push_back(bson_to_json(doc));
        bson_error_t issue{};
        if (mongoc_cursor_error(cur.get(), &issue)) {
            return fail(error, std::string("dependency contradictions: ") + issue.message);
        }
        *output = J{
            {"status", "ok"},
            {"schema_version", kDependencySchemaVersion},
            {"count", static_cast<int>(items.size())},
            {"contradictions", items},
        }.dump() + "\n";
        return true;
    } catch (const std::exception& ex) {
        return fail(error, ex.what());
    }
#endif
}

}  // namespace godbrain::memory
