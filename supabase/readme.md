# chipin.build: backend foundation

the deterministic core of chipin: projects, unit-priced resource blocks,
partial funding, and a money trail that cannot lie. postgres / supabase, no
application server required for any of the invariants below.

everything here runs and is covered by an executable test suite. nothing in
this document is aspirational.

---

## the short version of how i'd build it

five decisions carry the whole design. everything else follows from them.

**1. a resource block is a unit rate plus a quantity target, stored as integers.**
not a "goal amount". `$4.00 / GPU hour × 6 hours` is
`unit_price_minor = 400`, `unit_scale = 1000`, `qty_target_scaled = 6000`.
money is integer minor units; quantity is a scaled integer. there is no float
column in this schema and no float in any function. half an hour is
`qty_scaled = 500` and costs exactly 200. a third of an hour is 333 milli-units
and costs 133 after documented half-up rounding.

**2. the client never sends an amount. it sends a quantity; the server quotes.**
`quote_contribution(item, qty)` and `quote_contribution_for_amount(item, cents)`
are the only two ways a price is produced. a browser cannot decide what an hour
of gpu costs, and the amount that gets captured is derived from stored integers
by a pure `IMMUTABLE` function, so the same row always quotes the same price.

**3. progress is derived, never stored.**
there is no `funded_cents` column to drift. `v_item_progress` sums *paid*
contributions, so a refund, a failed capture or a manual correction can never
leave a stale number behind. a cached counter is the classic way these products
start showing a progress bar that disagrees with the ledger; deriving removes
the entire class of bug.

**4. money movement is quote → capture → ledger, and every step is idempotent.**
a contribution is created `pending` with an `idempotency_key` unique per
contributor, so a double-tap on "chip in" returns the first row instead of
charging twice. a capture arrives only through `apply_payment_event()`, which is
unique on `(provider, provider_event_id)` at the *table* level, so a replayed
webhook is physically impossible rather than merely unlikely. every capture
writes a balanced double-entry ledger row, and a deferred constraint trigger
refuses to commit an unbalanced transaction.

**5. history is immutable, so the maths can never be rewritten retroactively.**
the moment an item has one paid contribution, its unit rate, scale and target
freeze (trigger-enforced). a contribution's quantity and amount freeze at insert
(trigger-enforced). ledger rows reject update and delete. if you need to change
the price of a gpu hour, you add a new item; you don't rewrite what people
already bought.

why this matters for the product claim: "every contribution visibly moves a real
task closer to happening" is only credible if the progress bar is a *derived
consequence of settled money*. that is what this schema guarantees.

---

