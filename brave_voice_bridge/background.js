import {
  isForbiddenPaymentText,
  rankFoodoraDeals,
} from './foodora_matcher.mjs';

const BRIDGE_BASE = 'http://127.0.0.1:8089';
const EXT_VERSION = '1.0.0';
const ALARM_NAME = 'godbrain_voice_bridge_keepalive';

let pollActive = false;
let lastStatus = {
  connected: false,
  lastOkAt: 0,
  lastError: 'Not started',
  tabUrl: '',
};

async function getToken() {
  const stored = await chrome.storage.local.get(['voice_bridge_token']);
  return String(stored?.voice_bridge_token || '').trim();
}

async function findFoodoraTab() {
  const tabs = await chrome.tabs.query({
    url: ['https://www.foodora.se/*', 'https://foodora.se/*'],
  });
  if (tabs && tabs.length > 0) {
    const active = tabs.find((t) => t.active);
    return active || tabs[0];
  }
  return null;
}

async function ensureFoodoraTab(targetUrl = 'https://www.foodora.se/', focus = false) {
  let tab = await findFoodoraTab();
  if (!tab) {
    tab = await chrome.tabs.create({ url: targetUrl, active: focus });
    await waitForTabComplete(tab.id, 15000);
    return tab;
  }
  if (targetUrl && targetUrl !== 'https://www.foodora.se/' && tab.url !== targetUrl) {
    await chrome.tabs.update(tab.id, { url: targetUrl, active: focus });
    await waitForTabComplete(tab.id, 15000);
  } else if (focus) {
    await chrome.tabs.update(tab.id, { active: true });
  }
  if (focus && tab.windowId != null) {
    try {
      await chrome.windows.update(tab.windowId, { focused: true });
    } catch {
      // ignore focus refusal
    }
  }
  return tab;
}

function waitForTabComplete(tabId, timeoutMs = 15000) {
  return new Promise((resolve) => {
    let done = false;
    const finish = () => {
      if (done) return;
      done = true;
      chrome.tabs.onUpdated.removeListener(onUpdated);
      clearTimeout(timer);
      setTimeout(resolve, 1400);
    };
    const onUpdated = (id, info) => {
      if (id === tabId && info.status === 'complete') finish();
    };
    chrome.tabs.onUpdated.addListener(onUpdated);
    const timer = setTimeout(finish, timeoutMs);
    chrome.tabs.get(tabId, (t) => {
      if (t && t.status === 'complete') finish();
    });
  });
}

