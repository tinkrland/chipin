
# Registries and the savings rail

Two things the brief added on 2026-12-24 that are not built yet, written down
while the reasoning is fresh.

## A registry is not a project

An event registry ("creator's birthday") has no build narrative, no logs, and no
date or place. It needs a URL and a list of buckets. The current schema cannot
express it: `resource_items.project_id` is `NOT NULL`, so every bucket hangs off
a project.

The cheapest honest fix is not a second table. A project and a registry are the
same collection with different affordances:

```
alter table public.projects add column kind public.chipin_collection_kind
  not null default 'project';   -- 'project' | 'event' | 'personal'
```

Then:

- `kind = 'project'`: build logs, funding progress, the existing public page.
- `kind = 'event' | 'personal'`: no build log surface, and the page reads as a
  registry. Same buckets, same money path.
- The URL is `/<slug>` either way. No new routing concept.

What must NOT happen is a registry quietly getting project-only guarantees, so
`build_logs` gets a check that the parent collection is `kind = 'project'`.

A separate `registries` table was the other option and it loses: every money
invariant, view and RLS policy would need writing twice, and the two would drift
apart within a month.

## The savings rail is a destination, not a ledger

The brief was explicit: connect to existing 529 fund apps as a rail, do not
invent a savings product.

That fits `gift_kind = 'savings'` -> `disbursement_route = 'vendor_direct'`
already enforced in `0019`. The 529 provider is the vendor: money is forwarded
to it, and the beneficiary's plan is credited by them, not by us. We never hold
a savings balance, which is the point, because holding one would make us a
financial institution with a compliance surface we do not want.

Two consequences worth naming:

1. **The rail needs a reconciliation path.** A 529 provider credits the plan
   asynchronously, so the bucket's progress has to be confirmed by their webhook
   or API, not by our Stripe capture alone. Same shape as `account.updated`: one
   verified inbound event, one database call.
2. **`savings` should be its own route, not `vendor_direct`.** A 529
   contribution is forwarded *at contribution time* and never sits in escrow,
   while `vendor_direct` means we hold funds and pay later. Modelling both as
   `vendor_direct` would make "how much is sitting in escrow" unanswerable for
   savings buckets. Add `'rail'` to `chipin_disbursement_route` when the first
   rail is integrated, with `pass-through` semantics and no escrow account.

## Proof, by route

`0020` splits this deliberately:

| route | proof is | why |
|---|---|---|
| `vendor_direct` | corroboration | we paid the vendor, the transfer is the evidence |
| `reimbursement` | precondition | without a receipt it is cash with extra steps |
| `rail` | provider webhook | the provider is the source of truth, not the builder |

Throne's version is a self-attested "Complete" that affects nothing. That works
for a gift you already hold. It does not work when the money is restricted,
because then the receipt is the only thing making the restriction auditable.
