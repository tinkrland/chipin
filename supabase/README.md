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
    20261222110000_chipin_stripe.sql       checkout session + payment lookup plumbing
    20261222120000_chipin_fees_and_capacity.sql  settings, fee cover, reservations
    20261222130000_chipin_abuse_limits.sql settings, rate-limit counters
    20261224100000_chipin_outbox.sql       deliveries, routing, claims, the hold clock
    20261224120000_chipin_payouts.sql      money out: ledger-bounded payouts
    20261224140000_chipin_connect.sql      connect onboarding state, requirements mirror
    20261224160000_chipin_edge_guard.sql   address limits, validated scope keys
    20261224180000_chipin_buckets.sql      buckets must be sliceable; unit counts
    20261224190000_chipin_purpose.sql      gift kind -> disbursement route, frozen once funded
    20261224200000_chipin_proof.sql        receipts: corroboration vs precondition, fulfilment
    20261224210000_chipin_external.sql     the external route: 529 is a destination, not escrow
    20261224220000_chipin_beneficiary.sql  host vs beneficiary; a plan names who it is for
  functions/
    stripe-checkout/index.ts               contribution -> Stripe Checkout Session
    stripe-webhook/index.ts                verified Stripe events -> one database call
    outbox-worker/index.ts                 drains deliveries, expires lapsed holds
    payout-execute/index.ts                claims requested payouts, transfers, settles
    connect-onboarding/index.ts            builder -> express account -> onboarding link
    .env.example
    _tests/                                runs the handlers against stubs, no Deno needed
  tests/
    000_auth_stub.sql                      local-only stub for auth.uid()/auth.role()
    100_fixtures.sql
    200_money_math.sql                     exact arithmetic, rounding, clamping
    300_funding_flow.sql                   quote, capture, replay, mismatch, expiry, guests
    400_ledger.sql                         balance, refunds, append-only, frozen terms
    500_rls.sql                            what anon / stranger / owner can actually do
    600_stripe.sql                         attach, lookup, expire, live-checkout expiry rule
    700_fees_capacity.sql                  gross-up, floor boundaries, reservations
    800_abuse_limits.sql                   counters, open-quote cap, hourly cap, pruning
    900_outbox.sql                         routing, exclusive claims, retries, dead letters
    1000_payouts.sql                       the ledger as the ceiling, settling once, overdraw
    1100_connect.sql                       set-once account, one-way milestone, payout gate
    1200_edge_guard.sql                    scope-key validation, address budgets
    1300_buckets.sql                       the five brief buckets, unit math, the floor clash
    1400_purpose.sql                       compute can never become cash; purpose freezes
    1500_proof.sql                         who may prove, what counts, fulfilment needs both
    1600_external.sql                      a bucket we do not fund refuses to be funded
    1700_beneficiary.sql                   baby shower vs birthday; build logs need a project
    run.sh
