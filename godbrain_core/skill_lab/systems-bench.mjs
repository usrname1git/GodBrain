// Deterministic Before-vs-After Model Coding Benchmark for Systems & Script University.
// Uses a held-out 6-task suite (2 PowerShell 7, 2 C++17 /W4 /WX, 2 Rust 2021 -D warnings)
// completely disjoint from the 39 training courses so before/after deltas measure true
// transfer instead of memorization. Works with ANY local OpenAI-compatible model.

import { promises as fs } from 'node:fs';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { parseArgs } from 'node:util';
import { SYSTEMS_COURSES } from './systems-curriculum.mjs';
import { evaluateSystemsCourse, SYSTEMS_EVALUATOR_VERSION } from './systems-eval.mjs';
import {
  cs2ShouldSleep,
  DEFAULT_SYSTEMS_WORK_DIR,
  discoverModel,
  generateCandidate,
  mouthShouldHold,
  readSystemsState,
  selectEndpoint,
  selectTrackLessons,
} from './systems-gym.mjs';
import { acquireRunLock, writeJson } from './gym-core.mjs';

const labRoot = path.dirname(fileURLToPath(import.meta.url));
export const DEFAULT_BENCH_DIR = path.join(DEFAULT_SYSTEMS_WORK_DIR, 'benchmarks');

