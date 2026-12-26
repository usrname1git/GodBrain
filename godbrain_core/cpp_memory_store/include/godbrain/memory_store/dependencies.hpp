#pragma once

#include "godbrain/memory_store/protocol.hpp"

#include <cstddef>
#include <map>
#include <string>
#include <vector>

struct _mongoc_client_t;

namespace godbrain::memory {

constexpr const char* kDependencySchemaVersion = "node-dependency-v1";
constexpr int kMaxDependencyDepth = 4;
constexpr std::size_t kMaxDependencyCascadeNodes = 256;
constexpr std::size_t kMaxDependencyReadNodes = 64;
constexpr int kMaxContradictionScan = 200;

struct ClaimComparison {
    bool contradicts = false;
    std::string reason;
};

// Pure offline helpers (no MongoDB required).
ClaimComparison compare_claims_for_contradiction(
    const std::string& candidate_content, const std::string& verified_content);

std::vector<std::string> compute_transitive_dependents(
    const std::string& root_id,
    const std::map<std::string, std::vector<std::string>>& reverse_edges,
    int max_depth = kMaxDependencyDepth,
    std::size_t max_nodes = kMaxDependencyCascadeNodes);

bool dependency_command(
    _mongoc_client_t* client,
    const std::string& db_name,
    const DependencyRequest& request,
    std::string* output,
    std::string* error);

// Read-time transitive gate: returns *current = false if any upstream
// `quotes`/`depends_on` dependency (bounded BFS) is missing, non-verified,
// hash-mismatched, superseded by a verified successor, or temporally stale.
bool dependencies_current(
    _mongoc_client_t* client,
    const std::string& db_name,
    const std::string& node_id,
    bool* current,
    std::string* error);

// Write-time cascade: marks currently-verified transitive dependents `stale`
// (recording node_judgments + syncing rag_documents).
bool dependency_cascade_stale(
    _mongoc_client_t* client,
    const std::string& db_name,
    const std::string& source_node_id,
    const std::string& trigger_reason,
    int* cascaded_count,
    std::string* error);

// When a node becomes verified, any currently-verified target it `supersedes`
// transitions to `stale` and cascades to its transitive dependents.
bool dependency_apply_supersedes(
    _mongoc_client_t* client,
    const std::string& db_name,
    const std::string& successor_node_id,
    int* cascaded_count,
    std::string* error);

// Ingest-time deterministic contradiction sweep: compares a newly staged
// non-personal claim against verified nodes in the same sector and records
// append-only `contradicts` edges without modifying or overwriting either node.
bool dependency_flag_ingest_contradictions(
    _mongoc_client_t* client,
    const std::string& db_name,
    const std::string& new_node_id,
    const std::string& sector,
    const std::string& content,
    int* flagged_count,
    std::string* error);

}  // namespace godbrain::memory
