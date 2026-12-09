// Layer 1: Deterministic "Carmack" C++17 static analysis + ASan + optional bounded local :8888 triage.
// Zero cloud cost, read-only against repository sources, runs MSVC /W4 /analyze, MSVC /Zi /fsanitize=address
// on offline kernel tests, and VS LLVM clang-tidy into disposable temp directories.

import { execFile } from 'node:child_process';
import { promises as fs } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { parseArgs, promisify } from 'node:util';
import { cs2ShouldSleep, discoverModel, mouthShouldHold, selectEndpoint } from './systems-gym.mjs';
import { writeJson } from './gym-core.mjs';

const execute = promisify(execFile);
const labRoot = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(labRoot, '..', '..');

const KERNEL_SOURCES = [
  'main.cpp', 'kernel.cpp', 'surgery.cpp', 'telemetry.cpp',
  'memory.cpp', 'local_edit.cpp', 'local_tools.cpp', 'phone_desk.cpp',
];

const DEFAULT_ASAN_TESTS = [
  { test: 'local_path_test.cpp', extra: [] },
  { test: 'priv_exec_test.cpp', extra: [] },
  { test: 'thinking_cmd_test.cpp', extra: [] },
  { test: 'tool_evidence_test.cpp', extra: [] },
  { test: 'tool_round_test.cpp', extra: [] },
  { test: 'unused49_test.cpp', extra: [] },
  { test: 'surgery_outcome_test.cpp', extra: ['surgery.cpp'] },
];

const VCVARS_CANDIDATES = [
  'C:\\Program Files\\Microsoft Visual Studio\\2022\\Enterprise\\VC\\Auxiliary\\Build\\vcvars64.bat',
  'C:\\Program Files\\Microsoft Visual Studio\\2022\\Professional\\VC\\Auxiliary\\Build\\vcvars64.bat',
  'C:\\Program Files\\Microsoft Visual Studio\\2022\\Community\\VC\\Auxiliary\\Build\\vcvars64.bat',
  'C:\\Program Files\\Microsoft Visual Studio\\2022\\BuildTools\\VC\\Auxiliary\\Build\\vcvars64.bat',
];

const CLANG_TIDY_CANDIDATES = [
  'C:\\Program Files\\Microsoft Visual Studio\\2022\\Enterprise\\VC\\Tools\\Llvm\\x64\\bin\\clang-tidy.exe',
  'C:\\Program Files\\Microsoft Visual Studio\\2022\\Professional\\VC\\Tools\\Llvm\\x64\\bin\\clang-tidy.exe',
  'C:\\Program Files\\Microsoft Visual Studio\\2022\\Community\\VC\\Tools\\Llvm\\x64\\bin\\clang-tidy.exe',
  'C:\\Program Files\\Microsoft Visual Studio\\2022\\BuildTools\\VC\\Tools\\Llvm\\x64\\bin\\clang-tidy.exe',
  'C:\\Program Files\\LLVM\\bin\\clang-tidy.exe',
];

async function firstExisting(paths) {
  for (const p of paths) {
    try { await fs.access(p); return p; } catch {}
  }
  return null;
}

async function resolveAsanBinDir(vcvarsPath) {
  try {
    const vcDir = path.resolve(path.dirname(vcvarsPath), '..', '..');
    const msvcRoot = path.join(vcDir, 'Tools', 'MSVC');
    const versions = (await fs.readdir(msvcRoot)).sort().reverse();
    for (const ver of versions) {
      const binDir = path.join(msvcRoot, ver, 'bin', 'Hostx64', 'x64');
      try {
        await fs.access(path.join(binDir, 'clang_rt.asan_dynamic-x86_64.dll'));
        return binDir;
      } catch {}
    }
  } catch {}
  return null;
}

