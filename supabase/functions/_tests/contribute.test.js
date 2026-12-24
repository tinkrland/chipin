// ============================================================================
// contribute: the guest door
// ----------------------------------------------------------------------------
// The point of this function is that it is the only caller able to supply an
// actor, so the tests care most about two things: that the guard runs before
// anything is written, and that the actor always comes from a verified token
// rather than from the body.
// ============================================================================

const path = require('path');
const H = require('./harness');
const FN = path.resolve(__dirname, '..', 'contribute', 'index.ts');
const handler = H.load(FN);

// The platform always supplies the forwarded header, so the default carries
// one; tests that care about its absence pass it explicitly as ''.
const post = (body, headers = {}) =>
  handler(new Request('https://x/contribute', {
    method: 'POST',
    headers: {
      'content-type': 'application/json',
      'x-forwarded-for': '203.0.113.7, 10.0.0.1',
      ...headers,
    },
    body: typeof body === 'string' ? body : JSON.stringify(body),
  }));

const ITEM = '11111111-2222-3333-4444-555555555555';
const base = {
  item_id: ITEM,
  qty_scaled: 1000,
  idempotency_key: 'key-gateway-0001',
  contributor_email: 'guest@example.com',
};

const rpcNames = () => H.rpcCalls.map((c) => c.name);
const callOf = (name) => H.rpcCalls.find((c) => c.name === name);

