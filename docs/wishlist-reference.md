# Wishlist reference notes

What Throne and Amazon Wishlist actually do, and which of it chipin should take.
Researched 2026-12-24 from Throne's help centre and Amazon's wishlist behaviour.
This is input for the wishlist slice, not a decision record.

## Throne

Verified from help.throne.com:

- **Collections.** Items are grouped into named collections within a wishlist.
- **Pause.** A wishlist can be paused, which stops it accepting gifts without
  deleting anything.
- **Community Gifts (crowdfunding).** Per-item opt-in. Goal amount; contributions
  until reached; **anything past the goal moves to the creator's balance**.
- **Two floors, both explicitly "due to payment processing fees":** a **$10**
  minimum item price to enable crowdfunding, and a **$5** minimum per
  contribution.
- **One-time 9.75% service fee on the goal**, charged once for the whole
  crowdfund rather than per contribution, and **shown to backers as goal plus
  fee** (a $100 goal displays as $109.75).
- **Crowdfunding cannot be switched off once an item has contributions.**
- **Abort.** A crowdfund can be stopped at any time; funds move to the balance
  minus the unpaid fee, which is why the creator receives less than was raised.
- Adjacent but out of scope for us: Surprise Gifts, Secret Gifts, Cash Gifts,
  gift cards, gift suggestions, store reviews, Amazon wishlist import.

## Amazon Wishlist

- **Priority per item:** Highest, High, Medium, Low. This is the only ordering
  signal, and it is explicit rather than drag-and-drop.
- **Purchased / unpurchased** state, with a "don't spoil surprises" setting that
  hides purchase status from the list owner.
- Comments, quantity, multiple named lists, share with view or edit rights.

## What chipin should take

1. **Priority on items.** Amazon's Highest/High/Medium/Low is the cheapest
   possible answer to "what should I fund first", and we have no ordering at all
   today. An enum plus a stable sort, not a float `sort_order`.
2. **Collections.** Real, but only once a project routinely has more than about
   eight items. Defer.
3. **Pause at item level.** We have project `paused` and item `closed`. A
   distinct "pause" that keeps the item visible but unfundable is worth adding
   when the dashboard exists.

## What chipin should refuse, or do differently

1. **Cash gifts.** Throne has them. chipin's whole position is against the
   anonymous tip jar, so a free-floating cash fund is the one feature that would
   undo the pitch. Refuse.
2. **A 9.75% platform fee.** We do not take a cut; `platform:fees` only holds
   processing cover that backers opt into. Adopting a margin is a business
   decision, not a schema change, and it would make chipin a worse deal than
   Throne on the thing it claims to be better at.
3. **Their floors validate ours, but ours is more aggressive.** Throne requires
   $5 per contribution and $10 per crowdfunded item because of processing fees.
   Our `min_checkout_minor` defaults to 200 ($2.00). Their number is evidence
   that $2 is optimistic: at 2.9% + 30c a $2 contribution loses 17.9%. Worth
   revisiting the default to 500, or making it per-item so a $4 GPU hour can
   still be bought in one unit.
4. **Overflow.** Throne sends contributions past the goal to the creator's
   balance, which is a clean answer to a real race. We have `allow_overflow` per
   project but no stated policy for what the excess is *for*. Decide before
   launch: refund it, credit it, or hold it against the next item.
5. **Abort semantics.** Their "why did I receive less than was raised" article
   exists because aborting mid-crowdfund surprises people. If chipin ever lets a
   builder close a funded item, the backers need to be told before it happens,
   and the ledger already has the accounts to express whatever policy we pick.
