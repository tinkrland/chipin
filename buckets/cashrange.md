# cashrange: the 529 fund destination

the one bucket where the money stops being ours the moment it is given. it earns
its own page because it looks like the others and is not.

## what a 529 is
a savings plan run by a state or an educational institution for a named
beneficiary. earnings grow tax free when spent on qualified education. the
contribution itself is not deductible.

## who controls it
the account owner, usually a parent, not the person who gave. the giver never
holds the money and never gets it back. the owner generates a code and shares it,
and the gift lands in the plan and is invested on receipt.

## why it is not escrow
no holding period, no approval, no disbursement step, no refund. calling it
escrow would be a lie in the one place a lie is expensive. so the database treats
it as a destination we link to, not a rail we forward along: the route is
`external`, the bucket must carry a link, and a contribution is refused outright
for a bucket like this.

## what we give up
progress is not ours to know, because no plan sends us a webhook. and we cannot
verify that a code belongs to the named beneficiary, since only the account owner
can generate it. both are honest costs of linking rather than holding.

## why the restriction is not ours
what counts as a qualified expense is enforced by tax law, with tax and a penalty
on earnings for anything else. we do not police it, and we should not pretend our
rules are what stops misuse.
