import test from 'node:test';
import assert from 'node:assert/strict';
import {
  DEFAULT_MARKET_PROFILE,
  DEFAULT_TASTE_PROFILE,
  PROVIDERS,
  buildProviderSearchUrl,
  clampQuantity,
  detectProviderFromUrl,
  extractDiscountSlab,
  isAllowedProviderUrl,
  isForbiddenPaymentText,
  isSafeCheckoutEntryText,
  parseFoodQuery,
  parseMarketCardText,
  parseMarketQuery,
  rankFoodoraDeals,
  rankMarketProducts,
  matchModifierLabel,
} from './foodora_matcher.mjs';

test('payment buttons are strictly forbidden in Swedish and English', () => {
  for (const txt of [
    'Betala 149 kr',
    'Slutför beställning',
    'Bekräfta beställning',
    'Place order',
    'Pay now with Swish',
    'Klarna checkout',
  ]) {
    assert.equal(isForbiddenPaymentText(txt), true, `Expected blocked: ${txt}`);
  }
  for (const ok of ['Lägg till i varukorg', 'Till kassan', 'Add to cart', 'Utan saltgurka']) {
    assert.equal(isForbiddenPaymentText(ok), false, `Expected allowed: ${ok}`);
  }
});

test('rankFoodoraDeals prioritizes matching burger deals with discounts and deduplicates', () => {
  const ranked = rankFoodoraDeals(
    [
      { name: 'Cafe Crema', deal: '', rating: '4.3', tags: 'Kaffe', url: 'https://www.foodora.se/restaurant/a' },
      { name: 'Max Burgers', deal: '15% rabatt', rating: '4.1', tags: 'Burgare', url: 'https://www.foodora.se/restaurant/b' },
      { name: 'Bastard Burgers', deal: '25% rabatt', rating: '4.6', tags: 'Burgare', url: 'https://www.foodora.se/restaurant/c' },
      { name: 'Bastard Burgers', deal: '25% rabatt', rating: '4.6', tags: 'Burgare', url: 'https://www.foodora.se/restaurant/c2' },
      { name: 'Brödernas', deal: 'Fri leverans', rating: '4.4', tags: 'Burgare', url: 'https://www.foodora.se/restaurant/d' },
    ],
    ['burgare', 'burger'],
    3
  );
  assert.equal(ranked.length, 3);
  assert.equal(ranked[0].name, 'Bastard Burgers');
  assert.equal(ranked[1].name, 'Max Burgers');
  assert.equal(ranked[2].name, 'Brödernas');
});

test('matchModifierLabel maps English remove/add specs onto Swedish Foodora options', () => {
  const removePickles = { kind: 'remove', label: 'pickles', match_tokens: ['pickles', 'saltgurka', 'gurka'] };
  const addPatty = { kind: 'add', label: 'burger patty', match_tokens: ['patty', 'köttpuck', 'extra kött', 'puck'] };

  assert.equal(matchModifierLabel('Utan saltgurka', removePickles), true);
  assert.equal(matchModifierLabel('Extra saltgurka +10 kr', removePickles), false);
  assert.equal(matchModifierLabel('Extra köttpuck +35 kr', addPatty), true);
  assert.equal(matchModifierLabel('Utan köttpuck', addPatty), false);
});

test('parseFoodQuery routes cravings to search and open-ended deal asks to discover mode with salad exclusion', () => {
  const q1 = parseFoodQuery('not sure, is there any good deals?');
  assert.equal(q1.mode, 'discover');
  assert.ok(q1.excludes.includes('sallad'));
  assert.ok(q1.excludes.includes('salad'));

  const q2 = parseFoodQuery('burgers');
  assert.equal(q2.mode, 'search');
  assert.ok(q2.terms.includes('burgare'));

  const q3 = parseFoodQuery('pad thai');
  assert.equal(q3.mode, 'search');
  assert.ok(q3.terms.includes('thai'));

  const q4 = parseFoodQuery('taco');
  assert.equal(q4.mode, 'search');
  assert.ok(q4.terms.includes('mexikansk'));
});

