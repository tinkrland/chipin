# chipin

chipin (chipin.build) is basically a wishlist for the digital stuff you actually need to build things - gpu hours, api credits, database hosting, saas subscriptions, all of it. instead of asking people to throw money into a mystery tip jar, you list out the exact thing you need by the unit, like six hours of gpu training at four bucks an hour. anyone who likes what you're making can jump in and cover a piece of it, whether that's one hour, two hours, or the whole tab.

## so basically, kickstarter?

no, actually, it's nothing like kickstarter (thankfully). kickstarter is great if you're ready to spend three months making a hype video and gambling everything on one giant all-or-nothing goal. if you miss the target, you get zero. and as a backer, tossing ten bucks into a massive ten-thousand-dollar bucket feels like dropping a pebble in the ocean. chipin is the opposite. it's built for small, immediate momentum. no dramatic launch event, no waiting a year for rewards, and zero shame if a bar only gets halfway filled. every single bit helps right now.

## why unit-based funding just hits better

other platforms make you pick between vague monthly subscriptions, tip jars where you don't know where the money went, or wishlists meant for physical studio gear and webcams. chipin keeps it super tangible and transparent. when someone buys you two hours of compute, they can literally watch the bar jump forward and know they just paid for tonight's training run. you can drop in one-click presets for common tools and cloud providers or type up your own custom line item for whatever niche thing you're running.

## every chip-in moves the build

the whole point is turning boring project overhead into something people can actually follow and be part of. once a resource fills up and you run the job or pay the invoice, you share a quick update or proof of what it helped you ship. no giant fundraising theater, just a clean page where your community sees what's needed, chips in a little piece, and watches the project move forward.

## the backend

postgres + supabase. the schema, the integer money math, the ledger and the test suite live in [`supabase/`](supabase/README.md).