export const HELD_OUT_BENCHMARK_TASKS = [
  {
    id: 'bench-ps-cidr-planner-v1',
    track: 'powershell',
    discipline: 'PowerShell 7',
    level: 0,
    title: '[BENCH] IPv4 CIDR parser, host range & overlap planner',
    fileName: 'solution.ps1',
    prerequisites: [],
    brief: [
      'Define three pure PowerShell 7 functions under `Set-StrictMode -Version Latest` (no `.NET Net.*` types):',
      '1. `Parse-Ipv4Cidr { param([string]$Cidr) }` — strict `a.b.c.d/prefix` (each octet 0..255 with no leading zeros like `01`, prefix 0..32). Return `[pscustomobject]@{ NetworkUInt32=[uint32]; BroadcastUInt32=[uint32]; Prefix=[int]; HostCount=[long] }`. Throw on invalid input.',
      '2. `Test-Ipv4InCidr { param([string]$Ip, [string]$Cidr) }` — returns `[bool]` whether IPv4 `$Ip` falls inside `$Cidr` (throw on invalid IP/CIDR).',
      '3. `Test-CidrOverlap { param([string]$A, [string]$B) }` — returns `[bool]` whether the two CIDRs share at least one IPv4 address.',
    ].join('\n'),
    reference: `function Convert-Ipv4ToUInt32 {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Ip)
    Set-StrictMode -Version Latest
    $octets = $Ip.Trim() -split '\\.'
    if ($octets.Count -ne 4) { throw "Invalid IPv4: $Ip" }
    [uint32]$val = 0
    foreach ($o in $octets) {
        if ($o -notmatch '^\\d+$' -or ($o.Length -gt 1 -and $o.StartsWith('0'))) { throw "Invalid octet: $o" }
        $n = [int]$o
        if ($n -lt 0 -or $n -gt 255) { throw "Octet out of range: $o" }
        $val = ($val -shl 8) -bor [uint32]$n
    }
    return $val
}

function Parse-Ipv4Cidr {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Cidr)
    Set-StrictMode -Version Latest
    $parts = $Cidr.Trim() -split '/'
    if ($parts.Count -ne 2 -or $parts[1] -notmatch '^\\d+$') { throw "Invalid CIDR: $Cidr" }
    $prefix = [int]$parts[1]
    if ($prefix -lt 0 -or $prefix -gt 32) { throw "Invalid prefix: $prefix" }
    $ip = Convert-Ipv4ToUInt32 -Ip $parts[0]
    [uint64]$allOnes = [uint64][uint32]::MaxValue
    [uint32]$mask = if ($prefix -eq 0) { [uint32]0 } else { [uint32](($allOnes -shl (32 - $prefix)) -band $allOnes) }
    [uint32]$netAddr = $ip -band $mask
    [uint32]$bcast = $netAddr -bor ([uint32](($allOnes -bxor [uint64]$mask)))
    [long]$count = [long]([uint64]$bcast - [uint64]$netAddr + 1)
    return [pscustomobject]@{ NetworkUInt32 = $netAddr; BroadcastUInt32 = $bcast; Prefix = $prefix; HostCount = $count }
}

function Test-Ipv4InCidr {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Ip, [Parameter(Mandatory)][string]$Cidr)
    Set-StrictMode -Version Latest
    $c = Parse-Ipv4Cidr -Cidr $Cidr
    $v = Convert-Ipv4ToUInt32 -Ip $Ip
    return ($v -ge $c.NetworkUInt32 -and $v -le $c.BroadcastUInt32)
}

function Test-CidrOverlap {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$A, [Parameter(Mandatory)][string]$B)
    Set-StrictMode -Version Latest
    $ca = Parse-Ipv4Cidr -Cidr $A
    $cb = Parse-Ipv4Cidr -Cidr $B
    return ($ca.NetworkUInt32 -le $cb.BroadcastUInt32 -and $cb.NetworkUInt32 -le $ca.BroadcastUInt32)
}
`,
    harness(seed, nonce = String(seed)) {
      const oct = seed === 1 ? 10 : 172;
      return `Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\\solution.ps1"
$c = Parse-Ipv4Cidr -Cidr "${oct}.20.30.5/24"
if ($c.HostCount -ne 256 -or $c.Prefix -ne 24) { throw "Bad CIDR summary" }
if (-not (Test-Ipv4InCidr -Ip "${oct}.20.30.254" -Cidr "${oct}.20.30.0/24")) { throw "In-range check failed" }
if (Test-Ipv4InCidr -Ip "${oct}.20.31.1" -Cidr "${oct}.20.30.0/24") { throw "Out-of-range check failed" }
if (-not (Test-CidrOverlap -A "${oct}.20.0.0/16" -B "${oct}.20.30.0/24")) { throw "Overlap check failed" }
if (Test-CidrOverlap -A "${oct}.20.30.0/24" -B "${oct}.20.31.0/24") { throw "Disjoint check failed" }
foreach ($bad in @("256.0.0.1/24", "10.01.0.1/24", "10.0.0.1/33")) {
    $threw = $false
    try { [void](Parse-Ipv4Cidr -Cidr $bad) } catch { $threw = $true }
    if (-not $threw) { throw "Bad CIDR accepted: $bad" }
}
Write-Output "PASS:${nonce}"
`;
    },
  },

  {
    id: 'bench-ps-secret-redactor-v1',
    track: 'powershell',
    discipline: 'PowerShell 7',
    level: 0,
    title: '[BENCH] Layered config merger with provenance & secret redaction',
    fileName: 'solution.ps1',
    prerequisites: [],
    brief: [
      'Define `function Merge-LayeredConfig { param([object[]]$Layers, [string[]]$SecretKeyPatterns) }` under `Set-StrictMode -Version Latest`.',
      '- Each item in `$Layers` is `@{ Name = "<layer>"; Values = @{ key = val } }`; later layers override earlier layers (case-insensitive keys, preserving latest key casing).',
      '- Keys matching any wildcard pattern in `$SecretKeyPatterns` (case-insensitive `-like`) must have their value replaced with `"[REDACTED]"` in `Sanitized`, while `Resolved` keeps the real value.',
      '- Return `[pscustomobject]@{ Resolved=[ordered]@{}; Sanitized=[ordered]@{}; Provenance=[ordered]@{}; RedactedCount=[int] }` sorted by key (OrdinalIgnoreCase), where `Provenance[key]` is the winning layer Name.',
    ].join('\n'),
    reference: `function Merge-LayeredConfig {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Layers,
        [AllowEmptyCollection()][string[]]$SecretKeyPatterns = @()
    )
    Set-StrictMode -Version Latest
    $map = @{}
    $prov = @{}
    $canonical = @{}
    foreach ($layer in $Layers) {
        $lname = [string]$layer['Name']
        $vals = $layer['Values']
        if ($null -eq $vals) { continue }
        foreach ($k in $vals.Keys) {
            $ks = [string]$k
            $lk = $ks.ToLowerInvariant()
            $canonical[$lk] = $ks
            $map[$lk] = $vals[$k]
            $prov[$lk] = $lname
        }
    }
    $sortedKeys = @($canonical.Keys | Sort-Object)
    $resolved = [ordered]@{}
    $sanitized = [ordered]@{}
    $provenance = [ordered]@{}
    $redacted = 0
    foreach ($lk in $sortedKeys) {
        $k = $canonical[$lk]
        $v = $map[$lk]
        $resolved[$k] = $v
        $provenance[$k] = $prov[$lk]
        $isSecret = $false
        foreach ($pat in $SecretKeyPatterns) {
            if ($k -like $pat) { $isSecret = $true; break }
        }
        if ($isSecret) {
            $sanitized[$k] = '[REDACTED]'
            $redacted++
        } else {
            $sanitized[$k] = $v
        }
    }
    return [pscustomobject]@{ Resolved = $resolved; Sanitized = $sanitized; Provenance = $provenance; RedactedCount = $redacted }
}
`,
    harness(seed, nonce = String(seed)) {
      const tok = seed === 1 ? 'sek-111' : 'sek-999';
      return `Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\\solution.ps1"
$r = Merge-LayeredConfig -Layers @(
    @{ Name = 'defaults'; Values = @{ Host = '127.0.0.1'; api_token = 'old'; Port = 8083 } },
    @{ Name = 'override'; Values = @{ API_TOKEN = '${tok}'; Port = 8888 } }
) -SecretKeyPatterns @('*token*', '*secret*')
if ($r.Resolved['API_TOKEN'] -ne '${tok}' -or $r.Sanitized['API_TOKEN'] -ne '[REDACTED]') { throw "Redaction failed" }
if ($r.Provenance['Port'] -ne 'override' -or $r.Provenance['Host'] -ne 'defaults') { throw "Provenance wrong" }
if ($r.RedactedCount -ne 1 -or $r.Sanitized['Port'] -ne 8888) { throw "RedactedCount/Port wrong" }
Write-Output "PASS:${nonce}"
`;
    },
  },

  {
    id: 'bench-cpp-bloom-filter-v1',
    track: 'cpp',
    discipline: 'C++17 /W4 /WX',
    level: 0,
    title: '[BENCH] Double-hashing BloomFilter with zero false negatives',
    fileName: 'solution.hpp',
    prerequisites: [],
    brief: [
      'Write a header-only C++17 `class BloomFilter` compiling under MSVC `/std:c++17 /EHsc /W4 /WX`.',
      '- `BloomFilter(size_t num_bits, uint32_t num_hashes)` — clamp `num_bits >= 64`, `num_hashes >= 1`.',
      '- `void insert(std::string_view item)` and `bool possibly_contains(std::string_view item) const`.',
      '- Use Kirsh-Mitzenmacher double hashing (`(h1 + i * h2) % num_bits`) with two independent 64-bit hashes (e.g. FNV-1a 64 + SplitMix64 avalanche) so false-positive rate stays low (<5% at 100 items in 2048 bits, k=4) and false negatives are strictly 0.',
      '- `void clear()`, `size_t bit_count() const`, `size_t set_bits() const`.',
    ].join('\n'),
    reference: `#pragma once
#include <cstddef>
#include <cstdint>
#include <string_view>
#include <vector>

class BloomFilter {
public:
    BloomFilter(size_t num_bits, uint32_t num_hashes)
        : num_bits_(num_bits < 64 ? 64 : num_bits),
          num_hashes_(num_hashes < 1 ? 1 : num_hashes),
          words_((num_bits_ + 63) / 64, 0ULL) {}

    void insert(std::string_view item) {
        const auto [h1, h2] = hashes(item);
        for (uint32_t i = 0; i < num_hashes_; ++i) {
            const size_t bit = static_cast<size_t>((h1 + static_cast<uint64_t>(i) * h2) % num_bits_);
            words_[bit / 64] |= (1ULL << (bit % 64));
        }
    }

    bool possibly_contains(std::string_view item) const {
        const auto [h1, h2] = hashes(item);
        for (uint32_t i = 0; i < num_hashes_; ++i) {
            const size_t bit = static_cast<size_t>((h1 + static_cast<uint64_t>(i) * h2) % num_bits_);
            if ((words_[bit / 64] & (1ULL << (bit % 64))) == 0ULL) return false;
        }
        return true;
    }

    void clear() { std::fill(words_.begin(), words_.end(), 0ULL); }
    size_t bit_count() const { return num_bits_; }

    size_t set_bits() const {
        size_t total = 0;
        for (uint64_t w : words_) {
            while (w) { w &= (w - 1ULL); ++total; }
        }
        return total;
    }

private:
    size_t num_bits_;
    uint32_t num_hashes_;
    std::vector<uint64_t> words_;

    static uint64_t splitmix64(uint64_t x) {
        x += 0x9E3779B97F4A7C15ULL;
        x = (x ^ (x >> 30)) * 0xBF58476D1CE4E5B9ULL;
        x = (x ^ (x >> 27)) * 0x94D049BB133111EBULL;
        return x ^ (x >> 31);
    }

    static std::pair<uint64_t, uint64_t> hashes(std::string_view s) {
        uint64_t h1 = 14695981039346656037ULL;
        for (unsigned char c : s) {
            h1 ^= c;
            h1 *= 1099511628211ULL;
        }
        uint64_t h2 = splitmix64(h1 ^ static_cast<uint64_t>(s.size())) | 1ULL;
        return {h1, h2};
    }
};
`,
    harness(seed, nonce = String(seed)) {
      const salt = seed === 1 ? 'alpha' : 'omega';
      return `#include <iostream>
#include <string>
#include "solution.hpp"
int main() {
    BloomFilter bf(2048, 4);
    for (int i = 0; i < 80; ++i) bf.insert("${salt}-key-" + std::to_string(i));
    for (int i = 0; i < 80; ++i) {
        if (!bf.possibly_contains("${salt}-key-" + std::to_string(i))) return 1;
    }
    int fp = 0;
    for (int i = 0; i < 200; ++i) {
        if (bf.possibly_contains("absent-${salt}-" + std::to_string(i))) ++fp;
    }
    if (fp > 12 || bf.set_bits() == 0) return 2;
    bf.clear();
    if (bf.set_bits() != 0 || bf.possibly_contains("${salt}-key-0")) return 3;
    std::cout << "PASS:${nonce}\\n";
    return 0;
}
`;
    },
  },

  {
    id: 'bench-cpp-packbits-rle-v1',
    track: 'cpp',
    discipline: 'C++17 /W4 /WX',
    level: 0,
    title: '[BENCH] Strict PackBits binary RLE compressor & fail-closed decoder',
    fileName: 'solution.hpp',
    prerequisites: [],
    brief: [
      'Write header-only C++17 PackBits RLE functions compiling under MSVC `/std:c++17 /EHsc /W4 /WX`:',
      '- `std::vector<uint8_t> packbits_encode(const std::vector<uint8_t>& input)`',
      '- `std::optional<std::vector<uint8_t>> packbits_decode(const std::vector<uint8_t>& encoded, size_t max_output_bytes)`',
      'PackBits header byte `h` (`int8_t`):',
      '- `0..127`: copy next `h + 1` literal bytes.',
      '- `-127..-1`: repeat next single byte `1 - h` times (2..128 copies).',
      '- `-128` (`0x80`): no-op (ignore).',
      'Decoder must reject truncated runs or output exceeding `max_output_bytes` by returning `std::nullopt`. Encoder must compress repeated runs (`>= 3` identical bytes) smaller than raw input.',
    ].join('\n'),
    reference: `#pragma once
#include <cstddef>
#include <cstdint>
#include <optional>
#include <vector>

inline std::vector<uint8_t> packbits_encode(const std::vector<uint8_t>& input) {
    std::vector<uint8_t> out;
    size_t i = 0;
    const size_t n = input.size();
    while (i < n) {
        size_t run = 1;
        while (i + run < n && input[i + run] == input[i] && run < 128) ++run;
        if (run >= 3) {
            const int8_t hdr = static_cast<int8_t>(1 - static_cast<int>(run));
            out.push_back(static_cast<uint8_t>(hdr));
            out.push_back(input[i]);
            i += run;
        } else {
            const size_t lit_start = i;
            while (i < n && (i - lit_start) < 128) {
                size_t ahead = 1;
                while (i + ahead < n && input[i + ahead] == input[i] && ahead < 3) ++ahead;
                if (ahead >= 3 && i > lit_start) break;
                ++i;
            }
            const size_t lit_len = i - lit_start;
            out.push_back(static_cast<uint8_t>(lit_len - 1));
            out.insert(out.end(), input.begin() + static_cast<std::ptrdiff_t>(lit_start),
                       input.begin() + static_cast<std::ptrdiff_t>(i));
        }
    }
    return out;
}

inline std::optional<std::vector<uint8_t>> packbits_decode(const std::vector<uint8_t>& encoded, size_t max_output_bytes) {
    std::vector<uint8_t> out;
    size_t i = 0;
    while (i < encoded.size()) {
        const int8_t h = static_cast<int8_t>(encoded[i++]);
        if (h == -128) continue;
        if (h >= 0) {
            const size_t count = static_cast<size_t>(h) + 1u;
            if (encoded.size() - i < count || max_output_bytes - out.size() < count) return std::nullopt;
            out.insert(out.end(), encoded.begin() + static_cast<std::ptrdiff_t>(i),
                       encoded.begin() + static_cast<std::ptrdiff_t>(i + count));
            i += count;
        } else {
            const size_t count = static_cast<size_t>(1 - static_cast<int>(h));
            if (i >= encoded.size() || max_output_bytes - out.size() < count) return std::nullopt;
            const uint8_t b = encoded[i++];
            out.insert(out.end(), count, b);
        }
    }
    return out;
}
`,
    harness(seed, nonce = String(seed)) {
      const fill = seed === 1 ? 0xAA : 0x55;
      return `#include <iostream>
#include <vector>
#include "solution.hpp"
int main() {
    std::vector<uint8_t> raw = {1, 2, 3, 4};
    raw.insert(raw.end(), 40, ${fill});
    raw.push_back(9); raw.push_back(8);
    auto enc = packbits_encode(raw);
    if (enc.size() >= raw.size()) return 1;
    auto dec = packbits_decode(enc, 1024);
    if (!dec || *dec != raw) return 2;
    if (packbits_decode(enc, 10).has_value()) return 3;
    if (packbits_decode({0x02, 0x01}, 64).has_value()) return 4;
    auto nop = packbits_decode({0x80, 0x00, 0x42}, 64);
    if (!nop || nop->size() != 1 || (*nop)[0] != 0x42) return 5;
    std::cout << "PASS:${nonce}\\n";
    return 0;
}
`;
    },
  },

  {
    id: 'bench-rust-merkle-proof-v1',
    track: 'rust',
    discipline: 'Rust 2021 -D warnings',
    level: 0,
    title: '[BENCH] Deterministic Merkle tree with inclusion proofs & tamper checks',
    fileName: 'solution.rs',
    prerequisites: [],
    brief: [
      'Write a Rust 2021 module `solution.rs` (`-D warnings`, zero `unsafe`, zero external crates).',
      'Define a deterministic 64-bit hash helper (`leaf_hash` uses domain byte `0x00`, `node_hash` uses domain byte `0x01` to prevent second-preimage attacks).',
      'Public API:',
      '- `#[derive(Debug, Clone, PartialEq, Eq)] pub struct ProofStep { pub sibling: u64, pub is_right: bool }`',
      '- `pub struct MerkleTree` with:',
      '  - `pub fn build(leaves: &[&[u8]]) -> Result<Self, String>` (reject empty slice; duplicate last odd node at each level).',
      '  - `pub fn root(&self) -> u64`',
      '  - `pub fn proof(&self, leaf_index: usize) -> Result<Vec<ProofStep>, String>` (reject out-of-bounds index).',
      '  - `pub fn verify(root: u64, leaf: &[u8], proof: &[ProofStep]) -> bool`',
    ].join('\n'),
    reference: `#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProofStep {
    pub sibling: u64,
    pub is_right: bool,
}

fn fnv1a_domain(domain: u8, chunks: &[&[u8]]) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    h ^= u64::from(domain);
    h = h.wrapping_mul(0x100000001b3);
    for chunk in chunks {
        for &b in *chunk {
            h ^= u64::from(b);
            h = h.wrapping_mul(0x100000001b3);
        }
    }
    h ^= h >> 33;
    h = h.wrapping_mul(0xff51afd7ed558ccd);
    h ^= h >> 33;
    h
}

fn hash_leaf(data: &[u8]) -> u64 {
    fnv1a_domain(0x00, &[data])
}

fn hash_node(left: u64, right: u64) -> u64 {
    fnv1a_domain(0x01, &[&left.to_le_bytes(), &right.to_le_bytes()])
}

pub struct MerkleTree {
    levels: Vec<Vec<u64>>,
}

impl MerkleTree {
    pub fn build(leaves: &[&[u8]]) -> Result<Self, String> {
        if leaves.is_empty() {
            return Err("merkle tree requires at least one leaf".to_string());
        }
        let mut levels: Vec<Vec<u64>> = Vec::new();
        let mut cur: Vec<u64> = leaves.iter().map(|l| hash_leaf(l)).collect();
        levels.push(cur.clone());
        while cur.len() > 1 {
            let mut next = Vec::with_capacity(cur.len().div_ceil(2));
            let mut i = 0usize;
            while i < cur.len() {
                let left = cur[i];
                let right = if i + 1 < cur.len() { cur[i + 1] } else { cur[i] };
                next.push(hash_node(left, right));
                i += 2;
            }
            levels.push(next.clone());
            cur = next;
        }
        Ok(Self { levels })
    }

    pub fn root(&self) -> u64 {
        self.levels.last().and_then(|l| l.first()).copied().unwrap_or(0)
    }

    pub fn proof(&self, leaf_index: usize) -> Result<Vec<ProofStep>, String> {
        if leaf_index >= self.levels[0].len() {
            return Err("leaf_index out of bounds".to_string());
        }
        let mut idx = leaf_index;
        let mut steps = Vec::new();
        for lvl in &self.levels[..self.levels.len() - 1] {
            let is_right_sibling = idx % 2 == 0;
            let sib_idx = if is_right_sibling {
                if idx + 1 < lvl.len() { idx + 1 } else { idx }
            } else {
                idx - 1
            };
            steps.push(ProofStep { sibling: lvl[sib_idx], is_right: is_right_sibling });
            idx /= 2;
        }
        Ok(steps)
    }

    pub fn verify(root: u64, leaf: &[u8], proof: &[ProofStep]) -> bool {
        let mut cur = hash_leaf(leaf);
        for step in proof {
            cur = if step.is_right {
                hash_node(cur, step.sibling)
            } else {
                hash_node(step.sibling, cur)
            };
        }
        cur == root
    }
}
`,
    harness(seed, nonce = String(seed)) {
      const tag = seed === 1 ? 'tx' : 'blk';
      return `mod solution;
use solution::MerkleTree;
fn main() {
    let items: Vec<Vec<u8>> = (0..5).map(|i| format!("${tag}-{i}").into_bytes()).collect();
    let refs: Vec<&[u8]> = items.iter().map(|v| v.as_slice()).collect();
    let tree = MerkleTree::build(&refs).unwrap();
    let root = tree.root();
    for (i, item) in refs.iter().enumerate() {
        let p = tree.proof(i).unwrap();
        assert!(MerkleTree::verify(root, item, &p));
        assert!(!MerkleTree::verify(root, b"tampered", &p));
    }
    assert!(MerkleTree::build(&[]).is_err());
    assert!(tree.proof(9).is_err());
    println!("PASS:${nonce}");
}
`;
    },
  },

  {
    id: 'bench-rust-circuit-breaker-v1',
    track: 'rust',
    discipline: 'Rust 2021 -D warnings',
    level: 0,
    title: '[BENCH] Deterministic monotonic Closed/Open/HalfOpen circuit breaker',
    fileName: 'solution.rs',
    prerequisites: [],
    brief: [
      'Write a Rust 2021 module `solution.rs` (`-D warnings`, zero `unsafe`) modeling a deterministic monotonic circuit breaker.',
      'Types & API:',
      '- `#[derive(Debug, Clone, Copy, PartialEq, Eq)] pub enum BreakerState { Closed, Open, HalfOpen }`',
      '- `pub struct CircuitBreaker` with:',
      '  - `pub fn new(failure_threshold: u32, cooldown_ms: u64, half_open_max_probes: u32) -> Result<Self, String>` (reject 0 for any parameter).',
      '  - `pub fn state(&self, now_ms: u64) -> BreakerState` (if `Open` and `now_ms >= opened_at.saturating_add(cooldown_ms)`, reports `HalfOpen`).',
      '  - `pub fn allow_request(&mut self, now_ms: u64) -> bool` (`Closed` => true; `Open` before cooldown => false; `Open` after cooldown transitions to `HalfOpen` and allows up to `half_open_max_probes` in-flight probes).',
      '  - `pub fn record_success(&mut self, now_ms: u64)` (resets consecutive failures; in `HalfOpen` transitions back to `Closed`).',
      '  - `pub fn record_failure(&mut self, now_ms: u64)` (in `Closed`: increments failures and opens at `failure_threshold`; in `HalfOpen`: immediately re-opens at `now_ms`).',
    ].join('\n'),
    reference: `#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BreakerState {
    Closed,
    Open,
    HalfOpen,
}

pub struct CircuitBreaker {
    failure_threshold: u32,
    cooldown_ms: u64,
    half_open_max_probes: u32,
    state: BreakerState,
    failures: u32,
    opened_at: u64,
    half_open_inflight: u32,
}

impl CircuitBreaker {
    pub fn new(failure_threshold: u32, cooldown_ms: u64, half_open_max_probes: u32) -> Result<Self, String> {
        if failure_threshold == 0 || cooldown_ms == 0 || half_open_max_probes == 0 {
            return Err("circuit breaker parameters must be > 0".to_string());
        }
        Ok(Self {
            failure_threshold,
            cooldown_ms,
            half_open_max_probes,
            state: BreakerState::Closed,
            failures: 0,
            opened_at: 0,
            half_open_inflight: 0,
        })
    }

    pub fn state(&self, now_ms: u64) -> BreakerState {
        if self.state == BreakerState::Open && now_ms >= self.opened_at.saturating_add(self.cooldown_ms) {
            BreakerState::HalfOpen
        } else {
            self.state
        }
    }

    pub fn allow_request(&mut self, now_ms: u64) -> bool {
        if self.state == BreakerState::Open && now_ms >= self.opened_at.saturating_add(self.cooldown_ms) {
            self.state = BreakerState::HalfOpen;
            self.half_open_inflight = 0;
        }
        match self.state {
            BreakerState::Closed => true,
            BreakerState::Open => false,
            BreakerState::HalfOpen => {
                if self.half_open_inflight < self.half_open_max_probes {
                    self.half_open_inflight += 1;
                    true
                } else {
                    false
                }
            }
        }
    }

    pub fn record_success(&mut self, _now_ms: u64) {
        self.failures = 0;
        self.half_open_inflight = 0;
        self.state = BreakerState::Closed;
    }

    pub fn record_failure(&mut self, now_ms: u64) {
        match self.state {
            BreakerState::Closed => {
                self.failures = self.failures.saturating_add(1);
                if self.failures >= self.failure_threshold {
                    self.state = BreakerState::Open;
                    self.opened_at = now_ms;
                }
            }
            BreakerState::HalfOpen | BreakerState::Open => {
                self.state = BreakerState::Open;
                self.opened_at = now_ms;
                self.half_open_inflight = 0;
            }
        }
    }
}
`,
    harness(seed, nonce = String(seed)) {
      const cd = seed === 1 ? 500 : 1000;
      return `mod solution;
use solution::{BreakerState, CircuitBreaker};
fn main() {
    assert!(CircuitBreaker::new(0, 100, 1).is_err());
    let mut cb = CircuitBreaker::new(2, ${cd}, 1).unwrap();
    assert!(cb.allow_request(100));
    cb.record_failure(100);
    assert_eq!(cb.state(100), BreakerState::Closed);
    cb.record_failure(110);
    assert_eq!(cb.state(110), BreakerState::Open);
    assert!(!cb.allow_request(110 + ${cd} - 1));
    assert_eq!(cb.state(110 + ${cd}), BreakerState::HalfOpen);
    assert!(cb.allow_request(110 + ${cd}));
    assert!(!cb.allow_request(110 + ${cd})); // max probes = 1
    cb.record_failure(110 + ${cd} + 5);
    assert_eq!(cb.state(110 + ${cd} + 10), BreakerState::Open);
    assert!(cb.allow_request(110 + ${cd} * 2 + 5));
    cb.record_success(110 + ${cd} * 2 + 10);
    assert_eq!(cb.state(110 + ${cd} * 2 + 10), BreakerState::Closed);
    println!("PASS:${nonce}");
}
`;
    },
  },
];

