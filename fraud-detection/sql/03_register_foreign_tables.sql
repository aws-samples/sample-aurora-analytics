-- Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
-- SPDX-License-Identifier: MIT-0

-- Step 3: run as aurora_analytics_user, with the table bucket ARN from Step 2.1.
--   psql ... -v table_bucket_arn='arn:aws:s3tables:<region>:<account-id>:bucket/aurora-analytics-blog' -f sql/03_register_foreign_tables.sql
\set ON_ERROR_STOP on

CREATE SCHEMA IF NOT EXISTS aurora_analytics;

IMPORT FOREIGN SCHEMA payments_analytics
FROM SERVER aurora_analytics_server
INTO aurora_analytics
OPTIONS (
    location :'table_bucket_arn'
);

-- The four foreign tables
SELECT table_name, table_type
FROM   information_schema.tables
WHERE  table_schema = 'aurora_analytics'
  AND  table_type   = 'FOREIGN'
ORDER  BY table_name;

-- A count on the dimension tables confirms connectivity
SELECT 'merchants' AS tbl, count(*) FROM aurora_analytics.merchants
UNION ALL
SELECT 'flagged_devices', count(*) FROM aurora_analytics.flagged_devices;
