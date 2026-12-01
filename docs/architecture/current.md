# Currently in place

What ships and is exercised on this host. Tables, routes, and env vars live in
[`reference.md`](reference.md). How to stand it up: [`setup.md`](setup.md).
Index: [`ARCHITECTURE.md`](../../ARCHITECTURE.md).

## Desk

After logon, `Start-GodBrain.ps1` starts whichever of `rag-service`, the
configured mouth, and `godbrain-kernel` actually exist. Watch (`GodBrainWatch`)
calls Heal `-Afk` every five minutes only when manually enabled. Host Heal
never kills a process; Qwen/gym maintenance is opt-in. GodBrain is **not**
an SCM service (CUDA cannot run as LocalSystem). MongoDB is its own Windows
service named `MongoDB`.

`Test-GodBrainDesk.ps1` fail-closes the no-GPU doors after Start.

The desktop panel now launches in its own hidden STA host and returns the
calling shell; Status and Ask use non-overlapping background runspaces.
Qwen-Image progress/receipts and disposable workers avoid freezing the GUI
or retaining native model memory after completion.

Ask defaults to **Research (read-only)**, with explicit Answer/Research/Fix
modes. Research checks normalized tool names and arguments even during YOLO,
retains bounded observations, and can inspect native ACLs and first-party
Microsoft documentation without a paid search API. Incomplete answers have
one bounded recovery; receipts describe attempts, not verified conclusions.
Mixed text/screenshot attachments use strict decoding, CPU OCR and serial
source-window analysis without model tools or file edits. Hashes and coverage
are recorded as candidate evidence, not proof of semantic correctness.
See the [Desk guide](../desk-menu.md) for limits and recovery behavior.

## Phone Desk and explicit mobile actions

One static mobile page and a separate read-only listener inside the C++
kernel (`127.0.0.1:8085`) provide model/profile/VRAM, RustDesk, Tailscale, SSH
and compact core status. Private Tailscale Serve supplies owner identity over
a TCP channel verified against its installed SYSTEM service/worker;
no browser bearer or public Funnel. Opening/refreshing never starts or repairs
anything, and invalid/stale data cannot be current readiness.

SSH remains the explicit command door on iPhone/Android; RustDesk supplies the
interactive desktop. `Start-RustDesk.ps1` verifies the enabled SYSTEM backend,
not just a GUI, and can restore only a missing installed service entry.
See [`phone-control.md`](../phone-control.md) for commands, iOS success/error
branching, Android parity, permissions and recovery limits.

## Mouth (`:8888`, legacy `:8000`)

One GPU generate slot. Desk default is Qwen 3.8 27B EXL3 3.5bpw on `:8888`,
started by `paper-godbrain\Start-Qwen.ps1`; `Stop-Qwen.ps1` and `Ask-Qwen.ps1`
are the canonical local kit doors. Old PaperQwen filenames forward for
compatibility; the kit directory/cache have not moved. Drafting is selectable
(`None` default, `Mtp`, `Ngram`). The paused legacy mouth is bartowski Gemma
12B IT **Q6_K_L** via
`llama-server` **with MTP** when the bartowski draft GGUF exists
(`scripts/Start-LlamaServer.ps1`; `-NoDraft` disables). Hauhau/official QAT
MTP is not this draft. Soak: `scripts/Invoke-MtpSoak.ps1`.
Ordinary unpaused Heal can kick that door, not Colibri. AFK Heal never starts
it. `-Obliterated` loads the local
OBLITERATUS Gemma 4 12B v2 Q8_0 (Q6_K is not on the Hub); named GO, not the
Watch default. `-Agentic` loads the local yuxinlu1 Gemma 4 12B v2 Q6_K
coding/tool gym; same rule. A GLM MoE snapshot (5.2-uncensored on
disk, or a later 5.3 GGUF) is **research**: RAM-offload, named GO, never the
thing `/brief` cold-starts. One card in the slot (4080 now; 3090 when the 4080
leaves) does not make GLM the default. `logs/mouth.txt` says which engine is up.

Galaxy chat POSTs the live OpenAI door (`/v1/chat/completions`). If `:8000` is
down the kernel **refuses** to cold-spawn a 16 GB snapshot. Heal/status may kick
`scripts/Start-LlamaServer.ps1` (skip CS2, skip a loading server, 5 min cooldown) and
report `llama=starting`.

