// ============================================================================
// guard: the two things only the edge can do
// ----------------------------------------------------------------------------
// Identity limits live in the database. The database cannot see an address, so
// the IP limit and the captcha decision happen here, before any external call.
//
// Shared rather than inlined because the contribution gateway will need exactly
// the same two functions.
// ============================================================================

/** hex, dots and colons: enough for IPv4, IPv6 and IPv4-mapped IPv6. */
const IP_SHAPE = /^[0-9a-fA-F:.]+$/;

/**
 * The caller's address, as the platform reports it.
 *
 * `x-forwarded-for` is a list, and only the first entry is the client; the rest
 * are proxies and must never be used as the key. Returns null rather than
 * guessing when no header is present or the value is not address-shaped.
 */
export function clientIp(req: Request): string | null {
  const direct = req.headers.get('cf-connecting-ip') ?? req.headers.get('x-real-ip');
  const forwarded = req.headers.get('x-forwarded-for');
  const candidate = (direct ?? forwarded ?? '').split(',')[0].trim();

  if (!candidate || candidate.length > 45 || !IP_SHAPE.test(candidate)) return null;
  return candidate;
}

export type CaptchaResult = {
  /** true when the request may proceed. */
  ok: boolean;
  /** machine-readable outcome, for the response body and the logs. */
  reason: string;
};

const TURNSTILE = 'https://challenges.cloudflare.com/turnstile/v0/siteverify';

/**
 * Verify a captcha token.
 *
 * With no secret configured this returns ok and says so. That is a deliberate
 * dev-mode default: refusing every request until an operator adds a key would
 * make the function undeployable, and the response reports the state so it
 * cannot be mistaken for protection that is actually on.
 */
export async function verifyCaptcha(
  token: string | null | undefined,
  secret: string | undefined,
  ip: string | null,
): Promise<CaptchaResult> {
  if (!secret) return { ok: true, reason: 'captcha_not_configured' };
  if (!token) return { ok: false, reason: 'captcha_missing' };

  const form = new URLSearchParams({ secret, response: token });
  if (ip) form.set('remoteip', ip);

  try {
    const res = await fetch(TURNSTILE, {
      method: 'POST',
      headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
      body: form,
    });
    if (!res.ok) return { ok: false, reason: 'captcha_unreachable' };

    const data = (await res.json()) as { success?: boolean };
    return data.success ? { ok: true, reason: 'captcha_ok' } : { ok: false, reason: 'captcha_failed' };
  } catch {
    // A captcha outage must not become a free pass.
    return { ok: false, reason: 'captcha_unreachable' };
  }
}
