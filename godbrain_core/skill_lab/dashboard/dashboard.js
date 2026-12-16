const $ = id => document.getElementById(id);
const esc = value => String(value ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const pct = value => `${Math.round((value || 0) * 100)}%`;
const elapsed = ms => ms == null ? '-' : ms < 1000 ? `${ms}ms` : `${(ms / 1000).toFixed(1)}s`;
const humanize = value => String(value ?? '').replace(/-v\d+$/,'').replaceAll('-',' ').replace(/^./,c=>c.toUpperCase());
const sourceLabel = value => ({new_source:'New candidate source',known_lesson_source:'Reused qualified source',no_source:'Invalid / no source'}[value]||humanize(value));
const previewActions = (preview,title,label='OPEN SAVED WEBSITE') => preview?.url
  ? `<div class="preview-actions"><button data-preview="${esc(preview.url)}" data-title="${esc(title)}">${esc(label)}</button><a class="preview-tab" href="${esc(preview.url)}" target="_blank" rel="noopener">OPEN IN NEW TAB</a></div>`
  : preview?.error ? `<p class="fail">${esc(preview.error)}</p>` : '';
let contractsLoaded = false;
let activeTab = 'all';
let systemsTrackFilter = 'all';
let lastState = null;
const coachFeatures = [
  ['catalog','Catalog'],['search-filter-sort','Search / filter / sort'],['contact-form','Contact form'],
  ['registration','Registration'],['account-settings','Account settings'],['workflow','Workflow'],
  ['persistent-data','Persistent state'],['dialogs','Dialogs'],['keyboard-accessibility','Keyboard access'],
  ['analytics','Analytics'],['responsive-navigation','Responsive navigation'],
];
$('featureChecks').innerHTML=coachFeatures.map(([id,label])=>`<label><input type="checkbox" value="${id}">${label}</label>`).join('');

function summarizeDetail(detail) {
  let text = String(detail ?? '').replace(/\u001b\[[0-9;]*m/g, '');
  if (/unique ["']key["'] prop/i.test(text)) return 'React list in App is missing unique key props.';
  const waiting = text.match(/waiting for (.+?)(?: to be visible)?\s*$/im);
  if (/Timeout \d+ms exceeded/i.test(text) && waiting) return `Missing ${waiting[1].trim()}`;
  text = text.replace(/Call log:[\s\S]*$/i, '').replace(/See https:\S+/g, '').replace(/%s/g, '');
  const actual = text.split(/\bActual:\s*/i)[1];
  if (actual) {
    const rest = summarizeDetail(actual);
    const hint = text.split(/\bActual:\s*/i)[0].replace(/\s+/g, ' ').trim();
    return hint ? `${hint} Actual: ${rest}` : rest;
  }
  return text.replace(/\s+/g, ' ').trim().slice(0, 220);
}

function formatFeedback(raw) {
  if (!raw) return '';
  try {
    const rows = JSON.parse(raw);
    if (!Array.isArray(rows)) return String(raw);
    return rows.map(row => {
      const seen = new Set();
      const checks = [];
      for (const check of row.failedChecks || []) {
        if (seen.has(check.name)) continue;
        seen.add(check.name);
        checks.push(`${check.name}: ${summarizeDetail(check.detail)}`);
      }
      const checkBlob = checks.join('\n').toLowerCase();
      const errors = (row.errors || []).filter(error => {
        const text = summarizeDetail(error).toLowerCase();
        return text && !checkBlob.includes(text) && ![...seen].some(name => text.includes(name));
      });
      return [row.split ? `[${row.split}]` : '', ...checks, ...errors].filter(Boolean).join('\n');
    }).filter(Boolean).join('\n\n');
  } catch {
    return String(raw);
  }
}

function renderBars(container, rows, bad = false) {
  if (!rows.length) {
    container.innerHTML = '<p class="meta">No evidence yet.</p>';
    return;
  }
  const max = Math.max(...rows.map(row => row.value), 1);
  container.innerHTML = rows.map(row => `<div class="bar-row ${bad ? 'bad' : ''}"><span>${esc(row.label)}</span><div class="bar"><i data-bar-pct="${Math.max(2, row.value / max * 100)}"></i></div><strong>${esc(row.display ?? row.value)}</strong></div>`).join('');
  for (const fill of container.querySelectorAll('.bar i[data-bar-pct]')) {
    fill.style.width = `${fill.dataset.barPct}%`;
  }
}

function renderSystemsCourses(sysUni) {
  const all = sysUni.courses || [];
  const counts = {
    all: all.length,
    powershell: all.filter(c => c.track === 'powershell').length,
    cpp: all.filter(c => c.track === 'cpp').length,
    'cpp-specialist': all.filter(c => c.specialist).length,
    rust: all.filter(c => c.track === 'rust').length,
  };
  for (const btn of document.querySelectorAll('#systemsTrackFilters [data-systems-track]')) {
    const key = btn.dataset.systemsTrack;
    const label = { all: 'All tracks', powershell: 'PowerShell 7', cpp: 'C++17 /W4 /WX', 'cpp-specialist': 'C++ Specialist (ASan)', rust: 'Rust 2021' }[key] || key;
    btn.textContent = `${label} (${counts[key] ?? 0})`;
    btn.classList.toggle('is-active', key === systemsTrackFilter);
  }
  const filtered = systemsTrackFilter === 'all'
    ? all
    : systemsTrackFilter === 'cpp-specialist'
      ? all.filter(c => c.specialist)
      : all.filter(c => c.track === systemsTrackFilter);
  $('systemsCourses').innerHTML = filtered.map(c => {
    const score = `${c.attempts||0} tries · ${c.passed||0} pass · ${c.failed||0} fail · ${pct(c.passRate)}`;
    const cleanErr = c.lastError ? String(c.lastError).replace(/\u001b\[[0-9;?]*[ -/]*[@-~]/g,'').replace(/\s+/g,' ').trim() : '';
    const errNote = cleanErr ? `<div class="meta fail">${esc(cleanErr.slice(0,140))}</div>` : '';
    const diagText = c.tutorDiagnosis ? String(c.tutorDiagnosis).replace(/\u001b\[[0-9;?]*[ -/]*[@-~]/g,'').trim() : '';
    const diagNote = diagText ? `<pre class="meta diag-note">${esc(diagText.slice(0,500))}</pre>` : '';
    return `<div class="queue"><strong>${esc(c.title)}</strong><div class="meta">L${c.level} · ${esc(c.discipline)} · ${esc(c.status)} · ${score}</div>${errNote}${diagNote}</div>`;
  }).join('') || '<p class="meta">No systems courses loaded.</p>';
}

function examinerStale(course) {
  return (course.recentAttempts || 0) >= 8 && (course.recentPassRate || 0) < 1;
}

function syncTrainingControls(data) {
  if (!data) return;
  const activeTrack = data.trainingTrack === 'systems' ? 'systems' : 'frontend';
  const tabTrack = activeTab === 'systems' ? 'systems' : 'frontend';
  const live = ['generating','evaluating','learning','consulting_tutor','systems_training'].includes(data.status);
  const armed = Boolean(data.trainingPaused && live);
  const switchingToFrontend = !data.trainingPaused && data.status === 'systems_training' && activeTrack === 'frontend';
  const switchingToSystems = !data.trainingPaused && ['generating','evaluating','learning','consulting_tutor'].includes(data.status) && activeTrack === 'systems';
  const toggleBtn = $('trainingToggle');
  if (armed) {
    toggleBtn.textContent = 'PAUSE ARMED — WAIT';
    toggleBtn.dataset.action = 'armed';
    toggleBtn.dataset.targetTrack = activeTrack;
  } else if (switchingToFrontend) {
    toggleBtn.textContent = 'SWITCHING TO FRONTEND — WAIT';
    toggleBtn.dataset.action = 'armed';
    toggleBtn.dataset.targetTrack = 'frontend';
  } else if (switchingToSystems) {
    toggleBtn.textContent = 'SWITCHING TO SYSTEMS — WAIT';
    toggleBtn.dataset.action = 'armed';
    toggleBtn.dataset.targetTrack = 'systems';
  } else if (tabTrack === 'systems') {
    if (!data.trainingPaused && activeTrack === 'systems') {
      toggleBtn.textContent = 'PAUSE & SAVE SYSTEMS';
      toggleBtn.dataset.action = 'pause';
      toggleBtn.dataset.targetTrack = 'systems';
    } else if (!data.trainingPaused) {
      toggleBtn.textContent = 'SWITCH TO SYSTEMS';
      toggleBtn.dataset.action = 'start';
      toggleBtn.dataset.targetTrack = 'systems';
    } else {
      toggleBtn.textContent = 'START SYSTEMS TRAINING';
      toggleBtn.dataset.action = 'start';
      toggleBtn.dataset.targetTrack = 'systems';
    }
  } else {
    if (!data.trainingPaused && activeTrack === 'systems') {
      toggleBtn.textContent = 'SWITCH TO FRONTEND';
      toggleBtn.dataset.action = 'start';
      toggleBtn.dataset.targetTrack = 'frontend';
    } else if (data.trainingPaused) {
      toggleBtn.textContent = activeTab === 'university' ? 'START FRONTEND TRAINING' : 'RESUME SAVED WORK';
      toggleBtn.dataset.action = 'start';
      toggleBtn.dataset.targetTrack = 'frontend';
    } else {
      toggleBtn.textContent = activeTab === 'university' ? 'PAUSE & SAVE FRONTEND' : 'PAUSE & SAVE WORK';
      toggleBtn.dataset.action = 'pause';
      toggleBtn.dataset.targetTrack = 'frontend';
    }
  }
  toggleBtn.dataset.paused = String(Boolean(data.trainingPaused));
  toggleBtn.dataset.armed = String(armed || switchingToFrontend || switchingToSystems);
  const abortBtn = $('trainingAbortNow');
  if (abortBtn) abortBtn.hidden = !live;
  const stopBtn = $('trainingStopQwen');
  stopBtn.hidden = Boolean(data.trainingPaused && data.trainingStopQwen);
  stopBtn.textContent = data.trainingPaused ? 'STOP MODEL (WHEN IDLE)' : 'PAUSE, SAVE & STOP MODEL';
  const autoplayOn = data.trainingAutoplay !== false;
  $('autoplayToggle').textContent = autoplayOn ? 'COURSE AUTOPLAY ON' : 'COURSE AUTOPLAY OFF';
  $('autoplayToggle').classList.toggle('is-off', !autoplayOn);
  $('autoplayToggle').dataset.on = String(autoplayOn);
}

function render(data) {
  lastState = data;
  const university=data.university||{};
  const sysUni=data.systemsUniversity||{};
  const staleCourses=(university.courses||[]).filter(examinerStale);
  const live=['generating','evaluating','learning','consulting_tutor','systems_training'].includes(data.status);
  const armed=Boolean(data.trainingPaused && live);
  $('status').textContent = armed
    ? (data.trainingStopQwen ? 'pause armed · model stops after this generate' : 'pause armed · finishing this generate')
    : data.trainingPaused
      ? (data.trainingStopQwen ? 'paused · model stops when idle' : 'paused and saved')
      : data.status === 'systems_training'
        ? (sysUni.active
            ? (sysUni.status === 'consulting_tutor'
                ? `systems · tutor diagnosing ${sysUni.active.courseId}`
                : `systems · ${sysUni.active.courseId} (attempt ${sysUni.active.attempt})`)
            : 'systems training')
        : data.status === 'needs_review'
          ? `systems · ${sysUni.blockedCount || 0} course(s) hit ${sysUni.maxCourseFails || 20}-fail cap`
        : data.status === 'autoplay_off'
          ? 'course autoplay off · waiting for manual work'
          : data.status === 'ladder_complete'
            ? (staleCourses.length
                ? `idle · ${staleCourses.length} courses under 100%`
                : 'ladder complete · all sampled courses 100%')
            : data.status;
  $('updated').textContent = data.updatedAt ? new Date(data.updatedAt).toLocaleTimeString() : '';
  $('liveDot').style.background = !data.trainingPaused && live ? 'var(--green)' : 'var(--amber)';
  syncTrainingControls(data);
  const lifetime = data.lifetime || {};
  const session = data.session || {};
  $('metrics').innerHTML = [
    ['Session tries',session.attempts],['Session passed',session.passed],['Session failed',session.failed],
    ['Session pass rate',pct(session.attempts ? session.passed/session.attempts : 0)],
    ['Compatible lessons',data.lessons?.length || 0],['Session infrastructure errors',session.infrastructureErrors],
  ].map(([label,value])=>`<div class="metric"><span>${label}</span><strong>${value ?? 0}</strong></div>`).join('');
  const db=data.builderDatabase;
  $('builderDatabaseStatus').textContent=db
    ? db.ok===1?`${db.database}: insert/read/update/read passed at ${new Date(db.at).toLocaleString()}. Database round-trip only; not a verdict on this website's features.`
      : `Backend check failed: ${db.error}`
    : 'Backend tests use godbrain_builder_test with synthetic records; they do not prove website feature integration.';
  const shared=data.sharedLessons;
  $('sharedLessonsStatus').textContent=shared
    ? shared.ok===1?`${shared.database}: ${shared.stored} stored lessons · ${shared.compatible} compatible with this verifier · shared across models.`
      : `Shared memory pending: ${shared.error}. Local evidence is retained.`
    : `${data.storedLessonCount||0} local lesson records; shared-memory sync has not completed.`;
  const stripAnsi = s => String(s ?? '').replace(/\u001b\[[0-9;?]*[ -/]*[@-~]/g, '').trim();
  const sysActive = sysUni.active || null;
  const latestBlocked = (sysUni.courses || [])
    .filter(c => c.status === 'blocked')
    .sort((a, b) => Date.parse(b.tutorAt || b.blockedAt || 0) - Date.parse(a.tutorAt || a.blockedAt || 0))[0] || null;
  const showSystemsLive = !data.active && (data.status === 'systems_training' || data.status === 'needs_review' || data.trainingTrack === 'systems' || activeTab === 'systems');
  $('phase').textContent = showSystemsLive && sysUni.status && sysUni.status !== 'idle'
    ? `${data.status} · ${sysUni.status}`
    : data.status;
  $('active').innerHTML = data.active ? [
    ['Task',data.active.taskId],['Attempt',data.active.attempt],['Mode',data.active.objectiveMode || 'curriculum'],
  ].map(([a,b])=>`<div class="pill"><small class="meta">${a}</small><strong>${esc(b)}</strong></div>`).join('')
    : showSystemsLive && sysActive ? [
        ['Course',sysActive.courseId],['Attempt',sysActive.attempt],['Track',sysActive.track || 'systems'],
      ].map(([a,b])=>`<div class="pill"><small class="meta">${a}</small><strong>${esc(b)}</strong></div>`).join('')
    : showSystemsLive && latestBlocked ? [
        ['Blocked',latestBlocked.id],['Fails',`${latestBlocked.consecutiveFailed ?? latestBlocked.failed}/${sysUni.maxCourseFails || 20}`],['Status','needs tutor review'],
      ].map(([a,b])=>`<div class="pill"><small class="meta">${a}</small><strong>${esc(b)}</strong></div>`).join('')
    : '<p class="meta">Between exercises.</p>';
  const liveFeedback = data.active
    ? formatFeedback(data.active.feedback)
    : (showSystemsLive ? stripAnsi(sysActive?.feedback || latestBlocked?.lastError || '') : '');
  const liveAdvice = data.active
    ? data.active.advice
    : (showSystemsLive ? stripAnsi(sysActive?.advice || latestBlocked?.tutorDiagnosis || '') : '');
  $('feedback').textContent = liveFeedback || 'No active failure.';
  $('advice').textContent = liveAdvice || 'No tutor pass active.';
  renderBars($('tasks'), (data.tasks||[]).map(t=>({
    label:`${t.title||humanize(t.id)} · ${t.mastery||'learning'}`,
    value:t.passRate,
    display:`${t.recentPassed||0}/${t.recentAttempts||0} recent · ${pct(t.passRate)}`,
  })));
  renderBars($('failures'), (data.failures||[]).map(f=>({label:humanize(f.name),value:f.count})), true);
  const n=data.novelty||{};
  renderBars($('novelty'), [
    {label:'New candidate source',value:n.newSource||0},{label:'Reused qualified source',value:n.knownLessonSource||0},{label:'Invalid / no source',value:n.noSource||0}
  ]);
  $('objectives').innerHTML=(data.objectives||[]).filter(o=>o.status!=='completed').slice().reverse().slice(0,8).map(o=>`<div class="queue"><strong>${esc(o.title)}</strong><div class="meta">${esc(o.mode)} · ${esc(o.status)} · ${(o.runIds||[]).length} runs</div></div>`).join('')||'<p class="meta">Queue empty. Completed work is retained in campaigns and the gallery.</p>';
  const parked=new Set(data.scheduler?.parkedTaskIds||[]);
  const liveTask=data.active?.taskId||data.task||'';
  const studying=university.active&&!parked.has(university.active.id)?university.active:null;
  const graduated=university.programStatus==='graduated';
  $('universityStatus').textContent=graduated
    ?(staleCourses.length
        ?`Ledger ${university.masteredCount||0}/${university.blueprintCount||0} · ${staleCourses.length} under 100%`
        :`Ladder complete · ${university.programTitle||'Frontend mastery'}`)
    :(studying?`Cycle ${studying.cycle} · Stage ${studying.stage} · ${studying.title}`:(parked.size?`Parked ${[...parked][0]} · live ${liveTask||'—'}`:'Preparing the next course'));
  $('universityMetrics').innerHTML=[
    ['Program',graduated?(staleCourses.length?'Crowned · not 100%':'Complete'):(university.currentCycle?`C${university.currentCycle} S${university.currentStage}`:'Enrolled')],
    ['Courses',`${university.masteredCount||0}/${university.blueprintCount||0}`],
    ['Cycle',studying?.cycle||university.currentCycle||'—'],
  ].map(([a,b])=>`<div class="pill"><small class="meta">${a}</small><strong>${b}</strong></div>`).join('');
  $('universityCourses').innerHTML=(university.courses||[]).map(course=>{
    const isParked=parked.has(course.id);
    const isLive=liveTask===course.id;
    const stamp=isParked?'parked':isLive?'live':examinerStale(course)?'stale vs examiner':course.status;
    const tries=course.recentAttempts||0;
    const score=`${tries} tries · ${course.recentPassed||0} pass · ${course.recentFailed||0} fail · ${pct(course.recentPassRate)}`;
    const when=course.cycle&&course.stage?`C${course.cycle} S${course.stage}`:`Level ${course.level}`;
    return `<div class="queue"><strong>${esc(course.title)}</strong><div class="meta">${when} · ${esc(course.discipline)} · ${esc(stamp)} · ${score}</div></div>`;
  }).join('')||'<p class="meta">The first course will be generated at the next scheduler selection.</p>';
  $('systemsStatus').textContent=sysUni.active
    ?(sysUni.status==='consulting_tutor'?`Tutor · ${sysUni.active.courseId}`:`Live · ${sysUni.active.courseId} (attempt ${sysUni.active.attempt})`)
    :`${sysUni.status||'idle'} · ${sysUni.masteredCount||0}/${sysUni.totalCourses||0} mastered${sysUni.blockedCount?` · ${sysUni.blockedCount} blocked`:''}`;
  $('systemsMetrics').innerHTML=[
    ['Program',sysUni.programStatus==='graduated'?'Complete':(sysUni.programStatus==='needs_review'?'Needs review':'Enrolled')],
    ['Courses',`${sysUni.masteredCount||0}/${sysUni.totalCourses||0}${sysUni.blockedCount?` (${sysUni.blockedCount} blocked)`:''}`],
    ['Lessons',`${sysUni.lessonCount||0} (${sysUni.stats?.passed||0}/${sysUni.stats?.attempts||0} pass)`],
  ].map(([a,b])=>`<div class="pill"><small class="meta">${a}</small><strong>${b}</strong></div>`).join('');
  renderSystemsCourses(sysUni);
  const objectiveById=new Map((data.objectives||[]).map(objective=>[objective.id,objective]));
  const campaignCard=c=>{
    const caps=c.capabilities||[];
    const alternatives=c.alternatives||[];
    const showingAlternatives=alternatives.length>0;
    const ready=alternatives.filter(x=>x.status==='ready').length;
    const blocked=alternatives.filter(x=>x.status==='blocked').length;
    const assembly=objectiveById.get(c.assemblyObjectiveId);
    const terminal=['delivered','delivered_limited','blocked','alternatives_ready','alternatives_limited'].includes(c.status);
    const status=c.status==='showcasing'?`GENERATING SET ${c.alternativeGeneration||1}`
      :c.status==='assembling'?(assembly?.status==='queued'?'QUEUED':data.active?.taskId===`objective-${assembly?.id}`&&data.status==='evaluating'?'CHECKING':'GENERATING')
      :['delivered','alternatives_ready'].includes(c.status)?'READY':c.status.toUpperCase();
    const segments=(showingAlternatives?alternatives:caps).map(x=>`<i class="${['ready','passed'].includes(x.status||x.outcome)?'done':['blocked','attempt_limit'].includes(x.status||x.outcome)?'limit':''}" title="${esc(x.title)}"></i>`).join('');
    const complete=['delivered','alternatives_ready'].includes(c.status);
    const setupDetails=caps.map(x=>{
      const attempts=(objectiveById.get(x.objectiveId)?.runIds||[]).length;
      const outcome=x.outcome==='attempt_limit'?`capped after ${attempts} fresh attempts`:x.outcome||'queued';
      return `${esc(x.title)}: ${esc(outcome)}`;
    }).join(' · ');
    const summary=showingAlternatives
      ? `${esc(c.brief.siteType)} · set ${c.alternativeGeneration||1} · ${ready}/${alternatives.length} alternatives ready${blocked?` · ${blocked} blocked`:''}${c.status==='alternatives_ready'?' · generation complete':''}`
      : `${esc(c.brief.siteType)} · website version ${c.buildGeneration||1} · ${esc(c.assemblyStage||c.status)}${assembly?.status==='queued'?' queued':''}`;
    const history=(c.alternativeHistory||[]).filter(set=>set.generation!==c.alternativeGeneration||!showingAlternatives);
    return `<article class="campaign"><div class="card-head"><strong>${esc(c.brief.name)}</strong><b class="${complete?'pass':''}">${esc(status)}</b></div>
      <div class="meta">${summary}</div>
      <div class="campaign-progress">${showingAlternatives?segments:`<i class="done" title="Explicit generation requested"></i><i class="${c.buildPreview?.url?'done':''}" title="Browser-checked shell"></i><i class="${c.status==='delivered'?'done':c.status==='delivered_limited'||c.status==='blocked'?'limit':''}" title="Final integration"></i>`}</div>
      <p>${esc(c.brief.brief).slice(0,240)}</p>
      ${caps.length?`<div class="meta">Earlier setup probes: ${setupDetails}</div>`:''}
      ${c.lastError?`<p class="meta">${esc(c.lastError)}</p>`:''}
      ${previewActions(c.buildPreview,c.brief.name,c.status==='assembling'?'OPEN PASSING SHELL':'OPEN SAVED WEBSITE')}
      ${alternatives.map(v=>previewActions(v.preview,v.title,v.title)).join('')}
      ${(c.buildHistory||[]).length?`<details data-campaign-history="${esc(c.id)}:build"><summary>Previous website versions (${c.buildHistory.length})</summary>${c.buildHistory.slice().reverse().map(build=>`<p class="meta">Version ${build.generation||'original'} · ${esc(build.status)}</p>${previewActions(build.preview,c.brief.name)}`).join('')}</details>`:''}
      ${history.length?`<details data-campaign-history="${esc(c.id)}:alternatives"><summary>Previous alternative sets (${history.length})</summary>${history.slice().reverse().map(set=>`<p class="meta">Set ${set.generation} · ${esc(set.status)}</p><div class="campaign-progress">${set.alternatives.map(v=>`<i class="${v.status==='ready'?'done':v.status==='blocked'?'limit':''}" title="${esc(v.title)}"></i>`).join('')}</div>${set.alternatives.map(v=>previewActions(v.preview,v.title,v.title)).join('')}`).join('')}</details>`:''}
      ${terminal?`<button data-regenerate-campaign="${esc(c.id)}">REGENERATE</button>`:''}</article>`;
  };
  const campaigns=(data.campaigns||[]).slice().reverse();
  const projectKey=c=>`${c.brief.name.trim().toLowerCase()}:${c.brief.siteType}`;
  const latest=new Map();
  for(const c of campaigns)if(c.status!=='superseded'&&!latest.has(projectKey(c)))latest.set(projectKey(c),c.id);
  const visible=campaigns.filter(c=>latest.get(projectKey(c))===c.id);
  const archived=campaigns.filter(c=>latest.get(projectKey(c))!==c.id);
  const openHistories=new Set([...document.querySelectorAll('details[data-campaign-history][open]')].map(node=>node.dataset.campaignHistory));
  $('campaigns').innerHTML=visible.map(campaignCard).join('')||'<p class="meta">No active client campaigns.</p>';
  $('campaignHistory').innerHTML=archived.map(campaignCard).join('');
  for(const node of document.querySelectorAll('details[data-campaign-history]'))node.open=openHistories.has(node.dataset.campaignHistory);
  $('campaignHistoryWrap').hidden=archived.length===0;
  $('campaignHistorySummary').textContent=`Completed / archived campaigns (${archived.length})`;
  const alternatives=campaigns.flatMap(campaign=>{
    const sets=[{generation:campaign.alternativeGeneration,alternatives:campaign.alternatives||[]}];
    if(!sets[0].alternatives.length||sets[0].alternatives.some(v=>v.status!=='ready')){
      const saved=(campaign.alternativeHistory||[]).filter(set=>set.status==='alternatives_ready').at(-1);
      if(saved&&saved.generation!==sets[0].generation)sets.push(saved);
    }
    return sets.flatMap(set=>set.alternatives.map(variant=>({...variant,campaignName:`${campaign.brief.name} · set ${set.generation}`})));
  });
  $('alternatives').innerHTML=alternatives.map(variant=>`<article class="alternative">
    <div class="card-head"><strong>${esc(variant.title)}</strong><b class="${variant.status==='ready'?'pass':variant.status==='blocked'?'fail':''}">${esc(variant.status).toUpperCase()}</b></div>
    <p>${esc(variant.direction)}</p><div class="meta">${esc(variant.campaignName)}${variant.lastError?` · ${esc(variant.lastError)}`:''}</div>
    ${previewActions(variant.preview,variant.title,'OPEN QUALIFIED ALTERNATIVE')}
  </article>`).join('')||'<p class="meta">No alternative set has been requested.</p>';
  $('gallery').innerHTML=(data.gallery||[]).map(item=>`<article class="card">
    <div class="shots">${item.desktop?`<img src="${item.desktop}" alt="Desktop evidence">`:'<span></span>'}${item.mobile?`<img src="${item.mobile}" alt="Mobile evidence">`:''}</div>
    <div class="card-body"><div class="card-head"><strong>${esc(item.displayTitle||humanize(item.taskId))}</strong><b class="pass">QUALIFIED</b></div>
    <div class="meta">${esc(sourceLabel(item.novelty||'legacy receipt'))} · ${elapsed(item.durationMs)} · ${new Date(item.at).toLocaleString()}</div>
    ${item.preview?`<div class="preview-actions"><button data-preview="${item.preview}" data-title="${esc(item.displayTitle||humanize(item.taskId))}">OPEN ISOLATED PREVIEW</button><a class="preview-tab" href="${item.preview}" target="_blank" rel="noopener">OPEN IN NEW TAB</a></div>`:''}</div></article>`).join('')||'<p class="meta">No qualified showcase creations yet.</p>';
  $('events').innerHTML=(data.recentEvents||[]).map(e=>`<div class="event"><time>${new Date(e.at).toLocaleTimeString()}</time><strong>${esc(e.type)}</strong><small>${esc(e.taskId||e.message||e.runId||'')}</small></div>`).join('');
  if (!contractsLoaded) {
    $('contract').innerHTML=(data.contracts||[]).map(c=>`<option value="${esc(c.id)}">${esc(c.title)}</option>`).join('');
    contractsLoaded=true;
  }
}

async function refresh() {
  try {
    const response=await fetch('/api/snapshot',{cache:'no-store'});
    const body=await response.json();
    if(!response.ok)throw new Error(body.error||response.statusText);
    render(body);
  } catch(error) {
    $('status').textContent='Dashboard error';
    $('updated').textContent=error.message;
    $('liveDot').style.background='var(--red)';
  }
}

$('mode').addEventListener('change',()=>{$('contractWrap').style.display=$('mode').value==='qualify'?'grid':'none'});
$('mode').dispatchEvent(new Event('change'));
async function postTraining(payload){
  const response=await fetch('/api/training',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(payload)});
  const body=await response.json();
  if(!response.ok)throw new Error(body.error||'Training control failed.');
  await refresh();
}
$('trainingToggle').addEventListener('click',async()=>{
  const button=$('trainingToggle');
  if(button.disabled)return;
  if(button.dataset.armed==='true'){
    $('updated').textContent='Transition armed. Wait until this generate finishes.';
    return;
  }
  button.disabled=true;
  const paused=button.dataset.action!=='start';
  const activeTrack=button.dataset.targetTrack||(activeTab==='systems'?'systems':'frontend');
  try{
    await postTraining({paused,stopQwen:false,activeTrack});
  }catch(error){
    $('updated').textContent=`Control failed: ${error.message}`;
  }finally{
    button.disabled=false;
  }
});
$('trainingAbortNow')?.addEventListener('click',async()=>{
  const button=$('trainingAbortNow');
  if(button.disabled)return;
  button.disabled=true;
  $('updated').textContent='Aborting active run...';
  try{
    await postTraining({paused:true,stopQwen:false,abortNow:true});
  }catch(error){
    $('updated').textContent=`Stop failed: ${error.message}`;
  }finally{
    button.disabled=false;
  }
});
$('autoplayToggle').addEventListener('click',async()=>{
  const button=$('autoplayToggle');
  if(button.disabled)return;
  button.disabled=true;
  try{
    await postTraining({autoplay:button.dataset.on!=='true'});
  }catch(error){
    $('updated').textContent=`Control failed: ${error.message}`;
  }finally{
    button.disabled=false;
  }
});
$('trainingStopQwen').addEventListener('click',async()=>{
  const button=$('trainingStopQwen');
  if(button.disabled)return;
  button.disabled=true;
  try{
    await postTraining({paused:true,stopQwen:true});
  }catch(error){
    $('updated').textContent=`Control failed: ${error.message}`;
  }finally{
    button.disabled=false;
  }
});
$('coachForm').addEventListener('submit',event=>event.preventDefault());
async function refreshProjectCatalog(){
  const selected=new Set([...document.querySelectorAll('#projectChecks input:checked')].map(input=>input.value));
  try{
    const response=await fetch('/api/project-catalog',{cache:'no-store'});
    const data=await response.json();
    if(!response.ok) throw new Error(data.error||'Project catalog unavailable');
    $('projectChecks').replaceChildren();
    for(const project of data.projects){
      const label=document.createElement('label'),input=document.createElement('input');
      input.type='checkbox';input.value=project.id;input.checked=selected.has(project.id);
      label.append(input,document.createTextNode(`${project.title} (${project.images.length} images)`));
      $('projectChecks').append(label);
    }
    $('projectCatalogStatus').textContent=data.configured
      ? 'Curated local images only. Updating the catalog refreshes saved previews without regeneration.'
      : 'No catalog configured. Run scripts\\Refresh-Showcase.ps1 to prepare sanitized project images.';
  }catch(error){$('projectCatalogStatus').textContent=`Catalog failed: ${error.message}`;}
}
$('refreshProjectCatalog').addEventListener('click',refreshProjectCatalog);
refreshProjectCatalog();
$('coachForm').addEventListener('keydown',event=>{
  if(event.key==='Enter') event.preventDefault();
});
$('startCampaign').addEventListener('pointerup',async event=>{
  if(!event.isPrimary||event.button!==0) return;
  event.preventDefault();
  const button=$('startCampaign');
  if(button.disabled) return;
  button.disabled=true;
  $('coachResult').textContent='Planning campaign...';
  try{
    const response=await fetch('/api/campaigns',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({
      name:$('clientName').value,siteType:$('siteType').value,brief:$('clientBrief').value,
      pages:$('pages').value,brandNotes:$('brandNotes').value,styleReference:$('coachStyleReference').value,
      features:[...document.querySelectorAll('#featureChecks input:checked')].map(input=>input.value),
      projectIds:[...document.querySelectorAll('#projectChecks input:checked')].map(input=>input.value),
    })});
    const body=await response.json();
    $('coachResult').textContent=response.ok?`Website ${body.id} queued. This generation runs once; regeneration is manual.`:`Failed: ${body.error}`;
    if(response.ok){
      for(const id of ['clientName','clientBrief','pages','brandNotes','coachStyleReference']) $(id).value='';
      document.querySelectorAll('#featureChecks input:checked').forEach(input=>{input.checked=false});
      document.querySelectorAll('#projectChecks input:checked').forEach(input=>{input.checked=false});
    }
    refresh();
  }catch(error){
    $('coachResult').textContent=`Failed: ${error.message}`;
  }finally{
    button.disabled=false;
  }
});
$('objectiveForm').addEventListener('submit',async event=>{
  event.preventDefault();
  $('formResult').textContent='Queueing...';
  const response=await fetch('/api/objectives',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({
    mode:$('mode').value,title:$('title').value,prompt:$('prompt').value,
    styleReference:$('styleReference').value,contractTaskId:$('contract').value,
  })});
  const body=await response.json();
  $('formResult').textContent=response.ok?`Queued ${body.id}.`:`Failed: ${body.error}`;
  if(response.ok){$('title').value='';$('prompt').value='';}
  refresh();
});
document.addEventListener('click',event=>{
  const regenerateButton=event.target.closest('[data-regenerate-campaign]');
  if(regenerateButton){
    regenerateButton.disabled=true;
    fetch(`/api/campaigns/${regenerateButton.dataset.regenerateCampaign}/regenerate`,{
      method:'POST',headers:{'Content-Type':'application/json'},body:'{}',
    }).then(async response=>{
      const body=await response.json();
      if(!response.ok)throw new Error(body.error||'Regeneration failed.');
      await refresh();
    }).catch(error=>{$('updated').textContent=`Regeneration failed: ${error.message}`})
      .finally(()=>{regenerateButton.disabled=false});
    return;
  }
  const alternativesButton=event.target.closest('[data-alternative-campaign]');
  if(alternativesButton){
    alternativesButton.disabled=true;
    fetch(`/api/campaigns/${alternativesButton.dataset.alternativeCampaign}/alternatives`,{
      method:'POST',headers:{'Content-Type':'application/json'},body:'{}',
    }).then(async response=>{
      const body=await response.json();
      if(!response.ok)throw new Error(body.error||'Alternative request failed.');
      await refresh();
    }).catch(error=>{$('updated').textContent=`Alternative request failed: ${error.message}`})
      .finally(()=>{alternativesButton.disabled=false});
    return;
  }
  const button=event.target.closest('[data-preview]');
  if(!button)return;
  $('previewTitle').textContent=button.dataset.title;
  $('previewFrame').src=button.dataset.preview;
  $('openPreviewTab').href=button.dataset.preview;
  $('previewDialog').showModal();
});
$('closePreview').addEventListener('click',()=>{$('previewFrame').src='about:blank';$('previewDialog').close()});
for(const [id,url] of [['testBuilderDatabase','/api/builder/database-check'],['syncSharedLessons','/api/builder/shared-lessons']]){
  $(id).addEventListener('click',async()=>{
    const button=$(id);
    button.disabled=true;
    try{
      const response=await fetch(url,{method:'POST',headers:{'Content-Type':'application/json'},body:'{}'});
      const body=await response.json();
      if(!response.ok)throw new Error(body.error||'Builder check failed.');
      await refresh();
    }catch(error){$('updated').textContent=`Builder check failed: ${error.message}`}
    finally{button.disabled=false}
  });
}
const labTabs=[...document.querySelectorAll('#labNav [data-tab]')];
const labPanels=[...document.querySelectorAll('[data-tab-panel]')];
function setActiveTab(name,updateHash=true){
  const valid=labTabs.some(t=>t.dataset.tab===name)?name:'all';
  activeTab=valid;
  for(const tab of labTabs){
    const active=tab.dataset.tab===valid;
    tab.classList.toggle('is-active',active);
    tab.setAttribute('aria-selected',String(active));
  }
  for(const panel of labPanels){
    panel.hidden=valid!=='all'&&panel.dataset.tabPanel!==valid;
  }
  if(lastState) syncTrainingControls(lastState);
  if(updateHash&&location.hash!==`#${valid}`) history.replaceState(null,'',`#${valid}`);
}
for(const tab of labTabs){
  tab.addEventListener('click',()=>setActiveTab(tab.dataset.tab,true));
}
for(const btn of document.querySelectorAll('#systemsTrackFilters [data-systems-track]')){
  btn.addEventListener('click',()=>{
    systemsTrackFilter=btn.dataset.systemsTrack||'all';
    if(lastState) renderSystemsCourses(lastState.systemsUniversity||{});
  });
}
$('exportDatasetBtn')?.addEventListener('click',async()=>{
  const btn=$('exportDatasetBtn');
  const status=$('exportDatasetStatus');
  if(!btn||btn.disabled)return;
  btn.disabled=true;
  if(status){status.hidden=false;status.className='meta';status.textContent='Exporting verified SFT/DPO dataset (lessons + curriculum + repo modules)...';}
  const track=systemsTrackFilter==='cpp-specialist'?'cpp':systemsTrackFilter;
  try{
    const response=await fetch('/api/dataset/export',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({track,includeRepoModules:true})});
    const m=await response.json();
    if(!response.ok)throw new Error(m.error||'Dataset export failed.');
    if(status){
      status.className='meta pass';
      status.textContent=`Exported ${m.sftCount} SFT (lessons=${m.bySource?.verified_lesson||0}, refs=${m.bySource?.curriculum_reference||0}, repo=${m.bySource?.repo_module||0}) · ${m.dpoCount} DPO -> ${m.files?.sft?.path||''} (sha256:${String(m.files?.sft?.sha256||'').slice(0,12)})`;
    }
  }catch(error){
    if(status){status.className='meta fail';status.textContent=`Export failed: ${error.message}`;}
  }finally{
    btn.disabled=false;
  }
});
const themePresets=[
  {id:'old-glory',label:'Old Glory'},
  {id:'classified',label:'Classified (DARPA)'},
  {id:'nordic-ice',label:'Nordic Ice'},
  {id:'crimson-carbon',label:'Crimson Carbon'},
  {id:'amber-crt',label:'Amber CRT'},
  {id:'tactical-olive',label:'Tactical Olive'},
  {id:'tidal',label:'Tidal'},
];
const randomThemeVars=[
  '--bg','--bg-grad','--header-bg','--nav-bg','--panel','--panel-end','--panel2',
  '--field-bg','--pre-bg','--bar-bg','--track-bg','--line','--field-line',
  '--accent','--accent-hover','--accent-ink','--accent-soft','--accent-border',
  '--cyan','--text','--muted',
];
function clearRandomThemeVars(){
  for(const v of randomThemeVars) document.documentElement.style.removeProperty(v);
}
function applyPresetTheme(id){
  const preset=themePresets.find(t=>t.id===id)||themePresets[0];
  clearRandomThemeVars();
  document.body.dataset.theme=preset.id;
  if($('themeCycle')) $('themeCycle').textContent=`Theme: ${preset.label}`;
  try{localStorage.setItem('godbrain-creation-lab-theme',JSON.stringify({mode:'preset',id:preset.id}));}catch{}
}
function hslToRgb(h,s,l){
  const sn=s/100,ln=l/100;
  const c=(1-Math.abs(2*ln-1))*sn;
  const x=c*(1-Math.abs(((h/60)%2)-1));
  const m=ln-c/2;
  let r=0,g=0,b=0;
  if(h<60)[r,g,b]=[c,x,0];
  else if(h<120)[r,g,b]=[x,c,0];
  else if(h<180)[r,g,b]=[0,c,x];
  else if(h<240)[r,g,b]=[0,x,c];
  else if(h<300)[r,g,b]=[x,0,c];
  else [r,g,b]=[c,0,x];
  return [r+m,g+m,b+m];
}
function relLuminance([r,g,b]){
  const lin=v=>(v<=0.03928?v/12.92:Math.pow((v+0.055)/1.055,2.4));
  return 0.2126*lin(r)+0.7152*lin(g)+0.0722*lin(b);
}
function contrastRatio(rgbA,rgbB){
  const l1=relLuminance(rgbA),l2=relLuminance(rgbB);
  return (Math.max(l1,l2)+0.05)/(Math.min(l1,l2)+0.05);
}
function ensureLightnessContrast(h,s,startL,bgRgb,minRatio=4.7){
  let l=startL;
  while(l<92&&contrastRatio(hslToRgb(h,s,l),bgRgb)<minRatio) l+=2;
  return l;
}
function applyRandomTheme(seed){
  const bytes=new Uint16Array(2);
  crypto.getRandomValues(bytes);
  const baseHue=seed&&Number.isFinite(seed.baseHue)?((seed.baseHue%360)+360)%360:bytes[0]%360;
  const shift=seed&&Number.isFinite(seed.shift)?seed.shift:(135+(bytes[1]%95));
  const accentHue=(baseHue+shift)%360;
  const secondaryHue=(accentHue+38)%360;
  const darkInkRgb=hslToRgb(baseHue,40,7);
  const whiteInkRgb=[1,1,1];
  let accentL=56;
  const useDarkInk=contrastRatio(hslToRgb(accentHue,78,accentL),darkInkRgb)>=contrastRatio(hslToRgb(accentHue,78,accentL),whiteInkRgb);
  const inkRgb=useDarkInk?darkInkRgb:whiteInkRgb;
  const accentInk=useDarkInk?`hsl(${baseHue} 40% 7%)`:'#ffffff';
  if(useDarkInk){
    while(accentL<86&&contrastRatio(hslToRgb(accentHue,78,accentL),inkRgb)<4.7) accentL+=2;
  }else{
    while(accentL>28&&contrastRatio(hslToRgb(accentHue,78,accentL),inkRgb)<4.7) accentL-=2;
  }
  const hoverL=useDarkInk?Math.min(90,accentL+7):Math.max(24,accentL-7);
  const panel2Rgb=hslToRgb(baseHue,34,15);
  const cyanL=ensureLightnessContrast(secondaryHue,78,66,panel2Rgb,4.7);
  const borderL=ensureLightnessContrast(accentHue,80,64,panel2Rgb,4.7);
  const root=document.documentElement.style;
  root.setProperty('--bg',`hsl(${baseHue} 36% 7%)`);
  root.setProperty('--bg-grad',`radial-gradient(circle at 10% 0%, hsla(${baseHue}, 52%, 22%, 0.55) 0, transparent 40%), radial-gradient(circle at 90% 8%, hsla(${accentHue}, 64%, 22%, 0.38) 0, transparent 36%), hsl(${baseHue} 36% 7%)`);
  root.setProperty('--header-bg',`hsla(${baseHue}, 36%, 9%, 0.92)`);
  root.setProperty('--nav-bg',`hsla(${baseHue}, 36%, 10%, 0.92)`);
  root.setProperty('--panel',`hsl(${baseHue} 34% 11%)`);
  root.setProperty('--panel-end',`hsl(${baseHue} 36% 8%)`);
  root.setProperty('--panel2',`hsl(${baseHue} 34% 15%)`);
  root.setProperty('--field-bg',`hsl(${baseHue} 36% 10%)`);
  root.setProperty('--pre-bg',`hsl(${baseHue} 38% 7%)`);
  root.setProperty('--bar-bg',`hsl(${baseHue} 38% 8%)`);
  root.setProperty('--track-bg',`hsl(${baseHue} 32% 22%)`);
  root.setProperty('--line',`hsla(${accentHue}, 58%, 68%, 0.24)`);
  root.setProperty('--field-line',`hsla(${accentHue}, 58%, 68%, 0.4)`);
  root.setProperty('--accent',`hsl(${accentHue} 78% ${accentL}%)`);
  root.setProperty('--accent-hover',`hsl(${accentHue} 80% ${hoverL}%)`);
  root.setProperty('--accent-ink',accentInk);
  root.setProperty('--accent-soft',`hsla(${accentHue}, 78%, ${accentL}%, 0.18)`);
  root.setProperty('--accent-border',`hsl(${accentHue} 80% ${borderL}%)`);
  root.setProperty('--cyan',`hsl(${secondaryHue} 78% ${cyanL}%)`);
  root.setProperty('--text',`hsl(${baseHue} 25% 95%)`);
  root.setProperty('--muted',`hsl(${baseHue} 20% 72%)`);
  document.body.dataset.theme='custom';
  if($('themeCycle')) $('themeCycle').textContent=`Theme: Custom (${baseHue}°/${accentHue}°)`;
  try{localStorage.setItem('godbrain-creation-lab-theme',JSON.stringify({mode:'random',baseHue,shift}));}catch{}
}
$('themeCycle')?.addEventListener('click',()=>{
  const idx=themePresets.findIndex(t=>t.id===document.body.dataset.theme);
  applyPresetTheme(themePresets[(idx+1)%themePresets.length].id);
});
$('themeRandom')?.addEventListener('click',()=>applyRandomTheme());
try{
  const savedTheme=JSON.parse(localStorage.getItem('godbrain-creation-lab-theme')||'null');
  if(savedTheme&&savedTheme.mode==='random') applyRandomTheme(savedTheme);
  else if(savedTheme&&savedTheme.mode==='preset') applyPresetTheme(savedTheme.id);
  else applyPresetTheme('old-glory');
}catch{
  applyPresetTheme('old-glory');
}
window.addEventListener('hashchange',()=>setActiveTab(location.hash.slice(1)||'all',false));
setActiveTab(location.hash.slice(1)||'all',false);
refresh();
setInterval(refresh,2000);
