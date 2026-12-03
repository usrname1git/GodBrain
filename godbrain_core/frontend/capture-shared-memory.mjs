import { randomUUID } from 'node:crypto';
import { existsSync, promises as fs } from 'node:fs';
import { createRequire } from 'node:module';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';

const directory = path.dirname(fileURLToPath(import.meta.url));
const require = createRequire(import.meta.url);
const { chromium } = require(path.join(directory, '..', 'skill_lab', 'node_modules', 'playwright'));
const { values } = parseArgs({ options: { output: { type: 'string' } } });
if (!values.output || path.extname(values.output).toLowerCase() !== '.png') {
  throw new Error('--output must name a PNG file.');
}

const executablePath = process.env.GODBRAIN_BROWSER ?? [
  'C:\\Program Files\\BraveSoftware\\Brave-Browser\\Application\\brave.exe',
  path.join(process.env['ProgramFiles(x86)'] ?? 'C:\\Program Files (x86)', 'Microsoft', 'Edge', 'Application', 'msedge.exe'),
  path.join(process.env.ProgramFiles ?? 'C:\\Program Files', 'Google', 'Chrome', 'Application', 'chrome.exe'),
].find(candidate => existsSync(candidate));

const html = `<!doctype html><html><head><meta charset="utf-8"><style>
*{box-sizing:border-box;margin:0;padding:0}
body{width:1440px;height:860px;background:#111113;color:#ededef;font-family:system-ui,-apple-system,"Segoe UI",sans-serif;padding:44px 52px;display:flex;flex-direction:column;justify-content:space-between}
.eyebrow{font-size:13px;letter-spacing:.16em;text-transform:uppercase;color:#8ab4f8;font-weight:700}
h1{font-size:38px;letter-spacing:-.03em;margin-top:8px}
.sub{color:#a1a1aa;font-size:17px;margin-top:6px}
.row{display:grid;gap:20px}
.models{grid-template-columns:repeat(5,1fr)}
.shelves{grid-template-columns:repeat(3,1fr)}
.card{background:#1c1c1f;border:1px solid #32323a;border-radius:14px;padding:18px 20px}
.card.accent{border-color:#8ab4f8;background:linear-gradient(180deg,#1c2330 0%,#181a20 100%)}
.card.green{border-color:#34d399}
.card.amber{border-color:#fbbf24}
.tag{display:inline-block;font-size:11px;font-weight:700;letter-spacing:.1em;text-transform:uppercase;padding:3px 9px;border-radius:999px;background:#27272e;color:#8ab4f8;margin-bottom:10px}
.green .tag{color:#34d399;background:#132a22}
.amber .tag{color:#fbbf24;background:#2b2313}
.card h2{font-size:18px;margin-bottom:6px}
.card p{font-size:14px;line-height:1.5;color:#b4b4be}
.kernel{background:#161b26;border:2px solid #8ab4f8;border-radius:16px;padding:22px 28px;display:flex;align-items:center;justify-content:space-between;gap:24px}
.kernel h2{font-size:22px;color:#ededef}
.kernel p{font-size:14px;color:#a1a1aa;margin-top:4px}
.pills{display:flex;gap:10px;flex-wrap:wrap}
.pill{background:#232c3d;border:1px solid #3c5070;color:#c7dcff;font-size:13px;font-weight:600;padding:7px 13px;border-radius:999px;font-family:ui-monospace,Consolas,monospace}
.arrows{text-align:center;color:#8ab4f8;font-size:15px;font-weight:700;letter-spacing:.08em}
.foot{display:flex;justify-content:space-between;border-top:1px solid #27272e;padding-top:16px;color:#8c8c98;font-size:14px}
.foot strong{color:#ededef}
</style></head><body>
<div>
  <div class="eyebrow">LOCAL-FIRST MULTI-MODEL ARCHITECTURE</div>
  <h1>Shared AI Memory &amp; Shelves (Local MongoDB)</h1>
  <div class="sub">Hot-swap any cloud or local model mid-project. Context, verified facts, and disproven dead-ends stay on your machine.</div>
</div>
<div class="row models">
  <div class="card"><div class="tag">LOCAL GPU</div><h2>Local aai (Qwen 27B)</h2><p>Instant terminal Q&amp;A that remembers commands, paths &amp; prior turns.</p></div>
  <div class="card"><div class="tag">CLI AGENT</div><h2>Copilot / Gemini</h2><p>Reads latest shelf state in 2s and continues right where the last model stopped.</p></div>
  <div class="card"><div class="tag">CLOUD</div><h2>Claude / GPT</h2><p>Zero vendor lock-in. If a provider nerfs or blocks a prompt, swap immediately.</p></div>
  <div class="card"><div class="tag">WEB UI</div><h2>GodBrain Workspace</h2><p>Visual mind-map &amp; record reader over all shelves on loopback :8083.</p></div>
  <div class="card"><div class="tag">DESKTOP</div><h2>Command Center</h2><p>Native Win32 tray app for models, OCR attachments, monitors &amp; layouts.</p></div>
</div>
<div class="arrows">&#9660; &nbsp; SAME LOOPBACK HTTP CONTRACT (:8083) &mdash; ZERO MCP BLOAT &nbsp; &#9660;</div>
<div class="kernel">
  <div>
    <h2>Native C++ Kernel (godbrain-kernel.exe)</h2>
    <p>Deterministic auth, bounded context assembly, append-only audit log &amp; time/run-capped elevation leases.</p>
  </div>
  <div class="pills">
    <span class="pill">/api/context</span>
    <span class="pill">/api/shelf</span>
    <span class="pill">/api/aai</span>
    <span class="pill">/api/exec (user/admin/ti)</span>
  </div>
</div>
<div class="arrows">&#9660; &nbsp; THREE STRICTLY SEPARATED MONGODB DRAWERS &nbsp; &#9660;</div>
<div class="row shelves">
  <div class="card green"><div class="tag">VERIFIED ONLY</div><h2>1. Golden Records Manual</h2><p>Only human-verified facts enter canonical RAG (:8084). Models inherit proven truth, never unverified guesses or hallucinations.</p></div>
  <div class="card accent"><div class="tag">CONTINUITY</div><h2>2. Discussion Board</h2><p>Persistent working turns across sessions. Transformed local Qwen from goldfish amnesia into a conversational workstation partner.</p></div>
  <div class="card amber"><div class="tag">WORKING LAB NOTES</div><h2>3. Research Shelves</h2><p>Immutable source hashes, hardware captures, benchmarks &amp; disproven theories&mdash;so dead-ends stay dead forever across every model.</p></div>
</div>
<div class="foot">
  <span><strong>100% Local Storage</strong> &middot; MongoDB + C++ RAG (:8084)</span>
  <span><strong>Zero Cloud Lock-In</strong> &middot; Replaceable Compute, Permanent Memory</span>
</div>
</body></html>`;

const browser = await chromium.launch({
  headless: true, chromiumSandbox: true, executablePath,
  args: ['--disable-gpu', '--disable-extensions', '--no-first-run'],
});
try {
  const page = await browser.newPage({ viewport: { width: 1440, height: 860 }, deviceScaleFactor: 1 });
  await page.setContent(html);
  const bytes = await page.screenshot();
  await fs.mkdir(path.dirname(path.resolve(values.output)), { recursive: true });
  const temporary = `${values.output}.${randomUUID()}.tmp`;
  try {
    await fs.writeFile(temporary, bytes, { flag: 'wx' });
    await fs.rename(temporary, values.output);
  } catch (err) {
    await fs.rm(temporary, { force: true }).catch(() => {});
    throw err;
  }
} finally {
  await browser.close();
}
