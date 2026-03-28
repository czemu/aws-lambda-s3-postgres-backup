#!/bin/bash
# deploy.sh – one-shot deployment script
# Usage: edit the variables below, then run: bash deploy.sh
set -euo pipefail

# ── Configuration ────────────────────────────────────────────────────────────
AWS_REGION="eu-central-1"
AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
ECR_REPO_NAME="mycompany-db-backup"
LAMBDA_FUNCTION_NAME="mycompany-db-backup"
LAMBDA_ROLE_NAME="mycompany-db-backup-lambda-role"
S3_BUCKET="mycompany-db-backup"
SECRET_NAME="mycompany-db-backup/databases"
SCHEDULE="cron(0 2 * * ? *)" # daily at 02:00 UTC

# ── Cost allocation tags ──────────────────────────────────────────────────────
# Applied to every resource so costs can be filtered in Cost Explorer / Budgets.
# After first deploy, activate these tag keys in:
#   AWS Console → Billing → Cost allocation tags → Activate
TAG_PROJECT="mycompany-db-backup"
TAG_CLIENT="MyCompany"
TAG_ENV="production"                

ECR_URI="${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
IMAGE_URI="${ECR_URI}/${ECR_REPO_NAME}:latest"

# ── 1. S3 bucket ─────────────────────────────────────────────────────────────
echo "==> Creating S3 bucket: ${S3_BUCKET}"
aws s3api create-bucket \
    --bucket "${S3_BUCKET}" \
    --region "${AWS_REGION}" \
    --create-bucket-configuration LocationConstraint="${AWS_REGION}"

aws s3api put-bucket-encryption \
    --bucket "${S3_BUCKET}" \
    --server-side-encryption-configuration '{
        "Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'

aws s3api put-public-access-block \
    --bucket "${S3_BUCKET}" \
    --public-access-block-configuration \
        BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

aws s3api put-bucket-tagging \
    --bucket "${S3_BUCKET}" \
    --tagging "TagSet=[{Key=Project,Value=${TAG_PROJECT}},{Key=Client,Value=${TAG_CLIENT}},{Key=Environment,Value=${TAG_ENV}}]"

# ── 2. Secrets Manager ───────────────────────────────────────────────────────
echo "==> Creating secret: ${SECRET_NAME}"

# Restore if pending deletion from a previous teardown (no-op if active or force-deleted)
aws secretsmanager restore-secret \
    --secret-id "${SECRET_NAME}" \
    --region "${AWS_REGION}" 2>/dev/null || true

# Create if it doesn't exist (first deploy or was force-deleted), otherwise update tags
if ! aws secretsmanager describe-secret --secret-id "${SECRET_NAME}" \
        --region "${AWS_REGION}" &>/dev/null; then
    aws secretsmanager create-secret \
        --name "${SECRET_NAME}" \
        --region "${AWS_REGION}" \
        --tags "[{\"Key\":\"Project\",\"Value\":\"${TAG_PROJECT}\"},{\"Key\":\"Client\",\"Value\":\"${TAG_CLIENT}\"},{\"Key\":\"Environment\",\"Value\":\"${TAG_ENV}\"}]" \
        --secret-string '{
            "databases": [
                {"name": "myapp-db1", "type": "postgresql", "url": "postgresql://user:pass@host:5432/db1"},
                {"name": "myapp-db2", "type": "postgresql", "url": "postgresql://user:pass@host:5432/db2"},
                {"name": "myapp-db3", "type": "mysql",      "url": "mysql://user:pass@host:3306/db3"}
            ]
        }'
else
    echo "(secret already exists – skipping)"
    aws secretsmanager tag-resource \
        --secret-id "${SECRET_NAME}" \
        --region "${AWS_REGION}" \
        --tags "[{\"Key\":\"Project\",\"Value\":\"${TAG_PROJECT}\"},{\"Key\":\"Client\",\"Value\":\"${TAG_CLIENT}\"},{\"Key\":\"Environment\",\"Value\":\"${TAG_ENV}\"}]"
fi

# ── 3. IAM role ──────────────────────────────────────────────────────────────
echo "==> Creating IAM role: ${LAMBDA_ROLE_NAME}"

# Substitute real values into the policy
sed \
    -e "s/YOUR_BUCKET_NAME/${S3_BUCKET}/g" \
    -e "s/YOUR_SECRET_NAME/${SECRET_NAME//\//\\/}/g" \
    -e "s/YOUR_FUNCTION_NAME/${LAMBDA_FUNCTION_NAME}/g" \
    iam/lambda-execution-policy.json > /tmp/execution-policy.json

