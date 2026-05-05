FROM alpine:3.20

RUN apk add --no-cache \
    bash \
    tzdata \
    mariadb-client \
    curl \
    gzip \
    coreutils \
    findutils \
    ca-certificates

WORKDIR /app

COPY backup.sh /app/backup.sh
RUN chmod +x /app/backup.sh

ENTRYPOINT ["bash", "/app/backup.sh"]