```

There is also [`docs/spec-review.md`](../docs/spec-review.md): a review of an
external build spec, what it gets right, what it would break, and the order I
would build the remaining pieces in.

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
| `start_contribution(item_id, qty, key, msg, anon, email, cover_fees)` | anon, auth | Creates the pending row. Price computed here, never supplied. Enforces the floor and reserves the units |
| `item_progress(item_id)` | anon, auth | Detail-page progress; owners can read their drafts |
| `checkout_terms()` | anon, auth | Minimum contribution and fee-cover parameters, so the UI can warn early |
| `create_profile(handle, display_name)` | auth | First-run profile |
| `apply_payment_event(provider, event_id, contribution_id, ref, amount, payload)` | service role | The only path from money to progress |
| `record_payment_failure(provider, event_id, contribution_id, code, payload)` | service role | Declined capture |
| `refund_contribution(contribution_id, reason)` | service role | Reverses the ledger, reopens the item |
| `claim_expired_quotes(limit)` | service role | Cron housekeeping, `SKIP LOCKED` |
| `prune_rate_limits(keep)` | service role | Cron housekeeping for the abuse counters |
| `attach_provider_session(contribution_id, provider, session_id)` | service role | Binds a Checkout Session to a contribution, once |
| `lookup_contribution(provider, session_id, payment_ref)` | service role | Finds a contribution from whatever id Stripe is holding |
| `expire_contribution(provider, event_id, contribution_id, reason)` | service role | A lapsed checkout, distinct from a failure |
| `claim_outbox(worker, limit, lock_seconds, channels)` | service role | Takes an exclusive, channel-scoped batch |
| `consume_ip_limit(ip, action, max, window)` | service role | Counts an attempt against an address. 0 means refused |
| `complete_outbox(delivery_id, worker)` | service role | Only the claim holder may mark it delivered |
| `fail_outbox(delivery_id, worker, error, max_attempts)` | service role | Schedules a retry, or dead-letters it |
| `quotes_needing_session_expiry(limit)` | service role | Holds that have outlived the hold clock |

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

## Capacity and the fee floor

Two rules that are cheap in the schema and expensive to retrofit.

### A pending contribution is a reservation

`start_contribution` locks the item row, then computes:

```
available = target - funded - reserved
```

where `reserved` is the sum of pending contributions that could still be paid: a
live checkout, or an unexpired quote. Two backers quoting the last two units at
the same moment serialize on that lock, and the second one sees zero.

This is why there is no capacity check at capture time. A capture only moves a
row from `pending` to `paid`, which leaves `funded + reserved` unchanged, so the
invariant held at quote time still holds when the money lands. Checking again at
capture would be checking a number that cannot have moved.

The bar and the shelf are different numbers, and `v_item_progress` exposes both:

| column | means |
|---|---|
| `qty_remaining_scaled` | target minus funded. What the progress bar shows |
| `qty_reserved_scaled` | held by checkouts in flight |
| `qty_available_scaled` | what a new backer can actually take |

If the invariant is ever bypassed, by a manual insert or by switching
`allow_overflow` off after the fact, `chipin.v_overfunded_items` returns the
offending rows. It should always be empty, and it is a signal rather than a
repair: nothing here gets silently corrected.

### Quoting is not free

Reservations are only safe if quoting costs something. Since a pending
contribution holds its units, an unauthenticated caller could quote every
remaining unit on an item and never pay, freezing it for as long as the checkout
lives. Two limits sit in `start_contribution`, both configurable in
`chipin.settings`:

| limit | default | what it stops |
|---|---|---|
| `max_open_quotes_per_item` | 2 | one identity stacking holds on an item |
| `max_quotes_per_hour` | 60 | hammering the quote path |

They run last, after every other validation, so an attempt is only charged
against the allowance once it was otherwise valid. The idempotency lookup runs
before them, so a backer who refreshes the page is never locked out of their own
quote by a retry.

The counter is one row per (scope, action, fixed window) with a conditional
upsert, so it is race-free without a scan: two concurrent callers at the limit
cannot both succeed, because the second one's `WHERE` clause is re-evaluated
against the row the first one just committed. A fixed window rather than a
sliding one is a deliberate trade. A caller can burst across a boundary, which
at 60 per hour is not worth the extra machinery.

**What this does not fix, and what does.** One attacker with one identity and
one live checkout can still hold an item until the hold clock runs out, because
per-identity limits cannot see a session, and capping how much a single backer
may hold would break the product: covering the whole tab is a feature rather
than an attack. The fix is in the outbox worker. Once a session has been held
longer than `max_checkout_hold_minutes`, the worker asks Stripe to expire it and
then releases the row, so capacity comes back the same way an abandoned quote
does. See [the outbox](#the-outbox).

Guest scopes are emails, so a guest can rotate them. Identity limits are
advisory for guests; per-IP limits belong at the edge, where the IP is actually
visible.

### The floor protects the net, not the gross

A $1 chip-in loses 32.9% to 2.9% + 30¢. That is a product decision rather than a
bug, so it is one row in `chipin.settings`:

| amount | processing | effective |
|---|---|---|
| $1.00 | 32.9¢ | 32.9% |
| $2.00 | 35.8¢ | 17.9% |
| $4.00 | 41.6¢ | 10.4% |
| $24.00 | 99.6¢ | 4.15% |

The default floor is 200 minor units ($2.00), which still allows half an hour of
a $4.00 GPU. Lower it to 100 in one `update` if $1 chip-ins matter more than
margin.

`start_contribution` refuses a quote below the floor, and it checks
`amount_minor` (what the project receives) rather than the total charged, so a
fee cover cannot be used to sneak a sub-minimum contribution through.

Known simplification: the floor is stored in minor units, so it assumes one
currency in practice. Real multi-currency support means one settings row per
currency, which changes this table and none of its callers.

### Fee cover

Opt-in per contribution, through `p_cover_fees`. The platform grosses up so the
project still receives the full unit value:

```
gross = ceil((net + fixed) * 10000 / (10000 - bps))
```

`amount_minor` keeps meaning exactly what it always meant: the value credited to
the item. The cover is a separate column, and `total_charge_minor` is
**generated** from the two, so it cannot disagree with its parts. That generated
column is what Stripe charges, and the cover appears as its own line item on the
receipt so a backer can see what they covered.

The ledger splits three ways on capture and reverses symmetrically on refund:

| leg | capture | refund |
|---|---|---|
| `platform:clearing` | debit total | credit total |
| `project:<id>:available` | credit net | debit net |
| `platform:fees` | credit cover | debit cover |

`platform:fees` was reserved and unused before this. It now holds whatever
backers chose to cover, which gives chipin's processing cost a home in the books
instead of quietly reducing what a project received.

`public.checkout_terms()` exposes the floor and the fee parameters to the client,
so a Chip In button can warn before someone hits the floor.

## Money out

**Read `docs/disbursement-model.md` first.** The payout path in `0015` is a
free-flow cash fund, which the brief later ruled out. `0019` records each item's
purpose and forbids vendor-backed money from ever being paid as cash, but the
ledger still pools at project level. Per-item escrow is the next slice.

A payout is the only operation that moves money off the platform, so the
database owns all of it.

### The ceiling is the ledger

There is no `balance` column. `chipin.project_available_minor(project_id)` is
credits minus debits on `project:<id>:available`, and `request_payout` refuses
anything above it. Same reasoning as the progress bar: a stored number is a
number that can drift, and this one would drift into paying out money that is
not there.

`request_payout` locks the project row, so two concurrent requests serialise and
the second one sees the first one's debit. It then debits `available`
immediately and credits `project:<id>:payouts_pending`. The money is still the
project's, it is just no longer spendable twice.

### Three legs, one settlement

| step | debit | credit |
|---|---|---|
| request | `available` | `payouts_pending` |
| settle | `payouts_pending` | `platform:clearing` |
| fail or cancel | `payouts_pending` | `available` |

Settling is guarded by a unique index on `(payout_id, 'payout')`. A retried
transfer cannot book twice whatever the application code does, which is the same
trick that makes a replayed webhook harmless.

### `available_minor` is allowed to go negative

A refund after a payout is a real event. Clamping the balance at zero would hide
it and make the next payout look fundable. Instead the books go negative, the
view shows it, and `request_payout` refuses while it is negative. Someone has to
notice and settle it, which is the right amount of friction.

### The floor is a batching policy

Connect charges 0.25% + 25c per transfer and $2 per monthly active account. A $5
payout costs 26c, which is 5.2%. A $25 payout costs 31c, which is 1.2%.
`min_payout_minor` defaults to 2500 for that reason rather than for tidiness.

### What the worker decides, and what it refuses to decide

`functions/payout-execute` claims requested payouts, creates a Stripe transfer
with an idempotency key of `chipin-payout-<id>`, and calls `confirm_payout`. It
never computes a balance and never books anything itself.

Failures are split on purpose. Transient ones (network, 5xx, rate limit) leave
the row locked and say nothing, because the lock TTL is the retry. Permanent
ones (bad account, closed account) fail the payout, which returns the money to
`available` so the builder can ask again.

One case is logged loudly rather than swallowed: a transfer that succeeds while
`confirm_payout` fails. The money moved and the books did not record it. That
needs a human, not a retry.

Connect state arrives through the same verified webhook: `account.updated`
mirrors `charges_enabled` and `payouts_enabled` onto the profile by account id.
A payout is refused unless `payouts_enabled` is true.

---

### Onboarding

`functions/connect-onboarding` moves a builder through three states:

| state | what happens |
|---|---|
| no connected account | create an Express account, attach it, return an onboarding link |
| account exists, not yet payable | return a fresh onboarding link |
| `connect_payouts_enabled` | return a link to their Express dashboard |

Two rules in the schema back it up. The connected account id is **set once**
(a trigger refuses a swap, because swapping it would orphan every transfer
already made against the old account), and `connect_onboarded_at` is a
one-way milestone, so a later restriction does not erase the fact that
onboarding once completed.

Onboarding links are never stored. They are single use and expire in minutes,
so a cached one is a broken link, and storing it would put a live credential in
a table for no reason.

The account is created with `capabilities.transfers.requested`, which is what
lets a marketplace send it money with separate charges and transfers. Without
that capability the transfer in `payout-execute` is rejected, and the failure
shows up much later than the cause.

**On Express being legacy.** Stripe now labels Express connected accounts
legacy and steers new platforms to the Accounts v2 API with configurations.
This is built on v1 Express deliberately: it is supported today, it is the
funds flow this schema already assumes, and v1 and v2 interoperate (a v2
account id can be passed to v1 endpoints). The four Stripe calls live in four
helpers at the top of `connect-onboarding`, so moving to v2 configurations is
that file and nothing else. What it does not get you is v2's centralised
identity data, which matters if chipin ever needs one account to be both a
builder and a payer.

`account.updated` is the only writer of onboarding state. The webhook mirrors
`charges_enabled`, `payouts_enabled`, `details_submitted`, the outstanding
`requirements.currently_due` list and any `disabled_reason`, so a dashboard can
say "you still owe us a document" without calling Stripe on every page load.
None of it decides whether money may move: `request_payout` still gates on
`connect_payouts_enabled` alone, and `chipin.v_connect_status` exists so the UI
asks one question (`can_receive_payouts`) rather than five.

## Proof of spend

A receipt is the only thing between restricted money and cash, so `0020` makes
it structural: `fulfil_item` refuses a bucket that has no proof, and refuses one
that is not funded. Fulfilled is terminal, because money already sent to a
vendor cannot be quietly reopened by a later refund.

Throne's equivalent is a self-attested "Complete" that affects nothing, which
is right for a gift you already hold and wrong here. See
`docs/registries-and-rail.md` for how proof differs by route, and why a savings
rail needs a provider webhook rather than a receipt.

## The edge guard

Two things the database cannot do, because it never sees an address.

`stripe-checkout` now runs the cheapest gates first, before any database read
and before any Stripe call: verify the captcha token, then spend one unit of the
address budget. Both are reported in the response body, so a rejection is
diagnosable from the client rather than being an anonymous 403.

The address budget is the same race-free counter from `0011` with an `ip:` scope
prefix. The scope key is validated first: it is attacker-supplied, it lands in a
text primary key, and an unvalidated string there is a way to write unbounded
rows with chosen content. Anything that is not address-shaped is refused, not
stored.

Only the first hop of `x-forwarded-for` is used. The rest of that list is
proxies, and keying on the last entry would give every caller behind a proxy the
same budget.

Three failure modes are deliberate:

| situation | behaviour | why |
|---|---|---|
| no captcha secret configured | allows, and says `captcha_not_configured` | refusing everything until an operator adds a key makes the function undeployable, and silence would look like protection |
| captcha service unreachable | refuses | an outage must not become a free pass |
| address limit RPC errors | 503 | a guard that fails open is not a guard |

### What this does not close yet

`start_contribution` is still callable directly from a browser with the anon
key, so it never passes through an edge function and the address limit cannot
apply to it. Identity limits, the open-quote cap and the capacity reservation
all still bind there, so this is not wide open, but a caller rotating guest
emails can create quotes without an address check.

Closing it properly needs contributions to go through a gateway, and that
collides with identity: a gateway calling the function with the service role
loses `auth.uid()`, and one calling it with the caller's JWT still needs the
anon grant, which is the bypass. The way through is to extract the body into
`chipin.create_contribution(p_actor, ...)`, expose
`public.start_contribution_for(p_actor, ...)` to the service role only, and
revoke the anon grant. The gateway then reads `sub` from the JWT the platform
already verified and passes it explicitly. That is the next slice, not a
one-liner, which is why it is not in this one.

## The bucket model

chipin is not a wishlist of things. It is a list of **metered buckets**, and the
unit is the smallest piece of one a backer can buy. That single decision has a
consequence worth stating plainly, because it is the difference between this
product and the one it is imitating:

> **The unit's size is the funding granularity.**

A bucket of twenty dollars of Claude credits is not one item priced at $20. It is
twenty units of one dollar. Same total, completely different product: the first
can only be bought whole, the second can be bought three dollars at a time. A
one-unit bucket is a gift wearing a bucket's clothes, so it is refused:

```sql
alter table public.resource_items
  add constraint resource_items_must_be_sliceable
  check (qty_target_scaled > unit_scale);
