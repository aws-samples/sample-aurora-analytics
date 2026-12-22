-- Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
-- SPDX-License-Identifier: MIT-0

-- Build a fraud-review agent, part 1. Run as postgres.
\set ON_ERROR_STOP on

CREATE ROLE review_agent LOGIN;
\password review_agent
ALTER ROLE review_agent SET statement_timeout = '30s';
