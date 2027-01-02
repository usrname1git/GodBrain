/**
 * Pure multi-provider delivery matching, ranking, and payment-safety logic.
 * Supports DoorDash, Uber Eats, Grubhub, Instacart (US) and Foodora.se (SE).
 * Shared by background.js (MV3 service worker) and offline Node unit tests.
 */

export const PROVIDERS = {
  doordash: {
    id: 'doordash',
    name: 'DoorDash',
    shortName: 'DoorDash',
    region: 'US',
    currency: 'USD',
    hostPatterns: ['https://www.doordash.com/*', 'https://doordash.com/*'],
    originRegex: /^https:\/\/(www\.)?doordash\.com\//i,
    rootUrl: 'https://www.doordash.com/home',
    marketRootUrl: 'https://www.doordash.com/convenience/',
    verticals: ['restaurants', 'market'],
    marketLabel: 'DashMart / Grocery',
    storeLinkSelector: 'a[href*="/store/"]',
  },
  ubereats: {
    id: 'ubereats',
    name: 'Uber Eats',
    shortName: 'Uber Eats',
    region: 'US',
    currency: 'USD',
    hostPatterns: ['https://www.ubereats.com/*', 'https://ubereats.com/*'],
    originRegex: /^https:\/\/(www\.)?ubereats\.com\//i,
    rootUrl: 'https://www.ubereats.com/feed',
    marketRootUrl: 'https://www.ubereats.com/category/grocery',
    verticals: ['restaurants', 'market'],
    marketLabel: 'Grocery / Market',
    storeLinkSelector: 'a[href*="/store/"]',
  },
  grubhub: {
    id: 'grubhub',
    name: 'Grubhub',
    shortName: 'Grubhub',
    region: 'US',
    currency: 'USD',
    hostPatterns: ['https://www.grubhub.com/*', 'https://grubhub.com/*'],
    originRegex: /^https:\/\/(www\.)?grubhub\.com\//i,
    rootUrl: 'https://www.grubhub.com/',
    marketRootUrl: 'https://www.grubhub.com/',
    verticals: ['restaurants'],
    marketLabel: 'Grocery',
    storeLinkSelector: 'a[href*="/restaurant/"], a[href*="/menu/"]',
  },
  instacart: {
    id: 'instacart',
    name: 'Instacart',
    shortName: 'Instacart',
    region: 'US',
    currency: 'USD',
    hostPatterns: ['https://www.instacart.com/*', 'https://instacart.com/*'],
    originRegex: /^https:\/\/(www\.)?instacart\.com\//i,
    rootUrl: 'https://www.instacart.com/store/',
    marketRootUrl: 'https://www.instacart.com/store/',
    verticals: ['market'],
    marketLabel: 'Instacart Grocery',
    storeLinkSelector: 'a[href*="/store/"]',
  },
  foodora: {
    id: 'foodora',
    name: 'Foodora SE',
    shortName: 'Foodora',
    region: 'SE',
    currency: 'SEK',
    hostPatterns: ['https://www.foodora.se/*', 'https://foodora.se/*'],
    originRegex: /^https:\/\/(www\.)?foodora\.se\//i,
    rootUrl: 'https://www.foodora.se/?expedition=delivery',
    marketRootUrl: 'https://www.foodora.se/?vertical=shop&expedition=delivery',
    verticals: ['restaurants', 'market'],
    marketLabel: 'Foodora Market',
    storeLinkSelector: 'a[href*="/restaurant/"]',
  },
};

export const PROVIDER_ORDER = ['doordash', 'ubereats', 'grubhub', 'instacart', 'foodora'];
export const DEFAULT_PROVIDER_ID = 'doordash';

export function normalizeProviderId(id) {
  const key = String(id || '').toLowerCase().trim();
  return PROVIDERS[key] ? key : DEFAULT_PROVIDER_ID;
}

export function detectProviderFromUrl(url) {
  const u = String(url || '');
  for (const id of PROVIDER_ORDER) {
    if (PROVIDERS[id].originRegex.test(u)) return id;
  }
  return null;
}

export function isAllowedProviderUrl(url, providerId = null) {
  const u = String(url || '').trim();
  if (!u) return false;
  if (providerId && PROVIDERS[providerId]) {
    return PROVIDERS[providerId].originRegex.test(u);
  }
  return PROVIDER_ORDER.some((id) => PROVIDERS[id].originRegex.test(u));
}

