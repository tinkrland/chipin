-- ============================================================================
-- 0044. the queue says whether anyone can actually buy
-- ----------------------------------------------------------------------------
-- planning is arithmetic and the plan answers what a disbursement would buy.
-- whether we can execute it is a different question, and 0043 gave payees a
-- place to answer it. merging the two would make every quote depend on an
-- adapter fixture, and the money tests would start failing for a reason that
-- has nothing to do with money.
--
-- so the plan stays as it is, and the queue gains the readiness beside it. a
-- worker reads plan_ok and adapter_ready together, and a row with no adapter
-- is visibly unexecutable rather than silently queued forever.
-- ============================================================================

create or replace view public.v_disbursement_queue as
 SELECT d.id AS disbursement_id,
    d.item_id,
    d.project_id,
    d.destination_kind,
    d.destination_ref,
    d.amount_minor,
    d.currency,
    d.attempts,
    d.claimed_by,
    d.claim_expires_at,
    d.claim_expires_at IS NOT NULL AND d.claim_expires_at >= now() AS leased,
    d.attempts >= 3 AS exhausted,
    d.last_error,
    p.ok AS plan_ok,
    p.reason AS plan_reason,
    p.payee_slug AS plan_payee_slug,
    p.cost_minor AS plan_cost_minor,
    p.delivered_scaled AS plan_delivered_scaled,
    p.unit_label AS plan_unit_label
,
    pay.adapter_slug,
    (CASE WHEN d.destination_kind = 'vendor' THEN pay.adapter_slug IS NOT NULL END) AS adapter_ready
   FROM chipin.disbursements d LEFT JOIN public.payees pay
      ON pay.slug = d.destination_ref AND d.destination_kind = 'vendor'
     LEFT JOIN LATERAL ( SELECT plan_disbursement.ok,
            plan_disbursement.reason,
            plan_disbursement.payee_slug,
            plan_disbursement.offer_id,
            plan_disbursement.cost_minor,
            plan_disbursement.delivered_scaled,
            plan_disbursement.unit_label,
            plan_disbursement.unit_scale
           FROM chipin.plan_disbursement(d.id) plan_disbursement(ok, reason, payee_slug, offer_id, cost_minor, delivered_scaled, unit_label, unit_scale)) p ON true
  WHERE d.status = 'requested'::text;

grant select on public.v_disbursement_queue to anon, authenticated, service_role;