async function run() {
  // ------------------------------------------------------------- transport --
  H.reset();
  H.check('OPTIONS preflight is allowed', (await handler(new Request('https://x/contribute', { method: 'OPTIONS' }))).status === 200);

  H.reset();
  H.check('GET is refused', (await handler(new Request('https://x/contribute'))).status === 405);

  H.reset();
  H.check('malformed json is refused', (await post('{nope')).status === 400);

  H.reset();
  H.check('missing env is reported, not guessed', (await (async () => {
    globalThis.__env.SUPABASE_SERVICE_ROLE_KEY = undefined;
    return post(base);
  })()).status === 500);

  // ------------------------------------------------------------ validation --
  const invalid = [
    ['bad item id', { ...base, item_id: 'not-a-uuid' }, 'invalid_item_id'],
    ['zero quantity', { ...base, qty_scaled: 0 }, 'invalid_qty_scaled'],
    ['fractional quantity', { ...base, qty_scaled: 1.5 }, 'invalid_qty_scaled'],
    ['quantity as string', { ...base, qty_scaled: '1000' }, 'invalid_qty_scaled'],
    ['short idempotency key', { ...base, idempotency_key: 'short' }, 'invalid_idempotency_key'],
    ['bad email', { ...base, contributor_email: 'nope' }, 'invalid_contributor_email'],
    ['long message', { ...base, message: 'x'.repeat(501) }, 'invalid_message'],
  ];

  for (const [label, body, expected] of invalid) {
    H.reset();
    const res = await post(body);
    const json = await res.json();
    H.check(`${label} is a 400 ${expected}`, res.status === 400 && json.error === expected);
  }

  // A string "false" would be truthy in the database, so this must not pass.
  H.reset();
  H.check('string booleans are refused, not coerced', (await post({ ...base, is_anonymous: 'false' })).status === 400);

  H.reset();
  H.check('cover_fees as a string is refused', (await post({ ...base, cover_fees: 'true' })).status === 400);

  // ----------------------------------------------------------------- guard --
  H.reset();
  globalThis.__env.CAPTCHA_SECRET = 'secret';
  let res = await post(base);
  let json = await res.json();
  H.check('a configured captcha without a token is refused', res.status === 403 && json.reason === 'captcha_missing');
  H.check('and nothing was written', rpcNames().every((n) => n !== 'start_contribution_for'));

  H.reset();
  globalThis.__env.CAPTCHA_SECRET = 'secret';
  res = await post({ ...base, captcha_token: 'tok' });
  H.check('a token that fails verification is refused', res.status === 403);

  H.reset();
  globalThis.__rpcResults = { consume_ip_limit: 0 };
  res = await post(base);
  H.check('an exhausted ip budget is a 429', res.status === 429);
  H.check('and carries Retry-After', res.headers.get('Retry-After') === '3600');
  H.check('and never reaches the write', rpcNames().every((n) => n !== 'start_contribution_for'));

  H.reset();
  globalThis.__rpcError = 'boom';
  H.check('an unavailable limit RPC is a 503, not a free pass', (await post(base)).status === 503);

  H.reset();
  await post(base);
  H.check('the ip budget is keyed on the first forwarded hop, not the proxy chain',
    callOf('consume_ip_limit').args.p_ip === '203.0.113.7');
  H.check('the guard runs before the write',
    rpcNames().indexOf('consume_ip_limit') < rpcNames().indexOf('start_contribution_for'));

  H.reset();
  res = await post(base, { 'x-forwarded-for': '' });
  H.check('with no address only the ip limit is skipped', res.status === 201 &&
    rpcNames().every((n) => n !== 'consume_ip_limit'));

  // -------------------------------------------------------------- identity --
  H.reset();
  res = await post({ ...base, contributor_email: null });
  json = await res.json();
  H.check('a guest with no email cannot be scoped', res.status === 400 && json.error === 'email_required');

  H.reset();
  res = await post(base, { authorization: 'Bearer not-a-jwt' });
  H.check('an unverifiable token is a 401', res.status === 401);

  H.reset();
  globalThis.__tokenRejected = true;
  res = await post(base, { authorization: H.jwt('aaaaaaaa-1111-1111-1111-111111111111') });
  H.check('a rejected token is a 401 even if it looks well formed', res.status === 401);

  H.reset();
  res = await post(base, { authorization: H.jwt('aaaaaaaa-1111-1111-1111-111111111111') });
  json = await res.json();
  H.check('a verified caller becomes the actor',
    res.status === 201 && callOf('start_contribution_for').args.p_actor === 'aaaaaaaa-1111-1111-1111-111111111111');

  H.reset();
  res = await post(base);
  H.check('a guest arrives with a null actor',
    res.status === 201 && callOf('start_contribution_for').args.p_actor === null);

  // The body must never be able to choose the actor.
  H.reset();
  res = await post({ ...base, p_actor: 'aaaaaaaa-1111-1111-1111-111111111111' });
  H.check('a body-supplied actor is ignored',
    callOf('start_contribution_for').args.p_actor === null);

  // ---------------------------------------------------------------- output --
  H.reset();
  globalThis.__rpcResults = {
    start_contribution_for: [{
      id: 'c-1', status: 'pending', item_id: ITEM, qty_scaled: 1000,
      amount_minor: 1000, fee_cover_minor: 0, total_charge_minor: 1000,
      currency: 'USD', quote_expires_at: '2026-12-24T19:00:00Z',
      contributor_email: 'guest@example.com', contributor_scope: 'guest@example.com',
      contributor_id: null,
    }],
  };
  res = await post(base);
  json = await res.json();
  H.check('the created contribution is a 201', res.status === 201);
  H.check('only the backer-facing fields come back',
    Object.keys(json.contribution).sort().join(',') ===
    'amount_minor,currency,fee_cover_minor,id,item_id,qty_scaled,quote_expires_at,status,total_charge_minor');
  H.check('no email or scope leaks back', !JSON.stringify(json).includes('guest@example.com'));

  // ------------------------------------------------------------- refusals ---
  const refusals = [
    ['42501 profile missing', '42501', 403],
    ['53400 too many checkouts', '53400', 429],
    ['22023 invalid quote', '22023', 400],
    ['P0002 item missing', 'P0002', 404],
  ];

  for (const [label, code, expected] of refusals) {
    H.reset();
    globalThis.__rpcErrors = {
      start_contribution_for: { code, message: 'the item is not accepting contributions' },
    };
    const r = await post(base);
    H.check(`${label} maps to ${expected}`, r.status === expected);
  }

  H.reset();
  globalThis.__rpcErrors = { start_contribution_for: { message: 'connection reset by peer' } };
  res = await post(base);
  json = await res.json();
  H.check('an unknown failure is a 500 with no internal detail', res.status === 500 && json.error === 'contribution_failed');
  H.check('and the raw message is not echoed', !JSON.stringify(json).includes('connection reset'));

}

module.exports = { run };

// Allow `node contribute.test.js` on its own.
if (require.main === module) {
  run().then(() => {
    const { pass, fail } = H.summary();
    console.log(`${pass} passed, ${fail} failed`);
    process.exit(fail ? 1 : 0);
  });
}
