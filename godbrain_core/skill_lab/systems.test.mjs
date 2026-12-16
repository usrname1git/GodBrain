import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { promises as fs } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { SYSTEMS_COURSES, getSystemsCourse } from './systems-curriculum.mjs';
import { checkStaticSafety, evaluateSystemsCourse } from './systems-eval.mjs';
import { computeDynamicMaxTokens, cs2ShouldSleep, DEFAULT_MAX_COURSE_FAILS, extractCodeBlock, extractLessonIdiom, pickNextCourse, readSystemsState, runSystemsRound, systemsSummary } from './systems-gym.mjs';
import { compareBenchmarkReports, HELD_OUT_BENCHMARK_TASKS, runSystemsBenchmark } from './systems-bench.mjs';
import { runPractice } from './gym-core.mjs';
import { parseClangTidyDiagnostics, parseMsvcDiagnostics, renderAuditMarkdown } from './cpp-audit.mjs';
import { exportSpecialistDataset } from './export-training-data.mjs';

test('systems curriculum has 47 unique courses (39 core L1-L13 + 8 L14 C++ Specialist ASan)', () => {
  assert.equal(SYSTEMS_COURSES.length, 47);
  const ids = new Set(SYSTEMS_COURSES.map(c => c.id));
  assert.equal(ids.size, 47);
  assert.equal(SYSTEMS_COURSES.filter(c => c.track === 'powershell').length, 13);
  assert.equal(SYSTEMS_COURSES.filter(c => c.track === 'cpp').length, 21);
  assert.equal(SYSTEMS_COURSES.filter(c => c.track === 'rust').length, 13);
  assert.equal(SYSTEMS_COURSES.filter(c => c.capstone).length, 3);
  assert.equal(SYSTEMS_COURSES.filter(c => c.specialist && c.asan).length, 8);
  for (const c of SYSTEMS_COURSES) {
    for (const p of c.prerequisites) {
      assert.ok(ids.has(p), `Missing prerequisite ${p} for ${c.id}`);
    }
  }
  // Held-out benchmark tasks must be completely disjoint from training courses
  for (const b of HELD_OUT_BENCHMARK_TASKS) {
    assert.ok(!ids.has(b.id), `Benchmark task ${b.id} overlaps training curriculum`);
  }
});

test('static safety gate rejects dangerous host/process/unsafe constructs', () => {
  assert.ok(checkStaticSafety('powershell', 'Invoke-Expression "bad"').length > 0);
  assert.ok(checkStaticSafety('powershell', 'Remove-Item C:\\Windows').length > 0);
  assert.ok(checkStaticSafety('powershell', 'Add-Type -TypeDefinition "class X{}"').length > 0);
  assert.ok(checkStaticSafety('powershell', '[Diagnostics.Process]::Start("cmd")').length > 0);
  assert.ok(checkStaticSafety('cpp', '#include "windows.h"\nint x(){ return 0; }').length > 0);
  assert.ok(checkStaticSafety('cpp', '#include <filesystem>\nint x(){ return 0; }').length > 0);
  assert.ok(checkStaticSafety('rust', 'pub fn f() { unsafe { } }').length > 0);
  assert.ok(checkStaticSafety('rust', 'use std::{process as p}; pub fn f() {}').length > 0);
  assert.equal(checkStaticSafety('rust', 'pub fn ok() -> u32 { 1 }').length, 0);
});

test('nonce verifier rejects hardcoded PASS:1 spoofing and top-level PowerShell statements', async () => {
  const psCourse = getSystemsCourse('ps-kv-config-parser-v1');
  const spoof = await evaluateSystemsCourse(psCourse, 'Write-Output "PASS:1"\nWrite-Output "PASS:2"\nfunction Parse-StrictConfig { param([string]$Text) @{} }\n');
  assert.equal(spoof.passed, false);
});

test('all 47 curriculum (incl. 8 ASan C++ specialist) + 6 held-out benchmark reference solutions pass native verifiers', async () => {
  const queue = [...SYSTEMS_COURSES, ...HELD_OUT_BENCHMARK_TASKS];
  const concurrency = process.env.CI ? 1 : 4;
  const workers = Array.from({ length: concurrency }, async () => {
    while (queue.length > 0) {
      const course = queue.shift();
      const res = await evaluateSystemsCourse(course, course.reference);
      assert.equal(res.passed, true, `${course.id} reference failed: ${JSON.stringify(res.splits)}`);
      assert.equal(res.splits.length, 2);
    }
  });
  await Promise.all(workers);
});

