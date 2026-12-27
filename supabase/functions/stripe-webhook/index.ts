// ============================================================================
// stripe-webhook
// ----------------------------------------------------------------------------
// The only path from Stripe money to chipin progress.
//
// This function is deliberately dumb. It verifies the signature, picks the
// contribution out of the payload, and calls one database function. Every
// invariant that matters (exact amount, idempotency, legal transitions,
// balanced ledger) is enforced in Postgres, so a bug here cannot double-credit
// or partially credit a contribution.
//
// Deploy:  supabase functions deploy stripe-webhook --no-verify-jwt
//          (Stripe cannot present a Supabase JWT; signature is the auth)
// Secrets: STRIPE_SECRET_KEY, STRIPE_WEBHOOK_SECRET
// ============================================================================

import Stripe from 'npm:stripe@17';
import { createClient } from 'npm:@supabase/supabase-js@2';

type Outcome = {
  handled: string;
  applied: boolean;
  reason?: string;
};

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json' },
  });

/** session.payment_intent may be an id or an expanded object. */
function idOf(value: unknown): string | null {
  if (typeof value === 'string') return value;
  if (value && typeof value === 'object' && 'id' in value) {
    return String((value as { id: unknown }).id);
  }
  return null;
}

Deno.serve(async (req: Request) => {
  if (req.method !== 'POST') return json({ error: 'method_not_allowed' }, 405);

  const stripeKey = Deno.env.get('STRIPE_SECRET_KEY');
  const webhookSecret = Deno.env.get('STRIPE_WEBHOOK_SECRET');
  const supabaseUrl = Deno.env.get('SUPABASE_URL');
  const serviceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
  const signature = req.headers.get('stripe-signature');

  if (!stripeKey || !webhookSecret || !supabaseUrl || !serviceKey) {
    console.error('missing env: need STRIPE_SECRET_KEY, STRIPE_WEBHOOK_SECRET, SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY');
    return json({ error: 'server_not_configured' }, 500);
  }
  if (!signature) return json({ error: 'missing_signature' }, 400);

  const stripe = new Stripe(stripeKey, { httpClient: Stripe.createFetchHttpClient() });

  // The raw body is what was signed, so it must be read as text before parsing.
  const rawBody = await req.text();

  let event: Stripe.Event;
  try {
    event = await stripe.webhooks.constructEventAsync(
      rawBody,
      signature,
      webhookSecret,
      undefined,
      Stripe.createSubtleCryptoProvider(),
    );
  } catch (err) {
    // 400 so Stripe knows the delivery failed and the endpoint is misconfigured.
    console.error('signature verification failed', err instanceof Error ? err.message : err);
    return json({ error: 'invalid_signature' }, 400);
  }

  const supabase = createClient(supabaseUrl, serviceKey, {
    auth: { persistSession: false },
  });

  const call = async (fn: string, args: Record<string, unknown>) => {
    const { data, error } = await supabase.rpc(fn, args);
    if (error) throw new Error(`${fn}: ${error.message}`);
    return Array.isArray(data) ? data[0] : data;
  };

  const outcomes: Outcome[] = [];

  try {
    switch (event.type) {
      // -------------------------------------------------- money arrived ----
      case 'checkout.session.completed':
      case 'checkout.session.async_payment_succeeded': {
        const session = event.data.object as Stripe.Checkout.Session;

        // Delayed payment methods complete the session before the money
        // settles. Wait for the async success event instead of crediting early.
        if (session.payment_status !== 'paid') {
          outcomes.push({ handled: event.type, applied: false, reason: 'awaiting_payment' });
          break;
        }

        const contributionId = session.metadata?.contribution_id ?? session.client_reference_id;
        if (!contributionId) {
          console.error('paid session with no contribution id', session.id);
          outcomes.push({ handled: event.type, applied: false, reason: 'no_contribution_id' });
          break;
        }

        const result = await call('apply_payment_event', {
          p_provider: 'stripe',
          p_provider_event_id: event.id,
          p_contribution_id: contributionId,
          p_provider_ref: idOf(session.payment_intent),
          p_amount_minor: session.amount_total,
          p_payload: {
            event_id: event.id,
            event_type: event.type,
            session_id: session.id,
            payment_status: session.payment_status,
            amount_total: session.amount_total,
            currency: session.currency,
          },
        });

        outcomes.push({
          handled: event.type,
          applied: Boolean(result?.applied),
          reason: result?.reason ?? undefined,
        });
        break;
      }

      // ------------------------------------------- checkout lapsed --------
      case 'checkout.session.expired': {
        const session = event.data.object as Stripe.Checkout.Session;
        const contributionId = session.metadata?.contribution_id ?? session.client_reference_id;
        if (!contributionId) {
          outcomes.push({ handled: event.type, applied: false, reason: 'no_contribution_id' });
          break;
        }

        const result = await call('expire_contribution', {
          p_provider: 'stripe',
          p_provider_event_id: event.id,
          p_contribution_id: contributionId,
          p_reason: 'checkout_expired',
        });

        outcomes.push({
          handled: event.type,
          applied: Boolean(result?.applied),
          reason: result?.reason ?? undefined,
        });
        break;
      }

      // ------------------------------------------------- payment failed ----
      case 'payment_intent.payment_failed': {
        const intent = event.data.object as Stripe.PaymentIntent;
        const contributionId = intent.metadata?.contribution_id;
        if (!contributionId) {
          outcomes.push({ handled: event.type, applied: false, reason: 'no_contribution_id' });
          break;
        }

        const result = await call('record_payment_failure', {
          p_provider: 'stripe',
          p_provider_event_id: event.id,
          p_contribution_id: contributionId,
          p_failure_code: intent.last_payment_error?.code ?? 'provider_declined',
          p_payload: {
            event_id: event.id,
            payment_intent: intent.id,
            code: intent.last_payment_error?.code ?? null,
            decline_code: intent.last_payment_error?.decline_code ?? null,
          },
        });

        outcomes.push({
          handled: event.type,
          applied: Boolean(result?.applied),
          reason: result?.reason ?? undefined,
        });
        break;
      }

      // ------------------------------------------------- refund issued -----
      case 'charge.refunded': {
        const charge = event.data.object as Stripe.Charge;

        // Only a full refund reverses a contribution. Partial refunds are a
        // reconciliation case and must not silently zero out progress.
        if (charge.refunded !== true) {
          outcomes.push({ handled: event.type, applied: false, reason: 'partial_refund' });
          break;
        }

        const paymentRef = idOf(charge.payment_intent);
        if (!paymentRef) {
          outcomes.push({ handled: event.type, applied: false, reason: 'no_payment_intent' });
          break;
        }

        const contribution = await call('lookup_contribution', {
          p_provider: 'stripe',
          p_session_id: null,
          p_payment_ref: paymentRef,
        });

        if (!contribution?.id) {
          console.error('refund for an unknown payment intent', paymentRef);
          outcomes.push({ handled: event.type, applied: false, reason: 'contribution_not_found' });
          break;
        }

        // the refund object is what settles the debt: the money has already left
        // stripe by the time this event arrives, so the refund is a debt for
        // exactly as long as it takes to record the reference that paid it
        const refundRef = charge.refunds?.data?.[0]?.id ?? charge.id;

        if (contribution.status === 'refunded') {
          // a retry of the same event. the refund is already recorded, but the
          // settlement may have failed last time, and this is the only place
          // that knows the provider reference.
          const settled = await call('settle_refund', {
            p_contribution_id: contribution.id,
            p_ref: refundRef,
          });
          outcomes.push({
            handled: event.type,
            applied: false,
            reason: 'already_refunded',
            settled: Boolean(settled?.refund_settled_at),
          });
          break;
        }

        const result = await call('refund_contribution', {
          p_contribution_id: contribution.id,
          p_reason: 'stripe_refund',
        });

        let settled = null;
        if (result?.id) {
          settled = await call('settle_refund', {
            p_contribution_id: contribution.id,
            p_ref: refundRef,
          });
        }

        outcomes.push({
          handled: event.type,
          applied: Boolean(result?.id),
          reason: result?.status,
          // a refund recorded but not settled stays visible in
          // v_refunds_pending, so a failure here is recoverable rather than lost
          settled: Boolean(settled?.refund_settled_at),
        });
        break;
      }

      case 'account.updated': {
        // Stripe tells us when a builder finishes (or loses) onboarding. The
        // event carries the connected account id, so the profile is found by
        // the mirrored id rather than by metadata we set earlier.
        const account = event.data.object as {
          id: string;
          charges_enabled?: boolean;
          payouts_enabled?: boolean;
          details_submitted?: boolean;
          requirements?: {
            currently_due?: string[];
            disabled_reason?: string | null;
          };
        };

        const { data: profile } = await supabase
          .from('profiles')
          .select('id')
          .eq('stripe_connect_id', account.id)
          .maybeSingle();

        if (!profile) {
          outcomes.push({ handled: event.type, applied: false, reason: 'unknown_account' });
          break;
        }

        await call('set_connect_account', {
          p_profile_id: profile.id,
          p_account_id: account.id,
          p_charges_enabled: account.charges_enabled ?? false,
          p_payouts_enabled: account.payouts_enabled ?? false,
          p_details_submitted: account.details_submitted ?? null,
          p_requirements_due: account.requirements?.currently_due ?? null,
          p_disabled_reason: account.requirements?.disabled_reason ?? null,
        });

        outcomes.push({
          handled: event.type,
          applied: true,
          reason: account.payouts_enabled ? 'payouts_enabled' : 'payouts_disabled',
        });
        break;
      }

      default:
        // Everything else is noise for us. Acknowledge so Stripe stops retrying.
        outcomes.push({ handled: event.type, applied: false, reason: 'ignored_event' });
    }
  } catch (err) {
    // Anything the database refused is either transient or a real
    // reconciliation problem. 500 makes Stripe retry; the DB is idempotent, so
    // a retry is always safe.
    console.error('webhook handling failed', event.type, err instanceof Error ? err.message : err);
    return json({ error: 'handling_failed', event_id: event.id, event_type: event.type }, 500);
  }

  return json({ received: true, event_id: event.id, outcomes });
});
