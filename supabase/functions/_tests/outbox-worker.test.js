// ============================================================================
// outbox-worker: the loop, not the ledger
// ============================================================================
const path = require('path');
const H = require('./harness');

const FN = path.resolve(__dirname, '..', 'outbox-worker', 'index.ts');
const handler = H.load(FN);

const post = (headers = {}) =>
  handler(
    new Request('https://x.supabase.co/functions/v1/outbox-worker', {
      method: 'POST',
      headers: { 'x-chipin-worker-secret': 'shh', ...headers },
    }),
  );

const delivery = (over = {}) => ({
  delivery_id: 'd1',
  event_id: 1,
  event_type: 'contribution.paid',
  aggregate_type: 'contribution',
  aggregate_id: 'c1',
  payload: { amount_minor: 400, total_charge_minor: 443, currency: 'USD' },
  channel: 'email',
  attempts: 1,
  ...over,
});

const rpcs = (name) => H.rpcCalls.filter((c) => c.name === name);

/**
 * Every test gets the same starting point: a valid secret, no holds pending,
 * and a claim queue that always ends with an empty batch so the drain loop
 * terminates. `claims` are the batches before that final empty one.
 */
function setup({ env = {}, claims = [], holds = [], users = {}, db = {} } = {}) {
  H.reset();
  globalThis.__env.WORKER_SECRET = 'shh';
  Object.assign(globalThis.__env, env);
  globalThis.__rpcQueue.claim_outbox = [...claims, []];
  globalThis.__rpcQueue.quotes_needing_session_expiry = [holds];
  globalThis.__users = users;
  Object.assign(globalThis.__db, db);
}

const RESEND = { RESEND_API_KEY: 're_test', EMAIL_FROM: 'chipin@chipin.build' };

