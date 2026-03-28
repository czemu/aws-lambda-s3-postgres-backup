#!/bin/bash
# teardown.sh – removes all AWS resources created by deploy.sh
# Usage: bash teardown.sh
#
# ⚠️  This will permanently delete all backup files in S3.
#     Set DELETE_S3_BUCKET=false below to keep the bucket and its contents.
set -euo pipefail

# ── Configuration (must match deploy.sh) ─────────────────────────────────────
AWS_REGION="eu-central-1"
AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
ECR_REPO_NAME="mycompany-db-backup"
LAMBDA_FUNCTION_NAME="mycompany-db-backup"
LAMBDA_ROLE_NAME="mycompany-db-backup-lambda-role"
LAMBDA_POLICY_NAME="mycompany-db-backup-execution"
S3_BUCKET="mycompany-db-backup"
SECRET_NAME="mycompany-db-backup/databases"
EVENTBRIDGE_RULE="mycompany-db-backup-daily"
EVENTBRIDGE_TARGET_ID="mycompany-db-backup-lambda"
LOG_GROUP="/aws/lambda/${LAMBDA_FUNCTION_NAME}"

# Set to false to preserve the S3 bucket and all backup files inside it
DELETE_S3_BUCKET=true

ok()   { echo "[OK]   $*"; }
skip() { echo "[SKIP] $*"; }
info() { echo "[INFO] $*"; }

# ── 1. EventBridge ────────────────────────────────────────────────────────────
info "Removing EventBridge rule: ${EVENTBRIDGE_RULE}"
if aws events describe-rule --name "${EVENTBRIDGE_RULE}" \
        --region "${AWS_REGION}" &>/dev/null; then
    aws events remove-targets \
        --rule "${EVENTBRIDGE_RULE}" \
        --ids "${EVENTBRIDGE_TARGET_ID}" \
        --region "${AWS_REGION}" 2>/dev/null || true
    aws events delete-rule \
        --name "${EVENTBRIDGE_RULE}" \
        --region "${AWS_REGION}"
    ok "EventBridge rule deleted"
else
    skip "EventBridge rule not found"
fi

# ── 2. Lambda ─────────────────────────────────────────────────────────────────
info "Removing Lambda function: ${LAMBDA_FUNCTION_NAME}"
if aws lambda get-function --function-name "${LAMBDA_FUNCTION_NAME}" \
        --region "${AWS_REGION}" &>/dev/null; then
    aws lambda delete-function \
        --function-name "${LAMBDA_FUNCTION_NAME}" \
        --region "${AWS_REGION}"
    ok "Lambda function deleted"
else
    skip "Lambda function not found"
fi

# ── 3. ECR repository (including all images) ──────────────────────────────────
info "Removing ECR repository: ${ECR_REPO_NAME}"
if aws ecr describe-repositories --repository-names "${ECR_REPO_NAME}" \
        --region "${AWS_REGION}" &>/dev/null; then
    aws ecr delete-repository \
        --repository-name "${ECR_REPO_NAME}" \
        --region "${AWS_REGION}" \
        --force
    ok "ECR repository deleted"
else
    skip "ECR repository not found"
fi

# ── 4. IAM role ───────────────────────────────────────────────────────────────
info "Removing IAM role: ${LAMBDA_ROLE_NAME}"
if aws iam get-role --role-name "${LAMBDA_ROLE_NAME}" &>/dev/null; then
    # Detach all managed policies
    ATTACHED=$(aws iam list-attached-role-policies \
        --role-name "${LAMBDA_ROLE_NAME}" \
        --query 'AttachedPolicies[].PolicyArn' \
        --output text 2>/dev/null || true)
    for arn in ${ATTACHED}; do
        aws iam detach-role-policy --role-name "${LAMBDA_ROLE_NAME}" --policy-arn "${arn}"
    done
    # Delete all inline policies
    INLINE=$(aws iam list-role-policies \
        --role-name "${LAMBDA_ROLE_NAME}" \
        --query 'PolicyNames[]' \
        --output text 2>/dev/null || true)
    for policy in ${INLINE}; do
        aws iam delete-role-policy --role-name "${LAMBDA_ROLE_NAME}" --policy-name "${policy}"
    done
    aws iam delete-role \
        --role-name "${LAMBDA_ROLE_NAME}"
    ok "IAM role deleted"
else
    skip "IAM role not found"
fi

# ── 5. Secrets Manager ────────────────────────────────────────────────────────
info "Removing secret: ${SECRET_NAME}"
if aws secretsmanager describe-secret --secret-id "${SECRET_NAME}" \
        --region "${AWS_REGION}" &>/dev/null; then
    # --force-delete-without-recovery skips the 30-day waiting period
    aws secretsmanager delete-secret \
        --secret-id "${SECRET_NAME}" \
        --region "${AWS_REGION}" \
        --force-delete-without-recovery
    ok "Secret deleted"
else
    skip "Secret not found"
fi

# ── 6. CloudWatch log group ───────────────────────────────────────────────────
info "Removing CloudWatch log group: ${LOG_GROUP}"
if aws logs describe-log-groups --log-group-name-prefix "${LOG_GROUP}" \
        --region "${AWS_REGION}" \
        --query 'logGroups[0].logGroupName' --output text 2>/dev/null \
        | grep -q "${LOG_GROUP}"; then
    aws logs delete-log-group \
        --log-group-name "${LOG_GROUP}" \
        --region "${AWS_REGION}"
    ok "Log group deleted"
else
    skip "Log group not found"
fi

# ── 7. S3 bucket ──────────────────────────────────────────────────────────────
if [ "${DELETE_S3_BUCKET}" = "true" ]; then
    info "Emptying and removing S3 bucket: ${S3_BUCKET}"
    if aws s3api head-bucket --bucket "${S3_BUCKET}" &>/dev/null; then
        # Remove all object versions and delete markers (handles versioned buckets)
        aws s3 rm "s3://${S3_BUCKET}" --recursive
        aws s3api delete-bucket \
            --bucket "${S3_BUCKET}" \
            --region "${AWS_REGION}"
        ok "S3 bucket deleted"
    else
        skip "S3 bucket not found"
    fi
else
    skip "S3 bucket preserved (DELETE_S3_BUCKET=false)"
fi

echo ""
echo "==> Teardown complete. You can now run: bash deploy.sh"
