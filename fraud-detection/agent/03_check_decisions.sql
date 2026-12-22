-- Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
-- SPDX-License-Identifier: MIT-0

-- Build a fraud-review agent, part 3: the decisions the agent recorded. Run as aurora_analytics_user.
\x
SELECT payment_id, decision, reason, reviewed_by FROM risk.payment_reviews;
