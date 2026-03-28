# PostgreSQL & MySQL Backup – AWS Lambda

Serverless database backup solution for PostgreSQL and MySQL, running on AWS Lambda.

## Features

- Backs up multiple databases in a single run — PostgreSQL and MySQL side by side
- Streams `pg_dump` / `mysqldump` output directly to S3 — no disk I/O
- Each database stored in its own S3 folder (`{db-name}/{db-name}_YYYY-MM-DD_HH-MM-SS.sql.gz`)
- AES256 server-side encryption on all backup files
- Credentials stored in Secrets Manager — no hardcoded passwords
- Daily schedule via EventBridge (configurable cron)
- Optional S3 lifecycle policy — auto-tiering to Glacier and expiry after 180 days
- Cost allocation tags for per-client billing tracking in Cost Explorer

---

## Prerequisites

- AWS CLI configured (`aws configure`)
- Docker installed and running
- Sufficient AWS permissions (IAM, Lambda, ECR, S3, Secrets Manager, EventBridge)

---

## Step 1 – Configure deploy.sh

Open `deploy.sh` and set your values at the top:

```sh
AWS_REGION="eu-central-1"
S3_BUCKET="mycompany-db-backup"
SECRET_NAME="mycompany-db-backup/databases"
SCHEDULE="cron(0 2 * * ? *)"   # daily at 02:00 UTC
```

> `iam/lambda-execution-policy.json` contains `YOUR_BUCKET_NAME`, `YOUR_SECRET_NAME`, and `YOUR_FUNCTION_NAME` placeholders — **do not edit them manually**. `deploy.sh` substitutes all three automatically before uploading the policy.

---

## Step 2 – Run the deployment

```sh
bash deploy.sh
```

This will:
1. Create the S3 bucket with AES256 encryption and public access blocked
2. Create the Secrets Manager secret (with placeholder DB URLs)
3. Create the IAM role and attach the execution policy
4. Create the ECR repository, build the Docker image, and push it
5. Create the Lambda function (15 min timeout, 1024 MB RAM)
6. Create the EventBridge rule to trigger Lambda daily

---

## Step 3 – Add your real database credentials

After the secret is created, update it with your real database URLs:

Each entry requires a `name`, a `url`, and a `type` (`postgresql` or `mysql`). The `type` field defaults to `postgresql` when omitted.

> **Passwords with special characters:** URL-encode any `@` in the password as `%40`. For example, `p@ssword` becomes `p%40ssword` in the URL. `pg_dump` handles this natively; the backup script decodes it correctly for `mysqldump`.

```sh
aws secretsmanager update-secret \
  --secret-id "mycompany-db-backup/databases" \
  --region eu-central-1 \
  --secret-string '{
    "databases": [
      {"name": "myapp-db1", "type": "postgresql", "url": "postgresql://user:pass@host:5432/db1"},
      {"name": "myapp-db2", "type": "postgresql", "url": "postgresql://user:pass@host:5432/db2"},
      {"name": "myapp-db3", "type": "mysql",      "url": "mysql://user:pass@host:3306/db3"}
    ]
  }'
```

---

## Step 4 – Test manually

Invoke the Lambda function immediately to verify everything works:

```sh
aws lambda invoke \
  --function-name mycompany-db-backup \
  --region eu-central-1 \
  /tmp/out.json && cat /tmp/out.json
```

Then check S3 for the backup files:

```sh
aws s3 ls s3://mycompany-db-backup/           # list per-database folders
aws s3 ls s3://mycompany-db-backup/myapp-db1/ # files for a specific database
```

And check the logs:

```sh
aws logs tail /aws/lambda/mycompany-db-backup --follow
```

---

## Step 5 – (Optional) Apply S3 lifecycle policy

Automatically moves backups to cheaper storage and deletes after 180 days:

```sh
aws s3api put-bucket-lifecycle-configuration \
  --bucket mycompany-db-backup \
  --lifecycle-configuration file://s3-lifecycle.json
```

| Age | Storage class |
|-----|---------------|
| 0–30 days | S3 Standard |
| 30–90 days | S3 Standard-IA |
| 90–180 days | Glacier |
| 180+ days | Deleted |