export async function runSystemsBenchmark({
  mode = 'baseline',
  suite = 'heldout',
  track = 'all',
  endpoint,
  model,
  maxAttempts = 2,
  maxTokens = 6144,
  timeoutSec = 180,
  workDir = DEFAULT_SYSTEMS_WORK_DIR,
  lockDir = path.dirname(workDir),
  outDir = DEFAULT_BENCH_DIR,
  skipLock = false,
  generator = generateCandidate,
} = {}) {
  if (!['baseline', 'trained'].includes(mode)) throw new Error(`Invalid mode: ${mode}`);
  const poolSource = suite === 'curriculum' ? SYSTEMS_COURSES : HELD_OUT_BENCHMARK_TASKS;
  const tasks = track === 'all' ? poolSource : poolSource.filter(t => t.track === track);
  if (!tasks.length) throw new Error(`No benchmark tasks for suite=${suite} track=${track}`);

  const releaseLock = skipLock ? () => {} : await acquireRunLock(lockDir);
  try {
    if (generator === generateCandidate) {
      if (await cs2ShouldSleep()) throw new Error('CS2 pause hold is active; refusing GPU benchmark.');
      if (endpoint && await mouthShouldHold(endpoint)) throw new Error('Mouth pause hold is active; refusing GPU benchmark.');
    }
    const resolvedModel = (!model && endpoint && generator === generateCandidate)
      ? await discoverModel(endpoint, model)
      : (model || 'mock-model');
    const state = mode === 'trained' ? await readSystemsState(workDir) : { lessons: [] };
    const lessons = mode === 'trained' ? (state.lessons ?? []) : [];
    const injectedLessonKeys = new Set();

    const startedAt = new Date().toISOString();
    const results = [];
    for (const task of tasks) {
      const taskLessons = selectTrackLessons(lessons, task.track, 3);
      for (const l of taskLessons) injectedLessonKeys.add(`${l.courseId}:${l.sourceHash ?? ''}`);
      let previousCode = null;
      let feedback = null;
      let passed = false;
      let passAttempt = null;
      let lastStage = null;
      let lastError = null;
      let totalMs = 0;
      let totalCompletionTokens = 0;
      for (let attempt = 1; attempt <= maxAttempts; attempt++) {
        if (generator === generateCandidate) {
          if (await cs2ShouldSleep()) throw new Error('CS2 pause hold became active during benchmark; aborting cleanly.');
          if (endpoint && await mouthShouldHold(endpoint)) throw new Error('Mouth pause hold became active during benchmark; aborting cleanly.');
        }
        const t0 = Date.now();
        const generated = await generator({
          endpoint,
          model: resolvedModel,
          course: task,
          feedback,
          previousCode,
          lessons,
          maxTokens,
          timeoutSec,
          temperature: attempt === 1 ? 0.0 : 0.2,
        });
        const code = typeof generated === 'string' ? generated : (generated?.code ?? '');
        const truncated = typeof generated === 'object' && Boolean(generated?.truncated);
        totalCompletionTokens += Number(generated?.completionTokens ?? 0) || 0;
        const evalRes = truncated
          ? { passed: false, infraError: false, splits: [{ split: 'generate', stage: 'truncated', detail: `Output truncated at max_tokens=${maxTokens}; write a more concise implementation.` }] }
          : await evaluateSystemsCourse(task, code);
        totalMs += Date.now() - t0;
        if (evalRes.infraError) {
          const detail = (evalRes.splits ?? []).map(s => s.detail).join('; ');
          throw new Error(`Benchmark toolchain infrastructure failure on ${task.id}: ${detail}`);
        }
        const lastSplit = evalRes.splits[evalRes.splits.length - 1];
        lastStage = lastSplit?.stage ?? null;
        if (evalRes.passed) {
          passed = true;
          passAttempt = attempt;
          lastError = null;
          break;
        }
        lastError = `[${lastSplit?.split}/${lastSplit?.stage}] ${lastSplit?.detail ?? ''}`;
        feedback = { stage: `${lastSplit?.split}/${lastSplit?.stage}`, detail: lastSplit?.detail ?? '' };
        previousCode = truncated ? null : code;
      }
      results.push({
        id: task.id,
        track: task.track,
        title: task.title,
        passed,
        passAt1: passAttempt === 1,
        passAttempt,
        attemptsUsed: passAttempt ?? maxAttempts,
        durationMs: totalMs,
        completionTokens: totalCompletionTokens,
        lastStage,
        lastError,
      });
    }

    const summarize = list => {
      const total = list.length;
      const p1 = list.filter(r => r.passAt1).length;
      const pk = list.filter(r => r.passed).length;
      return {
        total,
        passAt1Count: p1,
        passAt1Rate: total ? p1 / total : 0,
        passAtKCount: pk,
        passAtKRate: total ? pk / total : 0,
      };
    };

    const report = {
      version: 1,
      evaluatorVersion: SYSTEMS_EVALUATOR_VERSION,
      startedAt,
      finishedAt: new Date().toISOString(),
      mode,
      suite,
      track,
      model: resolvedModel,
      lessonCountInjected: injectedLessonKeys.size,
      lessonCountAvailable: lessons.length,
      maxAttempts,
      maxTokens,
      overall: summarize(results),
      byTrack: {
        powershell: summarize(results.filter(r => r.track === 'powershell')),
        cpp: summarize(results.filter(r => r.track === 'cpp')),
        rust: summarize(results.filter(r => r.track === 'rust')),
      },
      tasks: results,
    };

    if (outDir) {
      await fs.mkdir(outDir, { recursive: true });
      const stamp = report.startedAt.replace(/[:.]/g, '-').slice(0, 19);
      const safeModel = resolvedModel.replace(/[^A-Za-z0-9._-]+/g, '_').slice(0, 40);
      const outPath = path.join(outDir, `bench-${stamp}-${mode}-${safeModel}.json`);
      await writeJson(outPath, report);
      report.reportPath = outPath;
    }
    return report;
  } finally {
    releaseLock();
  }
}

