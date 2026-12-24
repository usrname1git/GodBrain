import {
  DEFAULT_MARKET_PROFILE,
  DEFAULT_TASTE_PROFILE,
  FORBIDDEN_PAYMENT_REGEX,
  MARKET_DEAL_LINE_REGEX,
  NON_VENDOR_NAME_LINE_REGEX,
  SAFE_CHECKOUT_ENTRY_REGEX,
  clampQuantity,
  extractDiscountSlab,
  isForbiddenPaymentText,
  isOutOfAreaStockholmVendor,
  isStockholmLocationText,
  parseFoodQuery,
  parseMarketQuery,
  rankFoodoraDeals,
  rankMarketProducts,
} from './foodora_matcher.mjs';

const BRIDGE_BASE = 'http://127.0.0.1:8089';
const EXT_VERSION = '1.0.0';
const ALARM_NAME = 'godbrain_voice_bridge_keepalive';
const RESTAURANT_ROOT_URL = 'https://www.foodora.se/?expedition=delivery';
const SHOP_ROOT_URL = 'https://www.foodora.se/?vertical=shop&expedition=delivery';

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

async function ensureFoodoraTab(targetUrl = RESTAURANT_ROOT_URL, focus = false, forceNavigate = false) {
  let tab = await findFoodoraTab();
  if (!tab) {
    tab = await chrome.tabs.create({ url: targetUrl || RESTAURANT_ROOT_URL, active: focus });
    await waitForTabComplete(tab.id, 15000);
    return tab;
  }
  const currentUrl = String(tab.url || '');
  const needNav = targetUrl && (forceNavigate ? currentUrl !== targetUrl : (targetUrl !== 'https://www.foodora.se/' && currentUrl !== targetUrl));
  if (needNav) {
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

async function getTasteProfile(overrideProfile) {
  if (overrideProfile && (Array.isArray(overrideProfile.likes) || Array.isArray(overrideProfile.excludes))) {
    return {
      likes: Array.isArray(overrideProfile.likes) ? overrideProfile.likes : DEFAULT_TASTE_PROFILE.likes,
      excludes: Array.isArray(overrideProfile.excludes) ? overrideProfile.excludes : DEFAULT_TASTE_PROFILE.excludes,
    };
  }
  try {
    const stored = await chrome.storage.local.get(['food_god_taste_profile']);
    const p = stored?.food_god_taste_profile;
    if (p && Array.isArray(p.likes) && Array.isArray(p.excludes)) return p;
  } catch {
    // fall back to default profile
  }
  return DEFAULT_TASTE_PROFILE;
}

async function runFoodoraSearchDeals(payload) {
  const profile = await getTasteProfile(payload?.profile);
  const rawQuery = typeof payload?.query === 'string' ? payload.query : '';
  const parsed = rawQuery || payload?.mode === 'discover'
    ? parseFoodQuery(rawQuery, profile)
    : {
        mode: 'search',
        label: (payload?.terms?.[0]) || 'burgare',
        terms: Array.isArray(payload?.terms) && payload.terms.length ? payload.terms : ['burgare', 'burger'],
        likes: profile.likes,
        excludes: profile.excludes,
      };
  const terms = parsed.terms;
  const discoverMode = parsed.mode === 'discover';
  const limit = Math.min(Math.max(Number(payload?.limit) || 6, 1), 10);
  // Always reset to the clean delivery root so consecutive searches (e.g. Burgers -> Thai) never bug out on a filtered/restaurant page.
  const tab = await ensureFoodoraTab(RESTAURANT_ROOT_URL, false, true);

  const injected = await chrome.scripting.executeScript({
    target: { tabId: tab.id },
    args: [terms, discoverMode, NON_VENDOR_NAME_LINE_REGEX.source],
    func: async (searchTerms, isDiscover, nonVendorLineSource) => {
      const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
      const norm = (s) => String(s || '').toLowerCase().replace(/\s+/g, ' ').trim();
      const nonVendorRe = new RegExp(nonVendorLineSource, 'i');

      // NEVER click "Fortsätt i Stockholm" on Foodora's IP-geo distance modal — that
      // overwrites the operator's saved delivery address with Stockholm Central!
      // Only dismiss/close the dialog to preserve the saved address.
      const dialog = document.querySelector('[role="dialog"]');
      if (dialog) {
        const dlgBtns = Array.from(dialog.querySelectorAll('button'));
        const safeDismiss = dlgBtns.find((b) => {
          const t = norm(b.innerText || b.getAttribute('aria-label'));
          if (/^fortsätt\s+i\s+/i.test(t)) return false;
          return /^(stäng|close|avbryt|cancel|behåll|nej|×|x)$/i.test(t) || /behåll\s+.*adress/i.test(t);
        });
        if (safeDismiss) {
          safeDismiss.click();
          await sleep(800);
        }
      }

      // Read Foodora's active delivery address header so we can fail closed if IP-geo snapped to Stockholm
      const locEl = document.querySelector(
        '[data-testid*="location"], [data-testid*="address"], header button[aria-label*="adress"], header button[aria-label*="address"], [class*="location-search"]'
      );
      const activeAddress = String(locEl?.innerText || locEl?.getAttribute('aria-label') || '').replace(/\s+/g, ' ').trim();

      if (isDiscover) {
        // In discovery mode, try clicking Foodora's Deals / Erbjudanden chip if visible so active promos bubble up
        const dealFilterTerms = ['erbjudanden', 'deals', 'kampanjer', 'rabatt'];
        const clickables = Array.from(document.querySelectorAll('a, button, label, [role="button"]'));
        for (const el of clickables) {
          const txt = norm(el.innerText || el.getAttribute('aria-label'));
          if (!txt || txt.length > 28) continue;
          if (dealFilterTerms.some((t) => txt === t || txt.startsWith(t))) {
            el.click();
            await sleep(1600);
            break;
          }
        }
      } else if (searchTerms.length) {
        // 1. Try clicking a matching cuisine tile (e.g., "Burgare", "Pizza", "Thai") if present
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

        // 2. Fallback: type into Foodora search bar ("Sök efter restauranger och rätter")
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
      }

      // Scroll slightly to hydrate lazy restaurant cards on the current view
      window.scrollBy(0, 800);
      await sleep(500);
      window.scrollTo(0, 0);

      // 3. Scrape restaurant cards from live authenticated DOM (skip gift cards & out-of-town /city/ links)
      const anchors = Array.from(document.querySelectorAll('a[href*="/restaurant/"]'));
      const candidates = [];
      for (const a of anchors) {
        const href = a.href || '';
        if (!href.includes('/restaurant/') || /\/city\/|gift[-_]?card|presentkort/i.test(href)) continue;
        const card = a.closest('li, article, [data-testid*="vendor"], [class*="vendor"]') || a;
        const raw = String(card.innerText || a.innerText || '').trim();
        if (!raw || raw.length < 3 || /\bpresentkort\b/i.test(raw)) continue;
        const lines = raw.split('\n').map((l) => l.trim()).filter(Boolean);
        const dealLine =
          lines.find((l) => /(\d+\s*%|rabatt|erbjudande|2\s*för\s*1|fri\s+leverans|free\s+delivery|pro)/i.test(l)) || '';
        const ratingMatch = raw.match(/\b([3-5][.,]\d)\b/);
        const etaMatch = raw.match(/(\d+\s*[-–]\s*\d+\s*min|\b\d+\s*min\b)/i);
        const feeMatch = raw.match(/(\d+\s*kr\b|fri\s+leverans|free\s+delivery)/i);
        const nameLine =
          lines.find((l) => l !== dealLine && !nonVendorRe.test(l) && l.length >= 2) || '';
        if (!nameLine) continue;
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
      return { url: location.href, activeAddress, candidates };
    },
  });

  const scraped = injected?.[0]?.result || { candidates: [], activeAddress: '' };
  const allCandidates = scraped.candidates || [];
  const stockholmCount = allCandidates.filter((c) => isOutOfAreaStockholmVendor(c)).length;
  const ranked = rankFoodoraDeals(allCandidates, terms, limit, {
    excludes: parsed.excludes,
    tasteLikes: parsed.likes,
    discoverMode,
    allowStockholm: false,
  }).map((item) => ({ ...item, slab: extractDiscountSlab(item.deal, item.raw) }));
  if (
    ranked.length === 0 &&
    (isStockholmLocationText(scraped.activeAddress) || (allCandidates.length > 0 && stockholmCount > 0))
  ) {
    throw new Error(
      'Foodora location fell back to Stockholm — select your saved delivery address in the foodora.se tab and click Find again.'
    );
  }
  return {
    vertical: 'restaurants',
    mode: parsed.mode,
    label: parsed.label,
    tab_url: scraped.url || tab.url,
    total_scanned: (scraped.candidates || []).length,
    deals: ranked,
  };
}

async function getMarketProfile(overrideProfile) {
  if (overrideProfile && (Array.isArray(overrideProfile.likes) || Array.isArray(overrideProfile.excludes))) {
    return {
      likes: Array.isArray(overrideProfile.likes) ? overrideProfile.likes : DEFAULT_MARKET_PROFILE.likes,
      excludes: Array.isArray(overrideProfile.excludes) ? overrideProfile.excludes : DEFAULT_MARKET_PROFILE.excludes,
    };
  }
  try {
    const stored = await chrome.storage.local.get(['food_god_market_profile']);
    const p = stored?.food_god_market_profile;
    if (p && Array.isArray(p.likes) && Array.isArray(p.excludes)) return p;
  } catch {}
  return DEFAULT_MARKET_PROFILE;
}

async function ensureFoodoraMarketTab(focus = false) {
  let tab = await findFoodoraTab();
  if (tab && /\/darkstore\//i.test(String(tab.url || ''))) {
    if (focus) {
      await chrome.tabs.update(tab.id, { active: true });
      if (tab.windowId != null) { try { await chrome.windows.update(tab.windowId, { focused: true }); } catch {} }
    }
    return tab;
  }
  const saved = await chrome.storage.local.get(['food_god_market_url']);
  if (saved?.food_god_market_url && /^https:\/\/(www\.)?foodora\.se\/darkstore\//i.test(saved.food_god_market_url)) {
    return await ensureFoodoraTab(saved.food_god_market_url, focus, true);
  }
  // Discover local city's Foodora Market darkstore automatically from the shop root
  tab = await ensureFoodoraTab(SHOP_ROOT_URL, focus, true);
  const res = await chrome.scripting.executeScript({
    target: { tabId: tab.id },
    func: async () => {
      const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
      const norm = (s) => String(s || '').toLowerCase().replace(/\s+/g, ' ').trim();
      const darkLink = document.querySelector('a[href*="/darkstore/"]');
      if (darkLink && darkLink.href) return { darkUrl: darkLink.href };
      const marketTab = Array.from(document.querySelectorAll('a, button')).find(
        (el) => norm(el.innerText) === 'foodora market' || norm(el.innerText).startsWith('foodora market')
      );
      if (marketTab) {
        marketTab.click();
        await sleep(2200);
      }
      const afterLink = document.querySelector('a[href*="/darkstore/"]');
      return { darkUrl: /\/darkstore\//i.test(location.href) ? location.href : (afterLink?.href || '') };
    },
  });
  const darkUrl = res?.[0]?.result?.darkUrl || '';
  if (darkUrl && /^https:\/\/(www\.)?foodora\.se\/darkstore\//i.test(darkUrl)) {
    await chrome.storage.local.set({ food_god_market_url: darkUrl });
    if (String(tab.url || '') !== darkUrl) {
      tab = await ensureFoodoraTab(darkUrl, focus, true);
    }
  }
  return tab;
}

async function runFoodoraMarketSearch(payload) {
  const profile = await getMarketProfile(payload?.profile);
  const parsed = parseMarketQuery(payload?.query || '', profile);
  const limit = Math.min(Math.max(Number(payload?.limit) || 15, 1), 24);
  const tab = await ensureFoodoraMarketTab(false);

  if (tab && /\/darkstore\//i.test(String(tab.url || ''))) {
    chrome.storage.local.set({ food_god_market_url: tab.url });
  }

  const searchTerms = Array.isArray(parsed.searchTerms) && parsed.searchTerms.length
    ? parsed.searchTerms
    : (parsed.searchTerm ? [parsed.searchTerm] : []);

  const injected = await chrome.scripting.executeScript({
    target: { tabId: tab.id },
    args: [searchTerms, parsed.mode === 'discover', MARKET_DEAL_LINE_REGEX.source],
    func: async (termsToRun, isDiscover, dealLineSource) => {
      const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
      const norm = (s) => String(s || '').toLowerCase().replace(/\s+/g, ' ').trim();
      const dealLineRe = new RegExp(dealLineSource, 'i');
      const products = [];
      const seenNames = new Set();

      const clearPreviousSearch = async () => {
        const clearBtn = Array.from(document.querySelectorAll('button, a')).find((el) =>
          /^(rensa resultat|clear results|rensa)$/i.test(norm(el.innerText))
        );
        if (clearBtn) {
          clearBtn.click();
          await sleep(600);
        }
      };

      const scrapeVisibleCards = () => {
        const cards = Array.from(document.querySelectorAll(
          '[data-testid*="product-card"], [class*="product-card"], [class*="groceries-product"], article, li'
        ));
        for (const card of cards) {
          const raw = String(card.innerText || '').trim();
          if (!raw || raw.length < 4 || raw.length > 350) continue;
          if (!/\d+[.,]\d{2}\s*kr\b|\b\d+\s*kr\b/i.test(raw)) continue;
          // Skip cart sidebar summary cards
          if (/din varukorg|delsumma|fortsätt till kassan/i.test(raw)) continue;
          const lines = raw.split('\n').map((l) => l.trim()).filter(Boolean);
          const priceLine = lines.find((l) => /^\d+[.,]\d{2}\s*kr\b|^\d+\s*kr\b/i.test(l)) || '';
          const dealLine = lines.find((l) => dealLineRe.test(l)) || '';
          const pantLine = lines.find((l) => /^(?:\+\s*)?pant\b/i.test(l)) || '';
          const nameLine = lines.find((l) =>
            l !== priceLine && l !== dealLine && l !== pantLine &&
            !/^(18\s*årsgräns|kyld|\+|nyhet|spara)$/i.test(l) &&
            !/^\d+[.,]\d{2}\s*kr$/i.test(l) && l.length >= 3
          ) || '';
          if (!nameLine) continue;
          const key = norm(nameLine);
          if (seenNames.has(key)) continue;
          seenNames.add(key);
          products.push({
            name: nameLine.slice(0, 90),
            price: priceLine.match(/\d+[.,]\d{2}\s*kr|\d+\s*kr/i)?.[0] || priceLine,
            deal: dealLine.slice(0, 60),
            pant: pantLine.slice(0, 30),
            url: location.href,
            raw: raw.slice(0, 260),
          });
        }
      };

      const scrollAndScrape = async (steps = 4) => {
        window.scrollTo(0, 0);
        await sleep(150);
        scrapeVisibleCards();
        for (let step = 0; step < steps; step += 1) {
          window.scrollBy(0, 850);
          await sleep(350);
          scrapeVisibleCards();
        }
        window.scrollTo(0, 0);
      };

      if (isDiscover) {
        await clearPreviousSearch();
        // Click "Deals" in left category sidebar
        const dealsItem = Array.from(document.querySelectorAll('a, button, li')).find((el) => {
          const t = norm(el.innerText);
          return t === 'deals' || t === 'pro-deals!';
        });
        if (dealsItem) {
          dealsItem.click();
          await sleep(1600);
        }
        await scrollAndScrape(4);
      } else if (termsToRun.length) {
        for (let i = 0; i < termsToRun.length; i += 1) {
          const term = termsToRun[i];
          await clearPreviousSearch();
          const searchInput = document.querySelector(
            'input[placeholder*="Sök efter produkter"], input[placeholder*="Sök"], input[type="search"]'
          );
          if (searchInput) {
            searchInput.focus();
            const setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, 'value')?.set;
            if (setter) setter.call(searchInput, term);
            else searchInput.value = term;
            searchInput.dispatchEvent(new Event('input', { bubbles: true }));
            searchInput.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', keyCode: 13, bubbles: true }));
            searchInput.dispatchEvent(new KeyboardEvent('keyup', { key: 'Enter', code: 'Enter', keyCode: 13, bubbles: true }));
            await sleep(i === 0 ? 2000 : 1800);
          }
          await scrollAndScrape(termsToRun.length > 1 ? 3 : 4);
        }
      } else {
        await scrollAndScrape(4);
      }

      const bodyText = String(document.body.innerText || '');
      const cartTotal = bodyText.match(/totalt[^\d]{0,40}(\d+[\s,.]\d{2}\s*kr)/i)?.[1]?.trim() || '';
      const cartHint = bodyText.match(/\d+[.,]\d{2}\s*kr\s+till\s+för\s+att\s+få\s+fri\s+leverans/i)?.[0]?.trim() || '';
      return { url: location.href, products, cart: { total: cartTotal, hint: cartHint } };
    },
  });

  const scraped = injected?.[0]?.result || { products: [], cart: {} };
  const ranked = rankMarketProducts(scraped.products || [], parsed.terms, limit, {
    excludes: parsed.excludes,
    tasteLikes: parsed.likes,
    discoverMode: parsed.mode === 'discover',
    beerOnly35: parsed.beerOnly35,
  }).map((item) => ({
    ...item,
    isMarket: true,
    slab: extractDiscountSlab(item.deal, '', item.price),
  }));

  return {
    vertical: 'market',
    mode: parsed.mode,
    label: parsed.label,
    tab_url: scraped.url || tab.url,
    total_scanned: (scraped.products || []).length,
    cart: scraped.cart || {},
    deals: ranked,
  };
}

async function addMarketProductToCart(productName, quantity = 1) {
  const qty = clampQuantity(quantity, 1, 12);
  // Keep focus=false so Brave does not close the extension popup during multi-item adds.
  const tab = await ensureFoodoraMarketTab(false);
  const res = await chrome.scripting.executeScript({
    target: { tabId: tab.id },
    args: [String(productName || ''), qty],
    func: async (targetName, targetQty) => {
      const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
      const norm = (s) => String(s || '').toLowerCase().replace(/\s+/g, ' ').trim();
      const FORBIDDEN_PAY = /\b(betala|slutför|fortsätt\s+till\s+kassan|till\s+kassan|verifiera\s+din\s+ålder|place\s+order|swish|klarna|bankid)\b/i;
      const REMOVE_BTN = /(?:^|[^\p{L}\p{N}])(ta\s+bort|radera|minska|minus|delete|remove|decrease|trash)(?=$|[^\p{L}\p{N}])|^[−-]$/iu;
      const ADD_BTN = /(?:^|[^\p{L}\p{N}])(lägg\s+till|öka|add|increase|plus)(?=$|[^\p{L}\p{N}])|^\+$/iu;
      const CART_SIDEBAR_RE = /din varukorg|delsumma|fortsätt till kassan|din beställning från/i;
      const needle = norm(targetName);
      if (!needle) return { ok: false, error: 'Missing product name' };

      const readCartSummary = () => {
        const bodyText = String(document.body.innerText || '');
        const total = bodyText.match(/totalt[^\d]{0,40}(\d+[\s,.]\d{2}\s*kr)/i)?.[1]?.trim() || '';
        const hint = bodyText.match(/\d+[.,]\d{2}\s*kr\s+till\s+för\s+att\s+få\s+fri\s+leverans/i)?.[0]?.trim() || '';
        return { total, hint };
      };

      const findCardAddButton = () => {
        const candidates = Array.from(document.querySelectorAll(
          '[data-testid*="product-card"], [class*="product-card"], [class*="groceries-product"], article, li'
        )).filter((card) => {
          if (card.closest('[class*="cart"], [data-testid*="cart"], aside')) return false;
          const raw = norm(card.innerText || '');
          return raw.length >= 4 && raw.length <= 350 && raw.includes(needle) && !CART_SIDEBAR_RE.test(raw);
        });
        // Pick the tightest/innermost matching card so an outer section <li>/<article> can never hijack clicks.
        candidates.sort((a, b) => (a.innerText || '').length - (b.innerText || '').length);
        for (const card of candidates) {
          const btns = Array.from(card.querySelectorAll('button')).filter((b) => {
            if (b.disabled) return false;
            const t = norm(b.innerText || b.getAttribute('aria-label') || b.getAttribute('title') || '');
            if (FORBIDDEN_PAY.test(t) || REMOVE_BTN.test(t)) return false;
            return t === '+' || ADD_BTN.test(t) || Boolean(b.querySelector('svg'));
          });
          if (!btns.length) continue;
          // Prefer explicit "+" / "Lägg till" / "Öka" label; otherwise pick the rightmost button in the [trash | N | +] stepper.
          const explicit = btns.find((b) => {
            const t = norm(b.innerText || b.getAttribute('aria-label') || b.getAttribute('title') || '');
            return t === '+' || ADD_BTN.test(t);
          });
          return explicit || btns[btns.length - 1];
        }
        return null;
      };

      const clickMultiple = async () => {
        let added = 0;
        for (let step = 0; step < targetQty; step += 1) {
          const btn = findCardAddButton();
          if (!btn) break;
          btn.scrollIntoView({ behavior: 'instant', block: 'center' });
          btn.click();
          added += 1;
          await sleep(step + 1 < targetQty ? 320 : 250);
        }
        return added;
      };

      let added = await clickMultiple();

      // Fallback only if card is not on screen (e.g. from the other pass of öl+lager or virtualized row).
      if (added === 0) {
        const searchInput = document.querySelector(
          'input[placeholder*="Sök efter produkter"], input[placeholder*="Sök"], input[type="search"]'
        );
        if (searchInput) {
          searchInput.focus();
          const setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, 'value')?.set;
          if (setter) setter.call(searchInput, targetName);
          else searchInput.value = targetName;
          searchInput.dispatchEvent(new Event('input', { bubbles: true }));
          searchInput.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', keyCode: 13, bubbles: true }));
          searchInput.dispatchEvent(new KeyboardEvent('keyup', { key: 'Enter', code: 'Enter', keyCode: 13, bubbles: true }));
          await sleep(1600);
          added = await clickMultiple();
        }
      }

      if (added > 0) {
        return { ok: true, added: targetName, quantity: added, cart: readCartSummary() };
      }
      return { ok: false, error: 'Could not locate + button for item on Foodora Market.', cart: readCartSummary() };
    },
  });
  return res?.[0]?.result || { ok: false, error: 'No response from market page' };
}

async function focusMarketCheckout() {
  const tab = await ensureFoodoraMarketTab(true);
  const res = await chrome.scripting.executeScript({
    target: { tabId: tab.id },
    args: [SAFE_CHECKOUT_ENTRY_REGEX.source, FORBIDDEN_PAYMENT_REGEX.source],
    func: async (safeSource, forbiddenSource) => {
      const safeRe = new RegExp(safeSource, 'i');
      const forbiddenRe = new RegExp(forbiddenSource, 'i');
      const buttons = Array.from(document.querySelectorAll('button, a'));
      const cta = buttons.find((el) => {
        const label = String(el.innerText || el.getAttribute('aria-label') || '').replace(/\s+/g, ' ').trim();
        if (!label || forbiddenRe.test(label)) return false;
        return safeRe.test(label);
      });
      if (cta && !cta.disabled) {
        cta.scrollIntoView({ behavior: 'instant', block: 'center' });
        cta.click();
        return {
          ok: true,
          action: String(cta.innerText || cta.getAttribute('aria-label') || 'Checkout').replace(/\s+/g, ' ').trim(),
        };
      }
      window.scrollTo(0, 0);
      return { ok: true, action: 'Focused Foodora Market cart for review' };
    },
  });
  return res?.[0]?.result || { ok: true, action: 'Focused Foodora Market tab' };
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
  if (msg?.type === 'test_deals' || msg?.type === 'search_food') {
    const query = typeof msg?.query === 'string' ? msg.query : '';
    const mode = msg?.mode || (query ? undefined : 'discover');
    const vertical = msg?.vertical === 'market' ? 'market' : 'restaurants';
    const runner = vertical === 'market'
      ? runFoodoraMarketSearch({ query, mode, limit: 15, profile: msg?.profile })
      : runFoodoraSearchDeals({ query, mode, limit: 6, profile: msg?.profile });
    runner
      .then((res) => sendResponse({ ok: true, result: res }))
      .catch((err) => sendResponse({ ok: false, error: err?.message || String(err) }));
    return true;
  }
  if (msg?.type === 'add_market_product') {
    addMarketProductToCart(msg?.name || '', msg?.quantity ?? 1)
      .then((res) => sendResponse(res))
      .catch((err) => sendResponse({ ok: false, error: err?.message || String(err) }));
    return true;
  }
  if (msg?.type === 'focus_market_checkout') {
    focusMarketCheckout()
      .then((res) => sendResponse(res))
      .catch((err) => sendResponse({ ok: false, error: err?.message || String(err) }));
    return true;
  }
  if (msg?.type === 'open_restaurant') {
    const targetUrl = String(msg?.url || '').trim();
    if (!/^https:\/\/(www\.)?foodora\.se\//i.test(targetUrl)) {
      sendResponse({ ok: false, error: 'Only foodora.se restaurant URLs are allowed.' });
      return false;
    }
    ensureFoodoraTab(targetUrl, true)
      .then(() => sendResponse({ ok: true }))
      .catch((err) => sendResponse({ ok: false, error: err?.message || String(err) }));
    return true;
  }
  return false;
});

ensureAlarmAndPoll();