## what's in the box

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
    20261224230000_chipin_create_contribution.sql  the actor is a parameter; anon loses the door
    20261224240000_chipin_item_escrow.sql  money lands on the item; payouts retired
    20261224250000_chipin_purchase.sql     payee sets, binding scope, the purchase quote
    20261224260000_chipin_fulfilment.sql   a plan, a lease, and the purchase that ends it
    20261224270000_chipin_domains.sql      registrars as a payee kind; a renewal is tld-scoped
    20261224280000_chipin_tax_allowance.sql  reserve is charge plus allowance; the allowance is never spent
    20261224290000_chipin_registry_fees.sql  the registry fee is in the charge, not the allowance
    20261224300000_chipin_privacy_fees.sql   the registry fee and whois privacy are two columns
    20261224310000_chipin_floor_coherence.sql  the floor is a per-charge cost; no bucket may be stranded
    20261224320000_chipin_item_closure.sql     a bucket has an exit; closing stops funding, not spending
    20261224330000_chipin_refund_settlement.sql  a refund is a debt until settle_refund pays it
    20261224340000_chipin_refund_executor.sql  claim_refunds, release_refund, and the lease that stops a double refund
    20261224350000_chipin_registry_ends.sql    a registry chipin ends on a day, a project chipin does not
    20261224360000_chipin_bucket_catalogue.sql bucket shapes exist before any vendor sells them
    20261224370000_chipin_item_amendments.sql   a live bucket can be corrected, and the change is recorded
    20261224380000_chipin_project_amendments.sql the verdict follows the ask, and a deadline can move
    20261224390000_chipin_price_drift.sql      a vendor can reprice under a bucket, so say by how much
    20261224400000_chipin_refund_request.sql   two doors into one refund, and a backer can ask
    20261224410000_chipin_bucket_groups.sql     a bucket is a group and a subheading, not a flat label
    20261224420000_chipin_eight_buckets.sql     the eight shelves a builder shops in, with their unit framing
    20261224430000_chipin_payee_adapters.sql    a payee names the adapter that buys for it, or says nobody has
    20261224440000_chipin_queue_adapter_state.sql the queue says readiness beside the money plan
    20261224450000_chipin_claim_needs_adapter.sql a payee nobody can buy from is not claimed
    20261224460000_chipin_adapter_categories.sql    an adapter declares the categories it can buy
    20261224470000_chipin_item_category.sql       an item records what kind of thing it is
    20261224480000_chipin_claim_needs_category.sql a claim needs the adapter to declare the item's category
    20261224490000_chipin_disbursement_adapter.sql the worker asks who can buy for this payee
  functions/
    stripe-checkout/index.ts               contribution -> Stripe Checkout Session
    stripe-webhook/index.ts                verified Stripe events -> one database call
    outbox-worker/index.ts                 drains deliveries, expires lapsed holds
    purchase-execute/index.ts              claims a disbursement, buys it, records the purchase
    connect-onboarding/index.ts            builder -> express account -> onboarding link
    contribute/index.ts                    the guest door: guard, verify the token, then write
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
    1800_entry_points.sql                  anon has no door; the gateway cannot be impersonated
    1900_escrow.sql                        money leaves its own item, only where its route allows
    2000_purchase.sql                      a payee must be able to sell it; the set freezes; the quote is arithmetic
    2100_fulfilment.sql                    exclusive claims, price from the offer, unspent money back on the item
    2200_domains.sql                       a domain is held at one registrar, so the set is one
    2300_tax_allowance.sql                 a list price is not a budget; reserve is not spend
    2400_registry_fees.sql                 the advertised price is not the charge
    2500_privacy_fees.sql                  two flat fees, two reasons; gen.xyz sells privacy
    2600_floor_coherence.sql               no unfundable bucket, no stranded remainder, money printed as money
    2700_item_closure.sql                  closing releases holds, refuses a live purchase, and refunds nobody
    2800_refund_settlement.sql             recording a refund is not paying one
    2900_refund_executor.sql               one worker per debt, and unpayable debts are not claimed
    3000_registry_ends.sql                 the split is in the schema, and the worker ends the right ones
    3100_bucket_catalogue.sql              created first, populated later, and the shape is authoritative
    3200_item_amendments.sql               what may move after money is in, and what may never move
    3300_project_amendments.sql            raising a funded bucket's target reopens it; an ended registry stays ended
    3400_price_drift.sql                   a reprice is reported, never enforced, and an amendment clears it
    3500_refund_request.sql                who may ask, and that the money is still there
    3600_bucket_taxonomy.sql                every category has a heading, and a domain is a renewable
    3700_payee_adapters.sql                 a vendor we cannot pay is a worklist item, not a silence
    3800_queue_adapter_state.sql             plan_ok and adapter_ready are different questions
    4000_item_category.sql                  a bucket that cannot say what it is is on the worklist
    4200_claim_needs_category.sql            the wrong declaration does not make a claim
    3900_claim_needs_adapter.sql             the claim reads the adapter, so a gap costs no attempt
    4000_adapter_categories.sql             a declaration needs an adapter and dies with it
    run.sh
```

there is also [`docs/spec-review.md`](../docs/spec-review.md): a review of an
external build spec, what it gets right, what it would break, and the order i
would build the remaining pieces in.

### data model

```
profiles ─┬─ projects ─┬─ resource_items ─┬─ contributions ─── ledger_transactions
          │            │                  │                     └─ ledger_entries
          │            └─ build_logs ─────┘
          └─ provider_presets (reference data, public read)