export function buildProviderSearchUrl(providerId, vertical, query = '') {
  const id = normalizeProviderId(providerId);
  const q = String(query || '').trim();
  const enc = encodeURIComponent(q);
  if (id === 'foodora') {
    return vertical === 'market' ? PROVIDERS.foodora.marketRootUrl : PROVIDERS.foodora.rootUrl;
  }
  if (id === 'doordash') {
    if (!q) return vertical === 'market' ? PROVIDERS.doordash.marketRootUrl : PROVIDERS.doordash.rootUrl;
    return `https://www.doordash.com/search/store/${enc}/`;
  }
  if (id === 'ubereats') {
    if (!q) return vertical === 'market' ? PROVIDERS.ubereats.marketRootUrl : PROVIDERS.ubereats.rootUrl;
    return `https://www.ubereats.com/search?q=${enc}`;
  }
  if (id === 'grubhub') {
    if (!q) return PROVIDERS.grubhub.rootUrl;
    return `https://www.grubhub.com/search?queryText=${enc}`;
  }
  if (id === 'instacart') {
    if (!q) return PROVIDERS.instacart.marketRootUrl;
    return `https://www.instacart.com/store/s?k=${enc}`;
  }
  return PROVIDERS[id].rootUrl;
}

export const FORBIDDEN_PAYMENT_REGEX =
  /(?:\b(?:betala|slutför|slutför\s+beställning|bekräfta\s+beställning|lägg\s+beställning|confirm\s*(?:and|&)\s*pay|authorize\s+payment|swish|klarna|bankid|apple\s*pay|google\s*pay|venmo|paypal|cash\s*app)\b|\b(?:place|submit|complete|confirm)\s+(?:\w+\s+){0,2}(?:order|payment|purchase)\b|\bpay(?:\s+(?:now|with)\b|\s*[$€£]|\s+\d))/i;

export const SAFE_CHECKOUT_ENTRY_REGEX =
  /^(?:till\s+kassan|gå\s+till\s+kassan|fortsätt\s+till\s+kassan|verifiera\s+din\s+ålder|go\s+to\s+checkout|proceed\s+to\s+checkout|continue\s+to\s+checkout|view\s+cart|review\s+cart|checkout)$/i;

export function isForbiddenPaymentText(label) {
  return FORBIDDEN_PAYMENT_REGEX.test(String(label || '').trim());
}

export function isSafeCheckoutEntryText(label) {
  const clean = String(label || '').replace(/\s+/g, ' ').trim();
  if (!clean || isForbiddenPaymentText(clean)) return false;
  return SAFE_CHECKOUT_ENTRY_REGEX.test(clean);
}

export function clampQuantity(value, min = 1, max = 12) {
  const n = Math.floor(Number(value));
  if (!Number.isFinite(n) || n < min) return min;
  return Math.min(n, max);
}

export function normalizeText(value) {
  return String(value || '')
    .toLowerCase()
    .replace(/\s+/g, ' ')
    .trim();
}

const DISCOUNT_PCT_REGEX = /(?<![.,\d])([1-9]\d)\s*%|(?<![.,\d])(\d{1,2})\s*%\s*(?:rabatt|off)\b/i;
const USD_OFF_REGEX = /(?:save\s*\$(\d+(?:\.\d{1,2})?)|\$(\d+(?:\.\d{1,2})?)\s*off\b)/i;

export function hasDealSignal(text) {
  const low = normalizeText(text);
  return DISCOUNT_PCT_REGEX.test(low) ||
    USD_OFF_REGEX.test(low) ||
    /(rabatt|erbjudande|2\s*för\s*1|köp\s*2|mixa\s*2|fri\s+leverans|free\s+delivery|\$0\s*delivery|bogo|buy\s*1[,\s]+get\s*1|buy\s+one\s+get\s+one|2\s+for\s+\$\d|pro-deal|dashpass|uber\s+one|grubhub\+|deal|kampanj|kr\s+rabatt)/i.test(low);
}

