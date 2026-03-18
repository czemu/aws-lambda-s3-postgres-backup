FROM public.ecr.aws/lambda/provided:al2023

# Install dependencies
RUN dnf install -y \
    postgresql17 \
    aws-cli \
    jq \
    gzip \
    && dnf clean all \
    && rm -rf /var/cache/dnf

# Copy backup script
COPY backup.sh /var/task/backup.sh
RUN chmod +x /var/task/backup.sh

# Lambda entrypoint – override base image's entrypoint so our bootstrap is used
COPY bootstrap /var/task/bootstrap
RUN chmod +x /var/task/bootstrap

ENTRYPOINT ["/var/task/bootstrap"]