async function run() {
  const realFetch = globalThis.fetch;

  // ---------------------------------------------------------------- auth
  H.reset();
  delete globalThis.__env.WORKER_SECRET;
  let res = await post();
  H.check('refuses to run with no secret configured', res.status === 500);

  setup();
  res = await post({ 'x-chipin-worker-secret': 'wrong' });
  H.check('rejects a wrong secret', res.status === 401);

  H.reset();
  res = await handler(new Request('https://x', { method: 'GET' }));
  H.check('rejects GET', res.status === 405);

  // ------------------------------------------ channel scoping and the loop
  setup();
  res = await post();
  let body = await res.json();
  H.check('an empty queue claims once and stops', rpcs('claim_outbox').length === 1);
  H.check(
    'and claims analytics only when nothing else is configured',
    JSON.stringify(body.channels) === JSON.stringify(['analytics']),
    body.channels,
  );
  H.check('and delivers nothing', body.delivered === 0);

  setup({ env: RESEND, claims: [[delivery()]], db: { contributions: { contributor_email: 'sam@example.com', contributor_id: null } } });
  const sent = [];
  globalThis.fetch = async (url, opts) => {
    sent.push({ url, body: JSON.parse(opts.body) });
    return new Response('{"id":"e1"}', { status: 200 });
  };

  res = await post();
  body = await res.json();
  H.check('a configured channel is claimed', rpcs('claim_outbox')[0].args.p_channels.includes('email'));
  H.check('and the batch is sent', sent.length === 1);
  H.check('to the guest address on the row', sent[0].body.to === 'sam@example.com', sent[0].body.to);
  H.check('with the subject for the event', sent[0].body.subject === 'Your chip-in landed');
  H.check('and the amount from the payload', sent[0].body.text.includes('443'));
  H.check('the delivery is completed', rpcs('complete_outbox').length === 1);
  H.check(
    'by the same worker that claimed it',
    rpcs('complete_outbox')[0].args.p_worker === rpcs('claim_outbox')[0].args.p_worker,
  );
  H.check('nothing is failed', rpcs('fail_outbox').length === 0);
  H.check('and the loop stops on the empty batch', rpcs('claim_outbox').length === 2);

  // --------------------------------------------- resolving a signed-in backer
  setup({
    env: RESEND,
    claims: [[delivery()]],
    db: { contributions: { contributor_email: null, contributor_id: 'u1' } },
    users: { u1: 'account@example.com' },
  });
  const sent2 = [];
  globalThis.fetch = async (url, opts) => {
    sent2.push(JSON.parse(opts.body));
    return new Response('{}', { status: 200 });
  };

  await post();
  H.check(
    'a signed-in backer resolves through auth.users',
    sent2[0] && sent2[0].to === 'account@example.com',
    sent2[0] && sent2[0].to,
  );

  // ------------------------------------------------------ permanent failures
  setup({
    env: RESEND,
    claims: [[delivery()]],
    db: { contributions: { contributor_email: null, contributor_id: null } },
  });
  globalThis.__rpcResults.fail_outbox = 'dead';

  res = await post();
  body = await res.json();
  H.check('no recipient is a dead letter, not a retry', rpcs('fail_outbox')[0].args.p_error === 'no_recipient');
  H.check(
    'and it is capped at the attempts already made',
    rpcs('fail_outbox')[0].args.p_max_attempts === 1,
    rpcs('fail_outbox')[0].args.p_max_attempts,
  );
  H.check('reported as dead', body.dead === 1, body);

  // a transient failure gets the full ladder
  setup({
    env: RESEND,
    claims: [[delivery()]],
    db: { contributions: { contributor_email: 'sam@example.com', contributor_id: null } },
  });
  globalThis.__rpcResults.fail_outbox = 'pending';
  globalThis.fetch = async () => new Response('upstream sad', { status: 503 });

  res = await post();
  body = await res.json();
  H.check('a 5xx is retried, not buried', rpcs('fail_outbox')[0].args.p_max_attempts === 8);
  H.check('and counted as a retry', body.retried === 1, body);

  // -------------------------------------------------- analytics is a no-op
  setup({ claims: [[delivery({ channel: 'analytics', event_type: 'contribution.pending' })]] });
  await post();
  H.check('analytics is acknowledged without a network call', rpcs('complete_outbox').length === 1);

  // ----------------------------------------------------------- hold expiry
  setup({
    claims: [],
    holds: [{ contribution_id: 'c1', provider_session_id: 'cs_1', held_seconds: 8000 }],
  });
  globalThis.__existingSession = { id: 'cs_1', status: 'open' };

  res = await post();
  body = await res.json();
  H.check(
    'an open lapsed hold is expired at stripe',
    H.stripeCalls.some((c) => c.kind === 'expire' && c.id === 'cs_1'),
  );
  H.check('and then released in the database', rpcs('expire_contribution')[0].args.p_contribution_id === 'c1');
  H.check(
    'with a deterministic event id',
    rpcs('expire_contribution')[0].args.p_provider_event_id === 'worker:expire:cs_1',
  );
  H.check('counted as expired', body.holds.expired === 1, body.holds);

  // a session that already completed must not be expired under a payment
  setup({
    claims: [],
    holds: [{ contribution_id: 'c1', provider_session_id: 'cs_1', held_seconds: 8000 }],
  });
  globalThis.__existingSession = { id: 'cs_1', status: 'complete' };

  res = await post();
  body = await res.json();
  H.check('a completed session is left alone', !H.stripeCalls.some((c) => c.kind === 'expire'));
  H.check('and is not released', rpcs('expire_contribution').length === 0);
  H.check('counted as skipped', body.holds.skipped === 1, body.holds);

  // already expired at stripe: release without calling expire again
  setup({
    claims: [],
    holds: [{ contribution_id: 'c1', provider_session_id: 'cs_1', held_seconds: 8000 }],
  });
  globalThis.__existingSession = { id: 'cs_1', status: 'expired' };

  await post();
  H.check('an already-expired session is not expired twice', !H.stripeCalls.some((c) => c.kind === 'expire'));
  H.check('but the hold is still released', rpcs('expire_contribution').length === 1);

  // without a stripe key, holds are skipped rather than crashing the drain
  setup();
  delete globalThis.__env.STRIPE_SECRET_KEY;
  res = await post();
  body = await res.json();
  H.check('no stripe key disables hold expiry', body.holds.disabled === true, body.holds);
  H.check('and the drain still succeeds', res.status === 200);

  globalThis.fetch = realFetch;
}

module.exports = { run };
