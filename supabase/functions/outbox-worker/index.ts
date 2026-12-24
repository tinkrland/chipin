// ============================================================================
// outbox-worker
// ----------------------------------------------------------------------------
// Drains chipin.outbox_deliveries and closes the checkout-hold gap.
//
// The database owns every invariant: claims are exclusive, retries are
// scheduled, dead letters are terminal. This function is a loop. It must stay
// that way, because the loop is the part that can crash halfway through and the
// database is the part that remembers.
//
// Delivery is at-least-once. If this process dies between sending and
// completing, the claim expires and the delivery is retried. Handlers must
// therefore be idempotent, which here means: a duplicate receipt email is
// acceptable, a duplicate charge is not (and cannot happen, because money never
// flows through this function).
//
// Invoke on a schedule, e.g. every minute:
//   curl -X POST "$SUPABASE_URL/functions/v1/outbox-worker" \
//        -H "x-chipin-worker-secret: $WORKER_SECRET"
// ============================================================================

import Stripe from 'npm:stripe@17';
import { createClient } from 'npm:@supabase/supabase-js@2';

const BATCH = 50;
const LOCK_SECONDS = 120;
const MAX_BATCHES = 10;

type Delivery = {
  delivery_id: string;
  event_id: number;
  event_type: string;
  aggregate_type: string;
  aggregate_id: string;
  payload: Record<string, unknown>;
  channel: string;
  attempts: number;
};

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });

// --------------------------------------------------------------- rendering --
function subjectFor(eventType: string): string {
  switch (eventType) {
    case 'contribution.paid': return 'Your chip-in landed';
    case 'contribution.failed': return 'Your chip-in did not go through';
    case 'contribution.refunded': return 'Your chip-in was refunded';
    case 'item.funded': return 'An item is fully funded';
    default: return 'chipin update';
  }
}

function bodyFor(eventType: string, payload: Record<string, unknown>): string {
  const amount = payload.total_charge_minor ?? payload.amount_minor;
  switch (eventType) {
    case 'contribution.paid':
      return `Your contribution was received. Amount: ${amount} (minor units, ${payload.currency ?? 'USD'}).`;
    case 'contribution.failed':
      return 'Your contribution could not be completed. No money was taken.';
    case 'contribution.refunded':
      return `Your contribution of ${amount} was refunded.`;
    case 'item.funded':
      return 'A resource item you are building reached its target. Time to run it.';
    default:
      return `Event ${eventType}.`;
  }
}

// ------------------------------------------------------------- recipients ---
// Addresses are never copied into the event log. They are resolved here, from
// the aggregate, at send time. auth.users is the only place an email lives.
async function resolveEmail(
  supabase: ReturnType<typeof createClient>,
  delivery: Delivery,
): Promise<string | null> {
  if (delivery.aggregate_type === 'contribution') {
    const { data } = await supabase
      .from('contributions')
      .select('contributor_email, contributor_id')
      .eq('id', delivery.aggregate_id)
      .maybeSingle();

    if (data?.contributor_email) return data.contributor_email;
    if (data?.contributor_id) {
      const { data: user } = await supabase.auth.admin.getUserById(data.contributor_id);
      return user?.user?.email ?? null;
    }
    return null;
  }

  if (delivery.aggregate_type === 'item') {
    const { data } = await supabase
      .from('resource_items')
      .select('project_id, projects(owner_id)')
      .eq('id', delivery.aggregate_id)
      .maybeSingle();

    const ownerId = (data as { projects?: { owner_id?: string } } | null)?.projects?.owner_id;
    if (!ownerId) return null;

    const { data: user } = await supabase.auth.admin.getUserById(ownerId);
    return user?.user?.email ?? null;
  }

  return null;
}

// ---------------------------------------------------------------- channels --
type SendResult = { ok: true } | { ok: false; permanent: boolean; error: string };

