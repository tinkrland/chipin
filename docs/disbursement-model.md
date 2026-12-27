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
needs no per-vendor integration, and the restriction is enforced before the
money moves rather than after.

what "locked to one merchant" actually means in the api is worth being precise
about, because the naive reading is wrong. see the next section.

**direct vendor integration.** pay the vendor's api directly, or top up the
account. the cleanest possible outcome, but it is one integration per vendor, so
it only makes sense for the handful that dominate.

**proof-gated reimbursement.** the builder buys it, uploads a receipt, gets paid
back. weakest of the three, because the money has already left and we are only
checking afterwards. acceptable for `object` and `experience`, which is exactly
why those two kinds are the only ones allowed to use it.

## how hcb locks a card to a merchant

checked against the source rather than the marketing, because this decides
whether the mechanism we pick can actually hold the constraint. hcb
(`github.com/hackclub/hcb`) is the closest thing to a reference implementation:
a fiscal sponsor issuing cards against org balances.

the headline finding: **hcb does not use stripe's spend controls at all.** a
grep for `spending_controls` on cards finds nothing. every restriction lives in
a synchronous authorization webhook,
`stripe_authorization_service/webhook/handle_issuing_authorization_request.rb`,
which answers `approve?` for each `issuing_authorization.request` and returns
`{approved, metadata}` with a `declined_reason` in the metadata. stripe allows
two seconds and hcb spends them on a database read.

why not the native controls: stripe's `spending_controls` covers categories,
countries, card presence and limits, and **merchant id allowlists are still in
private preview**. a category is too coarse to pin runpod, so hcb built the
restriction themselves. that is the decisive fact for us too.

their allowlist is three layers, any one of which can permit a charge:

| layer | field | what it matches |
|---|---|---|
| network id | `merchant_lock` | stripe's merchant network id, an array |
| category | `category_lock` | mcc codes, an array |
| name | `keyword_lock` | a regex against the merchant name |

the keyword layer exists for the vendors that have no stable network id, which
is the honest admission that this problem has no clean solution.

### the balance it checks is their own ledger

`StripeCard#balance_available` reads `subledger.card_grant.balance_cents`, and
that delegates to the grant's own `ledger`. stripe's issuing balance is a float
they top up (`stripe_topups`); it is never the answer to "may this spend
happen". the card is a spend surface on an existing account, not a new pot.

this is exactly our `item:<id>:escrow`, which we already have. the mapping is
one to one: a grant is an escrow account with a card attached.

### two things they do that we should copy

**cash is blocked by category, hard.** `CASH_WITHDRAWAL_CATEGORY_CODES` is
`6010` (bank teller cash advance) and `6011` (atm). cash is the one mcc that
converts a restricted gift into an unrestricted one, so for us it is not a
setting, it is a permanent deny.

**the decline reason is data, not a log line.** `merchant_not_allowed`,
`inadequate_balance`, `event_frozen`, `cash_withdrawals_not_allowed` come back
in the webhook response metadata, so the transaction row can explain itself to
the user afterwards. our equivalent vocabulary is `vendor_mismatch`,
`insufficient_escrow`, `item_not_funded`, `route_not_spendable`.

### the hard part: we do not know the vendor's network id in advance

a merchant network id only becomes knowable from a real authorization. hcb
solves this two ways, and both are instructive:

- `hackclub/yellow_pages`, their own gem, is a curated dataset mapping network
  ids to names and categories, with a `missing_merchant_reporter` hook for ids
  it has never seen.
- when a charge is declined for `merchant_not_allowed`, the ui offers "permit
  merchant" on that transaction, which appends the network id to the grant's
  allowlist. that is trust on first use, with a human click as the gate.

for chipin this is the real design constraint, and we have one advantage they
do not: **we know the vendor when the bucket is created.** the item already
names runpod or anthropic or neon. what we do not have is that vendor's network
id, and there is no api that maps a domain to one. so the first authorization on
a bucket is inherently a leap, and the design should say so out loud rather than
pretend the lock is total:

1. the item declares a vendor by name and domain (already implied by the preset
   layer).
2. the first authorization that matches the declared vendor's name or category
   is pinned to the bucket, and is the one event that deserves a human or a
   receipt.
3. every authorization after that is a cheap comparison against the pinned id.

### what we would do differently

hcb's webhook decides per card. ours should decide per bucket, because the
bucket is the unit of purpose: the card is a projection of `item:<id>:escrow`,
so the webhook's job is "does this authorization belong to this item's vendor,
and is there escrow", not "is this cardholder allowed to shop here".

one api detail worth taking: if `pending_request.is_amount_controllable` is
true, the webhook may approve **less** than requested. that is a clean way to
make the escrow bound exact: approve `min(requested, escrow_remaining)` so a
card physically cannot overdraw a bucket. hcb does not use it; we should.

and one setting that is a real trap: if our webhook times out, stripe decides
by the endpoint's timeout setting, and `Autopilot` can approve on our behalf.
for a platform whose entire claim is that money cannot leave its bucket, the
timeout must resolve to **decline**. a down service has to fail closed.

## issuing or treasury

both were on the table, so: **issuing, and not treasury.**

treasury is a financial account: a dda or fbo account at stripe's bank partner,
holding balances, supporting cards, transfers and global payouts. it answers
"where does the money sit and how does it move by ach". it does not answer "may
this spend happen", and its merchant controls are the same issuing machinery
underneath.

that is the wrong question for us. our escrow is a bookkeeping construct in our
own ledger, deliberately not a bank account per bucket: 500 financial accounts
is not a design, and the constraint we are enforcing is about *purpose*, not
about *custody*. treasury would also put the float outside our own double-entry
books, which is the thing we have been building all along.

what issuing gives us that treasury does not is the synchronous authorization
hook: a place to say no before the money moves. that is the whole product claim.

two operational costs to accept with issuing, both visible in hcb:

- **the issuing balance must be pre-funded.** stripe declines an authorization
  when its own balance is short and the webhook never fires at all. so a float
  has to be topped up ahead of spend, which means the escrow-to-float step is
  ours to manage and reconcile.
- **one more ledger to reconcile.** our books say escrow; stripe says float and
  transactions. hcb reconciles with `canonical_transactions` and a
  `stripe_missed_webhooks` job, which is a fair warning about the size of that
  surface.

"
## the payee set and the quote

`0025` turns the two tiers into columns, and adds the arithmetic that decides
what a budget actually buys.

an item now declares `binding_scope` and `resource_key`:

| binding | promise | payees | unit |
|---|---|---|---|
| `provider` | the named product, e.g. claude | exactly one | may be the vendor's own unit |
| `category` | fungible capacity, e.g. h100 hours | a named set | money, always |

the category tier can only be `api_credits` or `compute`, because a
subscription month belongs to one vendor, a registrar renewal belongs to one
registrar, and a 529 is an external rail that chipin never funds.

the unit rule is the interesting one. "category buckets cannot name a brand
unit" would be copy, and copy cannot be enforced. so it is enforced as
arithmetic instead: `unit_price_minor = unit_scale`, which says one unit of
quantity costs one minor unit, i.e. the quantity *is* money. a bucket priced at
1000 milli-units for $1 fails the check and cannot be created, whatever its
label says.

`item_payees` is the set. two guards make it more than a list:

- **a payee must be able to sell the resource.** amd developer cloud is mi300x
  only, so it cannot be in an h100 bucket. this is the mistake the brief
  invited, and it is now a `23514` rather than a bad month later.
- **the set freezes once backed**, exactly like `disbursement_route` in 0019.
  the destination a backer saw is the destination that gets paid. the winner
  inside the set is chosen later, when the merchant is finally known, which is
  also when the merchant-locked card can be issued.

a category bucket with no payee cannot be backed at all, enforced on the
contribution rather than in the rpc, so a raw insert cannot slip past it.

### the quote is arithmetic, not judgement

