#include "godbrain/memory_store/store.hpp"
#include "godbrain/memory_store/state_machine.hpp"
#include "godbrain/memory_store/evidence.hpp"
#include "godbrain/memory_store/shelf.hpp"
#include "godbrain/memory_store/dependencies.hpp"

#include <cctype>
#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <map>
#include <sstream>
#include <vector>

#if defined(GODBRAIN_HAVE_MONGOC)
#include "godbrain/memory_store/embedding.hpp"
#include "projector.hpp"
#include <mongoc/mongoc.h>
#endif

#if defined(_WIN32)
#include <rpc.h>
#pragma comment(lib, "rpcrt4.lib")
#endif

namespace godbrain::memory {
namespace {



std::string utc_now() {
    std::time_t t = std::time(nullptr);
    std::tm tm{};
#if defined(_WIN32)
    gmtime_s(&tm, &t);
#else
    gmtime_r(&t, &tm);
#endif
    char buf[32];
    std::strftime(buf, sizeof buf, "%Y-%m-%dT%H:%M:%SZ", &tm);
    return buf;
}

int64_t utc_millis() {
    return std::chrono::duration_cast<std::chrono::milliseconds>(
               std::chrono::system_clock::now().time_since_epoch())
        .count();
}

#if defined(_WIN32)
std::string new_uuid() {
    UUID u;
    UuidCreate(&u);
    RPC_CSTR s = nullptr;
    UuidToStringA(&u, &s);
    std::string out(reinterpret_cast<char*>(s));
    RpcStringFreeA(&s);
    return out;
}
#else
std::string new_uuid() { return keccak256_hex(utc_now() + std::to_string(utc_millis())); }
#endif

Claim merge_claim(Claim existing, const Claim& incoming) {
    if (incoming.confidence > existing.confidence) existing.confidence = incoming.confidence;
    std::map<std::string, bool> seen;
    std::vector<std::string> merged;
    for (const std::string& span : existing.evidence_spans) {
        if (seen.insert({span, true}).second) merged.push_back(span);
    }
    for (const std::string& span : incoming.evidence_spans) {
        if (seen.insert({span, true}).second) merged.push_back(span);
    }
    existing.evidence_spans = std::move(merged);
    return existing;
}

}  // namespace

std::string store_receipt_json(const StoreReceipt& r) {
    std::ostringstream o;
    o << "{\"run_id\":\"" << json_escape(r.run_id) << "\""
      << ",\"record_id\":\"" << json_escape(r.record_id) << "\""
      << ",\"version\":\"" << json_escape(r.version) << "\""
      << ",\"schema_version\":\"" << json_escape(r.schema_version) << "\""
      << ",\"status\":\"" << json_escape(r.status) << "\""
      << ",\"insert_count\":" << r.insert_count
      << ",\"update_count\":" << r.update_count;
    if (r.contradictions_flagged > 0) {
        o << ",\"contradictions_flagged\":" << r.contradictions_flagged;
    }
    o << ",\"timestamp\":\"" << json_escape(r.timestamp) << "\"}\n";
    return o.str();
}

std::string judgment_receipt_json(const JudgmentReceiptOut& r) {
    std::ostringstream o;
    o << "{\"node_id\":\"" << json_escape(r.node_id) << "\""
      << ",\"stable_id\":\"" << json_escape(r.stable_id) << "\""
      << ",\"from\":\"" << json_escape(r.from) << "\""
      << ",\"to\":\"" << json_escape(r.to) << "\""
      << ",\"status\":\"" << json_escape(r.status) << "\"";
    if (r.cascaded_stale > 0) {
        o << ",\"cascaded_stale\":" << r.cascaded_stale;
    }
    o << ",\"timestamp\":\"" << json_escape(r.timestamp) << "\"}\n";
    return o.str();
}

std::string skill_run_receipt_json(const SkillRunReceiptOut& r) {
    std::ostringstream o;
    o << "{\"run_id\":\"" << json_escape(r.run_id) << "\""
      << ",\"skill_name\":\"" << json_escape(r.skill_name) << "\""
      << ",\"origin_node_id\":\"" << json_escape(r.origin_node_id) << "\""
      << ",\"result\":\"" << json_escape(r.result) << "\""
      << ",\"status\":\"" << json_escape(r.status) << "\""
      << ",\"timestamp\":\"" << json_escape(r.timestamp) << "\"}\n";
    return o.str();
}

std::string promote_skill_receipt_json(const PromoteSkillReceiptOut& r) {
    std::ostringstream o;
    o << "{\"skill_id\":\"" << json_escape(r.skill_id) << "\""
      << ",\"name\":\"" << json_escape(r.name) << "\""
      << ",\"origin_node_id\":\"" << json_escape(r.origin_node_id) << "\""
      << ",\"status\":\"" << json_escape(r.status) << "\""
      << ",\"timestamp\":\"" << json_escape(r.timestamp) << "\"}\n";
    return o.str();
}

std::string stale_pins_receipt_json(const StalePinsReceiptOut& r) {
    std::ostringstream o;
    o << "{\"status\":\"" << json_escape(r.status) << "\""
      << ",\"sector\":\"" << json_escape(r.sector) << "\""
      << ",\"pin\":\"" << json_escape(r.pin) << "\""
      << ",\"stale\":" << r.stale
      << ",\"timestamp\":\"" << json_escape(r.timestamp) << "\"}\n";
    return o.str();
}

std::string query_skills_receipt_json(const QuerySkillsReceiptOut& r) {
    std::ostringstream o;
    o << "{\"status\":\"" << json_escape(r.status) << "\",\"count\":" << r.count << ",\"skills\":[";
    for (size_t i = 0; i < r.skills.size(); ++i) {
        if (i) o << ",";
        o << "{\"name\":\"" << json_escape(r.skills[i].name) << "\""
          << ",\"content\":\"" << json_escape(r.skills[i].content) << "\""
          << ",\"origin_node_id\":\"" << json_escape(r.skills[i].origin_node_id) << "\""
          << ",\"origin_hash\":\"" << json_escape(r.skills[i].origin_hash) << "\"";
        if (!r.skills[i].verification_profile.empty()) {
            o << ",\"verification_profile\":\"" << json_escape(r.skills[i].verification_profile) << "\"";
        }
        o << "}";
    }
    o << "],\"timestamp\":\"" << json_escape(r.timestamp) << "\"}\n";
    return o.str();
}

#if !defined(GODBRAIN_HAVE_MONGOC)

bool store_available() { return false; }
struct StoreHandle {};
bool store_shelf(StoreHandle*, const ShelfRequest&, std::string*, std::string* err) {
    if (err) *err = "mongo-c-driver not linked";
    return false;
}
bool store_dependency(StoreHandle*, const DependencyRequest&, std::string*, std::string* err) {
    if (err) *err = "mongo-c-driver not linked";
    return false;
}
bool store_evidence(StoreHandle*, const EvidenceRequest&, std::string*, std::string* err) {
    if (err) *err = "mongo-c-driver not linked";
    return false;
}
StoreHandle* store_open(std::string* err) {
    if (err) *err = "mongo-c-driver not linked (install C:\\Tools\\mongo-c-driver)";
    return nullptr;
}
void store_close(StoreHandle*) {}
bool store_ingest(StoreHandle*, const DistillationPayload&, StoreReceipt*, std::string* err) {
    if (err) *err = "mongo-c-driver not linked";
    return false;
}
bool store_set_status(StoreHandle*, const StatusJudgment&, JudgmentReceiptOut*, std::string* err) {
    if (err) *err = "mongo-c-driver not linked";
    return false;
}
bool store_stale_pins(StoreHandle*, const StalePinsRequest&, StalePinsReceiptOut*, std::string* err) {
    if (err) *err = "mongo-c-driver not linked";
    return false;
}
bool store_rebuild(StoreHandle*, std::string*, std::string* err) {
    if (err) *err = "mongo-c-driver not linked";
    return false;
}
bool store_record_skill_run(StoreHandle*, const RecordSkillRunRequest&, SkillRunReceiptOut*, std::string* err) {
    if (err) *err = "mongo-c-driver not linked";
    return false;
}
bool store_promote_skill(StoreHandle*, const PromoteSkillRequest&, PromoteSkillReceiptOut*, std::string* err) {
    if (err) *err = "mongo-c-driver not linked";
    return false;
}
bool store_query_skills(StoreHandle*, const QuerySkillsRequest&, QuerySkillsReceiptOut*, std::string* err) {
    if (err) *err = "mongo-c-driver not linked";
    return false;
}

bool store_query_skills(
    _mongoc_client_t*, const std::string&, const QuerySkillsRequest&, QuerySkillsReceiptOut*, std::string* err) {
    if (err) *err = "mongo-c-driver not linked";
    return false;
}
int run_bson_text_self_test() { return 0; }
int run_projected_text_self_test() { return 0; }
int run_rag_text_self_test() { return 0; }

#else

struct StoreHandle {
    mongoc_client_t* client = nullptr;
    mongoc_database_t* db = nullptr;
    std::string db_name;
};

bool store_shelf(StoreHandle* h, const ShelfRequest& request,
                 std::string* output, std::string* error) {
    if (!h) {
        if (error) *error = "memory store is not open";
        return false;
    }
    return shelf_command(h->client, h->db_name, request, output, error);
}

bool store_dependency(StoreHandle* h, const DependencyRequest& request,
                      std::string* output, std::string* error) {
    if (!h) {
        if (error) *error = "memory store is not open";
        return false;
    }
    return dependency_command(h->client, h->db_name, request, output, error);
}

bool store_evidence(StoreHandle* h, const EvidenceRequest& request,
                    std::string* output, std::string* error) {
    return h && evidence_command(h->client, h->db_name, request, output, error);
}

bool store_available() { return true; }

static void mongoc_once() {
    static bool inited = false;
    if (!inited) {
        mongoc_init();
        inited = true;
    }
}

static mongoc_collection_t* coll(StoreHandle* h, const char* name) {
    return mongoc_client_get_collection(h->client, h->db_name.c_str(), name);
}

static bool bson_ok(bool ok, const bson_error_t& error, std::string* err, const char* what) {
    if (ok) return true;
    if (err) *err = std::string(what) + ": " + error.message;
    return false;
}

static std::string trim_store(std::string s);

static bool append_text(bson_t* doc, const char* key, const std::string& value) {
    if (value.size() > static_cast<size_t>(INT_MAX)) return false;
    return bson_append_utf8(doc, key, -1, value.data(), static_cast<int>(value.size()));
}

static bool iter_utf8(const bson_t* doc, const char* key, std::string* out) {
    bson_iter_t it;
    if (!bson_iter_init_find(&it, doc, key) || !BSON_ITER_HOLDS_UTF8(&it)) return false;
    uint32_t len = 0;
    const char* s = bson_iter_utf8(&it, &len);
    if (s == nullptr) return false;
    out->assign(s, s + len);
    return true;
}

static void append_node_lookup(bson_t* query, const std::string& raw) {
    const std::string id = trim_store(raw);
    if (looks_like_object_id(id)) {
        bson_oid_t oid;
        bson_oid_init_from_string(&oid, id.c_str());
        BSON_APPEND_OID(query, "_id", &oid);
        return;
    }
    append_text(query, "stable_id", id);
}

static int64_t reply_matched(const bson_t* reply) {
    bson_iter_t it;
    if (bson_iter_init_find(&it, reply, "matchedCount")) return bson_iter_as_int64(&it);
    return 0;
}

static bool create_unique_index(
    StoreHandle* h,
    const char* name,
    bson_t* keys,
    bson_t* opt,
    std::string* err,
    const char* what) {
    mongoc_collection_t* c = coll(h, name);
    mongoc_index_model_t* models[1] = {mongoc_index_model_new(keys, opt)};
    bson_error_t error{};
    bool ok = mongoc_collection_create_indexes_with_opts(c, models, 1, nullptr, nullptr, &error);
    mongoc_index_model_destroy(models[0]);
    mongoc_collection_destroy(c);
    if (!ok && error.code != 85 && error.code != 86) {
        return bson_ok(false, error, err, what);
    }
    return true;
}

StoreHandle* store_open(std::string* err) {
    const char* uri = std::getenv("MONGODB_URI");
    if (uri == nullptr || uri[0] == '\0') {
        if (err) *err = "MONGODB_URI environment variable is not set";
        return nullptr;
    }
    const char* dbn = std::getenv("MONGODB_DB_NAME");
    if (dbn == nullptr || dbn[0] == '\0') dbn = "godbrain";

    mongoc_once();
    auto* h = new StoreHandle();
    h->db_name = dbn;
    bson_error_t error{};
    mongoc_uri_t* parsed = mongoc_uri_new_with_error(uri, &error);
    if (parsed == nullptr) {
        if (err) *err = std::string("Failed to parse MONGODB_URI: ") + error.message;
        delete h;
        return nullptr;
    }
    h->client = mongoc_client_new_from_uri(parsed);
    mongoc_uri_destroy(parsed);
    if (h->client == nullptr) {
        if (err) *err = "Failed to connect to MongoDB";
        delete h;
        return nullptr;
    }
    mongoc_client_set_appname(h->client, "godbrain-cpp-memory-store");
    h->db = mongoc_client_get_database(h->client, h->db_name.c_str());
    bson_t ping = BSON_INITIALIZER;
    BSON_APPEND_INT32(&ping, "ping", 1);
    bson_t reply = BSON_INITIALIZER;
    bool ok = mongoc_client_command_simple(h->client, "admin", &ping, nullptr, &reply, &error);
    bson_destroy(&ping);
    bson_destroy(&reply);
    if (!ok) {
        if (err) *err = std::string("Failed to ping MongoDB: ") + error.message;
        store_close(h);
        return nullptr;
    }
    EmbeddingRuntime runtime;
    if (!embedding_runtime_from_env(&runtime, err)) {
        store_close(h);
        return nullptr;
    }
    return h;
}

void store_close(StoreHandle* h) {
    if (h == nullptr) return;
    if (h->db) mongoc_database_destroy(h->db);
    if (h->client) mongoc_client_destroy(h->client);
    delete h;
}

static bool ensure_indexes(StoreHandle* h, std::string* err) {
    {
        bson_t keys = BSON_INITIALIZER;
        BSON_APPEND_INT32(&keys, "source_hash", 1);
        bson_t* opt = BCON_NEW("unique", BCON_BOOL(true));
        bool ok = create_unique_index(h, "sources", &keys, opt, err, "sources index");
        bson_destroy(opt);
        bson_destroy(&keys);
        if (!ok) return false;
    }
    {
        bson_t keys = BSON_INITIALIZER;
        BSON_APPEND_INT32(&keys, "source_hash", 1);
        BSON_APPEND_INT32(&keys, "external_source_id", 1);
        BSON_APPEND_INT32(&keys, "extractor_id", 1);
        BSON_APPEND_INT32(&keys, "extractor_version", 1);
        BSON_APPEND_INT32(&keys, "schema_version", 1);
        BSON_APPEND_INT32(&keys, "document.file_sha256", 1);
        bson_t* opt = BCON_NEW("unique", BCON_BOOL(true), "name", "source_observation_file_identity");
        bool ok = create_unique_index(h, "source_observations", &keys, opt, err, "source_observations index");
        bson_destroy(opt);
        bson_destroy(&keys);
        if (!ok) return false;
    }
    {
        bson_t keys = BSON_INITIALIZER;
        BSON_APPEND_INT32(&keys, "stable_id", 1);
        BSON_APPEND_INT32(&keys, "version", 1);
        bson_t* opt = BCON_NEW("unique", BCON_BOOL(true));
        bool ok = create_unique_index(h, "knowledge_nodes", &keys, opt, err, "knowledge_nodes index");
        bson_destroy(opt);
        bson_destroy(&keys);
        if (!ok) return false;
    }
    {
        bson_t keys = BSON_INITIALIZER;
        BSON_APPEND_INT32(&keys, "run_id", 1);
        BSON_APPEND_INT32(&keys, "node_id", 1);
        bson_t* opt = BCON_NEW("unique", BCON_BOOL(true));
        bool ok = create_unique_index(h, "run_node_links", &keys, opt, err, "run_node_links index");
        bson_destroy(opt);
        bson_destroy(&keys);
        if (!ok) return false;
    }
    {
        bson_t keys = BSON_INITIALIZER;
        BSON_APPEND_INT32(&keys, "source_hash", 1);
        BSON_APPEND_INT32(&keys, "extractor_id", 1);
        BSON_APPEND_INT32(&keys, "extractor_version", 1);
        BSON_APPEND_INT32(&keys, "schema_version", 1);
        bson_t* opt = BCON_NEW(
            "unique", BCON_BOOL(true),
            "partialFilterExpression", "{", "active", BCON_BOOL(true), "}");
        bool ok = create_unique_index(h, "ingestion_runs", &keys, opt, err, "ingestion_runs index");
        bson_destroy(opt);
        bson_destroy(&keys);
        if (!ok) return false;
    }
    {
        bson_t keys = BSON_INITIALIZER;
        BSON_APPEND_INT32(&keys, "name", 1);
        bson_t* opt = BCON_NEW("unique", BCON_BOOL(true), "name", "skills_name");
        bool ok = create_unique_index(h, "skills", &keys, opt, err, "skills index");
        bson_destroy(opt);
        bson_destroy(&keys);
        if (!ok) return false;
    }
    {
        bson_t keys = BSON_INITIALIZER;
        BSON_APPEND_INT32(&keys, "origin_node_id", 1);
        BSON_APPEND_INT32(&keys, "skill_name", 1);
        BSON_APPEND_INT32(&keys, "created_at", -1);
        BSON_APPEND_INT32(&keys, "_id", -1);
        bson_t* opt = BCON_NEW("name", "skill_runs_origin_name_created");
        bool ok = create_unique_index(h, "skill_verification_runs", &keys, opt, err, "skill_verification_runs index");
        bson_destroy(opt);
        bson_destroy(&keys);
        if (!ok) return false;
    }
    {
        bson_t keys = BSON_INITIALIZER;
        BSON_APPEND_INT32(&keys, "source_hash", 1);
        BSON_APPEND_INT32(&keys, "extractor_id", 1);
        BSON_APPEND_INT32(&keys, "extractor_version", 1);
        BSON_APPEND_INT32(&keys, "schema_version", 1);
        BSON_APPEND_INT32(&keys, "chunk_index", 1);
        bson_t* opt = BCON_NEW("unique", BCON_BOOL(true), "name", "source_chunk_extractor_identity");
        bool ok = create_unique_index(h, "chunks", &keys, opt, err, "chunks index");
        bson_destroy(opt);
        bson_destroy(&keys);
        if (!ok) return false;
    }
    return true;
}

static bool transition_run(
    StoreHandle* h,
    const std::string& run_id,
    const std::string& from,
    const std::string& to,
    const std::string& lease,
    const char* error_msg,
    std::string* err) {
    if (!allowed_run_transition(from, to)) {
        if (err) *err = "invalid ingestion run state transition";
        return false;
    }
    mongoc_collection_t* c = coll(h, "ingestion_runs");
    bson_t query = BSON_INITIALIZER;
    BSON_APPEND_UTF8(&query, "run_id", run_id.c_str());
    BSON_APPEND_UTF8(&query, "status", from.c_str());
    BSON_APPEND_UTF8(&query, "lease_token", lease.c_str());
    bson_t set = BSON_INITIALIZER;
    BSON_APPEND_UTF8(&set, "status", to.c_str());
    BSON_APPEND_DATE_TIME(&set, "updated_at", utc_millis());
    if (to == kRunFailed) {
        BSON_APPEND_BOOL(&set, "active", false);
    }
    if (error_msg != nullptr) {
        BSON_APPEND_UTF8(&set, "error_msg", error_msg);
    }
    bson_t update = BSON_INITIALIZER;
    BSON_APPEND_DOCUMENT(&update, "$set", &set);
    bson_t reply = BSON_INITIALIZER;
    bson_error_t error{};
    bool ok = mongoc_collection_update_one(c, &query, &update, nullptr, &reply, &error);
    const int64_t matched = reply_matched(&reply);
    bson_destroy(&query);
    bson_destroy(&set);
    bson_destroy(&update);
    bson_destroy(&reply);
    mongoc_collection_destroy(c);
    if (!ok) return bson_ok(false, error, err, "transition");
    if (matched != 1) {
        if (err) *err = "ingestion run is not in the expected state";
        return false;
    }
    return true;
}

static void fail_created_run(
    StoreHandle* h, const std::string& run_id, const std::string& lease, const char* msg) {
    std::string ignored;
    transition_run(h, run_id, kRunStaging, kRunFailed, lease, msg, &ignored);
}

static bool find_run_doc(
    StoreHandle* h, const bson_t* filter, bson_t** out, std::string* err) {
    mongoc_collection_t* runs = coll(h, "ingestion_runs");
    mongoc_cursor_t* cur = mongoc_collection_find_with_opts(runs, filter, nullptr, nullptr);
    const bson_t* found = nullptr;
    bool ok = mongoc_cursor_next(cur, &found);
    bson_error_t error{};
    if (mongoc_cursor_error(cur, &error)) {
        mongoc_cursor_destroy(cur);
        mongoc_collection_destroy(runs);
        return bson_ok(false, error, err, "find run");
    }
    if (!ok || found == nullptr) {
        mongoc_cursor_destroy(cur);
        mongoc_collection_destroy(runs);
        if (err) *err = "ingestion run not found after upsert";
        return false;
    }
    *out = bson_copy(found);
    mongoc_cursor_destroy(cur);
    mongoc_collection_destroy(runs);
    return true;
}

bool store_ingest(
    StoreHandle* h, const DistillationPayload& payload, StoreReceipt* receipt, std::string* err) {
    if (h == nullptr || receipt == nullptr) {
        if (err) *err = "store not open";
        return false;
    }
    if (!ensure_indexes(h, err)) return false;

    const std::string extractor =
        payload.extractor_id.empty() ? kDefaultExtractorID : payload.extractor_id;
    const std::string& source_hash = payload.provenance.source_hash;
    const int64_t now = utc_millis();

    mongoc_collection_t* runs = coll(h, "ingestion_runs");
    {
        bson_t q = BSON_INITIALIZER;
        BSON_APPEND_UTF8(&q, "source_hash", source_hash.c_str());
        BSON_APPEND_BOOL(&q, "active", true);
        bson_t in_arr = BSON_INITIALIZER;
        BSON_APPEND_UTF8(&in_arr, "0", kRunStaging);
        BSON_APPEND_UTF8(&in_arr, "1", kRunValidated);
        bson_t status_in = BSON_INITIALIZER;
        BSON_APPEND_ARRAY(&status_in, "$in", &in_arr);
        BSON_APPEND_DOCUMENT(&q, "status", &status_in);
        bson_t lt = BSON_INITIALIZER;
        BSON_APPEND_DATE_TIME(&lt, "$lt", now - 5 * 60 * 1000);
        BSON_APPEND_DOCUMENT(&q, "updated_at", &lt);
        bson_t set = BSON_INITIALIZER;
        BSON_APPEND_UTF8(&set, "status", kRunFailed);
        BSON_APPEND_BOOL(&set, "active", false);
        BSON_APPEND_UTF8(&set, "error_msg", "lease_timeout");
        BSON_APPEND_UTF8(&set, "lease_token", "");
        BSON_APPEND_DATE_TIME(&set, "updated_at", now);
        bson_t upd = BSON_INITIALIZER;
        BSON_APPEND_DOCUMENT(&upd, "$set", &set);
        bson_error_t error{};
        bool ok = mongoc_collection_update_many(runs, &q, &upd, nullptr, nullptr, &error);
        bson_destroy(&q);
        bson_destroy(&status_in);
        bson_destroy(&in_arr);
        bson_destroy(&lt);
        bson_destroy(&set);
        bson_destroy(&upd);
        if (!ok) {
            mongoc_collection_destroy(runs);
            return bson_ok(false, error, err, "expire leases");
        }
    }

    std::string retry_of;
    {
        bson_t fq = BSON_INITIALIZER;
        BSON_APPEND_UTF8(&fq, "source_hash", source_hash.c_str());
        BSON_APPEND_UTF8(&fq, "extractor_id", extractor.c_str());
        BSON_APPEND_UTF8(&fq, "extractor_version", payload.extractor_version.c_str());
        BSON_APPEND_UTF8(&fq, "schema_version", payload.schema_version.c_str());
        BSON_APPEND_UTF8(&fq, "status", kRunFailed);
        bson_t* opts = BCON_NEW("sort", "{", "created_at", BCON_INT32(-1), "}");
        mongoc_cursor_t* cur = mongoc_collection_find_with_opts(runs, &fq, opts, nullptr);
        const bson_t* found = nullptr;
        if (mongoc_cursor_next(cur, &found)) {
            iter_utf8(found, "run_id", &retry_of);
        }
        mongoc_cursor_destroy(cur);
        bson_destroy(opts);
        bson_destroy(&fq);
    }

    const std::string new_run_id = new_uuid();
    const std::string lease = new_uuid();
    bson_t filter = BSON_INITIALIZER;
    BSON_APPEND_UTF8(&filter, "source_hash", source_hash.c_str());
    BSON_APPEND_UTF8(&filter, "extractor_id", extractor.c_str());
    BSON_APPEND_UTF8(&filter, "extractor_version", payload.extractor_version.c_str());
    BSON_APPEND_UTF8(&filter, "schema_version", payload.schema_version.c_str());
    BSON_APPEND_BOOL(&filter, "active", true);
    bson_t ne = BSON_INITIALIZER;
    BSON_APPEND_UTF8(&ne, "$ne", kRunFailed);
    BSON_APPEND_DOCUMENT(&filter, "status", &ne);

    bson_t set_on = BSON_INITIALIZER;
    BSON_APPEND_UTF8(&set_on, "run_id", new_run_id.c_str());
    BSON_APPEND_UTF8(&set_on, "status", kRunStaging);
    BSON_APPEND_BOOL(&set_on, "active", true);
    BSON_APPEND_UTF8(&set_on, "lease_token", lease.c_str());
    BSON_APPEND_UTF8(&set_on, "source_hash", source_hash.c_str());
    BSON_APPEND_UTF8(&set_on, "extractor_id", extractor.c_str());
    BSON_APPEND_UTF8(&set_on, "extractor_version", payload.extractor_version.c_str());
    BSON_APPEND_UTF8(&set_on, "schema_version", payload.schema_version.c_str());
    BSON_APPEND_UTF8(&set_on, "external_source_id", payload.provenance.source_id.c_str());
    BSON_APPEND_DATE_TIME(&set_on, "created_at", now);
    BSON_APPEND_DATE_TIME(&set_on, "updated_at", now);
    if (!retry_of.empty()) {
        BSON_APPEND_UTF8(&set_on, "retry_of", retry_of.c_str());
    }
    bson_t doc_meta = BSON_INITIALIZER;
    if (payload.has_document) {
        BSON_APPEND_UTF8(&doc_meta, "source_label", payload.document.source_label.c_str());
        BSON_APPEND_UTF8(&doc_meta, "display_name", payload.document.display_name.c_str());
        BSON_APPEND_UTF8(&doc_meta, "file_sha256", payload.document.file_sha256.c_str());
        BSON_APPEND_UTF8(&doc_meta, "content_sha256", payload.document.content_sha256.c_str());
        BSON_APPEND_UTF8(&doc_meta, "extraction_method", payload.document.extraction_method.c_str());
        bson_t langs = BSON_INITIALIZER;
        for (size_t i = 0; i < payload.document.languages.size(); ++i) {
            char idx[16];
            std::snprintf(idx, sizeof idx, "%zu", i);
            BSON_APPEND_UTF8(&langs, idx, payload.document.languages[i].c_str());
        }
        BSON_APPEND_ARRAY(&doc_meta, "languages", &langs);
        bson_destroy(&langs);
        BSON_APPEND_UTF8(&doc_meta, "backend", payload.document.backend.c_str());
        BSON_APPEND_UTF8(&doc_meta, "backend_version", payload.document.backend_version.c_str());
        BSON_APPEND_INT32(&doc_meta, "chunk_count", payload.document.chunk_count);
        if (payload.document.has_ocr_confidence) {
            BSON_APPEND_DOUBLE(&doc_meta, "ocr_confidence", payload.document.ocr_confidence);
        }
        BSON_APPEND_DOCUMENT(&set_on, "document", &doc_meta);
    }
    bson_t update = BSON_INITIALIZER;
    BSON_APPEND_DOCUMENT(&update, "$setOnInsert", &set_on);

    mongoc_find_and_modify_opts_t* fm = mongoc_find_and_modify_opts_new();
    mongoc_find_and_modify_opts_set_update(fm, &update);
    mongoc_find_and_modify_opts_set_flags(
        fm,
        static_cast<mongoc_find_and_modify_flags_t>(
            MONGOC_FIND_AND_MODIFY_UPSERT | MONGOC_FIND_AND_MODIFY_RETURN_NEW));
    bson_t reply = BSON_INITIALIZER;
    bson_error_t error{};
    bool ok = mongoc_collection_find_and_modify_with_opts(runs, &filter, fm, &reply, &error);
    mongoc_find_and_modify_opts_destroy(fm);
    bson_destroy(&doc_meta);
    bson_destroy(&set_on);
    bson_destroy(&update);
    bson_t* run_doc = nullptr;
    if (!ok && error.code == 11000) {
        bson_destroy(&reply);
        ok = find_run_doc(h, &filter, &run_doc, err);
    } else if (!ok) {
        bson_destroy(&filter);
        bson_destroy(&ne);
        bson_destroy(&reply);
        mongoc_collection_destroy(runs);
        return bson_ok(false, error, err, "StartIngestion");
    } else {
        bson_iter_t it;
        if (bson_iter_init_find(&it, &reply, "value") && BSON_ITER_HOLDS_DOCUMENT(&it)) {
            uint32_t len = 0;
            const uint8_t* data = nullptr;
            bson_iter_document(&it, &len, &data);
            run_doc = bson_new_from_data(data, len);
        }
        bson_destroy(&reply);
    }
    bson_destroy(&filter);
    bson_destroy(&ne);
    mongoc_collection_destroy(runs);
    if (run_doc == nullptr) {
        if (err && err->empty()) *err = "StartIngestion returned no run";
        return false;
    }

    std::string run_id, record_id, run_status, run_lease;
    iter_utf8(run_doc, "run_id", &run_id);
    iter_utf8(run_doc, "status", &run_status);
    iter_utf8(run_doc, "lease_token", &run_lease);
    bson_iter_t idit;
    if (bson_iter_init_find(&idit, run_doc, "_id") && BSON_ITER_HOLDS_OID(&idit)) {
        char oid[25];
        bson_oid_to_string(bson_iter_oid(&idit), oid);
        record_id = oid;
    }
    bson_destroy(run_doc);

    const bool created = (run_id == new_run_id);
    if (!created && (run_status == kRunStaging || run_status == kRunValidated)) {
        if (err) *err = "Concurrent ingestion detected";
        return false;
    }

    {
        mongoc_collection_t* obs = coll(h, "source_observations");
        bson_t oq = BSON_INITIALIZER;
        BSON_APPEND_UTF8(&oq, "source_hash", source_hash.c_str());
        BSON_APPEND_UTF8(&oq, "external_source_id", payload.provenance.source_id.c_str());
        BSON_APPEND_UTF8(&oq, "extractor_id", extractor.c_str());
        BSON_APPEND_UTF8(&oq, "extractor_version", payload.extractor_version.c_str());
        BSON_APPEND_UTF8(&oq, "schema_version", payload.schema_version.c_str());
        if (payload.has_document) {
            BSON_APPEND_UTF8(&oq, "document.file_sha256", payload.document.file_sha256.c_str());
        }
        bson_t oset = BSON_INITIALIZER;
        BSON_APPEND_UTF8(&oset, "source_hash", source_hash.c_str());
        BSON_APPEND_UTF8(&oset, "external_source_id", payload.provenance.source_id.c_str());
        BSON_APPEND_UTF8(&oset, "extractor_id", extractor.c_str());
        BSON_APPEND_UTF8(&oset, "extractor_version", payload.extractor_version.c_str());
        BSON_APPEND_UTF8(&oset, "schema_version", payload.schema_version.c_str());
        BSON_APPEND_UTF8(&oset, "run_id", run_id.c_str());
        BSON_APPEND_DATE_TIME(&oset, "created_at", now);
        bson_t obs_doc = BSON_INITIALIZER;
        if (payload.has_document) {
            BSON_APPEND_UTF8(&obs_doc, "source_label", payload.document.source_label.c_str());
            BSON_APPEND_UTF8(&obs_doc, "display_name", payload.document.display_name.c_str());
            BSON_APPEND_UTF8(&obs_doc, "file_sha256", payload.document.file_sha256.c_str());
            BSON_APPEND_UTF8(&obs_doc, "content_sha256", payload.document.content_sha256.c_str());
            BSON_APPEND_UTF8(&obs_doc, "extraction_method", payload.document.extraction_method.c_str());
            bson_t langs = BSON_INITIALIZER;
            for (size_t i = 0; i < payload.document.languages.size(); ++i) {
                char idx[16];
                std::snprintf(idx, sizeof idx, "%zu", i);
                BSON_APPEND_UTF8(&langs, idx, payload.document.languages[i].c_str());
            }
            BSON_APPEND_ARRAY(&obs_doc, "languages", &langs);
            bson_destroy(&langs);
            BSON_APPEND_UTF8(&obs_doc, "backend", payload.document.backend.c_str());
            BSON_APPEND_UTF8(&obs_doc, "backend_version", payload.document.backend_version.c_str());
            BSON_APPEND_INT32(&obs_doc, "chunk_count", payload.document.chunk_count);
            if (payload.document.has_ocr_confidence) {
                BSON_APPEND_DOUBLE(&obs_doc, "ocr_confidence", payload.document.ocr_confidence);
            }
            BSON_APPEND_DOCUMENT(&oset, "document", &obs_doc);
        }
        bson_t oupd = BSON_INITIALIZER;
        BSON_APPEND_DOCUMENT(&oupd, "$setOnInsert", &oset);
        bson_t oopts = BSON_INITIALIZER;
        BSON_APPEND_BOOL(&oopts, "upsert", true);
        ok = mongoc_collection_update_one(obs, &oq, &oupd, &oopts, nullptr, &error);
        bson_destroy(&oq);
        bson_destroy(&obs_doc);
        bson_destroy(&oset);
        bson_destroy(&oupd);
        bson_destroy(&oopts);
        mongoc_collection_destroy(obs);
        if (!ok && error.code != 11000) {
            if (created) fail_created_run(h, run_id, lease, "observation_failed");
            return bson_ok(false, error, err, "source observation");
        }
    }

    const std::string used_lease = created ? lease : std::string();
    int inserts = 0;
    std::string status = "committed";
    struct StagedClaimInfo {
        std::string node_id;
        std::string sector;
        std::string content;
    };
    std::vector<StagedClaimInfo> staged_claims;

    if (!created && run_status == kRunCommitted) {
        status = "idempotent_noop";
    } else if (created || run_status == kRunStaging) {
        mongoc_collection_t* sources = coll(h, "sources");
        bson_t src_q = BSON_INITIALIZER;
        BSON_APPEND_UTF8(&src_q, "source_hash", source_hash.c_str());
        bson_t src_set = BSON_INITIALIZER;
        BSON_APPEND_UTF8(&src_set, "source_hash", source_hash.c_str());
        BSON_APPEND_UTF8(&src_set, "source_type", payload.provenance.source_type.c_str());
        BSON_APPEND_UTF8(&src_set, "language", payload.provenance.language.c_str());
        append_text(&src_set, "content", payload.raw_transcript);
        BSON_APPEND_DATE_TIME(&src_set, "created_at", now);
        bson_t src_upd = BSON_INITIALIZER;
        BSON_APPEND_DOCUMENT(&src_upd, "$setOnInsert", &src_set);
        bson_t src_opts = BSON_INITIALIZER;
        BSON_APPEND_BOOL(&src_opts, "upsert", true);
        ok = mongoc_collection_update_one(sources, &src_q, &src_upd, &src_opts, nullptr, &error);
        bson_destroy(&src_q);
        bson_destroy(&src_set);
        bson_destroy(&src_upd);
        bson_destroy(&src_opts);
        if (!ok) {
            mongoc_collection_destroy(sources);
            fail_created_run(h, run_id, used_lease, "stage source");
            return bson_ok(false, error, err, "stage source");
        }
        bson_oid_t source_oid;
        bool have_source_oid = false;
        bson_t src_fq = BSON_INITIALIZER;
        BSON_APPEND_UTF8(&src_fq, "source_hash", source_hash.c_str());
        mongoc_cursor_t* scur = mongoc_collection_find_with_opts(sources, &src_fq, nullptr, nullptr);
        const bson_t* src_found = nullptr;
        if (mongoc_cursor_next(scur, &src_found)) {
            bson_iter_t sit;
            if (bson_iter_init_find(&sit, src_found, "_id") && BSON_ITER_HOLDS_OID(&sit)) {
                source_oid = *bson_iter_oid(&sit);
                have_source_oid = true;
            }
        }
        mongoc_cursor_destroy(scur);
        bson_destroy(&src_fq);
        mongoc_collection_destroy(sources);
        if (!have_source_oid) {
            fail_created_run(h, run_id, used_lease, "resolve source");
            if (err) *err = "failed to resolve immutable source";
            return false;
        }
        if (!payload.chunks.empty()) {
            mongoc_collection_t* chunks = coll(h, "chunks");
            for (const SourceChunk& ch : payload.chunks) {
                bson_t fq = BSON_INITIALIZER;
                BSON_APPEND_UTF8(&fq, "source_hash", source_hash.c_str());
                BSON_APPEND_UTF8(&fq, "extractor_id", extractor.c_str());
                BSON_APPEND_UTF8(&fq, "extractor_version", payload.extractor_version.c_str());
                BSON_APPEND_UTF8(&fq, "schema_version", payload.schema_version.c_str());
                BSON_APPEND_INT32(&fq, "chunk_index", ch.index);
                bson_t setc = BSON_INITIALIZER;
                BSON_APPEND_UTF8(&setc, "source_hash", source_hash.c_str());
                BSON_APPEND_UTF8(&setc, "extractor_id", extractor.c_str());
                BSON_APPEND_UTF8(&setc, "extractor_version", payload.extractor_version.c_str());
                BSON_APPEND_UTF8(&setc, "schema_version", payload.schema_version.c_str());
                BSON_APPEND_INT32(&setc, "chunk_index", ch.index);
                BSON_APPEND_INT32(&setc, "start_byte", ch.start_byte);
                BSON_APPEND_INT32(&setc, "end_byte", ch.end_byte);
                append_text(&setc, "text", ch.text);
                BSON_APPEND_INT32(&setc, "chunk_count", ch.count);
                if (ch.has_confidence) BSON_APPEND_DOUBLE(&setc, "confidence", ch.confidence);
                bson_t cupd = BSON_INITIALIZER;
                BSON_APPEND_DOCUMENT(&cupd, "$setOnInsert", &setc);
                bson_t copts = BSON_INITIALIZER;
                BSON_APPEND_BOOL(&copts, "upsert", true);
                bool cok = mongoc_collection_update_one(chunks, &fq, &cupd, &copts, nullptr, &error);
                bson_destroy(&fq);
                bson_destroy(&setc);
                bson_destroy(&cupd);
                bson_destroy(&copts);
                if (!cok && error.code != 11000) {
                    mongoc_collection_destroy(chunks);
                    fail_created_run(h, run_id, used_lease, "stage chunks");
                    return bson_ok(false, error, err, "stage source chunks");
                }
                bson_t rq = BSON_INITIALIZER;
                BSON_APPEND_UTF8(&rq, "source_hash", source_hash.c_str());
                BSON_APPEND_UTF8(&rq, "extractor_id", extractor.c_str());
                BSON_APPEND_UTF8(&rq, "extractor_version", payload.extractor_version.c_str());
                BSON_APPEND_UTF8(&rq, "schema_version", payload.schema_version.c_str());
                BSON_APPEND_INT32(&rq, "chunk_index", ch.index);
                mongoc_cursor_t* ccur = mongoc_collection_find_with_opts(chunks, &rq, nullptr, nullptr);
                const bson_t* stored = nullptr;
                bool got = mongoc_cursor_next(ccur, &stored);
                std::string stored_text;
                int stored_start = -1, stored_end = -1, stored_count = -1;
                if (got) {
                    iter_utf8(stored, "text", &stored_text);
                    bson_iter_t cit;
                    if (bson_iter_init_find(&cit, stored, "start_byte") && BSON_ITER_HOLDS_INT32(&cit)) {
                        stored_start = bson_iter_int32(&cit);
                    }
                    if (bson_iter_init_find(&cit, stored, "end_byte") && BSON_ITER_HOLDS_INT32(&cit)) {
                        stored_end = bson_iter_int32(&cit);
                    }
                    if (bson_iter_init_find(&cit, stored, "chunk_count") && BSON_ITER_HOLDS_INT32(&cit)) {
                        stored_count = bson_iter_int32(&cit);
                    }
                }
                mongoc_cursor_destroy(ccur);
                bson_destroy(&rq);
                if (!got || stored_text != ch.text || stored_start != ch.start_byte || stored_end != ch.end_byte ||
                    stored_count != ch.count) {
                    mongoc_collection_destroy(chunks);
                    fail_created_run(h, run_id, used_lease, "chunk conflict");
                    if (err) *err = "stored source chunk conflicts with immutable chunk content";
                    return false;
                }
            }
            mongoc_collection_destroy(chunks);
        }

        bson_t run_q = BSON_INITIALIZER;
        BSON_APPEND_UTF8(&run_q, "run_id", run_id.c_str());
        BSON_APPEND_UTF8(&run_q, "status", kRunStaging);
        BSON_APPEND_UTF8(&run_q, "lease_token", used_lease.c_str());
        bson_t run_set = BSON_INITIALIZER;
        if (!payload.provenance.prompt_hash.empty()) {
            BSON_APPEND_UTF8(&run_set, "prompt_hash", payload.provenance.prompt_hash.c_str());
        }
        if (!payload.provenance.model_id.empty()) {
            BSON_APPEND_UTF8(&run_set, "model_id", payload.provenance.model_id.c_str());
        }
        if (!payload.provenance.model_hash.empty()) {
            BSON_APPEND_UTF8(&run_set, "model_hash", payload.provenance.model_hash.c_str());
        }
        BSON_APPEND_DOUBLE(&run_set, "llm_temperature", payload.provenance.llm_temperature);
        BSON_APPEND_OID(&run_set, "source_id", &source_oid);
        BSON_APPEND_UTF8(&run_set, "external_source_id", payload.provenance.source_id.c_str());
        BSON_APPEND_DATE_TIME(&run_set, "updated_at", now);
        bson_t run_upd = BSON_INITIALIZER;
        BSON_APPEND_DOCUMENT(&run_upd, "$set", &run_set);
        bson_t run_reply = BSON_INITIALIZER;
        mongoc_collection_t* runsc = coll(h, "ingestion_runs");
        ok = mongoc_collection_update_one(runsc, &run_q, &run_upd, nullptr, &run_reply, &error);
        const int64_t run_matched = reply_matched(&run_reply);
        bson_destroy(&run_q);
        bson_destroy(&run_set);
        bson_destroy(&run_upd);
        bson_destroy(&run_reply);
        mongoc_collection_destroy(runsc);
        if (!ok || run_matched != 1) {
            fail_created_run(h, run_id, used_lease, "ingestion lease expired before staging");
            if (err) *err = "ingestion lease expired before staging";
            return false;
        }

        mongoc_collection_t* nodes = coll(h, "knowledge_nodes");
        mongoc_collection_t* links = coll(h, "run_node_links");
        std::map<std::string, bson_oid_t> node_oids;
        std::map<std::string, std::vector<std::string>> spans_by_stable;
        auto upsert_node = [&](const std::string& stable, const bson_t* doc) -> bool {
            bson_t q = BSON_INITIALIZER;
            BSON_APPEND_UTF8(&q, "stable_id", stable.c_str());
            BSON_APPEND_UTF8(&q, "version", "v1");
            bson_t upd = BSON_INITIALIZER;
            BSON_APPEND_DOCUMENT(&upd, "$setOnInsert", doc);
            bson_t opts = BSON_INITIALIZER;
            BSON_APPEND_BOOL(&opts, "upsert", true);
            bool wok = mongoc_collection_update_one(nodes, &q, &upd, &opts, nullptr, &error);
            bson_destroy(&q);
            bson_destroy(&upd);
            bson_destroy(&opts);
            if (!wok) return false;
            bson_t fq = BSON_INITIALIZER;
            BSON_APPEND_UTF8(&fq, "stable_id", stable.c_str());
            BSON_APPEND_UTF8(&fq, "version", "v1");
            mongoc_cursor_t* cur = mongoc_collection_find_with_opts(nodes, &fq, nullptr, nullptr);
            const bson_t* found = nullptr;
            if (mongoc_cursor_next(cur, &found)) {
                bson_iter_t nit;
                if (bson_iter_init_find(&nit, found, "_id") && BSON_ITER_HOLDS_OID(&nit)) {
                    node_oids[stable] = *bson_iter_oid(&nit);
                }
            }
            mongoc_cursor_destroy(cur);
            bson_destroy(&fq);
            return true;
        };

        std::map<std::string, Claim> claims_by_stable;
        for (const Claim& claim : payload.claims) {
            std::string span_err;
            if (!validate_evidence_spans(claim.evidence_spans, payload.raw_transcript, &span_err)) {
                mongoc_collection_destroy(nodes);
                mongoc_collection_destroy(links);
                fail_created_run(h, run_id, used_lease, span_err.c_str());
                if (err) *err = span_err;
                return false;
            }
            const std::string stable = claim_stable_id(claim);
            auto it = claims_by_stable.find(stable);
            if (it == claims_by_stable.end()) claims_by_stable[stable] = claim;
            else it->second = merge_claim(it->second, claim);
        }
        for (const auto& kv : claims_by_stable) {
            const Claim& claim = kv.second;
            bson_t doc = BSON_INITIALIZER;
            BSON_APPEND_UTF8(&doc, "stable_id", kv.first.c_str());
            BSON_APPEND_UTF8(&doc, "version", "v1");
            BSON_APPEND_UTF8(&doc, "kind", "claim");
            BSON_APPEND_UTF8(&doc, "sector", claim.type.c_str());
            append_text(&doc, "content", claim.content);
            BSON_APPEND_UTF8(&doc, "schema_version", payload.schema_version.c_str());
            BSON_APPEND_UTF8(&doc, "status", payload.trust_tier.c_str());
            BSON_APPEND_DOUBLE(&doc, "confidence", claim.confidence);
            bson_t spans = BSON_INITIALIZER;
            for (std::size_t i = 0; i < claim.evidence_spans.size(); ++i) {
                char idx[16];
                std::snprintf(idx, sizeof idx, "%zu", i);
                BSON_APPEND_UTF8(&spans, idx, claim.evidence_spans[i].c_str());
            }
            BSON_APPEND_ARRAY(&doc, "evidence_spans", &spans);
            BSON_APPEND_DATE_TIME(&doc, "created_at", now);
            bool uok = upsert_node(kv.first, &doc);
            bson_destroy(&spans);
            bson_destroy(&doc);
            if (!uok) {
                mongoc_collection_destroy(nodes);
                mongoc_collection_destroy(links);
                fail_created_run(h, run_id, used_lease, "stage claim");
                return bson_ok(false, error, err, "stage claim");
            }
            spans_by_stable[kv.first] = claim.evidence_spans;
            auto oid_it = node_oids.find(kv.first);
            if (oid_it != node_oids.end()) {
                char hex[25];
                bson_oid_to_string(&oid_it->second, hex);
                staged_claims.push_back(StagedClaimInfo{hex, claim.type, claim.content});
            }
        }
        for (const std::string& concept_text : payload.core_concepts) {
            const std::string stable = kind_stable_id("concept_", concept_text);
            bson_t doc = BSON_INITIALIZER;
            BSON_APPEND_UTF8(&doc, "stable_id", stable.c_str());
            BSON_APPEND_UTF8(&doc, "version", "v1");
            BSON_APPEND_UTF8(&doc, "kind", "concept");
            BSON_APPEND_UTF8(&doc, "sector", "general");
            append_text(&doc, "content", concept_text);
            BSON_APPEND_UTF8(&doc, "schema_version", payload.schema_version.c_str());
            BSON_APPEND_UTF8(&doc, "status", payload.trust_tier.c_str());
            BSON_APPEND_DOUBLE(&doc, "confidence", 1.0);
            BSON_APPEND_DATE_TIME(&doc, "created_at", now);
            bool uok = upsert_node(stable, &doc);
            bson_destroy(&doc);
            if (!uok) {
                mongoc_collection_destroy(nodes);
                mongoc_collection_destroy(links);
                fail_created_run(h, run_id, used_lease, "stage concept");
                return bson_ok(false, error, err, "stage concept");
            }
        }
        for (const std::string& opsec : payload.opsec_candidates) {
            const std::string stable = kind_stable_id("opsec_", opsec);
            bson_t doc = BSON_INITIALIZER;
            BSON_APPEND_UTF8(&doc, "stable_id", stable.c_str());
            BSON_APPEND_UTF8(&doc, "version", "v1");
            BSON_APPEND_UTF8(&doc, "kind", "opsec_candidate");
            BSON_APPEND_UTF8(&doc, "sector", "security");
            append_text(&doc, "content", opsec);
            BSON_APPEND_UTF8(&doc, "schema_version", payload.schema_version.c_str());
            BSON_APPEND_UTF8(&doc, "status", payload.trust_tier.c_str());
            BSON_APPEND_DOUBLE(&doc, "confidence", 1.0);
            BSON_APPEND_DATE_TIME(&doc, "created_at", now);
            bool uok = upsert_node(stable, &doc);
            bson_destroy(&doc);
            if (!uok) {
                mongoc_collection_destroy(nodes);
                mongoc_collection_destroy(links);
                fail_created_run(h, run_id, used_lease, "stage opsec");
                return bson_ok(false, error, err, "stage opsec");
            }
        }
        for (const SkillExtracted& skill : payload.skills_extracted) {
            const std::string content = skill_procedure_text(skill);
            const std::string stable = skill_stable_id(skill.name, content);
            std::string sector = skill.task_kind.empty() ? "skill" : skill.task_kind;
            bson_t doc = BSON_INITIALIZER;
            BSON_APPEND_UTF8(&doc, "stable_id", stable.c_str());
            BSON_APPEND_UTF8(&doc, "version", "v1");
            BSON_APPEND_UTF8(&doc, "kind", "skill");
            BSON_APPEND_UTF8(&doc, "sector", sector.c_str());
            append_text(&doc, "content", content);
            BSON_APPEND_UTF8(&doc, "skill_name", skill.name.c_str());
            BSON_APPEND_UTF8(&doc, "verification_profile", skill.verification_profile.c_str());
            BSON_APPEND_UTF8(&doc, "framework", skill.framework.c_str());
            bson_t inputs = BSON_INITIALIZER;
            for (std::size_t i = 0; i < skill.required_inputs.size(); ++i) {
                char idx[16];
                std::snprintf(idx, sizeof idx, "%zu", i);
                BSON_APPEND_UTF8(&inputs, idx, skill.required_inputs[i].c_str());
            }
            BSON_APPEND_ARRAY(&doc, "required_inputs", &inputs);
            BSON_APPEND_UTF8(&doc, "schema_version", payload.schema_version.c_str());
            BSON_APPEND_UTF8(&doc, "status", payload.trust_tier.c_str());
            BSON_APPEND_DOUBLE(&doc, "confidence", skill.confidence);
            bson_t spans = BSON_INITIALIZER;
            for (std::size_t i = 0; i < skill.evidence_spans.size(); ++i) {
                char idx[16];
                std::snprintf(idx, sizeof idx, "%zu", i);
                BSON_APPEND_UTF8(&spans, idx, skill.evidence_spans[i].c_str());
            }
            BSON_APPEND_ARRAY(&doc, "evidence_spans", &spans);
            BSON_APPEND_DATE_TIME(&doc, "created_at", now);
            bool uok = upsert_node(stable, &doc);
            bson_destroy(&inputs);
            bson_destroy(&spans);
            bson_destroy(&doc);
            if (!uok) {
                mongoc_collection_destroy(nodes);
                mongoc_collection_destroy(links);
                fail_created_run(h, run_id, used_lease, "stage skill");
                return bson_ok(false, error, err, "stage skill");
            }
            if (!skill.evidence_spans.empty()) spans_by_stable[stable] = skill.evidence_spans;
        }

        for (const auto& kv : node_oids) {
            bson_t lq = BSON_INITIALIZER;
            BSON_APPEND_UTF8(&lq, "run_id", run_id.c_str());
            BSON_APPEND_OID(&lq, "node_id", &kv.second);
            bson_t lset = BSON_INITIALIZER;
            BSON_APPEND_UTF8(&lset, "run_id", run_id.c_str());
            BSON_APPEND_OID(&lset, "node_id", &kv.second);
            BSON_APPEND_UTF8(&lset, "stable_id", kv.first.c_str());
            BSON_APPEND_UTF8(&lset, "node_version", "v1");
            BSON_APPEND_UTF8(&lset, "attempt_token", used_lease.c_str());
            BSON_APPEND_DATE_TIME(&lset, "created_at", now);
            auto spit = spans_by_stable.find(kv.first);
            if (spit != spans_by_stable.end()) {
                bson_t spans = BSON_INITIALIZER;
                for (std::size_t i = 0; i < spit->second.size(); ++i) {
                    char idx[16];
                    std::snprintf(idx, sizeof idx, "%zu", i);
                    BSON_APPEND_UTF8(&spans, idx, spit->second[i].c_str());
                }
                BSON_APPEND_ARRAY(&lset, "evidence_spans", &spans);
                bson_destroy(&spans);
            }
            bson_t lupd = BSON_INITIALIZER;
            BSON_APPEND_DOCUMENT(&lupd, "$setOnInsert", &lset);
            bson_t lopts = BSON_INITIALIZER;
            BSON_APPEND_BOOL(&lopts, "upsert", true);
            ok = mongoc_collection_update_one(links, &lq, &lupd, &lopts, nullptr, &error);
            bson_destroy(&lq);
            bson_destroy(&lset);
            bson_destroy(&lupd);
            bson_destroy(&lopts);
            if (!ok) {
                mongoc_collection_destroy(nodes);
                mongoc_collection_destroy(links);
                fail_created_run(h, run_id, used_lease, "stage link");
                return bson_ok(false, error, err, "stage link");
            }
            ++inserts;
        }
        mongoc_collection_destroy(nodes);
        mongoc_collection_destroy(links);

        if (!transition_run(h, run_id, kRunStaging, kRunValidated, used_lease, nullptr, err)) {
            return false;
        }
        if (!transition_run(h, run_id, kRunValidated, kRunCommitted, used_lease, nullptr, err)) {
            return false;
        }
    }

    if (!project_committed_run(h->client, h->db_name, run_id, err)) {
        if (err) {
            *err = std::string("Committed ingestion RAG projection failed: ") + *err;
        }
        return false;
    }

    // On committed-run retries, recover claim OIDs so contradiction sweep still completes idempotently.
    if (staged_claims.empty() && !payload.claims.empty()) {
        mongoc_collection_t* nodes = coll(h, "knowledge_nodes");
        std::map<std::string, bool> seen_stable;
        for (const Claim& claim : payload.claims) {
            const std::string stable = claim_stable_id(claim);
            if (!seen_stable.insert({stable, true}).second) continue;
            bson_t fq = BSON_INITIALIZER;
            BSON_APPEND_UTF8(&fq, "stable_id", stable.c_str());
            BSON_APPEND_UTF8(&fq, "version", "v1");
            mongoc_cursor_t* cur = mongoc_collection_find_with_opts(nodes, &fq, nullptr, nullptr);
            const bson_t* found = nullptr;
            if (mongoc_cursor_next(cur, &found)) {
                bson_iter_t nit;
                if (bson_iter_init_find(&nit, found, "_id") && BSON_ITER_HOLDS_OID(&nit)) {
                    char hex[25];
                    bson_oid_to_string(bson_iter_oid(&nit), hex);
                    staged_claims.push_back(StagedClaimInfo{hex, claim.type, claim.content});
                }
            }
            bson_error_t rerr{};
            const bool failed = mongoc_cursor_error(cur, &rerr);
            mongoc_cursor_destroy(cur);
            bson_destroy(&fq);
            if (failed) {
                mongoc_collection_destroy(nodes);
                return bson_ok(false, rerr, err, "recover staged claim");
            }
        }
        mongoc_collection_destroy(nodes);
    }

    int total_contradictions = 0;
    for (const auto& sc : staged_claims) {
        int flagged = 0;
        std::string cerr;
        if (!dependency_flag_ingest_contradictions(
                h->client, h->db_name, sc.node_id, sc.sector, sc.content, &flagged, &cerr)) {
            if (err) *err = std::string("Committed ingestion contradiction sweep failed: ") + cerr;
            return false;
        }
        total_contradictions += flagged;
    }

    receipt->run_id = run_id;
    receipt->record_id = record_id;
    receipt->version = payload.extractor_version;
    receipt->schema_version = payload.schema_version;
    receipt->status = status;
    receipt->insert_count = inserts;
    receipt->update_count = 0;
    receipt->contradictions_flagged = total_contradictions;
    receipt->timestamp = utc_now();
    return true;
}

bool store_set_status(
    StoreHandle* h, const StatusJudgment& judgment, JudgmentReceiptOut* receipt, std::string* err) {
    if (h == nullptr || receipt == nullptr) {
        if (err) *err = "store not open";
        return false;
    }
    mongoc_collection_t* nodes = coll(h, "knowledge_nodes");
    bson_t q = BSON_INITIALIZER;
    append_node_lookup(&q, judgment.id);
    mongoc_cursor_t* cur = mongoc_collection_find_with_opts(nodes, &q, nullptr, nullptr);
    const bson_t* found = nullptr;
    if (!mongoc_cursor_next(cur, &found)) {
        mongoc_cursor_destroy(cur);
        bson_destroy(&q);
        mongoc_collection_destroy(nodes);
        if (err) *err = "knowledge node not found";
        return false;
    }
    bson_iter_t it;
    std::string from, stable;
    bson_oid_t node_oid;
    if (bson_iter_init_find(&it, found, "status") && BSON_ITER_HOLDS_UTF8(&it)) {
        from = bson_iter_utf8(&it, nullptr);
    }
    if (bson_iter_init_find(&it, found, "stable_id") && BSON_ITER_HOLDS_UTF8(&it)) {
        stable = bson_iter_utf8(&it, nullptr);
    }
    if (bson_iter_init_find(&it, found, "_id") && BSON_ITER_HOLDS_OID(&it)) {
        node_oid = *bson_iter_oid(&it);
    }
    mongoc_cursor_destroy(cur);
    bson_destroy(&q);
    if (!allowed_status_transition(from, judgment.status)) {
        mongoc_collection_destroy(nodes);
        if (err) *err = "status transition is not allowed";
        return false;
    }
    if (from != judgment.status) {
        bson_t uq = BSON_INITIALIZER;
        BSON_APPEND_OID(&uq, "_id", &node_oid);
        BSON_APPEND_UTF8(&uq, "status", from.c_str());
        bson_t set = BSON_INITIALIZER;
        BSON_APPEND_UTF8(&set, "status", judgment.status.c_str());
        bson_t upd = BSON_INITIALIZER;
        BSON_APPEND_DOCUMENT(&upd, "$set", &set);
        bson_t reply = BSON_INITIALIZER;
        bson_error_t error{};
        bool ok = mongoc_collection_update_one(nodes, &uq, &upd, nullptr, &reply, &error);
        const int64_t matched = reply_matched(&reply);
        bson_destroy(&uq);
        bson_destroy(&set);
        bson_destroy(&upd);
        bson_destroy(&reply);
        if (!ok || matched != 1) {
            mongoc_collection_destroy(nodes);
            if (err) *err = "status transition is not allowed";
            return false;
        }
    }
    mongoc_collection_destroy(nodes);

    mongoc_collection_t* judges = coll(h, "node_judgments");
    bson_t jdoc = BSON_INITIALIZER;
    BSON_APPEND_OID(&jdoc, "node_id", &node_oid);
    BSON_APPEND_UTF8(&jdoc, "stable_id", stable.c_str());
    BSON_APPEND_UTF8(&jdoc, "from", from.c_str());
    BSON_APPEND_UTF8(&jdoc, "to", judgment.status.c_str());
    BSON_APPEND_UTF8(&jdoc, "reasoning", normalize_ws(judgment.reasoning).c_str());
    BSON_APPEND_DATE_TIME(&jdoc, "judged_at", utc_millis());
    bson_error_t error{};
    bool jok = mongoc_collection_insert_one(judges, &jdoc, nullptr, nullptr, &error);
    bson_destroy(&jdoc);
    mongoc_collection_destroy(judges);
    if (!jok) return bson_ok(false, error, err, "node_judgments");
    if (!sync_projected_node_status(h->client, h->db_name, node_oid, judgment.status, err)) {
        if (err) *err = std::string("RAG status sync failed: ") + *err;
        return false;
    }

    char oidhex[25];
    bson_oid_to_string(&node_oid, oidhex);

    int cascaded = 0;
    if (judgment.status == kStatusStale || judgment.status == kStatusRejected) {
        if (!dependency_cascade_stale(
                h->client, h->db_name, oidhex,
                "upstream transitioned to " + judgment.status, &cascaded, err)) {
            return false;
        }
    } else if (judgment.status == kStatusVerified) {
        if (!dependency_apply_supersedes(h->client, h->db_name, oidhex, &cascaded, err)) {
            return false;
        }
    }

    receipt->node_id = oidhex;
    receipt->stable_id = stable;
    receipt->from = from;
    receipt->to = judgment.status;
    receipt->status = (from == judgment.status) ? "idempotent_noop" : "judged";
    receipt->cascaded_stale = cascaded;
    receipt->timestamp = utc_now();
    return true;
}

bool store_stale_pins(
    StoreHandle* h, const StalePinsRequest& request, StalePinsReceiptOut* receipt, std::string* err) {
    if (h == nullptr || receipt == nullptr) {
        if (err) *err = "store not open";
        return false;
    }
    if (!validate_stale_pins(request, err)) return false;
    std::string pin = request.pin;
    while (!pin.empty() && std::isspace(static_cast<unsigned char>(pin.front())) != 0) pin.erase(pin.begin());
    while (!pin.empty() && std::isspace(static_cast<unsigned char>(pin.back())) != 0) pin.pop_back();
    std::string sector = request.sector;
    while (!sector.empty() && std::isspace(static_cast<unsigned char>(sector.front())) != 0) {
        sector.erase(sector.begin());
    }
    while (!sector.empty() && std::isspace(static_cast<unsigned char>(sector.back())) != 0) sector.pop_back();
    bson_t filter = BSON_INITIALIZER;
    BSON_APPEND_UTF8(&filter, "sector", sector.c_str());
    bson_t in_arr = BSON_INITIALIZER;
    BSON_APPEND_UTF8(&in_arr, "0", kStatusVerified);
    BSON_APPEND_UTF8(&in_arr, "1", kStatusStale);
    bson_t in = BSON_INITIALIZER;
    BSON_APPEND_ARRAY(&in, "$in", &in_arr);
    BSON_APPEND_DOCUMENT(&filter, "status", &in);
    BSON_APPEND_REGEX(&filter, "content", "os_pin=", "");
    bson_t opts = BSON_INITIALIZER;
    BSON_APPEND_INT32(&opts, "batchSize", 100);
    bson_t sort = BSON_INITIALIZER;
    BSON_APPEND_INT32(&sort, "_id", 1);
    BSON_APPEND_DOCUMENT(&opts, "sort", &sort);
    bson_destroy(&sort);
    mongoc_collection_t* nodes = coll(h, "knowledge_nodes");
    mongoc_cursor_t* cur = mongoc_collection_find_with_opts(nodes, &filter, &opts, nullptr);
    const bson_t* doc = nullptr;
    int stale = 0;
    while (mongoc_cursor_next(cur, &doc)) {
        std::string content, status;
        iter_utf8(doc, "content", &content);
        iter_utf8(doc, "status", &status);
        if (!has_mismatched_os_pin(content, pin)) continue;
        bson_iter_t it;
        if (!bson_iter_init_find(&it, doc, "_id") || !BSON_ITER_HOLDS_OID(&it)) continue;
        bson_oid_t oid = *bson_iter_oid(&it);
        char hex[25];
        bson_oid_to_string(&oid, hex);
        if (status == kStatusVerified) {
            StatusJudgment j;
            j.command = kJudgmentCommand;
            j.id = hex;
            j.status = kStatusStale;
            j.reasoning = request.reasoning;
            JudgmentReceiptOut jr;
            std::string jerr;
            if (!store_set_status(h, j, &jr, &jerr)) {
                mongoc_cursor_destroy(cur);
                mongoc_collection_destroy(nodes);
                bson_destroy(&filter);
                bson_destroy(&in_arr);
                bson_destroy(&in);
                bson_destroy(&opts);
                if (err) *err = jerr;
                return false;
            }
        } else {
            if (!sync_projected_node_status(h->client, h->db_name, oid, kStatusStale, err)) {
                mongoc_cursor_destroy(cur);
                mongoc_collection_destroy(nodes);
                bson_destroy(&filter);
                bson_destroy(&in_arr);
                bson_destroy(&in);
                bson_destroy(&opts);
                if (err) *err = std::string("RAG status sync failed: ") + *err;
                return false;
            }
            if (!dependency_cascade_stale(
                    h->client, h->db_name, hex, "upstream transitioned to stale", nullptr, err)) {
                mongoc_cursor_destroy(cur);
                mongoc_collection_destroy(nodes);
                bson_destroy(&filter);
                bson_destroy(&in_arr);
                bson_destroy(&in);
                bson_destroy(&opts);
                return false;
            }
        }
        ++stale;
    }
    bson_error_t error{};
    bool failed = mongoc_cursor_error(cur, &error);
    mongoc_cursor_destroy(cur);
    mongoc_collection_destroy(nodes);
    bson_destroy(&filter);
    bson_destroy(&in_arr);
    bson_destroy(&in);
    bson_destroy(&opts);
    if (failed) {
        if (err) *err = error.message;
        return false;
    }
    receipt->status = "ok";
    receipt->sector = sector;
    receipt->pin = pin;
    receipt->stale = stale;
    receipt->timestamp = utc_now();
    return true;
}

static std::string trim_store(std::string s) {
    while (!s.empty() && std::isspace(static_cast<unsigned char>(s.front())) != 0) s.erase(s.begin());
    while (!s.empty() && std::isspace(static_cast<unsigned char>(s.back())) != 0) s.pop_back();
    return s;
}

static std::string regex_quote_store(const std::string& value) {
    std::string o;
    o.reserve(value.size() * 2);
    for (char c : value) {
        switch (c) {
            case '\\':
            case '.':
            case '+':
            case '*':
            case '?':
            case '(':
            case ')':
            case '[':
            case ']':
            case '{':
            case '}':
            case '|':
            case '^':
            case '$':
                o.push_back('\\');
                o.push_back(c);
                break;
            default:
                o.push_back(c);
        }
    }
    return o;
}

static bool require_passing_skill_run(
    StoreHandle* h,
    const std::string& origin_node_id,
    const std::string& skill_name,
    std::string* run_id,
    std::string* profile,
    std::string* err,
    bool* unavailable = nullptr) {
    if (unavailable) *unavailable = false;
    bson_t filter = BSON_INITIALIZER;
    BSON_APPEND_UTF8(&filter, "origin_node_id", origin_node_id.c_str());
    BSON_APPEND_UTF8(&filter, "skill_name", skill_name.c_str());
    bson_t sort = BSON_INITIALIZER;
    BSON_APPEND_INT32(&sort, "created_at", -1);
    BSON_APPEND_INT32(&sort, "_id", -1);
    bson_t opts = BSON_INITIALIZER;
    BSON_APPEND_DOCUMENT(&opts, "sort", &sort);
    BSON_APPEND_INT64(&opts, "limit", 1);
    mongoc_collection_t* c = coll(h, "skill_verification_runs");
    mongoc_cursor_t* cur = mongoc_collection_find_with_opts(c, &filter, &opts, nullptr);
    const bson_t* doc = nullptr;
    bool found = mongoc_cursor_next(cur, &doc);
    if (!found) {
        bson_error_t error{};
        const bool failed = mongoc_cursor_error(cur, &error);
        mongoc_cursor_destroy(cur);
        mongoc_collection_destroy(c);
        bson_destroy(&filter);
        bson_destroy(&sort);
        bson_destroy(&opts);
        if (unavailable) *unavailable = failed;
        if (err) *err = failed ? error.message : "skill has no passing verification run";
        return false;
    }
    std::string result, rid, prof;
    iter_utf8(doc, "result", &result);
    iter_utf8(doc, "run_id", &rid);
    iter_utf8(doc, "verification_profile", &prof);
    mongoc_cursor_destroy(cur);
    mongoc_collection_destroy(c);
    bson_destroy(&filter);
    bson_destroy(&sort);
    bson_destroy(&opts);
    if (result != kSkillRunPassed) {
        if (err) *err = "latest skill verification run is not passed";
        return false;
    }
    if (!skill_profile_allowed(prof) || rid.empty()) {
        if (err) *err = "latest skill verification evidence is invalid";
        return false;
    }
    if (skill_profile_apply_only(prof)) {
        if (err) *err = "apply-only verification cannot promote a skill";
        return false;
    }
    if (skill_profile_suite_required(prof)) {
        bson_t sf = BSON_INITIALIZER;
        BSON_APPEND_UTF8(&sf, "origin_node_id", origin_node_id.c_str());
        BSON_APPEND_UTF8(&sf, "skill_name", skill_name.c_str());
        BSON_APPEND_UTF8(&sf, "verification_profile", prof.c_str());
        bson_t ssort = BSON_INITIALIZER;
        BSON_APPEND_INT32(&ssort, "created_at", -1);
        BSON_APPEND_INT32(&ssort, "_id", -1);
        bson_t sopts = BSON_INITIALIZER;
        BSON_APPEND_DOCUMENT(&sopts, "sort", &ssort);
        BSON_APPEND_INT64(&sopts, "limit", 50);
        mongoc_collection_t* sc = coll(h, "skill_verification_runs");
        mongoc_cursor_t* scur = mongoc_collection_find_with_opts(sc, &sf, &sopts, nullptr);
        std::vector<SkillRunLite> runs;
        const bson_t* sdoc = nullptr;
        while (mongoc_cursor_next(scur, &sdoc)) {
            SkillRunLite lite;
            iter_utf8(sdoc, "fixture_id", &lite.fixture_id);
            iter_utf8(sdoc, "result", &lite.result);
            runs.push_back(std::move(lite));
        }
        bson_error_t error{};
        const bool failed = mongoc_cursor_error(scur, &error);
        mongoc_cursor_destroy(scur);
        mongoc_collection_destroy(sc);
        bson_destroy(&sf);
        bson_destroy(&ssort);
        bson_destroy(&sopts);
        if (failed) {
            if (unavailable) *unavailable = true;
            if (err) *err = error.message;
            return false;
        }
        if (current_passing_fixture_count(runs) < 2) {
            if (err) *err = "broad skill needs passing runs on two fixtures";
            return false;
        }
    }
    if (run_id) *run_id = rid;
    if (profile) *profile = prof;
    return true;
}

bool store_record_skill_run(
    StoreHandle* h, const RecordSkillRunRequest& request, SkillRunReceiptOut* receipt, std::string* err) {
    if (h == nullptr || receipt == nullptr) {
        if (err) *err = "store not open";
        return false;
    }
    if (!validate_record_skill_run(request, err)) return false;
    if (!ensure_indexes(h, err)) return false;
    std::string origin = trim_store(request.origin_node_id);
    std::string fixture = trim_store(request.fixture_id);
    std::string run_id = new_uuid();
    mongoc_collection_t* c = coll(h, "skill_verification_runs");
    bson_t doc = BSON_INITIALIZER;
    BSON_APPEND_UTF8(&doc, "run_id", run_id.c_str());
    BSON_APPEND_UTF8(&doc, "skill_name", request.skill_name.c_str());
    BSON_APPEND_UTF8(&doc, "origin_node_id", origin.c_str());
    BSON_APPEND_UTF8(&doc, "fixture_id", fixture.c_str());
    BSON_APPEND_UTF8(&doc, "suite_id", trim_store(request.suite_id).c_str());
    BSON_APPEND_UTF8(&doc, "verification_profile", request.verification_profile.c_str());
    BSON_APPEND_UTF8(&doc, "verification_version", trim_store(request.verification_version).c_str());
    BSON_APPEND_UTF8(&doc, "environment_hash", trim_store(request.environment_hash).c_str());
    BSON_APPEND_UTF8(&doc, "result", request.result.c_str());
    bson_t checks = BSON_INITIALIZER;
    for (const auto& kv : request.checks) {
        BSON_APPEND_UTF8(&checks, kv.first.c_str(), kv.second.c_str());
    }
    BSON_APPEND_DOCUMENT(&doc, "checks", &checks);
    BSON_APPEND_UTF8(&doc, "artifact_hash", trim_store(request.artifact_hash).c_str());
    BSON_APPEND_UTF8(&doc, "log_excerpt", request.log_excerpt.c_str());
    BSON_APPEND_UTF8(&doc, "reasoning", trim_store(request.reasoning).c_str());
    BSON_APPEND_DATE_TIME(&doc, "created_at", utc_millis());
    bson_error_t error{};
    bool ok = mongoc_collection_insert_one(c, &doc, nullptr, nullptr, &error);
    bson_destroy(&checks);
    bson_destroy(&doc);
    mongoc_collection_destroy(c);
    if (!ok) return bson_ok(false, error, err, "skill_verification_runs");
    receipt->run_id = run_id;
    receipt->skill_name = request.skill_name;
    receipt->origin_node_id = origin;
    receipt->result = request.result;
    receipt->status = "recorded";
    receipt->timestamp = utc_now();
    return true;
}

bool store_promote_skill(
    StoreHandle* h, const PromoteSkillRequest& request, PromoteSkillReceiptOut* receipt, std::string* err) {
    if (h == nullptr || receipt == nullptr) {
        if (err) *err = "store not open";
        return false;
    }
    if (!validate_promote_skill(request, err)) return false;
    if (!ensure_indexes(h, err)) return false;
    std::string origin = trim_store(request.origin_node_id);
    bson_t node_q = BSON_INITIALIZER;
    append_node_lookup(&node_q, origin);
    mongoc_collection_t* nodes = coll(h, "knowledge_nodes");
    mongoc_cursor_t* ncur = mongoc_collection_find_with_opts(nodes, &node_q, nullptr, nullptr);
    const bson_t* node = nullptr;
    if (!mongoc_cursor_next(ncur, &node)) {
        mongoc_cursor_destroy(ncur);
        mongoc_collection_destroy(nodes);
        bson_destroy(&node_q);
        if (err) *err = "knowledge node not found";
        return false;
    }
    bson_oid_t node_oid{};
    bson_iter_t it;
    if (!bson_iter_init_find(&it, node, "_id") || !BSON_ITER_HOLDS_OID(&it)) {
        mongoc_cursor_destroy(ncur);
        mongoc_collection_destroy(nodes);
        bson_destroy(&node_q);
        if (err) *err = "knowledge node not found";
        return false;
    }
    node_oid = *bson_iter_oid(&it);
    std::string status, version, content;
    iter_utf8(node, "status", &status);
    iter_utf8(node, "version", &version);
    iter_utf8(node, "content", &content);
    mongoc_cursor_destroy(ncur);
    mongoc_collection_destroy(nodes);
    bson_destroy(&node_q);

    bson_t link_q = BSON_INITIALIZER;
    BSON_APPEND_OID(&link_q, "node_id", &node_oid);
    mongoc_collection_t* links = coll(h, "run_node_links");
    mongoc_cursor_t* lcur = mongoc_collection_find_with_opts(links, &link_q, nullptr, nullptr);
    std::vector<std::string> run_ids;
    const bson_t* link = nullptr;
    while (mongoc_cursor_next(lcur, &link)) {
        std::string rid;
        if (iter_utf8(link, "run_id", &rid) && !rid.empty()) run_ids.push_back(rid);
    }
    mongoc_cursor_destroy(lcur);
    mongoc_collection_destroy(links);
    bson_destroy(&link_q);
    if (run_ids.empty()) {
        if (err) *err = "origin node is not linked to a committed ingestion run";
        return false;
    }
    bson_t in_arr = BSON_INITIALIZER;
    for (size_t i = 0; i < run_ids.size(); ++i) {
        char idx[16];
        std::snprintf(idx, sizeof idx, "%zu", i);
        BSON_APPEND_UTF8(&in_arr, idx, run_ids[i].c_str());
    }
    bson_t in = BSON_INITIALIZER;
    BSON_APPEND_ARRAY(&in, "$in", &in_arr);
    bson_t run_q = BSON_INITIALIZER;
    BSON_APPEND_DOCUMENT(&run_q, "run_id", &in);
    BSON_APPEND_UTF8(&run_q, "status", "committed");
    mongoc_collection_t* runs = coll(h, "ingestion_runs");
    bson_error_t error{};
    int64_t committed = mongoc_collection_count_documents(runs, &run_q, nullptr, nullptr, nullptr, &error);
    mongoc_collection_destroy(runs);
    bson_destroy(&run_q);
    bson_destroy(&in);
    bson_destroy(&in_arr);
    if (committed < 1) {
        if (err) *err = "origin node is not linked to a committed ingestion run";
        return false;
    }
    if (status != kStatusVerified) {
        if (err) *err = "skill origin node is not verified";
        return false;
    }
    char origin_hex[25];
    bson_oid_to_string(&node_oid, origin_hex);
    bool current_evidence = false;
    if (!evidence_current(h->client, h->db_name, origin_hex, version, content, &current_evidence, err))
        return false;
    if (!current_evidence) {
        if (err) *err = "skill origin evidence is not current";
        return false;
    }
    if (version != trim_store(request.origin_version)) {
        if (err) *err = "origin node version mismatch";
        return false;
    }
    std::string expected_hash = keccak256_hex(content);
    if (expected_hash != trim_store(request.origin_hash)) {
        if (err) *err = "skill origin node hash mismatch";
        return false;
    }
    if (!request.content.empty() && request.content != content) {
        if (err) *err = "promoted content must match the origin node";
        return false;
    }
    std::string pass_id, pass_profile;
    if (!require_passing_skill_run(h, origin, request.name, &pass_id, &pass_profile, err)) return false;
    if (!request.verification_profile.empty() && request.verification_profile != pass_profile) {
        if (err) *err = "verification_profile does not match the passing run";
        return false;
    }
    std::string again_id, again_profile;
    if (!require_passing_skill_run(h, origin, request.name, &again_id, &again_profile, err)) return false;
    if (again_id != pass_id) {
        if (err) *err = "latest skill verification run is not passed";
        return false;
    }

    bson_t filter = BSON_INITIALIZER;
    BSON_APPEND_UTF8(&filter, "name", request.name.c_str());
    bson_t set = BSON_INITIALIZER;
    BSON_APPEND_UTF8(&set, "version", "v1");
    append_text(&set, "content", content);
    BSON_APPEND_UTF8(&set, "origin_node_id", origin.c_str());
    BSON_APPEND_UTF8(&set, "origin_version", trim_store(request.origin_version).c_str());
    BSON_APPEND_UTF8(&set, "origin_hash", trim_store(request.origin_hash).c_str());
    BSON_APPEND_UTF8(&set, "schema_version", request.schema_version.c_str());
    BSON_APPEND_UTF8(&set, "verification_profile", pass_profile.c_str());
    BSON_APPEND_UTF8(&set, "verification_run_id", pass_id.c_str());
    bson_t set_on = BSON_INITIALIZER;
    BSON_APPEND_UTF8(&set_on, "name", request.name.c_str());
    BSON_APPEND_DATE_TIME(&set_on, "created_at", utc_millis());
    bson_t upd = BSON_INITIALIZER;
    BSON_APPEND_DOCUMENT(&upd, "$set", &set);
    BSON_APPEND_DOCUMENT(&upd, "$setOnInsert", &set_on);
    mongoc_find_and_modify_opts_t* fm = mongoc_find_and_modify_opts_new();
    mongoc_find_and_modify_opts_set_update(fm, &upd);
    mongoc_find_and_modify_opts_set_flags(
        fm,
        static_cast<mongoc_find_and_modify_flags_t>(
            MONGOC_FIND_AND_MODIFY_UPSERT | MONGOC_FIND_AND_MODIFY_RETURN_NEW));
    mongoc_collection_t* skills = coll(h, "skills");
    bson_t reply = BSON_INITIALIZER;
    bool ok = mongoc_collection_find_and_modify_with_opts(skills, &filter, fm, &reply, &error);
    mongoc_find_and_modify_opts_destroy(fm);
    std::string skill_id;
    if (!ok && error.code == 11000) {
        bson_destroy(&reply);
        bson_t again_q = BSON_INITIALIZER;
        BSON_APPEND_UTF8(&again_q, "name", request.name.c_str());
        mongoc_cursor_t* acur = mongoc_collection_find_with_opts(skills, &again_q, nullptr, nullptr);
        const bson_t* adoc = nullptr;
        if (mongoc_cursor_next(acur, &adoc) && bson_iter_init_find(&it, adoc, "_id") && BSON_ITER_HOLDS_OID(&it)) {
            char hex[25];
            bson_oid_to_string(bson_iter_oid(&it), hex);
            skill_id = hex;
            ok = true;
        }
        mongoc_cursor_destroy(acur);
        bson_destroy(&again_q);
    } else if (ok) {
        bson_iter_t vit;
        if (bson_iter_init_find(&vit, &reply, "value") && BSON_ITER_HOLDS_DOCUMENT(&vit)) {
            uint32_t len = 0;
            const uint8_t* data = nullptr;
            bson_iter_document(&vit, &len, &data);
            bson_t value_doc;
            if (bson_init_static(&value_doc, data, len) && bson_iter_init_find(&it, &value_doc, "_id") &&
                BSON_ITER_HOLDS_OID(&it)) {
                char hex[25];
                bson_oid_to_string(bson_iter_oid(&it), hex);
                skill_id = hex;
            }
        }
        bson_destroy(&reply);
    } else {
        bson_destroy(&reply);
    }
    mongoc_collection_destroy(skills);
    bson_destroy(&filter);
    bson_destroy(&set);
    bson_destroy(&set_on);
    bson_destroy(&upd);
    if (!ok) return bson_ok(false, error, err, "skills upsert");
    receipt->skill_id = skill_id;
    receipt->name = request.name;
    receipt->origin_node_id = origin;
    receipt->status = "promoted";
    receipt->timestamp = utc_now();
    return true;
}

static bool skill_is_current(StoreHandle* h, const QuerySkillHit& skill, bool* unavailable, std::string* err) {
    *unavailable = false;
    if (skill.name.empty() || skill.content.empty() || skill.content.size() > 8192 ||
        skill.origin_node_id.empty() || skill.origin_version.empty() || skill.verification_run_id.empty() ||
        !skill_profile_allowed(skill.verification_profile) || skill_profile_apply_only(skill.verification_profile)) return false;
    bson_t query = BSON_INITIALIZER;
    append_node_lookup(&query, skill.origin_node_id);
    mongoc_collection_t* nodes = coll(h, "knowledge_nodes");
    mongoc_cursor_t* cursor = mongoc_collection_find_with_opts(nodes, &query, nullptr, nullptr);
    const bson_t* node = nullptr;
    const bool found = mongoc_cursor_next(cursor, &node);
    bson_error_t error{};
    *unavailable = mongoc_cursor_error(cursor, &error);
    std::string status, version, content, sector, id;
    if (found) {
        iter_utf8(node, "status", &status);
        iter_utf8(node, "version", &version);
        iter_utf8(node, "content", &content);
        iter_utf8(node, "sector", &sector);
        bson_iter_t it;
        if (bson_iter_init_find(&it, node, "_id") && BSON_ITER_HOLDS_OID(&it)) {
            char hex[25];
            bson_oid_to_string(bson_iter_oid(&it), hex);
            id = hex;
        }
    }
    mongoc_cursor_destroy(cursor);
    mongoc_collection_destroy(nodes);
    bson_destroy(&query);
    if (*unavailable) { if (err) *err = error.message; return false; }
    if (!found || id.empty() || status != kStatusVerified || sector == "personal" ||
        version != skill.origin_version || content != skill.content || keccak256_hex(content) != skill.origin_hash) return false;
    bool current_evidence = false;
    if (!evidence_current(h->client, h->db_name, id, version, content, &current_evidence, err)) {
        *unavailable = true;
        return false;
    }
    if (!current_evidence) return false;

    const std::string pipeline_json =
        "{\"pipeline\":[{\"$match\":{\"node_id\":{\"$oid\":\"" + id + "\"}}},"
        "{\"$lookup\":{\"from\":\"ingestion_runs\",\"localField\":\"run_id\",\"foreignField\":\"run_id\",\"as\":\"run\"}},"
        "{\"$match\":{\"run.status\":\"committed\"}},{\"$limit\":1},{\"$project\":{\"_id\":1}}]}";
    bson_t* pipeline = bson_new_from_json(
        reinterpret_cast<const uint8_t*>(pipeline_json.data()), static_cast<ssize_t>(pipeline_json.size()), &error);
    if (!pipeline) { *unavailable = true; if (err) *err = error.message; return false; }
    bson_t opts = BSON_INITIALIZER;
    BSON_APPEND_INT32(&opts, "maxTimeMS", 1000);
    mongoc_collection_t* links = coll(h, "run_node_links");
    cursor = mongoc_collection_aggregate(links, MONGOC_QUERY_NONE, pipeline, &opts, nullptr);
    const bson_t* link = nullptr;
    const bool committed = mongoc_cursor_next(cursor, &link);
    *unavailable = mongoc_cursor_error(cursor, &error);
    mongoc_cursor_destroy(cursor);
    mongoc_collection_destroy(links);
    bson_destroy(&opts);
    bson_destroy(pipeline);
    if (*unavailable) { if (err) *err = error.message; return false; }
    if (!committed) return false;
    std::string run_id, profile;
    if (!require_passing_skill_run(h, skill.origin_node_id, skill.name, &run_id, &profile, err, unavailable)) return false;
    return profile == skill.verification_profile;
}

bool store_query_skills(
    StoreHandle* h, const QuerySkillsRequest& request, QuerySkillsReceiptOut* receipt, std::string* err) {
    if (h == nullptr || receipt == nullptr) {
        if (err) *err = "store not open";
        return false;
    }
    if (!validate_query_skills(request, err)) return false;
    int limit = request.limit;
    if (limit <= 0) limit = 5;
    if (limit > 25) limit = 25;
    std::string query = trim_store(request.query);
    bson_t* filter = nullptr;
    bson_t empty = BSON_INITIALIZER;
    if (query.empty()) {
        filter = &empty;
    } else {
        std::vector<std::string> patterns = skill_query_terms(query);
        patterns.push_back(query);
        std::ostringstream fj;
        fj << "{\"$or\":[";
        bool first = true;
        for (const auto& pattern : patterns) for (const char* field : {"name", "content"}) {
            if (!first) fj << ",";
            first = false;
            fj << "{\"" << field << "\":{\"$regex\":\"" << json_escape(regex_quote_store(pattern))
               << "\",\"$options\":\"i\"}}";
        }
        fj << "]}";
        bson_error_t error{};
        filter = bson_new_from_json(
            reinterpret_cast<const uint8_t*>(fj.str().data()), static_cast<ssize_t>(fj.str().size()), &error);
        if (filter == nullptr) {
            bson_destroy(&empty);
            if (err) *err = error.message;
            return false;
        }
    }
    bson_t sort = BSON_INITIALIZER;
    BSON_APPEND_INT32(&sort, "created_at", -1);
    BSON_APPEND_INT32(&sort, "name", 1);
    bson_t opts = BSON_INITIALIZER;
    BSON_APPEND_DOCUMENT(&opts, "sort", &sort);
    BSON_APPEND_INT64(&opts, "limit", 100);
    mongoc_collection_t* skills = coll(h, "skills");
    mongoc_cursor_t* cur = mongoc_collection_find_with_opts(skills, filter, &opts, nullptr);
    const bson_t* doc = nullptr;
    std::vector<QuerySkillHit> candidates;
    while (mongoc_cursor_next(cur, &doc)) {
        QuerySkillHit hit;
        iter_utf8(doc, "name", &hit.name);
        iter_utf8(doc, "content", &hit.content);
        if (!iter_utf8(doc, "origin_node_id", &hit.origin_node_id)) {
            bson_iter_t nit;
            if (bson_iter_init_find(&nit, doc, "origin_node_id") && BSON_ITER_HOLDS_OID(&nit)) {
                char hex[25];
                bson_oid_to_string(bson_iter_oid(&nit), hex);
                hit.origin_node_id = hex;
            }
        }
        iter_utf8(doc, "origin_hash", &hit.origin_hash);
        iter_utf8(doc, "verification_profile", &hit.verification_profile);
        iter_utf8(doc, "origin_version", &hit.origin_version);
        iter_utf8(doc, "verification_run_id", &hit.verification_run_id);
        if (!hit.name.empty()) candidates.push_back(std::move(hit));
    }
    bson_error_t error{};
    bool cerr = mongoc_cursor_error(cur, &error);
    mongoc_cursor_destroy(cur);
    mongoc_collection_destroy(skills);
    bson_destroy(&sort);
    bson_destroy(&opts);
    if (filter != &empty) bson_destroy(filter);
    bson_destroy(&empty);
    if (cerr) {
        if (err) *err = error.message;
        return false;
    }
    std::stable_sort(candidates.begin(), candidates.end(), [&](const auto& a, const auto& b) {
        return skill_relevance(query, a.name, a.content) > skill_relevance(query, b.name, b.content);
    });
    std::vector<QuerySkillHit> current;
    for (const auto& candidate : candidates) {
        if (!query.empty() && skill_relevance(query, candidate.name, candidate.content) == 0) continue;
        bool unavailable = false;
        if (skill_is_current(h, candidate, &unavailable, err)) current.push_back(candidate);
        else if (unavailable) return false;
        if (static_cast<int>(current.size()) >= limit) break;
    }
    receipt->skills = std::move(current);
    receipt->status = "ok";
    receipt->count = static_cast<int>(receipt->skills.size());
    receipt->timestamp = utc_now();
    return true;
}

bool store_query_skills(
    _mongoc_client_t* client, const std::string& db_name,
    const QuerySkillsRequest& request, QuerySkillsReceiptOut* receipt, std::string* err) {
    if (!client || db_name.empty()) {
        if (err) *err = "store not open";
        return false;
    }
    StoreHandle borrowed;
    borrowed.client = client;
    borrowed.db_name = db_name;
    return store_query_skills(&borrowed, request, receipt, err);
}

bool store_rebuild(StoreHandle* h, std::string* json_out, std::string* err) {
    if (h == nullptr || json_out == nullptr) {
        if (err) *err = "store not open";
        return false;
    }
    RagRebuildReport report;
    if (!rebuild_rag_projection(h->client, h->db_name, &report, err)) return false;
    *json_out = rag_rebuild_report_json(report);
    return true;
}

int run_bson_text_self_test() {
    std::string value = "a";
    value.push_back('\0');
    value.push_back('b');
    bson_t doc = BSON_INITIALIZER;
    if (!append_text(&doc, "content", value)) {
        bson_destroy(&doc);
        return 1;
    }
    std::string back;
    const bool ok = iter_utf8(&doc, "content", &back);
    bson_destroy(&doc);

    bson_t padded_stable = BSON_INITIALIZER;
    append_node_lookup(&padded_stable, "  " + std::string(64, 'a') + "\t");
    std::string stable_back;
    const bool stable_ok = iter_utf8(&padded_stable, "stable_id", &stable_back);
    bson_iter_t id_it;
    const bool stable_not_oid = !bson_iter_init_find(&id_it, &padded_stable, "_id");
    bson_destroy(&padded_stable);

    bson_t padded_oid = BSON_INITIALIZER;
    append_node_lookup(&padded_oid, " 507f1f77bcf86cd799439011 ");
    const bool oid_ok = bson_iter_init_find(&id_it, &padded_oid, "_id") && BSON_ITER_HOLDS_OID(&id_it);
    std::string unexpected;
    const bool oid_not_stable = !iter_utf8(&padded_oid, "stable_id", &unexpected);
    bson_destroy(&padded_oid);

    return (ok && back == value && stable_ok && stable_back == std::string(64, 'a') && stable_not_oid &&
            oid_ok && oid_not_stable)
               ? 0
               : 1;
}

#endif

}  // namespace godbrain::memory
