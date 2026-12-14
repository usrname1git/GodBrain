/**
 * Pure Foodora.se matching, ranking, and payment-safety logic.
 * Shared by background.js (MV3 service worker) and offline Node unit tests.
 */

export const FORBIDDEN_PAYMENT_REGEX =
  /\b(betala|slutför|slutför\s+beställning|bekräfta\s+beställning|lägg\s+beställning|place\s+order|pay\s+now|complete\s+order|confirm\s+order|swish|klarna|bankid)\b/i;

export function isForbiddenPaymentText(label) {
  return FORBIDDEN_PAYMENT_REGEX.test(String(label || '').trim());
}

export function normalizeText(value) {
  return String(value || '')
    .toLowerCase()
    .replace(/\s+/g, ' ')
    .trim();
}

export function hasDealSignal(text) {
  const low = normalizeText(text);
  return /(\d+\s*%|rabatt|erbjudande|2\s*för\s*1|fri\s+leverans|free\s+delivery|pro-deal|deal|kampanj|kr\s+rabatt)/i.test(low);
}

export function rankFoodoraDeals(candidates, queryTerms = [], limit = 3) {
  const terms = (queryTerms || []).map(normalizeText).filter(Boolean);
  const scored = (candidates || [])
    .filter((c) => c && c.name && c.url)
    .map((c) => {
      const hay = normalizeText(`${c.name} ${c.deal || ''} ${c.tags || ''} ${c.raw || ''}`);
      let score = 0;
      if (c.deal && hasDealSignal(c.deal)) score += 50;
      else if (hasDealSignal(hay)) score += 35;

      const pct = String(c.deal || c.raw || '').match(/(\d{1,2})\s*%/);
      if (pct) score += Math.min(30, parseInt(pct[1], 10));

      if (terms.some((t) => hay.includes(t))) score += 25;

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
