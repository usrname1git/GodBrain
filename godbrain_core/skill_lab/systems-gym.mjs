// Autonomous Systems & Script University runner (PowerShell 7, C++17 /W4 /WX, Rust 2021 -D warnings).
// Shares the local loopback OpenAI mouth (:8888 / :8000), honors CS2/mouth pauses,
// never touches host config or its own evaluators, and retains verified passing lessons.

import { execFile } from 'node:child_process';
import { createHash } from 'node:crypto';
import { promises as fs } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseArgs, promisify } from 'node:util';
import { SYSTEMS_COURSES, SYSTEMS_PROGRAM, getSystemsCourse } from './systems-curriculum.mjs';
import { evaluateSystemsCourse, SYSTEMS_EVALUATOR_VERSION } from './systems-eval.mjs';
import { acquireRunLock, localEndpoint, readJson, writeJson } from './gym-core.mjs';

const execute = promisify(execFile);
const labRoot = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(labRoot, '..', '..');
export const DEFAULT_SYSTEMS_WORK_DIR = path.join(labRoot, 'work', 'systems');
export const DEFAULT_MAX_COURSE_FAILS = 20;
export const DEFAULT_TUTOR_EVERY = 4;

function sha256(text) {
  return createHash('sha256').update(text, 'utf8').digest('hex');
}

export async function readSystemsState(workDir = DEFAULT_SYSTEMS_WORK_DIR) {
  const def = {
    version: 1,
    programId: SYSTEMS_PROGRAM.id,
    evaluatorVersion: SYSTEMS_EVALUATOR_VERSION,
    status: 'idle',
    updatedAt: null,
    active: null,
    stats: { attempts: 0, passed: 0, failed: 0 },
    courses: {},
    lessons: [],
    lastError: null,
  };
  const state = await readJson(path.join(workDir, 'state.json'), def);
  state.courses ??= {};
  state.lessons ??= [];
  const totals = Object.values(state.courses).reduce((acc, rec) => {
    acc.attempts += rec?.attempts ?? 0;
    acc.passed += rec?.passed ?? 0;
    acc.failed += rec?.failed ?? 0;
    return acc;
  }, { attempts: 0, passed: 0, failed: 0 });
  state.stats = totals;
  return state;
}

export function systemsSummary(state) {
  const courses = SYSTEMS_COURSES.map(c => {
    const rec = state?.courses?.[c.id] ?? {};
    const attempts = rec.attempts ?? 0;
    const passed = rec.passed ?? 0;
    const failed = rec.failed ?? 0;
    const consecutiveFailed = rec.consecutiveFailed ?? (rec.masteredAt ? 0 : failed);
    return {
      id: c.id,
      track: c.track,
      discipline: c.discipline,
      level: c.level,
      specialist: Boolean(c.specialist),
      asan: Boolean(c.asan),
      title: c.title,
      fileName: c.fileName,
      prerequisites: c.prerequisites,
      status: rec.masteredAt ? 'mastered' : (rec.blockedAt ? 'blocked' : (attempts > 0 ? 'in_progress' : 'pending')),
      masteredAt: rec.masteredAt ?? null,
      blockedAt: rec.blockedAt ?? null,
      attempts,
      passed,
      failed,
      consecutiveFailed,
      passRate: attempts > 0 ? passed / attempts : 0,
      lastStage: rec.lastStage ?? null,
      lastError: rec.lastError ?? null,
      tutorDiagnosis: rec.tutorDiagnosis ?? null,
      tutorAt: rec.tutorAt ?? null,
    };
  });
  const masteredCount = courses.filter(c => c.status === 'mastered').length;
  const blockedCount = courses.filter(c => c.status === 'blocked').length;
  const masteredIds = new Set(courses.filter(c => c.status === 'mastered').map(c => c.id));
  const hasEligible = courses.some(c =>
    c.status !== 'mastered' &&
    c.status !== 'blocked' &&
    c.prerequisites.every(p => masteredIds.has(p)),
  );
  const stats = courses.reduce((acc, c) => {
    acc.attempts += c.attempts;
    acc.passed += c.passed;
    acc.failed += c.failed;
    return acc;
  }, { attempts: 0, passed: 0, failed: 0 });
  return {
    programId: SYSTEMS_PROGRAM.id,
    programTitle: SYSTEMS_PROGRAM.title,
    status: state?.status ?? 'idle',
    updatedAt: state?.updatedAt ?? null,
    active: state?.active ?? null,
    totalCourses: courses.length,
    masteredCount,
    blockedCount,
    maxCourseFails: DEFAULT_MAX_COURSE_FAILS,
    programStatus: masteredCount === courses.length ? 'graduated' : (blockedCount > 0 && !hasEligible ? 'needs_review' : 'enrolled'),
    stats,
    lessonCount: (state?.lessons ?? []).length,
    courses,
  };
}

