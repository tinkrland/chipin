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

## what is still missing

the ledger still pools a project's money into `project:<id>:available`. the
purpose is recorded but not yet structural. three changes remain:

1. **per-item escrow.** capture should credit `item:<id>:escrow` rather than the
   project pot, so the money is bound to the bucket at the ledger level. then
   `project_available_minor` becomes the sum of its items' escrow, and a payout
   cannot be funded from a different bucket's money.
2. **disbursement, not withdrawal.** replace `request_payout` with
   `request_disbursement(item_id, destination)` where the destination is the
   item's vendor. the rpc refuses any destination that is not the item's vendor.
3. **refund from escrow.** a failed or abandoned bucket returns money to its
   backers from its own escrow account, never to the builder.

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