Librarian uses that same mouth. It does not hold VRAM. It does not cold-spawn
Colibri unless `GODBRAIN_LIBRARIAN_SPAWN=1`. The Colibri React workshop is not
the GodBrain operator UI.

## C++ kernel (`:8083`)

Canonical privileged boundary. Serves Galaxy, retrieves committed Golden
Records from `:8084`, talks to the mouth, and dispatches `command_type`
requests that carry `Authorization: Bearer` plus, for high-risk commands, a
non-empty `reasoning` string.

Ordinary loopback GET glances stay unauthenticated. Chat writes fail closed when no API token is configured. `/yolo` duration and off, `/verify`, and `/reject` use that bearer when a token is set. YOLO lives in process memory and ignores `logs\tool-yolo.json`. A tool omitted from that turn's schema, including an alias, is not executed and writes no audit line. Privileged
PowerShell (`execute_godbrain_script`, `propose_sovereign_architect_change`) is
an intentional high-risk capability, not a sandbox. Surgery runs `pwsh` with a
60s wait, capped concurrent pipes, and explicit job/process kill on timeout.
If Job Object setup fails it still terminates the `pwsh` it created.
Model-agnostic loopback-only execution (`priv_exec.h`: `POST /api/exec`,
`/api/exec/lease`, `/api/exec/approve`, read-only `GET /api/exec/status`;
PowerShell helpers in `scripts\GodBrain-PrivExec.ps1`) runs `pwsh`/`cmd` at
`user`, `admin` (`wsudo -A -w` / `MinSudo`), or `ti` (`wsudo -T -w`) with
bearer auth, mandatory `reasoning`, minimal catastrophe guardrails, and
`logs\priv-audit.jsonl` logging. Elevated `admin`/`ti` runs require either an
in-memory lease bounded by `minutes` and/or `max_runs` or 1-shot SHA-256
ticket approval. `/api/aai` exposes `exec_host` only on explicit per-call
opt-in (`allow_exec: true` / `aai -AllowExec`) and cannot self-approve. Chat advertises OpenAI `tools` to llama-server (`--jinja`). Gemma 4 native
`tool_calls` / `tool_responses` are executed by the kernel. Copilot MCP is
not a runtime on this desk; GodBrain replaces that client. Do not dual-run.
All ordinary chat runners receive bounded current RAG/session evidence
within the same 4 KiB budget, including when previous chat is sent as
history. Complete untrusted-data framing survives clipping; UTF-8 and
sanitizer escape sequences are never split, and clipping is marked.
Llama's optional `logs/where-we-are.md` pointer is escaped inside that
untrusted block only if evidence leaves room; it cannot displace facts.
That is the manual, not an internet majority vote. Explicit Continue still
resumes its prior turn/ledger without a new RAG lookup.
`query_constellation` is an alias of `query_recent_thoughts`. There is no
Node constellation viewer. `*** TOOL` text is a fallback.
Allowlist: FS under `%USERPROFILE%`, `%APPDATA%`, `%LOCALAPPDATA%`,
`%ProgramData%`, `%ProgramFiles%`, `%ProgramFiles(x86)%`, `C:\Tools`,
`C:\Temp\GitHub`, and the GodBrain repo root with every directory under it
(list/read/write/
search/edit/move/mkdir/info/tail), SysInternals console `*64`,
`reg`/`wevtutil`/`logman`/`schtasks` query, always-on `run_pwsh` /
`run_python` / `run_node`. Mutate and `run_elevate` need `/yolo`. No Mongo
shell, no process kill, no Remote MCP. Mouth text is not a general shell.

Filesystem execution resolves the requested spelling, pins every canonical
ancestor against deletion, opens child components relative to retained handles,
rejects substituted reparse components, and validates the actual leaf handle.
Reads consume that handle; mutations,
directory enumeration, repo observation and script launches retain their pins
through use. Explicit in-jail junction paths still work, while recursive native
list/content search skips reparse children and revalidates each opened child.
Content search uses the bounded native matcher, not an unchecked `rg` traversal.
Atomic file writes use random exclusive `CREATE_NEW` staging files, checked
bounded writes/flush, handle-based rename, and handle-only owned-file cleanup.
Unsupported namespaces (including UNC/ADS), oversized paths, sharing conflicts
and failed identity checks fail explicitly rather than reopening unchecked names.
This binds the tool target; always-on interpreters retain OS-user capabilities
and are not a sandbox or a new YOLO-only capability.
`local_path_test.cpp` covers deterministic junction/ancestor substitution,
hard-link staging attacks, ordinary filesystem operations and baseline scripts.

