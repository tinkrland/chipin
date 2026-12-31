// ============================================================================
// purchase-execute
// ----------------------------------------------------------------------------
// Turns a requested disbursement into a purchase. Replaces payout-execute,
// which transferred money to a builder's Connect account: that was the free-flow
// cash route 0019 and 0024 removed, so the file went with it.
//
// The database owns every invariant and this function is a loop, exactly like
// outbox-worker. What the database decides, not this file:
//
//   which disbursement is claimable (exclusive lease, attempts cap)
//   what the money buys, from the offer, at the payee already named
//   what the purchase costs, recomputed from the offer rather than trusted
//   where the unspent remainder goes (back to the item, never to clearing)
//
// So the only thing here that can be wrong is the vendor call, which is why the
// vendor call is a registry of one function per payee and why an empty registry
// is a refusal rather than a simulated success. A worker that cannot buy must
// not write a purchase row: a purchase is the record of something that
// happened.
//
// Invoke on a schedule, e.g. every minute:
//   curl -X POST "$SUPABASE_URL/functions/v1/purchase-execute" \
//        -H "x-chipin-worker-secret: $WORKER_SECRET"
// ============================================================================

import { createClient } from 'npm:@supabase/supabase-js@2';

const BATCH = 20;
const LEASE_SECONDS = 300;
const MAX_ATTEMPTS = 3;
const MAX_BATCHES = 5;

type Plan = {
  ok: boolean;
  reason: string | null;
  payee_slug: string | null;
  offer_id: string | null;
  cost_minor: number | null;
  delivered_scaled: number | null;
  unit_label: string | null;
  unit_scale: number | null;
};

type Disbursement = {
  id: string;
  item_id: string;
  project_id: string;
  destination_kind: string;
  destination_ref: string;
  amount_minor: number;
  currency: string;
  attempts: number;
};

type PurchaseResult =
  | { ok: true; external_ref: string | null }
  | { ok: false; permanent: boolean; error: string };

type PurchaseRequest = {
  disbursement_id: string;
  payee_slug: string;
  offer_id: string;
  cost_minor: number;
  delivered_scaled: number;
  unit_label: string;
  currency: string;
};

/**
 * One function per payee, and nothing generic.
 *
 * This registry is empty on purpose. Buying GPU hours from Nebius or credits
 * from OpenRouter needs a credential and an endpoint that does not exist in this
 * repository yet, and a placeholder that returns a fake reference would write a
 * purchase row for a purchase that never happened. An empty registry fails
 * closed: the claim is released, the money stays on the item, and the release
 * reason says payee_adapter_missing.
 *
 * That reason only fires for a payee that names an adapter the registry does
 * not implement. A payee that names no adapter is not claimed at all (0045),
 * because claiming it would spend an attempt on a request nobody can buy.
 * v_disbursement_queue shows adapter_ready beside the plan for the same reason.
 */
const ADAPTERS: Record<string, (req: PurchaseRequest) => Promise<PurchaseResult>> = {};
// keyed by the adapter a payee declared in payees.adapter_slug, not by payee.

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });

// -------------------------------------------------------------------- main --
Deno.serve(async (req) => {
  if (req.method !== 'POST') return json({ error: 'method_not_allowed' }, 405);

  // Fail closed. An unset secret is a misconfiguration, not an open door.
  const secret = Deno.env.get('WORKER_SECRET');
  if (!secret) return json({ error: 'worker_secret_not_configured' }, 500);
  if (req.headers.get('x-chipin-worker-secret') !== secret) return json({ error: 'unauthorized' }, 401);

  const supabaseUrl = Deno.env.get('SUPABASE_URL');
  const serviceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
  if (!supabaseUrl || !serviceKey) return json({ error: 'supabase_not_configured' }, 500);

  const supabase = createClient(supabaseUrl, serviceKey, { auth: { persistSession: false } });
  const workerId = `purchase-${crypto.randomUUID()}`;

  const result = {
    worker: workerId,
    adapters: Object.keys(ADAPTERS),
    claimed: 0,
    purchased: 0,
    released: 0,
    errors: [] as string[],
  };

  for (let batch = 0; batch < MAX_BATCHES; batch += 1) {
    const { data: claimed, error } = await supabase.rpc('claim_disbursements', {
      p_worker: workerId,
      p_limit: BATCH,
      p_lease_seconds: LEASE_SECONDS,
      p_max_attempts: MAX_ATTEMPTS,
    });

    if (error) {
      console.error('claim failed', error.message);
      result.errors.push(error.message);
      break;
    }

    const rows = (claimed ?? []) as Disbursement[];
    if (rows.length === 0) break;
    result.claimed += rows.length;

    for (const disbursement of rows) {
      const { data: planRows, error: planError } = await supabase.rpc('plan_disbursement', {
        p_disbursement_id: disbursement.id,
      });

      if (planError) {
        result.errors.push(`plan:${disbursement.id}:${planError.message}`);
        await release(supabase, disbursement.id, `plan failed: ${planError.message}`);
        result.released += 1;
        continue;
      }

      const plan = ((planRows ?? []) as Plan[])[0];
      if (!plan || !plan.ok) {
        // A plan that cannot fill the amount is our problem, not the owner's:
        // a missing price row or a minimum above the request. Failing the
        // disbursement would send the money back and close a request that is
        // perfectly valid, so release it and leave it visible in the queue.
        await release(supabase, disbursement.id, plan?.reason ?? 'no_plan');
        result.released += 1;
        continue;
      }

      const payee = plan.payee_slug as string;
      const { data: adapterSlug } = await supabase.rpc('disbursement_adapter', {
        p_disbursement: disbursement.id,
      });
      const adapter = typeof adapterSlug === 'string' ? ADAPTERS[adapterSlug] : undefined;
      if (!adapter) {
        const named = typeof adapterSlug === 'string' ? adapterSlug : payee;
        await release(supabase, disbursement.id, `adapter_missing:${named}`);
        result.released += 1;
        continue;
      }

      let purchase: PurchaseResult;
      try {
        purchase = await adapter({
          disbursement_id: disbursement.id,
          payee_slug: payee,
          offer_id: plan.offer_id as string,
          cost_minor: plan.cost_minor as number,
          delivered_scaled: plan.delivered_scaled as number,
          unit_label: plan.unit_label as string,
          currency: disbursement.currency,
        });
      } catch (err) {
        purchase = { ok: false, permanent: false, error: String(err).slice(0, 200) };
      }

      if (!purchase.ok) {
        // Transient and permanent both release here. The attempts counter, not
        // this branch, decides when a bucket needs a human: a card decline and
        // a timeout look the same from here and only the third attempt is
        // evidence.
        await release(supabase, disbursement.id, purchase.error);
        result.released += 1;
        result.errors.push(`${payee}:${purchase.error}`);
        continue;
      }

      const { error: recordError } = await supabase.rpc('record_purchase', {
        p_disbursement_id: disbursement.id,
        p_offer_id: plan.offer_id,
        p_delivered_scaled: plan.delivered_scaled,
        p_external_ref: purchase.external_ref,
      });

      if (recordError) {
        // The money moved and the database refused to write it down. This is
        // the one case a human has to reconcile, so it is loud and it does not
        // release: a retry could buy twice.
        console.error('record failed after a purchase', disbursement.id, recordError.message);
        result.errors.push(`record:${disbursement.id}:${recordError.message}`);
        continue;
      }

      result.purchased += 1;
    }
  }

  return json(result);
});

async function release(
  supabase: { rpc: (fn: string, args: Record<string, unknown>) => Promise<{ error: { message: string } | null }> },
  disbursementId: string,
  reason: string,
): Promise<void> {
  const { error } = await supabase.rpc('release_disbursement', {
    p_disbursement_id: disbursementId,
    p_reason: reason.slice(0, 500),
  });
  if (error) console.error('release failed', disbursementId, error.message);
}