async function sendEmail(to: string, subject: string, text: string): Promise<SendResult> {
  const key = Deno.env.get('RESEND_API_KEY');
  const from = Deno.env.get('EMAIL_FROM');
  if (!key || !from) return { ok: false, permanent: false, error: 'email_not_configured' };

  const res = await fetch('https://api.resend.com/emails', {
    method: 'POST',
    headers: { Authorization: `Bearer ${key}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ from, to, subject, text }),
  });

  if (res.ok) return { ok: true };
  const detail = await res.text();
  // 4xx is the request's fault: a bad address will still be bad next minute.
  return { ok: false, permanent: res.status >= 400 && res.status < 500, error: `resend_${res.status}: ${detail.slice(0, 200)}` };
}

async function sendDiscord(text: string): Promise<SendResult> {
  const url = Deno.env.get('DISCORD_WEBHOOK_URL');
  if (!url) return { ok: false, permanent: false, error: 'discord_not_configured' };

  const res = await fetch(url, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ content: text }),
  });

  if (res.ok) return { ok: true };
  const detail = await res.text();
  return { ok: false, permanent: res.status >= 400 && res.status < 500, error: `discord_${res.status}: ${detail.slice(0, 200)}` };
}

// ---------------------------------------------------------- session expiry --
// A live checkout may hold capacity, but not forever. Stripe owns session
// expiry and its ceiling is 24 hours, which is long enough to freeze an item,
// so we expire it ourselves once the hold window lapses.
async function expireLapsedHolds(
  supabase: ReturnType<typeof createClient>,
  stripe: Stripe,
): Promise<{ expired: number; skipped: number; failed: number }> {
  const summary = { expired: 0, skipped: 0, failed: 0 };

  const { data: rows, error } = await supabase.rpc('quotes_needing_session_expiry', { p_limit: BATCH });
  if (error) {
    console.error('hold lookup failed', error.message);
    summary.failed += 1;
    return summary;
  }

  for (const row of (rows ?? []) as { contribution_id: string; provider_session_id: string }[]) {
    try {
      // Read before acting: a session that already completed must not be
      // expired underneath a payment that is about to be credited.
      const session = await stripe.checkout.sessions.retrieve(row.provider_session_id);

      if (session.status === 'complete') {
        summary.skipped += 1;
        continue;
      }

      if (session.status === 'open') {
        await stripe.checkout.sessions.expire(row.provider_session_id);
      }

      // status is now 'expired': the session can never be paid, so the hold
      // can be released. Deterministic event id keeps the retry idempotent.
      const { error: rpcError } = await supabase.rpc('expire_contribution', {
        p_provider: 'stripe',
        p_provider_event_id: `worker:expire:${row.provider_session_id}`,
        p_contribution_id: row.contribution_id,
        p_reason: 'checkout_hold_expired',
      });

      if (rpcError) throw new Error(rpcError.message);
      summary.expired += 1;
    } catch (err) {
      console.error('hold expiry failed', row.provider_session_id, String(err));
      summary.failed += 1;
    }
  }

  return summary;
}

// -------------------------------------------------------------------- main --
Deno.serve(async (req) => {
  if (req.method !== 'POST') return json({ error: 'method_not_allowed' }, 405);

  // Fail closed. This function can write to every table, so an unset secret is
  // a misconfiguration, not an open door.
  const secret = Deno.env.get('WORKER_SECRET');
  if (!secret) return json({ error: 'worker_secret_not_configured' }, 500);
  if (req.headers.get('x-chipin-worker-secret') !== secret) return json({ error: 'unauthorized' }, 401);

  const supabaseUrl = Deno.env.get('SUPABASE_URL');
  const serviceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
  if (!supabaseUrl || !serviceKey) return json({ error: 'supabase_not_configured' }, 500);

  const supabase = createClient(supabaseUrl, serviceKey, { auth: { persistSession: false } });
  const workerId = `outbox-${crypto.randomUUID()}`;

  // Only claim channels we can actually serve. An unconfigured channel stays
  // queued rather than being acknowledged and lost.
  const channels: string[] = ['analytics'];
  if (Deno.env.get('RESEND_API_KEY') && Deno.env.get('EMAIL_FROM')) channels.push('email');
  if (Deno.env.get('DISCORD_WEBHOOK_URL')) channels.push('discord');

  const result = { worker: workerId, channels, claimed: 0, delivered: 0, retried: 0, dead: 0, errors: [] as string[] };

  for (let batch = 0; batch < MAX_BATCHES; batch += 1) {
    const { data: deliveries, error } = await supabase.rpc('claim_outbox', {
      p_worker: workerId,
      p_limit: BATCH,
      p_lock_seconds: LOCK_SECONDS,
      p_channels: channels,
    });

    if (error) {
      console.error('claim failed', error.message);
      result.errors.push(error.message);
      break;
    }

    const rows = (deliveries ?? []) as Delivery[];
    if (rows.length === 0) break;
    result.claimed += rows.length;

    for (const delivery of rows) {
      const subject = subjectFor(delivery.event_type);
      const text = bodyFor(delivery.event_type, delivery.payload);
      let send: SendResult;

      try {
        if (delivery.channel === 'analytics') {
          // Placeholder sink. Acknowledged on purpose: there is nothing to
          // deliver, and a dead letter here would be noise.
          send = { ok: true };
        } else if (delivery.channel === 'discord') {
          send = await sendDiscord(`${subject}: ${text}`);
        } else if (delivery.channel === 'email') {
          const to = await resolveEmail(supabase, delivery);
          send = to
            ? await sendEmail(to, subject, text)
            : { ok: false, permanent: true, error: 'no_recipient' };
        } else {
          send = { ok: false, permanent: true, error: `unknown_channel:${delivery.channel}` };
        }
      } catch (err) {
        send = { ok: false, permanent: false, error: String(err).slice(0, 200) };
      }

      if (send.ok) {
        await supabase.rpc('complete_outbox', { p_delivery_id: delivery.delivery_id, p_worker: workerId });
        result.delivered += 1;
        continue;
      }

      const { data: state } = await supabase.rpc('fail_outbox', {
        p_delivery_id: delivery.delivery_id,
        p_worker: workerId,
        p_error: send.error,
        // A permanent failure should not burn eight attempts over an hour.
        p_max_attempts: send.permanent ? delivery.attempts : 8,
      });

      if (state === 'dead') result.dead += 1;
      else result.retried += 1;
      result.errors.push(`${delivery.channel}:${delivery.event_type}:${send.error}`);
    }
  }

  const stripeKey = Deno.env.get('STRIPE_SECRET_KEY');
  const holds = stripeKey
    ? await expireLapsedHolds(supabase, new Stripe(stripeKey, { httpClient: Stripe.createFetchHttpClient() }))
    : { expired: 0, skipped: 0, failed: 0, disabled: true };

  return json({ ...result, holds });
});
