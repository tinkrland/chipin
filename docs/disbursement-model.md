# purpose-bound money

the 529 model, applied to a builder's registry.

## the principle

a registry gift is not cash. an object, an experience, a savings contribution, a
software subscription and a bundle of api credits are all the same thing: a thing
the recipient wants. so money raised for one should land on that thing, not in
the recipient's bank account.

529 plans work this way for a reason. contributions are earmarked, disbursement
goes to the qualified institution, and diversion is penalised. the constraint is
the product, not paperwork around it.

## what this invalidates

`0015` built `request_payout(project_id, amount)`, which moves a project balance
to the builder's connected account. **that is a free-flow cash fund.** it is the
right shape for a tip jar and the wrong shape for this product. it is not wrong
by accident either: it was the obvious thing to build before the brief said
"not free flow fund".

it stays in the codebase for now because it is correct for one narrow case
(refunding, and reimbursing a builder who bought a physical thing themselves),
but it must stop being the general path.

## what 0019 enforces

every item now carries `gift_kind` and `disbursement_route`, and the pairing is a
check constraint:

| gift kind | allowed route |
|---|---|
| `api_credits`, `compute`, `subscription`, `infrastructure`, `savings` | `vendor_direct` only |
| `object`, `experience` | `reimbursement` or `refund_only` |

the route is derived from the kind by a trigger, so a builder cannot ask to be
paid cash for a bucket of gpu hours. it is not an error, it is simply not a
choice. the kind is derived from the provider preset when one is attached, so
picking "runpod h100" gives you `compute` without being asked.

both fields freeze once the item has any backer, because retagging a funded
bucket from `compute` to `object` would convert restricted money into
reimbursable money. that is the bait-and-switch the constraint exists to stop,
and it would otherwise be one update away.

`v_project_wishlist` exposes `can_disburse`, which is false for a
`vendor_direct` bucket that names no vendor. a backer can see that before giving.

## what shipped

`0024` moved the money, so the purpose is now structural rather than recorded.
the three changes that were pending:

1. **per-item escrow.** capture credits `item:<id>:escrow` instead of the
   project pot. `project_available_minor` is now the sum of its items' escrows
   rather than a ledger account, so it keeps its meaning without giving anything
   a pot to share.
2. **disbursement, not withdrawal.** `request_payout` raises, and
   `request_disbursement(item_id, destination_kind, destination_ref, amount, key)`
   replaces it. the amount is bounded by that item's escrow, and the destination
   kind must be the one the item's route allows: a `vendor_direct` bucket pays a
   vendor, a `reimbursement` bucket pays the person, `refund_only` and `external`
   pay nobody.
3. **refund from escrow.** a refund debits the same item's escrow. if the money
   has already left, escrow goes negative and stays negative, so the debt is
   visible and the bucket cannot be spent again before it is settled.

what the constraint now rests on:

| layer | what it stops |
|---|---|
| the escrow account | spending bucket a's money on bucket b, because they share no balance |
| the route check | paying a vendor bucket as cash, and paying a refund-only bucket at all |
| the escrow bound | requesting more than the bucket holds |
| the status guard | editing or reversing a disbursement after the fact |

one honest gap remains, and it is the next slice: **nothing calls
`settle_disbursement` yet.** a requested disbursement moves money into
`disbursed_pending` and waits there. `functions/payout-execute` is the shape to
copy, but it is dead code now: it transfers to a builder's connect account,
which is exactly the cash route this model rules out. the replacement has to pay
a vendor, which is the card question below.

a second gap is a product question rather than a schema one: a reimbursement
still needs a human to look at the receipt. `0020` gates the money on a proof
existing, not on the proof being good.

## how money actually reaches a vendor

three mechanisms, in order of how well they preserve the constraint:

**merchant-locked virtual cards (stripe issuing).** issue a card funded by a
bucket, locked to one merchant. the builder can spend it at runpod and nowhere
else. this is the general answer: it works for any vendor with a card form, it
needs no per-vendor integration, and the restriction is enforced by the card
network rather than by our honour system.

**direct vendor integration.** pay the vendor's api directly, or top up the
account. the cleanest possible outcome, but it is one integration per vendor, so
it only makes sense for the handful that dominate.

**proof-gated reimbursement.** the builder buys it, uploads a receipt, gets paid
back. weakest of the three, because the money has already left and we are only
checking afterwards. acceptable for `object` and `experience`, which is exactly
why those two kinds are the only ones allowed to use it.

## open question: registries

a registry is not always a project. it can be an event, and it can have two
sides: the builder's side and the recipient's side. nothing in the schema
prevents modelling a registry as a project today, but "event registry" and
"project registry" may want different defaults: an event has a date, a host and
usually a physical destination, which is a `reimbursement`-shaped world rather
than a `vendor_direct` one. worth deciding before building it.