```

`build_logs` is the closing of the loop: the funded run, and what it produced.

### the internal `chipin` schema

ledger, provider events and the outbox live in `chipin`, which postgrest does
not expose and which no api role has privileges on. it exists so that money is
auditable and side effects are replay-safe, without any of it being reachable
over http.

`chipin.domain_events` is an append-only outbox. emails, notifications and
analytics should read from it rather than being fired inline: a payment is
announced exactly once, and a failed email can be retried without touching money.

---

## rpc surface

| function | who | what it does |
|---|---|---|
| `quote_contribution(item_id, qty_scaled)` | anon, auth | quantity → exact price |
| `quote_contribution_for_amount(item_id, amount_minor)` | anon, auth | price → quantity, floored, clamped to remaining |
| `start_contribution(item_id, qty, key, msg, anon, email, cover_fees)` | auth only | creates the pending row for a signed-in backer. price computed here, never supplied. enforces the floor and reserves the units |
| `start_contribution_for(actor, ...)` | service role only | the gateway's entry point. a null `actor` is the guest path |
| `item_progress(item_id)` | anon, auth | detail-page progress; owners can read their drafts |
| `checkout_terms()` | anon, auth | minimum contribution and fee-cover parameters, so the ui can warn early |
| `create_profile(handle, display_name)` | auth | first-run profile |
| `apply_payment_event(provider, event_id, contribution_id, ref, amount, payload)` | service role | the only path from money to progress |
| `record_payment_failure(provider, event_id, contribution_id, code, payload)` | service role | declined capture |
| `refund_contribution(contribution_id, reason)` | service role | reverses the ledger out of the item's escrow, reopens the item |
| `request_disbursement(item_id, destination_kind, destination_ref, amount, key)` | auth | the owner asks for one item's money to leave, to the destination its route allows |
| `settle_disbursement(disbursement_id, provider_ref)` | service role | money left; `disbursed_pending` -> `platform:clearing` |
| `fail_disbursement(disbursement_id, reason)` | service role | money returns to that item's escrow |
| `request_payout(project_id, amount, key)` | retired | raises; money leaves per item now |
| `claim_expired_quotes(limit)` | service role | cron housekeeping, `SKIP LOCKED` |
| `prune_rate_limits(keep)` | service role | cron housekeeping for the abuse counters |
| `attach_provider_session(contribution_id, provider, session_id)` | service role | binds a checkout session to a contribution, once |
| `lookup_contribution(provider, session_id, payment_ref)` | service role | finds a contribution from whatever id stripe is holding |
| `expire_contribution(provider, event_id, contribution_id, reason)` | service role | a lapsed checkout, distinct from a failure |
| `claim_outbox(worker, limit, lock_seconds, channels)` | service role | takes an exclusive, channel-scoped batch |
| `consume_ip_limit(ip, action, max, window)` | service role | counts an attempt against an address. 0 means refused |
| `complete_outbox(delivery_id, worker)` | service role | only the claim holder may mark it delivered |
| `fail_outbox(delivery_id, worker, error, max_attempts)` | service role | schedules a retry, or dead-letters it |
| `quotes_needing_session_expiry(limit)` | service role | holds that have outlived the hold clock |

example: two backers cover two of six gpu hours.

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

## capacity and the fee floor

two rules that are cheap in the schema and expensive to retrofit.

### a pending contribution is a reservation

`start_contribution` locks the item row, then computes:

```
available = target - funded - reserved
```

where `reserved` is the sum of pending contributions that could still be paid: a
live checkout, or an unexpired quote. two backers quoting the last two units at
the same moment serialize on that lock, and the second one sees zero.

this is why there is no capacity check at capture time. a capture only moves a
row from `pending` to `paid`, which leaves `funded + reserved` unchanged, so the
invariant held at quote time still holds when the money lands. checking again at
capture would be checking a number that cannot have moved.

the bar and the shelf are different numbers, and `v_item_progress` exposes both:

| column | means |
|---|---|
| `qty_remaining_scaled` | target minus funded. what the progress bar shows |
| `qty_reserved_scaled` | held by checkouts in flight |
| `qty_available_scaled` | what a new backer can actually take |

if the invariant is ever bypassed, by a manual insert or by switching
`allow_overflow` off after the fact, `chipin.v_overfunded_items` returns the
offending rows. it should always be empty, and it is a signal rather than a
repair: nothing here gets silently corrected.

### quoting is not free

reservations are only safe if quoting costs something. since a pending
contribution holds its units, an unauthenticated caller could quote every
remaining unit on an item and never pay, freezing it for as long as the checkout
lives. two limits sit in `start_contribution`, both configurable in
`chipin.settings`:

| limit | default | what it stops |
|---|---|---|
| `max_open_quotes_per_item` | 2 | one identity stacking holds on an item |
| `max_quotes_per_hour` | 60 | hammering the quote path |

they run last, after every other validation, so an attempt is only charged
against the allowance once it was otherwise valid. the idempotency lookup runs
before them, so a backer who refreshes the page is never locked out of their own
quote by a retry.

the counter is one row per (scope, action, fixed window) with a conditional
upsert, so it is race-free without a scan: two concurrent callers at the limit
cannot both succeed, because the second one's `WHERE` clause is re-evaluated
against the row the first one just committed. a fixed window rather than a
sliding one is a deliberate trade. a caller can burst across a boundary, which
at 60 per hour is not worth the extra machinery.

**what this does not fix, and what does.** one attacker with one identity and
one live checkout can still hold an item until the hold clock runs out, because
per-identity limits cannot see a session, and capping how much a single backer
may hold would break the product: covering the whole tab is a feature rather
than an attack. the fix is in the outbox worker. once a session has been held
longer than `max_checkout_hold_minutes`, the worker asks stripe to expire it and
then releases the row, so capacity comes back the same way an abandoned quote
does. see [the outbox](#the-outbox).

guest scopes are emails, so a guest can rotate them. identity limits are
advisory for guests; per-ip limits belong at the edge, where the ip is actually
visible.

### the floor protects the net, not the gross

a $1 chip-in loses 32.9% to 2.9% + 30¢. that is a product decision rather than a
bug, so it is one row in `chipin.settings`:

| amount | processing | effective |
|---|---|---|
| $1.00 | 32.9¢ | 32.9% |
| $2.00 | 35.8¢ | 17.9% |
| $4.00 | 41.6¢ | 10.4% |
| $24.00 | 99.6¢ | 4.15% |

the default floor is 200 minor units ($2.00), which still allows half an hour of
a $4.00 gpu. lower it to 100 in one `update` if $1 chip-ins matter more than
margin.

`start_contribution` refuses a quote below the floor, and it checks
`amount_minor` (what the project receives) rather than the total charged, so a
fee cover cannot be used to sneak a sub-minimum contribution through.

known simplification: the floor is stored in minor units, so it assumes one
currency in practice. real multi-currency support means one settings row per
currency, which changes this table and none of its callers.

### fee cover

opt-in per contribution, through `p_cover_fees`. the platform grosses up so the
project still receives the full unit value:

```
gross = ceil((net + fixed) * 10000 / (10000 - bps))
```

`amount_minor` keeps meaning exactly what it always meant: the value credited to
the item. the cover is a separate column, and `total_charge_minor` is
**generated** from the two, so it cannot disagree with its parts. that generated
column is what stripe charges, and the cover appears as its own line item on the
receipt so a backer can see what they covered.

the ledger splits three ways on capture and reverses symmetrically on refund:

| leg | capture | refund |
|---|---|---|
| `platform:clearing` | debit total | credit total |
| `project:<id>:available` | credit net | debit net |
| `platform:fees` | credit cover | debit cover |

`platform:fees` was reserved and unused before this. it now holds whatever
backers chose to cover, which gives chipin's processing cost a home in the books
instead of quietly reducing what a project received.

`public.checkout_terms()` exposes the floor and the fee parameters to the client,
so a chip in button can warn before someone hits the floor.

## money out

**read `docs/disbursement-model.md` first.** this section is mostly history:
`0024` replaced the payout path with per-item escrow. what follows describes the
ledger rules that survived, then what changed.

the short version of what changed:

| before 0024 | since 0024 |
|---|---|
| capture credits `project:<id>:available` | capture credits `item:<id>:escrow` |
| one pot per project | one pot per bucket |
| `request_payout(project, amount)` | `request_disbursement(item, destination, amount)` |
| the bound was the project balance | the bound is that item's escrow |
| any destination | only the destination the route allows |

`request_payout` now raises. it is kept, rather than dropped, so an old client
gets a sentence explaining the replacement instead of a missing function.

moving money off the platform is the one operation the database owns
completely, so all of it is still enforced in sql.

### the ceiling is the ledger

there is no `balance` column. `chipin.item_escrow_minor(item_id)` is credits
minus debits on `item:<id>:escrow`, and `request_disbursement` refuses anything
above it. same reasoning as the progress bar: a stored number is a number that
can drift, and this one would drift into spending money that is not there.

`request_disbursement` locks the item row, so two concurrent requests serialise
and the second one sees the first one's debit. it then debits escrow
immediately and credits `item:<id>:disbursed_pending`. the money is still that
item's, it is just no longer spendable twice.

### three legs, one settlement

| step | debit | credit |
|---|---|---|
| request | `item:<id>:escrow` | `item:<id>:disbursed_pending` |
| settle | `item:<id>:disbursed_pending` | `platform:clearing` |
| fail | `item:<id>:disbursed_pending` | `item:<id>:escrow` |

settling and failing are guarded by the row's own status: only a `requested`
disbursement can move, and only once. a settled or failed row is history, so
reversing one is a new row rather than an edit.

### escrow is allowed to go negative

a refund after a disbursement is a real event: the money is already with the
vendor. clamping the balance at zero would hide it and make the next
disbursement look fundable. instead escrow goes negative, `v_item_escrow` shows
it, and `request_disbursement` refuses while it is negative. someone has to
notice and settle it, which is the right amount of friction.

### why the pot had to go

`0015` bounded a payout by the project's balance, and a project balance is a
shared pot: money raised for a gpu hour could be withdrawn and spent on a
domain. `0019` recorded each item's purpose, but recording is not enforcing, and
the money still pooled.

after `0024` there is no account in which two buckets share a balance. the
enforcement is therefore structural rather than procedural: `request_disbursement`
cannot pay bucket b out of bucket a's money because bucket b's escrow account
holds nothing. the route check then narrows it further, so a `vendor_direct`
bucket can only ever pay a vendor, and a `refund_only` or `external` bucket can
only ever pay nobody.

### the floor is a batching policy

connect charges 0.25% + 25c per transfer and $2 per monthly active account. a $5
payout costs 26c, which is 5.2%. a $25 payout costs 31c, which is 1.2%.
`min_payout_minor` defaults to 2500 for that reason rather than for tidiness.

### what the worker decides, and what it refuses to decide

`functions/payout-execute` claims requested payouts, creates a stripe transfer
with an idempotency key of `chipin-payout-<id>`, and calls `confirm_payout`. it
never computes a balance and never books anything itself.

failures are split on purpose. transient ones (network, 5xx, rate limit) leave
the row locked and say nothing, because the lock ttl is the retry. permanent
ones (bad account, closed account) fail the payout, which returns the money to
`available` so the builder can ask again.

one case is logged loudly rather than swallowed: a transfer that succeeds while
`confirm_payout` fails. the money moved and the books did not record it. that
needs a human, not a retry.

connect state arrives through the same verified webhook: `account.updated`
mirrors `charges_enabled` and `payouts_enabled` onto the profile by account id.
a payout is refused unless `payouts_enabled` is true.

---

### onboarding

`functions/connect-onboarding` moves a builder through three states:

| state | what happens |
|---|---|
| no connected account | create an express account, attach it, return an onboarding link |
| account exists, not yet payable | return a fresh onboarding link |
| `connect_payouts_enabled` | return a link to their express dashboard |

two rules in the schema back it up. the connected account id is **set once**
(a trigger refuses a swap, because swapping it would orphan every transfer
already made against the old account), and `connect_onboarded_at` is a
one-way milestone, so a later restriction does not erase the fact that
onboarding once completed.

onboarding links are never stored. they are single use and expire in minutes,
so a cached one is a broken link, and storing it would put a live credential in
a table for no reason.

the account is created with `capabilities.transfers.requested`, which is what
lets a marketplace send it money with separate charges and transfers. without
that capability the transfer in `payout-execute` is rejected, and the failure
shows up much later than the cause.

**on express being legacy.** stripe now labels express connected accounts
legacy and steers new platforms to the accounts v2 api with configurations.
this is built on v1 express deliberately: it is supported today, it is the
funds flow this schema already assumes, and v1 and v2 interoperate (a v2
account id can be passed to v1 endpoints). the four stripe calls live in four
helpers at the top of `connect-onboarding`, so moving to v2 configurations is
that file and nothing else. what it does not get you is v2's centralised
identity data, which matters if chipin ever needs one account to be both a
builder and a payer.

`account.updated` is the only writer of onboarding state. the webhook mirrors
`charges_enabled`, `payouts_enabled`, `details_submitted`, the outstanding
`requirements.currently_due` list and any `disabled_reason`, so a dashboard can
say "you still owe us a document" without calling stripe on every page load.
none of it decides whether money may move: `request_disbursement` gates a
reimbursement on `connect_payouts_enabled` alone, and `chipin.v_connect_status`
exists so the ui asks one question (`can_receive_payouts`) rather than five.

that gate applies to reimbursements only. a vendor payment needs no onboarding
at all, because chipin pays the vendor rather than the builder's account, which
is why the two destinations are not interchangeable.

## proof of spend

a receipt is the only thing between restricted money and cash, so `0020` makes
it structural: `fulfil_item` refuses a bucket that has no proof, and refuses one
that is not funded. fulfilled is terminal, because money already sent to a
vendor cannot be quietly reopened by a later refund.

throne's equivalent is a self-attested "complete" that affects nothing, which
is right for a gift you already hold and wrong here. see
`docs/registries-and-rail.md` for how proof differs by route, and why a savings
rail needs a provider webhook rather than a receipt.

## the edge guard

two things the database cannot do, because it never sees an address.

`stripe-checkout` now runs the cheapest gates first, before any database read
and before any stripe call: verify the captcha token, then spend one unit of the
address budget. both are reported in the response body, so a rejection is
diagnosable from the client rather than being an anonymous 403.

the address budget is the same race-free counter from `0011` with an `ip:` scope
prefix. the scope key is validated first: it is attacker-supplied, it lands in a
text primary key, and an unvalidated string there is a way to write unbounded
rows with chosen content. anything that is not address-shaped is refused, not
stored.

only the first hop of `x-forwarded-for` is used. the rest of that list is
proxies, and keying on the last entry would give every caller behind a proxy the
same budget.

three failure modes are deliberate:

| situation | behaviour | why |
|---|---|---|
| no captcha secret configured | allows, and says `captcha_not_configured` | refusing everything until an operator adds a key makes the function undeployable, and silence would look like protection |
| captcha service unreachable | refuses | an outage must not become a free pass |
| address limit rpc errors | 503 | a guard that fails open is not a guard |

### what closed the gap

the bypass was real: `start_contribution` was granted to `anon`, so anyone with
the publishable key could create pending rows straight against postgrest and
never touch an edge function, which is the only place an address or a captcha
can exist. the guard was protecting a door next to an open window.

`0023` splits the two paths instead of bolting a check onto one:

| caller | path | what binds them |
|---|---|---|
| signed in | `start_contribution`, unchanged | the identity limits in `0011` |
| anonymous | `contribute` -> `start_contribution_for(null, ...)` | the captcha and the address budget |

that split is the argument, not a compromise. a signed-in caller has an identity
the database can count, so identity limits are the real control and an address
adds little. a guest's identity is an email the caller chooses and can rotate at
will, so identity limits bind nothing and the edge is the only place left.

both entry points delegate to one body, `chipin.create_contribution(p_actor, ...)`,
which takes the actor as a parameter instead of reading `auth.uid()` from an
ambient jwt. three things follow:

- **the grant is not the only thing standing there.** `start_contribution`
  refuses a null actor in its body, so if a later migration re-grants execute,
  an anonymous call still cannot get through. the test asserts on the *message*
  to tell a permission denial apart from that guard.
- **the gateway's actor is verified, not decoded.** `stripe-checkout` decodes
  the `sub` claim and relies on the platform having checked the signature.
  `contribute` asks the auth server (`auth.getUser`) instead, so it stays safe
  even if it is ever deployed with jwt verification off.
- **a bogus actor is a bug, not a guest.** an actor that is not a real profile
  is refused rather than reaching the foreign key.

one cost worth naming: a signed-in backer still skips the captcha, because they
never go through the edge. that is deliberate for now. if it changes, the same
gateway already accepts a token, so the fix is routing, not new machinery.

## the bucket model

chipin is not a wishlist of things. it is a list of **metered buckets**, and the
unit is the smallest piece of one a backer can buy. that single decision has a
consequence worth stating plainly, because it is the difference between this
product and the one it is imitating:

> **the unit's size is the funding granularity.**

a bucket of twenty dollars of claude credits is not one item priced at $20. it is
twenty units of one dollar. same total, completely different product: the first
can only be bought whole, the second can be bought three dollars at a time. a
one-unit bucket is a gift wearing a bucket's clothes, so it is refused:

```sql
alter table public.resource_items
  add constraint resource_items_must_be_sliceable
  check (qty_target_scaled > unit_scale);