Workspace: canonical SRE records, untrusted Research/Model Evaluations/Discussions,
Sources, isolated Personal notes, and bounded Environment context. The assistant
uses the existing chat API; the System glance uses passive snapshots. Root and
legacy Galaxy URLs redirect to Workspace. Brave talks to the same loopback API.

`GET /api/status` `host_record` is the Windows host inventory card (`os_pin=`
present, not a Playbook).

## Shared working memory

The native Memory Store has separate immutable `discussion_messages` and
`research_notes` collections. These are **untrusted continuity**, not Golden
Records, and never write the canonical ingestion or RAG projection collections.
Host, shelf, scope and request identity bind idempotent posts; a retry with
different content fails. Personal and technical retrieval stay separate.
This C++-only extension leaves the existing shared C++/Go ingestion wire
contract unchanged.

Bearer-authenticated `/api/index` accepts exactly `{}` and records a bounded,
timestamped target-host hardware/capability snapshot in the research shelf,
with an atomic local cache. It does not start a model, rebuild RAG or grant
capabilities. `/api/context` composes at most 4 KiB of UTF-8 with complete
untrusted framing from that snapshot and relevant working/verified references.
Missing or corrupt required context fails explicitly instead of pretending
to recall. Stored capability text is not a live authorization or readiness probe.
`/api/shelf` and `/api/shelf/schema` expose bounded records and their contract;
none of these routes is exposed by Phone Desk.

Authenticated ordinary kernel chat and Desk Research paths retrieve this
shared context after an explicit index. Attachment/file/vision research saves
bounded handoffs with source references, not original attachment archives.
The standalone `scripts\Invoke-LocalLLM.ps1` client uses the same context and
saves its plain-text turn; it never starts a model or executes an answer.
`-NoSharedMemory` and leading `No tools` retain a stateless path. Failed saves
are explicit. Private client histories are not imported automatically, and
remembering a result does not verify it or resume a long-running task.

## Alexandria (`:8084` + Mongo)

Mongo is the vault. Raw sources are immutable. Chat and Galaxy read committed
Golden Records through `rag-service`, never by querying `nodes` from C++.
Start/Heal prefer `build\cpp_memory_store\Release\rag-service.exe`; Go
`godbrain_core\memory_store` is rollback.

Librarian extracts **claims**, not a recap, and writes only
`trust_tier=candidate` through `memory-store.exe`. Contradictions and open
questions stay candidate. **Ingest** keeps sectors apart (do not dump Abrams
hardware into a Windows SRE digest unless the operator asks). Oracle **search**
is verified-only and does not lock a sector unless the caller sends one; b-line
on this host is still Windows SRE / OS-network, not tanks.
`/verify` and `/reject` are the human door
for playbooks and fights. `rejected` is terminal. Content never changes; only
status does. Every valid `/observe` reconciles verified `windows-sre` cards with
a different pin to `stale` (not deleted), even after a missing/unchanged disk
checkpoint or a previous interrupted sweep. Already-stale mismatches remain
available for projection repair.

Host inventory (`/observe`) auto-verifies the live pin only after successful
Windows build reads. Missing EditionID/CurrentBuild/UBR cannot become a
fabricated `unknown/0.0` pin; a successfully read UBR=0 remains valid. Failed
reconciliation or checkpoint writes return errors rather than successful
maintenance. The checkpoint is written after reconciliation, ingestion and
the existing explicit judgment result.
Ordinary chat reads its hostname independently; an unavailable build sensor
still blocks observation/applicability, but not RAG-free advisory, file or edit
requests merely constructing the Oracle prompt.
`POST /api/truth` retains caller `host_fact`, `doc_fact` and `playbook` prose
as **candidate**. A quote/probe match is not proof of that prose. A passing
check instead ingests a separate canonical `truth-observation-v1` assertion
as candidate and verifies that assertion through the existing judgment door.
The response keeps the caller's `stable_id`, `trust=candidate` and
`promoted=false`; a nested `assertion` contains the separately verified
observation ID, content, profile, checker version, source hash and judgment.
`check_status` is `matched`, `not_matched` or `not_applicable`. Clients must
not treat `quote_matched` or `probe_ok` as caller-claim verification.

