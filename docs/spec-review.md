# review: the gemini build spec vs. what is built

short version: it is useful, but not as a spec to follow. it is useful because it
surfaces two things we do not have (payouts and the fee floor) and one thing we
should explicitly refuse (a stored `units_funded` counter). roughly a third of it
describes what already exists in `supabase/`, a third is genuinely additive, and a
third would quietly undo the guarantees the schema was built for.

read it as a feature inventory, not an architecture.

---

## 1. where it is right and we are behind

**payouts do not exist in our schema at all.** no `stripe_connect_id`, no
`charges_enabled`, no transfer concept. the spec is correct that a marketplace
needs connect express and correct to use separate charges and transfers rather
than destination charges, because separate transfers let you hold funds and
release them on a threshold or on proof of spend. that is the right model for
"funded but not yet spent".

its fee numbers are accurate as of today:

| charge | cost | effective on a $1 chip-in | on a $4 unit | on a $24 item |
|---|---|---|---|---|
| card processing | 2.9% + 30¢ | 32.9% | 10.4% | 4.15% |
| connect payout | 0.25% + 25¢ | n/a if batched | n/a if batched | n/a if batched |
| connect account | $2 per month a payout is sent | per builder, not per chip-in | | |

**the minimum-checkout floor and the fee-cover toggle are the best idea in the
document.** our thesis is that small contributions matter, and a $1 chip-in is
wiped out by a 30¢ flat fee. `quote_minor()` will happily produce a 1-cent
contribution. that is a product hole, not a nitpick. a floor plus an optional
cover-fees toggle is the correct fix, and it needs to be enforced in the database
next to the existing capacity check, not in a react component.

**also worth taking:** `allow_partial_unlock` (release funds before 100%, which
is the entire point of partial funding), a builder-facing connect onboarding
state, proof-of-spend notifying backers, and `transfer_group` on the payment
intent.

**its `stripe_webhook_events` table is the same idea as our
`chipin.payment_events`**, which additionally records an outcome and a reason for
every event, including the ignored ones. ours is a superset; nothing to do.

---

## 2. the one thing to refuse

`wishlist_items.units_funded INTEGER NOT NULL DEFAULT 0`, incremented with
`units_funded += units_bought` inside the webhook transaction.

do not build this. it creates a second source of truth for the same number. the
truth is the set of settled chip-ins; `units_funded` is a cache of it. the spec
handles the *race* correctly with row locking, but locking does not address
*drift*: one missed webhook, one manual correction, one refund that partially
applies, one `UPDATE` from a stray admin script, and the progress bar is
permanently wrong with no way to notice. their own refund handler decrements it
`clamped at >= 0`, which is exactly the kind of clamp that hides drift instead of
revealing it.

we derive progress from paid contributions in `v_item_progress`. it cannot drift,
it cannot be clamped into lying, and it is free to recompute. keep it.

the same instinct shows up elsewhere in the spec:

- `wishlist_items.unit_price_cents` and `units_needed` are mutable with no
  freeze. a builder edits the price after people funded it and the item total no
  longer equals the sum of what was paid. ours freezes item economics once money
  lands.
- `chipins.amount_cents` is a free integer with `CHECK (> 0)` and no constraint
  tying it to `units_bought × unit_price_cents`. the row can be internally
  inconsistent.
- `status TEXT` with a comment listing valid values instead of a `CHECK` or an
  enum. same for `payout_mode`.

**no rls anywhere in the spec.** on supabase that is not a style issue. every
table it defines would be reachable through postgrest with the anon key, and
`units_funded` would be writable by anyone who can read a project page.

**no double-entry ledger.** with payouts, platform fees and refunds all in play,
"how much do we owe this builder" becomes a question you cannot answer by
summing application state. we already have `ledger_entries` with a deferred
balance constraint and a reserved `platform:fees` account. payouts drop straight
into it as a transfer out of `project:<id>:available`.

---

## 3. where both of us are wrong

the spec re-checks capacity inside the webhook, after the money is captured. so
does ours: `start_contribution` locks the item and checks remaining units, but
two concurrent quotes can both pass and both pay, and `apply_payment_event` does
not re-check capacity.