```

The test suite proved the point by accident: the draft fixture was a one-unit
item, and the constraint rejected it. It had been sitting there since the first
migration.

### Two ways to count the same bucket

Progress is stored in scaled units because that is what the money math needs.
Backers read whole units, so `v_item_progress` exposes both and `v_project_wishlist`
is the ordered shelf they actually see:

| column | reads as |
|---|---|
| `qty_funded_scaled` / `qty_target_scaled` | the bar, exact |
| `unit_count_funded` / `unit_count_target` | "3 of 6 hours" |
| `unit_count_available` | whole units still buyable, rounded **up** |

Rounded up on purpose: half a month funded is still a month you can buy. The
counts are for reading and sorting, never for money arithmetic.

### Where the unit and the floor disagree

`1300_buckets.sql` pins a real tension rather than hiding it. A $1.19 GPU hour
means half an hour is $0.60, and the $2.00 checkout floor refuses it. So a preset
whose unit is smaller than the floor silently forces a multi-unit minimum
purchase: two hours, not one. The fine-grained presets (`neon-launch-cu-hour` at
$0.10, `replicate-gpu-second` at $0.001) are worse, needing 20 and 2000 units
respectively before a backer can pay at all.

That is not a bug in either rule, it is the two rules colliding. The resolution
is a product choice, and it belongs in the preset layer: either price presets so
one unit clears the floor, or let an item carry its own floor.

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

The edge functions have their own suite. It needs no Deno, no Stripe keys and no
network: it transpiles the handlers, stubs `npm:stripe` and `supabase-js`, and
runs the real code paths.

```bash
cd supabase/functions/_tests && npm install && npm test
```

```
57 passed, 0 failed
```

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
- A Checkout Session binds to exactly one contribution, is set once, and cannot
  be replaced. One session id cannot serve two rows.
- A contribution with a live checkout is never auto-expired, so money can never
  arrive for a row the cron already closed.
- Unattached quotes still expire on schedule.
- A pending contribution holds its units. Two quotes cannot both take the last
  two, and an abandoned quote frees them the moment its window closes rather
  than when cron next runs.
- The floor rejects 198 cents and accepts exactly 200, and a fee cover cannot
  smuggle a sub-minimum contribution past it.
- Gross-up is exact: `$10.00` nets at least `$10.00` after 2.9% + 30¢, and
  rounding always favours the platform, never the backer.
- A covered capture posts three balanced legs, credits the project only the net,
  and a refund gives the cover back so `platform:fees` returns to zero.
- `v_overfunded_items` is empty.
- The rate counter allows exactly its limit, denies the next call, and a denied
  call does not extend the allowance. Scopes and actions do not share buckets.
- A third open quote on one item is refused, a different backer is unaffected,
  and abandoning a checkout frees the slot.
- The hourly cap holds, and replaying a successful idempotency key returns the
  original row without consuming allowance.
- A rejected attempt leaves no contribution row and reserves nothing.
- Rate-limit pruning needs the service role and refuses a keep window under an
  hour.

And the two Stripe handlers are exercised directly against stubs (66 assertions):
a paid session credits the exact captured amount; an unpaid session waits for
async settlement; a declined intent is recorded with its decline code; a full
refund reverses the contribution but a partial one does not; a replayed refund
is a no-op; unknown events are acknowledged; a database refusal returns 500 so
Stripe retries; checkout refuses a stranger's contribution, reuses an open
session instead of creating a second charge, clamps `expires_at` above Stripe's
30 minute floor, and refuses an off-site `success_url`. A covered contribution
becomes two line items that sum to the stored total, and a row whose parts
disagree with its generated total is refused rather than guessed at.

---

## Stripe

Checkout Sessions, not Payment Intents directly. Stripe hosts the card form, the
3DS challenge, the wallet buttons and the local payment methods, which means no
card data touches chipin and no PCI scope beyond SAQ-A. A unit of GPU time is a
one-off line item, so a session is the right primitive.

```
browser                     database                        stripe
  │  start_contribution()  ──▶  pending row, price computed
  │  ◀── contribution id ──
  │
  │  POST stripe-checkout  ──▶  reads the row, creates a Session
  │  ◀── checkout url ──────     attaches provider_session_id
  │
  │  ── pays on Stripe ──────────────────────────────────────▶
  │                                    webhook: session.completed
  │                            apply_payment_event() ◀────────┘
  │                            paid + ledger + progress