Document assertions establish exact, case-sensitive quote presence in the
complete source after the stated tag/ASCII-whitespace normalization, not the
truth of the quote or a procedure's effectiveness. URLs preserve queries,
drop fragments and permit only default-port HTTPS Learn/support hosts without
credentials. The fetch disables redirects, accepts HTTP 200 only, bounds reads
to 1,500 KiB, checks Content-Length when supplied and fails on read errors,
premature EOF, timeout or unsupported/non-UTF-8 text. The response
body must validate as UTF-8 even when Learn omits a charset declaration;
an explicit unsupported charset is rejected. The immutable
`raw_transcript` retains the complete fetched body, URL, content type,
observation and checker version; the canonical observation binds both the raw
body and normalized-text Keccak hashes. This is a source-byte version, not a
claim that the publisher assigns a version or that the page remains current.

Host assertions describe only the successful allowlisted read, with a confirmed
OS pin, rechecked immediately after the probe. Changed, invalid or unavailable
post-probe pins fail before any candidate or assertion is written.
Registry strings/DWORDs compare exact unexpanded values (UTF-8 strings
are not stripped to ASCII); SCM observations preserve pending/paused states.
AppX checks describe the exact matching registry subkey, including whether it
came from the deprovisioned root, **not** installed-package readiness. File
checks describe a non-directory entry, not its contents, and recheck the final
handle target against the allowlist. Missing/inaccessible/oversized reads
return explicit errors, never purported verified absence. A successful read
that does not match `expect` retains only the caller candidate.

Candidate ingestion uses the existing strict C++/Go envelope and legacy
Keccak source hashing. Complete evidence spans, checker identity and canonical
content are immutable. Embedded observation JSON uses compact ASCII with
significant spaces escaped, preserving exact values through both stores'
claim-content whitespace normalization. Assertion source/run identity also
binds the normalized sector: identical evidence in another sector cannot reuse
a committed run that lacks that sector's node. Auto-verifiable assertion sectors
must be ASCII; non-ASCII sectors fail before source reads or persistence because
C++ and Go do not share Unicode case/whitespace normalization. This does not
restrict Unicode observation values, paths, names or evidence, or change the
ingestion wire schema. Identical evidence and canonical
sector reuse source/node identities even if caller prose changes; changed source
bytes change the evidence identity.
Ingestion/projection or judgment failures fail the request; already-written
candidates remain available for idempotent retry, not automatic rollback or
success. No legacy cards are silently reclassified. No model pass or GPU is
involved in these assertion checks.

### Autonomous source maintenance

Authenticated loopback `POST /api/evidence` accepts only `{}` and runs bounded
serial work in the existing Heal/kernel loop. `GET /api/evidence` reports
maintenance counts and at most eight deduplicated incidents. No model, service
starter, new daemon or paid API is required for a recheck.

The first maintenance tick persists a versioned policy cutover; before cutover
readers preserve their prior behavior. After it, verified technical retrieval
also requires current maintenance evidence. Automatic provenance discovery scans
32 nonpersonal verified canonical nodes at a time with a durable wrapping cursor.
`evidence_checks` stores exact node/version/content-hash and source/run bindings,
leases, next-check times and failure state. `evidence_check_runs` retains
append-only results. Neither is a substitute for immutable sources or judgment.

Document checks expire after 24 hours, host checks after 15 minutes, with renewal
scheduled halfway through. Exact source/probe changes cannot refresh an old
version. A changed supported observation can produce a separately ingested and
judged exact observation; caller interpretations remain candidates. Legacy
inventory and exact-body Learn/Support provenance are onboarded automatically.
Unsupported evidence is not guessed current or deleted.

Checks use expiring leases and compare-and-swap completion. Repeat deliveries
are idempotent; late workers cannot replace newer checks. Failures use bounded
1/2/4/8/16-minute retries, escalate after six attempts and continue daily recovery.
Crashes cannot keep work leased forever. Incidents group by reason/source instead
of making every historical card an operator approval chore.
Due jobs with an already checked host/document source profile are claimed before
the unsupported backlog, preserving due-time/ID order within each cohort.
Priority does not refresh a proof or bypass due times, active leases or retries.
Unsupported recovery still runs when no supported job is due; unseen or rebound
sources still require their first actual check.

Both native and Go rollback search/document/graph and skill paths enforce the
same policy. Current canonical identity, status, sector, committed linkage,
complete-content hash, proof pointer, checker version and expiry must match.
Candidate queries filter temporal eligibility before lexical/vector limits,
then recheck full authority before returning results; old high-score versions
cannot consume the entire candidate budget.
Historical document/graph reads show a temporal `stale` status without rewriting
the original node/judgment; expired technical search hits and procedures are
withheld. Process/session origins inherit canonical revalidation, and Continue
rechecks cached procedures. Freshness is not a creation-time ranking score.