neither design prevents the last two units being sold twice; both detect it late.
the honest fix is reserving units at quote time and releasing them on expiry,
failure or capture. that is what `0010` now does: a pending contribution *is*
the reservation, so `funded + reserved <= target` holds before any money moves
and capture cannot change the sum. refusing at capture would be refusing after
the card was charged, which needs a refund to undo.

---

## 4. smaller corrections

- **`transfer_group = item_id` fragments payouts.** the spec's own stated goal is
  batching to avoid micro-payout fees, but grouping transfers per item works
  against that. group per builder and batch on a threshold or a schedule.
- **whole units only.** `units_needed INTEGER` makes "half a gpu hour"
  impossible. if the product wants 0.5 units, that needs the scaled-integer
  approach we already use (`unit_scale`).
- **`units_bought` vs `units_funded` naming** implies unit counts, while
  `amount_cents` implies money. two vocabularies for one quantity is where
  rounding bugs breed. ours uses `qty_scaled` plus `amount_minor`, derived from
  each other by one pure function.
- **issuing is a bigger commitment than it looks.** $0.10 per virtual card is
  right, but mcc restrictions do not pin a specific vendor, and issuing needs
  platform approval and a real spend-dispute process. good v2, not v1.
- **"stripe handles pricing for your users"** is a fork the spec misses. if
  stripe bills connected accounts directly, chipin pays no connect fees and also
  earns nothing, and the builder sees the fees. that is a product decision about
  who pays, not an implementation detail.
- **next.js api routes duplicating rpcs.** the spec puts the money transaction in
  application code. on supabase that belongs in a database function, where the
  lock, the guard and the ledger commit are one atomic unit.

---

## the floor is a per-charge cost, so the catalogue has to obey it

`0031` exists because the floor was treated as a comment on a unit's worth when it is really the smallest charge stripe will take without the fixed fee eating it. that is a property of the charge, and three dead ends followed from ignoring it.

a bucket whose whole target was under the floor could be created and then sat there forever. probe: 50 cents at 10 cents a unit refused every contribution, including its own total.

a bucket could be stranded the other way round. fund 9.50 of a 10.00 bucket and the last 50 cents is refused by the floor while anything payable is refused by capacity, so nobody could close it.

the refusal printed minor units as whole ones: `the minimum contribution is 200 USD (this quote is 50 USD)` for $2.00 and $0.50.

the first fix tried was to let the last contribution overshoot. that is wrong here, and the repo already said so: `700_fees_capacity` asserts that no item is funded past its target. so the rule is the other way round. a contribution may not leave a remainder smaller than the floor, and the refusal names the amount that closes the bucket instead. closing exactly leaves nothing behind, so a stranded bucket stays closable, which also recovers the ones already in the table.

the answer to the open preset question follows. do not raise or lower the floor: at 10 cents a unit the floor is 20 units, and at $1.19 an hour it is 1681 milli-hours, so a fine grained preset is not unpayable, it just cannot be bought one unit at a time. `chipin.min_qty_scaled` computes that number and `v_item_minimums` publishes it, so the shelf offers a unit count that clears the floor rather than one the floor will refuse.

## a bucket has to be able to stop

`0032` closes the last lifecycle hole: the status enum has carried `closed` since the first migration and nothing ever set it, so a bucket was open, funded, or fulfilled, forever. a registry whose date passed kept taking money it could not spend, and the only exit was refunding people one contribution at a time.

closing is about funding, not about spending, and that distinction is the whole design. it stops new money and says the target will not be chased. it does not touch what was already raised, and it refunds nobody, because a bucket that reached 60% of its hours is worth buying 60% of and only the owner can decide that. the refund queue exists for the other decision.

that required one correction: fulfilment demanded `funded`, which made closing a trap, since a bucket stopped at 60% could then never spend the 60% it had. fulfilment now accepts `funded` or `closed`, and still demands a proof. a closed bucket with nothing in it still cannot be fulfilled, because there is nothing to spend.

