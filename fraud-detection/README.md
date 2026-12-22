# Query Apache Iceberg and Parquet data from Amazon Aurora PostgreSQL: fraud detection sample

Sample code for the AWS Database Blog post *Query Apache Iceberg and Parquet data from Amazon Aurora PostgreSQL*.
It builds a synthetic card-payment dataset split across two tiers and queries both from Aurora PostgreSQL
with the `aurora_analytics` extension:

| Table | Where | Rows |
|---|---|---|
| `merchants` | Iceberg, Amazon S3 table bucket `aurora-analytics-blog`, namespace `payments_analytics` | 152,830 |
| `flagged_devices` | Iceberg, same namespace | 84,215 |
| `payments_history` | Iceberg, same namespace, partitioned by month (the cold tier) | 100,000,000 |
| `chargebacks` | Iceberg, same namespace | about 2.35 million |
| `risk.payments` | Aurora PostgreSQL (the hot tier) | 10,000,000 |
| `card_risk_scores` | Parquet in Amazon S3, AWS Glue Data Catalog table `risk_scoring.card_risk_scores` | 2,000,040 |

The data is deterministic: the post's examples rely on planted entities such as card `8a4d3ec19f`,
merchant `mrch_88421`, device `dev_9df13`, and the 120 fraud-ring merchants. Only the timestamps
depend on when you run it, so time-relative counts (for example, payments in the last 24 hours) differ
slightly from the post.

## Prerequisites

- An Aurora PostgreSQL 17.11+ or 18.6+ cluster with the
  [setup steps](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-analytics-prerequisites.html)
  for the `aurora_analytics` extension completed: an IAM role attached with the feature name `AuroraAnalytics`,
  VPC endpoints, and `aurora_analytics.enabled` set in the DB cluster parameter group. For this sample, give the role
  the [Amazon S3 Tables read policy](#permissions-for-the-table-bucket) below. If queries fail with
  `aurora_analytics is not enabled`, check the parameter group setting.
- An interface VPC endpoint for Amazon S3 Tables (`com.amazonaws.<region>.s3tables`) in the cluster's VPC; without it,
  `IMPORT FOREIGN SCHEMA` times out. If the cluster is in a private subnet, also VPC endpoints for Amazon S3 (Gateway)
  and AWS Glue (Interface)
- AWS CloudShell in the cluster's Region, with permission to create S3 buckets, S3 table buckets, IAM roles,
  AWS Glue jobs, and AWS Glue Data Catalog databases and tables
- A host with `psql` and network access to the cluster
- For the agent: Python 3.10 or later (on Amazon Linux 2023 the default `python3` is 3.9; install `python3.11`),
  network access to Amazon Bedrock (in a private subnet, a NAT gateway or a `bedrock-runtime` VPC endpoint), and
  access to Anthropic Claude Sonnet 5.5 in Amazon Bedrock (see [Choosing the inference profile](#choosing-the-inference-profile))

## Run order

Clone the repository in CloudShell and on the host where you run `psql`, and run every command from
this `fraud-detection` folder:

```
git clone https://github.com/aws-samples/sample-aurora-analytics.git
cd sample-aurora-analytics/fraud-detection
```

In CloudShell, set the Region first: `export AWS_REGION=<region>`. The scripts use the table bucket
`aurora-analytics-blog`; to use a different one, put `TABLE_BUCKET=<name>` in front of each `data/` and `cleanup/` command.

| Post section | Where | Command |
|---|---|---|
| Step 1 | psql, as `postgres` | `CREATE DATABASE aurora_analytics_blog;` then `psql -d aurora_analytics_blog -v user_password='...' -f sql/01_setup.sql` |
| Step 2.1 | CloudShell | `aws s3tables create-table-bucket --region $AWS_REGION --name aurora-analytics-blog` |
| Step 2.2 | CloudShell | `./data/create_lake_tables.sh` (about 10 minutes; prints `tier_boundary`, keep it) |
| Step 3 | psql, as `aurora_analytics_user` | `psql -v table_bucket_arn='arn:aws:s3tables:<region>:<account-id>:bucket/aurora-analytics-blog' -f sql/03_register_foreign_tables.sql` |
| Step 4 | psql, as `aurora_analytics_user` | `psql -v tier_boundary='YYYY-MM-DD HH:MI:SS' -f sql/04_hot_tier.sql` (about 4 minutes) |
| Analytical queries, EXPLAIN, enrich | psql | `psql -f sql/05_analytics_queries.sql` |
| Join data across sources | CloudShell, then psql | `./data/create_risk_scores.sh` (about 5 minutes; prints the table ARN), add the [cluster role permissions](#permissions-for-the-parquet-table), then `psql -v scores_table_arn='arn:aws:glue:<region>:<account-id>:table/risk_scoring/card_risk_scores' -f sql/06_join_across_sources.sql` |
| Ingest (materialized view) | psql | `psql -f sql/07_materialized_view.sql` |
| Point-in-time queries | psql | `psql -v table_arn='...' -v snapshot_id='...' -f sql/08_time_travel.sql` (see below) |
| Fraud-review agent | psql, then Python | see below |

Add `-h <CLUSTER_ENDPOINT> -d aurora_analytics_blog -U aurora_analytics_user` to each `psql` command.
Passwords come from the prompt, `PGPASSWORD`, or `~/.pgpass`. There is no `sql/02_*` file: Step 2 runs in CloudShell.
The agent connects with `sslmode=require`, which encrypts the connection. To also verify the server certificate,
see [Using SSL/TLS to encrypt a connection to a DB cluster](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/UsingWithRDS.SSL.html).

### Permissions for the table bucket

The cluster's IAM role needs read access to the table bucket, including `s3tables:ListTables` for
`IMPORT FOREIGN SCHEMA` in `sql/03_register_foreign_tables.sql`. Replace `<region>`, `<account-id>`, and the
bucket name if you changed it:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "s3tables:GetTableBucket",
        "s3tables:ListNamespaces",
        "s3tables:GetNamespace",
        "s3tables:ListTables",
        "s3tables:GetTable",
        "s3tables:GetTableMetadataLocation",
        "s3tables:GetTableData"
      ],
      "Resource": [
        "arn:aws:s3tables:<region>:<account-id>:bucket/aurora-analytics-blog",
        "arn:aws:s3tables:<region>:<account-id>:bucket/aurora-analytics-blog/*"
      ]
    }
  ]
}
```

### Permissions for the Parquet table

The [table bucket policy](#permissions-for-the-table-bucket) grants only Amazon S3 Tables access. Before `sql/06_join_across_sources.sql`, add a policy like
this to the cluster's IAM role, the one attached with the feature name `AuroraAnalytics`. Replace `<bucket>`
with the bucket that `create_risk_scores.sh` printed (by default `aurora-analytics-blog-<account-id>-<region>`):

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": "s3:GetObject",
      "Resource": "arn:aws:s3:::<bucket>/risk_scoring/*"
    },
    {
      "Effect": "Allow",
      "Action": "s3:ListBucket",
      "Resource": "arn:aws:s3:::<bucket>"
    },
    {
      "Effect": "Allow",
      "Action": ["glue:GetDatabase", "glue:GetTable"],
      "Resource": [
        "arn:aws:glue:<region>:<account-id>:catalog",
        "arn:aws:glue:<region>:<account-id>:database/risk_scoring",
        "arn:aws:glue:<region>:<account-id>:table/risk_scoring/*"
      ]
    }
  ]
}
```