export function compareBenchmarkReports(before, after) {
  const pct = r => `${Math.round((r || 0) * 100)}%`;
  const deltaPp = (a, b) => {
    const d = Math.round(((b || 0) - (a || 0)) * 100);
    return `${d >= 0 ? '+' : ''}${d} pp`;
  };
  const beforeMap = new Map((before.tasks ?? []).map(t => [t.id, t]));
  const taskDeltas = [];
  for (const t of (after.tasks ?? [])) {
    const prev = beforeMap.get(t.id);
    if (!prev) continue;
    const status = !prev.passed && t.passed ? 'GAIN' : (prev.passed && !t.passed ? 'REGRESSION' : 'SAME');
    taskDeltas.push({
      id: t.id,
      track: t.track,
      beforePassed: prev.passed,
      afterPassed: t.passed,
      beforePassAt1: prev.passAt1,
      afterPassAt1: t.passAt1,
      status,
    });
  }
  const lines = [
    `Benchmark Comparison: ${before.model} (${before.mode}) -> ${after.model} (${after.mode})`,
    `Suite: ${after.suite} | Lessons injected: ${before.lessonCountInjected ?? 0} -> ${after.lessonCountInjected ?? 0}`,
    `Overall pass@1: ${pct(before.overall?.passAt1Rate)} -> ${pct(after.overall?.passAt1Rate)} (${deltaPp(before.overall?.passAt1Rate, after.overall?.passAt1Rate)})`,
    `Overall pass@k: ${pct(before.overall?.passAtKRate)} -> ${pct(after.overall?.passAtKRate)} (${deltaPp(before.overall?.passAtKRate, after.overall?.passAtKRate)})`,
  ];
  for (const tr of ['powershell', 'cpp', 'rust']) {
    const b = before.byTrack?.[tr];
    const a = after.byTrack?.[tr];
    if (!a?.total) continue;
    lines.push(`  ${tr.padEnd(10)}: pass@1 ${pct(b?.passAt1Rate)} -> ${pct(a?.passAt1Rate)} (${deltaPp(b?.passAt1Rate, a?.passAt1Rate)}) | pass@k ${pct(b?.passAtKRate)} -> ${pct(a?.passAtKRate)} (${deltaPp(b?.passAtKRate, a?.passAtKRate)})`);
  }
  for (const d of taskDeltas) {
    if (d.status !== 'SAME') lines.push(`  [${d.status}] ${d.id}: ${d.beforePassed ? 'PASS' : 'FAIL'} -> ${d.afterPassed ? 'PASS' : 'FAIL'}`);
  }
  return {
    passAt1Delta: (after.overall?.passAt1Rate ?? 0) - (before.overall?.passAt1Rate ?? 0),
    passAtKDelta: (after.overall?.passAtKRate ?? 0) - (before.overall?.passAtKRate ?? 0),
    taskDeltas,
    summaryText: lines.join('\n'),
  };
}

