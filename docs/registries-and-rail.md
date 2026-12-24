
# registries and the savings rail

two things the brief added on 2026-12-24 that are not built yet, written down
while the reasoning is fresh.

## a registry is not a project

an event registry ("creator's birthday") has no build narrative, no logs, and no
date or place. it needs a url and a list of buckets. the current schema cannot
express it: `resource_items.project_id` is `NOT NULL`, so every bucket hangs off
a project.

the cheapest honest fix is not a second table. a project and a registry are the
same collection with different affordances:

```
alter table public.projects add column kind public.chipin_collection_kind
  not null default 'project';   -- 'project' | 'event' | 'personal'
```

then:

- `kind = 'project'`: build logs, funding progress, the existing public page.
- `kind = 'event' | 'personal'`: no build log surface, and the page reads as a
  registry. same buckets, same money path.
- the url is `/<slug>` either way. no new routing concept.

what must not happen is a registry quietly getting project-only guarantees, so
`build_logs` gets a check that the parent collection is `kind = 'project'`.

a separate `registries` table was the other option and it loses: every money
invariant, view and rls policy would need writing twice, and the two would drift
apart within a month.

## a 529 is not escrow, and not a rail we forward along

i had this wrong on the first pass. a 529 plan is:

- an account operated by a state or educational institution, for a **designated
  beneficiary**, whose earnings are free of federal tax when spent on qualified
  education expenses. contributions are not deductible (irs);
- **owned and controlled by the account owner**, usually a parent, not by the
  person giving money and not by us;
- gifted into through a **code the account owner generates and shares** (ugift
  and similar), which deposits straight into the plan and is invested on
  receipt;
- **irrevocable**. no holding period, no refund, no disbursement step, because
  there is nothing left to disburse. the restriction on use is enforced by tax
  law (tax plus a 10% penalty on earnings for non-qualified use), not by a
  platform.

so the correct model is not "a rail we forward to" and certainly not escrow. it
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

### the invariant that follows

**no contribution may ever exist for an external bucket.** it is a trigger on
`public.contributions`, not a check inside `start_contribution`, so a later code
path that forgets to ask still cannot capture money we would then be unable to
refund, escrow, disburse or prove.

### who lists it, and who it is for

a 529 is listed **by the person who owns the plan**. the student lists their own;
at a baby shower the parent lists it for the child. so the destination is never a
third party, and the worry i wrote down in the first pass, that we cannot verify
the link belongs to the beneficiary, was aimed at the wrong thing. the host is
the account owner. the residual risk is a typo in a code, not diversion.

what that exposed is that a registry has two people in it and the schema had
one. `0022` adds the second:

| | |
|---|---|
| `owner_id` | who runs the registry, the host |
| `beneficiary_kind` / `beneficiary_name` | who the gift is for |

they coincide for "creator's birthday" and diverge for a baby shower, which is
the case the brief named. `kind` also lands here, so a registry is a project
with `kind = 'event'` rather than a second table with a second copy of every
money invariant.

two rules come out of it, and only one of them is taste:

- **a non-self beneficiary must be named**, because otherwise the gift is
  addressed to nobody.
- **a savings bucket requires a designated beneficiary on its registry.** that
  one is law, not preference: a 529 plan names a person, so a registry
  collecting for one has to say who it is for.
- **build logs belong to projects.** letting an event registry accumulate them
  would quietly turn it back into a project with a different label.

one cost remains honest and unchanged: **progress is not ours to know.** there
is no webhook from a 529 plan to us, so the view reports `chipin_holds_funds`
false for these buckets, and they must never be presented as money raised.

## proof, by route

`0020` splits this deliberately:

| route | proof is | why |
|---|---|---|
| `vendor_direct` | corroboration | we paid the vendor, the transfer is the evidence |
| `reimbursement` | precondition | without a receipt it is cash with extra steps |
| `external` | nothing to prove | we never touch the money, so there is no claim for us to audit |

throne's version is a self-attested "complete" that affects nothing. that works
for a gift you already hold. it does not work when the money is restricted,
because then the receipt is the only thing making the restriction auditable.
