-- Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
-- SPDX-License-Identifier: MIT-0

-- Ingest data lake data into Aurora PostgreSQL: precompute the riskiest merchants.
-- Run as aurora_analytics_user.
\set ON_ERROR_STOP on
\timing on

CREATE MATERIALIZED VIEW risk.top_risk_merchants_mv AS
SELECT m.merchant_id, m.merchant_name, m.category,
       count(*)                                                AS payment_count,
       round(100.0 * count(c.payment_id) / count(*), 3)        AS chargeback_rate_pct
FROM   aurora_analytics.payments_history p
JOIN   aurora_analytics.merchants   m ON m.merchant_id = p.merchant_id
LEFT   JOIN aurora_analytics.chargebacks c ON c.payment_id = p.payment_id
GROUP  BY m.merchant_id, m.merchant_name, m.category
HAVING count(*) >= 1000
ORDER  BY chargeback_rate_pct DESC
LIMIT  1000
WITH DATA;

CREATE UNIQUE INDEX top_risk_merchants_mv_idx
    ON risk.top_risk_merchants_mv (merchant_id);

-- Refresh without blocking readers
REFRESH MATERIALIZED VIEW CONCURRENTLY risk.top_risk_merchants_mv;

SELECT * FROM risk.top_risk_merchants_mv ORDER BY chargeback_rate_pct DESC, merchant_id LIMIT 20;
