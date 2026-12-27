// ============================================================================
// refund-execute
// ----------------------------------------------------------------------------
// Pays the refunds that 0033 recorded as debts. A refund stops at
// platform:refunds_pending when it is recorded; this loop is what moves it out.
//
// Same shape as purchase-execute on purpose: the database owns every invariant
// and this file is a loop around one provider call. What the database decides,
// not this file:
//
//   which refund is claimable (exclusive lease, attempts cap, expired leases
//   come back on their own)
//   which refund is payable at all (a debt with no payment reference is not)
//   that settling is idempotent, so a retry of the same debt moves no money
//
// the lease is the only thing standing between us and a double refund. the
// provider will not stop one: localstripe refunds the same payment intent twice
// and answers 200 both times, and stripe's own guard is a per-charge balance
// that a retry after a timeout can still slip past. so two workers claiming the
// same row is the bug that matters, and claim_refunds is where it is prevented.
//
// Invoke on a schedule, e.g. every minute:
//   curl -X POST "$SUPABASE_URL/functions/v1/refund-execute" \
//        -H "x-chipin-worker-secret: $WORKER_SECRET"
// ============================================================================

import { createClient } from 'npm:@supabase/supabase-js@2';
import Stripe from 'npm:stripe@17';

const BATCH = 20;
const LEASE_SECONDS = 120;
const MAX_ATTEMPTS = 3;
const MAX_BATCHES = 5;

type Refund = {
  id: string;
  item_id: string;
  project_id: string;
  currency: string;
  total_charge_minor: number;
  provider_ref: string | null;
  refund_attempts: number;
};

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json' },
  });

Deno.serve(async (req: Request) => {
  if (req.method !== 'POST') return json({ error: 'method_not_allowed' }, 405);

  const workerSecret = Deno.env.get('WORKER_SECRET');
  if (workerSecret && req.headers.get('x-chipin-worker-secret') !== workerSecret) {
    return json({ error: 'forbidden' }, 403);
  }

  const supabase = createClient(
    Deno.env.get('SUPABASE_URL') as string,
    Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') as string,
    { auth: { persistSession: false } },
  );

  const stripeKey = Deno.env.get('STRIPE_SECRET_KEY');
  if (!stripeKey) {
    // No key means no refunds, and saying so beats a worker that spins through
    // leases it cannot honour.
    return json({ error: 'stripe_not_configured' }, 500);
  }

  const stripe = new Stripe(stripeKey, {
    apiVersion: '2024-11-20.acacia',
    httpClient: Stripe.createFetchHttpClient(),
  });

  const worker = `refund-execute:${Deno.env.get('DENO_DEPLOYMENT_ID') ?? 'local'}`;
  const result = {
    claimed: 0,
    settled: 0,
    released: 0,
    errors: [] as string[],
  };

  for (let batch = 0; batch < MAX_BATCHES; batch += 1) {
    const { data, error } = await supabase.rpc('claim_refunds', {
      p_worker: worker,
      p_limit: BATCH,
      p_lease_seconds: LEASE_SECONDS,
      p_max_attempts: MAX_ATTEMPTS,
    });

    if (error) {
      result.errors.push(`claim:${error.message}`);
      break;
    }

    const rows = (data ?? []) as Refund[];
    if (rows.length === 0) break;

    result.claimed += rows.length;

    for (const row of rows) {
      if (!row.provider_ref) {
        // claim_refunds will not hand these out, but a row that loses its
        // reference between claim and here must not be guessed at.
        await release(supabase, row.id, 'no_payment_reference');
        result.released += 1;
        continue;
      }

      const outcome = await refundAtStripe(stripe, row);

      if (!outcome.ok) {
        await release(supabase, row.id, outcome.error);
        result.released += 1;
        result.errors.push(`${row.id}:${outcome.error}`);
        continue;
      }

      const { error: settleError } = await supabase.rpc('settle_refund', {
        p_contribution_id: row.id,
        p_ref: outcome.refund_ref,
      });

      if (settleError) {
        // The money has gone back and the database refused to write it down.
        // Loud, and not released: a retry would refund a second time.
        console.error('settle failed after a refund', row.id, settleError.message);
        result.errors.push(`settle:${row.id}:${settleError.message}`);
        continue;
      }

      result.settled += 1;
    }
  }

  return json(result);
});

type RefundOutcome =
  | { ok: true; refund_ref: string }
  | { ok: false; error: string };

/**
 * Ask stripe to send the money back, once.
 *
 * A charge that has already been refunded is a success, not a failure: it means
 * the money is already back and only the record is missing, which happens when a
 * webhook never arrived. Retrying that forever would leave a debt on the books
 * that we have already paid, so the existing refund is looked up and used as the
 * reference. Everything else is handed back to the queue with its reason.
 */
async function refundAtStripe(stripe: Stripe, row: Refund): Promise<RefundOutcome> {
  try {
    const refund = await stripe.refunds.create({
      payment_intent: row.provider_ref as string,
      amount: row.total_charge_minor,
      metadata: {
        contribution_id: row.id,
        item_id: row.item_id,
        project_id: row.project_id,
      },
    });
    return { ok: true, refund_ref: refund.id };
  } catch (err) {
    const error = err as { code?: string; message?: string };

    if (error.code === 'charge_already_refunded') {
      try {
        const existing = await stripe.refunds.list({
          payment_intent: row.provider_ref as string,
          limit: 1,
        });
        const found = existing.data?.[0];
        if (found?.id) return { ok: true, refund_ref: found.id };
        return { ok: false, error: 'already_refunded_without_a_refund' };
      } catch (listErr) {
        return { ok: false, error: `already_refunded:${String(listErr).slice(0, 160)}` };
      }
    }

    return { ok: false, error: (error.code ?? error.message ?? String(err)).slice(0, 500) };
  }
}

async function release(
  supabase: { rpc: (fn: string, args: Record<string, unknown>) => Promise<{ error: { message: string } | null }> },
  contributionId: string,
  reason: string,
): Promise<void> {
  const { error } = await supabase.rpc('release_refund', {
    p_contribution_id: contributionId,
    p_reason: reason.slice(0, 500),
  });
  if (error) console.error('release failed', contributionId, error.message);
}
