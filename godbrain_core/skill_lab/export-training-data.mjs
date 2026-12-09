// Layer 3: Verified trajectory dataset exporter for real weight specialization (QLoRA SFT + DPO/GRPO).
// Exports hash-verified, deduplicated passing code artifacts from Systems University + optional
// curriculum references into ChatML SFT JSONL and preference-pair DPO JSONL with a manifest.

import { createHash } from 'node:crypto';
import { promises as fs } from 'node:fs';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { parseArgs } from 'node:util';
import { SYSTEMS_COURSES, getSystemsCourse } from './systems-curriculum.mjs';
import { HELD_OUT_BENCHMARK_TASKS } from './systems-bench.mjs';
import { DEFAULT_SYSTEMS_WORK_DIR, readSystemsState } from './systems-gym.mjs';
import { writeJson } from './gym-core.mjs';

const labRoot = path.dirname(fileURLToPath(import.meta.url));
export const DEFAULT_DATASET_DIR = path.join(labRoot, 'work', 'datasets');

function sha256(text) {
  return createHash('sha256').update(text, 'utf8').digest('hex');
}

function buildSystemPrompt(course) {
  return [
    `You are a senior systems engineer solving a ${course.discipline} task inside GodBrain Systems & Script University.`,
    `Output ONLY the complete file contents for ${course.fileName} inside a single fenced code block. Zero prose outside the code block.`,
    `The code must compile/parse cleanly with strict warnings-as-errors${course.asan ? ' and AddressSanitizer' : ''} and pass both practice and transfer suites.`,
  ].join(' ');
}

function buildUserPrompt(course) {
  return `Course: ${course.id} — ${course.title}\n\nSpecification:\n${course.brief}`;
}

function fenceLang(track) {
  if (track === 'powershell') return 'powershell';
  if (track === 'cpp') return 'cpp';
  if (track === 'rust') return 'rust';
  return 'text';
}