```

the test suite proved the point by accident: the draft fixture was a one-unit
item, and the constraint rejected it. it had been sitting there since the first
migration.

### two ways to count the same bucket

progress is stored in scaled units because that is what the money math needs.
backers read whole units, so `v_item_progress` exposes both and `v_project_wishlist`
is the ordered shelf they actually see:

| column | reads as |
|---|---|
| `qty_funded_scaled` / `qty_target_scaled` | the bar, exact |
| `unit_count_funded` / `unit_count_target` | "3 of 6 hours" |
| `unit_count_available` | whole units still buyable, rounded **up** |

rounded up on purpose: half a month funded is still a month you can buy. the
counts are for reading and sorting, never for money arithmetic.

### where the unit and the floor disagree

`1300_buckets.sql` pins a real tension rather than hiding it. a $1.19 gpu hour
means half an hour is $0.60, and the $2.00 checkout floor refuses it. so a preset
whose unit is smaller than the floor silently forces a multi-unit minimum
purchase: two hours, not one. the fine-grained presets (`neon-launch-cu-hour` at
$0.10, `replicate-gpu-second` at $0.001) are worse, needing 20 and 2000 units
respectively before a backer can pay at all.

that is not a bug in either rule, it is the two rules colliding. the resolution
is a product choice, and it belongs in the preset layer: either price presets so
one unit clears the floor, or let an item carry its own floor.

## running it

against a real supabase project:

```bash
supabase link --project-ref <your-ref>
supabase db push          # applies the migrations in order
```

locally, the whole thing including the test suite:

```bash
./supabase/tests/run.sh
```

that drops and recreates a `chipin_test` database, applies the auth stub, runs
every migration, and then runs four suites. it needs a local postgres reachable
as the `postgres` user (peer auth). current state:

```
==> 200_money_math.sql ... pass
==> 300_funding_flow.sql ... pass
==> 400_ledger.sql ... pass
==> 500_rls.sql ... pass
```

the rls suite deliberately provokes permission errors to prove they happen; the
runner hides their stderr unless a suite fails.

the edge functions have their own suite. it needs no deno, no stripe keys and no
network: it transpiles the handlers, stubs `npm:stripe` and `supabase-js`, and
runs the real code paths.

```bash
cd supabase/functions/_tests && npm install && npm test
```

```
57 passed, 0 failed
```

### what the tests actually pin down

- `$4.00/h × 6h = 2400`, `× 0.5h = 200`, `× 0.333h = 133`, `$25 × 3 months = 7500`.
- a 1-milli-unit slice clamps to 1 minor unit. no fraction of a unit is ever free.
- `$10.00` at `$4.00/h` buys 2500 milli-units, never 2501.
- the same quantity quotes the same price on every call.
- replaying an idempotency key returns the original row, even with a different
  quantity, and creates no second row.
- replaying a provider event applies nothing. a *new* event for an already-paid
  contribution applies nothing.
- a capture of the wrong amount fails the contribution and moves progress zero.
- the last capture flips the item to `funded` and stops further contributions.
- a refund reverses the ledger, drops progress, and reopens the item.
- the ledger sums to zero per currency, always.
- an unbalanced transaction cannot commit. ledger rows cannot be updated or
  deleted. quoted economics cannot be edited. frozen funding terms cannot be
  edited.
- anon cannot read or write `contributions`, cannot reach the `chipin` schema,
  cannot call `refund_contribution` or `apply_payment_event`, and cannot see
  draft projects or draft items. a stranger cannot edit your project. an owner
  can see their own draft and guest contributions on their own project.
- a checkout session binds to exactly one contribution, is set once, and cannot
  be replaced. one session id cannot serve two rows.
- a contribution with a live checkout is never auto-expired, so money can never
  arrive for a row the cron already closed.
- unattached quotes still expire on schedule.
- a pending contribution holds its units. two quotes cannot both take the last
  two, and an abandoned quote frees them the moment its window closes rather
  than when cron next runs.
- the floor rejects 198 cents and accepts exactly 200, and a fee cover cannot
  smuggle a sub-minimum contribution past it.
- gross-up is exact: `$10.00` nets at least `$10.00` after 2.9% + 30¢, and
  rounding always favours the platform, never the backer.
- a covered capture posts three balanced legs, credits the project only the net,
  and a refund gives the cover back so `platform:fees` returns to zero.
- `v_overfunded_items` is empty.
- the rate counter allows exactly its limit, denies the next call, and a denied
  call does not extend the allowance. scopes and actions do not share buckets.
- a third open quote on one item is refused, a different backer is unaffected,
  and abandoning a checkout frees the slot.
- the hourly cap holds, and replaying a successful idempotency key returns the
  original row without consuming allowance.
- a rejected attempt leaves no contribution row and reserves nothing.
- rate-limit pruning needs the service role and refuses a keep window under an
  hour.

and the two stripe handlers are exercised directly against stubs (66 assertions):
a paid session credits the exact captured amount; an unpaid session waits for
async settlement; a declined intent is recorded with its decline code; a full
refund reverses the contribution but a partial one does not; a replayed refund
is a no-op; unknown events are acknowledged; a database refusal returns 500 so
stripe retries; checkout refuses a stranger's contribution, reuses an open
session instead of creating a second charge, clamps `expires_at` above stripe's
30 minute floor, and refuses an off-site `success_url`. a covered contribution
becomes two line items that sum to the stored total, and a row whose parts
disagree with its generated total is refused rather than guessed at.

---

## stripe

checkout sessions, not payment intents directly. stripe hosts the card form, the
3ds challenge, the wallet buttons and the local payment methods, which means no
card data touches chipin and no pci scope beyond saq-a. a unit of gpu time is a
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

the two functions are thin on purpose. `stripe-checkout` decides nothing about
price: the amount comes out of the contribution row, which
`start_contribution()` produced. `stripe-webhook` verifies the signature and
calls exactly one database function. every invariant that matters lives in
postgres, so a bug in either function cannot double-credit, partially credit or
silently overfund.

### events handled

| stripe event | what happens |
|---|---|
| `checkout.session.completed` (paid) | `apply_payment_event` credits the exact `amount_total` |
| `checkout.session.completed` (unpaid) | ignored; waits for settlement |
| `checkout.session.async_payment_succeeded` | same credit path, for delayed methods |
| `checkout.session.expired` | `expire_contribution`, distinct from a failure |
| `payment_intent.payment_failed` | `record_payment_failure` with the decline code |
| `charge.refunded` (full) | `lookup_contribution` then `refund_contribution` |
| `charge.refunded` (partial) | ignored; a partial refund is a reconciliation case |
| anything else | acknowledged with 200 so stripe stops retrying |

replays are safe at three levels: `(provider, provider_event_id)` is unique in
the database, the contribution status machine makes `paid` terminal, and the
ledger refuses a second transaction of the same kind for the same contribution.
a webhook delivered five times credits once.

### one rule worth calling out

a contribution with a live checkout session is **not** auto-expired by
`claim_expired_quotes()`. stripe owns the expiry of its own session, and the
session outlives the 30 minute quote because stripe refuses an `expires_at`
under 30 minutes. without this rule, cron could close a row between a backer
entering their card and the payment landing, and chipin would take money and
refuse to credit it.

### deploying

```bash
supabase secrets set --env-file supabase/functions/.env.example
supabase functions deploy stripe-checkout
supabase functions deploy stripe-webhook --no-verify-jwt
```

`--no-verify-jwt` is not optional. stripe cannot present a supabase jwt; the
signature is the authentication. if you keep a `supabase/config.toml`, put the
same thing in it so nobody forgets:

```toml
[functions.stripe-webhook]
verify_jwt = false
```

then point a stripe webhook endpoint at
`https://<project-ref>.supabase.co/functions/v1/stripe-webhook` and subscribe to
the events above.

