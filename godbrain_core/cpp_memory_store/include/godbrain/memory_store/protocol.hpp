#pragma once

#include <cstddef>
#include <map>
#include <string>
#include <vector>

namespace godbrain::memory {

constexpr std::size_t kMaxInputBytes = 15u * 1024u * 1024u;
constexpr const char* kDefaultExtractorID = "Librarian-CPP";
constexpr const char* kJudgmentCommand = "set_status";
constexpr const char* kStalePinsCommand = "stale_pins";
constexpr const char* kRecordSkillRunCommand = "record_skill_run";
constexpr const char* kPromoteSkillCommand = "promote_skill";
constexpr const char* kQuerySkillsCommand = "query_skills";
constexpr const char* kStatusCandidate = "candidate";
constexpr const char* kStatusVerified = "verified";
constexpr const char* kStatusRejected = "rejected";
constexpr const char* kStatusStale = "stale";
constexpr const char* kSkillRunPassed = "passed";
constexpr const char* kSkillRunFailed = "failed";
constexpr int kMinJudgmentReason = 4;
constexpr int kMaxJudgmentReason = 2048;
constexpr int kMaxExtractedSkills = 8;

enum class CommandKind {
    Ingest,
    SetStatus,
    StalePins,
    RecordSkillRun,
    PromoteSkill,
    QuerySkills,
    Evidence,
    Shelf,
    Dependency,
};

struct Provenance {
    std::string source_id;
    std::string source_type;
    std::string source_hash;
    std::string language;
    std::string prompt_hash;
    std::string model_id;
    std::string model_hash;
    double llm_temperature = 0;
};

struct Claim {
    std::string claim_id;
    std::string type;
    std::string content;
    double confidence = 0;
    std::vector<std::string> evidence_spans;
};

struct DocumentMetadata {
    std::string source_label;
    std::string display_name;
    std::string file_sha256;
    std::string content_sha256;
    std::string extraction_method;
    std::vector<std::string> languages;
    std::string backend;
    std::string backend_version;
    int chunk_count = 0;
    bool has_ocr_confidence = false;
    double ocr_confidence = 0;
};

struct SourceChunk {
    int index = 0;
    int count = 0;
    int start_byte = 0;
    int end_byte = 0;
    std::string text;
    bool has_confidence = false;
    double confidence = 0;
};

struct SkillExtracted {
    std::string name;
    std::string content;
    std::string task_kind;
    std::string framework;
    std::string verification_profile;
    std::vector<std::string> required_inputs;
    std::vector<std::string> procedure;
    double confidence = 0;
    std::vector<std::string> evidence_spans;
};

struct DistillationPayload {
    std::string extractor_id;
    std::string extractor_version;
    std::string schema_version;
    bool degraded = false;
    std::string trust_tier;
    Provenance provenance;
    std::string raw_transcript;
    std::vector<Claim> claims;
    std::vector<std::string> core_concepts;
    std::vector<std::string> opsec_candidates;
    std::vector<SkillExtracted> skills_extracted;
    bool has_document = false;
    DocumentMetadata document;
    std::vector<SourceChunk> chunks;
};

bool validate_document_payload(const DistillationPayload& p, std::string* err);

std::string json_escape(const std::string& s);
std::string skill_procedure_text(const SkillExtracted& skill);
std::string skill_stable_id(const std::string& name, const std::string& content);
bool validate_skill_extracted(const SkillExtracted& skill, std::string* err);
std::string normalize_ws(const std::string& s);
std::string claim_stable_id(const Claim& claim);
std::string kind_stable_id(const std::string& prefix, const std::string& content);
bool parse_evidence_span(const std::string& span, int* start, int* end);
bool validate_evidence_spans(const std::vector<std::string>& spans, const std::string& source, std::string* err);

struct StatusJudgment {
    std::string command;
    std::string id;
    std::string status;
    std::string reasoning;
};

struct StalePinsRequest {
    std::string command;
    std::string sector;
    std::string pin;
    std::string reasoning;
};

struct RecordSkillRunRequest {
    std::string command;
    std::string skill_name;
    std::string origin_node_id;
    std::string fixture_id;
    std::string suite_id;
    std::string verification_profile;
    std::string verification_version;
    std::string environment_hash;
    std::string result;
    std::map<std::string, std::string> checks;
    std::string artifact_hash;
    std::string log_excerpt;
    std::string reasoning;
};

struct PromoteSkillRequest {
    std::string command;
    std::string name;
    std::string content;
    std::string origin_node_id;
    std::string origin_version;
    std::string origin_hash;
    std::string schema_version;
    std::string verification_profile;
    std::string reasoning;
};

struct QuerySkillsRequest {
    std::string command;
    std::string query;
    int limit = 0;
};

struct EvidenceRequest {
    std::string command;
    std::string action;
    std::string id;
    std::string lease_token;
    std::string outcome;
    std::string reason;
    std::string observed_hash;
    std::string successor;
};

struct ShelfRequest {
    std::string action;
    std::string shelf;
    std::string host_id;
    std::string scope = "technical";
    std::string thread_id;
    std::string exclude_thread_id;
    std::string request_id;
    std::string speaker = "operator";
    std::string title;
    std::string text;
    std::vector<std::string> sources;
    std::string query;
    int limit = 8;
};

struct DependencyRequest {
    std::string action;
    std::string from_node_id;
    std::string to_node_id;
    std::string node_id;
    std::string to_hash;
    std::string kind;
    std::string sector;
    std::string reasoning;
    int limit = 20;
};

struct Json;
bool parse_shelf_request(const Json& root, ShelfRequest* request, std::string* err);
bool validate_shelf_request(const ShelfRequest& request, std::string* err);
bool parse_dependency_request(const Json& root, DependencyRequest* request, std::string* err);
bool validate_dependency_request(const DependencyRequest& request, std::string* err);

bool validate_evidence_request(const EvidenceRequest& request, std::string* err);

struct SkillRunLite {
    std::string fixture_id;
    std::string result;
};

struct Route {
    CommandKind kind = CommandKind::Ingest;
    DistillationPayload ingest;
    StatusJudgment judgment;
    StalePinsRequest stale_pins;
    RecordSkillRunRequest skill_run;
    PromoteSkillRequest promote;
    QuerySkillsRequest query_skills;
    EvidenceRequest evidence;
    ShelfRequest shelf;
    DependencyRequest dependency;
};

std::string keccak256_hex(const std::string& bytes);
std::string error_envelope_json(const std::string& error, const std::string& details);

// Read at most kMaxInputBytes+1. empty -> err, oversize -> err.
bool read_capped(const std::string& raw, std::string* out, std::string* err);

bool classify_and_parse(const std::string& json_text, Route* route, std::string* err);
bool validate_pre_ingestion(const DistillationPayload& p, std::string* err);
bool validate_status_judgment(const StatusJudgment& j, std::string* err);
bool validate_stale_pins(const StalePinsRequest& r, std::string* err);
bool valid_os_pin(const std::string& pin);
bool has_mismatched_os_pin(const std::string& content, const std::string& pin);
bool validate_record_skill_run(const RecordSkillRunRequest& r, std::string* err);
bool validate_promote_skill(const PromoteSkillRequest& r, std::string* err);
bool validate_query_skills(const QuerySkillsRequest& r, std::string* err);
bool allowed_status_transition(const std::string& from, const std::string& to);
bool safe_extractor_id(const std::string& id);
// 24 hex characters, the shape of a Mongo ObjectId. A 64-hex stable id is not.
bool looks_like_object_id(const std::string& id);
bool skill_profile_allowed(const std::string& profile);
bool skill_profile_apply_only(const std::string& profile);
bool skill_profile_suite_required(const std::string& profile);
int current_passing_fixture_count(const std::vector<SkillRunLite>& runs);
std::vector<std::string> skill_query_terms(const std::string& query);
int skill_relevance(const std::string& query, const std::string& name, const std::string& content);

int run_self_test();

}  // namespace godbrain::memory