export function parseMsvcDiagnostics(output, rootDir = repoRoot) {
  const normRoot = path.resolve(rootDir).toLowerCase();
  const findings = [];
  const seen = new Set();
  const rx = /^([A-Za-z]:\\[^(\r\n]+)\((\d+)(?:,\d+)?\)\s*:\s*(warning|error)\s+(C\d+)\s*:\s*(.+)$/i;
  for (const rawLine of String(output ?? '').split(/\r?\n/)) {
    const m = rawLine.trim().match(rx);
    if (!m) continue;
    const absFile = path.resolve(m[1]);
    if (!absFile.toLowerCase().startsWith(normRoot + path.sep)) continue;
    const rel = path.relative(rootDir, absFile).replaceAll('\\', '/');
    const line = Number(m[2]);
    const severity = m[3].toLowerCase();
    const code = m[4].toUpperCase();
    const message = m[5].trim();
    const key = `${rel}:${line}:${code}`;
    if (seen.has(key)) continue;
    seen.add(key);
    findings.push({ tool: 'msvc-analyze', file: rel, line, severity, code, message });
  }
  return findings;
}

export function parseClangTidyDiagnostics(output, rootDir = repoRoot) {
  const normRoot = path.resolve(rootDir).toLowerCase();
  const findings = [];
  const seen = new Set();
  const rx = /^([A-Za-z]:\\[^:\r\n]+):(\d+):(\d+):\s*(warning|error):\s*(.+?)\s+\[([^\]]+)\]$/;
  for (const rawLine of String(output ?? '').split(/\r?\n/)) {
    const m = rawLine.trim().match(rx);
    if (!m) continue;
    const absFile = path.resolve(m[1]);
    if (!absFile.toLowerCase().startsWith(normRoot + path.sep)) continue;
    const rel = path.relative(rootDir, absFile).replaceAll('\\', '/');
    const line = Number(m[2]);
    const severity = m[4].toLowerCase();
    const message = m[5].trim();
    const code = m[6].trim();
    const key = `${rel}:${line}:${code}`;
    if (seen.has(key)) continue;
    seen.add(key);
    findings.push({ tool: 'clang-tidy', file: rel, line, severity, code, message });
  }
  return findings;
}

async function runCmd(exe, args, cwd, timeoutMs = 120000, extraPathDir = null) {
  const env = { ...process.env, NO_COLOR: '1' };
  if (extraPathDir) {
    const pathKey = Object.keys(env).find(k => k.toLowerCase() === 'path') || 'PATH';
    env[pathKey] = env[pathKey] ? `${extraPathDir};${env[pathKey]}` : extraPathDir;
  }
  try {
    const { stdout, stderr } = await execute(exe, args, {
      cwd, env, timeout: timeoutMs, windowsHide: true, maxBuffer: 4 * 1024 * 1024,
    });
    return { ok: true, code: 0, stdout: String(stdout ?? ''), stderr: String(stderr ?? '') };
  } catch (err) {
    return {
      ok: false,
      code: typeof err.code === 'number' ? err.code : 1,
      stdout: String(err.stdout ?? ''),
      stderr: String(err.stderr ?? err.message ?? ''),
      timedOut: Boolean(err.killed && err.signal),
    };
  }
}

export async function runMsvcAnalyze({
  rootDir = repoRoot,
  files = KERNEL_SOURCES,
  timeoutMs = 180000,
} = {}) {
  const vcvars = await firstExisting(VCVARS_CANDIDATES);
  if (!vcvars) return { available: false, findings: [], error: 'vcvars64.bat not found' };
  const kernelDir = path.join(rootDir, 'godbrain_core', 'cpp_kernel');
  const existing = [];
  for (const f of files) {
    const p = path.join(kernelDir, f);
    try { await fs.access(p); existing.push(f); } catch {}
  }
  if (!existing.length) return { available: true, findings: [], filesChecked: [] };

  const tmpDir = await fs.mkdtemp(path.join(os.tmpdir(), 'gb-cpp-analyze-'));
  try {
    const bat = path.join(tmpDir, 'analyze.cmd');
    const fileArgs = existing.map(f => `"${path.join(kernelDir, f)}"`).join(' ');
    const body = [
      '@echo off',
      `call "${vcvars}" >nul`,
      `cd /d "${tmpDir}"`,
      `cl /nologo /std:c++17 /EHsc /W4 /analyze:only /analyze:external- /I"${kernelDir}" ${fileArgs}`,
    ].join('\r\n') + '\r\n';
    await fs.writeFile(bat, body, 'utf8');
    const res = await runCmd('cmd.exe', ['/d', '/c', bat], tmpDir, timeoutMs);
    const findings = parseMsvcDiagnostics(`${res.stdout}\n${res.stderr}`, rootDir);
    return {
      available: true,
      exitCode: res.code,
      timedOut: Boolean(res.timedOut),
      filesChecked: existing,
      findings,
    };
  } finally {
    await fs.rm(tmpDir, { recursive: true, force: true });
  }
}