### local development

```bash
stripe listen --forward-to localhost:54321/functions/v1/stripe-webhook
supabase functions serve --env-file supabase/functions/.env
```

`stripe listen` prints a `whsec_...` for `STRIPE_WEBHOOK_SECRET`. use
`4242 4242 4242 4242` to pay, then `stripe trigger checkout.session.completed`
for the unhappy paths.

---

## the outbox

`chipin.domain_events` has been written since `0003` and nothing has ever read
it. `outbox-worker` is the reader, and it is deliberately thin: the database owns
every invariant, so the worker is a loop that can crash without losing anything.

### two tables, not one

the event log stays append-only. delivery state lives in
`chipin.outbox_deliveries`, one row per (event, channel), and a redelivery cannot
rewrite history. that split is the reason `0014` did not have to weaken the
append-only trigger from `0003`.

routing is a table, `chipin.event_routes`, so adding a channel is a row rather
than a migration. a channel the worker is not configured for is never claimed, so
its deliveries stay queued instead of being acknowledged and lost. that is why an
unset `RESEND_API_KEY` costs you nothing.

### the payload carries no addresses

events carry ids and money. the worker resolves the recipient at send time,
through `contributions.contributor_email` or, failing that, `auth.users`. an
immutable log should not quietly become a copy of everyone's email address, and
this way deleting a user actually deletes their address.

