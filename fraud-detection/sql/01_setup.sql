-- Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
-- SPDX-License-Identifier: MIT-0

-- Step 1: run as postgres, connected to aurora_analytics_blog (CREATE DATABASE aurora_analytics_blog; first).
--   psql -h <CLUSTER_ENDPOINT> -d aurora_analytics_blog -U postgres -v user_password='<YOUR_PASSWORD>' -f sql/01_setup.sql
\set ON_ERROR_STOP on

CREATE EXTENSION IF NOT EXISTS aurora_analytics;

CREATE USER aurora_analytics_user WITH PASSWORD :'user_password';

GRANT ALL PRIVILEGES ON DATABASE aurora_analytics_blog TO aurora_analytics_user;

-- Required: lets the user use the foreign server the extension created
GRANT USAGE ON FOREIGN SERVER aurora_analytics_server TO aurora_analytics_user;
