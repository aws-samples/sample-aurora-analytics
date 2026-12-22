-- Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
-- SPDX-License-Identifier: MIT-0

-- Build a fraud-review agent, part 2. Run as aurora_analytics_user, which owns the tables,
-- with the tier_boundary timestamp from Step 2.2:
--   psql ... -v tier_boundary='2026-08-12 18:18:43' -f agent/02_review_functions.sql
\set ON_ERROR_STOP on
\if :{?tier_boundary}
\else
  \echo 'Set the tier boundary from Step 2.2: psql ... -v tier_boundary=''YYYY-MM-DD HH:MI:SS'' -f agent/02_review_functions.sql'
  \quit
\endif

-- Both tiers through one view. The boundary predicate counts every row exactly once.
CREATE VIEW risk.payments_all AS
SELECT 'hot'::text AS tier, payment_id, card_hash, merchant_id, amount,
       currency, device_id, status, payment_ts
FROM   risk.payments
WHERE  payment_ts >= :'tier_boundary'
UNION ALL
SELECT 'cold', payment_id, card_hash, merchant_id, amount,
       currency, device_id, status, payment_ts
FROM   aurora_analytics.payments_history
WHERE  payment_ts <  :'tier_boundary';

-- Decisions the agent records. The authorization path reads this table.
CREATE TABLE risk.payment_reviews (
    review_id   bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    payment_id  bigint NOT NULL,
    decision    text   NOT NULL CHECK (decision IN ('approve', 'hold', 'escalate')),
    reason      text   NOT NULL,
    reviewed_by text   NOT NULL DEFAULT session_user,
    reviewed_at timestamptz NOT NULL DEFAULT now()
);

-- Tool 1: everything the agent needs about one payment, as one JSON document.
-- The payment comes from Aurora, the card history from both tiers (payments_all),
-- and device and chargeback data from the lake. Every window ends at the payment's
-- own timestamp, so the result describes the payment as it was when it arrived.
CREATE FUNCTION risk.payment_context(p_payment_id bigint) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = risk, pg_temp
SET plan_cache_mode = force_custom_plan   -- filter values reach the lake as constants
AS $$
DECLARE
    p           payments%ROWTYPE;
    v_card      text;
    v_device    text;
    v_merchant  text;
    v_ts        timestamp;
    c_24h       bigint;
    c_12m       bigint;
    c_declined  numeric;
    c_merchants bigint;
    c_avg       numeric;
    d_tag       text;
    m_cb_90d    bigint;
BEGIN
    SELECT * INTO p FROM payments WHERE payment_id = p_payment_id;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('error', 'payment not found');
    END IF;
    -- Statements that read the lake can only take scalar parameters,
    -- so copy the fields out of the row and keep jsonb out of those statements.
    v_card := p.card_hash; v_device := p.device_id;
    v_merchant := p.merchant_id; v_ts := p.payment_ts;

    -- 12 months of card history across both tiers
    SELECT count(*) FILTER (WHERE payment_ts >= v_ts - interval '24 hours'),
           count(*),
           round(100.0 * count(*) FILTER (WHERE status = 'declined') / greatest(count(*), 1), 1),
           count(DISTINCT merchant_id),
           round(avg(amount), 2)
    INTO   c_24h, c_12m, c_declined, c_merchants, c_avg
    FROM   payments_all
    WHERE  card_hash = v_card
      AND  payment_ts >= v_ts - interval '12 months'
      AND  payment_ts <= v_ts
      AND  payment_id <> p_payment_id;

    SELECT tag INTO d_tag
    FROM   aurora_analytics.flagged_devices WHERE device_id = v_device LIMIT 1;

    SELECT count(*) INTO m_cb_90d
    FROM   aurora_analytics.chargebacks
    WHERE  merchant_id = v_merchant
      AND  filed_at >= v_ts - interval '90 days' AND filed_at <= v_ts;

    -- Local reads only from here on
    RETURN jsonb_build_object(
        'payment', to_jsonb(p),
        'card', jsonb_build_object('payments_24h', c_24h, 'payments_12m', c_12m,
                                   'declined_pct_12m', c_declined,
                                   'merchants_12m', c_merchants, 'avg_amount_12m', c_avg),
        'device', jsonb_build_object(
                    'flagged_tag', d_tag,
                    'cards_30d',   (SELECT count(DISTINCT card_hash) FROM payments
                                    WHERE device_id = v_device
                                      AND payment_ts >= v_ts - interval '30 days'
                                      AND payment_ts <= v_ts)),
        'merchant', jsonb_build_object(
                    'payments_90d',    (SELECT count(*) FROM payments
                                        WHERE merchant_id = v_merchant
                                          AND payment_ts >= v_ts - interval '90 days'
                                          AND payment_ts <= v_ts),
                    'chargebacks_90d', m_cb_90d));
END;
$$;

-- Tool 2: the only write the agent can make. Rejects payments that don't exist.
CREATE FUNCTION risk.record_decision(p_payment_id bigint, p_decision text, p_reason text)
RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = risk, pg_temp
AS $$
DECLARE
    v_review_id bigint;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM payments WHERE payment_id = p_payment_id) THEN
        RAISE EXCEPTION 'payment % not found', p_payment_id;
    END IF;
    INSERT INTO payment_reviews (payment_id, decision, reason)
    VALUES (p_payment_id, p_decision, p_reason)
    RETURNING review_id INTO v_review_id;
    RETURN v_review_id;
END;
$$;

-- The agent's role can call the two functions and nothing else.
GRANT  USAGE ON SCHEMA risk TO review_agent;
REVOKE EXECUTE ON FUNCTION risk.payment_context(bigint),
                           risk.record_decision(bigint, text, text) FROM PUBLIC;
GRANT  EXECUTE ON FUNCTION risk.payment_context(bigint),
                           risk.record_decision(bigint, text, text) TO review_agent;