### claiming is exclusive, and delivery is at-least-once

`claim_outbox` takes rows with `FOR UPDATE SKIP LOCKED`, stamps `locked_by` and
bumps `attempts` in one statement. only the holder may complete or fail a
delivery, so a slow worker cannot be undercut by a fast one.

exactly-once across a network boundary is a lie. a worker that dies between
sending and completing gets its delivery retried, so the honest guarantee is
at-least-once plus handlers that tolerate a duplicate receipt email. no money
moves through this function, which is what keeps that tolerable.

retries follow a fixed ladder, `30s, 60s, 2m, 4m, 8m, 16m, 32m, then hourly`,
and after eight attempts the delivery is dead. dead letters are never claimed
again; `chipin.v_outbox_health` is where you watch them. a rising dead count means
a handler is broken, not that the queue is.

permanent failures skip the ladder. a missing recipient will still be missing in
an hour, so it is dead-lettered on the first attempt instead of burning eight.

### the hold clock

this is the fix for the gap `0012` opened. `claim_expired_quotes` skips anything
with a live checkout, which is right, but stripe's ceiling is 24 hours, so one
unpaid session could freeze an item for a day.

`attach_provider_session` now stamps `session_attached_at`, and once a hold is
older than `max_checkout_hold_minutes` (120 by default) the worker:

1. retrieves the session, because a `complete` session must not be expired
   underneath a payment that is about to be credited,
2. expires it at stripe if it is still `open`,
3. releases the row through `expire_contribution`, with a deterministic event id
   so a retry is a no-op.

step 1 is not paranoia. without it, a cron tick racing a webhook would expire the
session and then refuse the payment.

### running it

```bash
supabase functions deploy outbox-worker

# every minute
curl -X POST "$SUPABASE_URL/functions/v1/outbox-worker" \
     -H "x-chipin-worker-secret: $WORKER_SECRET"
```

the worker fails closed. no `WORKER_SECRET` means a 500, not an open door,
because anything that can call it can write to every table.

---

## decisions you may want to revisit

these are deliberate, and each one is easy to change later:

**one currency per project.** no fx inside a funding pool. `currency` lives on
the project; contributions copy it. multi-currency would need a rate source and
a policy for which rate applies at refund time.

**overfunding is refused by default.** `projects.allow_overflow` exists for the
"i'll just run a bigger batch" case, but the default is a hard stop at the
target, because "you funded 6 of 6 hours, then 7 of 6" undermines the whole
unit model.

**exact capture only.** under- or over-payment fails the contribution with
`amount_mismatch` instead of partially crediting. it is a reconciliation job,
not a silent adjustment. if you'd rather auto-refund the difference, that's a
change inside `apply_payment_event` and nowhere else.