three rules keep closing honest. it is idempotent, because a retry must not rewrite the reason or emit a second event. it refuses while a purchase is in flight, because that money is already promised and the caller has to fail the disbursement first. and it releases only the holds that are ours, meaning the ones with no checkout session, since a live session belongs to stripe until it expires or the worker cancels it. if one of those captures after the close, the money lands in escrow and appears in the refund queue, which is honest, and assuming it will never capture is not.

the record stays coherent: a bucket cannot claim to be closed without saying when. the check runs one way only, so a bucket that was closed and later fulfilled keeps its `closed_at`, because that is what happened.

## two chipins, separated by time

`0035`. a project chipin and a registry chipin have shared one table since 0022
and were told apart by a label, which is fine for storage and useless for
behaviour. a project chipin funds a build for as long as the build takes. a
registry chipin is an occasion, and taking money after the occasion has passed
is just taking money.

so the separating fact is time, and it is one column. `projects.ends_at` is
required for a registry (event, personal) and forbidden for a project, which
makes the two impossible to confuse rather than merely discouraged. three things
follow from it: a registry cannot be published after it has ended, it stops
accepting money on its own when the day passes through
`close_due_registries()`, and the shelf can say how many days are left.

the worker reuses `close_item` from 0032 rather than reimplementing closing, so
there is one definition of what closing means: stop funding, release sessionless
holds, move no money, refund nobody. one bucket whose money is already promised
to a purchase must not stop the others closing, because that purchase is a fact.

what is deliberately not split: what a bucket may be. an event registry whose
gifts fund what the maker actually makes is the product, so a compute bucket in
a registry is not a mistake to forbid. the split is when, not what.

one test note. constructing an already-ended live registry needs
`session_replication_role = replica`, because the guard exists to stop a person
setting a past date, not to stop time producing one. the check constraint still
applies under it, which is what keeps the fixture honest.

## the catalogue is created before it is populated

`0036`. the vendor layer had a shape problem: `provider_presets` names a provider and carries a suggested price, so it is a priced thing rather than a bucket, and there was no object meaning "a bucket that exists but that nobody sells yet".

so the catalogue is now a table. `chipin.bucket_templates` holds the shape of a fundable bucket: category, unit label, scale, gift kind, binding. it carries no vendor and no price, and populating it means inserting a `payee_offers` row whose `resource_key` is the template slug. one vocabulary, so the catalogue and the price book cannot drift.

the seed is two rows, not seven, and that is the interesting part. a category bucket is only meaningful where several vendors can deliver the same thing, and `0025` already narrowed that to compute and api credits. a neon month, a registrar renewal and a 529 each belong to one vendor or rail, so they are provider-bound and arrive as templates when an adapter is populated. seeding them now would be pretending they are vendor-neutral.

the template is authoritative rather than decorative: an item that names one has to match it on resource key, label, scale, gift kind and binding, or the catalogue is glue. a bucket with no template is still allowed, because the catalogue is an offer to builders, not a gate.

`v_bucket_catalogue` answers the question the ordering creates: which shapes have no vendor yet. a row with no payees is a bucket created first and not yet populated.

## a live bucket can be corrected

`0037`. `guard_item_funding_terms` froze the price, the unit size and the target the moment one contribution was paid. that closed the hole of quietly repricing a bucket under people who had already bought into it, and opened a worse one: a builder who mispriced a unit or under-set a target could never correct it, and the only exit was to close the bucket and start again, throwing away the backers the correction was for.

the terms are now amendable on three rules and one record.

the unit's size never moves. `unit_scale` is what every existing contribution was measured against, so changing it silently reinterprets money already taken. that is the one change that is theft rather than bookkeeping, and it is the only field the amendment path will not carry.

the target may move but never below what is already funded, which was already the rule and now applies to amendments too.

the price may move either way, and that reads like a bigger deal than it is. the purchase cost is recomputed from the offer at fulfilment, never from the item's price, so repricing changes the ask to future backers and the money still needed, not what existing money buys. raising a price and raising a target are the same act, and the target was always allowed to rise.

every amendment is recorded and announced, and the record is written by a trigger rather than by the function. a change arriving through the api or psql is logged too, which is the point: an unlogged amendment is what this exists to prevent, and a log the application has to remember to write is not a log. the log is append-only, holds before and after per field, and is readable on live projects because a change to the ask is a backer's business.

