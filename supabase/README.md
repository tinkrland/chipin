# chipin.build — backend foundation

The deterministic core of chipin: projects, unit-priced resource blocks,
partial funding, and a money trail that cannot lie. Postgres / Supabase, no
application server required for any of the invariants below.

Everything here runs and is covered by an executable test suite. Nothing in
this document is aspirational.

---

## The short version of how I'd build it

Five decisions carry the whole design. Everything else follows from them.

**1. A resource block is a unit rate plus a quantity target, stored as integers.**
Not a "goal amount". `$4.00 / GPU hour × 6 hours` is
`unit_price_minor = 400`, `unit_scale = 1000`, `qty_target_scaled = 6000`.
Money is integer minor units; quantity is a scaled integer. There is no float
column in this schema and no float in any function. Half an hour is
`qty_scaled = 500` and costs exactly 200. A third of an hour is 333 milli-units
and costs 133 after documented half-up rounding.

**2. The client never sends an amount. It sends a quantity; the server quotes.**
`quote_contribution(item, qty)` and `quote_contribution_for_amount(item, cents)`
are the only two ways a price is produced. A browser cannot decide what an hour
of GPU costs, and the amount that gets captured is derived from stored integers
by a pure `IMMUTABLE` function, so the same row always quotes the same price.

**3. Progress is derived, never stored.**
There is no `funded_cents` column to drift. `v_item_progress` sums *paid*
contributions, so a refund, a failed capture or a manual correction can never
leave a stale number behind. A cached counter is the classic way these products
start showing a progress bar that disagrees with the ledger; deriving removes
the entire class of bug.

**4. Money movement is quote → capture → ledger, and every step is idempotent.**
A contribution is created `pending` with an `idempotency_key` unique per
contributor, so a double-tap on "chip in" returns the first row instead of
charging twice. A capture arrives only through `apply_payment_event()`, which is
unique on `(provider, provider_event_id)` at the *table* level, so a replayed
webhook is physically impossible rather than merely unlikely. Every capture
writes a balanced double-entry ledger row, and a deferred constraint trigger
refuses to commit an unbalanced transaction.

**5. History is immutable, so the maths can never be rewritten retroactively.**
The moment an item has one paid contribution, its unit rate, scale and target
freeze (trigger-enforced). A contribution's quantity and amount freeze at insert
(trigger-enforced). Ledger rows reject UPDATE and DELETE. If you need to change
the price of a GPU hour, you add a new item; you don't rewrite what people
already bought.

Why this matters for the product claim: "every contribution visibly moves a real
task closer to happening" is only credible if the progress bar is a *derived
consequence of settled money*. That is what this schema guarantees.

---

## What's in the box

```
supabase/
  migrations/
    20261222100000_chipin_enums.sql        states are enums, not text
    20261222100100_chipin_money.sql        pure integer money/unit math
    20261222100200_chipin_tables.sql       profiles, projects, items, contributions, logs
    20261222100300_chipin_internal.sql     ledger, payment events, outbox, append-only guards
    20261222100400_chipin_functions.sql    state machine, RPCs, immutability triggers
    20261222100500_chipin_views.sql        derived progress + reconciliation views
    20261222100600_chipin_rls.sql          RLS policies and the privilege surface
    20261222100700_chipin_seed_presets.sql 22 starter provider presets
  tests/
    000_auth_stub.sql                      local-only stub for auth.uid()/auth.role()
    100_fixtures.sql
    200_money_math.sql                     exact arithmetic, rounding, clamping
    300_funding_flow.sql                   quote, capture, replay, mismatch, expiry, guests
    400_ledger.sql                         balance, refunds, append-only, frozen terms
    500_rls.sql                            what anon / stranger / owner can actually do
    run.sh
```

### Data model

```
profiles ─┬─ projects ─┬─ resource_items ─┬─ contributions ─── ledger_transactions
          │            │                  │                     └─ ledger_entries
          │            └─ build_logs ─────┘
          └─ provider_presets (reference data, public read)
```

`build_logs` is the closing of the loop: the funded run, and what it produced.

### The internal `chipin` schema

Ledger, provider events and the outbox live in `chipin`, which PostgREST does
not expose and which no API role has privileges on. It exists so that money is
auditable and side effects are replay-safe, without any of it being reachable
over HTTP.

`chipin.domain_events` is an append-only outbox. Emails, notifications and
analytics should read from it rather than being fired inline: a payment is
announced exactly once, and a failed email can be retried without touching money.

---

## RPC surface

| Function | Who | What it does |
|---|---|---|
| `quote_contribution(item_id, qty_scaled)` | anon, auth | Quantity → exact price |
| `quote_contribution_for_amount(item_id, amount_minor)` | anon, auth | Price → quantity, floored, clamped to remaining |
| `start_contribution(item_id, qty, key, msg, anon, email)` | anon, auth | Creates the pending row. Price computed here, never supplied |
| `item_progress(item_id)` | anon, auth | Detail-page progress; owners can read their drafts |
| `create_profile(handle, display_name)` | auth | First-run profile |
| `apply_payment_event(provider, event_id, contribution_id, ref, amount, payload)` | service role | The only path from money to progress |
| `record_payment_failure(provider, event_id, contribution_id, code, payload)` | service role | Declined capture |
| `refund_contribution(contribution_id, reason)` | service role | Reverses the ledger, reopens the item |
| `claim_expired_quotes(limit)` | service role | Cron housekeeping, `SKIP LOCKED` |

