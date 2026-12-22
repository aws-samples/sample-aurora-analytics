# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0

# AWS Glue job: builds merchants, flagged_devices, payments_history, and chargebacks
# in the payments_analytics namespace of the table bucket.
# Job parameters: --table_bucket_arn, --tier_boundary, --additional-python-modules duckdb==1.5.6
import re
import sys
from datetime import datetime
import duckdb
from awsglue.utils import getResolvedOptions

args = getResolvedOptions(sys.argv, ["table_bucket_arn", "tier_boundary"])
table_bucket_arn = args["table_bucket_arn"]
if not re.fullmatch(r"arn:aws[a-z-]*:s3tables:[a-z0-9-]+:\d{12}:bucket/[a-z0-9-]{3,63}", table_bucket_arn):
    sys.exit(f"--table_bucket_arn is not an S3 table bucket ARN: {table_bucket_arn}")
# Parsed and reformatted, so only a valid timestamp reaches the SQL
tier_boundary = datetime.strptime(args["tier_boundary"], "%Y-%m-%d %H:%M:%S").strftime("%Y-%m-%d %H:%M:%S")

duckdb.sql("""
SET home_directory = '/tmp';
SET extension_directory = '/tmp/.duckdb/extensions';
INSTALL aws; INSTALL httpfs; INSTALL iceberg;
LOAD aws; LOAD httpfs; LOAD iceberg;
SET memory_limit = '1GB';
SET partitioned_write_max_open_files = 2;
SET temp_directory = '/tmp/duckdb_spill';
SET preserve_insertion_order = false;
CREATE SECRET (TYPE s3, PROVIDER credential_chain);
""")
duckdb.sql("ATTACH '" + table_bucket_arn + "' AS lake (TYPE iceberg, ENDPOINT_TYPE s3_tables)")
# The tier boundary. payments_history ends here and risk.payments (Step 4) starts here
duckdb.sql("SET VARIABLE tier_boundary = TIMESTAMP '" + tier_boundary + "'")