test('extractCodeBlock strips unclosed leading fence, thinking envelopes, and runSystemsRound reports length truncation', async () => {
  assert.equal(extractCodeBlock('```rust\npub fn x() {}\n'), 'pub fn x() {}\n');
  assert.equal(
    extractCodeBlock('<|message_model|><|content_thinking|>plan here<|content_text|>```cpp\ninline int ok() { return 1; }\n```<|end|>'),
    'inline int ok() { return 1; }\n',
  );
  assert.equal(extractCodeBlock('<think>ignore</think>\n```rust\npub fn y() {}\n```'), 'pub fn y() {}\n');
  // Dynamic max_tokens: reasoning models get expanded budget clamped to context; non-thinking models stay compact.
  assert.equal(
    computeDynamicMaxTokens({ id: 'qwen4-35b-a3b-exl3-3.17bpw', maxModelLen: 32768, supportsReasoningEffort: false }, 6144, 4000),
    6144,
  );
  assert.equal(
    computeDynamicMaxTokens({ id: 'inkling-2-mini-exl3-4.10bpw', maxModelLen: 16384, supportsReasoningEffort: true }, 6144, 3200),
    12288,
  );
  assert.equal(
    computeDynamicMaxTokens({ id: 'inkling-2-mini-exl3-4.10bpw', maxModelLen: 16384, supportsReasoningEffort: true }, 6144, 16000),
    10872,
  );
  assert.equal(
    computeDynamicMaxTokens({ id: 'inkling-2-mini-exl3-4.10bpw', maxModelLen: 32768, supportsReasoningEffort: true }, 6144, 3200),
    16384,
  );
  const workDir = await fs.mkdtemp(path.join(os.tmpdir(), 'gb-sysgym-trunc-'));
  try {
    const course = getSystemsCourse('ps-kv-config-parser-v1');
    let calls = 0;
    const res = await runSystemsRound({
      workDir,
      lockDir: workDir,
      endpoint: 'http://127.0.0.1:8888/v1',
      model: 'mock-model',
      courseId: course.id,
      maxAttempts: 2,
      generator: async ({ feedback, previousCode }) => {
        calls++;
        if (calls === 1) return { code: 'function Parse-StrictConfig {', truncated: true };
        assert.equal(previousCode, null, 'truncated output must be discarded before retry');
        assert.match(feedback.detail, /max_tokens/i);
        return { code: course.reference, truncated: false };
      },
    });
    assert.equal(res.passed, true);
    assert.equal(res.attempt, 2);
  } finally {
    await fs.rm(workDir, { recursive: true, force: true });
  }
});

test('before-vs-after coding benchmark measures baseline vs trained delta on held-out tasks', async () => {
  const workDir = await fs.mkdtemp(path.join(os.tmpdir(), 'gb-sysbench-'));
  try {
    // Seed a retained verified lesson so trained mode injects real structural idioms while baseline gets none.
    const psCourse = getSystemsCourse('ps-kv-config-parser-v1');
    const rustCourse = getSystemsCourse('rust-framed-codec-v1');
    await fs.writeFile(path.join(workDir, 'state.json'), JSON.stringify({
      version: 1,
      courses: {},
      stats: { attempts: 2, passed: 2, failed: 0 },
      lessons: [
        { courseId: psCourse.id, track: 'powershell', discipline: psCourse.discipline, sourceHash: 'aaa', idiom: extractLessonIdiom(psCourse, psCourse.reference), summary: 'ps' },
        { courseId: rustCourse.id, track: 'rust', discipline: rustCourse.discipline, sourceHash: 'bbb', idiom: extractLessonIdiom(rustCourse, rustCourse.reference), summary: 'rust' },
      ],
    }), 'utf8');
    let baselineSawLessons = -1;
    const before = await runSystemsBenchmark({
      mode: 'baseline',
      suite: 'heldout',
      track: 'powershell',
      model: 'test-model',
      maxAttempts: 1,
      workDir,
      outDir: null,
      skipLock: true,
      generator: async ({ lessons }) => {
        baselineSawLessons = lessons.length;
        return { code: 'function Bad {}', truncated: false };
      },
    });
    let trainedSawIdiom = '';
    const after = await runSystemsBenchmark({
      mode: 'trained',
      suite: 'heldout',
      track: 'powershell',
      model: 'test-model',
      maxAttempts: 1,
      workDir,
      outDir: null,
      skipLock: true,
      generator: async ({ course, lessons }) => {
        trainedSawIdiom = lessons.find(l => l.track === course.track)?.idiom ?? '';
        return { code: course.reference, truncated: false };
      },
    });
    assert.equal(baselineSawLessons, 0);
    assert.match(trainedSawIdiom, /StrictMode Latest/);
    assert.equal(before.lessonCountInjected, 0);
    assert.equal(after.lessonCountInjected, 1);
    assert.equal(after.lessonCountAvailable, 2);
    assert.equal(before.overall.passAt1Rate, 0);
    assert.equal(after.overall.passAt1Rate, 1);
    const cmp = compareBenchmarkReports(before, after);
    assert.equal(cmp.passAt1Delta, 1);
    assert.match(cmp.summaryText, /\+100 pp/);
    assert.equal(cmp.taskDeltas.filter(d => d.status === 'GAIN').length, 2);
  } finally {
    await fs.rm(workDir, { recursive: true, force: true });
  }
});

