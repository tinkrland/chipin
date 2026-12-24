// ============================================================================
// contribute
// ----------------------------------------------------------------------------
// The only way an anonymous backer can create a contribution.
//
// Until 0023 anyone holding the publishable key could call start_contribution
// straight against PostgREST and skip the edge entirely, which is the one place
// a captcha or an address limit can exist. This function closes that by being
// the sole holder of the service key for this operation: it runs the guard,
// resolves the caller's identity from a token it verifies itself, and then
// calls start_contribution_for with the actor it derived.
//
// Signed-in backers may still call start_contribution directly, because the
// database knows who they are and the identity limits in 0011 bind them. The
// guest path has no identity to bind, so it comes through here.
//
// Deploy:  supabase functions deploy contribute
// Secrets: CAPTCHA_SECRET (optional, see _shared/guard.ts)
//          CONTRIBUTE_IP_HOURLY_LIMIT (optional, default 60)
//          SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are injected
// ============================================================================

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
const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

export type ContributionInput = {
  item_id: string;
  qty_scaled: number;
  idempotency_key: string;
  message: string | null;
  is_anonymous: boolean;
  contributor_email: string | null;
  cover_fees: boolean;
  captcha_token: string | null;
};

export type Parsed =
  | { ok: true; value: ContributionInput }
  | { ok: false; error: string };

const isBool = (v: unknown) => typeof v === 'boolean';

/**
 * Validate the body before anything expensive happens.
 *
 * Deliberately strict about types: a string "false" would be truthy in the
 * database and would quietly mark a backer anonymous when they asked not to be.
 */
export function parseContributionBody(raw: unknown): Parsed {
  if (typeof raw !== 'object' || raw === null) return { ok: false, error: 'invalid_body' };
  const b = raw as Record<string, unknown>;

  const itemId = b.item_id;
  if (typeof itemId !== 'string' || !UUID_RE.test(itemId)) {
    return { ok: false, error: 'invalid_item_id' };
  }

  const qty = b.qty_scaled;
  if (typeof qty !== 'number' || !Number.isSafeInteger(qty) || qty <= 0) {
    return { ok: false, error: 'invalid_qty_scaled' };
  }

  const key = b.idempotency_key;
  if (typeof key !== 'string' || key.length < 8 || key.length > 100) {
    return { ok: false, error: 'invalid_idempotency_key' };
  }

  const message = b.message ?? null;
  if (message !== null && (typeof message !== 'string' || message.length > 500)) {
    return { ok: false, error: 'invalid_message' };
  }

  const anonymous = b.is_anonymous ?? false;
  if (!isBool(anonymous)) return { ok: false, error: 'invalid_is_anonymous' };

  const cover = b.cover_fees ?? false;
  if (!isBool(cover)) return { ok: false, error: 'invalid_cover_fees' };

  const email = b.contributor_email ?? null;
  if (email !== null) {
    if (typeof email !== 'string' || email.length > 254 || !EMAIL_RE.test(email.trim())) {
      return { ok: false, error: 'invalid_contributor_email' };
    }
  }

  const token = b.captcha_token ?? null;
  if (token !== null && typeof token !== 'string') return { ok: false, error: 'invalid_captcha_token' };

  return {
    ok: true,
    value: {
      item_id: itemId,
      qty_scaled: qty,
      idempotency_key: key,
      message: typeof message === 'string' ? message : null,
      is_anonymous: anonymous,
      contributor_email: typeof email === 'string' ? email.trim() : null,
      cover_fees: cover,
      captcha_token: token,
    },
  };
}

/**
 * Turn a database refusal into a status the client can act on.
 *
 * The reason text is passed through because these messages are written for
 * backers ("only 2 of 6 remaining"), not for operators.
 */
export function mapDbError(message: string, code?: string): { status: number; body: Record<string, unknown> } {
  const text = message ?? '';
  if (code === '42501' || text.includes('42501')) {
    return { status: 403, body: { error: 'not_allowed', reason: text } };
  }
  if (code === '53400' || text.includes('53400')) {
    return { status: 429, body: { error: 'rate_limited', reason: text } };
  }
  if (code === '22023' || text.includes('22023')) {
    return { status: 400, body: { error: 'invalid_request', reason: text } };
  }
  if (code === 'P0002' || text.includes('P0002')) {
    return { status: 404, body: { error: 'item_not_found', reason: text } };
  }
  return { status: 500, body: { error: 'contribution_failed' } };
}

