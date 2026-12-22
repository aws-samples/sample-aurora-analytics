#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0

# Join data across sources: creates card_risk_scores, 2,000,040 card risk scores sorted by
# card_hash, as a Parquet file under s3://<SCORES_BUCKET>/risk_scoring/card_risk_scores/, and
# creates the bucket if it doesn't exist. Then registers the file in the AWS Glue Data Catalog
# as table card_risk_scores in database risk_scoring, and prints the table ARN.
# Uses the aurora-analytics-blog-glue role from data/create_lake_tables.sh. Run in AWS CloudShell,
# in the cluster's Region, after Step 2.2. Takes about 3 minutes.
set -euo pipefail
: "${AWS_REGION:?Set AWS_REGION to the Region of the cluster}"
HERE=$(cd "$(dirname "$0")" && pwd)

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
SCORES_BUCKET=${SCORES_BUCKET:-aurora-analytics-blog-$ACCOUNT_ID-$AWS_REGION}
GLUE_ASSETS=aws-glue-assets-$ACCOUNT_ID-$AWS_REGION
JOB=aurora-analytics-blog-risk-scores
LOCATION=s3://$SCORES_BUCKET/risk_scoring/card_risk_scores/

# The bucket for the scores
if ! aws s3api head-bucket --bucket "$SCORES_BUCKET" 2>/dev/null; then
  echo "Creating bucket $SCORES_BUCKET"
  aws s3 mb "s3://$SCORES_BUCKET" --region "$AWS_REGION"
fi

# Lets the job's role write the scores, and nothing else in the bucket
echo "Adding policy risk-scores-access to IAM role aurora-analytics-blog-glue"
aws iam put-role-policy --role-name aurora-analytics-blog-glue --policy-name risk-scores-access \
  --policy-document "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":[\"s3:PutObject\",\"s3:GetObject\",\"s3:AbortMultipartUpload\"],\"Resource\":\"arn:aws:s3:::$SCORES_BUCKET/risk_scoring/card_risk_scores/*\"},{\"Effect\":\"Allow\",\"Action\":\"s3:ListBucket\",\"Resource\":\"arn:aws:s3:::$SCORES_BUCKET\"}]}"

# Upload the script and create the job
aws s3 cp "$HERE/risk_scores_glue.py" s3://$GLUE_ASSETS/scripts/risk_scores_glue.py
sleep 10   # lets the new policy propagate before the job uses it
if ! aws glue get-job --job-name $JOB >/dev/null 2>&1; then
  echo "Creating Glue job $JOB"
  aws glue create-job --name $JOB --output text \
    --role aurora-analytics-blog-glue \
    --glue-version 5.0 --worker-type G.1X --number-of-workers 2 \
    --command Name=glueetl,ScriptLocation=s3://$GLUE_ASSETS/scripts/risk_scores_glue.py,PythonVersion=3 \
    --default-arguments '{"--additional-python-modules":"duckdb==1.5.6"}'
fi
RUN_ID=$(aws glue start-job-run --job-name $JOB \
  --arguments "{\"--scores_bucket\":\"$SCORES_BUCKET\",\"--bucket_region\":\"$AWS_REGION\"}" \
  --query JobRunId --output text)

# Wait for it to finish
while true; do
  STATE=$(aws glue get-job-run --job-name $JOB --run-id $RUN_ID \
    --query JobRun.JobRunState --output text)
  echo "$(date -u +%T) $STATE"
  case $STATE in SUCCEEDED|FAILED|ERROR|TIMEOUT|STOPPED) break;; esac
  sleep 30
done
if [ "$STATE" != SUCCEEDED ]; then
  echo "Job run $RUN_ID ended in $STATE. See its error log:" >&2
  echo "  aws logs get-log-events --log-group-name /aws-glue/jobs/error --log-stream-name $RUN_ID" >&2
  exit 1
fi

# Register the Parquet file in the AWS Glue Data Catalog
aws glue get-database --name risk_scoring >/dev/null 2>&1 ||
  aws glue create-database --database-input '{"Name":"risk_scoring"}'
TABLE_INPUT="{\"Name\":\"card_risk_scores\",\"TableType\":\"EXTERNAL_TABLE\",
  \"Parameters\":{\"classification\":\"parquet\"},
  \"StorageDescriptor\":{
    \"Columns\":[{\"Name\":\"card_hash\",\"Type\":\"string\"},{\"Name\":\"risk_score\",\"Type\":\"decimal(4,3)\"},
                 {\"Name\":\"risk_band\",\"Type\":\"string\"},{\"Name\":\"model_version\",\"Type\":\"string\"}],
    \"Location\":\"$LOCATION\",
    \"InputFormat\":\"org.apache.hadoop.hive.ql.io.parquet.MapredParquetInputFormat\",
    \"OutputFormat\":\"org.apache.hadoop.hive.ql.io.parquet.MapredParquetOutputFormat\",
    \"SerdeInfo\":{\"SerializationLibrary\":\"org.apache.hadoop.hive.ql.io.parquet.serde.ParquetHiveSerDe\"}}}"
if aws glue get-table --database-name risk_scoring --name card_risk_scores >/dev/null 2>&1; then
  aws glue update-table --database-name risk_scoring --table-input "$TABLE_INPUT"
else
  aws glue create-table --database-name risk_scoring --table-input "$TABLE_INPUT"
fi

echo "Scores: $LOCATION"
echo "Table ARN: arn:aws:glue:$AWS_REGION:$ACCOUNT_ID:table/risk_scoring/card_risk_scores"
