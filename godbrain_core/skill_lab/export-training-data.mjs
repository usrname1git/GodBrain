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
const repoRoot = path.resolve(labRoot, '..', '..');
export const DEFAULT_DATASET_DIR = path.join(labRoot, 'work', 'datasets');

const EXCLUDED_DIRS = new Set([
  '.git', 'node_modules', 'build', 'target', 'out', 'dist', 'cache', 'work',
  'LLM', 'archive', 'smart_contracts', 'vendor', 'third_party', '__pycache__', '.venv',
]);

const EXCLUDED_FILES = new Set([
  'httplib.h', 'json.hpp', 'stb_image.h', 'stb_image_write.h',
]);

const SECRET_PATTERNS = [
  /\b(?:ghp|gho|ghu|ghs|ghr|github_pat)_[A-Za-z0-9_]{10,}\b/,
  /\bsk-[A-Za-z0-9_-]{16,}\b/,
  /\bhf_[A-Za-z0-9]{16,}\b/,
  /-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----/,
  /mongodb(?:\+srv)?:\/\/[^/\s"']+:[^@\s"']+@/i,
  /\bBearer\s+[A-Za-z0-9._-]{20,}\b/,
  /\b100\.(?:6[4-9]|[7-9]\d|1[0-1]\d|12[0-7])\.\d{1,3}\.\d{1,3}\b/,
];

function containsSensitiveMaterial(text) {
  return SECRET_PATTERNS.some(rx => rx.test(text));
}

function trackForExtension(ext) {
  const e = ext.toLowerCase();
  if (e === '.cpp' || e === '.hpp' || e === '.h' || e === '.cc' || e === '.c') return 'cpp';
  if (e === '.rs') return 'rust';
  if (e === '.ps1' || e === '.psm1') return 'powershell';
  return null;
}

function disciplineForTrack(track) {
  if (track === 'cpp') return 'C++17 /W4 /WX';
  if (track === 'rust') return 'Rust 2021 -D warnings';
  if (track === 'powershell') return 'PowerShell 7';
  return track;
}

async function collectRepoCodeFiles(rootDir, subDirs, maxFiles = 200, track = 'all') {
  const results = [];
  const walk = async (dir) => {
    if (results.length >= maxFiles) return;
    let entries;
    try { entries = await fs.readdir(dir, { withFileTypes: true }); } catch { return; }
    entries.sort((a, b) => a.name.localeCompare(b.name));
    for (const ent of entries) {
      if (results.length >= maxFiles) break;
      if (ent.isSymbolicLink()) continue;
      const full = path.join(dir, ent.name);
      if (ent.isDirectory()) {
        if (EXCLUDED_DIRS.has(ent.name)) continue;
        await walk(full);
      } else if (ent.isFile()) {
        if (EXCLUDED_FILES.has(ent.name)) continue;
        const tr = trackForExtension(path.extname(ent.name));
        if (!tr || (track !== 'all' && tr !== track)) continue;
        results.push({ full, rel: path.relative(rootDir, full).replaceAll('\\', '/'), track: tr });
      }
    }
  };
  for (const sub of subDirs) {
    const start = sub ? path.join(rootDir, sub) : rootDir;
    await walk(start);
  }
  return results;
}

function summarizeModuleBrief(relPath, track, code) {
  const lines = code.split(/\r?\n/);
  const leadingComments = [];
  for (const l of lines.slice(0, 12)) {
    const t = l.trim();
    if (t.startsWith('//') || t.startsWith('#')) {
      const clean = t.replace(/^(\/\/|#)+\s*/, '').trim();
      if (clean && !clean.startsWith('pragma') && !clean.startsWith('include')) leadingComments.push(clean);
    } else if (t) {
      break;
    }
  }
  const symbols = [];
  if (track === 'cpp') {
    for (const m of code.matchAll(/^\s*(?:class|struct|enum\s+class)\s+([A-Za-z_]\w*)/gm)) symbols.push(m[1]);
    for (const m of code.matchAll(/^\s*(?:inline\s+|static\s+)?[A-Za-z_][\w:<>,\s*&]{1,40}\s+([a-z_]\w*)\s*\([^;{}]*\)\s*(?:const\s*)?(?:noexcept\s*)?\{/gm)) {
      if (!['if', 'for', 'while', 'switch', 'catch'].includes(m[1])) symbols.push(m[1]);
    }
  } else if (track === 'rust') {
    for (const m of code.matchAll(/^\s*pub\s+(?:struct|enum|fn|trait)\s+([A-Za-z_]\w*)/gm)) symbols.push(m[1]);
  } else if (track === 'powershell') {
    for (const m of code.matchAll(/^\s*function\s+([A-Za-z0-9_-]+)/gm)) symbols.push(m[1]);
  }
  const uniqSyms = [...new Set(symbols)].slice(0, 10);
  const parts = [`Implement the production module \`${relPath}\` (${disciplineForTrack(track)}).`];
  if (leadingComments.length) parts.push(`Purpose: ${leadingComments.slice(0, 3).join(' ')}`);
  if (uniqSyms.length) parts.push(`Key types/functions: ${uniqSyms.join(', ')}.`);
  parts.push('Preserve strict safety, fail-closed error handling, bounded resource cleanup, and zero warnings.');
  return parts.join('\n');
}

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
  includeRepoModules = true,
  repoDirs = [repoRoot],
} = {}) {
  const state = await readSystemsState(systemsWorkDir);
  const sftRecords = [];
  const dpoRecords = [];
  const seenKeys = new Set();
  const byTrack = { powershell: 0, cpp: 0, rust: 0 };
  const bySource = { verified_lesson: 0, curriculum_reference: 0, repo_module: 0 };
  let hashMismatches = 0;
  let skippedSensitive = 0;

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

  // 2b. Optionally harvest bounded, secret-scrubbed production C++/Rust/PowerShell modules from local repos
  if (includeRepoModules && Array.isArray(repoDirs)) {
    for (const dir of repoDirs) {
      if (!dir) continue;
      const absDir = path.resolve(dir);
      const isGodBrain = absDir.toLowerCase() === repoRoot.toLowerCase();
      const subDirs = isGodBrain
        ? ['godbrain_core/cpp_kernel', 'godbrain_core/cpp_memory_store', 'godbrain_core/cpp_tools', 'godbrain_core/polymarket_paper', 'godbrain_core/polygon_searcher', 'godbrain_core/polygon_observer', 'scripts']
        : [''];
      const files = await collectRepoCodeFiles(absDir, subDirs, 240, track);
      const repoTag = path.basename(absDir).toLowerCase().replace(/[^a-z0-9_-]+/g, '-');
      for (const f of files) {
        if (track !== 'all' && f.track !== track) continue;
        let code;
        try { code = await fs.readFile(f.full, 'utf8'); } catch { continue; }
        const bytes = Buffer.byteLength(code, 'utf8');
        if (bytes < 400 || bytes > 18000) continue;
        if (containsSensitiveMaterial(code)) {
          skippedSensitive++;
          continue;
        }
        const syntheticCourse = {
          id: `repo-${repoTag}-${f.rel.replace(/[^A-Za-z0-9]+/g, '-').toLowerCase()}`,
          track: f.track,
          discipline: disciplineForTrack(f.track),
          level: 15,
          specialist: true,
          asan: false,
          title: `Production module ${f.rel}`,
          fileName: path.basename(f.rel),
          brief: summarizeModuleBrief(f.rel, f.track, code),
        };
        addSft({ course: syntheticCourse, code, source: 'repo_module' });
      }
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
    includeRepoModules,
    sftCount: sftRecords.length,
    dpoCount: dpoRecords.length,
    hashMismatches,
    skippedSensitive,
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
      'no-repo-modules': { type: 'boolean', default: false },
      'extra-repo': { type: 'string', multiple: true },
      'include-heldout': { type: 'boolean', default: false },
      json: { type: 'boolean', default: false },
    },
  });
  const extraRepos = Array.isArray(values['extra-repo']) ? values['extra-repo'].filter(Boolean) : [];
  const manifest = await exportSpecialistDataset({
    systemsWorkDir: values['work-dir'],
    outDir: values['out-dir'],
    track: values.track,
    includeReferences: !values['lessons-only'],
    includeHeldOut: values['include-heldout'],
    includeRepoModules: !values['lessons-only'] && !values['no-repo-modules'],
    repoDirs: [repoRoot, ...extraRepos],
  });
  if (values.json) {
    console.log(JSON.stringify(manifest, null, 2));
  } else {
    console.log(`Exported SFT=${manifest.sftCount} (verified_lesson=${manifest.bySource.verified_lesson}, curriculum_reference=${manifest.bySource.curriculum_reference}, repo_module=${manifest.bySource.repo_module}), DPO=${manifest.dpoCount}`);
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
