# Review: the Gemini build spec vs. what is built

Short version: it is useful, but not as a spec to follow. It is useful because it
surfaces two things we do not have (payouts and the fee floor) and one thing we
should explicitly refuse (a stored `units_funded` counter). Roughly a third of it
describes what already exists in `supabase/`, a third is genuinely additive, and a
third would quietly undo the guarantees the schema was built for.

Read it as a feature inventory, not an architecture.

---

## 1. Where it is right and we are behind

**Payouts do not exist in our schema at all.** No `stripe_connect_id`, no
`charges_enabled`, no transfer concept. The spec is correct that a marketplace
needs Connect Express and correct to use separate charges and transfers rather
than destination charges, because separate transfers let you hold funds and
release them on a threshold or on proof of spend. That is the right model for
"funded but not yet spent".

Its fee numbers are accurate as of today:

| Charge | Cost | Effective on a $1 chip-in | on a $4 unit | on a $24 item |
|---|---|---|---|---|
| Card processing | 2.9% + 30¢ | 32.9% | 10.4% | 4.15% |
| Connect payout | 0.25% + 25¢ | n/a if batched | n/a if batched | n/a if batched |
| Connect account | $2 per month a payout is sent | per builder, not per chip-in | | |

**The minimum-checkout floor and the fee-cover toggle are the best idea in the
document.** Our thesis is that small contributions matter, and a $1 chip-in is
wiped out by a 30¢ flat fee. `quote_minor()` will happily produce a 1-cent
contribution. That is a product hole, not a nitpick. A floor plus an optional
cover-fees toggle is the correct fix, and it needs to be enforced in the database
next to the existing capacity check, not in a React component.

**Also worth taking:** `allow_partial_unlock` (release funds before 100%, which
is the entire point of partial funding), a builder-facing Connect onboarding
state, proof-of-spend notifying backers, and `transfer_group` on the payment
intent.

**Its `stripe_webhook_events` table is the same idea as our
`chipin.payment_events`**, which additionally records an outcome and a reason for
every event, including the ignored ones. Ours is a superset; nothing to do.

---

## 2. The one thing to refuse

`wishlist_items.units_funded INTEGER NOT NULL DEFAULT 0`, incremented with
`units_funded += units_bought` inside the webhook transaction.

Do not build this. It creates a second source of truth for the same number. The
truth is the set of settled chip-ins; `units_funded` is a cache of it. The spec
handles the *race* correctly with row locking, but locking does not address
*drift*: one missed webhook, one manual correction, one refund that partially
applies, one `UPDATE` from a stray admin script, and the progress bar is
permanently wrong with no way to notice. Their own refund handler decrements it
`clamped at >= 0`, which is exactly the kind of clamp that hides drift instead of
revealing it.

We derive progress from paid contributions in `v_item_progress`. It cannot drift,
it cannot be clamped into lying, and it is free to recompute. Keep it.

The same instinct shows up elsewhere in the spec:

- `wishlist_items.unit_price_cents` and `units_needed` are mutable with no
  freeze. A builder edits the price after people funded it and the item total no
  longer equals the sum of what was paid. Ours freezes item economics once money
  lands.
- `chipins.amount_cents` is a free integer with `CHECK (> 0)` and no constraint
  tying it to `units_bought × unit_price_cents`. The row can be internally
  inconsistent.
- `status TEXT` with a comment listing valid values instead of a `CHECK` or an
  enum. Same for `payout_mode`.

**No RLS anywhere in the spec.** On Supabase that is not a style issue. Every
table it defines would be reachable through PostgREST with the anon key, and
`units_funded` would be writable by anyone who can read a project page.

**No double-entry ledger.** With payouts, platform fees and refunds all in play,
"how much do we owe this builder" becomes a question you cannot answer by
summing application state. We already have `ledger_entries` with a deferred
balance constraint and a reserved `platform:fees` account. Payouts drop straight
into it as a transfer out of `project:<id>:available`.

---

## 3. Where both of us are wrong

The spec re-checks capacity inside the webhook, after the money is captured. So
does ours: `start_contribution` locks the item and checks remaining units, but
two concurrent quotes can both pass and both pay, and `apply_payment_event` does
not re-check capacity.

Neither design prevents the last two units being sold twice; both detect it late.
The honest fix is reserving units at quote time and releasing them on expiry,
failure or capture. That is what `0010` now does: a pending contribution *is*
the reservation, so `funded + reserved <= target` holds before any money moves
and capture cannot change the sum. Refusing at capture would be refusing after
the card was charged, which needs a refund to undo.

---

## 4. Smaller corrections

- **`transfer_group = item_id` fragments payouts.** The spec's own stated goal is
  batching to avoid micro-payout fees, but grouping transfers per item works
  against that. Group per builder and batch on a threshold or a schedule.
- **Whole units only.** `units_needed INTEGER` makes "half a GPU hour"
  impossible. If the product wants 0.5 units, that needs the scaled-integer
  approach we already use (`unit_scale`).
- **`units_bought` vs `units_funded` naming** implies unit counts, while
  `amount_cents` implies money. Two vocabularies for one quantity is where
  rounding bugs breed. Ours uses `qty_scaled` plus `amount_minor`, derived from
  each other by one pure function.
- **Issuing is a bigger commitment than it looks.** $0.10 per virtual card is
  right, but MCC restrictions do not pin a specific vendor, and Issuing needs
  platform approval and a real spend-dispute process. Good V2, not V1.
- **"Stripe handles pricing for your users"** is a fork the spec misses. If
  Stripe bills connected accounts directly, chipin pays no Connect fees and also
  earns nothing, and the builder sees the fees. That is a product decision about
  who pays, not an implementation detail.
- **Next.js API routes duplicating RPCs.** The spec puts the money transaction in
  application code. On Supabase that belongs in a database function, where the
  lock, the guard and the ledger commit are one atomic unit.

---

## 5. What I would build next, in order

1. ~~**Minimum checkout floor and fee cover**~~ **Done.** Migration `0010`.
   Floor and fee parameters live in `chipin.settings`, `start_contribution`
   takes `p_cover_fees`, `total_charge_minor` is a generated column, and the
   capture posts three balanced legs with the cover landing in `platform:fees`.
   The floor is checked against the net, so a cover cannot be used to dodge it.
2. ~~**Capacity at capture**~~ **Done, but not at capture.** Reserving at quote
   time is the smaller and stronger fix: a pending contribution holds its units,
   so `funded + reserved <= target` is maintained before money moves, and a
   capture only moves a row between those two buckets. Capture needs no capacity
   check because it cannot change the sum. See section 3 for why checking at
   capture, as this spec proposed, is checking too late.
3. **Connect Express onboarding** on the profile: `stripe_connect_id`,
   `charges_enabled`, `payouts_enabled`, plus the `account.updated` webhook.
4. **Payouts as ledger transfers**, batched per builder, with `transfer_group`
   set per builder and the transfer recorded as a `payout` transaction.
5. **Proof of spend**, reusing `build_logs` and the outbox that already exists.
6. **Rate limiting** on checkout. Still the largest unaddressed abuse gap.