`chipin.purchase_quote(item, budget)` defaults the budget to the item's escrow
and answers one question: which payee in the frozen set delivers the most for
this money. ties break on cost, then slug, so the answer never depends on row
order. both helpers are pure integer and `immutable`, so a quote is
reproducible from the offer row alone.

the surcharge is inside the cost, not beside it. openrouter charges 5.5% with
an 80 cent floor on card credit purchases, so a $20 budget buys 1895 cents of
credit and not a cent more. that number is a test.

a minimum is a refusal, not a round-up. an offer whose `min_purchase_minor`
exceeds the budget drops out of the quote instead of spending more than the
bucket holds.

offers are append-only observations with a `captured_at` and a `source_url`,
and the newest row per payee and resource wins. a price change is a new row,
never an update, so a quote can always be explained afterwards.

what is still missing: nothing calls this at fulfilment. the quote is a plan,
and a plan is not a purchase, which is the same gap `settle_disbursement` has.

## domains: a set of one

`0027` adds the first bucket whose destination is a fact rather than a choice.
porkbun, spaceship, namecheap, name.com and godaddy are seeded as payees with
`payee_kind = 'registrar'`, and a .com renewal is priced at each of them:

| registrar | .com renewal |
|---|---|
| spaceship | $9.98 |
| porkbun | $11.81 |
| namecheap | $16.98 |
| name.com | $19.99 |
| godaddy | $21.99 |

those five are **options at listing time, not a set to shop across at
fulfilment**. a domain lives at exactly one registrar, and the renewal is
charged by whoever holds the registration. picking the cheapest of five at
fulfilment would buy a renewal at a registrar that does not hold the domain,
which is not a cheaper renewal, it is nothing. so a domain bucket is
provider-bound with a set of one, and the five are what the builder picks from.

three things follow, and all three are enforced rather than documented:

**a renewal price depends on the tld.** .com at porkbun and .io at porkbun are
different products, so the resource is tld-scoped: `domain_com`, `domain_dev`,
`domain_io`. a bucket naming a bare `domain` would have to price every tld the
same, which is a lie that surfaces as a shortfall on renewal day. a tld with no
offer row cannot be listed at all, because the `0025` guard already refuses a
payee with no offer for the resource. the absence of a price row is the
enforcement, not a missing feature.

**a year does not divide.** `unit_scale` is 1 for a domain bucket, so partial
funding lands on the bucket but the purchase is whole years. the ledger can hold
$7 of an $11.81 renewal; the registrar cannot sell 0.6 of a year.

**only a registrar can renew.** the offer guard would usually catch this by
accident, but a domain bucket now refuses a payee whose kind is not `registrar`,
so the sentence says what it means.

`public.v_domain_payees` is the list a builder reads: every registrar with a
price for a tld, cheapest first, each with the url it came from and when it was
captured.

the .com column is the only one populated, because it is the one tld where all
five publish a comparable renewal price. .dev, .io and the rest are a price row
away and deliberately absent rather than guessed.

## the charge is the all-in number

`0028` made a bucket reserve more than the charge so tax cannot leave it short.
`0029` fixes the other half: the number we were reserving against was not the
charge.

a .com renewal is not one number. the registrar bills its own price, then a
registry fee on top, which for .com is icann's 20 cents per domain year. whois
privacy is a third line at registrars that sell it. `0027` seeded the advertised
renewal price and called it the charge, so at a registrar that adds the fee at
checkout the charge was 20 cents light before tax ever applied. a percentage
allowance covers that by luck, and luck is not a model.

so an offer carries five numbers:

| column | what it is |
|---|---|
| `unit_price_minor` | what the registrar advertises |
| `registry_fee_minor` | icann's fee, where the registrar bills it separately |
| `privacy_fee_minor` | whois privacy, where the registrar sells it |
| `unit_charge_minor` | the three added together, generated |
| `reserve_minor` | the charge plus the `0028` allowance |

every reader of a price reads `unit_charge_minor`, never `unit_price_minor`, so
the advertised price is not available to pass by accident.