export function pickNextCourse(state, trackFilter = 'all', explicitCourseId = null) {
  if (explicitCourseId) return getSystemsCourse(explicitCourseId);
  const pool = trackFilter === 'all'
    ? SYSTEMS_COURSES
    : SYSTEMS_COURSES.filter(c => c.track === trackFilter);
  const mastered = new Set(
    Object.entries(state.courses ?? {})
      .filter(([, rec]) => Boolean(rec?.masteredAt))
      .map(([id]) => id),
  );
  // Pick unmastered, unblocked courses whose prerequisites are satisfied.
  // Order by fewest attempts first so one struggling course cannot starve other tracks.
  const eligible = pool.filter(c => {
    if (mastered.has(c.id)) return false;
    if (state.courses?.[c.id]?.blockedAt) return false;
    return c.prerequisites.every(p => mastered.has(p));
  });
  if (eligible.length > 0) {
    eligible.sort((a, b) => (state.courses?.[a.id]?.attempts ?? 0) - (state.courses?.[b.id]?.attempts ?? 0));
    return eligible[0];
  }
  // If any course in the pool is still unmastered (blocked or waiting on blocked prereqs), stop instead of burning GPU.
  if (pool.some(c => !mastered.has(c.id))) return null;
  // If all mastered, pick the course with fewest passes for reinforcement.
  const sorted = [...pool].sort((a, b) => {
    const ra = state.courses?.[a.id]?.passed ?? 0;
    const rb = state.courses?.[b.id]?.passed ?? 0;
    return ra - rb;
  });
  return sorted[0] ?? null;
}

export function stripThinkingEnvelope(raw) {
  let text = String(raw ?? '');
  // Strip Inkling-2 / chat-template special thinking blocks (<|content_thinking|>...<|content_text|>)
  const afterContentText = text.lastIndexOf('<|content_text|>');
  if (afterContentText !== -1) {
    text = text.slice(afterContentText + '<|content_text|>'.length);
  }
  text = text.replace(/<think>[\s\S]*?<\/think>/gi, '');
  text = text.replace(/<\|content_thinking\|>[\s\S]*?(?=<\|content_text\|>|$)/gi, '');
  text = text.replace(/<\|(?:message_model|message_user|content_text|content_model_end_sampling|end_message|end|eot_id|im_end)\|>/gi, '');
  return text.trim();
}

export function extractCodeBlock(raw) {
  const text = stripThinkingEnvelope(raw);
  const fenced = text.match(/```(?:powershell|ps1|cpp|c\+\+|hpp|rust|rs|text)?\s*\r?\n([\s\S]*?)```/i);
  if (fenced) return fenced[1].trim() + '\n';
  const unclosed = text.match(/^```(?:powershell|ps1|cpp|c\+\+|hpp|rust|rs|text)?\s*\r?\n([\s\S]*)$/i);
  if (unclosed) return unclosed[1].replace(/\r?\n?`{1,3}\s*$/, '').trim() + '\n';
  return text + '\n';
}

export async function cs2ShouldSleep(rootDir = repoRoot) {
  if (rootDir === repoRoot && process.platform === 'win32') {
    try {
      const { stdout } = await execute('tasklist.exe', ['/FI', 'IMAGENAME eq CS2.exe', '/NH'], {
        timeout: 4000, windowsHide: true, maxBuffer: 8000,
      });
      if (/\bCS2\.exe\b/i.test(stdout)) return true;
    } catch {}
  }
  const pauseFile = path.join(rootDir, 'logs', 'cs2-pause.json');
  try {
    const raw = await fs.readFile(pauseFile, 'utf8');
    const parsed = JSON.parse(raw);
    if (typeof parsed?.paused !== 'boolean') return true; // Fail closed on malformed pause file
    return parsed.paused && parsed.last_action !== 'resume-now';
  } catch (err) {
    if (err?.code !== 'ENOENT') return true; // Fail closed on unreadable/corrupt pause file
  }
  return false;
}

function combineSignal(signal, timeoutMs) {
  const timeout = AbortSignal.timeout(timeoutMs);
  return signal ? AbortSignal.any([signal, timeout]) : timeout;
}

export async function mouthShouldHold(endpoint) {
  let port = '';
  try { port = new URL(endpoint).port; } catch { return true; }
  if (port !== '8000') return false;
  const holdFile = path.join(repoRoot, 'logs', 'mouth-pause.txt');
  try {
    const raw = (await fs.readFile(holdFile, 'utf8')).trim().toLowerCase();
    return raw === 'on' || raw === '1' || raw === 'true';
  } catch (err) {
    return err?.code !== 'ENOENT';
  }
}

export async function selectEndpoint(explicit) {
  if (explicit) return localEndpoint(explicit);
  for (const port of [8888, 8000]) {
    const base = `http://127.0.0.1:${port}/v1`;
    try {
      const res = await fetch(`${base}/models`, { signal: AbortSignal.timeout(2000), redirect: 'error' });
      const data = await res.json();
      if (res.ok && Array.isArray(data.data) && data.data.some(m => typeof m.id === 'string')) return base;
    } catch {}
  }
  return 'http://127.0.0.1:8888/v1';
}