export const DEFAULT_TASTE_PROFILE = {
  likes: [
    'burgare', 'burger', 'hamburgare', 'cheeseburger', 'smash',
    'pizza', 'pizzeria', 'kebab',
    'taco', 'tacos', 'nacho', 'nachos', 'mexikansk', 'mexican', 'burrito', 'quesadilla', 'tex-mex',
    'thai', 'pad thai', 'asiatisk', 'asian', 'wok', 'nudlar', 'ramen',
  ],
  excludes: [
    'sallad', 'salad', 'salladsbar', 'greens', 'poke', 'poké', 'pokebowl',
    'healthy bowl', 'hälsosam', 'smoothie', 'juicebar', 'rawfood',
    'presentkort', 'gift card', 'giftcard',
  ],
};

export const DEFAULT_MARKET_PROFILE = {
  likes: [
    'öl', 'folköl', 'norrlands', 'heineken', 'nässpray', 'doritos',
    'chips', 'taco', 'felix', 'paj', 'mexikansk', 'billys', 'ben & jerry', 'gorbys',
  ],
  excludes: [
    'sallad', 'salad', 'lättöl', 'alkoholfri', 'alcohol free', 'non-alcoholic',
    '0.0%', '0,0%', '0.5%', '0,5%', '2.25%', '2,25%', '2.8%', '2,8%', '3.2%', '3,2%',
    'presentkort', 'gift card',
  ],
};

export const HARD_BLOCKED_VENDOR_REGEX =
  /\b(presentkort|gift\s*card|giftcard)\b|\/city\/|\/gift[-_]?card/i;