async function runFoodoraSearchDeals(payload) {
  const terms = Array.isArray(payload?.terms) && payload.terms.length ? payload.terms : ['burgare', 'burger'];
  const limit = Math.min(Math.max(Number(payload?.limit) || 3, 1), 5);
  const tab = await ensureFoodoraTab('https://www.foodora.se/', false);

  const injected = await chrome.scripting.executeScript({
    target: { tabId: tab.id },
    args: [terms],
    func: async (searchTerms) => {
      const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
      const norm = (s) => String(s || '').toLowerCase().replace(/\s+/g, ' ').trim();

      // 1. Try clicking a matching cuisine tile (e.g., "Burgare") or checkbox filter if present
      let clickedFilter = false;
      const clickables = Array.from(document.querySelectorAll('a, button, label, [role="button"]'));
      for (const el of clickables) {
        const txt = norm(el.innerText || el.getAttribute('aria-label'));
        if (!txt || txt.length > 32) continue;
        if (searchTerms.some((t) => txt === t || txt.startsWith(t))) {
          el.click();
          clickedFilter = true;
          await sleep(1800);
          break;
        }
      }

      // 2. Fallback: type into Foodora search bar ("Sök efter...")
      if (!clickedFilter) {
        const searchInput = document.querySelector(
          'input[type="search"], input[placeholder*="Sök"], input[placeholder*="Search"], input[data-testid*="search"]'
        );
        if (searchInput) {
          searchInput.focus();
          const setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, 'value')?.set;
          if (setter) setter.call(searchInput, searchTerms[0]);
          else searchInput.value = searchTerms[0];
          searchInput.dispatchEvent(new Event('input', { bubbles: true }));
          searchInput.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true }));
          await sleep(2200);
        }
      }

      // 3. Scrape restaurant cards from live authenticated DOM
      const anchors = Array.from(document.querySelectorAll('a[href*="/restaurant/"]'));
      const candidates = [];
      for (const a of anchors) {
        const href = a.href || '';
        if (!href.includes('/restaurant/')) continue;
        const card = a.closest('li, article, [data-testid*="vendor"], [class*="vendor"]') || a;
        const raw = String(card.innerText || a.innerText || '').trim();
        if (!raw || raw.length < 3) continue;
        const lines = raw.split('\n').map((l) => l.trim()).filter(Boolean);
        const dealLine =
          lines.find((l) => /(\d+\s*%|rabatt|erbjudande|2\s*för\s*1|fri\s+leverans|free\s+delivery|pro)/i.test(l)) || '';
        const ratingMatch = raw.match(/\b([3-5][.,]\d)\b/);
        const etaMatch = raw.match(/(\d+\s*[-–]\s*\d+\s*min|\b\d+\s*min\b)/i);
        const feeMatch = raw.match(/(\d+\s*kr\b|fri\s+leverans|free\s+delivery)/i);
        const nameLine =
          lines.find((l) => l !== dealLine && !/^(from\s+\d|från\s+\d|\d+[.,]\d$|\(\d+)/i.test(l) && l.length >= 2) ||
          lines[0] ||
          '';
        candidates.push({
          name: nameLine.slice(0, 80),
          deal: dealLine.slice(0, 80),
          rating: ratingMatch ? ratingMatch[1].replace(',', '.') : '',
          eta: etaMatch ? etaMatch[1] : '',
          fee: feeMatch ? feeMatch[1] : '',
          url: href,
          raw: raw.slice(0, 240),
        });
      }
      return { url: location.href, candidates };
    },
  });

  const scraped = injected?.[0]?.result || { candidates: [] };
  const ranked = rankFoodoraDeals(scraped.candidates || [], terms, limit);
  return {
    tab_url: scraped.url || tab.url,
    total_scanned: (scraped.candidates || []).length,
    deals: ranked,
  };
}

