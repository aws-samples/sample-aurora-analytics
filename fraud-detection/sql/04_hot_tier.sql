-- Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
-- SPDX-License-Identifier: MIT-0

-- Step 4: the hot tier, risk.payments. Run as aurora_analytics_user, with the
-- tier_boundary timestamp that Step 2.2 printed. Takes about 5 minutes.
--   psql ... -v tier_boundary='2026-08-12 18:18:43' -f sql/04_hot_tier.sql
\set ON_ERROR_STOP on
\if :{?tier_boundary}
\else
  \echo 'Set the tier boundary from Step 2.2: psql ... -v tier_boundary=''YYYY-MM-DD HH:MI:SS'' -f sql/04_hot_tier.sql'
  \quit
\endif

CREATE SCHEMA IF NOT EXISTS risk;

CREATE TABLE risk.payments (
    payment_id  bigint PRIMARY KEY,
    card_hash   text COLLATE "C" NOT NULL,
    merchant_id text COLLATE "C" NOT NULL,
    amount      numeric(12,2) NOT NULL,
    currency    text COLLATE "C" NOT NULL,
    device_id   text COLLATE "C" NOT NULL,
    status      text COLLATE "C" NOT NULL DEFAULT 'pending',
    payment_ts  timestamp NOT NULL DEFAULT (now() AT TIME ZONE 'UTC')
);

-- A fixed seed, so every run generates the same payments. Only the timestamps
-- depend on when you run it.
SELECT setseed(0.42);

-- 10 million payments from the boundary to now, with the same distributions as
-- payments_history.
INSERT INTO risk.payments
SELECT 200000000 + i AS payment_id,
       CASE WHEN NOT ring                 THEN substr(md5(i::text), 1, 10)
            WHEN floor(u_card * 40) = 0   THEN '8a4d3ec19f'
            ELSE substr(md5('ring_card_' || floor(u_card * 40)::int), 1, 10)
       END AS card_hash,
       CASE WHEN merchant_rn = 0 THEN 'mrch_88421'
            ELSE 'mrch_' || (100000 + merchant_rn) END AS merchant_id,
       round((CASE WHEN ring THEN 500 + u_amount * 1300
                   ELSE 5 + u_amount * 2995 END)::numeric, 2) AS amount,
       CASE WHEN u_currency < 0.80 THEN 'USD' WHEN u_currency < 0.90 THEN 'EUR'
            WHEN u_currency < 0.95 THEN 'GBP' ELSE 'CAD' END AS currency,
       CASE WHEN ring OR u_dev_kind < 0.144
            THEN flagged[1 + floor(u_device * CASE WHEN ring THEN 100
                                                   ELSE cardinality(flagged) END)::int]
            ELSE 'dev_' || (10000 + floor(u_device * 90000))::int
                        || chr(97 + floor(u_letter * 26)::int) END AS device_id,
       CASE WHEN ring THEN CASE WHEN u_status < 0.5 THEN 'authorized' ELSE 'declined' END
            WHEN u_status < 0.70 THEN 'authorized'
            WHEN u_status < 0.90 THEN 'declined' ELSE 'pending' END AS status,
       :'tier_boundary'::timestamp
         + (i - 1) / 10000000.0 * ((now() AT TIME ZONE 'UTC') - :'tier_boundary'::timestamp)
         AS payment_ts
-- dev_9df13 first, so it is one of the 100 ring devices, as in payments_history
FROM  (SELECT array_agg(device_id ORDER BY device_id <> 'dev_9df13', device_id) AS flagged
       FROM   aurora_analytics.flagged_devices) d,
      LATERAL (SELECT i, u_ring < 0.04 AS ring,
                      CASE WHEN u_ring < 0.04 THEN floor(u_merchant * 120)
                           ELSE 120 + floor(u_merchant * 152710) END::int AS merchant_rn,
                      u_card, u_amount, u_currency, u_dev_kind, u_device, u_letter, u_status
               FROM  (SELECT i, random() AS u_ring, random() AS u_merchant, random() AS u_card,
                             random() AS u_amount, random() AS u_currency,
                             random() AS u_dev_kind, random() AS u_device, random() AS u_letter,
                             random() AS u_status
                      FROM   generate_series(1, 10000000) AS i) r) u;

CREATE INDEX payments_card_ts_idx ON risk.payments (card_hash, payment_ts);
ANALYZE risk.payments;

SELECT count(*) AS hot_rows, min(payment_ts), max(payment_ts),
       pg_size_pretty(pg_total_relation_size('risk.payments')) AS size
FROM   risk.payments;