```

The two functions are thin on purpose. `stripe-checkout` decides nothing about
price: the amount comes out of the contribution row, which
`start_contribution()` produced. `stripe-webhook` verifies the signature and
calls exactly one database function. Every invariant that matters lives in
Postgres, so a bug in either function cannot double-credit, partially credit or
silently overfund.

### Events handled

| Stripe event | What happens |
|---|---|
| `checkout.session.completed` (paid) | `apply_payment_event` credits the exact `amount_total` |
| `checkout.session.completed` (unpaid) | Ignored; waits for settlement |
| `checkout.session.async_payment_succeeded` | Same credit path, for delayed methods |
| `checkout.session.expired` | `expire_contribution`, distinct from a failure |
| `payment_intent.payment_failed` | `record_payment_failure` with the decline code |
| `charge.refunded` (full) | `lookup_contribution` then `refund_contribution` |
| `charge.refunded` (partial) | Ignored; a partial refund is a reconciliation case |
| anything else | Acknowledged with 200 so Stripe stops retrying |

Replays are safe at three levels: `(provider, provider_event_id)` is unique in
the database, the contribution status machine makes `paid` terminal, and the
ledger refuses a second transaction of the same kind for the same contribution.
A webhook delivered five times credits once.

### One rule worth calling out

A contribution with a live Checkout Session is **not** auto-expired by
`claim_expired_quotes()`. Stripe owns the expiry of its own session, and the
session outlives the 30 minute quote because Stripe refuses an `expires_at`
under 30 minutes. Without this rule, cron could close a row between a backer
entering their card and the payment landing, and chipin would take money and
refuse to credit it.

### Deploying

```bash
supabase secrets set --env-file supabase/functions/.env.example
supabase functions deploy stripe-checkout
supabase functions deploy stripe-webhook --no-verify-jwt
```

`--no-verify-jwt` is not optional. Stripe cannot present a Supabase JWT; the
signature is the authentication. If you keep a `supabase/config.toml`, put the
same thing in it so nobody forgets:

```toml
[functions.stripe-webhook]
verify_jwt = false
```

Then point a Stripe webhook endpoint at
`https://<project-ref>.supabase.co/functions/v1/stripe-webhook` and subscribe to
the events above.