async function runFoodoraPrepareOrder(payload) {
  const option = payload?.option || {};
  const url = String(option.url || '').trim();
  if (!url || !/^https:\/\/(www\.)?foodora\.se\//i.test(url)) {
    throw new Error('Selected option does not have a valid foodora.se restaurant URL.');
  }
  const queryTerms = Array.isArray(payload?.query_terms) ? payload.query_terms : ['burgare', 'burger'];
  const removeSpecs = Array.isArray(payload?.remove) ? payload.remove : [];
  const addSpecs = Array.isArray(payload?.add) ? payload.add : [];

  // Always focus Brave at the end so operator sees checkout directly (cart_only_front).
  const tab = await ensureFoodoraTab(url, true);

  const injected = await chrome.scripting.executeScript({
    target: { tabId: tab.id },
    args: [option.name || 'Foodora', queryTerms, removeSpecs, addSpecs],
    func: async (restaurantName, qTerms, removes, adds) => {
      const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
      const norm = (s) => String(s || '').toLowerCase().replace(/\s+/g, ' ').trim();
      const FORBIDDEN_PAY =
        /\b(betala|slutför|slutför\s+beställning|bekräfta\s+beställning|lägg\s+beställning|place\s+order|pay\s+now|complete\s+order|confirm\s+order|swish|klarna|bankid)\b/i;

      const safeClick = (el) => {
        if (!el) return false;
        const txt = norm(el.innerText || el.getAttribute('aria-label') || el.value);
        if (FORBIDDEN_PAY.test(txt)) return false;
        el.scrollIntoView({ behavior: 'instant', block: 'center' });
        el.click();
        return true;
      };

      const matchMod = (optLabel, spec) => {
        const low = norm(optLabel);
        if (!low || !spec) return false;
        const toks = (spec.match_tokens || [spec.label]).map(norm).filter(Boolean);
        if (!toks.some((t) => low.includes(t))) return false;
        const isRem = /\b(utan|no|without|ta\s+bort|ej|minus)\b/i.test(low);
        const isAdd = /\b(extra|lägg\s+till|add|dubbel|double|plus|\+)\b/i.test(low);
        return spec.kind === 'remove' ? isRem || !isAdd : !isRem;
      };

      // 1. Find best matching menu item (prefer deal/query match)
      const menuCards = Array.from(
        document.querySelectorAll('[data-testid*="menu-product"], li[class*="product"], button[class*="product"], div[class*="dish-card"]')
      );
      let chosenCard = null;
      let bestScore = -1;
      let chosenName = '';

      for (const card of menuCards) {
        const txt = String(card.innerText || '').trim();
        if (!txt || txt.length < 3) continue;
        const low = norm(txt);
        let score = 0;
        if (qTerms.some((t) => low.includes(norm(t)))) score += 30;
        if (/(%|rabatt|deal|erbjudande|meny|combo)/i.test(low)) score += 15;
        if (/\b\d+\s*kr\b/i.test(low)) score += 5;
        if (score > bestScore) {
          bestScore = score;
          chosenCard = card;
          chosenName = txt.split('\n')[0].trim().slice(0, 80);
        }
      }

      if (!chosenCard) {
        return {
          restaurant: restaurantName,
          item: '',
          applied_modifiers: [],
          unmatched_modifiers: [...removes.map((r) => `without ${r.label}`), ...adds.map((a) => `add ${a.label}`)],
          cart_total: '',
          checkout_ready: false,
          note: 'Opened restaurant page in Brave; could not automatically select a menu item.',
        };
      }

      safeClick(chosenCard);
      await sleep(1400);

      // 2. Apply modifiers inside open customization modal/dialog
      const modal = document.querySelector('[role="dialog"], [class*="modal"], [data-testid*="product-modal"]') || document.body;
      const optionRows = Array.from(modal.querySelectorAll('label, [role="checkbox"], [role="radio"], li'));
      const applied = [];
      const unmatched = [];

      const applySpecs = (specs, prefix) => {
        for (const spec of specs) {
          let hit = false;
          for (const row of optionRows) {
            const labelText = String(row.innerText || row.getAttribute('aria-label') || '').trim();
            if (!labelText || labelText.length > 100) continue;
            if (!matchMod(labelText, spec)) continue;
            const input = row.querySelector('input[type="checkbox"], input[type="radio"]');
            const isRemOption = /\b(utan|no|without|ta\s+bort|ej)\b/i.test(norm(labelText));
            if (input) {
              const wantChecked = spec.kind === 'add' ? true : isRemOption;
              if (input.checked !== wantChecked) {
                safeClick(input);
              }
              hit = true;
            } else if (safeClick(row)) {
              hit = true;
            }
            if (hit) {
              applied.push(`${prefix} ${labelText.split('\n')[0].trim()}`);
              break;
            }
          }
          if (!hit) unmatched.push(`${prefix} ${spec.label}`);
        }
      };

      applySpecs(removes, 'without');
      applySpecs(adds, 'add');
      await sleep(500);

      // 3. Click Add to Cart (never final Pay)
      const addBtns = Array.from(modal.querySelectorAll('button'));
      const addBtn = addBtns.find((b) =>
        /(lägg\s+till|add\s+to\s+cart|add\s+to\s+basket)/i.test(norm(b.innerText)) &&
        !FORBIDDEN_PAY.test(norm(b.innerText))
      );
      if (addBtn) {
        safeClick(addBtn);
        await sleep(1200);
      }

      // 4. Open cart/checkout view (STOP before final payment submit)
      const allBtns = Array.from(document.querySelectorAll('a, button'));
      const checkoutBtn = allBtns.find((b) =>
        /(till\s+kassan|granska\s+betalning|go\s+to\s+checkout|view\s+cart|visa\s+varukorg)/i.test(norm(b.innerText)) &&
        !FORBIDDEN_PAY.test(norm(b.innerText))
      );
      if (checkoutBtn) {
        safeClick(checkoutBtn);
        await sleep(1400);
      }

      // 5. Read back cart total
      const bodyText = String(document.body.innerText || '');
      const totalMatch = bodyText.match(/(?:totalt|total|att\s+betala)[^\d]{0,20}(\d+[\s,.]?\d*\s*kr)/i);

      return {
        restaurant: restaurantName,
        item: chosenName,
        applied_modifiers: applied,
        unmatched_modifiers: unmatched,
        cart_total: totalMatch ? totalMatch[1].trim() : '',
        checkout_ready: Boolean(addBtn),
      };
    },
  });

  // Bring Brave window to front for final operator review & payment
  await ensureFoodoraTab('', true);

  return injected?.[0]?.result || {
    restaurant: option.name || 'Foodora',
    item: '',
    applied_modifiers: [],
    unmatched_modifiers: [],
    cart_total: '',
    checkout_ready: false,
  };
}