test('rankFoodoraDeals hard-excludes salads/greens and boosts favorite cuisines in discover mode', () => {
  const ranked = rankFoodoraDeals(
    [
      { name: 'Green Salad Bar', deal: '40% rabatt', rating: '4.9', tags: 'Sallad Greens', url: 'https://www.foodora.se/restaurant/s1' },
      { name: 'Poke Bowl House', deal: '30% rabatt', rating: '4.8', tags: 'Poké Healthy bowl', url: 'https://www.foodora.se/restaurant/s2' },
      { name: 'Thai Corner', deal: '20% rabatt', rating: '4.5', tags: 'Pad Thai Asiatisk', url: 'https://www.foodora.se/restaurant/t1' },
      { name: 'Taco Bar', deal: '2 för 1', rating: '4.4', tags: 'Tacos Nachos Mexikansk', url: 'https://www.foodora.se/restaurant/m1' },
      { name: 'Generic Café', deal: '10% rabatt', rating: '4.2', tags: 'Fika', url: 'https://www.foodora.se/restaurant/c1' },
    ],
    [],
    5,
    { excludes: DEFAULT_TASTE_PROFILE.excludes, tasteLikes: DEFAULT_TASTE_PROFILE.likes, discoverMode: true }
  );
  assert.equal(ranked.some((r) => /salad|poke/i.test(r.name)), false, 'Salads and poke bowls must be hard-excluded');
  assert.equal(ranked.length, 3);
  assert.ok(['Thai Corner', 'Taco Bar'].includes(ranked[0].name));
  assert.ok(['Thai Corner', 'Taco Bar'].includes(ranked[1].name));
});

test('extractDiscountSlab builds left-edge discount slabs cleanly for percentages, 2-for-1, and free delivery', () => {
  assert.deepEqual(extractDiscountSlab('41% rabatt', ''), { main: '-41%', sub: 'TODAY', hot: true });
  assert.deepEqual(extractDiscountSlab('Köp 2, få 20% rabatt', ''), { main: '-20%', sub: 'BUY 2', hot: true });
  assert.deepEqual(extractDiscountSlab('2 för 1', ''), { main: '2x1', sub: 'DEAL', hot: true });
  assert.deepEqual(extractDiscountSlab('Fri leverans', ''), { main: '0 kr', sub: 'DELIVERY', hot: false });
  assert.deepEqual(extractDiscountSlab('', '', '63,99 kr'), { main: '63,99', sub: 'KR', hot: false });
});

test('Presentkort, out-of-town Stockholm vendors, and Sponsrad badge labels are hard-blocked', () => {
  const ranked = rankFoodoraDeals(
    [
      { name: 'Presentkort', deal: '50% rabatt', url: 'https://www.foodora.se/restaurant/gift' },
      { name: 'Stockholm Sushi', deal: '40% rabatt', url: 'https://www.foodora.se/city/stockholm' },
      { name: 'Max Stockholm City Vasagatan', deal: 'foodora PRO', rating: '3.9', url: 'https://www.foodora.se/restaurant/max-sthlm' },
      { name: 'Mister York Stockholm Sveavägen', deal: 'foodora PRO', rating: '3.3', url: 'https://www.foodora.se/restaurant/my-sthlm' },
      { name: 'Östermalm Burger Bar', deal: '25% rabatt', rating: '4.5', url: 'https://www.foodora.se/restaurant/ostermalm-bb' },
      { name: 'Sponsrad', deal: 'foodora PRO', rating: '3.7', url: 'https://www.foodora.se/restaurant/sponsored-badge' },
      { name: 'Tugg Burgers', deal: '25% rabatt', rating: '4.3', tags: 'Burgare', url: 'https://www.foodora.se/restaurant/uppsala-tugg' },
    ],
    [],
    5,
    { excludes: DEFAULT_TASTE_PROFILE.excludes, tasteLikes: DEFAULT_TASTE_PROFILE.likes, discoverMode: true }
  );
  assert.equal(ranked.length, 1);
  assert.equal(ranked[0].name, 'Tugg Burgers');
});

