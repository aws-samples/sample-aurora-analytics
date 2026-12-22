-- Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
-- SPDX-License-Identifier: MIT-0

-- Join data across sources: Aurora PostgreSQL, Iceberg, and Parquet. Run as aurora_analytics_user
-- after data/create_risk_scores.sh, with the AWS Glue table ARN that it printed, and after you add
-- the Amazon S3 and AWS Glue permissions from the README to the cluster's IAM role.
--   psql ... -v scores_table_arn='arn:aws:glue:<region>:<account-id>:table/risk_scoring/card_risk_scores' -f sql/06_join_across_sources.sql
\set ON_ERROR_STOP on
\timing on

-- The empty column list tells Aurora to read the columns from the catalog
CREATE FOREIGN TABLE IF NOT EXISTS aurora_analytics.card_risk_scores ()
  SERVER aurora_analytics_server
  OPTIONS (
    location :'scores_table_arn'
  );

SELECT count(*) AS cards, count(*) FILTER (WHERE risk_band = 'HIGH') AS high_risk
FROM   aurora_analytics.card_risk_scores;

-- Three sources, one query
SELECT p.payment_id, p.amount,
       m.category,                                    -- Amazon S3 Tables (Iceberg)
       s.risk_score, s.risk_band, s.model_version     -- Amazon S3 (Parquet, AWS Glue Data Catalog)
FROM   risk.payments p                                -- Aurora PostgreSQL
JOIN   aurora_analytics.merchants        m ON m.merchant_id = p.merchant_id
LEFT   JOIN aurora_analytics.card_risk_scores s ON s.card_hash = p.card_hash
WHERE  p.payment_id = 900000001;
