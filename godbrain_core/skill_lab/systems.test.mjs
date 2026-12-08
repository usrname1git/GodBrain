import assert from 'node:assert/strict';
import { promises as fs } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { SYSTEMS_COURSES, getSystemsCourse } from './systems-curriculum.mjs';
import { checkStaticSafety, evaluateSystemsCourse } from './systems-eval.mjs';
import { extractCodeBlock, pickNextCourse, readSystemsState, runSystemsRound, systemsSummary } from './systems-gym.mjs';

test('systems curriculum has 36 unique courses across PowerShell, C++17, and Rust (12 each)', () => {
  assert.equal(SYSTEMS_COURSES.length, 36);
  const ids = new Set(SYSTEMS_COURSES.map(c => c.id));
  assert.equal(ids.size, 36);
  assert.equal(SYSTEMS_COURSES.filter(c => c.track === 'powershell').length, 12);
  assert.equal(SYSTEMS_COURSES.filter(c => c.track === 'cpp').length, 12);
  assert.equal(SYSTEMS_COURSES.filter(c => c.track === 'rust').length, 12);
  for (const c of SYSTEMS_COURSES) {
    for (const p of c.prerequisites) {
      assert.ok(ids.has(p), `Missing prerequisite ${p} for ${c.id}`);
    }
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

test('all 36 reference solutions pass real practice + transfer native verifiers', async () => {
  const queue = [...SYSTEMS_COURSES];
  const workers = Array.from({ length: 4 }, async () => {
    while (queue.length > 0) {
      const course = queue.shift();
      const res = await evaluateSystemsCourse(course, course.reference);
      assert.equal(res.passed, true, `${course.id} reference failed: ${JSON.stringify(res.splits)}`);
      assert.equal(res.splits.length, 2);
    }
  });
  await Promise.all(workers);
});

test('broken candidate fails compiler/test verifier and triggers retry before retaining verified lesson', async () => {
  const workDir = await fs.mkdtemp(path.join(os.tmpdir(), 'gb-sysgym-test-'));
  try {
    const course = getSystemsCourse('ps-kv-config-parser-v1');
    let calls = 0;
    const res = await runSystemsRound({
      workDir,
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
