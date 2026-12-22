-- Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
-- SPDX-License-Identifier: MIT-0

-- The analytical queries, in blog order. Run as aurora_analytics_user after Step 4.
\timing on

-- Running analytical queries against S3 Iceberg data: chargeback rates by category
SELECT m.category,
       count(*)                                                AS payment_count,
       count(c.payment_id)                                     AS chargeback_count,
       round(100.0 * count(c.payment_id) / count(*), 3)        AS chargeback_rate_pct,
       round(sum(p.amount), 2)                                 AS payment_value,
       round(sum(c.amount), 2)                                 AS charged_back_value
FROM   aurora_analytics.payments_history p
JOIN   aurora_analytics.merchants   m ON m.merchant_id = p.merchant_id
LEFT   JOIN aurora_analytics.chargebacks c ON c.payment_id = p.payment_id
GROUP  BY m.category
ORDER  BY chargeback_rate_pct DESC;

-- Confirm pushdown with EXPLAIN ANALYZE: one card's payments over the last four months
EXPLAIN (ANALYZE)
SELECT count(*) FROM aurora_analytics.payments_history
WHERE  card_hash = '8a4d3ec19f'
  AND  payment_ts >= localtimestamp - interval '4 months';

-- Enrich operational queries with data lake data: score a new authorization
-- against both tiers in the same transaction
BEGIN;

INSERT INTO risk.payments (payment_id, card_hash, merchant_id, amount, currency, device_id)
VALUES (900000001, '8a4d3ec19f', 'mrch_88421', 979.99, 'USD', 'dev_9df13');

SELECT p.payment_id, p.amount,
       (SELECT count(*) FROM risk.payments r
         WHERE r.card_hash = p.card_hash
           AND r.payment_ts >= localtimestamp - interval '24 hours'
           AND r.payment_id <> p.payment_id)                     AS card_velocity_24h,
       (SELECT count(*) FROM aurora_analytics.payments_history h
         WHERE h.card_hash = p.card_hash)                        AS card_payments_last_year,
       EXISTS (SELECT 1 FROM aurora_analytics.flagged_devices d
                WHERE d.device_id = p.device_id)                 AS device_flagged
FROM   risk.payments p
WHERE  p.payment_id = 900000001;

COMMIT;
