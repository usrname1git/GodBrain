import { promises as fs } from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { buildBundle, GYM_MEDIA_FILES, gymMediaDir, outputText, taskProps } from './browser.mjs';
import { createCampaign, listCampaigns, regenerateCampaign, requestCampaignAlternatives } from './coach.mjs';
import { listObjectives, enqueueObjective } from './objectives.mjs';
import { hashFiles, readJson, writeJson } from './gym-core.mjs';
import { checkBuilderDatabase } from './builder-db.mjs';
import { syncSharedLessons } from './shared-lessons.mjs';
import { masterySnapshot } from './scheduler.mjs';
import { listUniversityTasks, readUniversity, universitySummary } from './course-factory.mjs';
import { readSystemsState, systemsSummary } from './systems-gym.mjs';
import { exportSpecialistDataset } from './export-training-data.mjs';
import { createProjectCatalogLoader, projectAssetRequest } from './project-assets.mjs';

const RUN_ID = /^[0-9]{8}-[a-f0-9]{12}$/;
const STATIC_FILES = new Map([
  ['/', ['dashboard.html', 'text/html; charset=utf-8']],
  ['/dashboard.css', ['dashboard.css', 'text/css; charset=utf-8']],
  ['/dashboard.js', ['dashboard.js', 'text/javascript; charset=utf-8']],
]);

function json(response, status, body) {
  response.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store' });
  response.end(JSON.stringify(body));
}

async function readEvents(workDir) {
  const events = [];
  for (const name of ['events.previous.jsonl', 'events.jsonl']) {
    try {
      const text = await fs.readFile(path.join(workDir, name), 'utf8');
      for (const line of text.split(/\r?\n/)) {
        if (!line.trim()) continue;
        try { events.push(JSON.parse(line)); } catch {}
      }
    } catch (error) {
      if (error.code !== 'ENOENT') throw error;
    }
  }
  return events.slice(-4000);
}

async function receipt(workDir, runId) {
  if (!RUN_ID.test(runId)) return null;
  return await readJson(path.join(workDir, 'runs', runId, 'receipt.json'), null);
}

async function screenshot(workDir, id, name, artifacts = []) {
  if (!artifacts.some(file => file.endsWith(`${name}.png`))) return null;
  try {
    const file = await fs.stat(path.join(workDir, 'runs', id, 'practice', `${name}.png`));
    return file.isFile() ? `/artifacts/${id}/practice/${name}.png` : null;
  } catch (error) {
    if (error.code === 'ENOENT') return null;
    throw error;
  }
}

function sharedSummary(receipt) {
  if (!receipt) return null;
  const { ok, database, at, stored, compatible, modelIndependent, error } = receipt;
  return { ok, database, at, stored, compatible, modelIndependent, error };
}

async function taskRows(workDir, state, trustedTasks, events) {
  const curriculum = await masterySnapshot(workDir, state, trustedTasks, events);
  return curriculum.map(row => ({ ...row, passRate: row.recentPassRate }))
    .sort((a, b) => a.passRate - b.passRate || b.attempted - a.attempted);
}

function sessionStats(state) {
  const baseline = state.session?.baseline ?? {};
  return {
    id: state.session?.id ?? null,
    startedAt: state.session?.startedAt ?? state.startedAt ?? null,
    attempts: Math.max(0, state.stats.attempts - (baseline.attempts ?? state.stats.attempts)),
    passed: Math.max(0, state.stats.passed - (baseline.passed ?? state.stats.passed)),
    failed: Math.max(0, state.stats.failed - (baseline.failed ?? state.stats.failed)),
    infrastructureErrors: Math.max(0, state.stats.infrastructureErrors -
      (baseline.infrastructureErrors ?? state.stats.infrastructureErrors)),
  };
}

