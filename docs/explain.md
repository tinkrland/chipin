# what the backend recognises

this page is the map of cases. it says what the schema distinguishes, what it
marks a thing as, and what it refuses to do. read it before changing a status or
a guard: most rules here live in the database rather than in application code, so
a case that is not on this page is a case that will be refused.

## the four nouns

a **chipin** (`projects`) is the page a backer lands on. one of three kinds.

a **bucket** (`resource_items`) is a fundable slice of it, and the unit of money.
money never pools at the chipin level, so a bucket is the thing that owns money.

a **contribution** is one payment attempt. it becomes a hold, then money, or it
does not.

a **disbursement** is one attempt to spend a bucket's money. a **purchase** is
what a disbursement produced at a vendor, and it is append-only.

## the kinds of chipin, and why a date decides

`kind` is `project`, `event` or `personal`.

a project chipin is an ongoing build and has no end. a registry chipin is an
occasion, so it must carry `ends_at`, and a project chipin may not. the
constraint is `projects_registry_ends`, which makes the two impossible to confuse
rather than merely discouraged.

the date is not decoration. `close_due_registries` closes the buckets of a
registry whose day has passed, and a registry whose date has already passed
cannot be given a new one, because its buckets were closed by the clock and a
later date would not reopen them.

what the kinds do *not* split is what a bucket may be. a registry whose gifts fund
what the maker actually makes is the product, so a compute bucket in an event
registry is allowed. the split is when, not what.

## what marks a bucket

four things, and each one constrains the next.

`gift_kind` says what the money buys, and the `disbursement_route` is derived from
it by trigger, so the route is not a choice anyone makes.

| gift kind | route | who gets paid | proof |
| --- | --- | --- | --- |
| `object`, `experience` | `reimbursement` or `refund_only` | a person | a precondition |
| `savings` | `external` | nobody, we link out | not ours to know |
| `subscription`, `api_credits`, `compute`, `infrastructure` | `vendor_direct` | a vendor | corroboration only |
| `domain` | `vendor_direct` | a registrar | corroboration only |

`binding_scope` says how tied the bucket is to a vendor. `provider` names a
specific one, and only one payee may sit in it. `category` promises capacity
rather than a named vendor, allows several payees, and requires the unit to be
money (`unit_price_minor = unit_scale`), because the same hour costs different
amounts at different vendors.

`template_slug` is optional and, when set, the bucket has to match the catalogue
shape on key, label, scale, gift kind and binding. a bucket with no template is
fine: the catalogue is an offer to builders, not a gate.

## every status, and what sets it

a bucket (`chipin_item_status`) is `open`, `funded`, `closed` or `fulfilled`.

`open` to `funded` happens when a capture meets the target, never because someone
says so. `closed` is a decision: the owner stopped it, or the registry date passed.
`fulfilled` is terminal and needs a proof, and a later refund cannot reopen it.

the verdict follows the ask. if the target moves on an open or funded bucket, the
status is re-derived from what is funded. closed and fulfilled are never
re-derived, because those are decisions rather than arithmetic.

a contribution (`chipin_contribution_status`) is `pending`, `paid`, `failed`,
`expired` or `refunded`. a pending contribution is a reservation, so capacity
counts it before the money arrives.

a disbursement (`chipin_payout_status`) is `requested`, then `paid` when the
purchase records, or `failed` and `cancelled`.

a refund is not a status. `paid` to `refunded` records a debt, and
`refund_settled_at` says whether the debt has been paid. an unsettled refund is
money we owe, and it stays visible in `v_refunds_pending` until it is settled.

an amendment is a row, not a status. `chipin.item_amendments` and
`chipin.project_amendments` are append-only and written by trigger, so a change
that arrives through the api or psql is recorded too.

## where the money is

`item:<id>:escrow` holds what a bucket raised. it only leaves through a
disbursement or a refund, and it is never clamped, so a refund after a spend
drives it negative and `v_item_escrow` shows the debt.

