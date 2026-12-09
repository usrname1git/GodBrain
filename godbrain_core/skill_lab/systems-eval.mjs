// Deterministic sandboxed compiler & test-harness evaluator for Systems & Script University.
// Runs PowerShell 7 (StrictMode + AST), MSVC C++17 (/W4 /WX), and Rust 2021 (-D warnings)
// strictly inside disposable temp directories with static safety gates and hard timeouts.

import { execFile } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { promises as fs } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { promisify } from 'node:util';

const execute = promisify(execFile);
export const SYSTEMS_EVALUATOR_VERSION = 'systems-eval-v2';

const PWSH_CANDIDATES = process.platform === 'win32'
  ? [
      process.env.GODBRAIN_PWSH,
      'C:\\pwsh\\pwsh.exe',
      'C:\\Program Files\\PowerShell\\7\\pwsh.exe',
    ].filter(Boolean)
  : ['pwsh'];

const RUSTC_CANDIDATES = [
  'C:\\Program Files\\Rust stable MSVC 1.99\\bin\\rustc.exe',
  path.join(os.homedir(), '.cargo', 'bin', 'rustc.exe'),
];

const VCVARS_CANDIDATES = [
  'C:\\Program Files\\Microsoft Visual Studio\\2022\\Enterprise\\VC\\Auxiliary\\Build\\vcvars64.bat',
  'C:\\Program Files\\Microsoft Visual Studio\\2022\\Professional\\VC\\Auxiliary\\Build\\vcvars64.bat',
  'C:\\Program Files\\Microsoft Visual Studio\\2022\\Community\\VC\\Auxiliary\\Build\\vcvars64.bat',
  'C:\\Program Files\\Microsoft Visual Studio\\2022\\BuildTools\\VC\\Auxiliary\\Build\\vcvars64.bat',
];

const CPP_ALLOWED_HEADERS = new Set([
  'algorithm', 'array', 'atomic', 'bitset', 'cctype', 'cerrno', 'charconv', 'cmath', 'cstddef',
  'cstdint', 'cstring', 'functional', 'iomanip', 'iterator', 'limits', 'list', 'map', 'memory',
  'new', 'numeric', 'optional', 'queue', 'set', 'sstream', 'stack', 'stdexcept', 'string',
  'string_view', 'thread', 'tuple', 'type_traits', 'unordered_map', 'unordered_set', 'utility', 'variant', 'vector',
]);

async function firstExisting(candidates) {
  for (const c of candidates) {
    if (!c || (!c.includes('\\') && !c.includes('/'))) continue;
    try {
      await fs.access(c);
      return c;
    } catch {}
  }
  return null;
}

async function resolvePwsh() {
  return (await firstExisting(PWSH_CANDIDATES)) || 'pwsh';
}

async function resolveVcvars() {
  const direct = await firstExisting(VCVARS_CANDIDATES);
  if (direct) return direct;
  const vswhere = 'C:\\Program Files (x86)\\Microsoft Visual Studio\\Installer\\vswhere.exe';
  try {
    await fs.access(vswhere);
    const res = await runBounded(vswhere, [
      '-latest', '-products', '*',
      '-requires', 'Microsoft.VisualStudio.Component.VC.Tools.x86.x64',
      '-property', 'installationPath',
    ], os.tmpdir(), 10000);
    const root = res.stdout.trim();
    if (root) {
      const cand = path.join(root, 'VC', 'Auxiliary', 'Build', 'vcvars64.bat');
      await fs.access(cand);
      return cand;
    }
  } catch {}
  return null;
}