async function snapshot(workDir, trustedTasks) {
  const state = await readJson(path.join(workDir, 'state.json'), null);
  if (!state) return { status: 'not_started', workDir };
  const trainingControl = await readJson(path.join(workDir, 'training-pause.json'), { paused: false });
  const events = await readEvents(workDir);
  const sessionStartedAt = Date.parse(state.session?.startedAt ?? '');
  const sessionEvents = Number.isFinite(sessionStartedAt)
    ? events.filter(event => Date.parse(event.at ?? '') >= sessionStartedAt)
    : events;
  const failureCounts = new Map();
  const novelty = { newSource: 0, knownLessonSource: 0, noSource: 0 };
  for (const event of sessionEvents) {
    for (const name of event.failedChecks ?? []) failureCounts.set(name, (failureCounts.get(name) ?? 0) + 1);
    if (event.novelty === 'new_source') novelty.newSource++;
    else if (event.novelty === 'known_lesson_source') novelty.knownLessonSource++;
    else if (event.novelty === 'no_source') novelty.noSource++;
  }
  const objectives = await listObjectives(workDir);
  const objectiveById = new Map(objectives.map(item => [item.id, item]));
  const campaigns = await listCampaigns(workDir);
  const previews = new Map();
  const passingPreview = async (ids, required = false) => {
    for (const id of ids.filter(Boolean)) {
      if (!RUN_ID.test(id)) continue;
      if (!previews.has(id)) previews.set(id, (async () => {
        const row = await receipt(workDir, id);
        if (!row?.passed) return null;
        const source = await readJson(path.join(workDir, 'runs', id, 'source.json'), null);
        if (!source || !row.sourceHash || hashFiles(source) !== row.sourceHash) {
          return { error: 'Saved passing build has missing or mismatched source evidence.' };
        }
        return { runId: id, url: `/preview/${id}`, at: row.at };
      })());
      const preview = await previews.get(id);
      if (preview) return preview;
      if (required) return { error: 'Saved passing receipt is unavailable; this preview cannot be verified.' };
    }
    return null;
  };
  for (const campaign of campaigns) {
    const assembly = objectiveById.get(campaign.assemblyObjectiveId);
    campaign.buildPreview = campaign.previewRunId
      ? await passingPreview([campaign.previewRunId], true)
      : await passingPreview([...(campaign.assemblyRunIds ?? []).slice().reverse(), assembly?.initialRunId]);
    for (const build of campaign.buildHistory ?? []) {
      build.preview = build.previewRunId
        ? await passingPreview([build.previewRunId], true)
        : await passingPreview([...(build.assemblyRunIds ?? []).slice().reverse()]);
    }
    for (const set of [{ alternatives: campaign.alternatives }, ...(campaign.alternativeHistory ?? [])]) {
      for (const variant of set.alternatives ?? []) {
        variant.preview = variant.status === 'ready' ? await passingPreview([variant.runId], true) : null;
      }
    }
  }
  const universityState = await readUniversity(workDir);
  const universityTasks = await listUniversityTasks(workDir, trustedTasks);
  const allTasks = [...trustedTasks, ...universityTasks];
  const tasks = await taskRows(
    workDir,
    state,
    universityTasks.length ? universityTasks : trustedTasks,
    events,
  );
  const campaignRunIds = new Set(campaigns.flatMap(campaign =>
    [
      ...(campaign.alternatives ?? []).map(item => item.runId),
      ...(campaign.alternativeHistory ?? []).flatMap(set =>
        (set.alternatives ?? []).map(item => item.runId)),
    ].filter(Boolean)));
  const ids = [...new Set([...(state.recent ?? []), ...(state.lessons ?? []).map(item => item.runId)])].slice(-80).reverse();
  const candidates = [];
  for (const id of ids) {
    const item = await receipt(workDir, id);
    if (!item?.passed || !item.sourceHash || campaignRunIds.has(id)) continue;
    const objective = item.objectiveId ? objectiveById.get(item.objectiveId) : null;
    const task = allTasks.find(candidate => candidate.id === item.taskId);
    if (objective?.campaignId || (!objective && !task?.qualityProfile)) continue;
    candidates.push({
      runId: id, taskId: item.taskId, at: item.at, passed: item.passed,
      model: item.model, sourceHash: item.sourceHash, novelty: item.novelty ?? null,
      objectiveId: item.objectiveId ?? null, objectiveMode: item.objectiveMode ?? null,
      displayTitle: objective?.title ?? task?.title ?? item.taskId,
      galleryKey: objective ? `objective:${objective.id}` : `task:${item.taskId}`,
      durationMs: item.timings?.totalMs ?? null,
      failure: item.candidateError ?? item.evidence?.flatMap(split => split.errors ?? []).join('; ') ?? null,
      desktop: await screenshot(workDir, id, 'desktop', item.evidence?.[0]?.artifacts),
      mobile: await screenshot(workDir, id, 'mobile', item.evidence?.[0]?.artifacts),
      preview: item.sourceHash ? `/preview/${id}` : null,
    });
  }
  const gallery = [];
  const galleryKeys = new Set();
  const ordered = [...candidates].sort((a, b) => Date.parse(b.at) - Date.parse(a.at));
  for (const item of ordered) {
    if (galleryKeys.has(item.galleryKey)) continue;
    if (!item.desktop) continue;
    galleryKeys.add(item.galleryKey);
    gallery.push(item);
    if (gallery.length >= 12) break;
  }
  return {
    status: state.status,
    trainingPaused: trainingControl.paused === true,
    trainingStopQwen: trainingControl.stopQwen === true,
    trainingAutoplay: trainingControl.autoplay !== false,
    trainingTrack: trainingControl.activeTrack === 'systems' ? 'systems' : 'frontend',
    updatedAt: state.updatedAt,
    active: state.active ? {
      taskId: state.active.taskId,
      attempt: state.active.attempt,
      feedback: state.active.feedback ?? '',
      advice: state.active.advice ?? '',
      objectiveMode: state.active.customTask?.objectiveMode ?? null,
    } : null,
    lifetime: state.stats,
    session: sessionStats(state),
    lessons: state.lessons?.filter(item => !item.stale && item.evaluatorVersion === state.evaluatorVersion) ?? [],
    storedLessonCount: state.lessons?.length ?? 0,
    sharedLessons: sharedSummary(await readJson(path.join(workDir, 'shared-lessons-last.json'), null)),
    builderDatabase: await readJson(path.join(workDir, 'builder-db-last.json'), null),
    tasks,
    university: universitySummary(universityState, tasks),
    systemsUniversity: systemsSummary(await readSystemsState(path.join(path.dirname(workDir), 'systems'))),
    scheduler: state.scheduler ?? null,
    failures: [...failureCounts.entries()].map(([name, count]) => ({ name, count }))
      .sort((a, b) => b.count - a.count).slice(0, 12),
    novelty,
    recentEvents: sessionEvents.slice(-30).reverse(),
    gallery,
    objectives,
    campaigns,
    contracts: trustedTasks.map(task => ({ id: task.id, title: task.title, family: task.family })),
    lastError: state.lastError ?? null,
  };
}

