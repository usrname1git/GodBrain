#include "godbrain/memory_store/dependencies.hpp"
#include "godbrain/memory_store/evidence.hpp"
#include "godbrain/memory_store/protocol.hpp"
#include "godbrain/memory_store/store.hpp"
#include "../../cpp_kernel/json.hpp"

#include <chrono>
#include <cstdlib>
#include <iostream>
#include <map>
#include <stdexcept>
#include <string>
#include <vector>

#if defined(GODBRAIN_HAVE_MONGOC)
#include <mongoc/mongoc.h>
#endif

using J = nlohmann::json;
using namespace godbrain::memory;

namespace {

void check(bool pass, const char* label) {
    if (!pass) throw std::runtime_error(label);
}

void protocol_tests() {
    const std::string a = "0123456789abcdef01234567";
    const std::string b = "89abcdef0123456789abcdef";
    const J link{
        {"command", "dependency"},
        {"action", "link"},
        {"from_node_id", b},
        {"to_node_id", a},
        {"kind", "quotes"},
        {"reasoning", "Support template quotes refund policy"},
    };
    Route route;
    std::string error;
    check(classify_and_parse(link.dump(), &route, &error) &&
              route.kind == CommandKind::Dependency &&
              route.dependency.action == "link" &&
              route.dependency.kind == "quotes",
          "valid dependency link");

    // Self-edge rejected (including uppercase hex OIDs rejected outright).
    J self = link;
    self["to_node_id"] = b;
    check(!classify_and_parse(self.dump(), &route, &error), "self-edge rejected");

    J upper = link;
    upper["from_node_id"] = "89ABCDEF0123456789ABCDEF";
    check(!classify_and_parse(upper.dump(), &route, &error), "uppercase hex OID rejected");

    // Unknown/authority fields rejected.
    for (const char* field : {"status", "trust", "verified", "$where", "created_at"}) {
        J bad = link;
        bad[field] = "verified";
        check(!classify_and_parse(bad.dump(), &route, &error), "unknown field rejected");
    }

    // Invalid kind rejected.
    J bad_kind = link;
    bad_kind["kind"] = "owns";
    check(!classify_and_parse(bad_kind.dump(), &route, &error), "invalid kind rejected");

    // Invalid hash rejected.
    J bad_hash = link;
    bad_hash["to_hash"] = "not-a-64-hex-hash";
    check(!classify_and_parse(bad_hash.dump(), &route, &error), "invalid to_hash rejected");

    // Short reasoning rejected.
    J short_reason = link;
    short_reason["reasoning"] = "ok";
    check(!classify_and_parse(short_reason.dump(), &route, &error), "short reasoning rejected");

    // Trailing JSON rejected.
    check(!classify_and_parse(link.dump() + " {}", &route, &error), "trailing JSON rejected");

    // List, cascade, and contradictions actions.
    const J list{{"command", "dependency"}, {"action", "list"}, {"node_id", a}, {"limit", 10}};
    check(classify_and_parse(list.dump(), &route, &error) &&
              route.dependency.action == "list" && route.dependency.limit == 10,
          "valid dependency list");

    const J cascade{{"command", "dependency"}, {"action", "cascade"}, {"node_id", a}};
    check(classify_and_parse(cascade.dump(), &route, &error) &&
              route.dependency.action == "cascade",
          "valid dependency cascade");

    const J contras{{"command", "dependency"}, {"action", "contradictions"}, {"sector", "billing"}};
    check(classify_and_parse(contras.dump(), &route, &error) &&
              route.dependency.action == "contradictions",
          "valid dependency contradictions by sector");

    const J bad_contras{{"command", "dependency"}, {"action", "contradictions"}};
    check(!classify_and_parse(bad_contras.dump(), &route, &error),
          "contradictions requires node_id or sector");
}

void bfs_tests() {
    // Chain: A <- B <- C <- D <- E <- F (depth 5 exceeds kMaxDependencyDepth = 4)
    std::map<std::string, std::vector<std::string>> rev{
        {"A", {"B"}},
        {"B", {"C", "A"}},  // cycle back to A
        {"C", {"D"}},
        {"D", {"E"}},
        {"E", {"F"}},
    };
    const auto deps = compute_transitive_dependents("A", rev, kMaxDependencyDepth, 64);
    check(deps.size() == 4, "bounded BFS respects depth cap 4 and handles cycle");
    check(deps[0] == "B" && deps[1] == "C" && deps[2] == "D" && deps[3] == "E",
          "BFS order A->B->C->D->E without looping or exceeding depth 4");

    // Diamond DAG: A <- B, A <- C, B <- D, C <- D (D appears once)
    std::map<std::string, std::vector<std::string>> diamond{
        {"A", {"B", "C"}},
        {"B", {"D"}},
        {"C", {"D"}},
    };
    const auto ddeps = compute_transitive_dependents("A", diamond, 4, 64);
    check(ddeps.size() == 3, "diamond DAG deduplicates shared dependent");
}

void contradiction_tests() {
    // Exact @sqcgl1 refund-window scenario: 30 days -> 14 days
    const auto refund = compare_claims_for_contradiction(
        "Customer refund window is 14 days from purchase date.",
        "Customer refund window is 30 days from purchase date.");
    check(refund.contradicts && refund.reason.find("days") != std::string::npos,
          "refund 14 days vs 30 days flagged as numeric conflict");

    // Fused unit variant ("14d" vs "30 days")
    const auto fused = compare_claims_for_contradiction(
        "Refund window changed to 14d for digital subscriptions.",
        "Refund window is 30 days for digital subscriptions.");
    check(fused.contradicts, "fused unit 14d vs 30 days flagged");

    // Consistent value is NOT a contradiction
    const auto same = compare_claims_for_contradiction(
        "Standard customer refund window remains 30 days from purchase.",
        "Customer refund window is 30 days from purchase date.");
    check(!same.contradicts, "matching numeric value does not flag");

    // Unrelated subjects with different day counts are NOT a contradiction
    const auto unrelated = compare_claims_for_contradiction(
        "Customer refund window is 14 days from purchase.",
        "Audit log retention period is 30 days on local disk.");
    check(!unrelated.contradicts, "unrelated subjects do not flag");

    // Anchor-word bare integer conflict (port 8083 vs port 9090)
    const auto port = compare_claims_for_contradiction(
        "GodBrain loopback kernel HTTP listener binds on port 9090.",
        "GodBrain loopback kernel HTTP listener binds on port 8083.");
    check(port.contradicts && port.reason.find("port") != std::string::npos,
          "port conflict flagged");

    // Opposite polarity on matching subject (including preposition "on"!)
    const auto polarity = compare_claims_for_contradiction(
        "Automatic kernel model restart on CS2 pause is enabled.",
        "Automatic kernel model restart on CS2 pause is disabled.");
    check(polarity.contradicts, "polarity conflict flagged even when preposition 'on' appears");

    // Multi-value rewording with same per-unit value set is NOT a contradiction
    const auto multi = compare_claims_for_contradiction(
        "Refund window remains 14 days for digital and 30 days for physical orders.",
        "Refund window is 14 days for digital and 30 days for physical orders.");
    check(!multi.contradicts, "multi-value same unit set does not false-positive");

    // Leading-dot decimal, comma thousands separator, negative sign, and currency normalization
    check(!compare_claims_for_contradiction(
              "Request timeout is .5 seconds on loopback.",
              "Request timeout is 0.5 seconds on loopback.")
               .contradicts,
          "leading-dot .5 equals 0.5");
    check(!compare_claims_for_contradiction(
              "Monthly budget cap is 1,000 usd for staging.",
              "Monthly budget cap is 1000 dollars for staging.")
               .contradicts,
          "1,000 usd equals 1000 dollars");
    check(compare_claims_for_contradiction(
              "Monthly budget cap is $2,000 for staging.",
              "Monthly budget cap is 1000 dollars for staging.")
              .contradicts,
          "$2,000 vs 1000 dollars flagged");
    check(compare_claims_for_contradiction(
              "Frame latency delta is -10% after affinity fix.",
              "Frame latency delta is 10% after affinity fix.")
              .contradicts,
          "negative -10% vs +10% flagged");
}

#if defined(GODBRAIN_HAVE_MONGOC)
std::string ingest_single_claim(
    StoreHandle* store,
    const std::string& sector,
    const std::string& source_id,
    const std::string& content,
    StoreReceipt* receipt_out) {
    DistillationPayload p;
    p.extractor_id = "DepTest";
    p.extractor_version = "1.0.0";
    p.schema_version = "v1";
    p.trust_tier = kStatusCandidate;
    p.raw_transcript = content;
    p.provenance.source_id = source_id;
    p.provenance.source_type = "unit_test";
    p.provenance.source_hash = keccak256_hex(content);
    p.provenance.language = "en";
    p.provenance.prompt_hash = keccak256_hex("dep-test-prompt");
    p.provenance.model_id = "deterministic-fixture";
    Claim c;
    c.claim_id = "c1";
    c.type = sector;
    c.content = content;
    c.confidence = 0.95;
    c.evidence_spans.push_back("[0:" + std::to_string(content.size()) + "]");
    p.claims.push_back(c);
    std::string err;
    StoreReceipt r;
    if (!store_ingest(store, p, &r, &err)) {
        throw std::runtime_error("ingest failed: " + err);
    }
    if (receipt_out) *receipt_out = r;
    return claim_stable_id(c);
}

std::string find_node_oid(
    mongoc_client_t* client, const std::string& db_name, const std::string& stable_id) {
    auto* coll = mongoc_client_get_collection(client, db_name.c_str(), "knowledge_nodes");
    bson_t q = BSON_INITIALIZER;
    BSON_APPEND_UTF8(&q, "stable_id", stable_id.c_str());
    mongoc_cursor_t* cur = mongoc_collection_find_with_opts(coll, &q, nullptr, nullptr);
    const bson_t* doc = nullptr;
    std::string oid;
    if (mongoc_cursor_next(cur, &doc)) {
        bson_iter_t it;
        if (bson_iter_init_find(&it, doc, "_id") && BSON_ITER_HOLDS_OID(&it)) {
            char hex[25];
            bson_oid_to_string(bson_iter_oid(&it), hex);
            oid = hex;
        }
    }
    mongoc_cursor_destroy(cur);
    bson_destroy(&q);
    mongoc_collection_destroy(coll);
    check(!oid.empty(), "find_node_oid located ingested node");
    return oid;
}

std::string read_node_status(
    mongoc_client_t* client, const std::string& db_name, const std::string& node_id) {
    auto* coll = mongoc_client_get_collection(client, db_name.c_str(), "knowledge_nodes");
    bson_oid_t oid;
    bson_oid_init_from_string(&oid, node_id.c_str());
    bson_t q = BSON_INITIALIZER;
    BSON_APPEND_OID(&q, "_id", &oid);
    mongoc_cursor_t* cur = mongoc_collection_find_with_opts(coll, &q, nullptr, nullptr);
    const bson_t* doc = nullptr;
    std::string status;
    if (mongoc_cursor_next(cur, &doc)) {
        bson_iter_t it;
        if (bson_iter_init_find(&it, doc, "status") && BSON_ITER_HOLDS_UTF8(&it)) {
            status = bson_iter_utf8(&it, nullptr);
        }
    }
    mongoc_cursor_destroy(cur);
    bson_destroy(&q);
    mongoc_collection_destroy(coll);
    return status;
}

void mongo_tests(const char* uri) {
    const std::string db_name =
        "godbrain_dep_test_" +
        std::to_string(std::chrono::steady_clock::now().time_since_epoch().count());
#if defined(_WIN32)
    check(_putenv_s("MONGODB_URI", uri) == 0 &&
              _putenv_s("MONGODB_DB_NAME", db_name.c_str()) == 0,
          "set isolated dependency test database");
#else
    check(setenv("MONGODB_URI", uri, 1) == 0 &&
              setenv("MONGODB_DB_NAME", db_name.c_str(), 1) == 0,
          "set isolated dependency test database");
#endif

    std::string err;
    StoreHandle* store = store_open(&err);
    check(store != nullptr, "open isolated dependency test store");
    mongoc_client_t* client = mongoc_client_new(uri);
    check(client != nullptr, "open test cleanup client");

    auto drop_db = [&]() {
        mongoc_database_t* db = mongoc_client_get_database(client, db_name.c_str());
        bson_error_t derr{};
        mongoc_database_drop(db, &derr);
        mongoc_database_destroy(db);
    };

    try {
        // 1. Ingest and verify Policy A (30 days), Template B (quotes A), Unlinked D (30 days).
        const std::string text_a = "Customer refund window is 30 days from purchase date.";
        const std::string text_b = "Support email template referencing the active refund policy.";
        const std::string text_d = "Support macro states customer refund window is 30 days from purchase.";
        const std::string text_c = "Customer refund window is 14 days from purchase date.";

        const std::string sid_a = ingest_single_claim(store, "billing", "policy-v1", text_a, nullptr);
        const std::string sid_b = ingest_single_claim(store, "billing", "email-tpl", text_b, nullptr);
        const std::string sid_d = ingest_single_claim(store, "billing", "copy-macro", text_d, nullptr);

        const std::string oid_a = find_node_oid(client, db_name, sid_a);
        const std::string oid_b = find_node_oid(client, db_name, sid_b);
        const std::string oid_d = find_node_oid(client, db_name, sid_d);

        for (const std::string& id : {oid_a, oid_b, oid_d}) {
            StatusJudgment j{kJudgmentCommand, id, kStatusVerified, "operator verified baseline"};
            JudgmentReceiptOut jr;
            check(store_set_status(store, j, &jr, &err), "verify baseline node");
        }

        // 2. Link B quotes A (hash-bound to A's content).
        DependencyRequest link_ba;
        link_ba.action = "link";
        link_ba.from_node_id = oid_b;
        link_ba.to_node_id = oid_a;
        link_ba.kind = "quotes";
        link_ba.reasoning = "Support email template quotes refund policy A";
        std::string out;
        check(store_dependency(store, link_ba, &out, &err), "link B quotes A");
        const J link_json = J::parse(out);
        check(link_json.at("status") == "linked" && link_json.at("idempotent") == false,
              "first link created");
        check(store_dependency(store, link_ba, &out, &err) && J::parse(out).at("idempotent") == true,
              "repeat link is idempotent");

        // Before change, B is current.
        bool b_current = false;
        check(evidence_current(client, db_name, oid_b, "v1", text_b, &b_current, &err) && b_current,
              "template B is current while policy A is verified");

        // 3. Ingest Policy C (14 days) -> automatically flags contradictions against A AND unlinked D!
        StoreReceipt r_c;
        const std::string sid_c = ingest_single_claim(store, "billing", "policy-v2", text_c, &r_c);
        const std::string oid_c = find_node_oid(client, db_name, sid_c);
        check(r_c.contradictions_flagged == 2,
              "ingesting 14-day policy auto-flags contradictions against both A and unlinked copy D");
        check(read_node_status(client, db_name, oid_a) == kStatusVerified &&
                  read_node_status(client, db_name, oid_c) == kStatusCandidate,
              "contradiction never silently overwrites A or auto-verifies C");

        DependencyRequest q_contra;
        q_contra.action = "contradictions";
        q_contra.sector = "billing";
        check(store_dependency(store, q_contra, &out, &err) && J::parse(out).at("count") == 2,
              "contradictions query surfaces both conflicts");

        // 4. Read-time upstream expiry: enable evidence_maintenance policy, mark B fresh for 24h
        //    but leave A without fresh proof -> evidence_current(B) MUST return false!
        {
            auto* mcoll = mongoc_client_get_collection(client, db_name.c_str(), "evidence_maintenance");
            bson_t pdoc = BSON_INITIALIZER;
            BSON_APPEND_UTF8(&pdoc, "_id", "policy");
            BSON_APPEND_UTF8(&pdoc, "version", kEvidenceVersion);
            bson_error_t perr{};
            check(mongoc_collection_insert_one(mcoll, &pdoc, nullptr, nullptr, &perr),
                  "enable evidence_maintenance policy");
            bson_destroy(&pdoc);
            mongoc_collection_destroy(mcoll);

            // Insert a fresh check+proof for B (so B's own expiry is far in the future),
            // while A has no fresh proof (expired/missing).
            const auto now_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                                    std::chrono::system_clock::now().time_since_epoch())
                                    .count();
            const std::string bind_b = evidence_binding(oid_b, "v1", text_b);
            const std::string tok_b = "tok-fresh-b";
            const std::string sh_b = keccak256_hex(text_b);
            bson_oid_t boid;
            bson_oid_init_from_string(&boid, oid_b.c_str());

            // Fetch B's committed run_id for canonical proof check.
            std::string run_b;
            {
                auto* lcoll = mongoc_client_get_collection(client, db_name.c_str(), "run_node_links");
                bson_t lq = BSON_INITIALIZER;
                BSON_APPEND_OID(&lq, "node_id", &boid);
                mongoc_cursor_t* lcur = mongoc_collection_find_with_opts(lcoll, &lq, nullptr, nullptr);
                const bson_t* ldoc = nullptr;
                if (mongoc_cursor_next(lcur, &ldoc)) {
                    bson_iter_t lit;
                    if (bson_iter_init_find(&lit, ldoc, "run_id") && BSON_ITER_HOLDS_UTF8(&lit)) {
                        run_b = bson_iter_utf8(&lit, nullptr);
                    }
                }
                mongoc_cursor_destroy(lcur);
                bson_destroy(&lq);
                mongoc_collection_destroy(lcoll);
            }
            check(!run_b.empty(), "found committed run_id for B");

            auto* ccoll = mongoc_client_get_collection(client, db_name.c_str(), "evidence_checks");
            const J chk{
                {"_id", bind_b},
                {"node_id", {{"$oid", oid_b}}},
                {"stable_id", sid_b},
                {"sector", "billing"},
                {"node_version", "v1"},
                {"content_hash", sh_b},
                {"source_hash", sh_b},
                {"source_run", run_b},
                {"profile", "document"},
                {"state", "fresh"},
                {"checked_at_ms", now_ms},
                {"expires_at_ms", now_ms + kDocumentTtlMs},
                {"last_token", tok_b},
                {"maintenance_version", kEvidenceVersion},
            };
            const std::string chk_s = chk.dump();
            bson_error_t berr{};
            bson_t* chk_b = bson_new_from_json(
                reinterpret_cast<const uint8_t*>(chk_s.data()), static_cast<ssize_t>(chk_s.size()), &berr);
            check(chk_b && mongoc_collection_insert_one(ccoll, chk_b, nullptr, nullptr, &berr),
                  "insert fresh evidence_check for B");
            bson_destroy(chk_b);
            mongoc_collection_destroy(ccoll);

            auto* rcoll = mongoc_client_get_collection(client, db_name.c_str(), "evidence_check_runs");
            const J run_doc{
                {"_id", tok_b},
                {"binding_id", bind_b},
                {"outcome", "fresh"},
                {"observed_hash", sh_b},
                {"checked_at_ms", now_ms},
                {"content_hash", sh_b},
                {"source_hash", sh_b},
                {"source_run", run_b},
                {"node_version", "v1"},
                {"node_id", {{"$oid", oid_b}}},
                {"profile", "document"},
                {"maintenance_version", kEvidenceVersion},
            };
            const std::string run_s = run_doc.dump();
            bson_t* run_bdoc = bson_new_from_json(
                reinterpret_cast<const uint8_t*>(run_s.data()), static_cast<ssize_t>(run_s.size()), &berr);
            check(run_bdoc && mongoc_collection_insert_one(rcoll, run_bdoc, nullptr, nullptr, &berr),
                  "insert fresh evidence_check_run for B");
            bson_destroy(run_bdoc);
            mongoc_collection_destroy(rcoll);

            // B itself is fresh, yet evidence_current(B) MUST be false because upstream A is NOT fresh!
            bool b_self = false;
            check(evidence_self_current(client, db_name, oid_b, "v1", text_b, &b_self, &err) && b_self,
                  "B itself is fresh");
            bool b_eff = true;
            check(evidence_current(client, db_name, oid_b, "v1", text_b, &b_eff, &err) && !b_eff,
                  "read-time transitive gate marks B stale because upstream A is expired");
        }

        // 5. Write-time supersede + cascade: link C supersedes A, then verify C -> A and B both stale!
        DependencyRequest link_ca;
        link_ca.action = "link";
        link_ca.from_node_id = oid_c;
        link_ca.to_node_id = oid_a;
        link_ca.kind = "supersedes";
        link_ca.reasoning = "New 14-day refund policy supersedes 30-day policy";
        check(store_dependency(store, link_ca, &out, &err), "link C supersedes A");
        // C is still candidate -> A stays verified until operator approves C.
        check(read_node_status(client, db_name, oid_a) == kStatusVerified &&
                  read_node_status(client, db_name, oid_b) == kStatusVerified,
              "candidate superseder does not prematurely stale A or B");

        StatusJudgment verify_c{kJudgmentCommand, oid_c, kStatusVerified, "operator approved 14-day policy"};
        JudgmentReceiptOut jr_c;
        check(store_set_status(store, verify_c, &jr_c, &err), "verify C");
        check(jr_c.cascaded_stale == 2, "verifying C cascaded stale to both A and dependent template B");
        check(read_node_status(client, db_name, oid_a) == kStatusStale &&
                  read_node_status(client, db_name, oid_b) == kStatusStale,
              "both superseded policy A and quoting template B transitioned to stale");

        drop_db();
    } catch (...) {
        drop_db();
        store_close(store);
        mongoc_client_destroy(client);
        throw;
    }

    store_close(store);
    mongoc_client_destroy(client);
}
#endif

}  // namespace

int main() {
    try {
        protocol_tests();
        bfs_tests();
        contradiction_tests();
#if defined(GODBRAIN_HAVE_MONGOC)
        const char* uri = std::getenv("MONGODB_TEST_URI");
        if (uri && *uri) {
            mongo_tests(uri);
            std::cout << "cpp_dependencies: PASS (offline + mongo)\n";
            return 0;
        }
#endif
        std::cout << "cpp_dependencies: PASS (offline)\n";
        return 0;
    } catch (const std::exception& ex) {
        std::cerr << "cpp_dependencies FAIL: " << ex.what() << "\n";
        return 1;
    }
}
