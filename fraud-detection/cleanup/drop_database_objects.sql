-- Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
-- SPDX-License-Identifier: MIT-0

-- Clean up the database objects. Run as aurora_analytics_user, then the last statement as postgres.
-- Dropping a foreign table does not delete the lake data; cleanup/delete_aws_resources.sh does.
-- The hot tier, views, functions, and payment_reviews
DROP SCHEMA IF EXISTS risk CASCADE;

-- The foreign tables, including payments_history_asof and card_risk_scores. The lake data is not deleted.
DROP SCHEMA IF EXISTS aurora_analytics CASCADE;

-- As postgres:
DROP ROLE IF EXISTS review_agent;