### Local development

```bash
stripe listen --forward-to localhost:54321/functions/v1/stripe-webhook
supabase functions serve --env-file supabase/functions/.env
```

`stripe listen` prints a `whsec_...` for `STRIPE_WEBHOOK_SECRET`. Use
`4242 4242 4242 4242` to pay, then `stripe trigger checkout.session.completed`
for the unhappy paths.

---

## The outbox

`chipin.domain_events` has been written since `0003` and nothing has ever read
it. `outbox-worker` is the reader, and it is deliberately thin: the database owns
every invariant, so the worker is a loop that can crash without losing anything.

### Two tables, not one

The event log stays append-only. Delivery state lives in
`chipin.outbox_deliveries`, one row per (event, channel), and a redelivery cannot
rewrite history. That split is the reason `0014` did not have to weaken the
append-only trigger from `0003`.

Routing is a table, `chipin.event_routes`, so adding a channel is a row rather
than a migration. A channel the worker is not configured for is never claimed, so
its deliveries stay queued instead of being acknowledged and lost. That is why an
unset `RESEND_API_KEY` costs you nothing.

### The payload carries no addresses

Events carry ids and money. The worker resolves the recipient at send time,
through `contributions.contributor_email` or, failing that, `auth.users`. An
immutable log should not quietly become a copy of everyone's email address, and
this way deleting a user actually deletes their address.

