#!/usr/bin/env node
// Runs the Stripe edge-function suites. Needs `npm install` once in this folder.
const H = require('./harness');

(async () => {
  const suites = [
    ['stripe-webhook', require('./stripe-webhook.test.js').run],
    ['stripe-checkout', require('./stripe-checkout.test.js').run],
    ['connect-onboarding', require('./connect-onboarding.test.js').run],
    ['outbox-worker', require('./outbox-worker.test.js').run],
    ['contribute', require('./contribute.test.js').run],
    ['purchase-execute', require('./purchase-execute.test.js').run],
    ['refund-execute', require('./refund-execute.test.js').run],
  ];

  for (const [name, run] of suites) {
    console.log(name);
    await run();
    console.log('');
  }

  const { pass, fail } = H.summary();
  console.log(`${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})();
