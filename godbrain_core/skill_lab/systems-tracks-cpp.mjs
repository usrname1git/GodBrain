// C++17 (/W4 /WX) track expansion: Levels 5-12.

export const CPP_ADVANCED_COURSES = [
  {
    id: 'cpp-lru-cache-v1',
    track: 'cpp',
    discipline: 'C++17 /W4 /WX',
    level: 5,
    title: 'O(1) generic LruCache<K,V> with touch-on-get & eviction stats',
    fileName: 'solution.hpp',
    prerequisites: ['cpp-deterministic-ini-v1'],
    brief: [
      'Write a header-only C++17 `template <typename K, typename V> class LruCache` compiling cleanly under MSVC `/std:c++17 /EHsc /W4 /WX`.',
      'Public API:',
      '- `explicit LruCache(size_t capacity)` (capacity 0 is valid and stores nothing, never crashing).',
      '- `std::optional<V> get(const K& key)` — returns value and marks entry most-recently-used; increments `hits()` or `misses()`.',
      '- `void put(const K& key, V value)` — updates existing key (marking MRU) or inserts; if full, evicts least-recently-used entry and increments `evictions()`. If `capacity() == 0`, no-op.',
      '- `bool erase(const K& key)` — removes key if present and returns true.',
      '- `size_t size() const`, `size_t capacity() const`, `uint64_t hits() const`, `uint64_t misses() const`, `uint64_t evictions() const`.',
    ].join('\n'),
    reference: `#pragma once
#include <cstddef>
#include <cstdint>
#include <list>
#include <optional>
#include <unordered_map>
#include <utility>

template <typename K, typename V>
class LruCache {
public:
    explicit LruCache(size_t capacity) : cap_(capacity) {}

    std::optional<V> get(const K& key) {
        auto it = index_.find(key);
        if (it == index_.end()) {
            ++misses_;
            return std::nullopt;
        }
        ++hits_;
        order_.splice(order_.begin(), order_, it->second);
        return it->second->second;
    }

    void put(const K& key, V value) {
        if (cap_ == 0) return;
        auto it = index_.find(key);
        if (it != index_.end()) {
            it->second->second = std::move(value);
            order_.splice(order_.begin(), order_, it->second);
            return;
        }
        if (order_.size() >= cap_) {
            const K& old_key = order_.back().first;
            index_.erase(old_key);
            order_.pop_back();
            ++evictions_;
        }
        order_.emplace_front(key, std::move(value));
        index_[order_.front().first] = order_.begin();
    }

    bool erase(const K& key) {
        auto it = index_.find(key);
        if (it == index_.end()) return false;
        order_.erase(it->second);
        index_.erase(it);
        return true;
    }

    size_t size() const { return order_.size(); }
    size_t capacity() const { return cap_; }
    uint64_t hits() const { return hits_; }
    uint64_t misses() const { return misses_; }
    uint64_t evictions() const { return evictions_; }

private:
    using ListType = std::list<std::pair<K, V>>;
    size_t cap_ = 0;
    ListType order_;
    std::unordered_map<K, typename ListType::iterator> index_;
    uint64_t hits_ = 0;
    uint64_t misses_ = 0;
    uint64_t evictions_ = 0;
};
`,
    harness(seed, nonce = String(seed)) {
      const base = seed === 1 ? 10 : 50;
      return `#include <iostream>
#include <string>
#include "solution.hpp"
int main() {
    LruCache<std::string, int> c(2);
    c.put("a", ${base});
    c.put("b", ${base + 1});
    auto va = c.get("a");
    if (!va || *va != ${base}) return 1;
    c.put("c", ${base + 2});
    if (c.get("b").has_value()) return 2;
    if (c.evictions() != 1 || c.hits() != 1 || c.misses() != 1) return 3;
    c.put("a", ${base + 9});
    if (c.get("a").value_or(-1) != ${base + 9} || c.size() != 2) return 4;
    if (!c.erase("c") || c.erase("c") || c.size() != 1) return 5;
    LruCache<int, int> zero(0);
    zero.put(1, 2);
    if (zero.size() != 0 || zero.get(1).has_value() || zero.evictions() != 0) return 6;
    std::cout << "PASS:${nonce}\\n";
    return 0;
}
`;
    },
  },

  {
    id: 'cpp-arena-allocator-v1',
    track: 'cpp',
    discipline: 'C++17 /W4 /WX',
    level: 6,
    title: 'Overflow-safe aligned bump ArenaAllocator (move-only RAII)',
    fileName: 'solution.hpp',
    prerequisites: ['cpp-lru-cache-v1'],
    brief: [
      'Write a header-only C++17 `class ArenaAllocator` compiling under MSVC `/std:c++17 /EHsc /W4 /WX`.',
      'Rules:',
      '- Move-only (non-copyable: delete copy ctor and copy assignment; support move ctor and move assignment cleanly).',
      '- `explicit ArenaAllocator(size_t capacity_bytes)` owns a contiguous byte buffer (`std::vector<std::byte>` or `std::unique_ptr<uint8_t[]>`).',
      '- `void* allocate(size_t bytes, size_t alignment = alignof(std::max_align_t))`:',
      '  - Reject non-power-of-two `alignment` (including 0) by returning `nullptr`.',
      '  - Compute the aligned pointer inside the buffer with overflow-safe arithmetic; if it does not fit, return `nullptr` without mutating `used()`.',
      '  - `bytes == 0` returns a valid aligned non-null pointer if aligned offset `<= capacity()`.',
      '- `void reset()` resets `used()` to 0.',
      '- `size_t capacity() const`, `size_t used() const`, `size_t remaining() const`.',
    ].join('\n'),
    reference: `#pragma once
#include <cstddef>
#include <cstdint>
#include <memory>
#include <utility>

class ArenaAllocator {
public:
    explicit ArenaAllocator(size_t capacity_bytes)
        : buf_(capacity_bytes > 0 ? std::make_unique<uint8_t[]>(capacity_bytes) : nullptr),
          cap_(capacity_bytes),
          offset_(0) {}

    ArenaAllocator(const ArenaAllocator&) = delete;
    ArenaAllocator& operator=(const ArenaAllocator&) = delete;

    ArenaAllocator(ArenaAllocator&& other) noexcept
        : buf_(std::move(other.buf_)), cap_(other.cap_), offset_(other.offset_) {
        other.cap_ = 0;
        other.offset_ = 0;
    }

    ArenaAllocator& operator=(ArenaAllocator&& other) noexcept {
        if (this != &other) {
            buf_ = std::move(other.buf_);
            cap_ = other.cap_;
            offset_ = other.offset_;
            other.cap_ = 0;
            other.offset_ = 0;
        }
        return *this;
    }

    void* allocate(size_t bytes, size_t alignment = alignof(std::max_align_t)) {
        if (alignment == 0 || (alignment & (alignment - 1)) != 0) return nullptr;
        if (!buf_) return nullptr;
        const uintptr_t base = reinterpret_cast<uintptr_t>(buf_.get());
        const uintptr_t cur = base + offset_;
        const uintptr_t mask = static_cast<uintptr_t>(alignment - 1);
        if (cur > UINTPTR_MAX - mask) return nullptr;
        const uintptr_t aligned = (cur + mask) & ~mask;
        const size_t pad = static_cast<size_t>(aligned - cur);
        if (pad > cap_ - offset_) return nullptr;
        const size_t start = offset_ + pad;
        if (bytes > cap_ - start) return nullptr;
        offset_ = start + bytes;
        return buf_.get() + start;
    }

    void reset() noexcept { offset_ = 0; }
    size_t capacity() const noexcept { return cap_; }
    size_t used() const noexcept { return offset_; }
    size_t remaining() const noexcept { return cap_ - offset_; }

private:
    std::unique_ptr<uint8_t[]> buf_;
    size_t cap_ = 0;
    size_t offset_ = 0;
};
`,
    harness(seed, nonce = String(seed)) {
      const cap = seed === 1 ? 256 : 512;
      return `#include <cstdint>
#include <iostream>
#include <type_traits>
#include "solution.hpp"
static_assert(!std::is_copy_constructible_v<ArenaAllocator>);
static_assert(!std::is_copy_assignable_v<ArenaAllocator>);
static_assert(std::is_move_constructible_v<ArenaAllocator>);
int main() {
    ArenaAllocator a(${cap});
    void* p1 = a.allocate(3, 1);
    void* p2 = a.allocate(16, 32);
    if (!p1 || !p2) return 1;
    if ((reinterpret_cast<uintptr_t>(p2) & 31u) != 0) return 2;
    if (a.allocate(8, 3) != nullptr || a.allocate(8, 0) != nullptr) return 3;
    const size_t before = a.used();
    if (a.allocate(${cap} + 1, 8) != nullptr || a.used() != before) return 4;
    ArenaAllocator b(std::move(a));
    if (b.used() != before || b.capacity() != ${cap}) return 5;
    b.reset();
    if (b.used() != 0 || b.remaining() != ${cap}) return 6;
    std::cout << "PASS:${nonce}\\n";
    return 0;
}
`;
    },
  },

  {
    id: 'cpp-json-parser-v1',
    track: 'cpp',
    discipline: 'C++17 /W4 /WX',
    level: 7,
    title: 'Strict RFC 8259 JSON recursive-descent parser with depth limit',
    fileName: 'solution.hpp',
    prerequisites: ['cpp-arena-allocator-v1'],
    brief: [
      'Write a header-only C++17 strict RFC 8259 JSON parser compiling under MSVC `/std:c++17 /EHsc /W4 /WX`.',
      'Types:',
      '- `struct JsonValue`: defines `using Array = std::vector<JsonValue>;`, `using Object = std::map<std::string, JsonValue>;`, `using Storage = std::variant<std::nullptr_t, bool, double, std::string, Array, Object>;`, member `Storage data = nullptr;`, and predicate `bool is_object() const` (plus `is_null/is_bool/is_number/is_string/is_array`).',
      '- `struct JsonResult { bool ok = false; JsonValue value; size_t error_offset = 0; std::string error; };`',
      '- `JsonResult parse_json(std::string_view input, size_t max_depth = 32)`.',
      'Rules:',
      '- Support null, true, false, JSON numbers (reject leading zeros like `01`, trailing `.`, `+1`), strings (escapes `\\" \\\\ \\/ \\b \\f \\n \\r \\t \\uXXXX` encoded as UTF-8, reject unescaped control chars `< 0x20`), arrays, and objects (reject trailing commas and trailing non-whitespace tokens).',
      '- Enforce `max_depth` on nested arrays/objects (fail closed with `ok=false` when exceeded).',
    ].join('\n'),
    reference: `#pragma once
#include <cctype>
#include <cstddef>
#include <cstdint>
#include <map>
#include <string>
#include <string_view>
#include <variant>
#include <vector>

struct JsonValue {
    using Array = std::vector<JsonValue>;
    using Object = std::map<std::string, JsonValue>;
    using Storage = std::variant<std::nullptr_t, bool, double, std::string, Array, Object>;
    Storage data = nullptr;

    bool is_null() const { return std::holds_alternative<std::nullptr_t>(data); }
    bool is_bool() const { return std::holds_alternative<bool>(data); }
    bool is_number() const { return std::holds_alternative<double>(data); }
    bool is_string() const { return std::holds_alternative<std::string>(data); }
    bool is_array() const { return std::holds_alternative<Array>(data); }
    bool is_object() const { return std::holds_alternative<Object>(data); }
};

struct JsonResult {
    bool ok = false;
    JsonValue value;
    size_t error_offset = 0;
    std::string error;
};

namespace json_detail {
class Parser {
public:
    Parser(std::string_view src, size_t max_depth) : s_(src), max_depth_(max_depth) {}

    JsonResult run() {
        skip_ws();
        JsonValue v;
        if (!parse_value(v, 0)) return fail_res();
        skip_ws();
        if (pos_ != s_.size()) return set_err("trailing garbage");
        JsonResult r;
        r.ok = true;
        r.value = std::move(v);
        return r;
    }

private:
    std::string_view s_;
    size_t pos_ = 0;
    size_t max_depth_ = 32;
    size_t err_pos_ = 0;
    std::string err_;

    JsonResult fail_res() const {
        JsonResult r;
        r.ok = false;
        r.error_offset = err_pos_;
        r.error = err_;
        return r;
    }

    JsonResult set_err(const char* msg) {
        if (err_.empty()) {
            err_pos_ = pos_;
            err_ = msg;
        }
        return fail_res();
    }

    bool fail(const char* msg) {
        if (err_.empty()) {
            err_pos_ = pos_;
            err_ = msg;
        }
        return false;
    }

    void skip_ws() {
        while (pos_ < s_.size() && (s_[pos_] == ' ' || s_[pos_] == '\\t' || s_[pos_] == '\\r' || s_[pos_] == '\\n')) {
            ++pos_;
        }
    }

    bool parse_value(JsonValue& out, size_t depth) {
        skip_ws();
        if (pos_ >= s_.size()) return fail("unexpected eof");
        const char ch = s_[pos_];
        if (ch == 'n') return parse_literal("null", nullptr, out);
        if (ch == 't') return parse_literal("true", true, out);
        if (ch == 'f') return parse_literal("false", false, out);
        if (ch == '"') {
            std::string str;
            if (!parse_string(str)) return false;
            out.data = std::move(str);
            return true;
        }
        if (ch == '[') return parse_array(out, depth + 1);
        if (ch == '{') return parse_object(out, depth + 1);
        if (ch == '-' || (ch >= '0' && ch <= '9')) return parse_number(out);
        return fail("unexpected token");
    }

    template <typename T>
    bool parse_literal(std::string_view lit, T val, JsonValue& out) {
        if (s_.substr(pos_, lit.size()) != lit) return fail("invalid literal");
        pos_ += lit.size();
        out.data = val;
        return true;
    }

    bool parse_hex4(uint32_t& code) {
        if (pos_ + 4 > s_.size()) return fail("truncated unicode escape");
        code = 0;
        for (int i = 0; i < 4; ++i) {
            const char c = s_[pos_++];
            code <<= 4;
            if (c >= '0' && c <= '9') code |= static_cast<uint32_t>(c - '0');
            else if (c >= 'a' && c <= 'f') code |= static_cast<uint32_t>(10 + c - 'a');
            else if (c >= 'A' && c <= 'F') code |= static_cast<uint32_t>(10 + c - 'A');
            else return fail("invalid hex digit");
        }
        return true;
    }

    static void append_utf8(std::string& out, uint32_t cp) {
        if (cp <= 0x7Fu) {
            out.push_back(static_cast<char>(cp));
        } else if (cp <= 0x7FFu) {
            out.push_back(static_cast<char>(0xC0u | (cp >> 6)));
            out.push_back(static_cast<char>(0x80u | (cp & 0x3Fu)));
        } else if (cp <= 0xFFFFu) {
            out.push_back(static_cast<char>(0xE0u | (cp >> 12)));
            out.push_back(static_cast<char>(0x80u | ((cp >> 6) & 0x3Fu)));
            out.push_back(static_cast<char>(0x80u | (cp & 0x3Fu)));
        } else {
            out.push_back(static_cast<char>(0xF0u | (cp >> 18)));
            out.push_back(static_cast<char>(0x80u | ((cp >> 12) & 0x3Fu)));
            out.push_back(static_cast<char>(0x80u | ((cp >> 6) & 0x3Fu)));
            out.push_back(static_cast<char>(0x80u | (cp & 0x3Fu)));
        }
    }

    bool parse_string(std::string& out) {
        if (pos_ >= s_.size() || s_[pos_] != '"') return fail("expected string");
        ++pos_;
        out.clear();
        while (pos_ < s_.size()) {
            const unsigned char uc = static_cast<unsigned char>(s_[pos_++]);
            if (uc == '"') return true;
            if (uc < 0x20u) return fail("unescaped control char");
            if (uc != '\\\\') {
                out.push_back(static_cast<char>(uc));
                continue;
            }
            if (pos_ >= s_.size()) return fail("unterminated escape");
            const char esc = s_[pos_++];
            switch (esc) {
                case '"': out.push_back('"'); break;
                case '\\\\': out.push_back('\\\\'); break;
                case '/': out.push_back('/'); break;
                case 'b': out.push_back('\\b'); break;
                case 'f': out.push_back('\\f'); break;
                case 'n': out.push_back('\\n'); break;
                case 'r': out.push_back('\\r'); break;
                case 't': out.push_back('\\t'); break;
                case 'u': {
                    uint32_t cp = 0;
                    if (!parse_hex4(cp)) return false;
                    if (cp >= 0xD800u && cp <= 0xDBFFu) {
                        if (pos_ + 2 > s_.size() || s_[pos_] != '\\\\' || s_[pos_ + 1] != 'u') return fail("missing low surrogate");
                        pos_ += 2;
                        uint32_t low = 0;
                        if (!parse_hex4(low)) return false;
                        if (low < 0xDC00u || low > 0xDFFFu) return fail("invalid low surrogate");
                        cp = 0x10000u + (((cp - 0xD800u) << 10) | (low - 0xDC00u));
                    } else if (cp >= 0xDC00u && cp <= 0xDFFFu) {
                        return fail("unexpected low surrogate");
                    }
                    append_utf8(out, cp);
                    break;
                }
                default: return fail("unknown escape");
            }
        }
        return fail("unterminated string");
    }

    bool parse_number(JsonValue& out) {
        const size_t start = pos_;
        if (s_[pos_] == '-') ++pos_;
        if (pos_ >= s_.size()) return fail("incomplete number");
        if (s_[pos_] == '0') {
            ++pos_;
            if (pos_ < s_.size() && s_[pos_] >= '0' && s_[pos_] <= '9') return fail("leading zero");
        } else if (s_[pos_] >= '1' && s_[pos_] <= '9') {
            while (pos_ < s_.size() && s_[pos_] >= '0' && s_[pos_] <= '9') ++pos_;
        } else {
            return fail("invalid number");
        }
        if (pos_ < s_.size() && s_[pos_] == '.') {
            ++pos_;
            if (pos_ >= s_.size() || s_[pos_] < '0' || s_[pos_] > '9') return fail("missing fraction digits");
            while (pos_ < s_.size() && s_[pos_] >= '0' && s_[pos_] <= '9') ++pos_;
        }
        if (pos_ < s_.size() && (s_[pos_] == 'e' || s_[pos_] == 'E')) {
            ++pos_;
            if (pos_ < s_.size() && (s_[pos_] == '+' || s_[pos_] == '-')) ++pos_;
            if (pos_ >= s_.size() || s_[pos_] < '0' || s_[pos_] > '9') return fail("missing exponent digits");
            while (pos_ < s_.size() && s_[pos_] >= '0' && s_[pos_] <= '9') ++pos_;
        }
        std::string tmp(s_.substr(start, pos_ - start));
        size_t consumed = 0;
        double val = 0.0;
        try {
            val = std::stod(tmp, &consumed);
        } catch (...) {
            return fail("number conversion failed");
        }
        if (consumed != tmp.size()) return fail("number conversion failed");
        out.data = val;
        return true;
    }

    bool parse_array(JsonValue& out, size_t depth) {
        if (depth > max_depth_) return fail("max depth exceeded");
        ++pos_;
        JsonValue::Array arr;
        skip_ws();
        if (pos_ < s_.size() && s_[pos_] == ']') {
            ++pos_;
            out.data = std::move(arr);
            return true;
        }
        while (true) {
            JsonValue elem;
            if (!parse_value(elem, depth)) return false;
            arr.push_back(std::move(elem));
            skip_ws();
            if (pos_ >= s_.size()) return fail("unterminated array");
            if (s_[pos_] == ']') { ++pos_; break; }
            if (s_[pos_] != ',') return fail("expected comma in array");
            ++pos_;
        }
        out.data = std::move(arr);
        return true;
    }

    bool parse_object(JsonValue& out, size_t depth) {
        if (depth > max_depth_) return fail("max depth exceeded");
        ++pos_;
        JsonValue::Object obj;
        skip_ws();
        if (pos_ < s_.size() && s_[pos_] == '}') {
            ++pos_;
            out.data = std::move(obj);
            return true;
        }
        while (true) {
            skip_ws();
            std::string key;
            if (!parse_string(key)) return false;
            skip_ws();
            if (pos_ >= s_.size() || s_[pos_] != ':') return fail("expected colon");
            ++pos_;
            JsonValue val;
            if (!parse_value(val, depth)) return false;
            obj[std::move(key)] = std::move(val);
            skip_ws();
            if (pos_ >= s_.size()) return fail("unterminated object");
            if (s_[pos_] == '}') { ++pos_; break; }
            if (s_[pos_] != ',') return fail("expected comma in object");
            ++pos_;
        }
        out.data = std::move(obj);
        return true;
    }
};
} // namespace json_detail

inline JsonResult parse_json(std::string_view input, size_t max_depth = 32) {
    return json_detail::Parser(input, max_depth).run();
}
`,
    harness(seed, nonce = String(seed)) {
      const n = seed === 1 ? 42.5 : -19.25;
      return `#include <iostream>
#include <string>
#include "solution.hpp"
int main() {
    auto r = parse_json("{\\"n\\":${n},\\"s\\":\\"hi\\\\u0041\\",\\"a\\":[true,null,false]}");
    if (!r.ok || !r.value.is_object()) return 1;
    const auto& obj = std::get<JsonValue::Object>(r.value.data);
    if (std::get<double>(obj.at("n").data) != ${n}) return 2;
    if (std::get<std::string>(obj.at("s").data) != "hiA") return 3;
    if (parse_json("[1,2,]").ok) return 4;
    if (parse_json("01").ok) return 5;
    if (parse_json("[[[1]]]", 2).ok) return 6;
    if (parse_json("true false").ok) return 7;
    std::cout << "PASS:${nonce}\\n";
    return 0;
}
`;
    },
  },

  {
    id: 'cpp-trie-router-v1',
    track: 'cpp',
    discipline: 'C++17 /W4 /WX',
    level: 8,
    title: 'Segment URL router with :param, *wildcard & precedence rules',
    fileName: 'solution.hpp',
    prerequisites: ['cpp-json-parser-v1'],
    brief: [
      'Write a header-only C++17 `class UrlRouter` compiling under MSVC `/std:c++17 /EHsc /W4 /WX`.',
      'Types:',
      '- `struct RouteMatch { bool matched = false; int handler_id = -1; std::map<std::string, std::string> params; };`',
      'Methods:',
      '- `bool add_route(std::string_view method, std::string_view pattern, int handler_id)`',
      '  - Reject patterns not starting with `/`, empty method, wildcard `*name` not at the final segment, or duplicate/conflicting routes (returning `false`).',
      '- `RouteMatch match(std::string_view method, std::string_view path) const`',
      '  - Strip any `?query` suffix from `path` before matching.',
      '  - Match precedence per segment: exact static > `:param` > `*wildcard` (captures remaining path segments joined by `/`, including empty when matched at trailing slash or multi-segment).',
    ].join('\n'),
    reference: `#pragma once
#include <map>
#include <memory>
#include <string>
#include <string_view>
#include <vector>

struct RouteMatch {
    bool matched = false;
    int handler_id = -1;
    std::map<std::string, std::string> params;
};

class UrlRouter {
public:
    bool add_route(std::string_view method, std::string_view pattern, int handler_id) {
        if (method.empty() || pattern.empty() || pattern[0] != '/') return false;
        const auto segs = split_path(pattern);
        Node* cur = &roots_[std::string(method)];
        for (size_t i = 0; i < segs.size(); ++i) {
            const std::string& seg = segs[i];
            if (!seg.empty() && seg[0] == '*') {
                if (i + 1 != segs.size() || seg.size() < 2) return false;
                if (!cur->wildcard) cur->wildcard = std::make_unique<Node>();
                else if (cur->wildcard->param_name != seg.substr(1)) return false;
                cur->wildcard->param_name = seg.substr(1);
                cur = cur->wildcard.get();
            } else if (!seg.empty() && seg[0] == ':') {
                if (seg.size() < 2) return false;
                if (!cur->param) cur->param = std::make_unique<Node>();
                else if (cur->param->param_name != seg.substr(1)) return false;
                cur->param->param_name = seg.substr(1);
                cur = cur->param.get();
            } else {
                auto& child = cur->statics[seg];
                if (!child) child = std::make_unique<Node>();
                cur = child.get();
            }
        }
        if (cur->has_handler) return false;
        cur->has_handler = true;
        cur->handler_id = handler_id;
        return true;
    }

    RouteMatch match(std::string_view method, std::string_view path) const {
        RouteMatch res;
        auto it = roots_.find(std::string(method));
        if (it == roots_.end() || path.empty() || path[0] != '/') return res;
        const size_t q = path.find('?');
        if (q != std::string_view::npos) path = path.substr(0, q);
        const auto segs = split_path(path);
        std::map<std::string, std::string> params;
        int found = -1;
        if (dfs(&it->second, segs, 0, params, found)) {
            res.matched = true;
            res.handler_id = found;
            res.params = std::move(params);
        }
        return res;
    }

private:
    struct Node {
        std::map<std::string, std::unique_ptr<Node>> statics;
        std::unique_ptr<Node> param;
        std::unique_ptr<Node> wildcard;
        std::string param_name;
        bool has_handler = false;
        int handler_id = -1;
    };

    std::map<std::string, Node> roots_;

    static std::vector<std::string> split_path(std::string_view p) {
        std::vector<std::string> out;
        size_t i = 0;
        while (i < p.size()) {
            while (i < p.size() && p[i] == '/') ++i;
            if (i >= p.size()) break;
            size_t j = i;
            while (j < p.size() && p[j] != '/') ++j;
            out.emplace_back(p.substr(i, j - i));
            i = j;
        }
        return out;
    }

    static bool dfs(const Node* node, const std::vector<std::string>& segs, size_t idx,
                    std::map<std::string, std::string>& params, int& handler_id) {
        if (idx == segs.size()) {
            if (node->has_handler) {
                handler_id = node->handler_id;
                return true;
            }
            if (node->wildcard && node->wildcard->has_handler) {
                params[node->wildcard->param_name] = "";
                handler_id = node->wildcard->handler_id;
                return true;
            }
            return false;
        }
        auto sit = node->statics.find(segs[idx]);
        if (sit != node->statics.end()) {
            if (dfs(sit->second.get(), segs, idx + 1, params, handler_id)) return true;
        }
        if (node->param) {
            const std::string& key = node->param->param_name;
            auto prev = params.find(key);
            const bool had = (prev != params.end());
            std::string old_val = had ? prev->second : std::string();
            params[key] = segs[idx];
            if (dfs(node->param.get(), segs, idx + 1, params, handler_id)) return true;
            if (had) params[key] = std::move(old_val);
            else params.erase(key);
        }
        if (node->wildcard && node->wildcard->has_handler) {
            std::string rest;
            for (size_t k = idx; k < segs.size(); ++k) {
                if (k > idx) rest.push_back('/');
                rest += segs[k];
            }
            params[node->wildcard->param_name] = std::move(rest);
            handler_id = node->wildcard->handler_id;
            return true;
        }
        return false;
    }
};
`,
    harness(seed, nonce = String(seed)) {
      const uid = seed === 1 ? '42' : '99';
      return `#include <iostream>
#include "solution.hpp"
int main() {
    UrlRouter r;
    if (!r.add_route("GET", "/users/me", 1)) return 1;
    if (!r.add_route("GET", "/users/:id", 2)) return 2;
    if (!r.add_route("GET", "/files/*rest", 3)) return 3;
    if (r.add_route("GET", "/users/me", 9)) return 4;
    if (r.add_route("GET", "/bad/*a/b", 9)) return 5;
    auto m1 = r.match("GET", "/users/me?x=1");
    if (!m1.matched || m1.handler_id != 1) return 6;
    auto m2 = r.match("GET", "/users/${uid}?tab=bio");
    if (!m2.matched || m2.handler_id != 2 || m2.params["id"] != "${uid}") return 7;
    auto m3 = r.match("GET", "/files/a/b/c.txt");
    if (!m3.matched || m3.handler_id != 3 || m3.params["rest"] != "a/b/c.txt") return 8;
    if (r.match("POST", "/users/me").matched) return 9;
    std::cout << "PASS:${nonce}\\n";
    return 0;
}
`;
    },
  },

  {
    id: 'cpp-base64-codec-v1',
    track: 'cpp',
    discipline: 'C++17 /W4 /WX',
    level: 9,
    title: 'Strict RFC 4648 Base64 & Base64URL codec (non-canonical bit checks)',
    fileName: 'solution.hpp',
    prerequisites: ['cpp-trie-router-v1'],
    brief: [
      'Write header-only C++17 Base64 functions compiling under MSVC `/std:c++17 /EHsc /W4 /WX`:',
      '- `std::string base64_encode(const std::vector<uint8_t>& bytes, bool url_safe = false, bool pad = true)`',
      '- `std::optional<std::vector<uint8_t>> base64_decode(std::string_view text, bool url_safe = false)`',
      'Rules:',
      '- Standard alphabet uses `+` `/`; `url_safe` uses `-` `_` (reject standard chars in url_safe mode and vice-versa).',
      '- Reject invalid characters, whitespace, length `mod 4 == 1`, misplaced `=`, and non-zero unused trailing bits (strict canonical RFC 4648 decoding).',
      '- Accept both padded and unpadded inputs cleanly when valid.',
    ].join('\n'),
    reference: `#pragma once
#include <cstddef>
#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

inline std::string base64_encode(const std::vector<uint8_t>& bytes, bool url_safe = false, bool pad = true) {
    const char* alpha = url_safe
        ? "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
        : "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    std::string out;
    out.reserve(((bytes.size() + 2) / 3) * 4);
    size_t i = 0;
    while (i + 3 <= bytes.size()) {
        const uint32_t v = (static_cast<uint32_t>(bytes[i]) << 16) |
                           (static_cast<uint32_t>(bytes[i + 1]) << 8) |
                           static_cast<uint32_t>(bytes[i + 2]);
        out.push_back(alpha[(v >> 18) & 0x3Fu]);
        out.push_back(alpha[(v >> 12) & 0x3Fu]);
        out.push_back(alpha[(v >> 6) & 0x3Fu]);
        out.push_back(alpha[v & 0x3Fu]);
        i += 3;
    }
    const size_t rem = bytes.size() - i;
    if (rem == 1) {
        const uint32_t v = static_cast<uint32_t>(bytes[i]) << 16;
        out.push_back(alpha[(v >> 18) & 0x3Fu]);
        out.push_back(alpha[(v >> 12) & 0x3Fu]);
        if (pad) { out.push_back('='); out.push_back('='); }
    } else if (rem == 2) {
        const uint32_t v = (static_cast<uint32_t>(bytes[i]) << 16) | (static_cast<uint32_t>(bytes[i + 1]) << 8);
        out.push_back(alpha[(v >> 18) & 0x3Fu]);
        out.push_back(alpha[(v >> 12) & 0x3Fu]);
        out.push_back(alpha[(v >> 6) & 0x3Fu]);
        if (pad) out.push_back('=');
    }
    return out;
}

inline std::optional<std::vector<uint8_t>> base64_decode(std::string_view text, bool url_safe = false) {
    auto decode_char = [url_safe](char c) -> int {
        if (c >= 'A' && c <= 'Z') return c - 'A';
        if (c >= 'a' && c <= 'z') return 26 + (c - 'a');
        if (c >= '0' && c <= '9') return 52 + (c - '0');
        if (!url_safe && c == '+') return 62;
        if (!url_safe && c == '/') return 63;
        if (url_safe && c == '-') return 62;
        if (url_safe && c == '_') return 63;
        return -1;
    };
    size_t pad_count = 0;
    size_t len = text.size();
    while (len > 0 && text[len - 1] == '=') {
        ++pad_count;
        --len;
    }
    if (pad_count > 2) return std::nullopt;
    if (pad_count > 0 && (text.size() % 4) != 0) return std::nullopt;
    if ((len % 4) == 1) return std::nullopt;
    std::vector<uint8_t> out;
    out.reserve((len / 4) * 3 + 2);
    size_t i = 0;
    while (i + 4 <= len) {
        const int a = decode_char(text[i]);
        const int b = decode_char(text[i + 1]);
        const int c = decode_char(text[i + 2]);
        const int d = decode_char(text[i + 3]);
        if (a < 0 || b < 0 || c < 0 || d < 0) return std::nullopt;
        const uint32_t v = (static_cast<uint32_t>(a) << 18) | (static_cast<uint32_t>(b) << 12) |
                           (static_cast<uint32_t>(c) << 6) | static_cast<uint32_t>(d);
        out.push_back(static_cast<uint8_t>((v >> 16) & 0xFFu));
        out.push_back(static_cast<uint8_t>((v >> 8) & 0xFFu));
        out.push_back(static_cast<uint8_t>(v & 0xFFu));
        i += 4;
    }
    const size_t rem = len - i;
    if (rem == 2) {
        const int a = decode_char(text[i]);
        const int b = decode_char(text[i + 1]);
        if (a < 0 || b < 0 || (b & 0x0F) != 0) return std::nullopt;
        out.push_back(static_cast<uint8_t>((a << 2) | (b >> 4)));
    } else if (rem == 3) {
        const int a = decode_char(text[i]);
        const int b = decode_char(text[i + 1]);
        const int c = decode_char(text[i + 2]);
        if (a < 0 || b < 0 || c < 0 || (c & 0x03) != 0) return std::nullopt;
        out.push_back(static_cast<uint8_t>((a << 2) | (b >> 4)));
        out.push_back(static_cast<uint8_t>(((b & 0x0F) << 4) | (c >> 2)));
    }
    return out;
}
`,
    harness(seed, nonce = String(seed)) {
      const b0 = seed === 1 ? 0xFB : 0xFF;
      return `#include <iostream>
#include <vector>
#include "solution.hpp"
int main() {
    std::vector<uint8_t> raw = { ${b0}, 0xFF, 0x00, 0x41, 0x7F };
    auto std_enc = base64_encode(raw, false, true);
    auto std_dec = base64_decode(std_enc, false);
    if (!std_dec || *std_dec != raw) return 1;
    auto url_enc = base64_encode(raw, true, false);
    if (url_enc.find('+') != std::string::npos || url_enc.find('/') != std::string::npos || url_enc.find('=') != std::string::npos) return 2;
    auto url_dec = base64_decode(url_enc, true);
    if (!url_dec || *url_dec != raw) return 3;
    if (base64_decode("AB==", false).has_value()) return 4; // non-zero trailing bits
    if (base64_decode("A", false).has_value()) return 5;
    if (base64_decode(std_enc, true).has_value() && std_enc.find_first_of("+/") != std::string::npos) return 6;
    std::cout << "PASS:${nonce}\\n";
    return 0;
}
`;
    },
  },

  {
    id: 'cpp-interval-set-v1',
    track: 'cpp',
    discipline: 'C++17 /W4 /WX',
    level: 10,
    title: 'Half-open [start, end) IntervalSet with coalescing & carving',
    fileName: 'solution.hpp',
    prerequisites: ['cpp-base64-codec-v1'],
    brief: [
      'Write a header-only C++17 `class IntervalSet` managing disjoint sorted half-open intervals `[start, end)` of `int64_t` (MSVC `/std:c++17 /EHsc /W4 /WX`).',
      'Types & methods:',
      '- `struct Span { int64_t start; int64_t end; bool operator==(const Span& o) const; };`',
      '- `void add(int64_t start, int64_t end)` — ignores empty/inverted (`start >= end`); merges overlapping AND adjacent spans (`[1,3)` + `[3,5)` => `[1,5)`).',
      '- `void remove(int64_t start, int64_t end)` — carves out `[start, end)` (splitting spans cleanly when removing the middle).',
      '- `bool contains(int64_t point) const` — O(log N) binary search.',
      '- `std::vector<Span> spans() const` — returns sorted disjoint minimal spans.',
      '- `uint64_t total_length() const` — exact sum of span lengths without signed overflow.',
    ].join('\n'),
    reference: `#pragma once
#include <algorithm>
#include <cstdint>
#include <vector>

struct Span {
    int64_t start = 0;
    int64_t end = 0;
    bool operator==(const Span& o) const { return start == o.start && end == o.end; }
};

class IntervalSet {
public:
    void add(int64_t start, int64_t end) {
        if (start >= end) return;
        std::vector<Span> next;
        next.reserve(spans_.size() + 1);
        size_t i = 0;
        while (i < spans_.size() && spans_[i].end < start) {
            next.push_back(spans_[i++]);
        }
        int64_t ms = start;
        int64_t me = end;
        while (i < spans_.size() && spans_[i].start <= me) {
            ms = std::min(ms, spans_[i].start);
            me = std::max(me, spans_[i].end);
            ++i;
        }
        next.push_back(Span{ms, me});
        while (i < spans_.size()) next.push_back(spans_[i++]);
        spans_ = std::move(next);
    }

    void remove(int64_t start, int64_t end) {
        if (start >= end || spans_.empty()) return;
        std::vector<Span> next;
        next.reserve(spans_.size() + 1);
        for (const auto& sp : spans_) {
            if (sp.end <= start || sp.start >= end) {
                next.push_back(sp);
            } else {
                if (sp.start < start) next.push_back(Span{sp.start, start});
                if (sp.end > end) next.push_back(Span{end, sp.end});
            }
        }
        spans_ = std::move(next);
    }

    bool contains(int64_t point) const {
        auto it = std::upper_bound(spans_.begin(), spans_.end(), point,
            [](int64_t p, const Span& sp) { return p < sp.start; });
        if (it == spans_.begin()) return false;
        --it;
        return point >= it->start && point < it->end;
    }

    std::vector<Span> spans() const { return spans_; }

    uint64_t total_length() const {
        uint64_t sum = 0;
        for (const auto& sp : spans_) {
            sum += static_cast<uint64_t>(sp.end) - static_cast<uint64_t>(sp.start);
        }
        return sum;
    }

private:
    std::vector<Span> spans_;
};
`,
    harness(seed, nonce = String(seed)) {
      const off = seed === 1 ? 0 : 100;
      return `#include <iostream>
#include "solution.hpp"
int main() {
    IntervalSet s;
    s.add(${off + 10}, ${off + 20});
    s.add(${off + 20}, ${off + 30});
    s.add(${off + 5}, ${off + 12});
    if (s.spans().size() != 1 || !(s.spans()[0] == Span{${off + 5}, ${off + 30}})) return 1;
    s.remove(${off + 10}, ${off + 25});
    if (s.spans().size() != 2) return 2;
    if (!(s.spans()[0] == Span{${off + 5}, ${off + 10}}) || !(s.spans()[1] == Span{${off + 25}, ${off + 30}})) return 3;
    if (!s.contains(${off + 5}) || s.contains(${off + 10}) || !s.contains(${off + 29}) || s.contains(${off + 30})) return 4;
    if (s.total_length() != 10u) return 5;
    std::cout << "PASS:${nonce}\\n";
    return 0;
}
`;
    },
  },

  {
    id: 'cpp-expr-eval-v1',
    track: 'cpp',
    discipline: 'C++17 /W4 /WX',
    level: 11,
    title: 'Checked int64_t recursive-descent arithmetic & bitwise evaluator',
    fileName: 'solution.hpp',
    prerequisites: ['cpp-interval-set-v1'],
    brief: [
      'Write a header-only C++17 checked expression evaluator compiling under MSVC `/std:c++17 /EHsc /W4 /WX`:',
      '- `struct EvalResult { bool ok = false; int64_t value = 0; std::string error; };`',
      '- `EvalResult eval_expr(std::string_view expr)`',
      'Grammar & precedence (lowest to highest):',
      '1. Bitwise OR `|`',
      '2. Bitwise XOR `^`',
      '3. Bitwise AND `&`',
      '4. Shifts `<<` `>>` (reject shift count `< 0` or `>= 64` or shifting negative left operand)',
      '5. Additive `+` `-`',
      '6. Multiplicative `*` `/` `%` (reject div/mod by zero and `INT64_MIN / -1`)',
      '7. Unary `+` `-` `~`',
      '8. Decimal integers and `0x...` hex literals, plus parentheses `(...)`.',
      'Reject signed `int64_t` overflow on `+`, `-`, `*`, unary `-`, and any syntax errors/trailing garbage (`ok = false`, zero UB).',
    ].join('\n'),
    reference: `#pragma once
#include <cctype>
#include <cstdint>
#include <limits>
#include <string>
#include <string_view>

struct EvalResult {
    bool ok = false;
    int64_t value = 0;
    std::string error;
};

namespace expr_detail {
class Evaluator {
public:
    explicit Evaluator(std::string_view s) : s_(s) {}

    EvalResult run() {
        int64_t v = 0;
        if (!parse_bitor(v)) return fail_res();
        skip_ws();
        if (pos_ != s_.size()) { fail("trailing input"); return fail_res(); }
        return EvalResult{true, v, ""};
    }

private:
    std::string_view s_;
    size_t pos_ = 0;
    std::string err_;

    EvalResult fail_res() const { return EvalResult{false, 0, err_}; }
    bool fail(const char* m) { if (err_.empty()) err_ = m; return false; }
    void skip_ws() { while (pos_ < s_.size() && std::isspace(static_cast<unsigned char>(s_[pos_]))) ++pos_; }

    static bool checked_add(int64_t a, int64_t b, int64_t& out) {
        if ((b > 0 && a > (std::numeric_limits<int64_t>::max)() - b) ||
            (b < 0 && a < (std::numeric_limits<int64_t>::min)() - b)) return false;
        out = a + b;
        return true;
    }

    static bool checked_sub(int64_t a, int64_t b, int64_t& out) {
        if ((b < 0 && a > (std::numeric_limits<int64_t>::max)() + b) ||
            (b > 0 && a < (std::numeric_limits<int64_t>::min)() + b)) return false;
        out = a - b;
        return true;
    }

    static bool checked_mul(int64_t a, int64_t b, int64_t& out) {
        if (a == 0 || b == 0) { out = 0; return true; }
        const int64_t mn = (std::numeric_limits<int64_t>::min)();
        const int64_t mx = (std::numeric_limits<int64_t>::max)();
        if ((a == -1 && b == mn) || (b == -1 && a == mn)) return false;
        if (a > 0) {
            if (b > 0) { if (a > mx / b) return false; }
            else { if (b < mn / a) return false; }
        } else {
            if (b > 0) { if (a < mn / b) return false; }
            else { if (a < mx / b) return false; }
        }
        out = a * b;
        return true;
    }

    bool parse_bitor(int64_t& out) {
        if (!parse_bitxor(out)) return false;
        while (true) {
            skip_ws();
            if (pos_ < s_.size() && s_[pos_] == '|') {
                ++pos_;
                int64_t rhs = 0;
                if (!parse_bitxor(rhs)) return false;
                out |= rhs;
            } else break;
        }
        return true;
    }

    bool parse_bitxor(int64_t& out) {
        if (!parse_bitand(out)) return false;
        while (true) {
            skip_ws();
            if (pos_ < s_.size() && s_[pos_] == '^') {
                ++pos_;
                int64_t rhs = 0;
                if (!parse_bitand(rhs)) return false;
                out ^= rhs;
            } else break;
        }
        return true;
    }

    bool parse_bitand(int64_t& out) {
        if (!parse_shift(out)) return false;
        while (true) {
            skip_ws();
            if (pos_ < s_.size() && s_[pos_] == '&') {
                ++pos_;
                int64_t rhs = 0;
                if (!parse_shift(rhs)) return false;
                out &= rhs;
            } else break;
        }
        return true;
    }

    bool parse_shift(int64_t& out) {
        if (!parse_add(out)) return false;
        while (true) {
            skip_ws();
            if (pos_ + 1 < s_.size() && s_[pos_] == '<' && s_[pos_ + 1] == '<') {
                pos_ += 2;
                int64_t rhs = 0;
                if (!parse_add(rhs)) return false;
                if (rhs < 0 || rhs >= 64 || out < 0) return fail("invalid left shift");
                const uint64_t u = static_cast<uint64_t>(out);
                if (rhs > 0 && u > (static_cast<uint64_t>((std::numeric_limits<int64_t>::max)()) >> rhs)) return fail("shift overflow");
                out = static_cast<int64_t>(u << rhs);
            } else if (pos_ + 1 < s_.size() && s_[pos_] == '>' && s_[pos_ + 1] == '>') {
                pos_ += 2;
                int64_t rhs = 0;
                if (!parse_add(rhs)) return false;
                if (rhs < 0 || rhs >= 64 || out < 0) return fail("invalid right shift");
                out = static_cast<int64_t>(static_cast<uint64_t>(out) >> rhs);
            } else break;
        }
        return true;
    }

    bool parse_add(int64_t& out) {
        if (!parse_mul(out)) return false;
        while (true) {
            skip_ws();
            if (pos_ < s_.size() && (s_[pos_] == '+' || s_[pos_] == '-')) {
                const char op = s_[pos_++];
                int64_t rhs = 0;
                if (!parse_mul(rhs)) return false;
                const bool ok = (op == '+') ? checked_add(out, rhs, out) : checked_sub(out, rhs, out);
                if (!ok) return fail("integer overflow");
            } else break;
        }
        return true;
    }

    bool parse_mul(int64_t& out) {
        if (!parse_unary(out)) return false;
        while (true) {
            skip_ws();
            if (pos_ < s_.size() && (s_[pos_] == '*' || s_[pos_] == '/' || s_[pos_] == '%')) {
                const char op = s_[pos_++];
                int64_t rhs = 0;
                if (!parse_unary(rhs)) return false;
                if (op == '*') {
                    if (!checked_mul(out, rhs, out)) return fail("multiply overflow");
                } else {
                    if (rhs == 0) return fail("divide by zero");
                    if (out == (std::numeric_limits<int64_t>::min)() && rhs == -1) return fail("divide overflow");
                    out = (op == '/') ? (out / rhs) : (out % rhs);
                }
            } else break;
        }
        return true;
    }

    bool parse_unary(int64_t& out) {
        skip_ws();
        if (pos_ >= s_.size()) return fail("unexpected eof");
        if (s_[pos_] == '+') { ++pos_; return parse_unary(out); }
        if (s_[pos_] == '-') {
            ++pos_;
            if (!parse_unary(out)) return false;
            if (out == (std::numeric_limits<int64_t>::min)()) return fail("negate overflow");
            out = -out;
            return true;
        }
        if (s_[pos_] == '~') {
            ++pos_;
            if (!parse_unary(out)) return false;
            out = ~out;
            return true;
        }
        return parse_primary(out);
    }

    bool parse_primary(int64_t& out) {
        skip_ws();
        if (pos_ >= s_.size()) return fail("expected value");
        if (s_[pos_] == '(') {
            ++pos_;
            if (!parse_bitor(out)) return false;
            skip_ws();
            if (pos_ >= s_.size() || s_[pos_] != ')') return fail("missing )");
            ++pos_;
            return true;
        }
        uint64_t acc = 0;
        const uint64_t limit = static_cast<uint64_t>((std::numeric_limits<int64_t>::max)());
        if (pos_ + 1 < s_.size() && s_[pos_] == '0' && (s_[pos_ + 1] == 'x' || s_[pos_ + 1] == 'X')) {
            pos_ += 2;
            size_t digits = 0;
            while (pos_ < s_.size() && std::isxdigit(static_cast<unsigned char>(s_[pos_]))) {
                const char c = s_[pos_++];
                const uint64_t d = (c >= '0' && c <= '9') ? static_cast<uint64_t>(c - '0')
                    : (c >= 'a' && c <= 'f') ? static_cast<uint64_t>(10 + c - 'a')
                    : static_cast<uint64_t>(10 + c - 'A');
                if (acc > (limit - d) / 16u) return fail("literal overflow");
                acc = acc * 16u + d;
                ++digits;
            }
            if (digits == 0) return fail("empty hex literal");
        } else if (std::isdigit(static_cast<unsigned char>(s_[pos_]))) {
            while (pos_ < s_.size() && std::isdigit(static_cast<unsigned char>(s_[pos_]))) {
                const uint64_t d = static_cast<uint64_t>(s_[pos_++] - '0');
                if (acc > (limit - d) / 10u) return fail("literal overflow");
                acc = acc * 10u + d;
            }
        } else {
            return fail("unexpected char");
        }
        out = static_cast<int64_t>(acc);
        return true;
    }
};
} // namespace expr_detail

inline EvalResult eval_expr(std::string_view expr) {
    return expr_detail::Evaluator(expr).run();
}
`,
    harness(seed, nonce = String(seed)) {
      const k = seed === 1 ? 3 : 5;
      return `#include <iostream>
#include "solution.hpp"
int main() {
    auto r1 = eval_expr("(0x10 + ${k} * 4) << 1 | 1");
    if (!r1.ok || r1.value != ((16 + ${k} * 4) << 1 | 1)) return 1;
    auto r2 = eval_expr("-(10 - 3 * 5) ^ 0xFF");
    if (!r2.ok || r2.value != (5 ^ 0xFF)) return 2;
    if (eval_expr("10 / 0").ok) return 3;
    if (eval_expr("9223372036854775807 + 1").ok) return 4;
    if (eval_expr("1 << 64").ok) return 5;
    if (eval_expr("(1 + 2").ok) return 6;
    std::cout << "PASS:${nonce}\\n";
    return 0;
}
`;
    },
  },

  {
    id: 'cpp-wal-codec-v1',
    track: 'cpp',
    discipline: 'C++17 /W4 /WX',
    level: 12,
    title: 'Binary Write-Ahead Log (WAL) codec with CRC32 & torn-tail recovery',
    fileName: 'solution.hpp',
    prerequisites: ['cpp-expr-eval-v1'],
    brief: [
      'Write a header-only C++17 binary Write-Ahead Log codec compiling under MSVC `/std:c++17 /EHsc /W4 /WX`.',
      'Wire record format (little-endian):',
      '- `uint32_t magic = 0x4742574C` ("GBWL")',
      '- `uint64_t lsn` (strictly monotonic positive sequence number: 1, 2, ...)',
      '- `uint32_t payload_len`',
      '- `uint32_t crc32` (standard IEEE 802.3 CRC32 over the 12-byte `[lsn || payload_len]` + `payload` bytes)',
      '- `payload` (`payload_len` bytes)',
      'API:',
      '- `struct WalRecord { uint64_t lsn = 0; std::vector<uint8_t> payload; };`',
      '- `struct WalReplay { std::vector<WalRecord> records; size_t valid_bytes = 0; bool had_torn_tail = false; bool corruption_error = false; };`',
      '- `std::vector<uint8_t> wal_encode(const WalRecord& rec)`',
      '- `WalReplay wal_replay(const std::vector<uint8_t>& stream)`:',
      '  - Decodes contiguous valid records with strictly increasing `lsn > 0`.',
      '  - If the stream ends mid-record (truncated header or payload) at the tail, stop cleanly with `had_torn_tail = true`, `valid_bytes = offset_before_torn_record`, `corruption_error = false`.',
      '  - If a full record has bad magic, bad CRC32, or non-increasing LSN, set `corruption_error = true` and stop before that record.',
    ].join('\n'),
    reference: `#pragma once
#include <cstddef>
#include <cstdint>
#include <vector>

struct WalRecord {
    uint64_t lsn = 0;
    std::vector<uint8_t> payload;
};

struct WalReplay {
    std::vector<WalRecord> records;
    size_t valid_bytes = 0;
    bool had_torn_tail = false;
    bool corruption_error = false;
};

namespace wal_detail {
constexpr uint32_t kMagic = 0x4742574Cu;
constexpr size_t kHeaderSize = 20;

inline uint32_t crc32_update(uint32_t crc, const uint8_t* data, size_t len) {
    uint32_t c = crc ^ 0xFFFFFFFFu;
    for (size_t i = 0; i < len; ++i) {
        c ^= data[i];
        for (int b = 0; b < 8; ++b) {
            c = (c >> 1) ^ (0xEDB88320u & (0u - (c & 1u)));
        }
    }
    return c ^ 0xFFFFFFFFu;
}

inline void put_u32(std::vector<uint8_t>& dst, uint32_t v) {
    for (int i = 0; i < 4; ++i) dst.push_back(static_cast<uint8_t>((v >> (i * 8)) & 0xFFu));
}

inline void put_u64(std::vector<uint8_t>& dst, uint64_t v) {
    for (int i = 0; i < 8; ++i) dst.push_back(static_cast<uint8_t>((v >> (i * 8)) & 0xFFu));
}

inline uint32_t get_u32(const uint8_t* p) {
    return static_cast<uint32_t>(p[0]) | (static_cast<uint32_t>(p[1]) << 8) |
           (static_cast<uint32_t>(p[2]) << 16) | (static_cast<uint32_t>(p[3]) << 24);
}

inline uint64_t get_u64(const uint8_t* p) {
    uint64_t v = 0;
    for (int i = 0; i < 8; ++i) v |= (static_cast<uint64_t>(p[i]) << (i * 8));
    return v;
}
} // namespace wal_detail

inline std::vector<uint8_t> wal_encode(const WalRecord& rec) {
    std::vector<uint8_t> out;
    out.reserve(wal_detail::kHeaderSize + rec.payload.size());
    wal_detail::put_u32(out, wal_detail::kMagic);
    wal_detail::put_u64(out, rec.lsn);
    wal_detail::put_u32(out, static_cast<uint32_t>(rec.payload.size()));
    std::vector<uint8_t> crc_buf(out.begin() + 4, out.begin() + 16);
    crc_buf.insert(crc_buf.end(), rec.payload.begin(), rec.payload.end());
    const uint32_t crc = wal_detail::crc32_update(0u, crc_buf.data(), crc_buf.size());
    wal_detail::put_u32(out, crc);
    out.insert(out.end(), rec.payload.begin(), rec.payload.end());
    return out;
}

inline WalReplay wal_replay(const std::vector<uint8_t>& stream) {
    WalReplay res;
    size_t pos = 0;
    uint64_t last_lsn = 0;
    while (pos < stream.size()) {
        if (stream.size() - pos < wal_detail::kHeaderSize) {
            res.had_torn_tail = true;
            break;
        }
        const uint8_t* h = stream.data() + pos;
        const uint32_t magic = wal_detail::get_u32(h);
        if (magic != wal_detail::kMagic) {
            res.corruption_error = true;
            break;
        }
        const uint64_t lsn = wal_detail::get_u64(h + 4);
        const uint32_t plen = wal_detail::get_u32(h + 12);
        const uint32_t expect_crc = wal_detail::get_u32(h + 16);
        if (stream.size() - pos - wal_detail::kHeaderSize < plen) {
            res.had_torn_tail = true;
            break;
        }
        std::vector<uint8_t> crc_buf(h + 4, h + 16);
        const uint8_t* payload_ptr = h + wal_detail::kHeaderSize;
        crc_buf.insert(crc_buf.end(), payload_ptr, payload_ptr + plen);
        const uint32_t actual_crc = wal_detail::crc32_update(0u, crc_buf.data(), crc_buf.size());
        if (actual_crc != expect_crc || lsn == 0 || lsn <= last_lsn) {
            res.corruption_error = true;
            break;
        }
        WalRecord rec;
        rec.lsn = lsn;
        rec.payload.assign(payload_ptr, payload_ptr + plen);
        res.records.push_back(std::move(rec));
        last_lsn = lsn;
        pos += wal_detail::kHeaderSize + plen;
    }
    res.valid_bytes = pos;
    return res;
}
`,
    harness(seed, nonce = String(seed)) {
      const tag = seed === 1 ? 0x55 : 0xAA;
      return `#include <iostream>
#include <vector>
#include "solution.hpp"
int main() {
    auto r1 = wal_encode(WalRecord{1, {${tag}, 0x01, 0x02}});
    auto r2 = wal_encode(WalRecord{2, {0x10, 0x20}});
    std::vector<uint8_t> log = r1;
    log.insert(log.end(), r2.begin(), r2.end());
    auto full = wal_replay(log);
    if (full.corruption_error || full.had_torn_tail || full.records.size() != 2 || full.valid_bytes != log.size()) return 1;
    if (full.records[0].payload[0] != ${tag} || full.records[1].lsn != 2) return 2;
    auto torn = log;
    torn.pop_back();
    auto tr = wal_replay(torn);
    if (!tr.had_torn_tail || tr.corruption_error || tr.records.size() != 1 || tr.valid_bytes != r1.size()) return 3;
    auto bad = log;
    bad.back() ^= 0x01;
    auto br = wal_replay(bad);
    if (!br.corruption_error || br.records.size() != 1) return 4;
    auto dup = r1;
    dup.insert(dup.end(), r1.begin(), r1.end());
    auto dr = wal_replay(dup);
    if (!dr.corruption_error || dr.records.size() != 1) return 5;
    std::cout << "PASS:${nonce}\\n";
    return 0;
}
`;
    },
  },
];
