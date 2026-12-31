# where the foundation stands

as of 2026-12-31, after the autonomous build loop stopped. every sql suite is
green from a fresh clone. this page is the handover: what the database enforces,
what it only reports, and what is still missing.

## enforced in the database

- money is integer minor units, and every balance is a ledger sum rather than a
  stored total, so no number can drift from its history.
- a bucket cannot be funded past its target, and a contribution that would leave
  a remainder under the per charge floor is refused with the amount that closes
  it.
- where money can go is frozen once a bucket has backers: gift kind, route,
  payees, external url, binding and resource key.
- a bucket's unit size cannot move once it has paid contributions, because the
  size is what every existing contribution was measured in. its price and its
  target can move, and every move is recorded and announced by trigger rather
  than by the caller.
- closing is a decision and is never re-derived. funded is arithmetic and is
  re-derived when the ask moves, so raising a target on a met bucket reopens it.
- a claim is granted only when the adapter serving the payee has declared the
  item's category, so an adapter that buys compute is never handed a domain.
- a refund needs the money to still be there: no purchase in flight, and escrow
  at least the amount.

## reported, never refused

- price drift. `v_item_price_drift` gives the shortfall per unit and, the number
  that matters, what the money already raised can no longer buy.
- the bucket catalogue. a shape exists before any vendor sells it.
- `payees_without_adapter`, the priced vendors nobody can buy from.
- `items_missing_category`, the buckets that have not said what they are.
- the refund queue. a refund is a debt until it is settled.

## not built

- the adapter registry is empty, so no vendor purchase can execute. this is why
  drift is reported rather than enforced: nothing spends yet.
- a registry whose date has passed cannot be revived, and reviving one would need
  a real reopen path for the buckets the clock closed.
- `buffer and fees` has no subheading, because a reserve is not a purchase and
  its route is undecided.
- open decisions: connect v2, and whether a 529 provider exposes an api worth
  wiring as a rail.

## the next slice

make every item record its category, then let the claim read the declaration
against it. only two of sixty six fixture buckets carry one, so the claim rule
from `8f4ec01` refuses almost everything until that is backfilled.
