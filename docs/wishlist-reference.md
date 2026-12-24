# wishlist reference notes

what throne and amazon wishlist actually do, and which of it chipin should take.
researched 2026-12-24 from throne's help centre and amazon's wishlist behaviour.
this is input for the wishlist slice, not a decision record.

## throne

verified from help.throne.com:

- **collections.** items are grouped into named collections within a wishlist.
- **pause.** a wishlist can be paused, which stops it accepting gifts without
  deleting anything.
- **community gifts (crowdfunding).** per-item opt-in. goal amount; contributions
  until reached; **anything past the goal moves to the creator's balance**.
- **two floors, both explicitly "due to payment processing fees":** a **$10**
  minimum item price to enable crowdfunding, and a **$5** minimum per
  contribution.
- **one-time 9.75% service fee on the goal**, charged once for the whole
  crowdfund rather than per contribution, and **shown to backers as goal plus
  fee** (a $100 goal displays as $109.75).
- **crowdfunding cannot be switched off once an item has contributions.**
- **abort.** a crowdfund can be stopped at any time; funds move to the balance
  minus the unpaid fee, which is why the creator receives less than was raised.
- adjacent but out of scope for us: surprise gifts, secret gifts, cash gifts,
  gift cards, gift suggestions, store reviews, amazon wishlist import.

## amazon wishlist

- **priority per item:** highest, high, medium, low. this is the only ordering
  signal, and it is explicit rather than drag-and-drop.
- **purchased / unpurchased** state, with a "don't spoil surprises" setting that
  hides purchase status from the list owner.
- comments, quantity, multiple named lists, share with view or edit rights.

## what chipin should take

1. **priority on items.** amazon's highest/high/medium/low is the cheapest
   possible answer to "what should i fund first", and we have no ordering at all
   today. an enum plus a stable sort, not a float `sort_order`.
2. **collections.** real, but only once a project routinely has more than about
   eight items. defer.
3. **pause at item level.** we have project `paused` and item `closed`. a
   distinct "pause" that keeps the item visible but unfundable is worth adding
   when the dashboard exists.

## what chipin should refuse, or do differently

1. **cash gifts.** throne has them. chipin's whole position is against the
   anonymous tip jar, so a free-floating cash fund is the one feature that would
   undo the pitch. refuse.
2. **a 9.75% platform fee.** we do not take a cut; `platform:fees` only holds
   processing cover that backers opt into. adopting a margin is a business
   decision, not a schema change, and it would make chipin a worse deal than
   throne on the thing it claims to be better at.
3. **their floors validate ours, but ours is more aggressive.** throne requires
   $5 per contribution and $10 per crowdfunded item because of processing fees.
   our `min_checkout_minor` defaults to 200 ($2.00). their number is evidence
   that $2 is optimistic: at 2.9% + 30c a $2 contribution loses 17.9%. worth
   revisiting the default to 500, or making it per-item so a $4 gpu hour can
   still be bought in one unit.
4. **overflow.** throne sends contributions past the goal to the creator's
   balance, which is a clean answer to a real race. we have `allow_overflow` per
   project but no stated policy for what the excess is *for*. decide before
   launch: refund it, credit it, or hold it against the next item.
5. **abort semantics.** their "why did i receive less than was raised" article
   exists because aborting mid-crowdfund surprises people. if chipin ever lets a
   builder close a funded item, the backers need to be told before it happens,
   and the ledger already has the accounts to express whatever policy we pick.
