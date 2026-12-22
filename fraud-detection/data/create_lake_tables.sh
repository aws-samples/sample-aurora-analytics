#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0

# Step 2.2: creates and runs the AWS Glue job that builds merchants, flagged_devices,
# payments_history, and chargebacks in the aurora-analytics-blog table bucket.
# Run in AWS CloudShell, in the cluster's Region, after Step 2.1. Takes about 10 minutes.
set -euo pipefail
: "${AWS_REGION:?Set AWS_REGION to the Region of the cluster}"
HERE=$(cd "$(dirname "$0")" && pwd)

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
TABLE_BUCKET=${TABLE_BUCKET:-aurora-analytics-blog}   # the table bucket from Step 2.1
TABLE_BUCKET_ARN=arn:aws:s3tables:$AWS_REGION:$ACCOUNT_ID:bucket/$TABLE_BUCKET
GLUE_ASSETS=aws-glue-assets-$ACCOUNT_ID-$AWS_REGION

# An IAM role for the job, with access to the table bucket
echo "Creating IAM role aurora-analytics-blog-glue"
aws iam create-role --role-name aurora-analytics-blog-glue --query Role.Arn --output text \
  --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"glue.amazonaws.com"},"Action":"sts:AssumeRole"}]}'
aws iam attach-role-policy --role-name aurora-analytics-blog-glue \
  --policy-arn arn:aws:iam::aws:policy/service-role/AWSGlueServiceRole
aws iam put-role-policy --role-name aurora-analytics-blog-glue --policy-name table-bucket-access \
  --policy-document "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":[\"s3tables:GetTableBucket\",\"s3tables:ListNamespaces\",\"s3tables:GetNamespace\",\"s3tables:CreateNamespace\",\"s3tables:ListTables\",\"s3tables:GetTable\",\"s3tables:CreateTable\",\"s3tables:GetTableMetadataLocation\",\"s3tables:UpdateTableMetadataLocation\",\"s3tables:GetTableData\",\"s3tables:PutTableData\"],\"Resource\":[\"$TABLE_BUCKET_ARN\",\"$TABLE_BUCKET_ARN/*\"]}]}"

# Upload the script and create the job
aws s3 mb s3://$GLUE_ASSETS >/dev/null 2>&1 || true
aws s3 cp "$HERE/lake_tables_glue.py" s3://$GLUE_ASSETS/scripts/lake_tables_glue.py
sleep 10   # lets the new role propagate before the job uses it
echo "Creating Glue job aurora-analytics-blog-lake-tables"
aws glue create-job --name aurora-analytics-blog-lake-tables --output text \
  --role aurora-analytics-blog-glue \
  --glue-version 5.0 --worker-type G.1X --number-of-workers 2 \
  --command Name=glueetl,ScriptLocation=s3://$GLUE_ASSETS/scripts/lake_tables_glue.py,PythonVersion=3 \
  --default-arguments '{"--additional-python-modules":"duckdb==1.5.6"}'

# The tier boundary is 90 days ago. Keep it for Step 4 and the agent section
TIER_BOUNDARY=$(date -u -d '-90 days' '+%Y-%m-%d %H:%M:%S')
echo "tier_boundary: $TIER_BOUNDARY"
RUN_ID=$(aws glue start-job-run --job-name aurora-analytics-blog-lake-tables \
  --arguments "{\"--table_bucket_arn\":\"$TABLE_BUCKET_ARN\",\"--tier_boundary\":\"$TIER_BOUNDARY\"}" \
  --query JobRunId --output text)

# Wait for it to finish
while true; do
  STATE=$(aws glue get-job-run --job-name aurora-analytics-blog-lake-tables --run-id $RUN_ID \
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

# The row counts and the tier boundary, from the job's output log
aws logs get-log-events --log-group-name /aws-glue/jobs/output --log-stream-name $RUN_ID \
  --query 'events[].message' --output text | grep -B3 -A2 '│ 20'