test('Foodora Market beer rule allows both 3.5% and 3,5% while stripping Lättöl, Af, 2.8%, 2,8%, 0,5%, 3,2%, and alkoholfri', () => {
  const q = parseMarketQuery('öl', DEFAULT_MARKET_PROFILE);
  assert.equal(q.beerOnly35, true);
  assert.deepEqual(q.searchTerms, ['öl', 'lager']);
  assert.ok(q.terms.includes('lager'));
  const ranked = rankMarketProducts(
    [
      { name: 'Heineken Öl 3,5% 6x50cl', price: '80,99 kr', deal: '', raw: 'Heineken Öl 3,5% 6x50cl 80,99 kr' },
      { name: 'Heineken Öl 3,5% 6x33cl', price: '66,99 kr', deal: '', raw: 'Heineken Öl 3,5% 6x33cl 66,99 kr' },
      { name: 'Norrlands Guld Ljus 3.5% Eko 33cl', price: '17,99 kr', deal: '20% rabatt', raw: 'Norrlands Guld Ljus 3.5% Eko 33cl 20% rabatt' },
      { name: 'Pripps Blå Lager 3.5% 50cl 6-p', price: '77,99 kr', deal: '', raw: 'Pripps Blå Lager 3.5% 50cl 6-p 77,99 kr' },
      { name: 'Falcon Lager 3.5% 50cl 6-p', price: '78,99 kr', deal: '', raw: 'Falcon Lager 3.5% 50cl 6-p 78,99 kr' },
      { name: 'Norrlands Guld Lager Ljus Af 33cl', price: '13,99 kr', deal: '', raw: 'Norrlands Guld Lager Ljus Af 33cl 13,99 kr' },
      { name: 'Falcon Bayerskt 2,8% 50cl', price: '39,99 kr', deal: '30% rabatt', raw: 'Falcon Bayerskt 2,8% 50cl 30% rabatt' },
      { name: 'Pripps Blå Lättöl Lager 50cl', price: '39,99 kr', deal: '35% rabatt', raw: 'Pripps Blå Lättöl Lager 50cl' },
      { name: 'Corona Extra Öl 3,2% 35,5cl', price: '23,99 kr', deal: '', raw: 'Corona Extra Öl 3,2%' },
      { name: 'Carlsberg Alkoholfri 0,5% 33cl', price: '15,99 kr', deal: '40% rabatt', raw: 'Carlsberg Alkoholfri 0,5%' },
      { name: 'Tuborg 2.8% 6-pack', price: '49,99 kr', deal: '25% rabatt', raw: 'Tuborg 2.8% 6-pack' },
      { name: 'Ridderheims Ölkorv Caramba 50g', price: '12,49 kr', deal: '', raw: 'Ridderheims Ölkorv Caramba 50g 12,49 kr' },
      { name: 'Prime Patrol Ölkorv Chili 3-p', price: '34,99 kr', deal: '', raw: 'Prime Patrol Ölkorv Chili 3-p' },
      { name: 'Schweppes Lemon 1.5l', price: '29,49 kr', deal: '20% rabatt', raw: 'Schweppes Lemon 1.5l Köp 2 få 20% rabatt' },
      { name: 'Herrljunga Cider Smultron 1l', price: '21,49 kr', deal: '20% rabatt', raw: 'Herrljunga Cider Smultron 1l 20% rabatt' },
    ],
    q.terms,
    15,
    { excludes: q.excludes, tasteLikes: q.likes, beerOnly35: q.beerOnly35 }
  );
  const names = ranked.map((r) => r.name);
  assert.equal(names[0], 'Norrlands Guld Ljus 3.5% Eko 33cl');
  for (const expected of [
    'Heineken Öl 3,5% 6x50cl',
    'Heineken Öl 3,5% 6x33cl',
    'Pripps Blå Lager 3.5% 50cl 6-p',
    'Falcon Lager 3.5% 50cl 6-p',
  ]) {
    assert.ok(names.includes(expected), `Expected 3.5% beer in results: ${expected}`);
  }
  assert.equal(names.length, 5);
});

