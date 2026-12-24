// ============================================================================
// connect-onboarding
// ----------------------------------------------------------------------------
// Turns a signed-in builder into someone who can be paid.
//
//   no account yet  -> create an Express account, attach it, return a link
//   mid-onboarding  -> return a fresh onboarding link
//   fully onboarded -> return a link to their Express dashboard instead
//
// The Stripe account calls live in the four helpers below and nowhere else.
// Stripe now marks Express accounts legacy and steers new platforms at
// Accounts v2; when that swap happens, it happens here and the rest of the
// function does not move.
//
// Two things this deliberately does NOT do:
//   * store the onboarding URL. Account links are single use and expire in
//     minutes, so a cached one is a broken link.
//   * decide whether payouts are allowed. That is connect_payouts_enabled,
//     mirrored from account.updated and enforced by request_payout.
// ============================================================================

import Stripe from 'npm:stripe@17';
import { createClient } from 'npm:@supabase/supabase-js@2';

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, 'Content-Type': 'application/json' },
  });

/** The `sub` claim. The gateway verified the signature before we ran. */
function jwtSubject(req: Request): string | null {
  const raw = req.headers.get('Authorization') ?? '';
  const token = raw.replace(/^Bearer\s+/i, '');
  const parts = token.split('.');
  if (parts.length < 2) return null;
  try {
    const payload = JSON.parse(atob(parts[1].replace(/-/g, '+').replace(/_/g, '/')));
    return typeof payload.sub === 'string' && payload.sub ? payload.sub : null;
  } catch {
    return null;
  }
}

function jwtEmail(req: Request): string | null {
  const raw = req.headers.get('Authorization') ?? '';
  const parts = raw.replace(/^Bearer\s+/i, '').split('.');
  if (parts.length < 2) return null;
  try {
    const payload = JSON.parse(atob(parts[1].replace(/-/g, '+').replace(/_/g, '/')));
    return typeof payload.email === 'string' && payload.email ? payload.email : null;
  } catch {
    return null;
  }
}

/**
 * Build an absolute URL on our own site, or fall back. A caller-supplied
 * redirect is only honoured when it shares the configured origin, so this
 * endpoint cannot be used to bounce a builder to someone else's page.
 */
function siteUrl(site: string, candidate: unknown, fallbackPath: string): string {
  const base = site.replace(/\/+$/, '');
  const fallback = `${base}${fallbackPath}`;
  if (typeof candidate !== 'string' || candidate === '') return fallback;
  try {
    if (new URL(candidate).origin === new URL(base).origin) return candidate;
  } catch {
    /* fall through */
  }
  return fallback;
}

// ------------------------------------------------------------ stripe calls --
// The only four places that know which Connect API we are on.

async function createExpressAccount(
  stripe: Stripe,
  profileId: string,
  email: string | null,
  country: string,
): Promise<string> {
  const account = await stripe.accounts.create(
    {
      type: 'express',
      country,
      ...(email ? { email } : {}),
      // 'transfers' is what lets a marketplace send this account money with
      // separate charges and transfers. Without it a transfer is rejected.
      capabilities: { transfers: { requested: true } },
      metadata: { chipin_profile_id: profileId },
    },
    // A retry after a network blip must not create a second account.
    { idempotencyKey: `chipin-connect-${profileId}` },
  );
  return account.id;
}

async function onboardingLink(
  stripe: Stripe,
  accountId: string,
  refreshUrl: string,
  returnUrl: string,
): Promise<string> {
  const link = await stripe.accountLinks.create({
    account: accountId,
    type: 'account_onboarding',
    refresh_url: refreshUrl,
    return_url: returnUrl,
  });
  return link.url;
}

async function dashboardLink(stripe: Stripe, accountId: string): Promise<string | null> {
  try {
    const link = await stripe.accounts.createLoginLink(accountId);
    return link.url;
  } catch {
    // Express dashboards can be disabled at the platform level. Not fatal.
    return null;
  }
}

// ------------------------------------------------------------------ handler --
Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders });
  if (req.method !== 'POST') return json({ error: 'method_not_allowed' }, 405);

  const stripeKey = Deno.env.get('STRIPE_SECRET_KEY');
  const supabaseUrl = Deno.env.get('SUPABASE_URL');
  const serviceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
  const site = Deno.env.get('CHIPIN_SITE_URL');
  const country = Deno.env.get('CONNECT_COUNTRY') ?? 'US';

  if (!stripeKey || !supabaseUrl || !serviceKey || !site) {
    console.error('missing env', {
      stripe: Boolean(stripeKey),
      url: Boolean(supabaseUrl),
      key: Boolean(serviceKey),
      site: Boolean(site),
    });
    return json({ error: 'not_configured' }, 500);
  }

  const profileId = jwtSubject(req);
  if (!profileId) return json({ error: 'sign_in_required' }, 401);

  const stripe = new Stripe(stripeKey, { httpClient: Stripe.createFetchHttpClient() });
  const supabase = createClient(supabaseUrl, serviceKey, {
    auth: { persistSession: false },
  });

  let body: { return_url?: string; refresh_url?: string } = {};
  try {
    body = (await req.json()) ?? {};
  } catch {
    body = {};
  }

  const returnUrl = siteUrl(site, body.return_url, '/dashboard/connect?done=1');
  const refreshUrl = siteUrl(site, body.refresh_url, '/dashboard/connect?refresh=1');

  const { data: profile, error } = await supabase
    .from('profiles')
    .select('id, handle, stripe_connect_id, connect_payouts_enabled')
    .eq('id', profileId)
    .maybeSingle();

  if (error) {
    console.error('profile lookup failed', error.message);
    return json({ error: 'profile_lookup_failed' }, 500);
  }
  if (!profile) return json({ error: 'create_a_profile_first' }, 409);

  try {
    let accountId: string | null = profile.stripe_connect_id ?? null;
    let created = false;

    if (!accountId) {
      accountId = await createExpressAccount(stripe, profile.id, jwtEmail(req), country);
      created = true;

      const { error: attachError } = await supabase.rpc('attach_connect_account', {
        p_profile_id: profile.id,
        p_account_id: accountId,
      });

      if (attachError) {
        // The account exists at Stripe. Surfacing this as a 500 lets the
        // caller retry, and the idempotency key returns the same account.
        console.error('attach_connect_account failed', attachError.message, accountId);
        return json({ error: 'attach_failed', account_created: true }, 500);
      }
    }

    // Already able to be paid: send them somewhere useful instead of back
    // through an onboarding flow they have finished.
    if (!created && profile.connect_payouts_enabled) {
      const dashboard = await dashboardLink(stripe, accountId);
      return json({
        account_created: false,
        already_onboarded: true,
        url: dashboard ?? returnUrl,
        url_kind: dashboard ? 'express_dashboard' : 'site',
      });
    }

    const url = await onboardingLink(stripe, accountId, refreshUrl, returnUrl);
    return json({ account_created: created, already_onboarded: false, url, url_kind: 'onboarding' });
  } catch (err) {
    console.error('connect onboarding failed', err instanceof Error ? err.message : err);
    return json({ error: 'stripe_error' }, 502);
  }
});
