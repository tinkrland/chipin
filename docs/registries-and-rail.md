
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

## A 529 is not escrow, and not a rail we forward along

I had this wrong on the first pass. A 529 plan is:

- an account operated by a state or educational institution, for a **designated
  beneficiary**, whose earnings are free of federal tax when spent on qualified
  education expenses. Contributions are not deductible (IRS);
- **owned and controlled by the account owner**, usually a parent, not by the
  person giving money and not by us;
- gifted into through a **code the account owner generates and shares** (Ugift
  and similar), which deposits straight into the plan and is invested on
  receipt;
- **irrevocable**. No holding period, no refund, no disbursement step, because
  there is nothing left to disburse. The restriction on use is enforced by tax
  law (tax plus a 10% penalty on earnings for non-qualified use), not by a
  platform.

So the correct model is not "a rail we forward to" and certainly not escrow. It
is a **destination we link to**, and `0021` adds a route that says exactly that:

```
'vendor_direct'  we hold the money and pay the vendor
'reimbursement'  the builder buys it, we pay them back against a receipt
'refund_only'    nothing leaves but a refund
'external'       we hold nothing at all; the backer pays the provider
```

`savings` is pinned to `external`, and an external bucket must carry
`external_url` or it cannot be created, because a savings bucket with no
destination is a promise rather than a gift.

### The invariant that follows

**No contribution may ever exist for an external bucket.** It is a trigger on
`public.contributions`, not a check inside `start_contribution`, so a later code
path that forgets to ask still cannot capture money we would then be unable to
refund, escrow, disburse or prove.

Two things this costs us, both honest:

1. **Progress is not ours to know.** There is no webhook from a 529 plan to us.
   We can record intent and a link, and that is all. The view says so:
   `chipin_holds_funds` is false for these buckets, and it must never be
   presented as money raised.
2. **We cannot verify the link belongs to the beneficiary.** Only the account
   owner can generate the code, so we take their word. That is a trust problem
   the schema cannot solve, and pretending otherwise would be worse than
   surfacing it.

## Proof, by route

`0020` splits this deliberately:

| route | proof is | why |
|---|---|---|
| `vendor_direct` | corroboration | we paid the vendor, the transfer is the evidence |
| `reimbursement` | precondition | without a receipt it is cash with extra steps |
| `external` | nothing to prove | we never touch the money, so there is no claim for us to audit |

Throne's version is a self-attested "Complete" that affects nothing. That works
for a gift you already hold. It does not work when the money is restricted,
because then the receipt is the only thing making the restriction auditable.