the distinction from the allowance matters, and is why this is not just a bigger
allowance. tax is unknowable at listing time, so it is a margin that returns
when it is not charged. a registry fee is knowable, so it is part of the charge,
it is what the ledger records as spent, and it is visible in the option a
builder picks from. an allowance for a known cost is a way of not knowing
something we do know.

the registrars disagree about whether the fee is inside the advertised number,
so each row says which:

| registrar | advertised | fee | charged | a bucket must hold |
|---|---|---|---|---|
| spaceship | $9.98 | $0.20 | $10.18 | $11.20 |
| porkbun | $11.81 | $0.00 | $11.81 | $13.00 |
| namecheap | $16.98 | $0.20 | $17.18 | $18.90 |
| name.com | $19.99 | $0.20 | $20.19 | $22.21 |
| godaddy | $21.99 | $0.20 | $22.19 | $24.41 |

porkbun is the one registrar that states its price includes icann and any other
fees. the other four are seeded as charging it, and name.com and godaddy are
seeded that way because they are unverified rather than because they were
checked. the two errors are not symmetric: assuming a fee that is included
over-reserves 20 cents and the leftover leg returns it, while assuming it is
included when it is not under-reserves and refuses the purchase. the first is
free and the second is not.

the two flat fees are separate columns because they have two reasons, which
`0030` learned from gen.xyz:

| registrar | advertised | registry | privacy | charged | a bucket must hold |
|---|---|---|---|---|---|
| spaceship | $9.98 | $0.20 | $0.00 | $10.18 | $11.20 |
| porkbun | $11.81 | $0.00 | $0.00 | $11.81 | $13.00 |
| namecheap | $16.98 | $0.20 | $0.00 | $17.18 | $18.90 |
| name.com | $19.99 | $0.20 | $0.00 | $20.19 | $22.21 |
| godaddy | $21.99 | $0.20 | $0.00 | $22.19 | $24.41 |
| gen.xyz (.xyz) | $15.00 | $0.00 | $1.00 | $16.00 | $17.60 |

the registry fee is icann's, unavoidable, and the same 20 cents at every
registrar, because no registrar sets it. privacy is the registrar's own product,
optional at checkout, and it varies: free at all five .com registrars and a
dollar a year at gen.xyz. gen.xyz is also the row that proves the columns cannot
be one: its .xyz is 15.00 including icann fees, so a combined column would report
a dollar of icann fee that icann does not charge.

we buy privacy anyway, and that is a policy rather than a rule of the domain
business. a gifted domain whose whois record is public carries the details of
whoever registered it, which on a gift registry is the host, on a page that
strangers read. so the fee is in the charge, it is what the ledger records as
spent, and it shows in the option. an optional charge that we always accept is
not optional, and the column is where that decision is visible.

## the allowance, and why zero padding is a trap

`0028` exists because `0027` priced a .com renewal at porkbun's list price and
let a bucket be priced at exactly that. a registrar charges the list price plus
whatever its tax rules add on top, and the card authorization has to cover the
whole charge. a bucket priced at 1181 is a bucket that buys nothing, and the
owner did nothing wrong.

so an offer carries a `tax_bps` allowance, and two numbers come out of it:

| registrar | charged | a bucket must hold |
|---|---|---|
| spaceship | $9.98 | $10.98 |
| porkbun | $11.81 | $13.00 |
| namecheap | $16.98 | $18.68 |
| name.com | $19.99 | $21.99 |
| godaddy | $21.99 | $24.19 |

`cost_minor` is what the merchant charges. `reserve_minor` is the charge plus
the allowance, and it is what a bucket must hold to buy the thing.

**the allowance is reserved, never recorded as spent.** that distinction is the
design. if the allowance went into cost, `record_purchase` would report money
leaving for `platform:clearing` that the card never charged, and the ledger
would be wrong in the one direction nobody checks. instead the purchase records
the charge, the leftover returns to the item's escrow, and the allowance that
was not needed comes back to the bucket. a bucket holding $13.00 that buys one
porkbun renewal spends $11.81 and keeps $1.19.

