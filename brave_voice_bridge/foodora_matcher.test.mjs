import test from 'node:test';
import assert from 'node:assert/strict';
import {
  isForbiddenPaymentText,
  rankFoodoraDeals,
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
