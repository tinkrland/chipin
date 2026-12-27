// ============================================================================
// Harness for the Stripe edge functions.
// ----------------------------------------------------------------------------
// The functions are Deno modules with `npm:` specifiers and Deno globals, so
// they cannot be imported directly by Node. This transpiles each file with
// TypeScript's parser, swaps the two `npm:` imports for stubs, injects a
// minimal `Deno` global, and captures the handler passed to `Deno.serve`.
//
// What this buys us: the real handler code runs, so the event routing, the
// argument mapping and the status codes are all exercised. What it does not do:
// verify the Stripe SDK's own behaviour or the signature cryptography. Those
// are Stripe's to test; `stripe listen` covers them locally.
// ============================================================================

const ts = require('typescript');
const fs = require('fs');
const os = require('os');
const path = require('path');

const rpcCalls = [];
const stripeCalls = [];
let captured = null;

const stripeStub = {
  createFetchHttpClient: () => ({}),
  createSubtleCryptoProvider: () => ({}),
  webhooks: {
    constructEventAsync: async (_raw, sig) => {
      if (sig === 'bad') {
        throw new Error('No signatures found matching the expected signature for payload');
      }
      return globalThis.__nextEvent;
    },
  },
  accounts: {
    create: async (payload, opts) => {
      stripeCalls.push({ kind: 'accounts.create', payload, opts });
      if (globalThis.__stripeError) throw new Error(globalThis.__stripeError);
      return { id: globalThis.__newAccountId || 'acct_created_1' };
    },
    createLoginLink: async (id) => {
      stripeCalls.push({ kind: 'createLoginLink', id });
      if (globalThis.__loginLinkError) throw new Error(globalThis.__loginLinkError);
      return { url: 'https://connect.stripe.com/express/login_test' };
    },
  },
  accountLinks: {
    create: async (payload) => {
      stripeCalls.push({ kind: 'accountLinks.create', payload });
      if (globalThis.__stripeError) throw new Error(globalThis.__stripeError);
      return { url: 'https://connect.stripe.com/setup/s/onboarding_test' };
    },
  },
  refunds: {
    create: async (payload) => {
      stripeCalls.push({ kind: 'refunds.create', payload });
      if (globalThis.__refundError) {
        const err = new Error(globalThis.__refundError.message || 'refund failed');
        err.code = globalThis.__refundError.code;
        throw err;
      }
      return { id: globalThis.__nextRefundId || 're_test_1', status: 'succeeded' };
    },
    list: async (payload) => {
      stripeCalls.push({ kind: 'refunds.list', payload });
      if (globalThis.__refundListThrows) throw new Error('list down');
      return { data: globalThis.__existingRefunds || [] };
    },
  },
  checkout: {
    sessions: {
      create: async (payload, opts) => {
        stripeCalls.push({ kind: 'create', payload, opts });
        if (globalThis.__createThrows) throw new Error('stripe down');
        return globalThis.__nextSession;
      },
      retrieve: async (id) => {
        stripeCalls.push({ kind: 'retrieve', id });
        return globalThis.__existingSession;
      },
      expire: async (id) => {
        stripeCalls.push({ kind: 'expire', id });
        if (globalThis.__expireThrows) throw new Error('cannot expire');
        return { id, status: 'expired' };
      },
    },
  },
};

// `new Stripe(...)` must work, so this is a constructor that returns the stub.
function StripeCtor() {
  return stripeStub;
}
StripeCtor.createFetchHttpClient = stripeStub.createFetchHttpClient;
StripeCtor.createSubtleCryptoProvider = stripeStub.createSubtleCryptoProvider;

function makeClient() {
  return {
    from(table) {
      const chain = {
        select() {
          return chain;
        },
        eq() {
          return chain;
        },
        maybeSingle: async () => ({ data: (globalThis.__db || {})[table] ?? null, error: null }),
      };
      return chain;
    },
    auth: {
      // The contribute gateway verifies a caller token through the auth server
      // rather than decoding it. This mirrors that: a well-formed JWT yields
      // its sub, anything else is rejected.
      getUser: async (token) => {
        if (globalThis.__tokenRejected) return { data: { user: null }, error: { message: 'invalid JWT' } };
        const parts = String(token || '').split('.');
        if (parts.length !== 3) return { data: { user: null }, error: { message: 'invalid JWT' } };
        try {
          const payload = JSON.parse(Buffer.from(parts[1], 'base64url').toString());
          if (!payload || !payload.sub) return { data: { user: null }, error: { message: 'no sub claim' } };
          return { data: { user: { id: payload.sub, email: null } }, error: null };
        } catch {
          return { data: { user: null }, error: { message: 'bad payload' } };
        }
      },
      admin: {
        getUserById: async (id) => {
          const users = globalThis.__users || {};
          return { data: { user: users[id] ? { id, email: users[id] } : null }, error: null };
        },
      },
    },
    async rpc(name, args) {
      rpcCalls.push({ name, args });
      // A per-function error lets a test fail the write while the guard's own
      // call still succeeds, which is the only way to reach the refusal paths.
      const scoped = globalThis.__rpcErrors && globalThis.__rpcErrors[name];
      if (scoped) return { data: null, error: scoped };
      if (globalThis.__rpcError) return { data: null, error: { message: globalThis.__rpcError } };
      // A queue lets a test drive a loop: claim, claim, then empty.
      const queue = (globalThis.__rpcQueue || {})[name];
      if (Array.isArray(queue)) {
        return { data: queue.length ? queue.shift() : [], error: null };
      }
      const canned = (globalThis.__rpcResults || {})[name];
      return {
        data: canned === undefined ? [{ applied: true, id: 'x', status: 'paid' }] : canned,
        error: null,
      };
    },
  };
}

