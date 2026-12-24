// ============================================================================
// connect-onboarding: the three states, and what it refuses to trust
// ============================================================================

const path = require('path');
const H = require('./harness');

const FN = path.resolve(__dirname, '..', 'connect-onboarding', 'index.ts');
const handler = H.load(FN);

const post = (headers = {}, body = {}) =>
  handler(
    new Request('https://x/connect-onboarding', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...headers },
      body: JSON.stringify(body),
    }),
  );

const calls = (kind) => H.stripeCalls.filter((c) => c.kind === kind);
const rpcs = (name) => H.rpcCalls.filter((c) => c.name === name);

function setup({ profile = null, stripeError = null, loginLinkError = null } = {}) {
  H.reset();
  globalThis.__env.WORKER_SECRET = 'shh';
  globalThis.__env.CHIPIN_SITE_URL = 'https://chipin.test';
  globalThis.__db.profiles = profile;
  globalThis.__stripeError = stripeError;
  globalThis.__loginLinkError = loginLinkError;
  globalThis.__rpcQueue.quotes_needing_session_expiry = [[]];
}

const AUTH = { Authorization: H.jwt('p-1') };

async function run() {
  // 1. no token at all
  setup();
  let r = await post();
  let body = await r.json();
  H.check('refuses an anonymous caller', r.status === 401, r.status);
  H.check('and says why', body.error === 'sign_in_required', body.error);
  H.check('and touches no account', calls('accounts.create').length === 0);

  // 2. no profile row
  setup({ profile: null });
  r = await post(AUTH);
  body = await r.json();
  H.check('needs a profile before an account', r.status === 409, r.status);
  H.check('and creates nothing', calls('accounts.create').length === 0);

  // 3. first run: create, attach, hand back a link
  setup({ profile: { id: 'p-1', handle: 'builder', stripe_connect_id: null, connect_payouts_enabled: false } });
  r = await post(AUTH);
  body = await r.json();
  H.check('first run succeeds', r.status === 200, r.status);
  H.check('and reports the account was created', body.account_created === true);
  H.check('and returns an onboarding link', body.url_kind === 'onboarding', body.url_kind);
  H.check('and the url is the stripe one', String(body.url).includes('connect.stripe.com'), body.url);

  const created = calls('accounts.create');
  H.check('creates exactly one account', created.length === 1, created.length);
  H.check('as an express account', created[0].payload.type === 'express', created[0].payload.type);
  H.check('requesting the transfers capability',
    created[0].payload.capabilities?.transfers?.requested === true,
    JSON.stringify(created[0].payload.capabilities));
  H.check('keyed on the profile so a retry cannot duplicate',
    created[0].opts?.idempotencyKey === 'chipin-connect-p-1', created[0].opts?.idempotencyKey);
  H.check('carries the profile id in metadata',
    created[0].payload.metadata?.chipin_profile_id === 'p-1', created[0].payload.metadata);

  const attach = rpcs('attach_connect_account');
  H.check('attaches the account in the database', attach.length === 1, attach.length);
  H.check('with the id stripe returned',
    attach[0].args.p_account_id === 'acct_created_1', attach[0].args.p_account_id);

  // 4. an existing, unfinished account is reused, never recreated
  setup({ profile: { id: 'p-1', handle: 'builder', stripe_connect_id: 'acct_existing', connect_payouts_enabled: false } });
  r = await post(AUTH);
  body = await r.json();
  H.check('an existing account is reused', r.status === 200 && body.account_created === false);
  H.check('without creating another', calls('accounts.create').length === 0);
  H.check('and still gets a fresh link', body.url_kind === 'onboarding', body.url_kind);
  H.check('pointing at the existing account',
    calls('accountLinks.create')[0].payload.account === 'acct_existing',
    calls('accountLinks.create')[0].payload.account);

  // 5. an onboarded builder gets the dashboard, not onboarding again
  setup({ profile: { id: 'p-1', handle: 'builder', stripe_connect_id: 'acct_existing', connect_payouts_enabled: true } });
  r = await post(AUTH);
  body = await r.json();
  H.check('a finished builder is recognised', body.already_onboarded === true);
  H.check('and sent to their dashboard', body.url_kind === 'express_dashboard', body.url_kind);
  H.check('with no onboarding link minted', calls('accountLinks.create').length === 0);

  // 6. a dashboard that is switched off falls back to the site
  setup({
    profile: { id: 'p-1', handle: 'builder', stripe_connect_id: 'acct_existing', connect_payouts_enabled: true },
    loginLinkError: 'express dashboard disabled',
  });
  r = await post(AUTH);
  body = await r.json();
  H.check('a disabled dashboard still returns a usable url', r.status === 200 && body.url_kind === 'site', body.url_kind);

  // 7. redirects are pinned to our own origin
  setup({ profile: { id: 'p-1', handle: 'builder', stripe_connect_id: 'acct_existing', connect_payouts_enabled: false } });
  await post(AUTH, { return_url: 'https://evil.example/steal', refresh_url: 'https://evil.example/again' });
  const link = calls('accountLinks.create')[0].payload;
  H.check('an off-site return_url is ignored', !link.return_url.includes('evil.example'), link.return_url);
  H.check('an off-site refresh_url is ignored', !link.refresh_url.includes('evil.example'), link.refresh_url);
  H.check('and ours is used instead', link.return_url.startsWith('https://chipin.test'), link.return_url);

  // 8. a same-origin redirect is honoured
  setup({ profile: { id: 'p-1', handle: 'builder', stripe_connect_id: 'acct_existing', connect_payouts_enabled: false } });
  await post(AUTH, { return_url: 'https://chipin.test/dashboard/connect?step=done' });
  H.check('a same-origin return_url is kept',
    calls('accountLinks.create')[0].payload.return_url === 'https://chipin.test/dashboard/connect?step=done',
    calls('accountLinks.create')[0].payload.return_url);

  // 9. a stripe outage
  setup({ profile: { id: 'p-1', handle: 'builder', stripe_connect_id: null, connect_payouts_enabled: false }, stripeError: 'stripe is down' });
  r = await post(AUTH);
  H.check('a stripe outage is a 502', r.status === 502, r.status);

  // 10. an attach failure is surfaced, not swallowed
  setup({ profile: { id: 'p-1', handle: 'builder', stripe_connect_id: null, connect_payouts_enabled: false } });
  globalThis.__rpcError = 'attach_connect_account: boom';
  r = await post(AUTH);
  body = await r.json();
  globalThis.__rpcError = null;
  H.check('a failed attach is reported', r.status === 500 && body.error === 'attach_failed', body.error);
  H.check('and admits the account already exists', body.account_created === true);

  // 11. missing configuration fails loudly
  H.reset();
  delete globalThis.__env.STRIPE_SECRET_KEY;
  globalThis.__db.profiles = { id: 'p-1', stripe_connect_id: null };
  r = await post(AUTH);
  H.check('missing secrets fail loudly', r.status === 500, r.status);

  // 12. wrong method
  H.reset();
  r = await handler(new Request('https://x/connect-onboarding', { method: 'GET' }));
  H.check('GET is refused', r.status === 405, r.status);
}

module.exports = { run };