test('cs2ShouldSleep honors manual hold without 10-minute timer expiry', async () => {
  const root = await fs.mkdtemp(path.join(os.tmpdir(), 'gb-cs2-hold-'));
  try {
    await fs.mkdir(path.join(root, 'logs'), { recursive: true });
    const oldAt = new Date(Date.now() - 60 * 60 * 1000).toISOString();
    await fs.writeFile(path.join(root, 'logs', 'cs2-pause.json'), JSON.stringify({
      version: 2, paused: true, last_seen: oldAt, last_action: 'start-cs2', at: oldAt,
    }), 'utf8');
    assert.equal(await cs2ShouldSleep(root), true);
    await fs.writeFile(path.join(root, 'logs', 'cs2-pause.json'), JSON.stringify({
      version: 2, paused: false, last_seen: oldAt, last_action: 'resume-now', at: oldAt,
    }), 'utf8');
    assert.equal(await cs2ShouldSleep(root), false);
    await fs.writeFile(path.join(root, 'logs', 'cs2-pause.json'), '{corrupt', 'utf8');
    assert.equal(await cs2ShouldSleep(root), true);
  } finally {
    await fs.rm(root, { recursive: true, force: true });
  }
});

test('alternate-track retry wait wakes promptly on pause instead of sleeping full retryMs', async () => {
  const workDir = await fs.mkdtemp(path.join(os.tmpdir(), 'gb-alt-wake-'));
  const controller = new AbortController();
  let paused = false;
  let sawPausedState = false;
  let altCalls = 0;
  const started = Date.now();
  try {
    await runPractice({
      workDir,
      lockDir: workDir,
      endpoint: 'http://127.0.0.1:8888/v1',
      model: 'mock-model',
      continuous: true,
      rounds: 1,
      retryMs: 30_000,
      intervalMs: 10_000,
      externalSignal: controller.signal,
      pauseReason: async () => {
        if (!paused) return null;
        try {
          const cur = JSON.parse(await fs.readFile(path.join(workDir, 'state.json'), 'utf8'));
          if (cur.status === 'paused') {
            sawPausedState = true;
            controller.abort(new Error('done'));
          }
        } catch {}
        return 'manual_pause';
      },
      hasAlternateWork: async () => !paused,
      runAlternateTrack: async () => {
        altCalls++;
        setTimeout(() => { paused = true; }, 120);
        return 'retry';
      },
      selectTask: async () => null,
    }, {
      tasks: [{ id: 'dummy', title: 'Dummy', brief: 'Dummy', initialFiles: {} }],
      evaluatorVersion: 'test-v1',
      evaluate: async () => { throw new Error('unused'); },
      complete: async () => { throw new Error('unused'); },
    }).catch(err => {
      if (err?.message !== 'done') throw err;
    });
    const elapsed = Date.now() - started;
    assert.equal(altCalls, 1);
    assert.equal(sawPausedState, true, 'Loop must wake from 30s retryMs and enter paused state');
    assert.ok(elapsed < 4000, `Expected interruptible wake well below 30s retryMs, got ${elapsed}ms`);
  } finally {
    await fs.rm(workDir, { recursive: true, force: true });
  }
});