/** Only the fields a backer needs to render their own pending contribution. */
export function safeContribution(row: Record<string, unknown> | null) {
  if (!row) return null;
  return {
    id: row.id,
    status: row.status,
    item_id: row.item_id,
    qty_scaled: row.qty_scaled,
    amount_minor: row.amount_minor,
    fee_cover_minor: row.fee_cover_minor,
    total_charge_minor: row.total_charge_minor,
    currency: row.currency,
    quote_expires_at: row.quote_expires_at,
  };
}

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return json({ error: 'method_not_allowed' }, 405);

  const supabaseUrl = Deno.env.get('SUPABASE_URL');
  const serviceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
  const anonKey = Deno.env.get('SUPABASE_ANON_KEY');
  if (!supabaseUrl || !serviceKey) {
    console.error('missing env: need SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY');
    return json({ error: 'server_not_configured' }, 500);
  }

  let raw: unknown;
  try {
    raw = await req.json();
  } catch {
    return json({ error: 'invalid_json' }, 400);
  }

  const parsed = parseContributionBody(raw);
  if (!parsed.ok) return json({ error: parsed.error }, 400);
  const input = parsed.value;

  const supabase = createClient(supabaseUrl, serviceKey, { auth: { persistSession: false } });

  // ------------------------------------------------------------- the guard --
  // Cheapest gates first, before the identity lookup and before any write.
  const ip = clientIp(req);
  if (!ip) {
    console.warn('contribute: no client ip on the request, ip limit skipped');
  }

  const captcha = await verifyCaptcha(input.captcha_token, Deno.env.get('CAPTCHA_SECRET'), ip);
  if (!captcha.ok) {
    return json({ error: 'captcha_required', reason: captcha.reason }, 403);
  }
  if (captcha.reason === 'captcha_not_configured') {
    console.warn('contribute: CAPTCHA_SECRET is unset, captcha is not protecting this path');
  }

  if (ip) {
    const limit = Number(Deno.env.get('CONTRIBUTE_IP_HOURLY_LIMIT') ?? 60);
    const { data: used, error: limitErr } = await supabase.rpc('consume_ip_limit', {
      p_ip: ip,
      p_action: 'contribute',
      p_max: Number.isFinite(limit) && limit > 0 ? limit : 60,
      p_window_seconds: 3600,
    });
    if (limitErr) {
      console.error('contribute: ip limit unavailable', limitErr.message);
      return json({ error: 'guard_unavailable' }, 503);
    }
    if (!used) {
      return new Response(
        JSON.stringify({ error: 'rate_limited', retry_after_seconds: 3600 }),
        { status: 429, headers: { ...CORS, 'Content-Type': 'application/json', 'Retry-After': '3600' } },
      );
    }
  }

  // -------------------------------------------------------------- identity --
  // Verified, not decoded. Decoding the sub claim without checking the
  // signature would trust any caller who can write a header, so this asks the
  // auth server whether the token is real. That keeps the function safe even if
  // it is ever deployed with JWT verification turned off.
  let actor: string | null = null;
  const authHeader = req.headers.get('Authorization') ?? '';
  const token = authHeader.replace(/^Bearer\s+/i, '').trim();

  if (token) {
    if (!anonKey) {
      console.error('contribute: SUPABASE_ANON_KEY missing, cannot verify the caller token');
      return json({ error: 'server_not_configured' }, 500);
    }
    const verifier = createClient(supabaseUrl, anonKey, { auth: { persistSession: false } });
    const { data: userData, error: userErr } = await verifier.auth.getUser(token);
    if (userErr || !userData?.user?.id) {
      return json({ error: 'invalid_token' }, 401);
    }
    actor = userData.user.id;
  }

  // A signed-in caller must not be able to buy on someone else's behalf, and a
  // guest must present an email or there is nothing to scope the limits to.
  if (!actor && !input.contributor_email) {
    return json({ error: 'email_required' }, 400);
  }

  // ----------------------------------------------------------------- write --
  const { data, error } = await supabase.rpc('start_contribution_for', {
    p_actor: actor,
    p_item_id: input.item_id,
    p_qty_scaled: input.qty_scaled,
    p_idempotency_key: input.idempotency_key,
    p_message: input.message,
    p_is_anonymous: input.is_anonymous,
    p_contributor_email: input.contributor_email,
    p_cover_fees: input.cover_fees,
  });

  if (error) {
    const mapped = mapDbError(error.message, (error as { code?: string }).code);
    if (mapped.status >= 500) console.error('contribute: rpc failed', error.message);
    return json(mapped.body, mapped.status);
  }

  const row = Array.isArray(data) ? data[0] : data;
  return json({ contribution: safeContribution(row as Record<string, unknown> | null) }, 201);
});