export async function discoverModelMeta(endpoint, explicitModel, signal = null) {
  try {
    const res = await fetch(`${endpoint}/models`, { signal: combineSignal(signal, 5000), redirect: 'error' });
    if (res.ok) {
      const data = await res.json();
      const rows = Array.isArray(data?.data) ? data.data : [];
      const row = explicitModel
        ? (rows.find(m => m?.id === explicitModel) ?? rows[0])
        : rows[0];
      if (row && typeof row.id === 'string') {
        const efforts = Array.isArray(row.supported_reasoning_efforts) ? row.supported_reasoning_efforts : [];
        return {
          id: explicitModel || row.id,
          maxModelLen: Number.isFinite(Number(row.max_model_len)) && Number(row.max_model_len) > 0
            ? Number(row.max_model_len)
            : null,
          supportsReasoningEffort: efforts.length > 0,
          reasoningEfforts: efforts,
        };
      }
    }
  } catch (err) {
    if (!explicitModel) throw err;
  }
  if (explicitModel) {
    return { id: explicitModel, maxModelLen: null, supportsReasoningEffort: false, reasoningEfforts: [] };
  }
  throw new Error('No model reported by /v1/models');
}

export async function discoverModel(endpoint, explicitModel, signal = null) {
  if (explicitModel) return explicitModel;
  const meta = await discoverModelMeta(endpoint, explicitModel, signal);
  return meta.id;
}

export function computeDynamicMaxTokens(modelMeta, requestedMaxTokens = 6144, promptChars = 0) {
  const base = Number.isFinite(Number(requestedMaxTokens)) && Number(requestedMaxTokens) > 0
    ? Number(requestedMaxTokens)
    : 6144;
  const id = String(modelMeta?.id ?? '');
  const isThinkingModel = Boolean(modelMeta?.supportsReasoningEffort) ||
    /\b(?:inkling|qwq|deepseek-r1|r1|reasoning|think)\b/i.test(id);
  // Reasoning-native models think inside the same max_tokens budget as the code output.
  // Give them up to 12288 tokens (or 16384 on >=32k contexts); keep non-thinking models compact.
  let target = base;
  if (isThinkingModel) {
    const ctx = Number(modelMeta?.maxModelLen ?? 0);
    target = ctx >= 32768 ? Math.max(base, 16384) : Math.max(base, 12288);
  }
  const maxCtx = Number(modelMeta?.maxModelLen ?? 0);
  if (maxCtx >= 4096) {
    const estPromptTokens = Math.ceil(Math.max(0, Number(promptChars) || 0) / 3.2) + 512;
    const available = Math.max(2048, maxCtx - estPromptTokens);
    return Math.min(target, available);
  }
  return target;
}

export function selectTrackLessons(lessons, track, limit = 3) {
  return (lessons ?? []).filter(l => l.track === track).slice(-limit);
}

