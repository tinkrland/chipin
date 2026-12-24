// ============================================================================
// stripe-checkout: validation, idempotent reuse, and the session payload
// ============================================================================

const path = require('path');
const H = require('./harness');
const FN = path.resolve(__dirname, '..', 'stripe-checkout', 'index.ts');
const handler = H.load(FN);

const post = (body, headers = {}) => handler(new Request('https://x/checkout', {
  method: 'POST', headers: { 'content-type': 'application/json', ...headers }, body: JSON.stringify(body),
}));

const CID = '11111111-2222-3333-4444-555555555555';
const future = (min) => new Date(Date.now() + min * 60000).toISOString();

function seed(over = {}) {
  globalThis.__db = {
    contributions: {
      id: CID, status: 'pending', amount_minor: 1000, fee_cover_minor: 0,
      total_charge_minor: 1000, currency: 'USD', qty_scaled: 2500,
      quote_expires_at: future(30), provider_session_id: null, contributor_id: null,
      project_id: 'p-1', item_id: 'i-1', ...over,
    },
    resource_items: { title: 'H100 training hours', unit_label: 'GPU hour', unit_scale: 1000, project_id: 'p-1' },
    projects: { title: 'Weekend GPU run' },
  };
  globalThis.__nextSession = { id: 'cs_test_1', url: 'https://checkout.stripe.com/c/pay/cs_test_1', status: 'open' };
}

