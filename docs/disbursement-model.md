# Purpose-bound money

The 529 model, applied to a builder's registry.

## The principle

A registry gift is not cash. An object, an experience, a savings contribution, a
software subscription and a bundle of api credits are all the same thing: a thing
the recipient wants. So money raised for one should land on that thing, not in
the recipient's bank account.

529 plans work this way for a reason. Contributions are earmarked, disbursement
goes to the qualified institution, and diversion is penalised. The constraint is
the product, not paperwork around it.

## What this invalidates

`0015` built `request_payout(project_id, amount)`, which moves a project balance
to the builder's connected account. **That is a free-flow cash fund.** It is the
right shape for a tip jar and the wrong shape for this product. It is not wrong
by accident either: it was the obvious thing to build before the brief said
"not free flow fund".

It stays in the codebase for now because it is correct for one narrow case
(refunding, and reimbursing a builder who bought a physical thing themselves),
but it must stop being the general path.

## What 0019 enforces

Every item now carries `gift_kind` and `disbursement_route`, and the pairing is a
CHECK constraint:

| gift kind | allowed route |
|---|---|
| `api_credits`, `compute`, `subscription`, `infrastructure`, `savings` | `vendor_direct` only |
| `object`, `experience` | `reimbursement` or `refund_only` |

The route is derived from the kind by a trigger, so a builder cannot ask to be
paid cash for a bucket of GPU hours. It is not an error, it is simply not a
choice. The kind is derived from the provider preset when one is attached, so
picking "RunPod H100" gives you `compute` without being asked.

Both fields freeze once the item has any backer, because retagging a funded
bucket from `compute` to `object` would convert restricted money into
reimbursable money. That is the bait-and-switch the constraint exists to stop,
and it would otherwise be one UPDATE away.

`v_project_wishlist` exposes `can_disburse`, which is false for a
`vendor_direct` bucket that names no vendor. A backer can see that before giving.

## What is still missing

The ledger still pools a project's money into `project:<id>:available`. The
purpose is recorded but not yet structural. Three changes remain:

1. **Per-item escrow.** Capture should credit `item:<id>:escrow` rather than the
   project pot, so the money is bound to the bucket at the ledger level. Then
   `project_available_minor` becomes the sum of its items' escrow, and a payout
   cannot be funded from a different bucket's money.
2. **Disbursement, not withdrawal.** Replace `request_payout` with
   `request_disbursement(item_id, destination)` where the destination is the
   item's vendor. The RPC refuses any destination that is not the item's vendor.
3. **Refund from escrow.** A failed or abandoned bucket returns money to its
   backers from its own escrow account, never to the builder.

## How money actually reaches a vendor

Three mechanisms, in order of how well they preserve the constraint:

**Merchant-locked virtual cards (Stripe Issuing).** Issue a card funded by a
bucket, locked to one merchant. The builder can spend it at RunPod and nowhere
else. This is the general answer: it works for any vendor with a card form, it
needs no per-vendor integration, and the restriction is enforced by the card
network rather than by our honour system.

**Direct vendor integration.** Pay the vendor's API directly, or top up the
account. The cleanest possible outcome, but it is one integration per vendor, so
it only makes sense for the handful that dominate.

**Proof-gated reimbursement.** The builder buys it, uploads a receipt, gets paid
back. Weakest of the three, because the money has already left and we are only
checking afterwards. Acceptable for `object` and `experience`, which is exactly
why those two kinds are the only ones allowed to use it.

## Open question: registries

A registry is not always a project. It can be an event, and it can have two
sides: the builder's side and the recipient's side. Nothing in the schema
prevents modelling a registry as a project today, but "event registry" and
"project registry" may want different defaults: an event has a date, a host and
usually a physical destination, which is a `reimbursement`-shaped world rather
than a `vendor_direct` one. Worth deciding before building it.