This is not a continuous research crawler or semantic conflict adjudicator.
The bounded discovery/curation increment below is separate; unsupported
interpretations cannot be upgraded just to avoid an exception.

### Local primary-source discovery and curation

Authenticated loopback `POST /api/research` accepts only an optional boolean
`inference`; it never accepts caller-selected URLs, prompts or verdicts.
`GET /api/research` is a no-GPU frontier/incident glance with historical
qualification results, not a claim of current runner readiness. These doors
are not exposed through the phone or Tailscale write surfaces.

The existing Heal loop searches three fixed public Windows-SRE topics through
the free Learn search endpoint, one five-result page per hour. Only canonical
English Windows Learn paths enter the 64-entry frontier. Search snippets and
remote pagination links are not evidence; no host/private query reaches search.
One due source is processed per tick. Complete source reads, whole normalized
text (24,000-byte limit) and up to five complete current canonical references
(16,000 bytes combined) are required; oversized/incomplete input fails explicitly.
Comparison is against that bounded reference set, not proof of corpus-wide novelty.

Curation uses only the existing idle local mouth, serially under the kernel
generate-slot guard, with no tools, thinking, cold start or paid API. CS2 holds,
busy/unhealthy mouths and conflicting model listeners prevent inference.
AFK supplies `inference=false`: discovery only, no page curation or vault writes.
Before real curation, the current runner must pass eleven protected selection,
paraphrase, extension, conflict, question, irrelevance and injection fixtures.
Qualification binds the fixture/prompt hash and runner PID/start-time/model,
expires after six hours, and is rechecked after replacement. Only a passing
qualification is cached; failures retry on the existing bounded frontier path.
Pinned Windows-SRE references must also match the live Windows pin before
curation; unpinned documents do not require a pin probe. Each completion
rechecks process and model identity. Compact per-request reference labels resolve
only through the native canonical-ID table; the model cannot invent database IDs.

Exact bounded source sentences become the existing separately checked
quote-presence observations, not verified semantic interpretations. Duplicates
and irrelevant material add no record. Unresolved conflict/question candidates
retain complete immutable source/reference evidence and a source-hash link to
the planned observation. Their acknowledged commit precedes observation
verification, so a partial publication cannot hide a lost conflict behind its
own newly verified duplicate. Those candidates never receive automatic judgment.
Their embedded relation text uses lossless ASCII JSON encoding before either
store normalizes claim whitespace. Relation extractor version `1.0.1` separates
that rendering from earlier ingestion runs without changing frontier schema.
`TestResearchRelationEncodingParity` accepts `GODBRAIN_RESEARCH_RELATION_FIXTURE`
from `research_curation_test --relation-document`, plus the disposable MongoDB
and native/Go test executables. It reproduces old Unicode-ID divergence, then
checks corrected identity, quote preservation, candidate status and retry reuse.

The ignored `research-frontier.json` is atomically checkpointed before external
work. Source and canonical-reference hashes invalidate cached decisions;
unchanged evidence avoids repeated generation. Failed stages remain retryable
at 1/2/4/8/16 minutes, then daily, with at most eight grouped exhausted-recovery
incidents. An interrupted worker retains its attempt. This introduces no Mongo
schema, stdin protocol, new service or automatic host-policy authority.

`scripts\Test-JarvisLoop.ps1` includes deterministic offline loop, transport and
publication-boundary tests. `-LiveResearch -ResearchPort 8888` explicitly runs
the real protected suite against an already-running model. A mock pass is not
local-model qualification, and passing these fixtures does not establish general
semantic reliability. Deployment requires separate live readiness, authorization
and maintenance receipts; passing source fixtures alone does not establish it.

Galaxy graph links are provenance co-occurrence (`same_source` / `same_run`),
not typed knowledge-graph edges.

Unready RAG is repaired by Heal with `rag-rebuild.exe` (30 min cooldown). Heal
never kills `rag-service`.

## Heal / Watch / SRE

Heal v4: probe TCP then HTTP ready (`rag /health.ready`, mouth `/health`),
start the allowlist, one `flushdns` after a DNS miss, `rag-rebuild` if the
projection is unready, drain one `inbox\*.txt` when the mouth is idle,
quarantine poison files, `POST /api/observe`, bounded `POST /api/evidence`,
`sre_surgeon --diagnose` only
when layer ≠ ok (15 min cooldown). Remember on act/fail as **candidate**.