test('parseMarketCardText does not swallow 3,5% / 3.5% beer titles as discount badges', () => {
  const heineken = parseMarketCardText('80,99 kr\n+ pant 6,00 kr\nHeineken Öl 3,5% 6x50cl\n18 årsgräns');
  assert.equal(heineken?.name, 'Heineken Öl 3,5% 6x50cl');
  assert.equal(heineken?.deal, '');
  assert.equal(heineken?.price, '80,99 kr');

  const pripps = parseMarketCardText('77,99 kr\nPripps Blå Lager 3.5% 50cl 6-p');
  assert.equal(pripps?.name, 'Pripps Blå Lager 3.5% 50cl 6-p');
  assert.equal(pripps?.deal, '');

  const falconSale = parseMarketCardText('-20%\n63,99 kr\nFalcon Lager 3.5% 50cl 6-p');
  assert.equal(falconSale?.name, 'Falcon Lager 3.5% 50cl 6-p');
  assert.equal(falconSale?.deal, '-20%');

  const cream = parseMarketCardText('21,99 kr\nArla Matlagningsgrädde 15% 5dl');
  assert.equal(cream?.name, 'Arla Matlagningsgrädde 15% 5dl');
  assert.equal(cream?.deal, '');
  assert.deepEqual(extractDiscountSlab(cream.deal, '', cream.price), { main: '21,99', sub: 'KR', hot: false });

  // Generic beer queries with explicit 3.5% / 3,5% still trigger dual öl+lager search
  for (const raw of ['öl 3.5%', 'öl 3,5%', 'beer 3.5%', 'folköl (3.5%)']) {
    const pq = parseMarketQuery(raw, DEFAULT_MARKET_PROFILE);
    assert.deepEqual(pq.searchTerms, ['öl', 'lager'], `Expected dual pass for: ${raw}`);
  }

  // Non-discount dairy fat % must not outrank genuinely discounted Market items
  const dairyRanked = rankMarketProducts(
    [
      { name: 'Vispgrädde 40% 5dl', price: '29,99 kr', deal: '', raw: '29,99 kr\nVispgrädde 40% 5dl' },
      { name: 'Doritos Nacho Cheese 170g', price: '26,99 kr', deal: '-10%', raw: '-10%\n26,99 kr\nDoritos Nacho Cheese 170g' },
    ],
    [],
    5,
    { discoverMode: true }
  );
  assert.equal(dairyRanked[0].name, 'Doritos Nacho Cheese 170g');
});

test('checkout entry safety allows cart review / age verification and strictly blocks payment buttons', () => {
  for (const ok of ['Till kassan', 'Fortsätt till kassan', 'Gå till kassan', 'Verifiera din ålder', 'Checkout']) {
    assert.equal(isSafeCheckoutEntryText(ok), true, `Expected safe checkout entry: ${ok}`);
  }
  for (const blocked of ['Betala 382,46 kr', 'Slutför beställning', 'Bekräfta beställning', 'Pay now', 'Swish', 'Klarna', 'BankID']) {
    assert.equal(isSafeCheckoutEntryText(blocked), false, `Expected payment button blocked: ${blocked}`);
  }
  assert.equal(clampQuantity(0), 1);
  assert.equal(clampQuantity('3'), 3);
  assert.equal(clampQuantity(99), 12);
  assert.equal(clampQuantity('bad'), 1);
});

test('US provider detection, allowlist, and search URL routing cover DoorDash, Uber Eats, Grubhub, and Instacart', () => {
  assert.equal(detectProviderFromUrl('https://www.doordash.com/store/five-guys-123/'), 'doordash');
  assert.equal(detectProviderFromUrl('https://www.ubereats.com/store/shake-shack/abc'), 'ubereats');
  assert.equal(detectProviderFromUrl('https://www.grubhub.com/restaurant/chipotle/999'), 'grubhub');
  assert.equal(detectProviderFromUrl('https://www.instacart.com/store/costco/storefront'), 'instacart');
  assert.equal(detectProviderFromUrl('https://www.foodora.se/restaurant/abc'), 'foodora');
  assert.equal(detectProviderFromUrl('https://evil.example.com/doordash.com/'), null);

  assert.equal(isAllowedProviderUrl('https://www.doordash.com/store/x', 'doordash'), true);
  assert.equal(isAllowedProviderUrl('https://evil.com/store/x'), false);

  assert.equal(buildProviderSearchUrl('doordash', 'restaurants', 'burgers'), 'https://www.doordash.com/search/store/burgers/');
  assert.equal(buildProviderSearchUrl('ubereats', 'restaurants', 'pad thai'), 'https://www.ubereats.com/search?q=pad%20thai');
  assert.equal(buildProviderSearchUrl('grubhub', 'restaurants', 'pizza'), 'https://www.grubhub.com/search?queryText=pizza');
  assert.equal(buildProviderSearchUrl('instacart', 'market', 'doritos'), 'https://www.instacart.com/store/s?k=doritos');
  assert.deepEqual(PROVIDERS.instacart.verticals, ['market']);
  assert.deepEqual(PROVIDERS.grubhub.verticals, ['restaurants']);
});

