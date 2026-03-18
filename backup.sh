#!/bin/bash
set -euo pipefail

# ── Required environment variables ──────────────────────────────────────────
: "${S3_BUCKET:?S3_BUCKET environment variable is required}"
: "${SECRET_NAME:?SECRET_NAME environment variable is required}"

TIMESTAMP=$(date -u +"%Y-%m-%d-%H-%M")
FAILED_DBS=()

echo "[INFO] Fetching secret: ${SECRET_NAME}"
SECRET_JSON=$(aws secretsmanager get-secret-value \
    --secret-id "${SECRET_NAME}" \
    --query SecretString \
    --output text)

# Validate secret structure
DB_COUNT=$(echo "${SECRET_JSON}" | jq '.databases | length' 2>/dev/null || echo "0")
if [ "${DB_COUNT}" -eq 0 ]; then
    echo "[ERROR] Secret must contain a 'databases' array with at least one entry"
    exit 1
fi

echo "[INFO] Found ${DB_COUNT} database(s) to back up"

# ── Loop over each database ──────────────────────────────────────────────────
for i in $(seq 0 $((DB_COUNT - 1))); do
    DB_NAME=$(echo "${SECRET_JSON}" | jq -r ".databases[${i}].name")
    DB_URL=$(echo "${SECRET_JSON}"  | jq -r ".databases[${i}].url")

    if [ "${DB_NAME}" = "null" ] || [ "${DB_URL}" = "null" ]; then
        echo "[ERROR] Database entry ${i} is missing 'name' or 'url'"
        FAILED_DBS+=("entry-${i}")
        continue
    fi

    S3_KEY="${DB_NAME}-${TIMESTAMP}.sql.gz"
    echo "[INFO] Starting backup: ${DB_NAME} → s3://${S3_BUCKET}/${S3_KEY}"

    # Stream pg_dump (plain SQL) through gzip directly to S3
    if pg_dump \
            --dbname="${DB_URL}" \
            --format=plain \
            --no-password \
        | gzip \
        | aws s3 cp - "s3://${S3_BUCKET}/${S3_KEY}" \
            --sse AES256 \
            --expected-size 1; then
        echo "[OK]   Backup complete: ${DB_NAME}"
    else
        echo "[ERROR] Backup failed: ${DB_NAME}"
        FAILED_DBS+=("${DB_NAME}")
    fi
done

# ── Final status ─────────────────────────────────────────────────────────────
if [ ${#FAILED_DBS[@]} -gt 0 ]; then
    echo "[ERROR] Failed databases: ${FAILED_DBS[*]}"
    exit 1
fi

echo "[INFO] All ${DB_COUNT} backup(s) completed successfully"