Normal Heal may not: kill processes, reboot, `tailscale up`, `--ask`, winsock reset,
ip reset, DeviceCleanup, `/release` `/renew`, BIOS, DISM, or registry
cocktails. Those need an explicit operator GO, one named tool per GO.
`nic_tcpip` is detect-only.

## Phone glance (Tailscale)

When `GODBRAIN_API_TOKEN` is set and the adapter has a 100.x address, a second
listener binds on that IPv4. Every Tailscale route needs the bearer, including
GETs. Chat generate is **not** on that door.

Glances: `/brief`, `/heal`, `/sre`, `/pending`, `/last`, `/vram`, `/doors`,
`/desk`, `/last-edit`, `/status`. Writes: `remember`, `librarian`, `observe`,
`truth`, `judge`. `/brief` **first line** is the host glance (`inbox=`, `sre=`,
`next=`, `tail=door/<100.x>` when bound). Extra lines after that clip `last`
Oracle and `edit=` (same residue as `/last` / `/last-edit`). It does not
prepend `logs/where-we-are.md`; that file is the next-loop pointer, not the
phone glance. The iPhone Shortcut should show the first line.

Pending lists candidate Oracle turns, a candidate host card, and newest
unverified Golden Records. It skips `kind=concept` and Heal-loop labels.

## Task evidence and deliberate retention

The tool loop keeps the existing `last-chain.json` status for compatibility,
but `done` means an answer, successful executor flags and bounded current-result
delivery, **not** a verified
task outcome. `/chain` now shows `verify=not_run`. The ledger records separate
`execution` and `verification` objects and never makes a chain skill-promotable.
Ordinary tools cannot supply an independent task-outcome verdict by printing
"verified" or returning exit code zero.
No task-outcome verifier is registered yet: persisted `passed` or promotion
claims are rejected, not accepted as trusted evidence from an editable file.

Each native tool call or legacy TOOL batch records the returned result's byte
count and Keccak-256 before bounded context selection.
These are **metadata only**, not retained stdout or a reconstructable complete
trace. The separate tool-context ledger is bounded to 12,000 bytes and saved
intact for Continue. Whole earlier result groups are explicitly omitted when
needed to retain complete current results. Individually oversized results or
atomic legacy batches are replaced by an explicit omission, with delivery
failure reflected in chain status, never a partial procedure. Serialized state
must also fit the 128 KiB reader bound before replacing the previous ledger.
Up to 128 result rows fit in the latest ledger; omitted counts and
incomplete resumed history are explicit. A stable task ID connects the ledger,
tool audit and bounded, rotating core-event journal; a distinct attempt ID
identifies continuation attempts. Long goals use a full-content hash rather
than the displayed 500-byte goal for identity. Corrupt/unreadable task state
or failed task-evidence writes fail visibly; failed replacement keeps the
previous ledger. Cancellation and saves share one process mutex.

File-tool denials, missing/unreadable files, invalid operations and capped
batches no longer leave `all_ok=true`. An empty readable file remains a
successful read. These executor facts still do not prove the requested result.

Normal Oracle replies stay in the bounded local `last_oracle.json` history,
with `retention=local_only`, instead of automatically becoming Alexandria
candidates. Complete local turns continue as explicitly untrusted session
notes, including after restart; they are not verified RAG. `/last` and
continuation remain local. `/verify last` and `/reject last` deliberately
retain the selected complete turn before the existing authorized judgment.
Explicit `/remember` and ingestion are unchanged. Failed explicit retention
persists `retain_requested` and remains retryable; startup retries only that
intent, never ordinary or incomplete replies. Legacy stored IDs and records
remain intact; legacy unstored replies do not acquire retention intent.
`/pending` lists retained candidates, not all unretained conversation.

The three-entry process cache separates ordinary untrusted notes from
RAG-required references. Boot hydration binds canonical node/stable IDs,
node/schema versions, sector/kind and a Keccak-256 of the full content before
UTF-8-safe snippet clipping. Prompt rendering and session recall copy state
under the mutex, then perform at most three canonical `/v1/document` reads
outside it. Each reference needs a still-verified, nonpersonal, unchanged
origin. Windows SRE records carrying `os_pin=` require every full-content
token to match one successful live sensor read for that batch. Sensor and
origin failures produce omission reasons and permit retry, not cached truth.
An authorized judgment converts a matching saved local note into an
origin-required reference; its first matching read also binds the canonical
version. This is point-in-time validation, not an atomic lease covering later
generation, and it does not establish broader semantic freshness.