print(duckdb.sql("""
CREATE SCHEMA IF NOT EXISTS lake.payments_analytics;

-- 152,830 merchants. The first 120 are the fraud ring, including mrch_88421
CREATE TABLE lake.payments_analytics.merchants AS
SELECT merchant_id, trim(split_part(category, '&', 1)) || printf(' Merchant %06d', i + 1) AS merchant_name,
       category, i < 120 AS in_fraud_ring
FROM  (SELECT i, CASE WHEN i = 0 THEN 'mrch_88421' ELSE printf('mrch_%06d', 100000 + i) END AS merchant_id,
              CASE WHEN i < 120 THEN 'Electronics & Computers'
                   ELSE ['Electronics & Computers', 'Travel & Hotels', 'Restaurants & Food',
                         'Retail & Apparel', 'Health & Beauty', 'Automotive', 'Entertainment',
                         'Home & Garden', 'Sporting Goods', 'Financial Services',
                         'Telecommunications', 'Healthcare', 'Grocery', 'Education', 'Other']
                        [1 + ('0x' || substr(md5('m' || i), 1, 6))::BIGINT % 15] END AS category
       FROM range(152830) t(i));

-- 84,215 flagged device fingerprints, including dev_9df13
CREATE TABLE lake.payments_analytics.flagged_devices AS
SELECT CASE WHEN i = 0 THEN 'dev_9df13'
            ELSE printf('dev_%05d%s', 10000 + ('0x' || substr(m, 1, 6))::BIGINT % 90000,
                        chr((97 + ('0x' || substr(m, 7, 2))::BIGINT % 26)::INTEGER)) END AS device_id,
       getvariable('tier_boundary') + INTERVAL 90 DAY
         - to_seconds(('0x' || substr(m, 9, 8))::BIGINT % (730 * 86400)) AS first_seen,
       ['emulator', 'vpn_exit', 'card_mill', 'synthetic_id', 'velocity_ring']
         [1 + ('0x' || substr(m, 17, 2))::BIGINT % 5] AS tag
FROM  (SELECT i, md5('d' || i) AS m FROM range(84215) t(i));

-- 100 million payments over the year before the tier boundary, partitioned by month.
-- 4% are fraud-ring payments on 40 ring cards, including 8a4d3ec19f.
CREATE TABLE lake.payments_analytics.payments_history (
    payment_id BIGINT NOT NULL, card_hash VARCHAR NOT NULL, merchant_id VARCHAR NOT NULL,
    amount DECIMAL(12,2) NOT NULL, currency VARCHAR, device_id VARCHAR, status VARCHAR,
    payment_ts TIMESTAMP NOT NULL);
ALTER TABLE lake.payments_analytics.payments_history SET PARTITIONED BY (month(payment_ts));
SET VARIABLE n_payments = 100000000;

-- Payments lo to hi - 1. The table is written in 10 commits of 10 million payments, oldest first
CREATE TEMP MACRO payments_batch(lo, hi) AS TABLE
WITH m AS (SELECT merchant_id, in_fraud_ring,
                  row_number() OVER (PARTITION BY in_fraud_ring ORDER BY merchant_id) - 1 AS rn
           FROM lake.payments_analytics.merchants),
d AS (SELECT device_id, row_number() OVER (ORDER BY device_id <> 'dev_9df13', device_id) - 1 AS rn
      FROM lake.payments_analytics.flagged_devices),
u AS (SELECT i AS payment_id, substr(m1, 1, 10) AS random_card,
             ('0x' || substr(m1, 11, 6))::BIGINT / 16777216.0 < 0.04 AS is_ring,
             ('0x' || substr(m1, 17, 6))::BIGINT / 16777216.0 AS u_card,
             ('0x' || substr(m1, 23, 6))::BIGINT / 16777216.0 AS u_merchant,
             ('0x' || substr(m1, 29, 4))::BIGINT / 65536.0    AS u_letter,
             ('0x' || substr(m2,  1, 6))::BIGINT / 16777216.0 AS u_amount,
             ('0x' || substr(m2,  7, 6))::BIGINT / 16777216.0 AS u_dev_kind,
             ('0x' || substr(m2, 13, 6))::BIGINT / 16777216.0 AS u_dev,
             ('0x' || substr(m2, 19, 6))::BIGINT / 16777216.0 AS u_status,
             ('0x' || substr(m2, 25, 6))::BIGINT / 16777216.0 AS u_currency
      FROM (SELECT i, md5(i::VARCHAR) AS m1, md5(i::VARCHAR || 'x') AS m2
            FROM range(lo, hi) t(i))),
k AS (SELECT *, floor(u_merchant * CASE WHEN is_ring THEN 120 ELSE 152710 END)::BIGINT AS merchant_rn,
             CASE WHEN is_ring THEN floor(u_dev * 100)::BIGINT
                  WHEN u_dev_kind < 84215 / 584215.0 THEN floor(u_dev * 84215)::BIGINT END AS device_rn
      FROM u)
SELECT k.payment_id,
       CASE WHEN NOT k.is_ring THEN k.random_card
            WHEN floor(k.u_card * 40) = 0 THEN '8a4d3ec19f'
            ELSE substr(md5('ring_card_' || floor(k.u_card * 40)::BIGINT), 1, 10) END,
       m.merchant_id,
       round(CASE WHEN k.is_ring THEN 500 + k.u_amount * 1300 ELSE 5 + k.u_amount * 2995 END, 2),
       CASE WHEN k.u_currency < 0.80 THEN 'USD' WHEN k.u_currency < 0.90 THEN 'EUR'
            WHEN k.u_currency < 0.95 THEN 'GBP' ELSE 'CAD' END,
       coalesce(d.device_id, printf('dev_%05d%s', 10000 + floor(k.u_dev * 90000)::INTEGER,
                                    chr((97 + floor(k.u_letter * 26))::INTEGER))),
       CASE WHEN k.is_ring THEN CASE WHEN k.u_status < 0.5 THEN 'authorized' ELSE 'declined' END
            WHEN k.u_status < 0.70 THEN 'authorized'
            WHEN k.u_status < 0.90 THEN 'declined' ELSE 'pending' END,
       getvariable('tier_boundary') - INTERVAL 365 DAY
         + to_microseconds(((k.payment_id - 1)::HUGEINT * 365 * 86400000000
                            // getvariable('n_payments'))::BIGINT)
FROM k
JOIN m ON m.in_fraud_ring = k.is_ring AND m.rn = k.merchant_rn
LEFT JOIN d ON d.rn = k.device_rn;

INSERT INTO lake.payments_analytics.payments_history SELECT * FROM payments_batch(1, 10000001);
INSERT INTO lake.payments_analytics.payments_history SELECT * FROM payments_batch(10000001, 20000001);
INSERT INTO lake.payments_analytics.payments_history SELECT * FROM payments_batch(20000001, 30000001);
INSERT INTO lake.payments_analytics.payments_history SELECT * FROM payments_batch(30000001, 40000001);
INSERT INTO lake.payments_analytics.payments_history SELECT * FROM payments_batch(40000001, 50000001);
INSERT INTO lake.payments_analytics.payments_history SELECT * FROM payments_batch(50000001, 60000001);
INSERT INTO lake.payments_analytics.payments_history SELECT * FROM payments_batch(60000001, 70000001);
INSERT INTO lake.payments_analytics.payments_history SELECT * FROM payments_batch(70000001, 80000001);
INSERT INTO lake.payments_analytics.payments_history SELECT * FROM payments_batch(80000001, 90000001);
INSERT INTO lake.payments_analytics.payments_history SELECT * FROM payments_batch(90000001, 100000001);

-- Chargebacks on authorized payments: 18% at fraud-ring merchants, 3% elsewhere,
-- filed 1 to 120 days after the payment, up to now
CREATE TABLE lake.payments_analytics.chargebacks AS
SELECT 'cb_' || payment_id AS chargeback_id, payment_id, merchant_id, amount, filed_at,
       ['fraud', 'not_received', 'duplicate', 'unauthorized', 'quality'][1 + floor(u_reason * 5)::INTEGER] AS reason
FROM  (SELECT p.payment_id, p.merchant_id, p.amount, m.in_fraud_ring,
              p.payment_ts + to_days((1 + floor(('0x' || substr(h, 7, 6))::BIGINT / 16777216.0 * 120))::INTEGER) AS filed_at,
              ('0x' || substr(h,  1, 6))::BIGINT / 16777216.0 AS u_cb,
              ('0x' || substr(h, 13, 6))::BIGINT / 16777216.0 AS u_reason
       FROM  (SELECT *, md5(payment_id::VARCHAR || 'cb') AS h
              FROM lake.payments_analytics.payments_history WHERE status = 'authorized') p
       JOIN   lake.payments_analytics.merchants m USING (merchant_id))
WHERE  u_cb < CASE WHEN in_fraud_ring THEN 0.18 ELSE 0.03 END
  AND  filed_at <= now()::TIMESTAMP;

-- The tier boundary for Step 4, and the row counts
SELECT getvariable('tier_boundary') AS tier_boundary,
       (SELECT count(*) FROM lake.payments_analytics.merchants)        AS merchants,
       (SELECT count(*) FROM lake.payments_analytics.flagged_devices)    AS flagged_devices,
       (SELECT count(*) FROM lake.payments_analytics.payments_history) AS payments_history,
       (SELECT count(*) FROM lake.payments_analytics.chargebacks)      AS chargebacks;
"""))