---

## Cost tracking (client billing)

Every resource is tagged with three cost allocation tags at creation time:

| Tag key | Default value | Purpose |
|---|---|---|
| `Project` | `mycompany-db-backup` | Identifies this solution |
| `Client` | `MyCompany` | Who to bill |
| `Environment` | `production` | Staging/prod split if needed |

Change the values in `deploy.sh` before running:

```sh
TAG_CLIENT="MyCompany"    # ← your client name
TAG_ENV="production"
```

### Activating tags for Cost Explorer (one-time, manual)

AWS does not surface tags in billing reports until you explicitly activate them:

1. Go to **AWS Console → Billing → Cost allocation tags**
2. Find `Project`, `Client`, `Environment` in the list
3. Select all three → click **Activate**

> Tags become available in Cost Explorer within **24 hours**. Historical data before activation is not retroactively tagged.

### Viewing costs per client

Once activated, filter in Cost Explorer:

1. Go to **AWS Console → Cost Explorer**
2. Set date range (e.g. last month)
3. Group by: **Tag → Client**
4. Filter by: **Tag → Project = mycompany-db-backup**

You'll see an exact USD breakdown per service (S3, Lambda, ECR, Secrets Manager) for this solution only, isolated from your other AWS usage.

### Setting a budget alert

To get notified if costs exceed expectations:

```sh
aws budgets create-budget \
  --account-id "$(aws sts get-caller-identity --query Account --output text)" \
  --budget '{
    "BudgetName": "mycompany-db-backup-monthly",
    "BudgetType": "COST",
    "TimeUnit": "MONTHLY",
    "BudgetLimit": {"Amount": "5.00", "Unit": "USD"},
    "CostFilters": {"TagKeyValue": ["user:Project$mycompany-db-backup"]}
  }' \
  --notifications-with-subscribers '[{
    "Notification": {
      "NotificationType": "ACTUAL",
      "ComparisonOperator": "GREATER_THAN",
      "Threshold": 80
    },
    "Subscribers": [{"SubscriptionType": "EMAIL", "Address": "you@example.com"}]
  }]'
```

This alerts at 80% of the $5/month budget. Adjust `Amount` and `Address` as needed.

---

## Backup file naming

Each database is stored in its own folder:

```
{db-name}/{db-name}_YYYY-MM-DD_HH-MM-SS.sql.gz

# Examples:
myapp-db1/myapp-db1_2026-03-18_02-00-00.sql.gz
myapp-db2/myapp-db2_2026-03-18_02-00-00.sql.gz
myapp-db3/myapp-db3_2026-03-18_02-00-00.sql.gz
```

---

## Architecture

```
EventBridge (cron)
  → Lambda (Docker container)
    → Secrets Manager (fetch DB list)
      → pg_dump (PostgreSQL) × N  ─┐
      → mysqldump (MySQL)    × N  ─┴→ S3 (streamed, AES256 encrypted)
```

---

## Teardown

To remove all AWS resources created by `deploy.sh`:

```sh
bash teardown.sh
```

By default this also **deletes the S3 bucket and all backup files**. To keep the backups, set `DELETE_S3_BUCKET=false` at the top of `teardown.sh` before running.

---

## Updating the Lambda image

After any changes to `Dockerfile` or `backup.sh`, rebuild and redeploy:

```sh
AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
ECR_URI="${AWS_ACCOUNT_ID}.dkr.ecr.eu-central-1.amazonaws.com"

aws ecr get-login-password --region eu-central-1 \
  | docker login --username AWS --password-stdin "${ECR_URI}"

docker build --platform linux/amd64 -t mycompany-db-backup .
docker tag mycompany-db-backup:latest "${ECR_URI}/mycompany-db-backup:latest"
docker push "${ECR_URI}/mycompany-db-backup:latest"

aws lambda update-function-code \
  --function-name mycompany-db-backup \
  --image-uri "${ECR_URI}/mycompany-db-backup:latest" \
  --region eu-central-1
```

---

## License

MIT — see [LICENSE.md](LICENSE.md).