test('broken candidate fails compiler/test verifier and triggers retry before retaining verified lesson', async () => {
  const workDir = await fs.mkdtemp(path.join(os.tmpdir(), 'gb-sysgym-test-'));
  try {
    const course = getSystemsCourse('ps-kv-config-parser-v1');
    let calls = 0;
    const res = await runSystemsRound({
      workDir,
      lockDir: workDir,
      endpoint: 'http://127.0.0.1:8888/v1',
      model: 'mock-model',
      courseId: course.id,
      maxAttempts: 3,
      generator: async ({ feedback }) => {
        calls++;
        if (calls === 1) {
          assert.equal(feedback, null);
          return 'function Parse-StrictConfig { param([string]$Text) return @{} }\n';
        }
        assert.ok(feedback && feedback.detail.length > 0, 'retry must receive concrete verifier feedback');
        return course.reference;
      },
    });
    assert.equal(res.passed, true);
    assert.equal(res.attempt, 2);
    const state = await readSystemsState(workDir);
    assert.equal(state.stats.attempts, 2);
    assert.equal(state.stats.passed, 1);
    assert.equal(state.stats.failed, 1);
    assert.equal(state.lessons.length, 1);
    assert.match(state.lessons[0].idiom, /StrictMode Latest/);
    assert.match(state.lessons[0].idiom, /Parse-StrictConfig/);
    const summary = systemsSummary(state);
    assert.equal(summary.masteredCount, 1);
    // Next course for powershell track must unlock level 2
    const next = pickNextCourse(state, 'powershell');
    assert.equal(next.id, 'ps-latency-percentiles-v1');
    assert.equal(extractCodeBlock('```rust\npub fn x() {}\n```'), 'pub fn x() {}\n');
  } finally {
    await fs.rm(workDir, { recursive: true, force: true });
  }
});

test('maxCourseFails cap (default 20) invokes tutor diagnosis, blocks stuck course, and rotates fairly across tracks', async () => {
  assert.equal(DEFAULT_MAX_COURSE_FAILS, 20);
  const workDir = await fs.mkdtemp(path.join(os.tmpdir(), 'gb-sysgym-cap-'));
  try {
    const course = getSystemsCourse('ps-kv-config-parser-v1');
    const tutorCalls = [];
    const adviceSeen = [];
    const res = await runSystemsRound({
      workDir,
      lockDir: workDir,
      endpoint: 'http://127.0.0.1:8888/v1',
      model: 'mock-model',
      courseId: course.id,
      maxAttempts: 5,
      maxCourseFails: 3,
      tutorEvery: 2,
      generator: async ({ tutorAdvice }) => {
        adviceSeen.push(tutorAdvice);
        return 'function Parse-StrictConfig { param([string]$Text) return @{} }\n';
      },
      tutor: async ({ failCount, isFinalAutopsy }) => {
        tutorCalls.push({ failCount, isFinalAutopsy });
        return isFinalAutopsy
          ? 'AUTOPSY: Candidate returns empty hashtable instead of parsing key=value lines.'
          : 'HINT: Parse each line on = and throw on invalid syntax.';
      },
    });
    assert.equal(res.passed, false);
    assert.equal(res.blocked, true);
    assert.equal(res.fails, 3);
    assert.equal(res.attempt, 3, 'Must stop immediately on hitting maxCourseFails instead of running remaining attempts');
    assert.deepEqual(tutorCalls, [
      { failCount: 2, isFinalAutopsy: false },
      { failCount: 3, isFinalAutopsy: true },
    ]);
    assert.equal(adviceSeen[0], null);
    assert.equal(adviceSeen[1], null);
    assert.match(adviceSeen[2], /HINT:/);
    const state = await readSystemsState(workDir);
    assert.ok(state.courses[course.id].blockedAt);
    assert.match(state.courses[course.id].tutorDiagnosis, /AUTOPSY:/);
    const summary = systemsSummary(state);
    assert.equal(summary.blockedCount, 1);
    assert.equal(summary.courses.find(c => c.id === course.id).status, 'blocked');
    // pickNextCourse on 'powershell' track must return null (not loop on blocked course or unmastered prereqs)
    assert.equal(pickNextCourse(state, 'powershell'), null);
    // pickNextCourse on 'all' must rotate to another unblocked track (cpp or rust) instead of starving
    const nextAll = pickNextCourse(state, 'all');
    assert.ok(nextAll && nextAll.track !== 'powershell');
    // And runSystemsRound on a fully-blocked track must stop cleanly with skipped='all_blocked'
    const stopped = await runSystemsRound({
      workDir,
      lockDir: workDir,
      endpoint: 'http://127.0.0.1:8888/v1',
      model: 'mock-model',
      track: 'powershell',
      generator: async () => { throw new Error('must not generate when all remaining courses are blocked'); },
    });
    assert.equal(stopped.skipped, 'all_blocked');
    assert.equal((await readSystemsState(workDir)).status, 'needs_review');
  } finally {
    await fs.rm(workDir, { recursive: true, force: true });
  }
});