async function handleTask(task) {
  const action = String(task?.action || '');
  const payload = task?.payload || {};
  if (action === 'ping') {
    const tab = await findFoodoraTab();
    return { pong: true, tab_url: tab?.url || '' };
  }
  if (action === 'foodora.search_deals') {
    return await runFoodoraSearchDeals(payload);
  }
  if (action === 'foodora.prepare_order') {
    if (payload?.checkout_mode && payload.checkout_mode !== 'cart_only_front') {
      throw new Error('Only cart_only_front checkout mode is allowed.');
    }
    return await runFoodoraPrepareOrder(payload);
  }
  throw new Error(`Unsupported bridge action: ${action}`);
}

async function postResult(token, taskId, ok, result, error) {
  await fetch(`${BRIDGE_BASE}/bridge/result`, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      Authorization: `Bearer ${token}`,
    },
    body: JSON.stringify({
      task_id: taskId,
      ok: Boolean(ok),
      result: result ?? null,
      error: error ? String(error) : '',
    }),
  });
}

async function pollLoop() {
  if (pollActive) return;
  pollActive = true;
  try {
    while (pollActive) {
      const token = await getToken();
      if (!token) {
        lastStatus = { connected: false, lastOkAt: 0, lastError: 'Bridge token not set in popup', tabUrl: '' };
        await new Promise((r) => setTimeout(r, 3000));
        continue;
      }
      const tab = await findFoodoraTab();
      const tabUrl = tab?.url || '';
      try {
        const resp = await fetch(`${BRIDGE_BASE}/bridge/poll?timeout=20`, {
          method: 'GET',
          headers: {
            Authorization: `Bearer ${token}`,
            'X-Tab-Url': tabUrl,
            'X-Extension-Version': EXT_VERSION,
          },
        });
        if (!resp.ok) {
          lastStatus = { connected: false, lastOkAt: lastStatus.lastOkAt, lastError: `HTTP ${resp.status}`, tabUrl };
          await new Promise((r) => setTimeout(r, 3000));
          continue;
        }
        const data = await resp.json();
        lastStatus = { connected: true, lastOkAt: Date.now(), lastError: '', tabUrl };
        if (data && data.task && data.task.task_id) {
          try {
            const res = await handleTask(data.task);
            await postResult(token, data.task.task_id, true, res, '');
          } catch (err) {
            await postResult(token, data.task.task_id, false, null, err?.message || String(err));
          }
        }
      } catch (err) {
        lastStatus = {
          connected: false,
          lastOkAt: lastStatus.lastOkAt,
          lastError: 'Bridge :8089 offline',
          tabUrl,
        };
        await new Promise((r) => setTimeout(r, 3000));
      }
    }
  } finally {
    pollActive = false;
  }
}

function ensureAlarmAndPoll() {
  chrome.alarms.create(ALARM_NAME, { periodInMinutes: 1 });
  pollLoop();
}

chrome.runtime.onInstalled.addListener(() => ensureAlarmAndPoll());
chrome.runtime.onStartup.addListener(() => ensureAlarmAndPoll());
chrome.alarms.onAlarm.addListener((alarm) => {
  if (alarm.name === ALARM_NAME) pollLoop();
});

chrome.runtime.onMessage.addListener((msg, _sender, sendResponse) => {
  if (msg?.type === 'get_status') {
    findFoodoraTab().then((tab) => {
      sendResponse({ ...lastStatus, tabUrl: tab?.url || lastStatus.tabUrl });
    });
    return true;
  }
  if (msg?.type === 'reconnect') {
    pollLoop();
    sendResponse({ ok: true });
    return false;
  }
  if (msg?.type === 'test_deals') {
    runFoodoraSearchDeals({ terms: ['burgare', 'burger'], limit: 3 })
      .then((res) => sendResponse({ ok: true, result: res }))
      .catch((err) => sendResponse({ ok: false, error: err?.message || String(err) }));
    return true;
  }
  return false;
});

ensureAlarmAndPoll();