Ordinary conversation/operator notes cannot acquire verified authority from
a cached status string and remain usable without RAG. Actual sectors are
preserved; personal notes can appear on their local shelf but never in the
technical prompt. If all references are withheld and no ordinary notes remain,
rendering returns truly empty context so the existing fail-closed gate holds.
File/edit/`No tools` requests bypass session-origin I/O along with RAG search.
`/recall` reports withheld origins without displaying their old snippets.

This is the evidence/retention foundation, not an autonomous learning engine.
Model TaskReview, an improvement backlog and gated self-editing are not
implemented here. No extra inference pass or
background model is started. Offline native coverage is in
`scripts\Test-KernelReplies.ps1`, with the wider tool/edit rollback cases in
`scripts\Test-JarvisLoop.ps1`.

## Current skill routing

The built-in `query_godbrain_skills` read tool uses the canonical loopback
`POST /v1/skills` door, not Mongo shell access or another model. It is available
on ordinary tool-enabled hops alongside file tools; `No tools` and speak-only
hops still cannot dispatch it. Technical procedures are directed to this
lookup before reinventing a playbook. The model chooses when to call it;
there is no hidden pre-query or extra generation.

C++ and Go qualify promoted rows again at lookup: the origin must still be
verified, non-personal, content/hash/version-bound and linked to committed
ingestion. The latest run for that skill/origin must pass under the promoted
profile, and broad profiles still need two current distinct passing fixtures.
Later failures withdraw a skill; later passing evidence under the same
profile may keep it eligible. Apply-only, missing and unknown evidence
cannot qualify. These are point-in-time checks, not an execution lease.

Lookup considers at most 100 recent matching promotions, with at most eight
distinct query terms plus the literal phrase. Bounded lexical name/content
relevance ranks before recency; this is not semantic/vector skill search or
an exhaustive catalogue scan. The model gets one full reference, explicitly
untrusted. Procedure identity comes from the actual tool call, not text markers;
quoted tool names cannot trigger repo-map/listing replacement. Whole-result
budgeting preserves references across batches, later hops, persistence and
Continue, or explicitly omits them; oversized context never presents a clipped
procedure. Zero eligible matches is normal; service/protocol failures are
explicit failed tool results. Neither a returned procedure nor a successful
lookup verifies the current task, grants tools, edits production or promotes
new knowledge. Existing stdin and HTTP envelope field names are unchanged.
The kernel and canonical backend must be deployed together; an older running
backend does not acquire these read-time checks from a kernel source change.

Shared C++/Go ranking and eligibility fixtures are
`godbrain_core\testdata\skill_lookup_parity.json`. The native
`cpp_skill_lookup` test requires `MONGODB_TEST_URI` and uses only its own
uniquely named test database; absent that opt-in it is reported skipped.
Never point integration tests at the live vault.

## Local edits and CS2

Galaxy This host shows `Edit: ok` / `Edit: fail` / `Edit: none` from
`last_edit` (missing result is none; `applied=false` or a report without a
successful apply is fail).