test('US payment buttons are strictly blocked while safe US cart-review CTAs remain allowed', () => {
  for (const blocked of [
    'Place Order',
    'Submit order',
    'Pay $28.49',
    'Confirm & Pay',
    'Pay with Apple Pay',
    'Google Pay',
    'Venmo',
    'PayPal',
    'Cash App',
  ]) {
    assert.equal(isForbiddenPaymentText(blocked), true, `Expected US pay blocked: ${blocked}`);
    assert.equal(isSafeCheckoutEntryText(blocked), false, `Expected US pay rejected as checkout entry: ${blocked}`);
  }
  for (const ok of ['Go to checkout', 'Proceed to checkout', 'Continue to checkout', 'View cart', 'Review cart']) {
    assert.equal(isSafeCheckoutEntryText(ok), true, `Expected safe US cart entry: ${ok}`);
  }
  for (const bad of ['Place your order', 'Place delivery order', 'Place pickup order', 'Submit your order', 'Complete payment', 'Pay $ 28.49', 'Pay 149 kr']) {
    assert.equal(isForbiddenPaymentText(bad), true, `Expected forbidden payment label: ${bad}`);
    assert.equal(isSafeCheckoutEntryText(bad), false, `Expected unsafe checkout label: ${bad}`);
  }
});

test('USD deals, BOGO slabs, US grocery card parsing, and US ranking work without Swedish-only constraints', () => {
  assert.deepEqual(extractDiscountSlab('Buy 1, Get 1 Free', ''), { main: '2x1', sub: 'BOGO', hot: true });
  assert.deepEqual(extractDiscountSlab('$5 off $20+', ''), { main: '-$5', sub: 'OFF', hot: true });
  assert.deepEqual(extractDiscountSlab('Save $3.50', ''), { main: '-$3.50', sub: 'OFF', hot: true });
  assert.deepEqual(extractDiscountSlab('$0 delivery fee', 'DashPass'), { main: '$0', sub: 'DELIVERY', hot: false });
  assert.deepEqual(extractDiscountSlab('', '', '$6.99'), { main: '$6.99', sub: 'USD', hot: false });

  const usCard = parseMarketCardText('Save $2\n$4.99\nDoritos Nacho Cheese Family Size 14.5 oz\nAdd to cart');
  assert.equal(usCard?.name, 'Doritos Nacho Cheese Family Size 14.5 oz');
  assert.equal(usCard?.price, '$4.99');
  assert.equal(usCard?.deal, 'Save $2');
  assert.equal(parseMarketCardText('Your Cart\nSubtotal\n$24.50\nProceed to checkout'), null);

  // US restaurant ranking: DashPass/BOGO burger place beats non-deal; Salad still excluded
  const usDeals = rankFoodoraDeals(
    [
      { name: 'Sweetgreen Salad', deal: '$10 off', rating: '4.9', url: 'https://www.doordash.com/store/sg' },
      { name: 'DashPass', deal: '$0 delivery', rating: '4.8', url: 'https://www.doordash.com/store/badge' },
      { name: 'Shake Shack', deal: 'Buy 1, Get 1 Free', rating: '4.6', tags: 'Burgers', url: 'https://www.doordash.com/store/ss' },
      { name: 'Plain Diner', deal: '', rating: '4.1', tags: 'Burgers', url: 'https://www.doordash.com/store/pd' },
    ],
    ['burger', 'burgers'],
    5,
    { excludes: DEFAULT_TASTE_PROFILE.excludes, tasteLikes: DEFAULT_TASTE_PROFILE.likes, provider: 'doordash' }
  );
  assert.equal(usDeals.length, 2);
  assert.equal(usDeals[0].name, 'Shake Shack');

  // US Instacart beer search must NOT enforce Swedish 3.5% folköl rule
  const usBeerQ = parseMarketQuery('beer', DEFAULT_MARKET_PROFILE, { provider: 'instacart' });
  assert.equal(usBeerQ.beerOnly35, false);
  const usBeers = rankMarketProducts(
    [
      { name: 'Sierra Nevada Pale Ale 5.6% 12pk', price: '$18.99', deal: 'Save $3', raw: 'Sierra Nevada Pale Ale 5.6% $18.99 Save $3' },
      { name: 'Modelos Especial 4.4% 6pk', price: '$11.49', deal: '', raw: 'Modelos Especial 4.4% $11.49' },
    ],
    usBeerQ.terms,
    5,
    { excludes: usBeerQ.excludes, tasteLikes: usBeerQ.likes, provider: 'instacart' }
  );
  assert.equal(usBeers.length, 2);
  assert.equal(usBeers[0].name, 'Sierra Nevada Pale Ale 5.6% 12pk');
});