Example: two backers cover two of six GPU hours.

```sql
-- $4.00/hour, target 6 hours = 6000 milli-units
select * from quote_contribution(:item, 2000);
-- qty_scaled 2000 | amount_minor 800 | quote_expires_at ...

select * from start_contribution(:item, 2000, 'checkout-session-abc123');
-- pending, amount 800, idempotent on the key

-- from the webhook worker, with the service role key:
select * from apply_payment_event('stripe', 'evt_1ABC', :contribution, 'pi_9xyz', 800);
-- applied true | contribution_status paid | item_now_funded false

select item_id, qty_funded_scaled, qty_target_scaled, progress_bp, amount_funded_minor
  from v_item_progress where item_id = :item;
-- 2000 | 6000 | 3333 | 800
```

`progress_bp` is basis points, capped at 10000, truncated rather than rounded,
so 100% means actually full.

---

## Running it

Against a real Supabase project:

```bash
supabase link --project-ref <your-ref>
supabase db push          # applies the migrations in order
```

Locally, the whole thing including the test suite:

```bash
./supabase/tests/run.sh
```

That drops and recreates a `chipin_test` database, applies the auth stub, runs
every migration, and then runs four suites. It needs a local Postgres reachable
as the `postgres` user (peer auth). Current state:

```
==> 200_money_math.sql ... pass
==> 300_funding_flow.sql ... pass
==> 400_ledger.sql ... pass
==> 500_rls.sql ... pass
```

The RLS suite deliberately provokes permission errors to prove they happen; the
runner hides their stderr unless a suite fails.

### What the tests actually pin down

- `$4.00/h × 6h = 2400`, `× 0.5h = 200`, `× 0.333h = 133`, `$25 × 3 months = 7500`.
- A 1-milli-unit slice clamps to 1 minor unit. No fraction of a unit is ever free.
- `$10.00` at `$4.00/h` buys 2500 milli-units, never 2501.
- The same quantity quotes the same price on every call.
- Replaying an idempotency key returns the original row, even with a different
  quantity, and creates no second row.
- Replaying a provider event applies nothing. A *new* event for an already-paid
  contribution applies nothing.
- A capture of the wrong amount fails the contribution and moves progress zero.
- The last capture flips the item to `funded` and stops further contributions.
- A refund reverses the ledger, drops progress, and reopens the item.
- The ledger sums to zero per currency, always.
- An unbalanced transaction cannot commit. Ledger rows cannot be updated or
  deleted. Quoted economics cannot be edited. Frozen funding terms cannot be
  edited.
- Anon cannot read or write `contributions`, cannot reach the `chipin` schema,
  cannot call `refund_contribution` or `apply_payment_event`, and cannot see
  draft projects or draft items. A stranger cannot edit your project. An owner
  can see their own draft and guest contributions on their own project.

---

## Decisions you may want to revisit

These are deliberate, and each one is easy to change later:

**One currency per project.** No FX inside a funding pool. `currency` lives on
the project; contributions copy it. Multi-currency would need a rate source and
a policy for which rate applies at refund time.

**Overfunding is refused by default.** `projects.allow_overflow` exists for the
"I'll just run a bigger batch" case, but the default is a hard stop at the
target, because "you funded 6 of 6 hours, then 7 of 6" undermines the whole
unit model.

**Exact capture only.** Under- or over-payment fails the contribution with
`amount_mismatch` instead of partially crediting. It is a reconciliation job,
not a silent adjustment. If you'd rather auto-refund the difference, that's a
change inside `apply_payment_event` and nowhere else.

**Quotes expire in 30 minutes.** A stale quote is claimed by
`claim_expired_quotes()` and can no longer be paid. Run it from cron every
minute.

**Rounding is half-up, not banker's.** Two backers funding the same fraction
must see the same price; banker's rounding would make it depend on which
neighbouring value the total happened to land on.

**The 1-minor-unit floor.** `quote_minor()` is pure and will return 0 for
absurdly small fractions; the RPC clamps to 1 so nothing is ever free. Worth
knowing because it's the one place where the pure function and the quote differ.

**Provider presets are starter data.** The 22 seeded rates are plausible
mid-2026 list prices, not a feed. Builders override them per item; re-check them
before launch.

---

## Not built (on purpose)

This is the deterministic backend only. The next pieces, roughly in order:

1. **The webhook handler.** A Supabase Edge Function that verifies the payment
   provider's signature and calls `apply_payment_event`. All the hard parts
   (idempotency, amount matching, state transitions) are already enforced in the
   database, so the function is thin.
2. **Checkout session creation.** `start_contribution` → provider checkout →
   store `provider_ref`.
3. **Outbox worker.** Drain `chipin.domain_events` into email/Discord/analytics.
4. **Payouts.** `project:<id>:available` is the balance to pay out against.
   Stripe Connect or similar; the ledger already has the account for it.
5. **Fees.** `platform:fees` and the `fee` transaction kind are reserved and
   unused. Turning fees on is a ledger split, not a schema change.
6. **Rate limiting** on quoting and contribution creation (per IP and per
   identity), plus a captcha on the guest path.
7. **Realtime** progress via Supabase Realtime on `v_item_progress`.
8. **Frontend.** None of this assumes one.
