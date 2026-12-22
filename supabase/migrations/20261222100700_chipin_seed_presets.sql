-- ============================================================================
-- chipin.build :: 0008 :: provider presets (starter catalogue)
-- ----------------------------------------------------------------------------
-- These are the one-click resource blocks a builder can drop into a project.
-- Prices are STARTER VALUES, expressed in USD minor units at a whole unit.
-- They are reference data, not a price feed: the builder can override the rate
-- on any item, and you should re-check them before launch.
-- ============================================================================

insert into public.provider_presets
  (slug, name, category, unit_label, unit_scale, suggested_unit_price_minor, currency, provider_url, notes)
values
  -- compute
  ('runpod-h100-hour',      'RunPod H100 80GB',        'compute',  'GPU hour',            1000,  279, 'USD', 'https://runpod.io',        'On-demand H100 SXM. Spot is usually cheaper.'),
  ('runpod-a100-hour',      'RunPod A100 80GB',        'compute',  'GPU hour',            1000,  119, 'USD', 'https://runpod.io',        'Good default for fine-tuning runs.'),
  ('lambda-h100-hour',      'Lambda H100',             'compute',  'GPU hour',            1000,  249, 'USD', 'https://lambdalabs.com',   NULL),
  ('modal-gpu-hour',        'Modal GPU (A100)',        'compute',  'GPU hour',            1000,  238, 'USD', 'https://modal.com',        'Serverless, per-second billing.'),
  ('together-a100-hour',    'Together A100',           'compute',  'GPU hour',            1000,  129, 'USD', 'https://together.ai',      NULL),
  ('fly-shared-cpu-month',  'Fly.io shared-cpu-1x',    'compute',  'month',               1000,  300, 'USD', 'https://fly.io',           '256MB RAM, always-on small service.'),

  -- database / hosting
  ('supabase-pro-month',    'Supabase Pro',            'database', 'month',               1000, 2500, 'USD', 'https://supabase.com',     'Per project, includes compute + storage.'),
  ('neon-launch-cu-hour',   'Neon Launch',             'database', 'CU hour',             1000,   10, 'USD', 'https://neon.tech',        'Autoscaling Postgres, billed per CU-hour.'),
  ('railway-hobby-month',   'Railway Hobby',           'database', 'month',               1000,  500, 'USD', 'https://railway.app',      NULL),
  ('digitalocean-basic-month','DigitalOcean Basic',    'database', 'droplet month',       1000,  600, 'USD', 'https://digitalocean.com', '1GB / 1vCPU.'),
  ('pinecone-standard-month','Pinecone Standard',      'database', 'month',               1000, 2500, 'USD', 'https://pinecone.io',      'Vector index, one project.'),

  -- api credits
  ('openai-credit-usd',     'OpenAI API credit',       'api',      'USD of credit',        100,  100, 'USD', 'https://openai.com',       'Unit is one dollar of usage.'),
  ('anthropic-credit-usd',  'Anthropic API credit',    'api',      'USD of credit',        100,  100, 'USD', 'https://anthropic.com',    'Unit is one dollar of usage.'),
  ('replicate-gpu-second',  'Replicate GPU second',    'api',      'GPU second',           1000,    1, 'USD', 'https://replicate.com',    'Per-second inference.'),
  ('resend-1k-emails',      'Resend 1k emails',        'api',      '1k emails',            1000,   20, 'USD', 'https://resend.com',       NULL),

  -- saas seats
  ('vercel-pro-seat-month', 'Vercel Pro seat',         'saas',     'seat month',           1000, 2000, 'USD', 'https://vercel.com',       NULL),
  ('github-team-seat-month','GitHub Team seat',        'saas',     'seat month',           1000,  400, 'USD', 'https://github.com',       NULL),
  ('cursor-pro-month',      'Cursor Pro',              'saas',     'month',                1000, 2000, 'USD', 'https://cursor.com',       NULL),
  ('docker-team-seat-month','Docker Team seat',        'saas',     'seat month',           1000,  900, 'USD', 'https://docker.com',       NULL),

  -- storage / network
  ('s3-standard-tb-month',  'S3 Standard storage',     'storage',  'TB month',             1000, 2300, 'USD', 'https://aws.amazon.com/s3', NULL),
  ('cloudflare-r2-tb-month','Cloudflare R2 storage',   'storage',  'TB month',             1000, 1500, 'USD', 'https://cloudflare.com',   'Zero egress fees.'),
  ('cloudflare-workers-month','Cloudflare Workers Paid','network',  'month',               1000,  500, 'USD', 'https://cloudflare.com',   NULL)
on conflict (slug) do update
  set name                       = excluded.name,
      category                   = excluded.category,
      unit_label                 = excluded.unit_label,
      unit_scale                 = excluded.unit_scale,
      suggested_unit_price_minor = excluded.suggested_unit_price_minor,
      currency                   = excluded.currency,
      provider_url               = excluded.provider_url,
      notes                      = excluded.notes;
