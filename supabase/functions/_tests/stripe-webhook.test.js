// ============================================================================
// stripe-webhook: event routing and argument mapping
// ============================================================================

const path = require('path');
const H = require('./harness');
const FN = path.resolve(__dirname, '..', 'stripe-webhook', 'index.ts');

const handler = H.load(FN);
const send = (event, sig = 'good') => {
  globalThis.__nextEvent = event;
  return handler(new Request('https://x/webhook', {
    method: 'POST', headers: { 'stripe-signature': sig }, body: JSON.stringify(event),
  }));
};

const ev = (type, object) => ({ id: 'evt_' + type, type, data: { object } });

async function run() {
  console.log('stripe-webhook');

  // 1. bad signature
  H.reset();
  let r = await send(ev('checkout.session.completed', {}), 'bad');
  H.check('rejects a bad signature with 400', r.status === 400, r.status);
  H.check('and touches nothing', H.rpcCalls.length === 0);

  // 2. paid checkout session credits the contribution
  H.reset();
  r = await send(ev('checkout.session.completed', {
    id: 'cs_1', payment_status: 'paid', amount_total: 800, currency: 'usd',
    payment_intent: 'pi_1', client_reference_id: 'c-1',
    metadata: { contribution_id: 'c-1' },
  }));
  let body = await r.json();
  H.check('paid session returns 200', r.status === 200, r.status);
  H.check('calls apply_payment_event once', H.rpcCalls.length === 1, H.rpcCalls);
  const a = H.rpcCalls[0] || { args: {} };
  H.check('targets the right contribution', a.args.p_contribution_id === 'c-1', a.args);
  H.check('passes the exact captured amount', a.args.p_amount_minor === 800, a.args.p_amount_minor);
  H.check('passes the payment intent as the refund handle', a.args.p_provider_ref === 'pi_1');
  H.check('uses the stripe event id for dedupe', a.args.p_provider_event_id === 'evt_checkout.session.completed');
  H.check('reports applied', body.outcomes[0].applied === true, body);

  // 3. unpaid session is not credited (delayed payment methods)
  H.reset();
  r = await send(ev('checkout.session.completed', {
    id: 'cs_2', payment_status: 'unpaid', amount_total: 800, payment_intent: 'pi_2',
    metadata: { contribution_id: 'c-2' },
  }));
  body = await r.json();
  H.check('unpaid session makes no money call', H.rpcCalls.length === 0, H.rpcCalls);
  H.check('and says why', body.outcomes[0].reason === 'awaiting_payment', body);

  // 4. async success is credited
  H.reset();
  r = await send(ev('checkout.session.async_payment_succeeded', {
    id: 'cs_3', payment_status: 'paid', amount_total: 1250, payment_intent: { id: 'pi_3' },
    metadata: { contribution_id: 'c-3' },
  }));
  H.check('async payment success credits too', H.rpcCalls[0]?.name === 'apply_payment_event');
  H.check('handles an expanded payment_intent object', H.rpcCalls[0]?.args.p_provider_ref === 'pi_3');

  // 5. expired session
  H.reset();
  r = await send(ev('checkout.session.expired', { id: 'cs_4', metadata: { contribution_id: 'c-4' } }));
  H.check('expired checkout calls expire_contribution',
    H.rpcCalls[0]?.name === 'expire_contribution', H.rpcCalls);
  H.check('and does not credit', !H.rpcCalls.some((c) => c.name === 'apply_payment_event'));

  // 6. failed payment
  H.reset();
  r = await send(ev('payment_intent.payment_failed', {
    id: 'pi_5', metadata: { contribution_id: 'c-5' },
    last_payment_error: { code: 'card_declined', decline_code: 'insufficient_funds' },
  }));
  H.check('decline calls record_payment_failure',
    H.rpcCalls[0]?.name === 'record_payment_failure', H.rpcCalls);
  H.check('and forwards the decline code', H.rpcCalls[0]?.args.p_failure_code === 'card_declined');

  // 7. full refund reverses the contribution
  H.reset();
  globalThis.__rpcResults = {
    lookup_contribution: [{ id: 'c-7', status: 'paid' }],
    refund_contribution: { id: 'c-7', status: 'refunded' },
  };
  r = await send(ev('charge.refunded', { id: 'ch_1', refunded: true, payment_intent: 'pi_7' }));
  const names = H.rpcCalls.map((c) => c.name);
  H.check('full refund looks up by payment intent', names.includes('lookup_contribution'), names);
  H.check('then refunds', names.includes('refund_contribution'), names);
  H.check('lookup used the payment ref', H.rpcCalls[0]?.args.p_payment_ref === 'pi_7');

  // 8. partial refund is not a reversal
  H.reset();
  r = await send(ev('charge.refunded', { id: 'ch_2', refunded: false, payment_intent: 'pi_8' }));
  body = await r.json();
  H.check('partial refund refunds nothing', H.rpcCalls.length === 0, H.rpcCalls);
  H.check('and says partial_refund', body.outcomes[0].reason === 'partial_refund');

  // 9. already-refunded is a no-op, not an error
  H.reset();
  globalThis.__rpcResults = { lookup_contribution: [{ id: 'c-9', status: 'refunded' }] };
  r = await send(ev('charge.refunded', { id: 'ch_3', refunded: true, payment_intent: 'pi_9' }));
  body = await r.json();
  H.check('replayed refund returns 200', r.status === 200, r.status);
  H.check('without calling refund again', !H.rpcCalls.some((c) => c.name === 'refund_contribution'));

  // 10. unknown events are acknowledged
  H.reset();
  r = await send(ev('customer.created', { id: 'cus_1' }));
  body = await r.json();
  H.check('unknown event returns 200 so stripe stops retrying', r.status === 200);
  H.check('with ignored_event', body.outcomes[0].reason === 'ignored_event');

  // 11. a database refusal makes stripe retry
  H.reset();
  globalThis.__rpcError = 'boom';
  r = await send(ev('checkout.session.completed', {
    id: 'cs_9', payment_status: 'paid', amount_total: 800, payment_intent: 'pi_x',
    metadata: { contribution_id: 'c-x' },
  }));
  H.check('db error returns 500 for a retry', r.status === 500, r.status);

  // 12. wrong method
  H.reset();
  r = await handler(new Request('https://x/webhook', { method: 'GET' }));
  H.check('GET is refused', r.status === 405);

  // 13. missing signature
  H.reset();
  r = await handler(new Request('https://x/webhook', { method: 'POST', body: '{}' }));
  H.check('missing signature is 400', r.status === 400, r.status);

  // 14. connect onboarding lands through the same verified endpoint
  H.reset();
  globalThis.__db.profiles = { id: 'prof-1' };
  let r14 = await send({
    id: 'evt_acct_1',
    type: 'account.updated',
    data: { object: { id: 'acct_1', charges_enabled: true, payouts_enabled: true } },
  });
  let body14 = await r14.json();
  let acct = H.rpcCalls.filter((c) => c.name === 'set_connect_account');
  H.check('account.updated is applied', body14.outcomes[0].applied === true);
  H.check('and mirrors payouts as enabled', body14.outcomes[0].reason === 'payouts_enabled');
  H.check('by profile id, not metadata', acct[0]?.args.p_profile_id === 'prof-1');
  H.check('with the account id', acct[0]?.args.p_account_id === 'acct_1');
  H.check('and both flags', acct[0]?.args.p_payouts_enabled === true && acct[0]?.args.p_charges_enabled === true);

  H.reset();
  globalThis.__db.profiles = { id: 'prof-1' };
  let r15 = await send({
    id: 'evt_acct_2',
    type: 'account.updated',
    data: { object: { id: 'acct_1', charges_enabled: true, payouts_enabled: false } },
  });
  let body15 = await r15.json();
  H.check('a disabled account reports payouts_disabled', body15.outcomes[0].reason === 'payouts_disabled');

  H.reset();
  globalThis.__db.profiles = null;
  let r16 = await send({
    id: 'evt_acct_3',
    type: 'account.updated',
    data: { object: { id: 'acct_unknown', payouts_enabled: true } },
  });
  let body16 = await r16.json();
  H.check('an unknown account is not applied', body16.outcomes[0].applied === false);
  H.check('and says why', body16.outcomes[0].reason === 'unknown_account');
  H.check('and writes nothing', H.rpcCalls.filter((c) => c.name === 'set_connect_account').length === 0);

}

module.exports = { run };
