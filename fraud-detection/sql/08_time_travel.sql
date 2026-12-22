-- Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
-- SPDX-License-Identifier: MIT-0

-- Query Iceberg data at a point in time. Run as aurora_analytics_user.
-- Get the table ARN with:
--   aws s3tables get-table --region $AWS_REGION \
--     --table-bucket-arn arn:aws:s3tables:$AWS_REGION:$(aws sts get-caller-identity --query Account --output text):bucket/aurora-analytics-blog \
--     --namespace payments_analytics --name payments_history --query tableARN --output text
-- and pick a snapshot ID from the first query:
--   psql ... -v table_arn='<table ARN>' -v snapshot_id='<snapshot ID>' -f sql/08_time_travel.sql
\timing on

SELECT sequence_number, snapshot_id, timestamp_ms
FROM   aurora_analytics_iceberg_snapshots('aurora_analytics.payments_history')
ORDER  BY sequence_number;

\if :{?snapshot_id}
\set ON_ERROR_STOP on
CREATE FOREIGN TABLE aurora_analytics.payments_history_asof ()
  SERVER aurora_analytics_server
  OPTIONS (
    location :'table_arn',
    snapshot :'snapshot_id'
  );

-- Both versions in one statement
SELECT a.category,
       a.payments AS as_of_payments, c.payments AS current_payments,
       a.value    AS as_of_value,    c.value    AS current_value
FROM  (SELECT m.category, count(*) AS payments, round(sum(p.amount), 2) AS value
       FROM   aurora_analytics.payments_history_asof p
       JOIN   aurora_analytics.merchants m ON m.merchant_id = p.merchant_id
       GROUP  BY 1) a
JOIN  (SELECT m.category, count(*) AS payments, round(sum(p.amount), 2) AS value
       FROM   aurora_analytics.payments_history p
       JOIN   aurora_analytics.merchants m ON m.merchant_id = p.merchant_id
       GROUP  BY 1) c USING (category)
ORDER  BY 1;
\endif