test('abort-run.json immediately aborts an in-flight alternate-track run without killing the worker loop', async () => {
  const workDir = await fs.mkdtemp(path.join(os.tmpdir(), 'gb-abort-now-'));
  const controller = new AbortController();
  let paused = false;
  let abortedInFlight = false;
  let sawPaused = false;
  const started = Date.now();
  try {
    await runPractice({
      workDir,
      lockDir: workDir,
      endpoint: 'http://127.0.0.1:8888/v1',
      model: 'mock-model',
      continuous: true,
      rounds: 1,
      retryMs: 10_000,
      intervalMs: 1000,
      externalSignal: controller.signal,
      pauseReason: async () => {
        if (!paused) return null;
        try {
          const cur = JSON.parse(await fs.readFile(path.join(workDir, 'state.json'), 'utf8'));
          if (cur.status === 'paused') {
            sawPaused = true;
            controller.abort(new Error('done'));
          }
        } catch {}
        return 'operator_dashboard_abort_now';
      },
      hasAlternateWork: async () => !paused,
      runAlternateTrack: async ({ signal }) => {
        setTimeout(async () => {
          paused = true;
          await fs.writeFile(path.join(workDir, 'abort-run.json'), JSON.stringify({ requestedAt: new Date().toISOString() }), 'utf8');
        }, 100);
        await new Promise((resolve, reject) => {
          const t = setTimeout(resolve, 20_000);
          signal.addEventListener('abort', () => {
            clearTimeout(t);
            abortedInFlight = true;
            reject(signal.reason);
          }, { once: true });
        });
        return 'executed';
      },
      selectTask: async () => null,
    }, {
      tasks: [{ id: 'dummy', title: 'Dummy', brief: 'Dummy', initialFiles: {} }],
      evaluatorVersion: 'test-v1',
      evaluate: async () => { throw new Error('unused'); },
      complete: async () => { throw new Error('unused'); },
    }).catch(err => {
      if (err?.message !== 'done') throw err;
    });
    const elapsed = Date.now() - started;
    assert.equal(abortedInFlight, true, 'In-flight run must receive abort signal');
    assert.equal(sawPaused, true, 'Worker loop must stay alive and transition cleanly to paused');
    assert.ok(elapsed < 4000, `Expected immediate abort well under 20s, got ${elapsed}ms`);
  } finally {
    await fs.rm(workDir, { recursive: true, force: true });
  }
});

test('systemsSummary reports needs_review when blocked prerequisites stall all tracks, and abort during tutor does not poison tutorDiagnosis', async () => {
  const workDir = await fs.mkdtemp(path.join(os.tmpdir(), 'gb-sys-tutor-abort-'));
  try {
    const stalledState = { courses: {}, lessons: [], stats: { attempts: 60, passed: 0, failed: 60 } };
    const rootIds = SYSTEMS_COURSES.filter(c => c.prerequisites.length === 0).map(c => c.id);
    for (const id of rootIds) {
      stalledState.courses[id] = { attempts: 20, passed: 0, failed: 20, blockedAt: '2026-12-09T00:00:00Z' };
    }
    assert.equal(systemsSummary(stalledState).programStatus, 'needs_review');

    const controller = new AbortController();
    const course = getSystemsCourse('ps-kv-config-parser-v1');
    const abortedRes = await runSystemsRound({
      workDir,
      lockDir: workDir,
      endpoint: 'http://127.0.0.1:8888/v1',
      model: 'mock-model',
      courseId: course.id,
      maxAttempts: 2,
      maxCourseFails: 1,
      tutorEvery: 1,
      signal: controller.signal,
      generator: async () => 'function Parse-StrictConfig { param([string]$Text) return @{} }\n',
      tutor: async () => {
        controller.abort(new Error('Operator aborted active run'));
        throw controller.signal.reason;
      },
    });
    assert.equal(abortedRes.skipped, 'stopped');
    const saved = await readSystemsState(workDir);
    assert.equal(saved.courses[course.id].blockedAt ?? null, null);
    assert.equal(saved.courses[course.id].tutorDiagnosis ?? null, null);
  } finally {
    await fs.rm(workDir, { recursive: true, force: true });
  }
});

