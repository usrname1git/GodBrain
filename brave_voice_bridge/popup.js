const PROVIDER_META = {
  doordash:  { name: 'DoorDash',   verticals: ['restaurants', 'market'], marketLabel: 'DashMart / Grocery', domain: 'doordash.com' },
  ubereats:  { name: 'Uber Eats',  verticals: ['restaurants', 'market'], marketLabel: 'Grocery / Market',   domain: 'ubereats.com' },
  grubhub:   { name: 'Grubhub',    verticals: ['restaurants'],           marketLabel: 'Grocery (N/A)',      domain: 'grubhub.com' },
  instacart: { name: 'Instacart',  verticals: ['market'],                marketLabel: 'Instacart Grocery',  domain: 'instacart.com' },
  foodora:   { name: 'Foodora SE', verticals: ['restaurants', 'market'], marketLabel: 'Foodora Market',     domain: 'foodora.se' },
};

const DEFAULT_LIKES = [
  'burgare', 'burger', 'hamburgare', 'smash', 'pizza', 'pizzeria', 'kebab',
  'taco', 'tacos', 'nacho', 'nachos', 'mexikansk', 'burrito', 'thai', 'pad thai', 'asiatisk', 'wok', 'nudlar',
];
const DEFAULT_EXCLUDES = [
  'sallad', 'salad', 'salladsbar', 'greens', 'poke', 'poké', 'pokebowl',
  'healthy bowl', 'hälsosam', 'smoothie', 'juicebar', 'rawfood', 'presentkort', 'gift card',
];
const DEFAULT_MARKET_LIKES = [
  'öl', 'folköl', 'norrlands', 'heineken', 'nässpray', 'doritos',
  'chips', 'taco', 'felix', 'paj', 'mexikansk', 'billys', 'ben & jerry', 'gorbys',
];
const DEFAULT_MARKET_EXCLUDES = [
  'sallad', 'salad', 'lättöl', 'alkoholfri', '0.0%', '0,0%', '0.5%', '0,5%',
  '2.25%', '2,25%', '2.8%', '2,8%', '3.2%', '3,2%', 'presentkort', 'gift card',
];

function parseCsvList(text) {
  return String(text || '')
    .split(/[\n,]+/)
    .map((s) => s.trim().toLowerCase())
    .filter(Boolean);
}