export function extractLessonIdiom(course, code) {
  const src = String(code ?? '');
  const parts = [];
  if (course.track === 'powershell') {
    const fns = [...src.matchAll(/^\s*function\s+([A-Za-z0-9_-]+)/gm)].map(m => m[1]).slice(0, 5);
    if (fns.length) parts.push(`fns=[${fns.join(', ')}]`);
    const guards = [];
    if (/Set-StrictMode\s+-Version\s+Latest/i.test(src)) guards.push('StrictMode Latest');
    if (/\[CmdletBinding\(\)\]/i.test(src)) guards.push('CmdletBinding');
    if (/\[ordered\]@\{/i.test(src)) guards.push('[ordered]@{}');
    if (/Generic\.(?:List|HashSet|Dictionary)/i.test(src)) guards.push('.NET Generic collections');
    if (/\[pscustomobject\]@\{/i.test(src)) guards.push('[pscustomobject]');
    if (guards.length) parts.push(`idioms=[${guards.join(', ')}]`);
  } else if (course.track === 'cpp') {
    const hdrs = [...src.matchAll(/^\s*#\s*include\s*<([^>]+)>/gm)].map(m => m[1]).slice(0, 8);
    if (hdrs.length) parts.push(`headers=<${hdrs.join(',')}>`);
    const types = [...src.matchAll(/^\s*(?:class|struct)\s+([A-Za-z_]\w*)/gm)].map(m => m[1]).slice(0, 4);
    if (types.length) parts.push(`types=[${types.join(', ')}]`);
    const patterns = [];
    if (/\bstd::optional\b/.test(src)) patterns.push('std::optional');
    if (/\bstd::variant\b/.test(src)) patterns.push('std::variant');
    if (/\bstd::string_view\b/.test(src)) patterns.push('string_view');
    if (/\bnoexcept\b/.test(src)) patterns.push('noexcept');
    if (/\bstatic_cast\b/.test(src)) patterns.push('explicit static_cast (/W4 /WX)');
    if (patterns.length) parts.push(`idioms=[${patterns.join(', ')}]`);
  } else if (course.track === 'rust') {
    const uses = [...src.matchAll(/^\s*use\s+([^;]+);/gm)].map(m => m[1].trim()).slice(0, 4);
    if (uses.length) parts.push(`use=[${uses.join('; ')}]`);
    const pubs = [...src.matchAll(/^\s*pub\s+(?:struct|enum|fn)\s+([A-Za-z_]\w*)/gm)].map(m => m[1]).slice(0, 6);
    if (pubs.length) parts.push(`pub=[${pubs.join(', ')}]`);
    const patterns = [];
    if (/\bchecked_(?:add|sub|mul|shl)\b/.test(src)) patterns.push('checked arithmetic');
    if (/\bsaturating_(?:add|sub)\b/.test(src)) patterns.push('saturating arithmetic');
    if (/\bResult<[^,>]+,\s*String>/.test(src)) patterns.push('Result<_, String>');
    if (patterns.length) parts.push(`idioms=[${patterns.join(', ')}]`);
  }
  const lineCount = src.split('\n').length;
  const body = parts.length ? parts.join(' | ') : `${course.discipline} verified (${lineCount} lines)`;
  return body.length > 260 ? `${body.slice(0, 257)}...` : body;
}

export async function requestSystemsTutor({
  endpoint, model, course, code, feedback, failCount, maxCourseFails, isFinalAutopsy = false, timeoutSec = 90, signal = null,
}) {
  const system = [
    `You are a strict principal ${course.discipline} tutor diagnosing why a coding agent keeps failing a deterministic verifier.`,
    `Do NOT rewrite the whole file. Respond in <= 6 short plain-text bullet points (<= 1100 characters):`,
    `1. Root cause (exact compiler error/warning, missing symbol/namespace, or failing assertion).`,
    `2. Concrete mistake the candidate code is repeating.`,
    `3. Exact minimal fix needed.`,
    isFinalAutopsy ? `4. This course hit the ${maxCourseFails}-fail cap (${failCount} fails): state clearly whether the course specification is ambiguous or if the model is struggling with a specific technique.` : '',
  ].filter(Boolean).join(' ');
  const clippedCode = code
    ? (code.length > 6000 ? `${code.slice(0, 6000)}\n... [clipped]` : code)
    : '(no code captured — output truncated or empty)';
  const user = [
    `Course: ${course.id} — ${course.title} (${course.discipline}, fail #${failCount}/${maxCourseFails})`,
    `Specification:\n${course.brief}`,
    `Latest verifier failure (${feedback?.stage ?? 'unknown'}):\n${feedback?.detail ?? '(none)'}`,
    `Candidate ${course.fileName}:\n\`\`\`\n${clippedCode}\n\`\`\``,
  ].join('\n\n');
  const headers = { 'Content-Type': 'application/json' };
  if (process.env.GODBRAIN_GYM_TOKEN) {
    headers.Authorization = `Bearer ${process.env.GODBRAIN_GYM_TOKEN}`;
  }
  const res = await fetch(`${endpoint}/chat/completions`, {
    method: 'POST',
    headers,
    redirect: 'error',
    signal: combineSignal(signal, Math.min(timeoutSec, 90) * 1000),
    body: JSON.stringify({
      model,
      messages: [
        { role: 'system', content: system },
        { role: 'user', content: user },
      ],
      temperature: 0.2,
      max_tokens: 768,
      stream: false,
      reasoning_effort: 'minimal',
      chat_template_kwargs: { enable_thinking: false },
    }),
  });
  if (!res.ok) throw new Error(`Tutor HTTP ${res.status}`);
  const body = await res.json();
  const rawContent = String(body?.choices?.[0]?.message?.content ?? '')
    .replace(/\u001b\[[0-9;?]*[ -/]*[@-~]/g, '');
  const content = stripThinkingEnvelope(rawContent) || rawContent.trim();
  if (!content) throw new Error('Tutor returned empty diagnosis');
  return content.length > 1600 ? `${content.slice(0, 1597)}...` : content;
}

export async function isEndpointBusy(endpoint, signal = null) {
  try {
    const u = new URL(endpoint);
    const res = await fetch(`${u.origin}/health`, { signal: combineSignal(signal, 3000), redirect: 'error' });
    if (!res.ok) return false;
    const data = await res.json();
    return Boolean(data?.busy);
  } catch {
    return false;
  }
}

export async function generateCandidate({ endpoint, model, course, feedback, previousCode, tutorAdvice = null, lessons, maxTokens, timeoutSec, temperature, signal = null }) {
  if (await isEndpointBusy(endpoint, signal)) {
    throw new Error('Model server is still busy with an active generation; waiting before queueing.');
  }
  const sameTrackLessons = selectTrackLessons(lessons, course.track, 3);
  const lessonHint = sameTrackLessons.length
    ? `\nVerified passing idioms from your earlier ${course.discipline} lessons:\n` +
      sameTrackLessons.map(l => `- ${l.courseId}: ${l.idiom || l.summary}`).join('\n')
    : '';
  const system = [
    `You are a senior systems engineer solving a ${course.discipline} course inside GodBrain Systems & Script University.`,
    `Output ONLY the complete file contents for ${course.fileName} inside a single fenced code block. Zero prose outside the code block.`,
    `The verifier compiles/parses with strict warnings-as-errors and runs both a practice suite and a hidden transfer suite.`,
    `Keep your implementation clean, self-contained, and concise so it completes well within the output token budget.`,
    `Do not hardcode test inputs or call forbidden host/process/network APIs.`,
  ].join(' ');
  const userParts = [`Course: ${course.id} — ${course.title}\n\nSpecification:\n${course.brief}${lessonHint}`];
  if (tutorAdvice) {
    userParts.push(`Tutor diagnosis of what went wrong in prior attempts:\n${tutorAdvice}\nAddress every point above directly.`);
  }
  if (feedback) {
    if (previousCode) {
      const clippedPrev = previousCode.length > 12288 ? `${previousCode.slice(0, 12288)}\n... [clipped]` : previousCode;
      userParts.push(`Previous attempt failed (${feedback.stage}):\n${feedback.detail}\n\nPrevious code:\n\`\`\`\n${clippedPrev}\n\`\`\`\nFix every compiler warning/error and failing test cleanly.`);
    } else {
      userParts.push(`Previous attempt failed (${feedback.stage}):\n${feedback.detail}\nWrite a fresh, concise, complete implementation that satisfies every requirement cleanly.`);
    }
  }
  const userPrompt = userParts.join('\n\n');
  const modelMeta = await discoverModelMeta(endpoint, model, signal);
  const effectiveMaxTokens = computeDynamicMaxTokens(modelMeta, maxTokens, system.length + userPrompt.length);
  const isInkling = /inkling/i.test(String(modelMeta?.id ?? model ?? ''));
  const headers = { 'Content-Type': 'application/json' };
  if (process.env.GODBRAIN_GYM_TOKEN) {
    headers.Authorization = `Bearer ${process.env.GODBRAIN_GYM_TOKEN}`;
  }
  const res = await fetch(`${endpoint}/chat/completions`, {
    method: 'POST',
    headers,
    redirect: 'error',
    signal: combineSignal(signal, timeoutSec * 1000),
    body: JSON.stringify({
      model,
      messages: [
        { role: 'system', content: system },
        { role: 'user', content: userPrompt },
      ],
      temperature: typeof temperature === 'number' ? temperature : (isInkling ? 0.6 : (feedback ? 0.35 : 0.2)),
      max_tokens: effectiveMaxTokens,
      stream: false,
      reasoning_effort: 'minimal',
      chat_template_kwargs: { enable_thinking: false },
    }),
  });
  if (!res.ok) throw new Error(`Completion HTTP ${res.status}`);
  const body = await res.json();
  const choice = body?.choices?.[0];
  const content = choice?.message?.content;
  if (typeof content !== 'string' || !content.trim()) throw new Error('Model returned empty completion');
  return {
    code: extractCodeBlock(content),
    truncated: choice?.finish_reason === 'length',
    maxTokensUsed: effectiveMaxTokens,
    completionTokens: Number(body?.usage?.completion_tokens ?? 0) || 0,
  };
}

export async function clearStaleSystemsActive(workDir = DEFAULT_SYSTEMS_WORK_DIR) {
  const statePath = path.join(workDir, 'state.json');
  const state = await readJson(statePath, null);
  if (!state) return;
  if (state.active || ['generating', 'evaluating', 'consulting_tutor'].includes(state.status)) {
    state.active = null;
    state.status = 'idle';
    state.updatedAt = new Date().toISOString();
    await writeJson(statePath, state);
  }
}

export async function runSystemsRound({
  workDir = DEFAULT_SYSTEMS_WORK_DIR,
  lockDir = path.dirname(workDir),
  skipLock = false,
  endpoint,
  model,
  track = 'all',
  courseId = null,
  maxAttempts = 4,
  maxCourseFails = DEFAULT_MAX_COURSE_FAILS,
  tutorEvery = DEFAULT_TUTOR_EVERY,
  maxTokens = 6144,
  timeoutSec = 600,
  signal = null,
  shouldStop = async () => null,
  generator = generateCandidate,
  tutor = null,
} = {}) {
  await fs.mkdir(workDir, { recursive: true });
  const releaseLock = skipLock ? () => {} : await acquireRunLock(lockDir);
  try {
  const state = await readSystemsState(workDir);
  const course = pickNextCourse(state, track, courseId);
  if (!course) {
    const blockedIds = Object.entries(state.courses ?? {})
      .filter(([, r]) => Boolean(r?.blockedAt) && !r?.masteredAt)
      .map(([id]) => id);
    if (blockedIds.length > 0) {
      state.status = 'needs_review';
      state.active = null;
      state.lastError = `All remaining courses hit the ${maxCourseFails}-fail cap (${blockedIds.join(', ')}); inspect tutor diagnoses.`;
      state.updatedAt = new Date().toISOString();
      await writeJson(path.join(workDir, 'state.json'), state);
      return { courseId: null, skipped: 'all_blocked', blockedCourses: blockedIds, passed: false };
    }
    throw new Error(`No courses available for track '${track}'.`);
  }
  let resolvedModel = model;
  const resolvedTutor = tutor ?? (generator === generateCandidate ? requestSystemsTutor : null);

  const rec = state.courses[course.id] ?? { attempts: 0, passed: 0, failed: 0, consecutiveFailed: 0, masteredAt: null };
  if (courseId && rec.blockedAt) {
    rec.blockedAt = null;
    rec.consecutiveFailed = 0;
  }
  let previousCode = null;
  let feedback = null;
  let tutorAdvice = rec.tutorDiagnosis ?? null;
  let passed = false;

  for (let attempt = 1; attempt <= maxAttempts; attempt++) {
    if (signal?.aborted) {
      state.status = 'idle';
      state.active = null;
      state.updatedAt = new Date().toISOString();
      await writeJson(path.join(workDir, 'state.json'), state);
      return { courseId: course.id, skipped: 'stopped', passed: false };
    }
    const stopReason = await shouldStop();
    if (stopReason) {
      state.status = stopReason === 'paused' ? 'paused' : 'idle';
      state.active = null;
      state.updatedAt = new Date().toISOString();
      await writeJson(path.join(workDir, 'state.json'), state);
      return { courseId: course.id, skipped: stopReason, passed: false };
    }
    if (await cs2ShouldSleep()) {
      state.status = 'cs2_paused';
      state.active = null;
      state.updatedAt = new Date().toISOString();
      await writeJson(path.join(workDir, 'state.json'), state);
      return { courseId: course.id, skipped: 'cs2_paused', passed: false };
    }
    if (endpoint && await mouthShouldHold(endpoint)) {
      state.status = 'mouth_paused';
      state.active = null;
      state.updatedAt = new Date().toISOString();
      await writeJson(path.join(workDir, 'state.json'), state);
      return { courseId: course.id, skipped: 'mouth_paused', passed: false };
    }

    if (!resolvedModel && endpoint && generator === generateCandidate) {
      try {
        resolvedModel = await discoverModel(endpoint, model, signal);
      } catch (err) {
        if (signal?.aborted) {
          state.status = 'idle';
          state.active = null;
          state.updatedAt = new Date().toISOString();
          await writeJson(path.join(workDir, 'state.json'), state);
          return { courseId: course.id, skipped: 'stopped', passed: false };
        }
        state.status = 'waiting_for_model';
        state.active = null;
        state.lastError = String(err?.message || err);
        state.updatedAt = new Date().toISOString();
        await writeJson(path.join(workDir, 'state.json'), state);
        return { courseId: course.id, backendError: true, error: state.lastError, passed: false };
      }
    }

    state.status = 'generating';
    state.active = {
      courseId: course.id,
      track: course.track,
      title: course.title,
      attempt,
      feedback: feedback?.detail ?? '',
      advice: tutorAdvice ?? '',
    };
    state.updatedAt = new Date().toISOString();
    await writeJson(path.join(workDir, 'state.json'), state);

    let code;
    let truncated = false;
    let effectiveLimit = maxTokens;
    let evalRes;
    try {
      const generated = await generator({
        endpoint, model: resolvedModel, course, feedback, previousCode, tutorAdvice, lessons: state.lessons, maxTokens, timeoutSec, signal,
      });
      if (typeof generated === 'string') {
        code = generated;
      } else {
        code = generated?.code ?? '';
        truncated = Boolean(generated?.truncated);
        if (Number.isFinite(Number(generated?.maxTokensUsed))) effectiveLimit = Number(generated.maxTokensUsed);
      }
    } catch (err) {
      if (signal?.aborted) {
        state.status = 'idle';
        state.active = null;
        state.updatedAt = new Date().toISOString();
        await writeJson(path.join(workDir, 'state.json'), state);
        return { courseId: course.id, skipped: 'stopped', passed: false };
      }
      state.status = 'waiting_for_model';
      state.active = null;
      state.lastError = String(err?.message || err);
      state.updatedAt = new Date().toISOString();
      await writeJson(path.join(workDir, 'state.json'), state);
      return { courseId: course.id, backendError: true, error: state.lastError, passed: false };
    }
    if (signal?.aborted) {
      state.status = 'idle';
      state.active = null;
      state.updatedAt = new Date().toISOString();
      await writeJson(path.join(workDir, 'state.json'), state);
      return { courseId: course.id, skipped: 'stopped', passed: false };
    }
    if (truncated) {
      evalRes = {
        passed: false,
        infraError: false,
        splits: [{
          split: 'generate',
          stage: 'truncated',
          passed: false,
          detail: `Output hit max_tokens=${effectiveLimit} before finishing. Write a more concise, compact implementation without redundant helpers or verbose comments.`,
        }],
      };
    } else {
      state.status = 'evaluating';
      state.updatedAt = new Date().toISOString();
      await writeJson(path.join(workDir, 'state.json'), state);
      try {
        evalRes = await evaluateSystemsCourse(course, code);
      } catch (err) {
        state.status = 'infra_error';
        state.active = null;
        state.lastError = `Evaluator error: ${String(err?.message || err)}`;
        state.updatedAt = new Date().toISOString();
        await writeJson(path.join(workDir, 'state.json'), state);
        return { courseId: course.id, infraError: true, detail: state.lastError, passed: false };
      }
    }
    if (evalRes.infraError) {
      state.status = 'infra_error';
      state.active = null;
      state.lastError = evalRes.splits.map(s => s.detail).join('; ');
      state.updatedAt = new Date().toISOString();
      await writeJson(path.join(workDir, 'state.json'), state);
      return { courseId: course.id, infraError: true, detail: state.lastError, passed: false };
    }

    state.stats.attempts++;
    rec.attempts++;
    const lastSplit = evalRes.splits[evalRes.splits.length - 1];
    rec.lastStage = lastSplit?.stage ?? null;

    if (evalRes.passed) {
      passed = true;
      state.stats.passed++;
      rec.passed++;
      rec.consecutiveFailed = 0;
      rec.blockedAt = null;
      rec.lastError = null;
      rec.masteredAt ??= new Date().toISOString();
      const hash = sha256(code);
      const lessonDir = path.join(workDir, 'lessons');
      await fs.mkdir(lessonDir, { recursive: true });
      const artifact = path.join(lessonDir, `${course.id}-${hash.slice(0, 12)}-${course.fileName}`);
      await fs.writeFile(artifact, code, 'utf8');
      if (!state.lessons.some(l => l.courseId === course.id && l.sourceHash === hash)) {
        const idiom = extractLessonIdiom(course, code);
        state.lessons.push({
          courseId: course.id,
          track: course.track,
          discipline: course.discipline,
          sourceHash: hash,
          artifact,
          at: new Date().toISOString(),
          attemptsUsed: attempt,
          idiom,
          summary: `${idiom} (${attempt} attempt(s), ${code.split('\n').length} lines)`,
        });
      }
      state.courses[course.id] = rec;
      state.status = 'idle';
      state.active = null;
      state.lastError = null;
      state.updatedAt = new Date().toISOString();
      await writeJson(path.join(workDir, 'state.json'), state);
      return { courseId: course.id, passed: true, attempt, sourceHash: hash };
    }

    state.stats.failed++;
    rec.consecutiveFailed = (rec.consecutiveFailed ?? (rec.masteredAt ? 0 : rec.failed)) + 1;
    rec.failed++;
    rec.lastError = `[${lastSplit.split}/${lastSplit.stage}] ${lastSplit.detail}`;
    feedback = { stage: `${lastSplit.split}/${lastSplit.stage}`, detail: lastSplit.detail };
    previousCode = truncated ? null : code;
    state.active.feedback = rec.lastError;

    const hitCap = !rec.masteredAt && maxCourseFails > 0 && rec.consecutiveFailed >= maxCourseFails;
    const periodicTutor = tutorEvery > 0 && (rec.consecutiveFailed % tutorEvery === 0);
    if ((hitCap || periodicTutor) && resolvedTutor && !signal?.aborted) {
      state.status = 'consulting_tutor';
      state.updatedAt = new Date().toISOString();
      await writeJson(path.join(workDir, 'state.json'), state);
      try {
        const diagnosis = await resolvedTutor({
          endpoint,
          model: resolvedModel,
          course,
          code: truncated ? null : code,
          feedback,
          failCount: rec.consecutiveFailed,
          maxCourseFails,
          isFinalAutopsy: hitCap,
          timeoutSec,
          signal,
        });
        if (typeof diagnosis === 'string' && diagnosis.trim()) {
          rec.tutorDiagnosis = diagnosis.trim();
          rec.tutorAt = new Date().toISOString();
          tutorAdvice = rec.tutorDiagnosis;
          state.active.advice = rec.tutorDiagnosis;
        }
      } catch (tutorErr) {
        if (signal?.aborted) {
          state.courses[course.id] = rec;
          state.status = 'idle';
          state.active = null;
          state.updatedAt = new Date().toISOString();
          await writeJson(path.join(workDir, 'state.json'), state);
          return { courseId: course.id, skipped: 'stopped', passed: false };
        }
        if (!rec.tutorDiagnosis) {
          rec.tutorDiagnosis = `Tutor diagnosis unavailable: ${String(tutorErr?.message || tutorErr)}`;
          rec.tutorAt = new Date().toISOString();
        }
        state.active.advice = rec.tutorDiagnosis;
      }
    }

    if (hitCap) {
      rec.blockedAt = new Date().toISOString();
      state.courses[course.id] = rec;
      state.status = 'idle';
      state.active = null;
      state.lastError = `${course.id} hit ${maxCourseFails}-fail cap (${rec.consecutiveFailed} fails); tutor diagnosis recorded.`;
      state.updatedAt = new Date().toISOString();
      await writeJson(path.join(workDir, 'state.json'), state);
      return {
        courseId: course.id,
        passed: false,
        blocked: true,
        attempt,
        fails: rec.consecutiveFailed,
        lastError: rec.lastError,
        tutorDiagnosis: rec.tutorDiagnosis ?? null,
      };
    }

    state.courses[course.id] = rec;
    state.updatedAt = new Date().toISOString();
    await writeJson(path.join(workDir, 'state.json'), state);
  }

  state.status = 'idle';
  state.active = null;
  state.updatedAt = new Date().toISOString();
  await writeJson(path.join(workDir, 'state.json'), state);
  return { courseId: course.id, passed, attempt: maxAttempts, lastError: rec.lastError };
  } finally {
    releaseLock();
  }
}

async function main() {
  const { values, positionals } = parseArgs({
    args: process.argv.slice(2),
    allowPositionals: true,
    options: {
      continuous: { type: 'boolean', default: false },
      endpoint: { type: 'string' },
      model: { type: 'string' },
      track: { type: 'string', default: 'all' },
      course: { type: 'string' },
      rounds: { type: 'string', default: '1' },
      'max-attempts': { type: 'string', default: '4' },
      'max-course-fails': { type: 'string', default: String(DEFAULT_MAX_COURSE_FAILS) },
      'max-tokens': { type: 'string', default: '6144' },
      'timeout-seconds': { type: 'string', default: '600' },
      'interval-seconds': { type: 'string', default: '5' },
      'work-dir': { type: 'string', default: DEFAULT_SYSTEMS_WORK_DIR },
      json: { type: 'boolean', default: false },
    },
  });
  const cmd = positionals[0] ?? 'status';
  if (cmd === 'tasks') {
    const out = SYSTEMS_COURSES.map(c => ({ id: c.id, track: c.track, level: c.level, title: c.title, file: c.fileName }));
    console.log(values.json ? JSON.stringify(out, null, 2) : out.map(c => `[${c.track} L${c.level}] ${c.id} — ${c.title}`).join('\n'));
    return;
  }
  if (cmd === 'status') {
    const summary = systemsSummary(await readSystemsState(values['work-dir']));
    if (values.json) {
      console.log(JSON.stringify(summary, null, 2));
    } else {
      console.log(`${summary.programTitle}: ${summary.masteredCount}/${summary.totalCourses} mastered | attempts=${summary.stats.attempts} passed=${summary.stats.passed} lessons=${summary.lessonCount} | status=${summary.status}`);
      for (const c of summary.courses) {
        console.log(`  [${c.track.padEnd(10)} L${c.level}] ${c.status.padEnd(11)} ${c.id} (${c.passed}/${c.attempts})`);
      }
    }
    return;
  }
  if (cmd === 'lessons') {
    const state = await readSystemsState(values['work-dir']);
    console.log(JSON.stringify(state.lessons, null, 2));
    return;
  }
  if (cmd === 'verify-refs') {
    const pool = values.track === 'all' ? SYSTEMS_COURSES : SYSTEMS_COURSES.filter(c => c.track === values.track);
    let failed = 0;
    for (const c of pool) {
      const res = await evaluateSystemsCourse(c, c.reference);
      console.log(`${res.passed ? 'PASS' : 'FAIL'} [${c.track}] ${c.id}${res.passed ? '' : ' -> ' + JSON.stringify(res.splits)}`);
      if (!res.passed) failed++;
    }
    if (failed > 0) process.exit(1);
    return;
  }
  if (cmd === 'run') {
    const rounds = Number(values.rounds);
    const intervalMs = Number(values['interval-seconds']) * 1000;
    let done = 0;
    while (values.continuous || done < rounds) {
      let res;
      try {
        const endpoint = await selectEndpoint(values.endpoint);
        const model = await discoverModel(endpoint, values.model);
        res = await runSystemsRound({
          workDir: values['work-dir'],
          endpoint,
          model,
          track: values.track,
          courseId: values.course ?? null,
          maxAttempts: Number(values['max-attempts']),
          maxCourseFails: Number(values['max-course-fails']),
          maxTokens: Number(values['max-tokens']),
          timeoutSec: Number(values['timeout-seconds']),
        });
      } catch (err) {
        const msg = String(err?.message || err);
        if (/Another gym worker owns this work area/i.test(msg)) {
          console.error('Creation Lab worker is already running. Start/pause Systems University directly from the Systems University tab in http://127.0.0.1:4177/#systems.');
          process.exit(1);
        }
        res = { error: msg, passed: false };
        if (!values.continuous) throw err;
      }
      console.log(JSON.stringify(res));
      done++;
      if (values.continuous || done < rounds) {
        await new Promise(r => setTimeout(r, (res.skipped || res.error || res.infraError) ? 30000 : intervalMs));
      }
    }
    return;
  }
  throw new Error(`Unknown command: ${cmd}. Use run, status, tasks, lessons, or verify-refs.`);
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main().catch(err => {
    console.error(err?.stack || String(err));
    process.exit(1);
  });
}
