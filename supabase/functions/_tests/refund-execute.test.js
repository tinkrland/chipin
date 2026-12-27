// ============================================================================
// refund-execute: the loop, and what it refuses to do
// ----------------------------------------------------------------------------
// the point of these assertions is the two failures that cost real money: paying
// the same debt twice, and claiming a debt that is already paid.
//
// what is not tested here is stripe's own behaviour. the wire shape (payment
// intent plus amount, an `re_` back) was checked against localstripe, which
// answers 200 for a second refund of the same intent and therefore proves the
// lease, not the provider, is what prevents a double refund.
// ============================================================================
const path = require('path');
const H = require('./harness');

const FN = path.resolve(__dirname, '..', 'refund-execute', 'index.ts');
const handler = H.load(FN);

const post = (headers = {}) =>
  handler(
    new Request('https://x.supabase.co/functions/v1/refund-execute', {
      method: 'POST',
      headers: { 'x-chipin-worker-secret': 'shh', ...headers },
    }),
  );

const refund = (over = {}) => ({
  id: 'con-1',
  item_id: 'item-1',
  project_id: 'proj-1',
  currency: 'USD',
  total_charge_minor: 1040,
  provider_ref: 'pi_1',
  refund_attempts: 1,
  ...over,
});

const calls = (name) => H.rpcCalls.filter((c) => c.name === name);
const stripeCalls = (kind) => H.stripeCalls.filter((c) => c.kind === kind);