If AWS Lake Formation manages the Data Catalog in your account, also grant the role `DESCRIBE` on the
`risk_scoring` database and `SELECT` on `card_risk_scores`. Without those grants, the query fails with
`Insufficient Lake Formation permission(s): Required Select`. Check the Lake Formation console under
**Data Catalog settings**: if new databases don't default to IAM-only access, you need the grants.

IAM policy changes can take a few minutes to reach the cluster. If `sql/06_join_across_sources.sql` fails with
`not authorized to perform: glue:GetTable` right after you add the policy, wait a few minutes and run it again.

### Point-in-time queries

Get the `payments_history` table ARN in CloudShell:

```
aws s3tables get-table --region $AWS_REGION \
  --table-bucket-arn arn:aws:s3tables:$AWS_REGION:$(aws sts get-caller-identity --query Account --output text):bucket/aurora-analytics-blog \
  --namespace payments_analytics --name payments_history --query tableARN --output text
```

Run `sql/08_time_travel.sql` once with only `-v table_arn` to list the snapshots, then again with
`-v snapshot_id` set to one of them.

### Fraud-review agent

```
psql -U postgres -f agent/01_create_role.sql                       # creates review_agent, prompts for its password
psql -v tier_boundary='YYYY-MM-DD HH:MI:SS' -f agent/02_review_functions.sql
python3 -m venv .venv && . .venv/bin/activate                      # Python 3.10 or later
# Installs Strands Agents and the PostgreSQL driver
pip install -r agent/requirements.txt
AURORA_DSN='host=<CLUSTER_ENDPOINT> dbname=aurora_analytics_blog user=review_agent sslmode=require' \
  python agent/review_agent.py
psql -f agent/03_check_decisions.sql
```

`01_create_role.sql` uses `\password`, so run it in an interactive `psql` session.
`review_agent` is a cluster-level role: if it already exists, skip `01_create_role.sql`. The agent's
password comes from `PGPASSWORD` or `~/.pgpass`. The host running the agent needs AWS credentials that can
call Amazon Bedrock.

#### Choosing the inference profile

By default the agent uses the `global.anthropic.claude-sonnet-5-5` cross-Region inference profile. It is available in
every Region that offers the model, and it can route requests to any supported Region. If your data residency
requirements call for inference within one geography, set `BEDROCK_MODEL_ID` to a geographic profile before you run
the agent, for example:

