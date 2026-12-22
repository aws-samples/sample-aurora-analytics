# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0

# AWS Glue job: writes card_risk_scores, the scores the data science team publishes,
# as one Parquet file sorted by card_hash under s3://<scores bucket>/risk_scoring/card_risk_scores/.
# 2,000,040 scores: the 40 fraud-ring cards, rated HIGH, and 2,000,000 other cards that
# also appear in payments_history and risk.payments.
# Job parameters: --scores_bucket, --bucket_region, --additional-python-modules duckdb==1.5.6
import re
import sys
import duckdb
from awsglue.utils import getResolvedOptions

args = getResolvedOptions(sys.argv, ["scores_bucket", "bucket_region"])
scores_bucket = args["scores_bucket"]
bucket_region = args["bucket_region"]
if not re.fullmatch(r"[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]", scores_bucket):
    sys.exit(f"--scores_bucket is not an S3 bucket name: {scores_bucket}")
if not re.fullmatch(r"[a-z]{2}(-[a-z]+)+-\d", bucket_region):
    sys.exit(f"--bucket_region is not an AWS Region: {bucket_region}")

duckdb.sql("""
SET home_directory = '/tmp';
SET extension_directory = '/tmp/.duckdb/extensions';
INSTALL aws; INSTALL httpfs;
LOAD aws; LOAD httpfs;
""")
duckdb.sql("CREATE SECRET (TYPE s3, PROVIDER credential_chain, REGION '" + bucket_region + "')")

# Sorted by card_hash, so a filter on one card reads only the row groups that can hold it
print(duckdb.sql("""
COPY (
    SELECT card_hash, risk_score,
           CASE WHEN risk_score >= 0.800 THEN 'HIGH'
                WHEN risk_score >= 0.500 THEN 'MEDIUM' ELSE 'LOW' END AS risk_band,
           'risk-gbm-2026.10' AS model_version
    FROM  (-- The 40 fraud-ring cards, including 8a4d3ec19f: 0.850 to 0.970
           SELECT CASE WHEN n = 0 THEN '8a4d3ec19f'
                       ELSE substr(md5('ring_card_' || n), 1, 10) END AS card_hash,
                  CASE WHEN n = 0 THEN 0.970
                       ELSE 0.850 + ('0x' || substr(md5('rs' || n), 1, 6))::BIGINT % 120 / 1000.0
                  END::DECIMAL(4,3) AS risk_score
           FROM   range(40) t(n)
           UNION ALL
           -- 2,000,000 other cards, the cards of payments 1 to 2,000,000: 0.000 to 0.799
           SELECT substr(md5(i::VARCHAR), 1, 10),
                  (('0x' || substr(md5(i::VARCHAR || 'rs'), 1, 6))::BIGINT % 800 / 1000.0)::DECIMAL(4,3)
           FROM   range(1, 2000001) t(i))
    ORDER BY card_hash)
TO 's3://""" + scores_bucket + """/risk_scoring/card_risk_scores/card_risk_scores.parquet'
   (FORMAT parquet, ROW_GROUP_SIZE 100000);
"""))
