# chipin

funding the work that's in-front today, not pitching an abstract launch day a year from now, but through incremental progress where every bit keeps the build movng, making tangible difference. driven by **micro-momentum** rather than all-or-nothing theatre and marketing techniques for fundraising campaigns, every unit funded shows visible, granular impact and crude utility, abstracting away the "failed campaign" shame.

## introduction
chipin (chipin.build) is a unit-based wishlist and partial-funding platform built for builders, hackers, researchers, and creators who need real infrastructure, software subscriptions, or compute to keep moving forward. instead of asking people to toss money into a vague tip jar or wait months for a massive campaign to finish, chipin lets a builder list concrete resource blocks with clear unit rates and quantities, such as six hours of gpu training at four dollars an hour, three months of database hosting, or a batch of api credits. supporters can step in and fund a single hour, a couple of units, or whatever fraction they want, watching visual progress fill up piece by piece as every bit directly powers the next step of the build.

## so, a kickstarter clone?
no. kickstarter is built around high-stakes, all-or-nothing campaigns where you set a big lump-sum target, spend weeks marketing a polished pitch, and risk walking away with nothing if you miss the mark even slightly. for someone trying to run a training job this weekend, pay a monthly cloud bill, or test an idea before it becomes a full product, a traditional kickstarter campaign is way too heavy and slow. chipin treats funding as continuous micro-momentum rather than a dramatic make-or-break event, so partial funding still has immediate meaning and every contribution visibly moves a real task closer to happening.

## how it compares to other funding options
traditional crowdfunding and patron platforms usually force a choice between big one-time pledges for distant rewards, open-ended monthly subscriptions that can feel disconnected from specific expenses, or generic tip jars where backers have no idea whether their money went toward coffee or servers. even when platforms allow item wishlists, they are often geared toward physical consumer gear or gift-style fulfillment rather than metered digital resources like gpu hours, token allowances, or recurring saas seats. 

by anchoring items to real units and rates, supported by one-click provider presets alongside custom resource entries; chipin keeps the math transparent and makes it obvious what a backer is actually unlocking.

## turning overhead into visible progress
when a backer covers two hours of a six-hour gpu run, they are not disappearing into a giant funding pool; they are visibly filling a concrete slot on a live progress bar. builders can combine quick templates for common tools and compute providers with custom lines for specialized needs, and then close the loop by sharing what that funded run or subscription actually produced. that turns routine project overhead into a shared build log where small contributions feel tangible, timely, and directly tied to shipping.

## the backend

postgres + supabase. the schema, the integer money math, the ledger and the test suite live in [`supabase/`](supabase/readme.md).