export async function startDashboard({
  workDir, trustedTasks, port = 4177, host = '127.0.0.1',
  databaseCheck = checkBuilderDatabase, lessonSync = syncSharedLessons,
}) {
  if (host !== '127.0.0.1') throw new Error('Frontend gym dashboard must remain on literal loopback.');
  const staticRoot = path.join(path.dirname(fileURLToPath(import.meta.url)), 'dashboard');
  const previewCache = new Map();
  const loadProjects = createProjectCatalogLoader(workDir);
  let origin;
  const server = http.createServer(async (request, response) => {
    try {
      const url = new URL(request.url, origin ?? `http://${host}:${port}`);
      response.setHeader('X-Content-Type-Options', 'nosniff');
      response.setHeader('Referrer-Policy', 'no-referrer');
      response.setHeader('X-Frame-Options', 'SAMEORIGIN');
      if (request.method === 'GET' && STATIC_FILES.has(url.pathname)) {
        const [name, type] = STATIC_FILES.get(url.pathname);
        response.writeHead(200, {
          'Content-Type': type,
          'Cache-Control': 'no-store',
          'Content-Security-Policy': "default-src 'self'; connect-src 'self'; img-src 'self' data:; style-src 'self'; script-src 'self'; frame-src 'self'; object-src 'none'; base-uri 'none'; form-action 'self'",
        });
        response.end(await fs.readFile(path.join(staticRoot, name)));
        return;
      }
      if (request.method === 'GET' && url.pathname === '/api/snapshot') {
        json(response, 200, await snapshot(workDir, trustedTasks));
        return;
      }
      if (request.method === 'GET' && url.pathname === '/api/project-catalog' && !url.search) {
        const catalog = await loadProjects();
        json(response, 200, { configured: Boolean(catalog), projects: catalog?.projects ?? [], catalogHash: catalog?.catalogHash ?? null });
        return;
      }
      if (request.method === 'POST' && url.pathname === '/api/objectives') {
        if (request.headers.origin !== origin || !request.headers['content-type']?.startsWith('application/json')) {
          json(response, 403, { error: 'Dashboard objective submissions require same-origin JSON.' });
          return;
        }
        let body = '';
        for await (const chunk of request) {
          body += chunk;
          if (body.length > 8192) throw new Error('Objective request is too large.');
        }
        try {
          json(response, 201, await enqueueObjective(workDir, JSON.parse(body), trustedTasks));
        } catch (error) {
          json(response, 400, { error: error.message });
        }
        return;
      }
      if (request.method === 'POST' && url.pathname === '/api/campaigns') {
        if (request.headers.origin !== origin || !request.headers['content-type']?.startsWith('application/json')) {
          json(response, 403, { error: 'Coach submissions require same-origin JSON.' });
          return;
        }
        let body = '';
        for await (const chunk of request) {
          body += chunk;
          if (body.length > 16_384) throw new Error('Client brief is too large.');
        }
        try {
          json(response, 201, await createCampaign(workDir, JSON.parse(body), trustedTasks));
        } catch (error) {
          json(response, 400, { error: error.message });
        }
        return;
      }
      const alternativesMatch = /^\/api\/campaigns\/([a-f0-9]{12})\/alternatives$/.exec(url.pathname);
      const regenerateMatch = /^\/api\/campaigns\/([a-f0-9]{12})\/regenerate$/.exec(url.pathname);
      if (request.method === 'POST' && (regenerateMatch ||
          ['/api/builder/database-check', '/api/builder/shared-lessons'].includes(url.pathname))) {
        if (request.headers.origin !== origin || !request.headers['content-type']?.startsWith('application/json')) {
          json(response, 403, { error: 'Builder actions require same-origin JSON.' });
          return;
        }
        let body = '';
        for await (const chunk of request) {
          body += chunk;
          if (body.length > 128) throw new Error('Builder action body is too large.');
        }
        const command = JSON.parse(body);
        if (!command || Array.isArray(command) || typeof command !== 'object' || Object.keys(command).length) {
          json(response, 400, { error: 'Builder action accepts only an empty object.' });
          return;
        }
        if (regenerateMatch) {
          try {
            json(response, 202, await regenerateCampaign(workDir, regenerateMatch[1], trustedTasks));
          } catch (error) {
            json(response, 400, { error: error.message });
          }
        } else if (url.pathname === '/api/builder/database-check') {
          try {
            const result = await databaseCheck();
            await writeJson(path.join(workDir, 'builder-db-last.json'), result);
            json(response, 200, result);
          } catch (error) {
            await writeJson(path.join(workDir, 'builder-db-last.json'), { ok: 0, error: error.message, at: new Date().toISOString() });
            throw error;
          }
        } else {
          const state = await readJson(path.join(workDir, 'state.json'), null);
          if (!state) throw new Error('Gym state is unavailable.');
          const result = await lessonSync(workDir, state, { force: true });
          json(response, result.ok === 1 ? 200 : 503, result);
        }
        return;
      }
      if (request.method === 'POST' && alternativesMatch) {
        if (request.headers.origin !== origin || !request.headers['content-type']?.startsWith('application/json')) {
          json(response, 403, { error: 'Alternative controls require same-origin JSON.' });
          return;
        }
        try {
          json(response, 202, await requestCampaignAlternatives(workDir, alternativesMatch[1], trustedTasks));
        } catch (error) {
          json(response, 400, { error: error.message });
        }
        return;
      }
      if (request.method === 'POST' && url.pathname === '/api/training') {
        if (request.headers.origin !== origin || !request.headers['content-type']?.startsWith('application/json')) {
          json(response, 403, { error: 'Training controls require same-origin JSON.' });
          return;
        }
        let body = '';
        for await (const chunk of request) {
          body += chunk;
          if (body.length > 256) throw new Error('Training control request is too large.');
        }
        const command = JSON.parse(body);
        const validTrack = command.activeTrack === undefined || ['frontend', 'systems'].includes(command.activeTrack);
        if (!validTrack) {
          json(response, 400, { error: 'activeTrack must be frontend or systems.' });
          return;
        }
        if (typeof command.paused !== 'boolean' && typeof command.autoplay !== 'boolean' && command.activeTrack === undefined && command.abortNow !== true) {
          json(response, 400, { error: 'Training control requires paused, autoplay, activeTrack, or abortNow.' });
          return;
        }
        const existing = await readJson(path.join(workDir, 'training-pause.json'), {
          paused: false, stopQwen: false, autoplay: true, activeTrack: 'frontend',
        });
        const abortNow = command.abortNow === true;
        const paused = abortNow ? true : (typeof command.paused === 'boolean' ? command.paused : Boolean(existing.paused));
        const autoplay = typeof command.autoplay === 'boolean' ? command.autoplay : existing.autoplay !== false;
        const stopQwen = paused && (typeof command.stopQwen === 'boolean' ? command.stopQwen : Boolean(existing.stopQwen));
        const activeTrack = command.activeTrack ?? (existing.activeTrack === 'systems' ? 'systems' : 'frontend');
        const control = {
          paused,
          stopQwen,
          autoplay,
          activeTrack,
          updatedAt: new Date().toISOString(),
          reason: abortNow
            ? 'operator_dashboard_abort_now'
            : typeof command.autoplay === 'boolean' && typeof command.paused !== 'boolean' && command.activeTrack === undefined
              ? (autoplay ? 'operator_autoplay_on' : 'operator_autoplay_off')
              : paused
                ? (stopQwen ? 'operator_dashboard_stop_qwen' : 'operator_dashboard')
                : (activeTrack === 'systems' ? 'operator_resume_systems' : 'operator_resume'),
        };
        await writeJson(path.join(workDir, 'training-pause.json'), control);
        if (abortNow) {
          await writeJson(path.join(workDir, 'abort-run.json'), { requestedAt: control.updatedAt });
        }
        json(response, 200, abortNow ? { ...control, aborted: true } : control);
        return;
      }
      if (request.method === 'POST' && url.pathname === '/api/dataset/export') {
        if (request.headers.origin !== origin || !request.headers['content-type']?.startsWith('application/json')) {
          json(response, 403, { error: 'Dataset export requires same-origin JSON.' });
          return;
        }
        let body = '';
        for await (const chunk of request) {
          body += chunk;
          if (body.length > 256) throw new Error('Dataset export request is too large.');
        }
        const opts = body.trim() ? JSON.parse(body) : {};
        const track = ['all', 'powershell', 'cpp', 'rust'].includes(opts.track) ? opts.track : 'all';
        const includeRepoModules = opts.includeRepoModules !== false;
        const systemsWorkDir = path.join(path.dirname(workDir), 'systems');
        const outDir = path.join(path.dirname(workDir), 'datasets');
        const manifest = await exportSpecialistDataset({
          systemsWorkDir,
          outDir,
          track,
          includeReferences: true,
          includeRepoModules,
        });
        json(response, 200, manifest);
        return;
      }
      const artifactMatch = /^\/artifacts\/([^/]+)\/(practice|transfer)\/(desktop|mobile)\.png$/.exec(url.pathname);
      if (request.method === 'GET' && artifactMatch && RUN_ID.test(artifactMatch[1])) {
        const file = path.join(workDir, 'runs', artifactMatch[1], artifactMatch[2], `${artifactMatch[3]}.png`);
        response.writeHead(200, { 'Content-Type': 'image/png', 'Cache-Control': 'no-store' });
        response.end(await fs.readFile(file));
        return;
      }
      const projectMatch = /^\/preview\/([0-9]{8}-[a-f0-9]{12})(\/project-assets\/[a-z][a-z0-9-]{0,47}\/[A-Z][A-Z0-9_]{0,47}\.(?:png|webp))$/.exec(url.pathname);
      if (request.method === 'GET' && projectMatch) {
        const runReceipt = await receipt(workDir, projectMatch[1]);
        if (runReceipt?.objectiveMode === 'explore' && runReceipt.clientProjectIds?.length) {
          const catalog = await loadProjects(runReceipt.clientProjectIds);
          const asset = projectAssetRequest(catalog, `${projectMatch[2]}${url.search}`);
          if (asset) {
            response.writeHead(200, { 'Content-Type': asset.type, 'Cache-Control': 'no-store' });
            response.end(asset.bytes);
            return;
          }
        }
        response.writeHead(404); response.end('Project image is not in this run selection.'); return;
      }
      const previewMatch = /^\/preview\/([^/]+)\/?(?:\/(bundle\.js|bundle\.css|props\.js))?$/.exec(url.pathname);
      if (request.method === 'GET' && previewMatch && RUN_ID.test(previewMatch[1])) {
        const runId = previewMatch[1];
        let built = previewCache.get(runId);
        if (!built) {
          const source = await readJson(path.join(workDir, 'runs', runId, 'source.json'), null);
          const runReceipt = await receipt(workDir, runId);
          if (!source || !runReceipt) throw new Error('Preview source is unavailable.');
          const bundle = await buildBundle(source);
          const contractId = runReceipt.contractTaskId ?? runReceipt.taskId;
          let props = { objectiveTitle: runReceipt.taskId, objectiveSeed: runReceipt.seeds?.[0] ?? 1 };
          if (!runReceipt.objectiveMode || runReceipt.objectiveMode === 'qualify') {
            props = taskProps(contractId, runReceipt.seeds?.[0] ?? 1);
          }
          built = { js: outputText(bundle, '.js'), css: outputText(bundle, '.css'), props,
            clientProjectIds: runReceipt.objectiveMode === 'explore' ? runReceipt.clientProjectIds ?? [] : [] };
          previewCache.set(runId, built);
          if (previewCache.size > 12) previewCache.delete(previewCache.keys().next().value);
        }
        const asset = previewMatch[2];
        if (built.clientProjectIds.length && !asset && !url.pathname.endsWith('/')) {
          response.writeHead(302, { Location: `/preview/${runId}/`, 'Cache-Control': 'no-store' });
          response.end(); return;
        }
        response.setHeader('Cache-Control', 'no-store');
        response.setHeader('Content-Security-Policy',
          "default-src 'none'; connect-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; font-src 'none'; object-src 'none'; frame-src 'none'; worker-src 'none'; form-action 'none'; base-uri 'none'");
        if (asset === 'bundle.js') {
          response.writeHead(200, { 'Content-Type': 'text/javascript; charset=utf-8' });
          response.end(built.js);
        } else if (asset === 'bundle.css') {
          response.writeHead(200, { 'Content-Type': 'text/css; charset=utf-8' });
          response.end(built.css);
        } else if (asset === 'props.js') {
          response.writeHead(200, { 'Content-Type': 'text/javascript; charset=utf-8' });
          const props = built.clientProjectIds.length
            ? { ...built.props, projects: (await loadProjects(built.clientProjectIds)).projects }
            : built.props;
          response.end(`window.__GODBRAIN_TASK_PROPS__=${JSON.stringify(props).replace(/</g, '\\u003c')};`);
        } else {
          response.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
          response.end(`<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width"><link rel="stylesheet" href="/preview/${runId}/bundle.css"></head><body><div id="root"></div><script src="/preview/${runId}/props.js"></script><script src="/preview/${runId}/bundle.js"></script></body></html>`);
        }
        return;
      }
      const mediaName = request.method === 'GET' ? GYM_MEDIA_FILES.get(url.pathname) : null;
      if (mediaName) {
        try {
          const media = await fs.readFile(path.join(gymMediaDir(), mediaName));
          response.writeHead(200, { 'Content-Type': 'image/jpeg', 'Cache-Control': 'public, max-age=86400' });
          response.end(media);
          return;
        } catch {
          // Missing local photo falls through to not found.
        }
      }
      response.writeHead(404, { 'Content-Type': 'text/plain; charset=utf-8' });
      response.end('not found');
    } catch (error) {
      if (!response.headersSent) json(response, 500, { error: error.message });
      else response.destroy();
    }
  });
  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(port, host, resolve);
  });
  origin = `http://${host}:${server.address().port}`;
  return {
    origin,
    close: () => new Promise(resolve => {
      server.closeAllConnections?.();
      server.close(resolve);
    }),
  };
}