export async function exportSpecialistDataset({
  systemsWorkDir = DEFAULT_SYSTEMS_WORK_DIR,
  outDir = DEFAULT_DATASET_DIR,
  track = 'all',
  includeReferences = true,
  includeHeldOut = false,
} = {}) {
  const state = await readSystemsState(systemsWorkDir);
  const sftRecords = [];
  const dpoRecords = [];
  const seenKeys = new Set();
  const byTrack = { powershell: 0, cpp: 0, rust: 0 };
  const bySource = { verified_lesson: 0, curriculum_reference: 0 };
  let hashMismatches = 0;

  const addSft = ({ course, code, source }) => {
    if (track !== 'all' && course.track !== track) return;
    const hash = sha256(code);
    const dedup = `${course.id}:${hash}`;
    if (seenKeys.has(dedup)) return;
    seenKeys.add(dedup);
    const lang = fenceLang(course.track);
    sftRecords.push({
      id: `${course.id}:${hash.slice(0, 12)}`,
      courseId: course.id,
      track: course.track,
      level: course.level,
      specialist: Boolean(course.specialist),
      asan: Boolean(course.asan),
      source,
      sourceHash: hash,
      messages: [
        { role: 'system', content: buildSystemPrompt(course) },
        { role: 'user', content: buildUserPrompt(course) },
        { role: 'assistant', content: `\`\`\`${lang}\n${code.trimEnd()}\n\`\`\`` },
      ],
    });
    byTrack[course.track] = (byTrack[course.track] ?? 0) + 1;
    bySource[source] = (bySource[source] ?? 0) + 1;
  };

  // 1. Export live verified passing lessons from Systems University runs (strict SHA-256 verification)
  for (const lesson of (state.lessons ?? [])) {
    let course;
    try { course = getSystemsCourse(lesson.courseId); } catch { continue; }
    if (!lesson.artifact || typeof lesson.sourceHash !== 'string' || !/^[a-f0-9]{64}$/i.test(lesson.sourceHash)) {
      hashMismatches++;
      continue;
    }
    let code;
    try { code = await fs.readFile(lesson.artifact, 'utf8'); } catch { continue; }
    if (!code.trim()) continue;
    if (sha256(code) !== lesson.sourceHash.toLowerCase()) {
      hashMismatches++;
      continue;
    }
    addSft({ course, code, source: 'verified_lesson' });
  }

  // 2. Optionally include verified curriculum reference solutions (all verified against native compilers + ASan)
  if (includeReferences) {
    const pool = includeHeldOut ? [...SYSTEMS_COURSES, ...HELD_OUT_BENCHMARK_TASKS] : SYSTEMS_COURSES;
    for (const course of pool) {
      if (!course.reference) continue;
      addSft({ course, code: course.reference, source: 'curriculum_reference' });
    }
  }

  // 3. Build DPO preference pairs from courses that have both a verified passing record and recorded error/diagnosis
  for (const rec of sftRecords) {
    const courseState = state.courses?.[rec.courseId];
    if (!courseState?.lastError && !courseState?.tutorDiagnosis) continue;
    const prompt = `${rec.messages[0].content}\n\n${rec.messages[1].content}`;
    const rejectedNote = [
      '// Prior rejected attempt failure mode:',
      courseState.lastError ? `// Error: ${String(courseState.lastError).slice(0, 400)}` : '',
      courseState.tutorDiagnosis ? `// Tutor autopsy: ${String(courseState.tutorDiagnosis).slice(0, 400)}` : '',
    ].filter(Boolean).join('\n');
    dpoRecords.push({
      id: `dpo:${rec.id}`,
      courseId: rec.courseId,
      track: rec.track,
      prompt,
      chosen: rec.messages[2].content,
      rejected: rejectedNote,
    });
  }

  await fs.mkdir(outDir, { recursive: true });
  const sftPath = path.join(outDir, 'sft-chat.jsonl');
  const dpoPath = path.join(outDir, 'dpo-pairs.jsonl');
  const manifestPath = path.join(outDir, 'manifest.json');

  const sftBody = sftRecords.map(r => JSON.stringify(r)).join('\n') + (sftRecords.length ? '\n' : '');
  const dpoBody = dpoRecords.map(r => JSON.stringify(r)).join('\n') + (dpoRecords.length ? '\n' : '');
  await fs.writeFile(sftPath, sftBody, 'utf8');
  await fs.writeFile(dpoPath, dpoBody, 'utf8');

  const manifest = {
    version: 1,
    generatedAt: new Date().toISOString(),
    trackFilter: track,
    includeReferences,
    includeHeldOut,
    sftCount: sftRecords.length,
    dpoCount: dpoRecords.length,
    hashMismatches,
    byTrack,
    bySource,
    files: {
      sft: { path: sftPath, sha256: sha256(sftBody), bytes: Buffer.byteLength(sftBody, 'utf8') },
      dpo: { path: dpoPath, sha256: sha256(dpoBody), bytes: Buffer.byteLength(dpoBody, 'utf8') },
    },
    recommendedCommands: {
      dryRun: `python scripts\\train_qlora_specialist.py --dataset "${sftPath}" --preset rtx4080-16gb --dry-run`,
      local4080_14b: `python scripts\\train_qlora_specialist.py --dataset "${sftPath}" --base-model Qwen/Qwen2.5-Coder-14B-Instruct --preset rtx4080-16gb --output-dir C:\\nvme\\lora-godbrain-cpp-14b`,
      vastA100_32b: `python scripts/train_qlora_specialist.py --dataset sft-chat.jsonl --base-model Qwen/Qwen3-32B --preset vast-a100-80gb --output-dir ./lora-godbrain-cpp-32b --merge`,
    },
  };
  await writeJson(manifestPath, manifest);
  return manifest;
}

async function main() {
  const { values } = parseArgs({
    args: process.argv.slice(2),
    options: {
      track: { type: 'string', default: 'all' },
      'work-dir': { type: 'string', default: DEFAULT_SYSTEMS_WORK_DIR },
      'out-dir': { type: 'string', default: DEFAULT_DATASET_DIR },
      'lessons-only': { type: 'boolean', default: false },
      'include-heldout': { type: 'boolean', default: false },
      json: { type: 'boolean', default: false },
    },
  });
  const manifest = await exportSpecialistDataset({
    systemsWorkDir: values['work-dir'],
    outDir: values['out-dir'],
    track: values.track,
    includeReferences: !values['lessons-only'],
    includeHeldOut: values['include-heldout'],
  });
  if (values.json) {
    console.log(JSON.stringify(manifest, null, 2));
  } else {
    console.log(`Exported SFT=${manifest.sftCount} (verified_lesson=${manifest.bySource.verified_lesson}, curriculum_reference=${manifest.bySource.curriculum_reference}), DPO=${manifest.dpoCount}`);
    console.log(`By track: ps=${manifest.byTrack.powershell} cpp=${manifest.byTrack.cpp} rust=${manifest.byTrack.rust}`);
    console.log(`SFT:      ${manifest.files.sft.path}`);
    console.log(`Manifest: ${path.join(values['out-dir'], 'manifest.json')}`);
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href) {
  main().catch(err => {
    console.error(`export-training-data: ${err.message}`);
    process.exit(1);
  });
}