ROLE_ARN=$(aws iam create-role \
    --role-name "${LAMBDA_ROLE_NAME}" \
    --assume-role-policy-document file://iam/lambda-trust-policy.json \
    --tags "[{\"Key\":\"Project\",\"Value\":\"${TAG_PROJECT}\"},{\"Key\":\"Client\",\"Value\":\"${TAG_CLIENT}\"},{\"Key\":\"Environment\",\"Value\":\"${TAG_ENV}\"}]" \
    --query Role.Arn --output text 2>/dev/null \
    || aws iam get-role --role-name "${LAMBDA_ROLE_NAME}" --query Role.Arn --output text)

aws iam put-role-policy \
    --role-name "${LAMBDA_ROLE_NAME}" \
    --policy-name "mycompany-db-backup-execution" \
    --policy-document file:///tmp/execution-policy.json

echo "Role ARN: ${ROLE_ARN}"
sleep 10  # IAM propagation

# ── 4. ECR ───────────────────────────────────────────────────────────────────
echo "==> Creating ECR repository"
aws ecr create-repository \
    --repository-name "${ECR_REPO_NAME}" \
    --region "${AWS_REGION}" \
    --image-scanning-configuration scanOnPush=true \
    --encryption-configuration encryptionType=AES256 \
    --tags "[{\"Key\":\"Project\",\"Value\":\"${TAG_PROJECT}\"},{\"Key\":\"Client\",\"Value\":\"${TAG_CLIENT}\"},{\"Key\":\"Environment\",\"Value\":\"${TAG_ENV}\"}]" 2>/dev/null || true

echo "==> Building and pushing Docker image"
aws ecr get-login-password --region "${AWS_REGION}" \
    | docker login --username AWS --password-stdin "${ECR_URI}"

docker build --platform linux/amd64 -t "${ECR_REPO_NAME}" .
docker tag "${ECR_REPO_NAME}:latest" "${IMAGE_URI}"
docker push "${IMAGE_URI}"

# ── 5. Lambda ────────────────────────────────────────────────────────────────
echo "==> Creating/updating Lambda function"
if aws lambda get-function --function-name "${LAMBDA_FUNCTION_NAME}" \
        --region "${AWS_REGION}" &>/dev/null; then
    aws lambda update-function-code \
        --function-name "${LAMBDA_FUNCTION_NAME}" \
        --image-uri "${IMAGE_URI}" \
        --region "${AWS_REGION}"
else
    aws lambda create-function \
        --function-name "${LAMBDA_FUNCTION_NAME}" \
        --package-type Image \
        --code ImageUri="${IMAGE_URI}" \
        --role "${ROLE_ARN}" \
        --timeout 900 \
        --memory-size 1024 \
        --environment "Variables={S3_BUCKET=${S3_BUCKET},SECRET_NAME=${SECRET_NAME}}" \
        --tags "Project=${TAG_PROJECT},Client=${TAG_CLIENT},Environment=${TAG_ENV}" \
        --region "${AWS_REGION}"
fi

# ── 6. EventBridge schedule ──────────────────────────────────────────────────
echo "==> Creating EventBridge rule"
RULE_ARN=$(aws events put-rule \
    --name "mycompany-db-backup-daily" \
    --schedule-expression "${SCHEDULE}" \
    --state ENABLED \
    --region "${AWS_REGION}" \
    --tags "Key=Project,Value=${TAG_PROJECT}" "Key=Client,Value=${TAG_CLIENT}" "Key=Environment,Value=${TAG_ENV}" \
    --query RuleArn --output text)

LAMBDA_ARN=$(aws lambda get-function \
    --function-name "${LAMBDA_FUNCTION_NAME}" \
    --region "${AWS_REGION}" \
    --query Configuration.FunctionArn --output text)

aws lambda add-permission \
    --function-name "${LAMBDA_FUNCTION_NAME}" \
    --statement-id "EventBridgeInvoke" \
    --action "lambda:InvokeFunction" \
    --principal "events.amazonaws.com" \
    --source-arn "${RULE_ARN}" \
    --region "${AWS_REGION}" 2>/dev/null || true

aws events put-targets \
    --rule "mycompany-db-backup-daily" \
    --region "${AWS_REGION}" \
    --targets "[{\"Id\":\"mycompany-db-backup-lambda\",\"Arn\":\"${LAMBDA_ARN}\"}]"

echo ""
echo "==> Deployment complete"
echo "    Lambda:   ${LAMBDA_ARN}"
echo "    Schedule: ${SCHEDULE}"
echo "    S3:       s3://${S3_BUCKET}"
echo ""
echo "Test with:"
echo "  aws lambda invoke --function-name ${LAMBDA_FUNCTION_NAME} --region ${AWS_REGION} /tmp/out.json && cat /tmp/out.json"