### Claiming is exclusive, and delivery is at-least-once

`claim_outbox` takes rows with `FOR UPDATE SKIP LOCKED`, stamps `locked_by` and
bumps `attempts` in one statement. Only the holder may complete or fail a
delivery, so a slow worker cannot be undercut by a fast one.

Exactly-once across a network boundary is a lie. A worker that dies between
sending and completing gets its delivery retried, so the honest guarantee is
at-least-once plus handlers that tolerate a duplicate receipt email. No money
moves through this function, which is what keeps that tolerable.

Retries follow a fixed ladder, `30s, 60s, 2m, 4m, 8m, 16m, 32m, then hourly`,
and after eight attempts the delivery is dead. Dead letters are never claimed
again; `chipin.v_outbox_health` is where you watch them. A rising dead count means
a handler is broken, not that the queue is.

Permanent failures skip the ladder. A missing recipient will still be missing in
an hour, so it is dead-lettered on the first attempt instead of burning eight.

### The hold clock

This is the fix for the gap `0012` opened. `claim_expired_quotes` skips anything
with a live checkout, which is right, but Stripe's ceiling is 24 hours, so one
unpaid session could freeze an item for a day.

`attach_provider_session` now stamps `session_attached_at`, and once a hold is
older than `max_checkout_hold_minutes` (120 by default) the worker:

1. retrieves the session, because a `complete` session must not be expired
   underneath a payment that is about to be credited,
2. expires it at Stripe if it is still `open`,
3. releases the row through `expire_contribution`, with a deterministic event id
   so a retry is a no-op.

Step 1 is not paranoia. Without it, a cron tick racing a webhook would expire the
session and then refuse the payment.

### Running it

```bash
supabase functions deploy outbox-worker

# every minute
curl -X POST "$SUPABASE_URL/functions/v1/outbox-worker" \
     -H "x-chipin-worker-secret: $WORKER_SECRET"
```

The worker fails closed. No `WORKER_SECRET` means a 500, not an open door,
because anything that can call it can write to every table.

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

Money in, end to end, is now real. What is still missing, roughly in order:

1. **The contribution gateway.** Address limits and the captcha now run in
   `stripe-checkout` (`0017`), but `start_contribution` is still reachable
   directly with the anon key, so neither applies to it. See "What this does not
   close yet" above for the shape of the fix. This is the biggest launch gap.
2. **A platform fee on top.** `platform:fees` is live now, holding whatever
   backers choose to cover. A chipin margin on top of that is a second split on
   the same transaction, not a schema change.
3. **Refund initiation from the app.** Refunds currently only flow Stripe →
   chipin. The reverse needs an admin call to the Stripe API plus
   `refund_contribution`, and a policy for who can do it.
4. **Realtime** progress via Supabase Realtime on `v_item_progress`.
5. **Frontend.** None of this assumes one.

The outbox worker is built (`0014`, `functions/outbox-worker`), including the
hold clock that closes the reservation-griefing gap. It ships with an
`analytics` channel that acknowledges without delivering, on purpose: that is
where a real sink plugs in.