document.addEventListener('DOMContentLoaded', () => {
  const bridgeState = document.getElementById('bridge-state');
  const tabLabel = document.getElementById('tab-label');
  const tabState = document.getElementById('tab-state');
  const tokenInput = document.getElementById('token-input');
  const tokenDetails = document.getElementById('token-details');
  const saveBtn = document.getElementById('save-btn');
  const searchForm = document.getElementById('search-form');
  const queryInput = document.getElementById('query-input');
  const findBtn = document.getElementById('find-btn');
  const resultsLabel = document.getElementById('results-label');
  const resultsMode = document.getElementById('results-mode');
  const scanBar = document.getElementById('scan-bar');
  const resultsEl = document.getElementById('results');
  const themeBtn = document.getElementById('theme-btn');
  const footVer = document.getElementById('foot-ver');
  const likesInput = document.getElementById('likes-input');
  const excludesInput = document.getElementById('excludes-input');
  const saveTasteBtn = document.getElementById('save-taste-btn');
  const resetTasteBtn = document.getElementById('reset-taste-btn');
  const modeRestBtn = document.getElementById('mode-restaurants');
  const modeMarketBtn = document.getElementById('mode-market');
  const chipsRest = document.getElementById('chips-restaurants');
  const chipsMarketUs = document.getElementById('chips-market-us');
  const chipsMarket = document.getElementById('chips-market');
  const marketCartBar = document.getElementById('market-cart-bar');
  const cartTotalText = document.getElementById('cart-total-text');
  const cartHintText = document.getElementById('cart-hint-text');
  const checkoutBtn = document.getElementById('checkout-btn');
  const providerBtns = Array.from(document.querySelectorAll('.prov-btn[data-provider]'));

  let provider = 'doordash';
  let vertical = 'restaurants';
  let restaurantProfile = { likes: [...DEFAULT_LIKES], excludes: [...DEFAULT_EXCLUDES] };
  let marketProfile = { likes: [...DEFAULT_MARKET_LIKES], excludes: [...DEFAULT_MARKET_EXCLUDES] };
  let savedResults = {};
  let sessionCartCounts = {};

  function provMeta(id = provider) {
    return PROVIDER_META[id] || PROVIDER_META.doordash;
  }

  function cacheKey(provId, vert) {
    return `${provId}:${vert}`;
  }

  function activeProfile() {
    return vertical === 'market' ? marketProfile : restaurantProfile;
  }

  function syncProfileInputs() {
    const p = activeProfile();
    likesInput.value = p.likes.join(', ');
    excludesInput.value = p.excludes.join(', ');
  }

  function updateCartBar(cartInfo) {
    const total = cartInfo?.total || '';
    const hint = cartInfo?.hint || '';
    const sessionItems = Object.values(sessionCartCounts).reduce((a, b) => a + b, 0);
    if (total) {
      cartTotalText.textContent = sessionItems > 0
        ? `CART · ${total} (+${sessionItems} ADDED)`
        : `CART · ${total}`;
    } else if (sessionItems > 0) {
      cartTotalText.textContent = `CART · +${sessionItems} ITEM${sessionItems === 1 ? '' : 'S'} ADDED`;
    } else {
      cartTotalText.textContent = 'CART · READY (KEEP ADDING)';
    }
    cartHintText.textContent = hint || 'Stays open while adding · Cart-only (never pays)';
  }

  function persistVerticalResults(provId, targetVertical, payload) {
    savedResults[cacheKey(provId, targetVertical)] = payload;
    chrome.storage.local.set({ food_god_saved_results_v2: savedResults });
  }

  function restoreVerticalResults(provId, targetVertical) {
    const snap = savedResults[cacheKey(provId, targetVertical)];
    if (snap && Array.isArray(snap.deals)) {
      if (snap.query) queryInput.value = snap.query;
      if (targetVertical === 'market') {
        sessionCartCounts = { ...(snap.addedCounts || {}) };
        updateCartBar(snap.cart || {});
      }
      renderDeals(snap.deals, snap.scanned || 0, snap.label || snap.query || 'deals', snap.mode || 'search', targetVertical);
      return true;
    }
    resultsEl.replaceChildren();
    const empty = document.createElement('div');
    empty.className = 'results-empty';
    const pname = provMeta(provId).name.toUpperCase();
    empty.textContent = targetVertical === 'market'
      ? `${pname} · PICK A CHIP OR TYPE AN ITEM TO SCAN`
      : `${pname} · PICK A CHIP OR TYPE A CRAVING TO SCAN`;
    resultsEl.appendChild(empty);
    if (targetVertical === 'market') updateCartBar({});
    return false;
  }

  function setProvider(nextProv, nextVert = null) {
    provider = PROVIDER_META[nextProv] ? nextProv : 'doordash';
    const meta = provMeta(provider);
    for (const btn of providerBtns) {
      const on = btn.dataset.provider === provider;
      btn.classList.toggle('active', on);
      btn.setAttribute('aria-checked', String(on));
    }
    modeMarketBtn.textContent = meta.marketLabel;
    modeRestBtn.disabled = !meta.verticals.includes('restaurants');
    modeMarketBtn.disabled = !meta.verticals.includes('market');
    if (tabLabel) tabLabel.textContent = `${meta.name} Tab`;
    chrome.storage.local.set({ food_god_provider: provider });

    const desiredVert = nextVert || vertical;
    const validVert = meta.verticals.includes(desiredVert) ? desiredVert : meta.verticals[0];
    setVertical(validVert);
    refresh();
  }

  function setVertical(next) {
    const meta = provMeta(provider);
    let resolved = next === 'market' ? 'market' : 'restaurants';
    if (!meta.verticals.includes(resolved)) resolved = meta.verticals[0];
    vertical = resolved;
    const isMarket = vertical === 'market';
    const isFoodora = provider === 'foodora';
    modeRestBtn.classList.toggle('active', !isMarket);
    modeMarketBtn.classList.toggle('active', isMarket);
    modeRestBtn.setAttribute('aria-selected', String(!isMarket));
    modeMarketBtn.setAttribute('aria-selected', String(isMarket));
    chipsRest.hidden = isMarket;
    chipsMarket.hidden = !(isMarket && isFoodora);
    if (chipsMarketUs) chipsMarketUs.hidden = !(isMarket && !isFoodora);
    marketCartBar.hidden = !isMarket;
    queryInput.placeholder = isMarket
      ? (isFoodora ? 'öl, nässpray, doritos, felix paj, or deals...' : 'beer, chips, frozen pizza, energy drink, or deals...')
      : 'burgers, thai, pizza, or not sure, any good deals?';
    syncProfileInputs();
    chrome.storage.local.set({ food_god_vertical: vertical });
    if (!restoreVerticalResults(provider, vertical)) {
      resultsLabel.textContent = isMarket
        ? `${meta.name.toUpperCase()} · GROCERY READY`
        : `${meta.name.toUpperCase()} · NO SALAD READY`;
      resultsMode.textContent = isMarket ? 'MARKET' : 'TOP DEALS';
    }
  }

  function applyTheme(theme) {
    const t = theme === 'old-glory' ? 'old-glory' : 'classified';
    document.body.dataset.theme = t;
    themeBtn.textContent = t === 'classified' ? 'DARPA' : 'OLD GLORY';
    footVer.textContent = t === 'classified'
      ? 'v2.0.0 · CLASSIFIED · DARPA-TMP-17A'
      : 'v2.0.0 · OLD GLORY · OPERATION NO SALAD';
  }

  chrome.storage.local.get([
    'voice_bridge_token', 'food_god_theme', 'food_god_provider', 'food_god_vertical',
    'food_god_taste_profile', 'food_god_market_profile',
    'food_god_saved_results_v2',
    'food_god_last_results_restaurants', 'food_god_last_results_market',
  ], (stored) => {
    if (stored?.voice_bridge_token) {
      tokenInput.value = stored.voice_bridge_token;
    }
    applyTheme(stored?.food_god_theme || 'classified');
    if (stored?.food_god_taste_profile?.likes && stored?.food_god_taste_profile?.excludes) {
      restaurantProfile = stored.food_god_taste_profile;
    }
    if (stored?.food_god_market_profile?.likes && stored?.food_god_market_profile?.excludes) {
      marketProfile = stored.food_god_market_profile;
    }
    if (stored?.food_god_saved_results_v2 && typeof stored.food_god_saved_results_v2 === 'object') {
      savedResults = stored.food_god_saved_results_v2;
    } else {
      if (stored?.food_god_last_results_restaurants) savedResults['foodora:restaurants'] = stored.food_god_last_results_restaurants;
      if (stored?.food_god_last_results_market) savedResults['foodora:market'] = stored.food_god_last_results_market;
    }

    const savedProv = stored?.food_god_provider;
    const savedVert = stored?.food_god_vertical || 'restaurants';
    chrome.runtime.sendMessage({ type: 'get_status' }, (st) => {
      const autoProv = st?.activeProvider;
      const initialProv = autoProv && PROVIDER_META[autoProv] ? autoProv : (savedProv && PROVIDER_META[savedProv] ? savedProv : 'doordash');
      setProvider(initialProv, savedVert);
    });
  });

  for (const btn of providerBtns) {
    btn.addEventListener('click', () => setProvider(btn.dataset.provider));
  }
  modeRestBtn.addEventListener('click', () => setVertical('restaurants'));
  modeMarketBtn.addEventListener('click', () => setVertical('market'));

  themeBtn.addEventListener('click', () => {
    const next = document.body.dataset.theme === 'classified' ? 'old-glory' : 'classified';
    applyTheme(next);
    chrome.storage.local.set({ food_god_theme: next });
  });

  saveTasteBtn.addEventListener('click', () => {
    const updated = {
      likes: parseCsvList(likesInput.value),
      excludes: parseCsvList(excludesInput.value),
    };
    if (vertical === 'market') {
      marketProfile = updated;
      chrome.storage.local.set({ food_god_market_profile: marketProfile }, () => {
        resultsLabel.textContent = `MARKET DB SAVED (${updated.likes.length} ITEMS · ${updated.excludes.length} BANNED)`;
      });
    } else {
      restaurantProfile = updated;
      chrome.storage.local.set({ food_god_taste_profile: restaurantProfile }, () => {
        resultsLabel.textContent = `TASTE DB SAVED (${updated.likes.length} LIKES · ${updated.excludes.length} BANNED)`;
      });
    }
  });

  resetTasteBtn.addEventListener('click', () => {
    if (vertical === 'market') {
      marketProfile = { likes: [...DEFAULT_MARKET_LIKES], excludes: [...DEFAULT_MARKET_EXCLUDES] };
      chrome.storage.local.set({ food_god_market_profile: marketProfile }, () => {
        syncProfileInputs();
        resultsLabel.textContent = 'MARKET DB RESET (3.5% BEER + NO SALAD)';
      });
    } else {
      restaurantProfile = { likes: [...DEFAULT_LIKES], excludes: [...DEFAULT_EXCLUDES] };
      chrome.storage.local.set({ food_god_taste_profile: restaurantProfile }, () => {
        syncProfileInputs();
        resultsLabel.textContent = 'TASTE DB RESET TO OPERATION NO SALAD DEFAULTS';
      });
    }
  });

  function refresh() {
    chrome.runtime.sendMessage({ type: 'get_status', provider }, (st) => {
      if (!st) return;
      if (st.connected) {
        bridgeState.textContent = '● Connected';
        bridgeState.className = 'ok';
      } else if (st.standalone || !st.lastError) {
        bridgeState.textContent = 'Standalone (Popup)';
        bridgeState.className = 'muted';
      } else {
        bridgeState.textContent = st.lastError || 'Offline';
        bridgeState.className = 'err';
      }
      tabState.textContent = st.tabUrl ? 'Monitoring · Active' : 'Not open';
      tabState.title = st.tabUrl || '';
    });
  }

  function renderDeals(deals, scanned, label, mode, resVertical) {
    resultsEl.replaceChildren();
    const isMarket = resVertical === 'market';
    resultsMode.textContent = mode === 'discover'
      ? (isMarket ? 'MARKET DEALS' : 'TOP DEALS')
      : String(label || 'SEARCH').toUpperCase().slice(0, 18);
    if (!deals || !deals.length) {
      resultsLabel.textContent = `RESULTS (0 / ${scanned || 0} SCANNED) — NO MATCHES`;
      const empty = document.createElement('div');
      empty.className = 'results-empty';
      empty.textContent = 'NO MATCHING RESULTS · TRY ANOTHER SEARCH OR CHIP';
      resultsEl.appendChild(empty);
      return;
    }
    resultsLabel.textContent = isMarket
      ? `MARKET (${deals.length} OF ${scanned || deals.length} · MULTI-ADD READY)`
      : `RESULTS (${deals.length} OF ${scanned || deals.length} · NO SALAD)`;
    for (const d of deals) {
      const card = document.createElement(isMarket || d.isMarket ? 'div' : 'button');
      if (!(isMarket || d.isMarket)) card.type = 'button';
      card.className = (isMarket || d.isMarket) ? 'deal-card market-card' : 'deal-card';

      const slabInfo = d.slab || { main: d.deal ? 'DEAL' : 'MENU', sub: 'OPEN', hot: Boolean(d.deal) };
      const slab = document.createElement('div');
      slab.className = slabInfo.hot ? 'deal-slab hot' : 'deal-slab';
      const slabMain = document.createElement('div');
      slabMain.className = 'deal-slab-main';
      slabMain.textContent = slabInfo.main;
      const slabSub = document.createElement('div');
      slabSub.className = 'deal-slab-sub';
      slabSub.textContent = slabInfo.sub;
      slab.append(slabMain, slabSub);

      const body = document.createElement('div');
      body.className = 'deal-body';

      const top = document.createElement('div');
      top.className = 'deal-top';
      const name = document.createElement('span');
      name.className = 'deal-name';
      name.textContent = d.name || 'Item';
      name.title = d.name || '';
      top.appendChild(name);
      const rightTag = d.price || d.fee || '';
      if (rightTag) {
        const fee = document.createElement('span');
        fee.className = 'deal-fee';
        fee.textContent = rightTag;
        top.appendChild(fee);
      }

      const meta = document.createElement('div');
      meta.className = 'deal-meta';
      if (d.rating) {
        const st = document.createElement('span');
        st.className = 'deal-stars';
        st.textContent = `${d.rating} ★`;
        meta.appendChild(st);
      }
      const rest = [];
      if (d.eta) rest.push(d.eta);
      if (d.deal) rest.push(d.deal);
      if (d.pant) rest.push(d.pant);
      if (rest.length) {
        meta.appendChild(document.createTextNode((d.rating ? ' · ' : '') + rest.join(' · ')));
      } else if (!d.rating && !(isMarket || d.isMarket)) {
        meta.textContent = 'Click to open restaurant on foodora.se';
      }

      body.append(top);
      if (meta.childNodes.length) body.append(meta);

      if (isMarket || d.isMarket) {
        const controls = document.createElement('div');
        controls.className = 'market-controls';

        let qty = 1;
        const stepper = document.createElement('div');
        stepper.className = 'qty-stepper';

        const minusBtn = document.createElement('button');
        minusBtn.type = 'button';
        minusBtn.className = 'qty-btn';
        minusBtn.textContent = '−';
        minusBtn.setAttribute('aria-label', 'Decrease quantity');

        const qtyVal = document.createElement('span');
        qtyVal.className = 'qty-val';
        qtyVal.textContent = String(qty);

        const plusBtn = document.createElement('button');
        plusBtn.type = 'button';
        plusBtn.className = 'qty-btn';
        plusBtn.textContent = '+';
        plusBtn.setAttribute('aria-label', 'Increase quantity');

        minusBtn.addEventListener('click', () => {
          qty = Math.max(1, qty - 1);
          qtyVal.textContent = String(qty);
        });
        plusBtn.addEventListener('click', () => {
          qty = Math.min(12, qty + 1);
          qtyVal.textContent = String(qty);
        });
        stepper.append(minusBtn, qtyVal, plusBtn);

        const addBtn = document.createElement('button');
        addBtn.type = 'button';
        addBtn.className = 'add-cart-btn';
        addBtn.textContent = '+ ADD';

        const addedPill = document.createElement('span');
        addedPill.className = 'added-pill';
        const existingCount = sessionCartCounts[d.name] || 0;
        if (existingCount > 0) addedPill.textContent = `✓ ${existingCount}x added`;

        addBtn.addEventListener('click', () => {
          const reqQty = qty;
          addBtn.disabled = true;
          addBtn.textContent = `ADDING ${reqQty}x...`;
          resultsLabel.textContent = `ADDING ${reqQty}x "${String(d.name || '').toUpperCase().slice(0, 22)}"...`;
          chrome.runtime.sendMessage(
            { type: 'add_market_product', provider, name: d.name, quantity: reqQty },
            (resp) => {
              addBtn.disabled = false;
              addBtn.textContent = '+ ADD';
              if (resp?.ok) {
                const actualAdded = Number(resp.quantity) || reqQty;
                sessionCartCounts[d.name] = (sessionCartCounts[d.name] || 0) + actualAdded;
                addedPill.textContent = `✓ ${sessionCartCounts[d.name]}x added`;
                updateCartBar(resp.cart || {});
                const prevSnap = savedResults[cacheKey(provider, 'market')];
                if (prevSnap) {
                  persistVerticalResults(provider, 'market', {
                    ...prevSnap,
                    cart: resp.cart || prevSnap.cart || {},
                    addedCounts: { ...sessionCartCounts },
                  });
                }
                resultsLabel.textContent = `ADDED ${actualAdded}x ${String(d.name || '').slice(0, 24)} · KEEP ADDING`;
              } else {
                resultsLabel.textContent = resp?.error || 'Could not click + button';
              }
            }
          );
        });

        controls.append(stepper, addBtn, addedPill);
        body.append(controls);
        card.append(slab, body);
      } else {
        card.append(slab, body);
        card.addEventListener('click', () => {
          if (!d.url) return;
          resultsLabel.textContent = `OPENING ${String(d.name || '').toUpperCase().slice(0, 28)}...`;
          chrome.runtime.sendMessage({ type: 'open_restaurant', url: d.url }, (resp) => {
            if (!resp || !resp.ok) {
              resultsLabel.textContent = `OPEN FAILED: ${resp?.error || 'no response'}`;
            }
          });
        });
      }
      resultsEl.appendChild(card);
    }
  }

  function renderSkeletons(count = 4) {
    resultsEl.replaceChildren();
    for (let i = 0; i < count; i++) {
      const sk = document.createElement('div');
      sk.className = 'skeleton-card';
      const slab = document.createElement('div');
      slab.className = 'skeleton-slab';
      const body = document.createElement('div');
      body.className = 'skeleton-body';
      const l1 = document.createElement('div');
      l1.className = 'skeleton-line';
      const l2 = document.createElement('div');
      l2.className = 'skeleton-line short';
      body.append(l1, l2);
      sk.append(slab, body);
      resultsEl.appendChild(sk);
    }
  }

  function setScanning(active) {
    findBtn.disabled = active;
    findBtn.textContent = active ? 'Scan...' : 'Find';
    if (scanBar) scanBar.classList.toggle('active', active);
    resultsEl.classList.toggle('scanning', active);
  }

  function runSearch(queryText) {
    const q = String(queryText || '').trim();
    const targetProvider = provider;
    const meta = provMeta(targetProvider);
    const targetVertical = vertical;
    const isMarket = targetVertical === 'market';
    const hadRealCards = Boolean(resultsEl.querySelector('.deal-card'));
    const pUp = meta.name.toUpperCase();
    resultsLabel.textContent = isMarket
      ? (q ? `SCANNING ${pUp} FOR "${q.toUpperCase().slice(0, 18)}"...` : `SCANNING ${pUp} DEALS...`)
      : (q ? `SCANNING ${pUp} FOR "${q.toUpperCase().slice(0, 18)}"...` : `SCANNING ${pUp} TOP DEALS...`);
    if (!hadRealCards) {
      renderSkeletons(4);
    }
    setScanning(true);
    chrome.runtime.sendMessage(
      { type: 'search_food', provider: targetProvider, vertical: targetVertical, query: q, profile: activeProfile() },
      (resp) => {
        setScanning(false);
        if (!resp || !resp.ok) {
          resultsLabel.textContent = `ERROR: ${resp?.error || `open ${meta.domain} first`}`;
          if (!hadRealCards) {
            resultsEl.replaceChildren();
            const empty = document.createElement('div');
            empty.className = 'results-empty';
            empty.textContent = resp?.error || `OPEN ${meta.domain.toUpperCase()} TO START SCANNING`;
            resultsEl.appendChild(empty);
          }
          return;
        }
        const res = resp.result || {};
        const resProvider = res.provider || targetProvider;
        const resVertical = res.vertical || targetVertical;
        const snap = {
          deals: res.deals || [],
          scanned: res.total_scanned || 0,
          label: res.label || q || 'deals',
          mode: res.mode || 'search',
          query: q,
          cart: res.cart || {},
          addedCounts: resVertical === 'market' ? { ...sessionCartCounts } : {},
        };
        persistVerticalResults(resProvider, resVertical, snap);
        if (resProvider === provider) {
          if (resVertical === 'market') updateCartBar(snap.cart);
          renderDeals(snap.deals, snap.scanned, snap.label, snap.mode, resVertical);
        }
        refresh();
      }
    );
  }

  checkoutBtn.addEventListener('click', () => {
    checkoutBtn.disabled = true;
    const pUp = provMeta(provider).name.toUpperCase();
    resultsLabel.textContent = `OPENING ${pUp} CART FOR REVIEW & PAYMENT...`;
    chrome.runtime.sendMessage({ type: 'focus_market_checkout', provider }, (resp) => {
      checkoutBtn.disabled = false;
      if (!resp || !resp.ok) {
        resultsLabel.textContent = `CHECKOUT OPEN FAILED: ${resp?.error || 'no response'}`;
      } else {
        resultsLabel.textContent = `READY IN BRAVE: ${String(resp.action || 'CART').toUpperCase()}`;
      }
    });
  });

  searchForm.addEventListener('submit', (event) => {
    event.preventDefault();
    runSearch(queryInput.value);
  });

  for (const chip of document.querySelectorAll('.chip[data-query]')) {
    chip.addEventListener('click', () => {
      queryInput.value = chip.dataset.query || '';
      runSearch(queryInput.value);
    });
  }

  saveBtn.addEventListener('click', () => {
    const token = tokenInput.value.trim();
    chrome.storage.local.set({ voice_bridge_token: token }, () => {
      chrome.runtime.sendMessage({ type: 'reconnect' }, () => {
        setTimeout(refresh, 400);
      });
    });
  });

  refresh();
  queryInput.focus();
});
