// ============================================================================
// stripe-checkout
// ----------------------------------------------------------------------------
// Turns a pending contribution into a Stripe Checkout Session.
//
// This function decides nothing about price. The amount comes straight out of
// the contribution row, which the database produced in start_contribution().
// The client sends a contribution id and gets a URL back.
//
// Deploy:  supabase functions deploy stripe-checkout
// Secrets: STRIPE_SECRET_KEY, CHIPIN_SITE_URL
//          (SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are injected)
// ============================================================================

import Stripe from 'npm:stripe@17';
import { createClient } from 'npm:@supabase/supabase-js@2';
import { clientIp, verifyCaptcha } from '../_shared/guard.ts';

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS, 'Content-Type': 'application/json' },
  });

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/** 2500 milli-units at scale 1000 -> "2.5". Integer math only, no floats. */
function formatQty(scaled: number, scale: number): string {
  const whole = Math.trunc(scaled / scale);
  const frac = scaled % scale;
  if (frac === 0) return String(whole);
  const digits = String(scale).length - 1;
  const padded = String(frac).padStart(digits, '0').replace(/0+$/, '');
  return `${whole}.${padded}`;
}

/** Only allow redirects back to our own origin. */
function resolveUrl(candidate: unknown, siteUrl: string, fallbackPath: string): string {
  const fallback = `${siteUrl.replace(/\/$/, '')}${fallbackPath}`;
  if (typeof candidate !== 'string' || candidate.length === 0) return fallback;
  try {
    const url = new URL(candidate);
    if (url.origin === new URL(siteUrl).origin) return candidate;
  } catch {
    // not a URL, fall through
  }
  return fallback;
}

/** The gateway already verified the JWT, so the sub claim is trustworthy. */
function jwtSubject(req: Request): string | null {
  const header = req.headers.get('Authorization') ?? '';
  const token = header.replace(/^Bearer\s+/i, '');
  const parts = token.split('.');
  if (parts.length !== 3) return null;
  try {
    const payload = JSON.parse(atob(parts[1].replace(/-/g, '+').replace(/_/g, '/')));
    return typeof payload.sub === 'string' ? payload.sub : null;
  } catch {
    return null;
  }
}

/**
 * The backer pays for the units, plus the fee cover if they opted in. The cover
 * gets its own line so the receipt shows exactly what was covered, instead of
 * quietly inflating the price of a GPU hour.
 */