export async function runAsanKernelTests({
  rootDir = repoRoot,
  tests = DEFAULT_ASAN_TESTS,
  timeoutMs = 90000,
} = {}) {
  const vcvars = await firstExisting(VCVARS_CANDIDATES);
  if (!vcvars) return { available: false, results: [], error: 'vcvars64.bat not found' };
  const asanBinDir = await resolveAsanBinDir(vcvars);
  if (!asanBinDir) return { available: false, results: [], error: 'clang_rt.asan_dynamic-x86_64.dll not found' };

  const kernelDir = path.join(rootDir, 'godbrain_core', 'cpp_kernel');
  const results = [];
  for (const item of tests) {
    const testFile = typeof item === 'string' ? item : item.test;
    const extraFiles = typeof item === 'string' ? [] : (item.extra ?? []);
    const full = path.join(kernelDir, testFile);
    try { await fs.access(full); } catch { continue; }
    const sources = [full, ...extraFiles.map(f => path.join(kernelDir, f))];
    const tmpDir = await fs.mkdtemp(path.join(os.tmpdir(), 'gb-asan-test-'));
    try {
      // Place test binary two levels deep with a sibling logs/ dir at tmpDir so
      // local_tools::repo_root() (exe_dir\..\..) resolves strictly inside tmpDir.
      const binDir = path.join(tmpDir, 'godbrain_core', 'cpp_kernel');
      await fs.mkdir(binDir, { recursive: true });
      await fs.mkdir(path.join(tmpDir, 'logs'), { recursive: true });
      const exe = path.join(binDir, testFile.replace(/\.cpp$/i, '.exe'));
      const bat = path.join(tmpDir, 'build.cmd');
      const srcArgs = sources.map(s => `"${s}"`).join(' ');
      const body = [
        '@echo off',
        `call "${vcvars}" >nul`,
        `cd /d "${binDir}"`,
        `cl /nologo /std:c++17 /EHsc /W4 /Zi /fsanitize=address /I"${kernelDir}" /Fe:"${exe}" ${srcArgs} /link advapi32.lib user32.lib iphlpapi.lib winhttp.lib pdh.lib dxgi.lib`,
      ].join('\r\n') + '\r\n';
      await fs.writeFile(bat, body, 'utf8');
      const compiled = await runCmd('cmd.exe', ['/d', '/c', bat], binDir, timeoutMs);
      if (!compiled.ok) {
        results.push({
          test: testFile,
          stage: 'compile',
          passed: false,
          detail: (`${compiled.stdout}\n${compiled.stderr}`).trim().slice(0, 800),
        });
        continue;
      }
      const ran = await runCmd(exe, [], binDir, 30000, asanBinDir);
      const asanHit = /AddressSanitizer|ERROR: AddressSanitizer/i.test(`${ran.stdout}\n${ran.stderr}`);
      results.push({
        test: testFile,
        stage: ran.ok && !asanHit ? 'passed' : (asanHit ? 'asan_violation' : 'runtime_fail'),
        passed: ran.ok && !asanHit,
        asanHit,
        exitCode: ran.code,
        detail: ran.ok && !asanHit ? 'PASS (ASan clean)' : (`${ran.stderr}\n${ran.stdout}`).trim().slice(0, 800),
      });
    } finally {
      await fs.rm(tmpDir, { recursive: true, force: true });
    }
  }
  return { available: true, results };
}

export async function runClangTidy({
  rootDir = repoRoot,
  files = ['priv_exec.h', 'protected_read.h', 'thinking_cmd.h', 'tool_evidence.h'],
  timeoutMs = 120000,
} = {}) {
  const tidy = await firstExisting(CLANG_TIDY_CANDIDATES);
  if (!tidy) return { available: false, findings: [], error: 'clang-tidy.exe not found' };
  const kernelDir = path.join(rootDir, 'godbrain_core', 'cpp_kernel');
  const existing = [];
  for (const f of files) {
    const p = path.join(kernelDir, f);
    try { await fs.access(p); existing.push(p); } catch {}
  }
  if (!existing.length) return { available: true, findings: [], filesChecked: [] };

  const vcvars = await firstExisting(VCVARS_CANDIDATES);
  const tmpDir = await fs.mkdtemp(path.join(os.tmpdir(), 'gb-clang-tidy-'));
  try {
    const fileArgs = existing.map(p => `"${p}"`).join(' ');
    const tidyCmd = `"${tidy}" -checks=-*,bugprone-*,cert-*,concurrency-*,clang-analyzer-*,-bugprone-easily-swappable-parameters --quiet ${fileArgs} -- -std=c++17 -x c++ -fms-compatibility -fms-extensions -I"${kernelDir}"`;
    let res;
    if (vcvars) {
      const bat = path.join(tmpDir, 'tidy.cmd');
      await fs.writeFile(bat, `@echo off\r\ncall "${vcvars}" >nul\r\ncd /d "${kernelDir}"\r\n${tidyCmd}\r\n`, 'utf8');
      res = await runCmd('cmd.exe', ['/d', '/c', bat], kernelDir, timeoutMs);
    } else {
      const args = [
        '-checks=-*,bugprone-*,cert-*,concurrency-*,clang-analyzer-*,-bugprone-easily-swappable-parameters',
        '--quiet',
        ...existing,
        '--',
        '-std=c++17',
        '-x', 'c++',
        `-I${kernelDir}`,
      ];
      res = await runCmd(tidy, args, kernelDir, timeoutMs);
    }
    const findings = parseClangTidyDiagnostics(`${res.stdout}\n${res.stderr}`, rootDir)
      .filter(f => f.code !== 'clang-diagnostic-error');
    return {
      available: true,
      binary: tidy,
      filesChecked: existing.map(p => path.relative(rootDir, p).replaceAll('\\', '/')),
      findings,
    };
  } finally {
    await fs.rm(tmpDir, { recursive: true, force: true });
  }
}