```
export BEDROCK_MODEL_ID=us.anthropic.claude-sonnet-5-5    # or eu., jp., au.
```

Check the inference profiles available in your Region in the Amazon Bedrock console, or with
`aws bedrock list-inference-profiles --query "inferenceProfileSummaries[].inferenceProfileId"`.

## What to expect

Measured on a db.r8gd.8xlarge writer running Aurora PostgreSQL 17.11:

| Step | Result |
|---|---|
| `data/create_lake_tables.sh` | about 10 minutes; 152,830 / 84,215 / 100,000,000 / about 2.35 million rows |
| `sql/03_register_foreign_tables.sql` | a few seconds |
| `sql/04_hot_tier.sql` | about 4 minutes for 10 million rows |
| `sql/05_analytics_queries.sql` | chargeback rates by category: about 20 seconds on the first run, about 4 seconds after that |
| `data/create_risk_scores.sh` | about 5 minutes, most of it waiting for Glue capacity; 2,000,040 scores, 40 of them `HIGH` |
| `sql/08_time_travel.sql` | 10 snapshots of `payments_history`, one per batch the Glue job wrote |

The agent should escalate payment `900000001` and record the decision in `risk.payment_reviews`.

## Repository layout

```
data/lake_tables_glue.py          AWS Glue job (DuckDB): merchants, flagged_devices, payments_history, chargebacks
data/create_lake_tables.sh        Creates the IAM role and the Glue job, runs it, prints the row counts
data/risk_scores_glue.py          AWS Glue job (DuckDB): card_risk_scores as Parquet in Amazon S3
data/create_risk_scores.sh        Creates and runs that job with the same role, registers the AWS Glue table
sql/                              The post's SQL, one file per section
agent/                            The fraud-review agent: role, view and functions, Strands Agents script
cleanup/                          Drops the database objects and deletes the AWS resources
```

## What the scripts create

- IAM role `aurora-analytics-blog-glue`: trusts `glue.amazonaws.com`, has the `AWSGlueServiceRole` managed policy,
  an inline policy limited to the table bucket (`table-bucket-access`), and an inline policy limited to the
  scores prefix in the scores bucket (`risk-scores-access`)
- AWS Glue jobs `aurora-analytics-blog-lake-tables` and `aurora-analytics-blog-risk-scores` (Glue 5.0, 2 × G.1X)
- The job scripts under `s3://aws-glue-assets-<account-id>-<region>/scripts/`
- The tables in the `payments_analytics` namespace of the table bucket
- The S3 bucket `aurora-analytics-blog-<account-id>-<region>` (if it doesn't exist), the Parquet file under
  `risk_scoring/card_risk_scores/`, and the AWS Glue database `risk_scoring` with table `card_risk_scores`
- In the database: schemas `risk` and `aurora_analytics`, user `aurora_analytics_user`, and role `review_agent`

## Costs

You pay for the AWS Glue job runs, Amazon S3 Tables and Amazon S3 storage and requests, Amazon Bedrock model calls,
and the Aurora cluster. The tables and the Parquet file incur storage charges until you delete them.

## Clean up

```
psql -h <CLUSTER_ENDPOINT> -d aurora_analytics_blog -U aurora_analytics_user -f cleanup/drop_database_objects.sql
psql -h <CLUSTER_ENDPOINT> -d aurora_analytics_blog -U postgres -c 'DROP ROLE IF EXISTS review_agent;'
TABLE_BUCKET=aurora-analytics-blog SCORES_BUCKET=aurora-analytics-blog-<account-id>-<region> \
  ./cleanup/delete_aws_resources.sh                                    # in CloudShell
```

`drop_database_objects.sql` drops the `risk` and `aurora_analytics` schemas. Its last statement,
`DROP ROLE review_agent`, fails for `aurora_analytics_user`, so run it as `postgres`. Skip it if
other databases on the cluster use `review_agent`.

`delete_aws_resources.sh` requires `TABLE_BUCKET`, lists what it will delete, and asks you to type the
table bucket name to confirm. It then deletes every table in the `payments_analytics` namespace, the namespace,
the table bucket, both Glue jobs and their scripts, and the IAM role. With `SCORES_BUCKET` set, it also deletes
the AWS Glue table `risk_scoring.card_risk_scores` and the Parquet files under `risk_scoring/`, and then the
`risk_scoring` database and the bucket if nothing else is left in them. **S3 Tables deletions are permanent.**

Afterwards, remove the Amazon S3, Amazon S3 Tables, and AWS Glue permissions you added to the cluster's IAM role,
and any Lake Formation grants you made.

## Security

See [CONTRIBUTING](../CONTRIBUTING.md#security-issue-notifications) for more information.

## License

This library is licensed under the MIT-0 License. See the [LICENSE](../LICENSE) file.