**quotes expire in 30 minutes.** a stale quote is claimed by
`claim_expired_quotes()` and can no longer be paid. run it from cron every
minute.

**rounding is half-up, not banker's.** two backers funding the same fraction
must see the same price; banker's rounding would make it depend on which
neighbouring value the total happened to land on.

**the 1-minor-unit floor.** `quote_minor()` is pure and will return 0 for
absurdly small fractions; the rpc clamps to 1 so nothing is ever free. worth
knowing because it's the one place where the pure function and the quote differ.

**provider presets are starter data.** the 22 seeded rates are plausible
mid-2026 list prices, not a feed. builders override them per item; re-check them
before launch.

---

## not built (on purpose)

money in, end to end, is now real. what is still missing, roughly in order:

1. **deploying the gateway.** the schema and the function are in place, but
   nothing is protected until `contribute` is deployed and `CAPTCHA_SECRET` is
   set. with no secret the guard allows and says `captcha_not_configured`, which
   is the dev default rather than protection.
2. **a platform fee on top.** `platform:fees` is live now, holding whatever
   backers choose to cover. a chipin margin on top of that is a second split on
   the same transaction, not a schema change.
3. **a vendor adapter.** `functions/purchase-execute` now claims a
   disbursement, plans it, and records a purchase, but its adapter registry is
   empty on purpose: buying gpu hours from nebius or credits from openrouter
   needs a credential and an endpoint this repository does not have, and a
   placeholder would write a purchase row for a purchase that never happened.
   until an adapter lands the worker releases the claim and
   `v_disbursement_queue` says `payee_adapter_missing`. the mechanism to build
   it against is the merchant-locked card in `docs/disbursement-model.md`.
4. **refund initiation from the app.** refunds currently only flow stripe →
   chipin. the reverse needs an admin call to the stripe api plus
   `refund_contribution`, and a policy for who can do it.
5. **realtime** progress via supabase realtime on `v_item_progress`.
5. **frontend.** none of this assumes one.

the outbox worker is built (`0014`, `functions/outbox-worker`), including the
hold clock that closes the reservation-griefing gap. it ships with an
`analytics` channel that acknowledges without delivering, on purpose: that is
where a real sink plugs in.