function buildLineItems(
  contribution: { amount_minor: number; fee_cover_minor: number; currency: string },
  itemTitle: string,
  projectTitle: string | null,
  quantity: string,
): Stripe.Checkout.SessionCreateParams.LineItem[] {
  const currency = contribution.currency.toLowerCase();
  const lines: Stripe.Checkout.SessionCreateParams.LineItem[] = [
    {
      quantity: 1,
      price_data: {
        currency,
        unit_amount: contribution.amount_minor,
        product_data: {
          name: itemTitle,
          description: projectTitle
            ? `${quantity} of ${itemTitle} for ${projectTitle}`
            : `${quantity} of ${itemTitle}`,
        },
      },
    },
  ];

  if (contribution.fee_cover_minor > 0) {
    lines.push({
      quantity: 1,
      price_data: {
        currency,
        unit_amount: contribution.fee_cover_minor,
        product_data: {
          name: 'Payment processing',
          description: 'Covered by you so the project receives the full amount',
        },
      },
    });
  }

  return lines;
}

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return json({ error: 'method_not_allowed' }, 405);

  const stripeKey = Deno.env.get('STRIPE_SECRET_KEY');
  const siteUrl = Deno.env.get('CHIPIN_SITE_URL');
  const supabaseUrl = Deno.env.get('SUPABASE_URL');
  const serviceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');

  if (!stripeKey || !siteUrl || !supabaseUrl || !serviceKey) {
    console.error('missing env: need STRIPE_SECRET_KEY, CHIPIN_SITE_URL, SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY');
    return json({ error: 'server_not_configured' }, 500);
  }

  let body: {
    contribution_id?: string;
    success_url?: string;
    cancel_url?: string;
    captcha_token?: string;
  };
  try {
    body = await req.json();
  } catch {
    return json({ error: 'invalid_json' }, 400);
  }

  const contributionId = body.contribution_id ?? '';
  if (!UUID_RE.test(contributionId)) return json({ error: 'invalid_contribution_id' }, 400);

  const stripe = new Stripe(stripeKey, { httpClient: Stripe.createFetchHttpClient() });
  const supabase = createClient(supabaseUrl, serviceKey, {
    auth: { persistSession: false },
  });

  // ------------------------------------------------------------- the guard --
  // Cheapest gates first, before any database read or any Stripe call. Both are
  // reported in the response so a failure is diagnosable from the client.
  const ip = clientIp(req);
  if (!ip) {
    // The gateway sets the forwarded header, so this means a local or unusual
    // deployment rather than a caller stripping it. The identity limits in the
    // database still apply; only the address limit is skipped.
    console.warn('checkout: no client ip on the request, ip limit skipped');
  }

  const captcha = await verifyCaptcha(body.captcha_token, Deno.env.get('CAPTCHA_SECRET'), ip);
  if (!captcha.ok) {
    return json({ error: 'captcha_required', reason: captcha.reason }, 403);
  }

  if (ip) {
    const { data: used, error: limitErr } = await supabase.rpc('consume_ip_limit', {
      p_ip: ip,
      p_action: 'stripe_checkout',
      p_window_seconds: 3600,
    });
    if (limitErr) {
      console.error('checkout: ip limit unavailable', limitErr.message);
      return json({ error: 'guard_unavailable' }, 503);
    }
    if (!used) {
      return new Response(
        JSON.stringify({ error: 'rate_limited', retry_after_seconds: 3600 }),
        {
          status: 429,
          headers: {
            ...CORS,
            'Content-Type': 'application/json',
            'Retry-After': '3600',
          },
        },
      );
    }
  }

  // ---------------------------------------------------------------- the row --
  const { data: contribution, error: cErr } = await supabase
    .from('contributions')
    .select(
      'id, status, amount_minor, fee_cover_minor, total_charge_minor, currency, ' +
      'qty_scaled, quote_expires_at, provider_session_id, contributor_id, ' +
      'project_id, item_id',
    )
    .eq('id', contributionId)
    .maybeSingle();

  if (cErr) {
    console.error('contribution lookup failed', cErr);
    return json({ error: 'lookup_failed' }, 500);
  }
  if (!contribution) return json({ error: 'contribution_not_found' }, 404);

  // A signed-in backer may only pay for their own contribution. Guest
  // contributions (no contributor_id) are open, which is the whole point.
  if (contribution.contributor_id) {
    const subject = jwtSubject(req);
    if (subject !== contribution.contributor_id) {
      return json({ error: 'not_your_contribution' }, 403);
    }
  }

  if (contribution.status !== 'pending') {
    return json({ error: 'contribution_not_payable', status: contribution.status }, 409);
  }

  // total_charge_minor is a generated column, so this cannot disagree unless
  // the row was tampered with outside the RPCs. Refuse rather than guess.
  if (contribution.amount_minor + contribution.fee_cover_minor !== contribution.total_charge_minor) {
    console.error('contribution total is inconsistent', contribution.id);
    return json({ error: 'contribution_inconsistent' }, 500);
  }

  // ------------------------------------------------- idempotent reuse path --
  // A session already exists: hand back its URL instead of creating a second
  // charge for the same contribution.
  if (contribution.provider_session_id) {
    try {
      const existing = await stripe.checkout.sessions.retrieve(contribution.provider_session_id);
      if (existing.status === 'open' && existing.url) {
        return json({ url: existing.url, session_id: existing.id, reused: true });
      }
      return json(
        { error: 'session_no_longer_payable', status: existing.status, session_id: existing.id },
        409,
      );
    } catch (err) {
      console.error('session retrieve failed', err);
      return json({ error: 'session_retrieve_failed' }, 500);
    }
  }

  const quoteExpired =
    contribution.provider_session_id === null &&
    new Date(contribution.quote_expires_at).getTime() <= Date.now();
  if (quoteExpired) return json({ error: 'quote_expired' }, 409);

  // ------------------------------------------------------------ presentation --
  const { data: item, error: iErr } = await supabase
    .from('resource_items')
    .select('title, unit_label, unit_scale, project_id')
    .eq('id', contribution.item_id)
    .maybeSingle();

  if (iErr || !item) {
    console.error('item lookup failed', iErr);
    return json({ error: 'item_not_found' }, 500);
  }

  const { data: project } = await supabase
    .from('projects')
    .select('title')
    .eq('id', contribution.project_id)
    .maybeSingle();

  const quantity = `${formatQty(contribution.qty_scaled, item.unit_scale)} ${item.unit_label}`;
  const metadata: Record<string, string> = {
    contribution_id: contribution.id,
    project_id: contribution.project_id,
    item_id: contribution.item_id,
    qty_scaled: String(contribution.qty_scaled),
    fee_cover_minor: String(contribution.fee_cover_minor),
    total_charge_minor: String(contribution.total_charge_minor),
  };

  // Stripe requires expires_at between 30 minutes and 24 hours from now. The
  // quote window is usually shorter than Stripe's floor, so clamp rather than
  // fail: the contribution row already froze the price.
  const nowSec = Math.floor(Date.now() / 1000);
  const quoteSec = Math.floor(new Date(contribution.quote_expires_at).getTime() / 1000);
  const expiresAt = Math.min(Math.max(quoteSec, nowSec + 31 * 60), nowSec + 23 * 60 * 60);

  const successUrl = resolveUrl(
    body.success_url,
    siteUrl,
    `/thanks?contribution_id=${contribution.id}&session_id={CHECKOUT_SESSION_ID}`,
  );
  const cancelUrl = resolveUrl(
    body.cancel_url,
    siteUrl,
    `/project/${project?.title ?? ''}?contribution_id=${contribution.id}&cancelled=1`,
  );

  // ---------------------------------------------------------------- session --
  let session: Stripe.Checkout.Session;
  try {
    session = await stripe.checkout.sessions.create(
      {
        mode: 'payment',
        client_reference_id: contribution.id,
        line_items: buildLineItems(contribution, item.title, project?.title ?? null, quantity),
        metadata,
        // Carried onto the PaymentIntent so a later refund can be traced back.
        payment_intent_data: { metadata },
        success_url: successUrl,
        cancel_url: cancelUrl,
        expires_at: expiresAt,
      },
      // Same contribution id, same session, even across a retried request.
      { idempotencyKey: `chipin-session-${contribution.id}` },
    );
  } catch (err) {
    console.error('checkout session create failed', err);
    return json({ error: 'checkout_failed' }, 502);
  }

  // Attaching is bookkeeping, not the payment itself: the webhook finds the
  // contribution from session metadata regardless, so a failure here must not
  // cost the backer their checkout.
  const { error: attachErr } = await supabase.rpc('attach_provider_session', {
    p_contribution_id: contribution.id,
    p_provider: 'stripe',
    p_session_id: session.id,
  });
  if (attachErr) {
    console.error('attach_provider_session failed', attachErr);
  }

  return json({
    url: session.url,
    session_id: session.id,
    amount_minor: contribution.amount_minor,
    fee_cover_minor: contribution.fee_cover_minor,
    total_charge_minor: contribution.total_charge_minor,
    currency: contribution.currency,
    quantity,
    expires_at: expiresAt,
  });
});
