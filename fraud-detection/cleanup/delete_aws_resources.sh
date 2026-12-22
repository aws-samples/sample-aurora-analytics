#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0

# Deletes the sample data and the AWS Glue resources: the tables in the payments_analytics
# namespace, the namespace, the table bucket, the AWS Glue jobs and their scripts, and the
# aurora-analytics-blog-glue role. Run in AWS CloudShell.
# With SCORES_BUCKET set, also deletes the risk scores: the AWS Glue table
# risk_scoring.card_risk_scores, the Parquet files under risk_scoring/, and then the
# risk_scoring database and the bucket if nothing else is left in them.
#   TABLE_BUCKET=aurora-analytics-blog SCORES_BUCKET=aurora-analytics-blog-<account-id>-<region> ./cleanup/delete_aws_resources.sh
set -uo pipefail
: "${AWS_REGION:?Set AWS_REGION to the Region of the cluster}"
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
: "${TABLE_BUCKET:?Set TABLE_BUCKET to the table bucket from Step 2.1, for example TABLE_BUCKET=aurora-analytics-blog}"
SCORES_BUCKET=${SCORES_BUCKET:-}
BUCKET_ARN=arn:aws:s3tables:$AWS_REGION:$ACCOUNT_ID:bucket/$TABLE_BUCKET
GLUE_ASSETS=aws-glue-assets-$ACCOUNT_ID-$AWS_REGION

TABLES=$(aws s3tables list-tables --region $AWS_REGION --table-bucket-arn $BUCKET_ARN \
           --namespace payments_analytics --query 'tables[].name' --output text) || exit 1
echo "Table bucket: $BUCKET_ARN"
echo "Tables in payments_analytics that will be deleted: ${TABLES:-none}"
if [ -n "$SCORES_BUCKET" ]; then
  echo "Risk scores that will be deleted: AWS Glue table risk_scoring.card_risk_scores and"
  echo "  s3://$SCORES_BUCKET/risk_scoring/, then the risk_scoring database and the bucket if they are empty"
else
  echo "SCORES_BUCKET is not set: the risk scores are not deleted"
fi
echo "Also deleted: the AWS Glue jobs aurora-analytics-blog-lake-tables and aurora-analytics-blog-risk-scores,"
echo "  their scripts, and the IAM role aurora-analytics-blog-glue"
read -r -p "Type the table bucket name to confirm: " CONFIRM
[ "$CONFIRM" = "$TABLE_BUCKET" ] || { echo "Not confirmed, nothing deleted."; exit 1; }

for t in $TABLES; do
  echo "Deleting table $t"
  aws s3tables delete-table --region $AWS_REGION --table-bucket-arn $BUCKET_ARN \
      --namespace payments_analytics --name $t
done
aws s3tables delete-namespace --region $AWS_REGION --table-bucket-arn $BUCKET_ARN \
    --namespace payments_analytics
aws s3tables delete-table-bucket --region $AWS_REGION --table-bucket-arn $BUCKET_ARN

if [ -n "$SCORES_BUCKET" ]; then
  echo "Deleting the risk scores"
  aws glue delete-table --database-name risk_scoring --name card_risk_scores
  aws s3 rm "s3://$SCORES_BUCKET/risk_scoring/" --recursive
  if [ "$(aws glue get-tables --database-name risk_scoring --query 'length(TableList)' --output text)" = 0 ]; then
    aws glue delete-database --name risk_scoring
  else
    echo "Keeping database risk_scoring: it has other tables"
  fi
  if [ "$(aws s3api list-objects-v2 --bucket "$SCORES_BUCKET" --max-items 1 \
            --query 'length(Contents || `[]`)' --output text)" = 0 ]; then
    aws s3api delete-bucket --bucket "$SCORES_BUCKET"
  else
    echo "Keeping bucket $SCORES_BUCKET: it has other objects"
  fi
fi

for job in aurora-analytics-blog-risk-scores aurora-analytics-blog-lake-tables; do
  aws glue delete-job --job-name $job --output text
done
aws s3 rm s3://$GLUE_ASSETS/scripts/risk_scores_glue.py
aws s3 rm s3://$GLUE_ASSETS/scripts/lake_tables_glue.py
aws iam delete-role-policy --role-name aurora-analytics-blog-glue --policy-name table-bucket-access
# Exists only if you ran data/create_risk_scores.sh
aws iam delete-role-policy --role-name aurora-analytics-blog-glue --policy-name risk-scores-access 2>/dev/null || true
aws iam detach-role-policy --role-name aurora-analytics-blog-glue \
  --policy-arn arn:aws:iam::aws:policy/service-role/AWSGlueServiceRole
aws iam delete-role --role-name aurora-analytics-blog-glue