export async function extractBoundedSlice(rootDir, relFile, targetLine, radius = 30) {
  const abs = path.resolve(rootDir, relFile);
  const raw = await fs.readFile(abs, 'utf8');
  const lines = raw.split(/\r?\n/);
  const start = Math.max(1, targetLine - radius);
  const end = Math.min(lines.length, targetLine + radius);
  const numbered = [];
  for (let i = start; i <= end; i++) {
    const mark = i === targetLine ? '>>>' : '   ';
    numbered.push(`${mark} ${String(i).padStart(5)}: ${lines[i - 1]}`);
  }
  return numbered.join('\n');
}

export async function triageFindingsLocally({
  rootDir = repoRoot,
  findings,
  endpoint,
  model,
  maxItems = 8,
  timeoutSec = 90,
} = {}) {
  if (!findings?.length) return [];
  if (await cs2ShouldSleep(rootDir)) throw new Error('CS2 pause hold is active; skipping local LLM triage.');
  const resolvedEndpoint = await selectEndpoint(endpoint);
  if (await mouthShouldHold(resolvedEndpoint)) throw new Error('Mouth pause hold is active; skipping local LLM triage.');
  const resolvedModel = await discoverModel(resolvedEndpoint, model);
  const triaged = [];
  const selected = findings.slice(0, maxItems);
  for (const f of selected) {
    if (await cs2ShouldSleep(rootDir)) throw new Error('CS2 pause hold became active during local LLM triage; aborting.');
    if (await mouthShouldHold(resolvedEndpoint)) throw new Error('Mouth pause hold became active during local LLM triage; aborting.');
    const slice = await extractBoundedSlice(rootDir, f.file, f.line, 28);
    const system = [
      'You are a principal Windows C++17 security and systems auditor (Carmack discipline).',
      'Classify ONE static-analyzer finding on a bounded code slice.',
      'Return ONLY compact JSON: {"verdict":"real_bug"|"false_positive"|"hardening","severity":"high"|"medium"|"low","reason":"<=200 chars","fix":"<=240 chars"}.',
    ].join(' ');
    const user = `Finding: [${f.tool}] ${f.file}:${f.line} ${f.code} — ${f.message}\n\nCode slice:\n\`\`\`cpp\n${slice}\n\`\`\``;
    const headers = { 'Content-Type': 'application/json' };
    if (process.env.GODBRAIN_GYM_TOKEN) headers.Authorization = `Bearer ${process.env.GODBRAIN_GYM_TOKEN}`;
    const res = await fetch(`${resolvedEndpoint}/chat/completions`, {
      method: 'POST',
      headers,
      redirect: 'error',
      signal: AbortSignal.timeout(timeoutSec * 1000),
      body: JSON.stringify({
        model: resolvedModel,
        messages: [{ role: 'system', content: system }, { role: 'user', content: user }],
        temperature: 0.1,
        max_tokens: 384,
        stream: false,
        chat_template_kwargs: { enable_thinking: false },
      }),
    });
    if (!res.ok) throw new Error(`Local review HTTP ${res.status}`);
    const body = await res.json();
    const raw = String(body?.choices?.[0]?.message?.content ?? '').trim();
    let parsed = null;
    try {
      const m = raw.match(/\{[\s\S]*\}/);
      if (m) parsed = JSON.parse(m[0]);
    } catch {}
    triaged.push({
      ...f,
      model: resolvedModel,
      triage: parsed ?? { verdict: 'unparsed', severity: 'low', reason: raw.slice(0, 200), fix: '' },
    });
  }
  return triaged;
}