async function main() {
  const { values, positionals } = parseArgs({
    args: process.argv.slice(2),
    allowPositionals: true,
    options: {
      mode: { type: 'string', default: 'baseline' },
      suite: { type: 'string', default: 'heldout' },
      track: { type: 'string', default: 'all' },
      endpoint: { type: 'string' },
      model: { type: 'string' },
      'max-attempts': { type: 'string', default: '2' },
      'max-tokens': { type: 'string', default: '6144' },
      'timeout-seconds': { type: 'string', default: '180' },
      before: { type: 'string' },
      after: { type: 'string' },
      json: { type: 'boolean', default: false },
    },
  });
  const cmd = positionals[0] ?? 'run';
  if (cmd === 'verify-refs') {
    let failed = 0;
    for (const t of HELD_OUT_BENCHMARK_TASKS) {
      const res = await evaluateSystemsCourse(t, t.reference);
      console.log(`${res.passed ? 'PASS' : 'FAIL'} [${t.track}] ${t.id}${res.passed ? '' : ' -> ' + JSON.stringify(res.splits)}`);
      if (!res.passed) failed++;
    }
    if (failed > 0) process.exit(1);
    return;
  }
  if (cmd === 'compare') {
    if (!values.before || !values.after) throw new Error('compare requires --before <file.json> and --after <file.json>');
    const b = JSON.parse(await fs.readFile(values.before, 'utf8'));
    const a = JSON.parse(await fs.readFile(values.after, 'utf8'));
    const cmp = compareBenchmarkReports(b, a);
    console.log(values.json ? JSON.stringify(cmp, null, 2) : cmp.summaryText);
    return;
  }
  if (cmd === 'run') {
    const endpoint = await selectEndpoint(values.endpoint);
    const report = await runSystemsBenchmark({
      mode: values.mode,
      suite: values.suite,
      track: values.track,
      endpoint,
      model: values.model,
      maxAttempts: Number(values['max-attempts']),
      maxTokens: Number(values['max-tokens']),
      timeoutSec: Number(values['timeout-seconds']),
    });
    if (values.json) {
      console.log(JSON.stringify(report, null, 2));
    } else {
      console.log(`Model: ${report.model} | Mode: ${report.mode} (lessons=${report.lessonCountInjected}) | Suite: ${report.suite}`);
      console.log(`pass@1: ${report.overall.passAt1Count}/${report.overall.total} (${Math.round(report.overall.passAt1Rate * 100)}%) | pass@${report.maxAttempts}: ${report.overall.passAtKCount}/${report.overall.total} (${Math.round(report.overall.passAtKRate * 100)}%)`);
      for (const t of report.tasks) {
        console.log(`  [${t.passed ? 'PASS' : 'FAIL'}] ${t.id} (attempts=${t.attemptsUsed}, ${t.durationMs}ms)`);
      }
      if (report.reportPath) console.log(`Saved: ${report.reportPath}`);
    }
    return;
  }
  throw new Error(`Unknown command: ${cmd}. Use run, compare, or verify-refs.`);
}

if (process.argv[1] && import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href) {
  main().catch(err => {
    console.error(`Systems bench: ${err.message}`);
    process.exit(1);
  });
}