delivery is solved against the reserve, not the cost, so a quote never promises
a unit the money cannot cover after tax. at porkbun, 1299 buys nothing, 1300
buys one year, and 2599 buys two, because 1181 twice with the allowance is 2599.

what the allowance is **not**: a tax rate. tax depends on the card's
jurisdiction and the merchant's registration, neither of which is known when a
bucket is listed. at a us registrar paid by a us-issued card it is usually zero,
which is why the allowance comes back rather than being spent. it is a margin
for the cases where it is not zero, and for the drift between the day a price
was captured and the day it is charged: .com renewal prices move annually, and
porkbun moved theirs on 1 november 2026.

a domain bucket priced at the list price is refused when it names a registrar,
because naming one is the moment the price can be checked against it. the
general version of that question is `purchase_quote`'s and is answered at
fulfilment as `below_minimum`; a domain bucket is the case where the answer is
knowable at listing time and must be, because there is one payee and no cheaper
alternative to fall back on.

## a refund is a debt until it is settled

a disbursement has two steps: the money leaves the item into `disbursed_pending`,
and only then does a worker post it to `platform:clearing` once the vendor has
actually been paid. refunds never got that shape. `refund_contribution` posted
straight from item escrow to `platform:clearing`, so the moment a refund was
recorded the ledger said the money was settled, whether or not anybody had sent
it back to the backer.

that was a lie in one direction and a blind spot in the other. when stripe issues
the refund first (`charge.refunded`), the money is already gone from the balance
and the ledger claimed we still held it. when the app decides to refund somebody,
nothing recorded that we owed them, so a bucket full of closed refunds looked
like money the platform had.

so `0033` makes refunds the mirror of disbursements:

| step | legs |
|---|---|
| `refund_contribution` | item escrow debit, `platform:refunds_pending` credit |
| `settle_refund` | `platform:refunds_pending` debit, `platform:clearing` credit |

the end state is identical to before, which is the point. the change is that the
middle of the journey is visible, that `v_refunds_pending` can answer "what do we
owe and for how long", and that the settlement carries the provider reference
(`re_...`) that paid it.

settling is service_role only, because it is the provider that knows the money
moved, and it is idempotent, because a webhook can fire twice and the second one
must not move money again. the stripe webhook therefore settles in the same
transaction that records the refund: by the time `charge.refunded` arrives the
money has already left, so the debt exists only for as long as it takes to write
the reference down. if that write fails the row stays in `v_refunds_pending`,
which is recoverable, and a retry of the same event settles it rather than
reporting `already_refunded` and moving on.

## the refund executor, and what localstripe can and cannot prove

`0034` adds the worker that pays the debts `0033` creates. it is deliberately the
same shape as `claim_disbursements`: an exclusive lease, an attempts cap, and
expired leases that come back on their own without a reaper.

the lease is not a nicety. a double refund is the most expensive mistake this
codebase can make, and the provider will not stop one. localstripe refunds the
same payment intent twice and answers 200 both times, and stripe's own guard is a
per-charge balance that a retry after a timeout can still slip past. so two
workers claiming the same debt is the bug that matters, and `claim_refunds` is
where it is prevented.

one case is deliberately treated as success: `charge_already_refunded`. it means
the money is already back and only the record is missing, which happens when a
webhook never arrived. retrying it forever would leave a debt on the books that
we have already paid, so the executor looks the existing refund up and settles
with its id. when the lookup finds nothing the debt is released with a reason
rather than settled with a made-up reference.

### localstripe, as a stand-in

`localstripe` is a stateful fake stripe server, and it is useful for exactly one
of the two rails this project needs:

| rail | localstripe | why |
|---|---|---|
| payments: checkout, refunds | yes | `/v1/payment_intents`, `/v1/refunds` answer, and a refund returns `re_...` |
| issuing: the merchant-locked card | no | `/v1/issuing/cards` is 404, and issuing is the whole mechanism |
| connect: builder payouts | no | `/v1/transfers` is 404, and it says so in its own readme |