`/edit` plans a repo file change, then a second GPU pass applies `*** APPLY`
blocks. `/edit` does not search RAG (the untrusted-notes wrapper jailed the
mouth off APPLY) and does not persist as an Oracle candidate. First pass
gets a window around a marker named in the `/edit` text (not the first
Galaxy glance in the file), not the first 4 KB. Apply skips
an old-text hunk that is not in that excerpt (wrong site, e.g. overlay vs
host-card). A first-pass hunk that misses still gets the second GPU pass. A complete
hunk in the `/edit` message is applied if the mouth
truncates; LF hunks match CRLF files. The second pass uses that same operator-hint excerpt
(including `workspace.html`) and does not replay the truncated first answer
(wrong-site sludge). It is logged under `SECOND` in
`logs/last-edit-plan.txt`. Writes only root `.ps1` / `.cmd` / `.md`, top-level `scripts\*.ps1`,
`docs\*.md`, or `godbrain_core\` (not build / vendor / LLM / archive). Never
git push from the mouth. Apply
records `local-edit-apply-v1` in `logs/last-edit-result.json` and is **not**
enough to promote a skill. A path-selected bounded check
(`powershell-parse-v1`, `kernel-compile-v1`, `memory-store-go-v1`,
`workspace-frontend-static-v1`, legacy `galaxy-html-static-v1`,
`librarian-self-test-v1`) may run after apply;
`check_ok` is recorded separately and still cannot promote.
The kernel profile compiles and links the actual production sources with the
Windows subsystem and `mainCRTStartup` entry point,
rather than accepting nonempty/NUL-free bytes alone. Edited extra translation
units and headers are also compiled, so an unrelated successful build cannot
hide an uncompiled changed file. The automatic path uses
`Test-KernelReplies.ps1 -CompileOnly`: it never runs the model-modifiable
native binaries. Behavioral fixtures remain an explicit CLI gate, not an
implicit grant to execute model-written C++ with host authority.
The explicit gate also links production without the reply fixture's entry
point, and tests unavailable UBR using a copied telemetry source in an isolated
native fixture, without modifying the registry or running the production kernel.
This is scoped compile/link evidence, not proof of task correctness.
A missing compiler, missing runner, compile/link error or the existing
70-second check timeout fails closed and restores the original edit bytes.

Librarian may extract `skills_extracted`; they land as candidate knowledge
nodes (`kind=skill`). `PromoteSkill` requires a verified origin node, a
committed run, matching hash, origin content (not a caller rewrite), and a
passing latest `skill_verification_runs` row for that skill name whose
profile is not `local-edit-apply-v1`. `POST http://127.0.0.1:8084/v1/skills`
returns promoted skills only.

`godbrain_core/skill_lab/` is a gym, not Galaxy. First canvas is a Vite+React
dashboard fixture (`frontend-spa-v1`). `scripts\Verify-SkillLab.ps1` runs
`npm ci` off the GPU under `skill_lab/fixtures`, fails without a lockfile
or README (Brief, Stack, Run, Check, Not Galaxy), and does not mark the
skill promotable. Stack pick is `stack-policy.json` (SPA → Vite; GodBrain
UI is the native-served static Workspace). Not a kernel factory.

`Start-CS2.ps1` persists a manual hold, pauses gym training, disables
Watch/Logon/CS2-backup, stops identified EXL3/image/legacy model runtimes
and their launchers/watchdogs, disconnects Tailscale, launches Steam app
730 and returns. Nothing restarts after game exit. Desk Model/Gym/Watch
Start clears the hold after CS2 closes; gym training needs its own Resume.
Tailscale Start reconnects the existing node. Watch is enabled manually
for AFK use and installs disabled by default. Never logout, `--reset`, or
uninstall Tailscale.

AFK Watch is one operator-controlled loop. Host-only Heal `-Afk` can restart
existing Tailscale/RustDesk service/app, reconnect the existing tailnet node
with a bounded 10-second `up`, and recover Mongo/RAG/kernel while respecting
desk hold files. It does not start models or extract inbox text. Qwen/gym
maintenance is opt-in through the desk checkbox or `-WithGym`; it preserves
durable crash/CUDA latches and one GPU slot. The old overnight watchdog is a
forwarding door into the same mutex-protected loop, not another host process.
AFK skips the legacy status/brief desk check and `/api/brief` refresh because
those kernel routes can cold-start llama. Host probes/readiness remain its
verifier. Failed continuous ticks are reported and retried after 15 seconds.

`godbrain_core/reclaim11/` is a WPF kit (Reclaim11), not Heal and not
Galaxy. Pack A = Defender / PPL / Sense / AppID. `WdBoot` stub is refused
when Secure Boot is on. Prep media is a WinPE ISO (`scripts\New-Reclaim11WinPeIso.ps1`,
ADK 10.1.26100.2454) that **parks** catalog `.sys` (does not copy a
usermode EXE over a driver), stubs usermode images, and writes
`Windows\reclaim11-winpe.log` plus the kit copy `C:\Reclaim11\reclaim11-winpe.log`.
Scan unlocks Safe cleanse, killing blows, and Grim Reaper when that file is
JSON and its id starts with `reclaim11-winpe`. Dead services do not unlock
them. Killing blows (IFEO + `sc delete` pack A) require that receipt.
Never BFE / `mpssvc` / `FltMgr`. VMware ISO before a
physical USB. Check: `scripts\Test-Reclaim11.ps1` on a VM.

## Also in the tree, not the Jarvis path

Go and Rust routers on `:8082`, paper/read-only market tools, and the Foundry
contracts tree exist as experimental code. This desk does not run them as the
operator UI. See [`future.md`](future.md).