`amend_item` is convenience rather than enforcement. it refuses a patch naming a field that cannot move, refuses an empty patch rather than returning the row unchanged and looking like a success, and refuses a fulfilled bucket, whose terms are history.

one test note. the unit-size rule is asserted twice, once through the function and once through a direct update, because the trigger is the layer that actually enforces it and testing only the function would leave the invariant unproven.

## the ask can move, and the verdict follows it

`0038`. the owner spotted a bug in `0037` from the product side rather than the code side: "even if your target hit, you can realize with gpu etc. you need more hours to train". raising the target on a bucket that had already reached it left the bucket `funded`, and a funded bucket refuses contributions, so the owner had just raised the ask on something nobody could pay into. the target could move and the verdict did not follow it.

the verdict now follows the arithmetic. when the target moves on a bucket that is open or funded, the status is re-derived from what is actually funded: more hours needed means open again, and putting the target back under the money means funded again. closed and fulfilled are untouched, because those are decisions rather than arithmetic, and a target change must never quietly reopen a bucket somebody closed.

the same pattern then goes one level up, because a registry's deadline lives on the project and was still frozen. `amend_project` moves a title, a tagline, a description or a registry deadline, recorded and announced the same way as a bucket amendment, by trigger rather than by the caller.

one rule is worth stating. a registry whose date has already passed cannot be given a new one. its buckets were closed by the clock, and moving the date forward would not reopen them, so the amendment would look like a revival and be a lie. that is a new registry, and the refusal says so.

## a vendor can reprice under a bucket

`0039`. the price book is append-only and the newest offer wins, which is right for prices and wrong for buckets. an item is costed against the offer once, at listing, and nothing afterwards notices when the world moves. the failure is quiet and expensive: `record_purchase` recomputes cost from the current offer and refuses a cost above the disbursement, so a bucket funded at last year's price cannot buy the thing it promised, and the owner sees a full bucket and a purchase that will not record with no number explaining why.

`public.v_item_price_drift` is that number. per listed bucket it reports the cheapest current reserve for one unit, the shortfall per unit, and the one that matters: the funded quantity at today's price less the escrow, which is what the money already raised cannot buy. it also flags an offer captured after the bucket was listed, so a reprice is visible as an event rather than as an inference.

the rule is that this is reported and never enforced. an offer row must be unable to break a bucket that already exists, because refusing a price capture retroactively would make the price book write-only in practice. the repair is an amendment, which is why `0037` had to exist first: the view tells the owner to go and make one, and the amendment history shows backers what changed and why.

one test note. the min over payees is not covered, because the fixture bucket is provider-bound and `0025` allows exactly one payee there, so min and max coincide. a category bucket with two payees is the case that exercises it, and that is the next thing to pin.

## 5. what i would build next, in order

1. ~~**minimum checkout floor and fee cover**~~ **done.** migration `0010`.
   floor and fee parameters live in `chipin.settings`, `start_contribution`
   takes `p_cover_fees`, `total_charge_minor` is a generated column, and the
   capture posts three balanced legs with the cover landing in `platform:fees`.
   the floor is checked against the net, so a cover cannot be used to dodge it.
2. ~~**capacity at capture**~~ **done, but not at capture.** reserving at quote
   time is the smaller and stronger fix: a pending contribution holds its units,
   so `funded + reserved <= target` is maintained before money moves, and a
   capture only moves a row between those two buckets. capture needs no capacity
   check because it cannot change the sum. see section 3 for why checking at
   capture, as this spec proposed, is checking too late.
3. **connect express onboarding** on the profile: `stripe_connect_id`,
   `charges_enabled`, `payouts_enabled`, plus the `account.updated` webhook.
4. **payouts as ledger transfers**, batched per builder, with `transfer_group`
   set per builder and the transfer recorded as a `payout` transaction.
5. **proof of spend**, reusing `build_logs` and the outbox that already exists.
6. **rate limiting** on checkout. still the largest unaddressed abuse gap.