async function run() {
  console.log('stripe-checkout');

  H.reset(); seed();
  let r = await post({ contribution_id: 'nope' });
  H.check('rejects a malformed id', r.status === 400, r.status);

  H.reset(); globalThis.__db = { contributions: null };
  r = await post({ contribution_id: CID });
  H.check('unknown contribution is 404', r.status === 404, r.status);

  H.reset(); seed({ contributor_id: 'u-1' });
  r = await post({ contribution_id: CID }, { authorization: H.jwt('u-2') });
  H.check('a stranger cannot pay for a signed-in backer\'s contribution', r.status === 403, r.status);
  H.check('and no session is created', H.stripeCalls.length === 0);

  H.reset(); seed({ contributor_id: 'u-1' });
  r = await post({ contribution_id: CID }, { authorization: H.jwt('u-1') });
  H.check('the owner of the contribution can pay', r.status === 200, r.status);

  H.reset(); seed({ status: 'paid' });
  r = await post({ contribution_id: CID });
  H.check('an already-paid contribution is refused', r.status === 409, r.status);

  // existing open session is reused, never duplicated
  H.reset(); seed({ provider_session_id: 'cs_old' });
  globalThis.__existingSession = { id: 'cs_old', status: 'open', url: 'https://checkout.stripe.com/c/pay/cs_old' };
  r = await post({ contribution_id: CID });
  let body = await r.json();
  H.check('an open session is reused', body.reused === true, body);
  H.check('and no second session is created', !H.stripeCalls.some((c) => c.kind === 'create'), H.stripeCalls);

  H.reset(); seed({ provider_session_id: 'cs_old' });
  globalThis.__existingSession = { id: 'cs_old', status: 'expired', url: null };
  r = await post({ contribution_id: CID });
  H.check('a dead session is reported, not recreated', r.status === 409, r.status);

  H.reset(); seed({ quote_expires_at: future(-1) });
  r = await post({ contribution_id: CID });
  body = await r.json();
  H.check('an expired quote cannot be paid', r.status === 409 && body.error === 'quote_expired', body);

  // happy path
  H.reset(); seed();
  r = await post({ contribution_id: CID });
  body = await r.json();
  H.check('returns a checkout url', r.status === 200 && body.url === globalThis.__nextSession.url, body);
  const create = H.stripeCalls.find((c) => c.kind === 'create');
  H.check('creates exactly one session', H.stripeCalls.filter((c) => c.kind === 'create').length === 1);
  H.check('charges the contribution amount, not a client value', create?.payload.line_items[0].price_data.unit_amount === 1000);
  H.check('one line item when there is no fee cover', create?.payload.line_items.length === 1);
  H.check('lowercases the currency for stripe', create?.payload.line_items[0].price_data.currency === 'usd');
  H.check('is a payment, not a subscription', create?.payload.mode === 'payment');
  H.check('carries the contribution id in metadata', create?.payload.metadata.contribution_id === CID);
  H.check('carries it onto the payment intent for refunds', create?.payload.payment_intent_data.metadata.contribution_id === CID);
  H.check('uses a per-contribution idempotency key', create?.opts.idempotencyKey === `chipin-session-${CID}`, create?.opts);
  H.check('formats 2500 milli-units as 2.5', /2\.5 GPU hour/.test(create?.payload.line_items[0].price_data.product_data.description), create?.payload.line_items[0].price_data.product_data);
  H.check('attaches the session in the database',
    H.rpcCalls[0]?.name === 'attach_provider_session' && H.rpcCalls[0].args.p_session_id === 'cs_test_1', H.rpcCalls);

  // stripe's 30-minute floor must not be violated
  H.reset(); seed({ quote_expires_at: future(5) });
  r = await post({ contribution_id: CID });
  const c2 = H.stripeCalls.find((c) => c.kind === 'create');
  const nowSec = Math.floor(Date.now() / 1000);
  H.check('clamps expires_at above stripe\'s 30 minute floor',
    c2?.payload.expires_at >= nowSec + 30 * 60, c2?.payload.expires_at - nowSec);
  H.check('and below the 24 hour ceiling', c2?.payload.expires_at <= nowSec + 24 * 60 * 60);

  // redirect allowlisting
  H.reset(); seed();
  r = await post({ contribution_id: CID, success_url: 'https://evil.example/steal' });
  const c3 = H.stripeCalls.find((c) => c.kind === 'create');
  H.check('refuses an off-site success_url', c3?.payload.success_url.startsWith('https://chipin.build'), c3?.payload.success_url);
  H.check('keeps the session id template', c3?.payload.success_url.includes('{CHECKOUT_SESSION_ID}'));

  H.reset(); seed();
  r = await post({ contribution_id: CID, success_url: 'https://chipin.build/thanks' });
  const c4 = H.stripeCalls.find((c) => c.kind === 'create');
  H.check('allows a same-origin success_url', c4?.payload.success_url === 'https://chipin.build/thanks', c4?.payload.success_url);

  // the fee cover is charged, and shown as its own line
  H.reset(); seed({ amount_minor: 400, fee_cover_minor: 43, total_charge_minor: 443 });
  r = await post({ contribution_id: CID });
  const cov = H.stripeCalls.find((c) => c.kind === 'create');
  const lines = cov?.payload.line_items ?? [];
  H.check('a covered contribution is two line items', lines.length === 2, lines.length);
  H.check('the units line stays at the funded value', lines[0]?.price_data.unit_amount === 400, lines[0]);
  H.check('the cover gets its own line', lines[1]?.price_data.unit_amount === 43, lines[1]);
  H.check('the lines sum to the stored total',
    lines.reduce((n, l) => n + l.price_data.unit_amount, 0) === 443);
  H.check('and the cover is labelled', /processing/i.test(lines[1]?.price_data.product_data.name ?? ''));
  H.check('the total is in metadata', cov?.payload.metadata.total_charge_minor === '443');

  // a row whose parts disagree with its generated total is refused, not guessed at
  H.reset(); seed({ amount_minor: 400, fee_cover_minor: 43, total_charge_minor: 999 });
  r = await post({ contribution_id: CID });
  body = await r.json();
  H.check('an inconsistent total is refused', r.status === 500 && body.error === 'contribution_inconsistent', body);
  H.check('and no session is created', !H.stripeCalls.some((c) => c.kind === 'create'));

  // failure and config paths
  H.reset(); seed(); globalThis.__createThrows = true;
  r = await post({ contribution_id: CID });
  H.check('a stripe outage is a 502', r.status === 502, r.status);

  H.reset(); seed(); globalThis.__env = {};
  r = await post({ contribution_id: CID });
  H.check('missing secrets fail loudly', r.status === 500, r.status);

  H.reset(); seed();
  r = await handler(new Request('https://x/checkout', { method: 'OPTIONS' }));
  H.check('answers CORS preflight', r.status === 200, r.status);

  // ---------------------------------------------------------------- guard ----
  const realFetch = globalThis.fetch;

  // the address limit
  H.reset(); seed();
  globalThis.__rpcResults.consume_ip_limit = 0;
  r = await post({ contribution_id: CID }, { 'x-forwarded-for': '203.0.113.9' });
  const limited = await r.json();
  H.check('an address over its limit is 429', r.status === 429, r.status);
  H.check('and says how long to wait', limited.retry_after_seconds === 3600, limited);
  H.check('and sets Retry-After', r.headers.get('retry-after') === '3600');
  H.check('without creating a session', H.stripeCalls.length === 0, H.stripeCalls.length);

  // under the limit, and the key is the client hop, not the proxy
  H.reset(); seed();
  globalThis.__rpcResults.consume_ip_limit = 3;
  r = await post({ contribution_id: CID }, { 'x-forwarded-for': '203.0.113.9, 10.0.0.1, 10.0.0.2' });
  H.check('a request under the limit proceeds', r.status === 200, r.status);
  const limitCall = H.rpcCalls.find((c) => c.name === 'consume_ip_limit');
  H.check('counted against the first hop only', limitCall?.args.p_ip === '203.0.113.9', limitCall?.args);
  H.check('under its own action', limitCall?.args.p_action === 'stripe_checkout', limitCall?.args);

  // no address at all: the identity limits still apply, so this is not a block
  H.reset(); seed();
  r = await post({ contribution_id: CID });
  H.check('a request with no address still works', r.status === 200, r.status);
  H.check('and is not counted against an address',
    !H.rpcCalls.some((c) => c.name === 'consume_ip_limit'));

  // the guard failing is not a free pass
  H.reset(); seed();
  globalThis.__rpcError = 'boom';
  r = await post({ contribution_id: CID }, { 'x-forwarded-for': '203.0.113.9' });
  H.check('an unavailable guard is 503', r.status === 503, r.status);
  globalThis.__rpcError = null;

  // the captcha
  H.reset(); seed();
  globalThis.__env.CAPTCHA_SECRET = 'secret';
  r = await post({ contribution_id: CID });
  const noToken = await r.json();
  H.check('a missing captcha token is 403', r.status === 403, r.status);
  H.check('and says why', noToken.reason === 'captcha_missing', noToken);

  H.reset(); seed();
  globalThis.__env.CAPTCHA_SECRET = 'secret';
  globalThis.fetch = async () => ({ ok: true, json: async () => ({ success: true }) });
  r = await post({ contribution_id: CID, captcha_token: 'tok' });
  H.check('a solved captcha proceeds', r.status === 200, r.status);

  H.reset(); seed();
  globalThis.__env.CAPTCHA_SECRET = 'secret';
  globalThis.fetch = async () => ({ ok: true, json: async () => ({ success: false }) });
  r = await post({ contribution_id: CID, captcha_token: 'tok' });
  const failed = await r.json();
  H.check('a rejected captcha is 403', r.status === 403, r.status);
  H.check('and says why', failed.reason === 'captcha_failed', failed);

  H.reset(); seed();
  globalThis.__env.CAPTCHA_SECRET = 'secret';
  globalThis.fetch = async () => { throw new Error('network'); };
  r = await post({ contribution_id: CID, captcha_token: 'tok' });
  const down = await r.json();
  H.check('a captcha outage is not a free pass', r.status === 403, r.status);
  H.check('and is reported as unreachable', down.reason === 'captcha_unreachable', down);

  globalThis.fetch = realFetch;

}

module.exports = { run };
