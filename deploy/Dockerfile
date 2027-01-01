# syntax=docker/dockerfile:1
#
# Minimal runtime image around the static musl Momo binary.
# The binary is pulled from the rolling `latest` release (or any tag you pass),
# so the image does not need Zig or a source checkout.
#
#   docker build -f deploy/Dockerfile -t momo:latest .
#   docker build -f deploy/Dockerfile --build-arg MOMO_ASSET=momo-linux-x86_64-team -t momo:team .
#
# Run two nodes with deploy/docker-compose.team.yml.

FROM alpine:3.24 AS fetch

ARG MOMO_VERSION=latest
ARG MOMO_ASSET=momo-linux-x86_64
ARG MOMO_RELEASE_BASE=https://github.com/10xdev4u-alt/momo/releases/download

RUN apk add --no-cache curl ca-certificates \
    && curl -fsSL -o /momo "${MOMO_RELEASE_BASE}/${MOMO_VERSION}/${MOMO_ASSET}" \
    && chmod +x /momo \
    && test -s /momo

FROM alpine:3.24

LABEL org.opencontainers.image.source=https://github.com/10xdev4u-alt/momo

# ca-certificates for model providers, curl+git because agents use them as tools.
RUN apk add --no-cache ca-certificates curl git tzdata \
    && addgroup -g 1000 momo \
    && adduser -D -u 1000 -G momo -h /data momo

COPY --from=fetch /momo /usr/local/bin/momo

ENV NULLCLAW_HOME=/data \
    HOME=/data \
    MOMO_HOST=0.0.0.0 \
    MOMO_PORT=3000

WORKDIR /data
USER momo:1000
EXPOSE 3000
VOLUME ["/data"]

ENTRYPOINT ["/usr/local/bin/momo"]
CMD ["gateway", "--host", "0.0.0.0", "--port", "3000"]
