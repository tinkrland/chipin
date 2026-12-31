// ============================================================================
// purchase-execute: the loop, and what it refuses to do
// ----------------------------------------------------------------------------
// the success path needs a vendor credential this repository does not have, so
// what is tested here is the shape of the loop and the honesty of the refusal:
// a worker that cannot buy must release the claim and write nothing.
// ============================================================================
const path = require('path');
const H = require('./harness');

const FN = path.resolve(__dirname, '..', 'purchase-execute', 'index.ts');
const handler = H.load(FN);

const post = (headers = {}) =>
  handler(
    new Request('https://x.supabase.co/functions/v1/purchase-execute', {
      method: 'POST',
      headers: { 'x-chipin-worker-secret': 'shh', ...headers },
    }),
  );

const disbursement = (over = {}) => ({
  id: 'dis-1',
  item_id: 'item-1',
  project_id: 'proj-1',
  destination_kind: 'vendor',
  destination_ref: 'gmicloud',
  amount_minor: 3000,
  currency: 'USD',
  attempts: 1,
  ...over,
});

const plan = (over = {}) => ({
  ok: true,
  reason: null,
  payee_slug: 'gmicloud',
  offer_id: 'offer-1',
  cost_minor: 3000,
  delivered_scaled: 11538,
  unit_label: 'GPU hour',
  unit_scale: 1000,
  ...over,
});

function calls(name) {
  return H.rpcCalls.filter((c) => c.name === name);
}

exports.run = async () => {
  // ---------------------------------------------------------------- guards --
  H.reset();
  globalThis.__env.WORKER_SECRET = 'shh';

  const get = await handler(
    new Request('https://x.supabase.co/functions/v1/purchase-execute', { method: 'GET' }),
  );
  H.check('a GET is refused', get.status === 405, get.status);

  delete globalThis.__env.WORKER_SECRET;
  const unset = await post();
  H.check('an unset secret fails closed', unset.status === 500, unset.status);

  globalThis.__env.WORKER_SECRET = 'shh';
  const wrong = await post({ 'x-chipin-worker-secret': 'nope' });
  H.check('a wrong secret is a 401', wrong.status === 401, wrong.status);

  // ------------------------------------------------------- nothing to claim --
  H.reset();
  globalThis.__env.WORKER_SECRET = 'shh';
  globalThis.__rpcResults = { claim_disbursements: [] };

  const empty = await post();
  const emptyBody = await empty.json();
  H.check('an empty queue claims once and stops', calls('claim_disbursements').length === 1,
    calls('claim_disbursements').length);
  H.check('an empty queue buys nothing', emptyBody.purchased === 0, emptyBody);

  // ------------------------------------------ a plan that cannot be filled ---
  H.reset();
  globalThis.__env.WORKER_SECRET = 'shh';
  globalThis.__rpcQueue = {
    claim_disbursements: [[disbursement()], []],
  };
  globalThis.__rpcResults = {
    plan_disbursement: [plan({ ok: false, reason: 'below_minimum', payee_slug: 'gmicloud' })],
  };

  const below = await post();
  const belowBody = await below.json();
  H.check('a plan below the minimum is released, not failed',
    calls('release_disbursement').length === 1 && calls('fail_disbursement').length === 0,
    { release: calls('release_disbursement').length, fail: calls('fail_disbursement').length });
  H.check('the reason is recorded on the claim',
    calls('release_disbursement')[0]?.args?.p_reason === 'below_minimum',
    calls('release_disbursement')[0]?.args);
  H.check('nothing is bought when the plan fails', belowBody.purchased === 0, belowBody);

  // ------------------------------------------------ no adapter for the payee ---
  H.reset();
  globalThis.__env.WORKER_SECRET = 'shh';
  globalThis.__rpcQueue = {
    claim_disbursements: [[disbursement()], []],
  };
  globalThis.__rpcResults = { plan_disbursement: [plan()], disbursement_adapter: 'gmicloud-issuing' };

  const noAdapter = await post();
  const noAdapterBody = await noAdapter.json();
  H.check('a payee with no adapter is released',
    calls('release_disbursement').length === 1,
    calls('release_disbursement').length);
  H.check('the release names the missing adapter',
    String(calls('release_disbursement')[0]?.args?.p_reason || '').startsWith('adapter_missing:gmicloud-issuing'),
    calls('release_disbursement')[0]?.args);
  H.check('no purchase is recorded without an adapter',
    calls('record_purchase').length === 0,
    calls('record_purchase').length);
  H.check('the empty registry is reported', Array.isArray(noAdapterBody.adapters)
    && noAdapterBody.adapters.length === 0, noAdapterBody.adapters);

  // ------------------------------------------------ a claim error is a stop ---
  H.reset();
  globalThis.__env.WORKER_SECRET = 'shh';
  globalThis.__rpcErrors = { claim_disbursements: { message: 'lease conflict' } };

  const claimError = await post();
  const claimErrorBody = await claimError.json();
  H.check('a claim error stops the loop instead of spinning',
    calls('claim_disbursements').length === 1, calls('claim_disbursements').length);
  H.check('the claim error is reported', claimErrorBody.errors.includes('lease conflict'),
    claimErrorBody.errors);

  // ------------------------------------------- the claim is always the lease ---
  H.reset();
  globalThis.__env.WORKER_SECRET = 'shh';
  globalThis.__rpcQueue = { claim_disbursements: [[disbursement()], []] };
  globalThis.__rpcResults = { plan_disbursement: [plan()], disbursement_adapter: 'gmicloud-issuing' };

  await post();
  const claimArgs = calls('claim_disbursements')[0]?.args;
  H.check('the claim carries a lease and an attempts cap',
    claimArgs?.p_lease_seconds === 300 && claimArgs?.p_max_attempts === 3, claimArgs);
  H.check('the claim names the worker', typeof claimArgs?.p_worker === 'string'
    && claimArgs.p_worker.startsWith('purchase-'), claimArgs?.p_worker);

  H.reset();
};