exports.run = async () => {
  // ---------------------------------------------------------------- guards --
  H.reset();
  globalThis.__env.WORKER_SECRET = 'shh';

  const get = await handler(
    new Request('https://x.supabase.co/functions/v1/refund-execute', { method: 'GET' }),
  );
  H.check('a GET is refused', get.status === 405, get.status);

  const noSecret = await handler(
    new Request('https://x.supabase.co/functions/v1/refund-execute', { method: 'POST' }),
  );
  H.check('a missing worker secret is refused', noSecret.status === 403, noSecret.status);

  delete globalThis.__env.WORKER_SECRET;

  H.reset();
  delete globalThis.__env.STRIPE_SECRET_KEY;
  const noStripe = await post();
  H.check(
    'no stripe key is refused rather than leased',
    noStripe.status === 500 && calls('claim_refunds').length === 0,
    `${noStripe.status} / ${calls('claim_refunds').length} claims`,
  );

  // ------------------------------------------------------------ empty queue --
  H.reset();
  globalThis.__env.STRIPE_SECRET_KEY = 'sk_test_x';
  globalThis.__rpcQueue = { claim_refunds: [[]] };

  const empty = await post();
  const emptyBody = await empty.json();
  H.check(
    'an empty queue stops the loop',
    emptyBody.claimed === 0 && emptyBody.settled === 0,
    JSON.stringify(emptyBody),
  );
  H.check(
    'the claim carries the lease, the cap and the worker name',
    calls('claim_refunds').length === 1 &&
      calls('claim_refunds')[0].args.p_lease_seconds === 120 &&
      calls('claim_refunds')[0].args.p_max_attempts === 3 &&
      String(calls('claim_refunds')[0].args.p_worker).startsWith('refund-execute'),
    JSON.stringify(calls('claim_refunds')[0]?.args),
  );

  // -------------------------------------------------------------- happy path --
  H.reset();
  globalThis.__nextRefundId = 're_paid_1';
  globalThis.__rpcQueue = { claim_refunds: [[refund()], []] };

  const ok = await post();
  const okBody = await ok.json();

  H.check('one debt settled', okBody.settled === 1 && okBody.released === 0, JSON.stringify(okBody));

  const created = stripeCalls('refunds.create')[0];
  H.check(
    'stripe is asked for the payment intent and the gross',
    created?.payload?.payment_intent === 'pi_1' && created?.payload?.amount === 1040,
    JSON.stringify(created?.payload),
  );
  H.check(
    'the refund carries the contribution so it can be traced back',
    created?.payload?.metadata?.contribution_id === 'con-1',
    JSON.stringify(created?.payload?.metadata),
  );

  const settled = calls('settle_refund');
  H.check(
    'the settle names the refund stripe returned',
    settled.length === 1 && settled[0].args.p_ref === 're_paid_1',
    JSON.stringify(settled[0]?.args),
  );
  H.check('nothing was released', calls('release_refund').length === 0);

  // ------------------------------------------------------- stripe says no --
  H.reset();
  globalThis.__refundError = { code: 'card_declined', message: 'declined' };
  globalThis.__rpcQueue = { claim_refunds: [[refund()], []] };

  const declined = await post();
  const declinedBody = await declined.json();

  H.check(
    'a failed refund is released, not settled',
    declinedBody.released === 1 && declinedBody.settled === 0 && calls('settle_refund').length === 0,
    JSON.stringify(declinedBody),
  );
  H.check(
    'the release carries the reason stripe gave',
    calls('release_refund')[0]?.args?.p_reason === 'card_declined',
    JSON.stringify(calls('release_refund')[0]?.args),
  );

  // --------------------------------------- already refunded is a success --
  // the money is already back and only the record is missing, which happens
  // when a webhook never arrived. retrying it forever would leave a debt on the
  // books that we have already paid.
  H.reset();
  globalThis.__refundError = { code: 'charge_already_refunded', message: 'already refunded' };
  globalThis.__existingRefunds = [{ id: 're_from_before' }];
  globalThis.__rpcQueue = { claim_refunds: [[refund()], []] };

  const already = await post();
  const alreadyBody = await already.json();

  H.check(
    'an already refunded charge settles with the existing refund',
    alreadyBody.settled === 1 && calls('release_refund').length === 0,
    JSON.stringify(alreadyBody),
  );
  H.check(
    'and the reference is the refund that already exists',
    calls('settle_refund')[0]?.args?.p_ref === 're_from_before',
    JSON.stringify(calls('settle_refund')[0]?.args),
  );
  H.check(
    'the lookup is scoped to this payment intent',
    stripeCalls('refunds.list')[0]?.payload?.payment_intent === 'pi_1',
    JSON.stringify(stripeCalls('refunds.list')[0]?.payload),
  );

  // --------------------------------- already refunded but nothing found --
  H.reset();
  globalThis.__refundError = { code: 'charge_already_refunded', message: 'already refunded' };
  globalThis.__existingRefunds = [];
  globalThis.__rpcQueue = { claim_refunds: [[refund()], []] };

  const orphan = await post();
  const orphanBody = await orphan.json();
  H.check(
    'already refunded with no refund found is released, not settled',
    orphanBody.released === 1 && orphanBody.settled === 0,
    JSON.stringify(orphanBody),
  );

  // ------------------------------------------- the settle write can fail --
  // the money moved and the database refused to write it. this must not release:
  // a retry would refund a second time, so it goes to a human.
  H.reset();
  globalThis.__rpcErrors = { settle_refund: { message: 'db down' } };
  globalThis.__rpcQueue = { claim_refunds: [[refund()], []] };

  const settleFail = await post();
  const settleFailBody = await settleFail.json();
  H.check(
    'a failed settle is not released',
    settleFailBody.released === 0 && calls('release_refund').length === 0,
    JSON.stringify(settleFailBody),
  );
  H.check(
    'and it is reported',
    settleFailBody.errors.some((e) => e.startsWith('settle:con-1')),
    JSON.stringify(settleFailBody.errors),
  );

  // ------------------------------------------------- a claim can fail --
  H.reset();
  globalThis.__rpcErrors = { claim_refunds: { message: 'db down' } };

  const claimFail = await post();
  const claimFailBody = await claimFail.json();
  H.check(
    'a failed claim stops the loop without inventing work',
    claimFailBody.claimed === 0 &&
      claimFailBody.errors.some((e) => e.startsWith('claim:')) &&
      stripeCalls('refunds.create').length === 0,
    JSON.stringify(claimFailBody),
  );

  H.reset();
};