a disbursement moves escrow to `item:<id>:disbursed_pending`, then to
`platform:clearing` when the purchase records, with any unspent remainder going
back to escrow.

a refund moves escrow to `platform:refunds_pending`, then to `platform:clearing`
when the provider confirms it. the middle exists so that "recorded" and "paid"
are not the same event.

## what it refuses, and what it says

| case | the refusal |
| --- | --- |
| a bucket whose whole target is under the floor | it names the smallest fundable bucket |
| a contribution leaving a remainder under the floor | it names the amount that closes the bucket |
| changing `unit_scale` after a payment | the size is what every contribution was measured in |
| lowering the target under what is funded | the target cannot go under the quantity funded |
| closing while a disbursement is `requested` | fail the disbursement first |
| fulfilling a closed bucket with nothing funded | there is nothing to spend |
| refunding a contribution that is not `paid` | only a paid contribution can be refunded |
| a refund while a purchase is in flight | that money is already promised |
| a refund the bucket can no longer cover | it says what the bucket holds against what is owed |
| a backer on an external bucket | refused on the money table, not in the function |
| a category bucket with no payee | nobody can deliver it, so nobody may back it |
| a second payee on a provider-bound bucket | a domain lives at one registrar |
| changing where money can go once there are backers | frozen, not amended |
| publishing a registry after its date | the date is already behind it |
| an empty amendment patch | it would look like a success |
| an amendment field that cannot move | named in the refusal |

## what is reported rather than refused

some cases must not block anything, so they are visible instead.

`v_item_price_drift` says a vendor repriced under a bucket, and how much the
money already raised can no longer buy. it never blocks a price capture, because
a price book that refuses new prices is write-only.

`v_refunds_pending` says what we owe a backer and for how long.

`v_bucket_catalogue` says which shapes exist with no vendor behind them.

`v_disbursement_queue` says `payee_adapter_missing` for a payee nobody can buy
from yet.

## who may ask for what

`refund_contribution` is the operator door and stays service_role only.
`request_refund` is the app door: the backer who paid, or the owner of the
chipin. both end in the same legs, and both are bounded by whether the money is
still there rather than by who is asking.

`amend_item` and `amend_project` are owner only. `close_item`, `fulfil_item` and
`set_item_payees` are owner only. `record_purchase` and `settle_refund` are
service_role, because a provider or a worker knows the money moved and a client
does not.

## what is not a case yet

nothing buys anything. the vendor adapter registry is empty, so a claimed
disbursement is released and the queue says `payee_adapter_missing` rather than
writing a purchase for something that never happened.

a bucket cannot hold a mix of prices. two of ten hours on a more expensive card,
or the same resource at a regional premium, is not expressible: a bucket is one
unit price and one quantity.

an ended registry cannot be revived, and there is no reopen path for a bucket.

## the shelf is eight buckets

`0042`. a bucket is the shelf a person scans, and the owner's list replaced the
guessed one. `burst / ai compute` holds fine-tuning, eval jobs, batch inference
and credit packs, because a training run and a credit pack are the same purchase
seen from two ends. `persistent nodes (vps)`, `data & state`, `saas & dev seats`,
`edge & network`, `perms & licensure`, `lab / hardware` and `buffer & fees`
complete it. a domain is no longer a block of its own: it sits under `edge &
network` with dns and egress.

each bucket carries the two things written down with it: what belongs in it, and
how a unit is usually framed. both are text, because they are the owner's words
about a shelf rather than a rule the database can enforce. a subheading is still
the category enum, so gift kinds, templates and the money rules keep speaking
the same vocabulary they already spoke.

two consequences worth knowing. a category cannot fall off the shelf: a template
points at a category through a foreign key, and the suite asserts every enum
value has exactly one subheading, so adding a category without a home fails the
build. and `buffer & fees` has no subheading on purpose, because it is a reserve
rather than a purchase and needs a route decision before it needs a category.
`v_bucket_taxonomy` left joins, so that empty bucket is on the shelf saying it is
empty rather than missing from it.
