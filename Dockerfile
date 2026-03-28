# ── Stage 1: get MySQL 8.4 client from a native EL9 image ────────────────────
FROM almalinux:9 AS mysql-builder
RUN dnf install -y https://dev.mysql.com/get/mysql84-community-release-el9-3.noarch.rpm \
    && dnf install -y mysql-community-client mysql-community-libs \
    && dnf clean all \
    && rm -rf /var/cache/dnf

# ── Stage 2: Lambda runtime ───────────────────────────────────────────────────
FROM public.ecr.aws/lambda/provided:al2023

# Install dependencies
RUN dnf install -y \
    postgresql17 \
    aws-cli \
    jq \
    gzip \
    && dnf clean all \
    && rm -rf /var/cache/dnf

# Copy mysqldump and its MySQL-specific shared library from the builder stage
COPY --from=mysql-builder /usr/bin/mysqldump /usr/bin/mysqldump
COPY --from=mysql-builder /usr/lib64/libmysqlclient.so* /usr/lib64/

# Copy backup script
COPY backup.sh /var/task/backup.sh
RUN chmod +x /var/task/backup.sh

# Lambda entrypoint – override base image's entrypoint so our bootstrap is used
COPY bootstrap /var/task/bootstrap
RUN chmod +x /var/task/bootstrap

ENTRYPOINT ["/var/task/bootstrap"]