test('Layer 1 cpp-audit parsers filter to repo root and deduplicate MSVC/clang-tidy findings', () => {
  const fakeRoot = 'C:\\Repo\\GodBrain';
  const msvcOut = [
    'C:\\Repo\\GodBrain\\godbrain_core\\cpp_kernel\\local_tools.cpp(412): warning C6387: handle could be 0',
    'C:\\Repo\\GodBrain\\godbrain_core\\cpp_kernel\\local_tools.cpp(412): warning C6387: handle could be 0',
    'C:\\Program Files\\Windows Kits\\10\\Include\\um\\winbase.h(99): warning C28251: external SDK noise',
  ].join('\r\n');
  const msvcFindings = parseMsvcDiagnostics(msvcOut, fakeRoot);
  assert.equal(msvcFindings.length, 1);
  assert.equal(msvcFindings[0].file, 'godbrain_core/cpp_kernel/local_tools.cpp');
  assert.equal(msvcFindings[0].code, 'C6387');

  const tidyOut = 'C:\\Repo\\GodBrain\\godbrain_core\\cpp_kernel\\priv_exec.h:88:12: warning: integer overflow [bugprone-narrowing-conversions]\n';
  const tidyFindings = parseClangTidyDiagnostics(tidyOut, fakeRoot);
  assert.equal(tidyFindings.length, 1);
  assert.equal(tidyFindings[0].code, 'bugprone-narrowing-conversions');

  const md = renderAuditMarkdown({
    generatedAt: '2026-12-09T04:00:00Z',
    msvcAnalyze: { filesChecked: ['local_tools.cpp'], findings: msvcFindings },
    asanTests: { results: [{ test: 'local_path_test.cpp', stage: 'passed', passed: true, detail: 'PASS' }] },
    clangTidy: { findings: tidyFindings },
    localTriage: [],
  });
  assert.match(md, /C6387/);
  assert.match(md, /bugprone-narrowing-conversions/);
});

test('Layer 3 exportSpecialistDataset verifies SHA-256 hashes and rejects tampered lesson files', async () => {
  const workDir = await fs.mkdtemp(path.join(os.tmpdir(), 'gb-ds-exp-'));
  const outDir = path.join(workDir, 'out');
  try {
    const c = getSystemsCourse('cpp-spec-raii-handle-guard-v1');
    const c2 = getSystemsCourse('cpp-spec-path-jail-toctou-v1');
    const goodArt = path.join(workDir, 'good.hpp');
    const badArt = path.join(workDir, 'tampered.hpp');
    await fs.writeFile(goodArt, c.reference, 'utf8');
    await fs.writeFile(badArt, '// tampered contents', 'utf8');
    const goodHash = createHash('sha256').update(c.reference, 'utf8').digest('hex');
    await fs.writeFile(path.join(workDir, 'state.json'), JSON.stringify({
      version: 1,
      courses: { [c.id]: { attempts: 3, passed: 1, failed: 2, lastError: '[practice/compile] warning C4100' } },
      lessons: [
        { courseId: c.id, track: 'cpp', sourceHash: goodHash, artifact: goodArt },
        { courseId: c2.id, track: 'cpp', sourceHash: '0'.repeat(64), artifact: badArt },
      ],
    }), 'utf8');
    const manifest = await exportSpecialistDataset({
      systemsWorkDir: workDir,
      outDir,
      track: 'cpp',
      includeReferences: true,
      includeRepoModules: false,
    });
    assert.equal(manifest.byTrack.cpp, 21);
    assert.equal(manifest.bySource.verified_lesson, 1);
    assert.equal(manifest.hashMismatches, 1);
    assert.ok(manifest.dpoCount >= 1);
    const sftLines = (await fs.readFile(manifest.files.sft.path, 'utf8')).trim().split('\n');
    assert.equal(sftLines.length, 21);
    const first = JSON.parse(sftLines[0]);
    assert.equal(first.messages.length, 3);
    assert.equal(first.messages[2].role, 'assistant');
  } finally {
    await fs.rm(workDir, { recursive: true, force: true });
  }
});
