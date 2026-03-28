#!/bin/bash
set -euo pipefail

# ── Required environment variables ──────────────────────────────────────────
: "${S3_BUCKET:?S3_BUCKET environment variable is required}"
: "${SECRET_NAME:?SECRET_NAME environment variable is required}"

TIMESTAMP=$(date -u +"%Y-%m-%d_%H-%M-%S")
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

# Parse a database URL into individual components (used for mysqldump).
# Expects: mysql://user:password@host:port/dbname  (port is optional, defaults to 3306)
# Sets globals: PARSED_USER, PARSED_PASS, PARSED_HOST, PARSED_PORT, PARSED_DBNAME
parse_db_url() {
    local url="$1"
    local default_port="$2"
    local without_scheme="${url#*://}"
    local userinfo="${without_scheme%%@*}"
    local hostpath="${without_scheme#*@}"

    PARSED_USER=$(python3 -c "import urllib.parse,sys; print(urllib.parse.unquote(sys.argv[1]))" "${userinfo%%:*}")
    PARSED_PASS=$(python3 -c "import urllib.parse,sys; print(urllib.parse.unquote(sys.argv[1]))" "${userinfo#*:}")

    local hostport="${hostpath%%/*}"
    PARSED_HOST="${hostport%%:*}"
    local maybe_port="${hostport##*:}"
    # If no colon in hostport, ##*: returns the full string (same as PARSED_HOST)
    if [ "${maybe_port}" = "${hostport}" ]; then
        PARSED_PORT="${default_port}"
    else
        PARSED_PORT="${maybe_port}"
    fi

    local dbname_raw="${hostpath#*/}"
    PARSED_DBNAME="${dbname_raw%%\?*}"
}

# ── Loop over each database ──────────────────────────────────────────────────
for i in $(seq 0 $((DB_COUNT - 1))); do
    DB_NAME=$(echo "${SECRET_JSON}" | jq -r ".databases[${i}].name")
    DB_URL=$(echo "${SECRET_JSON}"  | jq -r ".databases[${i}].url")
    DB_TYPE=$(echo "${SECRET_JSON}" | jq -r ".databases[${i}].type // \"postgresql\"")

    if [ "${DB_NAME}" = "null" ] || [ "${DB_URL}" = "null" ]; then
        echo "[ERROR] Database entry ${i} is missing 'name' or 'url'"
        FAILED_DBS+=("entry-${i}")
        continue
    fi

    S3_KEY="${DB_NAME}/${DB_NAME}_${TIMESTAMP}.sql.gz"
    echo "[INFO] Starting backup: ${DB_NAME} (${DB_TYPE}) → s3://${S3_BUCKET}/${S3_KEY}"

    if [ "${DB_TYPE}" = "mysql" ]; then
        # Parse URL components — mysqldump does not accept connection URLs directly
        parse_db_url "${DB_URL}" "3306"

        # Stream mysqldump through gzip directly to S3
        if MYSQL_PWD="${PARSED_PASS}" mysqldump \
                --host="${PARSED_HOST}" \
                --port="${PARSED_PORT}" \
                --user="${PARSED_USER}" \
                --single-transaction \
                --routines \
                --triggers \
                "${PARSED_DBNAME}" \
            | gzip \
            | aws s3 cp - "s3://${S3_BUCKET}/${S3_KEY}" \
                --sse AES256 \
                --expected-size 1; then
            echo "[OK]   Backup complete: ${DB_NAME}"
        else
            echo "[ERROR] Backup failed: ${DB_NAME}"
            FAILED_DBS+=("${DB_NAME}")
        fi
    elif [ "${DB_TYPE}" = "postgresql" ]; then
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
    else
        echo "[ERROR] Unknown database type '${DB_TYPE}' for entry '${DB_NAME}'. Supported: postgresql, mysql"
        FAILED_DBS+=("${DB_NAME}")
    fi
done

# ── Final status ─────────────────────────────────────────────────────────────
if [ ${#FAILED_DBS[@]} -gt 0 ]; then
    echo "[ERROR] Failed databases: ${FAILED_DBS[*]}"
    exit 1
fi

echo "[INFO] All ${DB_COUNT} backup(s) completed successfully"