export function renderAuditMarkdown(report) {
  const lines = [
    `# GodBrain C++ Deterministic Audit`,
    ``,
    `- Generated: \`${report.generatedAt}\``,
    `- MSVC \`/analyze\` findings: **${report.msvcAnalyze?.findings?.length ?? 0}** (files: ${(report.msvcAnalyze?.filesChecked ?? []).length})`,
    `- ASan kernel tests: **${(report.asanTests?.results ?? []).filter(r => r.passed).length}/${(report.asanTests?.results ?? []).length}** passed`,
    `- \`clang-tidy\` findings: **${report.clangTidy?.findings?.length ?? 0}**`,
    `- Local LLM triaged: **${(report.localTriage ?? []).length}**`,
    ``,
  ];
  if ((report.asanTests?.results ?? []).length) {
    lines.push(`## ASan Unit Tests`);
    for (const r of report.asanTests.results) {
      lines.push(`- [${r.passed ? 'PASS' : 'FAIL'}] \`${r.test}\` (${r.stage})${r.passed ? '' : `: ${r.detail.replace(/\s+/g, ' ').slice(0, 180)}`}`);
    }
    lines.push('');
  }
  const allFindings = [...(report.msvcAnalyze?.findings ?? []), ...(report.clangTidy?.findings ?? [])];
  if (allFindings.length) {
    lines.push(`## Static Analysis Findings (top 40)`);
    for (const f of allFindings.slice(0, 40)) {
      lines.push(`- \`${f.file}:${f.line}\` [${f.tool}/${f.code}] ${f.message}`);
    }
    lines.push('');
  }
  if ((report.localTriage ?? []).length) {
    lines.push(`## Local Model Triage`);
    for (const t of report.localTriage) {
      lines.push(`- \`${t.file}:${t.line}\` [${t.code}] -> **${t.triage.verdict}** (${t.triage.severity}): ${t.triage.reason}${t.triage.fix ? ` | Fix: ${t.triage.fix}` : ''}`);
    }
    lines.push('');
  }
  return lines.join('\n');
}

async function main() {
  const { values } = parseArgs({
    args: process.argv.slice(2),
    options: {
      'skip-analyze': { type: 'boolean', default: false },
      'skip-asan': { type: 'boolean', default: false },
      'skip-tidy': { type: 'boolean', default: false },
      'with-local-review': { type: 'boolean', default: false },
      'max-review': { type: 'string', default: '8' },
      endpoint: { type: 'string' },
      model: { type: 'string' },
      files: { type: 'string' },
      out: { type: 'string', default: path.join(repoRoot, 'logs', 'cpp-audit-latest.json') },
      json: { type: 'boolean', default: false },
    },
  });
  const fileList = values.files ? values.files.split(',').map(s => s.trim()).filter(Boolean) : undefined;
  const msvcAnalyze = values['skip-analyze'] ? { skipped: true, findings: [] } : await runMsvcAnalyze({ files: fileList });
  const asanTests = values['skip-asan'] ? { skipped: true, results: [] } : await runAsanKernelTests();
  const clangTidy = values['skip-tidy'] ? { skipped: true, findings: [] } : await runClangTidy();
  const combined = [...(msvcAnalyze.findings ?? []), ...(clangTidy.findings ?? [])];
  const localTriage = values['with-local-review'] && combined.length
    ? await triageFindingsLocally({
        findings: combined,
        endpoint: values.endpoint,
        model: values.model,
        maxItems: Number(values['max-review']),
      })
    : [];
  const report = {
    version: 1,
    generatedAt: new Date().toISOString(),
    msvcAnalyze,
    asanTests,
    clangTidy,
    localTriage,
  };
  await fs.mkdir(path.dirname(values.out), { recursive: true });
  await writeJson(values.out, report);
  const mdPath = values.out.replace(/\.json$/i, '.md');
  await fs.writeFile(mdPath, renderAuditMarkdown(report), 'utf8');
  if (values.json) {
    console.log(JSON.stringify(report, null, 2));
  } else {
    console.log(renderAuditMarkdown(report));
    console.log(`Saved: ${values.out} and ${mdPath}`);
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href) {
  main().catch(err => {
    console.error(`cpp-audit: ${err.message}`);
    process.exit(1);
  });
}