export function checkStaticSafety(track, code) {
  const violations = [];
  if (typeof code !== 'string' || !code.trim()) {
    return ['Empty source code.'];
  }
  if (code.length > 64 * 1024) {
    return ['Source exceeds 64 KiB cap.'];
  }
  if (track === 'powershell') {
    const forbidden = [
      [/\bInvoke-Expression\b|\biex\b|\bAdd-Type\b/i, 'Invoke-Expression/iex/Add-Type are forbidden'],
      [/\b(Start-Process|Stop-Process|Restart-Computer|Stop-Computer|saps|kill)\b/i, 'Process/host lifecycle cmdlets are forbidden'],
      [/\b(wsudo|minsudo|reg\.exe|sc\.exe|netsh|dism|bcdedit|takeown|icacls|cmd\.exe|powershell\.exe)\b/i, 'Host admin/shell binaries are forbidden'],
      [/\b(Remove-Item|Set-ItemProperty|New-ItemProperty|Clear-Item|rm|del|ri|rmdir|erase)\b/i, 'Registry/delete mutations are forbidden in katas'],
      [/\b(Invoke-WebRequest|Invoke-RestMethod|iwr|irm|Net\.WebClient|HttpClient|Sockets\.TcpClient|Sockets\.UdpClient)\b/i, 'Network access is forbidden in katas'],
      [/\[\s*(?:System\.)?(?:Diagnostics\.Process|Microsoft\.Win32\.Registry|Net\.|Runtime\.InteropServices)\b/i, 'Privileged/network .NET types are forbidden'],
      [/::\s*(Delete|DeleteFile|Move|Copy|CreateDirectory|SetAccessControl)\s*\(/i, 'Direct destructive .NET file/ACL calls are forbidden'],
    ];
    for (const [rx, msg] of forbidden) {
      if (rx.test(code)) violations.push(msg);
    }
  } else if (track === 'cpp') {
    if (/##/.test(code)) violations.push('Preprocessor token pasting (##) is forbidden');
    const includeRx = /^\s*#\s*include\s*([<"])([^>"]+)[>"]/gm;
    let m;
    while ((m = includeRx.exec(code)) !== null) {
      const delim = m[1];
      const hdr = m[2].trim();
      if (delim !== '<' || !CPP_ALLOWED_HEADERS.has(hdr)) {
        violations.push(`Disallowed C++ header: ${delim}${hdr}${delim === '<' ? '>' : '"'}`);
      }
    }
    const forbidden = [
      [/\b(system|popen|_popen|_spawn\w*|_exec\w*|exit|_Exit|quick_exit|abort|asm|__asm)\s*\(/, 'Shell/process/exit/asm calls are forbidden'],
      [/\b(CreateProcess|ShellExecute|WinExec|RegSetValue|RegDelete|DeleteFile|RemoveDirectory)\w*\s*\(/, 'Win32 process/registry/delete APIs are forbidden'],
    ];
    for (const [rx, msg] of forbidden) {
      if (rx.test(code)) violations.push(msg);
    }
  } else if (track === 'rust') {
    const forbidden = [
      [/\bunsafe\b/, 'unsafe blocks are forbidden in Rust katas'],
      [/\bextern\b/, 'extern FFI declarations are forbidden'],
      [/\b(process|Command|net|TcpStream|UdpSocket|env|ffi|os::windows|os::unix)\b/, 'OS/process/network/FFI modules are forbidden'],
      [/\bstd::fs\b|\bFile::|\binclude_bytes!|\binclude_str!|\bexit\s*\(/, 'Filesystem/macro-file/exit calls are forbidden'],
    ];
    for (const [rx, msg] of forbidden) {
      if (rx.test(code)) violations.push(msg);
    }
  }
  return violations;
}

function stripAnsi(text) {
  return String(text ?? '').replace(/\u001b\[[0-9;?]*[ -/]*[@-~]/g, '');
}

function clipOutput(text, max = 1600) {
  const s = stripAnsi(text).trim();
  return s.length > max ? `${s.slice(0, max)}...` : s;
}

let cachedAsanBinDir;
async function resolveAsanBinDir(vcvarsPath) {
  if (cachedAsanBinDir !== undefined) return cachedAsanBinDir;
  try {
    // vcvars64.bat lives at <VS>\VC\Auxiliary\Build\vcvars64.bat; MSVC tools at <VS>\VC\Tools\MSVC\<ver>\bin\Hostx64\x64
    const vcDir = path.resolve(path.dirname(vcvarsPath), '..', '..');
    const msvcRoot = path.join(vcDir, 'Tools', 'MSVC');
    const versions = (await fs.readdir(msvcRoot)).sort().reverse();
    for (const ver of versions) {
      const binDir = path.join(msvcRoot, ver, 'bin', 'Hostx64', 'x64');
      try {
        await fs.access(path.join(binDir, 'clang_rt.asan_dynamic-x86_64.dll'));
        cachedAsanBinDir = binDir;
        return binDir;
      } catch {}
    }
  } catch {}
  cachedAsanBinDir = null;
  return null;
}

function sanitizedChildEnv(dir, includeToolchain = false, extraPathDir = null) {
  const env = {};
  for (const key of ['PATH', 'Path', 'SYSTEMROOT', 'SystemRoot', 'COMSPEC', 'ComSpec', 'WINDIR', 'windir', 'NUMBER_OF_PROCESSORS', 'PROCESSOR_ARCHITECTURE', 'PATHEXT']) {
    if (process.env[key] !== undefined) env[key] = process.env[key];
  }
  if (extraPathDir) {
    const pathKey = Object.keys(env).find(k => k.toLowerCase() === 'path') || 'PATH';
    env[pathKey] = env[pathKey] ? `${extraPathDir};${env[pathKey]}` : extraPathDir;
  }
  env.NO_COLOR = '1';
  env.TEMP = dir;
  env.TMP = dir;
  env.USERPROFILE = dir;
  env.HOME = dir;
  if (includeToolchain) {
    env.RUSTUP_HOME = process.env.RUSTUP_HOME || path.join(os.homedir(), '.rustup');
    env.CARGO_HOME = process.env.CARGO_HOME || path.join(os.homedir(), '.cargo');
  }
  return env;
}

async function runBounded(exe, args, cwd, timeoutMs = 20000, includeToolchain = false, extraPathDir = null) {
  try {
    const { stdout, stderr } = await execute(exe, args, {
      cwd,
      env: sanitizedChildEnv(cwd, includeToolchain, extraPathDir),
      timeout: timeoutMs,
      windowsHide: true,
      maxBuffer: 512 * 1024,
    });
    return { ok: true, code: 0, stdout: String(stdout ?? ''), stderr: String(stderr ?? ''), spawnError: false };
  } catch (err) {
    return {
      ok: false,
      code: typeof err.code === 'number' ? err.code : 1,
      stdout: String(err.stdout || ''),
      stderr: String(err.stderr || err.message || ''),
      timedOut: Boolean(err.killed && err.signal),
      spawnError: err.code === 'ENOENT',
    };
  }
}

function hasExactPassLine(stdout, nonce) {
  const lines = String(stdout ?? '')
    .split(/\r?\n/)
    .map(l => l.trim())
    .filter(Boolean);
  return lines.length > 0 && lines[lines.length - 1] === `PASS:${nonce}`;
}

async function evalPowerShell(course, code, seed, nonce, dir) {
  const pwsh = await resolvePwsh();
  const solPath = path.join(dir, course.fileName);
  const harnessPath = path.join(dir, 'harness.ps1');
  await fs.writeFile(solPath, code, 'utf8');
  await fs.writeFile(harnessPath, course.harness(seed, nonce), 'utf8');

  // Step 1: strict AST parse gate + enforce only FunctionDefinitionAst / Set-StrictMode at top level
  const parseCmd = [
    "$t=$null;$e=$null;",
    `$ast=[System.Management.Automation.Language.Parser]::ParseFile('${solPath.replace(/'/g, "''")}',[ref]$t,[ref]$e);`,
    "if($e.Count -gt 0){$e|%{$_.Message};exit 2}",
    "$bad=@($ast.EndBlock.Statements | Where-Object { -not ($_ -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and $_.Extent.Text.Trim() -notmatch '^(?i)Set-StrictMode\\b' });",
    "if($bad.Count -gt 0){Write-Error ('Top-level statements outside function definitions are forbidden: ' + $bad[0].Extent.Text);exit 3}"
  ].join('');
  const parsed = await runBounded(pwsh, ['-NoLogo', '-NoProfile', '-NonInteractive', '-Command', parseCmd], dir, 15000);
  if (parsed.spawnError) {
    return { passed: false, stage: 'infra', infraError: true, detail: clipOutput(parsed.stderr || `pwsh not found (${pwsh})`) };
  }
  if (!parsed.ok) {
    return {
      passed: false,
      stage: 'parse',
      detail: clipOutput((parsed.stdout + '\n' + parsed.stderr).trim()),
    };
  }

  // Step 2: execute isolated harness
  const ran = await runBounded(pwsh, ['-NoLogo', '-NoProfile', '-NonInteractive', '-File', harnessPath], dir, 15000);
  if (ran.spawnError) {
    return { passed: false, stage: 'infra', infraError: true, detail: clipOutput(ran.stderr) };
  }
  const passed = ran.ok && hasExactPassLine(ran.stdout, nonce);
  return {
    passed,
    stage: passed ? 'passed' : 'test',
    detail: passed ? `PASS:${seed}` : clipOutput(ran.stderr || ran.stdout || `exit=${ran.code}`),
  };
}

async function evalCpp(course, code, seed, nonce, dir) {
  const vcvars = await resolveVcvars();
  if (!vcvars) {
    return { passed: false, stage: 'infra', infraError: true, detail: 'Visual Studio x64 vcvars64.bat not found' };
  }
  const solPath = path.join(dir, course.fileName);
  const mainPath = path.join(dir, 'harness.cpp');
  const outExe = path.join(dir, 'harness.exe');
  await fs.writeFile(solPath, code, 'utf8');
  await fs.writeFile(mainPath, course.harness(seed, nonce), 'utf8');

  const asanBinDir = course.asan ? await resolveAsanBinDir(vcvars) : null;
  if (course.asan && !asanBinDir) {
    return {
      passed: false,
      stage: 'infra',
      infraError: true,
      detail: 'MSVC AddressSanitizer runtime (clang_rt.asan_dynamic-x86_64.dll) not found',
    };
  }
  const asanFlags = course.asan ? '/Zi /fsanitize=address ' : '';
  const buildBat = path.join(dir, 'build.cmd');
  const batBody = `@echo off\r\ncall "${vcvars}" >nul\r\ncd /d "${dir}"\r\ncl /nologo /std:c++17 /EHsc /W4 /WX ${asanFlags}/Fe:"${outExe}" "${mainPath}"\r\n`;
  await fs.writeFile(buildBat, batBody, 'utf8');
  const compiled = await runBounded('cmd.exe', ['/d', '/c', buildBat], dir, 60000);
  if (!compiled.ok) {
    return {
      passed: false,
      stage: 'compile',
      detail: clipOutput(compiled.stdout + '\n' + compiled.stderr),
    };
  }

  const ran = await runBounded(outExe, [], dir, 15000, false, asanBinDir);
  const passed = ran.ok && hasExactPassLine(ran.stdout, nonce);
  return {
    passed,
    stage: passed ? 'passed' : 'test',
    detail: passed ? `PASS:${seed}` : clipOutput(ran.stderr || ran.stdout || `exit=${ran.code}`),
  };
}

async function evalRust(course, code, seed, nonce, dir) {
  const rustc = (await firstExisting(RUSTC_CANDIDATES)) || 'rustc';
  const solPath = path.join(dir, course.fileName);
  const mainPath = path.join(dir, 'main.rs');
  const outExe = path.join(dir, 'harness.exe');
  await fs.writeFile(solPath, code, 'utf8');
  await fs.writeFile(mainPath, course.harness(seed, nonce), 'utf8');

  const compiled = await runBounded(
    rustc,
    ['--edition=2021', '-D', 'warnings', mainPath, '-o', outExe],
    dir,
    30000,
    true,
  );
  if (compiled.spawnError) {
    return { passed: false, stage: 'infra', infraError: true, detail: clipOutput(compiled.stderr || `rustc not found (${rustc})`) };
  }
  if (!compiled.ok) {
    return {
      passed: false,
      stage: 'compile',
      detail: clipOutput(compiled.stderr || compiled.stdout),
    };
  }

  const ran = await runBounded(outExe, [], dir, 10000);
  const passed = ran.ok && hasExactPassLine(ran.stdout, nonce);
  return {
    passed,
    stage: passed ? 'passed' : 'test',
    detail: passed ? `PASS:${seed}` : clipOutput(ran.stderr || ran.stdout || `exit=${ran.code}`),
  };
}

export async function evaluateSystemsCourse(course, code) {
  const safety = checkStaticSafety(course.track, code);
  if (safety.length > 0) {
    return {
      passed: false,
      evaluatorVersion: SYSTEMS_EVALUATOR_VERSION,
      splits: [{ split: 'static-safety', passed: false, stage: 'safety', detail: safety.join('; ') }],
    };
  }

  const splits = [];
  for (const [split, seed] of [['practice', 1], ['transfer', 2]]) {
    const nonce = randomBytes(12).toString('hex');
    const tmpDir = await fs.mkdtemp(path.join(os.tmpdir(), `gb-sysgym-${course.id}-${split}-`));
    try {
      let res;
      if (course.track === 'powershell') res = await evalPowerShell(course, code, seed, nonce, tmpDir);
      else if (course.track === 'cpp') res = await evalCpp(course, code, seed, nonce, tmpDir);
      else if (course.track === 'rust') res = await evalRust(course, code, seed, nonce, tmpDir);
      else throw new Error(`Unsupported track: ${course.track}`);
      splits.push({ split, seed, ...res });
      if (!res.passed) break;
    } finally {
      await fs.rm(tmpDir, { recursive: true, force: true }).catch(() => {});
    }
  }

  const passed = splits.length === 2 && splits.every(s => s.passed);
  return {
    passed,
    infraError: splits.some(s => s.infraError),
    evaluatorVersion: SYSTEMS_EVALUATOR_VERSION,
    splits,
  };
}