globalThis.__stripe = StripeCtor;
globalThis.__supabase = { createClient: makeClient };
globalThis.Deno = {
  env: { get: (k) => (globalThis.__env || {})[k] },
  serve: (fn) => {
    captured = fn;
  },
};

const TMP = path.join(os.tmpdir(), 'chipin-fn-loaded.js');
const GUARD_SRC = path.join(__dirname, '..', '_shared', 'guard.ts');
const GUARD_TMP = path.join(os.tmpdir(), 'chipin-guard-loaded.js');

/** Transpile a function file, load it, and return the Deno.serve handler. */
function load(file) {
  let src = fs.readFileSync(file, 'utf8');
  src = src.replace(/import\s+Stripe\s+from\s+'npm:stripe@17';/, 'const Stripe = globalThis.__stripe;');
  src = src.replace(
    /import\s+\{\s*createClient\s*\}\s+from\s+'npm:@supabase\/supabase-js@2';/,
    'const { createClient } = globalThis.__supabase;',
  );

  // Shared modules are real files, not stubs: transpile them alongside so the
  // code under test is the code that ships.
  if (src.includes("'../_shared/guard.ts'")) {
    const guard = fs.readFileSync(GUARD_SRC, 'utf8');
    fs.writeFileSync(
      GUARD_TMP,
      ts.transpileModule(guard, {
        compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022 },
      }).outputText,
    );
    src = src.replace("'../_shared/guard.ts'", `'${GUARD_TMP}'`);
  }

  const out = ts.transpileModule(src, {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022 },
  }).outputText;

  fs.writeFileSync(TMP, out);
  delete require.cache[TMP];
  require(TMP);
  return captured;
}

let pass = 0;
let fail = 0;

function check(name, cond, extra) {
  if (cond) {
    pass += 1;
    console.log(`  ok   ${name}`);
  } else {
    fail += 1;
    console.log(`  FAIL ${name}${extra !== undefined ? ' -> ' + JSON.stringify(extra) : ''}`);
  }
}

const BASE_ENV = {
  STRIPE_SECRET_KEY: 'sk_test_x',
  STRIPE_WEBHOOK_SECRET: 'whsec_x',
  SUPABASE_URL: 'https://x.supabase.co',
  SUPABASE_SERVICE_ROLE_KEY: 'service',
  SUPABASE_ANON_KEY: 'anon',
  CHIPIN_SITE_URL: 'https://chipin.build',
};

function reset() {
  rpcCalls.length = 0;
  stripeCalls.length = 0;
  globalThis.__env = { ...BASE_ENV };
  globalThis.__db = {};
  globalThis.__rpcResults = {};
  globalThis.__rpcQueue = {};
  globalThis.__rpcError = null;
  globalThis.__rpcErrors = {};
  globalThis.__users = {};
  globalThis.__tokenRejected = false;
  globalThis.__createThrows = false;
  globalThis.__nextEvent = null;
  globalThis.__nextSession = null;
  globalThis.__existingSession = null;
  // refund stubs. these leak between blocks otherwise, and a leaked
  // charge_already_refunded turns a success path into a failure that reads like
  // a bug in the worker.
  globalThis.__refundError = null;
  globalThis.__existingRefunds = null;
  globalThis.__refundListThrows = false;
  globalThis.__nextRefundId = null;
}

/** A JWT-shaped bearer token. The gateway verifies the signature, not us. */
function jwt(sub) {
  const b64 = (o) => Buffer.from(JSON.stringify(o)).toString('base64url');
  return `Bearer ${b64({ alg: 'HS256' })}.${b64({ sub })}.sig`;
}

module.exports = {
  load,
  check,
  reset,
  jwt,
  rpcCalls,
  stripeCalls,
  summary: () => ({ pass, fail }),
};