so it cannot stand in for the vendor adapter. writing that adapter against a
server that has no issuing api would mean inventing a shape stripe does not have,
which is the placeholder this repository already refused once. the vendor adapter
still waits for real test-mode issuing keys.

what it did buy: the wire shape of a refund is now known rather than assumed
(`payment_intent` plus `amount` in, `re_...` out, and `reason=requested_by_customer`
is rejected outright, so the reason goes in metadata). the executor is written
against that shape.

### what the suite does not cover

`for update skip locked` is not observable from one connection: without a second
transaction holding a lock, skipping and blocking look identical. the suite
asserts the lease state, which is what a second worker actually sees, and not the
lock. the concurrency guarantee is the same mechanism `claim_disbursements` uses,
and it is honest to say it is unproven here rather than to claim a test that
passes either way.

## fulfilment: a plan, a lease, a purchase

`0026` closes the gap the last two slices left open. a disbursement could sit in
`requested` forever with money in `disbursed_pending` and nothing to move it.

**the seam.** a vendor destination is a payee in the item's frozen set, not a
string. `request_disbursement(item, 'vendor', 'gmicloud', ...)` is legal on a
bucket paid at gmicloud or nebius; `'openrouter'` on that bucket is a `23514`
naming the set. the guard only speaks when the item has payees, so every
reimbursement bucket and everything built before `0025` keeps its free-text
reference.

**the plan.** `chipin.plan_disbursement(id)` answers what this disbursement
would buy today, at the payee it already named, and it never raises. a worker
asking "can i buy this" needs a reason it can act on, and a reason is something
a test can assert. the reasons are `not_found`, `not_open:<status>`,
`not_a_purchase` for a reimbursement, `payee_not_in_set`, `no_offer`, and
`below_minimum` when the payee's floor is above the amount.

note what the plan is not: it is not the best payee in the set. `0025`'s quote
answers that question at listing time. by the time a disbursement exists the
payee has been named, so the plan is narrow on purpose.

**the lease.** claims are exclusive through `for update skip locked` and a live
lease, so two workers cannot both buy the same bucket. an expired lease is
claimable again, which is how a crashed worker's work comes back without a
separate reaper. attempts are capped at three, because the retry risk here is a
double purchase rather than a late email.

**the purchase.** `record_purchase` recomputes the price from the offer row
rather than trusting the caller, refuses a cost above the amount set aside, and
then does both ledger legs in one transaction: what was spent leaves for
`platform:clearing`, and what was not goes back to `item:<id>:escrow`. a $30
request against a $2.60 purchase leaves $27.40 on the bucket instead of
silently pocketing the change. `chipin.purchases` is append-only with one row
per disbursement, so a double buy is impossible rather than unlikely.

**the worker.** `functions/purchase-execute` is a loop, and its adapter registry
is empty. that is the honest state: no credential for a vendor purchase exists
in this repository, and a placeholder returning a fake reference would write a
purchase row for something that never happened. so an unconfigured payee
releases the claim, the money stays on the item, and the queue view says
`payee_adapter_missing` until an adapter lands.

two things the worker refuses to do. it does not fail a disbursement because a
plan could not be filled: a missing price row or a minimum above the request is
our problem, not the owner's, so the request stays open and visible. and it does
not release after a successful purchase whose recording failed. that one case
goes to a human, because a retry could buy twice.

reimbursements are out of scope here. a reimbursement pays a person, so there is
no offer to buy and nothing to plan: it stays on `settle_disbursement`, which
still works.

## open question: registries

a registry is not always a project. it can be an event, and it can have two
sides: the builder's side and the recipient's side. nothing in the schema
prevents modelling a registry as a project today, but "event registry" and
"project registry" may want different defaults: an event has a date, a host and
usually a physical destination, which is a `reimbursement`-shaped world rather
than a `vendor_direct` one. worth deciding before building it.
