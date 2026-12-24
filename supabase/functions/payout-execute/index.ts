// ============================================================================
// payout-execute
// ----------------------------------------------------------------------------
// Moves money out. Invoked by a scheduler with WORKER_SECRET.
//
// The rule this file exists to honour: the database decides what is payable,
// this function only carries it out. It never computes a balance, never trusts
// a caller, and never books a settlement itself. Every write goes through a
// database function that enforces its own invariants.
//
// Retry policy, deliberately split:
//   * transient (network, 5xx, rate limit) -> leave the row locked and say
//     nothing. The claim lock expires and the next run picks it up again.
//   * permanent (bad account, closed account, invalid amount) -> fail the
//     payout, which returns the money to the project's available balance so
//     the builder can request it again.
// ============================================================================

import Stripe from 'npm:stripe@17';
import { createClient } from 'npm:@supabase/supabase-js@2';

type Claimed = {
  payout_id: string;
  project_id: string;
  amount_minor: number;
  currency: string;
  connect_account_id: string | null;
};

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json' },
  });
}

/**
 * A permanent failure means retrying the same request will fail the same way.
 * Anything else is treated as transient and left to the lock TTL.
 */
function isPermanent(err: unknown): boolean {
  const e = err as { type?: string; code?: string; statusCode?: number };
  if (e?.statusCode && e.statusCode >= 500) return false;
  if (e?.type === 'StripeConnectionError' || e?.type === 'StripeAPIError') return false;
  if (e?.type === 'StripeRateLimitError') return false;
  return true;
}

Deno.serve(async (req: Request): Promise<Response> => {
  if (req.method !== 'POST') return json({ error: 'method_not_allowed' }, 405);

  const secret = Deno.env.get('WORKER_SECRET');
  if (!secret) {
    console.error('WORKER_SECRET is not set, refusing to run');
    return json({ error: 'worker_secret_not_configured' }, 500);
  }
  if (req.headers.get('x-chipin-worker-secret') !== secret) {
    return json({ error: 'unauthorized' }, 401);
  }

  const stripeKey = Deno.env.get('STRIPE_SECRET_KEY');
  if (!stripeKey) {
    console.error('STRIPE_SECRET_KEY is not set, cannot transfer');
    return json({ error: 'stripe_not_configured' }, 500);
  }

  const stripe = new Stripe(stripeKey, { httpClient: Stripe.createFetchHttpClient() });
  const supabase = createClient(
    Deno.env.get('SUPABASE_URL') ?? '',
    Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '',
  );

  const worker = `payout-${crypto.randomUUID()}`;
  const summary = { claimed: 0, paid: 0, failed: 0, deferred: 0, errors: [] as string[] };

  const { data: batch, error: claimError } = await supabase.rpc('claim_payouts', {
    p_worker: worker,
    p_limit: 20,
    p_lock_seconds: 120,
  });

  if (claimError) {
    console.error('claim_payouts failed', claimError.message);
    return json({ error: 'claim_failed', detail: claimError.message }, 500);
  }

  for (const payout of (batch ?? []) as Claimed[]) {
    summary.claimed += 1;

    if (!payout.connect_account_id) {
      // Nothing to transfer to. Permanent: the builder has to onboard.
      summary.failed += 1;
      summary.errors.push(`payout:${payout.payout_id}:no_connect_account`);
      await supabase.rpc('fail_payout', {
        p_payout_id: payout.payout_id,
        p_reason: 'no_connect_account',
      });
      continue;
    }

    try {
      const transfer = await stripe.transfers.create(
        {
          amount: payout.amount_minor,
          currency: payout.currency.toLowerCase(),
          destination: payout.connect_account_id,
          transfer_group: `payout:${payout.payout_id}`,
          metadata: { payout_id: payout.payout_id, project_id: payout.project_id },
        },
        // The same payout id can never create two transfers, whatever happens
        // between here and the confirm call.
        { idempotencyKey: `chipin-payout-${payout.payout_id}` },
      );

      const { error } = await supabase.rpc('confirm_payout', {
        p_payout_id: payout.payout_id,
        p_provider: 'stripe',
        p_provider_transfer_id: transfer.id,
      });

      if (error) {
        // The money moved but the books did not record it. Loud, not silent:
        // a human has to reconcile this, and the transfer id is in the log.
        summary.errors.push(`payout:${payout.payout_id}:confirm_failed:${error.message}`);
        console.error('transfer created but confirm_payout failed', {
          payout_id: payout.payout_id,
          transfer_id: transfer.id,
          error: error.message,
        });
        continue;
      }

      summary.paid += 1;
    } catch (err) {
      const message = err instanceof Error ? err.message : String(err);

      if (isPermanent(err)) {
        summary.failed += 1;
        summary.errors.push(`payout:${payout.payout_id}:${message}`);
        await supabase.rpc('fail_payout', {
          p_payout_id: payout.payout_id,
          p_reason: message.slice(0, 200),
        });
      } else {
        // Leave it locked. When the lock lapses it is claimable again.
        summary.deferred += 1;
        summary.errors.push(`payout:${payout.payout_id}:deferred:${message}`);
      }
    }
  }

  return json({ worker, ...summary });
});