export const NON_VENDOR_NAME_LINE_REGEX =
  /^(?:sponsrad|sponsored|annons|ad|featured|promoted|ny|nyhet|new|stängt|stängd|closed|öppnar\b.*|opens\b.*|populär|popular|bästsäljare|top\s*eats|most\s*liked|foodora\s*pro|pro|dashpass|uber\s*one|grubhub\+|pickup|delivery|fri\s+leverans|free\s+delivery|\$0\s*delivery.*|\$\d+(?:\.\d{2})?\s*delivery.*|from\s+\d.*|från\s+\d.*|\d+[.,]\d$|\(\d+.*|\d+\s*[-–]?\s*\d*\s*min|\d+\s*kr|\$\d+(?:\.\d{2})?)$/i;

export const STOCKHOLM_VENDOR_REGEX =
  /(?:^|[^\p{L}\p{N}])(stockholm|vasagatan|sveavägen|sergels\s*torg|södermalm|östermalm|kungsholmen|hötorget|slussen)(?=$|[^\p{L}\p{N}])/iu;

export function isOutOfAreaStockholmVendor(candidate) {
  const hay = `${candidate?.name || ''} ${candidate?.url || ''} ${candidate?.tags || ''} ${candidate?.raw || ''}`;
  return STOCKHOLM_VENDOR_REGEX.test(hay);
}

export function isStockholmLocationText(addressText) {
  return STOCKHOLM_VENDOR_REGEX.test(String(addressText || ''));
}

const WEAK_BEER_REGEX =
  /(?:^|[^\p{L}\p{N}])(lättöl|alkoholfria?|alk\.?\s*fri|af|alcohol[\s-]*free|non[\s-]*alcoholic|0(?:[.,]0)?\s*%|0[.,]5\s*%|2[.,]25\s*%|2[.,]8\s*%|3[.,]2\s*%)(?=$|[^\p{L}\p{N}])/iu;

const BEER_35_REGEX = /(?:^|[^\p{L}\p{N}])3[.,]5\s*%/iu;

const BEER_QUERY_REGEX =
  /(?:^|[^\p{L}\p{N}])(öl|folköl|beer|norrlands|heineken|pilsner|lager|ipa|falcon|pripps|carlsberg|mellerud|kronenbourg|mariestads|tuborg|staropramen|peroni|stella|eriksberg|spendrups|åbro|eybro|sofiero)(?=$|[^\p{L}\p{N}])/iu;

const GENERIC_BEER_SEARCH_REGEX =
  /^(?:öl|folköl|beer)(?:\s*\(?3[.,]5\s*%\)?)?$/iu;

export const MARKET_DEAL_LINE_REGEX =
  /^(?:[-–]\s*)?[1-9]\d?\s*%$|(?<![.,\d])[1-9]\d?\s*%\s*(?:rabatt|off)\b|save\s*\$\d|\$\d+(?:\.\d{1,2})?\s*off\b|\b(rabatt|köp\s*2|mixa\s*2|2\s*för\s*1|bogo|buy\s*1[,\s]+get\s*1|2\s+for\s+\$\d+|deal|kampanj|spara\s+\d)\b/i;

const PRICE_ANY_REGEX = /\d+[.,]\d{2}\s*kr\b|\b\d+\s*kr\b|\$\d+(?:\.\d{2})?\b/i;
const PRICE_LINE_REGEX = /^(?:\d+[.,]\d{2}\s*kr\b|\d+\s*kr\b|\$\d+(?:\.\d{2})?(?:\s*\/\s*\w+)?)$/i;

export function parseMarketCardText(raw) {
  const text = String(raw || '').trim();
  if (!text || text.length < 4 || text.length > 350) return null;
  if (!PRICE_ANY_REGEX.test(text)) return null;
  if (/din varukorg|delsumma|fortsätt till kassan|your cart|subtotal|proceed to checkout|go to checkout/i.test(text)) return null;
  const lines = text.split('\n').map((l) => l.trim()).filter(Boolean);
  const priceLine = lines.find((l) => PRICE_LINE_REGEX.test(l)) || lines.find((l) => PRICE_ANY_REGEX.test(l)) || '';
  const dealLine = lines.find((l) => MARKET_DEAL_LINE_REGEX.test(l)) || '';
  const pantLine = lines.find((l) => /^(?:\+\s*)?pant\b/i.test(l)) || '';
  const nameLine = lines.find((l) =>
    l !== priceLine && l !== dealLine && l !== pantLine &&
    !/^(18\s*årsgräns|21\+|kyld|\+|add|add to cart|nyhet|new|spara|save)$/i.test(l) &&
    !PRICE_LINE_REGEX.test(l) && l.length >= 3
  ) || '';
  if (!nameLine) return null;
  return {
    name: nameLine.slice(0, 90),
    price: priceLine.match(PRICE_ANY_REGEX)?.[0] || priceLine,
    deal: dealLine.slice(0, 60),
    pant: pantLine.slice(0, 30),
    raw: text.slice(0, 260),
  };
}

export function normalizePercentCommas(value) {
  return normalizeText(value).replace(/(\d),(\d)/g, '$1.$2');
}

const NON_BEER_NOISE_REGEX =
  /(?:^|[^\p{L}\p{N}])(ölkorv|korv|salami|cider|schweppes|tonic|läsk|soda|ginger\s*beer|ingefära|kombucha|must|julmust|energidryck|chips|nötter|glas|öppnare|vin|bubbel)(?=$|[^\p{L}\p{N}])/iu;

export function isWeakOrWrongBeer(text, isBeerQuery = false) {
  const norm = normalizePercentCommas(text);
  if (WEAK_BEER_REGEX.test(norm)) return true;
  if (isBeerQuery) {
    const abv = norm.match(/(?<![.,\d])(\d(?:[.]\d{1,2})?)\s*%(?!\s*(?:rabatt|off)\b)/);
    if (abv && !BEER_35_REGEX.test(norm)) return true;
  }
  return false;
}

export function isActual35Beer(text) {
  const norm = normalizePercentCommas(text);
  if (NON_BEER_NOISE_REGEX.test(norm)) return false;
  if (isWeakOrWrongBeer(norm, true)) return false;
  if (BEER_35_REGEX.test(norm)) return true;
  return BEER_QUERY_REGEX.test(norm);
}

const CATEGORY_SYNONYMS = [
  { match: /\b(burger|burgers|burgare|hamburgare|smash|cheeseburger)\b/i, terms: ['burgare', 'burger', 'hamburgare', 'smash'] },
  { match: /\b(pizza|pizzas|pizzeria|calzone)\b/i, terms: ['pizza', 'pizzeria'] },
  { match: /\b(taco|tacos|nacho|nachos|mexican|mexikansk|burrito|quesadilla|tex[- ]?mex)\b/i, terms: ['taco', 'tacos', 'mexikansk', 'burrito', 'nacho'] },
  { match: /\b(thai|pad\s*thai|asian|asiatisk|wok|noodles|nudlar|ramen)\b/i, terms: ['thai', 'pad thai', 'asiatisk', 'wok', 'nudlar'] },
  { match: /\b(kebab|gyros|shawarma)\b/i, terms: ['kebab', 'gyros', 'shawarma'] },
  { match: /\b(wings|chicken|kyckling|fried chicken|kfc)\b/i, terms: ['kyckling', 'chicken', 'wings'] },
];

const DISCOVER_INTENT_REGEX =
  /\b(not\s+sure|no\s+clue|no\s+idea|anything|whatever|surprise|inspire|recommend|deals?|erbjudanden?|rabatt|discounts?|what\s+should\s+i\s+eat|vet\s+inte|bra\s+deals?)\b/i;

export function parseFoodQuery(rawInput, profile = DEFAULT_TASTE_PROFILE) {
  const input = normalizeText(rawInput);
  const excludes = [...(profile?.excludes || DEFAULT_TASTE_PROFILE.excludes)];
  const likes = [...(profile?.likes || DEFAULT_TASTE_PROFILE.likes)];

  // Check if user explicitly requested one of their usual exclusions (rare, but honor explicit ask)
  const effectiveExcludes = excludes.filter((ex) => !input.includes(normalizeText(ex)));

  // Check known favorite categories first
  for (const cat of CATEGORY_SYNONYMS) {
    if (cat.match.test(input)) {
      return {
        mode: 'search',
        label: cat.terms[0],
        terms: cat.terms,
        likes,
        excludes: effectiveExcludes,
      };
    }
  }

  // Open-ended / "not sure, is there any good deals?" discovery mode
  if (!input || DISCOVER_INTENT_REGEX.test(input)) {
    return {
      mode: 'discover',
      label: 'Best deals for your taste (no salad)',
      terms: [],
      likes,
      excludes: effectiveExcludes,
    };
  }

  // Specific custom craving (e.g. "indian", "sushi", "max")
  const cleaned = input
    .replace(/\b(find|get|show|me|some|any|good|best|cheap|deal|deals|please|order|food|on|foodora|want|craving)\b/gi, ' ')
    .replace(/[^\p{L}\p{N}\s-]/gu, ' ')
    .replace(/\s+/g, ' ')
    .trim();
  const terms = cleaned ? [cleaned, ...cleaned.split(' ').filter((w) => w.length >= 3)] : [];
  const uniq = [...new Set(terms)];
  return {
    mode: uniq.length ? 'search' : 'discover',
    label: uniq[0] || 'Best deals for your taste (no salad)',
    terms: uniq,
    likes,
    excludes: effectiveExcludes,
  };
}

export function isExcludedCandidate(candidate, excludes = [], options = {}) {
  const nameAndUrl = `${candidate?.name || ''} ${candidate?.url || ''}`;
  if (HARD_BLOCKED_VENDOR_REGEX.test(nameAndUrl)) return true;
  const hay = normalizePercentCommas(`${candidate?.name || ''} ${candidate?.tags || ''} ${candidate?.raw || ''}`);
  if (options?.beerOnly35 && !isActual35Beer(hay)) return true;
  if (!excludes || !excludes.length) return false;
  return excludes.some((ex) => {
    const token = normalizePercentCommas(ex);
    return token && hay.includes(token);
  });
}

export function parseMarketQuery(rawInput, profile = DEFAULT_MARKET_PROFILE, options = {}) {
  const providerId = options?.provider || 'foodora';
  const isSwedishMarket = providerId === 'foodora';
  const input = normalizePercentCommas(rawInput);
  const likes = [...(profile?.likes || DEFAULT_MARKET_PROFILE.likes)];
  const excludes = [...(profile?.excludes || DEFAULT_MARKET_PROFILE.excludes)];
  const isBeerQuery = isSwedishMarket && BEER_QUERY_REGEX.test(input);
  const effectiveExcludes = excludes.filter((ex) => !input.includes(normalizePercentCommas(ex)));

  if (!input || DISCOVER_INTENT_REGEX.test(input)) {
    return {
      mode: 'discover',
      label: 'Market deals for your list',
      searchTerm: '',
      searchTerms: [],
      terms: [],
      likes,
      excludes: effectiveExcludes,
      beerOnly35: isBeerQuery,
    };
  }
  const cleaned = input
    .replace(/(?:^|\s)\(?3\.5\s*%\)?(?=\s|$)/gi, ' ')
    .replace(/\b(find|get|show|me|some|any|good|best|cheap|deal|deals|please|buy|order|on|foodora|doordash|ubereats|grubhub|instacart|market|grocery|want|need)\b/gi, ' ')
    .replace(/[^\p{L}\p{N}\s.&-]/gu, ' ')
    .replace(/\s+/g, ' ')
    .trim();
  const searchTerm = cleaned || input;
  const isGenericBeer = isBeerQuery && GENERIC_BEER_SEARCH_REGEX.test(searchTerm);
  const searchTerms = isGenericBeer ? ['öl', 'lager'] : [searchTerm];
  const baseTerms = [searchTerm, ...searchTerm.split(' ').filter((w) => w.length >= 2)];
  const terms = isGenericBeer
    ? [...new Set([...baseTerms, 'öl', 'lager', 'pilsner', 'ipa', '3.5%'])]
    : [...new Set(baseTerms)];
  return {
    mode: 'search',
    label: isGenericBeer ? 'Öl & Lager (3.5%)' : searchTerm,
    searchTerm,
    searchTerms,
    terms,
    likes,
    excludes: effectiveExcludes,
    beerOnly35: isBeerQuery,
  };
}

export function rankMarketProducts(products, queryTerms = [], limit = 8, options = {}) {
  const terms = (queryTerms || []).map(normalizePercentCommas).filter(Boolean);
  const excludes = (options?.excludes || []).map(normalizePercentCommas).filter(Boolean);
  const tasteLikes = (options?.tasteLikes || []).map(normalizePercentCommas).filter(Boolean);
  const discoverMode = Boolean(options?.discoverMode);
  const beerOnly35 = Boolean(options?.beerOnly35);
  const isSwedishMarket = !options?.provider || options.provider === 'foodora';

  const scored = (products || [])
    .filter((p) => p && p.name)
    .filter((p) => !isExcludedCandidate(p, excludes, { beerOnly35 }))
    .filter((p) => {
      if (!isSwedishMarket) return true;
      // On Foodora SE, never sneak weak/alcohol-free beer onto the deals board
      const h = normalizePercentCommas(`${p.name} ${p.raw || ''}`);
      if (BEER_QUERY_REGEX.test(h) && isWeakOrWrongBeer(h, true)) return false;
      return true;
    })
    .map((p) => {
      const hay = normalizePercentCommas(`${p.name} ${p.deal || ''} ${p.raw || ''}`);
      const dealSrc = String(p.deal || '');
      let score = 0;
      if (dealSrc && hasDealSignal(dealSrc)) score += 50;

      const pct = dealSrc.match(DISCOUNT_PCT_REGEX);
      const pctNum = pct ? parseInt(pct[1] || pct[2], 10) : 0;
      if (pctNum) score += Math.min(35, pctNum);
      if (USD_OFF_REGEX.test(dealSrc)) score += 24;
      if (/köp\s*2|mixa\s*2|2\s*för\s*1|bogo|buy\s*1[,\s]+get\s*1|2\s+for\s+\$\d/i.test(dealSrc)) score += 26;

      if (terms.some((t) => hay.includes(t))) score += 32;
      if (tasteLikes.some((t) => hay.includes(t))) score += discoverMode ? 36 : 14;
      if (beerOnly35 && BEER_35_REGEX.test(hay)) score += 30;

      return { item: p, score };
    });

  scored.sort((a, b) => b.score - a.score);
  const seen = new Set();
  const top = [];
  for (const entry of scored) {
    const key = normalizeText(entry.item.name);
    if (seen.has(key)) continue;
    seen.add(key);
    top.push(entry.item);
    if (top.length >= limit) break;
  }
  return top;
}

export function rankFoodoraDeals(candidates, queryTerms = [], limit = 5, options = {}) {
  const terms = (queryTerms || []).map(normalizeText).filter(Boolean);
  const excludes = (options?.excludes || []).map(normalizeText).filter(Boolean);
  const tasteLikes = (options?.tasteLikes || []).map(normalizeText).filter(Boolean);
  const discoverMode = Boolean(options?.discoverMode);
  const isSwedish = !options?.provider || options.provider === 'foodora';
  const allowStockholm = Boolean(options?.allowStockholm) || !isSwedish;

  const scored = (candidates || [])
    .filter((c) => c && c.name && c.url)
    .filter((c) => !NON_VENDOR_NAME_LINE_REGEX.test(String(c.name).trim()))
    .filter((c) => allowStockholm || !isOutOfAreaStockholmVendor(c))
    .filter((c) => !isExcludedCandidate(c, excludes))
    .map((c) => {
      const hay = normalizeText(`${c.name} ${c.deal || ''} ${c.tags || ''} ${c.raw || ''}`);
      let score = 0;
      if (c.deal && hasDealSignal(c.deal)) score += 50;
      else if (hasDealSignal(hay)) score += 35;

      const pct = String(c.deal || c.raw || '').match(DISCOUNT_PCT_REGEX);
      const pctNum = pct ? parseInt(pct[1] || pct[2], 10) : 0;
      if (pctNum) score += Math.min(35, pctNum);

      if (USD_OFF_REGEX.test(hay)) score += 24;
      if (/2\s*för\s*1|buy\s*1[,\s]+get\s*1|buy\s+one\s+get\s+one|\bbogo\b/i.test(hay)) score += 28;

      if (terms.some((t) => hay.includes(t))) score += 30;
      if (tasteLikes.some((t) => hay.includes(t))) score += discoverMode ? 32 : 12;

      const ratingNum = parseFloat(String(c.rating || '').replace(',', '.'));
      if (!Number.isNaN(ratingNum)) score += Math.round(ratingNum * 4);

      return { item: c, score };
    });

  scored.sort((a, b) => b.score - a.score);
  const seen = new Set();
  const top = [];
  for (const entry of scored) {
    const key = normalizeText(entry.item.name);
    if (seen.has(key)) continue;
    seen.add(key);
    top.push(entry.item);
    if (top.length >= limit) break;
  }
  return top;
}

export function extractDiscountSlab(dealText = '', rawText = '', priceText = '') {
  const src = `${dealText || ''} ${rawText || ''}`;
  const pct = src.match(DISCOUNT_PCT_REGEX);
  const pctVal = pct ? (pct[1] || pct[2]) : '';
  if (pctVal) {
    const sub = /köp\s*2|mixa\s*2/i.test(src) ? 'BUY 2' : 'TODAY';
    return { main: `-${pctVal}%`, sub, hot: true };
  }
  if (/2\s*för\s*1|buy\s*1[,\s]+get\s*1|buy\s+one\s+get\s+one|\bbogo\b/i.test(src)) {
    return { main: '2x1', sub: /bogo|buy\s*1|buy\s+one/i.test(src) ? 'BOGO' : 'DEAL', hot: true };
  }
  const usd = src.match(USD_OFF_REGEX);
  if (usd) {
    const amt = usd[1] || usd[2];
    return { main: `-$${amt}`, sub: 'OFF', hot: true };
  }
  const kr = src.match(/(\d{2,3})\s*kr\s*rabatt/i);
  if (kr) return { main: `-${kr[1]}kr`, sub: 'OFF', hot: true };
  if (/\$0\s*delivery/i.test(src)) return { main: '$0', sub: 'DELIVERY', hot: false };
  if (/fri\s+leverans|free\s+delivery/i.test(src)) {
    const isUsd = /\$|dashpass|uber\s*one|grubhub/i.test(src);
    return { main: isUsd ? '$0' : '0 kr', sub: 'DELIVERY', hot: false };
  }
  if (hasDealSignal(src)) return { main: 'DEAL', sub: 'ACTIVE', hot: false };
  if (priceText) {
    const pStr = String(priceText).trim();
    if (pStr.startsWith('$')) return { main: pStr, sub: 'USD', hot: false };
    return { main: pStr.replace(/\s*kr$/i, ''), sub: 'KR', hot: false };
  }
  return { main: 'MENU', sub: 'OPEN', hot: false };
}

export function matchModifierLabel(optionLabel, modSpec) {
  const low = normalizeText(optionLabel);
  if (!low || !modSpec) return false;
  const tokens = (modSpec.match_tokens || [modSpec.label]).map(normalizeText).filter(Boolean);
  const hasIngredient = tokens.some((tok) => low.includes(tok));
  if (!hasIngredient) return false;

  const isRemoveLabel = /\b(utan|no|without|ta\s+bort|ej|minus)\b/i.test(low);
  const isAddLabel = /\b(extra|lägg\s+till|add|dubbel|double|plus|\+)\b/i.test(low);

  if (modSpec.kind === 'remove') {
    // Either an explicit "Utan saltgurka" choice or a toggleable ingredient label without "extra/add"
    return isRemoveLabel || !isAddLabel;
  }
  if (modSpec.kind === 'add') {
    // Must not accidentally match "Utan kött / Utan ost"
    return !isRemoveLabel;
  }
  return true;
}
